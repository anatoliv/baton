#if !os(watchOS)
import Foundation

/// White, pink, brown or fan noise, stereo, each side its own noise so the sound is wide
/// Touched only by the render thread once
/// made: no allocation, locks or dispatch in `render`, and the state is plain structs reached
/// through `while` loops, because an unoptimised build allocates in range loops and in-place
/// array mutation.
///
/// - White: the PRNG itself, flat.
/// - Pink: Paul Kellet's refined filter, −3 dB per octave.
/// - Brown: a leaky integrator with its corner at 10 Hz (leak 0.99869), so it falls a true
///   −6 dB per octave from the deep bass up, under a fourth order high-pass at 20 Hz that takes
///   out the infrasound no ear hears but every speaker would spend its excursion on. The old
///   leak of 1/1.02 put the corner at 151 Hz: flat below it, so not deep.
/// - Fan: airflow shaped like a box fan's, a broad mid emphasis with the housing's resonances
///   and a soft top, with the blades' whirr (the air pulsing at the blade-pass rate, about
///   36 Hz, drifting as a real motor does) and a slow turbulent swell. No motor hum, the part
///   people find irritating.
/// - Hair dryer: a fast jet of air, brighter and narrower than the fan's, its hiss peaking
///   around 2.2 kHz and rolled off from 10 kHz, over the motor's faint whine near 900 Hz and a
///   slow small swell. No blades to hear: the motor spins too fast.
///
/// Every colour is matched to Pink by loudness (ITU-R BS.1770 K-weighting), not by RMS, so a
/// bright white is not louder than the rest nor a deep brown quieter; Pink stays at −20 dBFS RMS.
final class NoiseSource: SoundMachineGenerator, @unchecked Sendable {
    enum Color: CaseIterable, Sendable {
        case white, pink, brown, fan, hairDryer
    }

    /// Pink plays at this RMS (−20 dBFS); the other colours play at Pink's loudness.
    static let targetRMS: Float = 0.1

    private var core: Core

    /// `guarded: false`, for the tests only, leaves out the last guard so they can see the
    /// raw peaks it would otherwise bend.
    init(color: Color, seed: UInt32 = UInt32.random(in: 1 ... UInt32.max), guarded: Bool = true) {
        core = Core(color: color, seed: seed, gain: Self.gain(for: color), guarded: guarded)
    }

    func render(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int) {
        core.render(left: left, right: right, frames: frames)
    }

    /// For the tests: `frames` samples of the left side, at the level it plays.
    func samplesForTesting(_ frames: Int) -> [Float] { stereoForTesting(frames).left }

    /// For the tests: `frames` samples of both sides, at the level it plays.
    func stereoForTesting(_ frames: Int) -> (left: [Float], right: [Float]) {
        var left = [Float](repeating: 0, count: frames), right = left
        left.withUnsafeMutableBufferPointer { l in
            right.withUnsafeMutableBufferPointer { r in
                var at = 0
                while at < frames {
                    let n = min(512, frames - at)
                    core.render(left: l.baseAddress! + at, right: r.baseAddress! + at, frames: n)
                    at += n
                }
            }
        }
        return (left, right)
    }

    // MARK: The design

    private enum Brown {
        /// The integrator's corner, 10 Hz: below it the leak holds the level, so it never drifts.
        static let leak: Float = expf(-2 * Float.pi * 10 / SoundMachineDSP.sampleRate)
        /// The infrasound cut: a fourth order Butterworth at 20 Hz as two biquads. It takes
        /// 0.02 dB at 40 Hz, so the octave from 40 to 80 Hz is still a true brown.
        static let cutoff: Float = 20
        static let q0: Float = 0.5412, q1: Float = 1.3066
    }

    private enum Fan {
        /// Blade pass: three blades at 720 rpm, a box fan on low.
        static let bladePass: Float = 36
        /// How far the speed wanders, slowly, as a motor's does: ±4%.
        static let speedDrift: Float = 0.04
        /// How much the air pulses with each blade, before its own slow wander (60 to 100%).
        static let bladeDepth: Float = 0.2
        /// The second harmonic gives each pulse a blade's lopsided shape; the sum is scaled to
        /// unit RMS (1 / √(1 + 0.35²)).
        static let harmonic: Float = 0.35
        static let shapeScale: Float = 0.9439
        /// The slow turbulent swell, ±6%.
        static let swell: Float = 0.06
    }

    private enum HairDryer {
        /// The motor's whine against the air: a narrow band of noise, standing about 9 dB over the hiss beside it.
        static let whine: Float = 16
        /// The slow swell of the jet, ±3%.
        static let swell: Float = 0.03
    }

