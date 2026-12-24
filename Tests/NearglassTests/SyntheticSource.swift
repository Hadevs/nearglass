import CoreMedia
import CoreVideo
import Foundation
import Nearglass
import os
import Testing

/// Moving pictures without a screen: bars that wander down, one step per picture.
struct SyntheticSource: FrameSource {
    enum Ending: Sendable {
        /// No more pictures, but the capture goes on, like a screen where nothing moves.
        case still
        case finished
        case failed(any Error)
    }

    /// What one capture delivers.
    struct Take: Sendable {
        var size = PixelSize(width: 320, height: 180)
        var pictures = Int.max
        /// Ends the pictures early, for tests that need some of them to have arrived.
        var isOver: @Sendable () -> Bool = { false }
        var ending = Ending.still
    }

    private struct Counts {
        var started = 0, stopped = 0
    }

    var framesPerSecond = 60
    /// Gets the number of the capture, from 0. Throws when that capture cannot start.
    private let take: @Sendable (Int) throws -> Take
    private let counts = OSAllocatedUnfairLock(initialState: Counts())

    init(take: @escaping @Sendable (Int) throws -> Take = { _ in Take() }) {
        self.take = take
    }

    var startedCaptures: Int { counts.withLock { $0.started } }
    var stoppedCaptures: Int { counts.withLock { $0.stopped } }

    func capture(_ options: CaptureOptions) async throws -> Capture {
        let number = counts.withLock { counts in
            defer { counts.started += 1 }
            return counts.started
        }
        let take = try take(number), size = take.size.fitted(to: options.maximumDimension)
        let (frames, sink) = AsyncThrowingStream.makeStream(of: CapturedFrame.self, bufferingPolicy: .bufferingNewest(1))
        let interval = Duration.seconds(1) / framesPerSecond
        let drawing = Task {
            var step = 0
            while step < take.pictures, !take.isOver() {
                sink.yield(TestPicture.bars(size, step: step))
                step += 1
                try await Task.sleep(for: interval)
            }
            switch take.ending {
            case .still: break
            case .finished: sink.finish()
            case .failed(let error): sink.finish(throwing: error)
            }
        }
        sink.onTermination = { [counts] _ in
            drawing.cancel()
            counts.withLock { $0.stopped += 1 }
        }
        return Capture(frames: frames, framesPerSecond: framesPerSecond)
    }
}

/// Pictures in NV12 with full range, drawn on the CPU.
enum TestPicture {
    static func flat(_ size: PixelSize, luma: UInt8) -> CapturedFrame {
        draw(size) { row, _ in row.update(repeating: luma) }
    }

    static func bars(_ size: PixelSize, step: Int) -> CapturedFrame {
        draw(size) { row, y in row.update(repeating: UInt8(truncatingIfNeeded: 40 + (y + step * 3) / 12 % 8 * 24)) }
    }

    /// Small random tiles, about as hard to encode as a page of text.
    static func tiles(_ size: PixelSize, seed: UInt64) -> CapturedFrame {
        var state = seed
        var tiles = [UInt8](repeating: 0, count: size.width / 4 + 1)
        return draw(size) { row, y in
            if y % 4 == 0 {
                for index in tiles.indices {
                    state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                    tiles[index] = UInt8(truncatingIfNeeded: state >> 56)
                }
            }
            for x in row.indices { row[x] = tiles[x / 4] }
        }
    }

    private static func draw(_ size: PixelSize, row drawRow: (UnsafeMutableBufferPointer<UInt8>, Int) -> Void) -> CapturedFrame {
        var buffer: CVPixelBuffer?
        // Without a surface the hardware encoder could not take it.
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        CVPixelBufferCreate(nil, size.width, size.height, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, attributes, &buffer)
        guard let buffer else { fatalError("no memory for a test picture") }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        withPlane(0, of: buffer) { base, stride in
            for y in 0..<size.height {
                drawRow(UnsafeMutableBufferPointer(start: base + y * stride, count: size.width), y)
            }
        }
        withPlane(1, of: buffer) { base, stride in memset(base, 128, stride * CVPixelBufferGetHeightOfPlane(buffer, 1)) }
        return CapturedFrame(pixelBuffer: buffer, captureTime: CMClockGetTime(CMClockGetHostTimeClock()))
    }

    static func averageLuma(_ frame: CapturedFrame) -> Double {
        let luma = luma(of: frame)
        return Double(luma.reduce(0) { $0 + Int($1) }) / Double(luma.count)
    }

    /// The likeness of two pictures in decibels, by their luma. More is better.
    static func peakSignalToNoise(_ first: CapturedFrame, _ second: CapturedFrame) -> Double {
        let first = luma(of: first), second = luma(of: second)
        guard first.count == second.count else { return 0 }
        let squares = zip(first, second).reduce(0) { sum, pair in
            let difference = Int(pair.0) - Int(pair.1)
            return sum + difference * difference
        }
        return 10 * log10(255 * 255 * Double(first.count) / Double(max(1, squares)))
    }

    private static func luma(of frame: CapturedFrame) -> [UInt8] {
        CVPixelBufferLockBaseAddress(frame.pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(frame.pixelBuffer, .readOnly) }
        var luma: [UInt8] = []
        withPlane(0, of: frame.pixelBuffer) { base, stride in
            for y in 0..<frame.pixelSize.height {
                luma.append(contentsOf: UnsafeBufferPointer(start: base + y * stride, count: frame.pixelSize.width))
            }
        }
        return luma
    }

    private static func withPlane(_ plane: Int, of buffer: CVPixelBuffer, _ body: (UnsafeMutablePointer<UInt8>, Int) -> Void) {
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) else { fatalError("the test picture is not locked") }
        body(base.assumingMemoryBound(to: UInt8.self), CVPixelBufferGetBytesPerRowOfPlane(buffer, plane))
    }
}

/// A value that callbacks on other threads write to.
final class Recorder<Element: Sendable>: Sendable {
    private let storage = OSAllocatedUnfairLock(initialState: [Element]())

    var all: [Element] { storage.withLock { $0 } }
    var count: Int { storage.withLock { $0.count } }

    func add(_ element: Element) { storage.withLock { $0.append(element) } }
}

/// Waits until `condition` holds. The limit is only there to end a test that has failed.
func eventually(
    _ expectation: Comment, within limit: Duration = .seconds(15), sourceLocation: SourceLocation = #_sourceLocation,
    isolation: isolated (any Actor)? = #isolation, _ condition: () -> Bool
) async throws {
    let deadline = ContinuousClock.now + limit
    while !condition() {
        try #require(ContinuousClock.now < deadline, expectation, sourceLocation: sourceLocation)
        try await Task.sleep(for: .milliseconds(5))
    }
}
