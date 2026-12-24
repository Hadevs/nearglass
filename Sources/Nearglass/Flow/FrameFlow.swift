/// Decides when the next frame may go out and how many bits it may use.
///
/// The receiver confirms every frame it is done with. From the confirmations this
/// type derives two things:
///
/// - **A limit on frames in flight.** Enough frames to cover the round trip of the
///   empty link, plus one. Past it, skip the picture and encode the newest one once
///   a confirmation makes room. A slow link then never builds a queue of old frames.
/// - **A bitrate.** It goes down when frames wait in the network (round trips rise
///   above that of the empty link) or when pictures have to be skipped, and goes back
///   up after a calm second, but only while the content really uses it.
///
/// It knows nothing of video or sockets and never reads the clock on its own, so it
/// works with any encoder and transport, and in a simulation.
///
/// ```swift
/// if flow.reserve() { encoder.encode(picture) } else { newestSkipped = picture }
/// // when the encoder is done
/// flow.sent(frame.id, byteCount: frame.data.count, isKeyframe: frame.isKeyframe)
/// // when the receiver confirms
/// if let bitrate = flow.confirm(id).newBitrate { encoder.setBitrate(bitrate) }
/// ```
public struct FrameFlow: Sendable {
    public struct Configuration: Equatable, Sendable {
        /// Bits per second.
        public var bitrate: ClosedRange<Int>
        public var initialBitrate: Int
        /// How many frames may be on their way at once. Within this range the limit follows
        /// the round trip. It goes down to 1 for a moment now and then, to measure the empty link.
        public var framesInFlight: ClosedRange<Int>

        public init(
            bitrate: ClosedRange<Int> = 1_500_000...30_000_000,
            initialBitrate: Int = 20_000_000,
            framesInFlight: ClosedRange<Int> = 2...32
        ) {
            self.bitrate = bitrate
            self.initialBitrate = initialBitrate
            self.framesInFlight = framesInFlight
        }
    }

    /// What a confirmation brought.
    public struct Confirmation: Equatable, Sendable {
        /// Time from `sent` to `confirm`, nil for an id that was not in flight.
        public var roundTrip: Duration?
        /// The bitrate to use from now on, nil when it stays.
        public var newBitrate: Int?
    }

    private enum Tuning {
        /// Waiting time in the network that counts as congestion: at least this,
        /// and at least two frame intervals.
        static let minimumQueueing = 0.015
        /// Share of skipped pictures that counts as congestion.
        static let skippedShare = 0.1
        static let skipWindow = 0.5
        static let minimumPictures = 6

        static let backoff = 0.8
        static let backoffInterval = 0.1
        /// The first step down goes straight to a little below what the link
        /// delivered lately, but not further than to this share.
        static let largestDrop = 0.4
        static let deliveredShare = 0.9
        static let dropWindow = 0.3

        static let calmBeforeGrowth = 1.0
        static let growthInterval = 0.5
        /// Gentle near the bitrate that worked before the congestion, faster while
        /// far below it.
        static let growth = 0.2, fastGrowth = 0.5
        static let minimumGrowth = 500_000
        /// Growing means nothing while the content uses less than this share.
        static let usedShare = 0.6
        static let deliveryWindow = 1.0

        static let smoothing = 0.125
        /// How long the round trip of the empty link is trusted before it is
        /// measured again.
        static let floorLifetime = 10.0
        /// A keyframe that takes longer than this has filled the link, so its size and
        /// its time tell what the link can carry.
        static let slowKeyframe = 0.25
        static let maximumHistory = 256
    }

    private struct Frame {
        let id: UInt32
        let sentAt: Double
        let bits: Double
        /// Sent while nothing else was in flight: its round trip is the link's own.
        let wasAlone: Bool
        let isKeyframe: Bool
        /// A keyframe is many times larger than the frames around it. Its round trip,
        /// and that of the frames behind it, says how large it was, not how busy the
        /// link is.
        let isMeasured: Bool
    }

    public let configuration: Configuration
    /// The highest rate of new pictures. The limit and the thresholds follow it.
    public var framesPerSecond: Int
    /// The bitrate to encode at.
    public private(set) var bitrate: Int
    /// The most frames that may be in flight.
    public private(set) var limit: Int
    /// The smoothed round trip, nil before the first measurement.
    public var roundTrip: Duration? { smoothed.map { .seconds($0) } }

    private var frames: [Frame] = []
    private var reserved = 0

    private var origin: ContinuousClock.Instant?
    private var smoothed: Double?
    private var latest = 0.0
    /// The round trip of the empty link, and when it was last seen.
    private var floor = Double.infinity
    private var floorSeenAt = 0.0
    private var isMeasuringFloor = false

