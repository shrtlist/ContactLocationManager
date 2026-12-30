@preconcurrency import Contacts
import CoreLocation
import FailoverGeocoder
import Synchronization
import Testing
@testable import ContactLocationManager

/// Runs `duringLookup` inside each lookup, so a test can trigger an interleaving at exactly that point.
/// Like the real providers, it fails once its task is cancelled.
private final class InterruptedGeocoder: Geocoder {
    private let calls = Mutex(0)
    private let duringLookup: @Sendable (_ call: Int) async -> GeocodingError?

    init(duringLookup: @escaping @Sendable (_ call: Int) async -> GeocodingError?) { self.duringLookup = duringLookup }

    func coordinate(for postalAddress: CNPostalAddress) async throws(GeocodingError) -> CLLocationCoordinate2D? {
        let call = calls.withLock { $0 += 1; return $0 }
        if let error = await duringLookup(call) { throw error }
        if Task.isCancelled { throw .cancelled }
        return CLLocationCoordinate2D(latitude: 1, longitude: 2)
    }
}

/// What the geocoder needs to reach, but which is created after it.
@MainActor private final class Reach {
    var fetcher: ContactHistoryFetcher?
    var syncTask: Task<Void, Never>?
}

extension SharedStoreTests {
    @MainActor
    @Suite struct ContactHistoryFetcherRaceTests {
        private let reach = Reach()
        private let store = ContactActor(geocoder: NoopGeocoder(), contactKeys: ContactKeys([]))

        /// A fetcher with access, whose contact store holds `contacts` and never changes.
        private func fetcher(_ geocoder: any Geocoder, contacts: [CNContact]) -> ContactHistoryFetcher {
            let fullHistory = [.removeAll(except: Set(contacts.map(\.identifier)))] + contacts.map(ContactHistoryChange.insert)
            return ContactHistoryFetcher(geocoder: geocoder,
                                         readAuthorizationStatus: { .authorized },
                                         readHistory: { token in (Data([1]), token == nil ? fullHistory : []) })
        }

        private func locatedCount(_ contacts: [CNContact]) async -> Int {
            var count = 0
            for contact in contacts { count += await store.storedAddressIds(forContactId: contact.identifier).located.count }
            return count
        }

        /// The sync belongs to every caller that was folded into it, not to the one that happened to start it.
        @Test func cancellingTheCallerThatStartedTheSyncKeepsAResetMadeMeanwhile() async {
            await store.resetStore()
            let contacts = [makeContact(streets: ["1 Main St"]), makeContact(streets: ["2 Main St"])]
            let reach = reach
            let fetcher = fetcher(InterruptedGeocoder { call in
                if call == 1 {
                    await reach.fetcher?.reset()
                    await reach.syncTask?.cancel()
                }
                return nil
            }, contacts: contacts)
            reach.fetcher = fetcher

            let syncTask = Task { await fetcher.start(maxRequests: nil) }
            reach.syncTask = syncTask
            await syncTask.value

            #expect(syncTask.isCancelled)
            #expect(await locatedCount(contacts) == 2)
            #expect(await store.savedToken() != nil)
            await store.resetStore()
        }

        /// The running sync hasn't failed yet when the app becomes active, so it can't have asked for a retry.
        @Test func anActivationDuringASyncThatThenFailsSyncsAgain() async {
            await store.resetStore()
            let contacts = [makeContact(streets: ["1 Main St"]), makeContact(streets: ["2 Main St"])]
            let reach = reach
            let fetcher = fetcher(InterruptedGeocoder { call in
                guard call == 1 else { return nil }
                await reach.fetcher?.syncOnActivation()
                return .offline
            }, contacts: contacts)
            reach.fetcher = fetcher

            await fetcher.start(maxRequests: nil)

            #expect(await locatedCount(contacts) == 2)
            #expect(await store.savedToken() != nil)
            await store.resetStore()
        }
    }
}
