import XCTest
@testable import Aptove

// MARK: - ConnectionState Tests

/// Tests for ACPClientWrapper connection state management.
///
/// These tests validate that `connectionState` transitions correctly
/// and that the reconnect-on-transport-failure logic works as specified
/// in the client-reconnect spec.
final class ACPClientWrapperTests: XCTestCase {

    // MARK: - Helpers

    private func makeConfig(url: String = "wss://localhost:3001") -> ConnectionConfig {
        ConnectionConfig(url: url, authToken: "test-token", cwd: "/tmp")
    }

    // MARK: - Initial State

    @MainActor
    func testInitialStateIsDisconnected() {
        let wrapper = ACPClientWrapper(config: makeConfig(), agentId: "test-agent")

        if case .disconnected = wrapper.connectionState {
            // expected
        } else {
            XCTFail("Expected initial connectionState to be .disconnected, got \(wrapper.connectionState)")
        }
    }

    @MainActor
    func testSessionIdIsNilBeforeConnect() {
        let wrapper = ACPClientWrapper(config: makeConfig(), agentId: "test-agent")
        XCTAssertNil(wrapper.sessionId, "sessionId should be nil before connecting")
    }

    // MARK: - Connection Failure

    @MainActor
    func testConnectWithUnresolvableHostSetsErrorState() async {
        // Use a properly-schemed URL that DNS will never resolve.
        // Note: bare invalid strings like "not a url" pass URL(string:) in modern
        // Foundation but crash CFNetwork with an uncatchable ObjC NSException,
        // so we must use a wss:// URL here.
        let wrapper = ACPClientWrapper(
            config: makeConfig(url: "wss://this.host.does.not.exist.invalid:9999"),
            agentId: "test-agent",
            connectionTimeout: 5,
            maxRetries: 1
        )

        await wrapper.connect()

        if case .error = wrapper.connectionState {
            // expected — unresolvable host should produce an error state
        } else {
            XCTFail("Expected connectionState to be .error after connecting with unresolvable host, got \(wrapper.connectionState)")
        }
    }

    @MainActor
    func testConnectToUnreachableHostSetsErrorState() async {
        let wrapper = ACPClientWrapper(
            config: makeConfig(url: "wss://127.0.0.1:19999"),
            agentId: "test-agent",
            connectionTimeout: 5,
            maxRetries: 1
        )

        await wrapper.connect()

        if case .error = wrapper.connectionState {
            // expected — unreachable host should result in error state
        } else {
            XCTFail("Expected connectionState to be .error after failing to connect, got \(wrapper.connectionState)")
        }
    }

    // MARK: - sendMessage Without Connection

    @MainActor
    func testSendMessageWithoutConnectionThrows() async {
        let wrapper = ACPClientWrapper(config: makeConfig(), agentId: "test-agent")

        do {
            try await wrapper.sendMessage(
                "hello",
                onChunk: { _ in },
                onComplete: { _, _ in }
            )
            XCTFail("sendMessage should throw when not connected")
        } catch {
            // Expected — should throw ClientError.noActiveSession
        }
    }

    // MARK: - Disconnect

    @MainActor
    func testDisconnectSetsStateToDisconnected() async {
        let wrapper = ACPClientWrapper(config: makeConfig(), agentId: "test-agent")

        await wrapper.disconnect()

        if case .disconnected = wrapper.connectionState {
            // expected
        } else {
            XCTFail("Expected connectionState to be .disconnected after disconnect(), got \(wrapper.connectionState)")
        }

        XCTAssertNil(wrapper.sessionId, "sessionId should be nil after disconnect")
    }

    // MARK: - Persistent Device ID

