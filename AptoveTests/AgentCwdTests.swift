import XCTest
@testable import Aptove

/// Tests for the folder-path (cwd) feature in Agent Information.
///
/// Verifies that:
///   - `Agent.agentCwd` defaults to nil (transient field)
///   - `ACPClientWrapper.onCwdReceived` is a settable callback
///   - `ACPClientWrapper.cwd` is initialized from `ConnectionConfig.cwd`
final class AgentCwdTests: XCTestCase {

    // MARK: - Helpers

    private func makeConfig(cwd: String = "/tmp") -> ConnectionConfig {
        ConnectionConfig(url: "wss://localhost:9", authToken: "t", cwd: cwd)
    }

    // MARK: - Agent Model

    func testAgentCwdDefaultsToNil() {
        let agent = Agent(id: "1", name: "Test", url: "wss://localhost:3001")
        XCTAssertNil(agent.agentCwd,
                     "agentCwd must be nil until bridge/identify is received")
    }

    // MARK: - ACPClientWrapper

    @MainActor
    func testOnCwdReceivedCallbackIsConfigurable() {
        let wrapper = ACPClientWrapper(config: makeConfig(), agentId: "test-agent")
        var capturedCwd: String?
        wrapper.onCwdReceived = { cwd in capturedCwd = cwd }
        wrapper.onCwdReceived?("/Users/alice/projects/myapp")
        XCTAssertEqual(capturedCwd, "/Users/alice/projects/myapp",
                       "onCwdReceived must be a settable var that fires when called")
    }

    @MainActor
    func testCwdInitializedFromConfig() {
        let wrapper = ACPClientWrapper(config: makeConfig(cwd: "/home/bob/work"), agentId: "test-agent")
        XCTAssertEqual(wrapper.cwd, "/home/bob/work",
                       "wrapper.cwd must be initialized from ConnectionConfig.cwd")
    }
}
