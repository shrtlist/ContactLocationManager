//
//  ContactActor.swift
//  ContactLocationManager
//
//  Created by Marco Abundo on 10/8/26.
//

// Source - https://stackoverflow.com/a/75860924
// Posted by AnderCover, modified by community. See post 'Timeline' for change history
// Retrieved 2026-10-08, License - CC BY-SA 4.0

import FailoverGeocoder
import CoreData
@preconcurrency import Contacts
import CoreLocation
import OSLog

/// A single change reported by the contact store's change history.
enum ContactHistoryChange: Sendable {
    /// Forget every contact but these, which the same history adds back. Their stored answers are kept, so
    /// reading the full history again doesn't look up, or count, unchanged addresses a second time.
    case removeAll(except: Set<String>)
    case insert(CNContact)
    case update(CNContact)
    case delete(contactIdentifier: String)
}

/// `CNKeyDescriptor`s are immutable, but aren't marked `Sendable`.
struct ContactKeys: @unchecked Sendable {
    let descriptors: [any CNKeyDescriptor]
    init(_ descriptors: [any CNKeyDescriptor]) { self.descriptors = descriptors }
}

/// Looks up addresses and stores the answers.
///
/// Relies on `ContactHistoryFetcher.runSync()` to make one change at a time. The actor alone doesn't ensure that:
/// each lookup is an `await`, so overlapping calls could look up, and count, the same address twice, or store
/// an answer after `resetStore()`.
actor ContactActor {
    private var geocoder: any Geocoder
    /// Asked before each geocode. Without one there is no request limit.
    private let limiter: RequestLimiter?
    private let contactKeys: ContactKeys
    /// Looks up contacts by identifier, with their postal addresses. Tests replace it, since the contact
    /// store can't return contacts that were never saved.
    private let loadContacts: @Sendable (Set<String>, ContactKeys) throws -> [String: CNContact]

    private var hasUpgradedFingerprints = false

    init(geocoder: any Geocoder, limiter: RequestLimiter? = nil, contactKeys: ContactKeys,
         loadContacts: @escaping @Sendable (Set<String>, ContactKeys) throws -> [String: CNContact] = ContactActor.loadFromContactStore) {
        self.geocoder = geocoder
        self.limiter = limiter
        self.contactKeys = contactKeys
        self.loadContacts = loadContacts
    }

    /// Geocodes with another geocoder from the next lookup on.
    func setGeocoder(_ geocoder: any Geocoder) {
        self.geocoder = geocoder
    }

    /// Asks every provider again from the next lookup on, if the geocoder leaves rate limited ones out.
    func clearRateLimits() async {
        await (geocoder as? any RateLimitClearing)?.clearRateLimits()
    }

    /// Builds an annotation for every ContactLocation, looking up only their contacts in one request.
    /// If an address was edited after it was located, it's left out until the new text is looked up.
    func fetchAll() async throws -> [ContactLocationAnnotation] {
        upgradeFingerprintsIfNeeded()
        let contactLocationSnapshots = await SkopelosClient.shared.read { context in
            ContactLocation.SK_all(context).map {
                ContactLocationSnapshot(contactId: $0.contactId, latitude: $0.latitude, longitude: $0.longitude, postalAddressId: $0.postalAddressId, addressFingerprint: $0.addressFingerprint)
            }
        }

        guard !contactLocationSnapshots.isEmpty else { return [] }

        let contactsById = try loadContacts(Set(contactLocationSnapshots.map(\.contactId)), contactKeys)

        return contactLocationSnapshots.compactMap { contactLocationSnapshot in
            guard let contact = contactsById[contactLocationSnapshot.contactId],
                  let labeledAddress = contact.postalAddresses.first(where: { $0.identifier == contactLocationSnapshot.postalAddressId }),
                  labeledAddress.value.fingerprint == contactLocationSnapshot.addressFingerprint else { return nil }
            return ContactLocationAnnotation(contact: contact, labeledAddress: labeledAddress, latitude: contactLocationSnapshot.latitude, longitude: contactLocationSnapshot.longitude)
        }
    }

    /// The addresses a geocoder found no match for, with their contacts.
    /// If an address was edited after the failed lookup, it's left out until the new text is looked up.
    /// With the right `extraKeys` the contacts carry what `CNContactViewController(for:)` needs, so the host can show them as given.
    /// `extraKeys` come from the caller because `CNContactViewController`'s descriptor is main-actor isolated.
    func fetchFailedAddresses(extraKeys: ContactKeys) async throws -> [UngeocodedAddress] {
        upgradeFingerprintsIfNeeded()
        let failures = await SkopelosClient.shared.read { context in
            FailedAddress.SK_all(context).filter { !$0.needsRetry }.map {
                (contactId: $0.contactId, postalAddressId: $0.postalAddressId, fingerprint: $0.addressFingerprint)
            }
        }

        guard !failures.isEmpty else { return [] }

        let keys = ContactKeys(contactKeys.descriptors + extraKeys.descriptors)
        let contactsById = try loadContacts(Set(failures.map(\.contactId)), keys)

        return failures.compactMap { failure in
            guard let contact = contactsById[failure.contactId],
                  let labeledAddress = contact.postalAddresses.first(where: { $0.identifier == failure.postalAddressId }),
                  labeledAddress.value.fingerprint == failure.fingerprint else { return nil }
            return UngeocodedAddress(contact: contact, labeledAddress: labeledAddress)
        }
    }

    func pendingCount() async -> Int {
        await SkopelosClient.shared.read { context in
            FailedAddress.SK_all(context).filter(\.needsRetry).count
        }
    }

    /// Throws `.offline` or `.cancelled` if the change couldn't be geocoded in full. See `lookUpAndStore` for what is kept.
    func apply(_ change: ContactHistoryChange) async throws(GeocodingError) {
        switch change {
        case .removeAll(let keptContactIds): removeAll(except: keptContactIds)
        case .insert(let contact): try await insert(contact)
        case .update(let contact): try await update(with: contact)
        case .delete(let identifier): delete(contactIdentifier: identifier)
        }
    }

    func resetStore() {
        SkopelosClient.shared.writeSync { context in
            ContactLocation.SK_removeAll(context)
            FailedAddress.SK_removeAll(context)
            SyncToken.SK_removeAll(context)
            RequestCounter.SK_removeAll(context)
        }
    }

    func removeAll(except keptContactIds: Set<String>) {
        SkopelosClient.shared.writeSync { context in
            for location in ContactLocation.SK_all(context) where !keptContactIds.contains(location.contactId) {
                location.SK_remove(context)
            }
            for failure in FailedAddress.SK_all(context) where !keptContactIds.contains(failure.contactId) {
                failure.SK_remove(context)
            }
        }
    }

    /// Replaces any locations already stored for the contact, so applying a change twice is harmless.
    func insert(_ contact: CNContact) async throws(GeocodingError) {
        try await update(with: contact)
    }

    /// Looks up only the addresses whose text changed since they were last answered, so an edit to something
    /// else, or a replay of the same history, costs no requests and can't lose a pin that is still right.
    ///
    /// For each address: an unchanged one is left as it is; a found one is stored; a "no match" is recorded for
    /// the user to correct; one that couldn't be asked is kept for `retryPending()`, and loses its old pin,
    /// because the address changed and the old pin belongs to a different one.
    func update(with contact: CNContact) async throws(GeocodingError) {
        upgradeFingerprintsIfNeeded()
        let answered = await answeredFingerprints(forContactId: contact.identifier)
        let needsLookup = contact.postalAddresses.filter { answered[$0.identifier] != $0.value.fingerprint }
        try await lookUpAndStore(needsLookup, for: contact)
    }
    
    /// Looks up again the addresses that couldn't be asked earlier (a provider error, or the host's request limit).
    /// Returns true if anything to publish changed: an address got an answer, or a vanished contact's rows were
    /// removed. An address whose text changed since is left to the sync, which sees the new text.
    /// Throws `.offline` or `.cancelled` so the pass can pause.
    /// `progress` gets the share of contacts done so far (0...<1) before each one, and isn't called when nothing is pending.
    /// `shouldStop` is asked before each contact; once it returns true the rest stay as they are.
    func retryPending(progress: @MainActor (Double) -> Void = { _ in },
                      shouldStop: @MainActor () -> Bool = { false }) async throws(GeocodingError) -> Bool {
        upgradeFingerprintsIfNeeded()
        let pendingAddresses = await SkopelosClient.shared.read { context in
            FailedAddress.SK_all(context).filter(\.needsRetry).map {
                (contactId: $0.contactId, postalAddressId: $0.postalAddressId, fingerprint: $0.addressFingerprint)
            }
        }
        guard !pendingAddresses.isEmpty else { return false }

        let contactsById: [String: CNContact]
        do {
            contactsById = try loadContacts(Set(pendingAddresses.map(\.contactId)), contactKeys)
        } catch {
            Logger.contacts.error("Contact fetch for retry failed: \(logDescription(of: error), privacy: .public)")
            return false
        }

        var changedAny = false
        let rowsByContact = Dictionary(grouping: pendingAddresses, by: \.contactId)
        for (index, (contactId, rows)) in rowsByContact.enumerated() {
            if await shouldStop() { break }
            await progress(Double(index) / Double(rowsByContact.count))
            guard let contact = contactsById[contactId] else {
                // Deleted, or no longer visible with limited access: nothing left to look up.
                SkopelosClient.shared.writeSync { context in
                    for row in FailedAddress.SK_all("contactId", isEqualTo: contactId, sortTerms: "contactId", ascending: false, context: context) where row.needsRetry {
                        row.SK_remove(context)
                    }
                }
                changedAny = true
                continue
            }

            let addresses = contact.postalAddresses.filter { address in
                rows.contains { $0.postalAddressId == address.identifier && $0.fingerprint == address.value.fingerprint }
            }
            guard !addresses.isEmpty else { continue }

            let lookups = try await lookUpAndStore(addresses, for: contact)
            if lookups.values.contains(where: { if case .retry = $0 { false } else { true } }) { changedAny = true }
        }
        return changedAny
    }

    func delete(contactIdentifier: String) {
        SkopelosClient.shared.writeSync { context in
            Self.delete(contactIdentifier: contactIdentifier, in: context)
        }
    }

    func savedToken() async -> Data? {
        await SkopelosClient.shared.read { context in
            SyncToken.SK_all(context).first?.data
        }
    }

    func saveToken(_ token: Data?) {
        SkopelosClient.shared.writeSync { context in
            SyncToken.SK_removeAll(context)
            if let token { SyncToken.SK_create(context).data = token }
        }
    }
    
    // MARK: - Private API

    @Sendable
    private static func loadFromContactStore(identifiers: Set<String>, keys: ContactKeys) throws -> [String: CNContact] {
        let fetchRequest = CNContactFetchRequest(keysToFetch: keys.descriptors + [
            CNContactPostalAddressesKey as CNKeyDescriptor,
            CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
        ])
        fetchRequest.predicate = CNContact.predicateForContacts(withIdentifiers: Array(identifiers))
        var contactsById = [String: CNContact]()
        try CNContactStore().enumerateContacts(with: fetchRequest) { contact, _ in
            contactsById[contact.identifier] = contact
        }
        return contactsById
    }

    /// Replaces stored fingerprints made from the formatted address with ones made from its fields, before
    /// any is compared. Synchronous, so nothing else on this actor can run part way through.
    ///
    /// One that matches the address's formatted text keeps its answer. One that doesn't was made for other text,
    /// or under another region, so the address waits for `retryPending()`. A contact that can't be read keeps
    /// its rows as they are, to be upgraded on a later launch.
    private func upgradeFingerprintsIfNeeded() {
        guard !hasUpgradedFingerprints else { return }
        var contactIds = Set<String>()
        SkopelosClient.shared.writeSync { context in
            let ids = ContactLocation.SK_all(context).filter { Self.isFormatted($0.addressFingerprint) }.map(\.contactId)
                + FailedAddress.SK_all(context).filter { Self.isFormatted($0.addressFingerprint) }.map(\.contactId)
            contactIds = Set(ids)
        }
        guard !contactIds.isEmpty else {
            hasUpgradedFingerprints = true
            return
        }

        let contactsById: [String: CNContact]
        do {
            contactsById = try loadContacts(contactIds, contactKeys)
        } catch {
            Logger.contacts.error("Contact fetch for fingerprint upgrade failed: \(logDescription(of: error), privacy: .public)")
            return
        }
        SkopelosClient.shared.writeSync { context in
            Self.upgradeFingerprints(for: contactsById, in: context)
        }
        hasUpgradedFingerprints = true
    }

    private static func isFormatted(_ fingerprint: String) -> Bool {
        !fingerprint.hasPrefix(CNPostalAddress.fingerprintPrefix)
    }

    private static func upgradeFingerprints(for contactsById: [String: CNContact], in context: NSManagedObjectContext) {
        func address(_ contactId: String, _ postalAddressId: String) -> CNPostalAddress? {
            contactsById[contactId]?.postalAddresses.first { $0.identifier == postalAddressId }?.value
        }

        for failure in FailedAddress.SK_all(context) where isFormatted(failure.addressFingerprint) {
            guard let address = address(failure.contactId, failure.postalAddressId) else { continue }
            if failure.addressFingerprint != address.formattedFingerprint { failure.needsRetry = true }
            failure.addressFingerprint = address.fingerprint
        }

        for location in ContactLocation.SK_all(context) where isFormatted(location.addressFingerprint) {
            guard let address = address(location.contactId, location.postalAddressId) else { continue }
            if location.addressFingerprint == address.formattedFingerprint {
                location.addressFingerprint = address.fingerprint
            } else {
                let row = FailedAddress.SK_create(context)
                row.contactId = location.contactId
                row.postalAddressId = location.postalAddressId
                row.addressFingerprint = address.fingerprint
                row.needsRetry = true
                location.SK_remove(context)
            }
        }
    }

    private enum Lookup {
        case located(CLLocationCoordinate2D)
        case noMatch
        /// Couldn't be asked: a provider error, a rate limit or the host's request limit. Looked up again by `retryPending()`.
        case retry
    }

    /// Geocodes the given addresses and stores the answers, keyed by postal address identifier.
    /// Throws `.offline` or `.cancelled` so the sync can pause. Going offline part way keeps the answers
    /// already paid for, so the replay asks only for the rest. A cancelled sync stores nothing
    /// for this contact, so the replay asks for all of its addresses again.
    @discardableResult
    private func lookUpAndStore(_ addresses: [CNLabeledValue<CNPostalAddress>], for contact: CNContact) async throws(GeocodingError) -> [String: Lookup] {
        var lookups: [String: Lookup] = [:]
        do throws(GeocodingError) {
            for address in addresses {
                lookups[address.identifier] = try await geocode(address.value)
            }
        } catch {
            if case .offline = error, !lookups.isEmpty { storeNow(lookups, for: contact) }
            throw error
        }
        storeNow(lookups, for: contact)
        return lookups
    }

    private func storeNow(_ lookups: [String: Lookup], for contact: CNContact) {
        SkopelosClient.shared.writeSync { context in
            Self.store(lookups, for: contact, in: context)
        }
    }

    /// The fingerprint each of the contact's addresses was last answered for (found or no match), keyed by
    /// postal address identifier. An address waiting for a retry isn't answered.
    private func answeredFingerprints(forContactId contactId: String) async -> [String: String] {
        await SkopelosClient.shared.read { context in
            var answered: [String: String] = [:]
            for row in ContactLocation.SK_all("contactId", isEqualTo: contactId, sortTerms: "contactId", ascending: false, context: context) {
                answered[row.postalAddressId] = row.addressFingerprint
            }
            for row in FailedAddress.SK_all("contactId", isEqualTo: contactId, sortTerms: "contactId", ascending: false, context: context) where !row.needsRetry {
                answered[row.postalAddressId] = row.addressFingerprint
            }
            return answered
        }
    }

    private func geocode(_ address: CNPostalAddress) async throws(GeocodingError) -> Lookup {
        // At the request limit the geocoder isn't called at all. The address is looked up again once the limit is raised.
        if let limiter, await !limiter.reserve() { return .retry }

        let coordinate: CLLocationCoordinate2D?
        do throws(GeocodingError) {
            coordinate = try await geocoder.coordinate(for: address)
        } catch {
            // A request that failed to get an answer doesn't count.
            await limiter?.refund()
            return try outcome(of: error, for: address)
        }
        guard let coordinate else {
            // The address is personal data, so it stays redacted in the unified log.
            Logger.geocoding.notice("No match for \(address.addressString, privacy: .private)")
            return .noMatch
        }
        return .located(coordinate)
    }

    private func outcome(of error: GeocodingError, for address: CNPostalAddress) throws(GeocodingError) -> Lookup {
        switch error {
        case .offline:
            throw .offline
        case .cancelled:
            throw .cancelled
        case .rateLimited:
            // Expected when a provider is rate limited, and every remaining address may hit it,
            // so it isn't logged per address.
            return .retry
        case .invalidRequest:
            // Every provider rejects the address itself, so it needs correcting, like a no match.
            Logger.geocoding.notice("Invalid address \(address.addressString, privacy: .private)")
            return .noMatch
        default:
            // A single provider reports a cancelled request as an ordinary failure, so ask the task itself.
            // Treating it as a failure would send the address to a retry that the cancelled sync never needed.
            if Task.isCancelled { throw .cancelled }
            // The address is personal data, so it stays redacted in the unified log.
            Logger.geocoding.error("Geocoding failure for \(address.addressString, privacy: .private): \(error, privacy: .public)")
            return .retry
        }
    }

    private static func delete(contactIdentifier: String, in context: NSManagedObjectContext) {
        let contactLocations = ContactLocation.SK_all("contactId", isEqualTo: contactIdentifier, sortTerms: "contactId", ascending: false, context: context)
        
        for contactLocation in contactLocations {
            contactLocation.SK_remove(context)
        }

        let failedAddresses = FailedAddress.SK_all("contactId", isEqualTo: contactIdentifier, sortTerms: "contactId", ascending: false, context: context)

        for failedAddress in failedAddresses {
            failedAddress.SK_remove(context)
        }
    }

    /// Brings the contact's rows in line with its current addresses, in one transaction. An address that
    /// has no entry in `lookups` wasn't looked up because it hasn't changed, and is left alone.
    private static func store(_ lookups: [String: Lookup], for contact: CNContact, in context: NSManagedObjectContext) {
        let locations = ContactLocation.SK_all("contactId", isEqualTo: contact.identifier, sortTerms: "contactId", ascending: false, context: context)
        let failures = FailedAddress.SK_all("contactId", isEqualTo: contact.identifier, sortTerms: "contactId", ascending: false, context: context)
        let currentIds = Set(contact.postalAddresses.map(\.identifier))

        for location in locations where !currentIds.contains(location.postalAddressId) { location.SK_remove(context) }
        for failure in failures where !currentIds.contains(failure.postalAddressId) { failure.SK_remove(context) }

        for address in contact.postalAddresses {
            guard let lookup = lookups[address.identifier] else { continue }
            let fingerprint = address.value.fingerprint
            let location = locations.first { $0.postalAddressId == address.identifier }
            let failure = failures.first { $0.postalAddressId == address.identifier }

            switch lookup {
            case .located(let coordinate):
                failure?.SK_remove(context)
                let row = location ?? ContactLocation.SK_create(context)
                row.contactId = contact.identifier
                row.postalAddressId = address.identifier
                row.latitude = coordinate.latitude
                row.longitude = coordinate.longitude
                row.addressFingerprint = fingerprint
            case .noMatch:
                location?.SK_remove(context)
                let row = failure ?? FailedAddress.SK_create(context)
                row.contactId = contact.identifier
                row.postalAddressId = address.identifier
                row.addressFingerprint = fingerprint
                row.needsRetry = false
            case .retry:
                // Only addresses without a current answer are looked up, so a pin here is for the old text.
                location?.SK_remove(context)
                let row = failure ?? FailedAddress.SK_create(context)
                row.contactId = contact.identifier
                row.postalAddressId = address.identifier
                row.addressFingerprint = fingerprint
                row.needsRetry = true
            }
        }
    }
}
