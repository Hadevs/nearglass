#if os(macOS)
import AppKit
import CoreImage
import Nearglass
import ScreenCaptureKit
import Testing

/// The real ScreenCaptureKit, with a window of the test process. That needs no permission,
/// but a window server, which machines without a session do not have.
private let canCaptureOwnWindow: Bool = {
    guard #available(macOS 14.4, *) else { return false }
    return CGSessionCopyCurrentDictionary() != nil && CGMainDisplayID() != 0
}()

@MainActor
@Suite(.timeLimit(.minutes(1)), .serialized, .enabled(if: canCaptureOwnWindow, "needs a login session on macOS 14.4 or later"))
struct ScreenSourceTests {
    private func makeWindow(size: CGSize) -> NSWindow {
        NSApplication.shared.setActivationPolicy(.accessory)
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: 40, y: 40), size: size), styleMask: .borderless, backing: .buffered, defer: false)
        // Behind everything else, so that a test run does not get in the way.
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.backgroundColor = .systemTeal
        // Something small that always moves. In a virtual machine the first picture of a still
        // window sometimes does not come.
        let blinker = NSView(frame: CGRect(x: 0, y: 0, width: 8, height: 8))
        blinker.wantsLayer = true
        blinker.layer?.backgroundColor = .white
        let blinking = CABasicAnimation(keyPath: "opacity")
        (blinking.fromValue, blinking.toValue, blinking.duration, blinking.repeatCount) = (1, 0, 0.5, .infinity)
        blinker.layer?.add(blinking, forKey: nil)
        window.contentView?.addSubview(blinker)
        window.orderFrontRegardless()
        return window
    }

    @Test func ownWindowIsCapturedInItsSize() async throws {
        let window = makeWindow(size: CGSize(width: 400, height: 300))
        defer { window.close() }
        let capture = try await ScreenSource.ownWindow(CGWindowID(window.windowNumber)).capture(CaptureOptions(maximumDimension: 200))
        #expect(capture.framesPerSecond > 0)
        for try await frame in capture.frames {
            #expect(frame.pointSize == CGSize(width: 400, height: 300))
            #expect(frame.pixelSize == PixelSize(width: 200, height: 150))
            break
        }
    }

    /// A small window, because for those a decoder without labels guesses other colours.
    @Test func viewerSeesTheColoursOfTheWindow() async throws {
        let window = makeWindow(size: CGSize(width: 400, height: 300))
        defer { window.close() }
        window.backgroundColor = NSColor(srgbRed: 200 / 255, green: 60 / 255, blue: 90 / 255, alpha: 1)
        let capture = try await ScreenSource.ownWindow(CGWindowID(window.windowNumber)).capture(CaptureOptions())
        for try await frame in capture.frames {
            let outputs = Recorder<H264Encoder.Output>()
            let encoder = try H264Encoder(size: frame.pixelSize, framesPerSecond: 60, bitrate: 8_000_000) { outputs.add($0) }
            encoder.encode(frame)
            try await eventually("the picture is encoded") { outputs.count > 0 }
            guard case .frame(let encoded) = outputs.all[0] else { throw NearglassError.videoToolbox(-1) }
            let colour = Self.colour(of: try H264Decoder().decode(encoded))
            #expect(zip(colour, [200, 60, 90]).allSatisfy { abs($0 - $1) <= 4 }, "\(colour)")
            break
        }
    }

    private static func colour(of frame: CapturedFrame) -> [Int] {
        var pixel = [UInt8](repeating: 0, count: 4)
        CIContext().render(
            CIImage(cvPixelBuffer: frame.pixelBuffer), toBitmap: &pixel, rowBytes: 4,
            bounds: CGRect(x: 100, y: 100, width: 1, height: 1), format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        return pixel.prefix(3).map(Int.init)
    }

    @Test func resizedWindowEndsTheCaptureAndTheNextOneHasTheNewSize() async throws {
        let window = makeWindow(size: CGSize(width: 400, height: 300))
        defer { window.close() }
        let source = ScreenSource.ownWindow(CGWindowID(window.windowNumber))

        var frames = 0
        await #expect(throws: (any Error).self) {
            for try await _ in try await source.capture(CaptureOptions()).frames {
                frames += 1
                if frames == 1 { window.setContentSize(CGSize(width: 300, height: 400)) }
                window.backgroundColor = frames % 2 == 0 ? .systemTeal : .systemPink
            }
        }
        #expect(frames > 0)
        for try await frame in try await source.capture(CaptureOptions()).frames {
            #expect(frame.pointSize == CGSize(width: 300, height: 400))
            break
        }
    }

    @Test func filterFromThePickerCanBeUsedAsItIs() async throws {
        guard #available(macOS 14.4, *) else { return }
        let window = makeWindow(size: CGSize(width: 320, height: 240))
        defer { window.close() }
        let filter = try await Self.filter(for: CGWindowID(window.windowNumber))
        for try await frame in try await ScreenSource(filter).capture(CaptureOptions()).frames {
            #expect(frame.pointSize == CGSize(width: 320, height: 240))
            break
        }
    }

    /// What the picker would hand over. A new window has no size for a moment.
    @available(macOS 14.4, *)
    private nonisolated static func filter(for id: CGWindowID) async throws -> sending SCContentFilter {
        while true {
            let content = try await SCShareableContent.currentProcess
            if let window = content.windows.first(where: { $0.windowID == id }) {
                let filter = SCContentFilter(desktopIndependentWindow: window)
                if !filter.contentRect.isEmpty { return filter }
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @Test func windowThatIsNotThereCannotBeCaptured() async {
        await #expect(throws: NearglassError.nothingToCapture) {
            _ = try await ScreenSource.ownWindow(0).capture(CaptureOptions())
        }
    }
}
#endif
