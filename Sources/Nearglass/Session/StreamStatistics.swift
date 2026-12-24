import Foundation
import os

/// How a stream is doing, over the last second or so.
public struct StreamStatistics: Equatable, Sendable {
    public var framesPerSecond = 0.0
    /// What the video really uses.
    public var bitsPerSecond = 0
    /// Time for a message to the other side and back.
    public var roundTrip: Duration?

    public init() {}
}

/// Counts frames for `StreamStatistics`.
struct RateMeter {
    private static let window: Duration = .seconds(1)
    private var frames: [(time: ContinuousClock.Instant, bytes: Int)] = []

    mutating func add(bytes: Int, at now: ContinuousClock.Instant = .now) {
        frames.append((now, bytes))
        // Not for every frame: with a great many of them that would take longer than showing them.
        if let first = frames.first, first.time.duration(to: now) > Self.window * 2 { trim(at: now) }
    }

    mutating func rates(at now: ContinuousClock.Instant = .now) -> (framesPerSecond: Double, bitsPerSecond: Int) {
        trim(at: now)
        return (Double(frames.count), frames.reduce(0) { $0 + $1.bytes } * 8)
    }

    private mutating func trim(at now: ContinuousClock.Instant) {
        frames.removeAll { $0.time.duration(to: now) > Self.window }
    }
}
