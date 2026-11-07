import BatonPlaybackKit
import BatonSubsonicModels
import BatonSubsonicKit
import XCTest
@testable import BatonMobile

/// The A–Z rail's index. Letters come from the data, not a fixed alphabet.
final class AlphabetIndexTests: XCTestCase {
    func testLettersComeFromTheDataInOrder() {
        let entries = AlphabetIndex.entries(from: [
            ("1", "Abbey Road"), ("2", "Aja"), ("3", "Blue"), ("4", "Kind of Blue"),
        ])
        XCTAssertEqual(entries.map(\.letter), ["A", "B", "K"])
        XCTAssertEqual(entries.first?.firstID, "1", "the target is the FIRST item under the letter")
    }

    func testDigitsAndPunctuationPoolUnderHash() {
        XCTAssertEqual(AlphabetIndex.bucket(for: "1989"), "#")
        XCTAssertEqual(AlphabetIndex.bucket(for: "…And Justice for All"), "#")
    }

    /// "Édith" files under E — the rail must agree with the sort about where she lives.
    func testDiacriticsFoldToTheirBaseLetter() {
        XCTAssertEqual(AlphabetIndex.bucket(for: "Édith Piaf"), "E")
        XCTAssertEqual(AlphabetIndex.bucket(for: "Ólafur Arnalds"), "O")
    }

    func testEmptyNamesDoNotCrashTheBucketing() {
        XCTAssertEqual(AlphabetIndex.bucket(for: ""), "#")
        XCTAssertEqual(AlphabetIndex.bucket(for: "   "), "#")
    }
}

/// Search's memory: entities, capped, promoted on re-open.
@MainActor
final class SearchRecentsTests: XCTestCase {
    private func makeStore() -> (SearchRecents, UserDefaults) {
        let defaults = UserDefaults(suiteName: ThrowawayDefaults.name("recents"))!
        return (SearchRecents(defaults: defaults), defaults)
    }

    func testOpeningAnAlbumRecordsIt() {
        let (store, _) = makeStore()
        store.record(album: NavidromeAlbum(id: "a1", name: "Aja", artist: "Steely Dan"))

        XCTAssertEqual(store.entries.first?.title, "Aja")
        XCTAssertEqual(store.entries.first?.kind, .album)
    }

    /// Re-opening promotes rather than duplicates — the list is "what I come back to".
    func testReopeningPromotesInsteadOfDuplicating() {
        let (store, _) = makeStore()
        store.record(album: NavidromeAlbum(id: "a1", name: "Aja"))
        store.record(album: NavidromeAlbum(id: "a2", name: "Blue"))
        store.record(album: NavidromeAlbum(id: "a1", name: "Aja"))

        XCTAssertEqual(store.entries.map(\.id), ["a1", "a2"])
    }

    func testTheListIsCapped() {
        let (store, _) = makeStore()
        for index in 0 ..< 20 {
            store.record(album: NavidromeAlbum(id: "a\(index)", name: "Album \(index)"))
        }
        XCTAssertEqual(store.entries.count, SearchRecents.cap)
        XCTAssertEqual(store.entries.first?.id, "a19", "newest first")
    }

    func testRecentsSurviveARelaunch() {
        let defaults = UserDefaults(suiteName: ThrowawayDefaults.name("recents.persist"))!
        SearchRecents(defaults: defaults).record(artist: NavidromeArtist(id: "ar1", name: "Dido", albumCount: 3))

        let reloaded = SearchRecents(defaults: defaults)

        XCTAssertEqual(reloaded.entries.first?.title, "Dido")
        XCTAssertEqual(reloaded.entries.first?.subtitle, "3 albums")
    }

    /// The stored entry must rebuild something the detail screens can open.
    func testEntriesRebuildNavigableEntities() {
        let (store, _) = makeStore()
        store.record(album: NavidromeAlbum(id: "a1", name: "Aja", artist: "Steely Dan"))

        let album = store.album(for: store.entries[0])

        XCTAssertEqual(album?.id, "a1")
        XCTAssertNil(store.artist(for: store.entries[0]), "an album entry must not pose as an artist")
    }
}

/// The Library's editable layout.
@MainActor
final class LibraryLayoutTests: XCTestCase {
    private func makeLayout() -> (LibraryLayout, UserDefaults) {
        let defaults = UserDefaults(suiteName: ThrowawayDefaults.name("layout"))!
        return (LibraryLayout(defaults: defaults), defaults)
    }

    func testTheDefaultShowsEverythingInDeclaredOrder() {
        let (layout, _) = makeLayout()
        XCTAssertEqual(layout.visible, LibrarySection.allCases)
    }