    private var pictures: [(time: Double, wasSkipped: Bool)] = []
    private var deliveries: [(time: Double, bits: Double)] = []
    private var bitrateBeforeCongestion: Int
    private var lastCongestion = -Double.infinity
    private var lastChange = -Double.infinity
    private var isFirstDrop = false

    public init(_ configuration: Configuration = Configuration(), framesPerSecond: Int = 60) {
        self.configuration = configuration
        self.framesPerSecond = framesPerSecond
        bitrate = min(max(configuration.initialBitrate, configuration.bitrate.lowerBound), configuration.bitrate.upperBound)
        bitrateBeforeCongestion = bitrate
        limit = min(max(2, configuration.framesInFlight.lowerBound), configuration.framesInFlight.upperBound)
    }

    /// Frames sent or being encoded, and not confirmed yet.
    public var framesInFlight: Int { frames.count + reserved }

    /// Whether another frame may go out.
    public var isOpen: Bool { framesInFlight < limit }

    /// Takes a place for a picture that is about to be encoded.
    ///
    /// Returns false when the pipe is full: skip the picture, and try again with the
    /// newest one after the next confirmation. Every `true` has to be followed by
    /// either ``sent(_:byteCount:isKeyframe:at:)`` or ``release()``.
    public mutating func reserve(at now: ContinuousClock.Instant = .now) -> Bool {
        let time = seconds(at: now)
        let isOpen = isOpen
        // With pictures still in the encoder, it is the encoder that cannot keep up, and
        // a lower bitrate would not make it faster. While the floor is being measured,
        // the skipping is on purpose.
        // One that waited a moment and goes out now was late, not skipped.
        if isOpen, let last = pictures.last, last.wasSkipped, time - last.time < frameInterval / 2 { pictures.removeLast() }
        pictures.append((time, !isOpen && reserved == 0 && !isMeasuringFloor))
        pictures.removeAll { $0.time < time - Tuning.skipWindow }
        if isOpen { reserved += 1 }
        return isOpen
    }

    /// Gives back a place taken with ``reserve(at:)``, for a picture that was not sent.
    public mutating func release() {
        reserved = max(0, reserved - 1)
    }

    /// Records a frame handed to the network.
    public mutating func sent(_ id: UInt32, byteCount: Int, isKeyframe: Bool, at now: ContinuousClock.Instant = .now) {
        release()
        // Only without any confirmations at all, when nobody asked `reserve` either.
        if frames.count == Tuning.maximumHistory { frames.removeFirst() }
        frames.append(Frame(
            id: id, sentAt: seconds(at: now), bits: Double(byteCount) * 8, wasAlone: frames.isEmpty, isKeyframe: isKeyframe,
            isMeasured: !isKeyframe && !frames.contains(where: \.isKeyframe)))
    }

    /// Whether the frame was sent and is not confirmed yet.
    public func isInFlight(_ id: UInt32) -> Bool {
        frames.contains { $0.id == id }
    }

    /// Records that the receiver is done with a frame and all frames before it.
    ///
    /// Ids that are not in flight are ignored: a confused or hostile receiver can
    /// slow down only its own stream.
    @discardableResult
    public mutating func confirm(_ id: UInt32, at now: ContinuousClock.Instant = .now) -> Confirmation {
        guard let index = frames.firstIndex(where: { $0.id == id }) else { return Confirmation() }
        let time = seconds(at: now)
        let frame = frames[index]
        for delivered in frames[...index] { deliveries.append((time, delivered.bits)) }
        deliveries.removeAll { $0.time < time - Tuning.deliveryWindow }
        frames.removeSubrange(...index)

        let roundTrip = time - frame.sentAt
        let before = bitrate
        if frame.isMeasured {
            measure(roundTrip, wasAlone: frame.wasAlone, at: time)
            adaptBitrate(at: time)
        } else if frame.isKeyframe, frame.wasAlone, roundTrip > Tuning.slowKeyframe {
            learnBitrate(from: frame, roundTrip: roundTrip, at: time)
        }
        return Confirmation(roundTrip: .seconds(roundTrip), newBitrate: bitrate == before ? nil : bitrate)
    }

    // MARK: - Rules

    /// With everything fixed there is nothing to measure for.
    private var isAdaptive: Bool { configuration.framesInFlight.count > 1 || configuration.bitrate.count > 1 }

    private var frameInterval: Double { 1 / Double(max(1, framesPerSecond)) }

