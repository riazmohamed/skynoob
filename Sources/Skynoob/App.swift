import Agent
import AppKit
import AVFoundation
import Carbon.HIToolbox
import ServiceManagement

@main @MainActor final class App: NSObject, NSApplicationDelegate {
    private var practiceApp: PracticeApp?
    private var setup: Setup?
    var mic: MicPanel?
    lazy var ink = ScreenInk(avoiding: mic)
    var agent: DirectAgent?
    private var library: DesktopTools?
    var tokenServer: MCPServer?
    var tools: DesktopTools {
        if let library { return library }
        let library = DesktopTools(defaults: isolated ? nil : defaults, temporary: memory.temporary)
        library.onAdded = { [weak self] name, server in
            let status = server ? "\(name) added · off" : "Skill added · \(name)"
            self?.mic?.notice(status, warning: false, fix: server ? .servers : .skills)
        }
        self.library = library
        return library
    }
    var testingServer: Task<Void, Never>?
    private var saved: SessionMemory?
    var temporary: SessionMemory?
    var isolated: Bool {
        diagnostics || CommandLine.words.contains("--temporary") || CommandLine.words.contains("--do") ||
        CommandLine.words.contains("--speak") || (scripted && !CommandLine.words.contains("--saved-session"))
    }
    var memory: SessionMemory {
        if let temporary { return temporary }
        if !isolated, !defaults.bool(forKey: "temporarySession") {
            if let saved { return saved }
            do {
                let value = try SessionMemory.local()
                value.warning = { [weak self] text in self?.mic?.notice(text) }
                saved = value
                return value
            } catch { mic?.notice("Saved sessions unavailable. Using a temporary session.") }
        }
        let value = SessionMemory()
        temporary = value
        return value
    }
    private var hands: Hands?
    private var eyes: Eyes?
    private var preparing: Task<Void, Never>?
    private var warming: Task<Void, Never>?
    let tuning = Tuning(CommandLine.value("--tune") ?? "")
    private var talkKeys = [Any]()
    private var hearing: Hearing?
    var vocabulary = Vocabulary()
    private var sound: MacSound?
    private var hearsMac: Bool { tuning.sound || (!isolated && defaults.bool(forKey: "hearMac")) }
    private lazy var startKey = HotKey(1) { [weak self] in self?.toggleListening() }
    private lazy var yesKey = HotKey(2) { [weak self] in self?.sayYes() }
    private var offering: Task<Void, Never>?
    private lazy var recorder = TaskRecorder { [weak self] text in self?.mic?.notice(text) }
    private var records: Bool { defaults.bool(forKey: "recordTasks") && !scripted }
    /// ChatGPT's faster speed, which uses more of the plan.
    var fast: Bool { defaults.object(forKey: "fastReplies") as? Bool ?? true }
    var talkKey: Bool { tuning.talk || defaults.bool(forKey: "talkKey") }
    var speech: SpeechInput?
    var session: Task<Void, Never>?
    private var monitor: Any?
    private var localMonitor: Any?
    var lastTiming: String?
    private var scripted = false
    var followUps = CommandLine.values("--then")
    private var logging = false
    var showControlSettings = false
    private var screenAccess = ScreenAccess()
    var visionEnabled: Bool { screenAccess.enabled() }
    var openRouterKey: String?
    private var login: Task<Void, Never>?
    let defaults = UserDefaults.standard
    lazy var updater = Updater(store: defaults, busy: { [weak self] in self?.agent?.busy == true || self?.speech != nil },
                                       notice: { [weak self] title, detail in self?.mic?.notice(title, detail: detail, warning: false, pending: title.hasSuffix("…")) })
    lazy var guide = DropGuide(busy: { [weak self] in self?.agent?.busy == true || self?.speech != nil }, reopen: { [weak self] in self?.reopen() })
    var diagnostics: Bool { CommandLine.words.contains("--diagnostics") }
    // `gpt` (the ChatGPT login alone), `openrouter` (the same model, paid for, once agreed to), or `model:` and the name of an added model. Older: a Decisions picker's own name, meaning that picker with GPT.
    var pick: String { CommandLine.value("--brain") ?? defaults.string(forKey: "brain") ?? "gpt" }
    /// The decision model beside the writer: a preset or an OpenRouter model ID.
    var picker: String? { CommandLine.value("--picker") ?? defaults.string(forKey: "picker") }
    var chosen: ModelChoice? { pick.hasPrefix("model:") ? ModelStore.load().first { $0.name == pick.dropFirst(6) } : nil }
    func decisionModel(signedIn: Bool, added: Bool? = nil) -> DecisionModel? {
        // A named model that is no longer in the list, or cannot be reached, counts as no model, as it did before.
        let none = !(added ?? (chosen != nil)) && pick.hasPrefix("model:")
        return DecisionModel.selected(none ? "gpt" : pick, picker: picker, hasKey: openRouterKey != nil, signedIn: signedIn)
    }

