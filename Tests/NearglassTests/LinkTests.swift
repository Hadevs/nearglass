import CryptoKit
import Foundation
import Network
import os
import Security
import Testing
@testable import Nearglass

/// Real connections over the loopback interface, so nothing leaves this Mac.
@Suite("Link", .timeLimit(.minutes(1)))
struct LinkTests {
    private static let key = SharedKey.random()

    // MARK: - Handshake

    @Test func theRightKeyConnectsWithForwardSecrecy() async throws {
        let host = try await Loopback(Transport.parameters(key: Self.key))
        let near = host.connection(Transport.parameters(key: Self.key))
        let (viewer, server) = try await openBoth(near, host, isEncrypted: true)
        defer { viewer.close(); server.close() }

        let tls = try #require(near.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata)
        let metadata = tls.securityProtocolMetadata
        #expect(sec_protocol_metadata_get_negotiated_tls_ciphersuite(metadata).rawValue == UInt16(TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256))
        #expect(sec_protocol_metadata_get_negotiated_tls_protocol_version(metadata) == .TLSv12)
    }

    @Test func aWrongKeyIsReportedAsSuchAndQuickly() async throws {
        let host = try await Loopback(Transport.parameters(key: .random()))
        let viewer = Link(host.connection(Transport.parameters(key: Self.key)), isEncrypted: true)
        let server = Task { try await Link(host.accept(), isEncrypted: true).open(timeout: .seconds(5)) }

        let start = ContinuousClock.now
        await #expect(throws: NearglassError.wrongKey) { try await within { try await viewer.open(timeout: .seconds(5)) } }
        #expect(start.duration(to: .now) < .seconds(2))
        await #expect(throws: (any Error).self) { try await server.value }
    }

