#if !os(watchOS)
import Foundation

// Rain, Stream and Ocean: water modelled live rather than played from a
// recording, so nothing ever repeats. Each is built from what makes the real sound: rain is
// thousands of drops landing, a brook is air bubbles ringing as they rise, the sea is waves
// arriving every ten seconds or so over a distant surf. Each renders stereo at 48 kHz to about
// NoiseSource.targetRMS (−20 dBFS) and stays well under full scale. Every event is shaped in
// and out, so nothing clicks, and kept within a few dB of the bed under it, so nothing startles
// someone falling asleep. Voices and delay lines are allocated in `init`; `render` does
// arithmetic only, in every build: each generator keeps its state in a struct core reached
// through one access per call, voices and waves live in pointer storage, and the render paths
// loop with `while`, because an unoptimised build allocates for every pass of a range loop and
// every in-place change through an array subscript.

// MARK: Shared parts

/// A constant-power pan, −1 left to 1 right. The two gains' squares sum to one, so an event
/// is as loud in the mono sum wherever it sits, and nothing is delayed, so nothing combs.
private struct WaterPan {
    var left: Float, right: Float

    init(_ position: Float) {
        let angle = (min(max(position, -1), 1) + 1) * Float.pi / 4
        left = cosf(angle)
        right = sinf(angle)
    }
}

/// A level that wanders: a new random target in `range` every `hold` seconds, glided to, so
/// the sound breathes without a period anyone could learn.
private struct WaterDrift {
    private let range: ClosedRange<Float>
    private let hold: ClosedRange<Float>
    private var smoother: SoundMachineSmoother
    private var target: Float
    private var remaining = 0

    init(range: ClosedRange<Float>, hold: ClosedRange<Float>, glide: Float, random: inout SoundMachineRandom) {
        self.range = range
        self.hold = hold
        target = random.uniform(range)
        smoother = SoundMachineSmoother(value: target, time: glide)
    }

    mutating func next(_ random: inout SoundMachineRandom) -> Float {
        remaining -= 1
        if remaining <= 0 {
            target = random.uniform(range)
            remaining = Int(random.uniform(hold) * SoundMachineDSP.sampleRate)
        }
        return smoother.next(toward: target)
    }
}

/// The rare sum of events that would pass 0.7 is bent smoothly toward 0.9 and never reaches
/// it. The models are levelled so this almost never acts; it is a guard, not a limiter.
@inline(__always)
private func waterSoftLimit(_ x: Float) -> Float {
    let magnitude = abs(x)
    guard magnitude > 0.7 else { return x }
    let bent = 0.7 + 0.2 * tanhf((magnitude - 0.7) / 0.2)
    return x < 0 ? -bent : bent
}

/// A fixed-size set of voices: claimed by `add`, released by swapping the last into the gap.
/// Allocated once, freed by its owner's `free`; a full pool drops the newest event rather than
/// allocating.
private struct WaterPool<Voice> {
    let voices: UnsafeMutablePointer<Voice>
    let capacity: Int
    var count = 0

    init(capacity: Int, empty: Voice) {
        self.capacity = capacity
        voices = .allocate(capacity: capacity)
        voices.initialize(repeating: empty, count: capacity)
    }

    func free() {
        voices.deinitialize(count: capacity)
        voices.deallocate()
    }

    @inline(__always) mutating func add(_ voice: Voice) {
        guard count < capacity else { return }
        voices[count] = voice
        count += 1
    }

    @inline(__always) mutating func remove(at index: Int) {
        count -= 1
        voices[index] = voices[count]
    }
}

/// One air bubble ringing as it rises (van den Doel, "Physically based models for liquid
/// sounds", ACM TAP 2005): a sine at the Minnaert frequency of its radius, about 3 kHz over
/// the radius in millimetres, decaying at d = 0.13/r + 0.0072·r^−1.5 per second (r in metres:
/// viscous and thermal loss), its pitch climbing as it nears the surface, f(t) = f0·(1 + ξ·d·t).
/// The sine is a rotating pair, retuned every 16 samples, so it costs a few multiplies.
private struct WaterBubble {
    private var c: Float = 0, s: Float = 0
    private var rotationCos: Float = 1, rotationSin: Float = 0
    private var decay: Float = 1
    private var omega: Float = 0, climb: Float = 0
    private var age = 0
    private(set) var remaining = 0
    /// Samples of silence before it rings: a drop's bubble forms just after the impact.
    private var delay = 0
    var pan = WaterPan(0)

    /// Bubbles below 0.35 mm would ring above 8.5 kHz: the fizz, not the ringing, of water.
    static func frequency(radius millimetres: Float) -> Float { 3_000 / millimetres }

    static func damping(radius millimetres: Float) -> Float {
        let r = millimetres * 0.001
        return 0.13 / r + 0.0072 * powf(r, -1.5)
    }

    init() {}

    init(radius millimetres: Float, amplitude: Float, pan position: Float, delay: Int = 0, rise: Float = 0.1) {
        let d = Self.damping(radius: millimetres)
        omega = 2 * Float.pi * Self.frequency(radius: millimetres) / SoundMachineDSP.sampleRate
        climb = rise * d / SoundMachineDSP.sampleRate
        decay = expf(-d / SoundMachineDSP.sampleRate)
        c = amplitude
        pan = WaterPan(position)
        self.delay = delay
        // Rung down to −60 dB, where stopping is inaudible.
        remaining = delay + Int(6.9 / d * SoundMachineDSP.sampleRate)
    }

