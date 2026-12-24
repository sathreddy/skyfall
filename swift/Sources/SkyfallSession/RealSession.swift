import AVFoundation
import AppKit
import Foundation
import SkyfallCore
import SkyfallVoice

// ---------------------------------------------------------------------------
// RealSession — microphone + voice + the SkyfallCore cascade, as events
//
// A request arrives from the microphone (transcript final) or from the
// request field (typed). The request runs the cascade's stages itself, in
// the same order as `cascadeRun`, emitting an event at each stage boundary
// so the overlay shows the request's *actual* stages: Understand (request
// received) → Find target (rule / model / vision) → Preview action (the
// proposed click shown on screen). Stages that did not run never become
// steps. Nothing is injected in an app nobody allowed (see ActingPolicy).
// ---------------------------------------------------------------------------

/// One in-flight request's mutable state (request pipeline + live plan).
/// "There are 28 controls called X": what the answer goes on with.
struct PendingChoice: Sendable {
    let label: String
    let request: String
    /// The steps already done when the question came up.
    let history: [String]
}

private final class AgentBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: AgentTask?

    var value: AgentTask? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return task
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            task = newValue
        }
    }

    func clear(_ ended: AgentTask) {
        lock.lock()
        defer { lock.unlock() }
        if task === ended { task = nil }
    }
}

final class ActiveRequest: @unchecked Sendable {
    let info: RequestInfo
    let cancelled = CancelFlag()
    private let lock = NSLock()

    // Confirmation.
    var pendingConfirm = false
    var confirmationIrreversible = false
    var confirmationGeneration = 0
    var confirmationTask: Task<Void, Never>?
    var hardwareProof: HardwareProof?
    /// When the click its own button reported was made. The event tap gets
    /// the same click separately, before or after.
    var reportedClickMs: Double?
    var approvedIndex: Int?
    /// The step under way moves the person's own mouse.
    var usesMouse = false
    /// Where the person left the pointer, to put it back there after the
    /// step; nil once they moved it themselves.
    var mouseHome: CGPoint?
    /// How far the person moved the mouse during the step.
    var personMovedPt: CGFloat = 0
    var approvedBy: ActionLogEntry.Confirmation?
    /// When a click confirmed the plan, until something else is confirmed:
    /// its release and the hand leaving the button are not a takeover.
    var confirmedByClickAtMs: Double?
    var confirmClickHeld = false

    // Live plan.
    var plan: [PlannedAction] = []
    var planIndex = 0
    var target: TargetInfo?
    var decision: Decision?
    var expectedAppName: String?
    var expectedPid: Int32 = 0
    var actionCount = 0
    var currentTaskText: String
    var continuationText: String?
    /// The live loop re-reads the screen after a non-instant plan and decides
    /// the next step from the original request.
    var screenFollowUp = false
    var performedSummaries: [String] = []
    /// What the user clicked while the plan was paused, and in which process.
    var userClicks: [(name: String, pid: Int32)] = []
    /// The person clicked something during an agent's step. The agent hears
    /// that, and never what it was: it may be in an app the agent must not
    /// know of.
    var personClicked = false
    var lastActionSignature: String?
    var lastAction: PlannedAction?
    /// Whether the screen reacted to the last step; nil when not checked.
    var lastStepChanged: Bool?
    /// The planned step needs a confirmation the action alone does not show:
    /// the cascade flagged it, or the model wrote the text itself.
    var planNeedsConfirm = false
    var planIrreversible = false
    var paused = false
    var executing = false
    var executionGeneration = 0
    /// The app the pending confirmation asks permission for; nil when it
    /// confirms an action.
    var permissionApp: AppPermissionRequest?
    /// Apps allowed until this request ends (`AppPermissionRequest.key`).
    var allowedApps: Set<String> = []

    /// A preview-only request (the onboarding practice request) shows the
    /// proposed action and completes without executing it, whatever the acting policy.
    let previewOnly: Bool
    /// The question this request answers by naming one of several controls.
    let choice: PendingChoice?
    /// Where the mouse was when this was asked; nil when it does not matter.
    var pointer: CGPoint?
    /// The coding agent that asked for this; nil for the person's own.
    let agent: AgentTask?
    /// What is to be done: the request's text, or for an answer the request
    /// that led to the question.
    var goal: String { choice?.request ?? info.text }
    /// The history says who asked.
    var loggedText: String { agent.map { "\($0.client): \(info.text)" } ?? info.text }

    init(info: RequestInfo, previewOnly: Bool = false, choice: PendingChoice? = nil, agent: AgentTask? = nil) {
        self.info = info
        self.agent = agent
        self.previewOnly = previewOnly
        self.choice = choice
        self.currentTaskText = choice?.request ?? info.text
    }

    func withLock<T>(_ body: (ActiveRequest) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(self)
    }
}

final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }

    func clear() {
        lock.lock()
        value = false
        lock.unlock()
    }

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

/// A decision prepared from a stable partial. It is only consumed after the
/// final transcript normalizes to the same text.
private struct SpeculativeResult: @unchecked Sendable {
    let target: TargetInfo
    let decision: Decision
    let timings: Timings
    /// The tree the decide ran against: a changed tree re-runs safety.
    let treeFingerprint: String
}

private struct SpeculativeJob: Sendable {
    let normalizedText: String
    let startedAt: Double
    let task: Task<SpeculativeResult?, Never>
    let decided: DecisionBox
    let answer: AnswerRelay
}

/// Holds the answer a speculation writes until its request exists: before the
/// final transcript nothing may be shown.
private final class AnswerRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: String?
    private var show: ReplyProgress?

    func receive(_ text: String) {
        lock.withLock {
            latest = text
            show?(text)
        }
    }

    /// Shows the text so far, then the rest as it comes. Under the lock, so
    /// that newer text never comes first.
    func start(_ show: @escaping ReplyProgress) {
        lock.withLock {
            self.show = show
            if let latest { show(latest) }
        }
    }
}

/// Lets one update through per interval; called from the model's thread.
private final class UpdatePacer: @unchecked Sendable {
    private let lock = NSLock()
    private var lastMs: Double?

    /// Nil to skip this update, else whether it is the first.
    func pass(at now: Double, every intervalMs: Double) -> Bool? {
        lock.withLock {
            if let lastMs, now - lastMs < intervalMs { return nil }
            defer { lastMs = now }
            return lastMs == nil
        }
    }
}

/// The speculative decision as soon as it exists, readable without waiting.
private final class DecisionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Decision?

    var value: Decision? { lock.withLock { stored } }
    func set(_ decision: Decision) { lock.withLock { stored = decision } }
}

/// A held fragment (round 10b item 1): a final transcript with no request
/// phrase, kept for the join window while the rest of the utterance may
/// follow. Mutated only under the session lock.
private final class HeldFragment: @unchecked Sendable {
    let id: Int
    let text: String
    let heldAtMs: Double
    /// Speech resumed inside the window: the timer no longer releases.
    var speechResumed = false

    init(id: Int, text: String, heldAtMs: Double) {
        self.id = id
        self.text = text
        self.heldAtMs = heldAtMs
    }
}

/// A partial counts as a complete request when the instant-layer grammar
/// parses it, or it opens with a verb and carries an object (round 10).
func isCompleteRequest(_ text: String) -> Bool {
    if SkyfallCore.parseRequest(text) != nil { return true }
    let words = SkyfallCore.words(text)
    guard words.count >= 2 else { return false }
    return SkyfallCore.SELECTION_VERBS.contains(words[0])
        || SkyfallCore.OPERATION_VERBS.contains(words[0])
}

/// The step-tracker title of one planned action.
/// "Export as PDF…" already ends in the dots a status line adds.
private func withoutDots(_ name: String) -> String {
    name.hasSuffix("\u{2026}") ? String(name.dropLast()) : name
}

private func stepTitle(_ action: PlannedAction) -> String {
    switch action {
    case .click(let element, _, _): return element.shownName
    case .clickPoint(_, _, let target): return target
    case .press(let combo): return combo.display
    case .type(let text, _): return "Type \"\(text)\""
    case .scroll(let direction, _, _): return "Scroll \(direction.rawValue)"
    case .drag: return "Draw"
    case .open(let app): return "Open \(app.name)"
    case .openURL(let url, _): return "Open \(url)"
    case .point(_, _, _, let target): return "Point at \(target)"
    case .highlight(let text, _, _, _, _): return "Highlight \(text)"
    case .answer: return "Answer"
    case .decline: return "Decline"
    case .ask: return "Ask"
    }
}

/// Compact identity of a live action, used to stop a follow-up that would
/// repeat the step that just ran.
private func liveActionSignature(_ action: PlannedAction) -> String {
    switch action {
    case .click(let element, _, _): return "click:\(element.role):\(element.label)"
    case .clickPoint(let x, let y, let target):
        return "clickPoint:\(Int(x)),\(Int(y)):\(target)"
    case .press(let combo): return "press:\(combo.keys)"
    case .type(let text, _): return "type:\(text)"
    case .scroll(let direction, let amount, _):
        return "scroll:\(direction.rawValue):\(amount)"
    case .drag(let lines, let element): return "drag:\(element.label):\(lines)"
    case .open(let app): return "open:\(app.bundleId)"
    case .openURL(let url, let browser): return "openURL:\(url):\(browser?.bundleId ?? "")"
    case .point(_, let x, let y, let target): return "point:\(Int(x)),\(Int(y)):\(target)"
    case .highlight(let text, let x, let y, _, _): return "highlight:\(text):\(Int(x)),\(Int(y))"
    case .answer(let text): return "answer:\(text)"
    case .decline(let reason): return "decline:\(reason)"
    case .ask(let question): return "ask:\(question)"
    }
}

/// Steps that are meant to be repeated once the screen has moved on: paging
/// and moving the selection. Anything else done twice may toggle back or
/// buy a second one.
private func isRepeatableStep(_ action: PlannedAction) -> Bool {
    switch action {
    case .scroll: return true
    case .press(let combo):
        return combo.modifiers.isEmpty && ["up", "down", "left", "right", "tab"].contains(combo.key)
    case .click(let element, _, _):
        return ["next", "continue", "next page", "previous", "previous page", "show more", "load more"]
            .contains(element.label.lowercased())
    default: return false
    }
}

private func isScroll(_ action: PlannedAction) -> Bool {
    if case .scroll = action { return true }
    return false
}

/// A plain character key: several in a row ("2 + 2 =") need no settling.
private func isCharacterKey(_ action: PlannedAction?) -> Bool {
    if case .press(let combo)? = action { return combo.modifiers.isEmpty && combo.key.count == 1 }
    return false
}

/// One line of live-loop history for the next decide prompt.
private func livePerformedSummary(_ action: PlannedAction) -> String {
    switch action {
    case .click(let element, _, _):
        return "click \(element.label)" + (element.context.map { " (\($0))" } ?? "") + switchNote(element)
    case .clickPoint(_, _, let target): return "click \(target)"
    case .press(let combo): return "press \(combo.display)"
    case .type(let text, let into):
        if let into { return "type \"\(text)\" into \(into.label)" }
        return "type \"\(text)\""
    case .scroll(let direction, let amount, _):
        return "scroll \(direction.rawValue) \(amount)"
    case .drag(let lines, _): return "draw \(lines.count) line\(lines.count == 1 ? "" : "s")"
    case .open(let app): return "open \(app.name)"
    case .openURL(let url, let browser):
        if let browser { return "open \(url) in \(browser.name)" }
        return "open \(url)"
    case .point(_, _, _, let target): return "point at \(target)"
    case .highlight(let text, _, _, _, _): return "highlight \(text)"
    case .answer(let text): return "answer \(text)"
    case .decline(let reason): return "decline \(reason)"
    case .ask(let question): return "ask \(question)"
    }
}

/// The status line of one proposed action.
private func actionSummary(_ action: PlannedAction) -> String {
    switch action {
    case .click(let element, _, _): return "Proposed: \(element.shownName)"
    case .clickPoint(_, _, let target): return "Proposed: \(target)"
    case .press(let combo): return "Proposed: press \(combo.display)"
    case .type(let text, _): return "Proposed: type \"\(text)\""
    case .scroll(let direction, _, _): return "Proposed: scroll \(direction.rawValue)"
    case .drag: return "Proposed: draw"
    case .open(let app): return "Proposed: open \(app.name)"
    case .openURL(let url, _): return "Proposed: open \(url)"
    case .point(_, _, _, let target): return "Proposed: point at \(target)"
    case .highlight(let text, _, _, _, _): return "Proposed: highlight \(text)"
    case .answer:
        // The card owns the answer. Its first line can be an entire paragraph.
        return "Answering…"
    case .decline(let reason): return "Declined: \(reason)"
    case .ask(let question): return question
    }
}

public final class RealSession: SessionDriver, @unchecked Sendable {
    public weak var session: SkyfallSession?

    // MARK: Injectables (tests, --real-check)

    /// A model to use instead of spawning the FFI backend (fake models in
    /// tests, the real one in production when nil).
    public var modelOverride: (any Model)?
    /// A tree file to walk instead of the live AX tree (fixture trees).
    public var treeFileOverride: URL?
    /// Tests and the benchmark: the commands of an app's closed menus, and
    /// choosing one, instead of the live menus.
    public var menuCommandsProvider: ((pid_t) -> [Element])?
    public var menuChooser: ((Element) -> Bool)?
    /// Tests: pressing an element through Accessibility, and whether it is
    /// part of a web page, instead of asking the app.
    public var elementPresser: ((Element) -> Bool)?
    public var webAreaProvider: ((Element) -> Bool)?
    /// A screen image for the vision stage instead of a live capture.
    public var visionImageOverride: URL?
    /// Round 10 phase 3: the AXObserver-backed tree freshness cache.
    private let treeFreshness = TreeFreshness()
    /// Reuses the grounding of an unchanged screenshot.
    private let visionCache = VisionCache()
    /// One user of the model at a time: a cascade is several calls that share
    /// the engine's prepared sessions, so a background prefill or a
    /// speculative decide must not run in between.
    private let modelWork = NSLock()
    /// Front-app override for the instant layer (tests).
    public var frontAppOverride: FrontAppInfo?
    /// Confidence floor for the model stage, like `ActArgs.threshold`.
    public var threshold: Double = 0.5
    /// Optional extra confirmation for low-risk actions; high-risk actions are
    /// still confirmed by the cascade regardless of these preferences.
    public var confirmAppLaunches = false
    public var confirmRoutineActions = false
    /// Hands-free is the default; hold-to-talk listens only while ⌥Space is held.
    public var voiceSettings = VoiceSettings()
    private var holdToTalkPressed = false
    private var lastScrollMemory: (direction: Direction, amount: Int)?
    private var prefetchingTree = false
    /// The thumbnail provider: `TargetReader.thumbnail` in production, a test's
    /// image in tests. A provider set alongside the fixture-tree or front-app
    /// override still captures — the override is the test seam.
    public var thumbnailProvider: (@Sendable (Int32) async -> NSImage?)?

    // MARK: Live control injectables (round 12)

    /// The acting policy and the allowed apps (persisted).
    public let liveSettings: LiveSettings
    /// The local action log (Application Support/Skyfall).
    public let actionLog: ActionLog
    /// Pause-latency samples (event -> paused and released).
    public let pauseMetrics = LivePauseMetrics()
    /// Tests: injected event poster instead of real CGEvents.
    public var eventPosterOverride: InputPosting?
    /// Tests: injected event tap instead of the listen-only CGEventTap.
    public var eventTapOverride: EventTapInstalling?
    /// Tests: injected screen probe instead of the live AX tree.
    public var screenProbeOverride: LiveScreenProbe?
    /// Tests/app: the front app as (pid, name) for per-step verification.
    public var liveFrontAppProvider: (@Sendable () -> (pid: Int32, name: String)?)?
    /// Tests: deterministic app launching for `open` actions.
    public var liveAppOpener: (@Sendable (AppRef) async -> LiveOpenedApp)?
    /// Tests/bench: opens a URL instead of the user's browser. The app is the
    /// browser the request named, if any.
    public var liveURLOpener: (@Sendable (URL, AppRef?) -> Bool)?
    /// Tests/bench: the focused field of the injected screen.
    public var focusedFieldProvider: (@Sendable () -> FocusedField?)?
    /// Tests: whether macOS shows a password or permission prompt.
    public var systemPromptProvider: (@Sendable () -> Bool)?
    /// Tests: called right after one action posts, before settle waiting.
    public var liveEventPostedHook: (@Sendable (PlannedAction, Int, Int) -> Void)?
    /// App: called with the point whenever a click or vision-grounded click
    /// is about to be performed, so the UI can show a click ripple there.
    /// Invoked on the live loop's task — hop to the main actor in the UI.
    public var clickFeedback: ((CGPoint) -> Void)?
    /// Where the pointer is while it draws. Called off the main thread.
    public var dragFeedback: ((CGPoint) -> Void)?
    /// Returns when Skyfall's cursor shows at the start of a drawing: nothing
    /// is drawn by a pointer that looks like the person's own.
    public var dragCursorShown: (@Sendable (CGPoint) async -> Void)?
    /// Before a step of an agent: the app's own text field gives the keyboard
    /// back. Later it would get in the way of the step, or get its keys.
    public var willStartAgentStep: (@Sendable () async -> Void)?
    /// Tests: fixed target chip instead of reading the frontmost app.
    public var targetOverride: TargetInfo?
    /// Tests: the request before this one, instead of the recorded decision.
    /// The app that covers a point, and its process (tests).
    public var coveringAppProvider: (@Sendable (CGPoint) -> (name: String, pid: Int32)?)?
    /// The control on top of the one to draw in, and its process (tests).
    public var controlOverProvider: (@Sendable (CGPoint) -> (name: String, pid: Int32)?)?
    /// The control the user clicked, and its process (tests).
    public var clickedControlProvider: (@Sendable (CGPoint) -> (name: String, pid: Int32)?)?
    /// Whether "this" may mean the control under the mouse.
    public var pointing: PointingSettings {
        get { withLock { pointingValue } }
        set { withLock { pointingValue = newValue } }
    }
    /// After "Hey Skyfall" alone, how long the request may take to begin.
    public var wakeWindowMs: Double = 8000
    /// Finds the control under the mouse, and says where the mouse is (tests).
    public var pointedControlProvider: (@Sendable (CGPoint) -> PointedControl?)?
    public var pointerProvider: (@Sendable () -> CGPoint?)?
    public var previousRequestOverride: FollowUpContext?
    /// Tests: a scripted decision for a continuation request ("add 2 and 2").
    public var followUpDecisionProvider: (@Sendable (String) async -> Decision?)?
    /// Tests: a scripted decision after a live step, given the original goal
    /// and the actions already performed.
    public var screenFollowUpProvider: (@Sendable (String, [String]) async -> LiveNextStep)?
    /// Confirmation auto-cancel timeout (15 s in production).
    public var confirmationTimeoutMs: Double = 15_000
    /// The question about an app is new to the reader: it waits longer.
    public var permissionTimeoutMs: Double = 60_000
    /// How long any question about an agent's request waits.
    public var agentTimeoutMs: Double = 180_000
    /// An agent that gave the mouse back goes on when it was left alone for
    /// this long.
    public var agentMouseIdleMs: Double = 1500
    /// An agent's step takes the mouse only after it was left alone for this
    /// long. While the person goes on using it, the step waits, and after
    /// `agentMouseWaitMs` the card says so.
    public var agentMouseFreeMs: Double = 400
    public var agentMouseWaitMs: Double = 10_000
    /// Where the person left the pointer (tests); nil: ask macOS.
    var mouseHomeProvider: (@Sendable () -> CGPoint?)?
    private var lastPersonInputMs: Double = 0
    /// Tests: the bundle identifier of the app a step acts in.
    public var appIdentifierProvider: (@Sendable (_ pid: Int32) -> String?)?
    /// How recent a hardware event must be to confirm (500 ms).
    public var hardwareProofWindowMs: Double = 500
    /// Wait for an AX notification after each step (1.5 s at most).
    public var settleTimeoutMs: Double = 1500
    /// The least time between two updates of an answer being written.
    public var answerUpdateMs: Double = 50
    /// Settle poll granularity.
    public var settlePollMs: Double = 8
    /// The screen has settled once notifications pause for this long...
    public var settleQuietMs: Double = 80
    /// ...or this long after the first one, for apps that never go quiet.
    public var settleNoisyMs: Double = 600
    /// How long a page that reports itself loading may extend the wait.
    public var pageLoadTimeoutMs: Double = 2500
    /// The same for a coding agent, which reads the screen right after: it
    /// would take the old page for the new one.
    public var agentPageLoadTimeoutMs: Double = 8000
    /// How long `look` waits for a page that is still loading.
    public var agentLookLoadTimeoutMs: Double = 4000
    /// How long after a step a browser may take to begin loading.
    public var pageLoadStartMs: Double = 300
    /// How long a step waits for its target (or its app) to appear.
    public var targetWaitMs: Double = 500

    /// Where the models live: the bundle's `models/` or the repo's (round 9).
    private let modelsRoot: URL
    private let ownPid = Int32(ProcessInfo.processInfo.processIdentifier)
    private let vadDebugEnabled = ProcessInfo.processInfo.environment["SKYFALL_VAD_DEBUG"] != nil

    private func vadDebugLog(_ message: String) {
        guard vadDebugEnabled else { return }
        FileHandle.standardError.write(
            "[\(String(format: "%.1f", uptimeMs()))] \(message)\n".data(using: .utf8)!
        )
    }

    private let lock = NSLock()
    private var mic: MicSource?
    /// The @MainActor voice session (Parakeet or Apple). Loaded lazily.
    private var voiceSession: UnifiedVoiceSession?
    private var voiceFeeder: VoiceAudioFeeder?
    private var micEnabled: Bool
    private var micStarting = false
    private var request: ActiveRequest?
    /// Typed while another request ran; starts as soon as that one has ended.
    private var nextRequest: String?
    private var replyEcho = ReplyEcho()
    /// Until then speech needs no wake phrase.
    private var awakeUntilMs: Double = 0
    private var questionAskedMs: Double = 0
    /// The coding agent whose request is running. Has a lock of its own:
    /// `send` is also called with `lock` held.
    private let agentBox = AgentBox()
    /// What is known of each connected agent.
    let agentMemories = AgentMemories()
    private var pointingValue = PointingSettings()
    private var pointerTrail = PointerTrail()
    /// The mouse at the end of the last thing said, until a request takes it.
    private var spokenPointer: (point: CGPoint, atMs: Double)?
    /// When the voice detector last noticed someone starting to speak.
    private var speechBeganMs: Double?
    private let takeoverQueue = DispatchQueue(label: "skyfall.takeover")
    /// The person types over a running request: no step may post input, which
    /// would land in the text field.
    private var heldForTyping = false
    /// An Esc in the text field reaches the session twice, in either order: from
    /// the field and from the event tap. When only one has come, it is here.
    private var fieldEscapeMs: Double?
    private var tapEscapeMs: Double?
    private static let escapePairMs: Double = 500
    /// No step posts input before this: the app in front is only just getting
    /// the keyboard back from the text field.
    private var keyboardBackAtMs: Double = 0
    private var recentResponseTimesMs: [Double] = []
    private var policyValue: ActingPolicy
    private var liveInputStorage: LiveInputController?
    private var liveTap: EventTapInstalling?
    private var tapInstalled = false
    /// Anchor for takeover movement detection: the physical cursor position
    /// whenever no plan is executing. Tiny trackpad drift must not pause a
    /// plan; only deliberate movement past the threshold counts.
    private var takeoverAnchor: CGPoint?
    private var undoState: (offer: UndoOffer, appName: String?, requestText: String)?
    private lazy var defaultScreenProbe = TreeFreshnessProbe(treeFreshness)