    static func main() {
        // Asked by the running app, which may not hear of a permission it was given since it started.
        if CommandLine.words.contains("--allowed") { print(Need.report()); return }
        let app = NSApplication.shared
        let delegate = App()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        Link.removeOldCache()
        if let folder = CommandLine.value("--art") {
            // Draws the icon and the disk image's background for build.sh and dmg.sh, then quits.
            do { try Pictures.write(to: URL(fileURLWithPath: folder)) }
            catch { print("skynoob: \(error.localizedDescription)"); fflush(stdout); exit(1) }
            exit(0)
        } else if let mode = CommandLine.value("--update") {
            // `--update check|stage|install|report` walks the update path and prints it. It reads no key and shows no window.
            Updater.probe(mode)
        } else if CommandLine.words.contains("--practice") {
            // The setup's practice calendar, opened by the setup as a separate process.
            practiceApp = PracticeApp()
            practiceApp?.show()
        } else {
            mic = MicPanel(owner: self)
            // A measuring run has nothing to show, and its orb would lie over the one in use.
            if CommandLine.value("--probe") == nil { mic?.orderFrontRegardless() }
            Task.detached(priority: .utility) { await Eyes.wakeReader() }
            if runCheck() { return }
            // First launch, a permission it cannot work without gone missing, or `--setup [step]` to see it again.
            // Nothing is read from the Keychain until the setup reaches its model step.
            let scripts = ["--say", "--do", "--speak", "--listen"].contains { CommandLine.words.contains($0) }
            let opening = SetupStep.opening(onboarded: defaults.bool(forKey: "onboarded"), allowed: Setup.allowed,
                                            returning: defaults.bool(forKey: "setupReturning"), saved: defaults.string(forKey: "setupStep"))
            if !scripts, CommandLine.words.contains("--setup") || opening != nil { beginSetup(at: opening); return }
            openRouterKey = OpenRouterKey.load()
            // `--say "open Notes"` runs one typed request and quits; used to check the whole path without a microphone.
            let typed = CommandLine.words.firstIndex(of: "--say").map { $0 + 1 }.flatMap { CommandLine.words.indices.contains($0) ? CommandLine.words[$0] : nil }
            if let request = typed ?? (CommandLine.words.contains("--do") ? "replay" : nil) {
                scripted = true; logging = true
                guard start(listening: false) else { print("skynoob: not ready"); fflush(stdout); NSApp.terminate(nil); return }
                Task { [weak self] in await self?.prepare(); self?.agent?.replace(request) }
            } else if let flag = CommandLine.words.firstIndex(of: "--speak"), CommandLine.words.indices.contains(flag + 1) {
                // Simulated speech with the rhythm measured from the real recognisers: words are spoken at talking speed, but the transcript
                // updates every 0.3 s (first after 0.85 s, final 1.5 s after the last) on the dictation engine, and about once a second on the other.
                scripted = true; logging = true
                guard start(listening: false) else { print("skynoob: not ready"); fflush(stdout); NSApp.terminate(nil); return }
                let spoken = CommandLine.words[flag + 1].split(separator: " ").map(String.init)
                Task { [weak self] in
                    await self?.prepare()
                    let began = ProcessInfo.processInfo.systemUptime, pace = 0.33, fast = self?.tuning.speech ?? true
                    if let hearing = self?.hearing {
                        hearing.begin(at: 0)
                        let over = began + pace * Double(spoken.count)
                        Task {
                            hearing.feed(level: 0.0005, audioEnd: began - 0.05, length: 0.02, now: began - 0.05)
                            while !Task.isCancelled, ProcessInfo.processInfo.systemUptime < over + 6 {
                                let now = ProcessInfo.processInfo.systemUptime, into = now - began
                                let voiced = now < over && into.truncatingRemainder(dividingBy: pace) >= 0.04
                                hearing.feed(level: voiced ? 0.1 : 0.0005, audioEnd: now, length: 0.02, now: now)
                                try? await Task.sleep(for: .milliseconds(20))
                            }
                        }
                    }
                    let first = fast ? 0.85 : 1.3, tick = fast ? 0.3 : 0.96
                    var shown = 0, update = first
                    while shown < spoken.count {
                        try? await Task.sleep(for: .seconds(max(0, began + update - ProcessInfo.processInfo.systemUptime)))
                        let count = min(spoken.count, Int(update / pace))
                        if count > shown {
                            shown = count
                            self?.agent?.hear(spoken.prefix(count).joined(separator: " "), from: began, to: began + pace * Double(count), final: false)
                        }
                        update += tick
                    }
                    try? await Task.sleep(for: .seconds(fast ? 1.5 : 1))
                    self?.agent?.hear(spoken.joined(separator: " "), from: began, to: began + pace * Double(spoken.count), final: true)
                }
            } else if CommandLine.words.contains("--listen") {
                // Start listening at launch and log each status with a wall-clock millisecond stamp.
                logging = true
                start(listening: true)
            } else { updater.start(); holdShortcut() }
        }
    }
    func holdShortcut() {
        let shortcut = StartShortcut.chosen(defaults)
        if !startKey.use(shortcut) { mic?.notice("\(shortcut.title) is taken by another app.", fix: .settings) }
    }

    // MARK: First-run setup