    /// The next sample. The sine starts at zero phase, so the onset has no step.
    @inline(__always) mutating func next() -> Float {
        remaining -= 1
        if delay > 0 {
            delay -= 1
            return 0
        }
        if age & 15 == 0 {
            let w = min(omega * (1 + climb * Float(age)), 0.9 * Float.pi)
            rotationCos = cosf(w)
            rotationSin = sinf(w)
        }
        age += 1
        let nc = (c * rotationCos - s * rotationSin) * decay
        s = (c * rotationSin + s * rotationCos) * decay
        c = nc
        return s
    }
}

/// A small impact: a burst of noise, risen over a quarter of a millisecond and decaying in a
/// few, through a low-Q band-pass, so it is a soft tick with a colour rather than a click or a
/// ring. A drop on a leaf, on soil, on a stone.
private struct WaterImpact {
    private var filter = SoundMachineBiquad()
    private var envelope: Float = 0
    private var rise: Float = 0
    private var rising = 0
    private var decay: Float = 1
    private(set) var remaining = 0
    var pan = WaterPan(0)

    init() {}

    init(frequency: Float, q: Float, decayTime: Float, amplitude: Float, pan position: Float) {
        filter = SoundMachineBiquad(.bandPass, frequency: frequency, q: q)
        rising = 12
        rise = amplitude / Float(rising)
        decay = expf(-1 / (decayTime * SoundMachineDSP.sampleRate))
        pan = WaterPan(position)
        // Rise, then down to −70 dB, plus the filter's own tail.
        remaining = rising + Int(8 * decayTime * SoundMachineDSP.sampleRate) + 96
    }

    @inline(__always) mutating func next(noise: Float) -> Float {
        remaining -= 1
        if rising > 0 {
            rising -= 1
            envelope += rise
        } else {
            envelope *= decay
        }
        return filter.process(noise * envelope)
    }
}

/// The space a sound is heard in: eight delay lines of 10 to 35 ms feeding back through a
/// Hadamard matrix, each a little damped every pass (Jot's feedback delay network). Two
/// allpasses smear each input first, so a single drop blooms instead of fluttering. Even lines
/// feed the left output and odd the right, so the tail is wide and its mono sum stays smooth.
private struct WaterRoom {
    private static let lengths = [487, 613, 773, 911, 1069, 1229, 1427, 1663]
    private static let diffuserLengths = [142, 379, 107, 277]

    private let buffer: UnsafeMutablePointer<Float>
    private let start: UnsafeMutablePointer<Int>
    private let length: UnsafeMutablePointer<Int>
    private let cursor: UnsafeMutablePointer<Int>
    private let feedback: UnsafeMutablePointer<Float>
    private let dampState: UnsafeMutablePointer<Float>
    private let tap: UnsafeMutablePointer<Float>
    private let damping: Float

    private let diffuser: UnsafeMutablePointer<Float>
    private let diffuserStart: UnsafeMutablePointer<Int>
    private let diffuserLength: UnsafeMutablePointer<Int>
    private let diffuserCursor: UnsafeMutablePointer<Int>

    /// `decayTime` to −60 dB in seconds; `brightness` the loop's damping corner in hertz.
    init(decayTime: Float, brightness: Float) {
        let lengths = Self.lengths
        let totalLength = lengths.reduce(0, +)
        buffer = .allocate(capacity: totalLength)
        buffer.initialize(repeating: 0, count: totalLength)
        start = .allocate(capacity: 8)
        length = .allocate(capacity: 8)
        cursor = .allocate(capacity: 8)
        feedback = .allocate(capacity: 8)
        dampState = .allocate(capacity: 8)
        tap = .allocate(capacity: 8)
        var offset = 0
        for i in 0 ..< 8 {
            start[i] = offset
            length[i] = lengths[i]
            cursor[i] = 0
            offset += lengths[i]
            feedback[i] = powf(10, -3 * Float(lengths[i]) / (SoundMachineDSP.sampleRate * decayTime))
            dampState[i] = 0
            tap[i] = 0
        }
        damping = 1 - expf(-2 * Float.pi * brightness / SoundMachineDSP.sampleRate)

        let diffuserTotal = Self.diffuserLengths.reduce(0, +)
        diffuser = .allocate(capacity: diffuserTotal)
        diffuser.initialize(repeating: 0, count: diffuserTotal)
        diffuserStart = .allocate(capacity: 4)
        diffuserLength = .allocate(capacity: 4)
        diffuserCursor = .allocate(capacity: 4)
        offset = 0
        for i in 0 ..< 4 {
            diffuserStart[i] = offset
            diffuserLength[i] = Self.diffuserLengths[i]
            diffuserCursor[i] = 0
            offset += Self.diffuserLengths[i]
        }
    }

    /// Called once by the owner's `deinit`.
    func free() {
        buffer.deallocate()
        for pointer in [start, length, cursor, diffuserStart, diffuserLength, diffuserCursor] { pointer.deallocate() }
        for pointer in [feedback, dampState, tap] { pointer.deallocate() }
        diffuser.deallocate()
    }

    @inline(__always) private func diffuse(_ x: Float, _ index: Int) -> Float {
        let n = diffuserLength[index]
        let at = diffuserStart[index] + diffuserCursor[index]
        let delayed = diffuser[at]
        let y = delayed - 0.6 * x
        diffuser[at] = x + 0.6 * y
        diffuserCursor[index] = diffuserCursor[index] + 1 == n ? 0 : diffuserCursor[index] + 1
        return y
    }

