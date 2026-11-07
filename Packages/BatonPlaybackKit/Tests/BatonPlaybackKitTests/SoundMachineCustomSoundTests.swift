import AVFoundation
import Foundation
import XCTest
@testable import BatonPlaybackKit

/// The person's own Sound Machine sounds:
/// a file prepared like the bundled loops (silence trimmed, −23 LUFS, a peak guard, a crossfaded
/// seam, AAC), the limits and bad input, links, the store, and the player treating one like a
/// built-in sound.
@MainActor
final class SoundMachineCustomSoundTests: XCTestCase {
    private var folder: URL!

    override func setUp() {
        super.setUp()
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("sm-custom-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    private func freshDefaults() -> UserDefaults {
        let name = "SoundMachineCustomSoundTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    // MARK: Sources

    /// Writes a 16-bit WAV of `body` seconds made by `sample`, with silence before and after.
    @discardableResult
    private func source(_ name: String, seconds body: Double, lead: Double = 0, trail: Double = 0, rate: Double = 44_100,
                        channels: AVAudioChannelCount = 1, sample: (Int) -> Float) throws -> URL {
        let url = folder.appendingPathComponent(name)
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels)!
        var settings = format.settings
        settings[AVFormatIDKey] = kAudioFormatLinearPCM
        settings[AVLinearPCMBitDepthKey] = 16
        settings[AVLinearPCMIsFloatKey] = false
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let leadFrames = Int(lead * rate), bodyFrames = Int(body * rate), trailFrames = Int(trail * rate)
        let total = leadFrames + bodyFrames + trailFrames
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(total))!
        buffer.frameLength = AVAudioFrameCount(total)
        for channel in 0 ..< Int(channels) {
            let data = buffer.floatChannelData![channel]
            for i in 0 ..< total { data[i] = 0 }
            for i in 0 ..< bodyFrames { data[leadFrames + i] = sample(i) }
        }
        try file.write(from: buffer)
        file.close()
        return url
    }

    /// Steady white noise at `amplitude` peak.
    private func noise(amplitude: Float, seed: UInt64 = 7) -> (Int) -> Float {
        var state = seed
        return { _ in
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return (Float(state >> 40) / Float(1 << 24) * 2 - 1) * amplitude
        }
    }

    private func decoded(_ url: URL) throws -> AVAudioPCMBuffer {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
        try file.read(into: buffer)
        return buffer
    }

    private func prepare(_ url: URL) throws -> SoundMachinePreparedSound {
        try SoundMachineImport.prepare(file: url, workDirectory: folder.appendingPathComponent("work-\(UUID().uuidString)"))
    }

    // MARK: Preparing a file

    /// 30 s of noise with 2 s of silence before and 3 s after: the silence goes, the 3 s seam
    /// shortens the loop to 27 s, and it lands at −23 LUFS, 48 kHz stereo AAC.
    func testTrimsSilenceMatchesLoudnessAndEncodesAAC() throws {
        let url = try source("rain on the roof.wav", seconds: 30, lead: 2, trail: 3, sample: noise(amplitude: 0.05))
        let prepared = try prepare(url)
        XCTAssertEqual(prepared.duration, 27, accuracy: 0.05, "trimmed to 30 s, less the 3 s seam")
        XCTAssertEqual(prepared.suggestedName, "rain on the roof")
        XCTAssertGreaterThan(prepared.gainDB, 0, "quiet noise is brought up")

        let file = try AVAudioFile(forReading: prepared.file)
        XCTAssertEqual(file.fileFormat.sampleRate, 48_000)
        XCTAssertEqual(file.fileFormat.channelCount, 2)
        XCTAssertEqual(file.fileFormat.streamDescription.pointee.mFormatID, kAudioFormatMPEG4AAC)
        XCTAssertEqual(prepared.file.pathExtension, "m4a")

        let out = try decoded(prepared.file)
        var meter = SoundMachineImport.Meter()
        meter.measure(out)
        meter.finish()
        let lufs = try XCTUnwrap(meter.integratedLoudness(from: 0, to: meter.frames))
        XCTAssertEqual(lufs, SoundMachineImport.targetLUFS, accuracy: 1, "within 1 LU of the bundled loops' target")
        // No silence left at the ends: the first and last tenth of a second have sound.
        XCTAssertEqual(meter.firstLoud, 0)
        XCTAssertGreaterThanOrEqual(meter.lastLoud ?? 0, meter.frames / SoundMachineImport.silenceWindow - 2)
    }

