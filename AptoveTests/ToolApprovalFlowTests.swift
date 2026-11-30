import XCTest
import Combine
import ACPModel
@testable import Aptove

/// Regression tests for the tool approval flow.
///
/// These tests guard against regressions in the path:
///   Bridge → session/request_permission → handlePermissionRequest
///   → AptoveClient.requestPermissions → onPermissionRequest callback
///   → pendingToolApprovalRequest / onToolApprovalRequest
///   → ChatViewModel.messages (approval card shown to user)
@MainActor
final class ToolApprovalFlowTests: XCTestCase {

    // MARK: - Shared State (Section 2–4)

    private var wrapper: ACPClientWrapper!
    private var viewModel: ChatViewModel!
    private var cancellables: Set<AnyCancellable>!

    override func setUp() async throws {
        wrapper = ACPClientWrapper(config: makeConfig(), agentId: "test-agent")
        viewModel = ChatViewModel(agentId: "test-agent")
        viewModel.cachedClient = wrapper
        viewModel.setupToolApprovalHandlerSync(client: wrapper)
        cancellables = []
    }

    override func tearDown() async throws {
        cancellables = nil
        viewModel = nil
        wrapper = nil
    }

    // MARK: - Helpers

    private func makeConfig() -> ConnectionConfig {
        ConnectionConfig(url: "wss://localhost:9", authToken: "t", cwd: "/tmp")
    }

    private func makeOption(id: String = "allow_once") -> PermissionOption {
        PermissionOption(
            optionId: PermissionOptionId(value: id),
            name: "Allow",
            kind: .allowOnce
        )
    }

    /// Wait until `condition(messages)` becomes true.
    /// Reacts to the actual @Published signal — no arbitrary sleep. Test fails on timeout.
    private func waitFor(
        on vm: ChatViewModel? = nil,
        cancellables store: inout Set<AnyCancellable>,
        timeout: TimeInterval = 1.0,
        condition: @escaping ([Message]) -> Bool
    ) async {
        let target = vm ?? viewModel!
        let exp = expectation(description: "messages condition met")
        target.$messages
            .first(where: condition)
            .sink { _ in exp.fulfill() }
            .store(in: &store)
        await fulfillment(of: [exp], timeout: timeout)
    }

    // MARK: - Section 1: ACPClientWrapper Callback Contract

    func testApproveToolThrowsWithNoPendingRequest() async throws {
        let w = ACPClientWrapper(config: makeConfig(), agentId: "test")
        do {
            try await w.approveTool(toolCallId: "nonexistent", optionId: "allow_once")
            XCTFail("Expected approveTool to throw when no continuation is pending")
        } catch {
            // Expected: ClientError.invalidToolCall
        }
    }

    func testRejectToolThrowsWithNoPendingRequest() async throws {
        let w = ACPClientWrapper(config: makeConfig(), agentId: "test")
        do {
            try await w.rejectTool(toolCallId: "nonexistent")
            XCTFail("Expected rejectTool to throw when no continuation is pending")
        } catch {
            // Expected: ClientError.invalidToolCall
        }
    }

    func testPendingApprovalRequestStartsNil() {
        let w = ACPClientWrapper(config: makeConfig(), agentId: "test")
        XCTAssertNil(w.pendingToolApprovalRequest,
                     "pendingToolApprovalRequest must be nil before any permission request arrives")
    }

    func testOnToolApprovalRequestCallbackIsConfigurable() {
        let w = ACPClientWrapper(config: makeConfig(), agentId: "test")
        var capturedId: String?
        w.onToolApprovalRequest = { id, _, _, _ in capturedId = id }
        w.onToolApprovalRequest?("call-99", "Test", nil, [])
        XCTAssertEqual(capturedId, "call-99",
                       "onToolApprovalRequest must be a settable var that fires when called")
    }

    // MARK: - Section 2: ChatViewModel Tool Approval UI Flow

