import Foundation

/// A zoom over a clip, set on its Scale: the picture moves between the full frame and the clip's Scale and
/// position (the zoomed-in framing), in, out, or in and back out.
struct ZoomMove: Codable, Hashable {
    enum Mode: String, Codable, CaseIterable {
        /// From the full frame to the zoomed framing.
        case zoomIn = "in"
        /// In, hold, and back out.
        case inOut
        /// From the zoomed framing back to the full frame.
        case zoomOut = "out"
    }

    var mode: Mode
    /// Optional starting scale (nil = 1.0, the full frame; keeps older .room projects identical).
    var from: Double? = nil
    /// Seconds from the clip's start: the move in runs `p1...p2`, the move out `p3...p4`.
    var p1: Double
    var p2: Double
    var p3: Double
    var p4: Double
    /// Eased at both ends of each move; otherwise at an even pace.
    var smooth = true

    /// Starting scale of the zoom (1.0 when `from` is nil).
    var startScale: Double { from ?? 1.0 }

    /// New zooms always start as In; the graph switches them to In/Out or Out.
    static let newMode: Mode = .zoomIn

    /// A starting zoom for a clip `length` seconds long: each move a quarter of the clip, between half a
    /// second and two (and never more than half a short clip).
    static func starter(_ mode: Mode, length: Double) -> ZoomMove {
        let m = min(max(length * 0.25, 0.5), 2, length / 2)
        switch mode {
        case .zoomIn: return ZoomMove(mode: mode, p1: 0, p2: m, p3: length, p4: length)
        case .zoomOut: return ZoomMove(mode: mode, p1: 0, p2: 0, p3: length - m, p4: length)
        case .inOut: return ZoomMove(mode: mode, p1: 0, p2: m, p3: length - m, p4: length)
        }
    }

    /// How far in at `u` seconds into the clip: 0 is the full frame, 1 the clip's Scale.
    func amount(at u: Double) -> Double {
        switch mode {
        case .zoomIn: return ramp(u, p1, p2)
        case .zoomOut: return 1 - ramp(u, p3, p4)
        case .inOut: return u < p3 ? ramp(u, p1, p2) : 1 - ramp(u, p3, p4)
        }
    }

    private func ramp(_ u: Double, _ a: Double, _ b: Double) -> Double {
        guard b - a > 1e-6 else { return u >= a ? 1 : 0 }
        let k = min(max((u - a) / (b - a), 0), 1)
        return smooth ? k * k * (3 - 2 * k) : k
    }

    /// Where it's all the way in, for showing the zoomed framing.
    func zoomedTime(length: Double) -> Double {
        switch mode {
        case .zoomIn: return min(max(p2, 0), max(0, length - 1e-3))
        case .zoomOut: return min(max(0, p3 - 1e-3), max(0, length - 1e-3))
        case .inOut: return min(max(p2, 0), max(0, length - 1e-3))
        }
    }

    /// Kept within a clip `length` long and in order. In a clip cut from a longer one, a move that's
    /// fallen off an end is gone: an in-and-out cut in the middle leaves an in and an out.
    mutating func fit(length: Double) {
        let c = { (v: Double) in min(max(v, 0), length) }
        p1 = c(p1); p2 = max(p1, c(p2)); p3 = max(p2, c(p3)); p4 = max(p3, c(p4))
    }

    /// After the clip's start moves later by `d` seconds (its head trimmed), so the zoom stays on its picture.
    mutating func shift(by d: Double, length: Double) {
        p1 -= d; p2 -= d; p3 -= d; p4 -= d
        fit(length: length)
    }
}

extension ZoomMove {
    /// The same move on a clip of another length: its points at the same fractions of the clip.
    func scaled(from length: Double, to other: Double) -> ZoomMove {
        guard length > 0, abs(length - other) > 1e-9 else { return self }
        let k = other / length
        var m = self
        m.p1 *= k; m.p2 *= k; m.p3 *= k; m.p4 *= k
        m.fit(length: other)
        return m
    }
}

/// An animated move on X or Y over a clip, sharing the same curve shape as `ZoomMove`:
/// moves between `from` (starting offset) and the clip's `x`/`y` (target offset), in, in/out, or out.
struct AxisMove: Codable, Hashable {
    var mode: ZoomMove.Mode
    /// Starting offset in normalized frame coordinates (same units as `ClipTransform.x` / `y`).
    var from: Double
    /// Seconds from the clip's start: `from -> target` runs `p1...p2`, return `target -> from` runs `p3...p4`.
    var p1: Double
    var p2: Double
    var p3: Double
    var p4: Double
    /// Eased at both ends of each move; otherwise constant speed (linear).
    var smooth = true

