import CoreMedia
import CoreVideo
import Foundation
import os
import VideoToolbox

/// Encodes pictures to H.264 with VideoToolbox's low-latency rate control.
///
/// Every picture comes out on its own, right after it went in: no reordering,
/// no lookahead and no periodic keyframes. Where the low-latency encoder does
/// not exist (some virtual machines), a regular one set up the same way is used.
///
/// A process can hold about 30 encoders. Beyond that the service of the system behind
/// them stops answering all of them.
public final class H264Encoder: @unchecked Sendable {
    /// What became of a picture handed to ``encode(_:forceKeyframe:isCoarse:)``.
    public enum Output: Sendable {
        case frame(EncodedFrame)
        /// The encoder left the picture out. Asked for a keyframe, ask again.
        case dropped(wasKeyframe: Bool)
        case failed(NearglassError, wasKeyframe: Bool)
    }

    /// Text stays readable, and a frame is about a third of the size it has otherwise after
    /// a jump. The scale ends at 51.
    private static let coarseQuantizer = 40

    /// The time, and with it the bits, that a picture gets when it is encoded once more.
    /// Also the pace at which the pipeline does that.
    static let repeatInterval = 0.06

    /// The low-latency encoder starts with larger pictures too, but then fails on each of them.
    static let maximumDimension = 4096

    /// The size of the video.
    public let size: PixelSize
    /// Whether the hardware low-latency encoder is in use.
    public let isLowLatency: Bool

    /// Submitting can block for as long as a picture takes, so it gets a queue of
    /// its own. The session and the timestamps are only touched there.
    private let queue = DispatchQueue(label: "nearglass.encoder", qos: .userInteractive)
    private let session: VTCompressionSession
    private var lastTime = CMTime.invalid
    private var lastCapture = CMTime.invalid
    private let maximumStep: Double
    private var isCoarse = false
    private var isInvalidated = false
    private let lastID: OSAllocatedUnfairLock<UInt32>
    private let onOutput: @Sendable (Output) -> Void

    /// - Parameters:
    ///   - size: the size to encode at. Pictures of another size are scaled. One with a side
    ///     above 4096 is brought down to that.
    ///   - framesPerSecond: the rate to expect. Other rates work, with a bitrate that is off.
    ///   - bitrate: the target in bits per second. See ``setBitrate(_:)``.
    ///   - firstID: the id of the first frame, for carrying on after another encoder.
    ///   - onOutput: called once per picture, in order, on a thread of VideoToolbox.
    public init(
        size: PixelSize, framesPerSecond: Int, bitrate: Int, firstID: UInt32 = 1,
        onOutput: @escaping @Sendable (Output) -> Void
    ) throws {
        let start = ContinuousClock.now
        let size = size.fitted(to: Self.maximumDimension)
        (session, isLowLatency) = try Self.makeSession(for: size)
        Self.configure(session, framesPerSecond: framesPerSecond, bitrate: bitrate, isLowLatency: isLowLatency)
        let milliseconds = Int(start.duration(to: .now) / .milliseconds(1))
        Log.video.info("encoder for \(size.width)x\(size.height) ready after \(milliseconds) ms")
        self.size = size
        self.onOutput = onOutput
        maximumStep = 1.5 / Double(max(1, framesPerSecond))
        lastID = OSAllocatedUnfairLock(initialState: firstID &- 1)
    }

    deinit { VTCompressionSessionInvalidate(session) }

    /// Hands a picture to the encoder and returns at once.
    ///
    /// Encoding the same picture again is fine. The encoder may drop pictures to keep
    /// the bitrate: every call is answered with one ``Output``, except after ``invalidate()``.
    ///
    /// - Parameter isCoarse: trades sharpness for a small frame. The rate control needs
    ///   about ten frames to react to a sudden change, and until then frames can be ten times
    ///   too large. Use it for a picture that follows skipped ones.
    public func encode(_ frame: CapturedFrame, forceKeyframe: Bool = false, isCoarse: Bool = false) {
        queue.async { [self] in submit(frame, forceKeyframe: forceKeyframe, isCoarse: isCoarse) }
    }

