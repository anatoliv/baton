#if !os(watchOS)
import Foundation

// The Sound Machine's fire and wind, modelled rather than recorded because the
// recorded library's licence excludes this use. Both follow Andy Farnell, *Designing Sound*
// (MIT Press), the fire and wind chapters: a sound is taken apart into the physical processes
// that make it, and each is built from noise, filters and slow random control signals. Nothing
// loops: every layer is generated live from a seed, so a night of it never repeats.
//
// Both are for falling asleep to, which sets the limits: nothing more than a few dB above the
// bed, a soft top end (little above 7 kHz), and stereo made from partly shared noise rather
// than delays, so it is wide on headphones and loses nothing summed to one speaker.

/// A wood fire in a hearth, a few logs well alight, heard across a quiet room.
///
/// Five layers. The flame bed is the soft lapping of burning gas: noise between 90 and 420 Hz
/// whose level flutters a few times a second, as flames do, and breathes slowly. Over it a low
/// hiss of gas and steam leaving the wood, 2.2 to 7 kHz, swelling and fading. The crackles are
/// sap pockets and fibres splitting: each a click a fraction of a millisecond long through a
/// randomly tuned band-pass between 1.3 and 7.5 kHz, arriving in little bursts of two to six
/// from one spot on a log, at a rate that drifts between about 3 and 20 a second. Pops are the
/// larger pockets, a few a minute: lower, a little longer, with a small resonance. Once every
/// minute or two the fire settles: a soft thump and a short shower of small, duller crackles as
/// embers shift. Everything but the bed also reaches a small room (an eight line feedback delay
/// network, 0.45 s), heard quietly. A crackle's peak is held to about 11 dB over the bed.
final class FireplaceGenerator: SoundMachineGenerator, @unchecked Sendable {
    private var core: Core

    init(seed: UInt32) { core = Core(seed: seed) }

    deinit { core.free() }

    func render(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int) {
        core.render(left: left, right: right, frames: frames)
    }

    /// The level of each part, against the flame bed at unit RMS. Then one gain, measured over
    /// many seeds and minutes, brings the whole fire to `NoiseSource.targetRMS`.
    private enum Mix {
        static let hiss: Float = 0.07
        /// The largest crackle's peak. A crackle is under a millisecond long, so this sits only
        /// a few dB above the bed in loudness; the ear hears a snap, not a jump.
        static let crackle: Float = 9
        static let pop: Float = 1.6
        static let settleGrain: Float = 1.1
        static let thump: Float = 1.2
        static let room: Float = 0.32
        static let output: Float = 0.139
    }

    /// One crackle, pop, ember or thump: decaying noise through a band-pass, placed in the
    /// stereo field. The pool is made in `init`; a voice is free when `life` is 0.
    private struct Grain {
        var life = 0
        var envelope: Float = 0
        var decay: Float = 0
        var filter = SoundMachineBiquad()
        var left: Float = 0
        var right: Float = 0
    }

    private struct Core {
        static let grainCount = 32
        var random: SoundMachineRandom

        // The flame bed, per channel, its flutter (shared and own) and slow breath.
        var bedHighL: SoundMachineBiquad, bedHighR: SoundMachineBiquad
        var bedLowL: SoundMachineBiquad, bedLowR: SoundMachineBiquad
        var flutter: AirDrift, flutterL: AirDrift, flutterR: AirDrift
        var breath: AirDrift
        // The hiss, from its own noise: drawn from the bed's, the two filters' skirts cancel
        // where they cross and leave a notch near 3 kHz.
        var hissHighL: SoundMachineBiquad, hissHighR: SoundMachineBiquad
        var hissLowL: SoundMachineBiquad, hissLowR: SoundMachineBiquad
        var hissSwell: AirDrift, hissSlow: AirDrift

        let grains: UnsafeMutablePointer<Grain>
        // Crackle bursts: the rate's drift, the wait for the next burst, and the burst under way.
        var rateDrift: AirDrift
        var untilBurst = 0
        var burstLeft = 0, untilCrackle = 0
        var burstPan: Float = 0, burstFrequency: Float = 3_000, burstLevel: Float = 1
        var untilPop = 0
        var untilSettle = 0
        var settleLeft = 0, untilEmber = 0, settlePan: Float = 0

        var room: AirRoom
        // A gentle top on the grains: a real snap is broadband, but not to 20 kHz at night.
        var grainTopL: SoundMachineBiquad, grainTopR: SoundMachineBiquad

