#if os(macOS)
import CoreGraphics
import CoreVideo
import QuartzCore

/// A clock drawn as two rows of black and white blocks: 24 bits of time in steps of
/// 0.1 ms, and the same bits inverted as a check.
enum Clock {
    static let bits = 24
    static let block = CGSize(width: 18, height: 26)
    static let margin: CGFloat = 16

    private static let mask: UInt64 = (1 << bits) - 1

    static func ticks(at time: CFTimeInterval) -> UInt64 { UInt64(time * 10_000) & mask }

    static func isWhite(row: Int, column: Int, ticks: UInt64) -> Bool {
        let bit = (ticks >> UInt64(bits - 1 - column)) & 1 == 1
        return row == 0 ? bit : !bit
    }

    /// The block in points, from the top left corner.
    static func frame(row: Int, column: Int) -> CGRect {
        CGRect(x: margin + CGFloat(column) * block.width, y: margin + CGFloat(row) * (block.height + 6), width: block.width, height: block.height)
    }

    /// Milliseconds since the clock in the picture was drawn, nil if it cannot be read.
    static func age(in image: CVPixelBuffer, pointSize: CGSize, now: CFTimeInterval) -> Double? {
        CVPixelBufferLockBaseAddress(image, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(image, 0)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let width = CVPixelBufferGetWidthOfPlane(image, 0), height = CVPixelBufferGetHeightOfPlane(image, 0)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(image, 0)

        func isWhite(row: Int, column: Int) -> Bool {
            let frame = frame(row: row, column: column)
            let x = Int(frame.midX / pointSize.width * CGFloat(width)), y = Int(frame.midY / pointSize.height * CGFloat(height))
            var sum = 0
            for dy in -1...1 {
                for dx in -1...1 { sum += Int(base[min(max(y + dy, 0), height - 1) * stride + min(max(x + dx, 0), width - 1)]) }
            }
            return sum > 9 * 128
        }

        var drawn: UInt64 = 0
        for column in 0..<bits {
            let bit = isWhite(row: 0, column: column)
            guard bit != isWhite(row: 1, column: column) else { return nil }
            drawn = drawn << 1 | (bit ? 1 : 0)
        }
        return Double((ticks(at: now) &- drawn) & mask) / 10
    }
}
#endif