    private func beginSetup(at opening: SetupStep?) {
        mic?.orderOut(nil)
        NSApp.setActivationPolicy(.regular)
        NSApp.mainMenu = Setup.menu()
        let again = CommandLine.words.contains("--setup"), asked = CommandLine.value("--setup").flatMap(SetupStep.init)
        let returning = !again && defaults.bool(forKey: "onboarded")
        if returning { defaults.set(true, forKey: "setupReturning") }
        let setup = Setup(owner: self, start: asked ?? (again ? nil : opening) ?? SetupStep.resuming(defaults.string(forKey: "setupStep")), returning: returning)
        self.setup = setup
        setup.show()
    }
    /// Quits and opens again where it was. The setup keeps its own place, except one opened to look at, which is asked for again.
    private func reopen() {
        let look = CommandLine.words.contains("--setup") ? setup.map { ["--args", "--setup", $0.step.rawValue] } : nil
        // Given from a notice, with no setup open: the Mac's second question is still to come, and belongs on the access step.
        if setup == nil { defaults.set(true, forKey: "setupReturning") }
        // Always a new copy: for a moment after this one has gone the Mac still counts it as running, and would only bring it to the front.
        if Updater.reopen(["-n", Bundle.main.bundlePath] + (look ?? [])) { NSApp.terminate(nil) }
    }
    /// Running from its disk image, or from where macOS puts a download that was never moved.
    var unmoved: Bool { updater.standing == .unmoved }
    /// Opens the disk image's window, with Applications beside the app, and quits: the copy in Applications cannot open while this one runs.
    func showInstaller() {
        let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: .skipHiddenVolumes) ?? []
        let image = volumes.first { $0.path.hasPrefix("/Volumes/") && FileManager.default.fileExists(atPath: $0.appendingPathComponent("Skynoob.app").path) }
        NSWorkspace.shared.open(image ?? URL(fileURLWithPath: "/Applications", isDirectory: true))
        NSApp.terminate(nil)
    }
    var loggingIn: Bool { login != nil }
    /// Sends the owner to ChatGPT's own login in the browser. `done` hears what went wrong, or nil. Asking again starts it over.
    func logIn(then done: @escaping @MainActor (String?) -> Void) {
        login?.cancel()
        login = Task { [weak self] in
            var trouble: String?
            do { try await ChatGPTLogin.logIn { address in Task { @MainActor in NSWorkspace.shared.open(address) } } }
            catch is CancellationError { return }
            catch { trouble = error.localizedDescription }
            guard let self, !Task.isCancelled else { return }
            login = nil
            if trouble == nil { ModelRoute.loggedIn(in: defaults); restart() }
            done(trouble)
        }
    }
    func cancelLogin() { login?.cancel(); login = nil }
    func modelChanged() {
        openRouterKey = OpenRouterKey.load()
        restart()
    }
    var working: Bool { agent?.busy == true }
    /// The setup's practice step: one button sends its one request to the real agent. The control stays out of sight, so nothing is typed or said.
    func runPractice() -> Bool {
        openRouterKey = OpenRouterKey.load()
        ink.quiet = true
        return submit(PracticePhrase.order)
    }
    func endPractice() {
        if agent != nil || speech != nil { stop(interrupted: true) }
        ink.quiet = false
    }
    /// Puts the control back under the menu bar while it is still out of sight, and says where its mark is.
    func controlHome() -> CGRect? {
        mic?.rest(at: nil)
        return mic?.markFrame
    }
    func finishSetup(after mark: OrbitMark? = nil) {
        defaults.set(true, forKey: "onboarded")
        for key in ["setupStep", "setupReturning"] { defaults.removeObject(forKey: key) }
        openRouterKey = OpenRouterKey.load()
        mic?.rest(at: nil)
        mic?.arrive(after: mark)
        if !CommandLine.words.contains("--setup") { updater.start(); holdShortcut() }
    }
    func setupClosed() {
        setup = nil
        NSApp.setActivationPolicy(.accessory)
    }

    func speechSource(_ hearing: Hearing?) -> SpeechInput {
        SpeechInput(echoCancel: !CommandLine.words.contains("--raw-mic"), fast: tuning.speech,
                    processing: !CommandLine.words.contains("--open-mic"), hearing: hearing,
                    settings: tuning.accurate ? DictationSettings(defaults: defaults) : nil)
    }

    @objc func toggleListening() {
        if speech != nil || agent?.busy == true { stop(); return }
        listen()
    }

    func listen() {
        guard speech == nil else { return }
        if let agent { startVoice(for: agent) }
        else if !start(listening: true) { return }
        HaloSound.play(true)
    }

    /// In real use the app is already running when a request comes, with the screen stream up and the connection open; a scripted run waits for the same state.
    private func prepare() async {
        await preparing?.value
    }

    /// How the session under way reaches its model. Nil when it uses none.
    private var route: ModelRoute?
    func route(signedIn: Bool) -> ModelRoute { .to(pick, added: chosen != nil, signedIn: signedIn, hasKey: openRouterKey != nil) }
    /// The ChatGPT login this session was started on is gone. It ends then, or its decision model would go on spending OpenRouter credit by itself.
    private var lapsed: Bool { route == .login && !ChatGPTLogin.loggedIn }

    func makeBrain() -> (brain: any Brain, label: String, side: Int)? {
        route = nil
        // `--do '{"actions":[…]}'` replays fixed actions (screen points) with no model, to check input delivery.
        if let flag = CommandLine.words.firstIndex(of: "--do"), CommandLine.words.indices.contains(flag + 1) {
            return (ReplayBrain(CommandLine.words[flag + 1]), "Replay", tuning.side)
        }
        func solo(_ brain: any Brain) -> any Brain {
            if tuning.route { return SingleRoute(brain) }
            return tuning.hedge ? HedgedBrain(brain) : brain
        }
        let added = chosen.flatMap { choice in ChatBrain(choice, key: ModelStore.key(for: choice), tuning: tuning).map { (choice: choice, brain: $0) } }
        var writing = tuning
        if !fast { writing.tier = "" }
        let route = ModelRoute.to(pick, added: added != nil, signedIn: ChatGPTLogin.loggedIn, hasKey: openRouterKey != nil)
        self.route = route
        guard route.works else { return nil }
        if route == .login { ModelRoute.loggedIn(in: defaults) }
        let gpt: GPTBrain? = route == .login ? GPTBrain(writing) : nil
        if let key = openRouterKey, let model = decisionModel(signedIn: gpt != nil, added: added != nil) {
            // A picker races whichever model is selected. Once the owner has agreed to pay, OpenRouter writes too, so a key alone can do everything.
            let writer: (any Brain)? = added?.brain ?? gpt ?? (route == .openRouter ? ChatBrain(DecisionModel.writer, key: key, tuning: tuning) : nil)
            // Beside a decision model the writer gets the same second attempt on a late reply as it does alone.
            let backed: (any Brain)? = tuning.backup ? writer.map { HedgedBrain($0) } : writer
            if let brain = DecisionBrain(model, key: key, fallback: backed, writerName: added?.choice.name ?? "GPT", tuning: tuning) {
                return (brain, added.map { model.label + " + " + $0.choice.name } ?? model.label, added?.choice.side ?? tuning.side)
            }
        }
        if let added { return (solo(added.brain), added.choice.name, added.choice.side ?? tuning.side) }
        return gpt.map { (solo($0), "GPT", tuning.side) }
    }

    @discardableResult private func start(listening: Bool) -> Bool {
        showControlSettings = !Permissions.canPost()
        guard !showControlSettings else {
            mic?.notice(Issue("Device Control is off", advice: "Turn on Skynoob in System Settings.", fix: .open("Open Settings", Doors.control)))
            return false
        }
        guard visionEnabled else {
            mic?.notice(Permissions.screen() ? Issue("Screen capture is off", advice: "Turn it back on to use Skynoob.", fix: .settings) : .screenOff)
            return false
        }
        guard let (brain, label, side) = makeBrain() else {
            if case .stopped(let issue)? = route { mic?.notice(issue) } else { mic?.notice("That model could not be started.", fix: .models) }
            return false
        }
        // A run made with switches off is recorded apart from normal runs.
        let recorded = label + (CommandLine.value("--tune").map { " [\($0)]" } ?? "")
        let hands = Hands(snap: tuning.snap, cursor: tuning.cursor, brisk: tuning.brisk, keys: tuning.keys, proofs: tuning.proof, bunch: tuning.bunch)
        let eyes = Eyes(live: tuning.live, side: side, prewarm: tuning.prewarm, quality: tuning.quality, webp: tuning.webp && chosen == nil && ChatGPTLogin.loggedIn,
                        ready: tuning.ready, wide: tuning.wide, brisk: tuning.brisk)
        hands.acted = { eyes.forget(next: $0) }
        let loaded = tuning.loaded
        let calm: (@Sendable (Double, Settle) async -> Void)? = tuning.settle ? { @Sendable since, step in
            await eyes.settle(since: since, after: step, target: hands.target)
            if step == .open, loaded, await Pages.wait() { await eyes.still(for: 0.3, most: 1.2) }
        } : nil
        // With the earlier endpoint on, a request is asked about after a short real silence but believed only once the usual lull has passed.
        let agent = DirectAgent(brain: brain, hands: hands, eyes: { try await eyes.capture(target: hands.target) }, calm: calm, lull: .milliseconds(tuning.lull),
                                sure: tuning.endpoint > 0 ? .milliseconds(tuning.lull) : tuning.lull < 450 ? .seconds(1) : nil,
                                pause: tuning.endpoint > 0 ? .milliseconds(tuning.endpoint) : nil, steady: .milliseconds(tuning.steady),
                                status: { [weak self] state in self?.receive(state) })
        agent.vision = eyes
        agent.useTools(tools)
        agent.recoveryEyes = { try await eyes.capture(target: hands.target, uncached: true) }
        agent.memory = memory
        let hearing = Hearing()
        agent.hearing = hearing
        self.hearing = hearing
        tune(agent, eyes: eyes, hands: hands)
        ink.yesKey = scripted ? nil : "tab"
        agent.useScreen(ink)
        agent.record = { run in
            var run = run
            run.brain = recorded
            run.build = BuildID.text
            RunLog.append(run)
        }
        self.agent = agent
        self.hands = hands
        self.eyes = eyes
        ink.watch(with: eyes)
        // The screen stream and the connection to the model stay open while the app is on, like a call, so a request never pays to set them up.
        preparing = Task { [tuning] in
            async let screen: Void = eyes.open()
            if tuning.warm { await brain.warm() }
            await screen
        }
        warming = Task { [weak agent, tuning, preparing] in
            await preparing?.value
            while tuning.warm, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(40))
                if !Task.isCancelled, agent?.sleeping == false { await brain.warm() }
            }
        }
        guard installMonitors() else { stop(issue: Issue("Escape monitor unavailable.")); return false }
        if listening { startVoice(for: agent) } else { receive(.listening) }
        return true
    }

    /// Sets the agent up as the speed choices say (`Tuning`) and hands it what it may do on this Mac by itself.
    private func tune(_ agent: DirectAgent, eyes: Eyes, hands: Hands) {
        agent.settlesByLastStep = tuning.tail
        agent.freshChecks = !tuning.checks
        agent.quickRestart = tuning.restart
        agent.quickHistory = tuning.history
        agent.seesThrough = tuning.whole
        agent.answersStand = tuning.stands
        agent.saysWhy = tuning.stuck
        agent.keepsWork = tuning.keeps
        agent.knowsDeeds = tuning.deeds
        agent.recallsPages = tuning.glances
        agent.readPages(with: eyes)
        agent.standing = isolated ? "" : defaults.string(forKey: "instructions") ?? ""
        holdSound(for: agent)
        agent.beat = Pause(exact: tuning.brisk)
        if tuning.ready {
            agent.anticipate = {
                let target = hands.target
                Task.detached(priority: .userInitiated) { await eyes.prepare(target: target) }
            }
        }
        agent.asksAhead = tuning.ahead; agent.during = tuning.during; agent.onward = tuning.onward
        agent.waitsForWords = tuning.caught; agent.countsFromVoice = tuning.silence
        agent.creditsQueuedWait = tuning.deadline
        agent.wakeOnCommand = tuning.wake
        if logging, CommandLine.words.contains("--steps") {
            let whole = CommandLine.words.contains("--whole")
            agent.trace = { print("skynoob step: " + (whole ? $0 : String($0.prefix(1500)))); fflush(stdout) }
        }
        if tuning.seek || tuning.read {
            let seeker = LocalSeek(pane: { Panes.pane(at: $0) }, read: { await eyes.words(in: $0) }, look: { eyes.patch($0) },
                                     changed: { before, rect in await eyes.changed(from: before, in: rect, within: 0.25) }, rest: { await eyes.still(in: $0, for: 0.1, most: 0.6) })
            seeker.owner = { Reach.meantOwner(at: $0) }
            agent.seeker = seeker
        }
        var shortcuts = [any Shortcuts]()
        if tuning.scroll {
            let scroll = LocalScroll(pages: tuning.pages, ready: { await eyes.readyToWatch() }, look: { eyes.patch($0) },
                                     changed: { before, rect in await eyes.changed(from: before, in: rect) })
            scroll.waitingForFrame = { eyes.waitingForFrame }
            shortcuts.append(scroll)
        }
        if tuning.instant { shortcuts += [LocalCommand(eyes: eyes), LocalOpen(eyes: eyes, target: { hands.target })] }
        if tuning.named { shortcuts.append(LocalPress(eyes: eyes, target: { hands.target })) }
        if !shortcuts.isEmpty { agent.shortcuts = LocalShortcuts(shortcuts) }
        if tuning.missed { agent.missed = { await eyes.stirred() == false } }
        if tuning.renew { agent.turned = { await eyes.turned(since: $0) } }
        if tuning.aim { agent.gone = { await eyes.gone($0, since: $1, first: $2) } }
        if tuning.window { agent.watchWindows() }
        if tuning.ripe { agent.ripen = { try await eyes.ripen($0, target: hands.target, last: $1) } }
    }

    /// Hears what the Mac plays while Skynoob is on, when the owner has switched that on. A lost stream, such as after a display goes, is started again.
    private func holdSound(for agent: DirectAgent) {
        dropSound()
        guard hearsMac else { return }
        let heard = HeardSound(), first = MacSound(into: heard)
        sound = first
        agent.playing = { heard.told() }
        Task { [weak self] in
            var source = first, failures = 0
            while let self, sound === source {
                do { try await source.listen { }; failures = 0 } catch { failures += 1 }
                guard sound === source else { return }
                guard failures < 3 else { dropSound(); mic?.notice("Couldn’t hear this Mac’s sound.", fix: .settings); return }
                try? await Task.sleep(for: .seconds(2))
                guard sound === source else { return }
                source = MacSound(into: heard); sound = source
            }
        }
    }
    private func dropSound() {
        agent?.playing = nil
        if let sound { Task { await sound.stop() } }
        sound = nil
    }
    func toggleSound() {
        let on = !defaults.bool(forKey: "hearMac")
        // Asked, not only said: a notice is gone in seconds, and the other people in a call have a say in this.
        let words = "You can ask about videos and calls. What is said goes to your model with each request.\n\nOn a call, ask the others first. Many places require it."
        if on, !HaloDialog("Hear what this Mac plays", detail: words, symbol: "waveform", action: "Turn on").run() { return }
        defaults.set(on, forKey: "hearMac")
        if let agent { holdSound(for: agent) }
    }
    func readHints() async -> Bool {
        var words = vocabulary
        let new = await words.look()
        vocabulary = words
        return new
    }
    /// While it listens, the names on whatever comes to the front reach the recogniser in the next pause.
    func keepHints(for source: SpeechInput) {
        Task { [weak self] in
            var scene = Vocabulary.scene(), read = ProcessInfo.processInfo.systemUptime, owed = false
            while let self, self.speech === source {
                try? await Task.sleep(for: .milliseconds(500))
                let now = ProcessInfo.processInfo.systemUptime, next = Vocabulary.scene()
                if next != scene || now - read > 8 {
                    scene = next; read = now
                    if await self.readHints() { owed = true }
                }
                if owed { owed = await !source.hint(self.vocabulary.words) }
            }
        }
    }
    private func startVoice(for agent: DirectAgent) {
        // `--open-mic` is for measuring only: voice processing off, so a test voice played from the Mac's own speaker is heard.
        let source = speechSource(hearing)
        speech = source
        mic?.render(.starting, hearing: hearing)
        session = Task { [weak self] in
            guard let self else { return }
            do {
                if tuning.hints { _ = await readHints() }
                try await source.start(hints: vocabulary.words, notice: { [weak self] message in
                    guard let self, self.speech === source else { return }
                    self.mic?.notice(message)
                }, fetching: { [weak self] in
                    guard let self, self.speech === source else { return }
                    self.mic?.notice("Downloading speech…", detail: "Your Mac needs it once. You can type meanwhile.", pending: true)
                }, ready: { [weak self] in
                    guard let self, self.speech === source else { return }
                    self.receive(.listening)
                    if self.tuning.hints { self.keepHints(for: source) }
                }, receive: { [weak self] revision in
                    guard let self, self.speech === source else { return }
                    agent.ingest(revision)
                })
                if self.speech === source { stop(issue: Issue("Microphone stopped.")) }
            } catch {
                if self.speech === source { stop(issue: error as? Issue ?? Issue("On-device speech could not start. Check your microphone.")) }
            }
        }
    }

    private func installMonitors() -> Bool {
        // Escape stops everything. Using the Mac elsewhere never cancels a request; reaching into the app the agent is working in takes over.
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .mouseMoved]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, event.type == .keyDown || self.agent?.busy == true else { return }
                if event.type == .mouseMoved, self.agent?.movementTarget == nil { return }
                switch OwnerInput.read(event) {
                case .stop: self.stop()
                case .takeover(let pid): self.agent?.takeOver(in: pid)
                case .movement(let pid): self.agent?.moved(in: pid)
                case nil: break
                }
            }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let stopped = MainActor.assumeIsolated {
                guard OwnerInput.read(event, local: true) == .stop else { return false }
                self?.stop()
                return true
            }
            return stopped ? nil : event
        }
        // Optional talk key: hold the right Option key while speaking; letting go ends the request at once.
        if talkKey {
            let handle: (NSEvent) -> Void = { [weak self] event in
                guard event.keyCode == 61, event.cgEvent?.getIntegerValueField(.eventSourceUserData) != Reach.eventTag else { return }
                let down = event.modifierFlags.contains(.option)
                MainActor.assumeIsolated { self?.agent?.talk(down) }
            }
            if let global = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged, handler: handle) { talkKeys.append(global) }
            if let local = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged, handler: { handle($0); return $0 }) { talkKeys.append(local) }
        }
        return monitor != nil && localMonitor != nil
    }
    @objc func toggleTalkKey() {
        defaults.set(!defaults.bool(forKey: "talkKey"), forKey: "talkKey")
        restart()
    }

    func receive(_ state: DirectAgent.Status) {
        if lapsed, !scripted, setup?.practising != true, case .stopped(var issue) = route(signedIn: false) {
            // Without a key there is no other way in to explain, only a login that ended.
            if openRouterKey == nil, case .failed(let own) = state { issue = own }
            stop(issue: issue)
            return
        }
        var mode: MicMode = speech == nil ? .idle : .listening
        var ended = false
        let message: String
        let typed = speech == nil
        switch state {
        case .listening: message = speech == nil ? "Ready" : "Listening"
        case .heard(let text):
            message = "“" + text.suffix(60) + "”"
            if agent?.busy == true { mode = typed ? .typedWork : .working }
        case .working(let note): message = note; mode = typed ? .typedWork : .working
        case .asking(let question):
            // Nobody is there to answer a scripted run, so it ends with the question as its last line.
            message = question; ended = scripted; if speech == nil { mode = .reply }
            if tuning.keeps, let speech { Task { await speech.settle() } }
            offerYes(to: question)
        case .yielded: message = "You took over · queue paused"; ended = scripted
        case .finished(let say):
            message = say.isEmpty ? "Done" : say; ended = agent?.busy != true
            if !ended { mode = typed ? .typedWork : .working }
        case .failed(let issue):
            message = issue.errorDescription ?? issue.title; ended = true
            // The setup says it where the owner is looking.
            if setup?.practising != true { mic?.notice(issue) }
        case .stopped: stop(); return
        }
        mic?.render(mode, hearing: hearing)
        if records, agent?.busy == true { recorder.begin() } else { recorder.end() }
        setup?.agent(state)
        switch state {
        case .working where setup?.practising == true: setup?.waiting(on: agent?.trouble)
        case .working: mic?.hold(agent?.trouble, detail: "Skynoob keeps trying. Press Esc to stop.")
        case .heard: break
        default: mic?.hold(nil)
        }
        guard logging else { return }
        print("skynoob [\(Int(Date().timeIntervalSince1970 * 1000))]:", message)
        if ended, let timings = agent?.timings { print(timings) }
        fflush(stdout)
        guard ended, scripted else { return }
        // `--then "…"` after `--say`: the next request in the same session, so a follow-up can be checked with what came before still remembered.
        if !followUps.isEmpty {
            let next = followUps.removeFirst()
            Task { [weak self] in try? await Task.sleep(for: .milliseconds(1500)); print("skynoob: next request: \(next)"); fflush(stdout); self?.agent?.replace(next) }
        } else { Task { try? await Task.sleep(for: .seconds(1)); NSApp.terminate(nil) } }
    }

    private func pauseVoice(sound: Bool) {
        if sound, speech != nil, !scripted { HaloSound.play(false) }
        session?.cancel(); session = nil
        if let speech { Task { await speech.stop() } }
        speech = nil
    }

    func stop(issue: Issue? = nil, interrupted: Bool = false) {
        pauseVoice(sound: !interrupted)
        offering?.cancel(); yesKey.release()
        mic?.dismissMenu(); mic?.endTyping()
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        if let localMonitor { NSEvent.removeMonitor(localMonitor); self.localMonitor = nil }
        for key in talkKeys { NSEvent.removeMonitor(key) }
        talkKeys.removeAll()
        testingServer?.cancel(); testingServer = nil
        library?.close()
        hands = nil
        preparing?.cancel(); preparing = nil
        warming?.cancel(); warming = nil
        eyes?.close(); eyes = nil
        dropSound()
        agent?.cancel(interrupted: interrupted || issue != nil)
        lastTiming = agent?.timings ?? lastTiming
        agent = nil
        recorder.end()
        mic?.hold(nil)
        mic?.render(.idle)
        if let issue { mic?.notice(issue) }
        if !interrupted { setup?.stopped() }
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard recorder.running else { return .terminateNow }
        stop(interrupted: true)
        Task { await recorder.finish(); sender.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }
    func applicationWillTerminate(_ notification: Notification) {
        setup?.close()
        stop(interrupted: true)
    }

    // Settings apply at once: an active session restarts with the new choice.
    private func restart() {
        guard agent != nil else { return }
        let listening = speech != nil
        stop(interrupted: true)
        start(listening: listening)
    }
    private func ask(_ title: String, detail: String, placeholder: String, secret: Bool) -> String? {
        let dialog = HaloDialog(title, detail: detail, symbol: secret ? "key" : "pencil", action: "OK")
        let field = dialog.field(nil, placeholder: placeholder, secret: secret, label: title)
        guard dialog.run(hidden: secret) else { return nil }
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
    func chooseSession(_ id: String? = nil, temporaryMode: Bool? = nil) {
        let listening = speech != nil, running = agent != nil
        if running { stop(interrupted: true) }
        testingServer?.cancel(); testingServer = nil
        library?.close(); library = nil; tokenServer = nil
        if let temporaryMode {
            defaults.set(temporaryMode, forKey: "temporarySession")
            temporary = temporaryMode ? SessionMemory() : nil
        } else {
            do { try memory.select(id) }
            catch { mic?.notice("Couldn’t switch sessions. Your current session is still open.") }
        }
        if running { start(listening: listening) }
    }
    func resumeTask(_ id: String, group: Bool = false) {
        guard agent != nil || start(listening: false) else { return }
        agent?.resume(id, group: group)
    }
    var questioning: Bool { agent?.questioning == true }
    /// Tab says yes while a question that yes can answer shows. Pressed within 2 s of other typing, or in one of Skynoob's own fields, it stays an ordinary Tab.
    private func offerYes(to question: String) {
        offering?.cancel(); yesKey.release()
        guard setup == nil, !scripted, question.takesYes else { return }
        offering = Task { [weak self] in
            // Long enough that a Tab already on its way is not taken for an answer to a question nobody has read.
            try? await Task.sleep(for: .seconds(1))
            while !Task.isCancelled, let self, questioning {
                let typing = NSApp.keyWindow != nil || CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown) < 2
                if typing { yesKey.release() } else { yesKey.hold(kVK_Tab) }
                try? await Task.sleep(for: .milliseconds(100))
            }
            if !Task.isCancelled { self?.yesKey.release() }
        }
    }
    private func sayYes() {
        offering?.cancel(); yesKey.release()
        guard questioning, submit("yes") else { return }
        mic?.render(speech == nil ? .typedWork : .working, hearing: hearing)
    }
    var typeLabel: String { agent?.draft().label ?? "Type a request" }
    func draft(_ action: DirectAgent.Draft.Action) -> DirectAgent.Draft {
        agent?.draft(action) ?? .init(action, session: memory.selected)
    }
    func typeRequest(_ action: DirectAgent.Draft.Action = .current) {
        if speech != nil { pauseVoice(sound: true) }
        mic?.beginTyping(busy: agent?.busy == true, draft: draft(action))
    }
    @discardableResult func submit(_ text: String, for original: DirectAgent.Draft? = nil) -> Bool {
        if lapsed {
            // Said before anything is closed: closing would clear what they typed.
            if case .stopped(let issue) = route(signedIn: false) { mic?.notice(issue); return false }
            restart()
        }
        guard agent != nil || start(listening: false), let agent else { return false }
        guard agent.submit(text, for: original ?? agent.draft()) else {
            mic?.notice("Task or question changed. Draft kept. Clear it to start again.")
            return false
        }
        return true
    }
    @objc func setKey() {
        guard let text = ask("OpenRouter key", detail: "Saved in your Keychain, so you only enter it once.", placeholder: "sk-or-v1-…", secret: true) else { return }
        guard OpenRouterKey.valid(text) else {
            mic?.notice("That is not a valid OpenRouter key.", fix: .models)
            return
        }
        mic?.notice("Checking your key…", pending: true)
        Task { [weak self] in
            let trouble = await OpenRouterKey.trouble(text)
            guard let self else { return }
            if let trouble { mic?.notice(trouble); return }
            guard OpenRouterKey.save(text) else { mic?.notice("That key could not be saved.", fix: .models); return }
            mic?.notice("OpenRouter key saved.", warning: false)
            openRouterKey = text
            restart()
            // A key with nothing else to use it: ask now, or it would seem to do nothing.
            if !route(signedIn: ChatGPTLogin.loggedIn).works { useOpenRouter() }
        }
    }
    func editDictation() {
        Task {
            let languages = await SpeechLanguages.read()
            let current = DictationSettings(defaults: defaults)
            let panel = DictationPanel()
            guard let next = panel.edit(current, languages: languages), next != current else { return }
            next.save(to: defaults)
            if speech != nil, !CommandLine.words.contains("--hear") { restart() }
        }
    }
    func editInstructions() {
        let dialog = HaloDialog("Custom instructions", detail: "Rules and preferences for every request, such as which browser or folder to use.",
                                symbol: "text.quote", action: "Save")
        let current = defaults.string(forKey: "instructions") ?? ""
        guard let text = dialog.text(current, height: 142, label: "Custom instructions") else { return }
        var next = current
        guard dialog.run(save: {
            next = text.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard next.utf8.count <= 2_400 else { throw Issue("Too long.", advice: "Keep it under about 2,000 characters.") }
        }), next != current else { return }
        defaults.set(next, forKey: "instructions")
        agent?.standing = next
    }
    func toggleFast() {
        let on = !fast
        defaults.set(on, forKey: "fastReplies")
        restart()
        if on { mic?.notice("Fast replies are on.", detail: "They use your ChatGPT plan 2.5 times as fast.", warning: false) }
    }
    func openPage(_ address: String) {
        if let need = Need(pane: address) { guide.open(need) } else if let url = URL(string: address) { NSWorkspace.shared.open(url) }
    }
    @objc func showPrivacy() { openPage(Doors.privacyPage) }
    /// Also in the setup's Help menu, where the orb is not there yet.
    @objc func reportProblem() {
        let system = ProcessInfo.processInfo.operatingSystemVersion
        openPage(Doors.report(version: Updater.running?.description ?? "from source", system: "\(system.majorVersion).\(system.minorVersion).\(system.patchVersion)"))
    }
    func toggleLogin() {
        let item = SMAppService.mainApp
        do {
            if item.status == .enabled { try item.unregister() } else { try item.register() }
            if item.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
        } catch { mic?.notice("Couldn’t change opening at login.") }
    }
    // The Mac's own sound is cancelled automatically; other voices in the room need the system's Voice Isolation, which only the user can switch on.
    @objc func micMode() { AVCaptureDevice.showSystemUserInterface(.microphoneModes) }
    @objc func useGPT() { ModelRoute.choose("gpt", in: defaults); restart() }
    /// Asked before anything new is charged to OpenRouter. What was agreed to is kept as the choice itself.
    private func agrees(toPayFor name: String, _ more: String = "") -> Bool {
        let detail = "\(name) costs money: every request is charged to your OpenRouter credit." + more
        return HaloDialog("Pay through OpenRouter?", detail: detail, symbol: "creditcard", action: "Use and pay").run()
    }
    @discardableResult func useOpenRouter() -> Bool {
        guard openRouterKey != nil, agrees(toPayFor: "GPT-6.1 Terra", " It stays on until you log in with ChatGPT or choose another model.") else { return false }
        ModelRoute.choose(ModelRoute.paid, in: defaults)
        restart()
        return true
    }
    func logInToUse() {
        mic?.notice("Finish logging in to ChatGPT in your browser.", pending: true)
        logIn { [weak self] trouble in
            if let trouble { self?.mic?.notice(trouble, fix: .models); return }
            self?.mic?.notice("Logged in to ChatGPT.", warning: false)
            self?.useGPT()
        }
    }
    func logOut() {
        Task { [weak self] in
            await ChatGPTLogin.logOut()
            self?.restart()
        }
    }
    /// On, or off when it is the one already racing the model.
    func usePicker(_ model: DecisionModel, agreed: Bool = false) {
        let now = decisionModel(signedIn: ChatGPTLogin.loggedIn), on = now == model
        guard agreed || now != nil || agrees(toPayFor: model.title, " That is so with a ChatGPT login too.") else { return }
        ModelRoute.separate(in: defaults)
        if on { defaults.removeObject(forKey: "picker") } else { defaults.set(model.rawValue, forKey: "picker") }
        restart()
    }
    func otherDecisionModel() {
        let detail = "Enter the OpenRouter ID of a Decisions model that accepts screenshots and supports choice and noul questions. It will work alongside your writing model, and every request is charged to your OpenRouter credit."
        guard let name = ask("Decision model", detail: detail, placeholder: "provider/model", secret: false) else { return }
        guard let model = DecisionModel(rawValue: name) else {
            mic?.notice("Use the model ID in provider/model format", fix: .models)
            return
        }
        if decisionModel(signedIn: ChatGPTLogin.loggedIn) != model { usePicker(model, agreed: true) }
    }
    func useModel(_ name: String) {
        let paying = chosen?.throughOpenRouter == true || route(signedIn: ChatGPTLogin.loggedIn) == .openRouter
        if !paying, ModelStore.load().first(where: { $0.name == name })?.throughOpenRouter == true, !agrees(toPayFor: name) { return }
        ModelRoute.choose("model:" + name, in: defaults); restart()
    }
    @objc func removeModel() {
        guard let choice = chosen else { return }
        ModelStore.save(ModelStore.load().filter { $0.name != choice.name })
        defaults.set("gpt", forKey: "brain"); restart()
    }
    /// Any model from any service or local server that speaks the common chat format. It is tested before it is kept.
    @objc func addModel() {
        let detail = "Any service or local server with a chat-completions address works: OpenRouter, Gemini, Anthropic, OpenAI, Ollama, LM Studio and others. The key is saved in your Keychain; leave it empty for a local server or a service whose key is already saved. The model is tested once before it is kept. A paid service charges for that and for every request after it."
        let dialog = HaloDialog("Add a model", detail: detail, symbol: "plus", action: "Test and add", width: 400)
        let rows = [("Name", "Shown in the menu", false), ("Address", "https://openrouter.ai/api/v1 or http://localhost:11434/v1", false), ("Model", "The service's name for the model", false), ("Key", "Optional", true)]
        let fields = rows.map { dialog.field($0.0, placeholder: $0.1, secret: $0.2) }
        var values = [String]()
        guard dialog.run(save: {
            values = fields.map { $0.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard !values.prefix(3).contains("") else { throw Issue("Fill in the name, address and model.") }
        }) else { return }
        let choice = ModelChoice(name: values[0], address: values[1], model: values[2])
        mic?.notice("Testing \(choice.name)…", pending: true)
        let display = CGDisplayBounds(CGMainDisplayID()), scale = min(1, Double(tuning.side) / max(display.width, display.height, 1))
        Task { [weak self] in
            do {
                let result = try await ModelStore.add(choice, suppliedKey: values[3], width: Int(display.width * scale), height: Int(display.height * scale))
                guard let self else { return }
                defaults.set("model:" + choice.name, forKey: "brain")
                if agent != nil { restart() }
                mic?.notice("\(choice.name) added · first command \(result.test.firstCommandMs ?? 0) ms", warning: false)
            } catch { self?.mic?.notice("\(choice.name) wasn’t added", detail: error.localizedDescription, fix: .models) }
        }
    }
    @objc func openControlSettings() {
        guard agent == nil, !diagnostics else { return }
        if Permissions.canPost() {
            showControlSettings = false
            mic?.render(.idle)
            return
        }
        openPage(Doors.control)
    }
    @objc func toggleScreen() {
        guard agent == nil else { return }
        if visionEnabled { screenAccess.disable(); mic?.render(.idle); return }
        if !diagnostics { screenAccess.enable() }
        if visionEnabled { mic?.notice("Screen capture is on.", warning: false) } else if diagnostics { mic?.notice(.screenOff) } else { openPage(Doors.screen) }
    }
    func openMenu(_ page: MicPage) { mic?.showMenu(page) }

    func setup(_ page: MicPage, width: CGFloat) -> ToolSetup? {
        guard [.addServer, .importSkills, .token].contains(page) else { return nil }
        return ToolSetup(page: page, width: width, tools: tools, server: tokenServer) { [weak self] in
            self?.openMenu(page == .importSkills ? .skills : .servers)
        }
    }
    func saveWorkflow() {
        guard agent?.busy != true, let id = memory.lastCompletedID else { return }
        submit("Save the successful workflow from task #\(id) as a reusable skill. Recall that task first. Do not run it again.")
    }
    func editFile(_ file: Workspace.File?) {
        manage(.files) { ToolsPanel().edit(file, in: memory) }
    }
    func manage(_ page: MicPage, change: () throws -> Void) {
        do { try change() }
        catch { mic?.notice((error as? Issue)?.errorDescription ?? "Couldn’t update Tools.") }
        if page == .files { openMenu(page) }
    }
    func test(_ server: MCPServer) {
        mic?.notice("Testing \(server.name)…", pending: true)
        testingServer = Task { [weak self] in
            guard let self else { return }
            defer { if !Task.isCancelled { testingServer = nil } }
            do {
                try await tools.test(server.id)
                try Task.checkCancellation()
                mic?.notice("\(server.name) responded" + (server.enabled ? "" : " · still off"), warning: false)
            } catch { if !Task.isCancelled { mic?.notice((error as? Issue)?.errorDescription ?? "Connection failed") } }
        }
    }
}
