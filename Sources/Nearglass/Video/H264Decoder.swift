import CoreMedia
import CoreVideo
import Foundation
import os
import VideoToolbox

/// Decodes `EncodedFrame`s to pixel buffers in hardware.
///
/// To show a stream, use ``ScreenView`` or ``FrameRenderer`` instead: they let
/// the display layer decode. This one is for when you need the pixels, for
/// example to draw them with Metal or to look at them in a test.
public final class H264Decoder: Sendable {
    private struct State {
        var session: VTDecompressionSession?
        var format: CMVideoFormatDescription?
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    public init() {}

    deinit { invalidate() }

    /// Decodes one picture and returns once it is done.
    ///
    /// Frames have to come in order, starting with a keyframe. After an error,
    /// skip to the next keyframe.
    public func decode(_ frame: EncodedFrame) throws -> CapturedFrame {
        let (session, sample) = try state.withLockUnchecked { state in
            if let sets = frame.parameterSets { try Self.prepare(&state, for: sets) }
            guard let session = state.session, let format = state.format else { throw NearglassError.malformedMessage }
            return (session, try H264Samples.sampleBuffer(for: frame.data, format: format))
        }
        let output = OSAllocatedUnfairLock<(OSStatus, CVPixelBuffer?)>(uncheckedState: (noErr, nil))
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { status, _, image, _, _ in
            output.withLockUnchecked { $0 = (status, image) }
        }
        // Without the asynchronous flag the handler has already run.
        let (decodeStatus, image) = output.withLockUnchecked { $0 }
        guard status == noErr, decodeStatus == noErr, let image else {
            throw NearglassError.videoToolbox(status == noErr ? decodeStatus : status)
        }
        return CapturedFrame(pixelBuffer: image, captureTime: CMTime(value: CMTimeValue(clamping: frame.captureMicroseconds), timescale: 1_000_000))
    }

    /// Frees the hardware session. The next keyframe starts a new one.
    public func invalidate() {
        state.withLockUnchecked { state in
            if let session = state.session { VTDecompressionSessionInvalidate(session) }
            state = State()
        }
    }

    private static func prepare(_ state: inout State, for sets: H264ParameterSets) throws {
        let format = try H264Samples.formatDescription(for: sets)
        if let current = state.format, state.session != nil, CMFormatDescriptionEqual(current, otherFormatDescription: format) { return }
        if let session = state.session { VTDecompressionSessionInvalidate(session) }
        state = State()

        let attributes = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
        var session: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: nil, formatDescription: format, decoderSpecification: nil,
            imageBufferAttributes: attributes as CFDictionary, outputCallback: nil, decompressionSessionOut: &session)
        guard status == noErr, let session else { throw NearglassError.videoToolbox(status) }
        VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        state = State(session: session, format: format)
    }
}
