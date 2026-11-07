import XCTest

/// Opt-in continuation of the Settings walk on its existing isolated simulator suite.
/// Rechecks service defaults, then observes the previously unfinished Share/control path.
final class GatingShareAcceptanceUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        try super.setUpWithError()
        guard ProcessInfo.processInfo.environment["BATON_GATING_WALK"] == "1" else {
            throw XCTSkip("isolated gating acceptance requires BATON_GATING_WALK=1")
        }
        continueAfterFailure = false
        app = XCUIApplication.batonUnderTest()
        app.launchEnvironment["baton.defaultsSuite"] = try XCTUnwrap(ProcessInfo.processInfo.environment["BATON_GATING_SUITE"])
        app.launchEnvironment["baton.demoMode"] = "YES"
        app.launchEnvironment["BATON_DEBUG_GATING_NETWORK_LOG"] = "1"
        app.launchEnvironment["uitestBypassBiometrics"] = "1"
        app.launch()
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 30))
    }

    override func tearDown() {
        app?.terminate()
        super.tearDown()
    }

    func testFreshShareRefusalAndNetworkControl() throws {
        openSettings()
        let baton = app.buttons["settings-baton-server"]
        reveal(baton)
        XCTAssertTrue(baton.label.contains("Not set up"), baton.label)
        baton.tap()
        let address = app.textFields["baton-server-address"]
        XCTAssertTrue(address.waitForExistence(timeout: 10))
        XCTAssertEqual(address.value as? String, address.placeholderValue)
        XCTAssertFalse(app.buttons["baton-server-test"].isEnabled)
        capture("iphone-baton-server-not-set-up")
        back()

        let sharing = app.buttons["settings-share-server"]
        reveal(sharing)
        XCTAssertTrue(sharing.label.contains("Not set up"), sharing.label)
        sharing.tap()
        let shareAddress = app.textFields["share-server-address"]
        XCTAssertTrue(shareAddress.waitForExistence(timeout: 10))
        XCTAssertEqual(shareAddress.value as? String, shareAddress.placeholderValue)
        XCTAssertFalse(app.buttons["share-server-test"].isEnabled)
        XCTAssertTrue(app.staticTexts["share-server-status"].label.contains("Not set up"))
        capture("iphone-share-server-not-set-up")
        back()

        // Every Settings destination/section was observed in the preceding qualified
        // walk on this same isolated suite. Resume the unfinished Share/network phase.
        let reporting = app.switches["crash-reporting-toggle"]
        for _ in 0..<18 {
            if reporting.exists && !reporting.frame.isEmpty && app.frame.contains(reporting.frame) { break }
            app.swipeUp()
        }
        XCTAssertTrue(reporting.exists)
        XCTAssertFalse(reporting.frame.isEmpty)
        XCTAssertTrue(app.frame.contains(reporting.frame))
        XCTAssertEqual(reporting.value as? String, "0")
        capture("iphone-reporting-off")
        let whisper = app.textFields["http://host:port"].firstMatch
        reveal(whisper)
        XCTAssertEqual(whisper.value as? String, "")
        XCTAssertEqual(app.switches["Transcribe spoken tracks"].value as? String, "0")
        capture("iphone-transcription-not-set-up")
        app.buttons["Done"].firstMatch.tap()

        BooksScreen.open(app)
        let book = BooksScreen.row(app)
        XCTAssertTrue(book.waitForExistence(timeout: 15), "the isolated synthetic book must exist")
        XCTAssertTrue(book.label.contains("Gating fixture book"), book.label)
        book.press(forDuration: 1)
        let share = app.buttons["Share…"].firstMatch
        XCTAssertTrue(share.waitForExistence(timeout: 10))
        share.tap()
        XCTAssertTrue(app.buttons["share-setup"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["share-learn-more"].exists)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Nothing has been sent.'")).firstMatch.exists)
        XCTAssertFalse(app.buttons["Create Link"].exists)
        capture("iphone-share-not-set-up")
        app.buttons["Done"].firstMatch.tap()
        print("GATING_FRESH_PHASE_COMPLETE")

        // After the fresh phase, deliberately enter a loopback fixture to prove that the
        // same app's passive observer sees a real URL-loading request. No owner server.
        let server = try FakeHomeServer()
        defer { server.stop() }
        openSettings()
        let serverRow = app.buttons["settings-baton-server"]
        reveal(serverRow)
        serverRow.tap()
        let controlAddress = app.textFields["baton-server-address"]
        XCTAssertTrue(controlAddress.waitForExistence(timeout: 10))
        controlAddress.tap()
        controlAddress.typeText(server.baseURL)
        let unlock = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Baton server token'")).firstMatch
        XCTAssertTrue(unlock.waitForExistence(timeout: 10))
        unlock.tap()
        let token = app.secureTextFields["Baton server token"]
        XCTAssertTrue(token.waitForExistence(timeout: 10))
        token.tap()
        token.typeText("synthetic-gating-control")
        app.buttons["baton-server-test"].tap()
        let deadline = Date().addingTimeInterval(10)
        while server.requests("GET").isEmpty && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        XCTAssertFalse(server.requests("GET").isEmpty, "the actual app request must reach the control fixture")
        print("GATING_CONTROL_ORIGIN=" + server.baseURL)
        print("GATING_CONTROL_REQUESTS=\(server.requests("GET").count)")
    }

    private func openSettings() {
        app.tabBars.buttons["Home"].tap()
        let gear = app.buttons["Settings"]
        XCTAssertTrue(gear.waitForExistence(timeout: 15))
        gear.tap()
        XCTAssertTrue(app.staticTexts["Settings"].waitForExistence(timeout: 10))
    }

    private func reveal(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        if element.exists && element.isHittable { return }
        for _ in 0..<14 {
            if app.staticTexts["Music server"].firstMatch.isHittable { break }
            app.swipeDown()
        }
        for _ in 0..<18 {
            if element.exists && element.isHittable { return }
            app.swipeUp()
        }
        XCTFail("Settings control was not reachable: \(element)", file: file, line: line)
    }

    private func back() {
        let back = app.navigationBars.buttons.element(boundBy: 0)
        XCTAssertTrue(back.waitForExistence(timeout: 10))
        back.tap()
    }

    private func capture(_ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