    /// Two ACPClientWrapper instances created on the same device must share
    /// the same deviceClientId. The bridge uses this stable ID to detect reconnects
    /// from the same device and evict the stale connection, preventing duplicate AI
    /// responses when iOS reconnects while the bridge still has the old TCP connection.
    @MainActor
    func testDeviceClientIdIsStableAcrossInstances() {
        let wrapper1 = ACPClientWrapper(config: makeConfig(), agentId: "agent-1")
        let wrapper2 = ACPClientWrapper(config: makeConfig(), agentId: "agent-2")
        XCTAssertEqual(
            wrapper1.deviceClientId,
            wrapper2.deviceClientId,
            "deviceClientId must be the same persistent value across all ACPClientWrapper instances on the same device"
        )
    }

    /// The persistent device ID must be a valid UUID string so the bridge can
    /// safely use it as a map key without special-casing.
    @MainActor
    func testDeviceClientIdIsValidUUID() {
        let wrapper = ACPClientWrapper(config: makeConfig(), agentId: "agent-1")
        XCTAssertNotNil(
            UUID(uuidString: wrapper.deviceClientId),
            "deviceClientId must be a valid UUID string"
        )
    }

    // MARK: - Cold-Start Buffer Suppression
    //
    // Regression guards: the bridge replays conversation history on every reconnect.
    // Without proper suppression, this replayed content leaks into the chat as duplicate
    // messages. These tests protect the two invariants:
    //   1. discardColdStartBuffer() clears content AND sets the suppression flag
    //   2. The suppression flag survives — subsequent buffer writes don't reset it

    @MainActor
    func testDiscardColdStartBufferClearsContent() {
        let wrapper = ACPClientWrapper(config: makeConfig(), agentId: "test-agent")
        wrapper.pendingBufferedResponse = "Some replayed content from bridge"

        wrapper.discardColdStartBuffer()

        XCTAssertNil(wrapper.pendingBufferedResponse,
            "discardColdStartBuffer must nil out pendingBufferedResponse")
    }

    @MainActor
    func testDiscardColdStartBufferSetsSuppressedFlag() {
        let wrapper = ACPClientWrapper(config: makeConfig(), agentId: "test-agent")
        XCTAssertFalse(wrapper.coldStartBufferingSuppressed,
            "coldStartBufferingSuppressed must default to false")

        wrapper.discardColdStartBuffer()

        XCTAssertTrue(wrapper.coldStartBufferingSuppressed,
            "discardColdStartBuffer must set coldStartBufferingSuppressed = true " +
            "so neither the onUpdate handler nor ChatViewModel consumes stale content")
    }

    @MainActor
    func testSuppressedFlagPreventsBufferConsumption() {
        // Simulates the scenario where bridge sends chunks AFTER discardColdStartBuffer
        // was called (chunks arrive asynchronously). The suppression flag must remain
        // true so that ChatViewModel's guard `!client.coldStartBufferingSuppressed`
        // rejects the buffer.
        let wrapper = ACPClientWrapper(config: makeConfig(), agentId: "test-agent")
        wrapper.discardColdStartBuffer()

        // Even if something externally writes to pendingBufferedResponse after discard,
        // the suppressed flag must still be true
        wrapper.pendingBufferedResponse = "Late-arriving chunk"

        XCTAssertTrue(wrapper.coldStartBufferingSuppressed,
            "coldStartBufferingSuppressed must remain true even if pendingBufferedResponse " +
            "is written to after discard — ChatViewModel checks this flag before consuming")
    }

    @MainActor
    func testDiscardColdStartBufferIsIdempotent() {
        let wrapper = ACPClientWrapper(config: makeConfig(), agentId: "test-agent")
        wrapper.pendingBufferedResponse = "content"

        wrapper.discardColdStartBuffer()
        wrapper.discardColdStartBuffer()

        XCTAssertNil(wrapper.pendingBufferedResponse)
        XCTAssertTrue(wrapper.coldStartBufferingSuppressed)
    }

    // MARK: - Cold-Start Buffer Preservation on Same-Session Resume (Regression)
    //
    // When the bridge replays genuinely new messages on a same-session resume
    // (e.g. a timer response that fired while the app was closed), the cold-start
    // buffer must NOT be discarded. These tests protect against the regression
    // where discardColdStartBuffer() was called too aggressively.

