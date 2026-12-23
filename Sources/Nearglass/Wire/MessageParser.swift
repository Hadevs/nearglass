import Foundation

/// Cuts a byte stream back into messages.
///
/// The peer is not trusted: a length above `limit` throws before anything is
/// buffered for it, so memory stays bounded by `limit` plus one chunk.
struct MessageParser {
    /// Consumed bytes are dropped once the buffer is empty, or in one go past
    /// this many. Shifting the rest after every message would make a chunk with
    /// many messages take quadratic time.
    private static let compactThreshold = 1 << 20

    /// The largest message to accept, without the length prefix.
    var limit: Int
    private var buffer = Data()
    private var offset = 0

    init(limit: Int) {
        self.limit = limit
    }

    /// Adds received bytes. Call `next()` until it returns nil afterwards.
    mutating func append(_ chunk: Data) {
        buffer.append(chunk)
    }

    /// The next complete message, or nil when more bytes are needed. Messages of
    /// an unknown type are skipped.
    mutating func next() throws -> WireMessage? {
        while let (type, body) = try nextRaw() {
            if let message = try WireMessage(type: type, body: body) { return message }
        }
        return nil
    }

    private mutating func nextRaw() throws -> (type: UInt8, body: Data)? {
        let available = buffer.count - offset
        guard available >= 4 else {
            compact()
            return nil
        }
        let start = buffer.startIndex + offset
        let length = buffer[start..<start + 4].reduce(0) { $0 << 8 | Int($1) }
        guard length > 0 else { throw NearglassError.malformedMessage }
        guard length <= limit else { throw NearglassError.messageTooLarge(length) }
        guard available >= 4 + length else {
            compact()
            return nil
        }
        offset += 4 + length
        return (buffer[start + 4], buffer.subdata(in: start + 5..<start + 4 + length))
    }

    private mutating func compact() {
        if offset == buffer.count {
            buffer.removeAll(keepingCapacity: buffer.count <= Self.compactThreshold)
            offset = 0
        } else if offset > Self.compactThreshold {
            buffer.removeSubrange(buffer.startIndex..<buffer.startIndex + offset)
            offset = 0
        }
    }
}
