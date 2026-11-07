import BatonShareKit
import SwiftUI
import XCTest
@testable import BatonMobile

@MainActor
final class IncomingShareWindowReadinessTests: XCTestCase {
    func testBrowserUsesSystemOpenerAndRejectsRetiredRequest() throws {
        let model = MobileModel()
        let invitation = ShareInvitation(id: "AAAAAAAAAAAAAAAAAAAAAA", key: nil)
        model.incomingShare = invitation
        let token = model.incomingShareGeneration
        let url = try XCTUnwrap(URL(string: "https://example.invalid/s/AAAAAAAAAAAAAAAAAAAAAA?web=1"))
        var forwarded: [URL] = []
        let coordinator = IncomingSharePresenter.Coordinator(model: model, openBrowser: { forwarded.append($0) })
        defer { coordinator.tearDown() }
        coordinator.update(invitation: invitation, generation: token, phase: .inactive,
                           colorScheme: .light, pause: {}, play: { _ in })

        let action = coordinator.browserAction(for: token)
        var accepted: Bool?
        action(url) { accepted = $0 }
        XCTAssertEqual(accepted, true)
        XCTAssertEqual(forwarded, [url], "The current receiver must invoke the system opener")

        model.incomingShare = ShareInvitation(id: "BBBBBBBBBBBBBBBBBBBBBB", key: nil)
        action(url) { accepted = $0 }
        XCTAssertEqual(accepted, false)
        XCTAssertEqual(forwarded, [url], "A retired receiver must not forward an old private link")
        coordinator.tearDown()
        action(url) { accepted = $0 }
        XCTAssertEqual(accepted, false)
        XCTAssertEqual(forwarded, [url])
    }

    func testInvitationWaitsForRootAttachmentThenPresents() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previousKey = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let root = UIViewController()
        window.rootViewController = root
        let model = MobileModel()
        let invitation = ShareInvitation(id: "AAAAAAAAAAAAAAAAAAAAAA", key: nil)
        model.incomingShare = invitation
        let coordinator = IncomingSharePresenter.Coordinator(model: model)
        defer {
            coordinator.tearDown()
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKey()
        }

        // Cold launch can deliver the invitation before UIKit attaches the root view.
        coordinator.attach(window)
        coordinator.update(invitation: invitation, generation: model.incomingShareGeneration,
                           phase: .active, colorScheme: .light, pause: {}, play: { _ in })
        XCTAssertNil(root.presentedViewController, "Do not consume the request on an unattached presenter")
        window.makeKeyAndVisible()
        // Yield for UIKit's ordinary attachment/presentation events, with a bounded deadline.
        let deadline = Date().addingTimeInterval(2)
        while root.presentedViewController == nil && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(root.presentedViewController is IncomingSharePresenter.IncomingHost,
                      "The same pending invitation must present once the root belongs to its window")
        XCTAssertEqual(model.incomingShare, invitation)
    }
}
