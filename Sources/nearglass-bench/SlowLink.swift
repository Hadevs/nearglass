#if os(macOS)
import Foundation
import Network
import os

/// Passes TCP connections on to a port of this Mac, with a limit on the speed of the
/// way back. Data that does not fit waits in the buffers, as it does in a router.
final class SlowLink: Sendable {
    private let listener: NWListener
    private let target: NWEndpoint.Port
    private let bitsPerSecond = OSAllocatedUnfairLock<Double?>(initialState: nil)

    init(to port: UInt16) throws {
        target = NWEndpoint.Port(rawValue: port)!
        listener = try NWListener(using: Self.parameters, on: .any)
    }

    private static var parameters: NWParameters {
        let options = NWProtocolTCP.Options()
        options.noDelay = true
        return NWParameters(tls: nil, tcp: options)
    }

    /// Starts listening and returns the port to connect to.
    func start() async throws -> UInt16 {
        listener.newConnectionHandler = { @Sendable [self] near in
            let queue = DispatchQueue(label: "bench.link", qos: .userInteractive)
            let far = NWConnection(host: "127.0.0.1", port: target, using: Self.parameters)
            near.start(queue: queue)
            far.start(queue: queue)
            pass(from: near, to: far, on: queue, isLimited: false, freeAt: .now())
            pass(from: far, to: near, on: queue, isLimited: true, freeAt: .now())
        }
        return try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { @Sendable [listener] state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume(returning: listener.port!.rawValue)
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.start(queue: .global())
        }
    }

    /// Nil lifts the limit.
    func limit(megabits: Double?) {
        bitsPerSecond.withLock { $0 = megabits.map { $0 * 1_000_000 } }
    }

    private func pass(from source: NWConnection, to destination: NWConnection, on queue: DispatchQueue, isLimited: Bool, freeAt: DispatchTime) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 8 << 10) { @Sendable [self] data, _, isComplete, error in
            guard let data, !data.isEmpty, error == nil else {
                source.cancel()
                destination.cancel()
                return
            }
            var done = max(freeAt, DispatchTime.now())
            if isLimited, let speed = bitsPerSecond.withLock({ $0 }) { done = done + Double(data.count * 8) / speed }
            let finished = done
            queue.asyncAfter(deadline: finished, qos: .userInteractive, flags: .enforceQoS) { [self] in
                destination.send(content: data, completion: .idempotent)
                if isComplete { return destination.cancel() }
                pass(from: source, to: destination, on: queue, isLimited: isLimited, freeAt: finished)
            }
        }
    }
}
#endif
