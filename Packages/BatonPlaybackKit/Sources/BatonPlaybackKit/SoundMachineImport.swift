import Foundation
import os
import BatonSubsonicKit

// The person's own sounds for the Sound Machine (
// specs/sound-machine-custom-sounds.md): a file or a link prepared the way the bundled loops are
// (`tools/sound-machine/make-loops.py`), previewed, then kept by `SoundMachineStore`.

/// What can go wrong adding a sound, each said as the page says it.
public enum SoundMachineImportError: Error, LocalizedError, Equatable {
    case unreadable
    case silent
    case tooShort(seconds: Double)
    case notHTTP
    case needsHTTPS
    case webPage
    case notAudio(String)
    case tooLarge
    case http(Int)
    case download(String)
    case full
    case couldNotSave(String)

    public var errorDescription: String? {
        switch self {
        case .unreadable: return "Baton can't read that file. Try an MP3, M4A, WAV, AIFF or FLAC."
        case .silent: return "That file is silent."
        case .tooShort(let seconds):
            return "That sound is \(Int(seconds)) seconds long. Baton needs at least \(Int(SoundMachineImport.shortest))."
        case .notHTTP: return "Use a link that starts with https://."
        case .needsHTTPS: return "Use an https:// link."
        case .webPage:
            return "That link is a web page, not an audio file. Baton can't take sound from YouTube or streaming pages; use a link straight to an MP3, M4A or WAV."
        case .notAudio(let type): return "That link isn't an audio file (it's \(type))."
        case .tooLarge: return "That file is over \(SoundMachineImport.largestDownload / 1_000_000) MB."
        case .http(let status): return "The link didn't work (\(status))."
        case .download(let reason): return reason
        case .full: return "Thirty sounds at most. Delete one to add another."
        case .couldNotSave(let reason): return "Baton couldn't keep that sound: \(reason)"
        }
    }
}

/// What a link's response is, by its content type and the path's extension.
public enum SoundMachineLinkVerdict: Equatable, Sendable {
    /// An audio file; the extension to save it under, so the decoder knows its type.
    case audio(fileExtension: String)
    case webPage
    case notAudio(String)
}

/// A sound ready to keep: the prepared `.m4a` in the import's work folder, waiting on the
/// preview and Save.
public struct SoundMachinePreparedSound: Equatable, Sendable {
    public let file: URL
    /// The loop's length, seconds.
    public let duration: TimeInterval
    /// A name from the file, to start the name field with.
    public let suggestedName: String
    /// The file's name or the link's host.
    public let origin: String?
    /// The source's integrated loudness after the trim, and the gain that brought it to the
    /// target, for the tests and the log.
    public let measuredLUFS: Double
    public let gainDB: Double
    /// The source ran past `SoundMachineImport.longest`, so only its first ten minutes were kept.
    public var wasShortened = false
}

public enum SoundMachineImport {
    /// The bundled loops' loudness (`make-loops.py` `TARGET_LUFS`); the engine's
    /// `recordingGainDB` lifts both alike.
    public static let targetLUFS = -23.0
    /// The script's `PEAK_CEILING_DB`.
    public static let peakCeilingDB = -1.0
    /// The script's `DEFAULT_CROSSFADE`, or a tenth of the sound if shorter.
    public static let seamCrossfade: TimeInterval = 3
    public static let shortest: TimeInterval = 20
    /// Longer sources keep their first ten minutes (owner, 2026-11-06: an hour of rain is the
    /// usual recording, and refusing it helped no one).
    public static let longest: TimeInterval = 600
    /// Decoding stops here: enough to keep the longest after trimming a minute of leading
    /// silence, and it bounds the work and the temporary file for an hour-long source.
    public static let longestSource: TimeInterval = 660
    /// Under this, a 10 ms window at either end is silence.
    public static let silenceDB = -60.0
    /// 200 MB: about eleven minutes of 48 kHz 24-bit WAV, or hours of a compressed format. An
    /// uncompressed link longer than that is refused as too large; a local file of any size is
    /// read only as far as `longestSource`.
    public static let largestDownload = 200_000_000
    public static let sampleRate = 48_000.0
    public static let bitRate = 192_000

    /// The extensions `AVAudioFile` reads that a link may end in.
    static let audioExtensions: Set<String> = ["mp3", "m4a", "aac", "wav", "wave", "aif", "aiff", "aifc", "caf", "flac"]

