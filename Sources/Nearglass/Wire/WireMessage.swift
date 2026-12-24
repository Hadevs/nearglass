import Foundation

/// Constants of the wire protocol. See `PROTOCOL.md`.
enum Wire {
    static let version: UInt8 = 1
    /// Opens the hello, so that a stray client is turned away at once.
    static let magic = Data("NEARGLASS".utf8)
    static let bonjourType = "_nearglass._tcp"
    /// The largest message each side accepts, without the length prefix.
    static let maximumHello = 4 << 10
    static let maximumFromViewer = 64 << 10
    static let maximumFromHost = 16 << 20
    /// Of an app message. The same both ways, so that it does not depend on who sends it.
    static let maximumAppMessage = maximumFromViewer - 1
    /// Names and reasons end up on screen: longer ones are cut, at both ends. In bytes.
    static let maximumTextLength = 1 << 10
}

/// Everything that crosses the connection.
enum WireMessage: Equatable, Sendable {
    // Viewer to host.
    case hello(version: UInt8, name: String)
    case frameReceived(id: UInt32)
    case keyframeRequest
    case ping(UInt64)

    // Host to viewer.
    case welcome(name: String)
    /// The end of the session, or a refusal to start one.
    case goodbye(reason: String)
    case screen(ScreenInfo)
    case frame(EncodedFrame)
    case pong(UInt64)

    // Both ways.
    case app(Data)

    enum Kind: UInt8 {
        case hello = 0x01, frameReceived, keyframeRequest, ping
        case app = 0x40
        case welcome = 0x81, goodbye, screen, frame, pong
    }
}

extension WireMessage {
    /// The whole message, length prefix included.
    func encoded() -> Data {
        var body = ByteWriter()
        let kind: Kind
        switch self {
        case .hello(let version, let name):
            kind = .hello
            body.raw(Wire.magic)
            body.integer(version)
            body.string(name.shortened)
        case .frameReceived(let id):
            kind = .frameReceived
            body.integer(id)
        case .keyframeRequest:
            kind = .keyframeRequest
        case .ping(let stamp):
            kind = .ping
            body.integer(stamp)
        case .welcome(let name):
            kind = .welcome
            body.integer(Wire.version)
            body.string(name.shortened)
        case .goodbye(let reason):
            kind = .goodbye
            body.string(reason.shortened)
        case .screen(let screen):
            kind = .screen
            body.screen(screen)
        case .frame(let frame):
            kind = .frame
            body.integer(frame.id)
            body.integer(frame.captureMicroseconds)
            body.integer(UInt8(frame.isKeyframe ? 1 : 0))
            if let sets = frame.parameterSets {
                body.blob(sets.sequence)
                body.blob(sets.picture)
            }
            body.raw(frame.data)
        case .pong(let stamp):
            kind = .pong
            body.integer(stamp)
        case .app(let data):
            kind = .app
            body.raw(data)
        }
        var message = ByteWriter()
        message.integer(UInt32(body.data.count + 1))
        message.integer(kind.rawValue)
        message.raw(body.data)
        return message.data
    }

    /// Reads a message body. Returns nil for a type this version does not know,
    /// which is skipped so that later versions can add messages.
    init?(type: UInt8, body: Data) throws {
        guard let kind = Kind(rawValue: type) else { return nil }
        var reader = ByteReader(body)
        switch kind {
        case .hello:
            guard try reader.bytes(Wire.magic.count) == Wire.magic else { throw NearglassError.malformedMessage }
            // The version comes first and stays there, so that every version can read it.
            let version: UInt8 = try reader.integer()
            self = .hello(version: version, name: version == Wire.version ? try reader.shortString() : "")
        case .frameReceived:
            self = .frameReceived(id: try reader.integer())
        case .keyframeRequest:
            self = .keyframeRequest
        case .ping:
            self = .ping(try reader.integer())
        case .welcome:
            let version: UInt8 = try reader.integer()
            guard version == Wire.version else { throw NearglassError.incompatibleVersion(version) }
            self = .welcome(name: try reader.shortString())
        case .goodbye:
            self = .goodbye(reason: try reader.shortString())
        case .screen:
            self = .screen(try reader.screen())
        case .frame:
            let id: UInt32 = try reader.integer()
            let captured: UInt64 = try reader.integer()
            let isKeyframe = try reader.integer(UInt8.self) == 1
            let sets = isKeyframe ? H264ParameterSets(sequence: try reader.blob(), picture: try reader.blob()) : nil
            self = .frame(EncodedFrame(id: id, captureMicroseconds: captured, parameterSets: sets, data: reader.rest()))
        case .pong:
            self = .pong(try reader.integer())
        case .app:
            guard body.count <= Wire.maximumAppMessage else { throw NearglassError.messageTooLarge(body.count) }
            self = .app(reader.rest())
        }
    }
}

private extension String {
    /// Cut between two characters. One character can be very long, so bytes are counted.
    var shortened: String {
        guard utf8.count > Wire.maximumTextLength else { return self }
        var size = 0
        return String(prefix { character in
            size += character.utf8.count
            return size <= Wire.maximumTextLength
        })
    }
}

private extension ByteWriter {
    mutating func screen(_ screen: ScreenInfo) {
        integer(Float(screen.pointSize.width).bitPattern)
        integer(Float(screen.pointSize.height).bitPattern)
        integer(UInt16(clamping: screen.pixelSize.width))
        integer(UInt16(clamping: screen.pixelSize.height))
    }
}

private extension ByteReader {
    mutating func shortString() throws -> String { try string().shortened }

    /// Sizes reach layout code, so NaN, infinite and empty ones are turned away here.
    mutating func screen() throws -> ScreenInfo {
        let points = [Float(bitPattern: try integer()), Float(bitPattern: try integer())]
        let pixels: [UInt16] = [try integer(), try integer()]
        guard points.allSatisfy({ $0.isFinite && $0 >= 1 && $0 <= 100_000 }), pixels.allSatisfy({ $0 > 0 }) else {
            throw NearglassError.malformedMessage
        }
        return ScreenInfo(pointSize: CGSize(width: Double(points[0]), height: Double(points[1])),
                          pixelSize: PixelSize(width: Int(pixels[0]), height: Int(pixels[1])))
    }
}
