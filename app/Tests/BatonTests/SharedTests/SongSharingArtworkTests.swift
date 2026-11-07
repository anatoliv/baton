import BatonShareKit
import BatonSubsonicModels
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import Baton

final class SongSharingArtworkTests: XCTestCase {
    func testDirectArtworkWinsWithoutACoverID() {
        let direct = URL(string: "https://art.example/cover.png")!
        let song = NavidromeSong(id: "song", title: "Synthetic", artworkURL: direct)
        XCTAssertEqual(SongSharing.artworkURL(for: song) { _, _ in
            XCTFail("Direct artwork needs no music-server resolution"); return nil
        }, direct)
    }

    func testMissingCoverIDFallsBackToAlbumThenSong() {
        for (album, expected) in [("album", "album"), (nil, "song")] as [(String?, String)] {
            let song = NavidromeSong(id: "song", title: "Synthetic", albumID: album)
            var identifiers: [String] = []
            let url = SongSharing.artworkURL(for: song) { id, side in
                identifiers.append(id); XCTAssertEqual(side, 600)
                return URL(string: "https://art.example/\(id)")
            }
            XCTAssertEqual(identifiers, [expected])
            XCTAssertEqual(url?.lastPathComponent, expected)
        }
    }

    func testExplicitCoverIDRemainsPreferred() {
        let song = NavidromeSong(id: "song", title: "Synthetic", albumID: "album", coverArtID: "cover")
        XCTAssertEqual(SongSharing.artworkURL(for: song) { id, _ in
            URL(string: "https://art.example/\(id)")
        }?.lastPathComponent, "cover")
    }

    func testDecodableNonWebImageIsPreparedForBothReceivers() async throws {
        let source = try image(type: .tiff, side: 20)
        try await assertArtwork(source)
    }

    func testOversizedPNGIsReducedRatherThanDropped() async throws {
        let source = try image(type: .png, side: 600, noisy: true)
        XCTAssertGreaterThan(source.count, ShareLimits.standard.maxArtBytes)
        try await assertArtwork(source)
    }

    func testWebPCoverIsPreparedAsAWebSafeImage() async throws {
        let bytes = try XCTUnwrap(Data(base64Encoded:
            "UklGRkYAAABXRUJQVlA4IDoAAABwAwCdASogACAAPpFCnUqlo6KhqAgAsBIJZQDM/oB+AABBlBAA/ru3/+N2QqH28//zYFc1z6MMraAA"))
        let art = try await assertArtwork(bytes)
        XCTAssertEqual(ShareCollectionCover.type(of: art), "image/jpeg")
    }

    func testSmallPNGAndJPEGCoversArePreserved() async throws {
        for type in [UTType.png, .jpeg] {
            let source = try image(type: type, side: 20)
            let art = try await assertArtwork(source)
            XCTAssertEqual(art, source)
        }
    }

    func testMissingArtworkStillHasNoPayload() async {
        let art = await SongSharing.artworkBytes(nil)
        XCTAssertNil(art)
    }

    @discardableResult
    private func assertArtwork(_ source: Data) async throws -> Data {
        let previous = ArtworkCache.byteCache
        ArtworkCache.byteCache = URLCache(memoryCapacity: 64 * 1024 * 1024, diskCapacity: 0)
        defer { ArtworkCache.byteCache = previous }
        let file = URL(string: "https://art.example/\(UUID().uuidString)")!
        ArtworkCache.byteCache.storeCachedResponse(CachedURLResponse(
            response: URLResponse(url: file, mimeType: "image/fixture", expectedContentLength: source.count,
                                  textEncodingName: nil), data: source,
            userInfo: [ArtworkCache.storedAtKey: Date().timeIntervalSince1970],
            storagePolicy: .allowedInMemoryOnly), for: URLRequest(url: file))
        let hit = try XCTUnwrap(ArtworkCache.byteCache.cachedResponse(for: URLRequest(url: file)))
        XCTAssertEqual(hit.data, source)
        XCTAssertFalse(ArtworkCache.isStale(hit, now: Date()))
        let (downloaded, outcome) = await ArtworkCache.fetchBytes(for: file)
        XCTAssertEqual(outcome, .loaded)
        XCTAssertEqual(downloaded, source, "The preparation must see the synthetic source bytes")
        let fetched = await SongSharing.artworkBytes(file)
        let art = try XCTUnwrap(fetched)
        XCTAssertLessThanOrEqual(art.count, ShareLimits.standard.maxArtBytes)
        XCTAssertNotNil(ShareCollectionCover.type(of: art))
        XCTAssertNotNil(CGImageSourceCreateWithData(art as CFData, nil))
        let type = ShareCollectionCover.type(of: art) == "image/png" ? UTType.png : .jpeg
        let attachment = XCTAttachment(data: art, uniformTypeIdentifier: type.identifier)
        attachment.name = "prepared-share-artwork"
        attachment.lifetime = .keepAlways
        add(attachment)
        let meta = ShareMetadata(title: "Synthetic", artist: "Fixture", durationSeconds: 3)
        for hidden in [false, true] {
            let prepared = try PreparedShare.make(audio: Data([1, 2, 3]), metadata: meta,
                isPrivate: hidden, expiresInSeconds: 86400, playCap: 10,
                client: .init(platform: "macos", appVersion: "test"), artwork: art)
            let received = try XCTUnwrap(prepared.art)
            let opened = hidden ? try ShareCrypto.open(received, key: prepared.key, purpose: .art) : received
            XCTAssertEqual(opened, art, "public browser art and private native art retain the cover")
        }
        return art
    }

    private func image(type: UTType, side: Int, noisy: Bool = false) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
            bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        if noisy {
            let bytes = try XCTUnwrap(context.data).bindMemory(to: UInt8.self, capacity: side * side * 4)
            var seed: UInt32 = 1358
            for i in 0..<(side * side * 4) {
                seed = seed &* 1664525 &+ 1013904223; bytes[i] = UInt8(truncatingIfNeeded: seed >> 24)
            }
        } else {
            context.setFillColor(CGColor(red: 0.1, green: 0.6, blue: 0.9, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        }
        let image = try XCTUnwrap(context.makeImage()), output = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return output as Data
    }
}