    /// One frame in, one frame of the room's tail out (the dry sound is the caller's).
    @inline(__always) func process(left: Float, right: Float) -> (left: Float, right: Float) {
        let inLeft = diffuse(diffuse(left, 0), 1)
        let inRight = diffuse(diffuse(right, 2), 3)
        var i = 0
        while i < 8 {
            let x = buffer[start[i] + cursor[i]]
            dampState[i] += damping * (x - dampState[i])
            tap[i] = dampState[i] * feedback[i]
            i += 1
        }
        let outLeft = (tap[0] + tap[2] + tap[4] + tap[6]) * 0.5
        let outRight = (tap[1] + tap[3] + tap[5] + tap[7]) * 0.5
        // A fast Walsh–Hadamard transform, scaled by 1/√8: lossless mixing of all eight lines.
        var h = 1
        while h < 8 {
            var pair = 0
            while pair < 8 {
                var j = pair
                while j < pair + h {
                    let a = tap[j], b = tap[j + h]
                    tap[j] = a + b
                    tap[j + h] = a - b
                    j += 1
                }
                pair += 2 * h
            }
            h *= 2
        }
        let scale: Float = 0.353_553_4
        i = 0
        while i < 8 {
            buffer[start[i] + cursor[i]] = tap[i] * scale + (i & 1 == 0 ? inLeft : inRight)
            cursor[i] = cursor[i] + 1 == length[i] ? 0 : cursor[i] + 1
            i += 1
        }
        return (outLeft, outRight)
    }
}

// MARK: Rain

/// Steady, moderate rain on a garden, heard through an open window. Four parts:
/// - a wash: rain too far off to resolve into drops, filtered noise mostly between 500 Hz and
///   7 kHz, slowly breathing as the shower thickens and thins over tens of seconds;
/// - far drops: about 5,000 a second, most of them very faint, single ticks of random size,
///   colour and place: the crackle that tells rain from hiss;
/// - near drops: 30 or so a second, each a soft damped impact on a leaf or the ground, about
///   one in five landing in a puddle and leaving a small bubble ringing (van den Doel);
/// - the room behind the window, a short diffuse tail on the near drops.
/// The top is shelved down so hours of it never feel sharp.
final class RainGenerator: SoundMachineGenerator, @unchecked Sendable {
    private var core: Core

    init(seed: UInt32) { core = Core(seed: seed) }

    deinit { core.free() }

    func render(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int) {
        core.render(left: left, right: right, frames: frames)
    }

    private struct Core {
        /// Brings the whole to NoiseSource.targetRMS (measured over many seeds in the tests).
        static let outputGain: Float = 1.92

        var random: SoundMachineRandom
        var intensity: WaterDrift

        // The wash: a shared and a separate noise each side (about a third correlated),
        // high-passed twice at 400 Hz so there is no rumble, gently low-passed.
        var washHighL1 = SoundMachineBiquad(.highPass, frequency: 400, q: 0.54)
        var washHighL2 = SoundMachineBiquad(.highPass, frequency: 400, q: 1.31)
        var washLowL = SoundMachineBiquad(.lowPass, frequency: 6_500, q: 0.6)
        var washHighR1 = SoundMachineBiquad(.highPass, frequency: 400, q: 0.54)
        var washHighR2 = SoundMachineBiquad(.highPass, frequency: 400, q: 1.31)
        var washLowR = SoundMachineBiquad(.lowPass, frequency: 6_500, q: 0.6)

        // Far drops ring one of three colours: soil and grass, leaves, hard surfaces.
        var farL: (SoundMachineBiquad, SoundMachineBiquad, SoundMachineBiquad)
        var farR: (SoundMachineBiquad, SoundMachineBiquad, SoundMachineBiquad)

        var impacts = WaterPool(capacity: 64, empty: WaterImpact())
        var bubbles = WaterPool(capacity: 32, empty: WaterBubble())
        let room = WaterRoom(decayTime: 0.45, brightness: 5_000)

        // The whole: a safety high-pass and the soft top.
        var outHighL = SoundMachineBiquad(.highPass, frequency: 140, q: 0.7)
        var outHighR = SoundMachineBiquad(.highPass, frequency: 140, q: 0.7)
        var outShelfL = SoundMachineBiquad(.highShelf(gainDB: -6), frequency: 4_000, q: 0.7)
        var outShelfR = SoundMachineBiquad(.highShelf(gainDB: -6), frequency: 4_000, q: 0.7)

        init(seed: UInt32) {
            var random = SoundMachineRandom(seed: seed)
            intensity = WaterDrift(range: 0.82 ... 1.18, hold: 8 ... 25, glide: 6, random: &random)
            self.random = random
            func bands() -> (SoundMachineBiquad, SoundMachineBiquad, SoundMachineBiquad) {
                (SoundMachineBiquad(.bandPass, frequency: 1_100, q: 1.2),
                 SoundMachineBiquad(.bandPass, frequency: 2_600, q: 1.2),
                 SoundMachineBiquad(.bandPass, frequency: 5_200, q: 1.4))
            }
            farL = bands()
            farR = bands()
        }

        func free() {
            impacts.free()
            bubbles.free()
            room.free()
        }