    func testApprovalRequestAppearsInMessages() async {
        wrapper.onToolApprovalRequest?("call-1", "Bash Tool", "ls -la", [makeOption()])
        await waitFor(cancellables: &cancellables) { $0.contains { $0.type == .toolApprovalRequest } }

        XCTAssertEqual(viewModel.messages.count, 1)
        XCTAssertEqual(viewModel.messages[0].type, .toolApprovalRequest)
    }

    func testApprovalMessageHasCorrectMetadata() async {
        wrapper.onToolApprovalRequest?("call-42", "Read File", "/etc/hosts", [makeOption()])
        await waitFor(cancellables: &cancellables) { $0.contains { $0.type == .toolApprovalRequest } }

        let approval = viewModel.messages[0].toolApproval
        XCTAssertEqual(approval?.toolCallId, "call-42")
        XCTAssertEqual(approval?.title, "Read File")
        XCTAssertEqual(approval?.command, "/etc/hosts")
        XCTAssertNil(approval?.approved, "Newly arrived approval must start with approved=nil (pending)")
    }

    func testSecondApprovalQueuedWhenFirstActive() async throws {
        wrapper.onToolApprovalRequest?("call-1", "Tool A", nil, [])
        await waitFor(cancellables: &cancellables) { $0.contains { $0.type == .toolApprovalRequest } }

        // Second callback fires while first is pending → goes to approvalQueue, NOT messages.
        // Use an inverted expectation: messages.count must NOT reach 2 within the timeout.
        let noSecondCard = expectation(description: "Second approval must not appear in messages immediately")
        noSecondCard.isInverted = true

        var extra = Set<AnyCancellable>()
        viewModel.$messages
            .dropFirst()
            .sink { msgs in if msgs.count >= 2 { noSecondCard.fulfill() } }
            .store(in: &extra)

        wrapper.onToolApprovalRequest?("call-2", "Tool B", nil, [])
        await fulfillment(of: [noSecondCard], timeout: 0.3)
        extra.removeAll()

        XCTAssertEqual(viewModel.messages.count, 1, "Second approval must be queued, not shown")
        XCTAssertEqual(viewModel.messages[0].toolApproval?.toolCallId, "call-1")
    }

    func testQueuedApprovalShownAfterFirstResolved() async {
        wrapper.onToolApprovalRequest?("call-1", "Tool A", nil, [])
        await waitFor(cancellables: &cancellables) { $0.contains { $0.type == .toolApprovalRequest } }

        // Queue a second approval
        wrapper.onToolApprovalRequest?("call-2", "Tool B", nil, [])

        let firstId = viewModel.messages[0].id

        // Approve first (no live continuation → catch branch expires card + showNextQueuedApproval)
        await viewModel.approveTool(messageId: firstId)

        await waitFor(cancellables: &cancellables) { $0.count == 2 }

        XCTAssertEqual(viewModel.messages.count, 2)
        XCTAssertEqual(viewModel.messages[1].toolApproval?.toolCallId, "call-2")
        XCTAssertNil(viewModel.messages[1].toolApproval?.approved, "Dequeued approval must start pending")
    }

