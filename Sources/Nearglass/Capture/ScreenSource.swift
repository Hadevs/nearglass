#if os(macOS)
import AppKit
import CoreMedia
import os
import ScreenCaptureKit

/// Captures a display or a window with ScreenCaptureKit.
///
/// Capturing the screen or windows of other apps needs the Screen Recording
/// permission. An app may capture its own windows without it: see ``ownWindow(_:)``.
public struct ScreenSource: FrameSource {
    fileprivate let makeFilter: @Sendable () async throws -> SCContentFilter

    /// Captures what the user picked in `SCContentSharingPicker`.
    public init(_ filter: SCContentFilter) {
        // Nothing changes a filter once it is made, but it is not marked as Sendable.
        nonisolated(unsafe) let filter = filter
        makeFilter = { filter }
    }

    /// Captures anything ScreenCaptureKit can describe, for example a display without
    /// some apps.
    ///
    /// - Parameter filter: called at the start of every capture, so that a display
    ///   that was changed or plugged in again is looked up afresh.
    public init(filter: @escaping @Sendable () async throws -> SCContentFilter) {
        makeFilter = filter
    }

    public func capture(_ options: CaptureOptions) async throws -> Capture {
        // Connects a command line tool to the window server. Without it ScreenCaptureKit traps.
        _ = CGMainDisplayID()
        let filter = try await makeFilter()
        let pointSize = filter.contentRect.size, scale = CGFloat(filter.pointPixelScale)
        guard pointSize.width >= 1, pointSize.height >= 1 else { throw NearglassError.nothingToCapture }
        let size = PixelSize(width: Int(pointSize.width * scale), height: Int(pointSize.height * scale))
            .fitted(to: min(options.maximumDimension, H264Encoder.maximumDimension))
        let refreshRate = await Self.refreshRate(around: filter.contentRect)
        let rate = min(max(1, options.maximumFramesPerSecond), refreshRate)

        let configuration = SCStreamConfiguration()
        configuration.width = size.width
        configuration.height = size.height
        // Zero stands for every refresh of the display.
        configuration.minimumFrameInterval = rate == refreshRate ? .zero : CMTime(value: 1, timescale: CMTimeScale(rate))
        configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        configuration.colorSpaceName = CGColorSpace.sRGB
        configuration.showsCursor = options.showsCursor
        // Surfaces to fill while the host holds on to the last picture and the
        // encoder to the ones it works on.
        configuration.queueDepth = 6

        let (frames, sink) = AsyncThrowingStream.makeStream(of: CapturedFrame.self, bufferingPolicy: .bufferingNewest(1))
        let output = CaptureOutput(pointSize: pointSize, sink: sink)
        let stream = SCStream(filter: filter, configuration: configuration, delegate: output)
        try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: output.queue)
        output.keep(stream)
        sink.onTermination = { _ in output.stop() }
        do {
            try await stream.startCapture()
        } catch {
            output.stop()
            throw error
        }
        return Capture(frames: frames, framesPerSecond: rate)
    }

    /// The rate of the display that shows most of `rect`, which is in the global
    /// coordinates of Core Graphics.
    @MainActor
    private static func refreshRate(around rect: CGRect) -> Int {
        func overlap(_ screen: NSScreen) -> CGFloat {
            let key = NSDeviceDescriptionKey("NSScreenNumber")
            guard let id = (screen.deviceDescription[key] as? NSNumber)?.uint32Value else { return 0 }
            let shared = CGDisplayBounds(id).intersection(rect)
            return shared.isNull ? 0 : shared.width * shared.height
        }
        let screen = NSScreen.screens.max { overlap($0) < overlap($1) }
        return max(1, screen?.maximumFramesPerSecond ?? 60)
    }
}

extension FrameSource where Self == ScreenSource {
    /// The display with the menu bar.
    public static var mainDisplay: Self {
        ScreenSource { try await .display(CGMainDisplayID()) }
    }

    public static func display(_ id: CGDirectDisplayID) -> Self {
        ScreenSource { try await .display(id) }
    }

