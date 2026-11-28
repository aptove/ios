import Foundation
import CoreData

extension AgentEntity {
    /// Convert this CoreData AgentEntity to an Agent struct for use in ViewModels
    func toModel() -> Agent {
        let versionMode = acpVersionMode.flatMap { ACPVersionMode(rawValue: $0) } ?? .auto
        // colorHue was stored as 0–360 (hash-based) before the random-hue feature;
        // normalize legacy values so Color(hue:) receives a valid 0–1 input.
        let normalizedHue = colorHue > 1.0 ? colorHue / 360.0 : colorHue
        return Agent(
            id: agentId ?? UUID().uuidString,
            name: name ?? "Unknown Agent",
            url: url ?? "",
            capabilities: parseCapabilities(),
            status: toModelStatus(),
            activeSessionId: activeSessionId,
            sessionStartedAt: sessionStartedAt,
            supportsLoadSession: supportsLoadSession,
            colorHue: normalizedHue,
            bridgeAgentId: bridgeAgentId,
            preferredTransport: preferredTransport,
            acpVersionMode: versionMode
        )
    }

    /// Parse JSON capabilities string to dictionary
    private func parseCapabilities() -> [String: String] {
        guard let capabilitiesString = capabilities,
              let data = capabilitiesString.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
            return [:]
        }
        return json
    }

    /// Convert CoreData ConnectionStatus to Agent struct's ConnectionStatus enum
    private func toModelStatus() -> ConnectionStatus {
        switch status {
        case .connected:
            return .connected
        case .disconnected, .reconnecting:
            return .disconnected
        }
    }
}