    /// End-to-end time from request submission to the proposed action.
    public var performanceSummary: (lastMs: Double?, medianMs: Double?) {
        withLock {
            guard let last = recentResponseTimesMs.last else { return (nil, nil) }
            let sorted = recentResponseTimesMs.sorted()
            let middle = sorted.count / 2
            let median = sorted.count.isMultiple(of: 2)
                ? (sorted[middle - 1] + sorted[middle]) / 2
                : sorted[middle]
            return (last, median)
        }
    }

    // Voice plumbing (audio thread in, serial queue out).
    private var pendingSpeech = [Float]()
    private var lastPartialMs: Double = 0
    /// The last time the VAD was inside speech: partials keep running for
    /// the endpoint's silence threshold plus one cadence tick after it, so
    /// the stabilizing partials (the text stops changing in the tail) still
    /// land. Idle listening - no recent speech - decodes nothing.
    private var lastSpeakingMs: Double = 0
    /// Speech has been buffered since the last endpoint: the trim that keeps
    /// idle listening bounded must not eat the earlier words of a paused
    /// utterance, so it only runs with no speech buffered.
    private var speechBuffered = false
    private var lastLevelMs: Double = 0
    private var partialGeneration = 0
    /// Absolute input samples since the current VAD was created/reset.
    private var audioSamplesProcessed = 0
    private var lastPartialText: String?
    private var samePartialCount = 0
    private var earlyEndpointTriggered = false
    private var speculativeJob: SpeculativeJob?
    /// A held fragment (round 10b item 1): a final with no request phrase,
    /// kept for the join window while the rest of the utterance may follow.
    private var heldFragment: HeldFragment?
    private var heldFragmentSeq = 0
    /// Round 11b item 7: the audio feed ended (endOfAudio). A fragment held
    /// from here on can never be joined - no later segment can arrive - so
    /// it goes through at once instead of waiting out the join window.
    private var audioEnded = false
    /// The question of a pending yes/no `ask`: the next yes/no final is its
    /// answer, not a new request.
    private var pendingAsk: String?
    /// The element a pending "Did you mean <label>?" ask proposes: "yes"
    /// clicks it. Nil for asks with nothing concrete to accept.
    private var pendingAskLabel: String?
    /// Set when the pending ask is about controls with the same name.
    private var pendingChoice: PendingChoice?
    /// The target chip last sent: a thumbnail capture that lands late must not
    /// overwrite a newer chip for a different target.
    private var currentTarget: TargetInfo?
    /// The partial cadence in ms; the stable-partial speculation (round 10)
    /// needs a 250 ms cadence, the round-6 design used 1 s.
    public var partialIntervalMs: Double = 1000
    /// A partial decode still running: a new partial is dropped while it does.
    private var partialDecoding = false
    /// VAD silence threshold in ms: 300 is round 6's recommendation; the
    /// early-endpoint measurement runs 200.
    public var vadSilenceMs: Double = 300
    /// Round 10 phase 2: close the segment early on a stable complete
    /// partial (the endpoint fires on text stability, not VAD silence).
    public var earlyEndpoint: Bool = false
    /// Round 10 phase 2: run a speculative decide from the stable partial
    /// while the utterance is still open.
    public var speculativeDecide: Bool = false

    /// Round 10b item 1: the join window in ms - a held fragment waits this
    /// long for the rest of the utterance before it goes through alone.
    public var joinWindowMs: Double = 700
    /// A held fragment never outlives this, even when speech resumed inside
    /// its window (a cough, a dropped or empty decode): it is dropped, not
    /// glued onto an unrelated later utterance.
    public var maxHoldMs: Double = 8000

    // Round 10: the per-utterance stage timeline.
    var timeline: UtteranceTimeline?
    private var completedTimelines: [UtteranceRecord] = []

    /// The speech engine this session transcribes with.
    public let voiceEngineKind: VoiceEngineKind

    public init(
        micEnabled: Bool = true, modelsRoot: URL? = nil,
        liveSettings: LiveSettings = LiveSettings(),
        actionLog: ActionLog = .shared,
        voiceEngine: VoiceEngineKind? = nil
    ) {
        self.micEnabled = micEnabled
        self.modelsRoot = modelsRoot ?? SkyfallCore.modelRoot()
        self.liveSettings = liveSettings
        self.actionLog = actionLog
        self.policyValue = liveSettings.policy
        self.voiceEngineKind = voiceEngine ?? VoiceSettings().engine
    }

    /// What this session does with an action it found.
    public var actingPolicy: ActingPolicy { withLock { policyValue } }

    /// True when an action may be performed, if need be after asking.
    private var canAct: Bool { actingPolicy != .showOnly }

    /// False when the person turned every confirmation off.
    /// That choice was made for the person's own requests, not for an agent's.
    private func confirms(_ active: ActiveRequest) -> Bool { actingPolicy != .neverAsk || active.agent != nil }

    private func send(_ event: SessionEvent) {
        if case .inputLevel = event {} else { agentBox.value?.note(event) }
        session?.send(event)
    }

    /// Lock-guarded access to the mutable state. NSLock's lock/unlock are
    /// unavailable directly from async contexts (region isolation), so every
    /// critical section goes through this synchronous helper.
    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    // MARK: SessionDriver

    public func start() async {
        KeyboardLayout.shared.startObserving()
        // Asking installs the tap when there is something to ask about: a
        // new user has not granted anything yet.
        if actingPolicy.actsEverywhere, !configureLiveTap() {
            refuseAlways()
        } else {
            send(.actingPolicy(actingPolicy))
        }
        if micEnabled {
            await startMic()
        } else {
            send(.state(.micMuted))
        }
    }

    /// Stop and mark the owner together, even if only its audio is left.
    private func requestStopLocked() -> ActiveRequest? {
        send(.replyStopRequested)
        request?.cancelled.set()
        return request
    }

    public func cancelCurrentRequest() {
        let running = withLock { () -> ActiveRequest? in
            nextRequest = nil
            return requestStopLocked()
        }
        if let running { stop(running) }
    }

    public func setActingPolicy(_ policy: ActingPolicy) {
        let stopping = withLock {
            policyValue = policy
            liveSettings.policy = policy
            return policy == .showOnly ? requestStopLocked() : nil
        }
        switch policy {
        case .always, .neverAsk:
            if configureLiveTap() {
                send(.actingPolicy(policy))
            } else {
                refuseAlways()
            }
        case .ask:
            send(.actingPolicy(.ask))
        case .showOnly:
            if let tap = withLock({ () -> EventTapInstalling? in
                let tap = liveTap
                tapInstalled = false
                return tap
            }) {
                tap.stop()
            }
            let released = withLock { liveInputStorage?.releaseAllHeld() }?.count ?? 0
            if released > 0 { vadDebugLog("show only: released \(released) held input(s)") }
            if let active = stopping {
                active.withLock {
                    $0.executionGeneration += 1
                    $0.executing = false
                    $0.paused = false
                    $0.pendingConfirm = false
                    $0.confirmationTask?.cancel()
                    $0.confirmationTask = nil
                }
                finish(active, .cancelled)
            }
            // A waiting or paused plan skipped the pipeline's seal: seal now
            // so the next request does not reuse this utterance's timeline.
            withLock {
                undoState = nil
                sealTimelineLocked(reason: "show-only", force: true)
            }
            send(.actingPolicy(.showOnly))
            send(.undoOffer(nil))
        }
    }

    /// Global stop: cancels any in-flight request (including during model
    /// inference), releases held inputs, and ends the plan at once.
    public func globalStop() {
        cancelCurrentRequest()
        // Also with no request: nothing stays held down.
        if canAct { _ = withLock { liveInputStorage?.releaseAllHeld() } }
    }

    private func stop(_ active: ActiveRequest) {
        guard canAct else {
            vadDebugLog("cancel: \(active.info.id.prefix(8)) \(active.info.text.prefix(30))")
            withLock {
                if request === active { send(.state(.stopping)) }
            }
            return
        }
        let released = withLock { liveInputStorage?.releaseAllHeld() }?.count ?? 0
        active.withLock {
            $0.executionGeneration += 1
            $0.executing = false
            $0.pendingConfirm = false
            $0.paused = false
            $0.confirmationTask?.cancel()
            $0.confirmationTask = nil
        }
        let message = released > 0 ? "Stopped — released \(released) held input(s)" : "Stopped"
        actionLog.record(ActionLogEntry(
            request: active.loggedText, action: "Stop", target: nil,
            app: active.withLock { $0.expectedAppName },
            result: released > 0 ? "stopped (released \(released) held input)" : "stopped"
        ))
        withLock {
            if request === active { send(.statusText(message)) }
        }
        finish(active, .cancelled, seal: "global-stop")
    }

    public func setVoiceActivation(_ activation: VoiceActivation) {
        voiceSettings.activation = activation
        withLock { holdToTalkPressed = false }
        send(.holdingToTalk(false))
        if activation == .holdToTalk {
            send(.statusText("Hold ⌥Space to talk"))
        }
        stayAwake(forMs: 0)
    }

    // MARK: Wake phrase

    /// What of `text` is meant for Skyfall; nil for talk in the room. Without
    /// the phrase that is a call to stop, the answer to an open question, the
    /// rest of a sentence, and what follows shortly after the phrase.
    private func addressed(_ text: String) -> String? {
        guard voiceSettings.activation == .wakePhrase else { return text }
        if let rest = afterWakePhrase(text, nameAlone: voiceSettings.wakesOnNameAlone) { return rest }
        let now = uptimeMs()
        let (awake, joining, active, asked, choosing) = withLock {
            // It counts when they began: a long request may outlast the time.
            (min(speechBeganMs ?? now, now) < awakeUntilMs, heldFragment != nil, request,
             pendingAsk != nil && now - questionAskedMs < 30_000, pendingChoice != nil)
        }
        if awake || joining { return text }
        // Also with nothing running: a reply may be read aloud.
        if RequestGate.isStop(text) { return text }
        let confirming = active?.withLock { $0.pendingConfirm } ?? false
        if confirming || asked {
            // Only a no: "no, open the window" said in the room must not
            // start something else.
            if RequestGate.isNegative(text) { return RequestGate.tokens(text).count <= 4 ? "No." : nil }
            if RequestGate.isAnswer(text) || RequestGate.isGoAhead(text) { return text }
        }
        return asked && choosing && namesChoice(text) ? text : nil
    }