    /// Whether a link's response is an audio file: `audio/*`, or a generic binary type on a path
    /// that ends in an audio extension. A web page is told apart, for its own message.
    public static func verdict(contentType: String?, pathExtension: String) -> SoundMachineLinkVerdict {
        let type = (contentType ?? "").split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
        let ext = pathExtension.lowercased()
        let known = audioExtensions.contains(ext) ? ext : nil
        if type.hasPrefix("audio/") {
            return .audio(fileExtension: extensionFor(audioType: type) ?? known ?? "audio")
        }
        switch type {
        case "text/html", "application/xhtml+xml":
            return .webPage
        case "", "application/octet-stream", "binary/octet-stream", "application/mp4", "application/x-download",
             "application/force-download", "application/download":
            if let known { return .audio(fileExtension: known) }
            return .notAudio(type.isEmpty ? "of no stated type" : type)
        default:
            return .notAudio(type)
        }
    }

    private static func extensionFor(audioType type: String) -> String? {
        switch type {
        case "audio/mpeg", "audio/mp3", "audio/mpeg3", "audio/x-mpeg", "audio/x-mp3": return "mp3"
        case "audio/mp4", "audio/x-m4a", "audio/m4a", "audio/mp4a-latm": return "m4a"
        case "audio/aac", "audio/x-aac", "audio/aacp": return "aac"
        case "audio/wav", "audio/x-wav", "audio/wave", "audio/vnd.wave": return "wav"
        case "audio/aiff", "audio/x-aiff": return "aiff"
        case "audio/flac", "audio/x-flac": return "flac"
        case "audio/x-caf": return "caf"
        default: return nil
        }
    }

    /// A name from a file or a link: its last path part without the extension, underscores
    /// as spaces.
    public static func suggestedName(for url: URL) -> String {
        let base = url.deletingPathExtension().lastPathComponent.removingPercentEncoding
            ?? url.deletingPathExtension().lastPathComponent
        let name = base.replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty || name == "/" ? SoundMachineCustomSound.placeholderName : name
    }

    /// What a failed download says: App Transport Security's refusal of plain http as one
    /// plain sentence, a cancel as such, anything else in the system's words.
    public static func downloadError(_ error: Error) -> SoundMachineImportError {
        if let known = error as? SoundMachineImportError { return known }
        switch (error as? URLError)?.code {
        case .appTransportSecurityRequiresSecureConnection?: return .needsHTTPS
        case .cancelled?: return .download("The download was cancelled.")
        default: return .download(error.localizedDescription)
        }
    }

    /// The link in `text`: https, or plain http on the local network, which is all the apps'
    /// App Transport Security allows (`NSAllowsLocalNetworking`). `.notHTTP` for anything else,
    /// `.needsHTTPS` for plain http to the internet.
    public static func link(from text: String) throws -> URL {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else { throw SoundMachineImportError.notHTTP }
        if scheme == "http", !isLocal(host: host) { throw SoundMachineImportError.needsHTTPS }
        return url
    }

    /// A host on the local network: a name with no dots, `localhost`, a `.local` name, or a
    /// loopback, private (RFC 1918) or link-local address.
    static func isLocal(host: String) -> Bool {
        let host = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if host == "localhost" || host.hasSuffix(".local") || !host.contains(".") && !host.contains(":") { return true }
        if host.contains(":") { return host == "::1" || host.hasPrefix("fe80:") || host.hasPrefix("fc") || host.hasPrefix("fd") }
        // An IPv4 literal: exactly four parts of digits, none with a leading zero, so neither a
        // public name that begins with a private address (a nip.io name) nor a part written
        // with a leading zero (octal to some resolvers) counts.
        let pieces = host.split(separator: ".", omittingEmptySubsequences: false)
        guard pieces.count == 4, pieces.allSatisfy({ piece in
            !piece.isEmpty && piece.count <= 3 && piece.allSatisfy(\.isASCII) && piece.allSatisfy(\.isNumber)
                && (piece == "0" || piece.first != "0")
        }) else { return false }
        let parts = pieces.compactMap { Int($0) }
        guard parts.count == 4, parts.allSatisfy({ (0 ... 255).contains($0) }) else { return false }
        switch (parts[0], parts[1]) {
        case (10, _), (127, _), (192, 168), (169, 254): return true
        case (172, let second): return (16 ... 31).contains(second)
        default: return false
        }
    }
}

#if !os(watchOS)
import AVFoundation