    private mutating func measure(_ roundTrip: Double, wasAlone: Bool, at time: Double) {
        latest = roundTrip
        smoothed = smoothed.map { $0 + (roundTrip - $0) * Tuning.smoothing } ?? roundTrip

        // The limit follows the empty link, never the current round trip: that one
        // includes the queue the limit is there to prevent, and would let it grow.
        if roundTrip <= floor * 1.1 + 0.002 {
            floor = min(floor, roundTrip)
            floorSeenAt = time
        } else if time - floorSeenAt > Tuning.floorLifetime, isAdaptive {
            isMeasuringFloor = true
        }
        // Not seen for a while: either the route has changed or there is a standing
        // queue. One frame at a time tells which.
        if isMeasuringFloor, wasAlone {
            floor = roundTrip
            smoothed = roundTrip
            floorSeenAt = time
            isMeasuringFloor = false
        }
        // On a slow link even the floor is mostly the time that one frame takes. So the
        // limit grows only as far as the link has shown that it can carry several at once.
        let share = roundTrip > 0 ? floor / roundTrip : 1
        let carried = Double(deliveries.count { $0.time > time - roundTrip }) * share
        let needed = min(Int((floor / frameInterval).rounded(.up)), max(limit - 1, Int(carried.rounded(.up)))) + 1
        limit = isMeasuringFloor ? 1 : min(max(needed, configuration.framesInFlight.lowerBound), configuration.framesInFlight.upperBound)
    }

    private mutating func adaptBitrate(at time: Double) {
        if isCongested {
            if time - lastCongestion > Tuning.calmBeforeGrowth {
                bitrateBeforeCongestion = bitrate
                isFirstDrop = true
            }
            lastCongestion = time
            guard time - lastChange > max(smoothed ?? 0, Tuning.backoffInterval) else { return }
            decreaseBitrate(at: time)
        } else if time - lastCongestion > Tuning.calmBeforeGrowth, time - lastChange > Tuning.growthInterval {
            let used = deliveries.reduce(0) { $0 + $1.bits } / Tuning.deliveryWindow
            // A film has fewer pictures than the screen could show, and the encoder gives
            // each of them no more than its share.
            let share = min(1, Double(deliveries.count) / Tuning.deliveryWindow * frameInterval)
            guard used >= Tuning.usedShare * Double(bitrate) * share else { return }
            increaseBitrate(at: time)
        }
    }

    private var isCongested: Bool {
        // The smoothed value rises late enough to ignore a single slow frame. It also falls
        // late, long after the queue is gone, which the latest one tells.
        let queueing = min(smoothed ?? 0, latest) - floor
        if queueing > max(Tuning.minimumQueueing, 2 * frameInterval) { return true }
        let skipped = pictures.count { $0.wasSkipped }
        return pictures.count >= Tuning.minimumPictures && Double(skipped) > Tuning.skippedShare * Double(pictures.count)
    }

    private mutating func decreaseBitrate(at time: Double) {
        var next = Double(bitrate) * Tuning.backoff
        if isFirstDrop, let delivered = deliveredRate(since: time - Tuning.dropWindow) {
            next = min(next, max(Double(bitrate) * Tuning.largestDrop, delivered * Tuning.deliveredShare))
        }
        isFirstDrop = false
        // These were skipped at the old bitrate and say nothing about the new one.
        pictures.removeAll()
        lastChange = time
        bitrate = max(configuration.bitrate.lowerBound, Int(next))
    }

    /// Every stream starts with a keyframe and a guess at the bitrate. On a slow link
    /// this corrects the guess before the next frames fill it up.
    private mutating func learnBitrate(from keyframe: Frame, roundTrip: Double, at time: Double) {
        let carried = Int(keyframe.bits / roundTrip * Tuning.backoff)
        guard carried < bitrate else { return }
        lastChange = time
        bitrate = max(configuration.bitrate.lowerBound, carried)
    }

    private mutating func increaseBitrate(at time: Double) {
        let share = bitrate < bitrateBeforeCongestion / 2 ? Tuning.fastGrowth : Tuning.growth
        lastChange = time
        bitrate = min(configuration.bitrate.upperBound, bitrate + max(Tuning.minimumGrowth, Int(Double(bitrate) * share)))
    }

    /// Bits per second that arrived since `start`, nil with too few frames to tell.
    private func deliveredRate(since start: Double) -> Double? {
        let recent = deliveries.filter { $0.time > start }
        guard recent.count > 2, let first = recent.first, let last = recent.last, last.time > first.time else { return nil }
        return recent.dropFirst().reduce(0) { $0 + $1.bits } / (last.time - first.time)
    }

    private mutating func seconds(at now: ContinuousClock.Instant) -> Double {
        if let origin { return origin.duration(to: now) / .seconds(1) }
        origin = now
        return 0
    }
}