        init(seed: UInt32) {
            var random = SoundMachineRandom(seed: seed)
            // Warm the generator: neighbouring seeds start far apart after a few steps.
            for _ in 0 ..< 8 { _ = random.bipolar() }
            bedHighL = SoundMachineBiquad(.highPass, frequency: 90, q: 0.707); bedHighR = bedHighL
            bedLowL = SoundMachineBiquad(.lowPass, frequency: 420, q: 0.6); bedLowR = bedLowL
            hissHighL = SoundMachineBiquad(.highPass, frequency: 2_200, q: 0.707); hissHighR = hissHighL
            hissLowL = SoundMachineBiquad(.lowPass, frequency: 7_000, q: 0.707); hissLowR = hissLowL
            // Flames flicker at a few hertz: a new level every 50 to 180 ms, smoothed.
            flutter = AirDrift(hold: 0.05 ... 0.18, time: 0.035, random: &random)
            flutterL = AirDrift(hold: 0.05 ... 0.18, time: 0.035, random: &random)
            flutterR = AirDrift(hold: 0.05 ... 0.18, time: 0.035, random: &random)
            breath = AirDrift(hold: 2 ... 7, time: 1.2, random: &random)
            hissSwell = AirDrift(hold: 0.15 ... 0.6, time: 0.12, random: &random)
            hissSlow = AirDrift(hold: 3 ... 9, time: 2, random: &random)
            rateDrift = AirDrift(hold: 3 ... 10, time: 2, random: &random)
            grains = .allocate(capacity: Self.grainCount)
            grains.initialize(repeating: Grain(), count: Self.grainCount)
            room = AirRoom(reverbTime: 0.45, damping: 5_000)
            grainTopL = SoundMachineBiquad(.lowPass, frequency: 9_000, q: 0.707); grainTopR = grainTopL
            untilBurst = Int(random.uniform(0.05 ... 0.4) * SoundMachineDSP.sampleRate)
            self.random = random
            untilPop = waitSamples(mean: 18, minimum: 3)
            untilSettle = waitSamples(mean: 80, minimum: 30)
        }

        func free() {
            grains.deinitialize(count: Self.grainCount)
            grains.deallocate()
            room.free()
        }

        /// The grains' ceiling, in bed RMS: a crackle's random peak can land well above the one
        /// asked for, so above 2.4 (8 dB over the bed) it rounds smoothly toward 3.6 (11 dB).
        /// Recorded snaps can stand 20 dB clear; for sleep they stop here, still crisp.
        static func round(_ x: Float) -> Float {
            let a = abs(x)
            guard a > 2.4 else { return x }
            let bent = 2.4 + 1.2 * tanhf((a - 2.4) / 1.2)
            return x < 0 ? -bent : bent
        }

        /// An exponential wait (a Poisson process) of `mean` seconds, never under `minimum`.
        mutating func waitSamples(mean: Float, minimum: Float) -> Int {
            let u = max(random.unit(), 1e-6)
            return Int((minimum + (mean - minimum) * -logf(u)) * SoundMachineDSP.sampleRate)
        }

        /// Crackles per second now: 3 to 20, drifting over tens of seconds.
        mutating func crackleRate() -> Float {
            let u = min(max(0.6 + 1.1 * rateDrift.value, 0), 1)
            return 3 * powf(20 / 3, u)
        }

        /// Starts a grain on a free voice, if there is one: a burst of `burst` seconds of noise
        /// through a band-pass at `frequency`, whose peak comes out near `peak`.
        mutating func strike(frequency: Float, q: Float, burst: Float, peak: Float, pan: Float) {
            var index = 0
            while index < Self.grainCount, grains[index].life > 0 { index += 1 }
            guard index < Self.grainCount else { return }
            let fs = SoundMachineDSP.sampleRate
            let f = min(max(frequency, 60), 9_000)
            let bandwidth = f / q
            // The band-pass rings for `ring` samples (its time constant), and its impulse
            // response peaks near 2πB/fs. A burst much shorter than the ring adds up as √n;
            // a longer one is just filtered noise. That sets the drive for the wanted peak.
            let ring = fs / (Float.pi * bandwidth)
            let tau = max(burst * fs, 1)
            let effective = min(tau / 2, ring / 4)
            let drive = peak * 1.73 / (2 * Float.pi * bandwidth / fs * effective.squareRoot() * 1.4)
            let angle = (min(max(pan, -1), 1) + 1) * Float.pi / 4
            grains[index] = Grain(
                life: min(Int(tau * 6 + ring * 7) + 1, 9_600),
                envelope: drive,
                decay: expf(-1 / tau),
                filter: SoundMachineBiquad(.bandPass, frequency: f, q: q),
                left: cosf(angle),
                right: sinf(angle)
            )
        }