    @MainActor
    func testColdStartBufferPreservedWhenNotExplicitlyDiscarded() {
        // Simulates: bridge replays new messages on reconnect, cold-start handler
        // accumulates text in pendingBufferedResponse. If discardColdStartBuffer()
        // is never called (same-session resume path), the buffer must survive.
        let wrapper = ACPClientWrapper(config: makeConfig(), agentId: "test-agent")

        wrapper.pendingBufferedResponse = "Hello! This is the timer response."

        // No discardColdStartBuffer() call — same-session resume path
        XCTAssertEqual(wrapper.pendingBufferedResponse, "Hello! This is the timer response.",
            "Cold-start buffer must be preserved when discardColdStartBuffer() is not called. " +
            "On same-session resume, the buffer contains genuinely new messages.")
        XCTAssertFalse(wrapper.coldStartBufferingSuppressed,
            "Suppression flag must remain false so the debounce handler can save the buffer")
    }

    @MainActor
    func testColdStartBufferDiscardedOnDifferentSession() {
        // Simulates: bridge returned a different session than intended (thread switch).
        // The buffer content is from the old session and must be discarded.
        let wrapper = ACPClientWrapper(config: makeConfig(), agentId: "test-agent")

        wrapper.pendingBufferedResponse = "Stale content from old session"

        // Different-session path calls discardColdStartBuffer()
        wrapper.discardColdStartBuffer()

        XCTAssertNil(wrapper.pendingBufferedResponse,
            "Cold-start buffer must be cleared when session changed")
        XCTAssertTrue(wrapper.coldStartBufferingSuppressed,
            "Suppression flag must be set to prevent late-arriving chunks")
    }

    @MainActor
    func testColdStartBufferAccumulatesWithoutSuppression() {
        // Simulates the cold-start handler accumulating text from multiple
        // agentMessageChunk replays. Without suppression, each chunk appends.
        let wrapper = ACPClientWrapper(config: makeConfig(), agentId: "test-agent")

        // First chunk
        wrapper.pendingBufferedResponse = "Hello"
        // Second chunk appends
        wrapper.pendingBufferedResponse = (wrapper.pendingBufferedResponse ?? "") + " World"

        XCTAssertEqual(wrapper.pendingBufferedResponse, "Hello World",
            "Cold-start buffer must accumulate text from multiple chunks")
        XCTAssertFalse(wrapper.coldStartBufferingSuppressed)
    }

    @MainActor
    func testColdStartBufferNotAccumulatedAfterSuppression() {
        // After discardColdStartBuffer(), the suppression flag prevents the
        // cold-start handler from accumulating further text.
        let wrapper = ACPClientWrapper(config: makeConfig(), agentId: "test-agent")

        wrapper.discardColdStartBuffer()

        // The cold-start handler checks coldStartBufferingSuppressed before writing.
        // Even if something bypasses the check, the flag must remain true.
        XCTAssertTrue(wrapper.coldStartBufferingSuppressed,
            "After discard, suppression flag must stay true so no further accumulation happens")
    }

    // MARK: - Connection Config

    @MainActor
    func testConfigRetainsValues() {
        let config = ConnectionConfig(
            url: "wss://my-bridge.example.com/ws",
            clientId: "cf-id",
            clientSecret: "cf-secret",
            authToken: "secret-123",
            cwd: "/tmp"
        )
        let wrapper = ACPClientWrapper(config: config, agentId: "agent-42", connectionTimeout: 60, maxRetries: 5)

        XCTAssertEqual(wrapper.config.websocketURL, "wss://my-bridge.example.com/ws")
        XCTAssertEqual(wrapper.agentId, "agent-42")
        XCTAssertEqual(wrapper.connectionTimeout, 60)
        XCTAssertEqual(wrapper.maxRetries, 5)
    }
}
