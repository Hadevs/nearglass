import AVFoundation
import Foundation
import Network
import Observation
import os

/// Connects to a ``ScreenHost`` and shows its screen in a ``ScreenView``.
///
/// ```swift
/// @State private var viewer = ScreenViewer(security: .code(code))
///
/// var body: some View {
///     ScreenView(viewer)
///         .task { try? await viewer.stream(from: .nearby()) }
/// }
/// ```
@MainActor
@Observable
public final class ScreenViewer {
    public enum State: Equatable, Sendable {
        case idle
        /// Looking for the host, connecting, or waiting for the first picture.
        case connecting
        case streaming(ScreenInfo)
        /// With a text to show.
        case failed(String)
    }

    public private(set) var state = State.idle
    /// What the host calls itself, once connected.
    public private(set) var hostName: String?
    /// Renewed once a second.
    public private(set) var statistics = StreamStatistics()

    /// Where the picture goes. ``ScreenView`` shows it; without SwiftUI, put it into a view yourself.
    @ObservationIgnored public let displayLayer: AVSampleBufferDisplayLayer
    /// What the host sent with ``HostedViewer/send(_:)``. For one reader; keeps the
    /// newest 1024 messages until they are read.
    @ObservationIgnored public let messages: AsyncStream<Data>

    @ObservationIgnored private let security: LinkSecurity
    @ObservationIgnored private let name: String
    @ObservationIgnored private let sink: any FrameSink
    @ObservationIgnored private let messageSink: AsyncStream<Data>.Continuation
    @ObservationIgnored private nonisolated let link = OSAllocatedUnfairLock<Link?>(initialState: nil)
    @ObservationIgnored private var isRunning = false

    /// - Parameters:
    ///   - security: the same as on the host.
    ///   - name: what the host shows for this viewer. The name of the device when nil.
    ///   - sink: takes the frames instead of ``displayLayer``, for example to decode
    ///     them with ``H264Decoder`` and draw them yourself.
    public init(security: LinkSecurity, name: String? = nil, sink: (any FrameSink)? = nil) {
        self.security = security
        self.name = name ?? ProcessInfo.processInfo.hostName
        displayLayer = AVSampleBufferDisplayLayer()
        displayLayer.videoGravity = .resizeAspect
        self.sink = sink ?? FrameRenderer(layer: displayLayer)
        (messages, messageSink) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1024))
    }

    /// Connects and streams until the host ends it, the connection breaks or the task is
    /// cancelled. It throws in all three cases, and can be called again.
    public func stream(from address: HostAddress) async throws {
        guard !isRunning else { throw NearglassError.alreadyRunning }
        isRunning = true
        state = .connecting
        defer {
            isRunning = false
            link.withLock { $0 = nil }
            hostName = nil
            statistics = StreamStatistics()
        }
        do {
            let key = try await security.resolvedKey()
            let endpoint = try await address.resolved()
            let link = Link(NWConnection(to: endpoint, using: Transport.parameters(key: key)), isEncrypted: key != nil)
            let session = ViewerSession(link: link, name: name, sink: sink, messages: messageSink)
            async let outcome: Void = session.run()
            for await update in session.updates {
                switch update {
                case .connected(let hostName):
                    self.hostName = hostName
                    self.link.withLock { $0 = link }
                case .screen(let screen):
                    state = .streaming(screen)
                case .statistics(let statistics):
                    self.statistics = statistics
                }
            }
            try await outcome
        } catch {
            state = Task.isCancelled ? .idle : .failed(error.localizedDescription)
            throw Task.isCancelled ? CancellationError() : error
        }
    }

    /// Sends anything your app needs to the host, up to 1 MB less one byte, such as
    /// touches or commands. Works from any thread and keeps the order of the calls.
    public nonisolated func send(_ message: Data) throws {
        guard message.count < Wire.maximumFromViewer else { throw NearglassError.messageTooLarge(message.count) }
        guard let link = link.withLock({ $0 }) else { throw NearglassError.notConnected }
        link.send(.app(message))
    }
}