        /// One crackle of the burst under way: near the burst's spot and pitch, its own size.
        mutating func crackle() {
            let frequency = burstFrequency * random.uniform(0.72 ... 1.38)
            // Most are a fraction of a millisecond; one in eight is a fatter snap.
            let burst = random.chance(0.125) ? random.uniform(0.0008 ... 0.0018) : random.uniform(0.00008 ... 0.0005)
            let level = burstLevel * powf(10, random.uniform(-6 ... 0) / 20)
            strike(frequency: min(max(frequency, 1_300), 7_500), q: random.uniform(1 ... 3.5), burst: burst,
                   peak: Mix.crackle * level, pan: burstPan + random.uniform(-0.15 ... 0.15))
        }

        mutating func startBurst(size: Int, pan: Float) {
            burstLeft = size
            untilCrackle = 0
            burstPan = pan
            // Log-uniform 1.5 to 6 kHz: small splits are high, larger ones lower.
            burstFrequency = 1_500 * powf(4, random.unit())
            burstLevel = powf(10, random.uniform(-8 ... 0) / 20)
        }

        mutating func render(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int) {
            let fs = SoundMachineDSP.sampleRate
            // `while`, not `for ... in 0 ..< n`: an unoptimised build allocates for every pass
            // of a range loop, and this is the render thread.
            var frame = 0
            while frame < frames {
                defer { frame += 1 }
                // Events, sample-accurate.
                untilBurst -= 1
                if untilBurst <= 0 {
                    // Bursts of 2 to 6 (now and then a lone one); the wait keeps the crackle
                    // rate, not the burst rate, where the drift puts it.
                    let size = random.chance(0.12) ? 1 : 2 + Int(random.unit() * 4.999)
                    startBurst(size: size, pan: random.uniform(-0.7 ... 0.7))
                    let u = max(random.unit(), 1e-6)
                    untilBurst = max(Int(-logf(u) * 3.7 / crackleRate() * fs), 480)
                }
                if burstLeft > 0 {
                    untilCrackle -= 1
                    if untilCrackle <= 0 {
                        crackle()
                        burstLeft -= 1
                        let u = max(random.unit(), 1e-6)
                        untilCrackle = Int((0.0015 - 0.03 * logf(u)) * fs)
                    }
                }
                untilPop -= 1
                if untilPop <= 0 {
                    let pan = random.uniform(-0.6 ... 0.6)
                    strike(frequency: 220 * powf(3.6, random.unit()), q: random.uniform(4 ... 8),
                           burst: random.uniform(0.0015 ... 0.0035),
                           peak: Mix.pop * powf(10, random.uniform(-6 ... 0) / 20), pan: pan)
                    // A pop splits the wood around it, so it usually brings a few crackles.
                    if random.chance(0.6) { startBurst(size: 1 + Int(random.unit() * 2.999), pan: pan) }
                    untilPop = waitSamples(mean: 18, minimum: 3)
                }
                untilSettle -= 1
                if untilSettle <= 0 {
                    settlePan = random.uniform(-0.5 ... 0.5)
                    strike(frequency: random.uniform(90 ... 150), q: 1.5, burst: 0.006,
                           peak: Mix.thump * random.uniform(0.6 ... 1), pan: settlePan)
                    settleLeft = 12 + Int(random.unit() * 18)
                    untilEmber = Int(0.02 * fs)
                    untilSettle = waitSamples(mean: 80, minimum: 30)
                }
                if settleLeft > 0 {
                    untilEmber -= 1
                    if untilEmber <= 0 {
                        strike(frequency: 700 * powf(3.5, random.unit()), q: random.uniform(1.5 ... 4),
                               burst: random.uniform(0.0001 ... 0.0004),
                               peak: Mix.settleGrain * powf(10, random.uniform(-10 ... 0) / 20),
                               pan: settlePan + random.uniform(-0.25 ... 0.25))
                        settleLeft -= 1
                        untilEmber = Int(random.uniform(0.01 ... 0.07) * fs)
                    }
                }

                // Control signals.
                let shared = flutter.next(&random)
                let fl = flutterL.next(&random), fr = flutterR.next(&random)
                let swell = 1 + 0.22 * breath.next(&random)
                _ = rateDrift.next(&random)
                let h = hissSwell.next(&random)
                let hiss = Mix.hiss * (0.55 + 1.5 * h * h) * (1 + 0.3 * hissSlow.next(&random))

                // Noise: a shared part and one per side, about half correlated, unit variance.
                let c = random.bipolar(), nl = random.bipolar(), nr = random.bipolar()
                let wl = 1.2 * c + 1.25 * nl, wr = 1.2 * c + 1.25 * nr

                let hc = random.bipolar(), hl = random.bipolar(), hr = random.bipolar()
                let sl = 1.2 * hc + 1.25 * hl, sr = 1.2 * hc + 1.25 * hr

                // The flame bed and the hiss, each scaled to about unit RMS by its noise
                // bandwidth; `Mix.output`, measured, takes up what that leaves.
                let lapL = min(max(0.15, 1 + 0.55 * (0.7 * shared + 0.45 * fl)), 1.6) * swell
                let lapR = min(max(0.15, 1 + 0.55 * (0.7 * shared + 0.45 * fr)), 1.6) * swell
                var l = bedLowL.process(bedHighL.process(wl)) * 6.1 * lapL
                var r = bedLowR.process(bedHighR.process(wr)) * 6.1 * lapR
                l += hissLowL.process(hissHighL.process(sl)) * 1.62 * hiss
                r += hissLowR.process(hissHighR.process(sr)) * 1.62 * hiss

                // The grains.
                var gl: Float = 0, gr: Float = 0
                var i = 0
                while i < Self.grainCount {
                    if grains[i].life > 0 {
                        let x = random.bipolar() * grains[i].envelope
                        grains[i].envelope *= grains[i].decay
                        let y = grains[i].filter.process(x)
                        gl += y * grains[i].left
                        gr += y * grains[i].right
                        grains[i].life -= 1
                    }
                    i += 1
                }
                gl = Self.round(grainTopL.process(gl))
                gr = Self.round(grainTopR.process(gr))
                let (rl, rr) = room.process(0.5 * (gl + gr) + 0.04 * (l + r))
                l += gl + Mix.room * rl
                r += gr + Mix.room * rr
                left[frame] = airSafety(l * Mix.output)
                right[frame] = airSafety(r * Mix.output)
            }
        }
    }
}

