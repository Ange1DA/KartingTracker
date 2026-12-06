//
//  TrackFusion.swift
//  KartingTracker
//
//  Lap paths from the gyro and GPS together, for the track map.
//
//  GPS positions come once a second and can be off by 15 m or more, while the
//  gyro (which way the kart points) and GPS speed (measured from the signal's
//  Doppler shift, accurate even when positions aren't) draw a lap's shape
//  smoothly 25 times a second, but drift. So:
//   1. Dead reckoning: add up speed × heading into a path. A lap turns exactly
//      360° and ends where it started, which removes most of the drift.
//   2. Every lap starts at the finish line pointing the same way, so all laps
//      share one frame. One rotation + shift places them all onto every GPS
//      fix of the session at once (trusting precise fixes more): hundreds of
//      fixes average out GPS errors far better than one lap's sixty.
//   3. Each lap is then pulled toward its own GPS fixes where they are
//      precise; where they aren't, its shape is left alone.
//

import Foundation

enum TrackFusion {
    static let step = 0.2           // s between output points
    static let smoothing = 4.0      // s; GPS corrections are spread over this long
    static let shapeError = 3.0     // m; how far the dead-reckoned shape is trusted

    struct Point {
        let t: Double
        let lat: Double
        let lon: Double
    }

    /// Paths for laps given as (start, end) times; nil for a lap that can't be
    /// fused (then use GPS alone for it).
    static func laps(_ windows: [(start: Double, end: Double)],
                     gps: [GPSSample], yaw: YawTrace) -> [[Point]?] {
        let fixes = gps.filter { $0.hAcc >= 0 }.sorted { $0.t < $1.t }
        guard let ref = fixes.first(where: { $0.hAcc <= 30 }) ?? fixes.first else {
            return windows.map { _ in nil }
        }
        let frame = Frame(lat: ref.lat, lon: ref.lon)
        let fixTimes = fixes.map(\.t)
        let paths = windows.map { deadReckon(from: $0.start, to: $0.end, fixes, fixTimes, yaw) }

        // Pairs of dead-reckoned point ↔ GPS fix
        func pairs(_ p: Path) -> [Pair] {
            fixes.filter { $0.t >= p.start - 0.5 && $0.t <= p.end + 0.5 }.map { f in
                let d = p.at(f.t)
                let q = frame.local(f.lat, f.lon)
                return Pair(t: f.t, px: d.0, py: d.1, qx: q.0, qy: q.1, w: 1 / pow(max(f.hAcc, 1.5), 2))
            }
        }
        // Closed laps share one placement; anything else is placed on its own
        let shared = fit(paths.compactMap { $0 }.filter(\.isLap).flatMap(pairs))

        return paths.map { path in
            guard let path else { return nil }
            let own = pairs(path)
            guard let place = path.isLap ? shared : fit(own) else { return nil }
            return pulled(path, place, own, frame)
        }
    }

    // MARK: Steps

    struct Path {
        let start, end: Double
        let x, y: [Double]   // m, east / north before placing
        let isLap: Bool

        func at(_ t: Double) -> (Double, Double) {
            let i = (t - start) * YawTrace.rate
            let j = min(max(Int(i), 0), x.count - 2)
            let f = min(max(i - Double(j), 0), 1)
            return (x[j] + (x[j + 1] - x[j]) * f, y[j] + (y[j + 1] - y[j]) * f)
        }
    }

    private static func deadReckon(from start: Double, to end: Double,
                                   _ fixes: [GPSSample], _ fixTimes: [Double],
                                   _ yaw: YawTrace) -> Path? {
        guard end - start > 5, start >= yaw.t0, end <= yaw.end else { return nil }
        let dt = 1 / YawTrace.rate
        let n = Int(((end - start) / dt).rounded(.down)) + 1
        let times = (0..<n).map { start + Double($0) * dt }
        var heading = [Double](repeating: 0, count: n)
        for i in 1..<n { heading[i] = heading[i - 1] + yaw.value(at: times[i]) * dt }
        let turned = heading[n - 1]
        let loops = (turned / 360).rounded()
        let isLap = loops != 0 && abs(turned - loops * 360) < 90
        if isLap {   // remove gyro drift so the lap turns exactly ±360°
            let error = turned - loops * 360
            for i in 0..<n { heading[i] -= error * Double(i) / Double(n - 1) }
        }
        var x = [Double](repeating: 0, count: n), y = x
        for i in 1..<n {
            let v = speed(at: times[i], fixes, fixTimes)
            let h = heading[i] * .pi / 180
            x[i] = x[i - 1] + v * sin(h) * dt
            y[i] = y[i - 1] + v * cos(h) * dt
        }
        if isLap {   // and ends where it started
            let ex = x[n - 1], ey = y[n - 1]
            for i in 0..<n {
                let f = Double(i) / Double(n - 1)
                x[i] -= ex * f; y[i] -= ey * f
            }
        }
        return Path(start: start, end: end, x: x, y: y, isLap: isLap)
    }

