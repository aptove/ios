import Foundation
import ACP
import ACPHTTP
import ACPModel
import CommonCrypto
import os

/// Client implementation that collects streaming responses
@MainActor
private class AptoveClient: @preconcurrency Client, ClientSessionOperations {
    
    init() {
        Logger.connection.debug("AptoveClient initializing...")
    }
    var capabilities: ClientCapabilities {
        ClientCapabilities(terminal: true) // Enable terminal to see if agent calls us
    }
    
    var info: Implementation? {
        Implementation(name: "Aptove", version: "1.0.0")
    }
    
    // Callbacks to handle session updates
    var onUpdate: ((SessionUpdate) -> Void)?
    var onThought: ((String) -> Void)?
    var onToolCall: ((String) -> Void)?
    var onToolUpdate: ((String, String) -> Void)? // (toolCallId, content)

    // Back-reference to the wrapper for persistent callbacks
    weak var wrapper: ACPClientWrapper? {
        didSet {
            guard let w = wrapper, !pendingAvailableCommands.isEmpty else { return }
            w.cachedAvailableCommands = pendingAvailableCommands
            w.onAvailableCommandsUpdate?(pendingAvailableCommands)
        }
    }

    // Buffer for available_commands_update that arrives before wrapper is set
    var pendingAvailableCommands: [AvailableCommand] = []

    //Store pending permission requests with continuations
    var pendingPermissions: [String: CheckedContinuation<RequestPermissionResponse, Error>] = [:]
    var pendingPermissionOptions: [String: [PermissionOption]] = [:]
    var onPermissionRequest: ((String, ToolCallUpdateData, [PermissionOption]) -> Void)?
    
    // Terminal approval (not yet supported — terminalCreate auto-rejects)
    
    func onSessionUpdate(_ update: SessionUpdate) async {
        Logger.connection.debug("Session update: \(String(describing: update))")

        // Route availableCommandsUpdate through the persistent wrapper callback
        if case .availableCommandsUpdate(let u) = update {
            pendingAvailableCommands = u.availableCommands
            wrapper?.cachedAvailableCommands = u.availableCommands
            wrapper?.onAvailableCommandsUpdate?(u.availableCommands)
            return
        }

        // Log tool calls specially to debug approval flow
        if case .toolCall(let toolCallUpdate) = update {
            Logger.connection.debug("Tool call: ID=\(toolCallUpdate.toolCallId.value), title=\(toolCallUpdate.title), kind=\(String(describing: toolCallUpdate.kind)), status=\(String(describing: toolCallUpdate.status))")
        }

        onUpdate?(update)
    }
    
    func requestPermissions(
        toolCall: ToolCallUpdateData,
        permissions: [PermissionOption],
        meta: MetaField?
    ) async throws -> RequestPermissionResponse {
        Logger.connection.debug("requestPermissions: toolCallId=\(toolCall.toolCallId.value), title=\(toolCall.title ?? "nil"), options=\(permissions.count)")
        return try await withCheckedThrowingContinuation { continuation in
            let requestId = toolCall.toolCallId.value
            pendingPermissions[requestId] = continuation
            pendingPermissionOptions[requestId] = permissions
            Logger.connection.debug("Calling onPermissionRequest handler")
            onPermissionRequest?(requestId, toolCall, permissions)
        }
    }
    
    func notify(notification: SessionUpdate, meta: MetaField?) async {
        Logger.push.debug("AptoveClient.notify() onUpdate=\(self.onUpdate != nil ? "SET" : "NIL") — \(String(describing: notification).prefix(120))")
        await onSessionUpdate(notification)
    }
    
    // Terminal Operations — not yet supported on iOS; auto-reject to avoid hanging the agent.
    func terminalCreate(request: CreateTerminalRequest) async throws -> CreateTerminalResponse {
        Logger.connection.debug("terminalCreate: command=\(request.command) — auto-rejecting (unsupported)")
        throw ClientError.notImplemented("Terminal commands are not supported on iOS")
    }
    
    func terminalOutput(sessionId: SessionId, terminalId: String, meta: MetaField?) async throws -> TerminalOutputResponse {
        Logger.connection.debug("terminalOutput: terminal=\(terminalId)")
        return TerminalOutputResponse(output: "", truncated: false, exitStatus: nil)
    }
    
    func terminalRelease(sessionId: SessionId, terminalId: String, meta: MetaField?) async throws {
        Logger.connection.debug("terminalRelease: terminal=\(terminalId)")
    }
    
    // FileSystemOperations stubs - not implemented
    func fsReadTextFile(
        sessionId: SessionId,
        path: String,
        line: UInt32?,
        limit: UInt32?,
        meta: MetaField?
    ) async throws -> ReadTextFileResponse {
        throw ClientError.notImplemented("File system operations not supported")
    }
    
    func fsWriteTextFile(
        sessionId: SessionId,
        path: String,
        content: String,
        meta: MetaField?
    ) async throws -> WriteTextFileResponse {
        throw ClientError.notImplemented("File system operations not supported")
    }
}

enum ConnectionState {
    case disconnected
    case connecting
    case connected
    case error(String)
}

@MainActor
class ACPClientWrapper: ObservableObject {
    @Published var connectionState: ConnectionState = .disconnected
    @Published var connectionMessage: String = ""
    @Published var sessionWasResumed: Bool? = nil // nil = unknown, true = resumed, false = new
    
    /// Stable per-device identifier persisted in UserDefaults.
    /// Every ACPClientWrapper instance on the same device shares this ID.
    /// The bridge uses it to detect reconnects from the same device and evict
    /// the stale previous connection, preventing duplicate AI responses.
    private static let persistentDeviceId: String = {
        let key = "com.aptove.persistentDeviceId"
        if let stored = UserDefaults.standard.string(forKey: key) { return stored }
        let newId = UUID().uuidString
        UserDefaults.standard.set(newId, forKey: key)
        return newId
    }()

    /// Sent as X-Client-Id header on every connection. Stable per device so the
    /// bridge can evict stale connections on reconnect.
    let deviceClientId: String = ACPClientWrapper.persistentDeviceId

    let config: ConnectionConfig
    let agentId: String
    let connectionTimeout: TimeInterval
    let maxRetries: Int

    /// Maximum number of transparent reconnect attempts when a transport error
    /// is detected during `sendMessage()`. Set to 0 to disable auto-reconnect.
    let maxReconnectAttempts: Int

    /// The working directory to send when creating sessions.
    /// Updated from `bridge/identify` when the bridge reports its actual cwd.
    var cwd: String

    /// Called when a `bridge/identify` is received for an agent that had no stored
    /// `bridgeAgentId` (paired before the identity feature). Args: (bridgeAgentId, cwd).
    var onLearnBridgeIdentity: ((String, String) -> Void)?

    /// Called when a `bridge/identify` includes `agentName`. iOS uses this to sync the
    /// bridge's configured name to CoreData on every connection.
    var onAgentNameReceived: ((String) -> Void)?

    /// The bridgeAgentId this client expects to see from the bridge.
    /// If set, every `bridge/*` notification is validated against this value.
    /// A mismatch means the iOS app auto-connected to a different bridge at the
    /// same address — the client disconnects and shows an actionable warning.
    let expectedBridgeAgentId: String?

    /// The agent's self-reported name (from InitializeResponse)
    private(set) var connectedAgentName: String?

    /// Set when `bridge/agentError` is received — transport is reachable but the AI
    /// agent process failed to start (e.g. bad command). Used by callers to create
    /// the agent entity with an AI-offline warning even when ACP handshake never completes.
    private(set) var receivedAgentError: String? = nil

    /// Called when `bridge/agentError` is received during an active connection.
    var onAgentError: ((String) -> Void)?

    /// The AI agent command received from `bridge/identify`. Transient — reset on reconnect.
    private(set) var receivedAgentCommand: String? = nil

    /// Called when `bridge/identify` includes `agentCommand`. iOS uses this to display
    /// the current command in the Configuration view.
    var onAgentCommandReceived: ((String) -> Void)?

    /// Called when `bridge/identify` includes `cwd`. iOS uses this to display
    /// the folder path in the Configuration view.
    var onCwdReceived: ((String) -> Void)?

    /// Whether the agent supports loading sessions
    private(set) var supportsLoadSession: Bool = false
    
    /// Get the current session ID (if connected)
    var sessionId: String? {
        currentSessionId?.value
    }

    let versionMode: ACPVersionMode

    private var rawProto: ACPProtocol?
    private var transport: (any Transport)?
    private var currentSessionId: SessionId?
    private var client: AptoveClient?
    private var negotiatedVersion: ProtocolVersion = .current
    private var agentCapabilitiesV1: AgentCapabilities?
    private var v2PromptContinuation: AsyncStream<V2SessionUpdate>.Continuation?
    
    // Store for collecting agent responses
    private var currentResponse: String = ""
    
    nonisolated init(config: ConnectionConfig, agentId: String, expectedBridgeAgentId: String? = nil, versionMode: ACPVersionMode = .auto, connectionTimeout: TimeInterval = 300, maxRetries: Int = 3, maxReconnectAttempts: Int = 1) {
        Logger.connection.debug("ACPClientWrapper: Initializing for agent \(agentId), URL: \(config.websocketURL), timeout: \(connectionTimeout)s, retries: \(maxRetries)")
        self.config = config
        self.agentId = agentId
        self.expectedBridgeAgentId = expectedBridgeAgentId
        self.versionMode = versionMode
        self.connectionTimeout = connectionTimeout
        self.maxRetries = maxRetries
        self.maxReconnectAttempts = maxReconnectAttempts
        self.cwd = config.cwd
        let cwdSnapshot = self.cwd
        Logger.connection.debug("ACPClientWrapper: Init complete (cwd: \(cwdSnapshot), versionMode: \(versionMode.rawValue))")
    }
    
