//
//  GyroLaps.swift
//  KartingTracker
//
//  Times laps from the gyro instead of GPS position.
//
//  Every lap has the same pattern of corners, and the gyro measures how fast
//  the kart turns 50 times a second whatever way the phone is carried. Lining
//  each lap's turn-rate pattern up with the others finds the moment the kart
//  is at the same point of the track, to a few hundredths of a second, even
//  when GPS positions are off by 15 m. GPS is still used to place that point
//  on the finish line and to check the result; when the gyro can't time the
//  laps (no motion data, phone loose, too few laps) the caller falls back to GPS.
//

import Accelerate
import Foundation
import simd

/// The kart's turn rate, sampled evenly from the gyro.
struct YawTrace {
    static let rate = 25.0   // Hz

    let t0: Double
    /// °/s, + = turning right, gyro bias removed, lightly smoothed
    let values: [Double]

    var end: Double { t0 + Double(values.count) / Self.rate }

    func index(_ t: Double) -> Double { (t - t0) * Self.rate }
    func time(_ i: Double) -> Double { t0 + i / Self.rate }

    func value(at t: Double) -> Double {
        let x = index(t)
        guard x > 0, !values.isEmpty else { return values.first ?? 0 }
        let i = Int(x)
        guard i + 1 < values.count else { return values.last ?? 0 }
        return values[i] + (values[i + 1] - values[i]) * (x - Double(i))
    }

    init?(recording r: SessionFile) {
        self.init(motion: r.motion, gps: r.gps, mount: r.phoneMount)
    }

    /// nil for recordings without gravity data (older ones) or shorter than a minute.
    init?(motion: [MotionSample], gps: [GPSSample], mount: PhoneMount) {
        var raw: [(t: Double, y: Double)] = []
        raw.reserveCapacity(motion.count)
        for m in motion {
            if let y = Self.kartYaw(m, mount: mount) { raw.append((m.t, y)) }
        }
        raw.sort { $0.t < $1.t }
        guard let first = raw.first, let last = raw.last, last.t - first.t >= 60 else { return nil }

        // Gyro bias: its reading while the kart stands still
        let fixes = gps.sorted { $0.t < $1.t }
        let fixTimes = fixes.map(\.t)
        var still: [Double] = []
        for (i, s) in raw.enumerated() where i % 5 == 0 {
            let j = KartAxes.lowerBound(fixTimes, s.t)
            let near = [j - 1, j].filter { fixes.indices.contains($0) }
                .min { abs(fixes[$0].t - s.t) < abs(fixes[$1].t - s.t) }
            if let near, abs(fixes[near].t - s.t) <= 2, fixes[near].speed < 0.5 { still.append(s.y) }
        }
        let bias = still.count >= 50 ? still.sorted()[still.count / 2] : 0

        // Average into even time steps; short gaps are bridged, long ones count as not turning
        let n = Int((last.t - first.t) * Self.rate) + 1
        var sums = [Double](repeating: 0, count: n), counts = [Int](repeating: 0, count: n)
        for s in raw {
            let i = min(Int((s.t - first.t) * Self.rate), n - 1)
            sums[i] += s.y - bias
            counts[i] += 1
        }
        var v = [Double](repeating: .nan, count: n)
        for i in 0..<n where counts[i] > 0 { v[i] = sums[i] / Double(counts[i]) * 180 / .pi }
        var i = 0
        while i < n {
            guard v[i].isNaN else { i += 1; continue }
            var j = i
            while j < n, v[j].isNaN { j += 1 }
            let before = i > 0 ? v[i - 1] : 0, after = j < n ? v[j] : 0
            let bridge = j - i <= Int(0.5 * Self.rate)
            for k in i..<j {
                v[k] = bridge ? before + (after - before) * Double(k - i + 1) / Double(j - i + 1) : 0
            }
            i = j
        }
        t0 = first.t
        values = Signal.gaussian(v, sigma: 0.1 * Self.rate)
    }

