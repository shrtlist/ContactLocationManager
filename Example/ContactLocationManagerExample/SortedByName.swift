//
//  SortedByName.swift
//  ContactLocationManagerExample
//

import Contacts
import ContactLocationManager

/// What the lists of located and not found addresses are sorted by.
protocol ContactAddress {
    var contact: CNContact { get }
    /// The address.
    var subtitle: String? { get }
}

extension ContactLocationAnnotation: ContactAddress {}
extension UngeocodedAddress: ContactAddress {}

extension Array where Element: ContactAddress {
    /// By family name, or else given name, or else organization. Contacts with none of them go last.
    /// The same names are ordered by given name, then address.
    func sortedByName() -> [Element] {
        map { element in
            let contact = element.contact
            let name = [contact.familyName, contact.givenName, contact.organizationName].first { !$0.isEmpty }
            return (element, [name ?? "", contact.givenName, element.subtitle ?? ""])
        }
        .sorted { (lhs: (Element, [String]), rhs: (Element, [String])) in
            if lhs.1[0].isEmpty != rhs.1[0].isEmpty { return rhs.1[0].isEmpty }
            for (left, right) in zip(lhs.1, rhs.1) {
                let order = left.localizedStandardCompare(right)
                if order != .orderedSame { return order == .orderedAscending }
            }
            return false
        }
        .map(\.0)
    }
}
