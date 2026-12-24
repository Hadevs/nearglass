import Foundation
import Testing
@testable import Nearglass

@Suite struct FramePacerTests {
    private static let now = ContinuousClock.now
    private static let keyframe = FramePacer.Action.encode(forceKeyframe: true, isCoarse: false)
    private static let delta = FramePacer.Action.encode(forceKeyframe: false, isCoarse: false)

    private func frame(_ id: UInt32, isKeyframe: Bool = false) -> EncodedFrame {
        EncodedFrame(id: id, captureMicroseconds: 0,
                     parameterSets: isKeyframe ? H264ParameterSets(sequence: Data(), picture: Data()) : nil, data: Data(count: 1000))
    }

    /// A pacer whose first keyframe has arrived.
    private func startedPacer(limit: Int = 2) -> FramePacer {
        var pacer = FramePacer(flow: FrameFlow(.init(framesInFlight: limit...limit)))
        let start = Self.now - .seconds(1)
        #expect(pacer.pictureArrived(at: start) == Self.keyframe)
        pacer.frameSent(frame(1, isKeyframe: true), at: start)
        #expect(pacer.confirmed(1, at: start).action == .wait)
        return pacer
    }

    @Test func nothingHappensWithoutAPicture() {
        var pacer = FramePacer(flow: FrameFlow())
        #expect(pacer.keyframeRequested(at: Self.now) == .wait)
        #expect(pacer.retry(at: Self.now) == .wait)
        #expect(pacer.refine(at: Self.now) == .wait)
    }

    @Test func onlyTheFirstPictureIsAKeyframe() {
        var pacer = startedPacer()
        #expect(pacer.pictureArrived(at: Self.now) == Self.delta)
    }

    // MARK: - Skipping

    @Test func skippedPictureIsEncodedCoarselyOnceThereIsRoom() {
        var pacer = startedPacer(limit: 1)
        #expect(pacer.pictureArrived(at: Self.now) == Self.delta)
        pacer.frameSent(frame(2), at: Self.now)
        #expect(pacer.pictureArrived(at: Self.now) == .wait)
        #expect(pacer.pictureArrived(at: Self.now) == .wait)
        #expect(pacer.confirmed(2, at: Self.now).action == .encode(forceKeyframe: false, isCoarse: true))
        pacer.frameSent(frame(3), at: Self.now)
        #expect(pacer.confirmed(3, at: Self.now).action == .wait)
        #expect(pacer.pictureArrived(at: Self.now) == Self.delta, "the one after that is fine again")
    }

    @Test func waitingForTheEncoderDoesNotMakeAPictureCoarse() {
        var pacer = startedPacer(limit: 1)
        #expect(pacer.pictureArrived(at: Self.now) == Self.delta)
        #expect(pacer.pictureArrived(at: Self.now) == .wait)
        pacer.frameSent(frame(2), at: Self.now)
        #expect(pacer.confirmed(2, at: Self.now).action == Self.delta)
    }

    // MARK: - Keyframes

    @Test func requestIsAnsweredWithTheSamePictureOnAStillScreen() {
        var pacer = startedPacer()
        #expect(pacer.keyframeRequested(at: Self.now) == Self.keyframe)
    }

    @Test func requestsWhileAKeyframeIsOnItsWayAreIgnored() {
        var pacer = startedPacer(limit: 8)
        #expect(pacer.keyframeRequested(at: Self.now) == Self.keyframe)
        #expect(pacer.keyframeRequested(at: Self.now) == .wait)
        pacer.frameSent(frame(2, isKeyframe: true), at: Self.now)
        #expect(pacer.keyframeRequested(at: Self.now) == .wait)
        #expect(pacer.confirmed(2, at: Self.now).action == .wait)
        #expect(pacer.keyframeRequested(at: Self.now + .seconds(1)) == Self.keyframe)
    }

