import Foundation
import Testing
@testable import Nearglass

/// Runs `FramePacer` and `FrameFlow` against a model of a moving screen, an encoder and
/// a link with one bottleneck. Time is simulated, so a minute takes a moment and every
/// run is the same.
@Suite struct FlowSimulationTests {
    /// A good link that gets bad for a while.
    private static let drop: [Simulation.Step] = [(0, 50e6), (10, 4e6), (25, 50e6)]

    @Test(arguments: [(delay: 0.002, limit: 0.060), (delay: 0.02, limit: 0.080)], [1.0...1.0, 5...10])
    func picturesStayFreshWhenTheLinkGetsSlow(link: (delay: Double, limit: Double), growth: ClosedRange<Double>) {
        let outcome = Simulation(delay: link.delay, bandwidth: Self.drop, duration: 60, growthAfterSkip: growth).run()
        #expect(outcome.age(0.95, from: 5, to: 10) < link.delay + 0.030)
        #expect(outcome.age(0.95, from: 12, to: 25) < link.limit)
        #expect(outcome.framesPerSecond(from: 12, to: 25) > 50)
        // And the bitrate comes back with the link.
        #expect(outcome.bitrate(at: 9) == 30_000_000)
        #expect(outcome.bitrate(at: 24) < 6_000_000)
        #expect(outcome.bitrate(at: 34) > 25_000_000)
    }

    /// The same link without flow control, to show that the test above tests something.
    @Test func withoutFlowControlPicturesGetSecondsOld() {
        let everything = FrameFlow.Configuration(bitrate: 20_000_000...20_000_000, framesInFlight: 10_000...10_000)
        let outcome = Simulation(flow: everything, bandwidth: Self.drop, duration: 60).run()
        #expect(outcome.age(0.95, from: 12, to: 25) > 5)
    }

    /// The first bitrate is a guess, and here it is twenty times too high.
    @Test(arguments: [1.0...1.0, 5...10])
    func startOnASlowLinkRecoversQuickly(growth: ClosedRange<Double>) {
        let outcome = Simulation(bandwidth: [(0, 1e6)], duration: 60, growthAfterSkip: growth).run()
        #expect(outcome.age(0.95, from: 6, to: 60) < 0.350)
        #expect(outcome.age(0.95, from: 30, to: 60) < outcome.age(0.95, from: 10, to: 30) * 1.2)
        #expect(outcome.framesPerSecond(from: 10, to: 60) > 12)
    }

    @Test func longRoundTripDoesNotCostFrames() {
        let outcome = Simulation(framesPerSecond: 120, delay: 0.06, bandwidth: [(0, 50e6)]).run()
        #expect(outcome.framesPerSecond(from: 5, to: 45) > 110)
        #expect(outcome.age(0.95, from: 5, to: 45) < 0.090)
    }

    @Test func manyKeyframesDoNotStopTheStream() {
        let requests = stride(from: 5.0, to: 45, by: 0.5).map { $0 }
        let outcome = Simulation(bandwidth: [(0, 50e6)], keyframeRequests: requests).run()
        #expect(outcome.framesPerSecond(from: 6, to: 45) > 45)
        #expect(outcome.age(0.95, from: 6, to: 45) < 0.100)
    }

    /// Neither fills the pipe for long, and a lower bitrate would help neither.
    @Test(arguments: [(framesPerSecond: 120, jitter: 0.008), (60, 0.012)])
    func jitterDoesNotLowerTheBitrate(stream: (framesPerSecond: Int, jitter: Double)) {
        let outcome = Simulation(framesPerSecond: stream.framesPerSecond, jitter: stream.jitter, bandwidth: [(0, 1e9)], duration: 20).run()
        #expect(outcome.framesPerSecond(from: 5, to: 20) > Double(stream.framesPerSecond) * 0.95)
        #expect(outcome.bitrate(at: 20) >= 15_000_000)
    }

    @Test(arguments: [24.0, 30], [60, 120])
    func filmGetsItsBitrateBack(picturesPerSecond: Double, framesPerSecond: Int) {
        let outcome = Simulation(
            framesPerSecond: framesPerSecond, picturesPerSecond: picturesPerSecond, bandwidth: [(0, 1e8), (4, 2e6), (7, 1e8)], duration: 30).run()
        #expect(outcome.bitrate(at: 7) < 8_000_000)
        #expect(outcome.bitrate(at: 30) >= 15_000_000)
    }

    @Test func slowEncoderDoesNotLowerTheBitrate() {
        let outcome = Simulation(framesPerSecond: 120, encodingTime: 0.0145, bandwidth: [(0, 200e6)]).run()
        #expect(outcome.bitrate(at: 44) > 25_000_000)
    }
}

/// All times are in seconds.
private struct Simulation {
    typealias Step = (start: Double, bitsPerSecond: Double)

    var flow = FrameFlow.Configuration()
    var framesPerSecond = 60
    /// How many of these pictures really come: a film on a fast screen has fewer.
    var picturesPerSecond: Double?
    /// One way.
    var delay = 0.002
    /// Up to this much more for each frame.
    var jitter = 0.0
    var encodingTime = 0.006
    var bandwidth: [Step]
    var duration = 45.0
    var keyframeRequests: [Double] = []
    /// How many times larger a frame gets when pictures before it were skipped. A coarse
    /// one gets a third of that.
    var growthAfterSkip = 1.0...1.0

