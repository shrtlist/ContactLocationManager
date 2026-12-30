import FailoverGeocoder
import Testing
@preconcurrency import Contacts
import CoreLocation
@testable import ContactLocationManager

extension SharedStoreTests {
    /// Uses the shared store, so each test works on its own contact and removes it afterwards.
    @Suite struct ContactActorFingerprintTests {
        private func actor(_ geocoder: any Geocoder) -> ContactActor {
            ContactActor(geocoder: geocoder, contactKeys: ContactKeys([]))
        }

        // MARK: - Unchanged addresses

        @Test func anUnchangedAddressIsNotLookedUpAgain() async throws {
            let geocoder = ScriptedGeocoder(.latitude(7))
            let actor = actor(geocoder)
            let contact = makeContact(streets: ["1 Main St"])
            try await actor.apply(.insert(contact))

            try await actor.apply(.update(contact))

            #expect(geocoder.calls == 1)
            #expect(await actor.storedLatitudes(forContactId: contact.identifier).values.first == 7)
            await actor.delete(contactIdentifier: contact.identifier)
        }

        @Test func anUnchangedNoMatchIsNotAskedAgain() async throws {
            let geocoder = ScriptedGeocoder(.noMatch)
            let actor = actor(geocoder)
            let contact = makeContact(streets: ["Bad St"])
            try await actor.apply(.insert(contact))

            try await actor.apply(.update(contact))

            #expect(geocoder.calls == 1)
            #expect(await actor.storedAddressIds(forContactId: contact.identifier).failed.count == 1)
            await actor.delete(contactIdentifier: contact.identifier)
        }

        /// An outage or the request limit while the user edits something else must not cost the contact its pin.
        @Test(arguments: [GeocodingError.unavailable, .unauthorized, .invalidRequest, .offline, .rateLimited])
        func aFailureWhileAnUnrelatedFieldChangesKeepsThePin(error: GeocodingError) async throws {
            let geocoder = ScriptedGeocoder(.latitude(7))
            let actor = actor(geocoder)
            let contact = makeContact(streets: ["1 Main St"])
            try await actor.apply(.insert(contact))

            geocoder.answer = .failure(error)
            try await actor.apply(.update(contact))

            #expect(geocoder.calls == 1)
            #expect(await actor.storedLatitudes(forContactId: contact.identifier).values.first == 7)
            await actor.delete(contactIdentifier: contact.identifier)
        }

        /// The stored coordinate was for the old text, so the moved address mustn't be shown there.
        @Test(arguments: [GeocodingError.offline, .cancelled])
        func aMovedAddressNotYetAskedHasNoPin(error: GeocodingError) async throws {
            let geocoder = ScriptedGeocoder(.latitude(7))
            let contact = makeContact(streets: ["1 Old St", "2 Same St"])
            let moved = edited(contact, streets: [0: "3 New St"])
            // The contact store already holds the new address.
            let actor = ContactActor(geocoder: geocoder, contactKeys: ContactKeys([]),
                                     loadContacts: { _, _ in [moved.identifier: moved] })
            try await actor.apply(.insert(contact))

            geocoder.answer = .failure(error)
            await #expect(throws: error) { try await actor.apply(.update(moved)) }

            let pins = try await actor.fetchAll().filter { $0.contact.identifier == contact.identifier }
            #expect(pins.map(\.labeledAddress.value.street) == ["2 Same St"])

            await actor.delete(contactIdentifier: contact.identifier)
        }

        // MARK: - Reset

        @Test func resetStoreClearsEverythingAResetStartsOverFrom() async throws {
            let actor = actor(ScriptedGeocoder(.latitude(7)))
            let contact = makeContact(streets: ["1 Main St"])
            try await actor.apply(.insert(contact))
            await actor.saveToken(Data([1]))
            let counter = CoreDataRequestCountStore()
            counter.save(RequestCount(count: 3, refused: true))

            await actor.resetStore()

            let stored = await actor.storedAddressIds(forContactId: contact.identifier)
            #expect(stored.located.isEmpty && stored.failed.isEmpty && stored.pending.isEmpty)
            #expect(await actor.savedToken() == nil)
            #expect(await counter.load().count == 0)
            #expect(await !counter.load().refused)
        }

