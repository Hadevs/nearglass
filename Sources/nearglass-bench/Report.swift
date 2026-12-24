#if os(macOS)
import Foundation
import Nearglass

struct Report {
    let options: Options
    let screen: ScreenInfo
    let start: Double
    let end: Double
    /// When the clock was drawn.
    let draws: [Double]
    let frames: [MeasuringSink.Frame]

    /// How long the clock stood still. Pictures from that time look older than they are.
    var longestPause: Double {
        zip([start] + draws, draws + [end]).map { $1 - $0 }.max() ?? 0
    }

    var text: String {
        var lines = [
            "video       \(screen.pixelSize.width)x\(screen.pixelSize.height), \(options.isCalm ? "calm" : "busy"), flow control \(options.hasFlow ? "on" : "off")",
            "window      drawn at \(number(Double(draws.count) / (end - start))) fps, longest pause \(number(longestPause * 1000)) ms",
        ]
        if let megabits = options.linkMegabits {
            let third = (end - start) / 3
            lines += [
                section("before", from: start, to: start + third),
                section("\(number(megabits)) Mbit/s", from: start + third, to: end - third),
                section("after", from: end - third, to: end),
            ]
        } else {
            lines.append(section("stream", from: start, to: end))
        }
        return lines.joined(separator: "\n")
    }

    var csv: String {
        "seconds,age_ms,bytes,keyframe\n" + frames.map { frame in
            String(format: "%.4f,%@,%d,%d\n", frame.time - start, frame.age.map { String(format: "%.1f", $0) } ?? "", frame.bytes, frame.isKeyframe ? 1 : 0)
        }.joined()
    }

    private func section(_ title: String, from start: Double, to end: Double) -> String {
        let frames = frames.filter { $0.time >= start && $0.time < end }
        let ages = frames.compactMap(\.age).sorted()
        func quantile(_ share: Double) -> String {
            ages.isEmpty ? "-" : number(ages[Int(Double(ages.count - 1) * share)])
        }
        let megabits = Double(frames.reduce(0) { $0 + $1.bytes }) * 8 / (end - start) / 1_000_000
        return title.padding(toLength: 12, withPad: " ", startingAt: 0)
            + "\(number(Double(frames.count) / (end - start))) fps, \(number(megabits)) Mbit/s, "
            + "drawn to decoded ms: p50 \(quantile(0.5)), p95 \(quantile(0.95)), p99 \(quantile(0.99)), max \(quantile(1))"
            + (ages.count < frames.count ? ", \(frames.count - ages.count) unreadable" : "")
    }

    private func number(_ value: Double) -> String { String(format: "%.1f", value) }
}
#endif
