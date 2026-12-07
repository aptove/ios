import Foundation

struct ConversationThread: Identifiable, Codable, Equatable {
    /// The thread ID, which is also the ACP sessionId.
    let id: String
    let agentId: String
    var title: String?
    var createdAt: Date
    var lastActivity: Date
    /// True for the thread automatically created to hold pre-threading messages.
    var isDefault: Bool

    /// User-visible title: explicit title, or a formatted creation date.
    var displayTitle: String {
        if let t = title, !t.isEmpty { return t }
        return Self.dateFormatter.string(from: createdAt)
    }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()
}

extension ThreadEntity {
    func toModel() -> ConversationThread {
        ConversationThread(
            id: threadId ?? UUID().uuidString,
            agentId: agentId ?? "",
            title: title,
            createdAt: createdAt ?? Date(),
            lastActivity: lastActivity ?? Date(),
            isDefault: isDefault
        )
    }
}