        // MARK: - A pause part way through a contact

        @Test func goingOfflinePartWayKeepsTheAnswersAlreadyPaidFor() async throws {
            let geocoder = StopsAfterGeocoder(finding: 2, then: .offline)
            let actor = actor(geocoder)
            let contact = makeContact(streets: ["1 Main St", "2 Main St", "3 Main St"])

            await #expect(throws: GeocodingError.offline) { try await actor.apply(.insert(contact)) }
            #expect(await actor.storedAddressIds(forContactId: contact.identifier).located.count == 2)

            geocoder.recover()
            try await actor.apply(.insert(contact))

            #expect(geocoder.calls == 4)
            #expect(await actor.storedAddressIds(forContactId: contact.identifier).located.count == 3)
            await actor.delete(contactIdentifier: contact.identifier)
        }

        /// A first sync reads the full history, which starts by dropping everything. After a pause it is replayed.
        @Test func replayingAFullHistoryKeepsTheAnswersAlreadyPaidFor() async throws {
            let geocoder = StopsAfterGeocoder(finding: 2, then: .offline)
            let actor = actor(geocoder)
            let contact = makeContact(streets: ["1 Main St", "2 Main St", "3 Main St"])
            let history: [ContactHistoryChange] = [.removeAll(except: [contact.identifier]), .insert(contact)]

            try await actor.apply(history[0])
            await #expect(throws: GeocodingError.offline) { try await actor.apply(history[1]) }

            geocoder.recover()
            for change in history { try await actor.apply(change) }

            #expect(geocoder.calls == 4)
            #expect(await actor.storedAddressIds(forContactId: contact.identifier).located.count == 3)
            await actor.delete(contactIdentifier: contact.identifier)
        }

        @Test func aFullHistoryForgetsContactsItDoesNotAddBack() async throws {
            let actor = actor(ScriptedGeocoder(.latitude(1)))
            let kept = makeContact(streets: ["1 Main St"])
            let gone = makeContact(streets: ["2 Main St"])
            try await actor.apply(.insert(kept))
            try await actor.apply(.insert(gone))

            try await actor.apply(.removeAll(except: [kept.identifier]))

            #expect(await actor.storedAddressIds(forContactId: kept.identifier).located.count == 1)
            #expect(await actor.storedAddressIds(forContactId: gone.identifier).located.isEmpty)
            await actor.delete(contactIdentifier: kept.identifier)
        }

        @Test func aCancelledSyncStoresNothing() async throws {
            let geocoder = StopsAfterGeocoder(finding: 2, then: .cancelled)
            let actor = actor(geocoder)
            let contact = makeContact(streets: ["1 Main St", "2 Main St", "3 Main St"])

            await #expect(throws: GeocodingError.cancelled) { try await actor.apply(.insert(contact)) }

            let stored = await actor.storedAddressIds(forContactId: contact.identifier)
            #expect(stored.located.isEmpty && stored.pending.isEmpty && stored.failed.isEmpty)
        }

        @Test func onlyTheChangedAddressIsLookedUp() async throws {
            let geocoder = ScriptedGeocoder(.latitude(1))
            let actor = actor(geocoder)
            let contact = makeContact(streets: ["1 Main St", "2 Main St"])
            try await actor.apply(.insert(contact))
            geocoder.answer = .latitude(9)

            try await actor.apply(.update(edited(contact, streets: [1: "3 Main St"])))

            let ids = contact.postalAddresses.map(\.identifier)
            let latitudes = await actor.storedLatitudes(forContactId: contact.identifier)
            #expect(geocoder.calls == 3)
            #expect(latitudes[ids[0]] == 1)
            #expect(latitudes[ids[1]] == 9)
            await actor.delete(contactIdentifier: contact.identifier)
        }

