import XCTest

/// The Sound Machine from the player: the button beside
/// the clock and the moon opens the sheet, a tile tap switches the sound, Add to Mix makes a
/// mix, the Noise row's colour control picks Brown, Start plays it under the music, the pill
/// shows above the mini player with the time left, the moon menu has the section with one
/// Noise, and the pill's ✕ stops it. Tap switches and the one Noise tile: an internal task.
///
/// The demo library supplies the track, so this needs no server. A build from this checkout has
/// no recorded loops unless `SoundMachineAssets/` is present, so the walkthrough uses the noises
/// and generated sounds, and checks Thunder's tile only when the loop is there.
final class SoundMachineUITests: XCTestCase {
    private var app: XCUIApplication!
    private let track = "Variatio 6, Canone alla Seconda"
    /// The thunder loop in this checkout, which the iPhone build bundles when it is there.
    private static let bundledThunder = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("SoundMachineAssets/thunder.m4a").path

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
        app = XCUIApplication.batonUnderTest()
        // launchEnvironment, not launchArguments.
        app.launchEnvironment["baton.resetSession"] = "1"
        app.launchEnvironment["baton.demoMode"] = "YES"
        app.launchEnvironment["uitestBypassBiometrics"] = "1"
        app.launchEnvironment["BATON_DEBUG_ALARM_SYSTEM"] = "off"
        app.launchEnvironment["BATON_DEBUG_PREFERENCE_SYNC"] = "off"
    }

    override func tearDown() {
        // A run has not stopped yet in tearDown, so `hasSucceeded` is false even on a pass and
        // every run attached a "failure" shot; count the failures instead.
        if (testRun?.totalFailureCount ?? 0) > 0, let app {
            attach("failure")
        }
        app = nil
        super.tearDown()
    }

    func testAMixFromThePlayerShowsThePillAndStops() throws {
        launchForReleaseNavigation(app)

        selectReleaseTab("Search", in: app, screenTitle: "Search")
        let field = app.searchFields.firstMatch.exists ? app.searchFields.firstMatch : app.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 20), "no search field")
        field.tap()
        field.typeText("Canone\n")
        let row = app.staticTexts[track].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 20), "the demo library has no \(track)")
        row.tap()
        XCTAssertTrue(openFullPlayer(in: app))

        // The button beside the clock and the moon opens the sheet.
        let button = app.buttons["player-sound-machine"]
        XCTAssertTrue(button.waitForExistence(timeout: 10), "the player has a Sound Machine button")
        XCTAssertTrue(app.buttons["player-alarm-clock"].exists, "beside the clock")
        button.tap()
        let noise = app.buttons["sound-machine-tile-noise"]
        XCTAssertTrue(noise.waitForExistence(timeout: 10), "the sound tiles")
        XCTAssertFalse(app.buttons["sound-machine-tile-white"].exists, "one Noise tile, not three")
        XCTAssertFalse(app.buttons["sound-machine-tile-pink"].exists)
        XCTAssertFalse(app.buttons["sound-machine-tile-brown"].exists)
        let fan = app.buttons["sound-machine-tile-fan"]
        XCTAssertTrue(fan.exists, "the fan is generated, so always there")
        // Recording-only, so there when this checkout bundles SoundMachineAssets.
        if FileManager.default.fileExists(atPath: Self.bundledThunder) {
            XCTAssertTrue(app.buttons["sound-machine-tile-thunder"].exists, "Thunder's loop is bundled, so its tile is there")
        }
        XCTAssertTrue(noise.isSelected, "Pink noise alone is the first default")
        XCTAssertTrue(reveal(app.buttons["sound-machine-duration-1 hr"]).isSelected, "an hour is the first default")
        attach("01-sheet-default")

        // Tap switches: Fan instead of the noise, not beside it.
        fan.tap()
        XCTAssertTrue(fan.isSelected)
        XCTAssertFalse(noise.isSelected, "the tap switched, it did not add")
        // And back: Noise plays the colour last used, Pink.
        noise.tap()
        XCTAssertTrue(noise.isSelected)
        XCTAssertFalse(fan.isSelected)

        // The layer's swap menu: the noise layer becomes Rain. Tapped with a touch at its centre
        // (`tapCentre`); see there for why.
        let swap = reveal(app.buttons["sound-machine-layer-noise-pink"])
        settle()
        tapCentre(swap)
        let rainItem = menuItem("Rain", notTile: "sound-machine-tile-rain")
        let swapOpened = rainItem.waitForExistence(timeout: 5)
        attach("02a-swap-menu")
        XCTAssertTrue(swapOpened, "the swap menu opens")
        rainItem.tap()

        // Add to Mix, a dialog on the iPhone: Noise joins Rain, a two-sound mix. It offers Noise
        // once, in Pink, the colour last used.
        let add = reveal(app.buttons["sound-machine-add"])
        settle()
        tapCentre(add)
        let addItem = menuItem("Noise", notTile: "sound-machine-tile-noise")
        let addOpened = addItem.waitForExistence(timeout: 5)
        attach("02b-add-to-mix")
        XCTAssertFalse(menuItem("Pink", notTile: "none").exists, "Noise once, not its colours")
        if !addOpened {
            let tree = XCTAttachment(string: app.debugDescription)
            tree.name = "add-to-mix-tree"
            tree.lifetime = .keepAlways
            self.add(tree)
        }
        XCTAssertTrue(addOpened, "Add to Mix offers Noise")
        addItem.tap()
        XCTAssertTrue(app.buttons["sound-machine-layer-rain"].waitForExistence(timeout: 5), "Rain is in the mix")
        XCTAssertTrue(app.buttons["sound-machine-layer-noise-pink"].exists, "and Pink noise joined it")

        // The noise row's colour control: Brown.
        let colour = reveal(app.segmentedControls["sound-machine-noise-color"])
        colour.buttons["Brown"].tap()
        XCTAssertTrue(colour.buttons["Brown"].isSelected, "the noise layer is Brown now")
        reveal(app.buttons["sound-machine-duration-30 min"]).tap()
        XCTAssertTrue(app.buttons["sound-machine-duration-30 min"].isSelected)
        attach("02-sheet-mix")

        app.buttons["sound-machine-start"].tap()
        XCTAssertTrue(app.buttons["sound-machine-stop"].waitForExistence(timeout: 5), "Start becomes Stop")
        attach("03-sheet-playing")
        app.buttons["sound-machine-done"].tap()

        // The pill above the mini player, with the mix and the time left.
        let pill = app.buttons["sound-machine-pill"]
        XCTAssertTrue(pill.waitForExistence(timeout: 10), "the pill shows while it plays")
        XCTAssertTrue(pill.label.contains("Rain + Brown"), "pill reads \(pill.label)")
        XCTAssertTrue(pill.label.contains("30 min") || pill.label.contains("29 min"), "pill reads \(pill.label)")
        attach("04-pill")

        // The moon menu has the section.
        let moon = app.buttons["Sleep timer"].firstMatch
        if moon.waitForExistence(timeout: 3), moon.isHittable {
            moon.tap()
            XCTAssertTrue(app.buttons["Stop sound machine"].waitForExistence(timeout: 5), "the moon menu's section")
            XCTAssertTrue(app.buttons["Noise"].exists, "one Noise entry")
            XCTAssertFalse(app.buttons["Brown"].exists, "not the three colours")
            attach("05-moon-menu")
            app.buttons["Stop sound machine"].tap()
        } else {
            app.buttons["sound-machine-pill-stop"].tap()
        }

        // A two-second fade, then the pill goes.
        XCTAssertTrue(pill.waitForNonExistence(timeout: 10), "the pill goes once it has stopped")
        attach("06-stopped")
    }

    /// Home's button beside Settings opens the sheet with nothing playing, where the player's
    /// button is not there. Start shows the pill without any music; its ✕ stops.
    func testHomeOpensItWithNothingPlaying() throws {
        launchForReleaseNavigation(app)
        selectReleaseTab("Home", in: app, screenTitle: "Home")

        let button = app.buttons["home-sound-machine"]
        let settings = app.buttons["Settings"].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 10), "Home has a Sound Machine button")
        XCTAssertTrue(button.isHittable)
        XCTAssertLessThan(button.frame.maxX, settings.frame.minX, "just left of Settings")
        XCTAssertEqual(button.frame.midY, settings.frame.midY, accuracy: 4, "on the same line as Settings")
        attach("07-home-button")

        button.tap()
        XCTAssertTrue(app.buttons["sound-machine-tile-noise"].waitForExistence(timeout: 10), "the sheet opens")
        attach("08-home-sheet")
        app.buttons["sound-machine-start"].tap()
        XCTAssertTrue(app.buttons["sound-machine-stop"].waitForExistence(timeout: 5), "Start becomes Stop")
        app.buttons["sound-machine-done"].tap()

        let pill = app.buttons["sound-machine-pill"]
        XCTAssertTrue(pill.waitForExistence(timeout: 10), "the pill shows with no music loaded")
        attach("09-home-playing")
        app.buttons["sound-machine-pill-stop"].tap()
        XCTAssertTrue(pill.waitForNonExistence(timeout: 10), "the pill goes once it has stopped")
    }

    /// The person's own sound: the Your
    /// Sounds row under the grid opens straight on Add Sound, From Files takes the bundled clock
    /// (a DEBUG launch-environment file stands in for the system picker), the preview offers its
    /// name, Save lists it, a tap chooses it, and it plays with its name on the row and the pill.
    func testAddsYourOwnSoundFromFilesAndPlaysIt() throws {
        app.launchEnvironment["BATON_DEBUG_SOUND_MACHINE_IMPORT_FILE"] = Self.clockFixture
        XCTAssertTrue(FileManager.default.fileExists(atPath: Self.clockFixture), "the fixture is in the checkout")
        launchForReleaseNavigation(app)
        selectReleaseTab("Home", in: app, screenTitle: "Home")
        let home = app.buttons["home-sound-machine"]
        XCTAssertTrue(home.waitForExistence(timeout: 10))
        home.tap()
        XCTAssertTrue(app.buttons["sound-machine-tile-noise"].waitForExistence(timeout: 10), "the sheet opens")

        // Under the grid, one row by name; the grid itself is unchanged.
        let row = reveal(app.buttons["sound-machine-your-sounds"])
        XCTAssertEqual(row.label, "Your Sounds", "none yet")
        XCTAssertFalse(row.isSelected)
        attach("10-your-sounds-row")
        settle()
        row.tap()

        // With none, it opens on Add Sound.
        let fromFiles = app.buttons["sound-machine-add-from-files"]
        XCTAssertTrue(fromFiles.waitForExistence(timeout: 10), "Add Sound, straight away")
        XCTAssertTrue(app.buttons["sound-machine-add-from-link"].exists)
        attach("11-add-sound")
        fromFiles.tap()

        // Prepared, then the preview: its name from the file, Preview, Save.
        let save = app.buttons["sound-machine-import-save"]
        XCTAssertTrue(save.waitForExistence(timeout: 60), "the clock is prepared")
        let name = app.textFields["sound-machine-import-name"]
        XCTAssertEqual(name.value as? String, "Grandma's Clock", "named from the file")
        let preview = app.buttons["sound-machine-import-preview"]
        preview.tap()
        XCTAssertTrue(app.buttons["Stop Preview"].waitForExistence(timeout: 5), "the preview plays")
        attach("12-preview")
        app.buttons["Stop Preview"].tap()
        save.tap()

        // Listed by name; a tap chooses it, as a tile does.
        let mine = customSoundRow("Grandma's Clock")
        XCTAssertTrue(mine.waitForExistence(timeout: 10), "saved and listed")
        XCTAssertFalse(save.exists, "the preview is gone")
        mine.tap()
        XCTAssertTrue(mine.isSelected, "chosen")
        attach("13-your-sounds-list")
        app.buttons["sound-machine-custom-done"].tap()

        // The row names it, with the selection ring; Start plays it.
        let chosen = reveal(app.buttons["sound-machine-your-sounds"])
        XCTAssertEqual(chosen.label, "Your Sounds · Grandma's Clock")
        XCTAssertTrue(chosen.isSelected)
        XCTAssertFalse(app.buttons["sound-machine-tile-noise"].isSelected, "tap switched: the noise is not chosen")
        app.buttons["sound-machine-start"].tap()
        XCTAssertTrue(app.buttons["sound-machine-stop"].waitForExistence(timeout: 5), "it plays")
        XCTAssertTrue(app.buttons["sound-machine-your-sounds"].isSelected)
        attach("14-your-sound-playing")
        app.buttons["sound-machine-done"].tap()

        let pill = app.buttons["sound-machine-pill"]
        XCTAssertTrue(pill.waitForExistence(timeout: 10))
        XCTAssertTrue(pill.label.contains("Grandma's Clock"), "pill reads \(pill.label)")
        attach("15-your-sound-pill")
        app.buttons["sound-machine-pill-stop"].tap()
        XCTAssertTrue(pill.waitForNonExistence(timeout: 10))
    }

    /// A row of the Your Sounds list: identified by the sound's id, found here by its name.
    private func customSoundRow(_ name: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH 'sound-machine-custom-' AND NOT identifier BEGINSWITH 'sound-machine-custom-menu-' AND label == %@",
            name
        )).firstMatch
    }

    /// The clock the custom-sound test adds: 25 s of ticking with silence at both ends.
    private static let clockFixture = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().appendingPathComponent("Fixtures/Grandma's Clock.m4a").path

    /// A touch at the element's centre, where a finger would land. An internal task used it to tell
    /// test driving from a real fault: with it the layer's swap `Menu` opened while an Add to Mix
    /// `Menu` (since a dialog on the iPhone) opened for neither this nor `tap()`. Kept for the
    /// menus, so a menu that stops opening for a touch fails here.
    private func tapCentre(_ element: XCUIElement) {
        element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }

    /// A menu's item: a menu item or a button, depending on the iOS version, never the tile of
    /// the same name.
    private func menuItem(_ label: String, notTile tile: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(
            format: "(elementType == %d OR elementType == %d) AND label == %@ AND identifier != %@",
            XCUIElement.ElementType.menuItem.rawValue, XCUIElement.ElementType.button.rawValue, label, tile
        )).firstMatch
    }

    /// Lets the sheet come to rest after a scroll, so a tap lands where it was aimed.
    private func settle() {
        Thread.sleep(forTimeInterval: 1)
    }

    /// Scrolls the sheet until `element` is on screen: down the sheet first, then back up for
    /// what sits above (the durations are at the top).
    @discardableResult
    private func reveal(_ element: XCUIElement) -> XCUIElement {
        for _ in 0 ..< 5 where !(element.exists && element.isHittable) {
            app.collectionViews.firstMatch.swipeUp()
        }
        for _ in 0 ..< 8 where !(element.exists && element.isHittable) {
            app.collectionViews.firstMatch.swipeDown()
        }
        XCTAssertTrue(element.waitForExistence(timeout: 3), "\(element) is on the sheet")
        return element
    }

    private func attach(_ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