        mutating func spawnNearDrop() {
            // Level in decibels, so most drops are quiet and a few are near, none startling.
            let amplitude = 0.35 * powf(10, random.uniform(-20 ... 0) / 20)
            let position = random.uniform(-0.85 ... 0.85)
            let frequency = 900 * powf(5.5, random.unit())
            impacts.add(WaterImpact(frequency: frequency, q: random.uniform(0.8 ... 2.2),
                                    decayTime: 0.001 * powf(5, random.unit()), amplitude: amplitude, pan: position))
            if random.chance(0.2) {
                // Into a puddle: a bubble of 0.8 to 2.5 mm (1.2 to 3.7 kHz) rings just after.
                let radius = 0.8 * powf(3.1, random.unit())
                bubbles.add(WaterBubble(radius: radius, amplitude: amplitude * random.uniform(0.25 ... 0.5),
                                        pan: position, delay: Int(random.uniform(0.001 ... 0.003) * SoundMachineDSP.sampleRate)))
            }
        }

        mutating func render(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int) {
            let rate = 1 / SoundMachineDSP.sampleRate
            var n = 0
            while n < frames {
                let level = intensity.next(&random)
                let density = level * level

                // The wash.
                let shared = random.bipolar()
                var washL = 0.6 * shared + 0.8 * random.bipolar()
                var washR = 0.6 * shared + 0.8 * random.bipolar()
                washL = washLowL.process(washHighL2.process(washHighL1.process(washL)))
                washR = washLowR.process(washHighR2.process(washHighR1.process(washR)))

                // Far drops: a Poisson stream, each a single tick into one colour, panned.
                var inL: (Float, Float, Float) = (0, 0, 0)
                var inR: (Float, Float, Float) = (0, 0, 0)
                if random.chance(5_000 * density * rate) {
                    let u = random.unit()
                    let size = 1.6 * u * u * (random.bipolar() < 0 ? -1 : 1)
                    let pan = WaterPan(random.bipolar())
                    let colour = random.unit()
                    if colour < 0.35 {
                        inL.0 = size * pan.left; inR.0 = size * pan.right
                    } else if colour < 0.75 {
                        inL.1 = size * pan.left; inR.1 = size * pan.right
                    } else {
                        inL.2 = 0.75 * size * pan.left; inR.2 = 0.75 * size * pan.right
                    }
                }
                let farLeft = farL.0.process(inL.0) + farL.1.process(inL.1) + farL.2.process(inL.2)
                let farRight = farR.0.process(inR.0) + farR.1.process(inR.1) + farR.2.process(inR.2)

                // Near drops.
                if random.chance(30 * density * rate) { spawnNearDrop() }
                var nearL: Float = 0, nearR: Float = 0
                var i = 0
                while i < impacts.count {
                    let x = impacts.voices[i].next(noise: random.bipolar())
                    nearL += x * impacts.voices[i].pan.left
                    nearR += x * impacts.voices[i].pan.right
                    if impacts.voices[i].remaining <= 0 { impacts.remove(at: i) } else { i += 1 }
                }
                i = 0
                while i < bubbles.count {
                    let x = bubbles.voices[i].next()
                    nearL += x * bubbles.voices[i].pan.left
                    nearR += x * bubbles.voices[i].pan.right
                    if bubbles.voices[i].remaining <= 0 { bubbles.remove(at: i) } else { i += 1 }
                }

                let tail = room.process(left: nearL + 0.3 * farLeft, right: nearR + 0.3 * farRight)

                var l = level * 0.15 * washL + farLeft + nearL + 0.3 * tail.left
                var r = level * 0.15 * washR + farRight + nearR + 0.3 * tail.right
                l = outShelfL.process(outHighL.process(l))
                r = outShelfR.process(outHighR.process(r))
                left[n] = waterSoftLimit(l * Self.outputGain)
                right[n] = waterSoftLimit(r * Self.outputGain)
                n += 1
            }
        }
    }
}

// MARK: Stream

/// A small brook gurgling between stones, after van den Doel's bubble model. Six eddies sit
/// across the stereo field, each releasing bubbles as a Poisson stream whose rate wanders and
/// now and then bursts (a gulp of air under a stone). Radii follow a power law, many small and
/// few large, from about 0.6 to 10 mm, so the ringing lies mostly between 300 Hz and 3 kHz;
/// two runs of white water add a fizz of tiny bubbles above. Under them, the water itself: a
/// soft low bed of flow and a broad, churning rush of water over stones. A short room gives
/// the banks.
final class StreamGenerator: SoundMachineGenerator, @unchecked Sendable {
    private var core: Core

    init(seed: UInt32) { core = Core(seed: seed) }

    deinit { core.free() }

    func render(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int) {
        core.render(left: left, right: right, frames: frames)
    }

    private struct Eddy {
        var pan: Float
        var rate: Float
        var smallest: Float, largest: Float
        var exponent: Float
        var flow: WaterDrift
        var burst = 0
    }

    private struct Core {
        static let outputGain: Float = 0.55
        static let eddyCount = 8

        var random: SoundMachineRandom
        let eddies: UnsafeMutablePointer<Eddy>
        var bubbles = WaterPool(capacity: 160, empty: WaterBubble())
        let room = WaterRoom(decayTime: 0.35, brightness: 4_000)

        // The bed: brown noise, low-passed, shared and separate each side.
        var brownShared: Float = 0, brownL: Float = 0, brownR: Float = 0
        var bedL = SoundMachineBiquad(.lowPass, frequency: 450, q: 0.6)
        var bedR = SoundMachineBiquad(.lowPass, frequency: 450, q: 0.6)
        var bedFlow: WaterDrift