    static func starter(_ mode: ZoomMove.Mode, from: Double, length: Double) -> AxisMove {
        let z = ZoomMove.starter(mode, length: length)
        return AxisMove(mode: mode, from: from, p1: z.p1, p2: z.p2, p3: z.p3, p4: z.p4, smooth: z.smooth)
    }

    /// Progress 0...1 at `u` seconds into the clip: 0 is `from`, 1 is the clip's `x` or `y`.
    func amount(at u: Double) -> Double {
        ZoomMove(mode: mode, p1: p1, p2: p2, p3: p3, p4: p4, smooth: smooth).amount(at: u)
    }

    /// Where the move is all the way at its target (`x` / `y`).
    func targetTime(length: Double) -> Double {
        ZoomMove(mode: mode, p1: p1, p2: p2, p3: p3, p4: p4, smooth: smooth).zoomedTime(length: length)
    }

    /// Where the move is at its starting offset (`from`).
    func startTime(length: Double) -> Double {
        switch mode {
        case .zoomIn, .inOut: return min(max(p1, 0), max(0, length - 1e-3))
        case .zoomOut: return min(max(p4, 0), max(0, length - 1e-3))
        }
    }

    mutating func fit(length: Double) {
        let c = { (v: Double) in min(max(v, 0), length) }
        p1 = c(p1); p2 = max(p1, c(p2)); p3 = max(p2, c(p3)); p4 = max(p3, c(p4))
    }

    mutating func shift(by d: Double, length: Double) {
        p1 -= d; p2 -= d; p3 -= d; p4 -= d
        fit(length: length)
    }

    /// The same move on a clip of another length: its points at the same fractions of the clip.
    func scaled(from length: Double, to other: Double) -> AxisMove {
        guard length > 0, abs(length - other) > 1e-9 else { return self }
        let k = other / length
        var m = self
        m.p1 *= k; m.p2 *= k; m.p3 *= k; m.p4 *= k
        m.fit(length: other)
        return m
    }
}

extension ClipTransform {
    /// The framing at `u` seconds into the clip, with any zoom or X/Y move applied; nil when that's the plain full frame.
    func at(_ u: Double) -> ClipTransform? {
        if zoom == nil, xMove == nil, yMove == nil {
            var t = self
            (t.x, t.y) = zoomedOffset
            return t.isIdentity ? nil : t
        }
        var t = ClipTransform()
        let kz = zoom?.amount(at: u) ?? 1
        let startScale = zoom?.startScale ?? 1.0
        t.scale = zoom != nil ? startScale + (scale - startScale) * kz : scale
        let o = zoomedOffset
        // When zooming from > 100% without an explicit X/Y move, scale offset proportionally with (t.scale - 1)
        // so the subject stays smoothly framed (reduces to exact `o * kz` when starting from 100%).
        let offsetFactor: Double = {
            guard zoom != nil else { return 1 }
            guard startScale > 1.001, scale > 1.001 else { return kz }
            return (t.scale - 1) / (scale - 1)
        }()
        let rawX: Double
        if let xm = xMove {
            let kx = xm.amount(at: u)
            rawX = xm.from + (o.x - xm.from) * kx
        } else {
            rawX = o.x * offsetFactor
        }
        let rawY: Double
        if let ym = yMove {
            let ky = ym.amount(at: u)
            rawY = ym.from + (o.y - ym.from) * ky
        } else {
            rawY = o.y * offsetFactor
        }
        t.x = rawX
        t.y = rawY
        if t.fills {
            let m = (t.scale - 1) / 2
            t.x = min(max(t.x, -m), m)
            t.y = min(max(t.y, -m), m)
        }
        return t.isIdentity ? nil : t
    }

    /// Bigger than the frame: placed by where it frames, never past its edges.
    var fills: Bool { scale > 1.001 }

    /// Maximum allowed offset on X/Y for the current scale when zoomed in, or full-frame reach when <= 100%.
    var axisReach: Double { fills ? max(0, (scale - 1) / 2) : (1 + scale) / 2 }

    /// Clamps a normalized X or Y offset to the clip's allowed framing range when zoomed in.
    func clampedAxis(_ v: Double) -> Double {
        guard fills else { return v }
        let m = (scale - 1) / 2
        return min(max(v, -m), m)
    }

    /// The offset when all the way in, kept so a picture bigger than the frame still covers it.
    var zoomedOffset: (x: Double, y: Double) {
        guard fills else { return (x, y) }
        let m = (scale - 1) / 2
        return (min(max(x, -m), m), min(max(y, -m), m))
    }

    /// Clamps stored target and starting X/Y offsets after a scale change when zoomed in.
    mutating func clampOffsets() {
        guard fills else { return }
        (x, y) = zoomedOffset
        if var xm = xMove { xm.from = clampedAxis(xm.from); xMove = xm }
        if var ym = yMove { ym.from = clampedAxis(ym.from); yMove = ym }
    }
}
