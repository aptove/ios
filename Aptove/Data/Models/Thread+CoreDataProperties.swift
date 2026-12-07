//  Thread+CoreDataProperties.swift
//

import Foundation
import CoreData

extension ThreadEntity {

    @nonobjc public class func fetchRequest() -> NSFetchRequest<ThreadEntity> {
        return NSFetchRequest<ThreadEntity>(entityName: "Thread")
    }

    // MARK: - Primary Key
    @NSManaged public var threadId: String?

    // MARK: - Foreign Key
    @NSManaged public var agentId: String?

    // MARK: - Thread Metadata
    @NSManaged public var title: String?
    @NSManaged public var createdAt: Date?
    @NSManaged public var lastActivity: Date?
    @NSManaged public var isDefault: Bool

    // MARK: - Relationships
    @NSManaged public var agent: AgentEntity?
    @NSManaged public var messages: NSSet?
}

// MARK: - Generated accessors for messages
extension ThreadEntity {

    @objc(addMessagesObject:)
    @NSManaged public func addToMessages(_ value: MessageEntity)

    @objc(removeMessagesObject:)
    @NSManaged public func removeFromMessages(_ value: MessageEntity)

    @objc(addMessages:)
    @NSManaged public func addToMessages(_ values: NSSet)

    @objc(removeMessages:)
    @NSManaged public func removeFromMessages(_ values: NSSet)
}