    /// Any window by its number, also while other windows cover it.
    public static func window(_ id: CGWindowID) -> Self {
        ScreenSource {
            try await .window(id) { try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) }
        }
    }

    /// A window of this app, by its `windowNumber`. Needs no permission on macOS 14.4 and later.
    public static func ownWindow(_ id: CGWindowID) -> Self {
        ScreenSource {
            guard #available(macOS 14.4, *) else { return try await window(id).makeFilter() }
            return try await .window(id) { try await SCShareableContent.currentProcess }
        }
    }
}

private extension SCContentFilter {
    static func display(_ id: CGDirectDisplayID) async throws -> SCContentFilter {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == id }) else { throw NearglassError.nothingToCapture }
        return SCContentFilter(display: display, excludingWindows: [])
    }

    static func window(_ id: CGWindowID, in content: () async throws -> SCShareableContent) async throws -> SCContentFilter {
        // A window that was just opened takes a moment to show up, and another one to have a size.
        for _ in 0..<10 {
            if let window = try await content().windows.first(where: { $0.windowID == id }) {
                let filter = SCContentFilter(desktopIndependentWindow: window)
                if !filter.contentRect.isEmpty { return filter }
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw NearglassError.nothingToCapture
    }
}

/// Makes the host start a new capture, which then has the new size.
private struct ShapeChanged: LocalizedError {
    var errorDescription: String? { "The captured window changed its size." }
}

/// Receives the pictures of one `SCStream` and keeps it alive until it is stopped.
private final class CaptureOutput: NSObject, SCStreamOutput, SCStreamDelegate, Sendable {
    let queue = DispatchQueue(label: "nearglass.capture", qos: .userInteractive)
    private let pointSize: CGSize
    private let sink: AsyncThrowingStream<CapturedFrame, any Error>.Continuation
    private let stream = OSAllocatedUnfairLock<SCStream?>(uncheckedState: nil)
    /// Where the content sat in the first picture, and at what scale.
    private let shape = OSAllocatedUnfairLock<[Double]?>(initialState: nil)

    init(pointSize: CGSize, sink: AsyncThrowingStream<CapturedFrame, any Error>.Continuation) {
        self.pointSize = pointSize
        self.sink = sink
    }

    func keep(_ stream: SCStream) {
        self.stream.withLockUnchecked { $0 = stream }
    }

    func stop() {
        let stream = stream.withLockUnchecked { current in
            defer { current = nil }
            return current
        }
        // An error here means that it had already ended.
        stream?.stopCapture { _ in }
        sink.finish()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let info = attachments.first,
              let status = info[.status] as? Int,
              SCFrameStatus(rawValue: status) == .complete,
              let pixelBuffer = sample.imageBuffer else { return }
        // A window that was resized would be squeezed into the old shape.
        guard hasSameShape(info) else { return sink.finish(throwing: ShapeChanged()) }
        // The values are sRGB, as asked for, but the label says Rec. 709. An encoder that
        // believes it converts every picture and makes it brighter.
        CVBufferSetAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
        sink.yield(CapturedFrame(pixelBuffer: pixelBuffer, captureTime: sample.presentationTimeStamp, pointSize: pointSize))
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        // The user pressed Stop in the menu bar. That is not a failure to recover from.
        if (error as? SCStreamError)?.code == .userStopped { return sink.finish() }
        sink.finish(throwing: error)
    }

    private func hasSameShape(_ info: [SCStreamFrameInfo: Any]) -> Bool {
        guard let dictionary = info[.contentRect], let rect = CGRect(dictionaryRepresentation: dictionary as! CFDictionary) else { return true }
        let scale = (info[.contentScale] as? Double ?? 1) * (info[.scaleFactor] as? Double ?? 1)
        let current = [rect.width, rect.height, scale].map { ($0 * 100).rounded() / 100 }
        return shape.withLock { shape in
            defer { shape = shape ?? current }
            return shape == nil || shape == current
        }
    }
}
#endif
