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
        /// The TCP port. With nil the system picks a free one. Another host can use the same
        /// port once ``ScreenHost/run()`` of this one has returned.
        public var port: UInt16?
        /// Each viewer has a capture and an encoder of its own, so every one adds load. Stay
        /// well below 30, which is about what the system can encode in one process.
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
        /// The error is nil when the connection was closed or lost, whichever side did it,
        /// and when the source has ended.
        case disconnected(HostedViewer, (any Error)?)
    }

    private enum Limits {
        static let handshake: Duration = .seconds(10)
        /// Connections that have not proven to be viewers yet.
        static let newConnections = 16
    }

    /// What happens on this host. For one reader at a time: a new loop goes on where the
    /// one before it stopped. Keeps the newest 64 events until they are read, goes on over
    /// several runs and ends when the host is released.
    public nonisolated var events: AsyncStream<Event> { eventRelay.stream() }

    private let source: any FrameSource
    private let security: LinkSecurity
    private let configuration: Configuration
    private let eventRelay = Relay<Event>(limit: 64)
    private var running: Task<Void, any Error>?
    /// The oldest first.
    private var newConnections: [Link] = []
    private var viewers: Set<UUID> = []

    public init(source: any FrameSource, security: LinkSecurity, configuration: Configuration = Configuration()) {
        self.source = source
        self.security = security
        self.configuration = configuration
    }

    deinit { eventRelay.finish() }

    /// Listens and streams until the task is cancelled. Throws when it cannot listen.
    ///
    /// Trouble with a single viewer ends only that viewer's stream and shows up as an ``Event``.
    /// Can be called again: it waits for an earlier run that was cancelled, and throws
    /// ``NearglassError/alreadyRunning`` for one that was not.
    public func run() async throws {
        while let earlier = running {
            guard earlier.isCancelled else { throw NearglassError.alreadyRunning }
            _ = await earlier.result
            if running == earlier { running = nil }
        }
        let current = Task { try await listen() }
        running = current
        defer { if running == current { running = nil } }
        try await withTaskCancellationHandler {
            try await current.value
        } onCancel: {
            current.cancel()
        }
    }

    private func listen() async throws {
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
        listener.stateUpdateHandler = { @Sendable [eventRelay, weak listener] state in
            switch state {
            case .ready:
                if let port = listener?.port?.rawValue { eventRelay.yield(.listening(port: port)) }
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
        if newConnections.count >= Limits.newConnections { dropNewConnection() }
        newConnections.append(link)
        let greeting = await greet(link)
        newConnections.removeAll { $0 === link }

        guard let (parser, name) = greeting else { return }
        guard viewers.count < configuration.maximumViewers else {
            return await link.close(reason: "This host has no room for another viewer.")
        }

        let viewer = HostedViewer(name: name, link: link, flow: configuration.flow)
        viewers.insert(viewer.id)
        link.send(.welcome(name: configuration.name ?? Host.current().localizedName ?? "Mac"))
        eventRelay.yield(.connected(viewer))
        do {
            try await viewer.stream(source, options: configuration.capture, parser: parser)
            eventRelay.yield(.disconnected(viewer, nil))
        } catch NearglassError.disconnected {
            eventRelay.yield(.disconnected(viewer, nil))
        } catch {
            Log.session.info("stream to \(link.peer, privacy: .private) ended: \(error.message, privacy: .public)")
            eventRelay.yield(.disconnected(viewer, error is CancellationError ? nil : error))
        }
        viewers.remove(viewer.id)
    }

    /// Makes room at the cost of the address with the most connections. A real viewer needs
    /// its place for a moment only, so silent ones cannot keep it out.
    private func dropNewConnection() {
        let counts = newConnections.reduce(into: [:]) { $0[$1.peerAddress, default: 0] += 1 }
        guard let index = newConnections.firstIndex(where: { counts[$0.peerAddress] == counts.values.max() }) else { return }
        newConnections.remove(at: index).close()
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
            Log.session.info("turned away \(link.peer, privacy: .private): \(error.message, privacy: .public)")
            return nil
        }
    }
}
#endif
