//  AgentManagerThreadTests.swift
//
//  Tests for thread management state in AgentManager: activeThreadIds,
//  threadsByAgent, conversations, and their isolation guarantees.

import XCTest
@testable import Aptove

@MainActor
final class AgentManagerThreadTests: XCTestCase {

    var agentManager: AgentManager!

    override func setUp() {
        super.setUp()
        let stack = CoreDataStack.makeInMemory()
        let repo = AgentRepository(coreDataStack: stack)
        agentManager = AgentManager(repository: repo)
    }

    override func tearDown() {
        agentManager = nil
        super.tearDown()
    }

    // MARK: - Helpers

    private func seedThread(agentId: String, threadId: String, withMessages: [Message] = []) {
        let thread = ConversationThread(
            id: threadId, agentId: agentId, title: nil,
            createdAt: Date(), lastActivity: Date(), isDefault: false
        )
        agentManager.threadsByAgent[agentId, default: []].append(thread)
        agentManager.conversations[threadId] = Conversation(
            agentId: agentId, threadId: threadId, messages: withMessages
        )
    }

    private func makeMessage(id: String = UUID().uuidString, text: String, sender: MessageSender = .agent) -> Message {
        Message(id: id, text: text, sender: sender)
    }

    // MARK: - Active Thread ID State

    func testActiveThreadIdIsNilByDefault() {
        XCTAssertNil(agentManager.activeThreadIds["agent-1"])
    }

    func testActiveThreadIdCanBeSet() {
        agentManager.activeThreadIds["agent-1"] = "thread-1"
        XCTAssertEqual(agentManager.activeThreadIds["agent-1"], "thread-1")
    }

    func testActiveThreadIdsAreIsolatedByAgent() {
        agentManager.activeThreadIds["agent-1"] = "thread-a"
        agentManager.activeThreadIds["agent-2"] = "thread-b"

        XCTAssertEqual(agentManager.activeThreadIds["agent-1"], "thread-a")
        XCTAssertEqual(agentManager.activeThreadIds["agent-2"], "thread-b")
    }

    // MARK: - Conversation Routing Isolation

    func testConversationsAreKeyedByThreadId() {
        seedThread(agentId: "agent-1", threadId: "thread-a", withMessages: [
            makeMessage(text: "Hello from thread A")
        ])
        seedThread(agentId: "agent-1", threadId: "thread-b", withMessages: [
            makeMessage(text: "Hello from thread B")
        ])

        let convA = agentManager.conversations["thread-a"]
        let convB = agentManager.conversations["thread-b"]

        XCTAssertEqual(convA?.messages.count, 1)
        XCTAssertEqual(convA?.messages.first?.text, "Hello from thread A")
        XCTAssertEqual(convB?.messages.count, 1)
        XCTAssertEqual(convB?.messages.first?.text, "Hello from thread B")
    }

    func testAppendingMessageToOneThreadDoesNotAffectAnother() {
        seedThread(agentId: "agent-1", threadId: "thread-a")
        seedThread(agentId: "agent-1", threadId: "thread-b")

        // Append a message to thread-a
        agentManager.conversations["thread-a"]?.messages.append(
            makeMessage(text: "New message in A")
        )

        XCTAssertEqual(agentManager.conversations["thread-a"]?.messages.count, 1)
        XCTAssertEqual(agentManager.conversations["thread-b"]?.messages.count, 0)
    }

    func testActiveConversationReturnsCorrectThread() {
        seedThread(agentId: "agent-1", threadId: "thread-a", withMessages: [
            makeMessage(text: "A")
        ])
        seedThread(agentId: "agent-1", threadId: "thread-b", withMessages: [
            makeMessage(text: "B")
        ])
        agentManager.activeThreadIds["agent-1"] = "thread-b"

        let active = agentManager.activeConversation(for: "agent-1")
        XCTAssertEqual(active?.threadId, "thread-b")
        XCTAssertEqual(active?.messages.first?.text, "B")
    }

    func testActiveConversationReturnsNilWhenNoActiveThread() {
        seedThread(agentId: "agent-1", threadId: "thread-a")
        // No activeThreadIds set

        let active = agentManager.activeConversation(for: "agent-1")
        XCTAssertNil(active)
    }

    // MARK: - Thread-by-Agent Isolation

    func testThreadsByAgentAreIsolated() {
        seedThread(agentId: "agent-1", threadId: "t1")
        seedThread(agentId: "agent-1", threadId: "t2")
        seedThread(agentId: "agent-2", threadId: "t3")

        XCTAssertEqual(agentManager.threadsByAgent["agent-1"]?.count, 2)
        XCTAssertEqual(agentManager.threadsByAgent["agent-2"]?.count, 1)
        XCTAssertTrue(agentManager.threadsByAgent["agent-1"]?.allSatisfy { $0.agentId == "agent-1" } ?? false)
    }

