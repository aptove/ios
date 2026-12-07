//  ThreadMigrator.swift
//
//  One-time migration that assigns all existing messages to a default thread per agent.
//  Runs at startup before setupAgentObserver() loads threads.

import Foundation
import CoreData
import os

class ThreadMigrator {
    private static let migrationKey = "thread_migration_v1_complete"
    private let stack: CoreDataStack

    init(stack: CoreDataStack = .shared) {
        self.stack = stack
    }

    func migrateIfNeeded() {
        guard !UserDefaults.standard.bool(forKey: Self.migrationKey) else { return }
        Logger.data.debug("ThreadMigrator: Running thread migration...")
        migrate()
        UserDefaults.standard.set(true, forKey: Self.migrationKey)
        Logger.data.debug("ThreadMigrator: Migration complete.")
    }

    private func migrate() {
        let context = stack.viewContext
        let agentRequest = AgentEntity.fetchRequest()

        guard let agents = try? context.fetch(agentRequest) else { return }

        for agentEntity in agents {
            guard let agentId = agentEntity.agentId else { continue }

            // Check if a default thread already exists (guard against double-run)
            let existingCheck = ThreadEntity.fetchRequest()
            existingCheck.predicate = NSPredicate(format: "agentId == %@ AND isDefault == YES", agentId)
            existingCheck.fetchLimit = 1
            if let _ = try? context.fetch(existingCheck).first { continue }

            // Use the agent's existing session ID as the threadId, or generate a new one
            let threadId = agentEntity.activeSessionId ?? UUID().uuidString

            // Create the default thread
            let thread = ThreadEntity(context: context, threadId: threadId, agentId: agentId)
            thread.isDefault = true
            thread.createdAt = agentEntity.createdAt ?? Date()
            thread.lastActivity = agentEntity.lastConnectedAt ?? agentEntity.createdAt ?? Date()
            thread.agent = agentEntity

            // Assign all messages without a threadId to this default thread
            let messageRequest = MessageEntity.fetchRequest()
            messageRequest.predicate = NSPredicate(
                format: "agentId == %@ AND (threadId == nil OR threadId == '')", agentId
            )
            if let messages = try? context.fetch(messageRequest) {
                for message in messages {
                    message.threadId = threadId
                    message.thread = thread
                }
            }

            Logger.data.debug("ThreadMigrator: Created default thread \(threadId) for agent \(agentId), assigned \((try? context.fetch(messageRequest))?.count ?? 0) messages")
        }

        guard context.hasChanges else { return }
        do {
            try context.save()
        } catch {
            Logger.data.error("ThreadMigrator: Failed to save migration: \(error)")
        }
    }
}