    /// One side's noise and filters. Every colour's state is here; only its own is touched.
    private struct Channel {
        var random: SoundMachineRandom
        // Pink (Kellet).
        var b0: Float = 0, b1: Float = 0, b2: Float = 0, b3: Float = 0, b4: Float = 0, b5: Float = 0, b6: Float = 0
        // Brown.
        var brown: Float = 0
        var cut0 = SoundMachineBiquad(.highPass, frequency: Brown.cutoff, q: Brown.q0)
        var cut1 = SoundMachineBiquad(.highPass, frequency: Brown.cutoff, q: Brown.q1)
        // Fan: the air below 50 Hz goes, a resonance of the housing at 230 Hz, the broad
        // emphasis of the moving air around 700 Hz, the grille's resonances at 1.4 and
        // 3.1 kHz, then the top rolled off gently from 6 kHz.
        var fanLow = SoundMachineBiquad(.highPass, frequency: 50, q: 0.7)
        var fanBody = SoundMachineBiquad(.peak(gainDB: 4), frequency: 230, q: 2.5)
        var fanMid = SoundMachineBiquad(.peak(gainDB: 6), frequency: 700, q: 0.6)
        var fanGrille = SoundMachineBiquad(.peak(gainDB: 3), frequency: 1_400, q: 3)
        var fanEdge = SoundMachineBiquad(.peak(gainDB: 2.5), frequency: 3_100, q: 4)
        var fanTop = SoundMachineBiquad(.lowPass, frequency: 6_000, q: 0.55)
        // Hair dryer: the jet's hiss, nothing much below 400 Hz, a broad peak at 2.2 kHz and a
        // smaller one at 5 kHz, the top rolled off from 10 kHz; the whine a narrow band at 900 Hz.
        var dryerLow = SoundMachineBiquad(.highPass, frequency: 400, q: 0.7)
        var dryerJet = SoundMachineBiquad(.peak(gainDB: 9), frequency: 2_200, q: 0.8)
        var dryerEdge = SoundMachineBiquad(.peak(gainDB: 3), frequency: 5_000, q: 1.5)
        var dryerTop = SoundMachineBiquad(.lowPass, frequency: 10_000, q: 0.6)
        var dryerWhine = SoundMachineBiquad(.bandPass, frequency: 900, q: 25)

        init(seed: UInt32) { random = SoundMachineRandom(seed: seed) }

        mutating func pink(_ w: Float) -> Float {
            // Paul Kellet's refined filter: −3 dB per octave within ±0.05 dB.
            b0 = 0.99886 * b0 + w * 0.0555179
            b1 = 0.99332 * b1 + w * 0.0750759
            b2 = 0.96900 * b2 + w * 0.1538520
            b3 = 0.86650 * b3 + w * 0.3104856
            b4 = 0.55000 * b4 + w * 0.5329522
            b5 = -0.7616 * b5 - w * 0.0168980
            let out = b0 + b1 + b2 + b3 + b4 + b5 + b6 + w * 0.5362
            b6 = w * 0.115926
            return out
        }

        mutating func brown(_ w: Float) -> Float {
            brown = Brown.leak * brown + (1 - Brown.leak) * w
            return cut1.process(cut0.process(brown))
        }

        /// The fan's air before the blades and the swell move it.
        mutating func air(_ w: Float) -> Float {
            var x = fanLow.process(pink(w))
            x = fanEdge.process(fanGrille.process(fanMid.process(fanBody.process(x))))
            return fanTop.process(x)
        }

        /// The hair dryer's jet with its whine, before the swell.
        mutating func jet(_ w: Float) -> Float {
            var x = dryerLow.process(pink(w))
            x = dryerTop.process(dryerEdge.process(dryerJet.process(x)))
            return x + HairDryer.whine * dryerWhine.process(random.bipolar())
        }

        /// One sample of `color`, before the fan's or the dryer's motion and the level.
        mutating func next(_ color: Color) -> Float {
            let w = random.bipolar()
            switch color {
            case .white: return w
            case .pink: return pink(w)
            case .brown: return brown(w)
            case .fan: return air(w)
            case .hairDryer: return jet(w)
            }
        }
    }

    private struct Core {
        let color: Color
        let gain: Float
        /// The last guard on the way out; off while the level is measured at unit gain.
        let guarded: Bool
        var left: Channel, right: Channel
        // The fan's motion, one fan heard by both ears.
        var random: SoundMachineRandom
        var phase: Float = 0
        var speed: AirDrift, depth: AirDrift, swell: AirDrift

        init(color: Color, seed: UInt32, gain: Float, guarded: Bool = true) {
            self.color = color
            self.gain = gain
            self.guarded = guarded
            left = Channel(seed: seed)
            right = Channel(seed: seed &* 2_654_435_761 | 1)
            var random = SoundMachineRandom(seed: seed ^ 0x6A09_E667)
            speed = AirDrift(hold: 2 ... 6, time: 1.5, random: &random)
            depth = AirDrift(hold: 1 ... 4, time: 0.8, random: &random)
            swell = AirDrift(hold: 4 ... 10, time: 2.5, random: &random)
            self.random = random
        }

