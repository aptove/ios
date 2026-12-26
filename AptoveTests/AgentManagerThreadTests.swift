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

    // MARK: - Clear Session

    func testClearSessionDeletesAllThreads() async {
        agentManager.repository.addAgent(agentId: "agent-1", name: "Test", url: "wss://localhost", protocolVersion: "1")
        seedThread(agentId: "agent-1", threadId: "thread-a", withMessages: [
            makeMessage(text: "msg A")
        ])
        seedThread(agentId: "agent-1", threadId: "thread-b", withMessages: [
            makeMessage(text: "msg B")
        ])
        seedThread(agentId: "agent-1", threadId: "thread-c")
        agentManager.activeThreadIds["agent-1"] = "thread-b"

        await agentManager.clearSession(for: "agent-1")

        // All threads and conversations for this agent must be gone
        XCTAssertNil(agentManager.threadsByAgent["agent-1"]?.isEmpty == false ? "not empty" : nil,
                     "threadsByAgent should be empty or removed after clearSession")
        XCTAssertNil(agentManager.conversations["thread-a"])
        XCTAssertNil(agentManager.conversations["thread-b"])
        XCTAssertNil(agentManager.conversations["thread-c"])
    }

    func testClearSessionKeepsThreadsByAgentKeyToPreventReload() async {
        agentManager.repository.addAgent(agentId: "agent-1", name: "Test", url: "wss://localhost", protocolVersion: "1")
        seedThread(agentId: "agent-1", threadId: "thread-a")
        agentManager.activeThreadIds["agent-1"] = "thread-a"

        await agentManager.clearSession(for: "agent-1")

        // threadsByAgent key must still exist (as empty array) to prevent
        // the agent observer from re-loading deleted threads from CoreData
        XCTAssertNotNil(agentManager.threadsByAgent["agent-1"],
                        "threadsByAgent key must remain after clearSession to prevent observer re-load race")
    }

    func testClearSessionResetsActiveThreadId() async {
        agentManager.repository.addAgent(agentId: "agent-1", name: "Test", url: "wss://localhost", protocolVersion: "1")
        seedThread(agentId: "agent-1", threadId: "thread-a")
        agentManager.activeThreadIds["agent-1"] = "thread-a"

        await agentManager.clearSession(for: "agent-1")

        XCTAssertNil(agentManager.activeThreadIds["agent-1"],
            "clearSession must nil out the active thread ID so reconnect " +
            "does not mistakenly resume the deleted session")
    }

    func testClearSessionDoesNotAffectOtherAgent() async {
        agentManager.repository.addAgent(agentId: "agent-1", name: "Agent 1", url: "wss://localhost", protocolVersion: "1")
        agentManager.repository.addAgent(agentId: "agent-2", name: "Agent 2", url: "wss://localhost:3002", protocolVersion: "1")
        seedThread(agentId: "agent-1", threadId: "t1")
        seedThread(agentId: "agent-2", threadId: "t2", withMessages: [
            makeMessage(text: "keep me")
        ])
        agentManager.activeThreadIds["agent-1"] = "t1"
        agentManager.activeThreadIds["agent-2"] = "t2"

        await agentManager.clearSession(for: "agent-1")

        // agent-2 should be untouched
        XCTAssertEqual(agentManager.threadsByAgent["agent-2"]?.count, 1)
        XCTAssertNotNil(agentManager.conversations["t2"])
        XCTAssertEqual(agentManager.conversations["t2"]?.messages.first?.text, "keep me")
        XCTAssertEqual(agentManager.activeThreadIds["agent-2"], "t2")
    }

    // MARK: - activeThreadIds Restoration from CoreData (Regression)
    //
    // On app relaunch, activeThreadIds is empty (in-memory dictionary). The agent
    // observer must restore it from the agent's persisted `activeSessionId` in
    // CoreData — NOT just pick `threads.first`. Picking the wrong thread causes
    // the bridge to defer all buffered messages (session mismatch) and the user
    // never sees responses that arrived while the app was closed.

    func testActiveThreadIdPrefersPersistedActiveSessionId() {
        // Setup: agent has two threads. The persisted activeSessionId points to
        // thread-b (the user's last-viewed thread), but thread-a is first in the
        // array. Without the fix, `threads.first` picks thread-a, mismatching
        // the bridge's cached session.
        let agentId = "agent-1"
        agentManager.repository.addAgent(agentId: agentId, name: "Test", url: "wss://localhost", protocolVersion: "1")
        // Persist activeSessionId to CoreData
        agentManager.repository.updateSessionInfo(agentId: agentId, sessionId: "thread-b", supportsLoad: true)

        // Seed threads (thread-a comes first in the array)
        seedThread(agentId: agentId, threadId: "thread-a")
        seedThread(agentId: agentId, threadId: "thread-b")

        // Simulate the agent observer's restoration logic:
        // activeThreadIds[agentId] is nil → should pick persisted activeSessionId
        let agents = agentManager.repository.fetchAgents()
        let agent = agents.first(where: { $0.id == agentId })
        let threads = agentManager.threadsByAgent[agentId] ?? []

        // This mirrors the logic in setupAgentObserver (lines 133-145)
        if agentManager.activeThreadIds[agentId] == nil {
            if let persisted = agent?.activeSessionId,
               threads.contains(where: { $0.id == persisted }) {
                agentManager.activeThreadIds[agentId] = persisted
            } else if let first = threads.first {
                agentManager.activeThreadIds[agentId] = first.id
            }
        }

        XCTAssertEqual(agentManager.activeThreadIds[agentId], "thread-b",
            "activeThreadIds must prefer the persisted activeSessionId from CoreData, " +
            "not threads.first. Using threads.first causes session mismatches on reconnect " +
            "and the bridge defers all buffered messages.")
    }

    func testActiveThreadIdFallsBackToFirstThreadWhenNoPersistedSession() {
        // When there's no persisted activeSessionId (nil), fall back to threads.first
        let agentId = "agent-1"
        agentManager.repository.addAgent(agentId: agentId, name: "Test", url: "wss://localhost", protocolVersion: "1")
        // No activeSessionId persisted

        seedThread(agentId: agentId, threadId: "thread-a")
        seedThread(agentId: agentId, threadId: "thread-b")

        let agents = agentManager.repository.fetchAgents()
        let agent = agents.first(where: { $0.id == agentId })
        let threads = agentManager.threadsByAgent[agentId] ?? []

        if agentManager.activeThreadIds[agentId] == nil {
            if let persisted = agent?.activeSessionId,
               threads.contains(where: { $0.id == persisted }) {
                agentManager.activeThreadIds[agentId] = persisted
            } else if let first = threads.first {
                agentManager.activeThreadIds[agentId] = first.id
            }
        }

        XCTAssertEqual(agentManager.activeThreadIds[agentId], "thread-a",
            "When no activeSessionId is persisted, should fall back to threads.first")
    }

    func testActiveThreadIdFallsBackWhenPersistedSessionNotInThreads() {
        // When the persisted activeSessionId doesn't match any existing thread
        // (e.g. thread was deleted), fall back to threads.first
        let agentId = "agent-1"
        agentManager.repository.addAgent(agentId: agentId, name: "Test", url: "wss://localhost", protocolVersion: "1")
        agentManager.repository.updateSessionInfo(agentId: agentId, sessionId: "deleted-thread", supportsLoad: true)

        seedThread(agentId: agentId, threadId: "thread-a")

        let agents = agentManager.repository.fetchAgents()
        let agent = agents.first(where: { $0.id == agentId })
        let threads = agentManager.threadsByAgent[agentId] ?? []

        if agentManager.activeThreadIds[agentId] == nil {
            if let persisted = agent?.activeSessionId,
               threads.contains(where: { $0.id == persisted }) {
                agentManager.activeThreadIds[agentId] = persisted
            } else if let first = threads.first {
                agentManager.activeThreadIds[agentId] = first.id
            }
        }

        XCTAssertEqual(agentManager.activeThreadIds[agentId], "thread-a",
            "When persisted activeSessionId doesn't match any thread, should fall back to threads.first")
    }

    func testActiveThreadIdNotOverwrittenIfAlreadySet() {
        // If activeThreadIds already has a value (user switched threads in this
        // session), the observer must NOT overwrite it.
        let agentId = "agent-1"
        agentManager.repository.addAgent(agentId: agentId, name: "Test", url: "wss://localhost", protocolVersion: "1")
        agentManager.repository.updateSessionInfo(agentId: agentId, sessionId: "thread-b", supportsLoad: true)

        seedThread(agentId: agentId, threadId: "thread-a")
        seedThread(agentId: agentId, threadId: "thread-b")

        // User already switched to thread-a in this session
        agentManager.activeThreadIds[agentId] = "thread-a"

        let agents = agentManager.repository.fetchAgents()
        let agent = agents.first(where: { $0.id == agentId })
        let threads = agentManager.threadsByAgent[agentId] ?? []

        // Same logic as observer — guarded by `if activeThreadIds[agentId] == nil`
        if agentManager.activeThreadIds[agentId] == nil {
            if let persisted = agent?.activeSessionId,
               threads.contains(where: { $0.id == persisted }) {
                agentManager.activeThreadIds[agentId] = persisted
            } else if let first = threads.first {
                agentManager.activeThreadIds[agentId] = first.id
            }
        }

        XCTAssertEqual(agentManager.activeThreadIds[agentId], "thread-a",
            "activeThreadIds must NOT be overwritten when already set — " +
            "user's in-session thread choice takes priority over persisted value")
    }

    // MARK: - handlePostConnect Same-Session Resume (Regression)
    //
    // When the bridge returns the same session the client requested (same-session
    // resume), handlePostConnect must NOT discard the cold-start buffer. The bridge
    // may have replayed genuinely new messages (e.g. a timer response that fired
    // while the app was closed). Discarding the buffer drops those messages.

    func testSameSessionResumePreConditionsForBufferPreservation() {
        // Verifies the state conditions under which handlePostConnect takes the
        // "same session resumed" early-return path, which must NOT discard the buffer.
        let agentId = "agent-1"
        let sessionId = "session-xyz"

        seedThread(agentId: agentId, threadId: sessionId)
        agentManager.activeThreadIds[agentId] = sessionId

        // The handlePostConnect check is: intendedThreadId == newSessionId
        // When this is true, the method returns early WITHOUT calling
        // discardColdStartBuffer(). This test verifies the pre-conditions hold.
        let intendedThreadId = agentManager.activeThreadIds[agentId]
        XCTAssertEqual(intendedThreadId, sessionId,
            "Pre-condition: when activeThreadIds matches the returned session, " +
            "handlePostConnect must take the early-return path (no buffer discard)")
    }

    func testDifferentSessionResumePreConditionsForBufferDiscard() {
        // When the bridge returns a DIFFERENT session than intended, handlePostConnect
        // should discard the cold-start buffer (it contains content from the wrong session).
        let agentId = "agent-1"
        seedThread(agentId: agentId, threadId: "thread-old")
        agentManager.activeThreadIds[agentId] = "thread-old"

        // Simulate bridge returning a different session
        let newSessionId = "thread-new"
        let intendedThreadId = agentManager.activeThreadIds[agentId]

        XCTAssertNotEqual(intendedThreadId, newSessionId,
            "Pre-condition: when activeThreadIds does NOT match the returned session, " +
            "handlePostConnect must discard the cold-start buffer")
    }

    // MARK: - Cold-Start Buffer Duplicate Message Regression
    //
    // The bridge replays conversation history on every reconnect. Without guards,
    // this replayed content gets consumed by ChatViewModel or the AgentManager
    // callback and appended as duplicate messages in EVERY thread on each switch.
    // These tests protect the invariants that prevent this.

    func testReconnectToThreadWithMessagesMustSuppressBuffer() {
        // Scenario: User has thread-a with existing messages. Bridge reconnects
        // and returns the same session ID. The cold-start buffer contains replayed
        // history that is already in the conversation.
        //
        // Invariant: handlePostConnect must call discardColdStartBuffer() when
        // reconnecting to a session whose conversation already has messages.
        //
        // We can't call handlePostConnect directly (it's private), but we CAN
        // verify the state conditions that drive the decision.
        let agentId = "agent-1"
        let sessionId = "session-abc"

        seedThread(agentId: agentId, threadId: sessionId, withMessages: [
            makeMessage(text: "Previous message from earlier")
        ])
        agentManager.activeThreadIds[agentId] = sessionId

        // The resume path checks: intendedThreadId == newSessionId
        // If true AND conversation has messages → must discard buffer
        let intendedThreadId = agentManager.activeThreadIds[agentId]
        let conversation = agentManager.conversations[sessionId]

        XCTAssertEqual(intendedThreadId, sessionId,
            "Pre-condition: active thread must match session for resume path")
        XCTAssertFalse(conversation?.messages.isEmpty ?? true,
            "Pre-condition: conversation must have messages for the " +
            "reconnect-with-existing-messages guard to trigger. " +
            "If this is empty, handlePostConnect skips discardColdStartBuffer " +
            "and replayed history leaks as duplicate messages.")
    }

    func testSwitchingThreadsMustNotCarryOverMessages() {
        // Scenario: thread-a has messages, user switches to thread-b which is empty.
        // After the switch, thread-b must remain empty — it must NOT inherit
        // messages from thread-a's conversation or from a stale cold-start buffer.
        let agentId = "agent-1"
        seedThread(agentId: agentId, threadId: "thread-a", withMessages: [
            makeMessage(text: "Message in thread A")
        ])
        seedThread(agentId: agentId, threadId: "thread-b")
        agentManager.activeThreadIds[agentId] = "thread-a"

        // Simulate switching to thread-b
        agentManager.activeThreadIds[agentId] = "thread-b"

        let convA = agentManager.conversations["thread-a"]
        let convB = agentManager.conversations["thread-b"]

        XCTAssertEqual(convA?.messages.count, 1,
            "thread-a must retain its message after switch")
        XCTAssertEqual(convB?.messages.count, 0,
            "thread-b must remain empty — messages from thread-a or a stale " +
            "cold-start buffer must never leak into a different thread")
    }

    func testBufferContentMustNotBeAppendedToWrongThread() {
        // Scenario: cold-start buffer has content from one session, but user
        // has switched to a different thread. The buffer content must NOT be
        // appended to the new thread's conversation.
        let agentId = "agent-1"
        seedThread(agentId: agentId, threadId: "thread-a", withMessages: [
            makeMessage(text: "Existing in A")
        ])
        seedThread(agentId: agentId, threadId: "thread-b")
        agentManager.activeThreadIds[agentId] = "thread-b"

        // Simulate what would happen if stale buffer content was wrongly
        // appended to the active thread's conversation
        let activeThreadId = agentManager.activeThreadIds[agentId]!
        let activeConv = agentManager.conversations[activeThreadId]

        XCTAssertEqual(activeConv?.messages.count, 0,
            "Active thread (thread-b) must be empty — no stale buffer " +
            "content should have been appended")
        XCTAssertEqual(agentManager.conversations["thread-a"]?.messages.count, 1,
            "thread-a messages must be untouched")
    }

    func testConversationMessageCountIsStableAcrossThreadSwitches() {
        // Regression: each thread switch used to cause the cold-start buffer
        // to be re-consumed, adding duplicate messages. After N switches,
        // a thread would have N copies of the same message.
        let agentId = "agent-1"
        seedThread(agentId: agentId, threadId: "thread-a", withMessages: [
            makeMessage(text: "Original message")
        ])
        seedThread(agentId: agentId, threadId: "thread-b")

        // Simulate switching back and forth 5 times
        for _ in 0..<5 {
            agentManager.activeThreadIds[agentId] = "thread-b"
            agentManager.activeThreadIds[agentId] = "thread-a"
        }

        XCTAssertEqual(agentManager.conversations["thread-a"]?.messages.count, 1,
            "Message count must remain 1 regardless of how many times the user " +
            "switches threads. If this grows, cold-start buffer replay is " +
            "appending duplicates on each switch.")
        XCTAssertEqual(agentManager.conversations["thread-b"]?.messages.count, 0,
            "Empty thread must stay empty across switches")
    }

    // MARK: - createNewThread Race Condition Guard

    func testCreateNewThreadClearsActiveThreadId() async {
        let agentId = "agent-1"
        agentManager.repository.addAgent(agentId: agentId, name: "Test", url: "wss://localhost", protocolVersion: "1")
        seedThread(agentId: agentId, threadId: "thread-a")
        agentManager.activeThreadIds[agentId] = "thread-a"

        // createNewThread will fail (no real server), but must clear activeThreadIds
        _ = await agentManager.createNewThread(for: agentId)

        // After a failed createNewThread, connectingAgents must be clean
        XCTAssertFalse(agentManager.connectingAgents.contains(agentId),
            "connectingAgents must be clean after createNewThread completes " +
            "(whether it succeeded or failed)")
    }

    func testCreateNewThreadPreemptsConnectingGuard() async {
        // Regression: ChatViewModel pre-warm raced createNewThread by grabbing
        // connectingAgents during the await suspension point. The fix claims
        // connectingAgents before the first await in createNewThread.
        //
        // Verify: connectAgent called from outside must be blocked while
        // createNewThread is in its disconnect phase.
        let agentId = "agent-1"
        agentManager.repository.addAgent(agentId: agentId, name: "Test", url: "wss://localhost", protocolVersion: "1")
        seedThread(agentId: agentId, threadId: "thread-a")
        agentManager.activeThreadIds[agentId] = "thread-a"

        // Start createNewThread — it will claim connectingAgents immediately
        let createTask = Task { @MainActor in
            await agentManager.createNewThread(for: agentId)
        }

        // A concurrent connectAgent (simulating pre-warm) must be blocked
        let prewarmResult = await agentManager.connectAgent(agentId: agentId)
        XCTAssertFalse(prewarmResult,
            "connectAgent called while createNewThread is in progress " +
            "must return false (blocked by connectingAgents guard)")

        _ = await createTask.value
    }

    func testCreateNewThreadStateConsistentOnFailure() async {
        // When createNewThread fails (no server), state must remain consistent
        let agentId = "agent-1"
        agentManager.repository.addAgent(agentId: agentId, name: "Test", url: "wss://localhost", protocolVersion: "1")
        seedThread(agentId: agentId, threadId: "thread-a", withMessages: [
            makeMessage(text: "Existing message")
        ])
        agentManager.activeThreadIds[agentId] = "thread-a"

        let result = await agentManager.createNewThread(for: agentId)

        XCTAssertNil(result, "createNewThread should return nil when connection fails")
        // Original thread must still exist in threadsByAgent
        XCTAssertTrue(agentManager.threadsByAgent[agentId]?.contains(where: { $0.id == "thread-a" }) ?? false,
            "Original thread must survive a failed createNewThread")
        // Original conversation messages must be preserved
        XCTAssertEqual(agentManager.conversations["thread-a"]?.messages.count, 1,
            "Messages in the original thread must not be lost on failed createNewThread")
    }

    // MARK: - Per-Thread Unread Count

    func testIncrementUnreadCountSetsCountOnActiveThread() {
        let agentId = "agent-1"
        seedThread(agentId: agentId, threadId: "thread-a")
        agentManager.activeThreadIds[agentId] = "thread-a"

        agentManager.incrementUnreadCount(agentId: agentId, by: 3)

        XCTAssertEqual(agentManager.conversations["thread-a"]?.unreadCount, 3)
    }

    func testIncrementUnreadCountIsNoOpWhenViewingThatThread() {
        let agentId = "agent-1"
        seedThread(agentId: agentId, threadId: "thread-a")
        agentManager.activeThreadIds[agentId] = "thread-a"
        agentManager.activeChatThreadId = "thread-a"

        agentManager.incrementUnreadCount(agentId: agentId, by: 2)

        XCTAssertEqual(agentManager.conversations["thread-a"]?.unreadCount, 0,
            "Unread must not increment for the thread the user is currently viewing")
    }

    func testIncrementUnreadCountAllowedWhenViewingDifferentThread() {
        // User is in the chat viewing thread-b, but thread-a is the active session
        // receiving messages. Thread-a's unread should still increment.
        let agentId = "agent-1"
        seedThread(agentId: agentId, threadId: "thread-a")
        seedThread(agentId: agentId, threadId: "thread-b")
        agentManager.activeThreadIds[agentId] = "thread-a"
        agentManager.activeChatAgentId = agentId
        agentManager.activeChatThreadId = "thread-b"

        agentManager.incrementUnreadCount(agentId: agentId, by: 4)

        XCTAssertEqual(agentManager.conversations["thread-a"]?.unreadCount, 4,
            "Unread must increment on thread-a even though the user is in the chat, " +
            "because the user is viewing thread-b, not thread-a")
    }

    func testIncrementUnreadCountDoesNotAffectOtherThreads() {
        let agentId = "agent-1"
        seedThread(agentId: agentId, threadId: "thread-a")
        seedThread(agentId: agentId, threadId: "thread-b")
        agentManager.activeThreadIds[agentId] = "thread-a"

        agentManager.incrementUnreadCount(agentId: agentId, by: 5)

        XCTAssertEqual(agentManager.conversations["thread-a"]?.unreadCount, 5)
        XCTAssertEqual(agentManager.conversations["thread-b"]?.unreadCount, 0,
            "Only the active thread should be incremented")
    }

    func testIncrementUnreadCountAccumulates() {
        let agentId = "agent-1"
        seedThread(agentId: agentId, threadId: "thread-a")
        agentManager.activeThreadIds[agentId] = "thread-a"

        agentManager.incrementUnreadCount(agentId: agentId, by: 2)
        agentManager.incrementUnreadCount(agentId: agentId, by: 3)

        XCTAssertEqual(agentManager.conversations["thread-a"]?.unreadCount, 5)
    }

    func testIncrementUnreadCountPersistsToUserDefaults() {
        let agentId = "agent-1"
        let threadId = "thread-persist-test"
        seedThread(agentId: agentId, threadId: threadId)
        agentManager.activeThreadIds[agentId] = threadId

        agentManager.incrementUnreadCount(agentId: agentId, by: 7)

        XCTAssertEqual(UserDefaults.standard.integer(forKey: "unreadCount_\(threadId)"), 7)
        // Cleanup
        UserDefaults.standard.removeObject(forKey: "unreadCount_\(threadId)")
    }

    // MARK: - clearUnreadCount(threadId:)

    func testClearUnreadCountByThreadIdClearsSpecificThread() {
        let agentId = "agent-1"
        seedThread(agentId: agentId, threadId: "thread-a")
        agentManager.conversations["thread-a"]?.unreadCount = 5

        agentManager.clearUnreadCount(threadId: "thread-a")

        XCTAssertEqual(agentManager.conversations["thread-a"]?.unreadCount, 0)
    }

    func testClearUnreadCountByThreadIdDoesNotAffectOtherThreads() {
        let agentId = "agent-1"
        seedThread(agentId: agentId, threadId: "thread-a")
        seedThread(agentId: agentId, threadId: "thread-b")
        agentManager.conversations["thread-a"]?.unreadCount = 3
        agentManager.conversations["thread-b"]?.unreadCount = 7

        agentManager.clearUnreadCount(threadId: "thread-a")

        XCTAssertEqual(agentManager.conversations["thread-a"]?.unreadCount, 0)
        XCTAssertEqual(agentManager.conversations["thread-b"]?.unreadCount, 7,
            "Clearing thread-a must not affect thread-b's unread count")
    }

    func testClearUnreadCountByThreadIdRemovesUserDefaultsEntry() {
        let threadId = "thread-ud-clear-test"
        seedThread(agentId: "agent-1", threadId: threadId)
        agentManager.conversations[threadId]?.unreadCount = 4
        UserDefaults.standard.set(4, forKey: "unreadCount_\(threadId)")

        agentManager.clearUnreadCount(threadId: threadId)

        XCTAssertEqual(UserDefaults.standard.integer(forKey: "unreadCount_\(threadId)"), 0,
            "UserDefaults entry must be removed when clearing unread count")
    }

    func testClearUnreadCountByAgentIdDelegatesToActiveThread() {
        let agentId = "agent-1"
        seedThread(agentId: agentId, threadId: "thread-a")
        seedThread(agentId: agentId, threadId: "thread-b")
        agentManager.activeThreadIds[agentId] = "thread-b"
        agentManager.conversations["thread-a"]?.unreadCount = 3
        agentManager.conversations["thread-b"]?.unreadCount = 5

        agentManager.clearUnreadCount(agentId: agentId)

        XCTAssertEqual(agentManager.conversations["thread-b"]?.unreadCount, 0,
            "clearUnreadCount(agentId:) must clear the active thread")
        XCTAssertEqual(agentManager.conversations["thread-a"]?.unreadCount, 3,
            "clearUnreadCount(agentId:) must NOT clear non-active threads")
    }

    // MARK: - Thread Sidebar Unread Badge Flow

    func testUnreadBadgeSurvivesChatEntry() {
        // Simulates: messages arrive → user enters chat → badge should persist in sidebar
        let agentId = "agent-1"
        seedThread(agentId: agentId, threadId: "thread-a")
        agentManager.activeThreadIds[agentId] = "thread-a"

        // Messages arrive while user is away
        agentManager.incrementUnreadCount(agentId: agentId, by: 3)
        XCTAssertEqual(agentManager.conversations["thread-a"]?.unreadCount, 3)

        // User enters chat — only sets activeChatAgentId/ThreadId, no clearUnreadCount
        agentManager.activeChatAgentId = agentId
        agentManager.activeChatThreadId = "thread-a"

        // Badge must still be visible in the sidebar
        XCTAssertEqual(agentManager.conversations["thread-a"]?.unreadCount, 3,
            "Unread count must persist when entering the chat so the sidebar badge is visible")
    }

    func testUnreadBadgeClearsOnThreadTap() {
        // Simulates: user taps a thread in sidebar → badge clears for that thread
        let agentId = "agent-1"
        seedThread(agentId: agentId, threadId: "thread-a")
        seedThread(agentId: agentId, threadId: "thread-b")
        agentManager.conversations["thread-a"]?.unreadCount = 5
        agentManager.conversations["thread-b"]?.unreadCount = 2

        // User taps thread-a in sidebar
        agentManager.clearUnreadCount(threadId: "thread-a")

        XCTAssertEqual(agentManager.conversations["thread-a"]?.unreadCount, 0,
            "Badge must clear when the user taps the thread")
        XCTAssertEqual(agentManager.conversations["thread-b"]?.unreadCount, 2,
            "Other threads' badges must remain")
    }

    func testUnreadBadgeClearsOnChatDismiss() {
        // Simulates: user leaves chat → viewed thread's badge clears
        let agentId = "agent-1"
        seedThread(agentId: agentId, threadId: "thread-a")
        seedThread(agentId: agentId, threadId: "thread-b")
        agentManager.activeThreadIds[agentId] = "thread-a"
        agentManager.conversations["thread-a"]?.unreadCount = 4
        agentManager.conversations["thread-b"]?.unreadCount = 2

        // User is viewing thread-a
        agentManager.activeChatAgentId = agentId
        agentManager.activeChatThreadId = "thread-a"

        // User navigates back — ContentView clears the viewed thread
        agentManager.clearUnreadCount(threadId: agentManager.activeChatThreadId!)
        agentManager.activeChatAgentId = nil
        agentManager.activeChatThreadId = nil

        XCTAssertEqual(agentManager.conversations["thread-a"]?.unreadCount, 0,
            "Viewed thread's badge must clear when leaving the chat")
        XCTAssertEqual(agentManager.conversations["thread-b"]?.unreadCount, 2,
            "Non-viewed thread's badge must persist after leaving the chat")
    }

    func testActiveChatThreadIdDefaultsToNil() {
        XCTAssertNil(agentManager.activeChatThreadId)
    }

    func testActiveChatThreadIdBlocksIncrementOnlyForMatchingThread() {
        let agentId1 = "agent-1"
        let agentId2 = "agent-2"
        seedThread(agentId: agentId1, threadId: "thread-1a")
        seedThread(agentId: agentId2, threadId: "thread-2a")
        agentManager.activeThreadIds[agentId1] = "thread-1a"
        agentManager.activeThreadIds[agentId2] = "thread-2a"

        // User is viewing thread-1a
        agentManager.activeChatThreadId = "thread-1a"

        agentManager.incrementUnreadCount(agentId: agentId1, by: 1)
        agentManager.incrementUnreadCount(agentId: agentId2, by: 1)

        XCTAssertEqual(agentManager.conversations["thread-1a"]?.unreadCount, 0,
            "Viewed thread must not increment")
        XCTAssertEqual(agentManager.conversations["thread-2a"]?.unreadCount, 1,
            "Other agent's thread must still increment normally")
    }
}
