import CoreGraphics

/// How to capture. The host passes these on to its source.
public struct CaptureOptions: Equatable, Sendable {
    /// The long side of the video in pixels, at most 4096. Larger screens are scaled down.
    ///
    /// This is the main lever on latency: encoding time grows with the number of pixels.
    public var maximumDimension: Int
    /// Pictures come at the display's own rate up to this one.
    public var maximumFramesPerSecond: Int
    /// Whether the pointer is part of the picture. Turn it off when the viewer draws
    /// its own, so that it moves without network delay.
    public var showsCursor: Bool

    public init(maximumDimension: Int = 1920, maximumFramesPerSecond: Int = 120, showsCursor: Bool = true) {
        self.maximumDimension = maximumDimension
        self.maximumFramesPerSecond = maximumFramesPerSecond
        self.showsCursor = showsCursor
    }
}

/// A running capture.
public struct Capture: Sendable {
    /// The pictures, newest only.
    public var frames: AsyncThrowingStream<CapturedFrame, any Error>
    /// The highest rate they come at. Flow control works with it.
    public var framesPerSecond: Int

    /// - Parameter frames: create it with `.bufferingNewest(1)`. An old picture is
    ///   worth nothing once there is a new one, and capture services have few to spare.
    public init(frames: AsyncThrowingStream<CapturedFrame, any Error>, framesPerSecond: Int) {
        self.frames = frames
        self.framesPerSecond = framesPerSecond
    }
}

/// Something to stream: a screen, a window, a game engine, a test pattern.
///
/// A source is a description. Every call to ``capture(_:)`` starts a capture of its
/// own, one per viewer.
public protocol FrameSource: Sendable {
    /// Starts a capture.
    ///
    /// Send a picture only when something has changed: the host keeps the last one and
    /// sends it again when a viewer needs it.
    ///
    /// The capture has to stop when the iteration over its frames ends. When the frames
    /// finish, the session ends. When they throw, the host starts a new capture.
    func capture(_ options: CaptureOptions) async throws -> Capture
}
