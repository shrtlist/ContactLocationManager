//
//  RequestLimiter.swift
//  ContactLocationManager
//

/// Allows at most `maxRequests` geocodes in total, counted across launches. The host of the geocoder
/// asks `reserve()` before each request and doesn't make it when that returns false.
/// A `nil` limit means no limit.
///
/// Relies on `ContactHistoryFetcher.runSync()` for one request at a time and no `discardCount()` during one.
/// Otherwise a `refund()` could arrive after the count was discarded and take it below zero.
actor RequestLimiter {
    private let store: any RequestCountStore
    private var maxRequests: Int?
    private var state = RequestCount()
    private var isLoaded = false

    init(maxRequests: Int?, store: any RequestCountStore = CoreDataRequestCountStore()) {
        self.maxRequests = maxRequests
        self.store = store
    }

    /// True once a request has been refused because of the limit, until the limit is raised.
    var hasRefusedRequests: Bool {
        get async {
            await load()
            return state.refused
        }
    }

    var isAtRequestLimit: Bool {
        get async {
            await load()
            guard let maxRequests else { return false }
            return state.count >= maxRequests
        }
    }

    /// Counts a request and returns true, or returns false when the limit is used up. A request that then
    /// fails to get an answer is given back with `refund()`.
    func reserve() async -> Bool {
        await load()
        if let maxRequests, state.count >= maxRequests {
            // Saved once, not for each of the addresses refused after the first.
            if !state.refused {
                state.refused = true
                store.save(state)
            }
            return false
        }
        // Counted before the request is made, so overlapping requests can't overshoot the limit.
        state.count += 1
        store.save(state)
        return true
    }

    /// Gives back a request that failed to get an answer, so it doesn't count.
    func refund() {
        state.count -= 1
        store.save(state)
    }

    /// Starts counting from zero again, in memory only. The caller clears the stored count, together with
    /// the rest of what a reset clears, so that all of it is one write.
    func discardCount() {
        state = RequestCount()
        isLoaded = true
    }

    /// Returns true if requests had been refused and the new limit lets them through now,
    /// meaning the refused addresses need geocoding again.
    func setMaxRequests(_ newValue: Int?) async -> Bool {
        await load()
        maxRequests = newValue
        guard state.refused, newValue.map({ state.count < $0 }) ?? true else { return false }
        state.refused = false
        store.save(state)
        return true
    }

    private func load() async {
        guard !isLoaded else { return }
        let loaded = await store.load()
        // `discardCount()` may have run while this waited.
        guard !isLoaded else { return }
        state = loaded
        isLoaded = true
    }
}
