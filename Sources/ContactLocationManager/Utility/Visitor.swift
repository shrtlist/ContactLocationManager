//
//  Visitor.swift
//  ContactLocationManager
//
//  Created by Marco Abundo on 10/8/26.
//

// Source - https://stackoverflow.com/a/75860924
// Posted by AnderCover, modified by community. See post 'Timeline' for change history
// Retrieved 2026-10-08, License - CC BY-SA 4.0

@preconcurrency import Contacts

/// Collects change history events synchronously. Not `Sendable`; create it, fill it and read it within a single call.
final class Visitor: NSObject, CNChangeHistoryEventVisitor {
    private var recorded: [ContactHistoryChange] = []
    private var dropsEverything = false
    private var addedContactIds: Set<String> = []

    /// A full history starts by dropping everything and then adds every contact back, so the drop spares those.
    var changes: [ContactHistoryChange] {
        dropsEverything ? [.removeAll(except: addedContactIds)] + recorded : recorded
    }

    func visit(_ event: CNChangeHistoryDropEverythingEvent) {
        dropEverything()
    }
    
    func visit(_ event: CNChangeHistoryAddContactEvent) {
        add(event.contact)
    }
    
    func visit(_ event: CNChangeHistoryUpdateContactEvent) {
        recorded.append(.update(event.contact))
    }
    
    func visit(_ event: CNChangeHistoryDeleteContactEvent) {
        recorded.append(.delete(contactIdentifier: event.contactIdentifier))
    }

    // Apart from the events, which tests can't create.

    func dropEverything() {
        // Whatever came before is dropped too.
        recorded = []
        addedContactIds = []
        dropsEverything = true
    }

    func add(_ contact: CNContact) {
        addedContactIds.insert(contact.identifier)
        recorded.append(.insert(contact))
    }
}
