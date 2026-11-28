//
//  GeocoderFactory.swift
//  ContactLocationManager
//

import Foundation
import OSLog

enum GeocoderFactory {
    /// MapKit, then Google, then Mapsi. Providers without a key are left out, so with no
    /// keys at all the chain is MapKit only. MapKit is left out too when `includesMapKit` is false.
    static func makeDefault(
        mapsiAPIKey: String?,
        googleAPIKey: String?,
        includesMapKit: Bool = true,
        session: URLSession = .shared
    ) -> any Geocoder {
        var providers: [any Geocoder] = includesMapKit ? [MapKitGeocoder()] : []

        if let key = googleAPIKey, !key.isEmpty {
            providers.append(GoogleGeocoder(apiKey: key, session: session))
        } else {
            Logger.geocoding.info("Google not configured (no API key passed), skipping Google")
        }
        if let key = mapsiAPIKey, !key.isEmpty {
            providers.append(MapsiGeocoder(apiKey: key, session: session))
        } else {
            Logger.geocoding.info("Mapsi not configured (no API key passed), skipping Mapsi")
        }

        if providers.isEmpty {
            Logger.geocoding.error("No geocoding provider is configured: MapKit is left out and there are no API keys")
        }
        return FailoverGeocoder(providers: providers)
    }
}
