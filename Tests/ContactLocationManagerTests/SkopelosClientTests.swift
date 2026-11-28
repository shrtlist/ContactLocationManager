import Foundation
import Testing
@testable import ContactLocationManager

extension SharedStoreTests {
    @Suite struct SkopelosClientTests {
        @Test func readsRunOffTheMainThread() async {
            let onMainThread = await SkopelosClient.shared.read { _ in Thread.isMainThread }

            #expect(!onMainThread)
        }
    }
}