    @Test func aHostWithoutEncryptionIsRefused() async throws {
        let host = try await Loopback(Transport.parameters(key: nil))
        let viewer = Link(host.connection(Transport.parameters(key: Self.key)), isEncrypted: true)
        let server = Task {
            let link = Link(await host.accept(), isEncrypted: false)
            defer { link.close() }
            try await link.open(timeout: .seconds(5))
            var parser = MessageParser(limit: Wire.maximumHello)
            try await link.receive(with: &parser) { _ in true }
        }

        await #expect(throws: (any Error).self) { try await within { try await viewer.open(timeout: .seconds(5)) } }
        // The start of a TLS handshake reads as a length far above the limit.
        await #expect { try await server.value } throws: { error in
            if case NearglassError.messageTooLarge = error { true } else { false }
        }
    }

    @Test func aViewerWithoutEncryptionIsRefused() async throws {
        let host = try await Loopback(Transport.parameters(key: Self.key))
        let viewer = Link(host.connection(Transport.parameters(key: nil)), isEncrypted: false)
        let server = Task { try await Link(host.accept(), isEncrypted: true).open(timeout: .seconds(5)) }
        try await viewer.open(timeout: .seconds(5))
        viewer.send(.hello(version: Wire.version, name: "Mac"))
        await #expect(throws: (any Error).self) { try await within { try await server.value } }
        viewer.close()
    }

    @Test func aConnectionWithoutForwardSecrecyIsRefused() async throws {
        let host = try await Loopback(.plainKeyExchange(key: Self.key))
        let near = host.connection(.plainKeyExchange(key: Self.key))
        let viewer = Link(near, isEncrypted: true)
        let server = Task { try await Link(host.accept(), isEncrypted: true).open(timeout: .seconds(5)) }
        await #expect(throws: NearglassError.insecureHandshake) { try await within { try await viewer.open(timeout: .seconds(5)) } }
        await #expect(throws: (any Error).self) { try await server.value }
    }

    // MARK: - Opening

    @Test func aHostThatNeverAnswersTimesOut() async throws {
        let host = try await Loopback(Transport.parameters(key: nil))
        let viewer = Link(host.connection(Transport.parameters(key: Self.key)), isEncrypted: true)
        let start = ContinuousClock.now
        await #expect(throws: NearglassError.timedOut) { try await within { try await viewer.open(timeout: .milliseconds(100)) } }
        #expect(start.duration(to: .now) >= .milliseconds(100))
    }

    @Test func aPortWhereNobodyListensFailsAtOnce() async throws {
        let host = try await Loopback(Transport.parameters(key: nil))
        await host.stop()
        let viewer = Link(host.connection(Transport.parameters(key: Self.key)), isEncrypted: true)
        await #expect(throws: NWError.posix(.ECONNREFUSED)) { try await within { try await viewer.open(timeout: .seconds(5)) } }
    }

    @Test func cancellingEndsTheOpening() async throws {
        let host = try await Loopback(Transport.parameters(key: nil))
        let viewer = Link(host.connection(Transport.parameters(key: Self.key)), isEncrypted: true)
        let opening = Task { try await viewer.open(timeout: .seconds(30)) }
        // By now the viewer waits for an answer to its first TLS message.
        let accepted = await host.accept()
        defer { accepted.cancel() }
        opening.cancel()
        await #expect(throws: CancellationError.self) { try await within { try await opening.value } }
    }

    @Test func openingInACancelledTaskEndsAtOnce() async throws {
        let host = try await Loopback(Transport.parameters(key: nil))
        let viewer = Link(host.connection(Transport.parameters(key: Self.key)), isEncrypted: true)
        let opening = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await viewer.open(timeout: .seconds(30))
        }
        await #expect(throws: CancellationError.self) { try await within { try await opening.value } }
    }

    // MARK: - Messages

    @Test(arguments: [true, false])
    func messagesArriveInOrderInBothDirections(isEncrypted: Bool) async throws {
        let (viewer, server) = try await connectedLinks(isEncrypted: isEncrypted)
        defer { viewer.close(); server.close() }
        let messages = (0..<300).map { WireMessage.app(Data(repeating: UInt8(truncatingIfNeeded: $0), count: $0 * 20)) }
        for message in messages {
            viewer.send(message)
            server.send(message)
        }
        #expect(try await within { try await server.messages(messages.count) } == messages)
        #expect(try await within { try await viewer.messages(messages.count) } == messages)
    }

    @Test func aLargeFrameArrivesWhole() async throws {
        let (viewer, server) = try await connectedLinks(isEncrypted: true)
        defer { viewer.close(); server.close() }
        let data = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let message = WireMessage.frame(EncodedFrame(id: 1, captureMicroseconds: 0, parameterSets: nil, data: data))
        server.send(message)
        #expect(try await within { try await viewer.messages(1) } == [message])
    }

    @Test func bytesBehindTheLastWantedMessageStayInTheParser() async throws {
        let (viewer, server) = try await connectedLinks(isEncrypted: false)
        defer { viewer.close(); server.close() }
        viewer.send(.ping(1))
        viewer.send(.ping(2))
        let received = try await within {
            var parser = MessageParser(limit: 100), received: [WireMessage] = []
            for _ in 0..<2 {
                try await server.receive(with: &parser) { message in
                    received.append(message)
                    return false
                }
            }
            return received
        }
        #expect(received == [.ping(1), .ping(2)])
    }

    @Test func receivingEndsTheSilence() async throws {
        let (viewer, server) = try await connectedLinks(isEncrypted: false)
        defer { viewer.close(); server.close() }
        try await Task.sleep(for: .milliseconds(60))
        #expect(viewer.silence >= .milliseconds(60))
        let before = ContinuousClock.now
        server.send(.pong(1))
        _ = try await within { try await viewer.messages(1) }
        #expect(viewer.silence <= before.duration(to: .now))
    }

    // MARK: - Ending

    @Test(arguments: [true, false])
    func cancellingEndsTheReceiving(isEncrypted: Bool) async throws {
        let (viewer, server) = try await connectedLinks(isEncrypted: isEncrypted)
        defer { viewer.close(); server.close() }
        server.send(.pong(1))
        let (signals, signal) = AsyncStream.makeStream(of: Void.self)
        let receiving = Task {
            var parser = MessageParser(limit: 100)
            try await viewer.receive(with: &parser) { _ in
                signal.finish()
                return true
            }
        }
        for await _ in signals {}
        receiving.cancel()
        await #expect(throws: CancellationError.self) { try await within { try await receiving.value } }
    }

    @Test(arguments: [true, false])
    func thePeerClosingIsADisconnection(isEncrypted: Bool) async throws {
        let (viewer, server) = try await connectedLinks(isEncrypted: isEncrypted)
        defer { viewer.close() }
        server.close()
        await #expect(throws: NearglassError.disconnected) { try await within { try await viewer.messages(1) } }
    }

    /// A host that crashes, or a network that goes away, ends the TCP connection
    /// without the closing message of TLS.
    @Test(arguments: [true, false])
    func aConnectionCutInTheMiddleIsADisconnection(isReset: Bool) async throws {
        let host = try await Loopback(Transport.parameters(key: Self.key))
        let relay = try await Loopback(Transport.parameters(key: nil))
        let far = host.connection(Transport.parameters(key: nil))
        async let passing: NWConnection = relay.accept().relayed(to: far)
        let viewer = Link(relay.connection(Transport.parameters(key: Self.key)), isEncrypted: true)
        async let opened: Void = viewer.open(timeout: .seconds(5))
        let server = Link(await host.accept(), isEncrypted: true)
        try await server.open(timeout: .seconds(5))
        try await opened
        defer { viewer.close(); server.close() }

        let near = await passing
        if isReset { near.forceCancel() } else { near.cancel() }
        await #expect(throws: NearglassError.disconnected) { try await within { try await viewer.messages(1) } }
    }

    @Test func closingWithAReasonDeliversIt() async throws {
        let (viewer, server) = try await connectedLinks(isEncrypted: true)
        let closing = Task { await server.close(reason: "No room.") }
        #expect(try await within { try await viewer.messages(1) } == [.goodbye(reason: "No room.")])
        viewer.close()
        let start = ContinuousClock.now
        try await within { await closing.value }
        #expect(start.duration(to: .now) < .milliseconds(800))
    }

    @Test func closingWithAReasonReturnsAlthoughThePeerNeverReads() async throws {
        let (viewer, server) = try await connectedLinks(isEncrypted: true)
        defer { viewer.close() }
        // More than the buffers of both sockets hold, so the goodbye cannot leave.
        for _ in 0..<16 { server.send(.app(Data(count: 1 << 20))) }
        try await within(.seconds(3)) { await server.close(reason: "No room.") }
    }

    @Test func closingWithAReasonReturnsAlthoughThePeerKeepsTalking() async throws {
        let (viewer, server) = try await connectedLinks(isEncrypted: false)
        defer { viewer.close() }
        let talking = Task {
            while !Task.isCancelled {
                viewer.send(.ping(1))
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        defer { talking.cancel() }
        try await within(.seconds(3)) { await server.close(reason: "No room.") }
    }

    // MARK: - Timeouts

    @Test func aTimeoutCancelsTheWorkAndPassesErrorsAndResultsOn() async throws {
        #expect(try await withTimeout(.seconds(5)) { 7 } == 7)
        await #expect(throws: NearglassError.wrongKey) { try await withTimeout(.seconds(5)) { throw NearglassError.wrongKey } }
        let wasCancelled = OSAllocatedUnfairLock(initialState: false)
        await #expect(throws: NearglassError.timedOut) {
            try await withTimeout(.milliseconds(20)) {
                do { try await Task.sleep(for: .seconds(30)) } catch { wasCancelled.withLock { $0 = true } }
            }
        }
        #expect(wasCancelled.withLock { $0 })
    }

    // MARK: - Helpers

    private func connectedLinks(isEncrypted: Bool) async throws -> (viewer: Link, server: Link) {
        let parameters = { Transport.parameters(key: isEncrypted ? Self.key : nil) }
        let host = try await Loopback(parameters())
        return try await openBoth(host.connection(parameters()), host, isEncrypted: isEncrypted)
    }

    private func openBoth(_ near: NWConnection, _ host: Loopback, isEncrypted: Bool) async throws -> (viewer: Link, server: Link) {
        let viewer = Link(near, isEncrypted: isEncrypted)
        async let opened: Void = viewer.open(timeout: .seconds(5))
        let server = Link(await host.accept(), isEncrypted: isEncrypted)
        try await server.open(timeout: .seconds(5))
        try await opened
        return (viewer, server)
    }
}

