import XCTest
@testable import Aptove

/// Tests for the voice input AI correction feature.
///
/// Guards against regressions in the path:
///   VoiceInputViewModel.onTranscriptReady → ChatViewModel.sendVoiceCorrectionRequest
///   → ACPClientWrapper.sendMessage → parseCorrectedText → voiceCorrectedText
@MainActor
final class VoiceCorrectionTests: XCTestCase {

    // MARK: - Helpers

    private func makeConfig() -> ConnectionConfig {
        ConnectionConfig(url: "wss://localhost:9", authToken: "t", cwd: "/tmp")
    }

    private func makeViewModel() -> ChatViewModel {
        ChatViewModel(agentId: "test-agent", threadId: "thread-test")
    }

    // MARK: - Degradation: no agentManager

    func testNoAgentManagerDegradesToRawTranscript() async {
        // No agentManager set — guard fails immediately without attempting any network call.
        let vm = makeViewModel()
        await vm.sendVoiceCorrectionRequest("hello world")
        XCTAssertEqual(vm.voiceCorrectedText, "hello world")
        XCTAssertFalse(vm.isVoiceCorrectionPending,
                       "isVoiceCorrectionPending must be false after degradation")
    }

    // MARK: - isVoiceCorrectionPending guard

    func testSendMessageBlockedWhileCorrectionPending() async {
        let vm = makeViewModel()
        vm.isVoiceCorrectionPending = true
        await vm.sendMessage("should not send")
        XCTAssertFalse(vm.isSending, "sendMessage must not remain in sending state when blocked")
        XCTAssertTrue(vm.messages.isEmpty, "No user message should be added when voice correction is pending")
    }

    // MARK: - Suppression: onRemoteUserMessage

    func testVoiceCorrectionRequestNotShownInChat() {
        let vm = makeViewModel()
        let wrapper = ACPClientWrapper(config: makeConfig(), agentId: "test-agent")
        vm.setupToolApprovalHandlerSync(client: wrapper)

        let correctionJson = """
        {"type":"voice_correction_request","version":"1.0","language":"en-US",\
        "instructions":"Fix errors","raw_transcript":"hello"}
        """
        // The callback returns immediately (before any Task dispatch) for voice correction requests.
        wrapper.onRemoteUserMessage?(correctionJson)
        XCTAssertTrue(vm.messages.isEmpty,
                      "voice_correction_request JSON must never appear in the chat message list")
    }

    func testNormalRemoteUserMessageIsShownInChat() async {
        let vm = makeViewModel()
        let wrapper = ACPClientWrapper(config: makeConfig(), agentId: "test-agent")
        vm.setupToolApprovalHandlerSync(client: wrapper)

        wrapper.onRemoteUserMessage?("Hello from another device")
        // onRemoteUserMessage dispatches a Task for non-correction messages — yield once.
        await Task.yield()
        XCTAssertEqual(vm.messages.count, 1)
        XCTAssertEqual(vm.messages[0].text, "Hello from another device")
    }

    // MARK: - parseCorrectedText unit tests

    func testParsesValidJson() {
        let vm = makeViewModel()
        let result = vm.parseCorrectedText(from: #"{"corrected_text":"Hello, world!"}"#)
        XCTAssertEqual(result, "Hello, world!")
    }

    func testParsesJsonInMarkdownCodeFence() {
        let vm = makeViewModel()
        let fenced = "```json\n{\"corrected_text\":\"Fenced result\"}\n```"
        XCTAssertEqual(vm.parseCorrectedText(from: fenced), "Fenced result")
    }

    func testParsesJsonWithGarbledPrefix() {
        let vm = makeViewModel()
        let garbled = #"Here is my correction: {"corrected_text":"Extracted result"}"#
        XCTAssertEqual(vm.parseCorrectedText(from: garbled), "Extracted result")
    }

    func testReturnsNilForEmptyCorrectedText() {
        let vm = makeViewModel()
        XCTAssertNil(vm.parseCorrectedText(from: #"{"corrected_text":""}"#))
    }

    func testReturnsNilForMissingCorrectedTextField() {
        let vm = makeViewModel()
        XCTAssertNil(vm.parseCorrectedText(from: #"{"other_field":"value"}"#))
    }

    func testReturnsNilForPlainText() {
        let vm = makeViewModel()
        XCTAssertNil(vm.parseCorrectedText(from: "not json at all"))
    }

    func testParsesJsonWithVoiceCorrectionResponseFlag() {
        let vm = makeViewModel()
        let json = #"{"corrected_text":"With flag","voice_correction_response":true}"#
        XCTAssertEqual(vm.parseCorrectedText(from: json), "With flag")
    }

    // MARK: - makeConfig helper with custom URL

    private func makeConfig(url: String) -> ConnectionConfig {
        ConnectionConfig(url: url, authToken: "t", cwd: "/tmp")
    }
}
