import Foundation

/// Finds the true peak of stereo audio at 48 kHz: the loudest point of the waveform, including between samples
/// (where a peak lands once the audio is turned back into sound), as BS.1770 measures it, by looking at each gap
/// between two samples at a quarter, a half and three quarters of the way.
struct TruePeakDetector {
    /// Taps either side of the gap.
    static let half = 8
    /// Interpolation coefficients for the three points in each gap: a Hann-windowed sinc, `2 * half` taps each.
    private static let phases: [[Float]] = [0.25, 0.5, 0.75].map { p in
        var c = (-(half - 1)...half).map { j -> Double in
            let x = p - Double(j)
            let sinc = sin(.pi * x) / (.pi * x)
            let w = 0.5 + 0.5 * cos(.pi * x / (Double(half) + 0.5))
            return sinc * w
        }
        let sum = c.reduce(0, +)
        c = c.map { $0 / sum }
        return c.map(Float.init)
    }

    /// The last `2 * half` frames, oldest first.
    private var left = [Float](repeating: 0, count: 2 * half)
    private var right = [Float](repeating: 0, count: 2 * half)
    private var head = 0

    /// Takes the next frame; returns the peak for the frame `half` frames back (the gap after it included).
    mutating func push(_ l: Float, _ r: Float) -> Float {
        let n = 2 * Self.half
        left[head] = l
        right[head] = r
        head = (head + 1) % n
        // Oldest is at `head`: the frame `half` back sits at index half - 1 from the oldest.
        let at = (head + Self.half - 1) % n
        var peak = max(abs(left[at]), abs(right[at]))
        for c in Self.phases {
            var a: Float = 0, b: Float = 0
            for j in 0..<n {
                let k = (head + j) % n
                a += c[j] * left[k]
                b += c[j] * right[k]
            }
            peak = max(peak, abs(a), abs(b))
        }
        return peak
    }
}

/// A look-ahead true-peak limiter for stereo audio at 48 kHz: it turns the sound down just enough, just before each
/// peak that would go over `ceiling`, and back up smoothly after, so a loudness target can be met without anything
/// going over. Quiet passages are left alone. The sound comes out `latency` frames late; `flush()` gives the rest.
struct PeakLimiter {
    let ceiling: Float
    /// Frames it looks ahead: 5 ms, time to turn down smoothly before a peak.
    private let ahead = 240
    private let release: Double = exp(-1 / (0.08 * 48000))
    private var detector = TruePeakDetector()
    /// Frames waiting to come out.
    private var delayL: [Float]
    private var delayR: [Float]
    private var delayHead = 0
    /// The gain each frame may have at most (ceiling over its peak), kept as a running minimum over the last
    /// `ahead + 1` frames: (frame number, gain) pairs with rising gains, oldest first.
    private var window: [(at: Int, gain: Float)] = []
    private var windowStart = 0
    private var frame = 0
    /// The smallest of those, `ahead` of them back (summed for a moving average).
    private var held: [Double]
    private var heldHead = 0
    private var heldSum: Double
    private var gain = 1.0

    var latency: Int { TruePeakDetector.half + ahead }

    init(ceilingDB: Double) {
        ceiling = Float(pow(10, ceilingDB / 20))
        let total = TruePeakDetector.half + ahead
        delayL = [Float](repeating: 0, count: total)
        delayR = [Float](repeating: 0, count: total)
        window.reserveCapacity(ahead + 2)
        held = [Double](repeating: 1, count: ahead)
        heldSum = Double(ahead)
    }

    /// Limits interleaved stereo in place (each frame coming out `latency` frames later).
    mutating func process(_ x: inout [Float]) {
        var i = 0
        while i + 1 < x.count {
            let (l, r) = step(x[i], x[i + 1])
            x[i] = l
            x[i + 1] = r
            i += 2
        }
    }

    /// What's still inside: `latency` frames, interleaved.
    mutating func flush() -> [Float] {
        var out = [Float](repeating: 0, count: latency * 2)
        process(&out)
        return out
    }

    private mutating func step(_ l: Float, _ r: Float) -> (Float, Float) {
        // The gain allowed for the frame `half` back.
        let peak = detector.push(l, r)
        let allowed: Float = peak > ceiling ? ceiling / peak : 1
        while window.count > windowStart, window[window.count - 1].gain >= allowed { window.removeLast() }
        window.append((frame, allowed))
        while window[windowStart].at <= frame - (ahead + 1) { windowStart += 1 }
        if windowStart > 512 { window.removeFirst(windowStart); windowStart = 0 }
        frame += 1
        // Holding the lowest gain over the look-ahead, then averaging it over the same length, means the gain has
        // come all the way down by the time each peak comes out, having got there smoothly.
        let low = Double(window[windowStart].gain)
        heldSum += low - held[heldHead]
        held[heldHead] = low
        heldHead = (heldHead + 1) % held.count
        let target = min(1, heldSum / Double(held.count))
        // Down at once (the average already eased it); back up gently.
        gain = target < gain ? target : target - (target - gain) * release

        let outL = delayL[delayHead], outR = delayR[delayHead]
        delayL[delayHead] = l
        delayR[delayHead] = r
        delayHead = (delayHead + 1) % delayL.count
        // A last guard against rounding: never past the ceiling on a sample.
        let g = Float(gain)
        return (max(-ceiling, min(ceiling, outL * g)), max(-ceiling, min(ceiling, outR * g)))
    }
}