    func testHandlerSetupIsIdempotent() async throws {
        // Create a fresh pair (not the setUp pair) so pendingToolApprovalRequest is set
        // before the first setup call, then verify calling setup a second time doesn't replay again.
        let freshWrapper = ACPClientWrapper(config: makeConfig(), agentId: "fresh-agent")
        freshWrapper.pendingToolApprovalRequest = (
            requestId: "call-dup",
            title: "Duplicate Check",
            command: nil,
            permissions: []
        )

        let freshViewModel = ChatViewModel(agentId: "fresh-agent")
        freshViewModel.cachedClient = freshWrapper
        var freshCancellables = Set<AnyCancellable>()

        // Observe BEFORE setup so we catch the replay Task
        let replayExp = expectation(description: "pending approval replayed on first setup")
        freshViewModel.$messages
            .first(where: { $0.contains { $0.type == .toolApprovalRequest } })
            .sink { _ in replayExp.fulfill() }
            .store(in: &freshCancellables)
        // First setup: replays the pending approval
        freshViewModel.setupToolApprovalHandlerSync(client: freshWrapper)
        await fulfillment(of: [replayExp], timeout: 1.0)

        XCTAssertEqual(freshViewModel.messages.count, 1, "Precondition: pending was replayed once")

        // Second setup must be a no-op (isToolApprovalHandlerSetup = true already)
        // Set the pending again so the second call would replay it if the guard is broken
        freshWrapper.pendingToolApprovalRequest = (
            requestId: "call-dup-2",
            title: "Should Not Appear",
            command: nil,
            permissions: []
        )
        freshViewModel.setupToolApprovalHandlerSync(client: freshWrapper)

        let noDouble = expectation(description: "Second setup must not replay pending again")
        noDouble.isInverted = true
        freshViewModel.$messages
            .dropFirst()
            .sink { msgs in if msgs.count >= 2 { noDouble.fulfill() } }
            .store(in: &freshCancellables)

        await fulfillment(of: [noDouble], timeout: 0.3)
        freshCancellables.removeAll()

        XCTAssertEqual(freshViewModel.messages.count, 1,
                       "setupToolApprovalHandlerSync called twice must not replay pending twice")
    }

    func testPendingApprovalReplayed_WhenChatOpensLate() async {
        // Simulate permission request that arrived while no ChatView was open
        wrapper.pendingToolApprovalRequest = (
            requestId: "call-late",
            title: "Late Approval",
            command: "rm -rf /",
            permissions: [makeOption()]
        )

        // "Open chat" — new ViewModel registers handler and replays
        let lateViewModel = ChatViewModel(agentId: "test-agent")
        lateViewModel.cachedClient = wrapper
        var lateCancellables = Set<AnyCancellable>()

        // Set up observer BEFORE calling setupToolApprovalHandlerSync so we catch the replay task
        let replayExp = expectation(description: "pending approval replayed on chat open")
        lateViewModel.$messages
            .first(where: { $0.contains { $0.type == .toolApprovalRequest } })
            .sink { _ in replayExp.fulfill() }
            .store(in: &lateCancellables)
        lateViewModel.setupToolApprovalHandlerSync(client: wrapper)
        await fulfillment(of: [replayExp], timeout: 1.0)
        lateCancellables.removeAll()

        XCTAssertEqual(lateViewModel.messages.count, 1, "Pending approval must be shown on chat open")
        XCTAssertEqual(lateViewModel.messages[0].toolApproval?.toolCallId, "call-late")
        XCTAssertNil(wrapper.pendingToolApprovalRequest,
                     "pendingToolApprovalRequest must be cleared after replay")
    }

    // MARK: - Section 3: Reconnect Expiry

    func testReconnectExpiresPendingApprovalCards() async {
        wrapper.onToolApprovalRequest?("call-1", "Tool", nil, [makeOption()])
        await waitFor(cancellables: &cancellables) { $0.contains { $0.type == .toolApprovalRequest } }
        XCTAssertNil(viewModel.messages[0].toolApproval?.approved, "Precondition: card is pending")

        wrapper.onReconnect?()

        await waitFor(cancellables: &cancellables) { $0.contains { $0.toolApproval?.approved == false } }

        let card = viewModel.messages[0]
        XCTAssertEqual(card.toolApproval?.approved, false, "Reconnect must mark pending card as expired")
        XCTAssertEqual(card.status, .error, "Expired card must have .error status")
    }