private let importLog = Logger(subsystem: "io.tonebox.baton", category: "soundmachine")

extension SoundMachineImport {
    static let chunk: AVAudioFrameCount = 32_768
    /// 100 ms at 48 kHz: BS.1770's gating blocks are four of these, overlapping by three.
    static let subBlock = 4_800
    /// 10 ms at 48 kHz, for the silence at the ends.
    static let silenceWindow = 480

    /// Prepares `source` for the Sound Machine: decodes it to 48 kHz stereo, trims the silence
    /// at its ends, checks its length, brings it to −23 LUFS under a −1 dBFS peak guard, bakes an
    /// equal-power crossfade into the seam and encodes AAC. Slow for a long file (a few seconds
    /// for ten minutes), so not on the main actor. Everything it writes is in `workDirectory`.
    public static func prepare(file source: URL, origin: String? = nil, suggestedName: String? = nil,
                               workDirectory: URL, isCancelled: @escaping @Sendable () -> Bool = { false }) throws -> SoundMachinePreparedSound {
        // Cancelled before it began: not even the work folder, which Cancel has just removed.
        if isCancelled() { throw CancellationError() }
        try FileManager.default.createDirectory(at: workDirectory, withIntermediateDirectories: true)
        let decoded = workDirectory.appendingPathComponent("decoded-\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: decoded) }
        let meter = try decode(source, to: decoded, isCancelled: isCancelled)

        guard let first = meter.firstLoud, let last = meter.lastLoud else { throw SoundMachineImportError.silent }
        let start = first * silenceWindow
        var end = min(meter.frames, (last + 1) * silenceWindow)
        let kept = Int(longest * sampleRate)
        // Shortened means sound was left out: clamped here, or still going where decoding
        // stopped. A recording that ends in silence past the cut lost nothing.
        // The trim works in whole windows and resampling smears a sound's edges by a few ms, so
        // a ten-minute sound can measure a little over: a tenth of a second is not "shortened".
        let slack = 10 * silenceWindow
        let soundAtTheCut = meter.truncated && end >= meter.frames - silenceWindow
        let shortened = soundAtTheCut || end - start > kept + slack
        if end - start > kept { end = start + kept }
        let length = end - start
        let seconds = Double(length) / sampleRate
        if seconds < shortest { throw SoundMachineImportError.tooShort(seconds: seconds) }
        guard let lufs = meter.integratedLoudness(from: start, to: end), lufs > -70 else {
            throw SoundMachineImportError.silent
        }

        // The seam: the last `fade` frames cross into the first, so the loop's end runs into
        // its start. The loop is `fade` shorter than the trimmed sound.
        let fade = Int(min(seamCrossfade, seconds / 10) * sampleRate)
        let loopLength = length - fade
        let reader = try AVAudioFile(forReading: decoded, commonFormat: .pcmFormatFloat32, interleaved: false)
        let head = try read(reader, from: start, count: fade)
        let tail = try read(reader, from: end - fade, count: fade)
        let seam = AVAudioPCMBuffer(pcmFormat: reader.processingFormat, frameCapacity: AVAudioFrameCount(fade))!
        seam.frameLength = AVAudioFrameCount(fade)
        var seamPeak: Float = 0
        for channel in 0 ..< 2 {
            let h = head.floatChannelData![channel], t = tail.floatChannelData![channel], out = seam.floatChannelData![channel]
            for n in 0 ..< fade {
                let x = (Double(n) + 0.5) / Double(fade) * Double.pi / 2
                out[n] = h[n] * Float(sin(x)) + t[n] * Float(cos(x))
                seamPeak = max(seamPeak, abs(out[n]))
            }
        }

        // One gain to the target, lowered so no sample passes the ceiling (seam included).
        var gainDB = targetLUFS - lufs
        let peak = max(meter.peak(from: start, to: end), seamPeak)
        if peak > 0 {
            let peakDB = 20 * log10(Double(peak))
            gainDB = min(gainDB, peakCeilingDB - peakDB)
        }
        let gain = Float(pow(10, gainDB / 20))

        let output = workDirectory.appendingPathComponent("\(UUID().uuidString).m4a")
        do {
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: bitRate,
            ]
            let writer = try AVAudioFile(forWriting: output, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            scale(seam, by: gain)
            try writer.write(from: seam)
            var position = start + fade
            let stop = start + loopLength
            while position < stop {
                if isCancelled() { throw CancellationError() }
                let count = min(Int(chunk), stop - position)
                let buffer = try read(reader, from: position, count: count)
                scale(buffer, by: gain)
                try writer.write(from: buffer)
                position += count
            }
            writer.close()
        } catch {
            try? FileManager.default.removeItem(at: output)
            if error is CancellationError { throw error }
            throw SoundMachineImportError.couldNotSave(error.localizedDescription)
        }
        let written = (try? AVAudioFile(forReading: output).length).map { Int($0) } ?? loopLength
        if written != loopLength {
            importLog.notice("custom sound encoded to \(written) frames for a loop of \(loopLength)")
        }
        importLog.info("custom sound prepared: \(seconds, format: .fixed(precision: 1)) s trimmed, \(lufs, format: .fixed(precision: 1)) LUFS, gain \(gainDB, format: .fixed(precision: 1)) dB")
        return SoundMachinePreparedSound(file: output, duration: Double(written) / sampleRate,
                                         suggestedName: suggestedName ?? self.suggestedName(for: source),
                                         origin: origin ?? source.lastPathComponent, measuredLUFS: lufs, gainDB: gainDB,
                                         wasShortened: shortened)
    }

    /// Decodes `source` to 48 kHz stereo float in `destination`, measuring as it goes.
    private static func decode(_ source: URL, to destination: URL, isCancelled: () -> Bool) throws -> Meter {
        let input: AVAudioFile
        do {
            input = try AVAudioFile(forReading: source)
        } catch {
            throw SoundMachineImportError.unreadable
        }
        let inFormat = input.processingFormat
        guard input.length > 0, inFormat.sampleRate > 0, inFormat.channelCount > 0 else { throw SoundMachineImportError.unreadable }
        let sourceSeconds = Double(input.length) / inFormat.sampleRate
        if sourceSeconds < shortest { throw SoundMachineImportError.tooShort(seconds: sourceSeconds) }
        let readLimit = min(input.length, AVAudioFramePosition(longestSource * inFormat.sampleRate))

        // Mono stays mono through the converter and is copied to both channels; more than two
        // channels are mixed down to two.
        let stereo = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)!
        let mid = inFormat.channelCount == 1 ? AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)! : stereo
        guard let converter = AVAudioConverter(from: inFormat, to: mid) else { throw SoundMachineImportError.unreadable }
        if inFormat.channelCount > 2 { converter.downmix = true }

