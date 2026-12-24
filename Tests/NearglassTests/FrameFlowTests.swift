import Foundation
import Testing
@testable import Nearglass

@Suite struct FrameFlowTests {
    private let start = ContinuousClock.now

    private func time(_ seconds: Double) -> ContinuousClock.Instant { start + .seconds(seconds) }

    /// Sends a frame and confirms it after `roundTrip`.
    @discardableResult
    private func exchange(
        _ flow: inout FrameFlow, id: UInt32, at seconds: Double, roundTrip: Double = 0.005, bytes: Int = 20_000, isKeyframe: Bool = false
    ) -> FrameFlow.Confirmation {
        let isOpen = flow.reserve(at: time(seconds))
        #expect(isOpen)
        flow.sent(id, byteCount: bytes, isKeyframe: isKeyframe, at: time(seconds))
        return flow.confirm(id, at: time(seconds + roundTrip))
    }

    // MARK: - Frames in flight

    @Test func pipeClosesAtTheLimitAndOpensWithAConfirmation() {
        var flow = FrameFlow(.init(framesInFlight: 2...2))
        for id in 1...2 as ClosedRange<UInt32> {
            let isOpen = flow.reserve(at: time(0))
            #expect(isOpen)
            flow.sent(id, byteCount: 1000, isKeyframe: false, at: time(0))
        }
        let isStillOpen = flow.reserve(at: time(0.01))
        #expect(!isStillOpen && !flow.isOpen)
        flow.confirm(1, at: time(0.02))
        #expect(flow.isOpen && flow.framesInFlight == 1)
    }

    @Test func aConfirmationCoversTheFramesBeforeIt() {
        var flow = FrameFlow()
        for id in 1...5 as ClosedRange<UInt32> { flow.sent(id, byteCount: 1000, isKeyframe: false, at: time(0)) }
        flow.confirm(4, at: time(0.01))
        #expect(flow.framesInFlight == 1 && flow.isInFlight(5) && !flow.isInFlight(3))
    }

    @Test(arguments: [0, 9, 100, UInt32.max])
    func idsThatAreNotInFlightAreIgnored(id: UInt32) {
        var flow = FrameFlow()
        exchange(&flow, id: 9, at: 0)
        flow.sent(10, byteCount: 1000, isKeyframe: false, at: time(0.1))
        #expect(flow.confirm(id, at: time(0.2)) == FrameFlow.Confirmation())
        #expect(flow.framesInFlight == 1)
    }

    @Test func idsMayWrapAround() {
        var flow = FrameFlow()
        for id in [UInt32.max - 1, .max, 0, 1] { flow.sent(id, byteCount: 1000, isKeyframe: false, at: time(0)) }
        flow.confirm(0, at: time(0.01))
        #expect(flow.framesInFlight == 1 && flow.isInFlight(1))
    }

    @Test func reservedPlacesCountUntilTheyAreSentOrReleased() {
        var flow = FrameFlow(.init(framesInFlight: 2...2))
        let places = (0..<3).map { _ in flow.reserve(at: time(0)) }
        #expect(places == [true, true, false])
        flow.release()
        #expect(flow.framesInFlight == 1)
        flow.sent(1, byteCount: 1000, isKeyframe: false, at: time(0))
        #expect(flow.framesInFlight == 1)
        flow.release()
        #expect(flow.framesInFlight == 1, "nothing is left to give back")
    }

    @Test func historyIsBoundedWithoutConfirmations() {
        var flow = FrameFlow()
        for id in 1...2000 as ClosedRange<UInt32> { flow.sent(id, byteCount: 1000, isKeyframe: false, at: time(0)) }
        #expect(flow.framesInFlight <= 256)
    }

