import XCTest

/// Local demo data only. Typing already executes a search, even without the
/// keyboard's Search key; that same query must be available again after clearing it.
final class SearchHistoryUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = .batonUnderTest()
        app.launchEnvironment["baton.resetSession"] = "1"
        app.launchEnvironment["baton.demoMode"] = "YES"
        app.launchEnvironment["uitestSkipSpeechAuthorization"] = "1"
        app.launchEnvironment["uitestBypassBiometrics"] = "1"
        app.launch()
        openSearch()
        if app.buttons["Clear"].exists { app.buttons["Clear"].tap() }
    }

    override func tearDown() {
        app.terminate()
        app = nil
    }

    private var field: XCUIElement { app.textFields.firstMatch }

    private func openSearch() {
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 30))
        if app.navigationBars["What's New"].exists { app.buttons["Done"].tap() }
        app.buttons["Search"].firstMatch.tap()
        XCTAssertTrue(field.waitForExistence(timeout: 10))
    }

    private func clearQuery() {
        let clear = app.buttons["Clear search"]
        XCTAssertTrue(clear.waitForExistence(timeout: 5))
        clear.tap()
    }

    func testLiveSearchWithoutSubmitIsRememberedAfterClearAndRelaunch() {
        field.tap()
        field.typeText(DemoFixtures.searchTerm)
        XCTAssertTrue(app.staticTexts[DemoFixtures.firstTrack].waitForExistence(timeout: 10))
        clearQuery()
        XCTAssertTrue(app.staticTexts[DemoFixtures.searchTerm].waitForExistence(timeout: 5),
                      "A live search must be remembered without pressing the keyboard Search key")
        captureReleaseNavigation(app, named: "live-search-history-without-submit")

        app.terminate()
        app.launchEnvironment.removeValue(forKey: "baton.resetSession")
        app.launch()
        openSearch()
        XCTAssertTrue(app.staticTexts[DemoFixtures.searchTerm].waitForExistence(timeout: 5),
                      "The query must survive a process restart")
    }

    func testUnmatchedLiveSearchIsRememberedAndCanBeCleared() {
        let term = "No such song 1358"
        field.tap()
        field.typeText(term)
        // Exercise the normal pause after typing, beyond the screen's 250 ms debounce.
        Thread.sleep(forTimeInterval: 1)
        clearQuery()
        XCTAssertTrue(app.staticTexts[term].waitForExistence(timeout: 5),
                      "Searches with no matches still belong in history")
        app.buttons["Clear"].tap()
        XCTAssertFalse(app.staticTexts[term].exists)
        XCTAssertFalse(app.staticTexts["Recent Searches"].exists)
    }

    func testSubmitAndRecentReplayDoNotDuplicateLiveSearch() {
        field.tap()
        field.typeText(DemoFixtures.searchTerm)
        XCTAssertTrue(app.staticTexts[DemoFixtures.firstTrack].waitForExistence(timeout: 10))
        field.typeText("\n")
        clearQuery()
        let recent = app.staticTexts[DemoFixtures.searchTerm]
        XCTAssertTrue(recent.waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts.matching(identifier: DemoFixtures.searchTerm).count, 1)
        recent.tap()
        XCTAssertTrue(app.staticTexts[DemoFixtures.firstTrack].waitForExistence(timeout: 10))
        clearQuery()
        XCTAssertEqual(app.staticTexts.matching(identifier: DemoFixtures.searchTerm).count, 1)
    }
}
