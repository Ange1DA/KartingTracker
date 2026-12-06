import SwiftUI
import Charts

/// Steering angle along the lap for the chosen lap and the best lap.
struct SteeringChart: View {
    let lap: LapTrace
    let best: LapTrace
    let steering: SteeringAnalysis

    var body: some View {
        Chart {
            RuleMark(y: .value("Straight", 0)).foregroundStyle(Color.secondary.opacity(0.4))
            series(best, name: "Best · \(best.label)")
            if lap.number != best.number {
                series(lap, name: lap.label)
            }
        }
        .chartXScale(domain: 0...max(best.length, 1))
        .chartXAxisLabel("Distance (m)")
        .chartYAxisLabel("° (+ right)")
        .chartForegroundStyleScale(range: [Color.yellow, Color.accentColor])
        .frame(height: 200)
    }

    /// Distances are scaled to the best lap's length so both laps line up.
    private func series(_ trace: LapTrace, name: String) -> some ChartContent {
        let points = steering.laps[trace.number]?.trace ?? []
        let scale = trace.length > 0 ? best.length / trace.length : 1
        return ForEach(points.indices, id: \.self) { i in
            LineMark(x: .value("Distance", points[i].distance * scale),
                     y: .value("Steering", points[i].value))
                .foregroundStyle(by: .value("Lap", name))
        }
    }
}

/// Per lap: small corrections, how far the steering is from the best lap's,
/// and under/oversteer.
struct SteeringTable: View {
    let laps: [LapTrace]
    let best: LapTrace
    let steering: SteeringAnalysis

    var body: some View {
        Grid(alignment: .trailing, horizontalSpacing: 14, verticalSpacing: 6) {
            GridRow {
                Text("Lap").gridColumnAlignment(.leading)
                Text("Corrections")
                Text("vs best")
                Text("Understeer")
            }
            .font(.caption.bold())
            .foregroundStyle(.secondary)
            ForEach(laps) { lap in
                let s = steering.laps[lap.number]
                GridRow {
                    Text(lap.shortLabel).gridColumnAlignment(.leading)
                        .fontWeight(lap.number == best.number ? .bold : .regular)
                    Text(s.map { "\($0.corrections)" } ?? "–")
                    Text(lap.number == best.number ? "best"
                         : steering.difference(lap.number, from: best.number,
                                               lengths: (lap.length, best.length))
                            .map { String(format: "%.1f°", $0) } ?? "–")
                    Text(s?.understeer.map { String(format: "%+.0f%%", $0) } ?? "–")
                        .foregroundStyle(color(s?.understeer))
                }
                .monospacedDigit()
            }
        }
        .font(.callout)
    }

    private func color(_ u: Double?) -> Color {
        guard let u else { return .secondary }
        if u > 8 { return .orange }
        if u < -8 { return .purple }
        return .primary
    }
}

/// Average steering along the lap, shaded by how much it varies between laps.
struct SteeringVariationChart: View {
    let bands: [SteeringAnalysis.Band]

    var body: some View {
        Chart {
            ForEach(bands) { b in
                AreaMark(x: .value("Distance", b.distance),
                         yStart: .value("Low", b.mean - b.spread),
                         yEnd: .value("High", b.mean + b.spread))
                    .foregroundStyle(Color.accentColor.opacity(0.25))
                LineMark(x: .value("Distance", b.distance), y: .value("Average", b.mean))
                    .foregroundStyle(Color.accentColor)
            }
        }
        .chartXAxisLabel("Distance (m)")
        .chartYAxisLabel("° (+ right)")
        .frame(height: 180)
    }
}

/// Steering against how tightly the kart actually turns. The line is the
/// session's usual relation; above it = more lock than usual (understeer).
struct SteeringTurnChart: View {
    let steering: SteeringAnalysis

    var body: some View {
        let points = steering.scatter
        let turns = points.map(\.turn)
        let lineEnds = [min(turns.min() ?? -1, 0), max(turns.max() ?? 1, 0)]
        Chart {
            ForEach(points.indices, id: \.self) { i in
                PointMark(x: .value("Turning", points[i].turn), y: .value("Steering", points[i].steer))
                    .symbolSize(8)
                    .foregroundStyle(Color.accentColor.opacity(0.3))
            }
            ForEach(lineEnds, id: \.self) { t in
                LineMark(x: .value("Turning", t), y: .value("Steering", steering.gain * t),
                         series: .value("Series", "Usual"))
                    .foregroundStyle(Color.orange)
            }
        }
        .chartXAxisLabel("Kart turning (° per m, + right)")
        .chartYAxisLabel("Steering °")
        .frame(height: 220)
    }
}