    func connect() async {
        await connect(existingSessionId: nil)
    }
    
    func connect(existingSessionId: String?) async {
        // An intentional disconnect is over — allow sendMessage() to reconnect again.
        isIntentionallyDisconnecting = false
        Logger.connection.debug("ACPClientWrapper.connect(): Starting connection flow...")
        if let sessionId = existingSessionId {
            Logger.connection.debug("ACPClientWrapper.connect(): Will try to load session: \(sessionId)")
        }
        connectionState = .connecting
        connectionMessage = "Connecting to agent..."
        
        var lastError: Error?
        
        for attempt in 1...maxRetries {
            Logger.connection.debug("ACPClientWrapper.connect(): Attempt \(attempt)/\(self.maxRetries)")
            // Clear any pending approval from the PREVIOUS connection before starting this
            // attempt. Any session/request_permission that arrives during THIS connection will
            // set pendingToolApprovalRequest and must survive until setupToolApprovalHandlerSync
            // can replay it. Moving the clear here (instead of after connect success) prevents
            // the race where a permission request arriving just after handshake was wiped.
            Logger.connection.debug("ACPClientWrapper.connect(): Clearing pendingToolApprovalRequest (was \(self.pendingToolApprovalRequest != nil ? "set" : "nil"))")
            self.pendingToolApprovalRequest = nil
            var attemptTransport: WebSocketTransport? = nil
            do {
                if attempt > 1 {
                    connectionMessage = "Retrying connection (\(attempt)/\(maxRetries))..."
                    Logger.connection.debug("ACPClientWrapper.connect(): Waiting 2s before retry...")
                    // Wait a bit before retrying
                    try await Task.sleep(nanoseconds: 2_000_000_000) // 2 seconds
                }
                
                Logger.connection.debug("ACPClientWrapper.connect(): Validating URL...")
                guard let url = URL(string: config.websocketURL) else {
                    Logger.connection.error("ACPClientWrapper.connect(): Invalid URL: \(self.config.websocketURL)")
                    connectionState = .error("Invalid URL")
                    return
                }
                Logger.connection.debug("ACPClientWrapper.connect(): URL valid: \(url)")
                
                // Create URLSession with optional CF-Access headers
                Logger.connection.debug("ACPClientWrapper.connect(): Configuring URLSession...")
                let configuration = URLSessionConfiguration.default
                // Don't set timeouts for WebSocket connections - they need to stay open indefinitely
                // Only use connectionTimeout for the initial connection attempt
                configuration.timeoutIntervalForRequest = TimeInterval.infinity
                configuration.timeoutIntervalForResource = TimeInterval.infinity
                
                var headers: [String: String] = [:]
                
                // Only add CF-Access headers if credentials are provided
                if let clientId = config.clientId, !clientId.isEmpty {
                    Logger.connection.debug("ACPClientWrapper.connect(): Adding CF-Access-Client-Id header")
                    headers["CF-Access-Client-Id"] = clientId
                }
                
                if let clientSecret = config.clientSecret, !clientSecret.isEmpty {
                    Logger.connection.debug("ACPClientWrapper.connect(): Adding CF-Access-Client-Secret header")
                    headers["CF-Access-Client-Secret"] = clientSecret
                }
                
                // Add bridge auth token if provided
                if let authToken = config.authToken, !authToken.isEmpty {
                    Logger.connection.debug("ACPClientWrapper.connect(): Adding X-Bridge-Token header")
                    headers["X-Bridge-Token"] = authToken
                }

                // Add client ID for multi-device message sync
                headers["X-Client-Id"] = deviceClientId
                
                if !headers.isEmpty {
                    Logger.connection.debug("ACPClientWrapper.connect(): Setting \(headers.count) HTTP headers")
                    configuration.httpAdditionalHeaders = headers
                } else {
                    Logger.connection.debug("ACPClientWrapper.connect(): No additional headers needed")
                }
                
                // Create URLSession with optional certificate pinning delegate
                let session: URLSession
                if config.hasSelfSignedCert {
                    Logger.connection.debug("ACPClientWrapper.connect(): Creating URLSession with self-signed cert support (fingerprint: \(self.config.certFingerprint ?? "none"))")
                    let delegate = SelfSignedCertificateDelegate(expectedFingerprint: config.certFingerprint)
                    session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
                } else {
                    Logger.connection.debug("ACPClientWrapper.connect(): Creating standard URLSession...")
                    session = URLSession(configuration: configuration)
                }
                
                connectionMessage = "Establishing connection...\nThis may take a moment if authorization is required."
                
                Logger.connection.debug("ACPClientWrapper.connect(): Creating WebSocketTransport...")
                let wsTransport = WebSocketTransport(url: url, session: session)
                attemptTransport = wsTransport
                let filteredTransport = BridgeFilteringTransport(inner: wsTransport) { [weak self] notif in
                    self?.handleBridgeNotification(notif)
                }
                self.transport = wsTransport

                Logger.connection.debug("ACPClientWrapper.connect(): Creating AptoveClient...")
                // Cancel any continuations from the previous client before replacing it.
                cancelPendingClientRequests()
                let client = AptoveClient()
                client.wrapper = self
                self.client = client
                Logger.connection.debug("ACPClientWrapper.connect(): Client created")

                // If sendMessage() was interrupted by an intentional disconnect (app backgrounded),
                // restore the onUpdate handler so buffered agent messages appear in the UI when the
                // bridge replays them after session resume.
                if let pending = pendingOnUpdate {
                    Logger.push.debug("Restoring pending response handler to new AptoveClient after reconnect")
                    client.onUpdate = pending
                } else {
                    // No active sendMessage() — buffer agent message chunks from bridge replay
                    // so ChatViewModel can display them when the user opens the chat.
                    client.onUpdate = { [weak self] update in
                        guard let self, !self.coldStartBufferingSuppressed else { return }
                        if case .agentMessageChunk(let chunk) = update,
                           case .text(let textContent) = chunk.content {
                            if self.pendingBufferedResponse == nil {
                                self.pendingBufferedResponse = ""
                            }
                            self.pendingBufferedResponse?.append(textContent.text)
                            // Track distinct agent responses by messageId
                            if let msgId = chunk.messageId?.rawValue {
                                self.coldStartMessageIds.insert(msgId)
                            }
                            Logger.push.debug("Buffered agent chunk (cold-start): \(textContent.text)")
                        }
                        // Debounce: after every update, reset the timer. When no more updates
                        // arrive for 150ms, all replayed messages have been processed.
                        self.coldStartDebounceTask?.cancel()
                        self.coldStartDebounceTask = Task { @MainActor [weak self] in
                            try? await Task.sleep(nanoseconds: 150_000_000)
                            guard let self, !Task.isCancelled else { return }
                            guard let buffered = self.pendingBufferedResponse, !buffered.isEmpty else { return }
                            let messageCount = max(self.coldStartMessageIds.count, 1)
                            Logger.push.debug("Cold-start debounce fired: \(buffered.count) chars, \(messageCount) message(s) — calling onColdStartReplayComplete")
                            self.onColdStartReplayComplete?(buffered, messageCount)
                            self.coldStartMessageIds.removeAll()
                            self.coldStartDebounceTask = nil
                        }
                    }
                }

                // Set up permission request handler
                Logger.connection.debug("ACPClientWrapper.connect(): Setting up permission request handler...")
                client.onPermissionRequest = { [weak self] requestId, toolCall, permissions in
                    Logger.connection.debug("Permission request received in handler: \(requestId), onToolApprovalRequest=\(self?.onToolApprovalRequest != nil ? "SET" : "NIL")")
                    Task { @MainActor in
                        guard let self = self else { return }

                        // Extract command from toolCall
                        var command: String?
                        if case .object(let dict) = toolCall.rawInput,
                           case .string(let cmd) = dict["command"] {
                            command = cmd
                        }

                        let title = toolCall.title ?? "Tool Approval Required"
                        Logger.connection.debug("Permission request: \(title), options: \(permissions.count)")
                        // Store for replay in case no ChatView is currently open.
                        // Cleared by ChatViewModel when it handles the request, or on the next reconnect.
                        self.pendingToolApprovalRequest = (requestId: requestId, title: title, command: command, permissions: permissions)
                        self.onToolApprovalRequest?(requestId, title, command, permissions)
                    }
                }

                // Pass the connectionTimeout to ensure Protocol layer respects our extended timeout
                Logger.connection.debug("ACPClientWrapper.connect(): Creating ACPProtocol...")
                let proto = ACPProtocol(transport: filteredTransport, defaultTimeoutSeconds: connectionTimeout)
                Logger.connection.debug("ACPClientWrapper.connect(): ACPProtocol created")

                // Connect and initialize with a short deadline so a silent bridge
                // (connected but not responding) fails fast and triggers a retry.
                // Always close the transport on failure so the bridge releases the connection slot.
                let initializeTimeout: TimeInterval = 30
                connectionMessage = "Initializing agent..."
                Logger.connection.debug("ACPClientWrapper.connect(): Starting protocol (timeout: \(Int(initializeTimeout))s)...")
                let agentInfo = try await withThrowingTaskGroup(of: Implementation?.self) { group in
                    group.addTask {
                        try await proto.start()
                        return try await self.performNegotiatedConnect(
                            proto: proto, client: client, existingSessionId: existingSessionId)
                    }
                    group.addTask {
                        try await Task.sleep(nanoseconds: UInt64(initializeTimeout * 1_000_000_000))
                        throw URLError(.timedOut)
                    }
                    let result = try await group.next()!
                    group.cancelAll()
                    return result
                }
                Logger.connection.debug("ACPClientWrapper.connect(): Connected (protocol v\(self.negotiatedVersion))!")

                // Store the agent's self-reported name from the InitializeResponse
                self.connectedAgentName = agentInfo?.name
                if let name = self.connectedAgentName {
                    Logger.connection.debug("ACPClientWrapper.connect(): Agent name: \(name)")
                }

                    self.rawProto = proto
                    connectionMessage = "Connected successfully!"
                    connectionState = .connected
                    Logger.connection.debug("ACPClientWrapper.connect(): Connection flow complete!")
                    // pendingToolApprovalRequest is intentionally NOT cleared here — it was
                    // already cleared at the top of this attempt. Any permission request that
                    // arrived during THIS connection (e.g. on session resume) must survive so
                    // setupToolApprovalHandlerSync can replay it when the chat view opens.
                    self.onReconnect?()

                    // Watch for unexpected transport close (network loss, bridge restart, etc.)
                    // Cancelled in disconnect() so intentional closes don't fire this callback.
                    guard let capturedTransport = transport else { break }
                    transportObserverTask?.cancel()
                    transportObserverTask = Task { [weak self] in
                        for await state in capturedTransport.state {
                            guard let self else { return }
                            if state == .closed {
                                if case .connected = self.connectionState {
                                    Logger.connection.debug("ACPClientWrapper: Transport closed unexpectedly — signalling disconnect")
                                    self.connectionState = .disconnected
                                    self.onUnexpectedDisconnect?()
                                }
                                return
                            }
                        }
                    }

                    return
            } catch {
                    // Close the transport explicitly so the bridge releases the connection slot.
                    // Without this, timed-out or failed WebSocketTasks linger on the server,
                    // eventually exhausting the bridge's concurrent connection limit.
                    Logger.connection.debug("ACPClientWrapper.connect(): Closing transport after failed attempt \(attempt)")
                    await attemptTransport?.close()
                    self.transport = nil

                    lastError = error
                    Logger.connection.error("Connection attempt \(attempt) failed: \(error) (\(type(of: error)))")

                    // 401 Unauthorized means the stored auth token is stale — no point retrying.
                    // Signal this specifically so AgentManager can mark the endpoint invalid.
                    let errStr = "\(error)"
                    if errStr.contains("401") || errStr.lowercased().contains("unauthorized") {
                        Logger.connection.error("ACPClientWrapper.connect(): 401 Unauthorized — stopping retries, credentials invalid")
                        connectionState = .error("unauthorized: \(error.localizedDescription)")
                        return
                    }
            }
        }
        
        // All retries failed
        Logger.connection.error("ACPClientWrapper.connect(): All \(self.maxRetries) attempts failed")
        let errorMessage = lastError?.localizedDescription ?? "Connection failed"
        connectionMessage = ""
        connectionState = .error("Failed after \(maxRetries) attempts: \(errorMessage)")
    }
    
