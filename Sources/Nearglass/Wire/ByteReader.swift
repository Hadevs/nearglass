import Foundation

/// Reads big-endian fields out of a message body. Running out of bytes throws,
/// so a malformed message can never trap.
struct ByteReader {
    private let data: Data
    private var position: Data.Index

    init(_ data: Data) {
        self.data = data
        position = data.startIndex
    }

    var remaining: Int { data.endIndex - position }

    mutating func integer<T: FixedWidthInteger & UnsignedInteger>(_: T.Type = T.self) throws -> T {
        try take(MemoryLayout<T>.size).reduce(T(0)) { ($0 << 8) | T($1) }
    }

    mutating func bytes(_ count: Int) throws -> Data {
        Data(try take(count))
    }

    /// Bytes behind a 16-bit length.
    mutating func blob() throws -> Data {
        Data(try take(Int(try integer(UInt16.self))))
    }

    mutating func string() throws -> String {
        String(decoding: try blob(), as: UTF8.self)
    }

    mutating func rest() -> Data {
        defer { position = data.endIndex }
        return Data(data[position...])
    }

    private mutating func take(_ count: Int) throws -> Data {
        guard remaining >= count else { throw NearglassError.malformedMessage }
        defer { position += count }
        return data[position..<position + count]
    }
}