/// Listens on a free port of the loopback interface.
private final class Loopback: Sendable {
    private let listener: NWListener
    private let port: NWEndpoint.Port
    private let accepted: AsyncStream<NWConnection>

    init(_ parameters: NWParameters) async throws {
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let (accepted, sink) = AsyncStream.makeStream(of: NWConnection.self)
        listener.newConnectionHandler = { @Sendable in sink.yield($0) }
        let (ports, portSink) = AsyncThrowingStream.makeStream(of: NWEndpoint.Port.self)
        listener.stateUpdateHandler = { @Sendable [weak listener] state in
            switch state {
            case .ready: if let port = listener?.port { portSink.yield(port) }
            case .failed(let error): portSink.finish(throwing: error)
            case .cancelled: sink.finish()
            default: break
            }
        }
        listener.start(queue: DispatchQueue(label: "test.listener"))
        var iterator = ports.makeAsyncIterator()
        port = try #require(try await iterator.next())
        self.listener = listener
        self.accepted = accepted
    }

    deinit { listener.cancel() }

    /// A connection to this listener, not started yet.
    func connection(_ parameters: NWParameters) -> NWConnection {
        NWConnection(host: "127.0.0.1", port: port, using: parameters)
    }

    /// The next connection. Call it once at a time.
    func accept() async -> NWConnection {
        for await connection in accepted { return connection }
        fatalError("the listener has stopped")
    }

