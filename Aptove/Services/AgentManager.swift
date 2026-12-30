import Foundation
import SwiftUI
import Combine
import UserNotifications
import os

/// Thread-safe client cache using actor isolation
actor ClientCache {
    private var clients: [String: ACPClientWrapper] = [:]

    func getClient(for agentId: String) -> ACPClientWrapper? {
        return clients[agentId]
    }

    func setClient(_ client: ACPClientWrapper, for agentId: String) {
        clients[agentId] = client
    }

    func removeClient(for agentId: String) -> ACPClientWrapper? {
        return clients.removeValue(forKey: agentId)
    }
}

@MainActor
class AgentManager: ObservableObject {
    @Published var agents: [Agent] = []
    /// All in-memory conversations, keyed by **threadId** (= ACP sessionId).
    /// Use `activeConversation(for:)` to get the active conversation for an agent.
    @Published var conversations: [String: Conversation] = [:]
    /// Per-agent list of threads, keyed by agentId. Sorted by createdAt descending (newest first).
    @Published var threadsByAgent: [String: [ConversationThread]] = [:]
    /// Maps agentId → currently active threadId (= ACP sessionId).
    @Published var activeThreadIds: [String: String] = [:]
    /// ID of the agent whose ChatView is currently visible. Used to suppress unread
    /// count increments for the conversation the user is actively reading.
    @Published var activeChatAgentId: String? = nil
    /// Thread ID currently visible in ChatView. Used to allow unread increments on
    /// other threads of the same agent while the user is reading a specific thread.
    @Published var activeChatThreadId: String? = nil
    /// Per-agent bridge mismatch warning messages. Populated when a wrong-bridge
    /// identity error is detected; cleared when the agent reconnects successfully.
    @Published var bridgeMismatchWarnings: [String: String] = [:]
    /// Maps agentId → message ID of the first new message that arrived while the user
    /// was in that chat but the app was backgrounded. ChatView renders a "New Messages"
    /// separator at this position. Cleared when ChatView appears or disappears.
    @Published var newMessageStartIds: [String: String] = [:]
    /// Text queued to be auto-sent when a ChatView for the keyed agentId next appears.
    /// Used by the forward-to-other-agent flow so the send happens inside the real
    /// ChatView (with an established connection) rather than a temporary ViewModel.
    @Published var pendingForwardText: [String: String] = [:]
    /// Set by the forward flow to trigger navigation to a destination agent's chat.
    /// ContentView observes this and pushes the ChatDestination; reset to nil immediately.
    @Published var forwardNavigationRequest: String? = nil

    /// Set by HandsFreeCoordinator — prevents background disconnect while voice loop is active.
    @Published var isHandsFreeActive: Bool = false
    var handsFreeAgentId: String?

    private let clientCache = ClientCache()
    let repository: AgentRepository
    let messageRepository = MessageRepository()
    let threadRepository = ThreadRepository()
    private var cancellables = Set<AnyCancellable>()
    private var retryTask: Task<Void, Never>?

    /// Tracks agents currently being connected to prevent duplicate concurrent attempts.
    /// Safe to access without extra locking because AgentManager is @MainActor.
    private(set) var connectingAgents: Set<String> = []

    /// Consecutive failure counts per agent for exponential backoff in the retry loop.
    private var retryFailureCounts: [String: Int] = [:]
    /// Earliest time the retry loop is allowed to attempt each agent again.
    private var retryNotBefore: [String: Date] = [:]
    /// Endpoint IDs that responded with 401 Unauthorized — skipped until re-paired.
    private var invalidCredentialEndpoints: Set<String> = []
    /// Per-agent background task that holds a bridge/ping WebSocket open.
    /// Detects when Aptove Router stops while the agent is in the orange "AI offline" state.
    private var bridgeHealthMonitorTasks: [String: Task<Void, Never>] = [:]

    init(repository: AgentRepository = AgentRepository()) {
        self.repository = repository
        Logger.connection.debug("AgentManager initializing...")
        repository.migrateColorHues()
        // Run one-time migration to assign existing messages to default threads
        ThreadMigrator().migrateIfNeeded()
        setupAgentObserver()
        Logger.connection.debug("AgentManager initialization complete, \(self.agents.count) agents loaded")
    }

    // MARK: - Thread Helpers

    /// Returns the active conversation for an agent (backward-compat accessor for ios-ent).
    public func activeConversation(for agentId: String) -> Conversation? {
        guard let threadId = activeThreadIds[agentId] else { return nil }
        return conversations[threadId]
    }

    /// Returns the active threadId for an agent.
    public func activeThreadId(for agentId: String) -> String? {
        return activeThreadIds[agentId]
    }

