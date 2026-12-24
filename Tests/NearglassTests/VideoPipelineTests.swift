import CoreGraphics
import Foundation
import Testing
@testable import Nearglass

/// One after another, like all suites that encode: the system can only hold about 30 encoders.
@Suite(.timeLimit(.minutes(1)), .serialized)
struct VideoPipelineTests {
    private static let size = PixelSize(width: 320, height: 180)

    /// A pipeline with a viewer that confirms every frame at once, or only when told to.
    private final class Bench: Sendable {
        private let outputs: Recorder<VideoPipeline.Output>
        let pipeline: VideoPipeline

        init(_ flow: FrameFlow.Configuration = .init(), confirms: Bool = true) {
            let outputs = Recorder<VideoPipeline.Output>()
            let (ids, sink) = AsyncStream.makeStream(of: UInt32.self)
            self.outputs = outputs
            let pipeline = VideoPipeline(flow: flow) { output in
                outputs.add(output)
                if confirms, case .frame(let frame) = output { sink.yield(frame.id) }
            }
            self.pipeline = pipeline
            pipeline.setFramesPerSecond(60)
            Task { for await id in ids { pipeline.confirm(id) } }
        }

        deinit { Task { [pipeline] in await pipeline.stop() } }

        var all: [VideoPipeline.Output] { outputs.all }

        var frames: [EncodedFrame] {
            all.compactMap { if case .frame(let frame) = $0 { frame } else { nil } }
        }

        /// Waits until the last picture has been sent and refined.
        func settle() async throws {
            var count = -1
            while frames.isEmpty || frames.count != count {
                count = frames.count
                try await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    @Test func screenComesBeforeTheFirstFrame() async throws {
        let bench = Bench()
        bench.pipeline.show(TestPicture.bars(Self.size, step: 0))
        try await eventually("a frame comes") { !bench.frames.isEmpty }
        guard case .screen(let screen) = bench.all[0], case .frame(let frame) = bench.all[1] else {
            Issue.record("expected a screen and a frame, got \(bench.all.prefix(2))")
            return
        }
        #expect(screen == ScreenInfo(pointSize: CGSize(width: 320, height: 180), pixelSize: Self.size))
        #expect(frame.isKeyframe && frame.id == 1)
    }

    @Test func newSizeGivesAScreenAndThenAKeyframeWithTheNextID() async throws {
        let bench = Bench(), other = PixelSize(width: 480, height: 270)
        bench.pipeline.show(TestPicture.bars(Self.size, step: 0))
        try await bench.settle()
        let before = bench.all.count, lastID = try #require(bench.frames.last?.id)

        bench.pipeline.show(TestPicture.bars(other, step: 0))
        try await eventually("a frame of the new size comes") { bench.all.count >= before + 2 }
        guard case .screen(let screen) = bench.all[before], case .frame(let frame) = bench.all[before + 1] else {
            Issue.record("expected a screen and a frame, got \(bench.all[before...])")
            return
        }
        #expect(screen.pixelSize == other)
        #expect(frame.isKeyframe)
        #expect(frame.id == lastID + 1)
        #expect(try H264Decoder().decode(frame).pixelSize == other)
    }

    @Test func newPointSizeAloneCostsNoKeyframe() async throws {
        let bench = Bench()
        let picture = TestPicture.bars(Self.size, step: 0)
        bench.pipeline.show(picture)
        try await bench.settle()
        let before = bench.all.count
        bench.pipeline.show(CapturedFrame(
            pixelBuffer: picture.pixelBuffer, captureTime: picture.captureTime, pointSize: CGSize(width: 160, height: 90)))
        try await eventually("a frame comes") { bench.all.count >= before + 2 }
        guard case .screen(let screen) = bench.all[before] else {
            Issue.record("expected a screen, got \(bench.all[before])")
            return
        }
        #expect(screen.pointSize == CGSize(width: 160, height: 90))
        #expect(bench.frames.count(where: \.isKeyframe) == 1)
    }

    @Test func nothingComesAfterStop() async throws {
        let bench = Bench()
        bench.pipeline.show(TestPicture.bars(Self.size, step: 0))
        try await eventually("a frame comes") { !bench.frames.isEmpty }
        // One picture is still inside the encoder.
        bench.pipeline.show(TestPicture.bars(Self.size, step: 1))
        await bench.pipeline.stop()
        try await Task.sleep(for: .milliseconds(50))
        let count = bench.all.count
        bench.pipeline.show(TestPicture.bars(PixelSize(width: 480, height: 270), step: 2))
        bench.pipeline.requestKeyframe()
        try await Task.sleep(for: .milliseconds(200))
        #expect(bench.all.count == count)
    }

    @Test func keyframeRequestOnAStillScreenIsAnswered() async throws {
        let bench = Bench()
        bench.pipeline.show(TestPicture.bars(Self.size, step: 0))
        try await bench.settle()
        let before = bench.frames.count
        #expect(bench.frames.count(where: \.isKeyframe) == 1)
        bench.pipeline.requestKeyframe()
        try await eventually("a keyframe comes") { bench.frames.dropFirst(before).contains(where: \.isKeyframe) }
    }

    @Test func stillScreenGoesQuiet() async throws {
        let bench = Bench()
        bench.pipeline.show(TestPicture.bars(Self.size, step: 0))
        try await bench.settle()
        #expect(bench.frames.count == 41, "one frame and forty refinements")
    }

    @Test func withoutConfirmationsOnlyTheNewestPictureWaits() async throws {
        let bench = Bench(.init(framesInFlight: 2...2), confirms: false)
        let pictures = (0..<6).map { TestPicture.bars(Self.size, step: $0) }
        for picture in pictures {
            bench.pipeline.show(picture)
            try await Task.sleep(for: .milliseconds(20))
        }
        try await eventually("two frames go out") { bench.frames.count == 2 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(bench.frames.count == 2)

        bench.pipeline.confirm(2)
        try await eventually("the waiting picture goes out") { bench.frames.count == 3 }
        #expect(bench.frames[2].captureMicroseconds == UInt64(pictures[5].captureTime.seconds * 1_000_000))
    }

    @Test(.enabled(if: hasLowLatencyEncoder, "the regular encoder has another rate control"))
    func stillPictureGetsSharperAfterAJump() async throws {
        let size = PixelSize(width: 1280, height: 720)
        let bench = Bench(.init(initialBitrate: 4_000_000, framesInFlight: 1...1), confirms: false)
        bench.pipeline.show(TestPicture.flat(size, luma: 128))
        try await eventually("the first frame goes out") { bench.frames.count == 1 }
        // Skipped, so it is coarse when its turn comes.
        let picture = TestPicture.tiles(size, seed: 3), before = 1
        bench.pipeline.show(picture)
        for id in 1...20 as ClosedRange<UInt32> {
            bench.pipeline.confirm(id)
            guard id < 20 else { break }
            try await eventually("frame \(id + 1) goes out") { bench.frames.count > Int(id) }
        }

        let decoder = H264Decoder()
        let decoded = try bench.frames.map { try decoder.decode($0) }
        let first = TestPicture.peakSignalToNoise(picture, decoded[before])
        let last = TestPicture.peakSignalToNoise(picture, try #require(decoded.last))
        #expect(last > first + 5, "from \(first) dB to \(last) dB")
    }
}