    func disconnect() async {
        coldStartDebounceTask?.cancel()
        coldStartDebounceTask = nil
        // Signal in-flight sendMessage() Tasks to skip their reconnect loop.
        isIntentionallyDisconnecting = true
        // Cancel the transport observer first so an intentional disconnect
        // does not trigger the unexpected-disconnect callback.
        transportObserverTask?.cancel()
        transportObserverTask = nil

        // Resume any suspended permission continuations so the agent isn't left hanging.
        cancelPendingClientRequests()

        if let proto = rawProto {
            await proto.close()
            rawProto = nil
            currentSessionId = nil
        }

        connectionState = .disconnected
    }

    /// Clear the conversation history while keeping the session ID and workspace.
    /// This reconnects with the same session ID, which causes the agent to clear session.md
    func clearSession() async {
        Logger.connection.debug("Clearing session conversation history...")

        // Disconnect current connection
        await disconnect()

        // Reconnect - this will reuse the stored session ID and clear the conversation
        await connect()

        Logger.connection.debug("Session conversation cleared, workspace retained")
    }
    
    /// Register the APNs push token with the bridge for background notifications.
    /// Called in response to bridge/requestPushToken — the bridge drives this
    /// only when push relay is configured, so no client-side guard is needed.
    func registerPushToken() async {
        let pushManager = PushNotificationManager.shared

        guard let deviceToken = await pushManager.getDeviceToken() else {
            Logger.push.debug("ACPClientWrapper: No push token available, skipping registration")
            return
        }
        
        guard let transport = self.transport else {
            Logger.push.debug("ACPClientWrapper: No transport, cannot register push token")
            return
        }
        
        let bundleId = pushManager.bundleId
        
        // Build JSON-RPC notification using the SDK's public types
        let params: JsonValue = .object([
            "platform": .string("ios"),
            "deviceToken": .string(deviceToken),
            "bundleId": .string(bundleId)
        ])
        
        let notification = JsonRpcNotification(method: "bridge/registerPushToken", params: params)
        let message = JsonRpcMessage.notification(notification)
        
        do {
            Logger.push.debug("ACPClientWrapper: Registering push token with bridge (bundleId=\(bundleId))")
            try await transport.send(message)
            Logger.push.debug("ACPClientWrapper: Push token registered with bridge")
        } catch {
            Logger.push.error("ACPClientWrapper: Failed to register push token: \(error)")
        }
    }
    
    /// Unregister the push token from the bridge
    func unregisterPushToken() async {
        let pushManager = PushNotificationManager.shared
        
        guard let deviceToken = pushManager.deviceToken else { return }
        guard let transport = self.transport else { return }
        
        let params: JsonValue = .object([
            "deviceToken": .string(deviceToken)
        ])
        
        let notification = JsonRpcNotification(method: "bridge/unregisterPushToken", params: params)
        let message = JsonRpcMessage.notification(notification)
        
        do {
            Logger.push.debug("ACPClientWrapper: Unregistering push token from bridge")
            try await transport.send(message)
        } catch {
            Logger.push.error("ACPClientWrapper: Failed to unregister push token: \(error)")
        }
    }
    
    /// Send the new agent name to the bridge so it updates `common.toml` and
    /// subsequent push notification titles.
    func setAgentName(_ name: String) async {
        guard let transport = self.transport else { return }
        let params: JsonValue = .object(["name": .string(name)])
        let notification = JsonRpcNotification(method: "bridge/setAgentName", params: params)
        let message = JsonRpcMessage.notification(notification)
        do {
            try await transport.send(message)
        } catch {
            Logger.connection.error("ACPClientWrapper: Failed to send setAgentName: \(error)")
        }
    }

    /// Send the new agent command to the bridge. The bridge updates `common.toml`,
    /// kills all running agents, and lets iOS reconnect with a fresh agent.
    func setAgentCommand(_ command: String) async {
        guard let transport = self.transport else { return }
        let params: JsonValue = .object(["command": .string(command)])
        let notification = JsonRpcNotification(method: "bridge/setAgentCommand", params: params)
        let message = JsonRpcMessage.notification(notification)
        do {
            try await transport.send(message)
        } catch {
            Logger.connection.error("ACPClientWrapper: Failed to send setAgentCommand: \(error)")
        }
    }

    /// Correct a voice transcript using the AI agent.
    /// Returns the corrected text, or the raw transcript if correction fails.
    func correctTranscript(_ rawTranscript: String, language: String) async -> String {
        let instructions = language.hasPrefix("tr")
            ? "Transkripsiyon hatalarını, noktalama işaretlerini ve dil bilgisini düzelt. Yalnızca tek bir alanlı geçerli JSON döndür: {\"corrected_text\": \"...\"}"
            : "Fix transcription errors, punctuation, and grammar. Return ONLY valid JSON with a single field: {\"corrected_text\": \"...\"}"

        func encodeJson(_ s: String) -> String {
            "\"" + s
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "\n", with: "\\n")
                .replacingOccurrences(of: "\r", with: "\\r")
                .replacingOccurrences(of: "\t", with: "\\t")
            + "\""
        }

        let json = """
        {"type":"voice_correction_request","version":"1.0","language":\(encodeJson(language)),"instructions":\(encodeJson(instructions)),"raw_transcript":\(encodeJson(rawTranscript))}
        """