    func stop() async {
        listener.cancel()
        for await connection in accepted { connection.cancel() }
    }
}

private extension Link {
    func messages(_ count: Int) async throws -> [WireMessage] {
        var parser = MessageParser(limit: Wire.maximumFromHost), received: [WireMessage] = []
        try await receive(with: &parser) { message in
            received.append(message)
            return received.count < count
        }
        return received
    }
}

private extension NWConnection {
    /// Passes the bytes on in both directions until one side is cancelled.
    func relayed(to other: NWConnection) -> NWConnection {
        let queue = DispatchQueue(label: "test.relay")
        start(queue: queue)
        other.start(queue: queue)
        pass(to: other)
        other.pass(to: self)
        return self
    }

    private func pass(to other: NWConnection) {
        receive(minimumIncompleteLength: 1, maximumLength: 64 << 10) { @Sendable [self] data, _, _, _ in
            guard let data, !data.isEmpty else { return }
            other.send(content: data, completion: .idempotent)
            pass(to: other)
        }
    }
}

private extension NWParameters {
    /// The same shared key, but only a cipher suite whose recordings can be read once the key leaks.
    static func plainKeyExchange(key: SharedKey) -> NWParameters {
        let options = NWProtocolTLS.Options(), security = options.securityProtocolOptions
        let secret = HMAC<SHA256>.authenticationCode(for: Data("Nearglass TLS v1".utf8), using: SymmetricKey(data: key.rawBytes))
            .withUnsafeBytes { DispatchData(bytes: $0) }
        let identity = Data("nearglass".utf8).withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_add_pre_shared_key(security, secret as __DispatchData, identity as __DispatchData)
        sec_protocol_options_append_tls_ciphersuite(security, tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!)
        sec_protocol_options_set_min_tls_protocol_version(security, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(security, .TLSv12)
        return NWParameters(tls: options)
    }
}

private struct TookTooLong: Error {}

/// Fails a test whose work hangs, even when the work does not react to being cancelled.
private func within<T: Sendable>(_ limit: Duration = .seconds(10), _ work: @escaping @Sendable () async throws -> T) async throws -> T {
    let (results, sink) = AsyncStream.makeStream(of: Result<T, any Error>.self)
    let working = Task {
        do { sink.yield(.success(try await work())) } catch { sink.yield(.failure(error)) }
    }
    let waiting = Task {
        try await Task.sleep(for: limit)
        sink.yield(.failure(TookTooLong()))
    }
    defer {
        working.cancel()
        waiting.cancel()
    }
    for await result in results { return try result.get() }
    throw CancellationError()
}