/// Wind heard indoors around a house: steady, calm enough to sleep to, with gusts.
///
/// Wind speed drives everything, as it does in air (Farnell's wind chapter). It is a slow
/// baseline that wanders over tens of seconds, plus gusts every 3 to 25 seconds (9 on average)
/// that rise over one to four seconds and die over three to eight, plus turbulence under a
/// second. Each side has its own: a gust reaches one side up to half a second before the
/// other, a little stronger or weaker, and the turbulence is separate. Speed sets two bands of
/// noise, the body (200 to 560 Hz) and the rush (650 to 1,750 Hz), both rising in pitch and
/// level as it blows harder; the rush, brighter, mostly arrives with the gusts. Under them a
/// low rumble of the house itself, below 150 Hz. A slow leveller holds each minute to the same
/// loudness while letting the gusts through. Above, three whistles from gaps and edges: narrow
/// resonances (Q 30) that fade in only when the wind is up, sit far below the rest, and glide
/// all the time, both on their own and with speed (an edge tone's pitch follows the air's
/// speed), so none is a clear note for long. Everything ends in a gentle low-pass at 3.2 kHz:
/// walls and glass take the top off wind.
final class WindGenerator: SoundMachineGenerator, @unchecked Sendable {
    private var core: Core

    init(seed: UInt32) { core = Core(seed: seed) }

    func render(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int) {
        core.render(left: left, right: right, frames: frames)
    }

    private enum Mix {
        static let body: Float = 1
        static let rush: Float = 0.5
        static let rumble: Float = 0.3
        static let whistle: Float = 0.3
        /// The levels' power at a typical speed, which the leveller holds a minute to.
        static let reference: Float = 0.76
        static let output: Float = 0.1334
    }

    /// Controls move every `step` samples (1.5 kHz); gains are ramped across each step, and the
    /// filters move so little in 0.7 ms that changing their coefficients makes no zipper.
    private static let step = 32

    /// One gust: a raised-cosine rise then fall, on each side with its own delay and size.
    private struct Gust {
        var age: Float = 0
        var rise: Float = 0
        var fall: Float = 0
        var size: Float = 0
        var delayL: Float = 0, delayR: Float = 0
        var sizeL: Float = 0, sizeR: Float = 0

        var active: Bool { size > 0 }

        func value(at t: Float) -> Float {
            if t <= 0 { return 0 }
            if t < rise { return 0.5 - 0.5 * cosf(Float.pi * t / rise) }
            if t < rise + fall { return 0.5 + 0.5 * cosf(Float.pi * (t - rise) / fall) }
            return 0
        }
    }

