//
//  ContactHistoryFetcher.swift
//  ContactLocationManager
//
//  Created by Marco Abundo on 10/8/26.
//

// Source - https://stackoverflow.com/a/75860924
// Posted by AnderCover, modified by community. See post 'Timeline' for change history
// Retrieved 2026-10-08, License - CC BY-SA 4.0

@_exported import FailoverGeocoder
@preconcurrency import Contacts
import ContactsChangeHistory
import ContactsUI
import Observation
import OSLog
import UIKit

/// There is one fetcher per process: call `configure(...)` once at launch, then use `shared`.
/// Change its geocoder and request limit later with `setGeocoder` and `setMaxRequests`.
@MainActor
@Observable
public final class ContactHistoryFetcher {
    // `internal(set)` so tests can seed annotations without a contact store.
    public internal(set) var contactLocationAnnotations: [ContactLocationAnnotation] = []
    public internal(set) var ungeocodedAddresses: [UngeocodedAddress] = []
    public internal(set) var pendingAddressCount = 0
    public private(set) var authorizationStatus: CNAuthorizationStatus

    /// 0...1 while a sync is running, `nil` when idle. It covers reading the history and looking up again
    /// the addresses that couldn't be asked, as well as applying the changes.
    public private(set) var syncProgress: Double?

    /// True while addresses are waiting because the request limit was reached.
    /// Cleared by `setMaxRequests(_:)` once the limit is raised, by `reset()`, and by the sync that finds
    /// none of them waiting any more, for example because their contacts were deleted.
    public private(set) var hasReachedRequestLimit = false

    /// Why the fetcher couldn't read Contacts the last time it asked for changes, or `nil` if it could.
    public private(set) var syncError: ContactSyncError?

    @ObservationIgnored private let contactActor: ContactActor
    @ObservationIgnored private let limiter: RequestLimiter
    @ObservationIgnored private let readAuthorizationStatus: @Sendable () -> CNAuthorizationStatus
    @ObservationIgnored private let readHistory: @Sendable (Data?) async throws -> (Data?, [ContactHistoryChange])
    @ObservationIgnored private var isFetching = false
    @ObservationIgnored private var contactChangeObservation: Task<Void, Never>?
    @ObservationIgnored private var foregroundObservation: Task<Void, Never>?
    /// True when the last pass stopped early, so the next time the app becomes active it syncs again.
    @ObservationIgnored private var retryWhenActive = false
    @ObservationIgnored private var needsAnotherFetch = false
    /// Addresses that couldn't be asked earlier are looked up again after the next history pass.
    @ObservationIgnored private var needsRetryPass = false
    @ObservationIgnored private var startOver = false
    @ObservationIgnored private var isStarted = false

    private static var configured: ContactHistoryFetcher?

    /// The one fetcher. Call `configure(...)` first, once, at launch.
    public static var shared: ContactHistoryFetcher {
        guard let configured else {
            preconditionFailure("Call ContactHistoryFetcher.configure(...) once, before using ContactHistoryFetcher.shared")
        }
        return configured
    }

    /// Creates the shared fetcher. Call it once, at launch, before `shared`; a second call is a programmer error.
    /// It doesn't sync by itself: the host calls `start(maxRequests:)` when it's ready, for example once it
    /// knows the request limit. If access has already been granted, the locations stored by earlier syncs are
    /// published right away. Otherwise `start()` shows the system prompt, or the host calls `requestAccess()`
    /// to show it earlier.
    /// Geocoding tries MapKit first, then Google, then Mapsi. A provider without a key is left out,
    /// and MapKit is left out when `includesMapKit` is false, for example to test another provider alone.
    /// `contactKeys` are the contact properties each annotation's `contact` has loaded, on top of
    /// the postal addresses and the name, which are always loaded. The default is the name, thumbnail and type.
    /// They can only be chosen here.
    public static func configure(mapsiAPIKey: String? = nil,
                                 googleAPIKey: String? = nil,
                                 includesMapKit: Bool = true,
                                 contactKeys: [any CNKeyDescriptor] = ContactHistoryFetcher.defaultContactKeys) {
        configure(geocoder: GeocoderFactory.makeDefault(mapsiAPIKey: mapsiAPIKey,
                                                        googleAPIKey: googleAPIKey,
                                                        includesMapKit: includesMapKit),
                  contactKeys: contactKeys)
    }

    /// Like `configure(mapsiAPIKey:...)`, with your own geocoder, for example a mock.
    public static func configure(geocoder: any Geocoder,
                                 contactKeys: [any CNKeyDescriptor] = ContactHistoryFetcher.defaultContactKeys) {
        precondition(configured == nil, "ContactHistoryFetcher.configure(...) must be called only once")
        configured = ContactHistoryFetcher(geocoder: geocoder, contactKeys: contactKeys)
    }

