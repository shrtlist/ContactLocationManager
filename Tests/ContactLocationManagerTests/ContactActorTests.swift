import FailoverGeocoder
import Testing
import Contacts
@testable import ContactLocationManager

extension SharedStoreTests {
    @Suite struct ContactActorCancellationTests {
        private func actor(throwing error: GeocodingError) -> ContactActor {
            ContactActor(geocoder: ScriptedGeocoder(.failure(error)), contactKeys: ContactKeys([]))
        }

        /// Storing "no match" for a cancelled lookup would lose the address once the token moves on.
        @Test func cancelledGeocodingPausesInsteadOfStoringNoMatch() async {
            await #expect(throws: GeocodingError.cancelled) {
                try await actor(throwing: .cancelled).apply(.insert(makeContact(streets: ["1 Home St"])))
            }
        }

        /// A lone provider reports cancellation as `.unavailable`, so the task's own state decides.
        @Test func failureInACancelledTaskPausesInsteadOfStoringNoMatch() async {
            let actor = actor(throwing: .unavailable)
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return await Result { () async throws(GeocodingError) in
                    try await actor.apply(.update(makeContact(streets: ["1 Home St"])))
                }
            }
            let result = await task.value
            #expect({ if case .failure(.cancelled) = result { true } else { false } }())
        }
    }
}
