import Foundation

/// The ACP protocol version the mobile client should use when connecting to an agent.
enum ACPVersionMode: String, Codable, CaseIterable {
    /// Probe for v2; fall back to v1 if the agent doesn't support it (default).
    case auto
    /// Always use v1; skip the v2 negotiation entirely.
    case v1
    /// Require v2; fail with an error if the agent doesn't support it.
    case v2

    var displayName: String {
        switch self {
        case .auto: return "Auto"
        case .v1:   return "V1"
        case .v2:   return "V2"
        }
    }

    var description: String {
        switch self {
        case .auto: return "Use V2 if supported, otherwise fall back to V1"
        case .v1:   return "Always use V1"
        case .v2:   return "Require V2 (error if agent doesn't support it)"
        }
    }
}

struct Agent: Identifiable, Codable, Equatable {
    let id: String
    var name: String
    let url: String
    var capabilities: [String: String]
    var status: ConnectionStatus

    // Session persistence fields
    var activeSessionId: String?
    var sessionStartedAt: Date?
    var supportsLoadSession: Bool

    // Multi-transport fields
    /// Stable UUID from the bridge; nil for legacy agents (no bridgeAgentId in QR).
    var bridgeAgentId: String?
    /// User-selected preferred transport (e.g. "tailscale-serve", "cloudflare", "local").
    var preferredTransport: String?

    /// User-selected ACP protocol version mode for this agent.
    var acpVersionMode: ACPVersionMode

    /// Persistent background hue for AgentIdenticon (0.0–1.0, SwiftUI hue space).
    var colorHue: Float

    // Auth status — populated after each successful connection if the agent
    // advertises auth/status support. nil means unknown (agent doesn't support it).
    var isAuthenticated: Bool? = nil
    var authMessage: String? = nil

    // AI agent spawn error — set when bridge/agentError is received.
    // Transport is reachable but the AI process failed to start (e.g. bad command).
    // nil = no known error. Non-nil = orange warning indicator in the UI.
    var agentCommandError: String? = nil

    // Current AI agent command received from bridge/identify. Transient — not persisted
    // in CoreData; cleared on app restart and re-populated on the next connection.
    var agentCommand: String? = nil

    // Current working directory received from bridge/identify. Transient — not persisted
    // in CoreData; cleared on app restart and re-populated on the next connection.
    var agentCwd: String? = nil

    init(
        id: String,
        name: String,
        url: String,
        capabilities: [String: String] = [:],
        status: ConnectionStatus = .disconnected,
        activeSessionId: String? = nil,
        sessionStartedAt: Date? = nil,
        supportsLoadSession: Bool = false,
        colorHue: Float = 0.625,
        bridgeAgentId: String? = nil,
        preferredTransport: String? = nil,
        acpVersionMode: ACPVersionMode = .auto
    ) {
        self.id = id
        self.name = name
        self.url = url
        self.capabilities = capabilities
        self.status = status
        self.activeSessionId = activeSessionId
        self.sessionStartedAt = sessionStartedAt
        self.supportsLoadSession = supportsLoadSession
        self.colorHue = colorHue
        self.bridgeAgentId = bridgeAgentId
        self.preferredTransport = preferredTransport
        self.acpVersionMode = acpVersionMode
    }
}
