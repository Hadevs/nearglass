import CoreMedia
import CoreVideo
import Foundation
import Testing
@testable import Nearglass

/// True where VideoToolbox has its low-latency encoder. Virtual machines often lack it.
let hasLowLatencyEncoder: Bool = {
    let encoder = try? H264Encoder(size: PixelSize(width: 320, height: 180), framesPerSecond: 60, bitrate: 1_000_000) { _ in }
    return encoder?.isLowLatency ?? false
}()

@Suite(.timeLimit(.minutes(1)), .serialized)
struct H264Tests {
    private static let size = PixelSize(width: 320, height: 180)

    /// An encoder that is fed one picture at a time.
    private struct Bench {
        let encoder: H264Encoder
        private let outputs = Recorder<H264Encoder.Output>()

        init(size: PixelSize = H264Tests.size, bitrate: Int = 4_000_000, firstID: UInt32 = 1) throws {
            encoder = try H264Encoder(size: size, framesPerSecond: 60, bitrate: bitrate, firstID: firstID) { [outputs] in outputs.add($0) }
        }

        func encode(_ picture: CapturedFrame, forceKeyframe: Bool = false, isCoarse: Bool = false) async throws -> EncodedFrame {
            let count = outputs.count
            encoder.encode(picture, forceKeyframe: forceKeyframe, isCoarse: isCoarse)
            try await eventually("every picture is answered") { outputs.count > count }
            guard case .frame(let frame) = outputs.all[count] else {
                throw NearglassError.videoToolbox(-1)
            }
            return frame
        }
    }

    @Test(arguments: [UInt8(30), 128, 220])
    func decodedPictureIsAsBrightAsTheOriginal(luma: UInt8) async throws {
        let bench = try Bench(), decoder = H264Decoder()
        let picture = TestPicture.flat(Self.size, luma: luma)
        let decoded = try decoder.decode(try await bench.encode(picture))
        #expect(decoded.pixelSize == Self.size)
        #expect(abs(TestPicture.averageLuma(decoded) - Double(luma)) < 3)
    }

    @Test func streamSaysWhichColoursItHas() async throws {
        let decoded = try H264Decoder().decode(try await Bench().encode(TestPicture.flat(Self.size, luma: 90)))
        func label(_ key: CFString) -> String? { CVBufferCopyAttachment(decoded.pixelBuffer, key, nil) as? String }
        #expect(label(kCVImageBufferColorPrimariesKey) == kCVImageBufferColorPrimaries_ITU_R_709_2 as String)
        #expect(label(kCVImageBufferTransferFunctionKey) == kCVImageBufferTransferFunction_sRGB as String)
        #expect(label(kCVImageBufferYCbCrMatrixKey) == kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String)
    }

    @Test func decodedPictureKeepsItsCaptureTime() async throws {
        let picture = TestPicture.flat(Self.size, luma: 90)
        let decoded = try H264Decoder().decode(try await Bench().encode(picture))
        #expect(abs((decoded.captureTime - picture.captureTime).seconds) < 0.000_01)
    }

    @Test func onlyTheFirstFrameIsAKeyframe() async throws {
        let bench = try Bench()
        var frames: [EncodedFrame] = []
        for step in 0..<20 { frames.append(try await bench.encode(TestPicture.bars(Self.size, step: step))) }
        #expect(frames.map(\.isKeyframe) == [true] + Array(repeating: false, count: 19))
    }

    @Test func frameIsAKeyframeWhenAskedFor() async throws {
        let bench = try Bench()
        var keyframes: [Bool] = []
        for step in 0..<8 {
            keyframes.append(try await bench.encode(TestPicture.bars(Self.size, step: step), forceKeyframe: step == 5).isKeyframe)
        }
        #expect(keyframes == [true, false, false, false, false, true, false, false])
    }

    @Test func decodingCanStartAtAForcedKeyframe() async throws {
        let bench = try Bench()
        _ = try await bench.encode(TestPicture.flat(Self.size, luma: 40))
        let keyframe = try await bench.encode(TestPicture.flat(Self.size, luma: 200), forceKeyframe: true)
        #expect(abs(TestPicture.averageLuma(try H264Decoder().decode(keyframe)) - 200) < 3)
    }

    @Test func bitrateChangeCostsNoKeyframe() async throws {
        let bench = try Bench()
        _ = try await bench.encode(TestPicture.bars(Self.size, step: 0))
        for (step, bitrate) in [1_500_000, 12_000_000, 3_000_000].enumerated() {
            bench.encoder.setBitrate(bitrate)
            for picture in 0..<3 {
                #expect(try await !bench.encode(TestPicture.bars(Self.size, step: step * 3 + picture + 1)).isKeyframe)
            }
        }
    }

    @Test func idsGrowByOneAndWrapAround() async throws {
        let bench = try Bench(firstID: .max - 1)
        var ids: [UInt32] = []
        for step in 0..<4 { ids.append(try await bench.encode(TestPicture.bars(Self.size, step: step)).id) }
        #expect(ids == [UInt32.max - 1, UInt32.max, 0, 1])
    }