    func testReconnectClearsApprovalQueue() async {
        // Show first approval and queue second
        wrapper.onToolApprovalRequest?("call-1", "Tool A", nil, [])
        await waitFor(cancellables: &cancellables) { $0.contains { $0.type == .toolApprovalRequest } }
        wrapper.onToolApprovalRequest?("call-2", "Tool B", nil, [])

        wrapper.onReconnect?()
        await waitFor(cancellables: &cancellables) { $0.contains { $0.toolApproval?.approved == false } }

        // Approve the expired card — showNextQueuedApproval fires but queue is empty
        let msgId = viewModel.messages[0].id
        await viewModel.approveTool(messageId: msgId)

        // Inverted expectation: a second approval card must NOT appear
        let noQueued = expectation(description: "No queued item after reconnect cleared the queue")
        noQueued.isInverted = true

        var extra = Set<AnyCancellable>()
        viewModel.$messages
            .dropFirst()
            .sink { msgs in if msgs.count >= 2 { noQueued.fulfill() } }
            .store(in: &extra)

        await fulfillment(of: [noQueued], timeout: 0.3)
        extra.removeAll()

        XCTAssertEqual(viewModel.messages.count, 1, "Queue must be empty after reconnect")
    }

    // MARK: - Section 4: User Action State Updates

    func testApproveToolMarksCardOutOfPendingState() async {
        wrapper.onToolApprovalRequest?("call-1", "Tool", nil, [makeOption()])
        await waitFor(cancellables: &cancellables) { $0.contains { $0.type == .toolApprovalRequest } }

        let msgId = viewModel.messages[0].id
        // No live continuation → approveTool throws → catch branch expires the card
        await viewModel.approveTool(messageId: msgId)

        // State update is synchronous on @MainActor after await returns
        XCTAssertNotNil(viewModel.messages[0].toolApproval?.approved,
                        "Approve action must move card out of pending (approved=nil) state")
    }

    func testRejectToolMarksCardOutOfPendingState() async {
        wrapper.onToolApprovalRequest?("call-1", "Tool", nil, [makeOption()])
        await waitFor(cancellables: &cancellables) { $0.contains { $0.type == .toolApprovalRequest } }

        let msgId = viewModel.messages[0].id
        // No live continuation → rejectTool throws → catch branch expires the card
        await viewModel.rejectTool(messageId: msgId)

        XCTAssertNotNil(viewModel.messages[0].toolApproval?.approved,
                        "Reject action must move card out of pending (approved=nil) state")
    }

    // MARK: - Section 5: hasActiveApproval Guard Prevents loadMessages() Race

    /// Baseline: no approval cards → hasActiveApproval is false.
    func testHasActiveApprovalFalseWithNoCards() {
        XCTAssertFalse(viewModel.hasActiveApproval,
                       "hasActiveApproval must be false when no approval card is showing")
    }

    /// Guard property returns true while an approval card is waiting for the user.
    func testHasActiveApprovalTrueWhenCardPending() async {
        wrapper.onToolApprovalRequest?("call-active", "Active Tool", nil, [makeOption()])
        await waitFor(cancellables: &cancellables) { $0.contains { $0.type == .toolApprovalRequest } }

        XCTAssertTrue(viewModel.hasActiveApproval,
                      "hasActiveApproval must be true while an unanswered approval card is in messages")
    }

    /// Guard property returns false once the user acts on the card.
    func testHasActiveApprovalFalseAfterApprovalAction() async {
        wrapper.onToolApprovalRequest?("call-done", "Done Tool", nil, [makeOption()])
        await waitFor(cancellables: &cancellables) { $0.contains { $0.type == .toolApprovalRequest } }

        let msgId = viewModel.messages[0].id
        await viewModel.approveTool(messageId: msgId)

        XCTAssertFalse(viewModel.hasActiveApproval,
                       "hasActiveApproval must be false after the approval card is actioned")
    }