    private func setupAgentObserver() {
        repository.observeAgents()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] updatedAgents in
                guard let self else { return }
                let wasEmpty = self.agents.isEmpty
                // Preserve transient properties that are not stored in CoreData.
                // CoreData updates (e.g. updateConnectionStatus) replace the entire
                // agents array and would wipe these in-memory fields otherwise.
                let previous = Dictionary(uniqueKeysWithValues: self.agents.map { ($0.id, $0) })
                self.agents = updatedAgents.map { agent in
                    guard let prev = previous[agent.id] else { return agent }
                    var a = agent
                    a.isAuthenticated = prev.isAuthenticated
                    a.authMessage = prev.authMessage
                    a.agentCommandError = prev.agentCommandError
                    a.agentCommand = prev.agentCommand
                    a.agentCwd = prev.agentCwd
                    return a
                }
                // Load threads and conversations for new agents asynchronously
                // to avoid blocking the main thread with CoreData fetches on first load.
                let newAgentIds = updatedAgents.filter { self.threadsByAgent[$0.id] == nil }.map(\.id)
                if !newAgentIds.isEmpty {
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        for agentId in newAgentIds {
                            guard self.threadsByAgent[agentId] == nil else { continue }
                            let threads = self.threadRepository.fetchThreads(agentId: agentId)
                            self.threadsByAgent[agentId] = threads
                            for thread in threads {
                                if self.conversations[thread.id] == nil {
                                    let persisted = self.messageRepository.fetchMessages(agentId: agentId, threadId: thread.id)
                                    let storedUnread = UserDefaults.standard.integer(forKey: "unreadCount_\(thread.id)")
                                    self.conversations[thread.id] = Conversation(agentId: agentId, threadId: thread.id, messages: persisted, unreadCount: storedUnread)
                                }
                            }
                            if self.activeThreadIds[agentId] == nil {
                                // Prefer the agent's persisted activeSessionId — this is the
                                // thread the user was on before the app was killed. Falling
                                // back to threads.first (most recently created) would pick an
                                // arbitrary thread and cause buffer replay mismatches.
                                let agent = updatedAgents.first(where: { $0.id == agentId })
                                if let persisted = agent?.activeSessionId,
                                   threads.contains(where: { $0.id == persisted }) {
                                    self.activeThreadIds[agentId] = persisted
                                } else if let first = threads.first {
                                    self.activeThreadIds[agentId] = first.id
                                }
                            }
                            await Task.yield()
                        }
                    }
                }
                if wasEmpty && !updatedAgents.isEmpty {
                    Logger.connection.debug("AgentManager: Loaded \(updatedAgents.count) agents from CoreData")
                    self.syncAppBadge()
                    autoConnectAllAgents()
                    startBackgroundRetry()
                }
            }
            .store(in: &cancellables)
    }

    /// Retry disconnected agents that are not in a backoff window.
    /// Called from the agent list view on a short interval so bridge-start is detected quickly.
    /// Unlike `autoConnectAllAgents()`, this respects per-agent backoff (e.g. wrongBridge stays
    /// backed off for 5 minutes; the list just polls fresh-disconnected agents faster).
    func retryDisconnectedAgents() {
        let now = Date()
        for agent in agents where agent.status == .disconnected {
            if let notBefore = retryNotBefore[agent.id], notBefore > now { continue }
            let agentId = agent.id
            Task { _ = await self.connectAgent(agentId: agentId) }
        }
    }

    /// Auto-connect to all saved agents on first load.
    /// Connects sequentially to avoid flooding the main thread with concurrent
    /// CoreData fetches and network callbacks.
    func autoConnectAllAgents() {
        let agentIds = agents.map(\.id)
        Logger.connection.debug("AgentManager: Auto-connecting \(agentIds.count) agents...")
        Task {
            for agentId in agentIds {
                _ = await self.connectAgent(agentId: agentId)
            }
        }
    }

    /// Re-run the auth/status check on every currently-connected agent.
    /// Called on foreground resume so the mobile app reflects auth changes that
    /// happened while it was backgrounded (e.g. the user logged out on the computer).
    func recheckAuthStatusForAllAgents() {
        for agent in agents where agent.status == .connected {
            let agentId = agent.id
            Task { [weak self] in
                guard let self else { return }
                guard let client = await self.clientCache.getClient(for: agentId) else { return }
                guard let authResult = try? await client.checkAuthStatus() else { return }
                await MainActor.run {
                    if let idx = self.agents.firstIndex(where: { $0.id == agentId }) {
                        self.agents[idx].isAuthenticated = authResult.authenticated
                        self.agents[idx].authMessage = authResult.message
                    }
                }
            }
        }
    }

    /// Start a background timer that retries disconnected agents with exponential backoff.
    ///
    /// Backoff schedule per agent: 30s → 60s → 120s → 240s → 480s → 600s (cap).
    /// An agent that keeps failing (e.g. wrong auth token, bridge not running) backs off
    /// to 10-minute retries instead of hammering every 30 seconds.
    private func startBackgroundRetry() {
        retryTask?.cancel()
        retryTask = Task {
            repeat {
                try? await Task.sleep(nanoseconds: 30_000_000_000) // base interval
                guard !Task.isCancelled else { return }
                let now = Date()
                let disconnected = self.agents.filter { $0.status == .disconnected }
                for agent in disconnected {
                    // Skip if still within the backoff window for this agent
                    if let notBefore = self.retryNotBefore[agent.id], notBefore > now {
                        continue
                    }
                    let agentId = agent.id
                    let success = await self.connectAgent(agentId: agentId)
                    if success {
                        self.retryFailureCounts[agentId] = 0
                        self.retryNotBefore.removeValue(forKey: agentId)
                    } else {
                        let failures = (self.retryFailureCounts[agentId] ?? 0) + 1
                        self.retryFailureCounts[agentId] = failures
                        // AI spawn errors are config problems — back off 5 minutes so we
                        // don't hammer the bridge repeatedly on every 30s tick.
                        let isSpawnError = agent.agentCommandError != nil
                        let backoff = isSpawnError ? 300.0 : min(30.0 * pow(2.0, Double(failures - 1)), 600.0)
                        self.retryNotBefore[agentId] = now.addingTimeInterval(backoff)
                        Logger.connection.debug("AgentManager: \(agentId) backoff \(Int(backoff))s (failure #\(failures), spawnError: \(isSpawnError))")
                    }
                }
            } while !Task.isCancelled
        }
    }

    /// Check if an agent with the same URL (and clientId for Cloudflare) already exists
    func hasAgent(withURL url: String, clientId: String?) async -> Bool {
        return await findAgent(withURL: url, clientId: clientId) != nil
    }

    /// Find an existing agent by URL (and clientId for Cloudflare).
    /// Keychain reads run off the main thread via async variants.
    func findAgent(withURL url: String, clientId: String?) async -> Agent? {
        let normalizedURL = url.trimmingCharacters(in: CharacterSet(charactersIn: "/"))

        for agent in agents {
            let agentURL = agent.url.trimmingCharacters(in: CharacterSet(charactersIn: "/"))

            if clientId == nil || clientId?.isEmpty == true {
                if agentURL == normalizedURL { return agent }
                continue
            }

            if agentURL == normalizedURL {
                if let storedConfig = try? await KeychainManager.retrieveAsync(for: agent.id) {
                    if storedConfig.clientId == clientId { return agent }
                }
            }
        }
        return nil
    }

    func addAgent(config: ConnectionConfig, agentId: String, name: String) async throws {
        try await addAgent(config: config, agentId: agentId, name: name, bridgeAgentId: nil)
    }

    func addAgent(config: ConnectionConfig, agentId: String, name: String, bridgeAgentId: String?) async throws {
        try config.validate()

        // Save credentials to Keychain off the main thread
        try await KeychainManager.saveAsync(config: config, for: agentId)

        // Add agent to CoreData
        repository.addAgent(agentId: agentId, name: name, url: config.url, protocolVersion: config.protocolVersion)

        // Set bridgeAgentId and cwd
        if let entity = repository.getAgentEntity(agentId: agentId) {
            if let bridgeAgentId = bridgeAgentId {
                entity.bridgeAgentId = bridgeAgentId
            }
            entity.cwd = config.cwd
            repository.updateAgent(entity)
        }

        // Thread and conversation are created on first connect when session/new returns a sessionId
        threadsByAgent[agentId] = []

        Logger.connection.debug("AgentManager: Added agent \(name) (\(agentId))")
    }

    /// Find an agent by bridge agent ID (stable UUID from bridge used for multi-transport dedup).
    func findAgent(byBridgeAgentId bridgeAgentId: String) -> Agent? {
        return agents.first { $0.bridgeAgentId == bridgeAgentId }
    }

    /// Find an agent by bridge agent ID AND working directory.
    ///
    /// Two bridge instances can accidentally end up with the same agent_id (e.g. when the
    /// user copies a config or runs a second bridge in a directory that already has a
    /// .aptove/ folder). Using cwd as a secondary discriminator ensures they are
    /// treated as separate agents rather than being merged via the multi-transport path.
    ///
    /// Falls back to ID-only matching when either cwd is empty (old bridge versions that
    /// did not include cwd in the QR code).
    func findAgent(byBridgeAgentId bridgeAgentId: String, cwd: String) -> Agent? {
        guard !cwd.isEmpty else {
            return findAgent(byBridgeAgentId: bridgeAgentId)
        }
        guard let entity = repository.findAgentEntityByBridgeId(bridgeAgentId) else { return nil }
        // If both sides have a non-empty cwd and they differ, this is a different project.
        if !entity.cwd.isEmpty, entity.cwd != cwd {
            return nil
        }
        return entity.toModel()
    }

    /// Add or update a transport endpoint for an agent, and persist its credentials.
    /// Returns a user-facing confirmation message.
    @discardableResult
    func addOrUpdateTransportEndpoint(
        agentId: String,
        transport: String,
        config: ConnectionConfig
    ) async throws -> String {
        let existingEndpoints = repository.getAgentEntity(agentId: agentId)?
            .endpoints as? Set<TransportEndpointEntity> ?? []
        let isUpdate = existingEndpoints.contains { $0.transport == transport }

        // Priority: tailscale-serve(0) > tailscale-ip(1) > enterprise plugins(2) > local(3)
        let priority: Int16
        switch transport {
        case "tailscale-serve": priority = 0
        case "tailscale-ip":    priority = 1
        default:
            // Enterprise transports registered in FeatureRegistry get higher priority than local
            priority = FeatureRegistry.shared.provider(forTransport: transport) != nil ? 2 : 3
        }

        guard let endpoint = repository.upsertTransportEndpoint(
            agentId: agentId,
            transport: transport,
            url: config.url,
            priority: priority
        ) else {
            throw NSError(domain: "AgentManager", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to upsert endpoint"])
        }

        // Save transport-specific credentials
        let credentials = TransportCredentials(
            authToken: config.authToken,
            certFingerprint: config.certFingerprint,
            clientId: config.clientId,
            clientSecret: config.clientSecret,
            pushRelayUrl: config.pushRelayUrl
        )
        try await TransportCredentialManager.saveAsync(credentials, for: endpoint.endpointId ?? UUID().uuidString)

        // Update cwd from the pairing response
        if let entity = repository.getAgentEntity(agentId: agentId) {
            entity.cwd = config.cwd
            repository.updateAgent(entity)
        }

        let agentName = agents.first { $0.id == agentId }?.name ?? "agent"
        if isUpdate {
            return "Updated \(transport) for \(agentName)"
        } else {
            return "Added \(transport) to \(agentName)"
        }
    }

    /// After pairing one transport, propagate the new auth token and push relay URL to ALL
    /// other endpoints for this agent. Since auth_token is bridge-wide (not per-transport),
    /// all endpoints must use the same token. Also clears any invalid-credential flags so
    /// the retry loop resumes attempting previously-failing endpoints.
    func updateAuthTokenForOtherEndpoints(
        agentId: String,
        excludingTransport: String,
        newAuthToken: String,
        pushRelayUrl: String?
    ) async {
        let endpoints = repository.getAgentEntity(agentId: agentId)?
            .endpoints as? Set<TransportEndpointEntity> ?? []
        for endpoint in endpoints {
            guard let endpointId = endpoint.endpointId,
                  endpoint.transport != excludingTransport else { continue }
            guard var credentials = try? await TransportCredentialManager.retrieveAsync(for: endpointId) else { continue }
            credentials = TransportCredentials(
                authToken: newAuthToken,
                certFingerprint: credentials.certFingerprint,
                clientId: credentials.clientId,
                clientSecret: credentials.clientSecret,
                pushRelayUrl: pushRelayUrl ?? credentials.pushRelayUrl
            )
            try? await TransportCredentialManager.saveAsync(credentials, for: endpointId)
            invalidCredentialEndpoints.remove(endpointId)
            Logger.connection.debug("AgentManager: Updated auth token for endpoint \(endpoint.transport ?? "?") of agent \(agentId)")
        }
    }

    /// Update credentials for an existing agent (when re-scanning QR after bridge restart)
    func updateAgentCredentials(agentId: String, config: ConnectionConfig) async throws {
        try config.validate()

        Logger.connection.debug("AgentManager: Updating credentials for agent \(agentId)")

        if let client = await clientCache.removeClient(for: agentId) {
            await client.disconnect()
        }

        try await KeychainManager.saveAsync(config: config, for: agentId)

        // Update cwd from the new config
        if let entity = repository.getAgentEntity(agentId: agentId) {
            entity.cwd = config.cwd
            repository.updateAgent(entity)
        }

        repository.clearSessionInfo(agentId: agentId)
        repository.updateConnectionStatus(agentId: agentId, status: .disconnected)

        // Clear all threads and messages for this agent
        let threadIds = threadsByAgent[agentId]?.map { $0.id } ?? []
        for threadId in threadIds {
            conversations.removeValue(forKey: threadId)
        }
        threadsByAgent[agentId] = []
        activeThreadIds.removeValue(forKey: agentId)
        threadRepository.deleteAllThreads(agentId: agentId)
        messageRepository.deleteMessages(agentId: agentId)

        Logger.connection.debug("AgentManager: Credentials updated for \(agentId)")
    }

    func removeAgent(agentId: String) async {
        let client = await clientCache.removeClient(for: agentId)

        if let client = client {
            await client.disconnect()
        }

        repository.deleteAgent(agentId: agentId)
        // Remove all thread conversations for this agent
        let threadIds = threadsByAgent[agentId]?.map { $0.id } ?? []
        for threadId in threadIds {
            conversations.removeValue(forKey: threadId)
        }
        threadsByAgent.removeValue(forKey: agentId)
        activeThreadIds.removeValue(forKey: agentId)
        try? await KeychainManager.deleteAsync(for: agentId)

        Logger.connection.debug("AgentManager: Removed agent \(agentId)")
    }

    func getClient(for agentId: String) async -> ACPClientWrapper? {
        let startTime = CFAbsoluteTimeGetCurrent()
        Logger.connection.debug("AgentManager.getClient: START for \(agentId)")

        if let existingClient = await clientCache.getClient(for: agentId) {
            Logger.connection.debug("AgentManager.getClient: Cache HIT (\(Int((CFAbsoluteTimeGetCurrent() - startTime) * 1000))ms)")
            return existingClient
        }

        Logger.connection.debug("AgentManager.getClient: Cache MISS, creating new client...")

        let keychainStart = CFAbsoluteTimeGetCurrent()
        guard let config = try? await KeychainManager.retrieveAsync(for: agentId) else {
            Logger.connection.error("AgentManager.getClient: Keychain FAILED (\(Int((CFAbsoluteTimeGetCurrent() - keychainStart) * 1000))ms)")
            return nil
        }
        Logger.connection.debug("AgentManager.getClient: Keychain retrieved (\(Int((CFAbsoluteTimeGetCurrent() - keychainStart) * 1000))ms)")

        let existingSessionId = activeThreadIds[agentId]
        if let sessionId = existingSessionId {
            Logger.connection.debug("AgentManager.getClient: Found existing session ID: \(sessionId)")
        }

        let initStart = CFAbsoluteTimeGetCurrent()
        let versionMode = agents.first(where: { $0.id == agentId })?.acpVersionMode ?? .auto
        let client = ACPClientWrapper(config: config, agentId: agentId, versionMode: versionMode)
        Logger.connection.debug("AgentManager.getClient: Client created (\(Int((CFAbsoluteTimeGetCurrent() - initStart) * 1000))ms)")

        await clientCache.setClient(client, for: agentId)
        Logger.connection.debug("AgentManager.getClient: TOTAL TIME: \(Int((CFAbsoluteTimeGetCurrent() - startTime) * 1000))ms")
        return client
    }

    /// Get or create a client and connect with session persistence
    func getConnectedClient(for agentId: String) async -> ACPClientWrapper? {
        // If the agent has transport endpoints, use multi-endpoint fallback
        if let entity = repository.getAgentEntity(agentId: agentId),
           (entity.endpoints as? Set<TransportEndpointEntity>)?.isEmpty == false {
            let didConnect = await connectAgent(agentId: agentId)
            guard didConnect else { return nil }
            return await clientCache.getClient(for: agentId)
        }

        guard let client = await getClient(for: agentId) else {
            return nil
        }

        if case .connected = client.connectionState {
            client.sessionWasResumed = true
            return client
        }

        let existingSessionId = activeThreadIds[agentId]
        await client.connect(existingSessionId: existingSessionId)

        if case .connected = client.connectionState {
            handlePostConnect(agentId: agentId, client: client)
        }

        return client
    }

    /// Called after a successful connection in both legacy and multi-endpoint paths.
    /// Creates a thread record if the agent returned a new sessionId.
    private func handlePostConnect(agentId: String, client: ACPClientWrapper) {
        guard let newSessionId = client.sessionId else { return }

        updateAgentSessionInfo(agentId: agentId, sessionId: newSessionId, supportsLoadSession: client.supportsLoadSession)

        let intendedThreadId = activeThreadIds[agentId]

        if intendedThreadId == newSessionId {
            // Session was resumed — thread already exists.
            // Do NOT discard the cold-start buffer here. The bridge may have replayed
            // genuinely new messages (e.g. a timer response that fired while the app was
            // closed). The cold-start debounce will fire only if agentMessageChunk text
            // was actually accumulated; if no chunks arrived, nothing happens.
            return
        }

        // Session was NOT simply resumed — the bridge returned a different session
        // than requested, or no session was intended (new thread / first connect).
        // Any cold-start buffer content accumulated during this connection is from the
        // bridge's cached session and does NOT belong to the target thread. Discard it
        // to prevent stale messages from leaking into the wrong conversation.
        client.discardColdStartBuffer()

        // We intended to resume a specific thread but session/load failed and a new
        // session was created. Update the existing thread's session ID instead of
        // creating a duplicate. This handles agents (e.g. copilot) that advertise
        // loadSession but don't actually persist sessions across restarts.
        if let intendedThreadId,
           let idx = threadsByAgent[agentId]?.firstIndex(where: { $0.id == intendedThreadId }) {
            // Update CoreData entity
            threadRepository.updateThreadSessionId(oldThreadId: intendedThreadId, newThreadId: newSessionId)
            // Update in-memory model
            var updated = threadsByAgent[agentId]![idx]
            updated = ConversationThread(
                id: newSessionId,
                agentId: updated.agentId,
                title: updated.title,
                createdAt: updated.createdAt,
                lastActivity: Date(),
                isDefault: updated.isDefault
            )
            threadsByAgent[agentId]![idx] = updated
            // Migrate conversation to new session ID
            if let conv = conversations.removeValue(forKey: intendedThreadId) {
                conversations[newSessionId] = Conversation(
                    agentId: conv.agentId,
                    threadId: newSessionId,
                    messages: conv.messages,
                    unreadCount: conv.unreadCount
                )
            } else {
                conversations[newSessionId] = Conversation(agentId: agentId, threadId: newSessionId)
            }
            activeThreadIds[agentId] = newSessionId
            // If the conversation has messages, the next prompt should include
            // conversation history so the AI has context from the previous session.
            if let conv = conversations[newSessionId], !conv.messages.isEmpty {
                client.needsContextInjection = true
            }
            Logger.connection.debug("AgentManager: Remapped thread \(intendedThreadId) → \(newSessionId) for agent \(agentId) (session/load failed)")
            return
        }

        // No intended thread — genuinely new thread (e.g. createNewThread or first connect)
        // Guard against duplicates: if a thread with this session ID already exists
        // (e.g. from a race with the agent observer re-loading CoreData), just activate it.
        if threadsByAgent[agentId]?.contains(where: { $0.id == newSessionId }) == true {
            activeThreadIds[agentId] = newSessionId
            if conversations[newSessionId] == nil {
                conversations[newSessionId] = Conversation(agentId: agentId, threadId: newSessionId)
            }
            Logger.connection.debug("AgentManager: Thread \(newSessionId) already exists for agent \(agentId), activated")
            return
        }
        let thread = threadRepository.createThread(agentId: agentId, threadId: newSessionId)
        let threadModel = thread.toModel()
        activeThreadIds[agentId] = newSessionId
        threadsByAgent[agentId, default: []].insert(threadModel, at: 0)
        conversations[newSessionId] = Conversation(agentId: agentId, threadId: newSessionId)

        Logger.connection.debug("AgentManager: Created new thread \(newSessionId) for agent \(agentId)")
    }

    /// Update agent's session information
    func updateAgentSessionInfo(agentId: String, sessionId: String?, supportsLoadSession: Bool) {
        repository.updateSessionInfo(agentId: agentId, sessionId: sessionId, supportsLoad: supportsLoadSession)
        Logger.connection.debug("AgentManager: Updated session info for \(agentId): sessionId=\(sessionId ?? "nil"), supportsLoad=\(supportsLoadSession)")
    }

    /// Persist a newly-learned bridge identity for an agent that had no stored bridgeAgentId.
    /// Called once per agent lifetime on first connect after the identity feature was deployed.
    private func persistBridgeIdentity(agentId: String, bridgeAgentId: String, cwd: String) {
        guard let entity = repository.getAgentEntity(agentId: agentId) else { return }
        entity.bridgeAgentId = bridgeAgentId
        entity.cwd = cwd
        repository.updateAgent(entity)
        // Update in-memory model so UI and retry logic reflect the new bridgeAgentId.
        if let idx = agents.firstIndex(where: { $0.id == agentId }) {
            agents[idx].bridgeAgentId = bridgeAgentId
        }
        Logger.connection.debug("AgentManager: Learned bridge identity for \(agentId): bridgeAgentId=\(bridgeAgentId), cwd=\(cwd)")
    }

    /// Start a new thread for an agent (replaces "Clear Session").
    /// Disconnects the current session, reconnects fresh, and creates a new thread.
    func clearSession(for agentId: String) async {
        // Delete all threads and their conversations for this agent
        if let threads = threadsByAgent[agentId] {
            for thread in threads {
                conversations.removeValue(forKey: thread.id)
            }
        }
        threadsByAgent[agentId] = []
        threadRepository.deleteAllThreads(agentId: agentId)
        activeThreadIds.removeValue(forKey: agentId)
        repository.clearSessionInfo(agentId: agentId)

        if let client = await clientCache.removeClient(for: agentId) {
            await client.disconnect()
        }

        Logger.connection.debug("AgentManager: Cleared session for \(agentId), starting new thread")

        // Reconnect immediately to start a fresh session so Aptove Router injects
        // MEMORY.md at session/new time before the user sends their first message.
        _ = await connectAgent(agentId: agentId)
    }

    // MARK: - Thread Management

    /// Create a new thread for an agent. Disconnects current session and starts fresh.
    @discardableResult
    func createNewThread(for agentId: String) async -> ConversationThread? {
        // Remember the previous thread so we can detect when the agent
        // returns the same session ID (doesn't truly support multiple threads).
        let previousThreadId = activeThreadIds[agentId]

        // Claim the connecting slot immediately — before any await — so that
        // ChatViewModel pre-warm (triggered by the @Published change below)
        // cannot race us and grab connectingAgents first.
        connectingAgents.insert(agentId)

        // Disconnect current client so session/new is called on reconnect
        activeThreadIds.removeValue(forKey: agentId)
        if let client = await clientCache.removeClient(for: agentId) {
            await client.disconnect()
        }

        // Release the slot so our own connectAgent can re-acquire it.
        // No suspension point between remove and connectAgent, so no race.
        connectingAgents.remove(agentId)

        // Reconnect — with no activeThreadId, connectAgent calls session/new
        let success = await connectAgent(agentId: agentId)
        guard success, let newThreadId = activeThreadIds[agentId] else {
            Logger.connection.error("AgentManager: Failed to create new thread for \(agentId)")
            return nil
        }

        // If the agent returned the same session ID, it doesn't truly support
        // multiple threads — treat as failure so callers can show an alert.
        if newThreadId == previousThreadId {
            Logger.connection.debug("AgentManager: Agent returned same session \(newThreadId) — does not support multiple threads")
            return nil
        }

        Logger.connection.debug("AgentManager: Created new thread \(newThreadId) for \(agentId)")
        return threadsByAgent[agentId]?.first { $0.id == newThreadId }
    }

    /// Switch the active thread for an agent. Reconnects the ACP client to that session.
    func switchThread(to threadId: String, for agentId: String) async {
        guard threadsByAgent[agentId]?.contains(where: { $0.id == threadId }) == true else {
            Logger.connection.error("AgentManager: Thread \(threadId) not found for agent \(agentId)")
            return
        }

        guard activeThreadIds[agentId] != threadId else { return }

        // Disconnect BEFORE updating activeThreadIds so that any ChatView prewarmClient
        // triggered by the @Published change finds no cached client and creates a fresh one
        // with the correct session ID.
        if let client = await clientCache.removeClient(for: agentId) {
            await client.disconnect()
        }
        activeThreadIds[agentId] = threadId

        Logger.connection.debug("AgentManager: Switched to thread \(threadId) for agent \(agentId)")
    }

    /// Delete a thread for an agent. Removes messages, CoreData entity, and in-memory state.
    func deleteThread(threadId: String, for agentId: String) async {
        // If deleting the active thread, switch to another or clear
        if activeThreadIds[agentId] == threadId {
            let remaining = threadsByAgent[agentId]?.filter { $0.id != threadId } ?? []
            if let next = remaining.first {
                await switchThread(to: next.id, for: agentId)
            } else {
                activeThreadIds.removeValue(forKey: agentId)
                if let client = await clientCache.removeClient(for: agentId) {
                    await client.disconnect()
                }
            }
        }

        // Try to delete on agent side (best-effort)
        if let client = await clientCache.getClient(for: agentId) {
            try? await client.deleteSession(sessionId: threadId)
        }

        // Remove locally
        conversations.removeValue(forKey: threadId)
        threadsByAgent[agentId]?.removeAll { $0.id == threadId }
        threadRepository.deleteThread(threadId: threadId)

        Logger.connection.debug("AgentManager: Deleted thread \(threadId) for agent \(agentId)")
    }

    /// Rename a thread title locally and on the agent (best-effort).
    func renameThread(threadId: String, title: String, for agentId: String) async {
        threadRepository.updateThreadTitle(threadId: threadId, title: title)
        if let idx = threadsByAgent[agentId]?.firstIndex(where: { $0.id == threadId }) {
            threadsByAgent[agentId]?[idx].title = title
        }
        // Best-effort: update title on agent side
        if let client = await clientCache.getClient(for: agentId) {
            try? await client.setThreadTitle(threadId: threadId, title: title)
        }
    }

    /// Connect to an agent by trying all its transport endpoints in priority order.
    /// Updates connection status and active endpoint state.
    /// - Returns: `true` if any endpoint connected successfully.
    @discardableResult
    func connectAgent(agentId: String) async -> Bool {
        // Guard against concurrent connection attempts for the same agent.
        // Because AgentManager is @MainActor, this Set is accessed serially between
        // suspension points, so no additional locking is needed.
        guard !connectingAgents.contains(agentId) else {
            Logger.connection.debug("AgentManager.connectAgent: Already connecting to \(agentId), skipping duplicate")
            return false
        }
        connectingAgents.insert(agentId)
        defer { connectingAgents.remove(agentId) }

        // If a live client is already connected, skip the reconnect.
        if let existingClient = await clientCache.getClient(for: agentId),
           case .connected = existingClient.connectionState {
            Logger.connection.debug("AgentManager.connectAgent: Agent \(agentId) already connected, skipping")
            return true
        }

        guard let entity = repository.getAgentEntity(agentId: agentId) else {
            Logger.connection.error("AgentManager.connectAgent: Agent not found: \(agentId)")
            return false
        }

        var endpoints = entity.sortedEndpoints
        // Move preferred transport to the front
        if let preferred = entity.preferredTransport,
           let preferredIdx = endpoints.firstIndex(where: { $0.transport == preferred }) {
            let preferredEndpoint = endpoints.remove(at: preferredIdx)
            endpoints.insert(preferredEndpoint, at: 0)
        }

        // Fallback to the legacy single-URL config if no endpoints are registered
        if endpoints.isEmpty {
            return await connectAgentLegacy(agentId: agentId)
        }

        repository.updateConnectionStatus(agentId: agentId, status: .reconnecting)

        var anyEndpointReceivedAgentError = false
        for endpoint in endpoints {
            guard let endpointId = endpoint.endpointId, let url = endpoint.url else { continue }
            if invalidCredentialEndpoints.contains(endpointId) {
                Logger.connection.debug("AgentManager.connectAgent: Skipping \(endpoint.transport ?? "?") — credentials invalid, re-pair required")
                continue
            }
            Logger.connection.debug("AgentManager.connectAgent: Trying endpoint \(endpoint.transport ?? "?") @ \(url)")

            // Build ConnectionConfig from Keychain credentials for this endpoint (off main thread).
            // Retry once on transient Keychain failure (device locked, Keychain busy) to avoid
            // connecting without a token and triggering a 401 that marks the endpoint invalid.
            var credentials: TransportCredentials?
            do {
                credentials = try await TransportCredentialManager.retrieveAsync(for: endpointId)
            } catch {
                Logger.connection.warning("AgentManager.connectAgent: Keychain read failed for \(endpoint.transport ?? "?"), retrying once: \(error)")
                try? await Task.sleep(nanoseconds: 200_000_000) // 200ms
                do {
                    credentials = try await TransportCredentialManager.retrieveAsync(for: endpointId)
                } catch {
                    Logger.connection.error("AgentManager.connectAgent: Keychain read failed twice for \(endpoint.transport ?? "?"), skipping endpoint: \(error)")
                    continue
                }
            }
            let config = ConnectionConfig(
                url: url,
                clientId: credentials?.clientId,
                clientSecret: credentials?.clientSecret,
                authToken: credentials?.authToken,
                certFingerprint: credentials?.certFingerprint,
                cwd: entity.cwd,
                pushRelayUrl: credentials?.pushRelayUrl
            )

            // Swap client for this endpoint's config — explicitly disconnect the old one
            // so its WebSocket close doesn't fire onUnexpectedDisconnect and trigger a
            // spurious reconnect loop alongside the one we're already running.
            if let old = await clientCache.removeClient(for: agentId) {
                await old.disconnect()
            }
            let existingSessionId = activeThreadIds[agentId]
            let versionMode = agents.first(where: { $0.id == agentId })?.acpVersionMode ?? .auto
            let client = ACPClientWrapper(config: config, agentId: agentId, expectedBridgeAgentId: entity.bridgeAgentId, versionMode: versionMode)

            // Trigger multi-transport reconnect when the WebSocket closes unexpectedly.
            client.onUnexpectedDisconnect = { [weak self] in
                guard let self else { return }
                Task { @MainActor in
                    Logger.connection.debug("AgentManager: Transport closed unexpectedly for \(agentId) — retrying all transports")
                    // Clear AI spawn error on disconnect — if bridge is still up with a bad command,
                    // the next connectAgent() will receive bridge/agentError and restore it.
                    // If bridge is truly down, the error stays nil → shows gray.
                    self.setAgentCommandError(agentId: agentId, error: nil)
                    _ = await self.connectAgent(agentId: agentId)
                }
            }

            // Learn bridge identity for agents paired before the bridgeAgentId feature.
            // Persists bridgeAgentId and cwd so future connections can validate identity.
            client.onLearnBridgeIdentity = { [weak self] bridgeAgentId, bridgeCwd in
                guard let self else { return }
                self.persistBridgeIdentity(agentId: agentId, bridgeAgentId: bridgeAgentId, cwd: bridgeCwd)
            }

            // Sync agent name: if the iOS app has a local rename not yet sent to the bridge,
            // push it now. Otherwise, let the bridge's configured name win.
            client.onAgentNameReceived = { [weak self, weak client] bridgeName in
                guard let self else { return }
                let localName = self.agents.first(where: { $0.id == agentId })?.name ?? ""
                if !localName.isEmpty && localName != bridgeName {
                    // Local rename not yet synced — push it to bridge.
                    Task { await client?.setAgentName(localName) }
                } else {
                    // Bridge name is authoritative — update local to match.
                    Task { @MainActor in self.renameAgentLocalOnly(agentId: agentId, newName: bridgeName) }
                }
            }

            // Propagate AI spawn errors to the agent model so the UI shows the orange indicator.
            client.onAgentError = { [weak self] errorMsg in
                guard let self else { return }
                Task { @MainActor in
                    self.setAgentCommandError(agentId: agentId, error: errorMsg)
                }
            }

            // Track the current agent command for display in the Configuration view.
            client.onAgentCommandReceived = { [weak self] cmd in
                guard let self else { return }
                Task { @MainActor in
                    if let idx = self.agents.firstIndex(where: { $0.id == agentId }) {
                        self.agents[idx].agentCommand = cmd
                    }
                }
            }

            // Track the working directory for display in the Configuration view.
            client.onCwdReceived = { [weak self] cwd in
                guard let self else { return }
                Task { @MainActor in
                    if let idx = self.agents.firstIndex(where: { $0.id == agentId }) {
                        self.agents[idx].agentCwd = cwd
                    }
                }
            }

            client.onColdStartReplayComplete = { [weak self, weak client] text, messageCount in
                guard let self else { return }
                Task { @MainActor in
                    // Skip voice correction protocol responses — these are machine-readable JSON
                    // returned by the LLM for speech enhancement and must never show in chat.
                    // Suppress if any part of the buffer looks like a voice correction response.
                    // Simple substring check handles single JSON, concatenated JSONs, and mixed
                    // buffers (voice correction + prose) where JSON parsing would fail.
                    if text.contains("\"corrected_text\":") ||
                       text.contains("\"voice_correction_response\":") {
                        client?.pendingBufferedResponse = nil
                        return
                    }

                    // Skip if the conversation already has this text as the last agent
                    // message — this is a reconnect replaying already-read content, not
                    // a genuinely new response. Without this guard, every auto-reconnect
                    // re-increments the unread badge for messages the user already saw.
                    if let threadId = self.activeThreadIds[agentId],
                       let lastAgent = self.conversations[threadId]?.messages.last(where: { $0.sender == .agent }),
                       lastAgent.text == text {
                        client?.pendingBufferedResponse = nil
                        return
                    }

                    let preview = Message(text: text, sender: .agent, status: .sent, type: .text)
                    // Persist to CoreData so preview survives app restart
                    if let threadId = self.activeThreadIds[agentId],
                       let entity = self.repository.getAgentEntity(agentId: agentId),
                       let threadEntity = self.threadRepository.fetchThreadEntity(threadId: threadId) {
                        let existing = self.conversations[threadId]?.messages ?? []
                        self.messageRepository.saveMessages(existing + [preview], agentId: agentId, threadId: threadId, agent: entity, threadEntity: threadEntity)
                    }
                    // Update in-memory conversation for immediate AgentListView update
                    if let threadId = self.activeThreadIds[agentId] {
                        self.conversations[threadId]?.messages.append(preview)
                    }
                    // If the user is in this chat (app was backgrounded while in chat),
                    // mark where new messages begin so ChatView renders a separator.
                    if self.activeChatAgentId == agentId && self.newMessageStartIds[agentId] == nil {
                        self.newMessageStartIds[agentId] = preview.id
                    }
                    // Clear pendingBufferedResponse so ChatViewModel doesn't double-add it
                    client?.pendingBufferedResponse = nil
                    // Increment unread badge by the number of distinct agent messages
                    // (no-op if ChatView for this agent is currently open)
                    self.incrementUnreadCount(agentId: agentId, by: messageCount)
                }
            }

            await clientCache.setClient(client, for: agentId)
            await client.connect(existingSessionId: existingSessionId)

            if client.receivedAgentError != nil {
                anyEndpointReceivedAgentError = true
            }

            // If the bridge rejected us due to identity mismatch, back off for 5 minutes
            // so the retry loop doesn't repeatedly reconnect and immediately disconnect.
            if case .error(let msg) = client.connectionState, msg.hasPrefix("wrongBridge:") {
                repository.updateConnectionStatus(agentId: agentId, status: .disconnected)
                retryNotBefore[agentId] = Date().addingTimeInterval(300)
                bridgeMismatchWarnings[agentId] = client.connectionMessage
                return false
            }

            // If the bridge rejected us with 401 (stale token), stop retrying this endpoint
            // for 24 hours. The only recovery is a fresh QR scan to re-pair.
            if case .error(let msg) = client.connectionState, msg.hasPrefix("unauthorized:") {
                Logger.connection.error("AgentManager.connectAgent: 401 on endpoint \(endpoint.transport ?? "?") — backing off 24h")
                repository.updateConnectionStatus(agentId: agentId, status: .disconnected)
                invalidCredentialEndpoints.insert(endpointId)
                // Skip remaining endpoints — they all share the same token for this bridge
                break
            }

            if case .connected = client.connectionState {
                repository.updateEndpointStatus(endpointId: endpointId, isActive: true)
                repository.updateConnectionStatus(agentId: agentId, status: .connected)
                handlePostConnect(agentId: agentId, client: client)
                // Remember the working transport so next reconnect tries it first,
                // skipping endpoints that are currently unreachable.
                if entity.preferredTransport != endpoint.transport {
                    setPreferredTransport(agentId: agentId, transport: endpoint.transport)
                }
                Logger.connection.debug("AgentManager.connectAgent: Connected via \(endpoint.transport ?? "?")")
                // Clear backoff state so the retry loop picks this agent up immediately if it disconnects again
                retryFailureCounts[agentId] = 0
                retryNotBefore.removeValue(forKey: agentId)
                bridgeMismatchWarnings.removeValue(forKey: agentId)
                // AI is now running — clear any prior spawn error
                setAgentCommandError(agentId: agentId, error: nil)
                let agentIdCapture = agentId
                Task { [weak self] in
                    guard let self else { return }
                    guard let client = await self.clientCache.getClient(for: agentIdCapture) else { return }
                    guard let authResult = try? await client.checkAuthStatus() else { return }
                    await MainActor.run {
                        if let idx = self.agents.firstIndex(where: { $0.id == agentIdCapture }) {
                            self.agents[idx].isAuthenticated = authResult.authenticated
                            self.agents[idx].authMessage = authResult.message
                        }
                    }
                }
                return true
            } else {
                repository.updateEndpointStatus(endpointId: endpointId, isActive: false)
                Logger.connection.debug("AgentManager.connectAgent: Endpoint \(endpoint.transport ?? "?") failed")
            }
        }

        repository.updateConnectionStatus(agentId: agentId, status: .disconnected)
        Logger.connection.error("AgentManager.connectAgent: All endpoints failed for \(agentId)")
        // If the bridge was completely unreachable (no bridge/agentError received this attempt),
        // clear the AI spawn error — "Transport disconnected" (gray) is more accurate than "AI offline".
        // If bridge/agentError WAS received, keep orange so it persists during the retry backoff.
        if !anyEndpointReceivedAgentError {
            setAgentCommandError(agentId: agentId, error: nil)
        }
        return false
    }

    /// Disconnect the active client for an agent and mark it as disconnected.
    /// Does NOT attempt reconnect — call `connectAgent` afterwards if needed.
    func disconnectAgent(agentId: String) async {
        if let client = await clientCache.removeClient(for: agentId) {
            await client.disconnect()
        }
        repository.updateConnectionStatus(agentId: agentId, status: .disconnected)
    }

    /// Disconnect all currently connected agents.
    ///
    /// Called when the app enters background so the bridge detects the closed
    /// WebSocket and sends a push notification. `disconnect()` cancels the
    /// transport observer first, so no spurious auto-reconnect fires.
    func disconnectAll() async {
        let connectedIds = agents
            .filter { $0.status == .connected || $0.status == .reconnecting }
            .map { $0.id }
        Logger.connection.debug("AgentManager: disconnecting \(connectedIds.count) agent(s) for background")
        for agentId in connectedIds {
            await disconnectAgent(agentId: agentId)
        }
    }

    /// Legacy single-URL connection (for agents without transport endpoints).
    private func connectAgentLegacy(agentId: String) async -> Bool {
        guard let client = await getConnectedClient(for: agentId) else { return false }
        if case .connected = client.connectionState { return true }
        return false
    }

    /// Returns transport endpoints for an agent, sorted by priority.
    func transportEndpoints(for agentId: String) -> [TransportEndpointEntity] {
        return repository.getAgentEntity(agentId: agentId)?.sortedEndpoints ?? []
    }

    /// Returns the name of the currently active transport for an agent, if any.
    func activeTransport(for agentId: String) -> String? {
        return repository.getAgentEntity(agentId: agentId)?
            .sortedEndpoints
            .first(where: { $0.isActive })?
            .transport
    }

    /// Set the user's preferred transport for an agent.
    /// Returns the preferred transport name for an agent, or the first endpoint's transport.
    /// Used when agentCommandError is set — the transport was reachable but isActive is never
    /// set because ACP handshake never completes when the AI process fails to spawn.
    func firstTransportName(for agentId: String) -> String? {
        guard let entity = repository.getAgentEntity(agentId: agentId) else { return nil }
        if let preferred = entity.preferredTransport { return preferred }
        return entity.sortedEndpoints.first?.transport
    }

    func setPreferredTransport(agentId: String, transport: String?) {
        guard let entity = repository.getAgentEntity(agentId: agentId) else { return }
        entity.preferredTransport = transport
        repository.updateAgent(entity)
    }

    /// Set the ACP protocol version mode for an agent.
    /// The change takes effect on the next connection attempt.
    func setVersionMode(agentId: String, mode: ACPVersionMode) {
        guard let entity = repository.getAgentEntity(agentId: agentId) else { return }
        entity.acpVersionMode = mode.rawValue
        repository.updateAgent(entity)
    }

    /// Set or clear the AI agent spawn error on an agent.
    /// Pass nil to clear (AI is now running); pass a message to set the orange warning.
    func setAgentCommandError(agentId: String, error: String?) {
        if let idx = agents.firstIndex(where: { $0.id == agentId }) {
            agents[idx].agentCommandError = error
        }
        if error != nil {
            startBridgeHealthMonitor(for: agentId)
        } else {
            stopBridgeHealthMonitor(for: agentId)
        }
    }

    private func startBridgeHealthMonitor(for agentId: String) {
        bridgeHealthMonitorTasks[agentId]?.cancel()
        bridgeHealthMonitorTasks[agentId] = Task { [weak self] in
            await self?.runBridgeHealthMonitor(agentId: agentId)
        }
    }

    private func stopBridgeHealthMonitor(for agentId: String) {
        bridgeHealthMonitorTasks[agentId]?.cancel()
        bridgeHealthMonitorTasks.removeValue(forKey: agentId)
    }

    /// Opens a persistent `bridge/ping` WebSocket alongside the main ACP connection.
    /// When Aptove Router stops, this connection drops immediately, clearing the orange
    /// "AI offline" indicator without waiting for the full retry backoff (up to 5 min).
    private func runBridgeHealthMonitor(agentId: String) async {
        guard let entity = repository.getAgentEntity(agentId: agentId) else { return }

        // Pick the highest-priority endpoint (same ordering as connectAgent)
        var endpoints = entity.sortedEndpoints
        if let preferred = entity.preferredTransport,
           let preferredIdx = endpoints.firstIndex(where: { $0.transport == preferred }) {
            let preferredEndpoint = endpoints.remove(at: preferredIdx)
            endpoints.insert(preferredEndpoint, at: 0)
        }
        guard let endpoint = endpoints.first,
              let endpointId = endpoint.endpointId,
              let urlString = endpoint.url,
              let url = URL(string: urlString) else { return }

        var credentials: TransportCredentials?
        do {
            credentials = try await TransportCredentialManager.retrieveAsync(for: endpointId)
        } catch {
            Logger.connection.warning("runBridgeHealthMonitor: Keychain read failed for \(endpointId): \(error)")
        }

        // Build URLSession with the same auth headers as ACPClientWrapper
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = TimeInterval.infinity
        configuration.timeoutIntervalForResource = TimeInterval.infinity

        var headers: [String: String] = [:]
        if let clientId = credentials?.clientId, !clientId.isEmpty { headers["CF-Access-Client-Id"] = clientId }
        if let clientSecret = credentials?.clientSecret, !clientSecret.isEmpty { headers["CF-Access-Client-Secret"] = clientSecret }
        if let authToken = credentials?.authToken, !authToken.isEmpty { headers["X-Bridge-Token"] = authToken }
        if !headers.isEmpty { configuration.httpAdditionalHeaders = headers }

        let session = URLSession(configuration: configuration)
        let wsTask = session.webSocketTask(with: url)
        wsTask.resume()

        defer {
            wsTask.cancel(with: .normalClosure, reason: nil)
            session.invalidateAndCancel()
        }

        // Wait for bridge/identify (first message bridge always sends)
        do {
            _ = try await wsTask.receive()
        } catch {
            // Could not connect — bridge may already be down or endpoint unreachable.
            // Don't clear orange; the main retry loop will handle recovery.
            return
        }

        guard !Task.isCancelled else { return }

        // Send bridge/ping — bridge will respond with bridge/pong and keep the connection open
        do {
            try await wsTask.send(.string(#"{"jsonrpc":"2.0","method":"bridge/ping","params":{}}"#))
        } catch {
            return
        }

        // Hold connection open — bridge TCP pings (RFC 6455) keep it alive.
        // When Aptove Router stops, receive() throws immediately.
        while !Task.isCancelled {
            do {
                _ = try await wsTask.receive()
            } catch {
                break
            }
        }

        guard !Task.isCancelled else { return }

        // Bridge stopped — clear orange indicator and trigger immediate reconnect
        Logger.connection.debug("AgentManager: Health monitor detected bridge stopped for \(agentId) — clearing AI offline state")
        setAgentCommandError(agentId: agentId, error: nil)
        _ = await connectAgent(agentId: agentId)
    }

    /// Remove a transport endpoint from an agent.
    func deleteTransportEndpoint(agentId: String, endpointId: String) async {
        await TransportCredentialManager.deleteAsync(for: endpointId)
        repository.deleteTransportEndpoint(endpointId: endpointId)
    }

    func renameAgent(agentId: String, newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        repository.renameAgent(agentId: agentId, newName: trimmed)
        // Sync to bridge so it updates common.toml and push notification title.
        Task {
            if let wrapper = await clientCache.getClient(for: agentId) {
                await wrapper.setAgentName(trimmed)
            }
        }
    }

    /// Send an updated AI agent command to the bridge. The bridge persists it to
    /// common.toml, kills all running agents, and iOS reconnects with a fresh agent.
    func setAgentCommand(agentId: String, command: String) {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        Task {
            if let wrapper = await clientCache.getClient(for: agentId) {
                await wrapper.setAgentCommand(trimmed)
            }
        }
    }

    private func renameAgentLocalOnly(agentId: String, newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        repository.renameAgent(agentId: agentId, newName: trimmed)
    }

    func sortAgents() {
        agents.sort { agent1, agent2 in
            let lastActivity1 = threadsByAgent[agent1.id]?.max(by: { $0.lastActivity < $1.lastActivity })?.lastActivity ?? .distantPast
            let lastActivity2 = threadsByAgent[agent2.id]?.max(by: { $0.lastActivity < $1.lastActivity })?.lastActivity ?? .distantPast
            return lastActivity1 > lastActivity2
        }
    }

    /// Increment the unread badge count for the active thread of an agent.
    /// No-op if the user is currently viewing that thread.
    func incrementUnreadCount(agentId: String, by count: Int = 1) {
        guard let threadId = activeThreadIds[agentId] else { return }
        guard activeChatThreadId != threadId else { return }
        let current = conversations[threadId]?.unreadCount ?? 0
        conversations[threadId]?.unreadCount = current + count
        UserDefaults.standard.set(current + count, forKey: "unreadCount_\(threadId)")
        syncAppBadge()
    }

    /// Clear the unread badge count for the active thread of an agent (called when ChatView opens).
    func clearUnreadCount(agentId: String) {
        guard let threadId = activeThreadIds[agentId] else { return }
        clearUnreadCount(threadId: threadId)
    }

    /// Clear the unread badge count for a specific thread.
    func clearUnreadCount(threadId: String) {
        conversations[threadId]?.unreadCount = 0
        UserDefaults.standard.removeObject(forKey: "unreadCount_\(threadId)")
        // Note: newMessageStartIds is intentionally NOT cleared here. clearUnreadCount
        // is called from onAppear which can fire when foregrounding (before or after
        // cold-start replay sets the separator). The separator is only cleared in
        // onDisappear so it persists until the user leaves the chat.
        syncAppBadge()
    }

    /// Update the iOS app icon badge to the total unread count across all threads.
    private func syncAppBadge() {
        let total = conversations.values.reduce(0) { $0 + $1.unreadCount }
        Task {
            try? await UNUserNotificationCenter.current().setBadgeCount(total)
        }
    }

    /// Correct a voice transcript using the AI agent for the given agent.
    func correctVoiceTranscript(_ rawTranscript: String, for agentId: String, language: String) async -> String {
        guard let client = await getConnectedClient(for: agentId) else { return rawTranscript }
        return await client.correctTranscript(rawTranscript, language: language)
    }

    /// Send a memory entry to the bridge for the given agent.
    func sendMemoryEntry(_ text: String, for agentId: String) async {
        guard let client = await getConnectedClient(for: agentId) else { return }
        await client.sendMemoryEntry(text)
    }

    // MARK: - Scheduled Tasks

    /// List all scheduled tasks for the given agent.
    func listTasks(for agentId: String) async throws -> [ScheduledTask] {
        guard let client = await getConnectedClient(for: agentId) else { return [] }
        return try await client.listTasks()
    }

    /// Create a new scheduled task on the given agent.
    func createTask(name: String, prompt: String, schedule: TaskSchedule, for agentId: String) async throws -> ScheduledTask {
        guard let client = await getConnectedClient(for: agentId) else {
            throw NSError(domain: "AgentManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "Agent not connected"])
        }
        return try await client.createTask(name: name, prompt: prompt, schedule: schedule)
    }

    /// Update an existing task on the given agent.
    func updateTask(id: String, name: String? = nil, prompt: String? = nil, schedule: TaskSchedule? = nil, enabled: Bool? = nil, for agentId: String) async throws -> ScheduledTask {
        guard let client = await getConnectedClient(for: agentId) else {
            throw NSError(domain: "AgentManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "Agent not connected"])
        }
        return try await client.updateTask(id: id, name: name, prompt: prompt, schedule: schedule, enabled: enabled)
    }

    /// Delete a task on the given agent.
    func deleteTask(id: String, for agentId: String) async throws {
        guard let client = await getConnectedClient(for: agentId) else {
            throw NSError(domain: "AgentManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "Agent not connected"])
        }
        try await client.deleteTask(id: id)
    }

    // MARK: - Starred Messages

    /// Toggle the starred state of a message, updating both in-memory and CoreData.
    /// Searches across all threads for the given agent to find the message.
    func toggleMessageStar(messageId: String, agentId: String) {
        for threadId in (threadsByAgent[agentId]?.map { $0.id } ?? []) {
            if let idx = conversations[threadId]?.messages.firstIndex(where: { $0.id == messageId }) {
                let newValue = !conversations[threadId]!.messages[idx].isStarred
                conversations[threadId]!.messages[idx].isStarred = newValue
                messageRepository.setStarred(messageId: messageId, isStarred: newValue)
                return
            }
        }
    }

    /// Returns all starred messages across all agents, sorted by timestamp descending.
    func fetchStarredMessages() -> [StarredMessage] {
        messageRepository.fetchStarredMessages()
    }
}