        let writer = try AVAudioFile(forWriting: destination, settings: stereo.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let feed = Feed(file: input, buffer: AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: chunk)!, limit: readLimit)
        let capacity = AVAudioFrameCount(Double(chunk) * sampleRate / inFormat.sampleRate) + 2_048
        let converted = AVAudioPCMBuffer(pcmFormat: mid, frameCapacity: capacity)!
        let both = AVAudioPCMBuffer(pcmFormat: stereo, frameCapacity: capacity)!
        var meter = Meter()
        while true {
            if isCancelled() { throw CancellationError() }
            converted.frameLength = 0
            var failure: NSError?
            let status = converter.convert(to: converted, error: &failure) { _, outStatus in
                if feed.ended || feed.file.framePosition >= feed.limit {
                    feed.ended = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
                do {
                    let left = AVAudioFrameCount(feed.limit - feed.file.framePosition)
                    try feed.file.read(into: feed.buffer, frameCount: min(chunk, left))
                } catch {
                    feed.failed = true
                }
                if feed.failed || feed.buffer.frameLength == 0 {
                    feed.ended = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
                outStatus.pointee = .haveData
                return feed.buffer
            }
            if status == .error || feed.failed { throw SoundMachineImportError.unreadable }
            if converted.frameLength > 0 {
                let out: AVAudioPCMBuffer
                if mid.channelCount == 1 {
                    both.frameLength = converted.frameLength
                    let count = Int(converted.frameLength) * MemoryLayout<Float>.size
                    memcpy(both.floatChannelData![0], converted.floatChannelData![0], count)
                    memcpy(both.floatChannelData![1], converted.floatChannelData![0], count)
                    out = both
                } else {
                    out = converted
                }
                meter.measure(out)
                try writer.write(from: out)
            }
            if status == .endOfStream || (status == .inputRanDry && feed.ended) { break }
        }
        writer.close()
        meter.finish(truncated: readLimit < input.length)
        guard meter.frames > 0 else { throw SoundMachineImportError.unreadable }
        return meter
    }

    private static func read(_ file: AVAudioFile, from frame: Int, count: Int) throws -> AVAudioPCMBuffer {
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(max(count, 1)))!
        file.framePosition = AVAudioFramePosition(frame)
        try file.read(into: buffer, frameCount: AVAudioFrameCount(count))
        guard Int(buffer.frameLength) == count else {
            throw SoundMachineImportError.couldNotSave("the decoded sound ended early")
        }
        return buffer
    }

