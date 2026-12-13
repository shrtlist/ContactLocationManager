import FailoverGeocoder
import Testing
import Contacts
import CoreLocation
@testable import ContactLocationManager

extension SharedStoreTests {
    @MainActor
    @Suite struct ContactHistoryFetcherSyncTests {
        private let contactId = UUID().uuidString
        private let postalAddressId = UUID().uuidString
        private let actor = ContactActor(geocoder: NoopGeocoder(), contactKeys: ContactKeys([]))

        /// Off the main actor: Skopelos's `writeSync` blocks its caller, and the other suites write from background threads.
        @concurrent
        private func seedLocation() async {
            SkopelosClient.shared.writeSync { [contactId, postalAddressId] context in
                let location = ContactLocation.SK_create(context)
                location.contactId = contactId
                location.postalAddressId = postalAddressId
                location.latitude = 1
                location.longitude = 2
                location.addressFingerprint = "fingerprint"
            }
        }

        private func storedLocations() async -> Set<String> {
            await actor.storedAddressIds(forContactId: contactId).located
        }

        @Test func theRequestLimitFlagIsRestoredWithoutASync() async {
            let counter = CoreDataRequestCountStore()
            counter.save(RequestCount(count: 3, refused: true))
            let fetcher = ContactHistoryFetcher(geocoder: NoopGeocoder())

            await fetcher.setMaxRequests(3)
            #expect(fetcher.hasReachedRequestLimit)

            await fetcher.setMaxRequests(10)
            #expect(!fetcher.hasReachedRequestLimit)

            counter.save(RequestCount())
        }

        /// Until the host calls `start()`, nothing may touch the store, whether or not access was granted.
        @Test func resetDoesNotWipeTheStoreBeforeStart() async {
            await seedLocation()
            let fetcher = ContactHistoryFetcher(geocoder: NoopGeocoder())

            await fetcher.reset()

            #expect(await storedLocations() == [postalAddressId])
            await actor.delete(contactIdentifier: contactId)
        }
    }
}