        mutating func render(left out0: UnsafeMutablePointer<Float>, right out1: UnsafeMutablePointer<Float>, frames: Int) {
            var frame = 0 // `while`, not a range loop: see the type's note
            if color == .fan {
                let step = Fan.bladePass / SoundMachineDSP.sampleRate
                while frame < frames {
                    phase += step * (1 + Fan.speedDrift * speed.next(&random))
                    if phase >= 1 { phase -= 1 }
                    let angle = 2 * Float.pi * phase
                    let blade = (sinf(angle) + Fan.harmonic * sinf(2 * angle + 0.6)) * Fan.shapeScale
                    let pulse = Fan.bladeDepth * (0.8 + 0.2 * depth.next(&random)) * blade
                    let motion = (1 + pulse) * (1 + Fan.swell * swell.next(&random)) * gain
                    out0[frame] = finish(left.next(.fan) * motion)
                    out1[frame] = finish(right.next(.fan) * motion)
                    frame += 1
                }
            } else if color == .hairDryer {
                while frame < frames {
                    let motion = (1 + HairDryer.swell * swell.next(&random)) * gain
                    out0[frame] = finish(left.next(.hairDryer) * motion)
                    out1[frame] = finish(right.next(.hairDryer) * motion)
                    frame += 1
                }
            } else {
                while frame < frames {
                    out0[frame] = finish(left.next(color) * gain)
                    out1[frame] = finish(right.next(color) * gain)
                    frame += 1
                }
            }
        }

        @inline(__always) private func finish(_ x: Float) -> Float { guarded ? airSafety(x) : x }
    }

    // MARK: Level

    /// Each colour's gain, measured once per process from a fixed seed so every instance plays
    /// at the same level: the gain that gives it the K-weighted loudness Pink has at
    /// `targetRMS`. Measuring here keeps the render thread free of it.
    private static func gain(for color: Color) -> Float {
        switch color {
        case .white: return whiteGain
        case .pink: return pinkGain
        case .brown: return brownGain
        case .fan: return fanGain
        case .hairDryer: return hairDryerGain
        }
    }

    private static let pinkPower = measure(.pink)
    /// Pink's K-weighted power once it is scaled to `targetRMS`: the loudness every colour meets.
    private static let referencePower = pinkPower.weighted * Double(targetRMS * targetRMS) / pinkPower.raw
    private static let pinkGain = Float((Double(targetRMS * targetRMS) / pinkPower.raw).squareRoot())
    private static let whiteGain = matched(.white)
    private static let brownGain = matched(.brown)
    private static let fanGain = matched(.fan)
    private static let hairDryerGain = matched(.hairDryer)

    private static func matched(_ color: Color) -> Float {
        Float((referencePower / measure(color).weighted).squareRoot())
    }

    /// Mean raw and K-weighted power of both sides at unit gain over eight seconds, after half
    /// a second for the filters to settle. Eight seconds holds the brown's bass and a few of
    /// the fan's swells, so the estimate is steady to a fraction of a decibel.
    private static func measure(_ color: Color) -> (raw: Double, weighted: Double) {
        var core = Core(color: color, seed: 0x2545_F491, gain: 1, guarded: false)
        let block = 512, settle = 24_000, count = 384_000
        let left = UnsafeMutablePointer<Float>.allocate(capacity: block)
        let right = UnsafeMutablePointer<Float>.allocate(capacity: block)
        defer { left.deallocate(); right.deallocate() }
        var shelfL = kShelf(), shelfR = kShelf(), highL = kHighPass(), highR = kHighPass()
        var raw = 0.0, weighted = 0.0
        var done = 0, measured = 0
        while done < settle + count {
            core.render(left: left, right: right, frames: block)
            var i = 0
            while i < block {
                let l = highL.process(shelfL.process(left[i])), r = highR.process(shelfR.process(right[i]))
                if done + i >= settle {
                    raw += Double(left[i] * left[i] + right[i] * right[i])
                    weighted += Double(l * l + r * r)
                    measured += 1
                }
                i += 1
            }
            done += block
        }
        return (raw / Double(2 * measured), weighted / Double(2 * measured))
    }

    /// BS.1770's two K-weighting stages, with the standard's published 48 kHz coefficients (the
    /// rate every noise renders at): a +4 dB shelf for the head above about 1.5 kHz and a
    /// high-pass at 38 Hz for how little the lowest bass adds to loudness.
    private static func kShelf() -> SoundMachineBiquad {
        SoundMachineBiquad(b0: 1.53512485958697, b1: -2.69169618940638, b2: 1.19839281085285,
                           a1: -1.69065929318241, a2: 0.73248077421585)
    }

    private static func kHighPass() -> SoundMachineBiquad {
        SoundMachineBiquad(b0: 1, b1: -2, b2: 1, a1: -1.99004745483398, a2: 0.99007225036621)
    }
}
#endif
