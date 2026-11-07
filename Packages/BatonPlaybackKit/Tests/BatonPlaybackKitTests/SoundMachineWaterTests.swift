import Accelerate
import AVFoundation
import Foundation
import XCTest
@testable import BatonPlaybackKit

/// Rain, Stream and Ocean, rendered offline without an engine. Each sound is
/// held to the Sound Machine's level and safety, to steadiness fit for sleep, to a stereo image
/// that survives a mono speaker, and to a property of the real sound worked out from its
/// physics: rain is impacts, so its energy sits between 500 Hz and 8 kHz and arrives in
/// bursts; a brook rings with bubbles of 1 to 10 mm, which Minnaert puts between 300 Hz and
/// 3 kHz; the sea breathes with waves every 7 to 14 s and is mostly below 2 kHz.
@MainActor
final class SoundMachineWaterTests: XCTestCase {
    enum Sound: String, CaseIterable {
        case rain, stream, ocean

        func make(seed: UInt32) -> SoundMachineGenerator {
            switch self {
            case .rain: return RainGenerator(seed: seed)
            case .stream: return StreamGenerator(seed: seed)
            case .ocean: return OceanGenerator(seed: seed)
            }
        }
    }

    struct Take {
        var left: [Float]
        var right: [Float]
        var mono: [Float] { zip(left, right).map { ($0 + $1) * 0.5 } }
    }

    static let rate = 48_000
    /// Every property is judged on three seeds, so none is tuned to one lucky night.
    static let seeds: [UInt32] = [1, 2, 3]

    /// How long each check listens: the sea two minutes, for a dozen waves.
    static func length(_ sound: Sound) -> Int { sound == .ocean ? 120 : 60 }
    /// Whether this build is optimised, as the app's is, for the cost check. Read from the
    /// optimiser, not the DEBUG flag: the other suites' test hooks need DEBUG, so the release
    /// run sets it too.
    static let optimised = !_isDebugAssertConfiguration()
    private static var takes: [String: Take] = [:]

    /// `seconds` of `sound`, rendered in 512-frame calls as a device would ask. Cached, so each
    /// sound renders once for all its checks.
    static func take(_ sound: Sound, seed: UInt32 = 1, seconds: Int? = nil) -> Take {
        let seconds = seconds ?? length(sound)
        let key = "\(sound)-\(seed)-\(seconds)"
        if let cached = takes[key] { return cached }
        let rendered = render(sound.make(seed: seed), frames: seconds * rate)
        takes[key] = rendered
        return rendered
    }

    static func render(_ generator: SoundMachineGenerator, frames: Int) -> Take {
        var left = [Float](repeating: 0, count: frames)
        var right = [Float](repeating: 0, count: frames)
        left.withUnsafeMutableBufferPointer { l in
            right.withUnsafeMutableBufferPointer { r in
                var at = 0
                while at < frames {
                    let n = min(512, frames - at)
                    generator.render(left: l.baseAddress! + at, right: r.baseAddress! + at, frames: n)
                    at += n
                }
            }
        }
        return Take(left: left, right: right)
    }

    // MARK: Measures

    static func rms(_ x: ArraySlice<Float>) -> Float {
        var sum: Double = 0
        for v in x { sum += Double(v) * Double(v) }
        return Float((sum / Double(max(x.count, 1))).squareRoot())
    }

    static func rms(_ take: Take) -> Float {
        ((rms(take.left[...]) * rms(take.left[...]) + rms(take.right[...]) * rms(take.right[...])) / 2).squareRoot()
    }

    static func dB(_ ratio: Float) -> Float { 20 * log10f(ratio) }

    /// The RMS of each `seconds`-long window of the mono sum.
    static func windows(_ x: [Float], seconds: Double) -> [Float] {
        let size = Int(seconds * Double(rate))
        return stride(from: 0, to: x.count - size + 1, by: size).map { rms(x[$0 ..< $0 + size]) }
    }

