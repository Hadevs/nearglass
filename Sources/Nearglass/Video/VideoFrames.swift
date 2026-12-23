import CoreMedia
import CoreVideo
import Foundation

/// A picture on its way to the encoder.
///
/// The pixel buffer is shared, not copied. Treat it as read-only: the capture
/// service, the encoder and a repeated send may all be looking at it.
public struct CapturedFrame: @unchecked Sendable {
    public let pixelBuffer: CVPixelBuffer
    /// When the picture was taken, on the host clock (`CMClockGetHostTimeClock`).
    public let captureTime: CMTime
    /// The size of what is shown, in points. Viewers map touches with it.
    public let pointSize: CGSize

    /// - Parameter pointSize: the size in pixels when left out.
    public init(pixelBuffer: CVPixelBuffer, captureTime: CMTime, pointSize: CGSize? = nil) {
        self.pixelBuffer = pixelBuffer
        self.captureTime = captureTime
        self.pointSize = pointSize ?? CGSize(width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer))
    }

    public var pixelSize: PixelSize {
        PixelSize(width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer))
    }
}

/// The sequence and picture parameter sets a decoder needs before the first
/// picture. Every keyframe carries its own.
public struct H264ParameterSets: Equatable, Sendable {
    public var sequence: Data
    public var picture: Data

    public init(sequence: Data, picture: Data) {
        self.sequence = sequence
        self.picture = picture
    }
}

/// One encoded H.264 picture: AVCC data, with 4-byte NAL unit lengths.
public struct EncodedFrame: Equatable, Sendable {
    /// Grows by one with every encoded picture and wraps around at `UInt32.max`.
    public var id: UInt32
    /// When the picture was taken, in microseconds on the sender's host clock.
    public var captureMicroseconds: UInt64
    /// Set on keyframes, nil on all others.
    public var parameterSets: H264ParameterSets?
    public var data: Data

    /// Whether decoding can start with this picture.
    public var isKeyframe: Bool { parameterSets != nil }

    public init(id: UInt32, captureMicroseconds: UInt64, parameterSets: H264ParameterSets?, data: Data) {
        self.id = id
        self.captureMicroseconds = captureMicroseconds
        self.parameterSets = parameterSets
        self.data = data
    }
}

/// A size in whole pixels.
public struct PixelSize: Hashable, Sendable {
    public var width: Int
    public var height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    /// The largest size of the same shape whose long side is at most `maximum`,
    /// with the even sides H.264 needs.
    public func fitted(to maximum: Int) -> PixelSize {
        let scale = min(1, Double(max(2, maximum)) / Double(max(width, height, 1)))
        func side(_ value: Int) -> Int { max(2, Int((Double(value) * scale).rounded(.down)) & ~1) }
        return PixelSize(width: side(width), height: side(height))
    }
}

/// What a viewer is looking at.
public struct ScreenInfo: Equatable, Sendable {
    /// The size of the captured display or window in points.
    public var pointSize: CGSize
    /// The size of the video.
    public var pixelSize: PixelSize

    public init(pointSize: CGSize, pixelSize: PixelSize) {
        self.pointSize = pointSize
        self.pixelSize = pixelSize
    }

    /// Where the picture sits in a view that shows all of it, centred.
    public func pictureFrame(in viewSize: CGSize) -> CGRect {
        guard pointSize.width > 0, pointSize.height > 0 else { return CGRect(origin: .zero, size: viewSize) }
        let scale = min(viewSize.width / pointSize.width, viewSize.height / pointSize.height)
        let size = CGSize(width: pointSize.width * scale, height: pointSize.height * scale)
        return CGRect(x: (viewSize.width - size.width) / 2, y: (viewSize.height - size.height) / 2, width: size.width, height: size.height)
    }

    /// Maps a touch in a ``ScreenView`` to a point on the captured screen, from its
    /// top left corner. Returns nil in the bars around the picture.
    public func screenPoint(at location: CGPoint, in viewSize: CGSize) -> CGPoint? {
        let frame = pictureFrame(in: viewSize)
        guard frame.width > 0, frame.height > 0, frame.contains(location) else { return nil }
        return CGPoint(x: (location.x - frame.minX) / frame.width * pointSize.width,
                       y: (location.y - frame.minY) / frame.height * pointSize.height)
    }
}