        // The rush: broadband water over stones, its level churning a few times a second.
        var rushHighL = SoundMachineBiquad(.highPass, frequency: 500, q: 0.6)
        var rushLowL = SoundMachineBiquad(.lowPass, frequency: 4_500, q: 0.6)
        var rushHighR = SoundMachineBiquad(.highPass, frequency: 500, q: 0.6)
        var rushLowR = SoundMachineBiquad(.lowPass, frequency: 4_500, q: 0.6)
        var churnL: WaterDrift
        var churnR: WaterDrift

        var outHighL = SoundMachineBiquad(.highPass, frequency: 80, q: 0.7)
        var outHighR = SoundMachineBiquad(.highPass, frequency: 80, q: 0.7)
        var outShelfL = SoundMachineBiquad(.highShelf(gainDB: -3), frequency: 5_000, q: 0.7)
        var outShelfR = SoundMachineBiquad(.highShelf(gainDB: -3), frequency: 5_000, q: 0.7)

        init(seed: UInt32) {
            var random = SoundMachineRandom(seed: seed)
            bedFlow = WaterDrift(range: 0.8 ... 1.2, hold: 3 ... 9, glide: 2.5, random: &random)
            churnL = WaterDrift(range: 0.5 ... 1.3, hold: 0.04 ... 0.25, glide: 0.05, random: &random)
            churnR = WaterDrift(range: 0.5 ... 1.3, hold: 0.04 ... 0.25, glide: 0.05, random: &random)
            // Eddies spread evenly across the field, each with a jittered place and its own sizes.
            var made: [Eddy] = []
            for i in 0 ..< 6 {
                let place = -0.8 + 1.6 * (Float(i) + random.uniform(0.2 ... 0.8)) / 6
                let smallest = random.uniform(0.6 ... 1.2)
                made.append(Eddy(pan: place, rate: random.uniform(25 ... 55), smallest: smallest,
                                 largest: smallest * random.uniform(4 ... 8), exponent: random.uniform(2.6 ... 3.4),
                                 flow: WaterDrift(range: 0.2 ... 1.8, hold: 0.3 ... 2.5, glide: 0.2, random: &random)))
            }
            // Two runs of white water: many tiny bubbles (0.35 to 1 mm, 3 to 8.5 kHz), the sparkle.
            for place: Float in [-0.45, 0.45] {
                made.append(Eddy(pan: place + random.uniform(-0.15 ... 0.15), rate: random.uniform(120 ... 180),
                                 smallest: 0.35, largest: 1, exponent: 2.5,
                                 flow: WaterDrift(range: 0.5 ... 1.5, hold: 0.2 ... 1.5, glide: 0.15, random: &random)))
            }
            eddies = .allocate(capacity: Self.eddyCount)
            eddies.initialize(from: made, count: Self.eddyCount)
            self.random = random
        }

        func free() {
            eddies.deinitialize(count: Self.eddyCount)
            eddies.deallocate()
            bubbles.free()
            room.free()
        }

        /// A radius in millimetres from p(r) ∝ r^−γ on [a, b], by inverting its distribution.
        mutating func radius(_ a: Float, _ b: Float, _ gamma: Float) -> Float {
            let k = 1 - gamma
            let lo = powf(a, k), hi = powf(b, k)
            return powf(lo + random.unit() * (hi - lo), 1 / k)
        }

        mutating func render(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int) {
            let rate = 1 / SoundMachineDSP.sampleRate
            var n = 0
            while n < frames {
                var e = 0
                while e < Self.eddyCount {
                    let flow = eddies[e].flow.next(&random)
                    if eddies[e].burst > 0 {
                        eddies[e].burst -= 1
                    } else if random.chance(0.15 * rate) {
                        eddies[e].burst = Int(random.uniform(0.08 ... 0.3) * SoundMachineDSP.sampleRate)
                    }
                    let lambda = eddies[e].rate * flow * (eddies[e].burst > 0 ? 4 : 1)
                    if random.chance(lambda * rate) {
                        // The largest size wavers bubble to bubble: a hard cut-off in radius
                        // would be a hard edge in the spectrum, heard as a faint pitch.
                        let r = radius(eddies[e].smallest, eddies[e].largest * random.uniform(0.6 ... 1.4), eddies[e].exponent)
                        // Larger bubbles are louder, though less than in proportion to their
                        // radius, so a big gulp never jumps out of the babble.
                        let amplitude = 0.35 * r.squareRoot() * powf(10, random.uniform(-12 ... 0) / 20)
                        bubbles.add(WaterBubble(radius: r, amplitude: amplitude,
                                                pan: eddies[e].pan + random.uniform(-0.12 ... 0.12)))
                    }
                    e += 1
                }

                var bubbleL: Float = 0, bubbleR: Float = 0
                var i = 0
                while i < bubbles.count {
                    let x = bubbles.voices[i].next()
                    bubbleL += x * bubbles.voices[i].pan.left
                    bubbleR += x * bubbles.voices[i].pan.right
                    if bubbles.voices[i].remaining <= 0 { bubbles.remove(at: i) } else { i += 1 }
                }

                let flow = bedFlow.next(&random)
                let shared = random.bipolar()
                brownShared = (brownShared + 0.02 * shared) / 1.02
                brownL = (brownL + 0.02 * random.bipolar()) / 1.02
                brownR = (brownR + 0.02 * random.bipolar()) / 1.02
                let bedLeft = bedL.process(0.6 * brownShared + 0.8 * brownL) * flow
                let bedRight = bedR.process(0.6 * brownShared + 0.8 * brownR) * flow

                let rushShared = random.bipolar()
                let rushLeft = rushLowL.process(rushHighL.process(0.5 * rushShared + 0.87 * random.bipolar())) * churnL.next(&random)
                let rushRight = rushLowR.process(rushHighR.process(0.5 * rushShared + 0.87 * random.bipolar())) * churnR.next(&random)

                let tail = room.process(left: bubbleL, right: bubbleR)
                var l = bubbleL + 0.25 * tail.left + 1.2 * bedLeft + 0.6 * rushLeft
                var r = bubbleR + 0.25 * tail.right + 1.2 * bedRight + 0.6 * rushRight
                l = outShelfL.process(outHighL.process(l))
                r = outShelfR.process(outHighR.process(r))
                left[n] = waterSoftLimit(l * Self.outputGain)
                right[n] = waterSoftLimit(r * Self.outputGain)
                n += 1
            }
        }
    }
}

