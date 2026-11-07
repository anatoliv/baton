import Foundation

/// What the apps and the Baton server agree on for "add a track to my library"
/// (`specs/add-music.md`): the formats, how a format is recognised from a file's
/// first bytes, the headers the upload carries and how a tag becomes a path component.
///
/// One definition on purpose. The server decides where a file lands and the app shows that place
/// on the review screen before anything is sent; two copies of the sanitising rule would show one
/// path and write another. Foundation only, so the gateway builds it on Linux.
public enum LibraryImportContract {

    // MARK: - Routes and headers

    public static let statusPath = "/v1/library/import"
    /// `GET <lookupPrefix><sha256>`.
    public static let lookupPrefix = "/v1/library/import/"

    public static let digestHeader = "X-Baton-SHA256"
    public static let formatHeader = "X-Baton-Format"
    public static let titleHeader = "X-Baton-Title"
    public static let artistHeader = "X-Baton-Artist"
    public static let albumHeader = "X-Baton-Album"
    public static let trackHeader = "X-Baton-Track"

    public static let defaultMaximumBytes = 100 * 1024 * 1024
    /// The ceiling `BATON_IMPORT_MAX_BYTES` may be raised to. One import must fit the gateway's
    /// upload staging space (`StreamingUpload.defaultMaximumStagingBytes`, 256 MB) with room left.
    public static let maximumAllowedBytes = 200 * 1024 * 1024

    public static let fallbackArtist = "Unknown Artist"
    public static let fallbackAlbum = "Unknown Album"
    public static let fallbackTitle = "Untitled"

    // MARK: - Formats

    public enum Format: String, CaseIterable, Sendable, Codable {
        case mp3, m4a, aac, flac, ogg, oga, opus, wav, aiff, aif

        /// The name a person reads ("FLAC"), for the review screen.
        public var displayName: String {
            switch self {
            case .mp3: "MP3"
            case .m4a: "M4A"
            case .aac: "AAC"
            case .flac: "FLAC"
            case .ogg, .oga: "Ogg"
            case .opus: "Opus"
            case .wav: "WAV"
            case .aiff, .aif: "AIFF"
            }
        }

        public init?(fileExtension: String) {
            self.init(rawValue: fileExtension.lowercased())
        }
    }

    /// Whether a link's `Content-Type` (parameters allowed) is one Baton downloads: any `audio/*`
    /// type, `application/octet-stream` (many file hosts serve everything as that), or
    /// `application/ogg` (the registered type for Ogg files). A missing header counts as
    /// octet-stream, as HTTP says a recipient may assume. In every case the bytes must still be
    /// audio (`sniff`); the type only refuses early, before a body is kept.
    public static func isAcceptedContentType(_ value: String?) -> Bool {
        guard let base = value?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased(),
              !base.isEmpty else { return true }
        return base.hasPrefix("audio/") || base == "application/octet-stream" || base == "application/ogg"
    }

    /// Whether a `Content-Type` value says "web page", the refusal worth its own sentence.
    public static func isWebPageContentType(_ value: String?) -> Bool {
        guard let base = value?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased()
        else { return false }
        return base == "text/html" || base == "application/xhtml+xml"
    }

    /// The format a file's first bytes say it is, or nil when they are not one Baton adds. Twelve
    /// bytes are enough for every signature here.
    ///
    /// MP3 and AAC share the MPEG frame sync (and an MP3 may start with an ID3 tag), so either
    /// answers for both; the extension the caller has picks between them. `extensionHint` is
    /// used only to choose among formats the bytes are compatible with, never to override them.
    public static func sniff(_ head: Data, extensionHint: String? = nil) -> Format? {
        let bytes = [UInt8](head.prefix(12))
        func ascii(_ range: Range<Int>) -> String? {
            guard bytes.count >= range.upperBound else { return nil }
            return String(bytes: bytes[range], encoding: .ascii)
        }
        let hint = extensionHint.flatMap(Format.init(fileExtension:))
        if ascii(0 ..< 4) == "fLaC" { return .flac }
        if ascii(0 ..< 4) == "OggS" {
            if let hint, [.ogg, .oga, .opus].contains(hint) { return hint }
            return .ogg
        }
        if ascii(0 ..< 4) == "RIFF" || ascii(0 ..< 4) == "RF64", ascii(8 ..< 12) == "WAVE" { return .wav }
        if ascii(0 ..< 4) == "FORM", let kind = ascii(8 ..< 12), kind == "AIFF" || kind == "AIFC" {
            return hint == .aif ? .aif : .aiff
        }
        if ascii(4 ..< 8) == "ftyp" {
            if let hint, [.m4a, .aac].contains(hint) { return hint }
            return .m4a
        }
        let id3 = ascii(0 ..< 3) == "ID3"
        let frameSync = bytes.count >= 2 && bytes[0] == 0xFF && (bytes[1] & 0xE0) == 0xE0
        if id3 || frameSync {
            // An ID3 tag can sit in front of FLAC too, though rarely; the extension says so.
            if id3, hint == .flac { return .flac }
            if hint == .aac { return .aac }
            return .mp3
        }
        return nil
    }

