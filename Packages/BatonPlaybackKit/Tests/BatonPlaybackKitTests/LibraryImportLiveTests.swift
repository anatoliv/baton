import BatonSubsonicKit
import BatonSubsonicModels
import Foundation
import XCTest
@testable import BatonPlaybackKit

/// Add music end to end, through the app's own code, against a real Baton server and a real
/// Navidrome (`specs/add-music.md`). Skipped unless every `BATON_ADD_MUSIC_E2E_*` variable is set,
/// which a person does for a throwaway Navidrome in Docker and a local `baton-gateway` pointed at
/// it with `BATON_IMPORT_DIRECTORY` inside that Navidrome's music folder. Never the owner's servers.
@MainActor
final class LibraryImportLiveTests: XCTestCase {
    func testAFileAddedThroughTheBatonServerIsListedByNavidrome() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let gateway = env["BATON_ADD_MUSIC_E2E_GATEWAY"].flatMap(URL.init(string:)),
              let token = env["BATON_ADD_MUSIC_E2E_TOKEN"],
              let navidrome = env["BATON_ADD_MUSIC_E2E_NAVIDROME"].flatMap(URL.init(string:)),
              let user = env["BATON_ADD_MUSIC_E2E_USER"], let password = env["BATON_ADD_MUSIC_E2E_PASSWORD"],
              let file = env["BATON_ADD_MUSIC_E2E_FILE"].map(URL.init(fileURLWithPath:))
        else { throw XCTSkip("set BATON_ADD_MUSIC_E2E_* to run against a throwaway Navidrome") }

        let music = NavidromeClient(credentials: NavidromeCredentials(baseURL: navidrome, username: user, secret: password,
                                                                      authMode: .tokenSalt))
        let before = try await music.search3(query: "Baton E2E Tone", songCount: 10, albumCount: 0, artistCount: 0).songs
        XCTAssertTrue(before.isEmpty, "the throwaway library must start without the track")

        let store = AddedMusicStore(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("add-music-live-\(UUID().uuidString)"), excludesAudioFromBackup: false)
        let server = GatewayLibraryImport(gatewayURL: gateway, token: token)
        let flow = LibraryImportFlow(store: store, server: { server }, library: { music },
                                     timing: .init(pollInterval: .seconds(1), scanTimeout: .seconds(60), findAttempts: 10))
        await flow.refreshServer()
        XCTAssertTrue(flow.server.isAvailable, "\(flow.server)")
        await flow.open(file: file)
        XCTAssertEqual(flow.step, .review)
        XCTAssertEqual(flow.title, "Baton E2E Tone")
        XCTAssertEqual(flow.artist, "TBX Test Artist")
        XCTAssertEqual(flow.album, "TBX E2E Album")
        XCTAssertEqual(flow.destination, .library)
        print("e2e planned path: \(flow.plannedLibraryPath ?? "nil")")
        let started = Date()
        await flow.start()
        guard case let .done(.inLibrary(song, path)) = flow.step else { return XCTFail("not listed: \(flow.step)") }
        print("e2e listed by Navidrome as id \(song.id), '\(song.title)' by \(song.artist ?? "?") on \(song.album ?? "?"), \(song.duration ?? 0) s; path \(path); \(String(format: "%.1f", Date().timeIntervalSince(started))) s")
        XCTAssertEqual(song.title, "Baton E2E Tone")
        XCTAssertFalse(song.isLocalOnly)
        // The stream URL the player would use answers with audio.
        let (_, response) = try await URLSession.shared.data(from: try music.streamURL(songID: song.id))
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)

        // The same bytes again: found by digest, not sent twice.
        let again = LibraryImportFlow(store: store, server: { server }, library: { music },
                                      timing: .init(pollInterval: .seconds(1), scanTimeout: .seconds(30), findAttempts: 5))
        await again.refreshServer()
        await again.open(file: file)
        await again.start()
        guard case let .done(.inLibrary(same, samePath)) = again.step else { return XCTFail("\(again.step)") }
        XCTAssertEqual(same.id, song.id)
        XCTAssertEqual(samePath, path)
        print("e2e duplicate: found by digest as id \(same.id), path \(samePath)")

        // The same Navidrome reached under another name is, by origin, another server: the app
        // does not offer the library (review finding 1).
        var other = URLComponents(url: navidrome, resolvingAgainstBaseURL: false)!
        other.host = other.host == "localhost" ? "127.0.0.1" : "localhost"
        let elsewhere = NavidromeClient(credentials: NavidromeCredentials(baseURL: other.url!, username: user, secret: password,
                                                                          authMode: .tokenSalt))
        let mismatch = LibraryImportFlow(store: store, server: { server }, library: { elsewhere })
        await mismatch.refreshServer()
        XCTAssertEqual(mismatch.server.reason, LibraryImportProblem.differentMusicServer.errorDescription)
        print("e2e mismatch: \(mismatch.server.reason ?? "nil")")
    }
}