    /// Internal so tests can build their own fetchers; hosts use `configure(...)` and `shared`.
    /// Tests also replace `readAuthorizationStatus` and `readHistory`, since they have no access to Contacts.
    init(geocoder: any Geocoder,
         maxRequests: Int? = nil,
         contactKeys: [any CNKeyDescriptor] = ContactHistoryFetcher.defaultContactKeys,
         readAuthorizationStatus: @escaping @Sendable () -> CNAuthorizationStatus = { CNContactStore.authorizationStatus(for: .contacts) },
         readHistory: @escaping @Sendable (Data?) async throws -> (Data?, [ContactHistoryChange]) = ContactHistoryFetcher.fetchHistory) {
        self.readAuthorizationStatus = readAuthorizationStatus
        self.readHistory = readHistory
        limiter = RequestLimiter(maxRequests: maxRequests)

        contactActor = ContactActor(geocoder: geocoder, limiter: limiter, contactKeys: ContactKeys(contactKeys))

        authorizationStatus = readAuthorizationStatus()

        if hasAccess {
            Task { await loadContactLocationAnnotations() }
        }
    }

    public static var defaultContactKeys: [any CNKeyDescriptor] {
        [
            CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
            CNContactThumbnailImageDataKey as CNKeyDescriptor,
            CNContactTypeKey as CNKeyDescriptor,
        ]
    }

    /// Shows the system permission prompt if the user hasn't been asked yet, and returns once they have
    /// answered. Returns at once for any other status. `start()` does this itself, so call it only to show
    /// the prompt before the host is ready to sync. It doesn't sync: `start()` does.
    public func requestAccess() async {
        authorizationStatus = readAuthorizationStatus()
        guard authorizationStatus == .notDetermined else { return }
        // The answer is read from the status, which says more than the granted flag: it tells limited
        // from full access.
        _ = try? await CNContactStore().requestAccess(for: .contacts)
        authorizationStatus = readAuthorizationStatus()
    }

    /// Asks for Contacts access if the user hasn't been asked yet, then syncs now, and again whenever the
    /// contact store changes. Call it once the host is ready to show the system prompt and to sync.
    /// Calling it again syncs again, and applies the `maxRequests` it is given.
    ///
    /// `maxRequests` is the total number of addresses that will ever be geocoded, or `nil` for no limit.
    /// Addresses beyond it are skipped and `hasReachedRequestLimit` becomes true. It's a parameter here
    /// so the first sync can't run under a limit the host hasn't decided yet: a subscriber's first sync
    /// must not be capped at the free limit. To change it later, for example when the user subscribes,
    /// call `setMaxRequests(_:)`.
    ///
    /// It waits for the user's answer before the first sync. If something else in the app already raised
    /// the prompt, for example another `CNContactStore` reading contacts, it waits for that same answer.
    /// If access is denied, nothing syncs. Cancelling the task that calls this doesn't stop a sync that has begun.
    ///
    /// The fetcher listens for `CNContactStoreDidChange` from here on. The system delivers a change made
    /// while the app was away once the app is active again, so the host needs no foreground handling.
    /// Each time the app becomes active, addresses that couldn't be looked up earlier (a provider error, or
    /// the request limit) are looked up again, and a sync that stopped early syncs again.
    public func start(maxRequests: Int?) async {
        // Before `isStarted`, so the new limit takes effect in the first sync below, not in a sync of its own.
        await setMaxRequests(maxRequests)
        isStarted = true
        // Listening starts before the first sync, so a change arriving in between isn't missed.
        if contactChangeObservation == nil {
            contactChangeObservation = Task { [weak self] in
                for await _ in NotificationCenter.default.notifications(named: .CNContactStoreDidChange) {
                    guard let self else { return }
                    await fetchChanges()
                }
            }
        }
        if foregroundObservation == nil {
            foregroundObservation = Task { [weak self] in
                for await _ in NotificationCenter.default.notifications(named: UIApplication.didBecomeActiveNotification) {
                    guard let self else { return }
                    await syncOnActivation()
                }
            }
        }
        await requestAccess()
        await fetchChanges()
    }

    /// Asks Contacts for the changes since the last sync and applies them. Does nothing until
    /// access has been granted. `start(maxRequests:)` already does this on every contact change.
    ///
    /// If the network goes down mid-sync, the sync stops without saving the history token, so the next
    /// sync reads the same changes again. A sync that stopped early, for example offline, tries again by itself
    /// the next time the app becomes active, which needs `start()` to have been called. A rate limited provider
    /// doesn't stop it: the provider is left out for the rest of the sync, and the addresses nobody could
    /// answer are looked up again later, like any that couldn't be asked.
    /// Calls that overlap are folded together: a call made during a sync returns at once, and the
    /// running sync reads the changes again straight afterwards.
    func fetchChanges() async {
        // Access can be granted through another CNContactStore, which this fetcher wouldn't otherwise see.
        authorizationStatus = readAuthorizationStatus()
        guard hasAccess else { return }
        await requestSync()
    }

