#if os(macOS)
import AppKit
import QuartzCore

/// The window that gets captured: the clock, and a page of colourful text lines that
/// scrolls like somebody reading in a hurry.
@MainActor
final class ClockWindow: NSObject {
    private let window: NSWindow
    private let cells: [[CALayer]]
    private let page: CALayer?
    private var link: CADisplayLink?
    private var offset: CGFloat = 0

    /// When the clock was drawn.
    private(set) var draws: [CFTimeInterval] = []
    var windowID: CGWindowID { CGWindowID(window.windowNumber) }

    init(size: CGSize, isCalm: Bool) {
        window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
        // Behind everything else. The capture sees it all the same.
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false

        let view = NSView(frame: CGRect(origin: .zero, size: size))
        view.wantsLayer = true
        // AppKit resets the geometry of the view's own layer, so the flipped one is inside it.
        let root = CALayer()
        root.frame = view.bounds
        root.isGeometryFlipped = true
        root.masksToBounds = true
        root.backgroundColor = CGColor(gray: 0.09, alpha: 1)
        view.layer?.addSublayer(root)

        page = isCalm ? nil : Self.makePage(size: size)
        if let page { root.addSublayer(page) }

        let backdrop = CALayer()
        backdrop.backgroundColor = CGColor(gray: 0.5, alpha: 1)
        backdrop.frame = Clock.frame(row: 0, column: 0).union(Clock.frame(row: 1, column: Clock.bits - 1)).insetBy(dx: -8, dy: -8)
        root.addSublayer(backdrop)
        cells = (0..<2).map { row in
            (0..<Clock.bits).map { column in
                let cell = CALayer()
                cell.frame = Clock.frame(row: row, column: column)
                root.addSublayer(cell)
                return cell
            }
        }
        super.init()
        window.contentView = view
        window.orderFrontRegardless()
        // The link of the view would stop as soon as other windows cover all of it.
        link = (window.screen ?? NSScreen.main)?.displayLink(target: self, selector: #selector(draw))
        link?.add(to: .main, forMode: .common)
    }

    func close() {
        link?.invalidate()
        window.close()
    }

    @objc private func draw() {
        let now = CACurrentMediaTime(), ticks = Clock.ticks(at: now)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (row, cells) in cells.enumerated() {
            for (column, cell) in cells.enumerated() {
                cell.backgroundColor = Clock.isWhite(row: row, column: column, ticks: ticks) ? .white : .black
            }
        }
        if let page {
            offset = (offset + 6).truncatingRemainder(dividingBy: page.bounds.height / 2)
            page.position = CGPoint(x: 0, y: -offset)
        }
        CATransaction.commit()
        draws.append(now)
    }

    /// Twice the same page on top of each other, so that it can scroll for ever.
    private static func makePage(size: CGSize) -> CALayer {
        let width = Int(size.width), height = Int(size.height)
        let context = CGContext(data: nil, width: width, height: height * 2, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        var generator = SplitMix(state: 7)
        for line in 0..<(height / 18) {
            var x = 24.0 + Double(Int.random(in: 0...3, using: &generator)) * 28
            while x < Double(width) - 60 {
                let word = Double.random(in: 14...90, using: &generator)
                context.setFillColor(CGColor(srgbRed: .random(in: 0.4...1, using: &generator), green: .random(in: 0.4...1, using: &generator),
                                             blue: .random(in: 0.4...1, using: &generator), alpha: 1))
                // Strokes about as thin as those of letters.
                for stroke in Swift.stride(from: 0, to: word, by: 4) {
                    let tall = Double.random(in: 5...11, using: &generator)
                    for copy in 0..<2 { context.fill(CGRect(x: x + stroke, y: Double(line * 18 + copy * height) + 3, width: 2, height: tall)) }
                }
                x += word + 9
            }
        }
        let page = CALayer()
        page.contents = context.makeImage()
        page.anchorPoint = .zero
        page.bounds = CGRect(x: 0, y: 0, width: width, height: height * 2)
        return page
    }
}

private struct SplitMix: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
#endif
