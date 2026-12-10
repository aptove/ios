import XCTest
@testable import Aptove

/// Tests for the streaming message ordering logic in ChatViewModel.
///
/// When the agent streams a response, an empty placeholder message is created first.
/// Thoughts and tool-status messages may arrive before any text chunks.
/// The placeholder must be relocated to the bottom so that text appears below
/// thoughts/tool-status, keeping chronological order.
///
/// These tests simulate the message-array mutations that `onChunk` / `onThought`
/// / `onToolCall` perform, without requiring a live ACPClientWrapper.
final class MessageOrderingTests: XCTestCase {

    // MARK: - Helpers

    /// Simulates the onThought callback: appends a new thought or accumulates into existing one.
    private func simulateThought(
        _ text: String,
        messages: inout [Message],
        currentThoughtId: inout String?
    ) {
        if let id = currentThoughtId,
           let idx = messages.firstIndex(where: { $0.id == id }) {
            messages[idx] = Message(id: id, text: messages[idx].text + text, sender: .agent, type: .thought, isThinking: true)
        } else {
            let msg = Message(text: text, sender: .agent, type: .thought, isThinking: true)
            messages.append(msg)
            currentThoughtId = msg.id
        }
    }

    /// Simulates the onToolCall callback: appends a new tool status or updates existing one.
    private func simulateToolCall(
        _ title: String,
        messages: inout [Message],
        currentToolId: inout String?
    ) {
        if let id = currentToolId,
           let idx = messages.firstIndex(where: { $0.id == id }) {
            messages[idx] = Message(id: id, text: title, sender: .agent, type: .toolStatus)
        } else {
            let msg = Message(text: title, sender: .agent, type: .toolStatus)
            messages.append(msg)
            currentToolId = msg.id
        }
    }

    /// Simulates the onChunk callback's reordering logic.
    /// Returns the updated agentMessageIndex and accumulatedText.
    private func simulateChunk(
        _ chunk: String,
        messages: inout [Message],
        agentMessageIndex: inout Int,
        accumulatedText: inout String
    ) {
        let trailingArePassive = messages.dropFirst(agentMessageIndex + 1)
            .allSatisfy { $0.type == .thought || $0.type == .toolStatus }

        // Move empty placeholder below passive messages
        if accumulatedText.isEmpty && agentMessageIndex < messages.count - 1 && trailingArePassive {
            let placeholder = messages.remove(at: agentMessageIndex)
            messages.append(placeholder)
            agentMessageIndex = messages.count - 1
        }

        // Seal and start new bubble for non-passive interleaving
        if agentMessageIndex < messages.count - 1 && !accumulatedText.isEmpty && !trailingArePassive {
            messages[agentMessageIndex] = Message(
                id: messages[agentMessageIndex].id,
                text: accumulatedText,
                sender: .agent,
                status: .sent,
                type: .text
            )
            accumulatedText = ""
            let newMsg = Message(text: "", sender: .agent, status: .sending, type: .text)
            messages.append(newMsg)
            agentMessageIndex = messages.count - 1
        }

        accumulatedText += chunk
        if agentMessageIndex < messages.count {
            messages[agentMessageIndex] = Message(
                id: messages[agentMessageIndex].id,
                text: accumulatedText,
                sender: .agent,
                status: .sending,
                type: .text
            )
        }
    }

    // MARK: - Tests

    /// Thought arrives before any text → agent text must appear below the thought.
    func testThoughtBeforeTextMovesPlaceholderDown() {
        let userMsg = Message(text: "Hello", sender: .user, type: .text)
        let agentPlaceholder = Message(text: "", sender: .agent, status: .sending, type: .text)
        var messages = [userMsg, agentPlaceholder]
        var agentMessageIndex = 1
        var accumulatedText = ""
        var currentThoughtId: String?

        // Thought arrives first
        simulateThought("thinking...", messages: &messages, currentThoughtId: &currentThoughtId)
        XCTAssertEqual(messages.count, 3)
        XCTAssertEqual(messages[2].type, .thought, "Thought should be appended at the end")

        // First text chunk arrives
        simulateChunk("Hello!", messages: &messages, agentMessageIndex: &agentMessageIndex, accumulatedText: &accumulatedText)

        // Agent text should now be at the bottom (after thought)
        XCTAssertEqual(agentMessageIndex, 2)
        XCTAssertEqual(messages[0].sender, .user)
        XCTAssertEqual(messages[1].type, .thought)
        XCTAssertEqual(messages[2].type, .text)
        XCTAssertEqual(messages[2].sender, .agent)
        XCTAssertEqual(messages[2].text, "Hello!")
    }