    /// A whistle at a gap: rests, then sings for a while when the wind is up, gliding.
    private struct Whistle {
        var filter = SoundMachineBiquad()
        var low: Float, high: Float
        var glide: AirDrift
        var gain: SoundMachineSmoother
        var target: Float = 0
        var countdown: Float
        var singing = false
        var left: Float = 0.7, right: Float = 0.7
        // Its gain now, ramped sample by sample across the step.
        var level: Float = 0, step: Float = 0

        /// One sample of this whistle from `noise`.
        mutating func next(_ noise: Float) -> Float {
            level += step
            return filter.process(noise) * level
        }

        mutating func ramp(to target: Float, over n: Float, first: Bool) {
            if first { level = target }
            step = (target - level) / n
        }
    }

    private struct Core {
        var random: SoundMachineRandom
        var baseline: AirDrift
        var turbulenceL: AirDrift, turbulenceR: AirDrift
        var flutterL: AirDrift, flutterR: AirDrift
        var gust0 = Gust(), gust1 = Gust(), gust2 = Gust(), gust3 = Gust()
        var untilGust: Float
        var whistle0: Whistle, whistle1: Whistle, whistle2: Whistle

        var bodyL = SoundMachineBiquad(), bodyR = SoundMachineBiquad()
        var rushL = SoundMachineBiquad(), rushR = SoundMachineBiquad()
        var rumbleL: SoundMachineBiquad, rumbleR: SoundMachineBiquad
        var indoorL: SoundMachineBiquad, indoorR: SoundMachineBiquad
        var floorL: SoundMachineBiquad, floorR: SoundMachineBiquad

        // Gains at the start of this step, and their per-sample increments across it.
        var bodyGainL: Float = 0, bodyGainR: Float = 0, rushGainL: Float = 0, rushGainR: Float = 0
        var bodyStepL: Float = 0, bodyStepR: Float = 0, rushStepL: Float = 0, rushStepR: Float = 0
        var rumbleGain: Float = 0, rumbleStep: Float = 0
        var countdown = 0
        var leveller = SoundMachineSmoother(value: Mix.reference, time: 20 / Float(WindGenerator.step))

        init(seed: UInt32) {
            var random = SoundMachineRandom(seed: seed)
            for _ in 0 ..< 8 { _ = random.bipolar() }
            let step = WindGenerator.step
            baseline = AirDrift(hold: 12 ... 35, time: 6, step: step, random: &random)
            turbulenceL = AirDrift(hold: 0.3 ... 1.4, time: 0.25, step: step, random: &random)
            turbulenceR = AirDrift(hold: 0.3 ... 1.4, time: 0.25, step: step, random: &random)
            flutterL = AirDrift(hold: 0.05 ... 0.15, time: 0.03, step: step, random: &random)
            flutterR = AirDrift(hold: 0.05 ... 0.15, time: 0.03, step: step, random: &random)
            func whistle(_ low: Float, _ high: Float, _ random: inout SoundMachineRandom) -> Whistle {
                Whistle(low: low, high: high, glide: AirDrift(hold: 1.5 ... 5, time: 1.2, step: step, random: &random),
                        gain: SoundMachineSmoother(time: 2.5 / Float(step)),
                        countdown: random.uniform(3 ... 25))
            }
            whistle0 = whistle(280, 520, &random)
            whistle1 = whistle(480, 900, &random)
            whistle2 = whistle(800, 1_500, &random)
            rumbleL = SoundMachineBiquad(.lowPass, frequency: 150, q: 0.6); rumbleR = rumbleL
            indoorL = SoundMachineBiquad(.lowPass, frequency: 3_200, q: 0.6); indoorR = indoorL
            floorL = SoundMachineBiquad(.highPass, frequency: 28, q: 0.707); floorR = floorL
            untilGust = random.uniform(1 ... 6)
            self.random = random
            // Start already blowing: the first step's gains ramp from where it would be.
            control(first: true)
        }

        mutating func startGust() {
            let size = random.uniform(0.15 ... 0.42)
            var gust = Gust(age: 0, rise: random.uniform(1.2 ... 4), fall: random.uniform(3 ... 8), size: size)
            // It reaches one side first and is a little different there.
            let lag = random.uniform(0 ... 0.5)
            if random.chance(0.5) { gust.delayR = lag } else { gust.delayL = lag }
            gust.sizeL = size * random.uniform(0.8 ... 1.2)
            gust.sizeR = size * random.uniform(0.8 ... 1.2)
            if !gust0.active { gust0 = gust } else if !gust1.active { gust1 = gust }
            else if !gust2.active { gust2 = gust } else if !gust3.active { gust3 = gust }
        }

