#if !os(watchOS)
import Foundation

// The building blocks the Sound Machine's modelled sounds share: a stereo
// generator protocol, a fast random source, RBJ biquads and a one-pole smoother. Everything
// here runs on the render thread once made: no allocation, locks or dispatch after `init`.

/// A generated sound that writes stereo frames at `SoundMachineDSP.sampleRate`.
protocol SoundMachineGenerator: AnyObject, Sendable {
    /// Writes `frames` samples to `left` and `right`. Called on the render thread.
    func render(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int)
}

enum SoundMachineDSP {
    static let sampleRate: Float = 48_000
}

/// xorshift32: fast, allocation free, never zero once seeded.
struct SoundMachineRandom: Sendable {
    private var state: UInt32

    init(seed: UInt32) { state = seed == 0 ? 0x9E37_79B9 : seed }

    /// A sample in −1 ..< 1.
    mutating func bipolar() -> Float {
        state ^= state << 13
        state ^= state >> 17
        state ^= state << 5
        return Float(Int32(bitPattern: state)) / Float(Int32.max)
    }

    /// A value in 0 ..< 1.
    mutating func unit() -> Float { bipolar() * 0.5 + 0.5 }

    /// A value in `range`.
    mutating func uniform(_ range: ClosedRange<Float>) -> Float {
        range.lowerBound + unit() * (range.upperBound - range.lowerBound)
    }

    /// True with probability `p` per call: a Poisson process when `p` is rate / sample rate.
    mutating func chance(_ p: Float) -> Bool { unit() < p }
}

/// An RBJ cookbook biquad, direct form I. Coefficients can be changed between samples.
struct SoundMachineBiquad: Sendable {
    private var b0: Float = 1, b1: Float = 0, b2: Float = 0, a1: Float = 0, a2: Float = 0
    private var x1: Float = 0, x2: Float = 0, y1: Float = 0, y2: Float = 0

    enum Kind: Sendable { case lowPass, highPass, bandPass, peak(gainDB: Float), lowShelf(gainDB: Float), highShelf(gainDB: Float) }

    init() {}

    init(_ kind: Kind, frequency: Float, q: Float) { set(kind, frequency: frequency, q: q) }

    /// A biquad from published coefficients, normalised so a0 is 1.
    init(b0: Float, b1: Float, b2: Float, a1: Float, a2: Float) {
        self.b0 = b0; self.b1 = b1; self.b2 = b2; self.a1 = a1; self.a2 = a2
    }

    mutating func set(_ kind: Kind, frequency: Float, q: Float) {
        let f = min(max(frequency, 10), SoundMachineDSP.sampleRate * 0.45)
        let w0 = 2 * Float.pi * f / SoundMachineDSP.sampleRate
        let cosw = cosf(w0), alpha = sinf(w0) / (2 * max(q, 0.05))
        var nb0: Float, nb1: Float, nb2: Float, na0: Float, na1: Float, na2: Float
        switch kind {
        case .lowPass:
            nb0 = (1 - cosw) / 2; nb1 = 1 - cosw; nb2 = nb0
            na0 = 1 + alpha; na1 = -2 * cosw; na2 = 1 - alpha
        case .highPass:
            nb0 = (1 + cosw) / 2; nb1 = -(1 + cosw); nb2 = nb0
            na0 = 1 + alpha; na1 = -2 * cosw; na2 = 1 - alpha
        case .bandPass:
            // Constant 0 dB peak gain.
            nb0 = alpha; nb1 = 0; nb2 = -alpha
            na0 = 1 + alpha; na1 = -2 * cosw; na2 = 1 - alpha
        case .peak(let gainDB):
            let a = powf(10, gainDB / 40)
            nb0 = 1 + alpha * a; nb1 = -2 * cosw; nb2 = 1 - alpha * a
            na0 = 1 + alpha / a; na1 = -2 * cosw; na2 = 1 - alpha / a
        case .lowShelf(let gainDB):
            let a = powf(10, gainDB / 40), s = 2 * a.squareRoot() * alpha
            nb0 = a * ((a + 1) - (a - 1) * cosw + s); nb1 = 2 * a * ((a - 1) - (a + 1) * cosw)
            nb2 = a * ((a + 1) - (a - 1) * cosw - s)
            na0 = (a + 1) + (a - 1) * cosw + s; na1 = -2 * ((a - 1) + (a + 1) * cosw)
            na2 = (a + 1) + (a - 1) * cosw - s
        case .highShelf(let gainDB):
            let a = powf(10, gainDB / 40), s = 2 * a.squareRoot() * alpha
            nb0 = a * ((a + 1) + (a - 1) * cosw + s); nb1 = -2 * a * ((a - 1) + (a + 1) * cosw)
            nb2 = a * ((a + 1) + (a - 1) * cosw - s)
            na0 = (a + 1) - (a - 1) * cosw + s; na1 = 2 * ((a - 1) - (a + 1) * cosw)
            na2 = (a + 1) - (a - 1) * cosw - s
        }
        b0 = nb0 / na0; b1 = nb1 / na0; b2 = nb2 / na0; a1 = na1 / na0; a2 = na2 / na0
    }

    mutating func process(_ x: Float) -> Float {
        let y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
        x2 = x1; x1 = x
        y2 = y1; y1 = y
        return y
    }
}

/// A one-pole low-pass for smoothing a control signal: `time` seconds to reach about 63%.
struct SoundMachineSmoother: Sendable {
    private(set) var value: Float
    private var coefficient: Float

    init(value: Float = 0, time: Float) {
        self.value = value
        coefficient = time > 0 ? 1 - expf(-1 / (time * SoundMachineDSP.sampleRate)) : 1
    }

    mutating func next(toward target: Float) -> Float {
        value += coefficient * (target - value)
        return value
    }
}
#endif
