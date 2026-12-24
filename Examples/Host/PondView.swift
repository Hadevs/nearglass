import SwiftUI

struct Ripple {
    static let lifetime = 3.0

    var center: CGPoint
    var start: Date
}

/// A field of dots that moves like water. Rings run through it from every touch.
struct PondView: View {
    let ripples: [Ripple]

    private static let spacing = 12.0

    var body: some View {
        TimelineView(.animation) { timeline in
            Canvas(opaque: true) { context, size in
                context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(red: 0.035, green: 0.043, blue: 0.09)))
                draw(in: context, size: size, date: timeline.date)
            }
        }
        .ignoresSafeArea()
    }

    private func draw(in context: GraphicsContext, size: CGSize, date: Date) {
        let time = date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 3600)
        let columns = Int(size.width / Self.spacing) + 2, rows = Int(size.height / Self.spacing) + 2
        for row in 0..<rows {
            for column in 0..<columns {
                let home = CGPoint(x: Double(column) * Self.spacing, y: Double(row) * Self.spacing)
                let height = swell(at: home, time: time) + rings(at: home, date: date)
                let radius = max(0.6, 1.8 + height * 2.3)
                let center = CGPoint(x: home.x, y: home.y - height * 5)
                let dot = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
                context.fill(Path(ellipseIn: dot), with: .color(color(at: home, in: size, height: height)))
            }
        }
    }

    /// Slow waves from three directions, between -1 and 1.
    private func swell(at point: CGPoint, time: Double) -> Double {
        let long = sin(point.x * 0.011 + time * 1.1)
        let cross = sin(point.y * 0.017 - time * 0.8 + point.x * 0.004)
        let short = sin((point.x + point.y) * 0.021 + time * 1.7)
        return (long + cross + short * 0.6) / 2.6
    }

    private func rings(at point: CGPoint, date: Date) -> Double {
        ripples.reduce(0) { sum, ripple in
            let age = date.timeIntervalSince(ripple.start)
            guard age >= 0, age < Ripple.lifetime else { return sum }
            let distance = hypot(point.x - ripple.center.x, point.y - ripple.center.y)
            let behindFront = age * 260 - distance
            guard behindFront > 0 else { return sum }
            let fading = (1 - age / Ripple.lifetime) * exp(-behindFront / 90)
            return sum + sin(behindFront * 0.085) * fading * 1.6
        }
    }

    /// Coral on the left, violet in the middle, turquoise on the right. Crests are brighter.
    private func color(at point: CGPoint, in size: CGSize, height: Double) -> Color {
        let across = min(max((point.x + point.y * 0.35) / (size.width + size.height * 0.35), 0), 1)
        let hue = 1.02 - across * 0.52
        let light = min(max((height + 1) / 2, 0), 1)
        return Color(hue: hue.truncatingRemainder(dividingBy: 1), saturation: 0.78 - light * 0.28, brightness: 0.34 + light * 0.66)
    }
}
