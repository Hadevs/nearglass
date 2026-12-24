#if os(macOS)
import Foundation
import Network
import os

/// Streams a source to every viewer that connects with the right key.
///
/// ```swift
/// let host = ScreenHost(source: .mainDisplay, security: .code(code))
/// try await host.run()
/// ```
public actor ScreenHost {
    public struct Configuration: Sendable {
        /// The name viewers see. The name of the computer when nil.
        public var name: String?
        /// Whether viewers can find this host with Bonjour.
        public var isAdvertised: Bool
        /// The TCP port. With nil the system picks a free one.
        public var port: UInt16?
        /// Each viewer has a capture and an encoder of its own, so every one adds load.
        public var maximumViewers: Int
        public var capture: CaptureOptions
        public var flow: FrameFlow.Configuration

        public init(
            name: String? = nil, isAdvertised: Bool = true, port: UInt16? = nil, maximumViewers: Int = 4,
            capture: CaptureOptions = CaptureOptions(), flow: FrameFlow.Configuration = FrameFlow.Configuration()
        ) {
            self.name = name
            self.isAdvertised = isAdvertised
            self.port = port
            self.maximumViewers = maximumViewers
            self.capture = capture
            self.flow = flow
        }
    }

    public enum Event: Sendable {
        case listening(port: UInt16)
        case connected(HostedViewer)
        /// The error is nil when the viewer left on its own.
        case disconnected(HostedViewer, (any Error)?)
    }

    private enum Limits {
        static let handshake: Duration = .seconds(10)
        /// Connections that have not proven to be viewers yet.
        static let newConnections = 16
    }

    /// What happens on this host. For one reader; keeps the newest 64 events until they
    /// are read. Goes on over several runs and ends when the host is released.
    public nonisolated let events: AsyncStream<Event>

    private let source: any FrameSource
    private let security: LinkSecurity
    private let configuration: Configuration
    private let eventSink: AsyncStream<Event>.Continuation
    private var isRunning = false
    private var newConnections = 0
    private var viewers: Set<UUID> = []

    public init(source: any FrameSource, security: LinkSecurity, configuration: Configuration = Configuration()) {
        self.source = source
        self.security = security
        self.configuration = configuration
        (events, eventSink) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(64))
    }

    deinit { eventSink.finish() }

    /// Listens and streams until the task is cancelled. Throws when it cannot listen.
    ///
    /// Trouble with a single viewer ends only that viewer's stream and shows up as an ``Event``.
    public func run() async throws {
        guard !isRunning else { throw NearglassError.alreadyRunning }
        isRunning = true
        defer { isRunning = false }

        H264Encoder.warmUp()
        let key = try await security.resolvedKey()
        let parameters = Transport.parameters(key: key)
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters, on: configuration.port.flatMap(NWEndpoint.Port.init(rawValue:)) ?? .any)
        if configuration.isAdvertised {
            listener.service = NWListener.Service(name: configuration.name, type: Wire.bonjourType)
        }
        let (closed, closing) = AsyncStream.makeStream(of: Void.self)
        var failure: (any Error)?
        do {
            try await serve(connections(of: listener, closing: closing), isEncrypted: key != nil)
        } catch {
            failure = error
        }

        // The port is free only when the listener says so. The task may be cancelled, so
        // another one has to do the waiting.
        listener.cancel()
        await Task { for await _ in closed {} }.value
        if let failure { throw failure }
        try Task.checkCancellation()
    }

    private func serve(_ connections: AsyncThrowingStream<NWConnection, any Error>, isEncrypted: Bool) async throws {
        try await withThrowingDiscardingTaskGroup { group in
            for try await connection in connections {
                group.addTask { await self.serve(Link(connection, isEncrypted: isEncrypted)) }
            }
            group.cancelAll()
        }
    }

    private nonisolated func connections(
        of listener: NWListener, closing: AsyncStream<Void>.Continuation
    ) -> AsyncThrowingStream<NWConnection, any Error> {
        let (connections, sink) = AsyncThrowingStream.makeStream(
            of: NWConnection.self, bufferingPolicy: .bufferingOldest(Limits.newConnections))
        listener.newConnectionHandler = { @Sendable connection in
            if case .enqueued = sink.yield(connection) { return }
            connection.cancel()
        }
        listener.stateUpdateHandler = { @Sendable [eventSink, weak listener] state in
            switch state {
            case .ready:
                if let port = listener?.port?.rawValue { eventSink.yield(.listening(port: port)) }
            case .failed(let error):
                sink.finish(throwing: error)
            case .cancelled:
                sink.finish()
                closing.finish()
            default:
                break
            }
        }
        listener.start(queue: DispatchQueue(label: "nearglass.listener"))
        return connections
    }

    // MARK: - One viewer

    private func serve(_ link: Link) async {
        defer { link.close() }
        guard newConnections < Limits.newConnections else { return }
        newConnections += 1
        let greeting = await greet(link)
        newConnections -= 1

        guard let (parser, name) = greeting else { return }
        guard viewers.count < configuration.maximumViewers else {
            return await link.close(reason: "This host has no room for another viewer.")
        }

        let viewer = HostedViewer(name: name, link: link, flow: configuration.flow)
        viewers.insert(viewer.id)
        link.send(.welcome(name: configuration.name ?? Host.current().localizedName ?? "Mac"))
        eventSink.yield(.connected(viewer))
        do {
            try await viewer.stream(source, options: configuration.capture, parser: parser)
            eventSink.yield(.disconnected(viewer, nil))
        } catch NearglassError.disconnected {
            eventSink.yield(.disconnected(viewer, nil))
        } catch {
            Log.session.info("stream to \(link.peer, privacy: .private) ended: \(error.localizedDescription, privacy: .public)")
            eventSink.yield(.disconnected(viewer, error is CancellationError ? nil : error))
        }
        viewers.remove(viewer.id)
    }

    /// Waits for the handshake and the hello. Returns nil for anything that is not a viewer.
    private nonisolated func greet(_ link: Link) async -> (parser: MessageParser, name: String)? {
        do {
            try await link.open(timeout: Limits.handshake)
            return try await withTimeout(Limits.handshake) {
                var parser = MessageParser(limit: Wire.maximumHello)
                var hello: (version: UInt8, name: String)?
                try await link.receive(with: &parser) { message in
                    guard case .hello(let version, let name) = message else { throw NearglassError.malformedMessage }
                    hello = (version, name)
                    return false
                }
                guard let hello, hello.version == Wire.version else {
                    await link.close(reason: "The host speaks protocol version \(Wire.version).")
                    return nil
                }
                parser.limit = Wire.maximumFromViewer
                return (parser, hello.name)
            }
        } catch {
            Log.session.info("turned away \(link.peer, privacy: .private): \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }
}
#endif
