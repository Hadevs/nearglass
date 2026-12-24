import CoreGraphics
import Foundation

/// What the viewer sends to the host, as an app message. Nearglass itself does not look inside.
struct Touch: Codable {
    /// In points of the shared window, from its top left corner.
    var location: CGPoint

    init(location: CGPoint) {
        self.location = location
    }

    init(message: Data) throws {
        self = try JSONDecoder().decode(Touch.self, from: message)
    }

    var message: Data {
        get throws { try JSONEncoder().encode(self) }
    }
}