    @Test func limitGrowsWithTheRoundTripOfTheEmptyLink() {
        var flow = FrameFlow(framesPerSecond: 60)
        var next: UInt32 = 1, waiting: [(id: UInt32, due: Double)] = []
        for step in 0..<240 {
            let now = Double(step) / 60
            while let first = waiting.first, first.due <= now {
                flow.confirm(first.id, at: time(first.due))
                waiting.removeFirst()
            }
            guard flow.reserve(at: time(now)) else { continue }
            flow.sent(next, byteCount: 5000, isKeyframe: false, at: time(now))
            waiting.append((next, now + 0.1))
            next += 1
        }
        #expect(flow.limit == 7, "100 ms are six frames, and one more")
    }

    // MARK: - Bitrate

    @Test func bitrateGrowsWhileTheContentNeedsIt() {
        var flow = FrameFlow(.init(initialBitrate: 5_000_000))
        for id in 1...300 as ClosedRange<UInt32> { exchange(&flow, id: id, at: Double(id) / 60, bytes: flow.bitrate / 8 / 60) }
        #expect(flow.bitrate > 15_000_000)
    }

    @Test func bitrateStaysWhileTheContentNeedsLittle() {
        var flow = FrameFlow(.init(initialBitrate: 5_000_000))
        for id in 1...300 as ClosedRange<UInt32> { exchange(&flow, id: id, at: Double(id) / 60, bytes: 500) }
        #expect(flow.bitrate == 5_000_000)
    }

    @Test func bitrateFallsWhenFramesWaitInTheNetwork() {
        var flow = FrameFlow()
        for id in 1...30 as ClosedRange<UInt32> { exchange(&flow, id: id, at: Double(id) / 60) }
        var changes: [Int] = []
        for id in 31...60 as ClosedRange<UInt32> {
            if let bitrate = exchange(&flow, id: id, at: Double(id) / 10, roundTrip: 0.09).newBitrate { changes.append(bitrate) }
        }
        #expect(changes.count > 3 && changes == changes.sorted(by: >))
        #expect(flow.bitrate == changes.last)
    }

    /// The smoothed round trip needs a while to forget, the queue is long gone by then.
    @Test func bitrateStopsFallingOnceTheQueueIsGone() {
        var flow = FrameFlow()
        for id in 1...30 as ClosedRange<UInt32> { exchange(&flow, id: id, at: Double(id) / 60) }
        for id in 31...40 as ClosedRange<UInt32> { exchange(&flow, id: id, at: Double(id) / 5, roundTrip: 0.15) }
        let bitrate = flow.bitrate
        for id in 41...60 as ClosedRange<UInt32> { exchange(&flow, id: id, at: 8 + Double(id - 40) / 30, bytes: 500) }
        #expect(flow.bitrate == bitrate)
    }

    @Test func bitrateStaysInItsRange() {
        var flow = FrameFlow(.init(bitrate: 3_000_000...6_000_000, initialBitrate: 5_000_000))
        for id in 1...300 as ClosedRange<UInt32> { exchange(&flow, id: id, at: Double(id) / 60, bytes: 100_000) }
        #expect(flow.bitrate == 6_000_000)
        for id in 301...330 as ClosedRange<UInt32> { exchange(&flow, id: id, at: 5 + Double(id - 300) / 5, roundTrip: 0.19) }
        #expect(flow.bitrate == 3_000_000)
    }

    @Test func aLargeKeyframeOnAFastLinkIsNoCongestion() {
        var flow = FrameFlow()
        for id in 1...30 as ClosedRange<UInt32> { exchange(&flow, id: id, at: Double(id) / 60) }
        let bitrate = flow.bitrate, roundTrip = flow.roundTrip
        exchange(&flow, id: 31, at: 1, roundTrip: 0.1, bytes: 600_000, isKeyframe: true)
        #expect(flow.bitrate == bitrate && flow.roundTrip == roundTrip)
    }

    @Test func aKeyframeThatTakesLongTellsTheBitrate() {
        var flow = FrameFlow()
        let confirmation = exchange(&flow, id: 1, at: 0, roundTrip: 1, bytes: 500_000, isKeyframe: true)
        #expect(confirmation.newBitrate == 3_200_000, "80 percent of what the link carried")
        #expect(flow.bitrate == 3_200_000)
    }
}