        var accumulated = ""
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            Task { @MainActor in
                do {
                    try await self.sendMessage(json, onChunk: { accumulated += $0 }, onComplete: { _, _ in cont.resume() })
                } catch {
                    cont.resume()
                }
            }
        }

        // Parse {"corrected_text": "..."}
        if let data = accumulated.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let corrected = obj["corrected_text"] as? String,
           !corrected.isEmpty {
            return corrected
        }
        return rawTranscript
    }

    /// Send a bridge-protocol notification over the WebSocket transport.
    /// Used by ComputerFileService and other bridge-protocol consumers.
    func sendBridgeMessage(method: String, params: JsonValue) async {
        guard let transport = self.transport else { return }
        let notification = JsonRpcNotification(method: method, params: params)
        let message = JsonRpcMessage.notification(notification)
        do {
            try await transport.send(message)
        } catch {
            Logger.connection.error("ACPClientWrapper: Failed to send \(method): \(error)")
        }
    }

    /// Append a memory entry to the bridge's MEMORY.md file.
    func sendMemoryEntry(_ text: String) async {
        guard let transport = self.transport else {
            Logger.connection.error("ACPClientWrapper: No transport, cannot send memory entry")
            return
        }
        let params: JsonValue = .object(["text": .string(text)])
        let notification = JsonRpcNotification(method: "bridge/appendMemory", params: params)
        let message = JsonRpcMessage.notification(notification)
        do {
            try await transport.send(message)
            Logger.connection.debug("ACPClientWrapper: Memory entry sent")
        } catch {
            Logger.connection.error("ACPClientWrapper: Failed to send memory entry: \(error)")
        }
    }

    // MARK: - Scheduled Tasks

    /// Response wrapper for bridge/createTask and bridge/updateTask.
    private struct TaskResponse: Decodable {
        let task: ScheduledTask
    }

    /// Response wrapper for bridge/listTasks.
    private struct TaskListResponse: Decodable {
        let tasks: [ScheduledTask]
    }

    /// Response wrapper for bridge/deleteTask.
    private struct DeleteResponse: Decodable {
        let deleted: Bool
    }

    /// Create a new scheduled task on the bridge.
    func createTask(name: String, prompt: String, schedule: TaskSchedule) async throws -> ScheduledTask {
        guard let proto = rawProto else {
            throw NSError(domain: "ACPClientWrapper", code: -1, userInfo: [NSLocalizedDescriptionKey: "Not connected"])
        }
        struct CreateParams: Encodable {
            let name: String
            let prompt: String
            let schedule: TaskSchedule
        }
        let result = try await proto.request(
            method: "bridge/createTask",
            params: CreateParams(name: name, prompt: prompt, schedule: schedule),
            responseType: TaskResponse.self
        )
        return result.task
    }

    /// List all scheduled tasks from the bridge.
    func listTasks() async throws -> [ScheduledTask] {
        guard let proto = rawProto else {
            throw NSError(domain: "ACPClientWrapper", code: -1, userInfo: [NSLocalizedDescriptionKey: "Not connected"])
        }
        struct EmptyParams: Encodable {}
        let result = try await proto.request(
            method: "bridge/listTasks",
            params: EmptyParams(),
            responseType: TaskListResponse.self
        )
        return result.tasks
    }

    /// Update an existing task on the bridge.
    func updateTask(id: String, name: String? = nil, prompt: String? = nil, schedule: TaskSchedule? = nil, enabled: Bool? = nil) async throws -> ScheduledTask {
        guard let proto = rawProto else {
            throw NSError(domain: "ACPClientWrapper", code: -1, userInfo: [NSLocalizedDescriptionKey: "Not connected"])
        }
        struct UpdateParams: Encodable {
            let id: String
            let name: String?
            let prompt: String?
            let schedule: TaskSchedule?
            let enabled: Bool?
        }
        let result = try await proto.request(
            method: "bridge/updateTask",
            params: UpdateParams(id: id, name: name, prompt: prompt, schedule: schedule, enabled: enabled),
            responseType: TaskResponse.self
        )
        return result.task
    }

    /// Delete a task from the bridge.
    func deleteTask(id: String) async throws {
        guard let proto = rawProto else {
            throw NSError(domain: "ACPClientWrapper", code: -1, userInfo: [NSLocalizedDescriptionKey: "Not connected"])
        }
        struct DeleteParams: Encodable {
            let id: String
        }
        let _ = try await proto.request(
            method: "bridge/deleteTask",
            params: DeleteParams(id: id),
            responseType: DeleteResponse.self
        )
    }

    // MARK: - Thread Management

    /// List sessions (threads) from the agent. Returns empty array if not supported or not connected.
    func listThreads() async throws -> [SessionInfo] {
        guard let proto = rawProto else {
            throw NSError(domain: "ACPClientWrapper", code: -1, userInfo: [NSLocalizedDescriptionKey: "Not connected"])
        }
        let result = try await proto.request(
            method: "session/list",
            params: ListSessionsRequest(),
            responseType: ListSessionsResponse.self
        )
        return result.sessions
    }

    /// Delete a session (thread) on the agent.
    func deleteSession(sessionId: String) async throws {
        guard let proto = rawProto else {
            throw NSError(domain: "ACPClientWrapper", code: -1, userInfo: [NSLocalizedDescriptionKey: "Not connected"])
        }
        _ = try await proto.request(
            method: "session/delete",
            params: DeleteSessionRequest(sessionId: SessionId(value: sessionId)),
            responseType: DeleteSessionResponse.self
        )
    }

    /// Set the display title for a thread on the agent.
    func setThreadTitle(threadId: String, title: String) async throws {
        guard let proto = rawProto else {
            throw NSError(domain: "ACPClientWrapper", code: -1, userInfo: [NSLocalizedDescriptionKey: "Not connected"])
        }
        _ = try await proto.request(
            method: "session/set_title",
            params: SetSessionTitleRequest(sessionId: SessionId(value: threadId), title: title),
            responseType: SetSessionTitleResponse.self
        )
    }

    /// Query the agent's authentication status without requiring an active session.
    /// Returns nil if the agent does not advertise auth/status support.
    func checkAuthStatus() async throws -> AuthStatusResponse? {
        guard let proto = rawProto,
              agentCapabilitiesV1?.auth?.status == true else { return nil }
        return try await proto.request(
            method: "auth/status",
            params: AuthStatusRequest(),
            responseType: AuthStatusResponse.self
        )
    }

    /// Called when the WebSocket transport closes unexpectedly (not via `disconnect()`).
    /// Use this to trigger multi-transport reconnect logic in AgentManager.
    var onUnexpectedDisconnect: (() -> Void)?
    private var transportObserverTask: Task<Void, Never>?

    /// Set to true by `disconnect()` to suppress the sendMessage() internal reconnect
    /// when the disconnect is intentional (e.g. app backgrounding). Cleared by `connect()`.
    private var isIntentionallyDisconnecting = false

    /// Preserved response handler from a sendMessage() call that was interrupted by a
    /// background disconnect. Re-attached to the new AptoveClient after reconnect so the
    /// agent's response is displayed when the app foregrounds.
    private var pendingOnUpdate: ((SessionUpdate) -> Void)?
    /// Preserved completion callback paired with pendingOnUpdate.
    private var pendingOnComplete: ((StopReason?, String?) -> Void)?

    /// Agent response text accumulated during cold-start buffer replay (no ChatView open).
    /// Consumed by ChatViewModel when the chat view opens.
    var pendingBufferedResponse: String?

    /// Tool approval request that arrived while no ChatView was open.
    /// Consumed (and cleared) by ChatViewModel.setupToolApprovalHandlerSync when the view opens.
    /// Cleared on reconnect because the old AptoveClient's continuation is gone.
    var pendingToolApprovalRequest: (requestId: String, title: String, command: String?, permissions: [PermissionOption])?

    /// Called after a cold-start buffer replay completes (no active sendMessage).
    /// Passes the full accumulated response text and the number of distinct agent
    /// messages (by unique messageId) so AgentManager can update the conversation
    /// preview and unread badge without ChatView being open.
    var onColdStartReplayComplete: ((String, Int) -> Void)?

    /// Task for debouncing cold-start replay completion.
    private var coldStartDebounceTask: Task<Void, Never>?

    /// Unique messageIds seen during cold-start buffer replay, used to count distinct agent messages.
    private var coldStartMessageIds: Set<String> = []

    /// When true, the cold-start `onUpdate` handler skips buffering agent chunks.
    /// Set by `discardColdStartBuffer()` when handlePostConnect determines the connection
    /// is a thread switch and buffer content would belong to the wrong session.
    var coldStartBufferingSuppressed = false

    /// When true, the next sendMessage call should prepend conversation history
    /// as context. Set by AgentManager when session/load fails and a new session
    /// is created for a thread that already has messages.
    var needsContextInjection = false

    /// Discard any accumulated cold-start buffer content, cancel the debounce timer,
    /// and suppress future buffering for this connection.
    /// Called when handlePostConnect determines the buffer belongs to a different session
    /// (e.g. thread switch where the bridge replayed the wrong session's messages).
    func discardColdStartBuffer() {
        pendingBufferedResponse = nil
        coldStartDebounceTask?.cancel()
        coldStartDebounceTask = nil
        coldStartMessageIds.removeAll()
        coldStartBufferingSuppressed = true
    }

    /// Called when a `bridge/files/listResponse` or `bridge/files/contentResponse`
    /// notification arrives. The receiver is ComputerFileService.
    var onFileBrowseNotification: ((JsonRpcNotification) -> Void)?

    /// Called each time a connection (or reconnection) succeeds.
    /// Subscribers should expire any stale in-flight state (e.g. pending tool approvals)
    /// because the new AptoveClient instance has empty pendingPermissions.
    var onReconnect: (() -> Void)?

    /// Cache of the last received available commands — populated before the callback fires
    /// so late subscribers (e.g. ChatViewModel) can read them on first subscription.
    fileprivate(set) var cachedAvailableCommands: [AvailableCommand] = []

    /// Persistent callback for available commands updates (fired outside of sendMessage scope).
    /// Setting this property immediately replays the cached commands if any are already known.
    var onAvailableCommandsUpdate: (([AvailableCommand]) -> Void)? {
        didSet { if let f = onAvailableCommandsUpdate, !cachedAvailableCommands.isEmpty { f(cachedAvailableCommands) } }
    }

    // Streaming callback for real-time updates
    var onResponseChunk: ((String) -> Void)?
    var onThought: ((String) -> Void)?
    var onToolCall: ((String) -> Void)?
    var onToolUpdate: ((String, String) -> Void)? // (toolCallId, content)
    var onComplete: ((StopReason) -> Void)?
    var onToolApprovalRequest: ((String, String, String?, [PermissionOption]) -> Void)? // toolCallId, title, command, options
    
    // Store pending tool approval requests
    private var pendingToolRequests: [String: ToolCallUpdateData] = [:] // toolCallId -> ToolCallUpdateData
    
    func sendMessage(_ text: String, conversationContext: String? = nil, onChunk: @escaping (String) -> Void, onThought: ((String) -> Void)? = nil, onToolCall: ((String) -> Void)? = nil, onToolUpdate: ((String, String) -> Void)? = nil, onComplete: @escaping (StopReason?, String?) -> Void = { _, _ in }) async throws {
        try await sendMessage([.text(TextContent(text: text))], conversationContext: conversationContext, onChunk: onChunk, onThought: onThought, onToolCall: onToolCall, onToolUpdate: onToolUpdate, onComplete: onComplete)
    }

    func sendMessage(_ content: [ContentBlock], conversationContext: String? = nil, onChunk: @escaping (String) -> Void, onThought: ((String) -> Void)? = nil, onToolCall: ((String) -> Void)? = nil, onToolUpdate: ((String, String) -> Void)? = nil, onComplete: @escaping (StopReason?, String?) -> Void = { _, _ in }) async throws {
        coldStartDebounceTask?.cancel()
        coldStartDebounceTask = nil
        guard let proto = rawProto, let sessionId = currentSessionId, let client = client else {
            throw ClientError.noActiveSession
        }

        Logger.connection.debug("Sending prompt to session: \(sessionId.value), blocks: \(content.count)")
        
        // Capture callbacks locally so each call's closure is fully isolated.
        // Do NOT write to instance properties here — concurrent calls would overwrite them
        // and cause voice-correction responses to leak into the wrong handler.
        let capturedOnThought    = onThought
        let capturedOnToolCall   = onToolCall
        let capturedOnToolUpdate = onToolUpdate

        // Set up V1 streaming response collector (not used for V2 — stream handles updates directly)
        if negotiatedVersion != .v2 {
            client.onUpdate = { [weak self] update in
                guard self != nil else { return }

                switch update {
                case .agentMessageChunk(let chunk):
                    if case .text(let textContent) = chunk.content {
                        Logger.connection.debug("Agent response chunk: \(textContent.text)")
                        onChunk(textContent.text)
                    }
                case .agentThoughtChunk(let chunk):
                    if case .text(let textContent) = chunk.content {
                        Logger.connection.debug("Agent thought: \(textContent.text)")
                        capturedOnThought?(textContent.text)
                    }
                case .toolCall(let toolCall):
                    Logger.connection.debug("Tool call: \(toolCall.title) - status: \(String(describing: toolCall.status))")
                    capturedOnToolCall?(toolCall.title)
                case .toolCallUpdate(let toolUpdate):
                    Logger.connection.debug("Tool update: \(toolUpdate.toolCallId.value) - status: \(String(describing: toolUpdate.status))")
                    // Extract text content from the update
                    var textContent = ""
                    if let content = toolUpdate.content {
                        for item in content {
                            if case .content(let contentData) = item,
                               case .text(let textData) = contentData.content {
                                textContent += textData.text
                            }
                        }
                    }
                    // Only surface updates that carry actual text content
                    if !textContent.isEmpty {
                        Logger.connection.debug("Tool output: \(textContent)")
                        capturedOnToolUpdate?(toolUpdate.toolCallId.value, textContent)
                    } else if let status = toolUpdate.status {
                        Logger.connection.debug("Tool status change (suppressed from UI): \(String(describing: status))")
                    }
                default:
                    Logger.connection.debug("Other update: \(String(describing: update))")
                }
            }
        }
        
        // Send prompt in background - don't block main thread
        // Captures `sessionId` (the value at call time) for reconnect-retry.
        let savedSessionId = sessionId.value
        let reconnectLimit = self.maxReconnectAttempts
        let isV2 = self.negotiatedVersion == .v2

        Task {
            // Save response callbacks BEFORE awaiting the prompt so connect() can restore
            // them to a new client/proto after a background disconnect + reconnect.
            await MainActor.run {
                self.pendingOnUpdate = isV2 ? nil : self.client?.onUpdate
                self.pendingOnComplete = { [weak self] stopReason, err in
                    self?.pendingOnUpdate = nil
                    self?.pendingOnComplete = nil
                    onComplete(stopReason, err)
                }
            }

            do {
                let stopReason: StopReason?
                if isV2 {
                    let v2Prompt = content.compactMap { block -> V2ContentBlock? in
                        if case .text(let tc) = block { return .text(V2ContentBlock.Text(text: tc.text)) }
                        return nil
                    }
                    let v2Request = V2PromptRequest(sessionId: sessionId, prompt: v2Prompt)
                    Logger.connection.debug("V2 prompt request for session: \(sessionId.value)")

                    let (stream, cont) = AsyncStream<V2SessionUpdate>.makeStream()
                    await MainActor.run { self.v2PromptContinuation = cont }

                    _ = try await proto.request(
                        method: "session/prompt",
                        params: v2Request,
                        responseType: V2PromptResponse.self
                    )

                    var collectedStopReason: StopReason? = .endTurn
                    streamLoop: for await update in stream {
                        switch update {
                        case .agentMessageChunk(let chunk):
                            if case .text(let t) = chunk.content {
                                await MainActor.run { onChunk(t.text) }
                            }
                        case .agentThoughtChunk(let chunk):
                            if case .text(let t) = chunk.content {
                                await MainActor.run { capturedOnThought?(t.text) }
                            }
                        case .stateUpdate(let state):
                            if case .idle(let sr, _, _) = state {
                                collectedStopReason = Self.mapV2StopReason(sr)
                                cont.finish()
                                break streamLoop
                            }
                        default: break
                        }
                    }
                    await MainActor.run { self.v2PromptContinuation = nil }
                    stopReason = collectedStopReason
                } else {
                    let promptRequest = PromptRequest(sessionId: sessionId, prompt: content)
                    Logger.connection.debug("V1 prompt request for session: \(sessionId.value)")
                    let response = try await proto.request(
                        method: "session/prompt",
                        params: promptRequest,
                        responseType: PromptResponse.self
                    )
                    Logger.connection.debug("Prompt completed: \(String(describing: response.stopReason))")
                    stopReason = response.stopReason
                }

                // Small delay to ensure final chunks arrive
                try? await Task.sleep(nanoseconds: 100_000_000)

                await MainActor.run {
                    // Response arrived on the live connection — clear pending and finalise.
                    self.pendingOnUpdate = nil
                    self.pendingOnComplete = nil
                    onComplete(stopReason, nil)
                }
            } catch {
                Logger.connection.error("Prompt error: \(error)")
                await MainActor.run { self.v2PromptContinuation = nil }

                // Check session-not-found FIRST — these must always go to the
                // reconnect path, never be surfaced to the user.
                let isSessionNotFound = Self.isSessionNotFoundError(error)

                // --- Agent JSON-RPC errors (quota, invalid params, etc.) ---
                // Do NOT reconnect — surface the error directly.
                // Skip this gate for session-not-found errors (handled via reconnect below).
                if !isSessionNotFound, let agentErrorMessage = Self.agentErrorMessage(from: error) {
                    Logger.connection.debug("Agent error (no reconnect): \(agentErrorMessage)")
                    await MainActor.run {
                        self.pendingOnUpdate = nil
                        self.pendingOnComplete = nil
                        onComplete(nil, agentErrorMessage)
                    }
                    return
                }

                guard reconnectLimit > 0 else {
                    Logger.connection.debug("Auto-reconnect disabled (maxReconnectAttempts=0)")
                    await MainActor.run {
                        self.connectionState = .disconnected
                        self.pendingOnUpdate = nil
                        self.pendingOnComplete = nil
                        onComplete(nil, error.localizedDescription)
                    }
                    return
                }

                // If bridge/bufferReplayComplete already fired pendingOnComplete while this
                // Task was suspended (e.g., autoConnectAllAgents() ran before Task resumed),
                // the response is already displayed and the UI is finalised — nothing to do.
                let alreadyHandled = await MainActor.run { self.pendingOnComplete == nil }
                if alreadyHandled {
                    Logger.push.debug("Response already handled via buffer replay — done")
                    return
                }

                // If disconnect() was called intentionally (app backgrounding), pendingOnUpdate
                // and pendingOnComplete are already set above. Just return; the app will reconnect
                // via autoConnectAllAgents() and bridge/bufferReplayComplete will fire them.
                if await MainActor.run(body: { self.isIntentionallyDisconnecting }) {
                    Logger.push.debug("Intentional disconnect — waiting for bridge/bufferReplayComplete on reconnect")
                    await MainActor.run { self.connectionState = .disconnected }
                    return
                }

                // --- Auto-reconnect on unintentional transport failure ---
                // isSessionNotFound was computed at the top of the catch block.
                let reconnectSessionId: String? = isSessionNotFound ? nil : savedSessionId
                if isSessionNotFound {
                    Logger.connection.debug("Session not found — will create new session on reconnect")
                    await MainActor.run { self.currentSessionId = nil }
                }

                for attempt in 1...reconnectLimit {
                    Logger.connection.debug("Transport error — reconnect attempt \(attempt)/\(reconnectLimit)")
                    await MainActor.run {
                        self.connectionState = .disconnected
                        self.rawProto = nil
                        self.transport = nil
                    }

                    await self.connect(existingSessionId: reconnectSessionId)

                    // connect() may have already restored pendingOnUpdate to the new client
                    // and bridge/bufferReplayComplete may have fired during the await.
                    let handledDuringConnect = await MainActor.run { self.pendingOnComplete == nil }
                    if handledDuringConnect {
                        Logger.push.debug("Response handled via buffer replay during reconnect — done")
                        return
                    }

                    let reconnected: Bool = await MainActor.run {
                        if case .connected = self.connectionState { return true }
                        return false
                    }
                    guard reconnected else {
                        Logger.connection.error("Reconnect attempt \(attempt) failed — connection not restored")
                        continue
                    }

                    // Session resumed → bridge will replay buffered messages and fire
                    // bridge/bufferReplayComplete → pendingOnComplete.
                    // Do NOT retry the prompt (would duplicate the request to the agent).
                    if await MainActor.run(body: { self.sessionWasResumed == true }) {
                        Logger.push.debug("Session resumed after transport error — waiting for bridge/bufferReplayComplete")
                        return
                    }

                    Logger.connection.debug("Reconnected to fresh session — retrying prompt")

                    guard let newProto = await MainActor.run(body: { self.rawProto }),
                          let newSessionId = await MainActor.run(body: { self.currentSessionId }) else {
                        Logger.connection.error("Connection objects nil after reconnect")
                        continue
                    }

                    do {
                        // If recovering from session-not-found, prepend conversation
                        // history so the AI has context from the previous session.
                        var retryContent = content
                        if isSessionNotFound, let ctx = conversationContext {
                            retryContent.insert(.text(TextContent(text: ctx)), at: 0)
                            Logger.connection.info("Injected conversation context (\(ctx.count) chars) into session-not-found retry")
                        }

                        let retryStopReason: StopReason?
                        if await MainActor.run(body: { self.negotiatedVersion == .v2 }) {
                            let v2Prompt = retryContent.compactMap { block -> V2ContentBlock? in
                                if case .text(let tc) = block { return .text(V2ContentBlock.Text(text: tc.text)) }
                                return nil
                            }
                            _ = try await newProto.request(
                                method: "session/prompt",
                                params: V2PromptRequest(sessionId: newSessionId, prompt: v2Prompt),
                                responseType: V2PromptResponse.self
                            )
                            retryStopReason = .endTurn
                        } else {
                            let retryRequest = PromptRequest(sessionId: newSessionId, prompt: retryContent)
                            let retryResponse = try await newProto.request(
                                method: "session/prompt",
                                params: retryRequest,
                                responseType: PromptResponse.self
                            )
                            Logger.connection.debug("Retry prompt completed: \(String(describing: retryResponse.stopReason))")
                            retryStopReason = retryResponse.stopReason
                        }
                        try? await Task.sleep(nanoseconds: 100_000_000)
                        await MainActor.run {
                            self.pendingOnUpdate = nil
                            self.pendingOnComplete = nil
                            onComplete(retryStopReason, nil)
                        }
                        return
                    } catch {
                        Logger.connection.error("Retry prompt also failed: \(error)")
                    }
                }

                // All reconnect attempts exhausted
                Logger.connection.error("All \(reconnectLimit) reconnect attempt(s) failed")
                await MainActor.run {
                    self.pendingOnUpdate = nil
                    self.pendingOnComplete = nil
                    onComplete(nil, "Connection lost — could not reconnect")
                }
            }
        }
    }
    
    func approveTool(toolCallId: String, optionId: String = "allow_once") async throws {
        guard let client = client,
              let continuation = client.pendingPermissions[toolCallId] else {
            throw ClientError.invalidToolCall
        }
        
        Logger.connection.debug("Tool approved: \(toolCallId) with option: \(optionId)")
        
        // Resume the continuation with the selected option
        let response = RequestPermissionResponse(
            outcome: .selected(PermissionOptionId(value: optionId))
        )
        
        continuation.resume(returning: response)
        client.pendingPermissions.removeValue(forKey: toolCallId)
        client.pendingPermissionOptions.removeValue(forKey: toolCallId)
    }
    
    func rejectTool(toolCallId: String) async throws {
        guard let client = client,
              let continuation = client.pendingPermissions[toolCallId] else {
            throw ClientError.invalidToolCall
        }
        
        Logger.connection.debug("Tool rejected: \(toolCallId)")
        
        // Resume the continuation with reject_once option
        let response = RequestPermissionResponse(
            outcome: .selected(PermissionOptionId(value: "reject_once"))
        )
        
        continuation.resume(returning: response)
        client.pendingPermissions.removeValue(forKey: toolCallId)
        client.pendingPermissionOptions.removeValue(forKey: toolCallId)
    }
    
    func getPermissionOptions(for toolCallId: String) -> [PermissionOption]? {
        return client?.pendingPermissionOptions[toolCallId]
    }

    /// Resume all suspended permission continuations with an error so the agent side
    /// is not left hanging when the connection drops or a new client is created.
    private func cancelPendingClientRequests() {
        guard let client = client else { return }
        for continuation in client.pendingPermissions.values {
            continuation.resume(throwing: ClientError.invalidToolCall)
        }
        client.pendingPermissions.removeAll()
        client.pendingPermissionOptions.removeAll()
    }
    
    /// Check if a JSON-RPC error indicates the session no longer exists.
    ///
    /// Detection is protocol-level, not string-based:
    /// 1. Agent path: error code -32602, data contains `sessionId` key (structured object)
    /// 2. Bridge synthetic: error code -32602, message="Invalid params",
    ///    data is a string containing "Session not found"
    /// 3. Fallback: message itself mentions a session not being found
    private static func isSessionNotFoundError(_ error: Error) -> Bool {
        guard let protoError = error as? ProtocolError,
              case .jsonRpcError(let code, let message, let data) = protoError else {
            return false
        }
        // Agent sends structured data with sessionId when session is missing
        if code == -32602, let obj = data?.objectValue, obj["sessionId"] != nil {
            return true
        }
        // Bridge synthetic error: message="Invalid params", data string mentions session
        if code == -32602, let dataStr = data?.stringValue, dataStr.contains("Session") && dataStr.contains("not found") {
            return true
        }
        // Fallback: message contains session-not-found text (various formats)
        if message.contains("Session") && message.contains("not found") {
            return true
        }
        return false
    }

    /// Check if the error indicates the session is already active on the agent.
    ///
    /// Some agents (e.g. Copilot) reject `session/load` when the requested session
    /// is already the active session, returning code -32602 with the session ID in
    /// the error message. This is not a failure — the session IS loaded.
    ///
    /// Detection: JSON-RPC error where the message contains the session ID we tried
    /// to load, indicating the agent recognizes this session (not a generic error).
    private static func isSessionAlreadyLoadedError(_ error: Error, sessionId: String) -> Bool {
        guard let protoError = error as? ProtocolError,
              case .jsonRpcError(let code, let message, _) = protoError else {
            return false
        }
        // The agent knows this session (mentions it by ID) but rejected the load.
        // Code -32602 is "Invalid params" in JSON-RPC — agents use it for session errors.
        return code == -32602 && message.contains(sessionId)
    }

    /// Extract human-readable message from a JSON-RPC agent error.
    /// Returns `nil` for transport errors and session-not-found errors
    /// (which should trigger reconnect instead of being shown to the user).
    private static func agentErrorMessage(from error: Error) -> String? {
        guard let protoError = error as? ProtocolError,
              case .jsonRpcError(_, let message, _) = protoError else {
            return nil // transport-level errors
        }
        // Session-not-found errors are handled by isSessionNotFoundError — never surface them.
        if isSessionNotFoundError(error) { return nil }
        return message
    }

    /// Validate `bridgeAgentId` on every `bridge/*` notification.
    /// Returns true if the notification should be discarded (mismatch detected).
    private func checkBridgeIdentity(_ notif: JsonRpcNotification) -> Bool {
        guard let expected = expectedBridgeAgentId,
              case .object(let p) = notif.params,
              case .string(let received) = p["bridgeAgentId"],
              !received.isEmpty else { return false }
        if received != expected {
            let cwd = p["cwd"].flatMap { if case .string(let s) = $0 { return s } else { return nil } }
            handleBridgeMismatch(receivedCwd: cwd)
            return true
        }
        return false
    }

    private func handleBridgeMismatch(receivedCwd: String?) {
        let cwdInfo = receivedCwd ?? "unknown"
        Logger.connection.error("ACPClientWrapper: bridge identity mismatch — received cwd: \(cwdInfo), expected bridgeAgentId: \(self.expectedBridgeAgentId ?? "nil")")
        DispatchQueue.main.async {
            self.connectionMessage = "⚠️ A different Aptove Router instance is now at this address (project: \(cwdInfo)). Scan its QR code to add it as a new agent."
            self.connectionState = .error("wrongBridge:\(cwdInfo)")
        }
        Task { await self.disconnect() }
    }

    private func handleBridgeNotification(_ notif: JsonRpcNotification) {
        // Identity handshake — first message from the bridge after connection.
        if notif.method == "bridge/identify" {
            if checkBridgeIdentity(notif) { return }
            guard case .object(let p) = notif.params,
                  case .string(let receivedId) = p["bridgeAgentId"] else { return }
            let receivedCwd = p["cwd"].flatMap {
                if case .string(let s) = $0 { return s } else { return nil }
            } ?? self.cwd
            // Always sync cwd to what the bridge reports as its actual working directory.
            self.cwd = receivedCwd
            if expectedBridgeAgentId == nil {
                // Old agent — learn the bridge identity so future connections validate correctly.
                Logger.connection.debug("ACPClientWrapper: learning bridge identity (bridgeAgentId=\(receivedId), cwd=\(receivedCwd))")
                onLearnBridgeIdentity?(receivedId, receivedCwd)
            } else {
                Logger.connection.debug("ACPClientWrapper: bridge identity confirmed (bridgeAgentId=\(receivedId), cwd=\(receivedCwd))")
            }
            // Notify caller of the bridge's configured agent name (if present).
            if case .string(let name) = p["agentName"] {
                onAgentNameReceived?(name)
            }
            // Notify caller of the bridge's configured agent command (if present).
            if case .string(let cmd) = p["agentCommand"] {
                receivedAgentCommand = cmd
                onAgentCommandReceived?(cmd)
            }
            // Notify caller of the bridge's working directory.
            onCwdReceived?(receivedCwd)
            return
        }

        // Validate bridgeAgentId on all subsequent bridge/* notifications.
        if checkBridgeIdentity(notif) { return }

        // Bridge requests the client's push token (sent when push relay is configured).
        if notif.method == "bridge/requestPushToken" {
            Task {
                await self.registerPushToken()
            }
            return
        }

        // Bridge signals that all buffered agent messages have been replayed.
        // If sendMessage() was interrupted by a background disconnect, pendingOnComplete
        // was preserved instead of called. Fire it now so the UI finalises the response.
        if notif.method == "bridge/bufferReplayComplete" {
            let replayCount: Int
            if case .object(let p) = notif.params, case .int(let n) = p["count"] {
                replayCount = n
            } else {
                replayCount = 0
            }
            Logger.push.debug("bridge/bufferReplayComplete received (count=\(replayCount))")

            if replayCount > 0, let complete = pendingOnComplete {
                // Buffered messages were replayed — finalise the response after giving the
                // async ACP chain (notify → onUpdate → onChunk) time to update accumulatedText.
                Logger.push.debug("Scheduling pendingOnComplete to finalise buffered response")
                pendingOnComplete = nil
                pendingOnUpdate = nil
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    complete(.endTurn, nil)
                }
            } else if replayCount == 0 {
                // No buffered messages — agent may still be responding via the live connection.
                // pendingOnUpdate is already restored on the new client by connect(); real-time
                // chunks will arrive via notify(). The sendMessage() Task will handle completion.
                Logger.push.debug("bridge/bufferReplayComplete count=0 — agent still responding via live connection")
            } else {
                // Cold-start replay — onUpdate debounce handles the callback.
                // bufferReplayComplete races with the protocol's AsyncStream processing,
                // so we don't check pendingBufferedResponse here.
                Logger.push.debug("bridge/bufferReplayComplete: cold-start — onUpdate debounce will handle callback")
            }
            return
        }

        if notif.method == "bridge/memoryLimitReached" {
            if case .object(let p) = notif.params,
               case .string(let msg) = p["message"] {
                DispatchQueue.main.async {
                    self.connectionMessage = "⚠️ \(msg)"
                }
            }
            return
        }

        if notif.method == "bridge/files/listResponse" || notif.method == "bridge/files/contentResponse" {
            onFileBrowseNotification?(notif)
            return
        }

        if notif.method == "bridge/agentError" {
            if case .object(let p) = notif.params,
               case .string(let msg) = p["error"] {
                Logger.connection.error("ACPClientWrapper: bridge/agentError — AI process failed: \(msg)")
                self.receivedAgentError = msg
                self.onAgentError?(msg)
            }
            return
        }

    }

    // MARK: - Protocol negotiation helpers

    /// Sends a universal initialize request, probes the protocol version in the response,
    /// then creates or resumes the session. Sets `negotiatedVersion`, `agentCapabilitiesV1`,
    /// and `supportsLoadSession` as side-effects. Returns the agent's `Implementation` info.
    private func performNegotiatedConnect(
        proto: ACPProtocol,
        client: AptoveClient,
        existingSessionId: String?
    ) async throws -> Implementation? {
        // Register unified session/update notification handler
        await proto.onNotification(method: "session/update") { [weak self] notification in
            await self?.handleSessionUpdateNotification(notification)
        }
        // Permission request handler
        await proto.onRequest(
            method: "session/request_permission",
            requestType: RequestPermissionRequest.self
        ) { [weak self] request in
            guard let self else { throw ClientError.noActiveSession }
            return try await self.handlePermissionRequest(request)
        }
        // Terminal handlers (auto-reject on iOS)
        await proto.onRequest(
            method: "terminal/create",
            requestType: CreateTerminalRequest.self
        ) { [weak self] request in
            guard let self else { throw ClientError.noActiveSession }
            return try await self.handleTerminalCreate(request)
        }

        // -- Negotiate protocol version --
        // versionMode controls what we send and how we interpret the response.
        struct UniversalInitRequest: Encodable {
            let protocolVersion: ProtocolVersion
            let clientCapabilities: ClientCapabilities
            let clientInfo: Implementation?
            let info: Implementation?
        }

        // For .v1 mode: send v1 directly — no probe needed.
        // For .v2 and .auto: send v2 and inspect the response.
        let requestedVersion: ProtocolVersion = (versionMode == .v1) ? .current : .v2
        let initReq = UniversalInitRequest(
            protocolVersion: requestedVersion,
            clientCapabilities: client.capabilities,
            clientInfo: client.info,
            info: client.info
        )
        let rawResp = try await proto.request(
            method: "initialize",
            params: initReq,
            responseType: JsonValue.self
        )
        let respData = try JSONEncoder().encode(rawResp)

        let agentInfo: Implementation?
        if versionMode == .v1 {
            // Skip probe — treat response as V1 unconditionally.
            let v1Resp = try JSONDecoder().decode(InitializeResponse.self, from: respData)
            negotiatedVersion = .current
            agentInfo = v1Resp.agentInfo
            agentCapabilitiesV1 = v1Resp.agentCapabilities
            supportsLoadSession = v1Resp.agentCapabilities.loadSession
            Logger.connection.debug("V1 protocol (forced): \(v1Resp.agentInfo?.name ?? "unknown"), loadSession=\(self.supportsLoadSession)")
        } else {
            struct VersionProbe: Decodable { let protocolVersion: ProtocolVersion }
            let probe = try JSONDecoder().decode(VersionProbe.self, from: respData)

            if probe.protocolVersion == .v2 {
                let v2Resp = try JSONDecoder().decode(V2InitializeResponse.self, from: respData)
                negotiatedVersion = .v2
                agentInfo = v2Resp.info
                agentCapabilitiesV1 = nil
                supportsLoadSession = false
                Logger.connection.debug("V2 protocol negotiated: \(v2Resp.info.name)")
            } else if versionMode == .v2 {
                // User explicitly required V2 but agent responded with V1.
                throw ClientError.v2NotSupported
            } else {
                // .auto — fall back to V1
                let v1Resp = try JSONDecoder().decode(InitializeResponse.self, from: respData)
                negotiatedVersion = .current
                agentInfo = v1Resp.agentInfo
                agentCapabilitiesV1 = v1Resp.agentCapabilities
                supportsLoadSession = v1Resp.agentCapabilities.loadSession
                Logger.connection.debug("V1 protocol negotiated (auto fallback): \(v1Resp.agentInfo?.name ?? "unknown"), loadSession=\(self.supportsLoadSession)")
            }
        }

        // -- Session: resume existing or create new --
        var sessionLoaded = false
        if let sessionIdToLoad = existingSessionId {
            connectionMessage = "Resuming session..."
            if negotiatedVersion == .v2 {
                do {
                    let resumeReq = V2ResumeSessionRequest(
                        sessionId: SessionId(value: sessionIdToLoad),
                        cwd: cwd,
                        replayFrom: .start(_meta: nil)
                    )
                    _ = try await proto.request(
                        method: "session/resume",
                        params: resumeReq,
                        responseType: V2ResumeSessionResponse.self
                    )
                    currentSessionId = SessionId(value: sessionIdToLoad)
                    sessionLoaded = true
                    sessionWasResumed = true
                    Logger.connection.debug("V2 session/resume: \(sessionIdToLoad)")
                } catch {
                    // If the agent rejected session/resume because the session is already
                    // active (e.g. code -32602 with the session ID in the error message),
                    // treat it as success — the session IS loaded on the agent.
                    if Self.isSessionAlreadyLoadedError(error, sessionId: sessionIdToLoad) {
                        currentSessionId = SessionId(value: sessionIdToLoad)
                        sessionLoaded = true
                        sessionWasResumed = true
                        Logger.connection.debug("V2 session/resume: \(sessionIdToLoad) (already loaded)")
                    } else {
                        Logger.connection.debug("V2 session/resume failed: \(error.localizedDescription)")
                    }
                }
            } else if supportsLoadSession {
                do {
                    let loadReq = LoadSessionRequest(
                        sessionId: SessionId(value: sessionIdToLoad),
                        cwd: cwd,
                        mcpServers: []
                    )
                    _ = try await proto.request(
                        method: "session/load",
                        params: loadReq,
                        responseType: LoadSessionResponse.self
                    )
                    currentSessionId = SessionId(value: sessionIdToLoad)
                    sessionLoaded = true
                    sessionWasResumed = true
                    Logger.connection.debug("V1 session/load: \(sessionIdToLoad)")
                } catch {
                    // If the agent rejected session/load because the session is already
                    // active (e.g. code -32602 with the session ID in the error message),
                    // treat it as success — the session IS loaded on the agent.
                    if Self.isSessionAlreadyLoadedError(error, sessionId: sessionIdToLoad) {
                        currentSessionId = SessionId(value: sessionIdToLoad)
                        sessionLoaded = true
                        sessionWasResumed = true
                        Logger.connection.debug("V1 session/load: \(sessionIdToLoad) (already loaded)")
                    } else {
                        Logger.connection.debug("V1 session/load failed: \(error.localizedDescription)")
                    }
                }
            }
        }

        if !sessionLoaded {
            connectionMessage = "Creating session..."
            if negotiatedVersion == .v2 {
                let resp = try await proto.request(
                    method: "session/new",
                    params: V2NewSessionRequest(cwd: cwd),
                    responseType: V2NewSessionResponse.self
                )
                currentSessionId = resp.sessionId
                sessionWasResumed = false
                Logger.connection.debug("V2 session/new: \(resp.sessionId.value)")
            } else {
                let resp = try await proto.request(
                    method: "session/new",
                    params: NewSessionRequest(cwd: cwd, mcpServers: []),
                    responseType: NewSessionResponse.self
                )
                currentSessionId = resp.sessionId
                sessionWasResumed = false
                Logger.connection.debug("V1 session/new: \(resp.sessionId.value)")
            }
        }

        return agentInfo
    }

    /// Forwards permission requests to the AptoveClient's approval UI.
    private func handlePermissionRequest(_ request: RequestPermissionRequest) async throws -> RequestPermissionResponse {
        guard let client else { throw ClientError.noActiveSession }
        // v2 format carries a top-level title; use it if toolCall.title is absent
        var toolCall = request.toolCall
        if toolCall.title == nil, let title = request.title {
            toolCall = ToolCallUpdateData(
                toolCallId: toolCall.toolCallId, title: title, kind: toolCall.kind,
                status: toolCall.status, content: toolCall.content,
                locations: toolCall.locations, rawInput: toolCall.rawInput, rawOutput: toolCall.rawOutput
            )
        }
        return try await client.requestPermissions(
            toolCall: toolCall,
            permissions: request.options,
            meta: nil
        )
    }

    /// Forwards terminal/create to AptoveClient (auto-rejects on iOS).
    private func handleTerminalCreate(_ request: CreateTerminalRequest) async throws -> CreateTerminalResponse {
        guard let client else { throw ClientError.noActiveSession }
        return try await client.terminalCreate(request: request)
    }

    /// Handles V1 `session/update` notifications by decoding and routing to AptoveClient.
    private func handleSessionUpdateNotification(_ notification: JsonRpcNotification) async {
        guard let params = notification.params else { return }
        if negotiatedVersion == .v2 {
            await handleV2SessionUpdate(params: params)
        } else {
            await handleV1SessionUpdate(params: params)
        }
    }

    private func handleV1SessionUpdate(params: JsonValue) async {
        do {
            let data = try JSONEncoder().encode(params)
            struct NotificationParams: Codable {
                let sessionId: String
                let update: SessionUpdate
            }
            let notificationParams = try JSONDecoder().decode(NotificationParams.self, from: data)
            // Drop notifications for sessions this client isn't tracking (multi-device)
            guard notificationParams.sessionId == currentSessionId?.value else { return }
            await client?.onSessionUpdate(notificationParams.update)
        } catch {
            Logger.connection.error("V1 session/update decode failed: \(error)")
        }
    }

    private func handleV2SessionUpdate(params: JsonValue) async {
        do {
            let data = try JSONEncoder().encode(params)
            let notif = try JSONDecoder().decode(V2UpdateSessionNotification.self, from: data)
            // Drop notifications for sessions this client isn't tracking (multi-device)
            guard notif.sessionId.value == currentSessionId?.value else { return }
            let update = notif.update

            // Feed active prompt stream or cold-start buffer handler
            if v2PromptContinuation != nil {
                v2PromptContinuation?.yield(update)
            } else {
                // No active prompt (cold-start): route agent message chunks through
                // V1 onSessionUpdate so the cold-start buffer handler captures them.
                switch update {
                case .agentMessageChunk(let chunk):
                    if case .text(let t) = chunk.content {
                        await client?.onSessionUpdate(.agentMessageChunk(
                            AgentMessageChunk(content: .text(TextContent(text: t.text)), messageId: chunk.messageId)
                        ))
                    }
                default:
                    break
                }
            }

            // Handle persistent (non-prompt) updates
            switch update {
            case .availableCommandsUpdate(let u):
                let commands = u.availableCommands.map { v2cmd -> AvailableCommand in
                    let input: AvailableCommandInput? = v2cmd.input.flatMap { inp in
                        if case .text(let t) = inp { return .unstructured(UnstructuredInput(hint: t.hint)) }
                        return nil
                    }
                    return AvailableCommand(name: v2cmd.name, description: v2cmd.description, input: input)
                }
                // Route through AptoveClient so existing wrapper machinery fires
                await client?.onSessionUpdate(.availableCommandsUpdate(AvailableCommandsUpdate(availableCommands: commands)))
            default:
                break
            }
        } catch {
            Logger.connection.error("V2 session/update decode failed: \(error)")
        }
    }

    /// Maps a V2StopReason to a V1 StopReason.
    private static func mapV2StopReason(_ v2: V2StopReason?) -> StopReason? {
        guard let v2 else { return .endTurn }
        switch v2.rawValue {
        case "end_turn": return .endTurn
        case "max_tokens": return .maxTokens
        case "max_turn_requests": return .maxTurnRequests
        case "refusal": return .refusal
        case "cancelled": return .cancelled
        default: return .endTurn
        }
    }

    enum ClientError: LocalizedError {
        case noActiveSession
        case invalidResponse
        case invalidToolCall
        case v2NotSupported

        var errorDescription: String? {
            switch self {
            case .noActiveSession:
                return "No active session"
            case .invalidResponse:
                return "Invalid response from agent"
            case .invalidToolCall:
                return "Invalid or expired tool call"
            case .v2NotSupported:
                return "This agent does not support ACP V2. Change the version setting to V1 or Auto in the agent configuration."
            }
        }
    }
}

