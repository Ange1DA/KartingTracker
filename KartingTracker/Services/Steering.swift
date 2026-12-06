//
//  Steering.swift
//  KartingTracker
//
//  Steering angle when the phone is mounted on the steering wheel.
//
//  The phone turns with the wheel, so gravity seems to tilt sideways in the
//  phone's own axes: that tilt is the wheel angle. Gravity is always there, so
//  the angle doesn't drift, and the kart turning doesn't change it. The centre
//  (wheel straight) is learned from the straights and the sign from the kart's
//  turning, so the phone doesn't need to be mounted perfectly level.
//

import Foundation

struct SteeringTrace {
    static let rate = 25.0   // Hz

    let t0: Double
    /// Degrees, + = steering right, 0 = straight ahead
    let values: [Double]

    func angle(at t: Double) -> Double? {
        let x = (t - t0) * Self.rate
        guard x >= 0, !values.isEmpty else { return nil }
        let i = Int(x)
        guard i + 1 < values.count else { return i < values.count ? values[i] : nil }
        let a = values[i], b = values[i + 1]
        guard !a.isNaN, !b.isNaN else { return nil }
        return a + (b - a) * (x - Double(i))
    }

    /// nil unless the phone was on the steering wheel and gravity was recorded.
    init?(recording r: SessionFile, yaw: YawTrace?) {
        guard r.phoneMount == .steeringWheel, let yaw else { return nil }
        let samples = r.motion.sorted { $0.t < $1.t }
        guard let first = samples.first, let last = samples.last, last.t - first.t >= 30 else { return nil }

        // Wheel angle from the direction of gravity across the screen, averaged
        // into even time steps as a direction so ±180° doesn't break the average
        let n = Int((last.t - first.t) * Self.rate) + 1
        var sx = [Double](repeating: 0, count: n), sy = sx
        for m in samples {
            guard let gx = m.grx, let gy = m.gry, (gx * gx + gy * gy).squareRoot() > 0.3 else { continue }
            let i = min(Int((m.t - first.t) * Self.rate), n - 1)
            let a = atan2(gx, -gy)   // 0 when upright, grows turning the phone clockwise
            sx[i] += cos(a); sy[i] += sin(a)
        }
        var raw = [Double](repeating: .nan, count: n)
        for i in 0..<n where sx[i] != 0 || sy[i] != 0 { raw[i] = atan2(sy[i], sx[i]) * 180 / .pi }
        var angle = Self.unwrapGaps(raw)

        // Centre: the angle on straights (fast, barely turning)
        let gps = r.gps.sorted { $0.t < $1.t }
        let gpsTimes = gps.map(\.t)
        var straight: [Double] = [], moving: [(a: Double, yaw: Double)] = []
        for i in stride(from: 0, to: n, by: 2) where !angle[i].isNaN {
            let t = first.t + Double(i) / Self.rate
            let v = TrackFusion.speed(at: t, gps, gpsTimes)
            guard v > 5 else { continue }
            let turn = yaw.value(at: t)
            moving.append((angle[i], turn))
            if abs(turn) < 4 && v > 6 { straight.append(angle[i]) }
        }
        guard moving.count >= 100 else { return nil }
        let pool = straight.count >= 50 ? straight : moving.map(\.a)
        let center = pool.sorted()[pool.count / 2]

        // Sign: steering right goes with turning right
        let link = moving.map { ($0.a - center) * $0.yaw }.reduce(0, +)
        let sign = link < 0 ? -1.0 : 1.0
        angle = angle.map { ($0 - center) * sign }

        t0 = first.t
        values = Self.smooth(angle, sigma: 0.08 * Self.rate)
    }

    /// Unwraps across runs of valid samples; NaN gaps stay NaN.
    private static func unwrapGaps(_ a: [Double]) -> [Double] {
        var out = a, prev: Double?, offset = 0.0
        for i in a.indices where !a[i].isNaN {
            if let p = prev {
                var d = a[i] + offset - p
                while d > 180 { offset -= 360; d -= 360 }
                while d < -180 { offset += 360; d += 360 }
            }
            out[i] = a[i] + offset
            prev = out[i]
        }
        return out
    }

