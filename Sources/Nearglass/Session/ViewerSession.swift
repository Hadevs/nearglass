import Foundation
import os

/// The viewer's end of one connection. Runs off the main actor.
final class ViewerSession: Sendable {
    enum Update: Sendable {
        case connected(hostName: String)
        case screen(ScreenInfo)
        case statistics(StreamStatistics)
    }

    private struct State {
        var isWelcome = false
        var meter = RateMeter()
        var roundTrip: Duration?
        /// The last frame could not be shown.
        var needsKeyframe = false
        /// When a keyframe was last asked for, until one arrives.
        var keyframeRequest: ContinuousClock.Instant?
    }

    let updates: AsyncStream<Update>

    private let link: Link
    private let name: String
    private let sink: any FrameSink
    private let messages: Relay<Data>
    private let onWelcome: @Sendable () -> Void
    private let updateSink: AsyncStream<Update>.Continuation
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let start = ContinuousClock.now

    /// - Parameter onWelcome: called before the first message of the app is passed on, so
    ///   that it can be answered at once.
    init(link: Link, name: String, sink: any FrameSink, messages: Relay<Data>, onWelcome: @escaping @Sendable () -> Void) {
        self.link = link
        self.name = name
        self.sink = sink
        self.messages = messages
        self.onWelcome = onWelcome
        // Limited, so that a host cannot fill the memory with them.
        (updates, updateSink) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(64))
    }

    /// Returns only by throwing.
    func run() async throws {
        defer {
            link.close()
            updateSink.finish()
        }
        // Long enough to answer the question about the local network.
        try await link.open(timeout: .seconds(30))
        link.send(.hello(version: Wire.version, name: name))
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await self.receive() }
            group.addTask { try await self.tick() }
            group.addTask { try await Heartbeat.watch(self.link) }
            defer { group.cancelAll() }
            try await group.next()
        }
    }

    private func receive() async throws {
        var parser = MessageParser(limit: Wire.maximumFromHost)
        try await link.receive(with: &parser) { message in
            switch message {
            case .welcome(let hostName):
                let isFirst = state.withLock { state in
                    defer { state.isWelcome = true }
                    return !state.isWelcome
                }
                guard isFirst else { throw NearglassError.malformedMessage }
                onWelcome()
                updateSink.yield(.connected(hostName: hostName))
            case .goodbye(let reason):
                throw NearglassError.closedByHost(reason)
            case .screen(let screen):
                updateSink.yield(.screen(screen))
            case .frame(let frame):
                show(frame)
            case .pong(let stamp):
                let sent = Duration.nanoseconds(Int64(clamping: stamp)), now = start.duration(to: .now)
                if sent <= now { state.withLock { $0.roundTrip = now - sent } }
            case .app(let data):
                messages.yield(data)
            default:
                throw NearglassError.malformedMessage
            }
            return true
        }
    }

    /// Confirms every frame, shown or not: the confirmation means that this side is done
    /// with it. Without it the host would wait forever.
    private func show(_ frame: EncodedFrame) {
        let isShown = sink.consume(frame)
        state.withLock { state in
            state.meter.add(bytes: frame.data.count)
            state.needsKeyframe = !isShown
            if isShown, frame.isKeyframe { state.keyframeRequest = nil }
        }
        link.send(.frameReceived(id: frame.id))
        if !isShown { requestKeyframe() }
    }

    /// Asks once and gives the host a second to answer before asking again.
    private func requestKeyframe() {
        let isDue = state.withLock { state in
            if let last = state.keyframeRequest, last.duration(to: .now) < .seconds(1) { return false }
            state.keyframeRequest = .now
            return true
        }
        if isDue { link.send(.keyframeRequest) }
    }

    private func tick() async throws {
        while true {
            link.send(.ping(UInt64(clamping: Int64(start.duration(to: .now) / .nanoseconds(1)))))
            try await Task.sleep(for: Heartbeat.interval)
            guard state.withLock({ $0.isWelcome }) else { continue }
            // The request may have been too early, and on a still screen no frame comes to
            // repeat it.
            if state.withLock({ $0.needsKeyframe }) || sink.needsKeyframe { requestKeyframe() }
            updateSink.yield(.statistics(state.withLock { state in
                var statistics = StreamStatistics()
                (statistics.framesPerSecond, statistics.bitsPerSecond) = state.meter.rates()
                statistics.roundTrip = state.roundTrip
                return statistics
            }))
        }
    }
}
