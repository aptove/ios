//  ThreadSidebarViewTests.swift

import XCTest
import SwiftUI
@testable import Aptove

/// Guards that ThreadSidebarView always contains a New Thread button.
@MainActor
final class ThreadSidebarViewTests: XCTestCase {

    // MARK: - Sidebar UI

    func testNewThreadButtonIsPresent() throws {
        let agentManager = AgentManager()
        agentManager.threadsByAgent["agent-1"] = [
            ConversationThread(
                id: "t1", agentId: "agent-1", title: nil,
                createdAt: Date(), lastActivity: Date(), isDefault: false
            )
        ]
        agentManager.activeThreadIds["agent-1"] = "t1"

        let view = ThreadSidebarView(agentId: "agent-1", onDismiss: nil, activeThreadId: .constant("t1"))
            .environmentObject(agentManager)

        let host = UIHostingController(rootView: view)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 600))
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))

        let button = findView(withIdentifier: "sidebar_new_thread", in: host.view)
        XCTAssertNotNil(button, "ThreadSidebarView must contain a New Thread button (accessibilityIdentifier: 'sidebar_new_thread')")
    }

    // MARK: - Helpers

    private func findView(withIdentifier id: String, in view: UIView) -> UIView? {
        if view.accessibilityIdentifier == id { return view }
        for sub in view.subviews {
            if let found = findView(withIdentifier: id, in: sub) { return found }
        }
        return nil
    }
}
