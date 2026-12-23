import AVFoundation
import os

/// Shows frames in an `AVSampleBufferDisplayLayer`, each as soon as it comes.
public final class FrameRenderer: FrameSink {
    private struct State {
        let renderer: AVSampleBufferVideoRenderer
        var format: CMVideoFormatDescription?
    }

    private let state: OSAllocatedUnfairLock<State>

    /// - Parameter layer: do not enqueue anything into it yourself.
    @MainActor
    public init(layer: AVSampleBufferDisplayLayer) {
        state = OSAllocatedUnfairLock(uncheckedState: State(renderer: layer.sampleBufferRenderer))
    }

    public func consume(_ frame: EncodedFrame) -> Bool {
        state.withLockUnchecked { state in
            Self.recover(&state)
            do {
                if let sets = frame.parameterSets { state.format = try H264Samples.formatDescription(for: sets) }
                guard let format = state.format else { return false }
                let sample = try H264Samples.sampleBuffer(for: frame.data, format: format)
                sample.displayImmediately()
                state.renderer.enqueue(sample)
                return true
            } catch {
                state.format = nil
                return false
            }
        }
    }

    public var needsKeyframe: Bool {
        state.withLockUnchecked { state in
            Self.recover(&state)
            return state.format == nil
        }
    }

    /// Decoding stops when the app goes to the background, among others. After a flush
    /// it starts again with a keyframe.
    private static func recover(_ state: inout State) {
        guard state.renderer.status == .failed || state.renderer.requiresFlushToResumeDecoding else { return }
        state.renderer.flush()
        state.format = nil
    }
}

private extension CMSampleBuffer {
    func displayImmediately() {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(self, createIfNecessary: true),
              CFArrayGetCount(attachments) > 0 else { return }
        let first = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
        CFDictionarySetValue(first, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                             Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
    }
}