    private static func scale(_ buffer: AVAudioPCMBuffer, by gain: Float) {
        for channel in 0 ..< Int(buffer.format.channelCount) {
            let data = buffer.floatChannelData![channel]
            for i in 0 ..< Int(buffer.frameLength) { data[i] *= gain }
        }
    }

    /// The converter's input, a class so the input block can change it.
    private final class Feed: @unchecked Sendable {
        let file: AVAudioFile
        let buffer: AVAudioPCMBuffer
        /// The frame decoding stops at: the end of the file, or `longestSource` into it.
        let limit: AVAudioFramePosition
        var ended = false
        var failed = false
        init(file: AVAudioFile, buffer: AVAudioPCMBuffer, limit: AVAudioFramePosition) {
            self.file = file
            self.buffer = buffer
            self.limit = limit
        }
    }

    /// What the decode measures as it writes: K-weighted power per 100 ms (BS.1770), the peak per
    /// 100 ms, and the first and last 10 ms window above the silence floor.
    struct Meter {
        private(set) var frames = 0
        private(set) var firstLoud: Int?
        private(set) var lastLoud: Int?
        /// Decoding stopped at `longestSource` before the file's end.
        private(set) var truncated = false
        /// Mean K-weighted power of each 100 ms, both channels summed.
        private(set) var blocks: [Double] = []
        private(set) var peaks: [Float] = []
        private var leftWeighting = KWeighting()
        private var rightWeighting = KWeighting()
        private var blockSum = 0.0
        private var blockPeak: Float = 0
        private var blockCount = 0
        private var windowSum = 0.0
        private var windowCount = 0
        private var windows = 0
        private let silence = pow(10, SoundMachineImport.silenceDB / 10) // a power, both channels averaged

        mutating func measure(_ buffer: AVAudioPCMBuffer) {
            let left = buffer.floatChannelData![0], right = buffer.floatChannelData![1]
            for i in 0 ..< Int(buffer.frameLength) {
                let l = left[i], r = right[i]
                let zl = leftWeighting.process(Double(l)), zr = rightWeighting.process(Double(r))
                blockSum += zl * zl + zr * zr
                blockPeak = max(blockPeak, abs(l), abs(r))
                blockCount += 1
                if blockCount == SoundMachineImport.subBlock { closeBlock() }
                windowSum += Double(l * l + r * r) / 2
                windowCount += 1
                if windowCount == SoundMachineImport.silenceWindow { closeWindow() }
            }
            frames += Int(buffer.frameLength)
        }

        mutating func finish(truncated: Bool = false) {
            self.truncated = truncated
            if blockCount > 0 { closeBlock() }
            if windowCount > 0 { closeWindow() }
        }

        private mutating func closeBlock() {
            blocks.append(blockSum / Double(blockCount))
            peaks.append(blockPeak)
            blockSum = 0
            blockPeak = 0
            blockCount = 0
        }

        private mutating func closeWindow() {
            if windowSum / Double(windowCount) >= silence {
                if firstLoud == nil { firstLoud = windows }
                lastLoud = windows
            }
            windows += 1
            windowSum = 0
            windowCount = 0
        }

        /// Gated integrated loudness of the 100 ms blocks wholly inside the frames given, by
        /// BS.1770-4: 400 ms blocks every 100 ms, the absolute gate at −70 LUFS, then the relative
        /// gate 10 LU under the mean of those. Nil with nothing over the gates.
        func integratedLoudness(from start: Int, to end: Int) -> Double? {
            let first = (start + SoundMachineImport.subBlock - 1) / SoundMachineImport.subBlock
            let last = min(blocks.count, end / SoundMachineImport.subBlock)
            guard last - first >= 4 else { return nil }
            var gated: [Double] = []
            for j in first ... last - 4 {
                let power = blocks[j ..< j + 4].reduce(0, +) / 4
                if power > 0, -0.691 + 10 * log10(power) > -70 { gated.append(power) }
            }
            guard !gated.isEmpty else { return nil }
            let relative = -0.691 + 10 * log10(gated.reduce(0, +) / Double(gated.count)) - 10
            let kept = gated.filter { -0.691 + 10 * log10($0) > relative }
            guard !kept.isEmpty else { return nil }
            return -0.691 + 10 * log10(kept.reduce(0, +) / Double(kept.count))
        }