        static func advance(_ gust: inout Gust, by dt: Float) -> (Float, Float) {
            guard gust.active else { return (0, 0) }
            gust.age += dt
            let l = gust.sizeL * gust.value(at: gust.age - gust.delayL)
            let r = gust.sizeR * gust.value(at: gust.age - gust.delayR)
            if gust.age > gust.rise + gust.fall + max(gust.delayL, gust.delayR) { gust.size = 0 }
            return (l, r)
        }

        /// Moves a whistle on by one step at wind speed `speed`; returns its gain.
        static func advance(_ w: inout Whistle, speed: Float, dt: Float, random: inout SoundMachineRandom) -> Float {
            w.countdown -= dt
            if w.countdown <= 0 {
                w.singing.toggle()
                if w.singing {
                    // A new gap somewhere: a new place in the stereo field, a new strength.
                    let angle = (random.uniform(-0.6 ... 0.6) + 1) * Float.pi / 4
                    w.left = cosf(angle); w.right = sinf(angle)
                    w.target = random.uniform(0.5 ... 1)
                    w.countdown = random.uniform(4 ... 12)
                } else {
                    w.target = 0
                    w.countdown = random.uniform(10 ... 40)
                }
            }
            // It sounds only while the wind is up, and fades with it.
            let up = min(max((speed - 0.62) * 2.5, 0), 1)
            let gain = w.gain.next(toward: w.singing ? w.target * up : 0)
            let g = w.glide.next(&random)
            let pitch = w.low * powf(w.high / w.low, 0.5 + 0.5 * g) * (0.8 + 0.4 * speed)
            w.filter.set(.bandPass, frequency: pitch, q: 30)
            // A band of constant Q holds more noise power the higher it sits: even them out.
            return gain * (600 / pitch).squareRoot()
        }

        /// Once a step: wind speed on each side, then the filters and the gains' ramps.
        mutating func control(first: Bool = false) {
            let dt = Float(WindGenerator.step) / SoundMachineDSP.sampleRate
            untilGust -= dt
            if untilGust <= 0 {
                startGust()
                untilGust = 3 + min(6 * -logf(max(random.unit(), 1e-6)), 22)
            }
            let base = 0.6 + 0.09 * baseline.next(&random)
            let (a0, b0) = Self.advance(&gust0, by: dt), (a1, b1) = Self.advance(&gust1, by: dt)
            let (a2, b2) = Self.advance(&gust2, by: dt), (a3, b3) = Self.advance(&gust3, by: dt)
            var sl = base + a0 + a1 + a2 + a3, sr = base + b0 + b1 + b2 + b3
            sl *= 1 + 0.16 * turbulenceL.next(&random) + 0.03 * flutterL.next(&random)
            sr *= 1 + 0.16 * turbulenceR.next(&random) + 0.03 * flutterR.next(&random)
            sl = min(max(sl, 0.35), 1.3)
            sr = min(max(sr, 0.35), 1.3)

            let bodyL = 200 + 380 * (sl - 0.35), bodyR = 200 + 380 * (sr - 0.35)
            let rushL = 650 + 1_150 * (sl - 0.35), rushR = 650 + 1_150 * (sr - 0.35)
            self.bodyL.set(.bandPass, frequency: bodyL, q: 1.1)
            self.bodyR.set(.bandPass, frequency: bodyR, q: 1.1)
            self.rushL.set(.bandPass, frequency: rushL, q: 1.3)
            self.rushR.set(.bandPass, frequency: rushR, q: 1.3)
            // Each band normalised to unit RMS (its noise bandwidth is πB/fs of the whole), then
            // its level from speed. The rush is brighter and comes mostly with the gusts.
            let fs = SoundMachineDSP.sampleRate
            let bodyNorm = 1 / (Float.pi * 400 / 1.1 / fs).squareRoot()
            let rushNorm = 1 / (Float.pi * 1_100 / 1.3 / fs).squareRoot()
            let ebL = Mix.body * powf(sl, 1.0) * (400 / bodyL).squareRoot()
            let ebR = Mix.body * powf(sr, 1.0) * (400 / bodyR).squareRoot()
            let erL = Mix.rush * powf(sl, 2.0) * (1_100 / rushL).squareRoot()
            let erR = Mix.rush * powf(sr, 2.0) * (1_100 / rushR).squareRoot()
            let em = Mix.rumble * (0.75 + 0.18 * baseline.value)
            // Wind does blow harder for whole minutes, but a night's sound should not. The power
            // these levels will make is known exactly, with no noise in it, so follow its
            // half-minute average and lean against it: gusts, seconds long, pass almost whole;
            // a busy or calm minute comes back to the same loudness.
            let power = 0.5 * (ebL * ebL + erL * erL + ebR * ebR + erR * erR) + em * em
            let k = min(max((Mix.reference / leveller.next(toward: power)).squareRoot(), 0.6), 1.6)
            let tbL = k * bodyNorm * ebL, tbR = k * bodyNorm * ebR
            let trL = k * rushNorm * erL, trR = k * rushNorm * erR
            let rumbleNorm = 1 / (Float.pi * 150 / fs).squareRoot()
            let tm = k * rumbleNorm * em

            let speed = 0.5 * (sl + sr)
            // A narrow band holds little noise power: scale up by its bandwidth, then down.
            let whistleNorm = k * Mix.whistle / (Float.pi * 600 / 30 / fs).squareRoot()
            let g0 = whistleNorm * Self.advance(&whistle0, speed: speed, dt: dt, random: &random)
            let g1 = whistleNorm * Self.advance(&whistle1, speed: speed, dt: dt, random: &random)
            let g2 = whistleNorm * Self.advance(&whistle2, speed: speed, dt: dt, random: &random)

            let n = Float(WindGenerator.step)
            if first {
                bodyGainL = tbL; bodyGainR = tbR; rushGainL = trL; rushGainR = trR
                rumbleGain = tm
            }
            bodyStepL = (tbL - bodyGainL) / n; bodyStepR = (tbR - bodyGainR) / n
            rushStepL = (trL - rushGainL) / n; rushStepR = (trR - rushGainR) / n
            rumbleStep = (tm - rumbleGain) / n
            whistle0.ramp(to: g0, over: n, first: first)
            whistle1.ramp(to: g1, over: n, first: first)
            whistle2.ramp(to: g2, over: n, first: first)
        }

