import Foundation

/// Builds a message body out of big-endian fields.
struct ByteWriter {
    private(set) var data = Data()

    mutating func integer<T: FixedWidthInteger & UnsignedInteger>(_ value: T) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }

    /// Bytes behind a 16-bit length. Anything past 65535 bytes is cut.
    mutating func blob(_ bytes: Data) {
        let fitting = bytes.prefix(Int(UInt16.max))
        integer(UInt16(fitting.count))
        data.append(fitting)
    }

    mutating func string(_ text: String) {
        blob(Data(text.utf8))
    }

    mutating func raw(_ bytes: Data) {
        data.append(bytes)
    }
}