    struct Pair { let t, px, py, qx, qy, w: Double }

    /// Rotation about the dead-reckoned centre and the shift that best line it
    /// up with the GPS fixes (weighted 2D Procrustes).
    struct Placement {
        let pcx, pcy, qcx, qcy, cos, sin: Double
        func apply(_ px: Double, _ py: Double) -> (Double, Double) {
            let ax = px - pcx, ay = py - pcy
            return (qcx + cos * ax - sin * ay, qcy + sin * ax + cos * ay)
        }
    }

    private static func fit(_ pairs: [Pair]) -> Placement? {
        guard pairs.count >= 5 else { return nil }
        let wsum = pairs.map(\.w).reduce(0, +)
        guard wsum > 0 else { return nil }
        func mean(_ k: KeyPath<Pair, Double>) -> Double { pairs.map { $0[keyPath: k] * $0.w }.reduce(0, +) / wsum }
        let pcx = mean(\.px), pcy = mean(\.py), qcx = mean(\.qx), qcy = mean(\.qy)
        var dot = 0.0, cross = 0.0
        for p in pairs {
            let ax = p.px - pcx, ay = p.py - pcy, bx = p.qx - qcx, by = p.qy - qcy
            dot += p.w * (ax * bx + ay * by)
            cross += p.w * (ax * by - ay * bx)
        }
        let angle = atan2(cross, dot)
        return Placement(pcx: pcx, pcy: pcy, qcx: qcx, qcy: qcy, cos: Foundation.cos(angle), sin: Foundation.sin(angle))
    }

    /// The placed path, pulled smoothly toward its GPS fixes by how precise they are.
    private static func pulled(_ path: Path, _ place: Placement, _ pairs: [Pair], _ frame: Frame) -> [Point] {
        let residuals = pairs.map { p -> (t: Double, rx: Double, ry: Double, w: Double) in
            let q = place.apply(p.px, p.py)
            return (p.t, p.qx - q.0, p.qy - q.1, p.w)
        }
        let prior = 1 / (shapeError * shapeError)
        var times = Array(stride(from: path.start, to: path.end, by: step))
        times.append(path.end)   // last point exactly on the line, so sector times add up
        return times.map { t in
            let p = path.at(t)
            var q = place.apply(p.0, p.1)
            var sx = 0.0, sy = 0.0, sw = prior
            for r in residuals {
                let d = (r.t - t) / smoothing
                guard abs(d) < 3 else { continue }
                let k = exp(-0.5 * d * d) * r.w
                sx += k * r.rx; sy += k * r.ry; sw += k
            }
            q.0 += sx / sw; q.1 += sy / sw
            let ll = frame.latLon(q.0, q.1)
            return Point(t: t, lat: ll.0, lon: ll.1)
        }
    }

    /// Metres east / north around a reference point.
    struct Frame {
        let lat, lon, mLat, mLon: Double
        init(lat: Double, lon: Double) {
            self.lat = lat; self.lon = lon
            mLat = 111_320
            mLon = mLat * Foundation.cos(lat * .pi / 180)
        }
        func local(_ la: Double, _ lo: Double) -> (Double, Double) { ((lo - lon) * mLon, (la - lat) * mLat) }
        func latLon(_ x: Double, _ y: Double) -> (Double, Double) { (lat + y / mLat, lon + x / mLon) }
    }

    /// GPS speed (m/s) at `t`, interpolated; unknown speed counts as standing still.
    static func speed(at t: Double, _ fixes: [GPSSample], _ times: [Double]) -> Double {
        guard !fixes.isEmpty else { return 0 }
        let i = KartAxes.lowerBound(times, t)
        if i == 0 { return max(fixes[0].speed, 0) }
        if i >= fixes.count { return max(fixes[fixes.count - 1].speed, 0) }
        let a = fixes[i - 1], b = fixes[i]
        let f = b.t > a.t ? (t - a.t) / (b.t - a.t) : 0
        return max(a.speed, 0) + (max(b.speed, 0) - max(a.speed, 0)) * f
    }
}
