import Contacts
import Testing
@testable import ContactLocationManager

@Suite struct VisitorTests {
    @Test func aFullHistorySparesTheContactsItAddsBack() {
        let contacts = [makeContact(streets: ["1 Main St"]), makeContact(streets: ["2 Main St"])]
        let visitor = Visitor()

        visitor.dropEverything()
        for contact in contacts { visitor.add(contact) }

        #expect(visitor.changes.count == 3)
        guard case .removeAll(let kept) = visitor.changes.first else {
            Issue.record("The drop must come first")
            return
        }
        #expect(kept == Set(contacts.map(\.identifier)))
    }

    @Test func anIncrementalHistoryRemovesNothing() {
        let visitor = Visitor()

        visitor.add(makeContact(streets: ["1 Main St"]))

        #expect(visitor.changes.count == 1)
        #expect({ if case .insert = visitor.changes.first { true } else { false } }())
    }
}