    public func fetchBy(_ postalAddress: CNLabeledValue<CNPostalAddress>, contact: CNContact) -> ContactLocationAnnotation? {
        contactLocationAnnotations.first {
            $0.contact.identifier == contact.identifier && $0.labeledAddress.identifier == postalAddress.identifier
        }
    }

    public func setGeocoder(_ geocoder: any Geocoder) async {
        await contactActor.setGeocoder(geocoder)
    }

    public func setGeocoder(mapsiAPIKey: String? = nil,
                            googleAPIKey: String? = nil,
                            includesMapKit: Bool = true) async {
        await setGeocoder(GeocoderFactory.makeDefault(mapsiAPIKey: mapsiAPIKey,
                                                      googleAPIKey: googleAPIKey,
                                                      includesMapKit: includesMapKit))
    }

    /// Forgets every stored location, starts the request count from zero and geocodes every
    /// contact again. If a sync is running, it stops after the contact it is on and the new one
    /// starts then, which may be after this returns.
    /// Until `start()` has been called and access has been granted, nothing is cleared or geocoded:
    /// the reset waits for the first sync.
    public func reset() async {
        startOver = true
        await syncIfReady()
    }

    /// Changes the request limit, for example when the user subscribes. Addresses skipped under the old
    /// limit are looked up now if the new one lets them through; addresses that already have an answer
    /// are not looked up again, and nothing stored is cleared.
    /// Until `start()` has been called and access has been granted, nothing is geocoded: the skipped
    /// addresses are looked up from the first sync.
    public func setMaxRequests(_ maxRequests: Int?) async {
        let shouldRetrySkipped = await limiter.setMaxRequests(maxRequests)
        // Also right after a launch, when requests refused last time are remembered but no sync has finished yet.
        hasReachedRequestLimit = await isLimitHoldingAddressesBack()
        guard shouldRetrySkipped else { return }
        needsRetryPass = true
        await syncIfReady()
    }

    // MARK: - Private API

    private var hasAccess: Bool {
        authorizationStatus == .authorized || authorizationStatus == .limited
    }

    /// For calls that aren't asking for a sync themselves, so they can't start one before the host is ready.
    private func syncIfReady() async {
        authorizationStatus = readAuthorizationStatus()
        guard isStarted, hasAccess else { return }
        await requestSync()
    }

    /// Looks up again the addresses that couldn't be asked, and syncs if the last pass stopped early or
    /// access has been granted since the fetcher last looked, for example by a prompt that just closed.
    /// Internal so tests can call it without waiting for a notification to be delivered.
    func syncOnActivation() async {
        let hadAccess = hasAccess
        authorizationStatus = readAuthorizationStatus()
        guard hasAccess else { return }
        needsRetryPass = true
        // A running sync may still stop early, and would only say so in `retryWhenActive` after this.
        if retryWhenActive || !hadAccess || isFetching { needsAnotherFetch = true }
        await runSync()
    }

    private func requestSync() async {
        needsAnotherFetch = true
        await runSync()
    }

    /// One sync at a time. The token is only saved once a sync's changes are applied, so a sync
    /// that started meanwhile would read the same changes again. A change that arrives during a
    /// sync is picked up by another pass straight afterwards.
    /// Clearing also happens here, between passes, so it can't interleave with a running pass.
    /// `ContactActor` and `RequestLimiter` rely on this too.
    ///
    /// The passes run in a task of their own: they also do the work of calls that were folded into them, so
    /// cancelling the caller that happened to come first mustn't stop them.
    private func runSync() async {
        guard !isFetching else { return }
        isFetching = true
        await Task { await runRequestedPasses() }.value
    }

    /// Only for `runSync()`. There is no `await` between the last check for more work and clearing
    /// `isFetching`, so a call can't be folded into a sync that is already over.
    private func runRequestedPasses() async {
        defer {
            isFetching = false
            syncProgress = nil
        }

        // A provider that was rate limited during the last sync is asked again in this one.
        await contactActor.clearRateLimits()

        while startOver || needsAnotherFetch || needsRetryPass {
            if startOver {
                startOver = false
                // The count in memory goes first: a `setMaxRequests` that runs between these two awaits could
                // otherwise save the old count again after the store was cleared.
                await limiter.discardCount()
                await contactActor.resetStore()
                contactLocationAnnotations = []
                ungeocodedAddresses = []
                pendingAddressCount = 0
                hasReachedRequestLimit = false
                continue
            }
            if needsAnotherFetch {
                needsAnotherFetch = false
                await fetchChangesOnce()
                continue
            }
            needsRetryPass = false
            await retryPendingOnce()
        }
    }

