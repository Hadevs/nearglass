#if os(macOS)
import Foundation
import Nearglass
import os
import QuartzCore

/// Decodes every frame and reads the clock in it.
final class MeasuringSink: FrameSink {
    struct Frame {
        let time: CFTimeInterval
        let age: Double?
        let bytes: Int
        let isKeyframe: Bool
    }

    private let decoder = H264Decoder()
    private let pointSize: CGSize
    private let recorded = OSAllocatedUnfairLock<[Frame]>(initialState: [])

    init(pointSize: CGSize) {
        self.pointSize = pointSize
    }

    var frames: [Frame] { recorded.withLock { $0 } }

    func consume(_ frame: EncodedFrame) -> Bool {
        guard let picture = try? decoder.decode(frame) else { return false }
        let now = CACurrentMediaTime()
        let age = Clock.age(in: picture.pixelBuffer, pointSize: pointSize, now: now)
        recorded.withLock { $0.append(Frame(time: now, age: age, bytes: frame.data.count, isKeyframe: frame.isKeyframe)) }
        return true
    }
}
#endif