    @Test func samePictureCanBeEncodedAgain() async throws {
        let bench = try Bench(), decoder = H264Decoder()
        let picture = TestPicture.tiles(Self.size, seed: 1)
        for _ in 0..<5 { _ = try decoder.decode(try await bench.encode(picture)) }
    }

    @Test(.enabled(if: hasLowLatencyEncoder, "the regular encoder has another rate control"))
    func coarseFrameIsMuchSmaller() async throws {
        let size = PixelSize(width: 1280, height: 720)
        func jump(isCoarse: Bool) async throws -> Int {
            let bench = try Bench(size: size, bitrate: 8_000_000)
            for _ in 0..<5 { _ = try await bench.encode(TestPicture.flat(size, luma: 128)) }
            return try await bench.encode(TestPicture.tiles(size, seed: 2), isCoarse: isCoarse).data.count
        }
        let coarse = try await jump(isCoarse: true), fine = try await jump(isCoarse: false)
        #expect(coarse * 3 < fine * 2, "coarse \(coarse) bytes, fine \(fine) bytes")
    }

    /// The low-latency encoder would accept the size and then fail on every picture.
    @Test(.enabled(if: hasLowLatencyEncoder, "takes too long in software"))
    func pictureThatIsTooLargeIsBroughtDown() async throws {
        let size = PixelSize(width: 5120, height: 2880), bench = try Bench(size: size, bitrate: 20_000_000)
        #expect(bench.encoder.size == PixelSize(width: 4096, height: 2304))
        let decoded = try H264Decoder().decode(try await bench.encode(TestPicture.flat(size, luma: 90)))
        #expect(decoded.pixelSize == bench.encoder.size)
        #expect(abs(TestPicture.averageLuma(decoded) - 90) < 3)
    }

    @Test func releasedEncoderStillAnswers() async throws {
        let outputs = Recorder<H264Encoder.Output>()
        do {
            let encoder = try H264Encoder(size: Self.size, framesPerSecond: 60, bitrate: 1_000_000) { outputs.add($0) }
            encoder.encode(TestPicture.flat(Self.size, luma: 90))
            encoder.encode(TestPicture.flat(Self.size, luma: 120))
        }
        try await eventually("both pictures are answered") { outputs.count == 2 }
    }

    @Test func invalidatedEncoderStaysSilent() async throws {
        let outputs = Recorder<H264Encoder.Output>()
        let encoder = try H264Encoder(size: Self.size, framesPerSecond: 60, bitrate: 1_000_000) { outputs.add($0) }
        encoder.invalidate()
        encoder.encode(TestPicture.flat(Self.size, luma: 90))
        try await Task.sleep(for: .milliseconds(100))
        #expect(outputs.count == 0)
    }

    // MARK: - Bad input

    @Test func decodingCannotStartWithoutAKeyframe() async throws {
        let bench = try Bench()
        _ = try await bench.encode(TestPicture.bars(Self.size, step: 0))
        let second = try await bench.encode(TestPicture.bars(Self.size, step: 1))
        #expect(throws: NearglassError.malformedMessage) { try H264Decoder().decode(second) }
    }

    @Test func emptyDataThrows() async throws {
        var frame = try await Bench().encode(TestPicture.bars(Self.size, step: 0))
        frame.data = Data()
        #expect(throws: NearglassError.malformedMessage) { try H264Decoder().decode(frame) }
    }

    @Test func emptyParameterSetsThrow() async throws {
        let good = try await Bench().encode(TestPicture.bars(Self.size, step: 0))
        let sets = try #require(good.parameterSets)
        for broken in [H264ParameterSets(sequence: Data(), picture: sets.picture), H264ParameterSets(sequence: sets.sequence, picture: Data())] {
            var frame = good
            frame.parameterSets = broken
            #expect(throws: NearglassError.malformedMessage) { try H264Decoder().decode(frame) }
        }
    }

    @Test func garbageParameterSetsThrow() async throws {
        var frame = try await Bench().encode(TestPicture.bars(Self.size, step: 0))
        frame.parameterSets = H264ParameterSets(sequence: Data(repeating: 0xAA, count: 12), picture: Data(repeating: 0x55, count: 4))
        #expect(throws: NearglassError.self) { try H264Decoder().decode(frame) }
    }

    @Test(arguments: [Data([0]), Data(repeating: 0xFF, count: 400), Data([0, 0, 0, 200, 0x65, 1, 2, 3])])
    func garbagePictureThrowsAndTheNextKeyframeWorks(garbage: Data) async throws {
        let bench = try Bench(), decoder = H264Decoder()
        let good = try await bench.encode(TestPicture.flat(Self.size, luma: 100))
        var bad = good
        bad.data = garbage
        #expect(throws: NearglassError.self) { try decoder.decode(bad) }
        #expect(abs(TestPicture.averageLuma(try decoder.decode(good)) - 100) < 3)
    }

    @Test func decoderFollowsANewSize() async throws {
        let decoder = H264Decoder(), other = PixelSize(width: 640, height: 360)
        _ = try decoder.decode(try await Bench().encode(TestPicture.flat(Self.size, luma: 100)))
        let decoded = try decoder.decode(try await Bench(size: other).encode(TestPicture.flat(other, luma: 50)))
        #expect(decoded.pixelSize == other)
    }
}
