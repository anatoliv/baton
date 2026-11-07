import XCTest

/// A link can arrive before the first window has finished becoming active.
/// Missing keys exercise that presentation path without a server or owner account.
@MainActor
final class ColdShareLaunchUITests: XCTestCase {
    private var app: XCUIApplication!

    private func prepare(configured: Bool = false) -> String {
        continueAfterFailure = false
        let application = XCUIApplication.batonUnderTest()
        app = application
        application.launchEnvironment["baton.defaultsSuite"] = "io.tonebox.tests.cold-share." + UUID().uuidString
        let nonce = UUID().uuidString
        application.launchEnvironment["baton.launchProbe"] = nonce
        application.launchEnvironment["baton.demoMode"] = configured ? "NO" : "YES"
        if configured {
            application.launchEnvironment["uitestServer"] = "http://127.0.0.1:1"
            application.launchEnvironment["uitestUser"] = "cold-share-fixture"
            application.launchEnvironment["uitestSecret"] = "cold-share-fixture"
            application.launchEnvironment["baton.share.baseURL"] = "http://127.0.0.1:1"
        }
        application.launchEnvironment["BATON_DEBUG_PREFERENCE_SYNC"] = "off"
        application.launchEnvironment["uitestBypassBiometrics"] = "1"
        application.launchEnvironment["uitestSkipSpeechAuthorization"] = "1"
        addTeardownBlock { @MainActor [application] in
            let attachment = XCTAttachment(screenshot: application.screenshot())
            attachment.name = "cold-share-launch"
            attachment.lifetime = .keepAlways
            XCTContext.runActivity(named: "cold-share-launch") { $0.add(attachment) }
            application.terminate()
        }
        return nonce
    }

    func testColdSongLinkPresentsReceiver() throws {
        _ = prepare()
        app.open(try XCTUnwrap(URL(string: "baton://share/AAAAAAAAAAAAAAAAAAAAAA")))
        XCTAssertTrue(app.staticTexts["incomingShare.failure"].waitForExistence(timeout: 15),
                      "Cold opening must show the received link, rather than silently leave Home visible")
        XCTAssertFalse(app.buttons["incomingShare.play"].exists)
    }

    func testColdMixtapeLinkPresentsReceiver() throws {
        _ = prepare()
        app.open(try XCTUnwrap(URL(string: "baton://mixtape/AAAAAAAAAAAAAAAAAAAAAA")))
        XCTAssertTrue(app.staticTexts["incomingMixtape.failure"].waitForExistence(timeout: 15),
                      "Cold opening must show the received mixtape, rather than silently leave Home visible")
        XCTAssertFalse(app.buttons["incomingMixtape.play"].exists)
    }

    func testConfiguredColdSongLinkPresentsReceiver() throws {
        try openConfiguredColdLink(kind: "share", failure: "incomingShare.failure")
    }

    func testConfiguredColdMixtapeLinkPresentsReceiver() throws {
        try openConfiguredColdLink(kind: "mixtape", failure: "incomingMixtape.failure")
    }

    func testReceivedSongOpensSystemBrowser() throws {
        _ = prepare(configured: true)
        app.launch()
        app.open(try XCTUnwrap(URL(string: "baton://share/AAAAAAAAAAAAAAAAAAAAAA")))
        XCTAssertTrue(app.staticTexts["incomingShare.failure"].waitForExistence(timeout: 15))
        app.buttons["Sharing details"].tap()
        let browser = app.buttons["incomingShare.browser"]
        XCTAssertTrue(browser.waitForExistence(timeout: 5))
        XCTAssertEqual(app.state, .runningForeground)
        browser.tap()
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        XCTAssertTrue(safari.wait(for: .runningForeground, timeout: 10),
                      "The receiver's browser button must open Safari, not merely invoke a supplied closure")
    }

