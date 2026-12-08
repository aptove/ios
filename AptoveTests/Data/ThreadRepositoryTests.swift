//  ThreadRepositoryTests.swift

import XCTest
import CoreData
@testable import Aptove

final class ThreadRepositoryTests: XCTestCase {

    var stack: CoreDataStack!
    var repository: ThreadRepository!

    override func setUp() {
        super.setUp()
        stack = CoreDataStack.makeInMemory()
        repository = ThreadRepository(stack: stack)
    }

    override func tearDown() {
        repository = nil
        stack = nil
        super.tearDown()
    }

    // MARK: - Helpers

    /// Creates a thread with an explicit createdAt timestamp so ordering tests are deterministic.
    @discardableResult
    private func makeThread(agentId: String, threadId: String, createdAt: Date) -> ThreadEntity {
        let entity = repository.createThread(agentId: agentId, threadId: threadId)
        entity.createdAt = createdAt
        try? stack.viewContext.save()
        return entity
    }

    // MARK: - Ordering

    func testNewestThreadIsFirst() {
        let old = Date(timeIntervalSinceNow: -300)
        let mid = Date(timeIntervalSinceNow: -100)
        let new = Date(timeIntervalSinceNow: 0)

        makeThread(agentId: "agent-1", threadId: "thread-old", createdAt: old)
        makeThread(agentId: "agent-1", threadId: "thread-mid", createdAt: mid)
        makeThread(agentId: "agent-1", threadId: "thread-new", createdAt: new)

        let threads = repository.fetchThreads(agentId: "agent-1")
        XCTAssertEqual(threads.count, 3)
        XCTAssertEqual(threads[0].id, "thread-new")
        XCTAssertEqual(threads[1].id, "thread-mid")
        XCTAssertEqual(threads[2].id, "thread-old")
    }

    func testOlderThreadCreatedFirstEndsUpLast() {
        let first = Date(timeIntervalSinceNow: -200)
        let second = Date(timeIntervalSinceNow: -50)

        makeThread(agentId: "agent-1", threadId: "thread-first", createdAt: first)
        makeThread(agentId: "agent-1", threadId: "thread-second", createdAt: second)

        let threads = repository.fetchThreads(agentId: "agent-1")
        XCTAssertEqual(threads.first?.id, "thread-second", "Most recently created thread must be first")
        XCTAssertEqual(threads.last?.id, "thread-first")
    }

    func testLastActivityUpdateDoesNotChangeOrder() {
        // thread-old was created earlier but has very recent lastActivity — should still be last
        let old = Date(timeIntervalSinceNow: -300)
        let new = Date(timeIntervalSinceNow: -10)

        makeThread(agentId: "agent-1", threadId: "thread-old", createdAt: old)
        makeThread(agentId: "agent-1", threadId: "thread-new", createdAt: new)

        // Bump lastActivity on the older thread to now
        repository.updateThreadLastActivity(threadId: "thread-old", date: Date())

        let threads = repository.fetchThreads(agentId: "agent-1")
        XCTAssertEqual(threads[0].id, "thread-new", "Order must be by createdAt, not lastActivity")
        XCTAssertEqual(threads[1].id, "thread-old")
    }

    func testSingleThreadIsReturnedFirst() {
        makeThread(agentId: "agent-1", threadId: "thread-only", createdAt: Date())

        let threads = repository.fetchThreads(agentId: "agent-1")
        XCTAssertEqual(threads.count, 1)
        XCTAssertEqual(threads.first?.id, "thread-only")
    }

    func testEmptyResultForAgentWithNoThreads() {
        let threads = repository.fetchThreads(agentId: "agent-no-threads")
        XCTAssertTrue(threads.isEmpty)
    }

    // MARK: - Isolation

    func testThreadsAreIsolatedByAgent() {
        makeThread(agentId: "agent-1", threadId: "t1", createdAt: Date(timeIntervalSinceNow: -20))
        makeThread(agentId: "agent-1", threadId: "t2", createdAt: Date(timeIntervalSinceNow: -10))
        makeThread(agentId: "agent-2", threadId: "t3", createdAt: Date())

        let agent1Threads = repository.fetchThreads(agentId: "agent-1")
        let agent2Threads = repository.fetchThreads(agentId: "agent-2")

        XCTAssertEqual(agent1Threads.count, 2)
        XCTAssertTrue(agent1Threads.allSatisfy { $0.agentId == "agent-1" })

        XCTAssertEqual(agent2Threads.count, 1)
        XCTAssertEqual(agent2Threads.first?.id, "t3")
    }

    // MARK: - Delete

    func testDeleteThreadRemovesItFromFetch() {
        makeThread(agentId: "agent-1", threadId: "thread-a", createdAt: Date(timeIntervalSinceNow: -50))
        makeThread(agentId: "agent-1", threadId: "thread-b", createdAt: Date())

        repository.deleteThread(threadId: "thread-b")

        let threads = repository.fetchThreads(agentId: "agent-1")
        XCTAssertEqual(threads.count, 1)
        XCTAssertEqual(threads.first?.id, "thread-a")
    }