        mutating func render(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int) {
            var frame = 0 // `while`, for the reason in the fire's render
            while frame < frames {
                defer { frame += 1 }
                if countdown == 0 {
                    control()
                    countdown = WindGenerator.step
                }
                countdown -= 1
                bodyGainL += bodyStepL; bodyGainR += bodyStepR
                rushGainL += rushStepL; rushGainR += rushStepR
                rumbleGain += rumbleStep

                // Unit-variance noise, a shared part and one per side; the rumble, the house
                // itself, is mostly shared.
                let c = random.bipolar(), nl = random.bipolar(), nr = random.bipolar()
                let xl = 1.07 * c + 1.35 * nl, xr = 1.07 * c + 1.35 * nr
                var l = bodyL.process(xl) * bodyGainL + rushL.process(xl) * rushGainL
                var r = bodyR.process(xr) * bodyGainR + rushR.process(xr) * rushGainR
                l += rumbleL.process(1.6 * c + 0.6 * nl) * rumbleGain
                r += rumbleR.process(1.6 * c + 0.6 * nr) * rumbleGain
                // Each whistle is one source, panned: its own noise, the same in both ears.
                let w0 = whistle0.next(1.73 * c), w1 = whistle1.next(1.73 * nl), w2 = whistle2.next(1.73 * nr)
                l += w0 * whistle0.left + w1 * whistle1.left + w2 * whistle2.left
                r += w0 * whistle0.right + w1 * whistle1.right + w2 * whistle2.right
                l = floorL.process(indoorL.process(l))
                r = floorR.process(indoorR.process(r))
                left[frame] = airSafety(l * Mix.output)
                right[frame] = airSafety(r * Mix.output)
            }
        }
    }
}

/// A slow random control signal in about −1 ... 1: a new random target every `hold` seconds
/// (itself random), followed through two one-pole smoothers so it never has a corner. Called
/// once per sample, or once per `step` samples for a control-rate signal.
struct AirDrift: Sendable {
    private var first: SoundMachineSmoother
    private var second: SoundMachineSmoother
    private var target: Float
    private var countdown: Int
    private let shortest: Float, longest: Float

    var value: Float { second.value }

    init(hold: ClosedRange<Float>, time: Float, step: Int = 1, random: inout SoundMachineRandom) {
        let rate = SoundMachineDSP.sampleRate / Float(step)
        shortest = hold.lowerBound * rate
        longest = hold.upperBound * rate
        let start = random.bipolar()
        target = start
        first = SoundMachineSmoother(value: start, time: time / Float(step))
        second = SoundMachineSmoother(value: start, time: time / Float(step))
        countdown = Int(random.uniform(shortest ... longest))
    }