        /// The highest sample in the 100 ms blocks that touch the frames given.
        func peak(from start: Int, to end: Int) -> Float {
            let first = start / SoundMachineImport.subBlock
            let last = min(peaks.count, (end + SoundMachineImport.subBlock - 1) / SoundMachineImport.subBlock)
            guard first < last else { return 0 }
            return peaks[first ..< last].max() ?? 0
        }
    }

    /// BS.1770's K-weighting at 48 kHz: the standard's published shelf and high-pass, in series.
    struct KWeighting {
        private var shelf = Biquad(b: (1.53512485958697, -2.69169618940638, 1.19839281085285),
                                   a: (-1.69065929318241, 0.73248077421585))
        private var highPass = Biquad(b: (1, -2, 1), a: (-1.99004745483398, 0.99007225036621))

        mutating func process(_ x: Double) -> Double { highPass.process(shelf.process(x)) }

        struct Biquad {
            let b: (Double, Double, Double)
            let a: (Double, Double)
            var z1 = 0.0, z2 = 0.0
            mutating func process(_ x: Double) -> Double {
                let y = b.0 * x + z1
                z1 = b.1 * x - a.0 * y + z2
                z2 = b.2 * x - a.1 * y
                return y
            }
        }
    }

    // MARK: Links

    /// Downloads an audio file from `url` into `directory`, refusing what is not one (by content
    /// type; `prepare` then decides by decoding it) and stopping past `limit` bytes.
    public static func download(_ url: URL, to directory: URL, session: URLSession = .shared,
                                limit: Int = largestDownload) async throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var request = URLRequest(url: url)
        request.timeoutInterval = 60
        let fetch = Fetch(directory: directory, limit: limit)
        let task = session.dataTask(with: request)
        task.delegate = fetch
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                fetch.start(task, continuation: continuation)
            }
        } onCancel: {
            task.cancel()
        }
    }

    /// One download: checks the response, writes what arrives, stops at the limit.
    private final class Fetch: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let directory: URL
        private let limit: Int
        private let lock = NSLock()
        private var continuation: CheckedContinuation<URL, Error>?
        private var handle: FileHandle?
        private var file: URL?
        private var received = 0
        private var failure: Error?

        init(directory: URL, limit: Int) {
            self.directory = directory
            self.limit = limit
        }

        func start(_ task: URLSessionDataTask, continuation: CheckedContinuation<URL, Error>) {
            lock.withLock { self.continuation = continuation }
            task.resume()
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
            let verdict = check(response)
            switch verdict {
            case .success(let destination):
                FileManager.default.createFile(atPath: destination.path, contents: nil)
                lock.withLock {
                    file = destination
                    handle = try? FileHandle(forWritingTo: destination)
                }
                completionHandler(.allow)
            case .failure(let error):
                lock.withLock { failure = error }
                completionHandler(.cancel)
            }
        }

        private func check(_ response: URLResponse) -> Result<URL, SoundMachineImportError> {
            if let http = response as? HTTPURLResponse, !(200 ..< 300).contains(http.statusCode) {
                return .failure(.http(http.statusCode))
            }
            if response.expectedContentLength > Int64(limit) { return .failure(.tooLarge) }
            let path = response.url?.pathExtension ?? ""
            switch SoundMachineImport.verdict(contentType: response.mimeType, pathExtension: path) {
            case .audio(let ext):
                return .success(directory.appendingPathComponent("download-\(UUID().uuidString).\(ext)"))
            case .webPage:
                return .failure(.webPage)
            case .notAudio(let type):
                return .failure(.notAudio(type))
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            let over: Bool = lock.withLock {
                received += data.count
                if received > limit {
                    failure = SoundMachineImportError.tooLarge
                    return true
                }
                try? handle?.write(contentsOf: data)
                return false
            }
            if over { dataTask.cancel() }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            let (continuation, result): (CheckedContinuation<URL, Error>?, Result<URL, Error>) = lock.withLock {
                try? handle?.close()
                handle = nil
                let waiting = self.continuation
                self.continuation = nil
                if let failure { return (waiting, .failure(failure)) }
                if let error { return (waiting, .failure(SoundMachineImport.downloadError(error))) }
                guard let file else { return (waiting, .failure(SoundMachineImportError.download("Nothing came back from that link."))) }
                return (waiting, .success(file))
            }
            if case .failure = result, let file = lock.withLock({ self.file }) {
                try? FileManager.default.removeItem(at: file)
            }
            continuation?.resume(with: result)
        }
    }
}