    /// The merge rule that matters: a section this build knows and the saved layout
    /// doesn't gets appended VISIBLE — otherwise every new feature ships hidden from
    /// anyone who ever touched Edit.
    func testNewSectionsAppearForPeopleWithASavedLayout() {
        let saved = ["radio", "liked"]   // an old layout, from before Folders existed
        let resolved = LibraryLayout.resolve(saved: saved)

        XCTAssertEqual(resolved.prefix(2).map(\.rawValue), ["radio", "liked"])
        XCTAssertTrue(resolved.contains(.folders), "a new section must not be lost to an old layout")
    }

    /// Books was split off Clippings: a layout saved before it puts Books right
    /// after Clippings, visible, and leaves everything else where it was.
    func testBooksLandsNextToClippingsInASavedLayout() {
        let saved = ["clippings", "liked", "radio", "playlists"]
        let resolved = LibraryLayout.resolve(saved: saved).map(\.rawValue)
        XCTAssertEqual(Array(resolved.prefix(5)), ["clippings", "books", "liked", "radio", "playlists"])
        XCTAssertEqual(resolved.count, LibrarySection.allCases.count)
        XCTAssertEqual(LibraryLayout.resolve(saved: []).firstIndex(of: .books),
                       LibraryLayout.resolve(saved: []).firstIndex(of: .clippings).map { $0 + 1 },
                       "the default order has Books after Clippings too")
    }

    /// On This iPhone (Add Music) joins a saved layout beside Downloads, visible.
    func testOnThisIPhoneLandsNextToDownloadsInASavedLayout() {
        let resolved = LibraryLayout.resolve(saved: ["downloads", "liked", "radio"]).map(\.rawValue)
        XCTAssertEqual(Array(resolved.prefix(3)), ["downloads", "onDevice", "liked"])
        XCTAssertEqual(LibrarySection.onDevice.title, "On This iPhone")
    }

    func testUnknownSavedIDsAreDroppedNotFatal() {
        let resolved = LibraryLayout.resolve(saved: ["liked", "cassettes", "radio"])
        XCTAssertFalse(resolved.map(\.rawValue).contains("cassettes"))
        XCTAssertEqual(resolved.count, LibrarySection.allCases.count)
    }

    func testHidingPersistsAcrossRelaunch() {
        let defaults = UserDefaults(suiteName: ThrowawayDefaults.name("layout.persist"))!
        LibraryLayout(defaults: defaults).setVisible(.radio, false)

        let reloaded = LibraryLayout(defaults: defaults)

        XCTAssertFalse(reloaded.isVisible(.radio))
        XCTAssertFalse(reloaded.visible.contains(.radio))
    }

    /// A Library with zero rows is a blank tab with no way to understand why.
    func testTheLastSectionCannotBeHidden() {
        let (layout, _) = makeLayout()
        for section in LibrarySection.allCases {
            layout.setVisible(section, false)
        }
        XCTAssertFalse(layout.visible.isEmpty, "at least one row must always survive")
    }
}

/// Playlist ordering and the row subtitle.
final class PlaylistSortTests: XCTestCase {
    private let playlists = [
        NavidromePlaylist(id: "1", name: "Zebra", songCount: 10, duration: 100),
        NavidromePlaylist(id: "2", name: "alpha", songCount: 95, duration: 25_020),
        NavidromePlaylist(id: "3", name: "Mid", songCount: 40, duration: 9_000),
    ]

    func testNameSortIsCaseInsensitive() {
        XCTAssertEqual(PlaylistSort.name.sorted(playlists).map(\.id), ["2", "3", "1"],
                       "\"alpha\" before \"Mid\" — case must not decide the order")
    }

    func testTracksAndDurationSortBiggestFirst() {
        XCTAssertEqual(PlaylistSort.tracks.sorted(playlists).first?.id, "2")
        XCTAssertEqual(PlaylistSort.duration.sorted(playlists).first?.id, "2")
    }

    func testSubtitleCarriesTheHours() {
        XCTAssertEqual(playlistSubtitle(playlists[1]), "95 songs · 6h 57m")
        XCTAssertEqual(playlistSubtitle(NavidromePlaylist(id: "4", name: "Short", songCount: 1, duration: 300)),
                       "1 song · 5m")
    }

    func testSubtitleWithoutADurationIsJustTheCount() {
        XCTAssertEqual(playlistSubtitle(NavidromePlaylist(id: "5", name: "N", songCount: 7)), "7 songs")
    }
}


// `PlayTimeTests` moved to BatonPlaybackKit alongside the formatter itself. The package
// tests cover everything these did and the boundary these missed: every case here used a
// duration under an hour or over it by minutes, never 3599 vs 3600, which is where six
// Mac copies of this logic were wrong the whole time.
