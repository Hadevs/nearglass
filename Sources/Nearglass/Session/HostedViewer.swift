#if os(macOS)
import Foundation
import os

/// A viewer that is connected to a ``ScreenHost``.
public final class HostedViewer: Identifiable, Sendable {
    public let id = UUID()
    /// What the viewer calls itself. Show it, but do not trust it.
    public let name: String
    /// What the viewer sent with ``ScreenViewer/send(_:)``. For one reader at a time: a new
    /// loop goes on where the one before it stopped. Keeps the newest 256 messages until
    /// they are read.
    public var messages: AsyncStream<Data> { messageRelay.stream() }

    private let link: Link
    private let pipeline: VideoPipeline
    private let messageRelay = Relay<Data>(limit: 256)
    private let ending = Ending()

    init(name: String, link: Link, flow: FrameFlow.Configuration) {
        self.name = name
        self.link = link
        pipeline = VideoPipeline(flow: flow) { [ending] output in
            switch output {
            case .screen(let screen):
                link.send(.screen(screen))
            case .frame(let frame):
                link.send(.frame(frame))
            case .failed(let error):
                ending.end(error)
            }
        }
    }

    public var statistics: StreamStatistics { pipeline.statistics }

    /// Sends anything your app needs, up to 65535 bytes, in order with other messages.
    ///
    /// Once the viewer has left, nothing happens. A viewer that stops reading is
    /// disconnected when 32 MB are waiting.
    public func send(_ message: Data) throws {
        guard message.count <= Wire.maximumAppMessage else { throw NearglassError.messageTooLarge(message.count) }
        link.send(.app(message))
    }

    public func disconnect() {
        link.close()
    }

    /// Streams until the viewer leaves, the source ends or something breaks. Returns
    /// when the source has ended, throws in all other cases.
    func stream(_ source: any FrameSource, options: CaptureOptions, parser: MessageParser) async throws {
        let result: Result<Void, any Error>
        do {
            result = .success(try await streamUntilEnd(source, options: options, parser: parser))
        } catch {
            result = .failure(error)
        }
        messageRelay.finish()
        link.close()
        await pipeline.stop()
        try result.get()
    }

    private func streamUntilEnd(_ source: any FrameSource, options: CaptureOptions, parser: MessageParser) async throws {
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { await self.captureUntilEnd(source, options: options) }
                group.addTask { try await self.receive(with: parser) }
                group.addTask { try await Heartbeat.watch(self.link) }
                group.addTask { try await self.sayGoodbyeAtEnd() }
                defer { group.cancelAll() }
                // The capture hands its result to the ending, the others end the stream.
                while try await group.next() != nil {}
            }
        } catch {
            // The viewer closes the connection after a goodbye, which is not the reason.
            guard let reason = ending.reason else { throw error }
            if let error = reason.error { throw error }
        }
    }

    private func captureUntilEnd(_ source: any FrameSource, options: CaptureOptions) async {
        do {
            try await capture(source, options: options)
            ending.end(nil)
        } catch {
            if !Task.isCancelled { ending.end(error) }
        }
    }

    /// Tells the viewer why the stream ends, and leaves it a second to read that and close.
    private func sayGoodbyeAtEnd() async throws {
        let error = try await ending.wait()
        link.send(.goodbye(reason: error?.message ?? "The host stopped sharing."))
        try await Task.sleep(for: .seconds(1))
        throw NearglassError.disconnected
    }

    /// Feeds the pipeline. A capture that breaks, because the display went to sleep or
    /// changed its resolution, is started again.
    private func capture(_ source: any FrameSource, options: CaptureOptions) async throws {
        var failures = 0, hasPicture = false
        while true {
            do {
                let capture = try await source.capture(options)
                pipeline.setFramesPerSecond(capture.framesPerSecond)
                for try await frame in capture.frames {
                    failures = 0
                    hasPicture = true
                    pipeline.show(frame)
                }
                return try Task.checkCancellation()
            } catch {
                try Task.checkCancellation()
                failures += 1
                Log.session.error("capture failed: \(error.message, privacy: .public)")
                // Without a single picture it is a missing permission, not a hiccup.
                guard failures < (hasPicture ? 15 : 3) else { throw error }
                try await Task.sleep(for: failures == 1 ? .milliseconds(200) : .seconds(1))
            }
        }
    }

    private func receive(with parser: MessageParser) async throws {
        var parser = parser
        let isAnswering = OSAllocatedUnfairLock(initialState: false)
        try await link.receive(with: &parser) { message in
            switch message {
            case .frameReceived(let id):
                pipeline.confirm(id)
            case .keyframeRequest:
                pipeline.requestKeyframe()
            case .ping(let stamp):
                // One answer at a time: a viewer that asks without reading the answers
                // must not fill the memory of the host.
                let isFree = isAnswering.withLock { isBusy in
                    defer { isBusy = true }
                    return !isBusy
                }
                if isFree { link.send(.pong(stamp)) { isAnswering.withLock { $0 = false } } }
            case .app(let data):
                messageRelay.yield(data)
            default:
                throw NearglassError.malformedMessage
            }
            return true
        }
    }
}
/// Why the host ends a stream on its own account.
private final class Ending: Sendable {
    struct Reason: Sendable {
        let error: (any Error)?
    }

    private let state = OSAllocatedUnfairLock<Reason?>(initialState: nil)
    private let (signals, signal) = AsyncStream.makeStream(of: Void.self)

    var reason: Reason? { state.withLock { $0 } }

    /// Only the first reason counts.
    func end(_ error: (any Error)?) {
        state.withLock { if $0 == nil { $0 = Reason(error: error) } }
        signal.finish()
    }

    func wait() async throws -> (any Error)? {
        for await _ in signals {}
        try Task.checkCancellation()
        return reason?.error
    }
}
#endif
