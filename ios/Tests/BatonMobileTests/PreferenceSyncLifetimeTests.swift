import BatonPlaybackKit
import Foundation
import XCTest

/// Sync cleanup must also work when UIKit/XCTest releases it outside a Swift task.
@MainActor
final class PreferenceSyncLifetimeTests: XCTestCase {
    func testSynchronousLifetimeReleasesTheObserverAndSync() {
        let name = "BatonMobileTests.sync-lifetime.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        weak var released: PreferenceSync?
        autoreleasepool {
            let sync = PreferenceSync(defaults: defaults, deviceName: "Lifetime test")
            released = sync
            sync.startObservingChanges()
            XCTAssertTrue(sync.isObservingChanges)
        }
        XCTAssertNil(released)
    }
}
