/// Decides which pictures get encoded: the rules between a source, an encoder and
/// a `FrameFlow`, without any of the three.
///
/// - A picture that finds the pipe full is skipped, and the newest one is encoded as
///   soon as there is room.
/// - One keyframe at a time. Requests made while one is on its way are already being
///   answered, and those too soon after the last one are ignored, so a confused viewer
///   cannot flood the link with keyframes. It asks again as long as it needs one.
/// - A picture the encoder lost is encoded again. On a still screen no other picture
///   would come to replace it.
/// - The first picture after a skip is a big step from the last one, at the worst moment
///   for a large frame. It is encoded coarsely.
/// - Once the screen is still, the same picture is encoded a few more times. Each time it
///   gets sharper, for few bits.
struct FramePacer {
    enum Action: Equatable {
        case wait
        /// Encode the newest picture now.
        case encode(forceKeyframe: Bool, isCoarse: Bool)
    }

    private enum Keyframe: Equatable {
        case none
        case wanted
        /// In the encoder, behind this many other pictures.
        case encoding(ahead: Int)
        case inFlight(UInt32)
    }

    /// Enough for a page of small text to become sharp at 4 Mbit/s. Once it is, they are
    /// only a few hundred bytes each.
    private static let refinements = 40
    static let requestInterval: Duration = .milliseconds(500)

    private(set) var flow: FrameFlow
    private var hasPicture = false
    /// The newest picture has not gone into the encoder yet.
    private var isPending = false
    private var hasSkipped = false
    private var refinementsLeft = 0
    private var picturesInEncoder = 0
    private var keyframe = Keyframe.wanted
    /// When a request was last accepted.
    private var lastRequest: ContinuousClock.Instant?

    init(flow: FrameFlow) {
        self.flow = flow
    }

    var framesPerSecond: Int {
        get { flow.framesPerSecond }
        set { flow.framesPerSecond = newValue }
    }

    mutating func pictureArrived(at now: ContinuousClock.Instant) -> Action {
        hasPicture = true
        isPending = true
        refinementsLeft = Self.refinements
        // Waiting for the encoder is no sign of a slow link.
        let isLinkFull = !flow.isOpen && picturesInEncoder == 0
        defer { if isLinkFull { hasSkipped = true } }
        return encodeIfPossible(at: now)
    }

    mutating func keyframeRequested(at now: ContinuousClock.Instant) -> Action {
        guard keyframe == .none, lastRequest.map({ $0.duration(to: now) >= Self.requestInterval }) ?? true else { return .wait }
        lastRequest = now
        keyframe = .wanted
        return flow.isOpen ? encodeIfPossible(at: now) : .wait
    }

    /// The encoder starts over, for a new picture size or after an error. What was
    /// inside it is lost.
    mutating func encoderReplaced() {
        for _ in 0..<picturesInEncoder { flow.release() }
        picturesInEncoder = 0
        keyframe = .wanted
        isPending = hasPicture
    }

    mutating func frameSent(_ frame: EncodedFrame, at now: ContinuousClock.Instant) {
        flow.sent(frame.id, byteCount: frame.data.count, isKeyframe: frame.isKeyframe, at: now)
        picturesInEncoder -= 1
        if frame.isKeyframe { keyframe = .inFlight(frame.id) } else { pictureLeftEncoder() }
    }

    /// The encoder dropped a picture or failed on it. Try again a little later
    /// with `retry(at:)`.
    mutating func pictureLost(wasKeyframe: Bool) {
        flow.release()
        picturesInEncoder -= 1
        isPending = hasPicture
        if wasKeyframe { keyframe = .wanted } else { pictureLeftEncoder() }
    }

    /// Pictures that went in before the keyframe also come out before it. Another one
    /// after those means that the encoder did not make a keyframe as asked.
    private mutating func pictureLeftEncoder() {
        guard case .encoding(let ahead) = keyframe else { return }
        keyframe = ahead > 0 ? .encoding(ahead: ahead - 1) : .wanted
    }

    mutating func retry(at now: ContinuousClock.Instant) -> Action {
        guard isPending || keyframe == .wanted, flow.isOpen else { return .wait }
        return encodeIfPossible(at: now)
    }

    /// Whether `refine(at:)` still has something to do.
    var needsRefinement: Bool { refinementsLeft > 0 }

    /// Encodes the last picture once more. Call it when no new one has come for a while.
    mutating func refine(at now: ContinuousClock.Instant) -> Action {
        guard needsRefinement, flow.framesInFlight == 0 else { return .wait }
        refinementsLeft -= 1
        return encodeIfPossible(at: now)
    }

    mutating func confirmed(_ id: UInt32, at now: ContinuousClock.Instant) -> (action: Action, newBitrate: Int?) {
        let confirmation = flow.confirm(id, at: now)
        if case .inFlight(let id) = keyframe, !flow.isInFlight(id) { keyframe = .none }
        return (retry(at: now), confirmation.newBitrate)
    }

    private mutating func encodeIfPossible(at now: ContinuousClock.Instant) -> Action {
        guard hasPicture, flow.reserve(at: now) else { return .wait }
        isPending = false
        let isKeyframe = keyframe == .wanted
        if isKeyframe { keyframe = .encoding(ahead: picturesInEncoder) }
        picturesInEncoder += 1
        defer { hasSkipped = false }
        return .encode(forceKeyframe: isKeyframe, isCoarse: hasSkipped)
    }
}