    @Test func requestsWithoutAPauseAreAnsweredTwiceASecond() {
        var pacer = startedPacer(limit: 8)
        #expect(pacer.keyframeRequested(at: Self.now) == Self.keyframe)
        pacer.frameSent(frame(2, isKeyframe: true), at: Self.now)
        #expect(pacer.confirmed(2, at: Self.now).action == .wait)
        #expect(pacer.keyframeRequested(at: Self.now + .milliseconds(100)) == .wait)
        #expect(pacer.retry(at: Self.now + .milliseconds(100)) == .wait)
        #expect(pacer.keyframeRequested(at: Self.now + FramePacer.requestInterval) == Self.keyframe)
    }

    @Test func lostKeyframeIsReplacedAtOnce() {
        var pacer = startedPacer()
        #expect(pacer.keyframeRequested(at: Self.now) == Self.keyframe)
        pacer.pictureLost(wasKeyframe: true)
        #expect(pacer.retry(at: Self.now) == Self.keyframe)
    }

    @Test func framesAheadOfAKeyframeDoNotCauseASecondOne() {
        var pacer = startedPacer(limit: 8)
        #expect(pacer.pictureArrived(at: Self.now) == Self.delta)
        #expect(pacer.pictureArrived(at: Self.now) == Self.delta)
        #expect(pacer.keyframeRequested(at: Self.now) == Self.keyframe)
        pacer.frameSent(frame(2), at: Self.now)
        pacer.pictureLost(wasKeyframe: false)
        #expect(pacer.pictureArrived(at: Self.now) == Self.delta)
        pacer.frameSent(frame(3, isKeyframe: true), at: Self.now)
        #expect(pacer.pictureArrived(at: Self.now) == Self.delta)
    }

    @Test func encoderThatMakesNoKeyframeIsAskedAgain() {
        var pacer = startedPacer(limit: 8)
        #expect(pacer.keyframeRequested(at: Self.now) == Self.keyframe)
        pacer.frameSent(frame(2), at: Self.now)
        #expect(pacer.pictureArrived(at: Self.now) == Self.keyframe)
    }

    // MARK: - Trouble in the encoder

    @Test func lostPictureIsTriedAgain() {
        var pacer = startedPacer()
        #expect(pacer.pictureArrived(at: Self.now) == Self.delta)
        pacer.pictureLost(wasKeyframe: false)
        #expect(pacer.flow.framesInFlight == 0)
        #expect(pacer.retry(at: Self.now) == Self.delta)
        pacer.pictureLost(wasKeyframe: false)
        #expect(pacer.keyframeRequested(at: Self.now) == Self.keyframe)
        pacer.pictureLost(wasKeyframe: true)
        #expect(pacer.retry(at: Self.now) == Self.keyframe)
    }

    @Test func newEncoderStartsWithAKeyframeAndAnEmptyPipe() {
        var pacer = startedPacer()
        #expect(pacer.pictureArrived(at: Self.now) == Self.delta)
        #expect(pacer.pictureArrived(at: Self.now) == Self.delta)
        #expect(pacer.flow.framesInFlight == 2)
        pacer.encoderReplaced()
        #expect(pacer.flow.framesInFlight == 0)
        #expect(pacer.retry(at: Self.now) == Self.keyframe)
    }

    // MARK: - Refining

    @Test func stillPictureIsRefinedAFewTimes() {
        var pacer = startedPacer()
        var id: UInt32 = 1
        while pacer.refine(at: Self.now) == Self.delta {
            id += 1
            pacer.frameSent(frame(id), at: Self.now)
            #expect(pacer.refine(at: Self.now) == .wait, "one at a time")
            #expect(pacer.confirmed(id, at: Self.now).action == .wait)
        }
        #expect(id == 41 && !pacer.needsRefinement)
        #expect(pacer.pictureArrived(at: Self.now) == Self.delta)
        #expect(pacer.needsRefinement)
    }
}
