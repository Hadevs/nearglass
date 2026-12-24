import CoreGraphics
import Testing
@testable import Nearglass

@Suite("Touch mapping")
struct ScreenInfoTests {
    /// Shown in a view of 1000 by 1000 it is half as large, with bars of 250 above and below.
    private let wide = ScreenInfo(pointSize: CGSize(width: 2000, height: 1000), pixelSize: PixelSize(width: 1920, height: 960))
    /// Shown in a view of 1000 by 1000 it has bars of 250 on the left and right.
    private let tall = ScreenInfo(pointSize: CGSize(width: 1000, height: 2000), pixelSize: PixelSize(width: 960, height: 1920))
    private let view = CGSize(width: 1000, height: 1000)

    private func expect(_ point: CGPoint?, near expected: CGPoint, sourceLocation: SourceLocation = #_sourceLocation) {
        guard let point else {
            Issue.record("no point", sourceLocation: sourceLocation)
            return
        }
        #expect(abs(point.x - expected.x) < 0.001 && abs(point.y - expected.y) < 0.001, "\(point)", sourceLocation: sourceLocation)
    }

    @Test func thePictureIsCentredAndKeepsItsShape() {
        #expect(wide.pictureFrame(in: view) == CGRect(x: 0, y: 250, width: 1000, height: 500))
        #expect(tall.pictureFrame(in: view) == CGRect(x: 250, y: 0, width: 500, height: 1000))
        #expect(wide.pictureFrame(in: CGSize(width: 4000, height: 2000)) == CGRect(x: 0, y: 0, width: 4000, height: 2000))
    }

    @Test func theCornersOfThePictureAreTheCornersOfTheScreen() {
        expect(wide.screenPoint(at: CGPoint(x: 0, y: 250), in: view), near: .zero)
        expect(wide.screenPoint(at: CGPoint(x: 999.5, y: 250), in: view), near: CGPoint(x: 1999, y: 0))
        expect(wide.screenPoint(at: CGPoint(x: 0, y: 749.5), in: view), near: CGPoint(x: 0, y: 999))
        expect(wide.screenPoint(at: CGPoint(x: 999.5, y: 749.5), in: view), near: CGPoint(x: 1999, y: 999))
        expect(tall.screenPoint(at: CGPoint(x: 250, y: 0), in: view), near: .zero)
        expect(tall.screenPoint(at: CGPoint(x: 749.5, y: 999.5), in: view), near: CGPoint(x: 999, y: 1999))
    }

    @Test func theMiddleStaysTheMiddle() {
        expect(wide.screenPoint(at: CGPoint(x: 500, y: 500), in: view), near: CGPoint(x: 1000, y: 500))
        expect(tall.screenPoint(at: CGPoint(x: 500, y: 500), in: view), near: CGPoint(x: 500, y: 1000))
    }

    @Test func touchesInTheBarsHitNothing() {
        for y in [0, 249.9, 750.1, 999] { #expect(wide.screenPoint(at: CGPoint(x: 500, y: y), in: view) == nil) }
        for x in [0, 249.9, 750.1, 999] { #expect(tall.screenPoint(at: CGPoint(x: x, y: 500), in: view) == nil) }
    }

    @Test func touchesOutsideTheViewHitNothing() {
        #expect(wide.screenPoint(at: CGPoint(x: -1, y: 500), in: view) == nil)
        #expect(wide.screenPoint(at: CGPoint(x: 1001, y: 500), in: view) == nil)
        #expect(wide.screenPoint(at: CGPoint(x: CGFloat.nan, y: 500), in: view) == nil)
    }

    @Test(arguments: [CGSize.zero, CGSize(width: 0, height: 500), CGSize(width: 500, height: 0), CGSize(width: -10, height: 10)])
    func aViewWithoutAnAreaHasNoPoints(size: CGSize) {
        #expect(wide.screenPoint(at: .zero, in: size) == nil)
        #expect(wide.screenPoint(at: CGPoint(x: 5, y: 5), in: size) == nil)
    }

    @Test func aScreenWithoutASizeDoesNotDivideByZero() {
        let empty = ScreenInfo(pointSize: .zero, pixelSize: PixelSize(width: 0, height: 0))
        #expect(empty.pictureFrame(in: view) == CGRect(origin: .zero, size: view))
        #expect(empty.screenPoint(at: CGPoint(x: 5, y: 5), in: view) == .zero)
    }
}