        // MARK: - Changed addresses

        @Test func aChangedAddressGetsTheNewCoordinate() async throws {
            let geocoder = ScriptedGeocoder(.latitude(1))
            let actor = actor(geocoder)
            let contact = makeContact(streets: ["1 Main St"])
            try await actor.apply(.insert(contact))
            geocoder.answer = .latitude(5)

            try await actor.apply(.update(edited(contact, streets: [0: "2 Main St"])))

            #expect(await actor.storedLatitudes(forContactId: contact.identifier).values.first == 5)
            await actor.delete(contactIdentifier: contact.identifier)
        }

        /// The old pin is for the old address, so it must not stay on the map.
        @Test(arguments: [GeocodingError.unavailable, .rateLimited])
        func aChangedAddressThatCouldNotBeAskedLosesItsOldPin(error: GeocodingError) async throws {
            let geocoder = ScriptedGeocoder(.latitude(1))
            let actor = actor(geocoder)
            let contact = makeContact(streets: ["1 Main St"])
            try await actor.apply(.insert(contact))
            geocoder.answer = .failure(error)

            try await actor.apply(.update(edited(contact, streets: [0: "2 Main St"])))

            let stored = await actor.storedAddressIds(forContactId: contact.identifier)
            #expect(stored.located.isEmpty)
            #expect(stored.failed.isEmpty)
            #expect(stored.pending.count == 1)
            await actor.delete(contactIdentifier: contact.identifier)
        }

        @Test func aChangedAddressWithNoMatchMovesFromTheMapToTheFailureList() async throws {
            let geocoder = ScriptedGeocoder(.latitude(1))
            let actor = actor(geocoder)
            let contact = makeContact(streets: ["1 Main St"])
            try await actor.apply(.insert(contact))
            geocoder.answer = .noMatch

            try await actor.apply(.update(edited(contact, streets: [0: "Nowhere"])))

            let stored = await actor.storedAddressIds(forContactId: contact.identifier)
            #expect(stored.located.isEmpty)
            #expect(stored.failed.count == 1)
            await actor.delete(contactIdentifier: contact.identifier)
        }

        @Test func aRemovedAddressLosesItsRows() async throws {
            let geocoder = ScriptedGeocoder(.latitude(1))
            let actor = actor(geocoder)
            let contact = makeContact(streets: ["1 Main St", "2 Main St"])
            try await actor.apply(.insert(contact))
            let remaining = contact.mutableCopy() as! CNMutableContact
            remaining.postalAddresses = [contact.postalAddresses[0]]

            try await actor.apply(.update(remaining))

            let stored = await actor.storedAddressIds(forContactId: contact.identifier)
            #expect(stored.located == [contact.postalAddresses[0].identifier])
            await actor.delete(contactIdentifier: contact.identifier)
        }
    }
}

@Suite struct AddressFingerprintTests {
    private func address(street: String, city: String = "") -> CNPostalAddress {
        let address = CNMutablePostalAddress()
        address.street = street
        address.city = city
        return address
    }

    @Test func sameTextSameFingerprint() {
        #expect(address(street: "1 Main St").fingerprint == address(street: "1 Main St").fingerprint)
    }

    @Test func differentTextDifferentFingerprint() {
        #expect(address(street: "1 Main St").fingerprint != address(street: "2 Main St").fingerprint)
        #expect(address(street: "1 Main St").fingerprint != address(street: "1 Main St", city: "Springfield").fingerprint)
    }

    /// A new value for the same fields would hide every stored answer, so this pins it down.
    @Test func theSameFieldsAlwaysGiveThisValue() {
        let address = CNMutablePostalAddress()
        address.street = "1 Main St"
        address.city = "Springfield"
        #expect(address.fingerprint == "2:3d1cbd4dccb10fdff07e9d35488551254c873e9c6beae7a5943052a2b0352596")
    }

    @Test func doesNotContainTheAddress() {
        #expect(!address(street: "1 Main St").fingerprint.contains("Main"))
    }
}
