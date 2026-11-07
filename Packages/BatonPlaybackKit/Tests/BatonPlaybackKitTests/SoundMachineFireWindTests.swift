import Accelerate
import AVFoundation
import Foundation
import XCTest
@testable import BatonPlaybackKit

/// The generated fire and wind, rendered offline with no engine. Level, peaks,
/// steadiness, repeatability and stereo are the Sound Machine's common rules; the rest checks
/// what the physics of each says a recording of it would show, measured from the outside.
final class SoundMachineFireWindTests: XCTestCase {
    private static let rate = 48_000

    /// Two minutes of each at three seeds, rendered once and shared by the tests that read them.
    /// The physical properties are checked on every seed, so a change that only suits one seed
    /// cannot pass, and one that breaks the others cannot slip through.
    private static let seeds: [UInt32] = [1, 2, 3]
    private static let fires = seeds.map { render(FireplaceGenerator(seed: $0), seconds: 120) }
    private static let winds = seeds.map { render(WindGenerator(seed: $0), seconds: 120) }
    private static var fire: Stereo { fires[0] }
    private static var wind: Stereo { winds[0] }

    private struct Stereo: Sendable {
        var left: [Float]
        var right: [Float]
        var mono: [Float] { zip(left, right).map { 0.5 * ($0 + $1) } }
        func slice(_ seconds: ClosedRange<Double>) -> Stereo {
            let a = Int(seconds.lowerBound * Double(rate)), b = Int(seconds.upperBound * Double(rate))
            return Stereo(left: Array(left[a ..< b]), right: Array(right[a ..< b]))
        }
    }

    private static func render(_ generator: SoundMachineGenerator, seconds: Double) -> Stereo {
        let frames = Int(seconds * Double(rate))
        var left = [Float](repeating: 0, count: frames), right = left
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
        return Stereo(left: left, right: right)
    }

    private func rms(_ x: ArraySlice<Float>) -> Float {
        var sum: Double = 0
        for v in x { sum += Double(v * v) }
        return Float((sum / Double(max(x.count, 1))).squareRoot())
    }

    private func rms(_ x: [Float]) -> Float { rms(x[...]) }

    private func db(_ ratio: Float) -> Float { 20 * log10f(ratio) }

    /// The RMS of each `seconds` long window, in dB against the whole.
    private func windows(_ x: [Float], seconds: Double) -> [Float] {
        let n = Int(seconds * Double(Self.rate)), whole = rms(x)
        return stride(from: 0, to: x.count - n + 1, by: n).map { db(rms(x[$0 ..< $0 + n]) / whole) }
    }

    private func correlation(_ a: [Float], _ b: [Float]) -> Float {
        var ab: Double = 0, aa: Double = 0, bb: Double = 0
        for i in a.indices { ab += Double(a[i] * b[i]); aa += Double(a[i] * a[i]); bb += Double(b[i] * b[i]) }
        return Float(ab / (aa * bb).squareRoot())
    }