    struct Outcome {
        var frames: [(arrival: Double, age: Double)] = []
        var bitrates: [(time: Double, bitrate: Int)] = []

        /// How old pictures were on arrival, as a quantile.
        func age(_ share: Double, from start: Double, to end: Double) -> Double {
            let ages = frames.filter { $0.arrival >= start && $0.arrival < end }.map(\.age).sorted()
            return ages.isEmpty ? .infinity : ages[Int(Double(ages.count - 1) * share)]
        }

        func framesPerSecond(from start: Double, to end: Double) -> Double {
            Double(frames.count { $0.arrival >= start && $0.arrival < end }) / (end - start)
        }

        func bitrate(at time: Double) -> Int {
            bitrates.last { $0.time <= time }?.bitrate ?? 0
        }
    }

    private enum Event {
        case picture
        case keyframeRequest
        case encoded(capture: Double, bits: Double, isKeyframe: Bool)
        case arrival(UInt32, capture: Double)
        case confirmation(UInt32)
    }

    func run() -> Outcome {
        var pacer = FramePacer(flow: FrameFlow(flow, framesPerSecond: framesPerSecond))
        var outcome = Outcome()
        let start = ContinuousClock.now
        var events: [(time: Double, event: Event)] = keyframeRequests.map { ($0, .keyframeRequest) } + [(0, .picture)]
        var pictures = 0, lastEncoded = 0, capture = 0.0
        var encoderIsFreeAt = 0.0, linkIsFreeAt = 0.0
        var lastID: UInt32 = 0
        var noise = Noise(), lastArrival = 0.0
        let rate = picturesPerSecond ?? Double(framesPerSecond)

        func perform(_ action: FramePacer.Action, at time: Double) {
            guard case .encode(let isKeyframe, let isCoarse) = action else { return }
            // Like `H264Encoder`, which gives a picture that comes late a little more.
            let share = min(1.5, Double(framesPerSecond) / rate)
            var bits = Double(pacer.flow.bitrate) / Double(framesPerSecond) * share * noise.next(in: 0.7...1.3)
            if isKeyframe {
                bits *= 12
            } else if pictures - lastEncoded > 1 {
                bits *= max(1, noise.next(in: growthAfterSkip) / (isCoarse ? 3 : 1))
            }
            lastEncoded = pictures
            encoderIsFreeAt = max(time, encoderIsFreeAt) + encodingTime
            events.append((encoderIsFreeAt, .encoded(capture: capture, bits: bits, isKeyframe: isKeyframe)))
        }

        // The first of several events at the same time is the one that was added first.
        while let index = events.indices.min(by: { events[$0].time < events[$1].time }) {
            let (time, event) = events.remove(at: index)
            guard time < duration else { break }
            let now = start + .seconds(time)
            switch event {
            case .picture:
                pictures += 1
                capture = time
                events.append((Double(pictures) / rate, .picture))
                perform(pacer.pictureArrived(at: now), at: time)
            case .keyframeRequest:
                perform(pacer.keyframeRequested(at: now), at: time)
            case .encoded(let capture, let bits, let isKeyframe):
                lastID += 1
                pacer.frameSent(EncodedFrame(
                    id: lastID, captureMicroseconds: 0,
                    parameterSets: isKeyframe ? H264ParameterSets(sequence: Data(), picture: Data()) : nil,
                    data: Data(count: Int(bits / 8))), at: now)
                linkIsFreeAt = transmissionEnd(of: bits, from: max(time, linkIsFreeAt))
                if jitter > 0 { lastArrival = max(lastArrival, linkIsFreeAt + delay + noise.next(in: 0...jitter)) } else { lastArrival = linkIsFreeAt + delay }
                events.append((lastArrival, .arrival(lastID, capture: capture)))
            case .arrival(let id, let capture):
                outcome.frames.append((time, time - capture))
                events.append((time + delay, .confirmation(id)))
            case .confirmation(let id):
                perform(pacer.confirmed(id, at: now).action, at: time)
            }
            outcome.bitrates.append((time, pacer.flow.bitrate))
        }
        return outcome
    }

    private func transmissionEnd(of bits: Double, from start: Double) -> Double {
        var time = start, bits = bits
        for (index, step) in bandwidth.enumerated() {
            let end = index + 1 < bandwidth.count ? bandwidth[index + 1].start : .infinity
            guard time < end else { continue }
            if time + bits / step.bitsPerSecond <= end { return time + bits / step.bitsPerSecond }
            bits -= (end - time) * step.bitsPerSecond
            time = end
        }
        return time
    }

    /// The same numbers in every run.
    private struct Noise {
        private var state: UInt32 = 7

        mutating func next(in range: ClosedRange<Double>) -> Double {
            state = state &* 1_664_525 &+ 1_013_904_223
            return range.lowerBound + (range.upperBound - range.lowerBound) * Double(state >> 16) / 65535
        }
    }
}
