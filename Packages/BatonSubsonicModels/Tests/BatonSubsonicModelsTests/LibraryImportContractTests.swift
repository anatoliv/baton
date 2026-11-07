import BatonSubsonicModels
import Foundation
import XCTest

/// The rules the app and the Baton server share for "add music" (`specs/add-music.md`).
final class LibraryImportContractTests: XCTestCase {
    typealias C = LibraryImportContract

    func testComponentsCannotTraverseOrHide() {
        XCTAssertEqual(C.sanitizedComponent("..", fallback: "X"), "X")
        XCTAssertEqual(C.sanitizedComponent(".", fallback: "X"), "X")
        XCTAssertEqual(C.sanitizedComponent("../../etc/passwd", fallback: "X"), "_.._etc_passwd")
        XCTAssertEqual(C.sanitizedComponent("/abs/path", fallback: "X"), "_abs_path")
        XCTAssertEqual(C.sanitizedComponent(".hidden", fallback: "X"), "hidden")
        XCTAssertEqual(C.sanitizedComponent("a\\b:c*d?e\"f<g>h|i", fallback: "X"), "a_b_c_d_e_f_g_h_i")
        XCTAssertEqual(C.sanitizedComponent("tab\tand\nnew\u{0}line", fallback: "X"), "tab and new line")
        XCTAssertEqual(C.sanitizedComponent("   ", fallback: "X"), "X")
        XCTAssertEqual(C.sanitizedComponent(nil, fallback: "X"), "X")
        XCTAssertEqual(C.sanitizedComponent("trailing dots...", fallback: "X"), "trailing dots")
        XCTAssertEqual(C.sanitizedComponent("Bjo\u{308}rk", fallback: "X"), "Björk")   // NFC
        XCTAssertEqual(C.sanitizedComponent("a\u{202E}b", fallback: "X"), "a b")         // bidi override
        for hostile in ["..", "../..", "a/../b", "\u{0}", "/", "\\..\\"] {
            let part = C.sanitizedComponent(hostile, fallback: "X")
            XCTAssertFalse(part.contains("/"), hostile)
            XCTAssertNotEqual(part, "..", hostile)
            XCTAssertFalse(part.hasPrefix("."), hostile)
        }
    }

    func testComponentsAreCappedOnACharacterBoundary() {
        let long = String(repeating: "é", count: 200)
        let part = C.sanitizedComponent(long, fallback: "X")
        XCTAssertLessThanOrEqual(part.utf8.count, C.maximumComponentBytes)
        XCTAssertTrue(part.allSatisfy { $0 == "é" })
    }

    func testRelativePath() {
        XCTAssertEqual(C.relativePath(artist: "AC/DC", album: "Back in Black", title: "Hells Bells", track: 1, format: .flac),
                       ["AC_DC", "Back in Black", "01 Hells Bells.flac"])
        XCTAssertEqual(C.relativePath(artist: nil, album: "", title: nil, track: nil, format: .mp3),
                       ["Unknown Artist", "Unknown Album", "Untitled.mp3"])
        XCTAssertEqual(C.relativePath(artist: "A", album: "B", title: "C", track: 0, format: .wav).last, "C.wav")
    }

    func testSniff() {
        func data(_ s: String, pad: Int = 12) -> Data { Data(s.utf8) + Data(repeating: 0, count: max(0, pad - s.utf8.count)) }
        XCTAssertEqual(C.sniff(data("fLaC")), .flac)
        XCTAssertEqual(C.sniff(data("OggS")), .ogg)
        XCTAssertEqual(C.sniff(data("OggS"), extensionHint: "opus"), .opus)
        XCTAssertEqual(C.sniff(Data("RIFF".utf8) + Data([1, 2, 3, 4]) + Data("WAVE".utf8)), .wav)
        XCTAssertEqual(C.sniff(Data("FORM".utf8) + Data([1, 2, 3, 4]) + Data("AIFF".utf8)), .aiff)
        XCTAssertEqual(C.sniff(Data([0, 0, 0, 0x20]) + Data("ftypM4A ".utf8)), .m4a)
        XCTAssertEqual(C.sniff(data("ID3")), .mp3)
        XCTAssertEqual(C.sniff(Data([0xFF, 0xFB, 0x90, 0x64]) + Data(repeating: 0, count: 8)), .mp3)
        XCTAssertEqual(C.sniff(Data([0xFF, 0xF1, 0x50, 0x80]) + Data(repeating: 0, count: 8), extensionHint: "aac"), .aac)
        XCTAssertNil(C.sniff(data("<!DOCTYPE html>")))
        XCTAssertNil(C.sniff(data("%PDF-1.7")))
        XCTAssertNil(C.sniff(Data()))
        // The extension never overrides the bytes.
        XCTAssertNil(C.sniff(data("<html>"), extensionHint: "mp3"))
    }