/// Wraps a Transport and intercepts `bridge/*` notifications before they reach the ACP SDK.
/// The ACP SDK has no handler for bridge-specific methods and would silently drop them.
final class BridgeFilteringTransport: Transport, @unchecked Sendable {
    private let inner: any Transport
    private let onBridgeNotification: (JsonRpcNotification) -> Void

    let messages: AsyncStream<JsonRpcMessage>
    private let messageContinuation: AsyncStream<JsonRpcMessage>.Continuation
    var state: AsyncStream<TransportState> { inner.state }

    init(inner: any Transport, onBridgeNotification: @escaping (JsonRpcNotification) -> Void) {
        self.inner = inner
        self.onBridgeNotification = onBridgeNotification
        var cont: AsyncStream<JsonRpcMessage>.Continuation!
        self.messages = AsyncStream { cont = $0 }
        self.messageContinuation = cont
    }

    func start() async throws {
        try await inner.start()
        let innerMessages = inner.messages
        let continuation = messageContinuation
        let handler = onBridgeNotification
        Task {
            for await message in innerMessages {
                if case .notification(let notif) = message, notif.method.hasPrefix("bridge/") {
                    handler(notif)
                } else {
                    continuation.yield(message)
                }
            }
            continuation.finish()
        }
    }

    func send(_ message: JsonRpcMessage) async throws { try await inner.send(message) }
    func close() async { messageContinuation.finish(); await inner.close() }
}