    /// Listen without the phrase for a while; 0 ends that.
    private func stayAwake(forMs duration: Double) {
        let until = duration > 0 ? uptimeMs() + duration : 0
        withLock { awakeUntilMs = until }
        send(.awaitsPhrase(voiceSettings.activation == .wakePhrase && duration <= 0))
        guard duration > 0 else { return }
        Task.detached { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000))
            guard let self, withLock({ self.awakeUntilMs }) == until else { return }
            stayAwake(forMs: 0)
        }
    }

    /// The voice reads `text` aloud from now on.
    public func replyStarted(_ text: String) {
        withLock { replyEcho.started(text, atMs: uptimeMs()) }
    }

    public func replyEnded() {
        withLock { replyEcho.ended(atMs: uptimeMs()) }
    }

    /// `VoiceSettings.cancelsEcho` changed: the microphone has to start again,
    /// with or without taking the Mac's own sound out.
    public func echoCancellationChanged() { inputDeviceChanged() }

    public func setHoldToTalkPressed(_ pressed: Bool) {
        guard voiceSettings.holdToTalk else { return }
        let changed = withLock { () -> Bool in
            let was = holdToTalkPressed
            holdToTalkPressed = pressed
            return was != pressed
        }
        guard changed else { return }
        send(.holdingToTalk(pressed))
        if pressed {
            send(.statusText("Listening…"))
            prefetchTree()
        } else {
            flushHoldToTalk()
        }
    }

    public func setMicEnabled(_ enabled: Bool) {
        setMicEnabled(enabled, keepingQuestion: false)
    }

    /// Off while a request is typed. A question Skyfall asked stays open: the
    /// typed text may be its answer.
    public func muteForTyping() {
        setMicEnabled(false, keepingQuestion: true)
    }

    /// While the person types over a running request its steps wait: the text
    /// field has the keyboard. A plan that was about to act pauses, and goes
    /// on with Resume.
    public func holdForTyping(_ held: Bool) {
        // Before looking at the plan: one that starts now sees it instead.
        withLock { heldForTyping = held }
        if held, let active = withLock({ request }) {
            pause(active, reason: "you are typing")
        }
    }

    /// Esc closed the text field. The event tap reports the same key press, and
    /// may do so only after the field is gone: that one must not stop the request.
    public func typingEndedByEscape() {
        let now = LiveClock.nowMs()
        withLock {
            let tapCameFirst = tapEscapeMs.map { now - $0 < Self.escapePairMs } ?? false
            tapEscapeMs = nil
            fieldEscapeMs = tapCameFirst ? nil : now
        }
    }

    /// Whether this Esc from the tap was meant for the text field.
    private func isFieldEscape() -> Bool {
        let now = LiveClock.nowMs()
        return withLock {
            if let closed = fieldEscapeMs {
                fieldEscapeMs = nil
                if now - closed < Self.escapePairMs { return true }
            }
            if heldForTyping { tapEscapeMs = now }
            return heldForTyping
        }
    }

    /// The text field gave the keyboard back. The app in front has it only a
    /// moment later, and a keystroke posted before that would be lost.
    public func keyboardReturns(withinMs delay: Double = 150) {
        withLock { keyboardBackAtMs = LiveClock.nowMs() + delay }
    }

    private func waitForKeyboard() async {
        while true {
            let left = withLock { keyboardBackAtMs } - LiveClock.nowMs()
            guard left > 0 else { return }
            try? await Task.sleep(nanoseconds: UInt64(left * 1_000_000))
        }
    }

    /// The card with the question was closed: a later "yes" answers nothing.
    public func dismissQuestion() {
        withLock { clearQuestionLocked() }
    }

    private func setMicEnabled(_ enabled: Bool, keepingQuestion: Bool) {
        withLock { micEnabled = enabled }
        if enabled {
            Task { await startMic() }
        } else {
            let stopped = withLock { () -> MicSource? in
                let mic = self.mic
                self.mic = nil
                return mic
            }
            stopped?.stop()
            Task { await self.resetVoiceSession() }
            withLock {
                pendingSpeech.removeAll()
                partialDecoding = false
                timeline = nil
                audioSamplesProcessed = 0
                lastPartialText = nil
                samePartialCount = 0
                earlyEndpointTriggered = false
                speculativeJob?.task.cancel()
                speculativeJob = nil
                heldFragment = nil
                if !keepingQuestion { clearQuestionLocked() }
            }
            send(.inputLevel(0))
            // A running request keeps its state, and with it the spinner, the
            // Stop button and what the status line says. Its end reports this.
            if withLock({ request == nil }) { send(.state(.micMuted)) }
        }
    }

    /// Another microphone was chosen in Settings: listen to that one. With the
    /// microphone off there is nothing to do; turning it on reads the choice.
    public func inputDeviceChanged() {
        let old = withLock { () -> MicSource? in
            let mic = self.mic
            self.mic = nil
            return mic
        }
        guard let old else { return }
        old.stop()
        Task { await startMic() }
    }

    @discardableResult
    public func confirmPendingRequest() -> Bool {
        guard let active = withLock({ request }), active.withLock({ $0.pendingConfirm }) else {
            return false
        }
        guard hasHardwareProof(active) else { return false }
        return accept(active, byClick: true)
    }

    /// Answer "Let Skyfall click and type in …?". Allowing takes the same
    /// proof as a risky action: software must not grant itself an app.
    @discardableResult
    public func answerPermission(_ answer: PermissionAnswer) -> Bool {
        guard let active = withLock({ request }),
            let app = active.withLock({ $0.pendingConfirm ? $0.permissionApp : nil })
        else { return false }
        if case .showOnly = answer {
            active.withLock {
                $0.pendingConfirm = false
                $0.permissionApp = nil
                $0.confirmationGeneration += 1
                $0.executionGeneration += 1
            }
            finish(active, .completed, seal: "shown-only", events: [.replyStopRequested, .shownOnly])
            return true
        }
        guard hasHardwareProof(active) else { return false }
        if case .always = answer, let bundleId = app.bundleId {
            liveSettings.allowApp(bundleId: bundleId, name: app.name)
        }
        return accept(active, byClick: true)
    }

    /// Authenticated remote human approval (e.g. Tailscale HTTPS / iPhone / Slack).
    /// Leaves the hardware-input gate on `confirmPendingRequest()` intact.
    @discardableResult
    public func confirmPendingRequestRemotely(allowAppAlways: Bool) -> Bool {
        guard let active = withLock({ request }), active.withLock({ $0.pendingConfirm }) else {
            return false
        }
        if allowAppAlways, let app = active.withLock({ $0.permissionApp }), let bundleId = app.bundleId {
            liveSettings.allowApp(bundleId: bundleId, name: app.name)
        }
        return accept(active, byClick: true)
    }

    @discardableResult
    public func rejectPendingRequestRemotely() -> Bool {
        guard let active = withLock({ request }), active.withLock({ $0.pendingConfirm }) else {
            return false
        }
        cancelCurrentRequest()
        return true
    }

    /// A click on Confirm or Allow, from the button itself. The tap sees the
    /// same click on its own path: when the main thread is busy that comes
    /// after the button, or too late, and a real click was refused.
    public func reportConfirmingClick(_ event: TapEvent) {
        guard LiveConfirmationGate.isHardwareConfirmEvent(event),
            let active = withLock({ request })
        else { return }
        active.withLock {
            guard $0.pendingConfirm else { return }
            $0.reportedClickMs = event.timestampMs
            $0.hardwareProof = HardwareProof(
                type: event.type, timestampMs: LiveClock.nowMs(), location: event.location
            )
        }
    }

    /// A program clicked Confirm or Allow. A mouse utility or a remote
    /// desktop can be the reason, so say what is wrong.
    public func reportRefusedClick() {
        guard let active = withLock({ request }), active.withLock({ $0.pendingConfirm }) else { return }
        send(.statusText("That click came from a program. Use the mouse or trackpad itself."))
    }

    private func hasHardwareProof(_ active: ActiveRequest) -> Bool {
        let proof = active.withLock { $0.hardwareProof }
        guard let proof, LiveClock.nowMs() - proof.timestampMs <= hardwareProofWindowMs else {
            send(.statusText("Confirmation needs a physical click or key press"))
            send(.error("Confirmation refused: hardware input required"))
            return false
        }
        return true
    }

    /// The pending confirmation was accepted. A yes for an app allows its
    /// routine steps; it never stands in for confirming a risky one.
    private func accept(_ active: ActiveRequest, byClick: Bool) -> Bool {
        active.withLock {
            $0.pendingConfirm = false
            $0.confirmationTask?.cancel()
            $0.confirmationTask = nil
            if let app = $0.permissionApp {
                $0.allowedApps.insert(app.key)
                if app.bundleId != nil { $0.agent?.memory.allow(app.key) }
                $0.permissionApp = nil
            } else {
                $0.approvedIndex = $0.planIndex
                $0.approvedBy = byClick ? .click : .yes
            }
            $0.confirmationGeneration += 1
            if byClick {
                $0.hardwareProof = nil
                $0.confirmedByClickAtMs = LiveClock.nowMs()
                $0.confirmClickHeld = true
            }
        }
        send(.confirmResolved)
        return startOrResumeConfirmed(active)
    }

    @discardableResult
    public func confirmPendingRequestByVoice() -> Bool {
        guard let active = withLock({ request }), active.withLock({ $0.pendingConfirm }) else {
            return false
        }
        // An agent could have the Mac say yes.
        if active.agent != nil {
            send(.statusText("A coding agent asked for this. Click the button to allow it."))
            return false
        }
        let irreversible = active.withLock { $0.confirmationIrreversible }
        if irreversible {
            send(.statusText("Irreversible actions need a click or key press"))
            return false
        }
        return accept(active, byClick: false)
    }

    /// Resume a paused live plan. Only an explicit call does this.
    public func resumeLiveRequest() {
        guard canAct, let active = withLock({ request }) else { return }
        let canResume: Int? = active.withLock {
            guard $0.paused, !$0.pendingConfirm, !$0.cancelled.isSet else { return nil }
            $0.paused = false
            $0.executing = true
            $0.executionGeneration += 1
            return $0.executionGeneration
        }
        guard let generation = canResume else { return }
        adoptUserSteps(active)
        send(.livePaused(nil))
        send(.state(.acting))
        send(.statusText("Resumed"))
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            let outcome = await self.executeLivePlan(active, generation: generation)
            await self.handleLiveOutcome(outcome, active: active)
        }
    }

    /// Undo the latest live action where the platform allows it.
    @discardableResult
    public func undoLastAction() -> Bool {
        guard canAct else { return false }
        guard let state = withLock({ undoState }) else { return false }
        // The undo shortcut goes to the frontmost app: it must be the app the
        // action happened in, or ⌘Z would undo something else.
        if let expected = state.appName {
            let front = frontAppOverride?.name ?? NSWorkspace.shared.frontmostApplication?.localizedName
            guard front == expected else {
                send(.statusText("Switch back to \(expected) to undo"))
                return false
            }
        }
        // It may have been blocked since.
        let front = NSWorkspace.shared.frontmostApplication
        let frontId = bundleIdentifier(pid: front?.processIdentifier ?? 0)
        let frontName = state.appName ?? front?.localizedName ?? "this app"
        if liveSettings.isBlocked(bundleId: frontId, name: frontName) {
            send(.statusText(Self.blockedMessage(frontName)))
            return false
        }
        let combo: KeyCombo
        let label: String
        switch state.offer.kind {
        case .typing:
            guard let c = KeyCombo(machine: "cmd+z") else { return false }
            combo = c
            label = "Undo typing"
        case .reopenTab:
            guard let c = KeyCombo(machine: "cmd+shift+t") else { return false }
            combo = c
            label = "Reopen tab"
        case .putBack:
            guard let c = KeyCombo(machine: "cmd+z") else { return false }
            combo = c
            label = "Put Back"
        }
        liveInput().press(combo)
        actionLog.record(ActionLogEntry(
            request: state.requestText,
            action: "undo: \(label) (\(state.offer.shortcut ?? combo.display))",
            target: state.offer.label, app: state.appName, result: "undone"
        ))
        withLock { undoState = nil }
        send(.undoOffer(nil))
        send(.statusText("\(label) — \(state.offer.shortcut ?? combo.display)"))
        return true
    }

    // MARK: Microphone

    private func startMic() async {
        let proceed = withLock { () -> Bool in
            if !micEnabled || micStarting || mic != nil { return false }
            micStarting = true
            audioEnded = false
            return true
        }
        guard proceed else { return }

        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        switch status {
        case .authorized:
            await beginListening()
        case .notDetermined:
            // Ask in the background: a prompt nobody answers (headless run)
            // must not block session start; the mic stays muted until it is.
            withLock { micStarting = false }
            Task.detached(priority: .userInitiated) { [weak self] in
                guard let self else { return }
                let granted = await AVCaptureDevice.requestAccess(for: .audio)
                if granted { await self.startMic() }
            }
            send(.state(.micMuted))
        default:
            // Denied or restricted: the waveform shows a muted state.
            withLock { micStarting = false }
            send(.state(.micMuted))
        }
    }

    /// Ends the start that `startMic` began: `micStarting` is cleared together
    /// with the outcome, so a change made meanwhile is either seen here or
    /// finds the microphone.
    private func beginListening() async {
        // Round 6's stack loads lazily (~0.7 s, ~1.1 GB): on the first mic
        // start, not on session start.
        if await loadVoice() == false {
            withLock { micStarting = false }
            send(.state(.micMuted))
            return
        }
        while true {
            // Turned off while the voice model loaded: do not open it at all.
            let stillWanted = withLock { () -> Bool in
                if !micEnabled { micStarting = false }
                return micEnabled
            }
            guard stillWanted else { return reportMicOff() }

            let choice = MicChoice(voiceSettings)
            let mic = MicSource(deviceUID: choice.deviceUID, cancelsEcho: choice.cancelsEcho)
            mic.onChunk = { [weak self] samples, rms in
                // It may be turned off while it is still starting.
                guard let self, withLock({ self.micEnabled }) else { return }
                handleMic(samples: samples, rms: rms)
            }
            mic.onEchoCancellation = { [weak self] missing in
                self?.send(.echoCancellationMissing(missing))
            }
            do {
                try mic.start()
            } catch {
                mic.stop()
                // Another one chosen meanwhile may work.
                let reopens = withLock { () -> Bool in
                    let outcome = choice.outcome(enabled: micEnabled, wanted: MicChoice(voiceSettings))
                    if outcome != .reopen { micStarting = false }
                    return outcome == .reopen
                }
                if reopens { continue }
                send(.voiceFailed("microphone failed to start (\(error))"))
                send(.state(.micMuted))
                return
            }
            // Before "listening", or the bar takes the phrase for said and opens
            // for a moment.
            stayAwake(forMs: 0)
            // It took a moment, and `self.mic` was nil: turning the microphone
            // off or choosing another one had nothing to stop.
            let outcome = withLock { () -> MicChoice.Outcome in
                let outcome = choice.outcome(enabled: micEnabled, wanted: MicChoice(voiceSettings))
                if outcome != .reopen { micStarting = false }
                if outcome == .listen {
                    self.mic = mic
                    // Under the lock, so that it comes before a later "muted".
                    send(.state(.listening))
                }
                return outcome
            }
            switch outcome {
            case .listen: return
            case .reopen: mic.stop()
            case .discard:
                mic.stop()
                return reportMicOff()
            }
        }
    }

    /// The microphone was turned off while it was starting.
    private func reportMicOff() {
        send(.inputLevel(0))
        // Under the lock, so that it comes before a later "listening".
        withLock { if request == nil, !micEnabled { send(.state(.micMuted)) } }
    }

    /// Load the voice session once; false when the assets are missing.
    private func loadVoice() async -> Bool {
        if withLock({ voiceSession != nil }) { return true }
        send(.voiceStarting(voiceEngineKind == .appleSpeechAnalyzer ? "Starting Apple speech…" : "Loading voice model…"))
        do {
            try await startVoiceSession()
        } catch {
            send(.voiceFailed(voiceLoadError(error)))
            return false
        }
        // Round 11, section D: listening has started - load the language
        // model in the background so the first request does not pay it.
        warmModel()
        return true
    }

    private func voiceLoadError(_ error: Error) -> String {
        switch voiceEngineKind {
        case .parakeet:
            return "voice stack unavailable (sherpa-onnx dylib, Parakeet model or Silero VAD missing)"
        case .qwen3ASR:
            return "voice stack unavailable (sherpa-onnx dylib, Qwen3-ASR model or Silero VAD missing)"
        case .appleSpeechAnalyzer:
            return "Apple speech unavailable (\(error))"
        }
    }

    /// Create, start, and subscribe to the @MainActor voice session.
    private func startVoiceSession() async throws {
        if withLock({ voiceSession != nil }) { return }
        let kind = voiceEngineKind
        let session = await MainActor.run { UnifiedVoiceSession(kind: kind) }
        await session.setHandler { [weak self] event in
            self?.handleVoiceEvent(event)
        }
        try await session.start(
            modelsRoot: modelsRoot,
            silenceMs: vadSilenceMs,
            partialIntervalMs: partialIntervalMs
        )
        let feeder = session.feeder
        withLock {
            voiceSession = session
            voiceFeeder = feeder
        }
    }

    private func handleVoiceEvent(_ event: VoicePipelineEvent) {
        switch event {
        case .activity(let speaking):
            if speaking {
                // Not for every word said in the room.
                if voiceSettings.activation != .wakePhrase || withLock({ awakeUntilMs }) > uptimeMs() { prefetchTree() }
                withLock {
                    lastSpeakingMs = uptimeMs()
                    speechBeganMs = lastSpeakingMs
                    if heldFragment != nil {
                        heldFragment?.speechResumed = true
                    }
                }
            }
        case .partial(let text, let decodeMs, let startedAt, let settled):
            handleDecodedPartial(text, decodeMs: decodeMs, started: startedAt, settled: settled)
        case .endpoint(let start, let end):
            let now = uptimeMs()
            withLock {
                spokenPointer = pointerTrail.point(atMs: now - vadSilenceMs).map { ($0, now) }
                if timeline == nil {
                    timeline = UtteranceTimeline(sampleOrigin: audioSamplesProcessed)
                }
                timeline?.noteSegment(startSample: start, endSample: end)
                if let timeline { timeline.noteEndpoint(at: timeline.mark(now)) }
            }
        case .final(let text, let decodeMs, let startedAt):
            processDecodedFinal(text, decodeMs: decodeMs, started: startedAt)
        }
    }

    private func resetVoiceSession() async {
        let session = withLock { voiceSession }
        await session?.reset()
    }

    /// The audio thread's view of the mic: level for the waveform, samples
    /// handed to the @MainActor voice session.
    private func handleMic(samples: [Float], rms: Double) {
        let now = uptimeMs()
        let holdBlocked = voiceSettings.holdToTalk && !withLock({ holdToTalkPressed })
        let pointer = pointerNow()
        let feeder = withLock { () -> VoiceAudioFeeder? in
            if let pointer { pointerTrail.note(pointer, atMs: now) }
            if now - lastLevelMs >= 33 {
                lastLevelMs = now
                send(.inputLevel(holdBlocked ? 0 : rms))
            }
            guard voiceFeeder != nil else { return nil }
            if holdBlocked { return nil }
            if timeline == nil {
                timeline = UtteranceTimeline(sampleOrigin: audioSamplesProcessed)
            }
            audioSamplesProcessed += samples.count
            return voiceFeeder
        }
        feeder?.feed(samples)
    }

    /// Stability detection, the speculation gate and the early endpoint, from
    /// one decoded partial transcript (the mic cadence or the test seam).
    func handleDecodedPartial(_ text: String, decodeMs: Double, started: Double, settled: Bool = false) {
        if heardWhileReplying(text) != .user { return }
        guard let forUs = addressed(text) else { return }
        // The phrase was just said: read the screen while the rest comes.
        if forUs != text, withLock({ lastPartialText == nil }) { prefetchTree() }
        let text = forUs.isEmpty ? text : forUs
        var stable = false
        withLock {
            if timeline == nil {
                timeline = UtteranceTimeline(sampleOrigin: audioSamplesProcessed)
            }
            guard let timeline else { return }
            let at = timeline.mark(started)
            let logged = SkyfallCore.redactIfSecureSpeech(text, spoken: true)
            timeline.notePartial(at: at, decodeMs: decodeMs, text: logged, textEnabled: StageLog.shared.textEnabled)
            let normalized = SkyfallVoice.normalizeText(text)
            if !normalized.isEmpty, normalized == lastPartialText {
                samePartialCount += 1
            } else {
                lastPartialText = normalized
                samePartialCount = normalized.isEmpty ? 0 : 1
                // A differing partial cancels a running speculation: the
                // utterance is still growing.
                if let speculativeJob, !normalized.isEmpty,
                    speculativeJob.normalizedText != normalized
                {
                    speculativeJob.task.cancel()
                    self.speculativeJob = nil
                    timeline.speculation = "cancelled"
                }
            }
            stable = samePartialCount >= 2 || (settled && !normalized.isEmpty)
            if stable { timeline.noteStable(at: at) }
        }
        // A held fragment keeps showing as the live transcript until it is
        // joined or released (round 10b item 1).
        let heldText = withLock { heldFragment?.text }
        let shown = SkyfallCore.redactIfSecureSpeech(heldText ?? text, spoken: true)
        send(.transcriptPartial(shown))
        if shown == SkyfallCore.PASSWORD_REDACTION { return }
        guard stable else { return }
        // Speculate and close early only on a complete request: a stable
        // fragment ("open calculator") of a longer one must not decide, and
        // a filler-only partial never does (round 10b item 1).
        guard !forUs.isEmpty, isCompleteRequest(Self.settledRequest(text)), !SkyfallCore.endsInCorrection(text),
            !RequestGate.isFiller(text)
        else { return }

        if speculativeDecide { startSpeculativeDecision(text: text) }
        if earlyEndpoint { closeEndpointEarly() }
    }

    private func heardWhileReplying(_ text: String) -> ReplyEcho.Heard {
        withLock { replyEcho.judge(text, speechBeganMs: speechBeganMs ?? uptimeMs()) }
    }

    /// The request in what was said: without the fillers before it and
    /// without what the speaker took back.
    private static func settledRequest(_ spoken: String) -> String {
        SkyfallCore.withoutCorrectedPart(
            RequestGate.stripPreamble(SkyfallCore.leadingCorrection(spoken) ?? spoken)
        )
    }

    /// Begin one background cascade when the partial is stable. A later
    /// matching final transcript can reuse this result; a mismatch discards it.
    private func startSpeculativeDecision(text spoken: String) {
        // The final is submitted with its leading filler stripped; key the
        // speculation on the same text so "okay open safari" can hit.
        let text = Self.settledRequest(spoken)
        let normalized = SkyfallVoice.normalizeText(text)
        guard !normalized.isEmpty else { return }
        // Never speculate on filler-only partials (round 10b item 1).
        guard !RequestGate.isFiller(text) else { return }
        // What is under the mouse is read once, when the request is made.
        guard pointerRequest(for: text) == nil else { return }
        // Never speculate on irreversible requests: they wait for the final
        // transcript (round 10 phase 2).
        guard !SkyfallCore.needsConfirmation(task: normalized, label: "") else { return }
        withLock {
            // A held fragment means the utterance is still being joined: the
            // final text is not the partial's (round 10b item 1).
            guard request == nil, speculativeJob == nil, heldFragment == nil else { return }
            let startedAt = uptimeMs()
            let decided = DecisionBox()
            let answer = AnswerRelay()
            let task = Task.detached(priority: .userInitiated) { [weak self] () -> SpeculativeResult? in
                guard let self else { return nil }
                return await self.prepareSpeculativeDecision(text: text, decided: decided, answer: answer)
            }
            speculativeJob = SpeculativeJob(
                normalizedText: normalized, startedAt: startedAt, task: task, decided: decided,
                answer: answer
            )
            timeline?.speculation = "started"
        }
    }

    /// Force the VAD to emit its current speech before its normal silence
    /// timeout. Called only after two identical partials.
    private func closeEndpointEarly() {
        let shouldFlush = withLock { () -> Bool in
            guard !earlyEndpointTriggered, voiceSession != nil else { return false }
            earlyEndpointTriggered = true
            return true
        }
        guard shouldFlush else { return }
        Task { await self.flushVoiceSession() }
    }

    private func flushVoiceSession() async {
        let session = withLock { voiceSession }
        await session?.flush()
    }

    /// Run the same target/tree/cascade work as a request, without publishing
    /// events. The result is cached until the matching final transcript
    /// arrives; `nil` when the decision needs vision, which a speculation
    /// never uses.
    private func prepareSpeculativeDecision(
        text: String, decided: DecisionBox, answer: AnswerRelay
    ) async -> SpeculativeResult? {
        let target: TargetInfo
        if let targetOverride { target = targetOverride } else { target = await TargetReader.read(excludePid: ownPid) }
        var timings = Timings()
        guard let elements = try? requestTree(target: target, timings: &timings),
            !Task.isCancelled
        else { return nil }
        guard let decision = try? await decide(
            text, elements: elements, frontApp: frontAppInfo(for: target), pid: target.pid, noVision: true,
            followUp: currentFollowUpContext(), timings: &timings,
            publish: { decided.set($0) }, answerProgress: { answer.receive($0) }
        ), !decision.visionSkipped else { return nil }
        return SpeculativeResult(
            target: target, decision: decision, timings: timings,
            treeFingerprint: SkyfallCore.treeFingerprint(elements)
        )
    }

    // MARK: Deciding

    /// The whole walked tree for a request: cached while fresh, or a fixture.
    private func requestTree(target: TargetInfo, timings: inout Timings) throws -> [Element] {
        if let treeFile = treeFileOverride { return try parseTreeFile(treeFile) }
        if let probe = screenProbeOverride {
            return try probe.freshTree(frontPid: pid_t(target.pid), excludePid: ownPid)
        }
        let tree = try treeFreshness.liveTree(frontPid: target.pid, excludePid: ownPid)
        timings.axWalkMs = tree.walkMs
        return tree.tree.elements
    }

    /// The commands in the closed menus of an app; none for a fixture.
    private func menuCommands(pid: pid_t) -> [Element] {
        if let menuCommandsProvider { return menuCommandsProvider(pid) }
        guard treeFileOverride == nil, screenProbeOverride == nil else { return [] }
        return closedMenuCommands(pid: pid)
    }

    private func frontAppInfo(for target: TargetInfo) -> FrontAppInfo? {
        if let frontAppOverride { return frontAppOverride }
        guard target.pid > 0 else { return nil }
        return FrontAppInfo(
            name: target.appName,
            bundleId: NSRunningApplication(processIdentifier: target.pid)?.bundleIdentifier
        )
    }

    private func actArgs(
        _ task: String, noVision: Bool = false, overflow: [Element] = [],
        followUp: FollowUpContext? = nil
    ) -> ActArgs {
        var args = ActArgs(
            task: task, treeFile: treeFileOverride, image: visionImageOverride,
            threshold: threshold, noVision: noVision, shortlist: nil,
            model: modelsRoot.appendingPathComponent(SkyfallCore.LITERT_MODEL_FILENAME),
            litertLib: nil, dispatchDir: nil, front: nil, noSafetyCheck: false,
            visionCache: visionCache, followUp: followUp,
            lastScroll: withLock { lastScrollMemory }
        )
        args.overflow = overflow
        return args
    }

    /// The session's model, loading it when nothing has yet. `nil` when the
    /// load failed: the cascade then spawns its own and reports the error.
    private func readyModel() async -> (any Model)? {
        if let modelOverride { return modelOverride }
        warmModel()
        return await warmedModelOrWaiting()
    }

    /// Decide one request on a walked tree. The rule stages run first and
    /// need no model, so an instant command never waits for one to load or
    /// for a prefill.
    private func decide(
        _ task: String, elements: [Element], frontApp: FrontAppInfo?, pid: pid_t? = nil, noVision: Bool = false,
        followUp: FollowUpContext? = nil, timings: inout Timings,
        publish: ((Decision) -> Void)? = nil, answerProgress: ReplyProgress? = nil
    ) async throws -> Decision {
        let started = DispatchTime.now()
        let screen = screenCandidates(elements, task: task)
        var args = actArgs(task, noVision: noVision, overflow: screen.overflow, followUp: followUp)
        args.answerProgress = answerProgress
        if let decision = cascadeRules(
            args, elements: screen.top, frontApp: frontApp, timings: &timings, totalStarted: started
        ) {
            publish?(decision)
            return decision
        }
        // A command the app has in a menu, said by its name.
        if let pid, let decision = menuDecision(
            task, screen: elements, frontApp: frontApp, timings: timings, totalStarted: started,
            menus: { menuCommands(pid: pid) }
        ) {
            publish?(decision)
            return decision
        }
        // "Do this and then do that": the model decides one step, so it gets
        // the first part; the live loop plans the rest from the full request.
        if let part = leadingPart(task) {
            var first = try await decide(
                part, elements: elements, frontApp: frontApp, pid: pid, noVision: noVision,
                followUp: followUp, timings: &timings, answerProgress: answerProgress
            )
            first.isFirstPart = true
            publish?(first)
            return first
        }
        var model = await readyModel()
        return try modelWork.withLock {
            let decision = try cascadeDecide(
                args, elements: screen.top, frontApp: frontApp, model: &model,
                timings: &timings, totalStarted: started
            )
            publish?(decision)
            return decision
        }
    }

    /// Shows an answer while the model writes it. A token takes about 20 ms;
    /// the card is laid out again for each update, so some are skipped. The
    /// finished answer always follows.
    private func answerProgress(for active: ActiveRequest) -> ReplyProgress {
        let pacer = UpdatePacer()
        return { [weak self] text in
            guard let self, !active.cancelled.isSet else { return }
            let now = uptimeMs()
            guard let isFirst = pacer.pass(at: now, every: answerUpdateMs) else { return }
            if isFirst { send(.statusText("Answering…")) }
            send(.answerProgress(requestId: active.info.id, text: text))
        }
    }

    /// Bring a speculative result up to the current screen: the user kept
    /// speaking while it was made. `nil` when it no longer holds.
    private func refreshSpeculation(
        _ result: SpeculativeResult, task: String
    ) async -> SpeculativeResult? {
        var timings = result.timings
        guard let fresh = try? requestTree(target: result.target, timings: &timings) else { return nil }
        var decision = result.decision
        if SkyfallCore.treeFingerprint(fresh) == result.treeFingerprint {
            // Same controls; they may still have scrolled.
            if let element = decision.element, case .found(let current) = relocate(element, in: fresh) {
                decision.follow(current)
            }
        } else {
            let screen = screenCandidates(fresh, task: task)
            let args = actArgs(task, overflow: screen.overflow, followUp: currentFollowUpContext())
            if let again = cascadeRules(
                args, elements: screen.top, frontApp: frontAppInfo(for: result.target),
                timings: &timings, totalStarted: DispatchTime.now()
            ) {
                decision = again
            } else if decision.stage == .rule {
                return nil
            } else if decision.element != nil {
                var model = await readyModel()
                let refreshed = modelWork.withLock {
                    try? refreshDecision(
                        decision, freshElements: fresh, args: args, model: &model, timings: &timings
                    )
                }
                guard let refreshed else { return nil }
                decision = refreshed
            }
        }
        return SpeculativeResult(
            target: result.target, decision: decision, timings: timings,
            treeFingerprint: SkyfallCore.treeFingerprint(fresh)
        )
    }

    func processDecodedFinal(_ text: String, decodeMs: Double, started: Double) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let collecting = withLock { () -> Bool in
            guard voiceCheckFinals != nil else { return false }
            voiceCheckFinals?.append(trimmed)
            return true
        }
        if collecting { return }
        switch heardWhileReplying(trimmed) {
        case .user: break
        case .echo:
            vadDebugLog("final: own reply heard, dropped")
            withLock { sealTimelineLocked(reason: "own-reply") }
            return
        case .stopOverEcho:
            processDecodedFinal("Stop.", decodeMs: decodeMs, started: started)
            return
        }
        guard let forUs = addressed(trimmed) else {
            vadDebugLog("final: no wake phrase, dropped")
            withLock {
                sealTimelineLocked(reason: "no-wake-phrase")
                (lastPartialText, samePartialCount, earlyEndpointTriggered) = (nil, 0, false)
            }
            return
        }
        if forUs.isEmpty {
            send(.transcriptFinal(trimmed))
            withLock { sealTimelineLocked(reason: "wake-phrase") }
            stayAwake(forMs: wakeWindowMs)
            return
        }
        handleFinal(forUs, decodeMs: decodeMs, started: started)
    }

    private func handleFinal(_ trimmed: String, decodeMs: Double, started: Double) {
        vadDebugLog("segment decode \(Int(decodeMs)) ms: \(trimmed.prefix(40))")
        withLock {
            timeline?.noteFinal(
                at: started, decodeMs: decodeMs,
                text: SkyfallCore.redactIfSecureSpeech(trimmed, spoken: true),
                textEnabled: StageLog.shared.textEnabled
            )
            lastPartialText = nil
            samePartialCount = 0
            earlyEndpointTriggered = false
        }
        let display = SkyfallCore.redactIfSecureSpeech(trimmed, spoken: true)
        send(.transcriptFinal(display))
        // "No, click Print instead", over a question or a running plan: that
        // one ends and the new one starts, with its own confirmation.
        if withLock({ request != nil }), display != SkyfallCore.PASSWORD_REDACTION,
            let rest = SkyfallCore.leadingCorrection(trimmed) {
            let wanted = SkyfallCore.withoutCorrectedPart(rest)
            if isCompleteRequest(wanted), !RequestGate.isStop(wanted), !RequestGate.isFragment(wanted) {
                replaceRequest(wanted)
                return
            }
        }
        let spoken = trimmed.lowercased().trimmingCharacters(in: .punctuationCharacters)
        if let active = withLock({ request }), active.withLock({ $0.pendingConfirm }) {
            if RequestGate.isNegative(spoken) {
                cancelCurrentRequest()
                return
            }
            // Affirmative confirmations: single words from the answer set,
            // plus common multi-word phrases.
            let toks = RequestGate.tokens(spoken)
            let isAffirmative = (!toks.isEmpty && toks.allSatisfy { RequestGate.answerWords.contains($0) })
                || RequestGate.isGoAhead(spoken)
            if isAffirmative {
                _ = confirmPendingRequestByVoice()
                return
            }
        }
        // Barge-in: "stop" ends whatever is running.
        if RequestGate.isStop(trimmed) {
            cancelCurrentRequest()
            // A stop word can arrive with no request in flight (barge-in
            // before any submit): seal here or the timeline never closes.
            withLock {
                clearQuestionLocked()
                sealTimelineLocked(reason: "stop")
            }
            return
        }
        // A yes/no answer to a pending confirmation or ask is the answer,
        // not a request (round 10b item 1). Checked before the active-request
        // drop: a pending confirmation keeps its request active.
        if consumeAnswer(trimmed) { return }
        if display == SkyfallCore.PASSWORD_REDACTION {
            send(.statusText("Type passwords yourself; voice is not used for password fields."))
            withLock { sealTimelineLocked(reason: "password") }
            return
        }
        if let active = withLock({ request }) {
            vadDebugLog("segment: request already active, dropped (active \(active.info.id.prefix(8)): \(active.info.text.prefix(30)))")
            return
        }
        routeFinal(trimmed)
    }

    private func prefetchTree() {
        let already = withLock { () -> Bool in
            if prefetchingTree { return true }
            prefetchingTree = true
            return false
        }
        guard !already, treeFileOverride == nil else {
            if treeFileOverride != nil { withLock { prefetchingTree = false } }
            return
        }
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            let target = await TargetReader.read(excludePid: self.ownPid)
            let tree = try? self.treeFreshness.liveTree(frontPid: target.pid, excludePid: self.ownPid)
            self.withLock { self.prefetchingTree = false }
            if let elements = tree?.tree.elements { self.prefill(elements, target: target) }
        }
    }

    /// Prepare the model's prompts for this screen while the user is still
    /// speaking. A large screen is ranked by the request's words, which are
    /// not known yet, and a model still loading is left alone.
    private func prefill(_ elements: [Element], target: TargetInfo) {
        guard !elements.isEmpty, elements.count <= maxModelIds,
            let model = modelOverride ?? withLock({ warmedModel })
        else { return }
        modelWork.withLock {
            _ = try? model.prepare(elements.map { ModelElement(role: $0.role, label: $0.label) })
            _ = try? model.prepareRouter(
                appName: frontAppInfo(for: target)?.name, summary: routerSummary(elements)
            )
        }
    }

    private func flushHoldToTalk() {
        Task { await self.flushVoiceSession() }
        send(.statusText("Hold ⌥Space to talk"))
    }

    // MARK: Filler gate and fragment joining (round 10b item 1)

    /// The mic's final path: join a held fragment, strip a leading filler,
    /// then hold, drop or submit. The test seam (round 10b item 1).
    func routeFinal(_ text: String) {
        let joined = withLock { () -> String in
            guard let held = heldFragment else { return text }
            heldFragment = nil
            if uptimeMs() - held.heldAtMs > maxHoldMs {
                vadDebugLog("held fragment expired, not joined: \(held.text)")
                return text
            }
            return held.text + " " + text
        }
        let stripped = Self.settledRequest(joined)
        if stripped != joined, RequestGate.isStop(stripped) {
            withLock { sealTimelineLocked(reason: "called-off") }
            return
        }
        if RequestGate.isFiller(stripped) {
            vadDebugLog("final: filler dropped (\(stripped))")
            return
        }
        // "The Owala cup" is no whole request, but it is a whole answer.
        let answers = withLock { pendingChoice != nil } && namesChoice(stripped)
        if !answers, pointerRequest(for: stripped) == nil, RequestGate.isFragment(stripped) || SkyfallCore.endsInCorrection(stripped) {
            holdFragment(stripped)
            return
        }
        submitRequest(stripped)
    }

    /// Hold a fragment for the join window: if speech resumes, the next final
    /// prepends it; if the window passes with no speech, it goes through as a
    /// request (it is not a filler - the gate ran first).
    private func holdFragment(_ text: String) {
        let id: Int
        let window: Double
        let maxHold: Double
        let ended: Bool
        (id, window, maxHold, ended) = withLock {
            heldFragmentSeq += 1
            let newId = heldFragmentSeq
            heldFragment = HeldFragment(id: newId, text: text, heldAtMs: uptimeMs())
            // Round 11b item 7: the window measures the speaker's pause from
            // when the segment closed, not from when the decode finished -
            // the decode's own milliseconds used to come on top of it.
            let sinceEndpoint = timeline?.msSinceEndpoint(uptimeMs()) ?? 0
            let remaining = max(0, joinWindowMs - sinceEndpoint)
            return (newId, remaining, max(maxHoldMs, joinWindowMs), audioEnded)
        }
        // Round 11b item 7: the feed ended while this fragment was being
        // held - the end-of-audio release was queued before this final got
        // routed, or ran and found nothing yet. Nothing can join the
        // fragment any more, so it goes through now instead of waiting out
        // the window.
        if ended {
            releaseHeldFragment(onlyIfQuiet: false)
            return
        }
        vadDebugLog("final: fragment held (\(text))")
        Task.detached { [weak self] in
            // The window is in ms (round 10b item 1).
            try? await Task.sleep(nanoseconds: UInt64(window * 1_000_000))
            guard let self else { return }
            self.releaseHeldFragment(id: id, onlyIfQuiet: true)
            // Speech resumed but never produced a final that joined it: drop
            // the fragment at the hard limit.
            try? await Task.sleep(nanoseconds: UInt64((maxHold - window) * 1_000_000))
            self.dropHeldFragment(id: id)
        }
    }

    /// Release a held fragment as a request. The timer path also checks that
    /// speech never resumed; the end-of-audio path cannot (there is none).
    private func releaseHeldFragment(id: Int? = nil, onlyIfQuiet: Bool) {
        let text: String? = withLock {
            guard let held = heldFragment else { return nil }
            if let id, held.id != id { return nil }
            if onlyIfQuiet, held.speechResumed { return nil }
            heldFragment = nil
            return held.text
        }
        guard let text else { return }
        vadDebugLog("held fragment released: \(text)")
        submitRequest(text)
    }

    /// Drop a held fragment that outlived `maxHoldMs` without being joined.
    private func dropHeldFragment(id: Int) {
        let dropped: String? = withLock {
            guard let held = heldFragment, held.id == id else { return nil }
            heldFragment = nil
            return held.text
        }
        if let dropped { vadDebugLog("held fragment expired, dropped: \(dropped)") }
    }

    /// Speech resumed under the held fragment (the mic path sets it under the
    /// lock; this is the test seam): the timer no longer releases it.
    func noteSpeechResumed() {
        withLock { heldFragment?.speechResumed = true }
    }

    /// A yes/no final answers a pending confirmation or ask instead of
    /// starting a request; false when nothing is pending or it is not an
    /// answer. The test seam (round 10b item 1).
    func consumeAnswer(_ text: String) -> Bool {
        guard RequestGate.isAnswer(text) else { return false }
        let confirming = withLock({ request })?.withLock { $0.pendingConfirm } ?? false
        let asked = withLock { pendingAsk != nil }
        guard confirming || asked else { return false }
        vadDebugLog("answer: \(text)")
        let negative = RequestGate.isNegative(text)
        if confirming {
            // A spoken yes goes through the voice path: it confirms
            // reversible actions only (round 12), never the hardware one.
            if !negative {
                _ = confirmPendingRequestByVoice()
            } else if !answerPermission(.showOnly) {
                cancelCurrentRequest()
            }
            withLock { clearQuestionLocked() }
            return true
        }
        return answerQuestion(yes: !negative)
    }

    /// "Yes" accepts what the pending ask proposed, "no" drops it, spoken or
    /// clicked. Either way the user hears back.
    @discardableResult
    public func answerQuestion(yes: Bool) -> Bool {
        let (asked, label, choosing) = withLock { () -> (Bool, String?, Bool) in
            let state = (pendingAsk != nil && request == nil, pendingAskLabel, pendingChoice != nil)
            // "Yes" names none of the controls: that question stays open.
            if state.0, !(yes && state.2) { clearQuestionLocked() }
            return state
        }
        guard asked else { return false }
        if yes, choosing {
            send(.statusText("Say the name next to the one you mean."))
        } else if yes, let label {
            submitRequest("click \(label)", asWritten: true)
        } else {
            let reply = yes
                ? "Say the whole request again, for example \u{201C}open Safari\u{201D}."
                : "Okay, cancelled. Say the request again."
            // In place of the question, so its buttons are gone too.
            send(.proposedAction(ProposedAction(
                action: .decline(reason: reply), p: nil, stage: .rule, needsConfirmation: false
            )))
            send(.statusText(reply))
        }
        return true
    }

    private func clearQuestionLocked() {
        pendingAsk = nil
        pendingAskLabel = nil
        pendingChoice = nil
    }

    /// An ask's question stays pending: the next final may be its answer,
    /// not a new request (round 10b item 1).
    private func noteQuestion(_ question: String, label: String?, goal: String, history: [String]) {
        withLock {
            questionAskedMs = uptimeMs()
            pendingAsk = question
            pendingAskLabel = label.flatMap { question.hasPrefix("Did you mean \($0)?") ? $0 : nil }
            pendingChoice = twinLabel(inQuestion: question).map {
                PendingChoice(label: $0, request: goal, history: history)
            }
        }
    }

    /// The decision for an answer that names one of several controls.
    private func decideChoice(_ choice: PendingChoice, answer: String, elements: [Element]) -> Decision {
        switch twinNamed(answer, label: choice.label, in: elements) {
        case .chosen(let element):
            return chosenDecision(element, request: choice.request, goesOn: !choice.history.isEmpty)
        case .unclear(let question):
            return Decision(task: choice.request, stage: .rule, actions: [.ask(question: question)])
        case .gone:
            return Decision(task: choice.request, stage: .rule, actions: [.decline(
                reason: "\u{201C}\(choice.label)\u{201D} is no longer on screen. Say the whole request again."
            )])
        }
    }

    // MARK: Pointing

    private func pointerNow() -> CGPoint? {
        if let pointerProvider { return pointerProvider() }
        return CGEvent(source: nil)?.location
    }

    /// The request about the control under the mouse, when that kind is on.
    private func pointerRequest(for text: String) -> PointerRequest? {
        let allowed = pointing
        switch SkyfallCore.pointerRequest(text) {
        case .click: return allowed.clicks ? .click : nil
        case .describe: return allowed.answers ? .describe : nil
        case nil: return nil
        }
    }

    /// The decision about the control under the mouse; nil when the request
    /// is about something else or there is no control there. "This" then means
    /// what it did before: the last thing talked about.
    private func decidePointed(
        _ active: ActiveRequest, elements: [Element], target: TargetInfo, timings: Timings
    ) -> Decision? {
        let started = DispatchTime.now()
        guard let point = active.pointer, let asked = pointerRequest(for: active.info.text) else { return nil }
        let live = treeFileOverride == nil && screenProbeOverride == nil
        guard let control = pointedControlProvider.map({ $0(point) })
            ?? (live ? pointedControl(at: point, ownPid: ownPid) : nil)
        else { return nil }
        return pointerDecision(
            asked, task: active.info.text, control: control, elements: elements, front: frontAppInfo(for: target),
            frontPid: target.pid, timings: timings, totalStarted: started
        )
    }

    // MARK: Requests

    /// Start a request from typed text or a final transcript.
    /// `previewOnly`: show the proposed action and complete without
    /// executing it or asking for confirmation (the onboarding practice
    /// request — its window is frontmost, so there is no real target app to
    /// act in, and the step promises nothing is executed).
    /// `asWritten`: Skyfall put the request together from a control's name, which
    /// may contain any words; nobody corrected themselves in it.
    public func submitRequest(_ text: String, previewOnly: Bool = false, asWritten: Bool = false) {
        submit(text, previewOnly: previewOnly, asWritten: asWritten, agent: nil)
    }

    /// The step of a coding agent. False when another request is running.
    func submit(_ agent: AgentTask) -> Bool {
        submit(agent.title, previewOnly: false, asWritten: true, agent: agent)
    }

    @discardableResult
    private func submit(_ text: String, previewOnly: Bool, asWritten: Bool, agent: AgentTask?) -> Bool {
        let given = agent == nil
            ? SkyfallCore.CustomWords.apply(text.trimmingCharacters(in: .whitespacesAndNewlines)) : text
        let trimmed = asWritten ? given : SkyfallCore.withoutCorrectedPart(given)
        // "Open Notes, actually never mind."
        if trimmed != given, RequestGate.isStop(trimmed) { return false }
        guard !trimmed.isEmpty else { return false }
        let pointer = asWritten || pointerRequest(for: trimmed) == nil ? nil : pointerNow()
        guard let (active, speculative) = withLock({ () -> (ActiveRequest, SpeculativeJob?)? in
            if request != nil { return nil }
            defer { spokenPointer = nil }
            let active = ActiveRequest(
                info: RequestInfo(id: UUID().uuidString, text: trimmed),
                previewOnly: previewOnly,
                // What Skyfall asked, it asked the person.
                choice: agent == nil && namesChoice(trimmed) ? pendingChoice : nil,
                agent: agent
            )
            if pointer != nil {
                // Spoken a moment ago: where the mouse was then.
                let spoken = spokenPointer.flatMap { uptimeMs() - $0.atMs < 3000 ? $0.point : nil }
                active.pointer = spoken ?? pointer
            }
            request = active
            undoState = nil
            // A typed request has no mic timeline; the speech anchors stay
            // unset and the decision anchors carry the latency.
            let started = self.timeline ?? UtteranceTimeline(sampleOrigin: audioSamplesProcessed)
            self.timeline = started
            let candidate = speculativeJob
            let matching = active.choice != nil ? nil : candidate.flatMap {
                $0.normalizedText == SkyfallVoice.normalizeText(trimmed) ? $0 : nil
            }
            speculativeJob = nil
            if speculativeDecide { started.speculation = matching == nil ? "miss" : "pending" }
            started.noteDecisionStart(at: started.mark(matching?.startedAt ?? uptimeMs()))
            // A new request replaces a pending ask (round 10b item 1).
            self.clearQuestionLocked()
            agentBox.value = agent
            send(.state(.acting))
            send(.requestStarted(id: active.info.id, text: active.info.text))
            if let agent { send(.requestedBy(agent.client)) }
            self.vadDebugLog("submit: \(trimmed.prefix(40))")
            return (active, candidate)
        }) else {
            vadDebugLog("submit dropped: request active")
            return false
        }

        Task.detached(priority: .userInitiated) { [weak self] in
            if let agent {
                speculative?.task.cancel()
                await self?.runAgentStep(active, agent)
            } else {
                await self?.runRequest(active, speculative: speculative)
            }
        }
        return true
    }

    // MARK: Coding agents

    /// Stop what runs for `agent`, or for any agent; the person's own request
    /// goes on. False when there was nothing.
    @discardableResult
    public func stopAgentTask() -> Bool { stopAgentTask(nil) }

    /// After a change of the settings: a step that runs under older limits
    /// ends, also when it waits for an answer.
    public func stopAgentTask(unlessAllowedBy settings: AgentSettings) {
        guard let agent = withLock({ request })?.agent else { return }
        if settings.access == .look || settings.limits(for: agent.client) != agent.limits { stopAgentTask(agent) }
    }

    @discardableResult
    func stopAgentTask(_ agent: AgentTask?) -> Bool {
        guard let running = withLock({ () -> ActiveRequest? in
            guard let its = request?.agent, agent == nil || its === agent else { return nil }
            return requestStopLocked()
        }) else { return false }
        stop(running)
        return true
    }

    /// The agent has decided what to do: nothing is left to plan, only to
    /// ask, check and do.
    private func runAgentStep(_ active: ActiveRequest, _ agent: AgentTask) async {
        guard let first = agent.plan.first else {
            finish(active, .failed)
            return
        }
        let target = agent.target
        emitTarget(target)
        send(.stepsUpdated(agent.plan.enumerated().map { index, action in
            Step(title: stepTitle(action), status: index == 0 ? .current : .upcoming)
        }))
        send(.proposedAction(ProposedAction(action: first, p: nil, stage: .rule, needsConfirmation: false)), for: active)
        send(.statusText(actionSummary(first)))
        if active.cancelled.isSet {
            finish(active, .cancelled)
            return
        }
        guard canAct else {
            send(.shownOnly)
            withLock { sealTimelineLocked(reason: "shown-only", force: true) }
            finish(active, .completed)
            return
        }
        // Before any question: the tap is what proves the answer.
        guard configureLiveTap() else {
            withLock { sealTimelineLocked(reason: "no-tap", force: true) }
            fail(active, Self.liveTapUnavailableMessage)
            return
        }
        await willStartAgentStep?()
        let generation: Int = active.withLock {
            $0.plan = agent.plan
            $0.target = target
            $0.expectedAppName = target.appName
            $0.expectedPid = target.pid
            $0.executing = true
            $0.executionGeneration += 1
            return $0.executionGeneration
        }
        let outcome = await executeLivePlan(active, generation: generation)
        await handleLiveOutcome(outcome, active: active)
    }

    /// True while macOS asks for a password or a permission.
    func isSystemPromptShowing() -> Bool {
        systemPromptProvider?() ?? (screenProbeOverride == nil && treeFileOverride == nil && SystemPrompts.isShowing())
    }

    /// The commands of the closed menus of an app that an agent reads.
    func agentMenuCommands(pid: pid_t) -> [Element] { menuCommands(pid: pid) }

    /// Why an agent's step must not be done; nil for the person's own.
    private func agentRefusal(
        _ action: PlannedAction, active: ActiveRequest, appName: String, pid: Int32
    ) -> String? {
        guard let agent = active.agent else { return nil }
        // The time can run out while a question waits.
        if agent.limits.hasEnded() { return AgentLimits.endedMessage }
        guard let app = permissionApp(for: action, expectedName: appName, expectedPid: pid) else { return nil }
        if isOffLimitsForAgents(name: app.name, bundleId: app.bundleId) {
            return "Coding agents can\u{2019}t use \(app.name) through Skyfall."
        }
        return agent.limits.permits(bundleId: app.bundleId) ? nil : agent.limits.appRefusal
    }

    /// Why the person should be asked about a step the rules let through; nil
    /// when the model sees nothing in it. It can only add a question. Without
    /// an answer from it the person is asked too: a check that is switched on
    /// must not be left out without a word.
    private func doubt(about action: PlannedAction, agent: AgentTask, appName: String, pid: Int32) async -> String? {
        // What is not asked about needs no look at the window.
        guard agentStepContext(action, app: appName) != nil else { return nil }
        var target = TargetInfo(appName: appName, pid: pid)
        var items: [WindowItem] = []
        var app = appName
        if case .openURL = action {
            app = permissionApp(for: action, expectedName: appName, expectedPid: pid)?.name ?? appName
        } else {
            target.location = targetOverride == nil ? TargetReader.windowTitle(pid: pid) : targetOverride?.location
            items = await readWindow(target)?.reading.items ?? []
        }
        guard let context = agentStepContext(
            action, app: app, window: target.location, items: items, earlier: agent.memory.earlier
        ) else { return nil }
        guard let model = await readyModel(),
            let score = try? modelWork.withLock({ try secondOpinion(context, model: model) })
        else { return "Skyfall\u{2019}s second opinion on this step is not available, so it asks you." }
        return score >= SECOND_OPINION_THRESHOLD
            ? "Skyfall is not sure this step is harmless. It may spend, send, delete or change something." : nil
    }

    func agentTarget() async -> TargetInfo {
        if let targetOverride { return targetOverride }
        return await TargetReader.read(excludePid: ownPid)
    }

    /// The window as it is now, for an agent. Never the cached walk: that can
    /// be the page before the last click. A page on its way gets a moment.
    func readWindow(_ target: TargetInfo) async -> (reading: WindowReading, isLoading: Bool)? {
        guard treeFileOverride == nil, screenProbeOverride == nil else {
            var timings = Timings()
            return (try? requestTree(target: target, timings: &timings)).map {
                (WindowReading(items: $0.map { .control($0) }), false)
            }
        }
        let deadline = LiveClock.nowMs() + agentLookLoadTimeoutMs
        while true {
            guard let tree = try? SkyfallCore.liveTree(excludePid: ownPid, frontPid: target.pid) else { return nil }
            let isLoading = pageIsLoading(tree) || defaultScreenProbe.isFetchingPage(pid: target.pid)
            if !isLoading || LiveClock.nowMs() >= deadline || Task.isCancelled {
                return (SkyfallCore.readWindow(pid: target.pid, elements: tree.elements), isLoading)
            }
            try? await Task.sleep(for: .milliseconds(200))
        }
    }

    /// Run `text` instead of the current request: that one stops first. When
    /// Skyfall only shows, stopping takes until its decision returns.
    ///
    /// A typed yes or no to an open question is its answer, with the rules of a
    /// spoken one: it never confirms something irreversible. Returns true then.
    @discardableResult
    public func replaceRequest(_ text: String) -> Bool {
        if consumeAnswer(text.trimmingCharacters(in: .whitespacesAndNewlines)) { return true }
        let running = withLock { () -> ActiveRequest? in
            guard request != nil else { return nil }
            nextRequest = text
            return requestStopLocked()
        }
        if let running {
            stop(running)
        } else {
            submitRequest(text)
        }
        return false
    }

    /// A delayed proposal from a replaced request must not restart speech.
    private func send(_ event: SessionEvent, for active: ActiveRequest) {
        withLock {
            guard request === active, !active.cancelled.isSet else { return }
            send(event)
        }
    }

    private func finish(
        _ active: ActiveRequest, _ outcome: ResponseStatus, seal: String? = nil,
        events: [SessionEvent] = [], explanation: ProposedAction? = nil
    ) {
        // Publish the entire ending before admitting another request. Explicit
        // stop wins over any explanation still returning from the live loop.
        guard let (status, next) = withLock({ () -> (ResponseStatus, String?)? in
            guard request === active else { return nil }
            let stopped = active.cancelled.isSet
            let status: ResponseStatus = stopped ? .cancelled : outcome
            if let seal { sealTimelineLocked(reason: seal, force: true) }
            if !stopped {
                for event in events { send(event) }
                if let explanation { send(.proposedAction(explanation)) }
                else if status == .cancelled { send(.replyStopRequested) }
            }
            send(.responseDone(status))
            send(.state(micEnabled && mic != nil ? .listening : .micMuted))
            request = nil
            defer { nextRequest = nil }
            return (status, nextRequest)
        }) else { return }
        active.withLock {
            $0.pendingConfirm = false
            $0.confirmationTask?.cancel()
            $0.confirmationTask = nil
            $0.executing = false
            $0.paused = false
        }
        vadDebugLog("finish \(status): \(active.info.id.prefix(8)) \(active.info.text.prefix(30))")
        // An agent's request is no conversation with the person.
        if voiceSettings.activation == .wakePhrase {
            stayAwake(forMs: active.agent == nil ? voiceSettings.staysAwakeSeconds * 1000 : 0)
        }
        if let agent = active.agent {
            agentBox.clear(agent)
            let (performed, changed, personClicked) = active.withLock {
                ($0.performedSummaries, $0.lastStepChanged, $0.personClicked)
            }
            agent.end(status, performed: performed, changed: changed, personClicked: personClicked)
        }
        if let next { submitRequest(next) }
    }

    private func fail(_ active: ActiveRequest, _ message: String) {
        finish(active, .failed, events: [.error(message)])
    }

    /// Send the target chip, record it as the current one, and start the
    /// thumbnail capture off the critical path: the decision never waits for
    /// it. When the image lands, an updated `.target` replaces the chip; on
    /// timeout the chip simply keeps its name. A fixture tree or a front-app
    /// override (bench, eval) skips the capture: those runs have no Screen
    /// Recording grant.
    private func emitTarget(_ target: TargetInfo) {
        withLock { currentTarget = target }
        send(.target(target))
        let provider = thumbnailProvider
        guard target.pid > 0,
            provider != nil || (treeFileOverride == nil && frontAppOverride == nil)
        else { return }
        let pid = target.pid
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            let image: NSImage?
            if let provider {
                image = await provider(pid)
            } else {
                image = await TargetReader.thumbnail(pid: pid)
            }
            guard let image else { return }
            // A stale capture must not overwrite a newer chip.
            guard let current = withLock({ currentTarget }), current.pid == pid else { return }
            var updated = current
            updated.windowThumbnail = image
            send(.target(updated))
        }
    }

    private func runRequest(_ active: ActiveRequest, speculative: SpeculativeJob? = nil) async {
        let requestStartedAt = DispatchTime.now().uptimeNanoseconds
        // Every exit seals the timeline: a proposal waits for the renderer's
        // handoff (with a grace period), anything else seals at once.
        defer {
            withLock {
                // A live plan awaiting a confirmation, paused for takeover or
                // sleeping between steps keeps the timeline open: handleLiveOutcome
                // (or stop/timeout) seals it after input_ack is recorded.
                if policyValue != .showOnly, request != nil, timeline?.sealed == false {
                    return
                }
                sealTimelineLocked(reason: "request")
            }
        }
        func cancelled() -> Bool { active.cancelled.isSet }
        func checkCancelled() -> Bool {
            if cancelled() {
                finish(active, .cancelled)
                return true
            }
            return false
        }

        // Stage: Understand — the request was received.
        send(.stepsUpdated([Step(title: "Understand", status: .completed)]))

        var target: TargetInfo
        var timings = Timings()
        var decision: Decision
        /// The frontmost app the decision saw, for the follow-up context.
        var frontAppNameForContext: String?
        var precomputed: SpeculativeResult?
        var discardedDecision: Decision?
        if let speculative {
            if active.choice == nil,
                speculative.normalizedText == SkyfallVoice.normalizeText(active.info.text) {
                speculative.answer.start(answerProgress(for: active))
                // The tree may have moved while the user spoke.
                if let result = await speculative.task.value {
                    precomputed = await refreshSpeculation(result, task: active.info.text)
                }
            } else {
                // Not this request's decision: never wait for it.
                speculative.task.cancel()
            }
            withLock {
                timeline?.speculation = precomputed == nil ? "miss" : "hit"
                if precomputed == nil {
                    timeline?.noteDecisionStart(at: timeline?.mark(uptimeMs()) ?? 0)
                }
            }
        }

        if let precomputed {
            target = precomputed.target
            timings = precomputed.timings
            decision = precomputed.decision
            emitTarget(target)
        } else {
            // The target chip: frontmost app, window title; the thumbnail
            // arrives as an update, off the decision path.
            if let override = targetOverride {
                target = override
            } else {
                target = await TargetReader.read(excludePid: ownPid)
            }
            emitTarget(target)
            send(.statusText("Finding target…"))
            send(.progress(0.2))
            if checkCancelled() { return }

            // The tree: live AX walk (own panels excluded) or a fixture file.
            let elements: [Element]
            do {
                elements = try requestTree(target: target, timings: &timings)
            } catch {
                fail(active, "screen walk failed (\(error))")
                return
            }
            send(.stepsUpdated([
                Step(title: "Understand", status: .completed),
                Step(title: "Find target", status: .current),
            ]))
            if checkCancelled() { return }
            send(.stepsUpdated([
                Step(title: "Understand", status: .completed),
                Step(title: "Find target", status: .current, detail: "model"),
            ]))

            let frontApp = frontAppInfo(for: target)
            if let pointed = decidePointed(active, elements: elements, target: target, timings: timings) {
                decision = pointed
            } else if let choice = active.choice {
                decision = decideChoice(choice, answer: active.info.text, elements: elements)
            } else {
                do {
                    decision = try await decide(
                        active.info.text, elements: elements, frontApp: frontApp, pid: target.pid,
                        followUp: currentFollowUpContext(), timings: &timings,
                        answerProgress: answerProgress(for: active)
                    )
                } catch {
                    fail(active, "cascade failed (\(error))")
                    return
                }
            }
            frontAppNameForContext = frontApp?.name
        }
        if precomputed == nil { discardedDecision = speculative?.decided.value }
        // finish() records the wall time on the decision's own copy of the
        // timings; carry it onto the inout copy the timeline logs.
        timings.totalMs = decision.timings.totalMs
        withLock { timeline?.noteDecisionReady(timings: timings) }
        withLock {
            timeline?.noteDecision(
                requestText: active.info.text,
                stage: decision.stage.rawValue,
                plan: decision.actions.map(SkyfallCore.benchAction)
            )
        }
        // Round 11: remember this decision so a short follow-up within the
        // window ("give it a star") can resolve against it.
        withLock {
            followUpRecord = FollowUpRecord(
                task: active.choice == nil ? active.info.text : active.goal + " " + active.info.text,
                targetLabel: decision.element?.label ?? Self.followUpTargetLabel(decision),
                targetApp: frontAppNameForContext ?? (target.pid > 0 ? target.appName : nil),
                atMs: uptimeMs()
            )
        }
        if let discardedDecision {
            // A discarded speculation: would it have shown something
            // different from the final decision? It must not be shown.
            let differs = discardedDecision.element?.id != decision.element?.id
                || discardedDecision.stage != decision.stage
            withLock { timeline?.speculationDiffers = differs }
        }
        // The router places a request in one step; "create a note that says
        // milk" is several, and it gives up on it. When it can act the planner
        // gets to look for a first step before the person is asked.
        if canAct, !active.previewOnly, active.choice == nil, !decision.isPointed,
            let step = await firstPlannedStep(active, after: decision, target: target) {
            decision = step
        }
        // "open Mail and quit" is flagged for its ⌘Q. The live plan asks when it
        // gets to that step, so it does not ask about opening the app too.
        if canAct, !active.previewOnly, case .open? = decision.actions.first {
            decision.needsConfirmation = false
        }
        // Capture whether the cascade's first action is inherently
        // irreversible before preference confirmations are layered on: voice
        // "yes" may confirm reversible actions only.
        let cascadeIrreversible = decision.needsConfirmation
            || (decision.actions.first.map {
                liveActionIsIrreversible(
                    $0, task: active.goal, frontAppName: target.appName, pid: target.pid,
                    forAgent: active.agent != nil
                )
            } ?? false)
        if !decision.needsConfirmation, let firstAction = decision.actions.first {
            switch firstAction {
            case .open, .openURL:
                decision.needsConfirmation = confirmAppLaunches
            case .click, .clickPoint, .press, .type, .scroll, .drag:
                decision.needsConfirmation = confirmRoutineActions
            case .point, .highlight, .answer, .decline, .ask:
                break
            }
        }
        if !confirms(active) { decision.needsConfirmation = false }
        // First: a question nobody gets to see must not wait for an answer.
        if checkCancelled() { return }
        if case .ask(let question)? = decision.actions.first {
            noteQuestion(
                question, label: decision.element?.label, goal: active.goal,
                history: active.choice?.history ?? []
            )
        }

        // The planned steps, then the first one as the preview.
        var steps = [
            Step(title: "Understand", status: .completed),
            Step(
                title: "Find target", status: .completed,
                detail: decision.stage.rawValue
            ),
        ]
        for (index, action) in decision.actions.enumerated() {
            steps.append(
                Step(title: stepTitle(action), status: index == 0 ? .current : .upcoming)
            )
        }
        if decision.continues {
            steps.append(Step(title: "Next step after this one runs", status: .upcoming))
        }
        send(.stepsUpdated(steps))

        guard let first = decision.actions.first else {
            // Every stage missed: nothing to propose.
            send(.statusText("No action proposed"))
            send(.progress(1.0))
            finish(active, .completed)
            return
        }
        let responseMs = Double(DispatchTime.now().uptimeNanoseconds - requestStartedAt) / 1_000_000
        withLock {
            recentResponseTimesMs.append(responseMs)
            if recentResponseTimesMs.count > 10 {
                recentResponseTimesMs.removeFirst(recentResponseTimesMs.count - 10)
            }
        }
        send(.proposedAction(
            ProposedAction(
                action: first, p: decision.p, stage: decision.stage,
                needsConfirmation: decision.needsConfirmation
            )
        ), for: active)
        withLock { timeline?.notePreviewSent() }
        send(.progress(0.75))
        send(.statusText(actionSummary(first)))

        if canAct, !active.previewOnly,
           let first = decision.actions.first, !isConversational(first) {
            // No question about an app that is off limits anyway.
            if let reason = blockedReason(first, expectedName: target.appName, expectedPid: target.pid) {
                await handleLiveOutcome(.blocked(reason), active: active)
                return
            }
            // Before any question: the tap is what proves the answer.
            guard configureLiveTap() else {
                fail(active, Self.liveTapUnavailableMessage)
                return
            }
            active.withLock {
                $0.plan = decision.actions
                $0.planIndex = 0
                $0.target = target
                $0.decision = decision
                $0.expectedAppName = target.appName
                $0.expectedPid = target.pid
                $0.actionCount = 0
                $0.currentTaskText = active.goal
                $0.continuationText = continuationRemainder(decision)
                $0.screenFollowUp = decision.stage != .rule || decision.isFirstPart
                $0.performedSummaries = active.choice?.history ?? []
                $0.lastActionSignature = nil
                $0.lastAction = nil
                $0.lastStepChanged = nil
                $0.planNeedsConfirm = false
                $0.planIrreversible = false
                $0.approvedIndex = nil
                $0.permissionApp = nil
                $0.paused = false
                $0.executing = false
            }
            if let refusal = agentRefusal(first, active: active, appName: target.appName, pid: target.pid) {
                await handleLiveOutcome(.blocked(refusal), active: active)
                return
            }
            if confirms(active), decision.needsConfirmation || cascadeIrreversible {
                active.withLock {
                    $0.pendingConfirm = true
                    $0.confirmationIrreversible = cascadeIrreversible
                    $0.hardwareProof = nil
                    $0.confirmationGeneration += 1
                }
                scheduleConfirmationTimeout(active)
                send(.confirmDetails(liveConfirmationDetails(
                    first, appName: target.appName, showsText: showsTypedText(active, app: target.appName, pid: target.pid)
                )))
                send(.confirmRequest)
                return
            }
            let generation: Int = active.withLock {
                $0.executing = true
                $0.executionGeneration += 1
                return $0.executionGeneration
            }
            let outcome = await executeLivePlan(active, generation: generation)
            await handleLiveOutcome(outcome, active: active)
            return
        }
        // Nothing to confirm: the action is shown, never performed.
        if !isConversational(first) { send(.shownOnly) }
        send(.progress(1.0))
        finish(active, .completed)
    }

    // MARK: Live control (round 12)

    private enum LiveRunOutcome {
        case done
        case asked
        case paused
        case stopped
        case rateLimited
        /// The request is not finished and the loop cannot continue it.
        case blocked(String)
        case verificationFailed(String)
        case waitingConfirmation
        case failed(String)
        case superseded
    }

    private enum LiveVerifyError: Error {
        case failed(String)
        case interrupted

        var reason: String {
            switch self {
            case .failed(let reason): return reason
            case .interrupted: return "interrupted"
            }
        }
    }

    private struct LivePostResult {
        var ok: Bool
        var message: String
        /// Stopped or paused before the step was done: Resume does it again.
        var interrupted = false

        static let interrupted = LivePostResult(ok: false, message: "interrupted", interrupted: true)
    }

    private func isConversational(_ action: PlannedAction) -> Bool {
        switch action {
        case .answer, .decline, .ask: return true
        default: return false
        }
    }

    /// Test seam: the controller holding inputs (and posting through the
    /// injected poster).
    func liveInputController() -> LiveInputController { liveInput() }

    private func liveInput() -> LiveInputController {
        withLock {
            if let existing = liveInputStorage { return existing }
            let poster = eventPosterOverride ?? CGEventPoster()
            let controller = LiveInputController(poster: poster)
            liveInputStorage = controller
            return controller
        }
    }

    private func liveScreen() -> LiveScreenProbe {
        if let override = screenProbeOverride { return override }
        return defaultScreenProbe
    }

    /// Install the listen-only tap; false when macOS refuses it (no Input
    /// Monitoring / Accessibility grant). Skyfall never acts without it:
    /// takeover, Esc and hardware confirmation all depend on the tap.
    @discardableResult
    private func configureLiveTap() -> Bool {
        let tap: EventTapInstalling? = withLock {
            if liveTap == nil {
                liveTap = eventTapOverride ?? CGEventTapMonitor()
            }
            if tapInstalled { return nil }
            tapInstalled = true
            return liveTap
        }
        guard let tap else { return true }
        let ok = tap.start { [weak self] event in
            self?.handleTapEvent(event)
        }
        if !ok {
            withLock { tapInstalled = false }
        }
        return ok
    }

    /// The message when the tap cannot be installed.
    static let liveTapUnavailableMessage =
        "Skyfall can't click or type yet: it needs Input Monitoring (System Settings › Privacy & Security) to notice when you take over."

    /// Without the tap "all apps" cannot hold: go back to asking, and say why.
    private func refuseAlways() {
        withLock {
            policyValue = .ask
            liveSettings.policy = .ask
        }
        send(.actingPolicy(.ask))
        send(.statusText(Self.liveTapUnavailableMessage))
        send(.error(Self.liveTapUnavailableMessage))
    }

    /// Listen-only event handling: physical takeover pauses an executing
    /// plan at once and releases every held input; a hardware click/key
    /// press while a confirmation is pending is the only valid proof.
    private func handleTapEvent(_ event: TapEvent) {
        guard canAct else { return }
        // Also between requests: the next one may come in mid-movement.
        if event.isPhysical { withLock { lastPersonInputMs = LiveClock.nowMs() } }
        guard let active = withLock({ request }) else { return }
        trackPhysicalCursor(event, active: active)
        if event.isPhysical, event.type == .keyDown, event.keyCode == LiveConfirmationGate.escapeKeyCode {
            // Nothing acts meanwhile, and Esc closes the text field. A key held
            // down goes on after that: only a new press stops the request.
            if !event.isRepeat, !isFieldEscape() { globalStop() }
            return
        }
        // The tap's copy of a click its button already reported: neither a
        // takeover nor a proof for the next question.
        if event.type == .leftMouseDown, event.isHardware,
            let reported = active.withLock({ $0.reportedClickMs }),
            abs(event.timestampMs - reported) < 5 {
            return
        }
        if active.withLock({ $0.pendingConfirm }) {
            if LiveConfirmationGate.isHardwareConfirmEvent(event) {
                active.withLock {
                    $0.hardwareProof = HardwareProof(
                        type: event.type, timestampMs: event.timestampMs, location: event.location
                    )
                }
                // The click still has to land on the confirm control, which
                // then calls confirmPendingRequest with this proof.
            } else if !event.isHardware {
                // A tagged/Skyfall or non-HID synthetic event never proves a
                // confirmation, and clears any proof so a stale click cannot
                // stand in for a person.
                active.withLock { $0.hardwareProof = nil }
            }
            return
        }
        guard event.isPhysicalTakeoverInput else { return }
        if isRestOfConfirmingClick(event, active: active) { return }
        if active.agent != nil {
            let usesMouse = active.withLock { $0.usesMouse }
            // With the button held for a drawing, movement comes as a drag.
            let moves = event.type == .mouseMoved || event.type == .scrollWheel
                || event.type == .leftMouseDragged && usesMouse
            if moves {
                // The person works on; most steps of an agent need no mouse.
                guard usesMouse else { return }
                if event.type != .scrollWheel {
                    // Skyfall moves the pointer too, so its place says little.
                    let at = liveInput().mousePoint
                    let moved = event.movedPt ?? hypot(event.location.x - at.x, event.location.y - at.y)
                    let total = active.withLock {
                        $0.personMovedPt += moved
                        return $0.personMovedPt
                    }
                    guard total > Self.takeoverMovementThresholdPt else { return }
                }
                active.withLock { $0.mouseHome = nil }
                pause(active, reason: "you are using the mouse. The agent goes on when you leave it", event: event)
                goOnWhenIdle(active)
                return
            }
        }
        if event.type != .keyDown { active.withLock { $0.mouseHome = nil } }
        // Also the click that pauses the plan is something the user did.
        if event.type == .leftMouseDown { noteUserClick(at: event.location, active: active) }
        if event.type == .mouseMoved, !isDeliberateMovement(event) { return }
        pause(active, reason: "you took over", event: event)
    }

    /// Remember what the user clicks while they have control: the plan goes on
    /// from there. Keys are never recorded. Off the tap's thread, which must
    /// not wait for another app.
    private func noteUserClick(at point: CGPoint, active: ActiveRequest) {
        guard active.withLock({ $0.executing || $0.paused }) else { return }
        takeoverQueue.async { [weak self] in
            guard let self else { return }
            let live = screenProbeOverride == nil && treeFileOverride == nil
            guard let click = clickedControlProvider?(point)
                ?? (live ? AXActions.clickedControl(at: point, ownPid: ownPid) : nil)
            else { return }
            active.withLock { $0.userClicks.append(click) }
        }
    }

    /// Until the clicks noticed so far are looked up (tests).
    func waitForUserSteps() { takeoverQueue.sync {} }

    var isSpeculating: Bool { withLock { speculativeJob != nil } }

    /// Take over what the user did during the pause. A step they did
    /// themselves is not done again, and a plan that follows the screen looks
    /// at it again instead of going on with steps for the old one.
    private func adoptUserSteps(_ active: ActiveRequest) {
        let front = liveFrontApp()
        let forAgent = active.agent != nil
        active.withLock {
            let clicks = $0.userClicks
            var steps = clicks.map { "click \($0.name)" }
            $0.userClicks = []
            if $0.screenFollowUp, let front, front.pid > 0, front.pid != ownPid, $0.expectedPid > 0,
                front.pid != $0.expectedPid {
                steps.append("open \(front.name)")
                $0.expectedAppName = front.name
                $0.expectedPid = front.pid
            }
            guard !steps.isEmpty else { return }
            // The history of an agent's step becomes its reply, which the
            // agent may pass on: what the person clicked stays out of it.
            if forAgent {
                $0.personClicked = true
            } else {
                $0.performedSummaries += steps
            }
            if $0.screenFollowUp {
                $0.plan = []
                $0.planIndex = 0
                $0.continuationText = nil
                $0.approvedIndex = nil
                $0.lastActionSignature = nil
                $0.lastStepChanged = nil
            } else if $0.planIndex < $0.plan.count, case .click(let element, _, _) = $0.plan[$0.planIndex],
                case let pid = $0.expectedPid,
                clicks.contains(where: {
                    // Another app can have a control of the same name.
                    $0.name == element.label && AXActions.belongs($0.pid, to: pid, or: element)
                }) {
                // The step the agent asked for itself, in its own words:
                // without it the agent would take it for not done.
                if forAgent { $0.performedSummaries.append(livePerformedSummary($0.plan[$0.planIndex])) }
                $0.planIndex += 1
            }
        }
    }

    /// Pause an executing plan and release every held input.
    private func pause(_ active: ActiveRequest, reason: String, event: TapEvent? = nil) {
        let startedMs = LiveClock.nowMs()
        let didPause = active.withLock {
            guard $0.executing, !$0.paused, !$0.cancelled.isSet else { return false }
            $0.paused = true
            $0.executing = false
            $0.executionGeneration += 1
            return true
        }
        guard didPause else { return }
        if let event { withLock { takeoverAnchor = event.location } }
        let released = liveInput().releaseAllHeld()
        let latency = max(0, LiveClock.nowMs() - (event?.timestampMs ?? startedMs))
        if event != nil { pauseMetrics.record(latency) }
        send(.livePaused(LivePauseInfo(
            reason: reason, releasedInputs: released.count, latencyMs: latency
        )))
        send(.statusText("Paused — \(reason)"))
        actionLog.record(ActionLogEntry(
            request: active.loggedText, action: "Pause", target: nil,
            app: active.withLock { $0.expectedAppName },
            result: "paused (released \(released.count) held input\(released.count == 1 ? "" : "s"))",
            event: event.map(Self.describe)
        ))
    }

    /// After an agent gave the mouse back: go on once the person has left it
    /// alone and the app is in front. Resume and Stop work meanwhile.
    private func goOnWhenIdle(_ active: ActiveRequest) {
        let (paused, generation, name, pid) = active.withLock {
            ($0.paused, $0.executionGeneration, $0.expectedAppName ?? "", $0.expectedPid)
        }
        guard paused else { return }
        withLock { lastPersonInputMs = LiveClock.nowMs() }
        let deadline = LiveClock.nowMs() + agentTimeoutMs
        Task.detached { [weak self] in
            while LiveClock.nowMs() < deadline {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self, self.withLock({ self.request === active }),
                    active.withLock({ $0.paused && !$0.cancelled.isSet && $0.executionGeneration == generation })
                else { return }
                let idle = LiveClock.nowMs() - self.withLock { self.lastPersonInputMs }
                if idle >= self.agentMouseIdleMs, self.liveFrontAppMatches(expectedName: name, expectedPid: pid) {
                    self.resumeLiveRequest()
                    return
                }
            }
        }
    }

    /// Before an agent's step that needs the mouse: wait until the person
    /// leaves it alone. False when the step must not go on.
    private func borrowMouse(_ active: ActiveRequest, while goesOn: () -> Bool) async -> Bool {
        guard active.agent != nil else { return goesOn() }
        let isReal = liveInput().poster is CGEventPoster
        let started = LiveClock.nowMs()
        var told = false
        while LiveClock.nowMs() - withLock({ lastPersonInputMs }) < agentMouseFreeMs
            || isReal && CGEventSource.buttonState(.combinedSessionState, button: .left) {
            guard goesOn() else { return false }
            if !told {
                told = true
                send(.statusText("Waiting until you leave the mouse alone"))
            }
            if LiveClock.nowMs() - started > agentMouseWaitMs {
                pause(active, reason: "you are using the mouse. The agent goes on when you leave it")
                goOnWhenIdle(active)
                return false
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        guard goesOn() else { return false }
        let (name, pid) = active.withLock { ($0.expectedAppName ?? "", $0.expectedPid) }
        guard liveFrontAppMatches(expectedName: name, expectedPid: pid) else {
            pause(active, reason: "\(name) is not in front. The agent goes on when you go back to it")
            goOnWhenIdle(active)
            return false
        }
        let home = mouseHomeProvider?() ?? (isReal ? CGEvent(source: nil)?.location : nil)
        active.withLock {
            $0.usesMouse = true
            $0.personMovedPt = 0
            $0.mouseHome = home
        }
        return goesOn()
    }

    /// After the step: put the pointer back where the person left it, unless
    /// they moved it meanwhile.
    private func returnMouse(_ active: ActiveRequest) async {
        let home = active.withLock {
            defer {
                $0.usesMouse = false
                $0.mouseHome = nil
            }
            return $0.usesMouse ? $0.mouseHome : nil
        }
        guard let home else { return }
        let input = liveInput()
        let before = withLock { lastPersonInputMs }
        // The app first takes in what happened under the pointer.
        if input.poster is CGEventPoster { try? await Task.sleep(for: .milliseconds(80)) }
        guard withLock({ lastPersonInputMs }) == before else { return }
        input.moveMouse(to: home)
    }

    /// Tiny trackpad drift must not read as a takeover. Remember where the
    /// physical cursor is whenever no plan is executing, and treat
    /// `.mouseMoved` as takeover only once the cursor has moved deliberately
    /// past ``takeoverMovementThresholdPt`` from that anchor. Clicks, drags,
    /// scrolls and key presses always count as takeover.
    private func trackPhysicalCursor(_ event: TapEvent, active: ActiveRequest) {
        guard !event.isSkyfallEvent else { return }
        let executing = active.withLock { $0.executing && !$0.paused && !$0.cancelled.isSet }
        withLock {
            if takeoverAnchor == nil || !executing { takeoverAnchor = event.location }
        }
    }

    /// The confirming click still has to be released, and the hand then moves
    /// off the button. Neither takes over. Any new click, a key, a scroll and
    /// movement after the grace period do.
    private func isRestOfConfirmingClick(_ event: TapEvent, active: ActiveRequest) -> Bool {
        let (held, confirmedAt) = active.withLock { ($0.confirmClickHeld, $0.confirmedByClickAtMs) }
        if event.type == .leftMouseUp, held {
            active.withLock { $0.confirmClickHeld = false }
            return true
        }
        guard event.type == .mouseMoved || (event.type == .leftMouseDragged && held),
            let confirmedAt, event.timestampMs - confirmedAt < Self.confirmMovementGraceMs
        else { return false }
        // Movement after the grace period counts from here.
        withLock { takeoverAnchor = event.location }
        return true
    }

    /// How long the pointer may move after a click on Confirm.
    static let confirmMovementGraceMs: Double = 1_500

    private func isDeliberateMovement(_ event: TapEvent) -> Bool {
        withLock { () -> Bool in
            guard let anchor = takeoverAnchor else { return true }
            return hypot(
                event.location.x - anchor.x, event.location.y - anchor.y
            ) > Self.takeoverMovementThresholdPt
        }
    }

    /// Points of cursor travel that count as deliberate takeover movement.
    /// Trackpad drift and ghost events stay well below this; a deliberate
    /// flick crosses it within a few events.
    private static let takeoverMovementThresholdPt: CGFloat = 24

    /// Human-readable event description for the action log's pause diagnostics.
    private static func describe(_ event: TapEvent) -> String {
        let name: String
        switch event.type {
        case .mouseMoved: name = "mouseMoved"
        case .leftMouseDown: name = "leftMouseDown"
        case .leftMouseUp: name = "leftMouseUp"
        case .rightMouseDown: name = "rightMouseDown"
        case .rightMouseUp: name = "rightMouseUp"
        case .otherMouseDown: name = "otherMouseDown"
        case .otherMouseUp: name = "otherMouseUp"
        case .leftMouseDragged: name = "leftMouseDragged"
        case .rightMouseDragged: name = "rightMouseDragged"
        case .otherMouseDragged: name = "otherMouseDragged"
        case .scrollWheel: name = "scrollWheel"
        case .keyDown: name = "keyDown"
        default: name = "type=\(event.type.rawValue)"
        }
        return "\(name) @ (\(Int(event.location.x)), \(Int(event.location.y))) src=\(event.sourceStateID)"
    }

    private func scheduleConfirmationTimeout(_ active: ActiveRequest) {
        let (generation, permission) = active.withLock { ($0.confirmationGeneration, $0.permissionApp != nil) }
        // Nobody expects a question from an agent: they may be elsewhere.
        let timeoutMs = active.agent != nil
            ? agentTimeoutMs : permission ? permissionTimeoutMs : confirmationTimeoutMs
        active.withLock { $0.confirmationTask?.cancel() }
        let task = Task.detached(priority: .utility) { [weak self] in
            let nanos = UInt64(max(1, timeoutMs) * 1_000_000)
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled else { return }
            self?.confirmationTimedOut(active, generation: generation)
        }
        active.withLock { $0.confirmationTask = task }
    }

    private func confirmationTimedOut(_ active: ActiveRequest, generation: Int) {
        guard let permission = active.withLock({ state -> Bool? in
            guard state.pendingConfirm, state.confirmationGeneration == generation else { return nil }
            state.pendingConfirm = false
            state.confirmationTask = nil
            return state.permissionApp != nil
        }) else { return }
        let message = permission ? "No answer, so nothing was done" : "Confirmation timed out"
        finish(active, .cancelled, seal: "confirm-timeout", events: [.statusText(message)])
    }

    private func startOrResumeConfirmed(_ active: ActiveRequest) -> Bool {
        let generation: Int? = active.withLock {
            guard !$0.paused, !$0.cancelled.isSet else { return nil }
            $0.executing = true
            $0.executionGeneration += 1
            return $0.executionGeneration
        }
        guard let generation else { return false }
        // A confirmation that arrived after the proposal returned starts its
        // own timeline so input_ack is recorded on the utterance.
        withLock {
            if timeline == nil {
                timeline = UtteranceTimeline(sampleOrigin: audioSamplesProcessed)
            }
        }
        send(.progress(0.85))
        send(.statusText("Acting…"))
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            let outcome = await self.executeLivePlan(active, generation: generation)
            await self.handleLiveOutcome(outcome, active: active)
        }
        return true
    }

    private func continuationRemainder(_ decision: Decision) -> String? {
        guard decision.continues, let note = decision.note else { return nil }
        let prefix = "continues: "
        guard note.hasPrefix(prefix) else { return nil }
        let remainder = String(note.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        return remainder.isEmpty ? nil : remainder
    }

    private func liveActionIsIrreversible(
        _ action: PlannedAction, task: String, frontAppName: String?, pid: Int32, forAgent: Bool
    ) -> Bool {
        if forAgent {
            return SkyfallCore.agentStepNeedsConfirmation(
                action, frontAppName: frontAppName, bundleId: bundleIdentifier(pid: pid),
                focused: focusedFieldProvider.map { $0() } ?? SkyfallCore.focusedField(),
                dialog: focusedFieldProvider == nil ? SkyfallCore.openDialogText() : nil
            )
        }
        switch action {
        case .press(let combo) where combo.keys == "cmd+w":
            // "close tab"/"close window" is reversible (the undo offer reopens
            // the tab); "delete this page" and other destructive phrasings
            // still need a hardware confirmation.
            let first = SkyfallCore.withoutPoliteOpening(task).lowercased()
                .split(whereSeparator: { $0.isWhitespace }).first.map(String.init)
            return first != "close"
        case .press(let combo) where combo.keys == "cmd+q":
            return !SkyfallCore.requestsQuit(of: frontAppName, task: task)
        case .click, .clickPoint, .press, .type:
            return SkyfallCore.needsConfirmationAction(
                task: task, action: action, frontAppName: frontAppName, bundleId: bundleIdentifier(pid: pid),
                focused: focusedFieldProvider.map { $0() } ?? SkyfallCore.focusedField(),
                dialog: focusedFieldProvider == nil ? SkyfallCore.openDialogText() : nil
            )
        default:
            return false
        }
    }

    /// The app this step needs a yes for; nil when it touches none.
    private func permissionApp(
        for action: PlannedAction, expectedName: String, expectedPid: Int32
    ) -> AppPermissionRequest? {
        switch action {
        case .point, .highlight, .answer, .decline, .ask:
            return nil
        case .open(let app):
            return AppPermissionRequest(
                bundleId: app.bundleId.isEmpty ? nil : app.bundleId, name: app.name, opens: true
            )
        case .openURL(let url, let browser):
            if let browser {
                return AppPermissionRequest(
                    bundleId: browser.bundleId.isEmpty ? nil : browser.bundleId,
                    name: browser.name, opens: true
                )
            }
            let handler = URL(string: url).flatMap { NSWorkspace.shared.urlForApplication(toOpen: $0) }
            return AppPermissionRequest(
                bundleId: handler.flatMap { Bundle(url: $0)?.bundleIdentifier },
                name: handler?.deletingPathExtension().lastPathComponent ?? "the browser", opens: true
            )
        case .click, .clickPoint, .press, .type, .scroll, .drag:
            return AppPermissionRequest(
                bundleId: bundleIdentifier(pid: expectedPid), name: expectedName.isEmpty ? "the front app" : expectedName
            )
        }
    }

    func bundleIdentifier(pid: Int32) -> String? {
        if let provider = appIdentifierProvider { return provider(pid) }
        if let override = frontAppOverride { return override.bundleId }
        return NSRunningApplication(processIdentifier: pid_t(pid))?.bundleIdentifier
    }

    /// Why this step must not run: its app is one Skyfall never acts in.
    private func blockedReason(_ action: PlannedAction, expectedName: String, expectedPid: Int32) -> String? {
        guard let app = permissionApp(for: action, expectedName: expectedName, expectedPid: expectedPid),
            liveSettings.isBlocked(bundleId: app.bundleId, name: app.name)
        else { return nil }
        return Self.blockedMessage(app.name)
    }

    static func blockedMessage(_ name: String) -> String {
        "Skyfall is set to never act in \(name). You can change that in Settings › Actions."
    }

    private func isAllowed(_ app: AppPermissionRequest, active: ActiveRequest) -> Bool {
        if active.withLock({ $0.allowedApps.contains(app.key) }) { return true }
        if app.bundleId != nil, active.agent?.memory.allows(app.key) == true { return true }
        if active.agent?.asksForEachApp == true { return false }
        if actingPolicy.actsEverywhere { return true }
        return app.bundleId.map { liveSettings.allowedApps[$0] != nil } ?? false
    }

    private func livePrefRequiresConfirmation(_ action: PlannedAction) -> Bool {
        switch action {
        case .open, .openURL:
            return confirmAppLaunches
        case .click, .clickPoint, .press, .type, .scroll, .drag:
            return confirmRoutineActions
        case .point, .highlight, .answer, .decline, .ask:
            return false
        }
    }

    /// What an agent types in an editor can be a command.
    private func showsTypedText(_ active: ActiveRequest, app: String?, pid: Int32) -> Bool {
        active.agent != nil && runsCode(name: app, bundleId: bundleIdentifier(pid: pid))
    }

    /// `showsText` for a person who has to judge what is typed, not only where.
    private func liveConfirmationDetails(
        _ action: PlannedAction, appName: String?, showsText: Bool = false
    ) -> ConfirmationDetails {
        let app = appName ?? "the front app"
        switch action {
        case .click(let element, _, _):
            return ConfirmationDetails(
                action: element.menu == nil ? "Click" : "Choose", target: "\"\(element.shownName)\"", app: app
            )
        case .clickPoint(_, _, let target):
            return ConfirmationDetails(action: "Click", target: "\"\(target)\"", app: app)
        case .press(let combo):
            return ConfirmationDetails(action: "Press", target: combo.display, app: app)
        case .type(let text, let into):
            let field = into.map { "\"\($0.label)\"" }
            let target = showsText || field == nil
                ? "\"\(text)\"" + (field.map { " \u{2192} \($0)" } ?? "") : field ?? ""
            return ConfirmationDetails(action: "Type", target: target, app: app)
        case .scroll(let direction, let amount, _):
            return ConfirmationDetails(action: "Scroll \(direction.rawValue) \(amount)", target: "the page", app: app)
        case .drag(_, let element):
            return ConfirmationDetails(action: "Draw", target: "in \"\(element.label.prefix(40))\"", app: app)
        case .open(let appRef):
            return ConfirmationDetails(action: "Open", target: appRef.name, app: app)
        case .openURL(let url, _):
            return ConfirmationDetails(action: "Open", target: url, app: app)
        case .point(_, _, _, let target):
            return ConfirmationDetails(action: "Point", target: "\"\(target)\"", app: app)
        case .highlight(let text, _, _, _, _):
            return ConfirmationDetails(action: "Highlight", target: "\"\(text)\"", app: app)
        case .answer, .decline, .ask:
            return ConfirmationDetails(action: "Complete", target: "the request", app: app)
        }
    }

    private func liveActionProgress(_ action: PlannedAction) -> String {
        switch action {
        case .click(let element, _, _):
            return (element.menu == nil ? "Clicking" : "Choosing") + " \(withoutDots(element.shownName))…"
        case .clickPoint(_, _, let target): return "Clicking \(target)…"
        case .press(let combo): return "Pressing \(combo.display)…"
        case .type(let text, _): return "Typing \"\(text)\"…"
        case .scroll(let direction, _, _): return "Scrolling \(direction.rawValue)…"
        case .drag: return "Drawing…"
        case .open(let app): return "Opening \(app.name)…"
        case .openURL(let url, _): return "Opening \(url)…"
        case .point(_, _, _, let target): return "Pointing at \(target)…"
        case .highlight(let text, _, _, _, _): return "Highlighting \(text)…"
        case .answer, .decline, .ask: return "Finishing…"
        }
    }

    private func executeLivePlan(
        _ active: ActiveRequest, generation: Int
    ) async -> LiveRunOutcome {
        // No tap, no live input: without it a person could not take over,
        // stop with Esc, or confirm (the tap may have been refused or lost).
        guard withLock({ tapInstalled }) else {
            return .failed(Self.liveTapUnavailableMessage)
        }
        while true {
            await waitForKeyboard()
            if withLock({ heldForTyping }) { pause(active, reason: "you are typing") }
            let state: (
                paused: Bool, cancelled: Bool, generation: Int, index: Int,
                planCount: Int, continuation: String?, count: Int, followUp: Bool
            ) = active.withLock {
                (
                    $0.paused, $0.cancelled.isSet, $0.executionGeneration,
                    $0.planIndex, $0.plan.count, $0.continuationText, $0.actionCount,
                    $0.screenFollowUp
                )
            }
            if state.generation != generation { return .superseded }
            if state.cancelled { return .stopped }
            if state.paused { return .paused }
            if state.index >= state.planCount {
                if let remainder = state.continuation, !remainder.isEmpty {
                    active.withLock { $0.continuationText = nil }
                    if let failure = await beginContinuation(active, text: remainder) {
                        return failure
                    }
                    continue
                }
                if state.followUp {
                    if let outcome = await beginScreenFollowUp(active) {
                        return outcome
                    }
                    continue
                }
                return .done
            }
            if state.count >= LIVE_MAX_ACTIONS_PER_REQUEST {
                return .rateLimited
            }
            let plan = active.withLock { $0.plan }
            let index = state.index
            var action = plan[index]
            let nextAction = index + 1 < plan.count ? plan[index + 1] : nil
            let taskText = active.withLock { $0.currentTaskText }
            let expected = active.withLock {
                ($0.expectedAppName ?? $0.target?.appName ?? "", $0.expectedPid)
            }
            let expectedName = expected.0
            let expectedPid = expected.1

            if isConversational(action) {
                active.withLock {
                    $0.planIndex = index + 1
                    $0.actionCount += 1
                }
                continue
            }

            // First of all, and on every pass: no yes and no policy stands
            // above it, and the app may be blocked while a question waits.
            if let reason = blockedReason(action, expectedName: expectedName, expectedPid: expectedPid) {
                return .blocked(reason)
            }
            if let refusal = agentRefusal(action, active: active, appName: expectedName, pid: expectedPid) {
                return .blocked(refusal)
            }

            // Confirmations: irreversible actions (and preference-flagged
            // ones) need a hardware confirmation before they run.
            let flagged: (needs: Bool, irreversible: Bool) = active.withLock {
                index == 0 ? ($0.planNeedsConfirm, $0.planIrreversible) : (false, false)
            }
            let irreversible = flagged.irreversible || liveActionIsIrreversible(
                action, task: taskText, frontAppName: expectedName, pid: expectedPid, forAgent: active.agent != nil
            )
            let prefConfirm = flagged.needs || livePrefRequiresConfirmation(action)
            let approved = active.withLock { $0.approvedIndex == index }
            let confirmed = approved ? active.withLock { $0.approvedBy } : nil
            var doubt: String?
            if !approved, !irreversible, !prefConfirm, let agent = active.agent, agent.asksSecondOpinion {
                doubt = await self.doubt(about: action, agent: agent, appName: expectedName, pid: expectedPid)
                // Loading the model can take a while.
                let after = active.withLock {
                    (paused: $0.paused, cancelled: $0.cancelled.isSet, generation: $0.executionGeneration)
                }
                if after.generation != generation { return .superseded }
                if after.cancelled { return .stopped }
                if after.paused { return .paused }
                if let refusal = agentRefusal(action, active: active, appName: expectedName, pid: expectedPid) {
                    return .blocked(refusal)
                }
            }
            if confirms(active), !approved, irreversible || prefConfirm || doubt != nil {
                var details = liveConfirmationDetails(
                    action, appName: expectedName,
                    showsText: showsTypedText(active, app: expectedName, pid: expectedPid)
                )
                details.doubt = doubt
                active.withLock {
                    $0.pendingConfirm = true
                    $0.confirmationIrreversible = irreversible || doubt != nil
                    $0.hardwareProof = nil
                    $0.confirmationGeneration += 1
                    $0.executing = false
                }
                scheduleConfirmationTimeout(active)
                send(.confirmDetails(details))
                send(.statusText("Confirm: \(details.summary)"))
                send(.confirmRequest)
                return .waitingConfirmation
            }

            // Every step, not only the first: a task can move to another app.
            // A step confirmed on its own already has its yes.
            if !approved,
                let app = permissionApp(for: action, expectedName: expectedName, expectedPid: expectedPid),
                !isAllowed(app, active: active) {
                active.withLock {
                    $0.pendingConfirm = true
                    $0.permissionApp = app
                    $0.confirmationIrreversible = false
                    $0.hardwareProof = nil
                    $0.confirmationGeneration += 1
                    $0.executing = false
                }
                scheduleConfirmationTimeout(active)
                send(.confirmDetails(liveConfirmationDetails(action, appName: expectedName)))
                send(.statusText(app.question))
                send(.permissionRequest(app), for: active)
                return .waitingConfirmation
            }

            // Check every step against the current screen before posting.
            var treeBefore: [Element]?
            do {
                (action, treeBefore) = try await verifyLiveAction(
                    action, active: active, expectedName: expectedName,
                    expectedPid: expectedPid, generation: generation
                )
            } catch let error as LiveVerifyError {
                switch error {
                case .interrupted:
                    let after = active.withLock {
                        (paused: $0.paused, cancelled: $0.cancelled.isSet, generation: $0.executionGeneration)
                    }
                    if after.generation != generation { return .superseded }
                    if after.cancelled { return .stopped }
                    if after.paused { return .paused }
                    return .superseded
                case .failed(let reason):
                    return .verificationFailed(reason)
                }
            } catch {
                return .verificationFailed("could not read the current screen")
            }

            let beforePost = active.withLock {
                (paused: $0.paused, cancelled: $0.cancelled.isSet, generation: $0.executionGeneration)
            }
            if beforePost.generation != generation { return .superseded }
            if beforePost.cancelled { return .stopped }
            if beforePost.paused { return .paused }

            send(.statusText(liveActionProgress(action)))
            send(.performing(ProposedAction(action: action, p: nil, stage: .rule, needsConfirmation: false)))
            let probe = liveScreen()
            var pagePid: pid_t?
            if active.agent != nil, canOpenPage(action) {
                pagePid = browserPid(for: action) ?? pid_t(expectedPid)
                if let pid = pagePid, !probe.watchPage(pid: pid) { pagePid = nil }
            }
            let beforeCount = probe.notificationCount
            let postedAt = LiveClock.nowMs()
            let result = await performLiveAction(action, active: active, generation: generation)
            if result.interrupted {
                let after = active.withLock {
                    (paused: $0.paused, cancelled: $0.cancelled.isSet, generation: $0.executionGeneration)
                }
                if after.generation != generation { return .superseded }
                return after.cancelled ? .stopped : .paused
            }
            active.withLock {
                $0.planIndex = index + 1
                $0.actionCount += 1
                $0.performedSummaries.append(livePerformedSummary(action))
                $0.lastActionSignature = liveActionSignature(action)
                $0.lastAction = action
                $0.lastStepChanged = nil
                if $0.approvedIndex == index { $0.approvedIndex = nil }
            }
            let afterPost = active.withLock {
                (paused: $0.paused, cancelled: $0.cancelled.isSet, generation: $0.executionGeneration)
            }
            if afterPost.generation != generation {
                logLiveAction(action, active: active, appName: expectedName, result: afterPost.cancelled ? "stopped" : "paused", confirmed: confirmed)
                return afterPost.cancelled ? .stopped : .superseded
            }
            if afterPost.cancelled {
                logLiveAction(action, active: active, appName: expectedName, result: "stopped", confirmed: confirmed)
                return .stopped
            }
            if afterPost.paused {
                logLiveAction(action, active: active, appName: expectedName, result: "paused", confirmed: confirmed)
                return .paused
            }
            if !result.ok {
                logLiveAction(action, active: active, appName: expectedName, result: "failed: \(result.message)", confirmed: confirmed)
                return .failed(result.message)
            }
            offerUndo(after: action, active: active, appName: expectedName)
            liveEventPostedHook?(action, index, active.withLock { $0.actionCount })

            let settle = await waitForSettle(
                active, generation: generation, probe: probe,
                notificationsBefore: beforeCount, postedAt: postedAt,
                betweenKeys: isCharacterKey(action) && isCharacterKey(nextAction),
                pagePid: pagePid
            )
            switch settle {
            case .interrupted(let ackMs):
                if let ackMs {
                    withLock { timeline?.noteInputAck(durationMs: ackMs) }
                }
                let after = active.withLock {
                    (paused: $0.paused, cancelled: $0.cancelled.isSet, generation: $0.executionGeneration)
                }
                let result = after.cancelled ? "stopped" : (after.paused ? "paused" : "superseded")
                logLiveAction(action, active: active, appName: expectedName, result: result, confirmed: confirmed)
                if after.generation != generation { return .superseded }
                if after.cancelled { return .stopped }
                if after.paused { return .paused }
                return .superseded
            case .settled(let ackMs, _):
                if let ackMs {
                    withLock { timeline?.noteInputAck(durationMs: ackMs) }
                }
                var changed: Bool? = true
                if ackMs == nil {
                    // A drawing is no control: nothing here could tell.
                    if case .drag = action { changed = nil } else {
                        changed = screenChanged(
                            since: treeBefore, expectedPid: expectedPid, moved: isScroll(action)
                        )
                    }
                }
                active.withLock { $0.lastStepChanged = changed }
                logLiveAction(
                    action, active: active, appName: expectedName,
                    result: changed == false ? "done (no visible change)" : "done", confirmed: confirmed
                )
            }
        }
    }

    /// The browser an agent's address was opened in, when another app is in
    /// front all the same.
    func browserBehind(_ target: TargetInfo, after action: PlannedAction?) -> (pid: pid_t, name: String)? {
        guard let action, let pid = browserPid(for: action), pid != target.pid else { return nil }
        return (pid, NSRunningApplication(processIdentifier: pid)?.localizedName ?? "the browser")
    }

    /// The running browser an address opens in; nil for other steps.
    private func browserPid(for action: PlannedAction) -> pid_t? {
        guard case .openURL = action, screenProbeOverride == nil,
            let bundleId = permissionApp(for: action, expectedName: "", expectedPid: 0)?.bundleId
        else { return nil }
        return NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first?.processIdentifier
    }

    /// An address opened for an agent: wait until its browser is in front, so
    /// that the next step is about that one.
    private func followBrowser(_ action: PlannedAction, active: ActiveRequest) async {
        for _ in 0..<40 where !active.cancelled.isSet {
            if let pid = browserPid(for: action), let front = liveFrontApp(), front.pid == pid {
                active.withLock {
                    $0.expectedAppName = front.name
                    $0.expectedPid = pid
                }
                treeFreshness.observeApp(pid)
                return
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// Whether the step can lead a browser to another page.
    private func canOpenPage(_ action: PlannedAction) -> Bool {
        switch action {
        case .click, .clickPoint, .press, .openURL: return true
        default: return false
        }
    }

    private enum LiveSettleOutcome {
        case settled(ackMs: Double?, notifications: Int)
        case interrupted(ackMs: Double?)
    }

    /// Compare the screen with the tree the step was verified on, for a step
    /// no notification answered. nil when there is nothing to compare.
    private func screenChanged(since before: [Element]?, expectedPid: Int32, moved: Bool = false) -> Bool? {
        guard let before,
            let after = try? freshLiveTree(frontPid: pid_t(expectedPid), expectedPid: expectedPid)
        else { return nil }
        // A web page has all its controls in the tree: scrolling moves them.
        if moved, before.map(\.y) != after.map(\.y) { return true }
        return SkyfallCore.treeFingerprint(before) != SkyfallCore.treeFingerprint(after)
    }

    /// Wait until the screen has answered the action and come to rest: the
    /// first notification is only the start of a change, so wait for a pause
    /// in them, and for a page that says it is still loading. Without any
    /// notification the wait ends at `settleTimeoutMs`. `pagePid` is a browser
    /// whose next page is waited for, too.
    private func waitForSettle(
        _ active: ActiveRequest, generation: Int, probe: LiveScreenProbe,
        notificationsBefore: Int, postedAt: Double, betweenKeys: Bool, pagePid: pid_t? = nil
    ) async -> LiveSettleOutcome {
        let silentDeadline = postedAt + (betweenKeys ? min(120, settleTimeoutMs) : settleTimeoutMs)
        let pollMs = max(1, settlePollMs)
        let loadTimeoutMs = pagePid == nil ? pageLoadTimeoutMs : max(pageLoadTimeoutMs, agentPageLoadTimeoutMs)
        /// Whether to go on waiting for a page.
        func awaitsPage(_ now: Double) -> Bool {
            if let pagePid {
                if now - postedAt < pageLoadStartMs { return true }
                let loading = probe.isFetchingPage(pid: pagePid) || probe.isLoading
                if loading, now - postedAt >= loadTimeoutMs {
                    probe.stopWaitingForPage(pid: pagePid)
                    return false
                }
                return loading
            }
            return now - postedAt < loadTimeoutMs && probe.isLoading
        }
        var firstAckAt: Double?
        var seen = notificationsBefore
        var lastChangeAt = postedAt
        while true {
            let count = probe.notificationCount
            let now = LiveClock.nowMs()
            if count > seen {
                seen = count
                lastChangeAt = probe.lastNotificationMs ?? now
                if firstAckAt == nil { firstAckAt = lastChangeAt }
            }
            let ackMs = firstAckAt.map { max(0, $0 - postedAt) }
            let state = active.withLock {
                (paused: $0.paused, cancelled: $0.cancelled.isSet, generation: $0.executionGeneration)
            }
            if state.generation != generation || state.paused || state.cancelled {
                return .interrupted(ackMs: ackMs)
            }
            if let firstAckAt {
                let rested = betweenKeys || now - lastChangeAt >= settleQuietMs
                    || now - firstAckAt >= settleNoisyMs
                if rested, betweenKeys || !awaitsPage(now) {
                    return .settled(ackMs: ackMs, notifications: seen - notificationsBefore)
                }
            } else if now >= silentDeadline, pagePid == nil || !awaitsPage(now) {
                return .settled(ackMs: nil, notifications: 0)
            }
            try? await Task.sleep(nanoseconds: UInt64(pollMs * 1_000_000))
        }
    }

    private func liveFrontApp() -> (pid: Int32, name: String)? {
        if let provider = liveFrontAppProvider { return provider() }
        if let override = frontAppOverride {
            let expectedPid = withLock { request }?.withLock { $0.expectedPid } ?? 0
            return (expectedPid, override.name)
        }
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        return (app.processIdentifier, app.localizedName ?? app.bundleIdentifier ?? "")
    }

    private func liveFrontAppMatches(expectedName: String, expectedPid: Int32) -> Bool {
        guard let actual = liveFrontApp() else { return false }
        if expectedPid > 0, actual.pid > 0, actual.pid != expectedPid { return false }
        if !expectedName.isEmpty {
            let a = actual.name.lowercased()
            let b = expectedName.lowercased()
            if a != b && !a.contains(b) && !b.contains(a) { return false }
        }
        return true
    }

    private func freshLiveTree(frontPid: pid_t, expectedPid: Int32) throws -> [Element] {
        if let probe = screenProbeOverride {
            return try probe.freshTree(frontPid: frontPid, excludePid: ownPid)
        }
        if let treeFile = treeFileOverride {
            return try parseTreeFile(treeFile)
        }
        return try defaultScreenProbe.freshTree(frontPid: frontPid, excludePid: ownPid)
    }

    private static func center(_ element: Element) -> (x: Double, y: Double) {
        (element.x + element.width / 2, element.y + element.height / 2)
    }

    /// Check one step against the current screen before posting it. Returns
    /// the step on its target's current element and place, plus the tree it
    /// was checked on. A target (or its app) that is not there yet gets
    /// `targetWaitMs` to appear; a target that merely moved is followed.
    private func verifyLiveAction(
        _ action: PlannedAction, active: ActiveRequest,
        expectedName: String, expectedPid: Int32, generation: Int
    ) async throws -> (action: PlannedAction, tree: [Element]?) {
        func checkInterrupted() throws {
            let state = active.withLock {
                (paused: $0.paused, cancelled: $0.cancelled.isSet, generation: $0.executionGeneration)
            }
            if state.generation != generation || state.paused || state.cancelled {
                throw LiveVerifyError.interrupted
            }
        }
        try checkInterrupted()
        // These do not act on the front app's screen. In particular, opening
        // an app must not pay for an AX walk before the launch can start.
        switch action {
        case .open, .openURL, .point, .highlight, .answer, .decline, .ask:
            return (action, nil)
        default:
            break
        }
        let deadline = LiveClock.nowMs() + targetWaitMs
        while true {
            let failure: String
            if !liveFrontAppMatches(expectedName: expectedName, expectedPid: expectedPid) {
                failure = "the front app changed"
            } else if let target = action.targetElement {
                let elements: [Element]
                do {
                    elements = try freshLiveTree(frontPid: pid_t(expectedPid), expectedPid: expectedPid)
                } catch {
                    throw LiveVerifyError.failed("could not read the current screen")
                }
                try checkInterrupted()
                // The walk takes time: the app must still be in front.
                if !liveFrontAppMatches(expectedName: expectedName, expectedPid: expectedPid) {
                    failure = "the front app changed"
                } else if target.menu != nil {
                    // Not in the tree: the menus say whether it is still there.
                    let same = menuCommands(pid: pid_t(expectedPid)).filter { $0.enabled && $0.isSameCommand(as: target) }
                    try checkInterrupted()
                    if same.count == 1 { return (action.retargeted(to: same[0]), elements) }
                    failure = "the menu does not offer \(target.label) now"
                } else {
                    let place = target.isPointed
                        ? (active.agent == nil ? currentPointed(target) : currentUnnamedField(target))
                            .map(Relocation.found) ?? .missing
                        : active.agent != nil ? relocateExactly(target, in: elements) : relocate(target, in: elements)
                    switch place {
                    case .found(let current):
                        // A click on a switch that changed by itself would
                        // undo the very thing that was asked for.
                        if case .click = action, target.on != current.on {
                            throw LiveVerifyError.failed("\(current.label) changed in the meantime")
                        }
                        // Nobody was asked about a dialog that opened since.
                        if case .click = action, current.dialog != target.dialog,
                            agreesToRiskyDialog(current), !agreesToRiskyDialog(target) {
                            throw LiveVerifyError.failed("a dialog opened in the meantime")
                        }
                        return (action.retargeted(to: current), elements)
                    case .ambiguous: failure = "the target moved"
                    case .missing: failure = "the target no longer exists"
                    }
                }
            } else {
                // A key, a scroll or text at the cursor has no target to
                // look up: the right app in front is the whole check.
                return (action, nil)
            }
            if LiveClock.nowMs() >= deadline { throw LiveVerifyError.failed(failure) }
            try? await Task.sleep(nanoseconds: 50_000_000)
            try checkInterrupted()
        }
    }

    /// Why this step must not reach the screen now: macOS asks for a password
    /// or a permission, or the app reads a password where none was seen.
    private func protectedInputRefusal(_ action: PlannedAction, pid: Int32) -> String? {
        switch action {
        case .click, .clickPoint, .press, .type, .scroll, .drag: break
        default: return nil
        }
        let live = screenProbeOverride == nil && treeFileOverride == nil
        if isSystemPromptShowing() {
            return "macOS is asking for a password or a permission. Answer that yourself, then ask again."
        }
        // A password field that says so is handled where it is recognized.
        if live, case .type = action, SystemPrompts.protectsTyping(in: pid_t(pid)),
            !SkyfallCore.focusedFieldIsSecure(pid: pid_t(pid)) {
            return "This app is reading a password. Type that yourself."
        }
        return nil
    }

    /// Whether an agent may hear about this app: it is on the agent's list, if
    /// there is one, and does not hold passwords.
    func mayName(_ app: String?, pid: Int32, to limits: AgentLimits) -> Bool {
        let bundleId = bundleIdentifier(pid: pid)
        return limits.permits(bundleId: bundleId) && !keepsSecrets(name: app, bundleId: bundleId)
    }

    /// A real click or scroll goes to whatever is on top. Pressing through
    /// Accessibility does not, so this is asked only before the mouse is used.
    /// An agent may not know what else is open: see `mayName`.
    private func coveredRefusal(
        _ point: CGPoint, pid: Int32, element: Element?, agent: AgentTask?, to verb: String = "click"
    ) -> LivePostResult? {
        let live = screenProbeOverride == nil && pid > 0
        guard let app = coveringAppProvider?(point)
            ?? (live ? AXActions.appCovering(
                point, pid: pid_t(pid), element: element, ownPid: ownPid, includingMenus: agent != nil
            ) : nil)
        else { return nil }
        let isNamed = agent.map { mayName(app.name, pid: app.pid, to: $0.limits) } ?? true
        return LivePostResult(
            ok: false,
            message: "\(isNamed ? app.name : "Another app") covers the place to \(verb). Move its window aside, then ask again."
        )
    }

    private static let outOfView = LivePostResult(
        ok: false, message: "that control is scrolled out of view: scroll until it shows, then look again"
    )

    private func performLiveAction(
        _ action: PlannedAction, active: ActiveRequest, generation: Int
    ) async -> LivePostResult {
        let result = await performStep(action, active: active, generation: generation)
        await returnMouse(active)
        return result
    }

    /// True for a row of a web page: Slack's "Threads" accepts the press, but
    /// only highlights the row, and nothing tells that from a press that
    /// worked. It gets the mouse click a person would make, and only that:
    /// pressing first and clicking after could do the same thing twice. One
    /// that is scrolled away cannot be clicked, so it is still pressed.
    private func ignoresPress(_ element: Element, pid: pid_t) -> Bool {
        element.role == "AXRow"
            && (webAreaProvider?(element) ?? isInWebArea(element))
            && AXActions.isInView(element, pid: pid)
    }

    private func performStep(
        _ action: PlannedAction, active: ActiveRequest, generation: Int
    ) async -> LivePostResult {
        let input = liveInput()
        // A step takes a moment, and the person may stop or take over in it.
        let goesOn = {
            active.withLock {
                !$0.cancelled.isSet && !$0.paused && $0.executionGeneration == generation
            }
        }
        let pid = active.withLock { $0.expectedPid }
        let liveAX = screenProbeOverride == nil && pid > 0
        if let refusal = protectedInputRefusal(action, pid: pid) {
            return LivePostResult(ok: false, message: refusal)
        }
        switch action {
        case .click(let command, _, _) where command.menu != nil:
            let chosen = menuChooser.map { $0(command) } ?? AXActions.choose(command)
            return LivePostResult(
                ok: chosen, message: chosen ? "chosen" : "\(command.shownName) could not be chosen"
            )
        case .click(let element, let x, let y):
            let point = CGPoint(x: x, y: y)
            clickFeedback?(point)
            if liveAX || elementPresser != nil {
                // Glide the cursor there first so the AX press (which does
                // not move the pointer) still shows where the click lands.
                // Not for an agent: the person may be using the mouse, and
                // Skyfall's own cursor shows the place.
                if active.agent == nil {
                    guard input.easeMouseTo(point, while: goesOn) else { return .interrupted }
                }
                guard goesOn() else { return .interrupted }
                let pressed: Bool
                if ignoresPress(element, pid: pid_t(pid)) {
                    pressed = false
                } else {
                    pressed = elementPresser?(element) ?? AXActions.press(element, pid: pid_t(pid))
                }
                if pressed { return LivePostResult(ok: true, message: "pressed") }
            }
            guard await borrowMouse(active, while: goesOn) else { return .interrupted }
            if active.agent != nil, liveAX, !AXActions.isInView(element, pid: pid_t(pid)) { return Self.outOfView }
            if let refusal = coveredRefusal(point, pid: pid, element: element, agent: active.agent) { return refusal }
            guard input.click(at: point, atOnce: active.agent != nil, while: goesOn) else { return .interrupted }
            return LivePostResult(ok: true, message: "clicked")
        case .clickPoint(let x, let y, let target):
            let point = CGPoint(x: x, y: y)
            clickFeedback?(point)
            if liveAX {
                guard input.easeMouseTo(point, while: goesOn) else { return .interrupted }
                if AXActions.press(at: point, pid: pid_t(pid), label: target) {
                    return LivePostResult(ok: true, message: "pressed")
                }
            }
            guard await borrowMouse(active, while: goesOn) else { return .interrupted }
            if let refusal = coveredRefusal(point, pid: pid, element: nil, agent: active.agent) { return refusal }
            guard input.click(at: point, atOnce: active.agent != nil, while: goesOn) else { return .interrupted }
            return LivePostResult(ok: true, message: "clicked")
        case .press(let combo):
            input.press(combo)
            return LivePostResult(ok: true, message: "pressed")
        case .type(let text, let into):
            if SkyfallCore.isDeniedTypedText(text) {
                return LivePostResult(ok: false, message: "refused to type that command")
            }
            // Asked first: inserting gives the field the focus.
            let hadSelection = liveAX && into.map { AXActions.hasSelection($0, pid: pid_t(pid)) } ?? false
            let inserted = liveAX && into.map { AXActions.insert(text, into: $0, pid: pid_t(pid)) } ?? false
            let forAgent = active.agent != nil && liveAX
            /// The Return after it goes to the field that has the focus.
            let submits = forAgent && active.withLock { $0.planIndex + 1 < $0.plan.count }
            if inserted, !submits { return LivePostResult(ok: true, message: "typed") }
            // Selected text in the field stays selected without a click, and
            // typing replaces it.
            let replaces = !inserted && liveAX && into.map {
                AXActions.selectPassword(in: $0, pid: pid_t(pid))
                    || hadSelection && AXActions.isFocused($0, pid: pid_t(pid))
            } ?? false
            if let into, !replaces, !(forAgent && AXActions.isFocused(into, pid: pid_t(pid))) {
                let c = Self.center(into)
                let point = CGPoint(x: c.x, y: c.y)
                guard await borrowMouse(active, while: goesOn) else { return .interrupted }
                if forAgent, !AXActions.isInView(into, pid: pid_t(pid)) { return Self.outOfView }
                if let refusal = coveredRefusal(point, pid: pid, element: into, agent: active.agent) { return refusal }
                guard input.click(at: point, atOnce: active.agent != nil, while: goesOn) else { return .interrupted }
            }
            if inserted { return LivePostResult(ok: true, message: "typed") }
            guard goesOn() else { return .interrupted }
            input.postText(text)
            return LivePostResult(ok: true, message: "typed")
        case .scroll(let direction, let amount, let at):
            guard await borrowMouse(active, while: goesOn) else { return .interrupted }
            let point: CGPoint?
            if let at {
                if active.agent != nil, liveAX, !AXActions.isInView(at, pid: pid_t(pid)) { return Self.outOfView }
                let c = Self.center(at)
                point = CGPoint(x: c.x, y: c.y)
            } else {
                // No target element: move the mouse to the center of the
                // frontmost app's window so the scroll reaches it.
                if let frontApp = NSWorkspace.shared.frontmostApplication,
                   let frame = frontWindowFrame(pid: frontApp.processIdentifier) {
                    point = CGPoint(x: frame.midX, y: frame.midY)
                } else {
                    point = nil
                }
            }
            // Without a point the scroll goes to where the mouse is.
            if let agent = active.agent, let place = point ?? CGEvent(source: nil)?.location,
                let refusal = coveredRefusal(place, pid: pid, element: at, agent: agent, to: "scroll") {
                return refusal
            }
            input.scroll(direction: direction, amount: max(1, amount), at: point)
            withLock { lastScrollMemory = (direction, amount) }
            return LivePostResult(ok: true, message: "scrolled")
        case .drag(let lines, let element):
            let window = liveAX ? workingWindowFrame(pid: pid_t(pid)) : nil
            guard let frame = visibleFrame(of: element, window: window) else { return Self.outOfView }
            // The last point of the area still belongs to it.
            let onScreen = lines.map { line in
                line.map { CGPoint(
                    x: frame.minX + min($0.x * frame.width, frame.width - 1),
                    y: frame.minY + min($0.y * frame.height, frame.height - 1)
                ) }
            }
            let blocked = { [self] () -> LivePostResult? in
                for start in onScreen.compactMap(\.first) {
                    if let refusal = coveredRefusal(start, pid: pid, element: element, agent: active.agent) {
                        return refusal
                    }
                    if let other = controlOverProvider?(start)
                        ?? (liveAX ? AXActions.controlOver(element, at: start, pid: pid_t(pid)) : nil) {
                        let app = NSRunningApplication(processIdentifier: other.pid)?.localizedName
                        let isNamed = other.pid == pid
                            || active.agent.map { mayName(app, pid: other.pid, to: $0.limits) } ?? true
                        let name = isNamed ? "\u{201C}\(other.name)\u{201D}" : "another control"
                        return LivePostResult(ok: false, message: "a line starts on \(name): keep away from it")
                    }
                }
                return nil
            }
            let checkedAt = withLock { lastPersonInputMs }
            if let refusal = blocked() { return refusal }
            if let start = onScreen.first?.first { await dragCursorShown?(start) }
            // The mouse is over whatever is in front. A drawing takes long
            // enough to switch apps in it, and macOS may keep the keys of
            // ⌘Tab to itself, so no key says so.
            let name = active.withLock { $0.expectedAppName } ?? ""
            let draws = { [self] in
                guard goesOn() else { return false }
                guard !liveFrontAppMatches(expectedName: name, expectedPid: pid) else { return true }
                pause(active, reason: "\(name) is not in front. The agent draws the rest when you go back to it")
                goOnWhenIdle(active)
                return false
            }
            guard await borrowMouse(active, while: goesOn) else { return .interrupted }
            // They may have moved a window since.
            if withLock({ lastPersonInputMs }) != checkedAt, let refusal = blocked() { return refusal }
            guard draws() else { return .interrupted }
            let done = input.drag(onScreen, moved: { dragFeedback?($0) }, while: draws)
            guard done == lines.count else {
                // Resume goes on with the rest and draws no line twice.
                active.withLock {
                    if $0.planIndex < $0.plan.count {
                        $0.plan[$0.planIndex] = .drag(lines: Array(lines[done...]), on: element)
                    }
                }
                return .interrupted
            }
            return LivePostResult(ok: true, message: "drawn")
        case .open(let app):
            let opened: LiveOpenedApp
            if let opener = liveAppOpener {
                opened = await opener(app)
            } else {
                opened = await openApplication(app)
            }
            if opened.ok {
                active.withLock {
                    $0.expectedAppName = app.name
                    if let pid = opened.pid, pid > 0 { $0.expectedPid = pid }
                }
                if screenProbeOverride == nil, let openedPid = opened.pid, openedPid > 0 {
                    treeFreshness.observeApp(pid_t(openedPid))
                    _ = AXActions.waitForWindow(
                        pid: pid_t(openedPid),
                        cancelled: { active.cancelled.isSet }
                    )
                }
            }
            return LivePostResult(
                ok: opened.ok,
                message: opened.message.isEmpty ? "open \(app.name)" : opened.message
            )
        case .openURL(let url, let browser):
            if let browser {
                let opened = liveAppOpener != nil ? await liveAppOpener!(browser) : await openApplication(browser, reopen: false)
                if opened.ok, let openedPid = opened.pid, openedPid > 0 {
                    if screenProbeOverride == nil {
                        _ = AXActions.waitForWindow(pid: pid_t(openedPid), cancelled: { active.cancelled.isSet })
                    }
                    active.withLock {
                        $0.expectedAppName = browser.name
                        $0.expectedPid = openedPid
                    }
                }
            }
            guard let parsed = URL(string: url) else {
                return LivePostResult(ok: false, message: "could not open \(url)")
            }
            // Starting the browser took its time.
            guard goesOn() else { return .interrupted }
            let ok: Bool
            if let opener = liveURLOpener {
                ok = opener(parsed, browser)
            } else {
                ok = await openAddress(parsed, in: browser)
            }
            if ok, active.agent != nil, liveURLOpener == nil { await followBrowser(action, active: active) }
            let place = browser.map { " in \($0.name)" } ?? ""
            return LivePostResult(ok: ok, message: (ok ? "opened " : "could not open ") + url + place)
        case .point, .highlight:
            return LivePostResult(ok: true, message: "shown")
        case .answer, .decline, .ask:
            return LivePostResult(ok: true, message: "finished")
        }
    }

    /// Open an address in `browser`, or in the default browser when the request
    /// named none. A named browser that fails is not replaced by the default
    /// one: the person asked for, and allowed, that very app.
    private func openAddress(_ url: URL, in browser: AppRef?) async -> Bool {
        guard let browser else { return NSWorkspace.shared.open(url) }
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: browser.bundleId) else {
            return false
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        do {
            _ = try await NSWorkspace.shared.open([url], withApplicationAt: app, configuration: configuration)
            return true
        } catch {
            return false
        }
    }

    /// `reopen` brings back the main window of a running app that has none.
    /// Pass false when the caller opens a window itself, as a web address
    /// does: the app would make an empty one first.
    private func openApplication(_ app: AppRef, reopen: Bool = true) async -> LiveOpenedApp {
        if let running = NSWorkspace.shared.runningApplications.first(where: {
            $0.bundleIdentifier == app.bundleId
        }) {
            // AppKit activation must run on the main thread: this path is
            // invoked from a detached task, and activating off the main
            // thread is flaky and can silently fail to switch apps.
            let activate: @Sendable () async -> Bool = {
                await MainActor.run { running.activate(options: [.activateAllWindows]) }
            }
            if !reopen, await activate() {
                return LiveOpenedApp(ok: true, pid: running.processIdentifier, message: "activated")
            }
            // Reopen through LaunchServices so an already-running app with no
            // open windows receives the reopen event and brings back its main
            // window (like clicking its Dock icon). Activation alone only
            // raises the menu bar in that case.
            if let url = running.bundleURL
                ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: app.bundleId)
            {
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.activates = true
                do {
                    let launched = try await NSWorkspace.shared.openApplication(
                        at: url, configuration: configuration
                    )
                    return LiveOpenedApp(
                        ok: true, pid: launched.processIdentifier, message: "activated"
                    )
                } catch {
                    // Fall through to AppKit activation below.
                }
            }
            let ok = await activate()
            return LiveOpenedApp(
                ok: ok,
                pid: running.processIdentifier,
                message: ok ? "activated" : "could not activate"
            )
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app.bundleId) {
            do {
                let running = try await NSWorkspace.shared.openApplication(
                    at: url, configuration: configuration
                )
                return LiveOpenedApp(ok: true, pid: running.processIdentifier, message: "opened")
            } catch {
                return LiveOpenedApp(ok: false, message: "could not open \(app.name) (\(error.localizedDescription))")
            }
        }
        if let urlString = app.url, let url = URL(string: urlString) {
            let ok = NSWorkspace.shared.open(url)
            return LiveOpenedApp(ok: ok, message: ok ? "opened" : "could not open \(app.name)")
        }
        return LiveOpenedApp(ok: false, message: "could not find \(app.name)")
    }

    private func logLiveAction(
        _ action: PlannedAction, active: ActiveRequest, appName: String?, result: String,
        confirmed: ActionLogEntry.Confirmation?
    ) {
        let target: String?
        switch action {
        case .click(let element, _, _): target = element.label
        case .clickPoint(_, _, let name): target = name
        case .type(let text, let into):
            if into?.role == "AXSecureTextField" || SkyfallCore.focusedFieldIsSecure() {
                target = SkyfallCore.PASSWORD_REDACTION
            } else {
                target = into?.label ?? text
            }
        case .scroll(_, _, let at): target = at?.label
        case .drag(_, let element): target = element.label
        case .open(let app): target = app.name
        case .openURL(let url, _): target = url
        case .point(_, _, _, let name): target = name
        case .highlight(let text, _, _, _, _): target = text
        case .press(let combo): target = combo.display
        case .answer, .decline, .ask: target = nil
        }
        let loggedAction: String
        if case .type = action,
            SkyfallCore.focusedFieldIsSecure()
                || (target == SkyfallCore.PASSWORD_REDACTION)
        {
            loggedAction = "type \(SkyfallCore.PASSWORD_REDACTION)"
        } else {
            loggedAction = action.description
        }
        actionLog.record(ActionLogEntry(
            request: active.loggedText, action: loggedAction,
            target: target, app: appName, result: result, confirmed: confirmed
        ))
    }

    private func offerUndo(after action: PlannedAction, active: ActiveRequest, appName: String) {
        let offer: UndoOffer?
        switch action {
        case .type:
            offer = UndoOffer(kind: .typing, label: "Undo typing", shortcut: "⌘Z", appName: appName)
        case .press(let combo):
            if combo.keys == "cmd+w" {
                offer = UndoOffer(kind: .reopenTab, label: "Reopen tab", shortcut: "⌘⇧T", appName: appName)
            } else {
                offer = nil
            }
        case .click(let element, _, _):
            if namesTrash(element.label) {
                offer = UndoOffer(kind: .putBack, label: "Put Back", shortcut: "⌘Z", appName: appName)
            } else {
                offer = nil
            }
        default:
            offer = nil
        }
        withLock {
            undoState = offer.map { ($0, appName, active.info.text) } ?? undoState
            if offer == nil { undoState = nil }
        }
        send(.undoOffer(offer))
    }

    private func beginContinuation(
        _ active: ActiveRequest, text: String
    ) async -> LiveRunOutcome? {
        send(.statusText("Continuing: \(text)"))
        let decision: Decision?
        if let provider = followUpDecisionProvider {
            decision = await provider(text)
        } else {
            decision = await computeFollowUpDecision(text, active: active)
        }
        guard let decision else {
            return .failed("Could not plan the next step: \(text)")
        }
        // A question or a refusal is no step, and skipping it would end the
        // request as done. The planner looks at the whole request instead. A
        // click may be only the first step of this part as well; keys and
        // text placed by rule are all of it ("add 2 and 2").
        let first = decision.actions.first
        let isStep = first.map { !isConversational($0) } ?? false
        var isClick = false
        if case .click? = first { isClick = true }
        active.withLock {
            if !isStep || isClick || decision.stage != .rule { $0.screenFollowUp = true }
            $0.plan = isStep ? decision.actions : []
            $0.planIndex = 0
            $0.decision = decision
            $0.currentTaskText = text
            $0.continuationText = continuationRemainder(decision)
            $0.approvedIndex = nil
            $0.planNeedsConfirm = false
            $0.planIrreversible = false
        }
        return nil
    }

    /// The app the live plan is acting in, and its whole current tree.
    private func liveScreenNow(_ active: ActiveRequest) async -> (target: TargetInfo, elements: [Element])? {
        let expected = active.withLock { ($0.expectedAppName ?? "", $0.expectedPid) }
        let target: TargetInfo
        if let override = targetOverride {
            target = override
        } else if expected.1 > 0 {
            target = TargetInfo(appName: expected.0, pid: expected.1)
        } else {
            target = await TargetReader.read(excludePid: ownPid)
        }
        guard let elements = try? freshLiveTree(frontPid: pid_t(target.pid), expectedPid: target.pid)
        else { return nil }
        return (target, elements)
    }

    private func computeFollowUpDecision(
        _ text: String, active: ActiveRequest
    ) async -> Decision? {
        guard let screen = await liveScreenNow(active) else { return nil }
        var timings = Timings()
        return try? await decide(
            text, elements: screen.elements, frontApp: frontAppInfo(for: screen.target), pid: screen.target.pid,
            timings: &timings
        )
    }

    /// Plan the next step of the goal on the current screen.
    private func planLiveStep(
        _ active: ActiveRequest, goal: String, history: [String], threshold: Double? = nil
    ) async -> LiveNextStep {
        guard let screen = await liveScreenNow(active) else {
            return .blocked("I could not read the screen.")
        }
        guard let model = await readyModel() else {
            return .blocked("The model is not available.")
        }
        guard let planned = try? modelWork.withLock({
            try planNextStep(
                goal: goal, done: history, elements: screen.elements,
                appName: frontAppInfo(for: screen.target)?.name, model: model, threshold: threshold,
                menus: { menuCommands(pid: screen.target.pid) }
            )
        }) else { return .blocked("I could not plan the next step.") }

        func act(_ action: PlannedAction, on element: Element? = nil) -> LiveNextStep {
            .act(Decision(
                task: goal, stage: .model, element: element, p: planned.p,
                // A risky control the user never named waits for a click on
                // Confirm; named ones are confirmed by the executor's rules.
                needsConfirmation: element.map {
                    isHighRisk($0) && !requestNamesElement(task: goal, element: $0)
                } ?? false,
                actions: [action]
            ))
        }
        switch planned.step {
        case .complete:
            return .complete
        case .stuck:
            return .blocked(
                history.last.map(isExploring) == true
                    ? "I looked further down and did not find it."
                    : "I can't tell what comes next. Check whether it is finished."
            )
        case .scroll(let direction, let element):
            return act(.scroll(direction: direction, amount: 1, at: element))
        case .ask(let question):
            return act(.ask(question: question))
        case .click(let element):
            return act(.click(element: element, x: element.center.x, y: element.center.y), on: element)
        case .press(let combo):
            return act(.press(combo))
        case .open(let app):
            return act(.open(app: app))
        case .type(let text, let named):
            if isDeniedTypedText(text) { return .blocked("I won't type that command.") }
            if let named {
                if isSecretField(named.label) {
                    return .blocked("Type passwords yourself.")
                }
                return act(.type(text: text, into: named), on: named)
            }
            let live = treeFileOverride == nil && screenProbeOverride == nil
            let focused = focusedFieldProvider.map { $0() } ?? (live ? focusedField() : nil)
            if focused?.secure == true { return .blocked("Type passwords yourself.") }
            let field = typingField(goal: goal, elements: screen.elements, active: active)
            if field == nil, focused?.isTextInput != true {
                return .blocked("I don't see a field to type in.")
            }
            return act(.type(text: text, into: focused?.isTextInput == true && !isSearch(goal) ? nil : field), on: field)
        }
    }

    /// A first step from the planner when the cascade found none; nil keeps
    /// the cascade's own answer.
    private func firstPlannedStep(
        _ active: ActiveRequest, after decision: Decision, target: TargetInfo
    ) async -> Decision? {
        switch decision.actions.first {
        // Which address was meant is only the user's to say.
        case .ask?, .decline?: if addressQuestion(active.info.text) != nil { return nil }
        default: return nil
        }
        active.withLock {
            $0.expectedAppName = target.appName
            $0.expectedPid = target.pid
        }
        guard case .act(let planned) = await planLiveStep(
            active, goal: active.info.text, history: [], threshold: firstStepThreshold
        ) else { return nil }
        return planned
    }

    private func isSearch(_ goal: String) -> Bool {
        let goalWords = words(goal)
        return goalWords.contains("search") || goalWords.contains("find") || goalWords.contains("look")
    }

    /// Where a planned text goes when no field is focused: the page's search
    /// box for a search, the field just clicked, else the first field that
    /// is not a search box.
    private func typingField(goal: String, elements: [Element], active: ActiveRequest) -> Element? {
        if case .click(let clicked, _, _)? = active.withLock({ $0.lastAction }),
            isTextField(clicked.role), case .found(let current) = relocate(clicked, in: elements) {
            return current
        }
        let search = searchFieldTarget(elements)
        if isSearch(goal), let search { return search }
        return fieldTarget(elements.filter { !words($0.label).contains("search") }, task: goal)
            ?? (isSearch(goal) ? fieldTarget(elements, task: goal) : nil)
    }

    /// After a live plan that was not a complete instant command, re-read
    /// the screen and decide the next step from the original request.
    /// Returns a terminal outcome, or nil when a new plan was installed.
    private func beginScreenFollowUp(_ active: ActiveRequest) async -> LiveRunOutcome? {
        let snapshot = active.withLock {
            (
                goal: $0.goal, history: $0.performedSummaries,
                last: $0.lastActionSignature, changed: $0.lastStepChanged
            )
        }
        let lastStep = snapshot.history.last ?? "the last step"
        send(.statusText("Looking at the screen…"))
        let next: LiveNextStep
        if let provider = screenFollowUpProvider {
            next = await provider(snapshot.goal, snapshot.history)
        } else {
            next = await planLiveStep(active, goal: snapshot.goal, history: snapshot.history)
        }
        // Stopped meanwhile: a question nobody gets to see must not wait for an answer.
        if active.cancelled.isSet { return .stopped }
        let decision: Decision
        switch next {
        case .complete:
            return snapshot.changed == false
                ? .blocked("I did \u{201C}\(lastStep)\u{201D}, but the screen did not change.")
                : .done
        case .blocked(let reason):
            return .blocked(reason)
        case .act(let planned):
            decision = planned
        }
        guard let first = decision.actions.first else {
            return .blocked("I could not plan the next step.")
        }
        switch first {
        case .decline(let reason):
            return .blocked(reason)
        case .answer:
            send(.proposedAction(ProposedAction(
                action: first, p: decision.p, stage: decision.stage,
                needsConfirmation: false
            )), for: active)
            send(.statusText(actionSummary(first)))
            return .done
        case .ask(let question):
            noteQuestion(
                question, label: decision.element?.label, goal: snapshot.goal, history: snapshot.history
            )
            send(.proposedAction(ProposedAction(
                action: first, p: decision.p, stage: decision.stage,
                needsConfirmation: false
            )), for: active)
            send(.statusText(question))
            return .asked
        default:
            break
        }
        if let last = snapshot.last, liveActionSignature(first) == last,
            !isRepeatableStep(first) || snapshot.changed == false {
            return .blocked(
                "I did \u{201C}\(lastStep)\u{201D} and can't tell what comes next. Check whether it is finished."
            )
        }
        active.withLock {
            $0.plan = decision.actions
            $0.planIndex = 0
            $0.decision = decision
            $0.currentTaskText = snapshot.goal
            $0.continuationText = continuationRemainder(decision)
            $0.approvedIndex = nil
            // Opening an app is only ever flagged for a later step, and that
            // step asks for itself.
            var flagged = decision.needsConfirmation
            if case .open = first { flagged = false }
            $0.planNeedsConfirm = flagged
            $0.planIrreversible = flagged
        }
        send(.proposedAction(ProposedAction(
            action: first, p: decision.p, stage: decision.stage,
            needsConfirmation: confirms(active) && decision.needsConfirmation
        )), for: active)
        send(.statusText(actionSummary(first)))
        return nil
    }

    private func handleLiveOutcome(
        _ outcome: LiveRunOutcome, active: ActiveRequest
    ) async {
        switch outcome {
        case .done:
            finish(active, .completed, seal: "live-done", events: [.progress(1.0), .statusText("Done")])
        case .asked:
            finish(active, .completed, seal: "live-asked", events: [.progress(1.0)])
        case .paused, .waitingConfirmation, .superseded:
            break
        case .stopped:
            finish(active, .cancelled, seal: "live-stopped")
        case .rateLimited:
            finish(active, .cancelled, seal: "live-rate-limit", events: [
                .statusText("Stopped — limit of \(LIVE_MAX_ACTIONS_PER_REQUEST) actions per request. Please make a new request.")
            ], explanation: ProposedAction(
                kind: .ask, p: nil, needsConfirmation: false, stage: .rule,
                question: "I reached the limit of \(LIVE_MAX_ACTIONS_PER_REQUEST) actions for one request. Please make a new request."
            ))
        case .blocked(let reason):
            finish(active, .cancelled, seal: "live-blocked", events: [
                .statusText("Stopped — \(reason)")
            ], explanation: ProposedAction(
                action: .decline(reason: reason), p: nil, stage: .model, needsConfirmation: false
            ))
        case .verificationFailed(let reason) where active.agent != nil:
            await handleLiveOutcome(.blocked("\(reason). Look again."), active: active)
        case .verificationFailed(let reason):
            finish(active, .cancelled, seal: "live-verify-failed", events: [
                .statusText("Stopped — \(reason). Try again?")
            ], explanation: ProposedAction(
                kind: .ask, p: nil, needsConfirmation: false, stage: .rule,
                question: "The screen changed (\(reason)). Say the request again to retry."
            ))
        case .failed(let message):
            finish(active, .failed, seal: "live-failed", events: [.error(message)])
        }
    }

    // MARK: Timeline seams (round 10: the WAV-replay bench, the app renderer)

    /// Load the voice engine without starting the mic (bench / WAV replay).
    public func prepareVoice() async throws {
        try await startVoiceSession()
    }

    /// Load the language model in the background (round 11, section D): the
    /// app calls this when listening starts, so the first request after a
    /// fresh launch finds the model already there.
    public func warmModel() {
        let root = modelsRoot
        let started = withLock { () -> Bool in
            if warmedModel != nil || warmingModel { return false }
            warmingModel = true
            return true
        }
        guard started else { return }
        Task.detached(priority: .userInitiated) { [weak self] in
            let loaded = try? spawnModel(
                model: root.appendingPathComponent(SkyfallCore.LITERT_MODEL_FILENAME),
                litertLib: nil, dispatchDir: nil
            )
            guard let self else { return }
            withLock { self.warmedModel = loaded; self.warmingModel = false }
        }
    }

    /// Apply a change in `ModelSettings`. The session keeps its model, which
    /// loads again in place: a step that is running finishes first, and the
    /// next one waits for the load. A model made later reads the setting itself.
    @discardableResult
    public func reloadModel() -> Task<Void, Never> {
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            var model = modelOverride
            if model == nil { model = await warmedModelOrWaiting() }
            // A failed load is tried again, and reported, by the next request.
            modelWork.withLock { try? model?.setSpeculativeDecoding(ModelSettings().fasterAnswers) }
        }
    }

    /// The warm-loaded model, waiting while the load is still in flight.
    /// `nil` when no warm load was started or it failed: the cascade then
    /// spawns its own and reports the error as it always did.
    private func warmedModelOrWaiting() async -> (any Model)? {
        while true {
            // Both at once: a load that ends between two looks is not missed.
            let (model, isWarming) = withLock { (warmedModel, warmingModel) }
            if model != nil || !isWarming { return model }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    /// Round 11b item 6: settle the warm load and drop the model. The bench
    /// exits right after the last clip; a warm model - loaded or still
    /// loading - tearing down inside process exit raced it and aborted
    /// (Abort trap: 6).
    public func finishWarming() async {
        _ = await warmedModelOrWaiting()
        withLock { warmedModel = nil }
    }

    /// Feed one 16 kHz mono chunk as if the mic produced it (bench / WAV
    /// replay): the level and the samples go through the real mic path.
    public func injectAudio(samples: [Float]) {
        var sum = 0.0
        for sample in samples { sum += Double(sample) * Double(sample) }
        let rms = sqrt(sum / Double(max(1, samples.count)))
        handleMic(samples: samples, rms: rms)
    }

    /// The audio feed ended (mic off, or a replay finished): flush the VAD's
    /// buffered tail so a segment that never saw its silence threshold still
    /// closes - a replayed fixture can end before the 300 ms of silence the
    /// VAD waits for - and a fragment held from here on can no longer be
    /// joined (round 11b item 7).
    public func endOfAudio() async {
        withLock { audioEnded = true }
        if let feeder = withLock({ voiceFeeder }) {
            await feeder.drain()
        }
        await flushVoiceSession()
        // A held fragment with no more audio to join goes through as a
        // request (round 10b item 1) - after the flushed segment above.
        releaseHeldFragment(onlyIfQuiet: false)
    }

    /// The last decision a short follow-up may refer back to (round 11).
    private struct FollowUpRecord {
        var task: String
        var targetLabel: String?
        var targetApp: String?
        var atMs: Double
    }
    private var followUpRecord: FollowUpRecord?

    // Round 11, section D: the model a warm load produced, and whether a
    // load is still in flight, so the first request after a fresh launch does
    // not pay the model load.
    private var warmedModel: (any Model)?
    private var warmingModel = false
    /// When non-nil, decoded finals are collected for `--real-check` instead
    /// of being routed as requests.
    private var voiceCheckFinals: [String]?

    /// The kept decision as a context with its age, for the cascade's
    /// follow-up rule. `nil` when the record is absent or stale.
    private func currentFollowUpContext() -> FollowUpContext? {
        if let previousRequestOverride { return previousRequestOverride }
        let record = withLock { followUpRecord }
        guard let record else { return nil }
        let ageMs = uptimeMs() - record.atMs
        guard ageMs <= SkyfallCore.FOLLOW_UP_WINDOW_MS else { return nil }
        return FollowUpContext(
            task: record.task, targetLabel: record.targetLabel,
            targetApp: record.targetApp, ageMs: ageMs
        )
    }

    /// The label of the decision's first click or open, for the context.
    private static func followUpTargetLabel(_ decision: Decision) -> String? {
        guard let action = decision.actions.first else { return nil }
        switch action {
        case .click(let element, _, _): return element.label
        case .open(let app): return app.name
        case .openURL(let url, _): return url
        case .point(_, _, _, let target): return target
        default: return nil
        }
    }

    /// Clear the voice state between replayed files (bench): VAD buffers,
    /// pending speech, partials, and any unfinished timeline.
    public func resetVoiceState() async {
        vadDebugLog("reset")
        withLock {
            pendingSpeech.removeAll()
            partialDecoding = false
            partialGeneration += 1
            lastPartialMs = uptimeMs()
            lastSpeakingMs = 0
            speechBuffered = false
            timeline = nil
            audioSamplesProcessed = 0
            lastPartialText = nil
            samePartialCount = 0
            earlyEndpointTriggered = false
            speculativeJob?.task.cancel()
            speculativeJob = nil
            heldFragment = nil
            audioEnded = false
            clearQuestionLocked()
            followUpRecord = nil
        }
        await resetVoiceSession()
    }

    /// The completed utterance timelines, in order (bench / debug).
    public var completedTimelineRecords: [UtteranceRecord] {
        withLock { completedTimelines }
    }

    /// The renderer (the app's panels, the bench's event consumer) has shown
    /// the proposal: the timeline records the handoff and seals.
    public func notePreviewRendered() {
        withLock {
            guard let timeline, timeline.previewSent, timeline.previewShownMs == nil,
                !timeline.sealed
            else {
                vadDebugLog("rendered: no-op (sent=\(timeline?.previewSent ?? false) shown=\(timeline?.previewShownMs ?? -1))")
                return
            }
            timeline.previewShownMs = timeline.mark(uptimeMs())
            // A live plan is still acting (or waiting for its confirmation):
            // keep the timeline open until the plan finishes so the AX
            // acknowledge lands on this utterance.
            if policyValue != .showOnly, request != nil {
                return
            }
            sealTimelineLocked(reason: "rendered")
        }
    }

    /// Seal the current timeline into a record (under the lock). A proposal
    /// whose renderer has not reported yet gets one grace period; the grace
    /// seal records whatever anchors exist.
    private func sealTimelineLocked(
        target: UtteranceTimeline? = nil, reason: String = "?", force: Bool = false
    ) {
        guard let timeline = target ?? self.timeline, !timeline.sealed else { return }
        vadDebugLog("seal via \(reason): sent=\(timeline.previewSent) shown=\(timeline.previewShownMs ?? -1)")
        if !force && timeline.previewSent && timeline.previewShownMs == nil {
            guard !timeline.graceScheduled else { return }
            timeline.graceScheduled = true
            // The grace seals this timeline, not whatever is current when it
            // fires: the next file may already have started its own.
            let pending = timeline
            Task.detached { [weak self] in
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                self?.withLock { self?.sealTimelineLocked(target: pending, reason: "grace") }
            }
            return
        }
        timeline.sealed = true
        vadDebugLog(
            "sealed [\(reason)]: speech=\(timeline.speechStartMs ?? -1) end=\(timeline.speechEndMs ?? -1) "
                + "endpoint=\(timeline.endpointMs ?? -1) final=\(timeline.finalMs ?? -1) "
                + "preview=\(timeline.previewShownMs ?? -1)"
        )
        let record = timeline.makeRecord(textEnabled: StageLog.shared.textEnabled)
        completedTimelines.append(record)
        if self.timeline === timeline { self.timeline = nil }
        StageLog.shared.record(record)
    }

    // MARK: Voice check (--real-check): a fixture WAV through VAD + ASR

    /// Feed one 16 kHz mono WAV through the voice stack without the mic and
    /// return the joined transcripts of its segments.
    public func voiceCheck(wav: URL) async throws -> String {
        try await startVoiceSession()
        let samples = try WavFile.readMono16k(wav).samples
        withLock { voiceCheckFinals = [] }
        var offset = 0
        while offset < samples.count {
            // 100 ms at a time, like the microphone tap delivers it.
            let end = min(offset + 1600, samples.count)
            injectAudio(samples: Array(samples[offset..<end]))
            offset = end
        }
        await endOfAudio()
        let joined = withLock { () -> String in
            let text = (voiceCheckFinals ?? []).joined(separator: " ")
            voiceCheckFinals = nil
            return text
        }
        await resetVoiceState()
        return joined
    }
}
