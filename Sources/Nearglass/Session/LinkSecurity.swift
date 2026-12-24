import CommonCrypto
import CryptoKit
import Foundation
import Network
import Security

/// A secret that the host and its viewers share.
public struct SharedKey: Equatable, Sendable {
    /// At least 32 bytes.
    public let rawBytes: Data

    /// Restores a key, for example from the Keychain.
    ///
    /// Do not pass a password here: whoever can get between the two devices could try
    /// passwords until one fits. That is what ``derived(fromCode:)`` is for.
    public init(rawBytes: Data) throws {
        guard rawBytes.count >= 32 else { throw NearglassError.weakKey }
        self.rawBytes = rawBytes
    }

    /// A new random key of 32 bytes.
    public static func random() -> SharedKey {
        SharedKey(unchecked: SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) })
    }

    /// Makes a key from a code that a person reads on one screen and types on another.
    ///
    /// Slow on purpose (PBKDF2 with 600 000 rounds), to make guessing expensive. Only letters
    /// and digits count, and their case does not matter. Throws ``NearglassError/weakKey`` for a code
    /// with fewer than ten letters and digits.
    public static func derived(fromCode code: String) async throws -> SharedKey {
        let code = normalized(code)
        guard code.count >= codeLength else { throw NearglassError.weakKey }
        let password = Array(code.utf8).map(CChar.init(bitPattern:))
        // Off the caller's actor, which is often the main one.
        return await Task.detached(priority: .userInitiated) {
            let salt = Array("Nearglass code v1".utf8)
            var key = [UInt8](repeating: 0, count: 32)
            let status = CCKeyDerivationPBKDF(
                CCPBKDFAlgorithm(kCCPBKDF2), password, password.count, salt, salt.count,
                CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 600_000, &key, key.count)
            precondition(status == kCCSuccess, "PBKDF2 only fails for invalid parameters")
            return SharedKey(unchecked: Data(key))
        }.value
    }

    /// A random code such as `H7KQM-2XW9T`, without letters and digits that look alike.
    /// It holds about 49 bits, so show a new one for every pairing.
    public static func randomCode() -> String {
        let letters = (0..<codeLength).map { _ in codeAlphabet.randomElement()! }
        return String(letters[..<(codeLength / 2)]) + "-" + String(letters[(codeLength / 2)...])
    }

    private static let codeAlphabet = Array("ABCDEFGHJKMNPQRSTUVWXYZ23456789")
    private static let codeLength = 10

    static func normalized(_ code: String) -> String {
        String(code.precomposedStringWithCompatibilityMapping.uppercased().filter { $0.isLetter || $0.isNumber })
    }

    private init(unchecked rawBytes: Data) {
        self.rawBytes = rawBytes
    }
}

/// Keeps the secret out of logs and crash reports.
extension SharedKey: CustomStringConvertible, CustomReflectable {
    public var description: String { "SharedKey(\(rawBytes.count) bytes)" }
    public var customMirror: Mirror { Mirror(self, children: []) }
}

/// How a connection is protected. There is no default: plaintext has to be asked for by name.
public struct LinkSecurity: Sendable {
    private enum Mode {
        case key(SharedKey)
        case code(String)
        case plaintext
    }

    private let mode: Mode

    /// Encrypts with TLS. Only a device with the same key can connect.
    public static func key(_ key: SharedKey) -> Self { Self(mode: .key(key)) }

    /// Encrypts with TLS, with a key made from a typed code. See ``SharedKey/derived(fromCode:)``.
    public static func code(_ code: String) -> Self { Self(mode: .code(code)) }

    /// No encryption, and anyone who can reach the port can watch. For tests and for
    /// links that are already protected, such as a VPN.
    public static var insecurePlaintext: Self { Self(mode: .plaintext) }

    /// The key to use, or nil for plaintext.
    func resolvedKey() async throws -> SharedKey? {
        switch mode {
        case .key(let key): key
        case .code(let code): try await SharedKey.derived(fromCode: code)
        case .plaintext: nil
        }
    }
}

/// Keeps the code and the key out of logs and crash reports.
extension LinkSecurity: CustomStringConvertible, CustomReflectable {
    public var description: String {
        switch mode {
        case .key: "LinkSecurity.key"
        case .code: "LinkSecurity.code"
        case .plaintext: "LinkSecurity.insecurePlaintext"
        }
    }

    public var customMirror: Mirror { Mirror(self, children: []) }
}

enum Transport {
    /// TLS 1.2, because Network.framework does not negotiate TLS 1.3 with a shared key.
    /// The ephemeral key exchange keeps recorded connections private even if the shared
    /// key leaks later.
    private static let cipherSuite = tls_ciphersuite_t(rawValue: UInt16(TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256))!

    static func parameters(key: SharedKey?) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5
        tcp.keepaliveInterval = 2
        tcp.keepaliveCount = 3
        let parameters = NWParameters(tls: key.map(tlsOptions), tcp: tcp)
        parameters.serviceClass = .interactiveVideo
        return parameters
    }

    private static func tlsOptions(for key: SharedKey) -> NWProtocolTLS.Options {
        let options = NWProtocolTLS.Options()
        let secret = HMAC<SHA256>.authenticationCode(for: Data("Nearglass TLS v1".utf8), using: SymmetricKey(data: key.rawBytes))
            .withUnsafeBytes { DispatchData(bytes: $0) }
        let identity = Data("nearglass".utf8).withUnsafeBytes { DispatchData(bytes: $0) }
        let security = options.securityProtocolOptions
        sec_protocol_options_add_pre_shared_key(security, secret as __DispatchData, identity as __DispatchData)
        sec_protocol_options_append_tls_ciphersuite(security, cipherSuite)
        sec_protocol_options_set_min_tls_protocol_version(security, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(security, .TLSv12)
        // A resumed session does not prove the key again. It would let a viewer in after
        // the key has changed.
        sec_protocol_options_set_tls_resumption_enabled(security, false)
        sec_protocol_options_set_tls_tickets_enabled(security, false)
        return options
    }

    /// Naming a cipher suite does not switch the others off, so the outcome is checked
    /// once the connection is up, before anything is sent.
    static func isForwardSecret(_ connection: NWConnection) -> Bool {
        guard let tls = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else { return false }
        return sec_protocol_metadata_get_negotiated_tls_ciphersuite(tls.securityProtocolMetadata) == cipherSuite
    }
}
