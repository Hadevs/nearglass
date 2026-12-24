import Darwin
import Foundation
import Testing
@testable import Nearglass

@Suite("Message parser")
struct MessageParserTests {
    private static let samples: [WireMessage] = [
        .hello(version: Wire.version, name: "Kitchen iPad"),
        .keyframeRequest,
        .ping(0x0102_0304_0506_0708),
        .app(Data()),
        .app(Data((0...255).map(UInt8.init))),
        .frameReceived(id: .max),
    ]

    /// A message with any type byte, which `WireMessage` itself would not write.
    private static func raw(type: UInt8, body: Data = Data()) -> Data {
        prefix(UInt32(body.count + 1)) + [type] + body
    }

    private static func prefix(_ length: UInt32) -> Data {
        withUnsafeBytes(of: length.bigEndian) { Data($0) }
    }

    /// The bytes the parser holds. Private, but the promise about memory is about them.
    private static func buffer(of parser: MessageParser) throws -> Data {
        try #require(Mirror(reflecting: parser).descendant("buffer") as? Data)
    }

    private static func drain(_ parser: inout MessageParser) throws -> [WireMessage] {
        var messages: [WireMessage] = []
        while let message = try parser.next() { messages.append(message) }
        return messages
    }

    @Test func messagesArrivingByteByByteComeOutWithTheirLastByte() throws {
        var parser = MessageParser(limit: 1024)
        for message in Self.samples {
            let bytes = message.encoded()
            for byte in bytes.dropLast() {
                parser.append(Data([byte]))
                #expect(try parser.next() == nil)
            }
            parser.append(bytes.suffix(1))
            #expect(try parser.next() == message)
            #expect(try parser.next() == nil)
        }
    }

    @Test func manyMessagesInOneChunkComeOutInOrder() throws {
        let messages = (0..<20_000).map { WireMessage.frameReceived(id: $0) }
        var parser = MessageParser(limit: 1024)
        parser.append(messages.reduce(into: Data()) { $0 += $1.encoded() })
        #expect(try Self.drain(&parser) == messages)
    }

    @Test(arguments: [1, 3, 4, 5, 6, 7, 64, 271, 1000])
    func chunkBordersDoNotMatter(size: Int) throws {
        let stream = Self.samples.reduce(into: Data()) { $0 += $1.encoded() }
        var parser = MessageParser(limit: 1024)
        var received: [WireMessage] = []
        for start in stride(from: 0, to: stream.count, by: size) {
            // A slice, whose indices do not start at zero.
            parser.append(stream[start..<min(start + size, stream.count)])
            received += try Self.drain(&parser)
        }
        #expect(received == Self.samples)
    }

    @Test func aLengthOfZeroIsMalformed() {
        var parser = MessageParser(limit: 1024)
        parser.append(Self.prefix(0))
        #expect(throws: NearglassError.malformedMessage) { try parser.next() }
    }

    @Test func theLargestLengthIsRefusedFromItsPrefixAlone() {
        var parser = MessageParser(limit: Wire.maximumFromHost)
        parser.append(Self.prefix(.max))
        #expect(throws: NearglassError.messageTooLarge(0xFFFF_FFFF)) { try parser.next() }
    }

    @Test func aMessageOfExactlyTheLimitIsAccepted() throws {
        let message = WireMessage.app(Data(count: 99))
        var parser = MessageParser(limit: 100)
        parser.append(message.encoded())
        #expect(try parser.next() == message)

        parser.append(Self.prefix(101))
        #expect(throws: NearglassError.messageTooLarge(101)) { try parser.next() }
    }

    @Test func aRaisedLimitCoversBytesThatAreAlreadyBuffered() throws {
        let hello = WireMessage.hello(version: Wire.version, name: "Mac"), large = WireMessage.app(Data(count: 5000))
        var parser = MessageParser(limit: Wire.maximumHello)
        parser.append(hello.encoded() + large.encoded())
        #expect(try parser.next() == hello)
        #expect(throws: NearglassError.messageTooLarge(5001)) { try parser.next() }

        parser.limit = Wire.maximumFromViewer
        #expect(try parser.next() == large)
        #expect(try parser.next() == nil)
    }

    @Test func unknownTypesAreSkipped() throws {
        var parser = MessageParser(limit: 1024)
        parser.append(Self.raw(type: 0x7F) + Self.raw(type: 0xFF, body: Data(count: 300)) + WireMessage.ping(7).encoded())
        parser.append(Self.raw(type: 0x00, body: Data([1, 2, 3])))
        #expect(try Self.drain(&parser) == [.ping(7)])
    }

    @Test func aBrokenMessageThrowsAndTheNextOneIsIntact() throws {
        var parser = MessageParser(limit: 1024)
        parser.append(Self.raw(type: WireMessage.Kind.ping.rawValue, body: Data([1, 2, 3])) + WireMessage.ping(7).encoded())
        #expect(throws: NearglassError.malformedMessage) { try parser.next() }
        #expect(try parser.next() == .ping(7))
    }

    /// The viewer accepts large messages, but only for frames.
    @Test func appMessagesHaveALimitOfTheirOwn() throws {
        var parser = MessageParser(limit: Wire.maximumFromHost)
        parser.append(WireMessage.app(Data(count: Wire.maximumAppMessage)).encoded())
        #expect(try Self.drain(&parser).count == 1)
        parser.append(WireMessage.app(Data(count: Wire.maximumAppMessage + 1)).encoded())
        #expect(throws: NearglassError.messageTooLarge(Wire.maximumAppMessage + 1)) { try parser.next() }
    }

    @Test func aLargeMessageGivesItsMemoryBack() throws {
        var parser = MessageParser(limit: Wire.maximumFromHost)
        parser.append(WireMessage.frame(EncodedFrame(id: 1, captureMicroseconds: 0, parameterSets: nil, data: Data(count: 8 << 20))).encoded())
        #expect(try Self.drain(&parser).count == 1)
        #expect(try Self.buffer(of: parser).isEmpty)

        // The capacity of the buffer cannot be asked for, but the allocator knows the size.
        parser.append(Data(count: 1))
        let allocated = try Self.buffer(of: parser).withUnsafeBytes { malloc_size($0.baseAddress) }
        #expect(allocated < 1 << 20)
    }

    @Test func aStreamThatNeverEndsOnABorderStaysSmall() throws {
        let message = WireMessage.app(Data(count: 60_000)).encoded()
        var parser = MessageParser(limit: 1 << 20)
        parser.append(message.prefix(10))
        var largest = 0, count = 0
        for _ in 0..<200 {
            parser.append(message.dropFirst(10) + message.prefix(10))
            count += try Self.drain(&parser).count
            largest = max(largest, try Self.buffer(of: parser).count)
        }
        #expect(count == 200)
        #expect(largest < 2 << 20)
    }

    @Test func aPeerThatAnnouncesTooMuchIsNotBuffered() throws {
        var parser = MessageParser(limit: Wire.maximumHello)
        parser.append(Self.prefix(5000))
        #expect(throws: NearglassError.messageTooLarge(5000)) { try parser.next() }
        #expect(try Self.buffer(of: parser).count == 4)
    }
}
