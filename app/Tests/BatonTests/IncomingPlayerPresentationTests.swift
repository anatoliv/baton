import AppKit
import SwiftUI
import XCTest
@testable import Baton

final class IncomingPlayerPresentationTests: XCTestCase {
    func testClockHandlesLongTracksAndInvalidNumbers() {
        XCTAssertEqual(PlayerClock.text(0), "0:00")
        XCTAssertEqual(PlayerClock.text(65), "1:05")
        XCTAssertEqual(PlayerClock.text(3665), "1:01:05")
        XCTAssertEqual(PlayerClock.text(.nan), "0:00")
        XCTAssertEqual(PlayerClock.text(.infinity), "0:00")
        XCTAssertEqual(PlayerClock.text(-3), "0:00")
    }
    @MainActor func testRenderActualSharedPlayerAtNarrowWideAndAccessibilitySizes() async throws {
        let variants: [(String, CGFloat, CGFloat, ColorScheme, DynamicTypeSize)] = [
            ("song-dark", 390, 844, .dark, .large),
            ("song-bright-art-dark", 390, 844, .dark, .large),
            ("mixtape-wide-light", 1000, 820, .light, .large),
            ("mixtape-accessibility", 390, 844, .dark, .accessibility3)
        ]
        for (name, width, height, scheme, type) in variants {
            let song = name.hasPrefix("song")
            let brightArtwork: Data? = name == "song-bright-art-dark" ? NSImage(size: NSSize(width: 320, height: 320), flipped: false) { bounds in
                NSColor.yellow.setFill(); bounds.fill(); return true
            }.tiffRepresentation : nil
            let content = IncomingPlayerLayout(context: "Shared mixtape", title: "A long title that wraps naturally without hiding playback controls",
                artist: "Unknown", album: nil, artwork: brightArtwork, hasQueue: !song, close: {}) {
                    IncomingPlayerTimeline(position: 31, duration: 292, canSeek: true, identifier: "capture", seek: { _ in })
                    IncomingPlayerTransport(isPlaying: false, busy: false, disabled: false, identifier: "capture",
                        previous: song ? nil : {}, next: song ? nil : {}, canPrevious: false, canNext: true, play: {})
                } details: { Text("A personal note and reactions") } queue: {
                    VStack(alignment: .leading, spacing: 18) { Text("1. Your Old Sweater"); Text("2. A second track with a longer title") }
                }
                .frame(width: width, height: height)
                .environment(\.colorScheme, scheme).environment(\.dynamicTypeSize, type)
                .environment(\.controlActiveState, .active)
            // NavigationStack/ScrollView need a hosting view; ImageRenderer exported only the backdrop.
            let hosting = NSHostingView(rootView: content)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
            window.contentView = hosting
            defer { window.close() }
            hosting.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(350))
            hosting.displayIfNeeded()
            let bitmap = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
            hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            let image = try XCTUnwrap(NSImage(data: png))
            let foregroundSamples = stride(from: 0, to: bitmap.pixelsWide, by: 12).reduce(0) { total, x in
                total + stride(from: 0, to: bitmap.pixelsHigh, by: 12).filter { y in
                    guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { return false }
                    let values = [color.redComponent, color.greenComponent, color.blueComponent]
                    return scheme == .dark ? values.min()! > 0.8 : values.max()! < 0.3
                }.count
            }
            XCTAssertGreaterThan(foregroundSamples, 20, "Capture must contain player foreground, not just its backdrop: \(name)")
            let attachment = XCTAttachment(image: image); attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
            if let directory = ProcessInfo.processInfo.environment["BATON_PLAYER_CAPTURE_DIR"],
               let bytes = image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:))?.representation(using: .png, properties: [:]) {
                let folder = URL(fileURLWithPath: directory); try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try bytes.write(to: folder.appendingPathComponent(name + ".png"))
            }
        }
    }
}
