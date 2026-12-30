//
//  ContentView.swift
//  ContactLocationManagerExample
//
//  Created by Marco Abundo on 10/13/26.
//

import SwiftUI
import Contacts
import ContactLocationManager

/// What the contact counts depend on: they are read again whenever it changes.
private struct CountsTrigger: Equatable {
    let status: CNAuthorizationStatus
    let isSyncing: Bool
}

struct ContentView: View {
    @Bindable var model: ExampleModel
    @State private var showsUngeocodedAddresses = false

    private var fetcher: ContactHistoryFetcher { model.fetcher }
    private var isSyncing: Bool { fetcher.syncProgress != nil }

    var body: some View {
        NavigationStack {
            List {
                Section("Contacts") {
                    LabeledContent("Access", value: description(of: fetcher.authorizationStatus))
                    LabeledContent("Contacts", value: model.contactCount.map(String.init) ?? "–")
                    LabeledContent("Addresses", value: model.addressCount.map(String.init) ?? "–")
                }

                Section {
                    Toggle("Mock geocoder", isOn: $model.usesMockGeocoder)
                        .disabled(isSyncing)
                    // Shown on when it's the only provider left, whatever the saved setting.
                    Toggle("MapKit", isOn: Binding(get: { model.includesMapKit && !model.usesMockGeocoder },
                                                   set: { model.usesMapKit = $0 }))
                        .disabled(!model.hasProviderBesidesMapKit || model.usesMockGeocoder || isSyncing)
                    // Shown off when there's no key or the mock is on, whatever the saved setting.
                    Toggle("Mapsi", isOn: Binding(get: { model.isMapsiOn && !model.usesMockGeocoder },
                                                  set: { model.usesMapsi = $0 }))
                        // With MapKit off, the last provider on can't be switched off.
                        .disabled(model.mapsiAPIKey == nil || model.usesMockGeocoder || isSyncing
                                  || (model.isMapsiOn && !model.usesMapKit && !model.isGoogleOn))
                    Toggle("Google", isOn: Binding(get: { model.isGoogleOn && !model.usesMockGeocoder },
                                                   set: { model.usesGoogle = $0 }))
                        .disabled(model.googleAPIKey == nil || model.usesMockGeocoder || isSyncing
                                  || (model.isGoogleOn && !model.usesMapKit && !model.isMapsiOn))
                    Toggle("Limit requests", isOn: $model.limitsRequests)
                    if model.limitsRequests {
                        Stepper("Max requests: \(model.maxRequests)", value: $model.maxRequests, in: 0...10_000)
                    }
                    if fetcher.hasReachedRequestLimit {
                        Text("Request limit reached")
                            .foregroundStyle(.red)
                    }
                } header: {
                    Text("Geocoding")
                } footer: {
                    Text("The mock geocoder returns a random coordinate for each address, without the network, and finds no match for an address with an empty street. Mapsi and Google need keys in Keys.plist. MapKit can be turned off while another provider is on. Geocoders can't be switched during a sync, and only affect addresses geocoded from then on; reset to geocode everything again.")
                }

                Section("Sync") {
                    if let progress = fetcher.syncProgress {
                        ProgressView(value: progress)
                    }
                    LabeledContent("Contact Locations", value: "\(fetcher.contactLocationAnnotations.count)")
                    LabeledContent("Not found", value: "\(fetcher.ungeocodedAddresses.count)")
                    LabeledContent("Waiting to retry", value: "\(fetcher.pendingAddressCount)")
                    if case .contactsUnreadable(let underlying) = fetcher.syncError {
                        Text("Couldn't read Contacts: \(underlying.localizedDescription)")
                            .foregroundStyle(.red)
                    }
                    Button("Reset and Geocode Again", role: .destructive) {
                        Task { await fetcher.reset() }
                    }
                }

                ContactLocationsSection(fetcher: fetcher)
            }
            .navigationTitle("Example")
            .toolbar {
                if !fetcher.ungeocodedAddresses.isEmpty {
                    Button("Addresses Not Found", systemImage: "exclamationmark.triangle.fill") {
                        showsUngeocodedAddresses = true
                    }
                    .tint(.orange)
                }
            }
            .sheet(isPresented: $showsUngeocodedAddresses) {
                UngeocodedAddressesView(fetcher: fetcher)
            }
            .task {
                await fetcher.start(maxRequests: model.requestLimit)
            }
            // Counts are read at launch, when access changes and when a sync finishes. Each
            // CNContactStoreDidChange triggers a sync, so that covers changes to the contacts too.
            .task(id: CountsTrigger(status: fetcher.authorizationStatus, isSyncing: isSyncing)) {
                guard !isSyncing else { return }
                await model.refreshCounts()
            }
        }
    }

    private func description(of status: CNAuthorizationStatus) -> String {
        switch status {
        case .notDetermined: "Not determined"
        case .restricted: "Restricted"
        case .denied: "Denied"
        case .authorized: "Authorized"
        case .limited: "Limited"
        @unknown default: "Unknown"
        }
    }
}

/// A view of its own, so the list is sorted again when the locations change, not on each step of the progress bar.
private struct ContactLocationsSection: View {
    let fetcher: ContactHistoryFetcher

    var body: some View {
        Section("Contact Locations") {
            ForEach(fetcher.contactLocationAnnotations.sortedByName(), id: \.self) { annotation in
                VStack(alignment: .leading) {
                    Text(annotation.title ?? "No name")
                    Text(annotation.subtitle ?? "")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("\(annotation.coordinate.latitude), \(annotation.coordinate.longitude)")
                        .font(.caption2)
                }
            }
        }
    }
}