    /// The kart's turn rate (rad/s) from one motion sample: the rotation about
    /// the vertical. On the steering wheel the phone also turns about its own
    /// z axis (the steering column) with the wheel, which is taken out.
    static func kartYaw(_ m: MotionSample, mount: PhoneMount) -> Double? {
        guard let gx = m.grx, let gy = m.gry, let gz = m.grz else { return nil }
        let g = SIMD3(gx, gy, gz)
        let len = simd_length(g)
        guard len > 0.5 else { return nil }
        let down = g / len
        let w = SIMD3(m.gx, m.gy, m.gz)
        let vertical = simd_dot(w, down)
        guard mount == .steeringWheel else { return vertical }
        // Rotation = kart yaw about the vertical + steering about z; solve for the yaw.
        let c = down.z
        guard abs(c) < 0.9 else { return vertical }   // wheel lying flat: can't separate them
        return (vertical - w.z * c) / (1 - c * c)
    }
}

/// A GPS finish-line crossing and how far off its time may be (s).
struct TimedCrossing {
    let t: Double
    let sigma: Double
}

enum GyroLaps {
    /// Laps whose pattern matches worse than this (correlation, 0…1) aren't timed by the gyro
    static let minMatch = 0.5
    static let minPeriod = 15.0, maxPeriod = 240.0

    /// Finish-line crossing times between `from` and `to`, or nil when the gyro
    /// can't time these laps. `gps` are crossings found from GPS positions
    /// (may be imprecise, missing laps or include false ones).
    static func crossings(_ gps: [TimedCrossing], yaw: YawTrace,
                          from: Double, to: Double) -> [Double]? {
        let y = yaw.values, r = YawTrace.rate
        let lo = max(0, Int(yaw.index(from))), hi = min(y.count, Int(yaw.index(to)) + 1)
        guard !gps.isEmpty, hi - lo > Int(2 * minPeriod * r),
              let period = lapPeriod(y, lo: lo, hi: hi) else { return nil }
        let n = Int((period * r).rounded())

        // One lap starting at the most precise GPS crossing is the first pattern to look for
        guard let anchor = gps
            .filter({ let i = Int(yaw.index($0.t)); return i >= lo && i + n <= hi })
            .min(by: { $0.sigma < $1.sigma }) else { return nil }
        let a = Int(yaw.index(anchor.t).rounded())
        let minGap = Int(0.6 * Double(n))
        var starts = scan(y, lo: lo, hi: hi, template: Array(y[a..<(a + n)]), minGap: minGap)
        guard starts.count >= 2 else { return nil }

        // Average of the matched laps: less noise than one lap, then look again
        if let avg = average(y, at: starts.filter { $0.corr >= 0.6 }.map { Int($0.i.rounded()) },
                             from: 0, length: n, lo: lo, hi: hi) {
            starts = scan(y, lo: lo, hi: hi, template: avg, minGap: minGap)
        }

        // Whole-lap matching is thrown off when a lap is faster or slower overall,
        // so refine on the stretch around the line itself
        let w = Int(min(6, period / 5) * r), search = Int(min(3, period / 4) * r)
        for _ in 0..<2 { starts = refineLocal(y, starts, half: w, search: search, lo: lo, hi: hi) }

        // A whole lap has to follow a match for the scan to find it, so the line
        // crossing that ends the last lap (and any lap cut short by the recording)
        // is only found here: look one lap further at each end, on the stretch
        // around the line alone.
        starts = extend(y, starts, period: Double(n), half: w, search: search, lo: lo, hi: hi)

        let good = starts.filter { $0.corr >= minMatch }
        guard good.count >= 2, median(good.map(\.corr)) >= 0.55 else { return nil }
        var times = good.map { yaw.time($0.i) }

        // The gyro finds the same point every lap; GPS says how far that point is from the line
        var offsets: [(d: Double, w: Double)] = []
        for c in gps {
            guard let t = times.min(by: { abs($0 - c.t) < abs($1 - c.t) }),
                  abs(c.t - t) < period / 2 else { continue }
            offsets.append((c.t - t, 1 / (c.sigma * c.sigma)))
        }
        guard let delta = consensus(offsets, tolerance: 1.5) else { return nil }
        // (Lap times come from the gyro alone: averaging GPS crossings in made them
        // worse in tests, as 1 Hz fixes on a curve are off by more than they claim.)
        times = times.map { $0 + delta }
        return times.filter { $0 >= from && $0 <= to }.sorted()
    }

