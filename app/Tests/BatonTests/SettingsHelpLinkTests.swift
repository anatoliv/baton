import BatonPlaybackKit
import XCTest
@testable import Baton

@MainActor
final class SettingsHelpLinkTests: XCTestCase {
    func testEveryOptionalServiceSetupLinkResolvesInTheBundledGuide() {
        let topics = BatonHelpView.allTopicsForTesting()
        for slug in [HelpGuide.twoServersTopic, ShareServerCopy.helpTopic,
                     BatonSpeechPane.servicesHelpTopic, BatonSpeechPane.transcriptionHelpTopic] {
            let topic = topics.first { $0.slug == slug }
            XCTAssertNotNil(topic, "Settings points to missing Help anchor \(slug)")
            XCTAssertGreaterThan(topic?.body.count ?? 0, 80, "setup Help must contain actual instructions")
        }
        XCTAssertNotNil(topics.first { $0.slug == "what-works-without-any-server-of-your-own" })
    }
}