    mutating func next(_ random: inout SoundMachineRandom) -> Float {
        countdown -= 1
        if countdown <= 0 {
            target = random.bipolar()
            countdown = Int(random.uniform(shortest ... longest))
        }
        return second.next(toward: first.next(toward: target))
    }
}

/// A small room: an eight line feedback delay network (Jot), lines of 9 to 31 ms mixed through
/// a Hadamard matrix, each damped above `damping` Hz so the tail darkens as a room's does.
/// The buffer is made in `init`; `free()` releases it.
struct AirRoom {
    private static let lengths = [431, 557, 709, 857, 1_019, 1_171, 1_327, 1_493]
    private let buffer: UnsafeMutablePointer<Float>
    private let offsets: UnsafeMutablePointer<Int>
    private let positions: UnsafeMutablePointer<Int>
    private let gains: UnsafeMutablePointer<Float>
    private let lows: UnsafeMutablePointer<Float>
    private let damping: Float

    init(reverbTime: Float, damping frequency: Float) {
        let total = Self.lengths.reduce(0, +)
        buffer = .allocate(capacity: total)
        buffer.initialize(repeating: 0, count: total)
        offsets = .allocate(capacity: 9)
        positions = .allocate(capacity: 8)
        positions.initialize(repeating: 0, count: 8)
        gains = .allocate(capacity: 8)
        lows = .allocate(capacity: 8)
        lows.initialize(repeating: 0, count: 8)
        var offset = 0
        for (i, length) in Self.lengths.enumerated() {
            offsets[i] = offset
            offset += length
            // −60 dB after `reverbTime`, whatever the line's length.
            gains[i] = powf(10, -3 * Float(length) / (reverbTime * SoundMachineDSP.sampleRate))
        }
        offsets[8] = offset
        damping = 1 - expf(-2 * Float.pi * frequency / SoundMachineDSP.sampleRate)
    }

    func free() {
        buffer.deallocate(); offsets.deallocate(); positions.deallocate(); gains.deallocate(); lows.deallocate()
    }

    func process(_ x: Float) -> (Float, Float) {
        var v = (Float(0), Float(0), Float(0), Float(0), Float(0), Float(0), Float(0), Float(0))
        @inline(__always) func read(_ i: Int) -> Float {
            let y = buffer[offsets[i] + positions[i]]
            lows[i] += damping * (y - lows[i])
            return lows[i]
        }
        v = (read(0), read(1), read(2), read(3), read(4), read(5), read(6), read(7))
        // The fast Walsh–Hadamard transform, scaled to stay lossless (1/√8).
        var a0 = v.0 + v.1, a1 = v.0 - v.1, a2 = v.2 + v.3, a3 = v.2 - v.3
        var a4 = v.4 + v.5, a5 = v.4 - v.5, a6 = v.6 + v.7, a7 = v.6 - v.7
        let b0 = a0 + a2, b1 = a1 + a3, b2 = a0 - a2, b3 = a1 - a3
        let b4 = a4 + a6, b5 = a5 + a7, b6 = a4 - a6, b7 = a5 - a7
        let s: Float = 0.353_553_4
        a0 = (b0 + b4) * s; a1 = (b1 + b5) * s; a2 = (b2 + b6) * s; a3 = (b3 + b7) * s
        a4 = (b0 - b4) * s; a5 = (b1 - b5) * s; a6 = (b2 - b6) * s; a7 = (b3 - b7) * s
        let input = x * s
        @inline(__always) func write(_ i: Int, _ y: Float, _ sign: Float) {
            buffer[offsets[i] + positions[i]] = sign * input + gains[i] * y
            positions[i] += 1
            if offsets[i] + positions[i] == offsets[i + 1] { positions[i] = 0 }
        }
        write(0, a0, 1); write(1, a1, -1); write(2, a2, 1); write(3, a3, -1)
        write(4, a4, 1); write(5, a5, 1); write(6, a6, -1); write(7, a7, -1)
        return (v.0 - v.2 + v.4 - v.6, v.1 + v.3 - v.5 - v.7)
    }
}

/// A last guard, not a limiter: below 0.75 nothing changes, and above it the sample bends
/// smoothly toward 0.9. The modelled sounds are made never to reach it; the deep Brown, whose
/// slow swings are Gaussian, touches it by a hair about once in two minutes.
@inline(__always) func airSafety(_ x: Float) -> Float {
    let a = abs(x)
    guard a > 0.75 else { return x }
    let bent = 0.75 + 0.15 * tanhf((a - 0.75) / 0.15)
    return x < 0 ? -bent : bent
}
#endif