    func testDeleteAllThreadsClearsAgent() {
        makeThread(agentId: "agent-1", threadId: "t1", createdAt: Date(timeIntervalSinceNow: -100))
        makeThread(agentId: "agent-1", threadId: "t2", createdAt: Date())

        repository.deleteAllThreads(agentId: "agent-1")

        XCTAssertTrue(repository.fetchThreads(agentId: "agent-1").isEmpty)
    }

    func testDeleteAllThreadsDoesNotAffectOtherAgents() {
        makeThread(agentId: "agent-1", threadId: "t1", createdAt: Date())
        makeThread(agentId: "agent-2", threadId: "t2", createdAt: Date())

        repository.deleteAllThreads(agentId: "agent-1")

        XCTAssertTrue(repository.fetchThreads(agentId: "agent-1").isEmpty)
        XCTAssertEqual(repository.fetchThreads(agentId: "agent-2").count, 1)
    }

    // MARK: - Session Remap

    func testUpdateThreadSessionIdRemapsThread() {
        makeThread(agentId: "agent-1", threadId: "old-session", createdAt: Date())

        repository.updateThreadSessionId(oldThreadId: "old-session", newThreadId: "new-session")

        // Old ID should no longer be fetchable
        XCTAssertNil(repository.fetchThreadEntity(threadId: "old-session"))
        // New ID should be fetchable
        let remapped = repository.fetchThreadEntity(threadId: "new-session")
        XCTAssertNotNil(remapped)
        XCTAssertEqual(remapped?.agentId, "agent-1")
    }

    func testUpdateThreadSessionIdPreservesAgentId() {
        makeThread(agentId: "agent-1", threadId: "old-session", createdAt: Date())

        repository.updateThreadSessionId(oldThreadId: "old-session", newThreadId: "new-session")

        let threads = repository.fetchThreads(agentId: "agent-1")
        XCTAssertEqual(threads.count, 1)
        XCTAssertEqual(threads.first?.id, "new-session")
        XCTAssertEqual(threads.first?.agentId, "agent-1")
    }

    func testUpdateThreadSessionIdUpdatesLastActivity() {
        let old = Date(timeIntervalSinceNow: -3600)
        makeThread(agentId: "agent-1", threadId: "old-session", createdAt: old)

        let before = Date()
        repository.updateThreadSessionId(oldThreadId: "old-session", newThreadId: "new-session")

        let entity = repository.fetchThreadEntity(threadId: "new-session")
        XCTAssertNotNil(entity?.lastActivity)
        XCTAssertGreaterThanOrEqual(entity!.lastActivity!, before)
    }

    func testUpdateThreadSessionIdNoOpForMissingThread() {
        // Should not crash when old thread doesn't exist
        repository.updateThreadSessionId(oldThreadId: "nonexistent", newThreadId: "new-session")
        XCTAssertNil(repository.fetchThreadEntity(threadId: "new-session"))
    }

    func testUpdateThreadSessionIdDoesNotAffectOtherThreads() {
        makeThread(agentId: "agent-1", threadId: "thread-a", createdAt: Date(timeIntervalSinceNow: -100))
        makeThread(agentId: "agent-1", threadId: "thread-b", createdAt: Date())

        repository.updateThreadSessionId(oldThreadId: "thread-a", newThreadId: "thread-a-new")

        // thread-b should be unaffected
        XCTAssertNotNil(repository.fetchThreadEntity(threadId: "thread-b"))
        // thread-a should be remapped
        XCTAssertNil(repository.fetchThreadEntity(threadId: "thread-a"))
        XCTAssertNotNil(repository.fetchThreadEntity(threadId: "thread-a-new"))
        // Total count unchanged
        XCTAssertEqual(repository.fetchThreads(agentId: "agent-1").count, 2)
    }

    // MARK: - Default Thread

    func testFetchDefaultThreadReturnsDefaultOnly() {
        repository.createThread(agentId: "agent-1", threadId: "normal", isDefault: false)
        repository.createThread(agentId: "agent-1", threadId: "default", isDefault: true)

        let defaultThread = repository.fetchDefaultThread(agentId: "agent-1")
        XCTAssertNotNil(defaultThread)
        XCTAssertEqual(defaultThread?.threadId, "default")
        XCTAssertTrue(defaultThread?.isDefault == true)
    }

    func testFetchDefaultThreadReturnsNilWhenNoneExists() {
        repository.createThread(agentId: "agent-1", threadId: "normal", isDefault: false)

        let defaultThread = repository.fetchDefaultThread(agentId: "agent-1")
        XCTAssertNil(defaultThread)
    }

    // MARK: - Title

    func testUpdateThreadTitle() {
        repository.createThread(agentId: "agent-1", threadId: "t1")

        repository.updateThreadTitle(threadId: "t1", title: "My Thread")

        let entity = repository.fetchThreadEntity(threadId: "t1")
        XCTAssertEqual(entity?.title, "My Thread")
    }

    func testUpdateThreadTitleToNilClearsTitle() {
        let entity = repository.createThread(agentId: "agent-1", threadId: "t1", title: "Old Title")
        XCTAssertEqual(entity.title, "Old Title")

        repository.updateThreadTitle(threadId: "t1", title: nil)

        let updated = repository.fetchThreadEntity(threadId: "t1")
        XCTAssertNil(updated?.title)
    }
}