    // MARK: - Conversation Thread ID Consistency

    func testConversationThreadIdMatchesKey() {
        seedThread(agentId: "agent-1", threadId: "session-123")

        let conv = agentManager.conversations["session-123"]
        XCTAssertEqual(conv?.threadId, "session-123")
        XCTAssertEqual(conv?.agentId, "agent-1")
    }

    // MARK: - switchThread Guards

    func testSwitchThreadRejectsUnknownThreadId() async {
        seedThread(agentId: "agent-1", threadId: "thread-a")
        agentManager.activeThreadIds["agent-1"] = "thread-a"

        // Attempt to switch to a thread that doesn't exist
        await agentManager.switchThread(to: "nonexistent", for: "agent-1")

        // Should remain on the original thread
        XCTAssertEqual(agentManager.activeThreadIds["agent-1"], "thread-a")
    }

    func testSwitchThreadNoOpWhenAlreadyActive() async {
        seedThread(agentId: "agent-1", threadId: "thread-a")
        agentManager.activeThreadIds["agent-1"] = "thread-a"

        // Switch to the same thread — should be a no-op
        await agentManager.switchThread(to: "thread-a", for: "agent-1")

        XCTAssertEqual(agentManager.activeThreadIds["agent-1"], "thread-a")
    }

    func testSwitchThreadUpdatesActiveThreadId() async {
        seedThread(agentId: "agent-1", threadId: "thread-a")
        seedThread(agentId: "agent-1", threadId: "thread-b")
        agentManager.activeThreadIds["agent-1"] = "thread-a"

        await agentManager.switchThread(to: "thread-b", for: "agent-1")

        XCTAssertEqual(agentManager.activeThreadIds["agent-1"], "thread-b")
    }

    // MARK: - Conversation Model

    func testNewConversationStartsEmpty() {
        seedThread(agentId: "agent-1", threadId: "thread-a")

        let conv = agentManager.conversations["thread-a"]
        XCTAssertNotNil(conv)
        XCTAssertTrue(conv?.messages.isEmpty ?? false)
        XCTAssertEqual(conv?.unreadCount, 0)
    }

    func testConversationPreservesAgentId() {
        seedThread(agentId: "agent-1", threadId: "thread-a")
        seedThread(agentId: "agent-2", threadId: "thread-b")

        XCTAssertEqual(agentManager.conversations["thread-a"]?.agentId, "agent-1")
        XCTAssertEqual(agentManager.conversations["thread-b"]?.agentId, "agent-2")
    }

    // MARK: - Delete Thread

    func testDeleteThreadRemovesConversation() async {
        agentManager.repository.addAgent(agentId: "agent-1", name: "Test", url: "wss://localhost", protocolVersion: "1")
        seedThread(agentId: "agent-1", threadId: "thread-a")
        seedThread(agentId: "agent-1", threadId: "thread-b")
        agentManager.activeThreadIds["agent-1"] = "thread-a"

        await agentManager.deleteThread(threadId: "thread-b", for: "agent-1")

        XCTAssertNil(agentManager.conversations["thread-b"])
        XCTAssertFalse(agentManager.threadsByAgent["agent-1"]?.contains(where: { $0.id == "thread-b" }) ?? true)
        // Active thread should be unchanged
        XCTAssertEqual(agentManager.activeThreadIds["agent-1"], "thread-a")
    }

    func testDeleteActiveThreadSwitchesToNextThread() async {
        agentManager.repository.addAgent(agentId: "agent-1", name: "Test", url: "wss://localhost", protocolVersion: "1")
        seedThread(agentId: "agent-1", threadId: "thread-a")
        seedThread(agentId: "agent-1", threadId: "thread-b")
        agentManager.activeThreadIds["agent-1"] = "thread-a"

        await agentManager.deleteThread(threadId: "thread-a", for: "agent-1")

        // Should have switched to the remaining thread
        XCTAssertNil(agentManager.conversations["thread-a"])
        XCTAssertEqual(agentManager.activeThreadIds["agent-1"], "thread-b")
    }

    func testDeleteLastThreadClearsActiveThreadId() async {
        agentManager.repository.addAgent(agentId: "agent-1", name: "Test", url: "wss://localhost", protocolVersion: "1")
        seedThread(agentId: "agent-1", threadId: "thread-only")
        agentManager.activeThreadIds["agent-1"] = "thread-only"

        await agentManager.deleteThread(threadId: "thread-only", for: "agent-1")

        XCTAssertNil(agentManager.activeThreadIds["agent-1"])
        XCTAssertNil(agentManager.conversations["thread-only"])
    }
}
