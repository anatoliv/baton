import XCTest

/// Add Music on the iPhone (`specs/add-music.md`): Library's +, From Files, the
/// review screen, Keep on this iPhone, Play, and the track listed under On This iPhone.
///
/// The system file picker runs out of process and its Files locations cannot be seeded from a
/// test, so `uitestPickedAudioResource` (DEBUG only) names a bundled demo track and From Files
/// takes a copy of it in place of the picker. Reading, hashing, decoding, the review, the store
/// and the player after the pick are the real path. In demo mode no Baton server is set up, so
/// the library destination says why and the device is the one on offer. Environment, never
/// launch arguments.
final class AddMusicUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
        app = XCUIApplication.batonUnderTest()
        app.launchEnvironment["baton.resetSession"] = "1"
        app.launchEnvironment["baton.demoMode"] = "YES"
        app.launchEnvironment["uitestBypassBiometrics"] = "1"
        app.launchEnvironment["BATON_DEBUG_PREFERENCE_SYNC"] = "off"
        app.launchEnvironment["uitestPickedAudioResource"] = "demo-1"
    }

    override func tearDown() { app = nil; super.tearDown() }

    private func attach(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func replaceText(in field: XCUIElement, with text: String) {
        field.tap()
        let existing = (field.value as? String) ?? ""
        if !existing.isEmpty {
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: existing.count + 2))
        }
        field.typeText(text)
    }

    func testAddFromFilesKeepsTheTrackOnThisIPhone() throws {
        launchForReleaseNavigation(app)
        let library = app.buttons["Library"].firstMatch
        XCTAssertTrue(library.waitForExistence(timeout: 20), "no Library tab")
        library.tap()

        let plus = app.buttons["library-add-music"].firstMatch
        XCTAssertTrue(plus.waitForExistence(timeout: 10), "Library has no Add Music +\n\(app.debugDescription)")
        plus.tap()

        let fromFiles = app.buttons["add-music-from-files"].firstMatch
        XCTAssertTrue(fromFiles.waitForExistence(timeout: 10), "the Add Music sheet did not open")
        let reason = app.staticTexts["add-music-server-reason"].firstMatch
        XCTAssertTrue(reason.waitForExistence(timeout: 10), "with no Baton server the sheet must say why")
        attach("add-music-1-source")
        fromFiles.tap()

        let title = app.textFields["add-music-title"].firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 20), "the review screen did not appear\n\(app.debugDescription)")
        XCTAssertFalse(((title.value as? String) ?? "").isEmpty, "the title is filled from the tags or the file name")
        XCTAssertEqual(app.textFields["add-music-artist"].firstMatch.value as? String, "Kimiko Ishizaka",
                       "the artist is read from the file name when the tags have none")
        XCTAssertFalse(app.staticTexts["Unknown length"].exists, "a decodable file shows its length")
        attach("add-music-2-review")

        replaceText(in: title, with: "UITest Kept Track")
        // The library is not on offer without a Baton server; the device is, and is chosen.
        let libraryChoice = app.buttons["add-music-destination-library"].firstMatch
        XCTAssertTrue(libraryChoice.exists)
        XCTAssertFalse(libraryChoice.isEnabled, "Add to my library needs a Baton server set up to add music")
        let device = app.buttons["add-music-destination-device"].firstMatch
        XCTAssertTrue(device.isEnabled)
        device.tap()
        let start = app.buttons["add-music-start"].firstMatch
        if !start.isHittable { app.swipeUp() }
        XCTAssertTrue(start.isEnabled)
        start.tap()

        let done = app.staticTexts["add-music-done-title"].firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 20), "keeping the track did not finish\n\(app.debugDescription)")
        XCTAssertEqual(done.label, "Kept on this iPhone")
        attach("add-music-3-kept")

        let play = app.buttons["add-music-play"].firstMatch
        XCTAssertTrue(play.exists, "a kept track offers Play")
        play.tap()
        XCTAssertTrue(fromFiles.waitForNonExistence(timeout: 5) || !app.staticTexts["add-music-done-title"].exists,
                      "Play closes the sheet")
        XCTAssertTrue(app.staticTexts["UITest Kept Track"].firstMatch.waitForExistence(timeout: 15),
                      "the kept track is what plays\n\(app.debugDescription)")
        attach("add-music-4-playing")

        // Listed under Library → On This iPhone.
        library.tap()
        var row = app.staticTexts["On This iPhone"].firstMatch
        if !row.waitForExistence(timeout: 5) || !row.isHittable { app.swipeUp(); row = app.staticTexts["On This iPhone"].firstMatch }
        XCTAssertTrue(row.waitForExistence(timeout: 10), "Library has no On This iPhone\n\(app.debugDescription)")
        row.tap()
        let kept = app.buttons["added-track-UITest Kept Track"].firstMatch
        XCTAssertTrue(kept.waitForExistence(timeout: 10), "the kept track is not listed\n\(app.debugDescription)")
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'Only on this device'")).firstMatch.exists,
                      "the list says what a device-only track cannot do")
        attach("add-music-5-on-this-iphone")
    }
}