    /// Reproduces the original bug: loadMessages() was called from ChatView's
    /// onChange(of: conversationMessageCount) while an approval card was live.
    /// isSending was already false because ACPClientWrapper.sendMessage() fires a
    /// background Task and returns immediately, so the existing `guard !isSending`
    /// did not protect against this call.
    ///
    /// loadMessages() strips ALL unanswered approval cards, so the card disappeared
    /// before the user could see it.
    ///
    /// The fix: `guard !viewModel.hasActiveApproval else { return }` in
    /// ChatView.onChange prevents loadMessages() from running while a card is live.
    func testLoadMessagesStripsLiveApprovalCard_DocumentsRacePath() async {
        let agentManager = AgentManager(
            repository: AgentRepository(coreDataStack: .makeInMemory())
        )
        viewModel.setAgentManager(agentManager)

        // Fire approval — card appended to messages AND synced to agentManager.conversations
        // by the updateConversation() call inside the onToolApprovalRequest Task.
        wrapper.onToolApprovalRequest?("call-race", "Race Tool", nil, [makeOption()])
        await waitFor(cancellables: &cancellables) { $0.contains { $0.type == .toolApprovalRequest } }

        XCTAssertTrue(viewModel.hasActiveApproval, "Precondition: live card detected")
        XCTAssertNotNil(
            agentManager.conversations["test-agent"]?.messages.first { $0.type == .toolApprovalRequest },
            "Precondition: card was synced into agentManager.conversations by updateConversation()"
        )

        // Simulate ChatView.onChange WITHOUT the guard — this reproduces the bug.
        viewModel.loadMessages()

        XCTAssertFalse(
            viewModel.messages.contains { $0.type == .toolApprovalRequest },
            "loadMessages() strips all unanswered cards — this documents exactly why " +
            "`guard !viewModel.hasActiveApproval` is required in ChatView.onChange"
        )
    }

    /// hasActiveApproval guard applied: when the guard fires, loadMessages() is skipped
    /// and the approval card is preserved until the user acts on it.
    func testApprovalCardPreservedWhenGuardBlocksLoadMessages() async {
        let agentManager = AgentManager(
            repository: AgentRepository(coreDataStack: .makeInMemory())
        )
        viewModel.setAgentManager(agentManager)

        wrapper.onToolApprovalRequest?("call-guard", "Guarded Tool", nil, [makeOption()])
        await waitFor(cancellables: &cancellables) { $0.contains { $0.type == .toolApprovalRequest } }

        // Simulate ChatView.onChange WITH the guard (the fix).
        if !viewModel.hasActiveApproval {
            viewModel.loadMessages()
        }

        XCTAssertTrue(
            viewModel.messages.contains { $0.type == .toolApprovalRequest },
            "Approval card must survive when hasActiveApproval guard prevents loadMessages()"
        )
    }

    /// After the user acts on the card, hasActiveApproval is false so loadMessages()
    /// is allowed. The answered card (approved != nil) is not stripped by loadMessages()
    /// — only nil-approved cards are. This verifies the guard releases correctly.
    func testAnsweredApprovalCardPreservedByLoadMessages() async {
        let agentManager = AgentManager(
            repository: AgentRepository(coreDataStack: .makeInMemory())
        )
        viewModel.setAgentManager(agentManager)

        wrapper.onToolApprovalRequest?("call-answered", "Answered Tool", nil, [makeOption()])
        await waitFor(cancellables: &cancellables) { $0.contains { $0.type == .toolApprovalRequest } }

        let msgId = viewModel.messages[0].id
        await viewModel.approveTool(messageId: msgId)

        XCTAssertFalse(viewModel.hasActiveApproval, "Precondition: guard released after action")

        // Guard passes → loadMessages() is allowed.
        viewModel.loadMessages()

        XCTAssertTrue(
            viewModel.messages.contains { $0.type == .toolApprovalRequest && $0.toolApproval?.approved != nil },
            "Answered approval card must survive loadMessages() — only unanswered cards are stripped"
        )
    }
}
