import Foundation

struct Conversation: Codable {
    let agentId: String
    /// The thread (ACP session) ID this conversation belongs to.
    let threadId: String
    var messages: [Message]
    var unreadCount: Int
    var lastActivity: Date

    init(agentId: String, threadId: String, messages: [Message] = [], unreadCount: Int = 0, lastActivity: Date = Date()) {
        self.agentId = agentId
        self.threadId = threadId
        self.messages = messages
        self.unreadCount = unreadCount
        self.lastActivity = lastActivity
    }
}
