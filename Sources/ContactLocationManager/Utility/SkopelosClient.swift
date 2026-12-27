//
//  SkopelosClient.swift
//  Skopelos
//
//  Created by Alberto DeBortoli on 31/07/2016.
//  Copyright © 2016 Alberto De Bortoli. All rights reserved.
//

import CoreData
import OSLog
import Skopelos

extension Skopelos {
    /// Bridges a synchronous `read` onto async/await. The result must be `Sendable`, so managed
    /// objects can't leave the context's queue; copy out the values you need instead.
    func read<T: Sendable>(_ block: @escaping (NSManagedObjectContext) -> T) async -> T {
        await withCheckedContinuation { continuation in
            read { context in
                continuation.resume(returning: block(context))
            }
        }
    }
}

// Skopelos serializes access to its contexts itself, so sharing one client across actors is safe once its
// write context exists. That context is a `lazy var`, which isn't thread-safe, so `shared` creates it up front.
final class SkopelosClient: Skopelos, @unchecked Sendable {
    private static let modelURL: URL = {
        guard let modelURL = Bundle.module.url(forResource: "ContactLocationManager", withExtension: "momd") else {
            fatalError("ContactLocationManager.momd is missing from the package bundle")
        }
        return modelURL
    }()

    static let shared: SkopelosClient = {
        let client = SkopelosClient(coreDataStack: makeStack(), allowsConcurrentWritings: false)
        // An empty write creates the lazy write context before two actors can race to do it.
        client.writeSync { _ in }
        return client
    }()

    /// Skopelos reads, and parents its write contexts, on `mainContext`, which it makes a main-queue context.
    /// Replacing it with a private-queue one under the same root keeps the same chain of contexts, so reads still
    /// see every write at once, but takes the reads and the merging of writes off the main thread.
    private static func makeStack() -> CoreDataStack {
        let stack = CoreDataStack(storeType: .sqlite,
                                  modelURL: modelURL,
                                  securityApplicationGroupIdentifier: nil,
                                  shouldAddStoreAsynchronously: false)
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.parent = stack.rootContext
        stack.mainContext = context
        return stack
    }

    override func handleError(_ error: NSError) {
        // clients should do the right thing here
        Logger.persistence.error("Skopelos error: \(error.localizedDescription, privacy: .public)")
    }
}
