import Foundation
import Testing
@testable import Nearglass

@Suite("Wire messages")
struct WireMessageTests {
    private static let sets = H264ParameterSets(sequence: Data([0x67, 0x64, 0x00]), picture: Data([0x68, 0xEE]))
    private static let screen = ScreenInfo(pointSize: CGSize(width: 1512.5, height: 982), pixelSize: PixelSize(width: 1920, height: 1246))

    private static let all: [WireMessage] = [
        .hello(version: Wire.version, name: "Kitchen iPad 🥐"),
        .frameReceived(id: 0x0102_0304),
        .keyframeRequest,
        .ping(.max),
        .welcome(name: "Büro"),
        .goodbye(reason: "The host stopped sharing."),
        .screen(screen),
        .frame(EncodedFrame(id: 1, captureMicroseconds: 123_456_789_012, parameterSets: sets, data: Data([0, 0, 0, 1, 0x65]))),
        .frame(EncodedFrame(id: .max, captureMicroseconds: .max, parameterSets: nil, data: Data([0, 0, 0, 1, 0x41]))),
        .pong(0),
        .app(Data("tap".utf8)),
        .app(Data()),
    ]

    private static func split(_ message: WireMessage) -> (type: UInt8, body: Data) {
        let bytes = message.encoded()
        return (bytes[4], Data(bytes.dropFirst(5)))
    }

    private static func decoded(_ message: WireMessage) throws -> WireMessage? {
        let (type, body) = split(message)
        return try WireMessage(type: type, body: body)
    }

    /// The length up to which a body has to be complete. What follows may have any length.
    private static func requiredLength(of message: WireMessage) -> Int {
        switch message {
        case .app: 0
        case .frame(let frame): split(message).body.count - frame.data.count
        default: split(message).body.count
        }
    }

    @Test(arguments: all)
    func everyMessageSurvivesTheRoundTrip(message: WireMessage) throws {
        #expect(try Self.decoded(message) == message)
    }

    @Test(arguments: all)
    func theLengthPrefixCountsEverythingBehindIt(message: WireMessage) {
        let bytes = message.encoded()
        #expect(bytes.prefix(4).reduce(0) { $0 << 8 | Int($1) } == bytes.count - 4)
    }

