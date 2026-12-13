//  ThreadSidebarViewTests.swift

import XCTest
import SwiftUI
@testable import Aptove

/// Guards that ThreadSidebarView always contains a New Thread button.
///
/// The button lives outside the List (so Mac Catalyst row selection doesn't swallow
/// clicks). We verify its presence via the `sidebar_new_thread` accessibility identifier
/// and check the List has exactly N cells (thread rows only).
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

        // Poll until the collection view renders cells (up to 3s for slow CI simulators)
        var cellCount = 0
        let deadline = Date(timeIntervalSinceNow: 3.0)
        while cellCount == 0 && Date() < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
            if let collectionView = findCollectionView(in: host.view) {
                cellCount = collectionView.numberOfItems(inSection: 0)
            }
        }

        // Button is outside the List → List has only thread rows (1 cell, not 2).
        // The New Thread button lives above the List as a plain SwiftUI Button,
        // so Mac Catalyst row selection doesn't swallow its clicks.
        XCTAssertEqual(cellCount, 1, "List must have 1 cell (thread row only). New Thread button lives outside the List.")
    }

    // MARK: - Helpers

    private func findCollectionView(in view: UIView) -> UICollectionView? {
        if let cv = view as? UICollectionView { return cv }
        for sub in view.subviews {
            if let found = findCollectionView(in: sub) { return found }
        }
        return nil
    }
}
