import AVFoundation
import Foundation
import Network
import Observation
import os
#if !os(macOS)
import UIKit
#endif

/// Connects to a ``ScreenHost`` and shows its screen in a ``ScreenView``.
///
/// ```swift
/// struct RemoteScreen: View {
///     let code: String
///     @State private var viewer: ScreenViewer?
///
///     var body: some View {
///         ZStack {
///             if let viewer { ScreenView(viewer) }
///         }
///         .task(id: code) {
///             let viewer = ScreenViewer(security: .code(code))
///             self.viewer = viewer
///             try? await viewer.stream(from: .nearby())
///         }
///     }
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
    /// What the host sent with ``HostedViewer/send(_:)``. For one reader at a time: a new
    /// loop goes on where the one before it stopped. Keeps the newest 256 messages until
    /// they are read.
    public nonisolated var messages: AsyncStream<Data> { messageRelay.stream() }

    @ObservationIgnored private let security: LinkSecurity
    @ObservationIgnored private let name: String
    @ObservationIgnored private let sink: any FrameSink
    @ObservationIgnored private nonisolated let messageRelay = Relay<Data>(limit: 256)
    @ObservationIgnored private nonisolated let link = OSAllocatedUnfairLock<Link?>(initialState: nil)
    @ObservationIgnored private var streaming: Task<Void, any Error>?

    /// - Parameters:
    ///   - security: the same as on the host.
    ///   - name: what the host shows for this viewer. The name of the device when nil, which
    ///     iOS keeps to itself and replaces by "iPhone" or "iPad".
    ///   - sink: takes the frames instead of ``displayLayer``, for example to decode
    ///     them with ``H264Decoder`` and draw them yourself.
    public init(security: LinkSecurity, name: String? = nil, sink: (any FrameSink)? = nil) {
        self.security = security
        self.name = name ?? Self.deviceName
        displayLayer = AVSampleBufferDisplayLayer()
        displayLayer.videoGravity = .resizeAspect
        self.sink = sink ?? FrameRenderer(layer: displayLayer)
    }

    deinit { messageRelay.finish() }

    private static var deviceName: String {
        #if os(macOS)
        Host.current().localizedName ?? "Mac"
        #else
        UIDevice.current.name
        #endif
    }

    /// Connects and streams until the host ends it, the connection breaks or the task is
    /// cancelled. It throws in all three cases, and can be called again.
    ///
    /// A call while another one is running takes its place: the earlier one is cancelled.
    public func stream(from address: HostAddress) async throws {
        let previous = streaming
        previous?.cancel()
        let current = Task {
            _ = await previous?.result
            try Task.checkCancellation()
            try await connectAndStream(from: address)
        }
        streaming = current
        defer { if streaming == current { streaming = nil } }
        try await withTaskCancellationHandler {
            try await current.value
        } onCancel: {
            current.cancel()
        }
    }

    private func connectAndStream(from address: HostAddress) async throws {
        state = .connecting
        defer {
            link.withLock { $0 = nil }
            hostName = nil
            statistics = StreamStatistics()
        }
        do {
            let key = try await security.resolvedKey()
            let endpoint = try await address.resolved()
            let link = Link(NWConnection(to: endpoint, using: Transport.parameters(key: key)), isEncrypted: key != nil)
            let session = ViewerSession(link: link, name: name, sink: sink, messages: messageRelay) { [current = self.link] in
                current.withLock { $0 = link }
            }
            async let outcome: Void = session.run()
            for await update in session.updates {
                switch update {
                case .connected(let hostName):
                    self.hostName = hostName
                case .screen(let screen):
                    state = .streaming(screen)
                case .statistics(let statistics):
                    self.statistics = statistics
                }
            }
            try await outcome
        } catch {
            state = Task.isCancelled ? .idle : .failed(error.message)
            throw Task.isCancelled ? CancellationError() : error
        }
    }

    /// Sends anything your app needs to the host, up to 65535 bytes, such as
    /// touches or commands. Works from any thread and keeps the order of the calls.
    public nonisolated func send(_ message: Data) throws {
        guard message.count <= Wire.maximumAppMessage else { throw NearglassError.messageTooLarge(message.count) }
        guard let link = link.withLock({ $0 }) else { throw NearglassError.notConnected }
        link.send(.app(message))
    }
}