    private static func smooth(_ x: [Double], sigma: Double) -> [Double] {
        let filled = x.map { $0.isNaN ? 0 : $0 }
        let mask = x.map { $0.isNaN ? 0.0 : 1.0 }
        let num = Signal.gaussian(filled, sigma: sigma), den = Signal.gaussian(mask, sigma: sigma)
        return zip(zip(num, den), x).map { pair, original in
            original.isNaN || pair.1 < 0.5 ? .nan : pair.0 / pair.1
        }
    }
}

/// Steering compared across the laps of a session.
struct SteeringAnalysis {
    /// Steering swings smaller than this are corrections, not corners (degrees)
    static let correctionSize = 15.0
    /// Ignore wobbles smaller than this (degrees)
    static let noise = 2.0

    struct LapSteering {
        let number: Int
        let trace: [DistanceValue]   // angle by distance into the lap
        let corrections: Int
        let maxAngle: Double
        /// Steering used in corners compared with what the session's usual relation
        /// says those corners need, in %: + = more lock (understeer), − = less (oversteer)
        let understeer: Double?
    }

    struct TurnPoint {
        let turn: Double    // kart turning, degrees of heading per metre
        let steer: Double   // degrees
    }

    struct Band: Identifiable {
        let distance: Double
        let mean: Double
        let spread: Double   // standard deviation between laps
        var id: Double { distance }
    }

    let laps: [Int: LapSteering]
    /// Steering degrees per degree-per-metre of turning, the session's usual relation
    let gain: Double
    let scatter: [TurnPoint]

    init?(steering: SteeringTrace, yaw: YawTrace, laps: [LapTrace], gps: [GPSSample]) {
        let sorted = gps.sorted { $0.t < $1.t }
        let times = sorted.map(\.t)
        let dt = 1 / SteeringTrace.rate

        // Session-wide relation between steering and how tightly the kart turns
        var all: [TurnPoint] = []
        for lap in laps where lap.kind.countsForBest {
            for t in stride(from: lap.start, to: lap.end, by: dt) {
                let v = TrackFusion.speed(at: t, sorted, times)
                guard v > 5, let a = steering.angle(at: t) else { continue }
                all.append(TurnPoint(turn: yaw.value(at: t) / v, steer: a))
            }
        }
        // Steering per unit of turning in corners (tighter than ~230 m radius),
        // as a ratio of totals so each lap's understeer is measured the same way
        let corner = all.filter { abs($0.turn) > 0.25 }
        let turning = corner.map { abs($0.turn) }.reduce(0, +)
        guard all.count >= 100, turning > 0 else { return nil }
        let gain = corner.map { $0.steer * ($0.turn > 0 ? 1 : -1) }.reduce(0, +) / turning
        self.gain = gain
        let step = max(1, all.count / 3000)
        scatter = stride(from: 0, to: all.count, by: step).map { all[$0] }

        var result: [Int: LapSteering] = [:]
        for lap in laps {
            var points: [DistanceValue] = [], angles: [Double] = []
            var used = 0.0, needed = 0.0
            for t in stride(from: lap.start, to: lap.end, by: dt) {
                guard let a = steering.angle(at: t), let d = Self.distance(lap.points, t - lap.start) else { continue }
                points.append(DistanceValue(distance: d, value: a))
                angles.append(a)
                let v = TrackFusion.speed(at: t, sorted, times)
                let turn = v > 5 ? yaw.value(at: t) / v : 0
                if abs(turn) > 0.25 {
                    used += a * (turn > 0 ? 1 : -1)
                    needed += gain * abs(turn)
                }
            }
            guard angles.count > 20 else { continue }
            result[lap.number] = LapSteering(
                number: lap.number, trace: Self.dedupe(points),
                corrections: Self.corrections(angles),
                maxAngle: angles.map(abs).max() ?? 0,
                understeer: needed > 0 && gain > 0 ? (used / needed - 1) * 100 : nil)
        }
        guard !result.isEmpty else { return nil }
        self.laps = result
    }

