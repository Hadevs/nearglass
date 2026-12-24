import Foundation
import Testing
@testable import Nearglass

@Suite("Link security")
struct LinkSecurityTests {
    /// Python: hashlib.pbkdf2_hmac("sha256", b"H7KQM2XW9T", b"Nearglass code v1", 600000, 32).hex()
    private static let vector = "0ba171cecd6dca21f2a8db1d66eba52a5677d13bb42bbe44f6314236c0b72cb5"

    @Test(arguments: ["H7KQM-2XW9T", " h7kqm 2xw9t\n"])
    func aCodeGivesTheKeyThatPythonGives(code: String) async throws {
        let key = try await SharedKey.derived(fromCode: code)
        #expect(key.rawBytes.map { String(format: "%02x", $0) }.joined() == Self.vector)
    }

    @Test(arguments: [
        ("h7kqm-2xw9t", "H7KQM2XW9T"),
        ("H7KQM 2XW9T", "H7KQM2XW9T"),
        ("\tH7KQM\u{2013}2XW9T\r\n", "H7KQM2XW9T"),
        ("H7KQM\u{00A0}2XW9T.", "H7KQM2XW9T"),
        ("абвгд-12345", "АБВГД12345"),
        ("\u{FF21}\u{FF11}1", "A11"),
        ("cafe\u{0301}", "CAF\u{00C9}"),
        ("- _ -", ""),
        ("", ""),
    ])
    func onlyLettersAndDigitsOfACodeCount(code: String, expected: String) {
        #expect(SharedKey.normalized(code) == expected)
    }

    @Test(arguments: ["", "H7KQM-2XW9", "----------", "абвгдежзи", "1 2 3 4 5 6 7 8 9"])
    func aCodeWithFewerThanTenLettersAndDigitsIsWeak(code: String) async {
        await #expect(throws: NearglassError.weakKey) { try await SharedKey.derived(fromCode: code) }
    }

    @Test func aKeyNeeds32Bytes() throws {
        #expect(throws: NearglassError.weakKey) { try SharedKey(rawBytes: Data()) }
        #expect(throws: NearglassError.weakKey) { try SharedKey(rawBytes: Data(count: 31)) }
        #expect(try SharedKey(rawBytes: Data(count: 32)).rawBytes == Data(count: 32))
        #expect(try SharedKey(rawBytes: Data(count: 64)).rawBytes.count == 64)
    }

    @Test func randomKeysHave32BytesAndDiffer() {
        let keys = (0..<100).map { _ in SharedKey.random().rawBytes }
        #expect(keys.allSatisfy { $0.count == 32 })
        #expect(Set(keys).count == keys.count)
    }

    @Test func randomCodesAreEasyToReadAndLongEnough() throws {
        let codes = (0..<500).map { _ in SharedKey.randomCode() }
        for code in codes {
            #expect(code.wholeMatch(of: /[A-HJKMNP-Z2-9]{5}-[A-HJKMNP-Z2-9]{5}/) != nil, "\(code)")
            #expect(SharedKey.normalized(code).count == 10)
        }
        #expect(Set(codes).count == codes.count)
    }

    @Test func eachKindOfSecurityGivesItsKey() async throws {
        let key = SharedKey.random()
        #expect(try await LinkSecurity.key(key).resolvedKey() == key)
        #expect(try await LinkSecurity.insecurePlaintext.resolvedKey() == nil)
        await #expect(throws: NearglassError.weakKey) { try await LinkSecurity.code("1234").resolvedKey() }
    }
}
