import FailoverGeocoder
@preconcurrency import Contacts
import CoreLocation
import Testing
@testable import ContactLocationManager

extension SharedStoreTests {
    /// Stored answers whose fingerprints were made from the formatted address.
    /// Uses the shared store, so each test works on its own contact and removes it afterwards.
    @Suite struct ContactActorFingerprintUpgradeTests {
        private func actor(_ geocoder: any Geocoder, _ contact: CNContact) -> ContactActor {
            ContactActor(geocoder: geocoder, contactKeys: ContactKeys([]),
                         loadContacts: { [contact = Unchecked(contact)] ids, _ in
                             ids.contains(contact.value.identifier) ? [contact.value.identifier: contact.value] : [:]
                         })
        }

        /// Stores the contact's first address the old way: located, or as a failed address.
        @concurrent
        private func seed(_ contact: CNContact, fingerprint: String, failedAndNeedsRetry: Bool? = nil) async {
            let contactId = contact.identifier
            let postalAddressId = contact.postalAddresses[0].identifier
            SkopelosClient.shared.writeSync { context in
                if let failedAndNeedsRetry {
                    let row = FailedAddress.SK_create(context)
                    row.contactId = contactId
                    row.postalAddressId = postalAddressId
                    row.addressFingerprint = fingerprint
                    row.needsRetry = failedAndNeedsRetry
                } else {
                    let row = ContactLocation.SK_create(context)
                    row.contactId = contactId
                    row.postalAddressId = postalAddressId
                    row.latitude = 4
                    row.longitude = 4
                    row.addressFingerprint = fingerprint
                }
            }
        }

        private func pins(_ actor: ContactActor, _ contact: CNContact) async throws -> [Double] {
            try await actor.fetchAll().filter { $0.contact.identifier == contact.identifier }.map(\.coordinate.latitude)
        }

        @Test func aMatchingLocationKeepsItsPinWithoutALookup() async throws {
            let geocoder = ScriptedGeocoder(.latitude(9))
            let contact = makeContact(streets: ["1 Main St"])
            let actor = actor(geocoder, contact)
            await seed(contact, fingerprint: contact.postalAddresses[0].value.formattedFingerprint)

            #expect(try await pins(actor, contact) == [4])
            try await actor.apply(.update(contact))

            #expect(geocoder.calls == 0)
            #expect(try await pins(actor, contact) == [4])
            await actor.delete(contactIdentifier: contact.identifier)
        }

        /// The history replay may be the first thing to compare fingerprints.
        @Test func anUpdateBeforeAnyLoadCostsNoLookup() async throws {
            let geocoder = ScriptedGeocoder(.latitude(9))
            let contact = makeContact(streets: ["1 Main St"])
            let actor = actor(geocoder, contact)
            await seed(contact, fingerprint: contact.postalAddresses[0].value.formattedFingerprint)

            try await actor.apply(.update(contact))

            #expect(geocoder.calls == 0)
            await actor.delete(contactIdentifier: contact.identifier)
        }

        @Test(arguments: [false, true])
        func aMatchingFailedAddressStaysWhereItWas(needsRetry: Bool) async throws {
            let contact = makeContact(streets: ["Bad St"])
            let actor = actor(ScriptedGeocoder(.noMatch), contact)
            await seed(contact, fingerprint: contact.postalAddresses[0].value.formattedFingerprint,
                       failedAndNeedsRetry: needsRetry)

            let listed = try await actor.fetchFailedAddresses(extraKeys: ContactKeys([]))
                .filter { $0.contact.identifier == contact.identifier }

            #expect(listed.count == (needsRetry ? 0 : 1))
            #expect(await actor.storedAddressIds(forContactId: contact.identifier).pending.count == (needsRetry ? 1 : 0))
            await actor.delete(contactIdentifier: contact.identifier)
        }

        /// Made for other text, or under another region: it can't be told which, so it is looked up again.
        @Test(arguments: [nil, false, true] as [Bool?])
        func anAnswerThatDoesNotMatchIsLookedUpAgain(failedAndNeedsRetry: Bool?) async throws {
            let contact = makeContact(streets: ["1 Main St"])
            let actor = actor(ScriptedGeocoder(.latitude(9)), contact)
            await seed(contact, fingerprint: "another", failedAndNeedsRetry: failedAndNeedsRetry)

            #expect(try await pins(actor, contact) == [])
            #expect(await actor.storedAddressIds(forContactId: contact.identifier).pending.count == 1)
            _ = try await actor.retryPending()

            #expect(try await pins(actor, contact) == [9])
            await actor.delete(contactIdentifier: contact.identifier)
        }
    }
}

/// `CNContact` is immutable, but isn't marked `Sendable`.
private struct Unchecked<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}