/// Adding one of the person's sounds: the file or link, the preparing, the
/// preview, then Save or Cancel. Lives on the player, not in a view, so a Mac popover that
/// closes while a file is chosen or prepared finds the result when it opens again.
@MainActor
@Observable
public final class SoundMachineImporter {
    public enum State: Equatable {
        case idle
        /// "Downloading…", "Preparing Rain on the Roof…".
        case working(String)
        case ready(SoundMachinePreparedSound)
        case failed(String)
    }

    public private(set) var state: State = .idle
    public private(set) var isPreviewing = false

    /// Called before the preview plays: the iPhone activates its audio session here.
    @ObservationIgnored public var willPreview: (@MainActor () -> Void)?
    /// Where this process's import work folders go: `<base>/<pid>`. Each is removed when it is
    /// done.
    @ObservationIgnored public let workRoot: URL
    @ObservationIgnored public var session: URLSession = .shared

    @ObservationIgnored private let store: SoundMachineStore
    @ObservationIgnored private var task: Task<Void, Never>?
    /// Seen by a preparation running off the main actor, which a task's cancel does not reach.
    @ObservationIgnored private var cancelFlag: CancelFlag?
    @ObservationIgnored private var work: URL?
    @ObservationIgnored private var preview: AVAudioPlayer?

    /// `workBase` defaults to `Sound Machine Import` beside the store's folder (each app's, each
    /// probe's redirected one); a store with no folder uses the temporary folder. Each process
    /// works in its own `<base>/<pid>`, so a second Baton (the Mac test host is Baton.app) never
    /// touches a folder another is using. What a crashed run left, the folder of a process that
    /// no longer exists, is removed now; never in a test, and never a folder not named for a
    /// process.
    public init(store: SoundMachineStore, workBase: URL? = nil, environment: BatonEnvironment = .current) {
        self.store = store
        let base = workBase
            ?? store.customDirectory?.deletingLastPathComponent().appendingPathComponent("Sound Machine Import", isDirectory: true)
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("Baton Sound Machine Import", isDirectory: true)
        workRoot = base.appendingPathComponent("\(getpid())", isDirectory: true)
        if !environment.isTesting { Self.removeFoldersOfGoneProcesses(in: base) }
    }