// MARK: Ocean

/// Soft waves on a sandy beach at night. A wave arrives every 7 to 14 s, a bigger one after a
/// longer lull, and has three parts: the swell, low rumbling noise rising for a few seconds
/// as it builds; the break, broadband but opening over a second or so, a spill rather than a
/// crash; and the wash, the water running up and back for several seconds, churning, darkening
/// as it retreats, with the fine fizz of foam bubbles bursting (a dense stream of tiny ticks).
/// Each wave rolls a little across the stereo field. Further along the shore smaller waves
/// break every few seconds, quieter and duller with distance and off to the sides, and under
/// everything is the steady roar of distant surf, so the lull between waves is never empty.
final class OceanGenerator: SoundMachineGenerator, @unchecked Sendable {
    private var core: Core

    init(seed: UInt32) { core = Core(seed: seed) }

    deinit { core.free() }

    func render(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int) {
        core.render(left: left, right: right, frames: frames)
    }

    /// For the tests: runs only the wave scheduler for `seconds`, `step` samples at a time
    /// (no sound, no filters), and reports the most waves ever sounding at once and how many
    /// waves found no free slot.
    func scheduleForTesting(seconds: Double, step: Int) -> (busiest: Int, dropped: Int) {
        var busiest = 0
        var elapsed = 0
        let total = Int(seconds * Double(SoundMachineDSP.sampleRate))
        while elapsed < total {
            core.controlBlock(samples: step, retune: false)
            busiest = max(busiest, core.sounding)
            elapsed += step
        }
        return (busiest, core.dropped)
    }

    private struct Wave {
        var active = false
        var time: Float = 0
        var size: Float = 0
        /// 1 for the waves in front; less further along the shore, where the swell's rumble
        /// does not carry and the air has taken the highs.
        var nearness: Float = 1
        var swellTime: Float = 0
        var breakAttack: Float = 0
        var washTime: Float = 0
        var panFrom: Float = 0, panTo: Float = 0
        // Envelope values now, and their per-sample steps to the next block.
        var swell: Float = 0, swellStep: Float = 0
        var crest: Float = 0, crestStep: Float = 0
        var wash: Float = 0, washStep: Float = 0
        var fizz: Float = 0
        var pan = WaterPan(0)
        // The wash churns: a level wandering a few times a second, glided at control rate.
        var churn: Float = 1, churnTarget: Float = 1, churnLeft = 0
        var swellL = SoundMachineBiquad(), swellR = SoundMachineBiquad()
        var crestL = SoundMachineBiquad(), crestR = SoundMachineBiquad()
        var washL = SoundMachineBiquad(), washR = SoundMachineBiquad()

        /// The three envelopes at `t` seconds, each 0 ... 1 before the wave's size.
        func envelopes(at t: Float) -> (swell: Float, crest: Float, wash: Float) {
            let swell: Float = t < swellTime
                ? 0.5 - 0.5 * cosf(Float.pi * t / swellTime)
                : expf(-(t - swellTime) / 1.5)
            let tc = t - (swellTime - 0.4)
            let crest: Float = tc < 0 ? 0 : tc < breakAttack
                ? 0.5 - 0.5 * cosf(Float.pi * tc / breakAttack)
                : expf(-(tc - breakAttack) / 2)
            let tw = t - swellTime
            let wash: Float = tw < 0 ? 0 : tw < 1.5
                ? 0.5 - 0.5 * cosf(Float.pi * tw / 1.5)
                : expf(-(tw - 1.5) / washTime)
            return (swell, crest, wash)
        }
    }

    private struct Core {
        static let outputGain: Float = 0.787
        /// Envelopes and filters move every 32 samples (0.67 ms) and glide between.
        static let block = 32
        /// Enough slots that no wave is ever cut short. A wave sounds until its wash and swell
        /// are 54 dB down: a near wave for at most about 31 s (a 4 s swell, then 1.5 s plus
        /// 6.2 wash times of at most 4.1 s), starting at least 7 s after the last, so five at
        /// once; a distant one for at most 22 s, at least 3 s apart, so eight. Thirteen at
        /// most; a wave that found no slot would be skipped, never cut, and the eight-hour
        /// test shows none is.
        static let slots = 16

        var random: SoundMachineRandom
        let waves: UnsafeMutablePointer<Wave>
        var countdown = 0
        var untilNextWave = 0
        var untilNextDistant = 0
        /// Waves now sounding, and those that found no slot (for the tests).
        var sounding = 0
        var dropped = 0