    // MARK: Steps

    /// Lap length in seconds: the delay at which the turn rate best repeats itself.
    static func lapPeriod(_ y: [Double], lo: Int, hi: Int) -> Double? {
        let r = YawTrace.rate
        let step = 5   // search at 5 Hz, then refine at full rate
        var x = stride(from: lo, to: hi - step + 1, by: step).map { i in
            y[i..<(i + step)].reduce(0, +) / Double(step)
        }
        let mean = x.reduce(0, +) / Double(max(x.count, 1))
        x = x.map { $0 - mean }
        let rs = r / Double(step)
        let minLag = Int(minPeriod * rs), maxLag = min(Int(maxPeriod * rs), x.count / 2)
        guard maxLag > minLag else { return nil }
        let variance = dot(x, x, 0, 0, x.count) / Double(x.count)
        guard variance > 0 else { return nil }

        func corr(_ v: [Double], _ lag: Int, _ variance: Double) -> Double {
            dot(v, v, 0, lag, v.count - lag) / Double(v.count - lag) / variance
        }
        let ac = (minLag...maxLag).map { corr(x, $0, variance) }
        guard let peak = ac.max(), peak >= 0.3 else { return nil }
        // First clear peak, so two laps aren't mistaken for one
        var lag = minLag + ac.firstIndex(of: peak)!
        for i in 1..<(ac.count - 1) where ac[i] >= 0.85 * peak && ac[i] >= ac[i - 1] && ac[i] >= ac[i + 1] {
            lag = minLag + i
            break
        }

        // Refine at full rate within ±1 s
        var full = Array(y[lo..<hi])
        let m = full.reduce(0, +) / Double(full.count)
        full = full.map { $0 - m }
        let fv = dot(full, full, 0, 0, full.count) / Double(full.count)
        let center = lag * step
        let range = max(center - Int(r), 1)...min(center + Int(r), full.count / 2)
        guard !range.isEmpty, let best = range.max(by: { corr(full, $0, fv) < corr(full, $1, fv) })
        else { return Double(lag) / rs }
        return Double(best) / r
    }

    struct Match {
        var i: Double     // index into the yaw trace where the pattern starts
        var corr: Double
    }

    /// Normalized cross-correlation of `template` along y[lo..<hi]; the best
    /// non-overlapping matches, in time order.
    static func scan(_ y: [Double], lo: Int, hi: Int, template: [Double], minGap: Int) -> [Match] {
        let n = template.count
        let count = hi - lo - n + 1
        guard n > 1, count > 0, let tpl = normalized(template) else { return [] }
        var num = [Double](repeating: 0, count: count)
        y.withUnsafeBufferPointer { yp in
            vDSP_convD(yp.baseAddress! + lo, 1, tpl, 1, &num, 1, vDSP_Length(count), vDSP_Length(n))
        }
        var s = [Double](repeating: 0, count: hi - lo + 1), s2 = s
        for i in 0..<(hi - lo) {
            s[i + 1] = s[i] + y[lo + i]
            s2[i + 1] = s2[i] + y[lo + i] * y[lo + i]
        }
        var c = [Double](repeating: 0, count: count)
        for i in 0..<count {
            let sum = s[i + n] - s[i], sq = s2[i + n] - s2[i]
            let den = (sq - sum * sum / Double(n)).squareRoot()
            c[i] = den > 1e-9 ? num[i] / den : 0
        }

        let peaks = (1..<max(count - 1, 1)).filter { c[$0] >= minMatch && c[$0] >= c[$0 - 1] && c[$0] >= c[$0 + 1] }
            .sorted { c[$0] > c[$1] }
        var chosen: [Int] = []
        for p in peaks where chosen.allSatisfy({ abs($0 - p) >= minGap }) { chosen.append(p) }
        return chosen.sorted().map { p in
            Match(i: Double(lo + p) + subSample(c, p), corr: c[p])
        }
    }

