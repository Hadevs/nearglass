import Foundation
import os

/// Turns the pictures of one source into frames for one viewer: it runs the encoder
/// the way `FramePacer` says.
///
/// All state is confined to `queue`. Pictures, encoder output and confirmations come
/// from different threads and hop onto it.
final class VideoPipeline: @unchecked Sendable {
    enum Output: Sendable {
        /// The picture has another size from here on. Comes before the first frame too.
        case screen(ScreenInfo)
        case frame(EncodedFrame)
        case failed(NearglassError)
    }

    private static let maximumFailures = 5
    /// No new picture for this long means that the screen is still.
    private static let stillness = H264Encoder.repeatInterval

    private let queue = DispatchQueue(label: "nearglass.pipeline", qos: .userInteractive)
    private let onOutput: @Sendable (Output) -> Void

    private var pacer: FramePacer
    private var framesPerSecond: Int { pacer.framesPerSecond }
    private var picture: CapturedFrame?
    private var screen: ScreenInfo?
    private var encoder: H264Encoder?
    /// Tells the output of the current encoder from what a replaced one still delivers.
    private var generation = 0
    private var lastID: UInt32 = 0
    private var failures = 0
    private var isRetryScheduled = false
    private var refinement: DispatchWorkItem?
    private var isStopped = false
    /// For `statistics`, which must not wait for the queue.
    private let measurements = OSAllocatedUnfairLock(initialState: (meter: RateMeter(), roundTrip: Duration?.none))

    init(flow: FrameFlow.Configuration, onOutput: @escaping @Sendable (Output) -> Void) {
        self.onOutput = onOutput
        pacer = FramePacer(flow: FrameFlow(flow))
    }

    /// Call it before the first picture of a capture.
    func setFramesPerSecond(_ framesPerSecond: Int) {
        queue.async { [self] in pacer.framesPerSecond = max(1, framesPerSecond) }
    }

    func show(_ picture: CapturedFrame) {
        queue.async { [self] in
            guard !isStopped else { return }
            self.picture = picture
            let screen = ScreenInfo(pointSize: picture.pointSize, pixelSize: picture.pixelSize.fitted(to: H264Encoder.maximumDimension))
            if screen.pixelSize != self.screen?.pixelSize { replaceEncoder() }
            if screen != self.screen {
                self.screen = screen
                onOutput(.screen(screen))
            }
            perform(pacer.pictureArrived(at: .now))
        }
    }

    func confirm(_ id: UInt32) {
        queue.async { [self] in
            let (action, bitrate) = pacer.confirmed(id, at: .now)
            if let bitrate { encoder?.setBitrate(bitrate) }
            measurements.withLock { [roundTrip = pacer.flow.roundTrip] in $0.roundTrip = roundTrip }
            perform(action)
        }
    }

    func requestKeyframe() {
        queue.async { [self] in perform(pacer.keyframeRequested(at: .now)) }
    }

    /// Returns once the encoder is gone. The system can only hold so many, and viewers
    /// that come and go fast would pile them up.
    func stop() async {
        let (closed, closing) = AsyncStream.makeStream(of: Void.self)
        queue.async { [self] in
            isStopped = true
            generation += 1
            refinement?.cancel()
            picture = nil
            guard let encoder else { return closing.finish() }
            self.encoder = nil
            encoder.invalidate { closing.finish() }
        }
        // The caller may be cancelled, so another task does the waiting. Not for ever, in
        // case the encoder is stuck.
        await Task { try? await withTimeout(.seconds(2)) { for await _ in closed {} } }.value
    }

    var statistics: StreamStatistics {
        measurements.withLock { measurements in
            var statistics = StreamStatistics()
            (statistics.framesPerSecond, statistics.bitsPerSecond) = measurements.meter.rates()
            statistics.roundTrip = measurements.roundTrip
            return statistics
        }
    }

    // MARK: - On the queue

    private func perform(_ action: FramePacer.Action) {
        guard case .encode(let forceKeyframe, let isCoarse) = action, let picture, let screen, !isStopped else { return }
        do {
            try (encoder ?? makeEncoder(for: screen.pixelSize))
                .encode(picture, forceKeyframe: forceKeyframe, isCoarse: isCoarse)
            refineLater()
        } catch {
            pacer.pictureLost(wasKeyframe: forceKeyframe)
            encoderFailed(error as? NearglassError ?? .videoToolbox(-1))
        }
    }

    private func makeEncoder(for size: PixelSize) throws -> H264Encoder {
        let generation = generation
        let encoder = try H264Encoder(
            size: size, framesPerSecond: framesPerSecond, bitrate: pacer.flow.bitrate, firstID: lastID &+ 1
        ) { [weak self] output in
            guard let self else { return }
            queue.async { self.receive(output, from: generation) }
        }
        self.encoder = encoder
        return encoder
    }

    private func replaceEncoder() {
        encoder?.invalidate()
        encoder = nil
        generation += 1
        pacer.encoderReplaced()
    }

    private func receive(_ output: H264Encoder.Output, from generation: Int) {
        guard generation == self.generation, !isStopped else { return }
        switch output {
        case .frame(let frame):
            failures = 0
            lastID = frame.id
            pacer.frameSent(frame, at: .now)
            measurements.withLock { $0.meter.add(bytes: frame.data.count) }
            onOutput(.frame(frame))
        case .dropped(let wasKeyframe):
            pacer.pictureLost(wasKeyframe: wasKeyframe)
            retryLater()
        case .failed(let error, let wasKeyframe):
            pacer.pictureLost(wasKeyframe: wasKeyframe)
            encoderFailed(error)
        }
    }

    /// Starts over with a new encoder, a few times before giving up.
    private func encoderFailed(_ error: NearglassError) {
        Log.video.error("encoder failed: \(error.message, privacy: .public)")
        failures += 1
        replaceEncoder()
        if failures < Self.maximumFailures { retryLater() } else { onOutput(.failed(error)) }
    }

    private func refineLater() {
        refinement?.cancel()
        guard pacer.needsRefinement else { return }
        let refinement = DispatchWorkItem { [weak self] in
            guard let self, !isStopped else { return }
            let action = pacer.refine(at: .now)
            // Encoding sets the next refinement up as well.
            if action == .wait { refineLater() } else { perform(action) }
        }
        self.refinement = refinement
        queue.asyncAfter(deadline: .now() + Self.stillness, execute: refinement)
    }

    /// On a still screen no new picture would come to replace the lost one.
    private func retryLater() {
        guard !isRetryScheduled else { return }
        isRetryScheduled = true
        queue.asyncAfter(deadline: .now() + 1 / Double(framesPerSecond)) { [weak self] in
            guard let self else { return }
            isRetryScheduled = false
            perform(pacer.retry(at: .now))
        }
    }
}
