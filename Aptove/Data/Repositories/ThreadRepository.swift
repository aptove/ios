//  ThreadRepository.swift
//

import Foundation
import CoreData
import os

class ThreadRepository {
    private let stack: CoreDataStack

    init(stack: CoreDataStack = .shared) {
        self.stack = stack
    }

    // MARK: - Fetch

    /// Returns all threads for an agent, sorted by createdAt descending (newest first).
    func fetchThreads(agentId: String) -> [ConversationThread] {
        let request = ThreadEntity.fetchRequest()
        request.predicate = NSPredicate(format: "agentId == %@", agentId)
        request.sortDescriptors = [NSSortDescriptor(keyPath: \ThreadEntity.createdAt, ascending: false)]
        request.fetchBatchSize = 20

        do {
            let entities = try stack.viewContext.fetch(request)
            return entities.map { $0.toModel() }
        } catch {
            Logger.data.error("ThreadRepository: Failed to fetch threads for \(agentId): \(error)")
            return []
        }
    }

    /// Returns a thread entity by threadId (which equals the ACP sessionId).
    func fetchThreadEntity(threadId: String) -> ThreadEntity? {
        let request = ThreadEntity.fetchRequest()
        request.predicate = NSPredicate(format: "threadId == %@", threadId)
        request.fetchLimit = 1

        do {
            return try stack.viewContext.fetch(request).first
        } catch {
            Logger.data.error("ThreadRepository: Failed to fetch thread entity \(threadId): \(error)")
            return nil
        }
    }

    /// Returns the default (migration) thread for an agent, if it exists.
    func fetchDefaultThread(agentId: String) -> ThreadEntity? {
        let request = ThreadEntity.fetchRequest()
        request.predicate = NSPredicate(format: "agentId == %@ AND isDefault == YES", agentId)
        request.fetchLimit = 1

        do {
            return try stack.viewContext.fetch(request).first
        } catch {
            Logger.data.error("ThreadRepository: Failed to fetch default thread for \(agentId): \(error)")
            return nil
        }
    }

    // MARK: - Create

    /// Creates and persists a new thread entity. Returns the saved entity.
    @discardableResult
    func createThread(agentId: String, threadId: String, title: String? = nil, isDefault: Bool = false) -> ThreadEntity {
        let context = stack.viewContext
        let entity = ThreadEntity(context: context, threadId: threadId, agentId: agentId)
        entity.title = title
        entity.isDefault = isDefault

        if let agentEntity = fetchAgentEntity(agentId: agentId) {
            entity.agent = agentEntity
            agentEntity.addToThreads(entity)
        }

        saveContext(context)
        Logger.data.debug("ThreadRepository: Created thread \(threadId) for agent \(agentId)")
        return entity
    }

    // MARK: - Update

    func updateThreadTitle(threadId: String, title: String?) {
        guard let entity = fetchThreadEntity(threadId: threadId) else { return }
        entity.title = title
        saveContext(stack.viewContext)
    }

    func updateThreadLastActivity(threadId: String, date: Date) {
        guard let entity = fetchThreadEntity(threadId: threadId) else { return }
        entity.lastActivity = date
        saveContext(stack.viewContext)
    }

    /// Remap a thread's session ID (e.g. when session/load fails and a new session is created).
    func updateThreadSessionId(oldThreadId: String, newThreadId: String) {
        guard let entity = fetchThreadEntity(threadId: oldThreadId) else { return }
        entity.threadId = newThreadId
        entity.lastActivity = Date()
        // Also update MessageEntity records so messages are found under the new thread ID
        let messageRequest = MessageEntity.fetchRequest()
        messageRequest.predicate = NSPredicate(format: "threadId == %@", oldThreadId)
        if let messages = try? stack.viewContext.fetch(messageRequest) {
            for msg in messages {
                msg.threadId = newThreadId
            }
            Logger.data.debug("ThreadRepository: Updated \(messages.count) messages from \(oldThreadId) → \(newThreadId)")
        }
        saveContext(stack.viewContext)
        Logger.data.debug("ThreadRepository: Remapped thread \(oldThreadId) → \(newThreadId)")
    }

    // MARK: - Delete

    func deleteThread(threadId: String) {
        guard let entity = fetchThreadEntity(threadId: threadId) else { return }
        let context = stack.viewContext
        context.delete(entity)
        saveContext(context)
        Logger.data.debug("ThreadRepository: Deleted thread \(threadId)")
    }

    func deleteAllThreads(agentId: String) {
        let request = ThreadEntity.fetchRequest()
        request.predicate = NSPredicate(format: "agentId == %@", agentId)

        do {
            let entities = try stack.viewContext.fetch(request)
            entities.forEach { stack.viewContext.delete($0) }
            saveContext(stack.viewContext)
        } catch {
            Logger.data.error("ThreadRepository: Failed to delete threads for \(agentId): \(error)")
        }
    }

    // MARK: - Private Helpers

    private func fetchAgentEntity(agentId: String) -> AgentEntity? {
        let request = AgentEntity.fetchRequest()
        request.predicate = NSPredicate(format: "agentId == %@", agentId)
        request.fetchLimit = 1
        return try? stack.viewContext.fetch(request).first
    }

    private func saveContext(_ context: NSManagedObjectContext) {
        guard context.hasChanges else { return }
        do {
            try context.save()
        } catch {
            Logger.data.error("ThreadRepository: Failed to save context: \(error)")
        }
    }
}
