//  ThreadSidebarViewTests.swift

import XCTest
import SwiftUI
@testable import Aptove

/// Guards that ThreadSidebarView always contains a New Thread button.
///
/// SwiftUI's `.accessibilityIdentifier()` inside a `List` does NOT propagate to
/// UIKit's view hierarchy — the identifiers only exist in SwiftUI's own accessibility
/// layer (visible to XCUI tests, not to UIView introspection). Instead we verify the
/// button's presence by checking the number of rendered collection-view cells: with the
/// "New Thread" button the List has N+1 cells (1 button + N thread rows). If someone
/// removes the button, the cell count drops to N.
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

        // 1 thread provided → expect 2 cells: New Thread button + 1 thread row
        XCTAssertEqual(cellCount, 2, "List must have 2 cells (New Thread button + 1 thread row). If this is 1, the New Thread button was removed.")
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