    /// Re-aligns every match on the stretch ±`half` samples around its start,
    /// against the average of that stretch over all good matches.
    static func refineLocal(_ y: [Double], _ matches: [Match], half: Int, search: Int,
                            lo: Int, hi: Int) -> [Match] {
        let at = matches.filter { $0.corr >= 0.6 }.map { Int($0.i.rounded()) }
        guard let avg = average(y, at: at, from: -half, length: 2 * half, lo: lo, hi: hi),
              let tpl = normalized(avg) else { return matches }
        let n = tpl.count
        return matches.map { m in
            let center = Int(m.i.rounded())
            var scores: [(start: Int, corr: Double)] = []
            for s in (center - search)...(center + search) {
                let a = s - half
                guard a >= lo, a + n <= hi else { continue }
                var sum = 0.0, sq = 0.0, num = 0.0
                for k in 0..<n {
                    let v = y[a + k]
                    sum += v; sq += v * v; num += v * tpl[k]
                }
                let den = (sq - sum * sum / Double(n)).squareRoot()
                scores.append((s, den > 1e-9 ? num / den : 0))
            }
            guard let bestIndex = scores.indices.max(by: { scores[$0].corr < scores[$1].corr }),
                  bestIndex > 0, bestIndex < scores.count - 1 else { return m }   // at the search edge: keep
            let c = scores.map(\.corr)
            return Match(i: Double(scores[bestIndex].start) + subSample(c, bestIndex),
                         corr: scores[bestIndex].corr)
        }
    }

    /// When the kart is at the same point of the track as at `reference`, near
    /// `guess`: matches the turn rate ±`half` s around that point. nil if it
    /// doesn't match well.
    static func samePoint(as reference: Double, near guess: Double, yaw: YawTrace,
                          half: Double = 4, search: Double = 3) -> Double? {
        let y = yaw.values, r = YawTrace.rate
        let h = Int(half * r), sr = Int(search * r)
        let a = Int(yaw.index(reference).rounded()) - h
        guard a >= 0, a + 2 * h <= y.count, let tpl = normalized(Array(y[a..<(a + 2 * h)])) else { return nil }
        let center = Int(yaw.index(guess).rounded())
        var scores: [(start: Int, corr: Double)] = []
        for s in (center - sr)...(center + sr) {
            let b = s - h
            guard b >= 0, b + 2 * h <= y.count else { continue }
            var sum = 0.0, sq = 0.0, num = 0.0
            for k in 0..<(2 * h) {
                let v = y[b + k]
                sum += v; sq += v * v; num += v * tpl[k]
            }
            let den = (sq - sum * sum / Double(2 * h)).squareRoot()
            scores.append((s, den > 1e-9 ? num / den : 0))
        }
        guard let i = scores.indices.max(by: { scores[$0].corr < scores[$1].corr }),
              scores[i].corr >= minMatch, i > 0, i < scores.count - 1 else { return nil }
        return yaw.time(Double(scores[i].start) + subSample(scores.map(\.corr), i))
    }

    /// Adds matches one lap before the first and after the last while the
    /// stretch around the line still matches.
    static func extend(_ y: [Double], _ matches: [Match], period: Double, half: Int, search: Int,
                       lo: Int, hi: Int) -> [Match] {
        var result = matches
        for forward in [true, false] {
            while true {
                guard let edge = forward ? result.last : result.first else { break }
                let guess = edge.i + (forward ? period : -period)
                let start = Int(guess.rounded())
                guard start - half >= lo, start + half <= hi else { break }
                let refined = refineLocal(y, result + [Match(i: guess, corr: 0)],
                                          half: half, search: search, lo: lo, hi: hi).last!
                guard refined.corr >= minMatch, abs(refined.i - guess) < Double(search) else { break }
                if forward { result.append(refined) } else { result.insert(refined, at: 0) }
            }
        }
        return result
    }

    // MARK: Helpers

