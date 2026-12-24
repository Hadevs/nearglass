/// Where a ``ScreenViewer`` delivers its frames. The mirror image of ``FrameSource``.
public protocol FrameSink: AnyObject, Sendable {
    /// Takes one frame. Frames come in order, one at a time, on a background thread.
    ///
    /// The host counts the frame as arrived when this returns, so a slow sink slows the
    /// host down instead of falling behind. Messages wait for it as well. One that is slower
    /// than the pictures come looks like a slow link, and the host lowers the bitrate.
    ///
    /// - Returns: false when the frame could not be used. The viewer then asks for a keyframe.
    func consume(_ frame: EncodedFrame) -> Bool

    /// Whether nothing can be shown until the next keyframe. Checked once a second, for
    /// the case that no frame comes because the screen is still.
    var needsKeyframe: Bool { get }
}

extension FrameSink {
    public var needsKeyframe: Bool { false }
}
