#if os(macOS)
import Foundation
import Nearglass
import Network
import os
import Testing

/// Whole sessions over loopback. Without `@testable`, so that they use what an app can use.
@MainActor
@Suite(.timeLimit(.minutes(1)), .serialized)
struct SessionTests {
    private static let size = PixelSize(width: 320, height: 180)

    private struct CameraUnplugged: LocalizedError, Equatable {
        var errorDescription: String? { "The camera was unplugged." }
    }

    // MARK: - Pictures

    @Test func framesArriveInTheSink() async throws {
        let host = try await TestHost(SyntheticSource()), sink = RecordingSink()
        let viewer = TestViewer(of: host, sink: sink)
        try await eventually("frames come") { sink.frames.count >= 10 }

        let frames = sink.frames
        #expect(frames[0].isKeyframe)
        #expect(zip(frames, frames.dropFirst()).allSatisfy { $1.id == $0.id + 1 })
        #expect(frames.dropFirst().allSatisfy { !$0.isKeyframe })
        let decoder = H264Decoder()
        for frame in frames { #expect(try decoder.decode(frame).pixelSize == Self.size) }

        #expect(viewer.viewer.state == .streaming(ScreenInfo(pointSize: CGSize(width: 320, height: 180), pixelSize: Self.size)))
        #expect(viewer.viewer.hostName == "test host")
        #expect(host.connected.map(\.name) == ["test viewer"])
    }

    @Test func encryptedSessionWorksWithACode() async throws {
        let code = SharedKey.randomCode()
        let host = try await TestHost(SyntheticSource(), security: .code(code)), sink = RecordingSink()
        // The way a person may type it.
        let viewer = TestViewer(of: host, security: .code(code.lowercased().replacingOccurrences(of: "-", with: " ")), sink: sink)
        try await eventually("frames come") { !sink.frames.isEmpty }
        #expect(viewer.error == nil)
    }

    /// A sink without `needsKeyframe`, on a screen where nothing moves, that is not ready at first.
    @Test func keyframeRequestThatCameTooEarlyIsRepeated() async throws {
        final class LateSink: FrameSink {
            private let start = ContinuousClock.now
            let shown = Recorder<UInt32>()

            func consume(_ frame: EncodedFrame) -> Bool {
                guard start.duration(to: .now) > .milliseconds(700), frame.isKeyframe || shown.count > 0 else { return false }
                shown.add(frame.id)
                return true
            }
        }
        let host = try await TestHost(SyntheticSource { _ in .init(pictures: 1) }), sink = LateSink()
        let viewer = ScreenViewer(security: .insecurePlaintext, sink: sink)
        let streaming = Task { try await viewer.stream(from: host.address) }
        defer { streaming.cancel() }
        try await eventually("a frame is shown") { sink.shown.count > 0 }
    }

    @Test func captureOptionsReachTheSource() async throws {
        var configuration = TestHost.configuration
        configuration.capture.maximumDimension = 160
        let host = try await TestHost(SyntheticSource(), configuration: configuration), sink = RecordingSink()
        let viewer = TestViewer(of: host, sink: sink)
        try await eventually("frames come") { !sink.frames.isEmpty }
        guard case .streaming(let screen) = viewer.viewer.state else { throw NearglassError.notConnected }
        #expect(screen.pixelSize == PixelSize(width: 160, height: 90))
    }

    @Test func sinkThatCouldNotUseAFrameGetsAKeyframe() async throws {
        let host = try await TestHost(SyntheticSource()), sink = RecordingSink(refuses: { $0 == 5 })
        let viewer = TestViewer(of: host, sink: sink)
        try await eventually("a second keyframe comes") { sink.frames.count(where: \.isKeyframe) == 2 }
        #expect(viewer.error == nil)
    }

    @Test func sinkInNeedGetsAKeyframeOnAStillScreen() async throws {
        let source = SyntheticSource { _ in .init(pictures: 1) }
        let host = try await TestHost(source), sink = RecordingSink(refuses: { $0 == 0 })
        let viewer = TestViewer(of: host, sink: sink)
        try await eventually("a second keyframe comes") { sink.frames.count(where: \.isKeyframe) == 2 }
        #expect(viewer.error == nil)
    }

    // MARK: - Several viewers

    @Test func twoViewersWatchAtOnce() async throws {
        let source = SyntheticSource()
        let host = try await TestHost(source), sinks = [RecordingSink(), RecordingSink()]
        let viewers = sinks.map { TestViewer(of: host, sink: $0) }
        try await eventually("both get frames") { sinks.allSatisfy { $0.frames.count >= 5 } }
        #expect(sinks.allSatisfy { $0.frames[0].isKeyframe && $0.frames[0].id == 1 })
        #expect(source.startedCaptures == 2)
        #expect(viewers.allSatisfy { $0.error == nil })
    }

    @Test func oneViewerTooManyIsRefusedAndTheOthersStay() async throws {
        var configuration = TestHost.configuration
        configuration.maximumViewers = 1
        let host = try await TestHost(SyntheticSource(), configuration: configuration), sink = RecordingSink()
        let first = TestViewer(of: host, sink: sink)
        try await eventually("frames come") { !sink.frames.isEmpty }

        let second = TestViewer(of: host)
        try await eventually("the second one is refused") { second.error != nil }
        #expect(second.error as? NearglassError == .closedByHost("This host has no room for another viewer."))
        let count = sink.frames.count
        try await eventually("the first one goes on") { sink.frames.count > count + 5 }

        first.stop()
        try await eventually("the first one is gone") { host.disconnected.count == 1 }
        let third = TestViewer(of: host, sink: sink)
        try await eventually("its place is free again") { host.connected.count == 2 }
        #expect(third.error == nil)
    }

    // MARK: - Strangers

    @Test func wrongKeyIsRefused() async throws {
        let host = try await TestHost(SyntheticSource(), security: .key(.random()))
        let viewer = TestViewer(of: host, security: .key(.random()))
        try await eventually("the viewer is refused") { viewer.error != nil }
        #expect(viewer.error as? NearglassError == .wrongKey)
        #expect(viewer.viewer.state == .failed(NearglassError.wrongKey.localizedDescription))
        #expect(host.connected.isEmpty)
    }

    @Test func otherProtocolVersionIsToldSoAndDropped() async throws {
        let host = try await TestHost(SyntheticSource())
        let client = RawClient(port: host.port)
        // A hello of version 9, with fields that only version 9 knows.
        client.send([0, 0, 0, 13, 0x01] + Array("NEARGLASS".utf8) + [9, 0xAB, 0xCD])
        try await eventually("the host closes the connection") { client.isClosed }
        let reason = "The host speaks protocol version 1."
        #expect(client.received == Data([0, 0, 0, UInt8(reason.utf8.count + 3), 0x82, 0, UInt8(reason.utf8.count)] + Array(reason.utf8)))
        #expect(host.connected.isEmpty)
    }

    @Test(arguments: [
        Array("GET / HTTP/1.1\r\n\r\n".utf8),  // Another protocol: reads as a huge length.
        [0, 0, 0, 1, 0x03],  // A message before the hello.
        [0, 0, 0, 0],
    ])
    func strangerIsDroppedAtOnce(greeting: [UInt8]) async throws {
        let host = try await TestHost(SyntheticSource())
        let client = RawClient(port: host.port)
        client.send(greeting)
        try await eventually("the host closes the connection", within: .seconds(5)) { client.isClosed }
        #expect(client.received.isEmpty)
        #expect(host.connected.isEmpty)
    }

    @Test func silentClientsNeitherPileUpNorKeepViewersOut() async throws {
        let host = try await TestHost(SyntheticSource())
        let neighbour = RawClient(port: host.port, host: "::1")
        try await eventually("the first is connected") { neighbour.isConnected }
        try await Task.sleep(for: .milliseconds(100))
        let silent = (0..<15).map { _ in RawClient(port: host.port) }
        try await eventually("all are connected") { silent.allSatisfy(\.isConnected) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(silent.allSatisfy { !$0.isClosed })

        let sink = RecordingSink(), viewer = TestViewer(of: host, sink: sink)
        try await eventually("a viewer gets in") { !sink.frames.isEmpty }
        #expect(viewer.error == nil)
        try await eventually("one had to go", within: .seconds(5)) { silent.contains(where: \.isClosed) }
        #expect(silent.count(where: \.isClosed) == 1)
        #expect(!neighbour.isClosed, "it is the only one from its address")
    }

    // MARK: - Endings

    @Test func sourceThatFinishesEndsTheSession() async throws {
        let sink = RecordingSink()
        let source = SyntheticSource { _ in .init(isOver: { !sink.frames.isEmpty }, ending: .finished) }
        let host = try await TestHost(source), viewer = TestViewer(of: host, sink: sink)
        try await eventually("the viewer hears of it") { viewer.error != nil }
        #expect(viewer.error as? NearglassError == .closedByHost("The host stopped sharing."))
        #expect(viewer.viewer.state == .failed("The host stopped sharing."))
        try await eventually("the host reports it") { host.disconnected.count == 1 }
        #expect(host.disconnected[0] == nil)
    }

    @Test func sourceThatCannotStartEndsTheSessionWithItsReason() async throws {
        let source = SyntheticSource { _ in throw CameraUnplugged() }
        let host = try await TestHost(source), viewer = TestViewer(of: host)
        try await eventually("the viewer hears of it") { viewer.error != nil }
        #expect(viewer.error as? NearglassError == .closedByHost("The camera was unplugged."))
        #expect(source.startedCaptures == 3)
        try await eventually("the host reports it") { host.disconnected.count == 1 }
        #expect(host.disconnected[0] is CameraUnplugged)
    }

    @Test func brokenCaptureIsStartedAgain() async throws {
        let other = PixelSize(width: 240, height: 136), sink = RecordingSink()
        let source = SyntheticSource { number in
            number == 0 ? .init(isOver: { !sink.frames.isEmpty }, ending: .failed(CameraUnplugged())) : .init(size: other)
        }
        let host = try await TestHost(source), viewer = TestViewer(of: host, sink: sink)
        try await eventually("the new capture shows up") {
            viewer.viewer.state == .streaming(ScreenInfo(pointSize: CGSize(width: 240, height: 136), pixelSize: other))
        }
        try await eventually("its frames come") { sink.frames.count(where: \.isKeyframe) == 2 }
        #expect(zip(sink.frames, sink.frames.dropFirst()).allSatisfy { $1.id == $0.id + 1 })
        #expect(source.startedCaptures == 2)
        #expect(source.stoppedCaptures == 1)
        #expect(host.disconnected.isEmpty && viewer.error == nil)
    }

    @Test func captureStopsWhenTheViewerLeaves() async throws {
        let source = SyntheticSource()
        let host = try await TestHost(source), sink = RecordingSink()
        let viewer = TestViewer(of: host, sink: sink)
        try await eventually("frames come") { !sink.frames.isEmpty }
        viewer.stop()
        try await eventually("the host reports it") { host.disconnected.count == 1 }
        #expect(host.disconnected[0] == nil)
        try await eventually("the capture stops") { source.stoppedCaptures == 1 }
        #expect(viewer.error is CancellationError)
        #expect(viewer.viewer.state == .idle)
        #expect(viewer.viewer.hostName == nil)
    }

    @Test func hostCanDisconnectAViewer() async throws {
        let host = try await TestHost(SyntheticSource()), sink = RecordingSink()
        let viewer = TestViewer(of: host, sink: sink)
        try await eventually("frames come") { !sink.frames.isEmpty }
        host.connected[0].disconnect()
        try await eventually("the viewer hears of it") { viewer.error != nil }
        #expect(viewer.error as? NearglassError == .disconnected)
    }

    // MARK: - Messages

    @Test func messagesArriveInOrderBothWays() async throws {
        let host = try await TestHost(SyntheticSource()), viewer = TestViewer(of: host)
        #expect(throws: NearglassError.notConnected) { try viewer.viewer.send(Data([1])) }
        try await eventually("they are connected") { viewer.viewer.hostName != nil && !host.connected.isEmpty }

        let hosted = host.connected[0]
        let sent = (0..<200).map { Data("message \($0)".utf8) }
        for message in sent {
            try viewer.viewer.send(message)
            try hosted.send(message)
        }
        #expect(await hosted.messages.first(sent.count) == sent)
        #expect(await viewer.viewer.messages.first(sent.count) == sent)
    }

    /// The first message can come before the main actor knows about the connection.
    @Test func firstMessageCanBeAnsweredAtOnce() async throws {
        for _ in 0..<20 {
            let host = ScreenHost(source: SyntheticSource(), security: .insecurePlaintext, configuration: TestHost.configuration)
            let answers = Recorder<Data>(), ports = Recorder<UInt16>()
            let hosting = Task { try await host.run() }
            let greeting = Task.detached {
                for await event in host.events {
                    if case .listening(let port) = event { ports.add(port) }
                    guard case .connected(let hosted) = event else { continue }
                    try hosted.send(Data("welcome".utf8))
                    for await answer in hosted.messages { answers.add(answer) }
                }
            }
            defer { hosting.cancel(); greeting.cancel() }
            try await eventually("the host listens") { ports.count == 1 }
            let viewer = ScreenViewer(security: .insecurePlaintext, sink: RecordingSink())
            let answering = Task.detached { for await _ in viewer.messages { try viewer.send(Data("thanks".utf8)) } }
            let streaming = Task { try await viewer.stream(from: .host("127.0.0.1", port: ports.all[0])) }
            defer { streaming.cancel(); answering.cancel() }
            try await eventually("the answer arrives") { answers.all == [Data("thanks".utf8)] }
        }
    }

    @Test func messageAboveTheLimitIsRefusedByTheSender() async throws {
        let host = try await TestHost(SyntheticSource()), viewer = TestViewer(of: host)
        try await eventually("they are connected") { viewer.viewer.hostName != nil && !host.connected.isEmpty }
        let hosted = host.connected[0], tooLarge = Data(count: 65_536), largest = Data(repeating: 7, count: 65_535)
        #expect(throws: NearglassError.messageTooLarge(65_536)) { try viewer.viewer.send(tooLarge) }
        #expect(throws: NearglassError.messageTooLarge(65_536)) { try hosted.send(tooLarge) }
        try viewer.viewer.send(largest)
        #expect(await hosted.messages.first(1) == [largest])
        try hosted.send(largest)
        #expect(await viewer.viewer.messages.first(1) == [largest])
    }

    // MARK: - Running twice and again

    @Test func hostRunsOnlyOnceAtATime() async throws {
        let host = try await TestHost(SyntheticSource())
        await #expect(throws: NearglassError.alreadyRunning) { try await host.host.run() }
    }

    @Test func hostThatWasCancelledCanBeStartedAtOnce() async throws {
        let host = try await TestHost(SyntheticSource()), viewer = TestViewer(of: host)
        try await eventually("they are connected") { !host.connected.isEmpty }
        host.cancel()
        let running = Task { try await host.host.run() }
        defer { running.cancel() }
        try await eventually("it listens again") { host.ports.count == 2 }
        try await eventually("the viewer hears of it") { viewer.error != nil }
    }

    /// What SwiftUI does when the id of a `task(id:)` changes: it cancels and starts at once.
    @Test func laterStreamTakesThePlaceOfTheEarlierOne() async throws {
        let first = try await TestHost(SyntheticSource()), second = try await TestHost(SyntheticSource())
        let sink = RecordingSink(), viewer = TestViewer(of: first, sink: sink)
        try await eventually("frames come") { !sink.frames.isEmpty }
        let streaming = Task { try await viewer.viewer.stream(from: second.address) }
        defer { streaming.cancel() }
        try await eventually("the first one ends") { viewer.error is CancellationError }
        try await eventually("the second host has the viewer") { !second.connected.isEmpty }
        try await eventually("the state follows") { if case .streaming = viewer.viewer.state { true } else { false } }
    }

    @Test func portIsFreeAsSoonAsTheHostHasStopped() async throws {
        var configuration = TestHost.configuration
        let first = try await TestHost(SyntheticSource())
        _ = try? await first.stop()
        configuration.port = first.port
        for _ in 0..<10 {
            let host = try await TestHost(SyntheticSource(), configuration: configuration)
            _ = try? await host.stop()
        }
    }

    @Test func portThatIsTakenIsAnError() async throws {
        let first = try await TestHost(SyntheticSource())
        var configuration = TestHost.configuration
        configuration.port = first.port
        let second = ScreenHost(source: SyntheticSource(), security: .insecurePlaintext, configuration: configuration)
        await #expect(throws: NWError.posix(.EADDRINUSE)) { try await second.run() }
    }

    @Test func streamsEndWithTheirOwner() async throws {
        var host: ScreenHost? = ScreenHost(source: SyntheticSource(), security: .insecurePlaintext)
        var viewer: ScreenViewer? = ScreenViewer(security: .insecurePlaintext)
        let events = host!.events, messages = viewer!.messages
        (host, viewer) = (nil, nil)
        for await _ in events {}
        for await _ in messages {}
    }

    @Test func cancelEndsTheSessionsAndFreesThePort() async throws {
        let first = try await TestHost(SyntheticSource()), viewer = TestViewer(of: first)
        try await eventually("they are connected") { !first.connected.isEmpty }
        await #expect(throws: CancellationError.self) { try await first.stop() }
        try await eventually("the viewer hears of it") { viewer.error != nil }

        var configuration = TestHost.configuration
        configuration.port = first.port
        let second = try await TestHost(SyntheticSource(), configuration: configuration)
        #expect(second.port == first.port)
        let sink = RecordingSink(), another = TestViewer(of: second, sink: sink)
        try await eventually("the new host streams") { !sink.frames.isEmpty }
        #expect(another.error == nil)
    }

    @Test func viewerCanStreamAgainAfterAFailure() async throws {
        let first = try await TestHost(SyntheticSource())
        _ = try? await first.stop()
        let sink = RecordingSink(), viewer = ScreenViewer(security: .insecurePlaintext, sink: sink)
        await #expect(throws: (any Error).self) { try await viewer.stream(from: first.address) }
        guard case .failed(let text) = viewer.state else { throw NearglassError.notConnected }
        #expect(!text.isEmpty)

        let second = try await TestHost(SyntheticSource())
        let streaming = Task { try await viewer.stream(from: second.address) }
        defer { streaming.cancel() }
        try await eventually("frames come") { !sink.frames.isEmpty }
        try await eventually("the state follows") { if case .streaming = viewer.state { true } else { false } }
    }

    @Test func hostCanRunAgain() async throws {
        let first = try await TestHost(SyntheticSource())
        _ = try? await first.stop()
        let running = Task { try await first.host.run() }
        defer { running.cancel() }
        try await eventually("it listens again") { first.ports.count == 2 }
    }
}

// MARK: - Helpers

/// A host that listens on loopback until it goes out of scope.
@MainActor
private final class TestHost {
    static var configuration: ScreenHost.Configuration { .init(name: "test host", isAdvertised: false) }

    let host: ScreenHost
    private let running: Task<Void, any Error>
    private let events = Recorder<ScreenHost.Event>()

    init(
        _ source: any FrameSource, security: LinkSecurity = .insecurePlaintext, configuration: ScreenHost.Configuration = configuration
    ) async throws {
        let host = ScreenHost(source: source, security: security, configuration: configuration)
        self.host = host
        running = Task { try await host.run() }
        Task { [events] in for await event in host.events { events.add(event) } }
        try await eventually("the host listens") { !ports.isEmpty }
    }

    deinit { running.cancel() }

    var ports: [UInt16] { events.all.compactMap { if case .listening(let port) = $0 { port } else { nil } } }
    var port: UInt16 { ports[0] }
    var address: HostAddress { .host("127.0.0.1", port: port) }
    var connected: [HostedViewer] { events.all.compactMap { if case .connected(let viewer) = $0 { viewer } else { nil } } }
    var disconnected: [(any Error)?] { events.all.compactMap { if case .disconnected(_, let error) = $0 { .some(error) } else { nil } } }

    func cancel() { running.cancel() }

    func stop() async throws {
        running.cancel()
        try await running.value
    }
}

/// A viewer that streams until it goes out of scope, and the error it ended with.
@MainActor
private final class TestViewer {
    let viewer: ScreenViewer
    private(set) var error: (any Error)?
    private var streaming: Task<Void, Never>?

    init(of host: TestHost, security: LinkSecurity = .insecurePlaintext, sink: RecordingSink = RecordingSink()) {
        let viewer = ScreenViewer(security: security, name: "test viewer", sink: sink), address = host.address
        self.viewer = viewer
        streaming = Task { [weak self] in
            do { try await viewer.stream(from: address) } catch { self?.error = error }
        }
    }

    deinit { streaming?.cancel() }

    func stop() { streaming?.cancel() }
}

private final class RecordingSink: FrameSink {
    private let recorder = Recorder<EncodedFrame>()
    private let isStuck = OSAllocatedUnfairLock(initialState: false)
    private let refuses: @Sendable (Int) -> Bool

    /// - Parameter refuses: tells by the number of the frame, from 0, whether to fail on it.
    init(refuses: @escaping @Sendable (Int) -> Bool = { _ in false }) {
        self.refuses = refuses
    }

    var frames: [EncodedFrame] { recorder.all }

    func consume(_ frame: EncodedFrame) -> Bool {
        let isRefused = refuses(recorder.count)
        recorder.add(frame)
        isStuck.withLock { $0 = isRefused || ($0 && !frame.isKeyframe) }
        return !isRefused
    }

    var needsKeyframe: Bool { isStuck.withLock { $0 } }
}

/// A client that knows nothing of the protocol.
private final class RawClient: Sendable {
    private struct State {
        var isConnected = false, isClosed = false
        var received = Data()
    }

    private let connection: NWConnection
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(port: UInt16, host: NWEndpoint.Host = "127.0.0.1") {
        connection = NWConnection(host: host, port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        connection.stateUpdateHandler = { [state] in if case .ready = $0 { state.withLock { $0.isConnected = true } } }
        connection.start(queue: DispatchQueue(label: "test.client"))
        receive()
    }

    deinit { connection.cancel() }

    var isConnected: Bool { state.withLock { $0.isConnected } }
    var isClosed: Bool { state.withLock { $0.isClosed } }
    var received: Data { state.withLock { $0.received } }

    func send(_ bytes: [UInt8]) { connection.send(content: Data(bytes), completion: .idempotent) }
    func close() { connection.cancel() }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            state.withLock { state in
                state.received.append(data ?? Data())
                state.isClosed = isComplete || error != nil
            }
            if isClosed { connection.cancel() } else { receive() }
        }
    }
}

private extension AsyncStream where Element: Sendable {
    func first(_ count: Int) async -> [Element] {
        var elements: [Element] = []
        for await element in self {
            elements.append(element)
            if elements.count == count { break }
        }
        return elements
    }
}
#endif