        // The distant surf: brown noise below 500 Hz and a faint band above, slowly breathing.
        var brownShared: Float = 0, brownL: Float = 0, brownR: Float = 0
        var bedLowL = SoundMachineBiquad(.lowPass, frequency: 500, q: 0.6)
        var bedLowR = SoundMachineBiquad(.lowPass, frequency: 500, q: 0.6)
        var bedAirL = SoundMachineBiquad(.bandPass, frequency: 700, q: 0.5)
        var bedAirR = SoundMachineBiquad(.bandPass, frequency: 700, q: 0.5)
        var surf: WaterDrift

        // Foam fizz, shared by all waves: ticks into a band around 5 kHz, nothing above 9.
        var fizzL = SoundMachineBiquad(.bandPass, frequency: 5_000, q: 0.7)
        var fizzR = SoundMachineBiquad(.bandPass, frequency: 5_000, q: 0.7)
        var fizzTopL = SoundMachineBiquad(.lowPass, frequency: 9_000, q: 0.7)
        var fizzTopR = SoundMachineBiquad(.lowPass, frequency: 9_000, q: 0.7)

        var outHighL = SoundMachineBiquad(.highPass, frequency: 30, q: 0.7)
        var outHighR = SoundMachineBiquad(.highPass, frequency: 30, q: 0.7)
        var outShelfL = SoundMachineBiquad(.highShelf(gainDB: -4), frequency: 4_000, q: 0.7)
        var outShelfR = SoundMachineBiquad(.highShelf(gainDB: -4), frequency: 4_000, q: 0.7)

        init(seed: UInt32) {
            var random = SoundMachineRandom(seed: seed)
            surf = WaterDrift(range: 0.8 ... 1.15, hold: 4 ... 12, glide: 4, random: &random)
            self.random = random
            waves = .allocate(capacity: Self.slots)
            waves.initialize(repeating: Wave(), count: Self.slots)
            // Start in the wash of a wave already broken, with the next a few seconds off.
            waves[0] = makeWave(interval: 10, age: self.random.uniform(3 ... 6))
            untilNextWave = Int(self.random.uniform(3 ... 7) * SoundMachineDSP.sampleRate)
            untilNextDistant = Int(self.random.uniform(1 ... 4) * SoundMachineDSP.sampleRate)
        }

        func free() {
            waves.deinitialize(count: Self.slots)
            waves.deallocate()
        }

        mutating func makeWave(interval: Float, age: Float = 0) -> Wave {
            // A longer lull brings a bigger, longer wave: about the same sea per minute either way.
            let reach = (interval - 7) / 7
            var wave = Wave()
            wave.active = true
            wave.time = age
            wave.size = (0.7 + 0.3 * reach) * random.uniform(0.85 ... 1)
            wave.swellTime = random.uniform(2.5 ... 4)
            wave.breakAttack = random.uniform(0.8 ... 1.4)
            wave.washTime = 2.4 + 1.2 * reach + random.uniform(0 ... 0.5)
            wave.panFrom = random.uniform(-0.3 ... 0.3)
            wave.panTo = wave.panFrom + random.uniform(-0.2 ... 0.2)
            return Self.settled(wave)
        }

        mutating func makeDistantWave() -> Wave {
            var wave = Wave()
            wave.active = true
            wave.nearness = random.uniform(0.45 ... 0.65)
            wave.size = random.uniform(0.2 ... 0.35)
            wave.swellTime = random.uniform(3 ... 5)
            wave.breakAttack = random.uniform(1.2 ... 2)
            wave.washTime = random.uniform(1.5 ... 2.5)
            let side: Float = random.chance(0.5) ? -1 : 1
            wave.panFrom = side * random.uniform(0.45 ... 0.85)
            wave.panTo = wave.panFrom - side * random.uniform(0 ... 0.2)
            return Self.settled(wave)
        }

        static func settled(_ wave: Wave) -> Wave {
            var wave = wave
            let now = wave.envelopes(at: wave.time)
            wave.swell = now.swell
            wave.crest = now.crest
            wave.wash = now.wash
            return wave
        }

        /// The first free slot, or nil: a sounding wave is never replaced.
        func freeSlot() -> Int? {
            var i = 0
            while i < Self.slots {
                if !waves[i].active { return i }
                i += 1
            }
            return nil
        }

