import Foundation
import Network
import os

/// One connection that carries `WireMessage`s.
final class Link: Sendable {
    private let connection: NWConnection
    private let isEncrypted: Bool
    private let queue = DispatchQueue(label: "nearglass.link", qos: .userInteractive)
    private let lastReceived = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
    private let unsentBytes = OSAllocatedUnfairLock(initialState: 0)

    /// Far more than the flow control lets wait. Only a peer that confirms frames without
    /// reading them gets here, or an app that sends messages without a break.
    private static let maximumUnsentBytes = 32 << 20

    init(_ connection: NWConnection, isEncrypted: Bool) {
        self.connection = connection
        self.isEncrypted = isEncrypted
    }

    var peer: String { connection.endpoint.debugDescription }

    /// The other side without its port, which differs for every connection.
    var peerAddress: String {
        guard case .hostPort(let host, _) = connection.endpoint else { return peer }
        return "\(host)"
    }

    /// How long nothing has come in.
    var silence: Duration { lastReceived.withLock { $0.duration(to: .now) } }

    /// Connects and finishes the TLS handshake.
    func open(timeout: Duration) async throws {
        try await withTimeout(timeout) { [self] in
            let once = OneShot()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    once.wait(with: continuation)
                    connection.stateUpdateHandler = { @Sendable state in
                        switch state {
                        case .ready:
                            once.resume(with: .success(()))
                        case .failed(let error):
                            once.resume(with: .failure(Self.meaning(of: error)))
                        case .waiting(let error) where Self.isFinal(error):
                            once.resume(with: .failure(Self.meaning(of: error)))
                        case .cancelled:
                            once.resume(with: .failure(CancellationError()))
                        default:
                            // Waiting for a network, or for the user to allow local connections.
                            break
                        }
                    }
                    connection.start(queue: queue)
                }
            } onCancel: { [connection] in
                connection.cancel()
                // A connection that was cancelled before it started reports nothing.
                once.resume(with: .failure(CancellationError()))
            }
        }
        guard !isEncrypted || Transport.isForwardSecret(connection) else {
            close()
            throw NearglassError.insecureHandshake
        }
        lastReceived.withLock { $0 = .now }
    }

    /// Hands a message to the connection and returns at once. Messages arrive in the
    /// order of the calls. `completion` is called when this one is on its way.
    func send(_ message: WireMessage, completion: (@Sendable () -> Void)? = nil) {
        let data = message.encoded()
        let waiting = unsentBytes.withLock { bytes in
            bytes += data.count
            return bytes
        }
        guard waiting <= Self.maximumUnsentBytes else {
            Log.session.error("closing a connection that takes nothing more")
            return close()
        }
        connection.send(content: data, completion: .contentProcessed { [unsentBytes] _ in
            unsentBytes.withLock { $0 -= data.count }
            completion?()
        })
    }

    /// Hands every incoming message to `handle` until it returns false. Throws when the
    /// connection breaks, and `disconnected` when the other side closes it.
    func receive(with parser: inout MessageParser, _ handle: (WireMessage) throws -> Bool) async throws {
        while true {
            while let message = try parser.next() {
                guard try handle(message) else { return }
            }
            parser.append(try await receiveChunk())
            lastReceived.withLock { $0 = .now }
        }
    }

    func close() {
        connection.cancel()
    }

    /// Says goodbye and closes the connection once that has been read, or after a second.
    func close(reason: String) async {
        send(.goodbye(reason: reason))
        // The other side closes after reading it, which ends the receiving.
        _ = try? await withTimeout(.seconds(1)) { [self] in
            while true { _ = try await receiveChunk() }
        }
        close()
    }

    private func receiveChunk() async throws -> Data {
        do {
            return try await receiveChunkOrError()
        } catch {
            // Cancelling closes the connection, which then reports an error of its own.
            try Task.checkCancellation()
            throw error
        }
    }

    private func receiveChunkOrError() async throws -> Data {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, _, error in
                    if let data, !data.isEmpty {
                        continuation.resume(returning: data)
                    } else if let error {
                        continuation.resume(throwing: Self.meaning(of: error))
                    } else {
                        continuation.resume(throwing: NearglassError.disconnected)
                    }
                }
            }
        } onCancel: { [connection] in
            connection.cancel()
        }
    }

    // MARK: - Errors

    /// Network.framework keeps trying after these, but trying again will not help.
    private static func isFinal(_ error: NWError) -> Bool {
        switch error {
        case .tls, .posix(.ECONNREFUSED), .posix(.ECONNRESET): true
        default: false
        }
    }

    private static func meaning(of error: NWError) -> any Error {
        switch error {
        // The other side went away in the middle of the handshake.
        case .tls(errSSLClosedGraceful), .tls(errSSLClosedNoNotify), .tls(errSSLClosedAbort): NearglassError.disconnected
        case .tls: NearglassError.wrongKey
        case .posix(.ECANCELED), .posix(.ECONNRESET), .posix(.ENOTCONN), .posix(.EPIPE): NearglassError.disconnected
        default: error
        }
    }
}

/// Resumes a continuation with the first of several results, also when that one comes
/// before the continuation.
private final class OneShot: Sendable {
    private enum State {
        case empty
        case waiting(CheckedContinuation<Void, any Error>)
        case early(Result<Void, any Error>)
        case done
    }

    private let state = OSAllocatedUnfairLock(initialState: State.empty)

    func wait(with continuation: CheckedContinuation<Void, any Error>) {
        let early: Result<Void, any Error>? = state.withLock { state in
            guard case .early(let result) = state else {
                state = .waiting(continuation)
                return nil
            }
            state = .done
            return result
        }
        if let early { continuation.resume(with: early) }
    }

    func resume(with result: Result<Void, any Error>) {
        let waiting: CheckedContinuation<Void, any Error>? = state.withLock { state in
            switch state {
            case .empty:
                state = .early(result)
                return nil
            case .waiting(let continuation):
                state = .done
                return continuation
            case .early, .done:
                return nil
            }
        }
        waiting?.resume(with: result)
    }
}

/// Runs `work` and throws `timedOut` when it takes longer than `limit`. The work is
/// cancelled then and has to react to that.
func withTimeout<T: Sendable>(_ limit: Duration, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await work() }
        group.addTask {
            try await Task.sleep(for: limit)
            throw NearglassError.timedOut
        }
        defer { group.cancelAll() }
        return try await group.next()!
    }
}

/// Watches a link on which each side hears from the other at least once a second.
enum Heartbeat {
    static let interval: Duration = .seconds(1)
    static let limit: Duration = .seconds(6)

    static func watch(_ link: Link) async throws {
        while true {
            try await Task.sleep(for: interval)
            if link.silence > limit { throw NearglassError.timedOut }
        }
    }
}