    /// Removes `<base>/<pid>` folders whose process has gone. A folder of a running process
    /// (this one included), or one not named for a process, stays.
    static func removeFoldersOfGoneProcesses(in base: URL) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: base.path)) ?? [] {
            guard let pid = Int32(name), pid > 0, pid != getpid(), kill(pid, 0) != 0, errno == ESRCH else { continue }
            try? FileManager.default.removeItem(at: base.appendingPathComponent(name, isDirectory: true))
        }
    }

    /// Creates the import base and keeps it out of backups. On the iPhone it sits in Application
    /// Support, which is backed up, and holds nothing but scratch removed as each import ends;
    /// the finished sounds' own folder stays in. Set on the folder, so it covers every process's
    /// work inside it, and on every platform, since scratch is worth no backup anywhere.
    static func keepOutOfBackups(_ base: URL) {
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        BackupExclusion.exclude(base)
    }

    public var isWorking: Bool {
        if case .working = state { return true }
        return false
    }

    /// Prepares a file the person chose. A security-scoped URL (the Files picker) is opened for
    /// as long as it is read.
    public func importFile(_ url: URL) {
        begin("Preparing \(SoundMachineImport.suggestedName(for: url))…") { work, flag in
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            return try SoundMachineImport.prepare(file: url, origin: url.lastPathComponent, workDirectory: work,
                                                  isCancelled: { flag.isCancelled })
        }
    }

    /// Downloads and prepares the audio file a link points at.
    public func importLink(_ text: String) {
        let url: URL
        do {
            url = try SoundMachineImport.link(from: text)
        } catch {
            fail(error)
            return
        }
        let session = session
        begin("Downloading…", download: { work in
            try await SoundMachineImport.download(url, to: work, session: session)
        }) { work, file, flag in
            try SoundMachineImport.prepare(file: file, origin: url.host, suggestedName: SoundMachineImport.suggestedName(for: url),
                                           workDirectory: work, isCancelled: { flag.isCancelled })
        }
    }

    /// Keeps the prepared sound under `name`. Nil, and the page says why, when it cannot.
    @discardableResult
    public func save(name: String) -> SoundMachineCustomSound? {
        guard case .ready(let prepared) = state else { return nil }
        stopPreview()
        do {
            let sound = try store.addCustomSound(file: prepared.file, name: name, duration: prepared.duration, origin: prepared.origin)
            finish()
            return sound
        } catch {
            fail(error)
            return nil
        }
    }

    /// Cancel: stops a download or a preparation and throws the prepared sound away.
    public func cancel() {
        task?.cancel()
        task = nil
        cancelFlag?.cancel()
        cancelFlag = nil
        stopPreview()
        finish()
    }

    /// Loops the prepared sound from a few seconds before its seam, so the join is heard.
    public func togglePreview() {
        if isPreviewing {
            stopPreview()
            return
        }
        guard case .ready(let prepared) = state else { return }
        willPreview?()
        do {
            let player = try AVAudioPlayer(contentsOf: prepared.file)
            player.numberOfLoops = -1
            player.currentTime = max(0, prepared.duration - 4)
            player.play()
            preview = player
            isPreviewing = true
        } catch {
            state = .failed("The preview didn't play: \(error.localizedDescription)")
        }
    }

    public func stopPreview() {
        preview?.stop()
        preview = nil
        isPreviewing = false
    }

    // MARK: Steps

    private func begin(_ message: String, _ prepare: @escaping @Sendable (URL, CancelFlag) throws -> SoundMachinePreparedSound) {
        begin(message, download: nil) { work, _, flag in try prepare(work, flag) }
    }

    /// Runs `download` (if any) then `prepare` off the main actor in a fresh work folder.
    private func begin(_ message: String, download: (@Sendable (URL) async throws -> URL)?,
                       prepare: @escaping @Sendable (URL, URL, CancelFlag) throws -> SoundMachinePreparedSound) {
        task?.cancel()
        cancelFlag?.cancel()
        stopPreview()
        removeWork()
        guard store.customSounds.count < SoundMachineCustomSound.limit else {
            fail(SoundMachineImportError.full)
            return
        }
        Self.keepOutOfBackups(workRoot.deletingLastPathComponent())
        let work = workRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let flag = CancelFlag()
        self.work = work
        cancelFlag = flag
        state = .working(message)
        task = Task { @MainActor [weak self] in
            do {
                var file = work
                if let download {
                    file = try await download(work)
                    try Task.checkCancellation()
                    self?.state = .working("Preparing…")
                }
                let source = file
                let prepared = try await Task.detached(priority: .userInitiated) { try prepare(work, source, flag) }.value
                // Finished as Cancel came: what it wrote goes too.
                guard !flag.isCancelled, let self, self.work == work else {
                    try? FileManager.default.removeItem(at: work)
                    return
                }
                if download != nil { try? FileManager.default.removeItem(at: source) }
                self.state = .ready(prepared)
            } catch is CancellationError {
                try? FileManager.default.removeItem(at: work)
                return
            } catch {
                // A cancelled download ends as a failure; its folder goes, and nothing is said.
                guard let self, self.work == work, !flag.isCancelled else {
                    try? FileManager.default.removeItem(at: work)
                    return
                }
                self.fail(error)
            }
        }
    }

    /// A cancel a preparation off the main actor can see.
    final class CancelFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        var isCancelled: Bool { lock.withLock { cancelled } }
        func cancel() { lock.withLock { cancelled = true } }
    }

    private func fail(_ error: Error) {
        removeWork()
        let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        importLog.notice("custom sound not added: \(message, privacy: .public)")
        state = .failed(message)
    }

    private func finish() {
        removeWork()
        state = .idle
    }

    private func removeWork() {
        if let work { try? FileManager.default.removeItem(at: work) }
        work = nil
    }

    #if DEBUG
    /// A UI test's stand-in for the Files picker: `BATON_DEBUG_SOUND_MACHINE_IMPORT_FILE=<path>`
    /// (launch environment, DEBUG only) is the file From Files takes.
    public static var debugImportFile: URL? {
        ProcessInfo.processInfo.environment["BATON_DEBUG_SOUND_MACHINE_IMPORT_FILE"].map { URL(fileURLWithPath: $0) }
    }
    #endif
}
#endif