    /// Welch's average power spectrum: 8,192 point Hann windows, half overlapped (5.9 Hz bins).
    private func spectrum(_ x: [Float]) -> [Float] {
        let n = 8_192, log2n = vDSP_Length(13)
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return [] }
        defer { vDSP_destroy_fftsetup(setup) }
        var window = [Float](repeating: 0, count: n)
        vDSP_hann_window(&window, vDSP_Length(n), Int32(vDSP_HANN_NORM))
        var power = [Float](repeating: 0, count: n / 2)
        var real = [Float](repeating: 0, count: n / 2), imag = real, segment = window
        var count = 0
        for start in stride(from: 0, to: x.count - n, by: n / 2) {
            for i in 0 ..< n { segment[i] = x[start + i] * window[i] }
            real.withUnsafeMutableBufferPointer { re in
                imag.withUnsafeMutableBufferPointer { im in
                    var split = DSPSplitComplex(realp: re.baseAddress!, imagp: im.baseAddress!)
                    segment.withUnsafeBytes { raw in
                        vDSP_ctoz(raw.bindMemory(to: DSPComplex.self).baseAddress!, 2, &split, 1, vDSP_Length(n / 2))
                    }
                    vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                }
            }
            for k in 1 ..< n / 2 { power[k] += real[k] * real[k] + imag[k] * imag[k] }
            count += 1
        }
        return power.map { $0 / Float(max(count, 1)) }
    }

    /// The largest narrow peak between `low` and `high` Hz, in dB above the mean of the bins 3
    /// to 12 away on either side. Noise, however coloured, is smooth on that scale; a hum, a
    /// whistle held still or a ringing filter is not.
    private func largestSpectralLine(_ x: [Float], low: Float, high: Float) -> (Float, Float) {
        let power = spectrum(x), bin = Float(Self.rate) / 8_192
        var worst: Float = -100, at: Float = 0
        for k in max(Int(low / bin), 12) ... Int(high / bin) {
            var sum: Float = 0
            for d in 3 ... 12 { sum += power[k - d] + power[k + d] }
            let excess = 10 * log10f(power[k] / (sum / 20))
            if excess > worst { worst = excess; at = Float(k) * bin }
        }
        return (worst, at)
    }

    // MARK: Common rules, both sounds

    private func checkLevelAndPeaks(_ sound: Stereo, name: String) {
        let minute = sound.slice(0 ... 60)
        for (side, x) in [("left", minute.left), ("right", minute.right)] {
            XCTAssertTrue(x.allSatisfy(\.isFinite), "\(name) \(side) is finite")
            let peak = x.map(abs).max() ?? 0
            let level = rms(x)
            print("\(name) \(side): RMS \(level) (\(db(level / NoiseSource.targetRMS)) dB from target), peak \(peak)")
            XCTAssertLessThan(peak, 0.9, "\(name) \(side) peak")
            XCTAssertEqual(db(level / NoiseSource.targetRMS), 0, accuracy: 1, "\(name) \(side) is at −20 dBFS")
        }
    }

    func testFireplaceLevelAndPeaks() { checkLevelAndPeaks(Self.fire, name: "fireplace") }

    func testWindLevelAndPeaks() { checkLevelAndPeaks(Self.wind, name: "wind") }

    /// The level holds over other seeds and later minutes too, not just the first.
    func testLevelHoldsAcrossSeedsAndMinutes() {
        for seed: UInt32 in [2, 77, 4_242] {
            for (name, generator) in [("fireplace", FireplaceGenerator(seed: seed) as SoundMachineGenerator),
                                      ("wind", WindGenerator(seed: seed))] {
                let sound = Self.render(generator, seconds: 180)
                for minute in 0 ..< 3 {
                    let m = sound.slice(Double(minute * 60) ... Double(minute * 60 + 60))
                    let level = rms(m.left + m.right)
                    XCTAssertEqual(db(level / NoiseSource.targetRMS), 0, accuracy: 1.5,
                                   "\(name) seed \(seed) minute \(minute)")
                    XCTAssertLessThan(max(m.left.map(abs).max()!, m.right.map(abs).max()!), 0.9)
                }
            }
        }
    }

    func testSameSeedSameSoundOtherSeedOtherSound() {
        for make in [{ FireplaceGenerator(seed: $0) as SoundMachineGenerator }, { WindGenerator(seed: $0) }] {
            let a = Self.render(make(5), seconds: 2), b = Self.render(make(5), seconds: 2)
            let c = Self.render(make(6), seconds: 2)
            XCTAssertEqual(a.left, b.left)
            XCTAssertEqual(a.right, b.right)
            XCTAssertLessThan(abs(correlation(a.left, c.left)), 0.2, "two seeds are two sounds")
        }
    }

    /// Wide, but not two unrelated sounds: summed to one speaker it keeps its level.
    func testStereoIsWideButMonoSafe() {
        for (seed, (fire, wind)) in zip(Self.seeds, zip(Self.fires, Self.winds)) {
            for (name, sound) in [("fireplace", fire), ("wind", wind)] {
                let ten = sound.slice(20 ... 30)
                let r = correlation(ten.left, ten.right)
                let monoLoss = db(rms(ten.mono) / (0.5 * (rms(ten.left) + rms(ten.right))))
                print("\(name) seed \(seed): L/R correlation \(r), mono sum \(monoLoss) dB")
                XCTAssertGreaterThan(r, 0.1, "\(name) seed \(seed)")
                XCTAssertLessThan(r, 0.9, "\(name) seed \(seed)")
                XCTAssertGreaterThan(monoLoss, -3.5, "\(name) seed \(seed) loses little in mono")
            }
        }
    }

    /// No hum, held whistle or ringing resonance: no narrow line stands 6 dB above the spectrum
    /// around it in a minute's average, from 80 Hz to 7 kHz.
    func testNoStationarySpectralLines() {
        for (seed, (fire, wind)) in zip(Self.seeds, zip(Self.fires, Self.winds)) {
            for (name, sound) in [("fireplace", fire), ("wind", wind)] {
                let (excess, at) = largestSpectralLine(sound.slice(0 ... 60).mono, low: 80, high: 7_000)
                print("\(name) seed \(seed): largest narrow peak \(excess) dB at \(at) Hz")
                XCTAssertLessThan(excess, 6, "\(name) seed \(seed)")
            }
        }
    }

    // MARK: Fireplace

    /// Steady enough to sleep to: every five seconds within ±4 dB of the minute.
    func testFireplaceIsSteadyOverFiveSecondWindows() {
        for (seed, fire) in zip(Self.seeds, Self.fires) {
            for (side, x) in [("left", fire.left), ("right", fire.right)] {
                let w = windows(x, seconds: 5)
                print("fireplace seed \(seed) \(side) 5 s windows: \(w.min()!) ... \(w.max()!) dB")
                XCTAssertLessThan(w.map(abs).max()!, 4, "seed \(seed) \(side)")
            }
        }
    }

    /// Crackles are transients in the 1.5 to 7 kHz band. Counted from outside with an onset
    /// detector: band-pass the sound, follow its envelope fast (0.5 ms) and slowly (100 ms), and
    /// call it an onset where the fast one jumps to four times the slow one (12 dB), at most
    /// one per 8 ms. A real fire of a few logs crackles some 3 to 20 times a second, and in
    /// bursts: the gaps are far more irregular than a steady random rate's.
    private func crackleOnsets(_ x: [Float]) -> [Int] {
        var h1 = SoundMachineBiquad(.highPass, frequency: 1_500, q: 0.707)
        var h2 = SoundMachineBiquad(.highPass, frequency: 1_500, q: 0.707)
        var lp = SoundMachineBiquad(.lowPass, frequency: 7_000, q: 0.707)
        var fast: Float = 0, slow: Float = 0
        let a = 1 - expf(-1 / (0.0005 * Float(Self.rate))), b = 1 - expf(-1 / (0.1 * Float(Self.rate)))
        var onsets: [Int] = [], last = -Self.rate
        for (i, v) in x.enumerated() {
            let y = abs(lp.process(h2.process(h1.process(v))))
            fast += a * (y - fast)
            slow += b * (y - slow)
            if i > Self.rate / 2, fast > 4 * slow, i - last > Self.rate * 8 / 1_000 {
                onsets.append(i)
                last = i
            }
        }
        return onsets
    }

    func testFireplaceCracklesComeAtAFiresRateInBursts() {
        for (seed, fire) in zip(Self.seeds, Self.fires) {
            let onsets = crackleOnsets(fire.slice(0 ... 60).mono)
            let perSecond = Float(onsets.count) / 59.5
            let gaps = zip(onsets.dropFirst(), onsets).map { Float($0 - $1) }
            let mean = gaps.reduce(0, +) / Float(gaps.count)
            let spread = (gaps.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Float(gaps.count)).squareRoot()
            print("fireplace seed \(seed): \(onsets.count) crackle onsets, \(perSecond) a second,",
                  "gap CV \(spread / mean)")
            XCTAssertGreaterThan(perSecond, 3, "seed \(seed)")
            XCTAssertLessThan(perSecond, 20, "seed \(seed)")
            XCTAssertGreaterThan(spread / mean, 1.2, "seed \(seed) in bursts: a steady random rate would give 1")
        }
    }

    /// Nothing startling: the loudest 10 ms anywhere in two minutes is within 12 dB of the RMS.
    func testFireplaceLoudestMomentStaysNearTheBed() {
        for (seed, fire) in zip(Self.seeds, Self.fires) {
            for (side, x) in [("left", fire.left), ("right", fire.right)] {
                let loudest = windows(x, seconds: 0.01).max()!
                print("fireplace seed \(seed) \(side): loudest 10 ms \(loudest) dB over RMS")
                XCTAssertLessThan(loudest, 12, "seed \(seed) \(side)")
            }
        }
    }

    // MARK: Wind

    /// Wind rises and falls with its gusts, but never drops away or jumps: each second within
    /// −10 and +6 dB of the two minutes.
    func testWindNeverDropsOutOrSpikes() {
        for (seed, wind) in zip(Self.seeds, Self.winds) {
            for (side, x) in [("left", wind.left), ("right", wind.right)] {
                let w = windows(x, seconds: 1)
                print("wind seed \(seed) \(side) 1 s windows: \(w.min()!) ... \(w.max()!) dB")
                XCTAssertGreaterThan(w.min()!, -10, "seed \(seed) \(side)")
                XCTAssertLessThan(w.max()!, 6, "seed \(seed) \(side)")
            }
        }
    }

    /// Wind's loudness moves with the gusts, and gusts take seconds. Over two minutes, follow
    /// the envelope in 100 ms frames: it varies (more than 10% of its mean), and most of that
    /// variation, more than 60%, is slower than 0.5 Hz.
    func testWindGustsMoveOnTheScaleOfSeconds() {
        for (seed, wind) in zip(Self.seeds, Self.winds) { checkGustTimeScale(wind, seed: seed) }
    }

    private func checkGustTimeScale(_ wind: Stereo, seed: UInt32) {
        let mono = wind.mono, frame = Self.rate / 10
        let envelope = stride(from: 0, to: mono.count - frame + 1, by: frame).map { rms(mono[$0 ..< $0 + frame]) }
        let mean = envelope.reduce(0, +) / Float(envelope.count)
        let centred = envelope.map { $0 - mean }
        let n = centred.count, seconds = Float(n) / 10
        var slow: Float = 0, all: Float = 0
        for k in 1 ... n / 2 {
            var re: Float = 0, im: Float = 0
            for (i, v) in centred.enumerated() {
                let phase = 2 * Float.pi * Float(k * i % n) / Float(n)
                re += v * cosf(phase); im -= v * sinf(phase)
            }
            let p = re * re + im * im
            all += p
            if Float(k) / seconds <= 0.5 { slow += p }
        }
        let variation = (centred.map { $0 * $0 }.reduce(0, +) / Float(n)).squareRoot() / mean
        print("wind seed \(seed): envelope varies \(variation) of its mean, \(slow / all) of it below 0.5 Hz")
        XCTAssertGreaterThan(variation, 0.1, "seed \(seed) gusts")
        XCTAssertGreaterThan(slow / all, 0.6, "seed \(seed) gusts slowly")
    }

    /// Left and right gust together but not identically: their envelopes follow each other
    /// (correlation above 0.5) without being the same (below 0.98).
    func testWindGustsAreRelatedButNotIdenticalAcrossSides() {
        let frame = Self.rate / 10
        func envelope(_ x: [Float]) -> [Float] {
            let e = stride(from: 0, to: x.count - frame + 1, by: frame).map { rms(x[$0 ..< $0 + frame]) }
            let m = e.reduce(0, +) / Float(e.count)
            return e.map { $0 - m }
        }
        for (seed, wind) in zip(Self.seeds, Self.winds) {
            let r = correlation(envelope(wind.left), envelope(wind.right))
            print("wind seed \(seed): left and right envelopes correlate \(r)")
            XCTAssertGreaterThan(r, 0.5, "seed \(seed)")
            XCTAssertLessThan(r, 0.98, "seed \(seed)")
        }
    }

    // MARK: The render thread

    /// `render` runs on the audio thread: it must not allocate, whatever events it fires.
    func testRenderAllocatesNothing() throws {
        try XCTSkipUnless(AllocationCounter.isAvailable, "malloc_logger is not available here")
        let left = UnsafeMutablePointer<Float>.allocate(capacity: 512)
        let right = UnsafeMutablePointer<Float>.allocate(capacity: 512)
        defer { left.deallocate(); right.deallocate() }
        for generator in [FireplaceGenerator(seed: 3) as SoundMachineGenerator, WindGenerator(seed: 3)] {
            generator.render(left: left, right: right, frames: 512)
            // Forty seconds: bursts, pops and a settle or more, gusts and whistles. A `while`
            // loop, because a debug build's range loop allocates on every pass.
            let count = AllocationCounter.measure {
                var n = 0
                while n < 3_750 { generator.render(left: left, right: right, frames: 512); n += 1 }
            }
            XCTAssertEqual(count, 0, "\(type(of: generator))")
        }
    }

    /// An iPhone may play four layers all night on battery: each sound must cost under 1.5% of
    /// real time in a release build (`swift test -c release -Xswiftc -enable-testing
    /// -Xswiftc -DDEBUG`). A debug build is only reported.
    func testRenderCost() {
        for generator in [FireplaceGenerator(seed: 4) as SoundMachineGenerator, WindGenerator(seed: 4)] {
            let left = UnsafeMutablePointer<Float>.allocate(capacity: 512)
            let right = UnsafeMutablePointer<Float>.allocate(capacity: 512)
            defer { left.deallocate(); right.deallocate() }
            let start = DispatchTime.now().uptimeNanoseconds
            for _ in 0 ..< 60 * Self.rate / 512 { generator.render(left: left, right: right, frames: 512) }
            let seconds = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
            // The optimiser's setting, not `DEBUG`: the package's other tests need `-DDEBUG` to
            // build at all, so a release run of this file passes it too.
            let optimised = !_isDebugAssertConfiguration()
            let build = optimised ? "release" : "debug"
            print("\(type(of: generator)): 60 s in \(seconds) s, \(seconds / 60 * 100)% of real time (\(build))")
            if optimised { XCTAssertLessThan(seconds / 60, 0.015) }
        }
    }

    // MARK: Listening

    /// Thirty seconds of each as 48 kHz stereo 32-bit float WAV, at the level it plays, for ears.
    func testWriteFireWindListeningSamples() throws {
        guard let dir = ProcessInfo.processInfo.environment["SOUND_MACHINE_SAMPLE_DIR"] else {
            throw XCTSkip("set SOUND_MACHINE_SAMPLE_DIR to write listening samples")
        }
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        for (name, sound) in [("fireplace", Self.fire), ("wind", Self.wind)] {
            let part = sound.slice(0 ... 30)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(part.left.count))!
            buffer.frameLength = buffer.frameCapacity
            for i in part.left.indices {
                buffer.floatChannelData![0][i] = part.left[i]
                buffer.floatChannelData![1][i] = part.right[i]
            }
            let url = URL(fileURLWithPath: dir).appendingPathComponent("\(name).wav")
            let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32,
                                       interleaved: false)
            try file.write(from: buffer)
        }
    }
}
