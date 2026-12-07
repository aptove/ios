//  Thread+CoreDataClass.swift
//

import Foundation
import CoreData

@objc(ThreadEntity)
public class ThreadEntity: NSManagedObject {
    convenience init(context: NSManagedObjectContext,
                    threadId: String,
                    agentId: String) {
        self.init(context: context)
        self.threadId = threadId
        self.agentId = agentId
        self.createdAt = Date()
        self.lastActivity = Date()
        self.isDefault = false
    }
}