        /// Advances every wave `samples` on: new envelope targets and, when `retune`, the
        /// steps, pans and filters the render follows. The tests run it alone, without sound.
        mutating func controlBlock(samples: Int, retune: Bool) {
            let dt = Float(samples) / SoundMachineDSP.sampleRate
            if untilNextWave <= 0 {
                let interval = random.uniform(7 ... 14)
                if let slot = freeSlot() { waves[slot] = makeWave(interval: interval) } else { dropped += 1 }
                untilNextWave = Int(interval * SoundMachineDSP.sampleRate)
            }
            untilNextWave -= samples
            if untilNextDistant <= 0 {
                if let slot = freeSlot() { waves[slot] = makeDistantWave() } else { dropped += 1 }
                untilNextDistant = Int(random.uniform(3 ... 8) * SoundMachineDSP.sampleRate)
            }
            untilNextDistant -= samples

            sounding = 0
            var i = 0
            while i < Self.slots {
                defer { i += 1 }
                guard waves[i].active else { continue }
                waves[i].time += dt
                let t = waves[i].time
                let next = waves[i].envelopes(at: t)
                waves[i].churnLeft -= samples
                if waves[i].churnLeft <= 0 {
                    waves[i].churnTarget = random.uniform(0.65 ... 1.2)
                    waves[i].churnLeft = Int(random.uniform(0.15 ... 0.7) * SoundMachineDSP.sampleRate)
                }
                waves[i].churn += (waves[i].churnTarget - waves[i].churn) * 0.0033 // 0.2 s
                if retune {
                    let n = Float(samples)
                    waves[i].swellStep = (next.swell - waves[i].swell) / n
                    waves[i].crestStep = (next.crest - waves[i].crest) / n
                    waves[i].washStep = (next.wash - waves[i].wash) / n
                    // Foam forms after the break and outlasts it a little.
                    waves[i].fizz = next.wash * next.wash.squareRoot() * waves[i].size
                    let life = 1 - expf(-t / 6)
                    waves[i].pan = WaterPan(waves[i].panFrom + (waves[i].panTo - waves[i].panFrom) * life)
                    let size = waves[i].size, near = waves[i].nearness
                    // The swell's rumble rises a little in pitch as it nears; the break opens
                    // as it spills; the wash darkens as it runs back.
                    let swellCorner = 160 + 200 * next.swell
                    let crestCorner = (500 + 4_000 * size * powf(next.crest, 0.7)) * near
                    let washCorner = (700 + 3_800 * next.wash.squareRoot()) * near
                    waves[i].swellL.set(.lowPass, frequency: swellCorner, q: 0.7)
                    waves[i].swellR.set(.lowPass, frequency: swellCorner, q: 0.7)
                    waves[i].crestL.set(.lowPass, frequency: crestCorner, q: 0.6)
                    waves[i].crestR.set(.lowPass, frequency: crestCorner, q: 0.6)
                    waves[i].washL.set(.lowPass, frequency: washCorner, q: 0.6)
                    waves[i].washR.set(.lowPass, frequency: washCorner, q: 0.6)
                }
                if t > waves[i].swellTime + 1 && next.wash < 0.002 && next.swell < 0.002 {
                    waves[i].active = false
                } else {
                    sounding += 1
                }
            }
        }

        mutating func render(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int) {
            let rate = 1 / SoundMachineDSP.sampleRate
            var n = 0
            while n < frames {
                if countdown <= 0 {
                    controlBlock(samples: Self.block, retune: true)
                    countdown = Self.block
                }
                countdown -= 1

                var l: Float = 0, r: Float = 0
                var fizzRateL: Float = 0, fizzRateR: Float = 0
                var i = 0
                while i < Self.slots {
                    defer { i += 1 }
                    guard waves[i].active else { continue }
                    let shared = random.bipolar()
                    let nl = 0.55 * shared + 0.83 * random.bipolar()
                    let nr = 0.55 * shared + 0.83 * random.bipolar()
                    waves[i].swell += waves[i].swellStep
                    waves[i].crest += waves[i].crestStep
                    waves[i].wash += waves[i].washStep
                    let size = waves[i].size
                    let s = waves[i].swell * size * (waves[i].nearness == 1 ? 1 : 0)
                    let c = waves[i].crest * size, w = waves[i].wash * size * waves[i].churn
                    let wl = 1.0 * s * waves[i].swellL.process(nl) + 0.35 * c * waves[i].crestL.process(nl) + 0.9 * w * waves[i].washL.process(nl)
                    let wr = 1.0 * s * waves[i].swellR.process(nr) + 0.35 * c * waves[i].crestR.process(nr) + 0.9 * w * waves[i].washR.process(nr)
                    // Panned by tilting the balance; the centre is unchanged (√2 · −3 dB).
                    l += wl * waves[i].pan.left * 1.414
                    r += wr * waves[i].pan.right * 1.414
                    fizzRateL += waves[i].fizz * waves[i].pan.left * 1.414
                    fizzRateR += waves[i].fizz * waves[i].pan.right * 1.414
                }

                var tickL: Float = 0, tickR: Float = 0
                if random.chance(12_000 * fizzRateL * rate) {
                    let u = random.unit()
                    tickL = u * u * (random.bipolar() < 0 ? -1 : 1)
                }
                if random.chance(12_000 * fizzRateR * rate) {
                    let u = random.unit()
                    tickR = u * u * (random.bipolar() < 0 ? -1 : 1)
                }
                l += 0.75 * fizzTopL.process(fizzL.process(tickL))
                r += 0.75 * fizzTopR.process(fizzR.process(tickR))

                let level = surf.next(&random)
                let shared = random.bipolar()
                brownShared = (brownShared + 0.02 * shared) / 1.02
                brownL = (brownL + 0.02 * random.bipolar()) / 1.02
                brownR = (brownR + 0.02 * random.bipolar()) / 1.02
                let airShared = random.bipolar()
                l += level * (1.6 * bedLowL.process(0.6 * brownShared + 0.8 * brownL)
                              + 0.35 * bedAirL.process(0.6 * airShared + 0.8 * random.bipolar()))
                r += level * (1.6 * bedLowR.process(0.6 * brownShared + 0.8 * brownR)
                              + 0.35 * bedAirR.process(0.6 * airShared + 0.8 * random.bipolar()))

                l = outShelfL.process(outHighL.process(l))
                r = outShelfR.process(outHighR.process(r))
                left[n] = waterSoftLimit(l * Self.outputGain)
                right[n] = waterSoftLimit(r * Self.outputGain)
                n += 1
            }
        }
    }
}
#endif