    static func correlation(_ a: ArraySlice<Float>, _ b: ArraySlice<Float>) -> Float {
        var ab: Double = 0, aa: Double = 0, bb: Double = 0
        for (x, y) in zip(a, b) {
            ab += Double(x) * Double(y)
            aa += Double(x) * Double(x)
            bb += Double(y) * Double(y)
        }
        return Float(ab / (aa * bb).squareRoot())
    }

    /// Welch's averaged power spectrum: 4096-point Hann frames, half overlapped. Bin k is
    /// k · 48000 / 4096 Hz (11.7 Hz).
    static func spectrum(_ x: [Float]) -> [Float] {
        let n = 4096, log2n = vDSP_Length(12)
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return [] }
        defer { vDSP_destroy_fftsetup(setup) }
        var window = [Float](repeating: 0, count: n)
        vDSP_hann_window(&window, vDSP_Length(n), Int32(vDSP_HANN_NORM))
        var power = [Float](repeating: 0, count: n / 2)
        var frame = [Float](repeating: 0, count: n)
        var real = [Float](repeating: 0, count: n / 2)
        var imag = [Float](repeating: 0, count: n / 2)
        var frames = 0
        for start in stride(from: 0, to: x.count - n, by: n / 2) {
            x.withUnsafeBufferPointer { vDSP_vmul($0.baseAddress! + start, 1, window, 1, &frame, 1, vDSP_Length(n)) }
            real.withUnsafeMutableBufferPointer { re in
                imag.withUnsafeMutableBufferPointer { im in
                    var split = DSPSplitComplex(realp: re.baseAddress!, imagp: im.baseAddress!)
                    frame.withUnsafeBufferPointer {
                        $0.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) {
                            vDSP_ctoz($0, 2, &split, 1, vDSP_Length(n / 2))
                        }
                    }
                    vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                }
            }
            imag[0] = 0 // the packed Nyquist term; bin 0 is DC and never used
            for k in 0 ..< n / 2 { power[k] += real[k] * real[k] + imag[k] * imag[k] }
            frames += 1
        }
        return power.map { $0 / Float(max(frames, 1)) }
    }

    static func bin(_ hertz: Float) -> Int { Int(hertz * 4096 / Float(rate)) }

    /// The share of the spectrum's power between `low` and `high` hertz.
    static func share(_ power: [Float], _ low: Float, _ high: Float) -> Float {
        let total = power[1...].reduce(0, +)
        return power[bin(low) ..< bin(high)].reduce(0, +) / total
    }

    /// The tallest narrow line from 100 Hz to 16 kHz, in dB over the median of the 64 bins
    /// (750 Hz) around it, fewer at the bottom but always centred. A hum, a whistle or a
    /// resonance that rings forever stands out here; a broad filtered colour, or bubbles at ever
    /// different pitches, does not.
    static func tallestLine(_ power: [Float]) -> Float { tallestLineAndWhere(power).height }

    static func tallestLineAndWhere(_ power: [Float]) -> (height: Float, hertz: Float) {
        var worst: Float = 0, at = 0
        for k in bin(100) ..< bin(16_000) {
            // Symmetric, so a steep but smooth slope reads as its own median: no line.
            let half = min(32, k - 1)
            let around = power[(k - half) ... (k + half)].sorted()
            let height = 10 * log10f(power[k] / around[half])
            if height > worst { worst = height; at = k }
        }
        return (worst, Float(at) * Float(rate) / 4096)
    }

    /// Kurtosis of `x` band-passed around `centre`: 3 for steady Gaussian noise, more when the
    /// band's energy arrives as separate events.
    static func kurtosis(_ x: [Float], centre: Float, q: Float) -> Float {
        var filter = SoundMachineBiquad(.bandPass, frequency: centre, q: q)
        var m2: Double = 0, m4: Double = 0
        for v in x {
            let y = Double(filter.process(v))
            m2 += y * y
            m4 += y * y * y * y
        }
        m2 /= Double(x.count)
        m4 /= Double(x.count)
        return Float(m4 / (m2 * m2))
    }

    /// The rhythm of the loudness, from the autocorrelation of the quarter-second envelope's
    /// swings about its mean, as a fraction of the mean squared: the lag from 4 to 16 s with the
    /// tallest local peak, and how far that peak rises above the dip before it. Waves arriving
    /// every 7 to 14 s, however irregularly, dip at half their period and rise again at it, by
    /// as much as they swell; a steady sound, or one that only drifts, has no such peak.
    static func dominantPeriod(_ x: [Float]) -> (seconds: Float, prominence: Float) {
        var envelope = windows(x, seconds: 0.25)
        let mean = envelope.reduce(0, +) / Float(envelope.count)
        envelope = envelope.map { $0 - mean }
        var correlation = [Float](repeating: 0, count: 66)
        for lag in 0 ..< correlation.count {
            var sum: Float = 0
            for i in 0 ..< envelope.count - lag { sum += envelope[i] * envelope[i + lag] }
            correlation[lag] = sum / Float(envelope.count - lag)
        }
        correlation = correlation.map { $0 / (mean * mean) }
        var best: (seconds: Float, prominence: Float) = (0, 0)
        for lag in 16 ... 64 where correlation[lag] >= correlation[lag - 1] && correlation[lag] >= correlation[lag + 1] {
            let dip = correlation[4 ... lag].min()!
            let prominence = correlation[lag] - dip
            if prominence > best.prominence { best = (Float(lag) * 0.25, prominence) }
        }
        return best
    }

    // MARK: Checks shared by all three

    private func assertSafeAndAtLevel(_ sound: Sound, file: StaticString = #filePath, line: UInt = #line) {
        for seed in Self.seeds { assertSafeAndAtLevel(sound, seed: seed, file: file, line: line) }
    }

    private func assertSafeAndAtLevel(_ sound: Sound, seed: UInt32, file: StaticString, line: UInt) {
        let seconds = Self.length(sound)
        let take = Self.take(sound, seed: seed)
        var peak: Float = 0
        for x in take.left + take.right {
            XCTAssertTrue(x.isFinite, "\(sound) produced \(x)", file: file, line: line)
            if !x.isFinite { return }
            peak = max(peak, abs(x))
        }
        XCTAssertLessThan(peak, 0.9, "\(sound) seed \(seed) peak", file: file, line: line)
        // Each minute on its own is at the Sound Machine's level, within a decibel.
        for minute in 0 ..< seconds / 60 {
            let span = minute * 60 * Self.rate ..< (minute + 1) * 60 * Self.rate
            let level = Self.rms(Take(left: Array(take.left[span]), right: Array(take.right[span])))
            XCTAssertEqual(Self.dB(level / NoiseSource.targetRMS), 0, accuracy: 1,
                           "\(sound) seed \(seed) minute \(minute) RMS \(level)", file: file, line: line)
        }
    }

    private func assertSteady(_ sound: Sound, below: Float, above: Float, startle: Float, file: StaticString = #filePath, line: UInt = #line) {
        for seed in Self.seeds {
            let mono = Self.take(sound, seed: seed).mono
            let overall = Self.rms(mono[...])
            let fives = Self.windows(mono, seconds: 5).map { Self.dB($0 / overall) }
            XCTAssertGreaterThan(fives.min()!, -below, "\(sound) seed \(seed) quietest 5 s window, dB: \(fives)", file: file, line: line)
            XCTAssertLessThan(fives.max()!, above, "\(sound) seed \(seed) loudest 5 s window, dB: \(fives)", file: file, line: line)
            // No single event towers over the sound around it: the loudest tenth of a second.
            let tenths = Self.windows(mono, seconds: 0.1).map { Self.dB($0 / overall) }
            XCTAssertLessThan(tenths.max()!, startle, "\(sound) seed \(seed) loudest 100 ms, dB over the whole", file: file, line: line)
        }
    }

    private func assertRepeatableAndSeeded(_ sound: Sound, file: StaticString = #filePath, line: UInt = #line) {
        let a = Self.render(sound.make(seed: 7), frames: Self.rate * 2)
        let b = Self.render(sound.make(seed: 7), frames: Self.rate * 2)
        let c = Self.render(sound.make(seed: 8), frames: Self.rate * 2)
        XCTAssertEqual(a.left, b.left, "\(sound) same seed, same left", file: file, line: line)
        XCTAssertEqual(a.right, b.right, "\(sound) same seed, same right", file: file, line: line)
        let difference = zip(a.left, c.left).map { abs($0 - $1) }.max()!
        XCTAssertGreaterThan(difference, 0.01, "\(sound) two seeds differ", file: file, line: line)
    }

    private func assertWideButMonoSafe(_ sound: Sound, file: StaticString = #filePath, line: UInt = #line) {
        for seed in Self.seeds {
            let take = Self.take(sound, seed: seed)
            let span = 0 ..< 10 * Self.rate
            let r = Self.correlation(take.left[span], take.right[span])
            XCTAssertGreaterThan(r, 0.1, "\(sound) seed \(seed) left–right correlation", file: file, line: line)
            XCTAssertLessThan(r, 0.9, "\(sound) seed \(seed) left–right correlation", file: file, line: line)
            // The mono sum keeps most of the sound: no cancellation between the sides.
            let mono = Self.rms(take.mono[span])
            let sides = Self.rms(Take(left: Array(take.left[span]), right: Array(take.right[span])))
            XCTAssertGreaterThan(Self.dB(mono / sides), -4, "\(sound) seed \(seed) mono sum level", file: file, line: line)
        }
    }

    private func assertNoTonalLines(_ sound: Sound, file: StaticString = #filePath, line: UInt = #line) {
        for seed in Self.seeds {
            let worst = Self.tallestLine(Self.spectrum(Self.take(sound, seed: seed).mono))
            XCTAssertLessThan(worst, 3, "\(sound) seed \(seed) has a tonal line \(worst) dB over its neighbours", file: file, line: line)
        }
    }

    // MARK: Rain

    func testRainIsSafeAndAtLevel() { assertSafeAndAtLevel(.rain) }

    func testRainIsSteady() { assertSteady(.rain, below: 4, above: 4, startle: 6) }

    func testRainIsRepeatableBySeed() { assertRepeatableAndSeeded(.rain) }

    func testRainIsWideButMonoSafe() { assertWideButMonoSafe(.rain) }

    func testRainHasNoTonalLines() { assertNoTonalLines(.rain) }

    /// Rain is the sound of impacts on leaves, soil and water, whose energy lies between about
    /// 500 Hz and 8 kHz; it has almost nothing below 150 Hz (no thunder, no roof drumming).
    /// And it is made of separate drops, so its upper band is burstier than steady noise.
    func testRainSpectrumIsThatOfImpacts() {
        for seed in Self.seeds {
            let mono = Self.take(.rain, seed: seed).mono
            let power = Self.spectrum(mono)
            XCTAssertGreaterThan(Self.share(power, 500, 8_000), 0.75, "seed \(seed): share of rain between 500 Hz and 8 kHz")
            XCTAssertLessThan(Self.share(power, 20, 150), 0.01, "seed \(seed): share of rain below 150 Hz")
            let k = Self.kurtosis(mono, centre: 3_000, q: 0.7)
            XCTAssertGreaterThan(k, 3.6, "seed \(seed): rain's 3 kHz band should arrive drop by drop")
        }
    }

    // MARK: Stream

    func testStreamIsSafeAndAtLevel() { assertSafeAndAtLevel(.stream) }

    /// Steady over seconds; a burst of large bubbles may lift a tenth of a second by up to about
    /// 6 dB over six seeds, which is a gurgle, not a jump.
    func testStreamIsSteady() { assertSteady(.stream, below: 4, above: 4, startle: 7) }

    func testStreamIsRepeatableBySeed() { assertRepeatableAndSeeded(.stream) }

    func testStreamIsWideButMonoSafe() { assertWideButMonoSafe(.stream) }

    func testStreamHasNoTonalLines() { assertNoTonalLines(.stream) }

    /// A brook's voice is its bubbles: radii of 1 to 10 mm ring, by Minnaert, at about 3 kHz
    /// over the radius in millimetres, so between 300 Hz and 3 kHz, and each rings on its own,
    /// so that band is far burstier than noise.
    func testStreamRingsWithBubbles() {
        for seed in Self.seeds {
            let mono = Self.take(.stream, seed: seed).mono
            let power = Self.spectrum(mono)
            XCTAssertGreaterThan(Self.share(power, 300, 3_000), 0.5, "seed \(seed): share of the brook between 300 Hz and 3 kHz")
            XCTAssertLessThan(Self.share(power, 20, 100), 0.1, "seed \(seed): share of the brook below 100 Hz")
            XCTAssertGreaterThan(Self.kurtosis(mono, centre: 1_000, q: 1), 4, "seed \(seed): the bubble band should be made of events")
        }
    }

    // MARK: Ocean

    func testOceanIsSafeAndAtLevel() { assertSafeAndAtLevel(.ocean) }

    /// The sea swells with its waves, but never falls to silence between them and never
    /// crashes. At a break the loudest tenth of a second reaches about 6 to 7 dB over the whole
    /// (six seeds), much of it the chance swing of low surf in so short a window; a crash would
    /// be well past 8.
    func testOceanSwellsWithoutSilenceOrSpikes() { assertSteady(.ocean, below: 8, above: 5, startle: 8) }

    func testOceanIsRepeatableBySeed() { assertRepeatableAndSeeded(.ocean) }

    func testOceanIsWideButMonoSafe() { assertWideButMonoSafe(.ocean) }

    func testOceanHasNoTonalLines() { assertNoTonalLines(.ocean) }

    /// Waves on a beach arrive every 7 to 14 s, and surf is mostly low: breaking water and the
    /// run-up are below 2 kHz, with only the foam's fizz above.
    func testOceanBreathesWithItsWaves() {
        for seed in Self.seeds {
            let mono = Self.take(.ocean, seed: seed).mono
            let period = Self.dominantPeriod(mono)
            XCTAssertGreaterThanOrEqual(period.seconds, 7, "seed \(seed): ocean's dominant period")
            XCTAssertLessThanOrEqual(period.seconds, 14, "seed \(seed): ocean's dominant period")
            XCTAssertGreaterThan(period.prominence, 0.02, "seed \(seed): ocean's loudness should rise and fall with its waves")
            XCTAssertGreaterThan(Self.share(Self.spectrum(mono), 20, 2_000), 0.7, "seed \(seed): share of the sea below 2 kHz")
        }
    }

    /// A wave is never cut off mid-wash for want of a slot. Eight hours of the scheduler alone
    /// (no sound) on five seeds, stepped 50 ms at a time: a coarser step than the render's only
    /// keeps each wave a little longer, so it is the harder case. No wave may find the slots
    /// full; the busiest moment is reported.
    func testOceanNeverCutsAWaveShortAllNight() {
        for seed: UInt32 in [1, 2, 3, 4, 5] {
            let night = OceanGenerator(seed: seed).scheduleForTesting(seconds: 8 * 3_600, step: 2_400)
            print("SoundMachineWater ocean seed \(seed): at most \(night.busiest) waves at once in 8 hours")
            XCTAssertEqual(night.dropped, 0, "seed \(seed): waves found no free slot")
            XCTAssertLessThanOrEqual(night.busiest, 13, "seed \(seed): more waves at once than the worst case allows")
        }
    }

    /// `render` runs on the audio thread, so it must never allocate, in any build: every voice,
    /// filter and delay line comes from `init`, and the render paths use `while` loops and
    /// pointer storage because an unoptimised build allocates for range loops and array
    /// subscripts. Thirty seconds of each, through the sea's first waves.
    func testRenderingDoesNotAllocate() throws {
        guard AllocationCounter.isAvailable else { throw XCTSkip("malloc_logger is not available") }
        let left = UnsafeMutablePointer<Float>.allocate(capacity: 512)
        let right = UnsafeMutablePointer<Float>.allocate(capacity: 512)
        defer {
            left.deallocate()
            right.deallocate()
        }
        for sound in Sound.allCases {
            let generator = sound.make(seed: 4)
            generator.render(left: left, right: right, frames: 512)
            // A `while` loop here too: the measured block must not allocate on its own.
            let count = AllocationCounter.measure {
                var n = 0
                while n < 2_813 { generator.render(left: left, right: right, frames: 512); n += 1 }
            }
            print("SoundMachineWater allocations: \(sound) \(count) in 30 s\(Self.optimised ? "" : " (debug)")")
            XCTAssertEqual(count, 0, "\(sound) allocated while rendering")
        }
    }

    // MARK: Cost

    /// An iPhone may play four layers all night on battery, so each sound must cost little:
    /// under 1.5% of real time in an optimised build (`swift test -c release -Xswiftc
    /// -enable-testing -Xswiftc -DDEBUG`). Unoptimised, 10 s is timed and scaled, to report only.
    func testRenderCost() {
        let optimised = Self.optimised
        let seconds = optimised ? 60 : 10
        for sound in Sound.allCases {
            let generator = sound.make(seed: 3)
            let started = Date()
            _ = Self.render(generator, frames: seconds * Self.rate)
            let elapsed = Date().timeIntervalSince(started) * 60 / Double(seconds)
            let share = elapsed / 60 * 100
            print("SoundMachineWater cost: \(sound) 60 s in \(String(format: "%.3f", elapsed)) s, \(String(format: "%.2f", share))% of real time\(optimised ? "" : " (debug)")")
            XCTAssertLessThan(share, optimised ? 1.5 : 100, "\(sound) costs \(share)% of real time")
        }
    }

    // MARK: Listening

    /// 30 s of each sound as 48 kHz stereo 32-bit float WAV, to listen to and to look at.
    func testWriteWaterListeningSamples() throws {
        guard let dir = ProcessInfo.processInfo.environment["SOUND_MACHINE_SAMPLE_DIR"] else {
            throw XCTSkip("set SOUND_MACHINE_SAMPLE_DIR to write listening samples")
        }
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        for sound in Sound.allCases {
            let take = Self.render(sound.make(seed: 1), frames: 30 * Self.rate)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(take.left.count))!
            buffer.frameLength = buffer.frameCapacity
            for i in 0 ..< take.left.count {
                buffer.floatChannelData![0][i] = take.left[i]
                buffer.floatChannelData![1][i] = take.right[i]
            }
            let url = URL(fileURLWithPath: dir).appendingPathComponent("\(sound.rawValue).wav")
            let file = try AVAudioFile(forWriting: url, settings: settings)
            try file.write(from: buffer)
        }
    }

    /// Every figure the checks above judge, printed for six seeds, for tuning by eye.
    func testPrintWaterReport() throws {
        guard ProcessInfo.processInfo.environment["SOUND_MACHINE_REPORT"] != nil else {
            throw XCTSkip("set SOUND_MACHINE_REPORT to print the water figures")
        }
        for sound in Sound.allCases {
            for seed: UInt32 in 1 ... 6 {
                let take = Self.take(sound, seed: seed)
                let mono = take.mono
                let overall = Self.rms(mono[...])
                let peak = (take.left + take.right).map(abs).max()!
                let fives = Self.windows(mono, seconds: 5).map { Self.dB($0 / overall) }
                let tenths = Self.windows(mono, seconds: 0.1).map { Self.dB($0 / overall) }
                let power = Self.spectrum(mono)
                let span = 0 ..< 10 * Self.rate
                print(String(format: "SoundMachineWater %@ seed %d: rms %.4f peak %.3f 5s %.2f..%.2f 100ms %.2f corr %.2f line %.2f k1k %.2f k3k %.2f",
                             sound.rawValue, seed, Self.rms(take), peak, fives.min()!, fives.max()!, tenths.max()!,
                             Self.correlation(take.left[span], take.right[span]), Self.tallestLine(power),
                             Self.kurtosis(mono, centre: 1_000, q: 1), Self.kurtosis(mono, centre: 3_000, q: 0.7))
                      + " period \(Self.dominantPeriod(mono))")
            }
        }
    }
}