    static func average(_ y: [Double], at starts: [Int], from offset: Int, length n: Int,
                        lo: Int, hi: Int) -> [Double]? {
        var sum = [Double](repeating: 0, count: n), used = 0
        for s in starts where s + offset >= lo && s + offset + n <= hi {
            for k in 0..<n { sum[k] += y[s + offset + k] }
            used += 1
        }
        return used >= 2 ? sum.map { $0 / Double(used) } : nil
    }

    /// Zero mean, unit length
    static func normalized(_ x: [Double]) -> [Double]? {
        let m = x.reduce(0, +) / Double(x.count)
        let c = x.map { $0 - m }
        let norm = c.map { $0 * $0 }.reduce(0, +).squareRoot()
        return norm > 1e-9 ? c.map { $0 / norm } : nil
    }

    /// Fractional offset of a peak from a parabola through its neighbours.
    static func subSample(_ c: [Double], _ i: Int) -> Double {
        guard i > 0, i + 1 < c.count else { return 0 }
        let d = c[i - 1] - 2 * c[i] + c[i + 1]
        return abs(d) > 1e-12 ? max(-0.5, min(0.5, 0.5 * (c[i - 1] - c[i + 1]) / d)) : 0
    }

    static func dot(_ a: [Double], _ b: [Double], _ ia: Int, _ ib: Int, _ n: Int) -> Double {
        guard n > 0 else { return 0 }
        var result = 0.0
        a.withUnsafeBufferPointer { ap in
            b.withUnsafeBufferPointer { bp in
                vDSP_dotprD(ap.baseAddress! + ia, 1, bp.baseAddress! + ib, 1, &result, vDSP_Length(n))
            }
        }
        return result
    }

    static func median(_ x: [Double]) -> Double {
        let s = x.sorted()
        return s.isEmpty ? 0 : s[s.count / 2]
    }

    /// The offset most GPS crossings agree on (within `tolerance` s), averaged
    /// over those that agree. False crossings (GPS jitter near the pits, a
    /// parallel straight) rarely agree with each other, so they can't move it.
    static func consensus(_ x: [(d: Double, w: Double)], tolerance: Double) -> Double? {
        var best: (support: Double, value: Double)?
        for candidate in x {
            let near = x.filter { abs($0.d - candidate.d) <= tolerance }
            // count each crossing once, then weight by precision to break ties
            let support = Double(near.count) + near.map(\.w).reduce(0, +) / (x.map(\.w).reduce(0, +) + 1e-9)
            if best == nil || support > best!.support {
                best = (support, weightedMedian(near) ?? candidate.d)
            }
        }
        return best?.value
    }

    static func weightedMedian(_ x: [(d: Double, w: Double)]) -> Double? {
        let s = x.sorted { $0.d < $1.d }
        let total = s.map(\.w).reduce(0, +)
        guard total > 0 else { return nil }
        var acc = 0.0
        for v in s {
            acc += v.w
            if acc >= total / 2 { return v.d }
        }
        return s.last?.d
    }
}

/// Small signal-processing helpers.
enum Signal {
    static func gaussian(_ x: [Double], sigma: Double) -> [Double] {
        guard sigma > 0, x.count > 2 else { return x }
        let radius = Int((3 * sigma).rounded(.up))
        let kernel = (-radius...radius).map { exp(-Double($0 * $0) / (2 * sigma * sigma)) }
        let n = x.count
        return (0..<n).map { i in
            var sum = 0.0, wsum = 0.0
            for (k, w) in kernel.enumerated() {
                let j = i + k - radius
                guard j >= 0, j < n else { continue }
                sum += x[j] * w
                wsum += w
            }
            return sum / wsum
        }
    }

    /// Unwraps an angle series in degrees so it has no jumps of ±360.
    static func unwrap(_ a: [Double]) -> [Double] {
        guard var prev = a.first else { return [] }
        var offset = 0.0
        return a.map { v in
            var d = v + offset - prev
            while d > 180 { offset -= 360; d -= 360 }
            while d < -180 { offset += 360; d += 360 }
            prev = v + offset
            return prev
        }
    }
}
