import Foundation
import CoreData

@objc(AgentEntity)
public class AgentEntity: NSManagedObject {
    /// Computed property for connection status with type safety
    var status: ConnectionStatus {
        get {
            switch connectionStatus {
            case "CONNECTED": return .connected
            case "RECONNECTING": return .reconnecting
            case "DISCONNECTED", nil: return .disconnected
            default: return .disconnected
            }
        }
        set {
            switch newValue {
            case .connected: connectionStatus = "CONNECTED"
            case .disconnected: connectionStatus = "DISCONNECTED"
            case .reconnecting: connectionStatus = "RECONNECTING"
            }
        }
    }

    /// Assigns a random colorHue (0–1) at creation time, excluding status-ring colors
    /// (green ~0.25–0.42, orange ~0.03–0.14) and achromatic colors (handled by high saturation).
    func updateColorHue() {
        colorHue = AgentEntity.randomColorHue()
    }

    static func randomColorHue() -> Float {
        // Excluded: orange 0.03–0.14, all greens/yellow-greens/cyan-greens 0.20–0.53
        // Safe segments: pure red, yellow, cyan→blue→indigo→violet→magenta→pink
        let segments: [(lo: Float, hi: Float)] = [(0.0, 0.03), (0.14, 0.20), (0.53, 1.0)]
        let totalRange = segments.reduce(0) { $0 + ($1.hi - $1.lo) }
        var r = Float.random(in: 0..<totalRange)
        for seg in segments {
            let len = seg.hi - seg.lo
            if r < len { return seg.lo + r }
            r -= len
        }
        return 0.625 // fallback: blue
    }

    /// Convenience initializer
    convenience init(context: NSManagedObjectContext,
                    agentId: String,
                    name: String,
                    url: String,
                    protocolVersion: String = "1") {
        self.init(context: context)
        self.agentId = agentId
        self.name = name
        self.url = url
        self.protocolVersion = protocolVersion
        self.capabilities = "[]"
        self.connectionStatus = "DISCONNECTED"
        self.createdAt = Date()
        self.supportsLoadSession = false
        updateColorHue()
    }
}