    func testSafariOSColdSongLinkPresentsReceiver() throws {
        #if targetEnvironment(simulator)
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["BATON_COLD_FRESH_SIMULATOR"] != nil,
                          "requires a newly created isolated simulator")
        XCTAssertEqual(environment["BATON_COLD_FRESH_SIMULATOR"], environment["SIMULATOR_UDID"])
        _ = prepare(configured: true)
        // Only a disposable simulator uses the ordinary app domain. Safari's
        // OS launch does not inherit the XCTest launchEnvironment or probe suite.
        app.launchEnvironment.removeValue(forKey: "baton.defaultsSuite")
        app.launch()
        XCTAssertTrue(app.staticTexts["debug.launchEnvironmentProbe"].waitForExistence(timeout: 15))
        app.terminate()
        XCTAssertEqual(app.state, .notRunning)

        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        safari.launch()
        if safari.buttons["Continue"].waitForExistence(timeout: 3) { safari.buttons["Continue"].tap() }
        let address = safari.textFields.matching(NSPredicate(
            format: "label CONTAINS[c] %@ OR placeholderValue CONTAINS[c] %@", "Address", "Search")).firstMatch
        XCTAssertTrue(address.waitForExistence(timeout: 10))
        address.tap()
        // A new iOS 18 keyboard can interrupt its first entry with the slide-to-
        // type tip. Submit only after the whole synthetic invitation is present.
        if safari.buttons["Continue"].waitForExistence(timeout: 3) { safari.buttons["Continue"].tap() }
        let field = safari.textFields["URL"]
        XCTAssertTrue(field.waitForExistence(timeout: 3))
        let invitation = "baton://share/AAAAAAAAAAAAAAAAAAAAAA#AAAAAAAAAAAAAAAAAAAAAA"
        field.typeText(invitation)
        XCTAssertEqual(field.value as? String, invitation)
        field.typeText("\n")
        // iOS 18 Safari exposes its external-app confirmation as SFDialogView,
        // not a UIKit alert. Match that exact observed dialog and destination.
        let dialog = safari.otherElements["SFDialogView"]
        XCTAssertTrue(dialog.waitForExistence(timeout: 10))
        XCTAssertTrue(dialog.textViews["Open this page in “Baton”?"].exists)
        dialog.buttons["Open"].tap()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15))
        let coldProbe = app.staticTexts["debug.launchEnvironmentProbe"]
        XCTAssertTrue(coldProbe.waitForExistence(timeout: 5))
        XCTAssertEqual(coldProbe.label, "(absent)",
                       "the cold process must be launched by Safari, without XCTest launch overrides")
        XCTAssertTrue(app.staticTexts["incomingShare.failure"].waitForExistence(timeout: 15),
                      "OS cold opening must retain the receiver even without a configured share server")
        #else
        throw XCTSkip("isolated simulator only")
        #endif
    }

    private func openConfiguredColdLink(kind: String, failure: String) throws {
        let nonce = prepare(configured: true)
        // Persist synthetic configuration before the next process starts, as on the XR.
        app.launch()
        XCTAssertTrue(app.staticTexts["debug.launchEnvironmentProbe"].waitForExistence(timeout: 15))
        app.terminate()
        XCTAssertEqual(app.state, .notRunning)
        let key = String(repeating: "A", count: 22)
        let decoded = try XCTUnwrap(Data(base64Encoded: key + "=="))
        XCTAssertEqual(decoded.count, 16, "A complete share key is 128 bits")
        XCTAssertEqual(decoded.base64EncodedString().replacingOccurrences(of: "=", with: ""), key)
        app.open(try XCTUnwrap(URL(string: "baton://\(kind)/AAAAAAAAAAAAAAAAAAAAAA#\(key)")))
        let probe = app.staticTexts["debug.launchEnvironmentProbe"]
        XCTAssertTrue(probe.waitForExistence(timeout: 15))
        XCTAssertEqual(probe.label, nonce)
        XCTAssertTrue(app.staticTexts[failure].waitForExistence(timeout: 15),
                      "The cold configured app must retain the invitation even when its server is offline")
    }
}