    func testContentTypes() {
        XCTAssertTrue(C.isAcceptedContentType("audio/mpeg"))
        XCTAssertTrue(C.isAcceptedContentType("audio/flac; charset=binary"))
        XCTAssertTrue(C.isAcceptedContentType("application/octet-stream"))
        XCTAssertFalse(C.isAcceptedContentType("text/html; charset=utf-8"))
        XCTAssertFalse(C.isAcceptedContentType("video/mp4"))
        XCTAssertTrue(C.isWebPageContentType("text/html; charset=utf-8"))
        // The spec's rule: any audio/* type, application/octet-stream, or application/ogg (Ogg's
        // own registered type); nothing else, whatever the bytes are.
        XCTAssertTrue(C.isAcceptedContentType("audio/x-some-new-codec"))
        XCTAssertTrue(C.isAcceptedContentType("application/ogg"))
        XCTAssertFalse(C.isAcceptedContentType("binary/octet-stream"))
        XCTAssertFalse(C.isAcceptedContentType("application/json"))
    }

    func testHeaderRoundTrip() {
        for value in ["Björk", "AC/DC", "Sigur Rós – ( )", "a&b=c", "100%", "新しい"] {
            let encoded = C.headerEncode(value)
            XCTAssertTrue(encoded.unicodeScalars.allSatisfy { $0.isASCII && $0.value > 0x20 }, encoded)
            XCTAssertEqual(C.headerDecode(encoded), value)
        }
    }

    func testOriginIsNormalisedSoTheSameServerCompares() {
        XCTAssertEqual(C.origin(of: URL(string: "HTTP://Music.Example.com:80/navidrome/")!), "http://music.example.com")
        XCTAssertEqual(C.origin(of: URL(string: "https://music.example.com:443")!), "https://music.example.com")
        XCTAssertEqual(C.origin(of: URL(string: "http://192.168.1.20:4533")!), "http://192.168.1.20:4533")
        XCTAssertNotEqual(C.origin(of: URL(string: "http://192.168.1.20:4533")!), C.origin(of: URL(string: "https://music.example.com")!))
        XCTAssertNil(C.origin(of: URL(string: "file:///music")!))
    }

    func testTagsFromFileName() {
        XCTAssertEqual(C.tags(fromFileName: "03 - Nina Simone - Feeling Good.mp3").title, "Feeling Good")
        XCTAssertEqual(C.tags(fromFileName: "03 - Nina Simone - Feeling Good.mp3").artist, "Nina Simone")
        XCTAssertEqual(C.tags(fromFileName: "03 - Nina Simone - Feeling Good.mp3").track, 3)
        XCTAssertEqual(C.tags(fromFileName: "Nina Simone - Feeling Good.flac").artist, "Nina Simone")
        XCTAssertEqual(C.tags(fromFileName: "07 Feeling Good.flac").title, "Feeling Good")
        XCTAssertEqual(C.tags(fromFileName: "07 Feeling Good.flac").track, 7)
        XCTAssertEqual(C.tags(fromFileName: "1999.mp3").title, "1999")
        XCTAssertNil(C.tags(fromFileName: "1999.mp3").track)
        XCTAssertEqual(C.tags(fromFileName: "my_song.wav").title, "my song")
    }

    func testDigest() {
        XCTAssertTrue(C.isDigest(String(repeating: "a", count: 64)))
        XCTAssertFalse(C.isDigest(String(repeating: "A", count: 64)))
        XCTAssertFalse(C.isDigest("../" + String(repeating: "a", count: 61)))
        XCTAssertFalse(C.isDigest(nil))
    }
}
