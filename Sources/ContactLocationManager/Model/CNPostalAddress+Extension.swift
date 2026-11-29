//
//  CNPostalAddress+Extension.swift
//  ContactLocationManager
//
//  Created by Marco Abundo on 10/12/26.
//

import Contacts
import CryptoKit

extension CNPostalAddress {
    var addressString: String {
        CNPostalAddressFormatter.string(from: self, style: .mailingAddress)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Marks a fingerprint made from the address's fields. One without it is a `formattedFingerprint`.
    static let fingerprintPrefix = "2:"

    /// Identifies the address as the user entered it: it changes when a field is edited. Made from the fields,
    /// not `addressString`, whose layout follows the device's region for an address without a country code.
    /// A hash, so the address isn't stored a second time.
    /// Stored answers are matched by it, so changing how it's made needs an upgrade of the stored ones.
    var fingerprint: String {
        let fields = [street, subLocality, city, subAdministrativeArea, state, postalCode, country, isoCountryCode]
        return Self.fingerprintPrefix + Self.hash(fields.joined(separator: "\u{1F}"))
    }

    /// How fingerprints were made before: from the formatted text. Only used to upgrade stored ones.
    var formattedFingerprint: String { Self.hash(addressString) }

    private static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Address text for display only. Omits the country line; the stored address is unchanged.
    var displayAddressString: String {
        let mutableAddress = mutableCopy() as? CNMutablePostalAddress
        mutableAddress?.country = ""
        return CNPostalAddressFormatter.string(from: mutableAddress ?? self, style: .mailingAddress)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
