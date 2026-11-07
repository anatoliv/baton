import SwiftUI
import UIKit
import XCTest
@testable import BatonMobile

@MainActor
final class IncomingPlayerPresentationTests: XCTestCase {
    private func fixtureCover() -> Data? {
        UIGraphicsImageRenderer(size: CGSize(width: 320, height: 320)).image { context in
            UIColor(red: 0.12, green: 0.3, blue: 0.55, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: 320, height: 320))
            UIColor(red: 0.85, green: 0.62, blue: 0.38, alpha: 1).setFill()
            UIBezierPath(ovalIn: CGRect(x: 60, y: 60, width: 200, height: 200)).fill()
        }.pngData()
    }
    func testActualSharedPlayerLayoutsOnPhone() async throws {
        let variants: [(String, ColorScheme, DynamicTypeSize, Bool)] = [
            ("shared-song-dark", .dark, .large, false),
            ("shared-mixtape-dark", .dark, .large, true),
            ("shared-mixtape-large-text", .dark, .accessibility3, true)
        ]
        for (name, scheme, type, mixtape) in variants {
            let layout = IncomingPlayerLayout(context: mixtape ? "Weekend mixtape" : "Shared with you",
                title: "Your Old Sweater", artist: "Nyra Vale", album: nil, artwork: mixtape ? nil : fixtureCover(), hasQueue: mixtape, close: {}) {
                    IncomingPlayerTimeline(position: 31, duration: 292, canSeek: true, identifier: "capture", seek: { _ in })
                    IncomingPlayerTransport(isPlaying: false, busy: false, disabled: false, identifier: "capture",
                        previous: mixtape ? {} : nil, next: mixtape ? {} : nil, canPrevious: false, canNext: true, play: {})
                } details: { Text("A personal note and reactions") } queue: {
                    VStack(alignment: .leading, spacing: 18) { Text("1. Your Old Sweater"); Text("2. A second track") }
                }
                .environment(\.colorScheme, scheme).environment(\.dynamicTypeSize, type)
            let host = UIHostingController(rootView: layout)
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
            window.rootViewController = host
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil }
            try await Task.sleep(for: .milliseconds(350))
            host.view.layoutIfNeeded()
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            XCTAssertEqual(image.size.width, 390)
            let capture = XCTAttachment(image: image); capture.name = name; capture.lifetime = .keepAlways; add(capture)
        }
    }
}
