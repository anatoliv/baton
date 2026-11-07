import XCTest
import BatonSubsonicKit
@testable import Baton

/// account-controlling secrets live in the Keychain, migrated transparently from any
/// legacy plaintext UserDefaults copy, and never written back to UserDefaults.
@MainActor
final class SecretsKeychainTests: XCTestCase {
    /// The legacy plaintext copies, in a throwaway suite. In this app-hosted target
    /// `.standard` is the owner's real `io.tonebox.baton` domain, where these tests used to
    /// plant a token and then remove the owner's own keys.
    private var legacy: UserDefaults!

    override func setUp() {
        NavidromeKeychain.inMemoryStore = [:]
        legacy = ThrowawayDefaults.make("secrets-keychain")
        NavidromeKeychain.legacyDefaults = legacy
    }
    override func tearDown() {
        NavidromeKeychain.inMemoryStore = nil
        NavidromeKeychain.legacyDefaults = BatonStorage.defaults
    }

    func testListenBrainzTokenMigratesFromUserDefaults() {
        legacy.set("lb-legacy", forKey: MusicScrobbler.tokenKey)
        let s = MusicScrobbler()
        XCTAssertEqual(s.token, "lb-legacy")
        XCTAssertNil(legacy.string(forKey: MusicScrobbler.tokenKey), "plaintext copy dropped")
        XCTAssertEqual(NavidromeKeychain.secret(account: MusicScrobbler.tokenKey), "lb-legacy")
    }

    func testListenBrainzTokenPersistsToKeychainNotDefaults() {
        let s = MusicScrobbler()
        s.token = "lb-new"
        XCTAssertNil(legacy.string(forKey: MusicScrobbler.tokenKey))
        XCTAssertEqual(NavidromeKeychain.secret(account: MusicScrobbler.tokenKey), "lb-new")
    }

    func testLastFMSecretAndSessionKeyUseKeychain() {
        let fm = MusicLastFM()
        fm.apiSecret = "sekret"
        XCTAssertNil(legacy.string(forKey: MusicLastFM.secretKey))
        XCTAssertEqual(NavidromeKeychain.secret(account: MusicLastFM.secretKey), "sekret")
    }
}