    // MARK: - Paths

    /// A tag as one safe path component: never a separator, never `.` or `..`, never hidden,
    /// never a control character, at most `maximumComponentBytes` of UTF-8.
    public static func sanitizedComponent(_ raw: String?, fallback: String) -> String {
        let forbidden: Set<Character> = ["/", "\\", ":", "*", "?", "\"", "<", ">", "|"]
        let normalized = (raw ?? "").precomposedStringWithCanonicalMapping
        var out = ""
        var lastWasSpace = false
        for scalar in normalized.unicodeScalars {
            let character = Character(scalar)
            let isControl = scalar.value < 0x20 || (0x7F ... 0x9F).contains(scalar.value)
                || scalar.value == 0x2028 || scalar.value == 0x2029 || scalar.properties.generalCategory == .format
            if isControl || character.isWhitespace {
                if !lastWasSpace, !out.isEmpty { out.append(" ") }
                lastWasSpace = true
                continue
            }
            out.append(forbidden.contains(character) ? "_" : character)
            lastWasSpace = false
        }
        out = out.trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        while out.utf8.count > maximumComponentBytes { out.removeLast() }
        out = out.trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        if out.isEmpty || out == "." || out == ".." { return fallback }
        return out
    }

    public static let maximumComponentBytes = 120

    /// `Artist/Album/03 Title.flac`, relative to the import folder.
    public static func relativePath(artist: String?, album: String?, title: String?, track: Int?,
                                    format: Format) -> [String] {
        let artistPart = sanitizedComponent(artist, fallback: fallbackArtist)
        let albumPart = sanitizedComponent(album, fallback: fallbackAlbum)
        let titlePart = sanitizedComponent(title, fallback: fallbackTitle)
        let prefix = track.flatMap { (1 ... 999).contains($0) ? String(format: "%02d ", $0) : nil } ?? ""
        return [artistPart, albumPart, "\(prefix)\(titlePart).\(format.rawValue)"]
    }

    // MARK: - Header values

    /// A tag value for a header: RFC 3986 unreserved characters kept, everything else
    /// percent-encoded, so "Björk" and "AC/DC" both arrive exactly as typed.
    public static func headerEncode(_ value: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    }

    public static func headerDecode(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        let decoded = value.removingPercentEncoding ?? value
        let trimmed = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : String(trimmed.prefix(500))
    }

    /// 64 lowercase hex characters.
    public static func isDigest(_ value: String?) -> Bool {
        guard let value, value.count == 64 else { return false }
        return value.allSatisfy { "0123456789abcdef".contains($0) }
    }

    // MARK: - Which music server

    /// A server's origin, `scheme://host[:port]`, lower-cased, the default port left out and the
    /// path dropped, so the app and the Baton server can tell whether they mean the same music
    /// server ("My library" is offered only when they do).
    public static func origin(of url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        let defaultPort = scheme == "https" ? 443 : 80
        let port = url.port.flatMap { $0 == defaultPort ? nil : $0 }
        let shownHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return "\(scheme)://\(shownHost)" + (port.map { ":\($0)" } ?? "")
    }

    // MARK: - Tags from a file name

    /// Title, artist and track read from a file name when the file has no tags:
    /// `03 - Artist - Title.mp3`, `Artist - Title.mp3`, `03 Title.flac`, `Title.wav`.
    public static func tags(fromFileName name: String) -> (title: String, artist: String?, track: Int?) {
        var base = (name as NSString).deletingPathExtension
        base = base.replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespaces)
        var track: Int?
        // A leading track number: "03 ", "03. ", "03 - ".
        let scanner = base.prefix { $0.isNumber }
        if !scanner.isEmpty, scanner.count <= 3, let number = Int(scanner), base.count > scanner.count {
            let rest = base.dropFirst(scanner.count)
            if let first = rest.first, first == " " || first == "." || first == "-" {
                track = number
                base = String(rest).trimmingCharacters(in: CharacterSet(charactersIn: " .-"))
            }
        }
        let parts = base.components(separatedBy: " - ").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        if parts.count >= 2 {
            return (parts.dropFirst().joined(separator: " - "), parts[0], track)
        }
        return (base.isEmpty ? fallbackTitle : base, nil, track)
    }

    /// Folded for matching a scanned song against what was sent: case, diacritics and white
    /// space are ignored, the way Navidrome folds its own index.
    public static func matchKey(_ value: String?) -> String {
        (value ?? "").folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
    }
}