    /// Multiple thoughts arrive before text → agent text below all thoughts.
    func testMultipleThoughtsBeforeTextMovesPlaceholderDown() {
        let userMsg = Message(text: "Hi", sender: .user, type: .text)
        let agentPlaceholder = Message(text: "", sender: .agent, status: .sending, type: .text)
        var messages = [userMsg, agentPlaceholder]
        var agentMessageIndex = 1
        var accumulatedText = ""
        var currentThoughtId: String?

        // Two separate thought blocks
        simulateThought("first thought", messages: &messages, currentThoughtId: &currentThoughtId)
        currentThoughtId = nil // new thought block
        simulateThought("second thought", messages: &messages, currentThoughtId: &currentThoughtId)

        XCTAssertEqual(messages.count, 4) // user + placeholder + 2 thoughts

        // First text chunk
        simulateChunk("response", messages: &messages, agentMessageIndex: &agentMessageIndex, accumulatedText: &accumulatedText)

        XCTAssertEqual(agentMessageIndex, 3)
        XCTAssertEqual(messages[0].sender, .user)
        XCTAssertEqual(messages[1].type, .thought)
        XCTAssertEqual(messages[2].type, .thought)
        XCTAssertEqual(messages[3].type, .text)
        XCTAssertEqual(messages[3].text, "response")
    }

    /// Tool status arrives before text → agent text below tool status.
    func testToolStatusBeforeTextMovesPlaceholderDown() {
        let userMsg = Message(text: "Do something", sender: .user, type: .text)
        let agentPlaceholder = Message(text: "", sender: .agent, status: .sending, type: .text)
        var messages = [userMsg, agentPlaceholder]
        var agentMessageIndex = 1
        var accumulatedText = ""
        var currentToolId: String?

        // Tool status arrives first
        simulateToolCall("Running command...", messages: &messages, currentToolId: &currentToolId)

        // First text chunk
        simulateChunk("Done!", messages: &messages, agentMessageIndex: &agentMessageIndex, accumulatedText: &accumulatedText)

        XCTAssertEqual(agentMessageIndex, 2)
        XCTAssertEqual(messages[1].type, .toolStatus)
        XCTAssertEqual(messages[2].type, .text)
        XCTAssertEqual(messages[2].text, "Done!")
    }

    /// Thought + tool status before text → agent text at the very bottom.
    func testThoughtAndToolStatusBeforeTextMovesPlaceholderDown() {
        let userMsg = Message(text: "query", sender: .user, type: .text)
        let agentPlaceholder = Message(text: "", sender: .agent, status: .sending, type: .text)
        var messages = [userMsg, agentPlaceholder]
        var agentMessageIndex = 1
        var accumulatedText = ""
        var currentThoughtId: String?
        var currentToolId: String?

        simulateThought("let me think", messages: &messages, currentThoughtId: &currentThoughtId)
        simulateToolCall("searching files", messages: &messages, currentToolId: &currentToolId)

        XCTAssertEqual(messages.count, 4)

        simulateChunk("found it", messages: &messages, agentMessageIndex: &agentMessageIndex, accumulatedText: &accumulatedText)

        XCTAssertEqual(agentMessageIndex, 3)
        XCTAssertEqual(messages[1].type, .thought)
        XCTAssertEqual(messages[2].type, .toolStatus)
        XCTAssertEqual(messages[3].type, .text)
        XCTAssertEqual(messages[3].text, "found it")
    }