    /// Root-mean-square difference in steering from `reference` along the lap (degrees).
    func difference(_ lap: Int, from reference: Int, lengths: (Double, Double)) -> Double? {
        guard let a = laps[lap], let b = laps[reference], lengths.0 > 0, lengths.1 > 0 else { return nil }
        var sum = 0.0, n = 0
        for f in stride(from: 0.0, through: 1.0, by: 0.005) {
            guard let x = Self.value(a.trace, at: f * lengths.0),
                  let y = Self.value(b.trace, at: f * lengths.1) else { continue }
            sum += (x - y) * (x - y); n += 1
        }
        return n > 10 ? (sum / Double(n)).squareRoot() : nil
    }

    /// Mean steering and its spread between `laps` along the lap, on the first lap's distances.
    func variation(_ traces: [LapTrace], step: Double = 5) -> [Band] {
        let usable = traces.filter { laps[$0.number] != nil && $0.length > 0 }
        guard usable.count >= 2, let ref = usable.first else { return [] }
        return stride(from: 0, through: ref.length, by: step).compactMap { d in
            let f = d / ref.length
            let v = usable.compactMap { Self.value(laps[$0.number]!.trace, at: f * $0.length) }
            guard v.count >= 2 else { return nil }
            let m = v.reduce(0, +) / Double(v.count)
            let sd = (v.map { ($0 - m) * ($0 - m) }.reduce(0, +) / Double(v.count - 1)).squareRoot()
            return Band(distance: d, mean: m, spread: sd)
        }
    }

    // MARK: Helpers

    /// Back-and-forth swings smaller than a corner, counted as one correction per pair.
    static func corrections(_ a: [Double]) -> Int {
        var extremes: [Double] = []
        guard var current = a.first else { return 0 }
        var rising: Bool?
        for v in a.dropFirst() {
            switch rising {
            case nil:
                if abs(v - current) >= noise { rising = v > current; current = v }
            case true?:
                if v > current { current = v } else if current - v >= noise { extremes.append(current); rising = false; current = v }
            case false?:
                if v < current { current = v } else if v - current >= noise { extremes.append(current); rising = true; current = v }
            }
        }
        let small = zip(extremes, extremes.dropFirst()).filter { abs($0 - $1) < correctionSize }.count
        return small / 2
    }

    static func distance(_ pts: [TracePoint], _ time: Double) -> Double? {
        guard let first = pts.first, let last = pts.last, time >= first.time, time <= last.time else { return nil }
        let i = max(pts.firstIndex { $0.time >= time } ?? pts.count - 1, 1)
        let a = pts[i - 1], b = pts[i]
        let f = b.time > a.time ? (time - a.time) / (b.time - a.time) : 0
        return a.distance + (b.distance - a.distance) * f
    }

    static func value(_ trace: [DistanceValue], at d: Double) -> Double? {
        guard let first = trace.first, let last = trace.last, d >= first.distance, d <= last.distance else { return nil }
        var lo = 0, hi = trace.count - 1
        while lo < hi {
            let mid = (lo + hi) / 2
            if trace[mid].distance < d { lo = mid + 1 } else { hi = mid }
        }
        guard lo > 0 else { return trace[0].value }
        let a = trace[lo - 1], b = trace[lo]
        let f = b.distance > a.distance ? (d - a.distance) / (b.distance - a.distance) : 0
        return a.value + (b.value - a.value) * f
    }

    /// Keeps distances strictly increasing (the kart standing still repeats them).
    private static func dedupe(_ t: [DistanceValue]) -> [DistanceValue] {
        var out: [DistanceValue] = []
        for p in t where p.distance > (out.last?.distance ?? -1) { out.append(p) }
        return out
    }
}
