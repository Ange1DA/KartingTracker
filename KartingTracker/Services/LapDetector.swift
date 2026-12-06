//
//  LapDetector.swift
//  KartingTracker
//
//  Finds laps in a GPS trace by timing each pass through a virtual finish line ("gate").
//

import Foundation

struct LapDetection {
    let gate: Gate
    /// Unix times at which the kart crossed the gate
    let crossings: [Double]
    /// How the crossings were timed
    var timing: LapTiming = .gps

    /// Time between consecutive crossings. The out-lap before the first crossing
    /// and the in-lap after the last one are partial, so they are not included.
    var lapTimes: [Double] { zip(crossings.dropFirst(), crossings).map { $0 - $1 } }
}

enum LapTiming {
    case gps    // GPS positions crossing the line
    case gyro   // corner pattern from the gyro, placed on the line with GPS (see GyroLaps)
}

enum LapDetector {
    static let halfWidth = 15.0     // m either side of the gate point that still counts
    static let minLapTime = 15.0    // s; ignores GPS jitter re-crossing the line
    static let maxGap = 3.0         // s; don't interpolate across GPS dropouts
    static let maxAccuracy = 20.0   // m; drop poor fixes
    static let minSpeed = 5.0       // m/s; course is unreliable below this

    /// Detects laps. Pass the gate from an earlier session at the same track so
    /// lap times stay comparable; otherwise one is picked from this trace.
    /// With `yaw`, laps are timed by the gyro's corner pattern when it can
    /// (much more precise than GPS positions); GPS alone otherwise.
    static func detect(_ gps: [GPSSample], gate given: Gate? = nil, yaw: YawTrace? = nil) -> LapDetection? {
        if let yaw {
            // Loose limits: the gyro sorts out missed and false crossings
            let pts = usable(gps, maxAccuracy: 50)
            if let gate = given ?? autoGate(pts), let first = pts.first, let last = pts.last {
                let rough = crossings(pts, gate: gate, halfWidth: 30)
                if let times = GyroLaps.crossings(rough, yaw: yaw, from: first.t, to: last.t) {
                    return LapDetection(gate: gate, crossings: times, timing: .gyro)
                }
            }
        }
        let pts = usable(gps, maxAccuracy: maxAccuracy)
        guard pts.count > 1, let gate = given ?? autoGate(pts) else { return nil }
        return LapDetection(gate: gate, crossings: crossings(pts, gate: gate, halfWidth: halfWidth).map(\.t))
    }

    private static func usable(_ gps: [GPSSample], maxAccuracy: Double) -> [GPSSample] {
        gps.filter { $0.hAcc >= 0 && $0.hAcc <= maxAccuracy }.sorted { $0.t < $1.t }
    }

    /// Each pass through the gate, with how far off its time may be (position
    /// error along the track ÷ speed).
    static func crossings(_ pts: [GPSSample], gate: Gate, halfWidth: Double) -> [TimedCrossing] {
        let rad = gate.course * .pi / 180
        let hx = sin(rad), hy = cos(rad)   // heading unit vector (x east, y north)

        var result: [TimedCrossing] = []
        for (a, b) in zip(pts, pts.dropFirst()) where b.t - a.t <= maxGap {
            let pa = local(a, gate), pb = local(b, gate)
            let da = pa.x * hx + pa.y * hy   // distance along heading, before → after the line
            let db = pb.x * hx + pb.y * hy
            guard da < 0, db >= 0 else { continue }

            let f = -da / (db - da)
            let cx = pa.x + (pb.x - pa.x) * f
            let cy = pa.y + (pb.y - pa.y) * f
            guard abs(cx * hy - cy * hx) <= halfWidth else { continue }   // passed beside the line

            let t = a.t + (b.t - a.t) * f
            if let last = result.last, t - last.t < minLapTime { continue }
            let speed = max((max(a.speed, 0) + max(b.speed, 0)) / 2, 3)
            result.append(TimedCrossing(t: t, sigma: max(max(a.hAcc, b.hAcc), 1) / speed))
        }
        return result
    }

    /// Picks a gate on the racing line from the middle of the session, when the
    /// driver is most likely on track rather than in the pits: the most precise
    /// moving fix in the middle third.
    static func autoGate(_ pts: [GPSSample]) -> Gate? {
        let moving = pts.filter { $0.speed > minSpeed && $0.course >= 0 }
        guard !moving.isEmpty else { return nil }
        let third = moving.count / 3
        let middle = moving[third..<max(moving.count - third, third + 1)]
        let s = middle.min { $0.hAcc < $1.hAcc } ?? moving[moving.count / 2]
        return Gate(lat: s.lat, lon: s.lon, course: s.course)
    }

    /// True if the trace passes within `meters` of the gate, i.e. it was recorded at that track.
    static func isNear(_ gate: Gate, _ gps: [GPSSample], within meters: Double = 300) -> Bool {
        gps.contains {
            let p = local($0, gate)
            return (p.x * p.x + p.y * p.y).squareRoot() <= meters
        }
    }

    /// Equirectangular projection to meters around the gate; accurate at track scale.
    private static func local(_ s: GPSSample, _ g: Gate) -> (x: Double, y: Double) {
        let mPerDegLat = 111_320.0
        let mPerDegLon = mPerDegLat * cos(g.lat * .pi / 180)
        return ((s.lon - g.lon) * mPerDegLon, (s.lat - g.lat) * mPerDegLat)
    }
}