    /// Fixed bytes: a change here breaks the connection to devices with an older version.
    @Test func theBytesOnTheWireStayTheSame() {
        #expect(WireMessage.hello(version: 1, name: "Mac").encoded()
            == Data([0, 0, 0, 16, 0x01]) + Data("NEARGLASS".utf8) + Data([1, 0, 3]) + Data("Mac".utf8))
        #expect(WireMessage.frameReceived(id: 0x0102_0304).encoded() == Data([0, 0, 0, 5, 0x02, 1, 2, 3, 4]))
        #expect(WireMessage.keyframeRequest.encoded() == Data([0, 0, 0, 1, 0x03]))
        #expect(WireMessage.ping(5).encoded() == Data([0, 0, 0, 9, 0x04, 0, 0, 0, 0, 0, 0, 0, 5]))
        #expect(WireMessage.app(Data([9])).encoded() == Data([0, 0, 0, 2, 0x40, 9]))
        #expect(WireMessage.welcome(name: "A").encoded() == Data([0, 0, 0, 5, 0x81, 1, 0, 1, 65]))
        #expect(WireMessage.goodbye(reason: "").encoded() == Data([0, 0, 0, 3, 0x82, 0, 0]))
        #expect(WireMessage.screen(ScreenInfo(pointSize: CGSize(width: 1, height: 2), pixelSize: PixelSize(width: 258, height: 4))).encoded()
            == Data([0, 0, 0, 13, 0x83, 0x3F, 0x80, 0, 0, 0x40, 0, 0, 0, 1, 2, 0, 4]))
        let frame = EncodedFrame(id: 1, captureMicroseconds: 2, parameterSets: H264ParameterSets(sequence: Data([7]), picture: Data([8])), data: Data([9]))
        #expect(WireMessage.frame(frame).encoded()
            == Data([0, 0, 0, 21, 0x84, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 2, 1, 0, 1, 7, 0, 1, 8, 9]))
        #expect(WireMessage.pong(5).encoded() == Data([0, 0, 0, 9, 0x85, 0, 0, 0, 0, 0, 0, 0, 5]))
    }

    @Test(arguments: all)
    func aMessageCutAnywhereIsMalformed(message: WireMessage) {
        let (type, body) = Self.split(message)
        for length in 0..<Self.requiredLength(of: message) {
            #expect(throws: NearglassError.malformedMessage, "cut to \(length) bytes") {
                try WireMessage(type: type, body: body.prefix(length))
            }
        }
    }

    @Test func aHelloWithoutTheMagicWordIsMalformed() {
        var (type, body) = Self.split(.hello(version: Wire.version, name: "Mac"))
        body[0] ^= 1
        #expect(throws: NearglassError.malformedMessage) { try WireMessage(type: type, body: body) }
    }

    /// The host has to read the version to answer with a reason.
    @Test func aHelloOfAnotherVersionStillShowsItsVersion() throws {
        let body = Wire.magic + Data([9, 0xFF])
        #expect(try WireMessage(type: WireMessage.Kind.hello.rawValue, body: body) == .hello(version: 9, name: ""))
    }

    @Test func aWelcomeOfAnotherVersionIsIncompatible() {
        #expect(throws: NearglassError.incompatibleVersion(2)) {
            try WireMessage(type: WireMessage.Kind.welcome.rawValue, body: Data([2, 0, 0]))
        }
    }

    // MARK: - Screen sizes

    private static func screenBody(_ width: Float, _ height: Float, _ pixelWidth: UInt16, _ pixelHeight: UInt16) -> Data {
        var writer = ByteWriter()
        writer.integer(width.bitPattern)
        writer.integer(height.bitPattern)
        writer.integer(pixelWidth)
        writer.integer(pixelHeight)
        return writer.data
    }

    @Test(arguments: [Float.nan, .signalingNaN, .infinity, -.infinity, 0, -0.0, -100, .leastNonzeroMagnitude, 0.99, 100_001, .greatestFiniteMagnitude])
    func screensThatLayoutCannotUseAreMalformed(side: Float) {
        let type = WireMessage.Kind.screen.rawValue
        #expect(throws: NearglassError.malformedMessage) { try WireMessage(type: type, body: Self.screenBody(side, 100, 100, 100)) }
        #expect(throws: NearglassError.malformedMessage) { try WireMessage(type: type, body: Self.screenBody(100, side, 100, 100)) }
    }

    @Test func screensWithoutPixelsAreMalformed() {
        let type = WireMessage.Kind.screen.rawValue
        #expect(throws: NearglassError.malformedMessage) { try WireMessage(type: type, body: Self.screenBody(100, 100, 0, 100)) }
        #expect(throws: NearglassError.malformedMessage) { try WireMessage(type: type, body: Self.screenBody(100, 100, 100, 0)) }
    }

    @Test(arguments: [Float(1), 100_000])
    func theSmallestAndLargestScreensAreAccepted(side: Float) throws {
        let message = try WireMessage(type: WireMessage.Kind.screen.rawValue, body: Self.screenBody(side, side, 1, .max))
        let size = CGSize(width: Double(side), height: Double(side))
        #expect(message == .screen(ScreenInfo(pointSize: size, pixelSize: PixelSize(width: 1, height: 65_535))))
    }

    @Test func pixelSizesOutsideTheFieldAreClampedWithoutTrapping() throws {
        let screen = ScreenInfo(pointSize: CGSize(width: 10, height: 10), pixelSize: PixelSize(width: 70_000, height: 70_000))
        #expect(try Self.decoded(.screen(screen))
            == .screen(ScreenInfo(pointSize: screen.pointSize, pixelSize: PixelSize(width: 65_535, height: 65_535))))
        #expect(WireMessage.screen(ScreenInfo(pointSize: .zero, pixelSize: PixelSize(width: -1, height: 0))).encoded().count == 17)
    }

    // MARK: - Texts

    @Test(arguments: [1025, 65_535, 65_536, 200_000])
    func longTextsAreCutToOneKilobyte(length: Int) throws {
        let text = String(repeating: "n", count: length), cut = String(repeating: "n", count: 1024)
        #expect(try Self.decoded(.hello(version: Wire.version, name: text)) == .hello(version: Wire.version, name: cut))
        #expect(try Self.decoded(.welcome(name: text)) == .welcome(name: cut))
        #expect(try Self.decoded(.goodbye(reason: text)) == .goodbye(reason: cut))
    }

    @Test func textIsCutBetweenCharacters() throws {
        let name = String(repeating: "🥐", count: 20_000)
        #expect(try Self.decoded(.welcome(name: name)) == .welcome(name: String(repeating: "🥐", count: 256)))
    }

    /// The host reads the hello with a small limit and hangs up on anything larger.
    @Test(arguments: [String(repeating: "n", count: 5000), String(repeating: "👨‍👩‍👧‍👦", count: 256)])
    func aHelloFitsItsLimitWhateverTheName(name: String) throws {
        var parser = MessageParser(limit: Wire.maximumHello)
        parser.append(WireMessage.hello(version: Wire.version, name: name).encoded())
        let message = try parser.next()
        guard case .hello(Wire.version, let received) = message else {
            Issue.record("got \(String(describing: message))")
            return
        }
        #expect(!received.isEmpty && name.hasPrefix(received))
    }

    @Test func bytesThatAreNoTextAreReplaced() throws {
        let message = try WireMessage(type: WireMessage.Kind.goodbye.rawValue, body: Data([0, 3, 65, 0xFF, 66]))
        #expect(message == .goodbye(reason: "A\u{FFFD}B"))
    }

    // MARK: - Random bytes

    @Test func randomBodiesThrowOrGiveAMessageThatSurvivesTheRoundTrip() throws {
        var random = SplitMix64(state: 2026)
        let kinds = Self.all.map { Self.split($0).type }
        var accepted = 0
        for _ in 0..<20_000 {
            var body = Data((0..<Int.random(in: 0...64, using: &random)).map { _ in UInt8.random(in: 0...255, using: &random) })
            let type = kinds.randomElement(using: &random)!
            // Otherwise no random body would ever get past the magic word.
            if type == WireMessage.Kind.hello.rawValue { body = Wire.magic + body }
            do {
                guard let message = try WireMessage(type: type, body: body) else { continue }
                accepted += 1
                #expect(try Self.decoded(message) == message)
            } catch is NearglassError {}
        }
        #expect(accepted > 1000)
    }

    @Test func messagesWithFlippedBitsNeverTrap() throws {
        var random = SplitMix64(state: 7)
        for message in Self.all {
            let (type, body) = Self.split(message)
            for index in body.indices {
                var broken = body
                broken[index] ^= 1 << UInt8.random(in: 0..<8, using: &random)
                do { _ = try WireMessage(type: type, body: broken) } catch is NearglassError {}
            }
        }
    }
}

/// Random numbers that are the same in every run.
private struct SplitMix64: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}
