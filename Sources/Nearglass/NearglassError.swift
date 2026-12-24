import Foundation
import Network

/// Everything this package throws on its own account. Errors from
/// ScreenCaptureKit and Network.framework are passed through unchanged.
public enum NearglassError: Error, Equatable, Sendable {
    /// There is no display or window to capture.
    case nothingToCapture
    /// VideoToolbox refused to create or run an H.264 session.
    case videoToolbox(OSStatus)
    /// The other side sent bytes that do not follow the protocol.
    case malformedMessage
    /// A message is above the size limit, one of your own or one the other side announced.
    case messageTooLarge(Int)
    /// The other side speaks another version of the protocol.
    case incompatibleVersion(UInt8)
    /// The host turned the viewer away or ended the stream, with a reason to show.
    case closedByHost(String)
    /// The connection did not open, or the other side went silent.
    case timedOut
    /// The key does not match the one on the other side.
    case wrongKey
    /// A key below 32 bytes, or a code with fewer than ten letters and digits.
    case weakKey
    /// The connection came up without forward secrecy, which this package insists on.
    case insecureHandshake
    /// The other side closed the connection, or it broke.
    case disconnected
    /// There is no connection to send on.
    case notConnected
    /// This host is already running.
    case alreadyRunning
}

extension NearglassError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .nothingToCapture: "There is no display or window to capture."
        case .videoToolbox(let status): "The H.264 codec failed (OSStatus \(status))."
        case .malformedMessage: "The other side sent data that does not follow the protocol."
        case .messageTooLarge(let size): "A message of \(size) bytes is above the size limit."
        case .incompatibleVersion(let version): "The other side speaks protocol version \(version), this one speaks \(Wire.version)."
        case .closedByHost(let reason): reason
        case .timedOut: "The other side did not answer in time."
        case .wrongKey: "The key does not match the one on the other side."
        case .weakKey: "The key is too short to be safe."
        case .insecureHandshake: "The connection could not be encrypted with forward secrecy."
        case .disconnected: "The connection was closed."
        case .notConnected: "There is no connection."
        case .alreadyRunning: "It is already running."
        }
    }
}

extension Error {
    /// For people. `NWError` has only a text for developers.
    var message: String {
        guard case .posix(let code)? = self as? NWError else { return localizedDescription }
        return String(cString: strerror(code.rawValue))
    }
}