    /// The loop's end runs into its start: across the seam the step from the last sample to the
    /// first is no bigger than the steps inside the sound. A 220 Hz tone whose length is not a
    /// whole number of cycles would jump there without the crossfade. AAC's priming and padding
    /// are not played: the decoded file is exactly the loop's frames.
    func testTheSeamRunsStraightIntoTheStart() throws {
        let rate = 48_000.0
        let url = try source("tone.wav", seconds: 25.0123, rate: rate, sample: { Float(0.3 * sin(2 * .pi * 220 * Double($0) / rate)) })
        let prepared = try prepare(url)
        // Nothing to trim; the crossfade is a tenth of a sound under 30 s.
        let frames = Int(25.0123 * rate)
        let expected = frames - Int(Double(frames) / rate / 10 * rate)
        let out = try decoded(prepared.file)
        XCTAssertEqual(Int(out.frameLength), expected, accuracy: 1, "the file reads back as exactly the loop")

        let x = out.floatChannelData![0]
        let n = Int(out.frameLength)
        var largestStep: Float = 0
        // Clear of the crossfade at the start, where the two passes of the tone partly cancel.
        for i in n / 2 ..< n / 2 + 10_000 { largestStep = max(largestStep, abs(x[i + 1] - x[i])) }
        let seamStep = abs(x[0] - x[n - 1])
        // AAC's own error is a little larger at a file's two ends, so the seam is allowed a
        // little over the body's largest step. A cut with no crossfade would jump by up to
        // twice the tone's height (about 0.16 here), seventy times the body's step.
        XCTAssertLessThan(seamStep, largestStep * 2, "the seam steps \(seamStep), the body at most \(largestStep)")
    }

    /// A sharp click over quiet noise: the gain that would bring the noise to −23 LUFS would
    /// clip the click, so the gain stops with the click at −1 dBFS and the sound is quieter.
    func testThePeakGuardHoldsSharpPeaksUnderTheCeiling() throws {
        let quiet = noise(amplitude: 0.01)
        let url = try source("clock.wav", seconds: 25, sample: { i in i % 44_100 == 1_000 ? 0.9 : quiet(i) })
        let prepared = try prepare(url)
        XCTAssertLessThan(prepared.gainDB, SoundMachineImport.targetLUFS - prepared.measuredLUFS - 1, "the gain was held back")
        let out = try decoded(prepared.file)
        var peak: Float = 0
        for channel in 0 ..< 2 {
            let data = out.floatChannelData![channel]
            for i in 0 ..< Int(out.frameLength) { peak = max(peak, abs(data[i])) }
        }
        // AAC can overshoot a sample peak by a fraction of a dB.
        XCTAssertLessThanOrEqual(20 * log10(Double(peak)), SoundMachineImport.peakCeilingDB + 0.5)
    }

    func testStereoSourcesStayStereo() throws {
        let left = noise(amplitude: 0.1, seed: 1)
        let url = try source("stereo.wav", seconds: 22, channels: 2, sample: left)
        let prepared = try prepare(url)
        XCTAssertEqual(prepared.duration, 19.8, accuracy: 0.05, "22 s less a 2.2 s seam, a tenth of it")
        let out = try decoded(prepared.file)
        XCTAssertEqual(out.format.channelCount, 2)
    }

    // MARK: Limits and bad input

    /// Owner, 2026-11-06: an hour of rain keeps its first ten minutes rather than being refused.
    func testALongerSoundKeepsItsFirstTenMinutes() throws {
        let long = try prepare(source("long.wav", seconds: 720, rate: 8_000, sample: noise(amplitude: 0.1)))
        XCTAssertTrue(long.wasShortened)
        // Ten minutes, less the seam's crossfade, which the loop's end runs into.
        XCTAssertEqual(long.duration, SoundMachineImport.longest - SoundMachineImport.seamCrossfade, accuracy: 0.1)

        let short = try prepare(source("short-enough.wav", seconds: 30, sample: noise(amplitude: 0.1)))
        XCTAssertFalse(short.wasShortened)
    }

    /// Clamped after the trim, without decoding stopping early: still flagged.
    func testASoundJustOverTenMinutesIsClampedAfterTheTrim() throws {
        let clamped = try prepare(source("clamped.wav", seconds: 605, rate: 8_000, sample: noise(amplitude: 0.1)))
        XCTAssertTrue(clamped.wasShortened)
        XCTAssertEqual(clamped.duration, SoundMachineImport.longest - SoundMachineImport.seamCrossfade, accuracy: 0.1)
    }

    /// Decoding stops in the trailing silence, so no sound was left out: not flagged.
    func testARecordingEndingInSilencePastTheCutIsNotFlagged() throws {
        let quietEnd = try prepare(source("quiet-end.wav", seconds: 600, lead: 30, trail: 40, rate: 8_000,
                                          sample: noise(amplitude: 0.1)))
        XCTAssertFalse(quietEnd.wasShortened)
    }

    func testTooShortSilentAndUnreadableAreRefused() throws {
        XCTAssertThrowsError(try prepare(source("short.wav", seconds: 12, sample: noise(amplitude: 0.1)))) {
            XCTAssertEqual($0 as? SoundMachineImportError, .tooShort(seconds: 12))
            XCTAssertEqual(($0 as? LocalizedError)?.errorDescription, "That sound is 12 seconds long. Baton needs at least 20.")
        }
        // Long enough as a file, too short once its silence is trimmed.
        XCTAssertThrowsError(try prepare(source("mostly-silence.wav", seconds: 15, lead: 6, trail: 6, sample: noise(amplitude: 0.1)))) {
            guard case .tooShort(let seconds)? = $0 as? SoundMachineImportError else { return XCTFail("\($0)") }
            XCTAssertEqual(seconds, 15, accuracy: 0.05)
        }
        XCTAssertThrowsError(try prepare(source("silent.wav", seconds: 30, sample: { _ in 0 }))) {
            XCTAssertEqual($0 as? SoundMachineImportError, .silent)
        }
        let junk = folder.appendingPathComponent("not-audio.mp3")
        try Data((0 ..< 50_000).map { UInt8(truncatingIfNeeded: $0 &* 31) }).write(to: junk)
        XCTAssertThrowsError(try prepare(junk)) { XCTAssertEqual($0 as? SoundMachineImportError, .unreadable) }
        let page = folder.appendingPathComponent("page.wav")
        try Data("<html><body>Rain sounds</body></html>".utf8).write(to: page)
        XCTAssertThrowsError(try prepare(page)) { XCTAssertEqual($0 as? SoundMachineImportError, .unreadable) }
    }

