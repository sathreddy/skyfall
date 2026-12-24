import Foundation

// ---------------------------------------------------------------------------
// SkyfallSession — one event stream, any driver
//
// The session owns the `AsyncStream` the UI consumes and the snapshot the UI
// renders. Drivers (RealSession, DemoSession) emit events; everything the
// drivers can do to the session (cancel, confirm, mic toggle) goes through
// the driver protocol.
// ---------------------------------------------------------------------------

public protocol SessionDriver: AnyObject {
    /// Set by the session at init; drivers emit through it. Drivers store it
    /// `weak` (the session holds the driver weakly, so neither outlives the
    /// other); a weak stored property satisfies this requirement.
    var session: SkyfallSession? { get set }
    /// Begin producing events (mic, timeline, ...).
    func start() async
    /// Cancel the in-flight request, if any.
    func cancelCurrentRequest()
    /// Microphone on/off (menu bar extra, settings).
    func setMicEnabled(_ enabled: Bool)
    /// Confirm the pending proposed action. Requires hardware proof from the
    /// event tap; returns whether the confirmation was accepted. For a
    /// permission question this is "allow once".
    @discardableResult
    func confirmPendingRequest() -> Bool
    /// Voice "yes": confirms reversible confirmations only. Irreversible ones
    /// are refused.
    @discardableResult
    func confirmPendingRequestByVoice() -> Bool
    /// Yes or no to the question on the card; false when none is open.
    @discardableResult
    func answerQuestion(yes: Bool) -> Bool
    /// Stop everything now (releases held inputs; works during inference).
    func globalStop()
    /// Resume a paused live request (explicit user action only).
    func resumeLiveRequest()
    /// Undo the latest live action where the platform allows it.
    @discardableResult
    func undoLastAction() -> Bool
    /// What to do with an action once it is found.
    func setActingPolicy(_ policy: ActingPolicy)
    /// Answer the pending permission question; allowing needs hardware proof.
    @discardableResult
    func answerPermission(_ answer: PermissionAnswer) -> Bool
    /// Approve the pending action or app permission via authenticated remote control.
    @discardableResult
    func confirmPendingRequestRemotely(allowAppAlways: Bool) -> Bool
    /// Reject the pending action or app permission via authenticated remote control.
    @discardableResult
    func rejectPendingRequestRemotely() -> Bool
}

public extension SessionDriver {
    @discardableResult
    func confirmPendingRequest() -> Bool { false }
    @discardableResult
    func confirmPendingRequestByVoice() -> Bool { false }
    @discardableResult
    func answerQuestion(yes: Bool) -> Bool { false }
    func globalStop() { cancelCurrentRequest() }
    func resumeLiveRequest() {}
    @discardableResult
    func undoLastAction() -> Bool { false }
    func setActingPolicy(_ policy: ActingPolicy) {}
    @discardableResult
    func answerPermission(_ answer: PermissionAnswer) -> Bool { false }
    @discardableResult
    func confirmPendingRequestRemotely(allowAppAlways: Bool) -> Bool { false }
    @discardableResult
    func rejectPendingRequestRemotely() -> Bool { false }
}

/// Thread-safe by construction: the snapshot lives behind an NSLock, the
/// stream continuation yields from any thread, and the driver reference is
/// only read. The UI consumes `events` from its own task, so the class is
/// passed across isolation boundaries.
public final class SkyfallSession: @unchecked Sendable {
    /// The event stream the UI consumes.
    public let events: AsyncStream<SessionEvent>
    private let continuation: AsyncStream<SessionEvent>.Continuation

    private let lock = NSLock()
    private var snapshotValue = SessionSnapshot()
    private weak var driver: (any SessionDriver)?

    public init(driver: any SessionDriver) {
        var streamContinuation: AsyncStream<SessionEvent>.Continuation!
        events = AsyncStream(bufferingPolicy: .unbounded) { continuation in
            streamContinuation = continuation
        }
        continuation = streamContinuation
        self.driver = driver
        driver.session = self
    }

    deinit { continuation.finish() }

    /// Current value of every event so far.
    public var snapshot: SessionSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return snapshotValue
    }

    /// Fold an event into the snapshot and yield it to the stream. Safe from
    /// any thread (mic tap, cascade task, main).
    public func send(_ event: SessionEvent) {
        lock.lock()
        snapshotValue.apply(event)
        lock.unlock()
        continuation.yield(event)
    }

    // MARK: Driver operations

    /// Begin the driver (spawns its run loop / timeline).
    public func start() async {
        await driver?.start()
    }

    /// Cancel the in-flight request.
    public func cancelCurrentRequest() {
        guard snapshot.request != nil else {
            send(.replyStopRequested)
            return
        }
        driver?.cancelCurrentRequest()
    }

    /// Microphone on/off.
    public func setMicEnabled(_ enabled: Bool) {
        lock.lock()
        snapshotValue.micEnabled = enabled
        lock.unlock()
        driver?.setMicEnabled(enabled)
    }

    /// Confirm the pending proposed action (hardware only).
    @discardableResult
    public func confirmPendingRequest() -> Bool {
        driver?.confirmPendingRequest() ?? false
    }

    /// Voice confirmation: reversible actions only.
    @discardableResult
    public func confirmPendingRequestByVoice() -> Bool {
        driver?.confirmPendingRequestByVoice() ?? false
    }

    /// Yes or no to the question on the card.
    @discardableResult
    public func answerQuestion(yes: Bool) -> Bool {
        driver?.answerQuestion(yes: yes) ?? false
    }

    /// Stop immediately, releasing any held inputs (works during inference).
    public func globalStop() {
        driver?.globalStop()
    }

    /// Resume a paused live request (explicit action only).
    public func resumeLiveRequest() {
        driver?.resumeLiveRequest()
    }

    /// Undo the latest live action where possible.
    @discardableResult
    public func undoLastAction() -> Bool {
        driver?.undoLastAction() ?? false
    }

    /// What to do with an action once it is found.
    public func setActingPolicy(_ policy: ActingPolicy) {
        driver?.setActingPolicy(policy)
    }

    /// Answer the pending permission question.
    @discardableResult
    public func answerPermission(_ answer: PermissionAnswer) -> Bool {
        driver?.answerPermission(answer) ?? false
    }

    /// Approve the pending action or app permission via authenticated remote control.
    @discardableResult
    public func confirmPendingRequestRemotely(allowAppAlways: Bool = false) -> Bool {
        driver?.confirmPendingRequestRemotely(allowAppAlways: allowAppAlways) ?? false
    }

    /// Reject the pending action or app permission via authenticated remote control.
    @discardableResult
    public func rejectPendingRequestRemotely() -> Bool {
        driver?.rejectPendingRequestRemotely() ?? false
    }

    /// The active driver (nil only before the first send).
    public var currentDriver: (any SessionDriver)? { driver }
}