    /// Changes the target from the next picture on. Costs no keyframe.
    public func setBitrate(_ bitsPerSecond: Int) {
        queue.async { [self] in
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: bitsPerSecond as CFNumber)
        }
    }

    /// Stops encoding. Pictures still inside are thrown away.
    public func invalidate() { invalidate {} }

    /// - Parameter completion: called when the system has let go of the encoder.
    func invalidate(completion: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            isInvalidated = true
            VTCompressionSessionInvalidate(session)
            completion()
        }
    }

    private func submit(_ frame: CapturedFrame, forceKeyframe: Bool, isCoarse: Bool) {
        guard !isInvalidated else { return }
        if isCoarse != self.isCoarse {
            self.isCoarse = isCoarse
            let quantizer = isCoarse ? Self.coarseQuantizer : 1
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MinAllowedFrameQP, value: quantizer as CFNumber)
        }
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        let captured = frame.captureTime.isNumeric ? frame.captureTime : now
        let microseconds = UInt64(max(0, captured.seconds) * 1_000_000)
        let time = nextTimestamp(for: captured)

        let options = forceKeyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: frame.pixelBuffer, presentationTimeStamp: time, duration: .invalid,
            frameProperties: options, infoFlagsOut: nil
        ) { @Sendable [self] status, _, sample in
            // Keeps the encoder until the picture is answered, even when nobody else does.
            finish(status: status, sample: sample, microseconds: microseconds, wasKeyframe: forceKeyframe)
        }
        if status != noErr { onOutput(.failed(.videoToolbox(status), wasKeyframe: forceKeyframe)) }
    }

    /// What the encoder is told about time. Not the truth, on purpose.
    ///
    /// It gives a picture the bits for the time since the last one. After a pause that is
    /// a lot, and on a slow link it is a trap: large frames take long to arrive, so more
    /// pictures are skipped, so the next frame gets even larger. With a limit on the step
    /// every frame stays small enough to arrive soon. Encoding the
    /// same picture again is there to make it sharper, so it gets the bits to do that.
    private func nextTimestamp(for captured: CMTime) -> CMTime {
        defer { lastCapture = captured }
        guard lastCapture.isValid else {
            lastTime = captured
            return lastTime
        }
        let passed = (captured - lastCapture).seconds
        let step = passed > 0 ? min(max(passed, 0.000_1), maximumStep) : Self.repeatInterval
        lastTime = lastTime + CMTime(seconds: step, preferredTimescale: 1_000_000)
        return lastTime
    }

    private func finish(status: OSStatus, sample: CMSampleBuffer?, microseconds: UInt64, wasKeyframe: Bool) {
        guard status == noErr else { return onOutput(.failed(.videoToolbox(status), wasKeyframe: wasKeyframe)) }
        // A dropped picture is not an error: the status is fine, the sample is missing.
        guard let sample, let block = sample.dataBuffer, let description = sample.formatDescription else {
            return onOutput(.dropped(wasKeyframe: wasKeyframe))
        }
        do {
            let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
            let isKeyframe = !(attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
            let sets = isKeyframe ? try H264Samples.parameterSets(of: description) : nil
            let data = try block.dataBytes()
            // Numbered on the way out, so that a dropped picture leaves no gap.
            let id = lastID.withLock { id in
                id &+= 1
                return id
            }
            onOutput(.frame(EncodedFrame(id: id, captureMicroseconds: microseconds, parameterSets: sets, data: data)))
        } catch {
            onOutput(.failed(error as? NearglassError ?? .videoToolbox(kVTVideoEncoderMalfunctionErr), wasKeyframe: wasKeyframe))
        }
    }

    // MARK: - Session

    /// The first encoder of a process can take seconds to start. This gets it over with
    /// before the first viewer comes.
    static func warmUp() { _ = warmth }

    /// Runs once. On a queue, because it blocks its thread and Swift has only a few of those.
    private static let warmth: Void = DispatchQueue.global(qos: .userInitiated).async {
        _ = try? H264Encoder(size: PixelSize(width: 640, height: 360), framesPerSecond: 60, bitrate: 1_000_000) { _ in }
    }

    private static func makeSession(for size: PixelSize) throws -> (VTCompressionSession, isLowLatency: Bool) {
        var lowLatency: [CFString: Any] = [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true]
        #if os(macOS)
        lowLatency[kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder] = true
        #endif

        func create(_ specification: [CFString: Any]?) -> (VTCompressionSession?, OSStatus) {
            var session: VTCompressionSession?
            let status = VTCompressionSessionCreate(
                allocator: nil, width: Int32(clamping: size.width), height: Int32(clamping: size.height),
                codecType: kCMVideoCodecType_H264, encoderSpecification: specification as CFDictionary?,
                imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
                compressionSessionOut: &session)
            return (session, status)
        }

        if case (let session?, noErr) = create(lowLatency) { return (session, true) }
        let (session, status) = create(nil)
        guard status == noErr, let session else { throw NearglassError.videoToolbox(status) }
        return (session, false)
    }

    private static func configure(_ session: VTCompressionSession, framesPerSecond: Int, bitrate: Int, isLowLatency: Bool) {
        var properties: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            // CABAC and 8x8 transforms: fewer bytes than Baseline for the same picture.
            kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_H264_ConstrainedHigh_AutoLevel,
            kVTCompressionPropertyKey_AverageBitRate: bitrate,
            kVTCompressionPropertyKey_ExpectedFrameRate: framesPerSecond,
            // Keyframes only on request: over a reliable connection a periodic one
            // is a burst of data that nobody needs.
            kVTCompressionPropertyKey_MaxKeyFrameInterval: Int32.max,
            kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: 0,
            // Written into the stream. Without them the decoder guesses from the size of
            // the picture, and small windows come out with the wrong colours.
            kVTCompressionPropertyKey_ColorPrimaries: kCVImageBufferColorPrimaries_ITU_R_709_2,
            kVTCompressionPropertyKey_TransferFunction: kCVImageBufferTransferFunction_sRGB,
            kVTCompressionPropertyKey_YCbCrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
        ]
        #if os(macOS)
        properties[kVTCompressionPropertyKey_MaximizePowerEfficiency] = false
        #endif
        // The low-latency encoder never holds a picture back and rejects these two.
        if !isLowLatency {
            properties[kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality] = true
            properties[kVTCompressionPropertyKey_MaxFrameDelayCount] = 0
        }
        for (key, value) in properties {
            let status = VTSessionSetProperty(session, key: key, value: value as CFTypeRef)
            if status != noErr { Log.video.debug("encoder rejected \(key as String, privacy: .public): \(status)") }
        }
        VTCompressionSessionPrepareToEncodeFrames(session)
    }
}

private extension CMBlockBuffer {
    func dataBytes() throws -> Data {
        let length = CMBlockBufferGetDataLength(self)
        guard length > 0 else { throw NearglassError.videoToolbox(kVTVideoEncoderMalfunctionErr) }
        var data = Data(count: length)
        let status = data.withUnsafeMutableBytes {
            CMBlockBufferCopyDataBytes(self, atOffset: 0, dataLength: length, destination: $0.baseAddress!)
        }
        guard status == noErr else { throw NearglassError.videoToolbox(status) }
        return data
    }
}
