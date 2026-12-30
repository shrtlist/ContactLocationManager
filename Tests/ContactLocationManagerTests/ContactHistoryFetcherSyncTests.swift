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

        @concurrent
        private func seedPendingAddress() async {
            SkopelosClient.shared.writeSync { [contactId, postalAddressId] context in
                let row = FailedAddress.SK_create(context)
                row.contactId = contactId
                row.postalAddressId = postalAddressId
                row.addressFingerprint = "fingerprint"
                row.needsRetry = true
            }
        }

        private func storedLocations() async -> Set<String> {
            await actor.storedAddressIds(forContactId: contactId).located
        }

        @Test func theRequestLimitFlagIsRestoredWithoutASync() async {
            await actor.resetStore()
            await seedPendingAddress()
            let counter = CoreDataRequestCountStore()
            counter.save(RequestCount(count: 3, refused: true))
            let fetcher = ContactHistoryFetcher(geocoder: NoopGeocoder())

            await fetcher.setMaxRequests(3)
            #expect(fetcher.hasReachedRequestLimit)

            await fetcher.setMaxRequests(10)
            #expect(!fetcher.hasReachedRequestLimit)

            await actor.resetStore()
        }

        /// The limiter still remembers the refusal, but there is nothing left that a higher limit would look up.
        @Test func theRequestLimitFlagIsOnlySetWhileAddressesWait() async {
            await actor.resetStore()
            await seedPendingAddress()
            CoreDataRequestCountStore().save(RequestCount(count: 3, refused: true))
            let fetcher = ContactHistoryFetcher(geocoder: NoopGeocoder())
            await fetcher.setMaxRequests(3)
            #expect(fetcher.hasReachedRequestLimit)

            await actor.delete(contactIdentifier: contactId)
            await fetcher.setMaxRequests(3)
            #expect(!fetcher.hasReachedRequestLimit)

            // Another address is skipped, still under the same limit.
            await seedPendingAddress()
            await fetcher.setMaxRequests(3)
            #expect(fetcher.hasReachedRequestLimit)

            await actor.resetStore()
        }

        /// Addresses also wait after a provider error, which has nothing to do with the limit.
        @Test func anAddressWaitingForAnotherReasonDoesNotSetTheRequestLimitFlag() async {
            await actor.resetStore()
            await seedPendingAddress()
            let fetcher = ContactHistoryFetcher(geocoder: NoopGeocoder())

            await fetcher.setMaxRequests(3)

            #expect(!fetcher.hasReachedRequestLimit)
            await actor.resetStore()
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
