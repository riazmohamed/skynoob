import AppKit

// The direct path: hear the request, look at the screen, ask the model, do what it says.
// Nothing in here judges, filters or refuses an action.

/// Hears the request as it is spoken and starts on it before the sentence ends. Speech, looks at the screen, model calls and actions overlap:
/// a plan made from earlier words is used only if the words still stand and nothing has been done since its screenshot; otherwise it is dropped and remade.
@MainActor package final class DirectAgent {
    package enum Status: Equatable, Sendable {
        case listening, heard(String), working(String), asking(String), finished(String), failed(Issue), yielded, stopped
    }
    package enum Source: String, Sendable { case voice, typed, simulated }

    let brain: any Brain
    let hands: any Acting
    package var vision: Eyes?
    var layout = ScreenLayout.current
    var lastResult: String?
    /// Why the request in hand is being tried again and again, until an answer comes.
    package internal(set) var trouble: String?
    package func useTools(_ tools: DesktopTools) {
        catalog = { tools.catalog }
        extensionTool = { call, _ in try await tools.run(call) }
    }
    var catalog: () -> String = { "" }
    /// Pages are read from a sharp picture of the window worked in, not from the small one the model is sent.
    package func readPages(with eyes: Eyes) {
        takesPage = { shot in
            let window = (shot.controls.first(where: \.receivesKeys) ?? shot.controls.first)?.window
            return await eyes.picture(of: window?.bounds.intersection(shot.bounds) ?? shot.bounds)
        }
        readsPage = { await eyes.words(on: $0, in: $1) ?? [] }
    }
    var extensionTool: (@MainActor (ToolCall, Int) async throws -> String)?

    func checkRun(_ generation: Int) throws {
        try Task.checkCancellation()
        guard generation == runner, busy else { throw CancellationError() }
    }
    func execute(_ call: ToolCall, source: Shot?, bytes: Int, generation: Int) async throws -> String {
        try checkRun(generation)
        switch call.name {
        case .file: return try memory.file(call.arguments, bytes: bytes, task: &current)
        case .input:
            let result = try await hands.perform(.tool(call))
            try checkRun(generation)
            return result
        case .copyRegion:
            guard let source else { throw Issue("Screen image unavailable") }
            return try source.copyRegion(call, to: .general)
        case .inspect:
            let data = try await hands.perform(.tool(call))
            try checkRun(generation)
            lastResult = data.clipped(262_144)
            return try lastResult?.page(offset: 0, bytes: bytes) ?? ""
        case .result:
            guard let lastResult else { throw Issue("No result in this request") }
            return try lastResult.page(offset: call.arguments.integer("offset"), bytes: bytes)
        case .watch: throw Issue("Watch requires a fresh picture")
        case .display, .zoom, .full:
            guard let vision, let source else { throw Issue("Screen tools unavailable") }
            hands.releaseInputs()
            return try vision.select(call, from: source)
        case .invalid: throw Issue("Use tool NAME followed by one JSON object on the same line")
        default:
            guard let extensionTool else { throw Issue("Tool unavailable") }
            let data = try await extensionTool(call, bytes)
            try checkRun(generation)
            lastResult = data
            return try data.page(offset: 0, bytes: bytes)
        }
    }
    let eyes: @Sendable () async throws -> Shot
    /// Waits for the screen to finish reacting to the last step (when it began, and what it was). Nil keeps the fixed pause.
    let calm: (@Sendable (Double, Settle) async -> Void)?
    let report: (Status) -> Void
    let quiet: Duration
    let lull: Duration
    /// How long unfinished words must stand still before a plan for the whole request is believed. Nil believes it as soon as it is asked.
    let sure: Double?
    let rounds: Int?
    /// Seconds of real silence at the microphone after which the request is put to the model as finished, ahead of the lull. Nil leaves it to the lull.
    let pause: Double?
    /// How long the words must also have stood still by then: the recogniser goes on revising its last words for a moment after the voice stops.
    let steady: Double
    /// What the microphone hears apart from words: whether anyone is making sound.
    package var hearing: Hearing?
    /// Plain requests carried out on this Mac without a model, when it is certain what is meant.
    package var shortcuts: (any Shortcuts)?
    /// Asked once the screen has had its time after a click: true when nothing on it looks any different.
    package var missed: (@Sendable () async -> Bool)?
    /// Asked just before a click: whether what its picture showed there has gone. `first` when nothing else was done from that picture.
    package var gone: (@Sendable (CGPoint, Shot, _ first: Bool) async -> Bool)?
    /// Asked while a question is out after a step: whether the screen has turned into something else since its picture.
    package var turned: (@Sendable (Shot) async -> Bool)?
    /// Carries out a pause that may end before its time, once what it waited for has come and nothing is planned after it (`last`). Nil keeps every pause whole.
    package var ripen: (@Sendable (Double, _ last: @escaping @Sendable () async -> Bool) async throws -> Void)?
    /// The windows on show, front first. When set, a click planned from a picture gets one new look if another window lies there by now, or it has moved.
    var windows: (@MainActor () -> [WindowKey])?
    package func watchWindows() { windows = { WindowKey.desktop() } }
    static let unmoved = "; nothing on the screen has changed since, so it may have missed, need a moment, or have nothing to show"
    /// When the request was last taken as finished, what ended it, and whether that rests on silence alone so far.
    var settledAt: Double?, endedBy = "", provisional = false
    var withdrawn = 0, endpointMs: Int?
    /// The talk key was let go: the request ended there, whatever the recogniser is still catching up on.
    var released: Double?
    var screen: (any ScreenWriting)?
    // Only the last stretch of dictation is revisable. Earlier instructions survive changes of input method.
    var instructions = ""
    var speechThrough = -Double.infinity
    var fragments = [Fragment]()
    var words = ""
    var settled = false
    /// A lone "stop", "cancel" or "wait" may be forming; nothing new runs until it settles.
    var held = false
    /// Audio time at which a lone "stop" began. Speech that began before it is over: a late or revised transcript of it
    /// (two recognisers do not report in order) must not undo the stop or start the work again.
    var cut: Double?
    var settle: Task<Void, Never>?
    // Immediate work can report status, be cancelled or finish before Task.immediate returns its handle.
    @MainActor final class Job {
        var task: Task<Void, Never>? { didSet { if cancelled { task?.cancel() } } }
        private var cancelled = false
        var isCancelled: Bool { cancelled || task?.isCancelled == true }
        func cancel() { cancelled = true; task?.cancel() }
    }
    var job: Job?
    var runner = 0
    final class RunStats {
        let began = Marks.now
        var lines = [String]()
        var looks = 0, dropped = 0, actions = 0, failed = 0, local = 0
        var firstAction: Double?, basis: Double?
        var skipShortcut = false, skippedLooks = 0
        var steps = [StepRecord]()
        let loop = Marks()
        var questions = [(capture: Marks, model: Marks, task: Task<Void, Never>?, note: LookNote)]()
        var usage = Marks.Use(), reports = 0
        func total(_ mark: Marks) {
            loop.include(mark)
            if mark.skippedModel.withLock({ $0 }) { skippedLooks += 1 }
            let use = mark.use
            guard use.reported else { return }
            reports += 1
            usage.input += use.input; usage.cached += use.cached; usage.output += use.output; usage.cost += use.cost
        }
        func trim() {
            if lines.count > 64 { lines.removeFirst(lines.count - 64) }
            // Keep recent per-attempt detail, not every completed model task and screenshot.
            while questions.count > 32 {
                let older = questions.removeFirst()
                total(older.capture); total(older.model)
            }
        }
    }
    struct Parked {
        var task: MemoryTask
        var steps: [String] = []
        var result: String?
        var stats: RunStats?
        var target: pid_t?
        var recovering = false
        var writerContinuation = false
        var decisionContinuation = false
        var update: Turn.Update?
        var navigationCheck = false
        var trail = ActionTrail()
        var first: Double?, last: Double?
    }
    var parked = [String: Parked]()
    var priority: String?
    var stats: RunStats?
    var done = [String]()
    let work = SessionWork()
    var fresh = false, restarted = false
    /// Why the words are not simply the ones before with more added, for the run log.
    var news: String?
    var recovering = false
    var writerContinuation = false
    /// The words the last step was planned for.
    var plannedFor = ""
    var decisionContinuation = false
    var nextLook: Step.NextLook?
    package var recoveryEyes: (@Sendable () async throws -> Shot)?
    var recentPlaces = [String]()
    var lastClick: Turn.Click?
    var lastRead: CGPoint?
    var update: Turn.Update?
    var navigationCheck = false
    var trail = ActionTrail()
    package var memory = SessionMemory()
    let sizing: ContextPlan
    var contextWindow: Int { sizing.profile.window }
    var current = MemoryTask("", source: "voice")
    var active = true
    var activation = UUID()
    var asked: (id: UUID, at: Double)?
    var answer: String?
    var source = Source.voice
    /// The current words have already had their run; a late re-send of the same speech must not start another.
    var ran = false
    var firstWord: Double?, lastWord: Double?, finalHeard: Double?, wordsAt: Double?
    /// Experiment: carries out `scrollto` on this Mac. Without it the step fails and the model scrolls and looks itself.
    package var seeker: (any Seeker)?
    /// The settle before the next look goes by the plan's last step rather than by any step in it (`Tuning.tail`).
    package var settlesByLastStep = true
    /// Take a one-off picture for a writer check instead of the stream's newest frame.
    package var freshChecks = false
    /// Off: a restart always takes its own slower picture, as it did before.
    package var quickRestart = true
    /// Off: the look after going back or forward takes its own slower picture, as it did before.
    package var quickHistory = true
    /// A job is seen through to its end (`Tuning.whole`): a `done` that may only be a progress report is checked once before it ends anything.
    package var seesThrough = false
    /// Steps planned and not begun, and a question they have not answered, outlast an interruption (`Tuning.keeps`).
    package var keepsWork = true
    var inHand: Thought?, taken = 0, owed = [Step]()
    /// An answer once shown is neither checked without cause nor worded again (`Tuning.stands`).
    package var answersStand = true
    /// A job that is stuck, or did nothing, says so before it ends, and an answer stays beside its question (`Tuning.stuck`).
    package var saysWhy = true
    /// A follow-up comes with everything the last longer jobs did, not only their last steps (`Tuning.deeds`).
    package var knowsDeeds = true
    /// The writer is told what the pages it has left in this request showed.
    package var recallsPages = true
    /// How a page is photographed and read. Without them none is kept.
    var takesPage: Glances.Taker?, readsPage: Glances.Reader?
    /// What the owner wants kept to in every request, in their own words.
    package var standing = ""
    /// The language they were last heard in.
    var tongue = "en"
    /// With the language to answer in when they speak one other than English. English requests go out exactly as before.
    var rules: String {
        guard source != .typed, tongue != "en", let name = Locale(identifier: "en").localizedString(forLanguageCode: tongue) else { return standing }
        let line = "The user speaks \(name). Write answers and questions to them in \(name)."
        return standing.isEmpty ? line : line + "\n" + standing
    }
    /// The words the Mac has been playing, when they are listened to.
    package var playing: (() -> String)?
    /// More words have come: the next look can be made ready while they talk.
    package var anticipate: (() -> Void)?
    /// How the short waits of the loop are timed.
    package var beat = Pause()
    /// Ask about the words so far while more are still arriving (`Tuning.ahead`).
    package var asksAhead = true
    /// Work goes on while they talk: each step as soon as it has been said, kept when more words follow, put right when those take it back (`Tuning.during`).
    package var during = false
    /// What is out goes on when they speak again after a pause or their words are put right (`Tuning.onward`).
    package var onward = true
    /// Real silence ends the request only once the recogniser has reported since the voice stopped (`Tuning.caught`).
    package var waitsForWords = false
    /// The wait before a plan is believed counts from when the voice stopped, once the recogniser has reported since (`Tuning.silence`).
    package var countsFromVoice = false
    var reportedAt: Double?
    package var creditsQueuedWait = true
    package var wakeOnCommand = true
    /// For checking by hand: each step and what came of it, as the model will be told.
    package var trace: ((String) -> Void)?
    package var record: ((RunRecord) -> Void)?
    package internal(set) var timings: String?
    package var busy: Bool { job != nil }
    var clock: Double { ProcessInfo.processInfo.systemUptime }

    package init(brain: any Brain, hands: any Acting, eyes: @escaping @Sendable () async throws -> Shot, calm: (@Sendable (Double, Settle) async -> Void)? = nil,
                 quiet: Duration = .milliseconds(300), lull: Duration = .milliseconds(450), sure: Duration? = nil,
                 pause: Duration? = nil, steady: Duration? = nil, rounds: Int? = nil,
                 status: @escaping (Status) -> Void) {
        func seconds(_ duration: Duration) -> Double { Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18 }
        self.sure = sure.map(seconds); self.pause = pause.map(seconds)
        self.steady = steady.map(seconds) ?? (pause.map(seconds) ?? 0) / 2
        sizing = brain.contextPlan ?? ContextPlan(ModelContext())
        self.brain = brain; self.hands = hands; self.eyes = eyes; self.calm = calm; self.quiet = quiet; self.lull = lull; self.rounds = rounds; report = status
    }
    package func useScreen(_ value: ScreenInk) {
        screen = value
        value.onCloseQuestion = { [weak self] in self?.yield() }
    }

    static func text(_ parts: some Sequence<Fragment>) -> String {
        parts.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }
    func reset() {
        fragments.removeAll(); instructions = ""; words = ""; settled = false; held = false; done = []; recovering = false; writerContinuation = false; plannedFor = ""; ran = false
        nextLook = nil; decisionContinuation = false; trail = ActionTrail()
        update = nil; navigationCheck = false; lastRead = nil
        fresh = false; restarted = false; news = nil; asked = nil; answer = nil; firstWord = nil; lastWord = nil; finalHeard = nil; wordsAt = nil; reportedAt = nil
        settledAt = nil; endedBy = ""; provisional = false; withdrawn = 0; endpointMs = nil; released = nil
        inHand = nil; owed = []
    }
    package var questioning: Bool { asked != nil && (!settled || (answer ?? "").isEmpty) }
    package var sleeping: Bool { work.quietUntil != nil || questioning || current.state == .reconnecting || work.checks[current.id] != nil }
}
