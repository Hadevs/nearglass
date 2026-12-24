#if os(macOS)
import Foundation

struct Options {
    static let usage = """
        Measures the whole path on this Mac: a window with a running clock is captured, encoded,
        sent over TLS on the loopback interface, decoded, and the clock is read back from the pixels.

        Usage: nearglass-bench [options]

          --seconds <n>      how long to measure (12)
          --size <w>x<h>     size of the window in points (1920x1080)
          --max <n>          long side of the video in pixels (1920)
          --calm             only the clock moves, instead of a page that scrolls all the time
          --link <n>         limits the link to n Mbit/s during the middle third
          --no-flow          no limit on frames in flight and a fixed bitrate, for comparison
          --csv <file>       writes the age of every frame

        The window belongs to this tool, so no Screen Recording permission is needed. It stays
        behind all others. Results leave out Wi-Fi and the display of the viewer.
        """

    var seconds = 12.0
    var size = CGSize(width: 1920, height: 1080)
    var maximumDimension = 1920
    var isCalm = false
    var linkMegabits: Double?
    var hasFlow = true
    var csv: String?

    init(_ arguments: [String]) throws {
        var rest = arguments[...]
        func value(_ name: String) throws -> String {
            guard let value = rest.popFirst() else { throw UsageError(description: "\(name) needs a value") }
            return value
        }
        func number(_ name: String) throws -> Double {
            let text = try value(name)
            guard let number = Double(text), number > 0 else { throw UsageError(description: "\(name): \(text) is not a positive number") }
            return number
        }
        while let argument = rest.popFirst() {
            switch argument {
            case "--seconds": seconds = try number(argument)
            case "--size":
                let sides = try value(argument).split(separator: "x").compactMap { Double($0) }
                guard sides.count == 2, sides[0] >= 600, sides[1] >= 200 else { throw UsageError(description: "--size needs at least 600x200") }
                size = CGSize(width: sides[0], height: sides[1])
            case "--max": maximumDimension = Int(try number(argument))
            case "--calm": isCalm = true
            case "--link": linkMegabits = try number(argument)
            case "--no-flow": hasFlow = false
            case "--csv": csv = try value(argument)
            case "--help", "-h": throw UsageError(description: Self.usage)
            default: throw UsageError(description: "unknown option \(argument)\n\n\(Self.usage)")
            }
        }
    }
}

struct UsageError: Error, CustomStringConvertible {
    let description: String
}
#endif