    /// Text arrives first (no thoughts) → placeholder stays in place.
    func testTextFirstKeepsPlaceholderInPlace() {
        let userMsg = Message(text: "Hey", sender: .user, type: .text)
        let agentPlaceholder = Message(text: "", sender: .agent, status: .sending, type: .text)
        var messages = [userMsg, agentPlaceholder]
        var agentMessageIndex = 1
        var accumulatedText = ""

        simulateChunk("Hi there", messages: &messages, agentMessageIndex: &agentMessageIndex, accumulatedText: &accumulatedText)

        // Should still be at index 1
        XCTAssertEqual(agentMessageIndex, 1)
        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages[1].text, "Hi there")
    }

    /// Text arrives first, then thought → thought appended after text (no reorder needed).
    func testTextThenThoughtKeepsOrder() {
        let userMsg = Message(text: "Hey", sender: .user, type: .text)
        let agentPlaceholder = Message(text: "", sender: .agent, status: .sending, type: .text)
        var messages = [userMsg, agentPlaceholder]
        var agentMessageIndex = 1
        var accumulatedText = ""
        var currentThoughtId: String?

        // Text arrives first
        simulateChunk("partial ", messages: &messages, agentMessageIndex: &agentMessageIndex, accumulatedText: &accumulatedText)
        XCTAssertEqual(agentMessageIndex, 1)

        // Then thought arrives
        simulateThought("hmm", messages: &messages, currentThoughtId: &currentThoughtId)

        // More text
        simulateChunk("response", messages: &messages, agentMessageIndex: &agentMessageIndex, accumulatedText: &accumulatedText)

        // Agent text stays at index 1, thought is after it — no reorder because
        // trailing are passive and accumulatedText is not empty
        XCTAssertEqual(agentMessageIndex, 1)
        XCTAssertEqual(messages[1].type, .text)
        XCTAssertEqual(messages[1].text, "partial response")
        XCTAssertEqual(messages[2].type, .thought)
    }

    /// Subsequent text chunks after reorder accumulate correctly at the new position.
    func testSubsequentChunksAccumulateAfterReorder() {
        let userMsg = Message(text: "Go", sender: .user, type: .text)
        let agentPlaceholder = Message(text: "", sender: .agent, status: .sending, type: .text)
        var messages = [userMsg, agentPlaceholder]
        var agentMessageIndex = 1
        var accumulatedText = ""
        var currentThoughtId: String?

        simulateThought("thinking", messages: &messages, currentThoughtId: &currentThoughtId)

        simulateChunk("first ", messages: &messages, agentMessageIndex: &agentMessageIndex, accumulatedText: &accumulatedText)
        simulateChunk("second ", messages: &messages, agentMessageIndex: &agentMessageIndex, accumulatedText: &accumulatedText)
        simulateChunk("third", messages: &messages, agentMessageIndex: &agentMessageIndex, accumulatedText: &accumulatedText)

        XCTAssertEqual(messages[agentMessageIndex].text, "first second third")
        XCTAssertEqual(agentMessageIndex, 2, "Agent text should stay at bottom after initial reorder")
    }

    /// Placeholder is only moved once — subsequent chunks don't re-move it.
    func testPlaceholderMovedOnlyOnce() {
        let userMsg = Message(text: "Go", sender: .user, type: .text)
        let agentPlaceholder = Message(text: "", sender: .agent, status: .sending, type: .text)
        var messages = [userMsg, agentPlaceholder]
        var agentMessageIndex = 1
        var accumulatedText = ""
        var currentThoughtId: String?

        simulateThought("thinking", messages: &messages, currentThoughtId: &currentThoughtId)

        // First chunk triggers the move
        simulateChunk("a", messages: &messages, agentMessageIndex: &agentMessageIndex, accumulatedText: &accumulatedText)
        let indexAfterFirst = agentMessageIndex

        // Second chunk should NOT move it again (accumulatedText is no longer empty)
        simulateChunk("b", messages: &messages, agentMessageIndex: &agentMessageIndex, accumulatedText: &accumulatedText)
        XCTAssertEqual(agentMessageIndex, indexAfterFirst, "Index must not change after first reorder")
        XCTAssertEqual(messages.count, 3, "No extra messages should be created")
    }
}