    /// Stops after the current contact once a clear has been asked for, so no more geocoding
    /// requests are spent on work the clear will throw away.
    private func fetchChangesOnce() async {
        retryWhenActive = false
        advanceSyncProgress(to: 0)

        let startingToken = await contactActor.savedToken()
        let token: Data?
        let contactHistoryChanges: [ContactHistoryChange]

        do {
            (token, contactHistoryChanges) = try await readHistory(startingToken)
        } catch {
            Logger.contacts.error("Contacts history fetch failed: \(logDescription(of: error), privacy: .public)")
            if startingToken != nil, isUnusableChangeHistoryToken(error) {
                await contactActor.saveToken(nil)
                needsAnotherFetch = true
            } else {
                syncError = .contactsUnreadable(underlying: error)
                retryWhenActive = true
            }
            return
        }
        syncError = nil

        // Changes are idempotent, so after a pause the same history is simply applied again.
        for (index, contactHistoryChange) in contactHistoryChanges.enumerated() {
            do {
                try await contactActor.apply(contactHistoryChange)
            } catch {
                retryWhenActive = true
                await loadContactLocationAnnotations()
                await updateHasReachedRequestLimit()
                return
            }
            advanceSyncProgress(to: Double(index + 1) / Double(contactHistoryChanges.count))
            guard !startOver else { return }
        }

        await contactActor.saveToken(token)

        // When nothing has been published yet, the stored list is published.
        if !contactHistoryChanges.isEmpty || contactLocationAnnotations.isEmpty {
            await loadContactLocationAnnotations()
        }
        await updateHasReachedRequestLimit()
    }

    /// Looks up again the addresses that couldn't be asked earlier. Stops, like a history pass, when the
    /// device is offline or the task is cancelled, and after the current contact once a clear has been asked for.
    private func retryPendingOnce() async {
        if await limiter.isAtRequestLimit {
            await updateHasReachedRequestLimit()
            return
        }
        do {
            let changedAny = try await contactActor.retryPending(progress: { advanceSyncProgress(to: $0) },
                                                                 shouldStop: { startOver })
            if changedAny { await loadContactLocationAnnotations() }
        } catch {
            retryWhenActive = true
            await loadContactLocationAnnotations()
        }
        await updateHasReachedRequestLimit()
    }

    private func updateHasReachedRequestLimit() async {
        let isHoldingAddressesBack = await isLimitHoldingAddressesBack()
        if isHoldingAddressesBack, !hasReachedRequestLimit {
            Logger.geocoding.info("Request limit reached, skipping addresses until it is raised")
        }
        hasReachedRequestLimit = isHoldingAddressesBack
    }

    /// The limiter remembers a refusal until the limit is raised, even if the refused addresses are gone.
    private func isLimitHoldingAddressesBack() async -> Bool {
        // The limiter is asked last, so a limit raised while the store is read is seen.
        guard await contactActor.pendingCount() > 0 else { return false }
        return await limiter.hasRefusedRequests
    }

    /// A sync can run several passes, each counting from 0, so the progress holds rather than going back.
    private func advanceSyncProgress(to fraction: Double) {
        syncProgress = max(syncProgress ?? 0, fraction)
    }

    /// If the contacts can't be read, keeps what is on the map rather than blanking it.
    private func loadContactLocationAnnotations() async {
        do {
            contactLocationAnnotations = try await contactActor.fetchAll()
        } catch {
            Logger.contacts.error("Contact fetch failed: \(logDescription(of: error), privacy: .public)")
        }
        pendingAddressCount = await contactActor.pendingCount()
        do {
            ungeocodedAddresses = try await contactActor.fetchFailedAddresses(extraKeys: ContactKeys([CNContactViewController.descriptorForRequiredKeys()]))
        } catch {
            Logger.contacts.error("Ungeocoded address fetch failed: \(logDescription(of: error), privacy: .public)")
        }
    }

    @concurrent
    private static func fetchHistory(startingToken: Data?) async throws -> (Data?, [ContactHistoryChange]) {
        let fetchHistoryRequest = CNChangeHistoryFetchRequest()
        fetchHistoryRequest.startingToken = startingToken
        fetchHistoryRequest.additionalContactKeyDescriptors = [CNContactPostalAddressesKey as CNKeyDescriptor]

        let wrapper = ContactStoreWrapper(store: CNContactStore())
        let result = try wrapper.changeHistoryFetchResult(fetchHistoryRequest)
        let visitor = Visitor()
        let enumerator = result.value

        while let event = enumerator.nextObject() as? CNChangeHistoryEvent {
            event.accept(visitor)
        }

        // Save the result's token as stated in the CNContactStore documentation:
        // when fetching change history events, use the token on CNFetchResult.
        return (result.currentHistoryToken, visitor.changes)
    }
}
