import Testing
import Contacts
import CoreLocation
import MapKit
import Synchronization
import FailoverGeocoder
@testable import ContactLocationManager

final class StubGeocoder: Geocoder {
    enum Outcome: Sendable { case coordinate(Double), noMatch, failure(GeocodingError) }
    let outcome: Outcome
    private let callCount = Mutex(0)
    var calls: Int { callCount.withLock { $0 } }

    init(_ outcome: Outcome) { self.outcome = outcome }

    func coordinate(for postalAddress: CNPostalAddress) async throws(GeocodingError) -> CLLocationCoordinate2D? {
        callCount.withLock { $0 += 1 }
        switch outcome {
        case .coordinate(let value): return CLLocationCoordinate2D(latitude: value, longitude: value)
        case .noMatch: return nil
        case .failure(let error): throw error
        }
    }
}

private let address = CNPostalAddress()

@Suite struct RequestLimiterTests {
    private func limiter(_ maxRequests: Int?) -> RequestLimiter {
        RequestLimiter(maxRequests: maxRequests, store: InMemoryRequestCountStore())
    }

    @Test func refusesOnceTheLimitIsReached() async {
        let limiter = limiter(2)
        #expect(await limiter.reserve())
        #expect(await limiter.reserve())
        #expect(await !limiter.reserve())
        #expect(await limiter.hasRefusedRequests)
    }

    @Test func isAtLimitOnceTheLimitIsUsedUp() async {
        let limiter = limiter(2)
        #expect(await !limiter.isAtRequestLimit)
        _ = await limiter.reserve()
        #expect(await !limiter.isAtRequestLimit)
        _ = await limiter.reserve()
        #expect(await limiter.isAtRequestLimit)
        _ = await limiter.setMaxRequests(3)
        #expect(await !limiter.isAtRequestLimit)
    }

    @Test func noLimitIsNeverAtLimit() async {
        let limiter = limiter(nil)
        _ = await limiter.reserve()
        #expect(await !limiter.isAtRequestLimit)
    }

    @Test func noLimitMeansNoRefusals() async {
        let limiter = limiter(nil)
        for _ in 0..<50 { #expect(await limiter.reserve()) }
        #expect(await !limiter.hasRefusedRequests)
    }

    @Test func aRefundedRequestDoesntCount() async {
        let limiter = limiter(1)
        for _ in 0..<3 {
            #expect(await limiter.reserve())
            await limiter.refund()
        }
        #expect(await !limiter.hasRefusedRequests)
    }

    @Test func raisingTheLimitAfterARefusalAsksForAResync() async {
        let limiter = limiter(1)
        _ = await limiter.reserve()
        _ = await limiter.reserve()

        let needsResync = await limiter.setMaxRequests(nil)
        #expect(needsResync)
        #expect(await !limiter.hasRefusedRequests)
        #expect(await limiter.reserve())
    }

    @Test func discardCountAllowsRequestsAgain() async {
        let limiter = limiter(1)
        _ = await limiter.reserve()
        _ = await limiter.reserve()

        await limiter.discardCount()
        #expect(await !limiter.hasRefusedRequests)
        #expect(await limiter.reserve())
    }

    @Test func raisingTheLimitWithoutARefusalNeedsNoResync() async {
        let limiter = limiter(5)
        _ = await limiter.reserve()
        #expect(await !limiter.setMaxRequests(nil))
    }
}

@Suite struct AnnotationTextTests {
    private func annotation(givenName: String = "", familyName: String = "", organization: String = "", street: String = "1 Main St", city: String = "Springfield") -> ContactLocationAnnotation {
        let contact = CNMutableContact()
        contact.givenName = givenName
        contact.familyName = familyName
        contact.organizationName = organization

        let address = CNMutablePostalAddress()
        address.street = street
        address.city = city
        contact.postalAddresses = [CNLabeledValue(label: CNLabelHome, value: address as CNPostalAddress)]

        return ContactLocationAnnotation(contact: contact, labeledAddress: contact.postalAddresses[0],
                                         latitude: 1, longitude: 2)
    }

    @Test func titleIsThePersonsName() {
        #expect(annotation(givenName: "Ada", familyName: "Lovelace").title == "Ada Lovelace")
    }

    @Test func titleUsesTheSystemNameFormat() {
        let contact = CNMutableContact()
        contact.namePrefix = "Dr."
        contact.givenName = "Ada"
        contact.middleName = "King"
        contact.familyName = "Lovelace"
        let address = CNMutablePostalAddress()
        address.street = "1 Main St"
        contact.postalAddresses = [CNLabeledValue(label: CNLabelHome, value: address as CNPostalAddress)]

        let title = ContactLocationAnnotation(contact: contact, labeledAddress: contact.postalAddresses[0],
                                              latitude: 1, longitude: 2).title

        #expect(title == "Dr. Ada King Lovelace")
    }

    @Test func titleFallsBackToTheOrganization() {
        #expect(annotation(organization: "Acme").title == "Acme")
    }

    @Test func titleIsNilWithoutAName() {
        #expect(annotation().title == nil)
    }

    /// MapKit reads `title` and `subtitle` through Objective-C, so they must be visible there.
    @Test func conformsToMKAnnotationForMapKit() {
        let annotation = annotation(givenName: "Ada", familyName: "Lovelace")
        let object: NSObject = annotation
        #expect(object.responds(to: #selector(getter: MKAnnotation.coordinate)))
        #expect(object.responds(to: #selector(getter: MKAnnotation.title)))
        #expect(object.responds(to: #selector(getter: MKAnnotation.subtitle)))
        #expect(object.value(forKey: "title") as? String == "Ada Lovelace")
    }

    @Test func subtitleIsTheMailingAddress() {
        let subtitle = annotation().subtitle
        #expect(subtitle?.contains("1 Main St") == true)
        #expect(subtitle?.contains("Springfield") == true)
    }
}