    /// Nothing is left behind in the work folder but the prepared file.
    func testTheWorkFolderHoldsOnlyThePreparedFile() throws {
        let work = folder.appendingPathComponent("work")
        let url = try source("a.wav", seconds: 21, sample: noise(amplitude: 0.1))
        let prepared = try SoundMachineImport.prepare(file: url, workDirectory: work)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: work.path), [prepared.file.lastPathComponent])
    }

    // MARK: Links

    func testALinkMustBeHTTP() {
        XCTAssertEqual(try SoundMachineImport.link(from: " https://example.com/rain.mp3 ").absoluteString, "https://example.com/rain.mp3")
        for text in ["ftp://example.com/rain.mp3", "file:///tmp/rain.mp3", "youtube.com/watch?v=x", "", "https://"] {
            XCTAssertThrowsError(try SoundMachineImport.link(from: text), text) {
                XCTAssertEqual($0 as? SoundMachineImportError, .notHTTP)
            }
        }
    }

    /// The apps' App Transport Security allows plain http only on the local network, so a
    /// public http link is refused up front with a plain sentence, not the system's error.
    func testAPublicLinkMustBeHTTPS() {
        XCTAssertThrowsError(try SoundMachineImport.link(from: "http://example.com/rain.mp3")) {
            XCTAssertEqual($0 as? SoundMachineImportError, .needsHTTPS)
            XCTAssertEqual(($0 as? LocalizedError)?.errorDescription, "Use an https:// link.")
        }
    }

    func testPlainHTTPWorksOnTheLocalNetwork() throws {
        // The public mirror's generic private fixtures (scripts/publish-repo.sh, INFRA_PATTERN).
        for text in ["http://192.168.4.21/rain.mp3", "http://10.0.0.5:8080/a.wav", "http://127.0.0.1:9000/a.m4a",
                     "http://mediabox.local/sounds/rain.flac", "http://localhost/a.mp3", "http://mediabox/a.mp3",
                     "http://[fe80::1]/a.mp3"] {
            XCTAssertNoThrow(try SoundMachineImport.link(from: text), text)
        }
        // A public name that starts like a private address, and a leading zero, are not local.
        for text in ["http://172.32.0.1/a.mp3", "http://8.8.8.8/a.mp3", "http://music.example.org/a.mp3",
                     "http://10.0.0.1.nip.io/a.mp3", "http://010.1.1.1/a.mp3", "http://10.0.0/a.mp3"] {
            XCTAssertThrowsError(try SoundMachineImport.link(from: text), text)
        }
    }

    /// A download the system refuses for App Transport Security says the same plain sentence.
    func testAnATSRefusalReadsAsUseHTTPS() {
        XCTAssertEqual(SoundMachineImport.downloadError(URLError(.appTransportSecurityRequiresSecureConnection)), .needsHTTPS)
        XCTAssertEqual(SoundMachineImport.downloadError(URLError(.cancelled)), .download("The download was cancelled."))
    }

    func testALinkIsJudgedByItsContentType() {
        XCTAssertEqual(SoundMachineImport.verdict(contentType: "audio/mpeg", pathExtension: ""), .audio(fileExtension: "mp3"))
        XCTAssertEqual(SoundMachineImport.verdict(contentType: "audio/x-wav; charset=binary", pathExtension: "php"), .audio(fileExtension: "wav"))
        XCTAssertEqual(SoundMachineImport.verdict(contentType: "audio/ogg", pathExtension: "ogg"), .audio(fileExtension: "audio"),
                       "audio, so it is fetched; the decode then decides")
        XCTAssertEqual(SoundMachineImport.verdict(contentType: "application/octet-stream", pathExtension: "M4A"), .audio(fileExtension: "m4a"))
        XCTAssertEqual(SoundMachineImport.verdict(contentType: "application/octet-stream", pathExtension: ""), .notAudio("application/octet-stream"))
        XCTAssertEqual(SoundMachineImport.verdict(contentType: "text/html; charset=utf-8", pathExtension: "mp3"), .webPage)
        XCTAssertEqual(SoundMachineImport.verdict(contentType: "image/png", pathExtension: "png"), .notAudio("image/png"))
        XCTAssertEqual(SoundMachineImport.verdict(contentType: "video/mp4", pathExtension: "mp4"), .notAudio("video/mp4"))
    }

    func testADownloadKeepsAnAudioFileAndRefusesAPageOrTooMuch() async throws {
        let wav = EngineTestSignals.sineWAV(frequency: 440, seconds: 1)
        let good = try EngineHTTPServer(payload: wav, contentType: "audio/wav")
        defer { good.stop() }
        let file = try await SoundMachineImport.download(good.url, to: folder.appendingPathComponent("dl"))
        XCTAssertEqual(file.pathExtension, "wav")
        XCTAssertEqual(try Data(contentsOf: file), wav)

        let page = try EngineHTTPServer(payload: Data("<html></html>".utf8), contentType: "text/html")
        defer { page.stop() }
        do {
            _ = try await SoundMachineImport.download(page.url, to: folder.appendingPathComponent("dl2"))
            XCTFail("a web page is not a sound")
        } catch {
            XCTAssertEqual(error as? SoundMachineImportError, .webPage)
        }

        let big = try EngineHTTPServer(payload: wav, delivery: .chunked, contentType: "audio/wav")
        defer { big.stop() }
        do {
            _ = try await SoundMachineImport.download(big.url, to: folder.appendingPathComponent("dl3"), limit: 10_000)
            XCTFail("over the limit")
        } catch {
            XCTAssertEqual(error as? SoundMachineImportError, .tooLarge, "counted as it arrives, with no length promised")
        }
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("dl3").path)) ?? [], [],
                       "the partial download is removed")
    }

    // MARK: Cancelling

    /// Cancelled before it starts: nothing is written, not even the work folder.
    func testACancelledPreparationWritesNothing() throws {
        let url = try source("a.wav", seconds: 21, sample: noise(amplitude: 0.1))
        let work = folder.appendingPathComponent("work-cancelled")
        XCTAssertThrowsError(try SoundMachineImport.prepare(file: url, workDirectory: work, isCancelled: { true })) {
            XCTAssertTrue($0 is CancellationError, "\($0)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: work.path))
    }

    /// Cancelled part-way through the decode: it stops there and leaves nothing behind.
    func testCancellingPartWayStopsThePreparation() throws {
        let url = try source("long.wav", seconds: 120, sample: noise(amplitude: 0.1))
        let work = folder.appendingPathComponent("work-midway")
        final class Asked: @unchecked Sendable { var count = 0 }
        let asked = Asked()
        XCTAssertThrowsError(try SoundMachineImport.prepare(file: url, workDirectory: work, isCancelled: {
            asked.count += 1
            return asked.count > 3
        })) {
            XCTAssertTrue($0 is CancellationError, "\($0)")
        }
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: work.path)) ?? [], [], "no decode or loop left")
    }

    /// Cancel on the importer stops a preparation under way: the work root stays empty well
    /// past the time a whole preparation takes, and nothing is kept.
    func testTheImportersCancelStopsAPreparationUnderWay() async throws {
        let store = makeStore(freshDefaults())
        let importer = SoundMachineImporter(store: store, workBase: folder.appendingPathComponent("imports"))
        importer.importFile(try source("long.wav", seconds: 240, sample: noise(amplitude: 0.1)))
        XCTAssertTrue(importer.isWorking)
        try await Task.sleep(for: .milliseconds(300))
        importer.cancel()
        XCTAssertEqual(importer.state, .idle)
        try await Task.sleep(for: .seconds(6))
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: importer.workRoot.path)) ?? [], [])
        XCTAssertEqual(importer.state, .idle)
        XCTAssertTrue(store.customSounds.isEmpty)
    }

    /// The import work folder is scratch, removed as each import ends, so a phone backup has no
    /// use for it; the sounds' own folder holds the only copy of what was saved and stays in.
    func testTheImportWorkFolderIsKeptOutOfBackupsAndTheSoundsAreNot() async throws {
        let store = makeStore(freshDefaults())
        let base = folder.appendingPathComponent("imports")
        let importer = SoundMachineImporter(store: store, workBase: base)
        importer.importFile(try source("Rain.wav", seconds: 24, sample: noise(amplitude: 0.1)))
        _ = try await ready(importer)
        XCTAssertTrue(BackupExclusion.isExcluded(base), "the work folder is out of backups")
        _ = try XCTUnwrap(importer.save(name: "Rain"))
        let sounds = try XCTUnwrap(store.customDirectory)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sounds.path))
        XCTAssertFalse(BackupExclusion.isExcluded(sounds), "the saved sounds stay backed up")
    }

    /// A process id with no process behind it, for a crashed run's folder.
    private func goneProcessID() throws -> Int32 {
        for pid in stride(from: Int32(99_999), to: 50_000, by: -7) where kill(pid, 0) != 0 && errno == ESRCH { return pid }
        throw XCTSkip("no free process id found")
    }

    /// Each process works in its own folder under the base.
    func testAnImporterWorksInAFolderOfItsOwn() {
        let base = folder.appendingPathComponent("imports")
        let importer = SoundMachineImporter(store: makeStore(freshDefaults()), workBase: base)
        XCTAssertEqual(importer.workRoot, base.appendingPathComponent("\(getpid())", isDirectory: true))
    }

    /// What a crashed run left, in the folder of a process that has gone, is removed when the
    /// app makes its importer; a running process's folder and anything not named for a process
    /// stay.
    func testAnImporterClearsOnlyTheFoldersOfGoneProcesses() throws {
        let base = folder.appendingPathComponent("imports")
        let gone = base.appendingPathComponent("\(try goneProcessID())")
        let running = base.appendingPathComponent("1") // launchd, always running
        let unnamed = base.appendingPathComponent("someone-else")
        for directory in [gone, running, unnamed] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(count: 10).write(to: directory.appendingPathComponent("prepared.m4a"))
        }
        _ = SoundMachineImporter(store: makeStore(freshDefaults()), workBase: base, environment: .production)
        XCTAssertFalse(FileManager.default.fileExists(atPath: gone.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: running.appendingPathComponent("prepared.m4a").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unnamed.appendingPathComponent("prepared.m4a").path))
    }

    /// In a test (the Mac test host is Baton.app on the owner's real folders) an importer
    /// removes nothing, not even a gone process's folder.
    func testAnImporterInATestRemovesNothing() throws {
        let base = folder.appendingPathComponent("imports")
        let gone = base.appendingPathComponent("\(try goneProcessID())")
        try FileManager.default.createDirectory(at: gone, withIntermediateDirectories: true)
        try Data(count: 10).write(to: gone.appendingPathComponent("prepared.m4a"))
        _ = SoundMachineImporter(store: makeStore(freshDefaults()), workBase: base, environment: .testing)
        XCTAssertTrue(FileManager.default.fileExists(atPath: gone.appendingPathComponent("prepared.m4a").path))
    }

    // MARK: The store

    /// A stand-in prepared file: the store only moves it.
    private func preparedFile(_ name: String = UUID().uuidString) throws -> URL {
        let url = folder.appendingPathComponent("\(name).m4a")
        try Data([1, 2, 3]).write(to: url)
        return url
    }

    private func makeStore(_ defaults: UserDefaults) -> SoundMachineStore {
        SoundMachineStore(defaults: defaults, customDirectory: folder.appendingPathComponent("Sound Machine"))
    }

    func testTheStoreKeepsRenamesAndRemembersTheSounds() throws {
        let defaults = freshDefaults()
        let store = makeStore(defaults)
        let clock = try store.addCustomSound(file: preparedFile(), name: "  Grandma's Clock ", duration: 40, origin: "clock.m4a")
        XCTAssertEqual(clock.name, "Grandma's Clock")
        XCTAssertTrue(store.hasFile(for: clock.id))
        let again = try store.addCustomSound(file: preparedFile(), name: "grandma's clock", duration: 30)
        XCTAssertEqual(again.name, "grandma's clock (2)", "names are unique, ignoring case")
        let unnamed = try store.addCustomSound(file: preparedFile(), name: "   ", duration: 30)
        XCTAssertEqual(unnamed.name, "Your Sound")

        XCTAssertFalse(store.renameCustomSound(id: again.id, to: "GRANDMA'S CLOCK"), "taken")
        XCTAssertFalse(store.renameCustomSound(id: again.id, to: " "), "empty")
        XCTAssertTrue(store.renameCustomSound(id: again.id, to: "Hall Clock"))
        XCTAssertEqual(store.customSound(named: "hall clock")?.id, again.id)

        let reread = makeStore(defaults)
        XCTAssertEqual(reread.customSounds.map(\.name), ["Grandma's Clock", "Hall Clock", "Your Sound"])
        XCTAssertEqual(reread.customSounds.first?.origin, "clock.m4a")
        XCTAssertEqual(reread.fileURL(for: clock.id)?.lastPathComponent, "\(clock.id.uuidString).m4a")
    }

    func testThirtyAtMost() throws {
        let store = makeStore(freshDefaults())
        for i in 0 ..< SoundMachineCustomSound.limit { _ = try store.addCustomSound(file: preparedFile(), name: "Sound \(i)", duration: 30) }
        XCTAssertThrowsError(try store.addCustomSound(file: preparedFile(), name: "One more", duration: 30)) {
            XCTAssertEqual($0 as? SoundMachineImportError, .full)
        }
    }

    /// A name at the limit stays at the limit when " (2)" is added to tell it apart.
    func testATakenLongNameStaysWithinTheLimit() throws {
        let store = makeStore(freshDefaults())
        let long = String(repeating: "Rain on a tin roof ", count: 5)
        let first = try store.addCustomSound(file: preparedFile(), name: long, duration: 30)
        let second = try store.addCustomSound(file: preparedFile(), name: long, duration: 30)
        XCTAssertEqual(first.name.count, SoundMachineCustomSound.longestName)
        XCTAssertLessThanOrEqual(second.name.count, SoundMachineCustomSound.longestName)
        XCTAssertTrue(second.name.hasSuffix(" (2)"), second.name)
        XCTAssertNotEqual(first.name, second.name)
    }

    /// A store never removes a file its list does not name, whatever the list says: missing
    /// (the Mac test host's own defaults domain, or reset defaults), empty, or unreadable. Only
    /// deleting a sound removes its file (review: a launch sweep emptied the owner's folder).
    func testAStoreNeverRemovesFilesItDoesNotList() throws {
        let directory = folder.appendingPathComponent("Sound Machine")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("\(UUID().uuidString).m4a")
        try Data([9]).write(to: file)
        for list: Data? in [nil, try JSONEncoder().encode([SoundMachineCustomSound]()), Data("not a list".utf8)] {
            let defaults = freshDefaults()
            if let list { defaults.set(list, forKey: SoundMachineStore.customStorageKey) }
            let store = SoundMachineStore(defaults: defaults, customDirectory: directory)
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "list: \(list.map { "\($0.count) bytes" } ?? "none")")
            _ = try store.addCustomSound(file: preparedFile(), name: "New", duration: 30)
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "adding one leaves it too")
        }
    }

    /// A list naming a file outside the folder (hand-edited, or damaged) can never make Delete
    /// remove that file.
    func testDeleteNeverReachesOutsideTheFolder() throws {
        let defaults = freshDefaults()
        let victim = folder.appendingPathComponent("victim.txt")
        try Data("keep me".utf8).write(to: victim)
        let id = UUID()
        let crafted = SoundMachineCustomSound(id: id, name: "Crafted", fileName: "../victim.txt", duration: 30)
        defaults.set(try JSONEncoder().encode([crafted]), forKey: SoundMachineStore.customStorageKey)
        let store = makeStore(defaults)
        XCTAssertNil(store.fileURL(for: id))
        store.deleteCustomSound(id: id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: victim.path))
    }

    /// Two entries with one id (a damaged list) do not crash the names everything else reads.
    func testADuplicatedIdDoesNotCrash() throws {
        let defaults = freshDefaults()
        let id = UUID()
        let twice = [SoundMachineCustomSound(id: id, name: "One", fileName: "\(id.uuidString).m4a", duration: 30),
                     SoundMachineCustomSound(id: id, name: "Two", fileName: "\(id.uuidString).m4a", duration: 30)]
        defaults.set(try JSONEncoder().encode(twice), forKey: SoundMachineStore.customStorageKey)
        let store = makeStore(defaults)
        XCTAssertEqual(store.customNames[id], "One")
        XCTAssertEqual(SoundMachinePlan.title([SoundMachineLayer(source: .custom(id))], mixName: nil, names: store.customNames), "One")
    }

    /// Run an older build (which skips a layer it does not know and keeps the original aside),
    /// then this one: the mix comes back whole. The older half is the tolerant reader in builds
    /// after iPhone 1.5.28; this checks what this build does with what it leaves.
    func testAMixAnOlderBuildCutShortComesBackWhole() throws {
        let defaults = freshDefaults()
        let store = makeStore(defaults)
        let clock = try store.addCustomSound(file: preparedFile(), name: "Clock", duration: 30)
        guard case .saved(let mix) = store.saveMix(name: "Night", layers: [SoundMachineLayer(sound: .rain),
                                                                             SoundMachineLayer(source: clock.source)]) else { return XCTFail() }
        let original = try XCTUnwrap(defaults.data(forKey: SoundMachineStore.storageKey))
        // What the older build leaves: the original aside, and its own save without the layer.
        defaults.set(original, forKey: SoundMachineStore.storageKey + ".unreadable")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
        var mixes = try XCTUnwrap(json["mixes"] as? [[String: Any]])
        mixes[0]["layers"] = (mixes[0]["layers"] as? [[String: Any]])?.filter { ($0["sound"] as? String) == "rain" }
        json["mixes"] = mixes
        defaults.set(try JSONSerialization.data(withJSONObject: json), forKey: SoundMachineStore.storageKey)
        XCTAssertEqual(makeStore(defaults).mixes.first?.layers.count, 2, "this build reads the copy and restores it")
        let reread = makeStore(defaults)
        XCTAssertEqual(reread.mixes.first?.id, mix.id)
        XCTAssertEqual(reread.mixes.first?.layers.map(\.source), [.builtIn(.rain), .custom(clock.id)])
        XCTAssertNil(defaults.data(forKey: SoundMachineStore.storageKey + ".unreadable"), "the copy goes once it is back")
    }

    /// Deleting one removes its file, its layer from the remembered mix and every saved mix, and
    /// a mix that had nothing else.
    func testDeletingOneTakesItOutOfEveryMix() throws {
        let defaults = freshDefaults()
        let store = makeStore(defaults)
        let clock = try store.addCustomSound(file: preparedFile(), name: "Clock", duration: 30)
        let file = try XCTUnwrap(store.fileURL(for: clock.id))
        let mine = SoundMachineLayer(source: clock.source)
        let rain = SoundMachineLayer(sound: .rain)
        _ = store.saveMix(name: "Night", layers: [mine, rain])
        _ = store.saveMix(name: "Just the clock", layers: [mine])
        store.remember(layers: [mine])

        store.deleteCustomSound(id: clock.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(store.mixes.map(\.name), ["Night"])
        XCTAssertEqual(store.mixes.first?.layers.map(\.sound), [.rain])
        XCTAssertEqual(store.layers.map(\.sound), [.pink], "nothing left to remember: Pink, as at first")
        let reread = makeStore(defaults)
        XCTAssertEqual(reread.mixes.map(\.name), ["Night"])
        XCTAssertTrue(reread.customSounds.isEmpty)
    }

    /// A layer of one of the person's sounds is written as `custom:<uuid>` under the layer's
    /// `sound` key; a built-in one as before, so older settings and older builds read the same.
    /// A layer whose sound is not in the list (the list lost) is dropped when read.
    func testLayersWriteTheirSoundAsBefore() throws {
        let id = UUID()
        let json = try XCTUnwrap(String(data: JSONEncoder().encode([SoundMachineLayer(sound: .rain), SoundMachineLayer(source: .custom(id))]),
                                        encoding: .utf8))
        XCTAssertTrue(json.contains("\"sound\":\"rain\""), json)
        XCTAssertTrue(json.contains("\"sound\":\"custom:\(id.uuidString)\""), json)
        let back = try JSONDecoder().decode([SoundMachineLayer].self, from: Data(json.utf8))
        XCTAssertEqual(back.map(\.source), [.builtIn(.rain), .custom(id)])

        let defaults = freshDefaults()
        let store = makeStore(defaults)
        _ = store.saveMix(name: "Gone", layers: [SoundMachineLayer(source: .custom(id)), SoundMachineLayer(sound: .wind)])
        store.remember(layers: [SoundMachineLayer(source: .custom(id))])
        let reread = makeStore(defaults)
        XCTAssertEqual(reread.mixes.first?.layers.map(\.sound), [.wind], "a sound no longer in the list leaves the mix")
        XCTAssertEqual(reread.layers.map(\.sound), [.pink])
    }

    // MARK: The player

    private final class FakeOutput: SoundMachineOutput {
        var availableSounds: Set<SoundMachineSound> = Set(SoundMachineSound.allCases)
        var layers: [SoundMachineLayer] = []
        var resolver: ((UUID) -> URL?)?
        func start() throws {}
        func stop() {}
        func apply(layers: [SoundMachineLayer]) { self.layers = layers }
        func setMasterGain(_ gain: Double) {}
        func setCustomSoundFiles(_ resolve: @escaping @MainActor (UUID) -> URL?) { resolver = resolve }
    }

    private final class Clock {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
    }

    private func makePlayer(clock time: Clock = Clock()) throws -> (SoundMachinePlayer, FakeOutput, SoundMachineCustomSound) {
        let store = makeStore(freshDefaults())
        let clock = try store.addCustomSound(file: preparedFile(), name: "Grandma's Clock", duration: 40)
        let player = SoundMachinePlayer(store: store)
        let output = FakeOutput()
        player.makeOutput = { output }
        player.now = { time.now }
        return (player, output, clock)
    }

    /// Deleting the one sound that plays fades it out under its own name, then leaves the
    /// fallback for next time; the pill does not read "Pink" while it fades.
    func testDeletingTheOnlySoundPlayingFadesOutUnderItsName() throws {
        let time = Clock()
        let (player, _, clock) = try makePlayer(clock: time)
        player.start(source: clock.source, rule: .minutes(30))
        player.deleteCustomSound(id: clock.id)
        XCTAssertTrue(player.isPlaying, "fading")
        XCTAssertEqual(player.title, "Grandma's Clock")
        time.now += 3
        player.tick()
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(player.layers.map(\.sound), [.pink], "Start would play the fallback")
        XCTAssertEqual(player.store.layers.map(\.sound), [.pink])
    }

    /// A slider save still pending when the sound is deleted cannot write it back.
    func testAPendingSliderSaveCannotBringADeletedSoundBack() async throws {
        let (player, _, clock) = try makePlayer()
        player.start(source: clock.source, rule: .minutes(30))
        let layer = try XCTUnwrap(player.layers.first)
        player.setVolume(0.3, layer: layer.id)
        player.deleteCustomSound(id: clock.id)
        try await Task.sleep(for: .milliseconds(800))
        XCTAssertFalse(player.store.layers.contains { $0.source == clock.source })
    }

    /// A tap on one of the person's sounds follows the tiles' rule, the title is its name, and
    /// the output is told where its file is.
    func testOneOfYourSoundsPlaysLikeATile() throws {
        let (player, output, clock) = try makePlayer()
        player.start(sound: .rain, rule: .minutes(30))
        player.choose(SoundMachineSource.custom(clock.id))
        XCTAssertEqual(output.layers.map(\.source), [.custom(clock.id)], "tap switches")
        XCTAssertEqual(player.title, "Grandma's Clock")
        XCTAssertEqual(player.customSoundInMix?.id, clock.id)
        XCTAssertEqual(output.resolver?(clock.id), player.store.fileURL(for: clock.id))
        player.choose(.rain)
        XCTAssertNil(player.customSoundInMix)
    }

    func testYourSoundsJoinMixesSwapsAndKeepTheirTone() throws {
        let (player, output, clock) = try makePlayer()
        player.start(sound: .rain, rule: .minutes(30))
        XCTAssertTrue(player.choicesToAdd.contains(.custom(clock.id)), "Add to Mix offers it")
        player.addLayer(SoundMachineChoice.custom(clock.id))
        XCTAssertEqual(output.layers.map(\.source), [.builtIn(.rain), .custom(clock.id)])
        XCTAssertEqual(player.title, "Rain + Grandma's Clock")
        XCTAssertFalse(player.choicesToAdd.contains(.custom(clock.id)))
        let mine = try XCTUnwrap(player.layers.last)
        player.setTone(-0.6, layer: mine.id)
        player.swap(layer: mine.id, to: .wind)
        player.swap(layer: mine.id, to: SoundMachineChoice.custom(clock.id))
        XCTAssertEqual(player.layers.last?.tone ?? 0, -0.6, accuracy: 0.001, "it comes back with its own Tone")

        guard case .saved(let mix) = player.store.saveMix(name: "Night", layers: player.layers) else { return XCTFail() }
        player.start(sound: .fan)
        XCTAssertTrue(player.start(mix: mix))
        XCTAssertEqual(output.layers.map(\.source), [.builtIn(.rain), .custom(clock.id)], "a saved mix keeps it")
    }

    func testDeletingOneInAPlayingMixTakesOnlyItsLayerOut() throws {
        let (player, output, clock) = try makePlayer()
        player.start(sound: .rain, rule: .minutes(30))
        player.addLayer(source: .custom(clock.id))
        player.deleteCustomSound(id: clock.id)
        XCTAssertEqual(output.layers.map(\.source), [.builtIn(.rain)], "its layer leaves the mix")
        XCTAssertTrue(player.isPlaying)
    }

    /// Chosen but not playing: the choice falls back at once, and the sound cannot be started.
    func testDeletingTheChosenSoundLeavesTheFallbackAndCannotStartIt() throws {
        let (player, _, clock) = try makePlayer()
        player.choose(SoundMachineSource.custom(clock.id))
        player.deleteCustomSound(id: clock.id)
        XCTAssertNil(player.customSoundInMix)
        XCTAssertEqual(player.layers.map(\.sound), [.pink])
        XCTAssertFalse(player.start(source: .custom(clock.id)))
        XCTAssertEqual(player.problem, "That sound is no longer in Your Sounds.")
    }

    // MARK: The engine and the importer

    /// A prepared sound plays from its file through the real engine, raised like a bundled loop.
    func testAPreparedSoundPlaysThroughTheEngine() throws {
        let prepared = try prepare(source("hum.wav", seconds: 21, sample: noise(amplitude: 0.1)))
        let store = makeStore(freshDefaults())
        let sound = try store.addCustomSound(file: prepared.file, name: "Hum", duration: prepared.duration)
        let engine = try SoundMachineEngine(assetsDirectory: nil, offlineMaxFrames: 4800)
        defer { engine.shutdown() }
        engine.setCustomSoundFiles { store.fileURL(for: $0) }
        try engine.start()
        engine.apply(layers: [SoundMachineLayer(source: sound.source, volume: 1)])
        XCTAssertTrue(engine.playsRecordingForTesting(sound.source))
        engine.finishRampsForTesting()
        engine.setMasterGain(1)
        var sum: Float = 0, count = 0
        for block in 0 ..< 10 {
            let out = try engine.renderForTesting(frames: 4800)
            RunLoop.current.run(until: Date().addingTimeInterval(0.002))
            guard block >= 3 else { continue }
            let data = out.floatChannelData![0]
            for i in 0 ..< Int(out.frameLength) { sum += data[i] * data[i]; count += 1 }
        }
        XCTAssertGreaterThan((sum / Float(count)).squareRoot(), 0.03, "it plays")

        // A missing file leaves the layer silent, not a crash.
        engine.apply(layers: [SoundMachineLayer(source: .custom(UUID()), volume: 1)])
        engine.finishRampsForTesting()
        XCTAssertEqual(engine.voiceCountForTesting, 0)
    }

    func testTheImporterPreparesSavesAndCleansUp() async throws {
        let store = makeStore(freshDefaults())
        let importer = SoundMachineImporter(store: store, workBase: folder.appendingPathComponent("imports"))
        importer.importFile(try source("Waves_At_Night.wav", seconds: 24, sample: noise(amplitude: 0.1)))
        XCTAssertTrue(importer.isWorking)
        let prepared = try await ready(importer)
        XCTAssertEqual(prepared.suggestedName, "Waves At Night")
        let saved = try XCTUnwrap(importer.save(name: "Waves"))
        XCTAssertEqual(store.customSounds.map(\.name), ["Waves"])
        XCTAssertEqual(saved.origin, "Waves_At_Night.wav")
        XCTAssertEqual(importer.state, .idle)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: importer.workRoot.path), [], "the work folder is gone")

        importer.importFile(try source("short.wav", seconds: 5, sample: noise(amplitude: 0.1)))
        for _ in 0 ..< 200 where importer.isWorking { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(importer.state, .failed("That sound is 5 seconds long. Baton needs at least 20."))

        importer.importFile(try source("again.wav", seconds: 24, sample: noise(amplitude: 0.1)))
        _ = try await ready(importer)
        importer.cancel()
        XCTAssertEqual(importer.state, .idle)
        XCTAssertEqual(store.customSounds.count, 1, "Cancel keeps nothing")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: importer.workRoot.path), [])
    }

    private func ready(_ importer: SoundMachineImporter) async throws -> SoundMachinePreparedSound {
        for _ in 0 ..< 500 {
            switch importer.state {
            case .ready(let prepared): return prepared
            case .failed(let message): throw NSError(domain: "import", code: 0, userInfo: [NSLocalizedDescriptionKey: message])
            default: try await Task.sleep(for: .milliseconds(20))
            }
        }
        throw NSError(domain: "import", code: 1, userInfo: [NSLocalizedDescriptionKey: "never ready"])
    }
}