/// URLSession delegate to handle self-signed certificates
/// When a certificate fingerprint is provided, we validate the certificate matches
class SelfSignedCertificateDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate {
    let expectedFingerprint: String?

    init(expectedFingerprint: String?) {
        self.expectedFingerprint = expectedFingerprint
        super.init()
    }

    // Session-level challenge (called for some connection types)
    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        handleChallenge(challenge, completionHandler: completionHandler)
    }

    // Task-level challenge (called for URLSessionWebSocketTask TLS handshakes)
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        handleChallenge(challenge, completionHandler: completionHandler)
    }

    private func handleChallenge(
        _ challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        // Only handle server trust challenges
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let serverTrust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        // If no fingerprint provided, reject self-signed certs
        guard let expectedFingerprint = expectedFingerprint else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        // Get the server certificate
        if #available(iOS 15.0, *) {
            guard let certificates = SecTrustCopyCertificateChain(serverTrust) as? [SecCertificate],
                  let serverCert = certificates.first else {
                Logger.connection.error("Failed to get server certificate")
                completionHandler(.cancelAuthenticationChallenge, nil)
                return
            }

            // Calculate SHA256 fingerprint of the certificate
            let certData = SecCertificateCopyData(serverCert) as Data
            let fingerprint = sha256Fingerprint(of: certData)

            Logger.connection.debug("Server cert fingerprint: \(fingerprint), expected: \(expectedFingerprint)")

            // Compare fingerprints (case-insensitive)
            if fingerprint.lowercased() == expectedFingerprint.lowercased() {
                Logger.connection.debug("Certificate fingerprint matches — accepting connection")
                let credential = URLCredential(trust: serverTrust)
                completionHandler(.useCredential, credential)
            } else {
                Logger.connection.error("Certificate fingerprint MISMATCH — rejecting connection")
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
        } else {
            // iOS 14 fallback - just trust if we have a fingerprint (less secure)
            Logger.connection.debug("iOS 14: Trusting connection with fingerprint")
            let credential = URLCredential(trust: serverTrust)
            completionHandler(.useCredential, credential)
        }
    }

    /// Calculate SHA256 fingerprint of certificate data, formatted as colon-separated hex
    private func sha256Fingerprint(of data: Data) -> String {
        var hash = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        data.withUnsafeBytes {
            _ = CC_SHA256($0.baseAddress, CC_LONG(data.count), &hash)
        }
        return hash.map { String(format: "%02X", $0) }.joined(separator: ":")
    }
}
