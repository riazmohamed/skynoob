import AppKit

/// The loop: one pass at a time until the request ends.
extension DirectAgent {
    func finishTiming(_ outcome: String) {
        guard let stats else { return }
        self.stats = nil
        let start = firstWord ?? stats.began, spoke = lastWord ?? start, now = clock
        let looks = stats.looks, dropped = stats.dropped, actions = stats.actions, failed = stats.failed
        var lines = stats.lines
        var record = RunRecord(source: source.rawValue, outcome: outcome, talkingMs: Marks.ms(spoke - start),
                               endAfterSpeechMs: Marks.ms(now - spoke), endMs: Marks.ms(now - start),
                               looks: looks, dropped: dropped, actions: actions, failed: failed)
        var head = ["Outcome: \(outcome)"]
        if source != .typed {
            record.finalLagMs = finalHeard.map { Marks.ms($0 - spoke) }
            record.endpointMs = endpointMs; record.endedBy = endedBy.isEmpty ? nil : endedBy; record.withdrawn = withdrawn
            head.append("Speech (\(source.rawValue)): talking \(record.talkingMs) ms · transcript final \(record.finalLagMs.map(String.init) ?? "?") ms after the last word")
            if let endpointMs { head.append("Taken as finished \(endpointMs) ms after the last word (\(endedBy))\(withdrawn > 0 ? " · \(withdrawn) earlier time(s) they carried on after a silence" : "")") }
        }
        if let firstAction = stats.firstAction {
            let fromStart = Marks.ms(firstAction - start), afterSpeech = Marks.ms(firstAction - spoke)
            record.firstActionMs = fromStart
            record.firstActionAfterSpeechMs = afterSpeech
            record.decisionMs = stats.basis.map { Marks.ms(firstAction - $0) }
            let when = source == .typed ? "" : afterSpeech < 0 ? " · \(-afterSpeech) ms BEFORE they stopped talking" : " · \(afterSpeech) ms after the last word"
            head.append("First action: \(fromStart) ms after the first word\(when) · \(record.decisionMs ?? 0) ms after its words were heard")
        }
        for question in stats.questions { stats.total(question.capture); stats.total(question.model) }
        record.phasesMs = Marks.totals([stats.loop])
        // The run loop's deferred cleanup can run after this snapshot on takeover.
        for question in stats.questions { question.task?.cancel() }
        let attempts = stats.questions.map { $0.model.attempts(since: start) }
        if attempts.contains(where: { !$0.isEmpty }) { record.attempts = attempts }
        record.at = Date.ISO8601FormatStyle(includingFractionalSeconds: true, timeZone: .current).format(Date().addingTimeInterval(start - now))
        record.views = stats.questions.map { question in
            var view = question.note.record
            let phases = question.capture.phases.merging(question.model.phases) { $0 + $1 }
            view.phasesMs = phases.isEmpty ? nil : phases
            // Neither used nor dropped for a reason: an action overtook it, or the request ended while it was still out.
            view.fate = view.fate ?? "overtaken or unfinished"
            return view
        }
        if !stats.steps.isEmpty { record.steps = stats.steps }
        let questions = looks - stats.skippedLooks
        record.asks = questions; record.local = stats.local
        if stats.reports > 0 {
            let input = stats.usage.input, cached = stats.usage.cached
            let output = stats.usage.output, cost = stats.usage.cost
            record.tokensIn = input; record.tokensCached = cached
            record.tokensOut = output; record.cost = cost
            // A question dropped before its answer finished may still cost money without reporting usage.
            let price = cost > 0 ? " · $" + String(format: "%.5f", cost) : ""
            lines.append("Model use: \(questions) questions, \(stats.reports) reported · \(input) tokens in, \(cached) of them from the service's cache · \(output) out\(price)")
        }
        lines.append("Total: ended \(record.endMs) ms after the first word\(source == .typed ? "" : ", \(record.endAfterSpeechMs) ms after the last") · \(looks) looks, \(dropped) dropped as stale or early, \(actions) actions, \(failed) failed")
        timings = (head + lines).joined(separator: "\n")
        self.record?(record)
    }

    enum Flow { case again, over }

    /// What one run of the loop keeps between its looks. A run that was called off still holds its own while the next one starts.
    @MainActor final class RunState {
        let generation: Int
        let stats: RunStats
        var thoughts = [Thought]()
        /// The plan being carried out while the model is still writing it.
        var plan: Thought?
        var acts = [String](), slow = false, turned = false, opening = false, actStart = 0.0, lastAct = 0.0
        var put = "", lastPut = 0.0
        var disconnects = 0, answered = false
        /// What a `done` said when it was checked, and how much had been done by then: the next `done` ends the job if nothing was done since.
        var closing: (reply: String, near: CGPoint?, actions: Int, shown: Bool)?
        /// What was checked was a `stuck`; and it wrote one without a reason and was asked for it.
        var closingStuck = false, urged = false
        /// When the words it was checked for had last changed.
        var closingWords: Double?
        /// It was only asked whether to go on with an earlier job: other words in reply are the same answer again.
        var worded = false
        var circling = Circling()
        /// The step that was a click, while it is the last thing done, and whether an end right after one was looked into already.
        var clicked: Int?, doubted = false
        /// The last look was taken because of a window that came between: the click after it goes ahead whatever lies there. And the text a field changed.
        var covered = false, corrected = ""
        /// Looks taken again in a row because a click's target had gone. After two the click goes ahead, so a screen that never rests holds up nothing.
        var strayed = 0, astray: CGPoint?
        /// How many steps had been done when a question was last asked again because the screen had turned, and when that was last looked into.
        var renewed = 0, peeked = 0.0
        /// A request this Mac may carry out itself: the words it was worked out for and the step, and the words already tried.
        var candidate: (words: String, step: Step)?, tried = ""
        var recalled = false
        var shown: CGPoint?
        var shownDraft: Move?
        var lastTarget: CGPoint?
        var display = CGRect.zero
        init(generation: Int, stats: RunStats) { self.generation = generation; self.stats = stats }
        func cancelQuestions() {
            for thought in thoughts { thought.task?.cancel() }
            plan?.task?.cancel()
        }
        /// Something is about to be done: what else is out was asked about a screen that will be gone.
        func dropQuestions() {
            for other in thoughts { other.task?.cancel() }
            stats.dropped += thoughts.count(where: { !$0.parked }); thoughts.removeAll()
        }
    }

    func run(_ generation: Int) async {
        guard generation == runner, !Task.isCancelled, let stats else { return }
        vision?.resetView()
        trouble = nil
        let run = RunState(generation: generation, stats: stats)
        defer { run.cancelQuestions() }
        report(.working(work.quietUntil == nil ? "Thinking…" : "Waiting for mouse…"))
        do {
            while try await turn(run) == .again {}
        } catch {
            guard !Task.isCancelled else { return }
            end(.failed(error as? Issue ?? Issue("No connection to the model", advice: "Check your internet.")), outcome: "failed", in: run)
        }
    }

    /// Once round the loop: what is due, the plan in hand, a step this Mac can do alone, a question to the model, or the next plan.
    private func turn(_ run: RunState) async throws -> Flow {
        try checkRun(run.generation)
        if let flow = try await waitTurn(in: run) { return flow }
        if let thought = run.plan { return try await advance(thought, in: run) }
        dropStale(in: run)
        if questioning { try await work.suspend(); return .again }
        if current.state == .asking { current.state = .running; checkpoint() }
        let ripe = ripened()
        if let flow = try await tryShortcut(ripe: ripe, in: run) { return flow }
        guard askModel(in: run) else { return .over }
        guard let index = readyPlan(ripe: ripe, in: run) else {
            try await awaitPlan(ripe: ripe, in: run)
            return .again
        }
        return try await takePlan(run.thoughts.remove(at: index), ripe: ripe, in: run)
    }

    /// The mouse in use, another task's turn, or a check that is not due yet. Nil when this run may go on.
    private func waitTurn(in run: RunState) async throws -> Flow? {
        if work.quietUntil != nil {
            try await work.waitForQuiet()
            report(.working("Checking…"))
            return .again
        }
        if run.answered, run.plan == nil {
            if answer != nil { expireAnswer() }
            run.answered = false
        }
        if run.plan == nil, run.thoughts.isEmpty, settled, !held, asked == nil, !cutIn,
           work.checks[current.id] == nil || !work.ready(current.id), let next = nextTask(betweenPlans: true) {
            handoff(next)
            return .over
        }
        if let check = work.checks[current.id] {
            if !work.ready(current.id) {
                try await work.suspend(until: work.next)
                return .again
            }
            work.remove(current.id)
            current.nextCheck = nil; current.state = .running; current.watching = nil
            run.stats.loop.measure(.wait, since: check.began)
            run.stats.actions += 1
            receipt(check.result ?? "waited", for: check.step, observed: true)
            if recovering { run.stats.failed += 1 }
            trace?(done[done.count - 1])
            fresh = true; run.put = ""
            report(.working("Checking…"))
        }
        return nil
    }

    /// A plain request this Mac can carry out by itself. What is meant is worked out at once, so an uncertain one goes to the model with no delay;
    /// a certain one waits until they have really finished, so an amount said after a pause is still heard.
    private func tryShortcut(ripe: Bool, in run: RunState) async throws -> Flow? {
        guard let shortcuts, !run.stats.skipShortcut, settled, !held, done.isEmpty, asked == nil, run.tried != words, shortcuts.fits(words) else { return nil }
        preview(nil, in: run)
        if run.candidate?.words != words {
            let sought = clock, mine = words
            let step = await shortcuts.step(for: mine)
            try Task.checkCancellation()
            guard words == mine else { return .again }
            guard let step else {
                run.tried = mine
                run.stats.lines.append("On this Mac: not certain what is meant (\(Marks.ms(clock - sought)) ms to find out), so the model is asked")
                return .again
            }
            run.candidate = (mine, step)
        }
        guard ripe else { try await beat(untilRipe()); return .again }
        guard let step = run.candidate?.step else { return .again }
        guard shortcuts.stands(step) else {
            // A scroll without a baseline can stay unverifiable even after another survey.
            if case .glide = step.move { run.tried = words }
            run.candidate = nil
            return .again
        }
        run.tried = words; run.candidate = nil
        run.dropQuestions()
        let told = if case .key = step.move { step.note } else { step.summary }
        report(.working(told))
        try checkRun(run.generation)
        run.stats.skipShortcut = true
        let took = await shortcuts.watch(step)
        try checkRun(run.generation)
        current.pending = step.archivedSummary
        checkpoint()
        let began = clock
        if run.stats.firstAction == nil { run.stats.firstAction = began; run.stats.basis = wordsAt ?? began }
        var result: String
        do { result = try await hands.perform(step.move) }
        catch is CancellationError { throw CancellationError() }
        catch { result = "FAILED: " + ((error as? Issue)?.message ?? "could not do that") }
        try Task.checkCancellation()
        run.stats.actions += 1; run.stats.local += 1
        let sent = clock
        run.stats.loop.measure(.action, since: began, until: sent)
        let shifted = result.hasPrefix("FAILED:") ? false : await took()
        try Task.checkCancellation()
        let scrolled = if case .glide = step.move { true } else { false }
        if !result.hasPrefix("FAILED:") {
            result += shifted ? (scrolled ? ", movement seen in the pane" : ", and a change was seen") : ", but nothing on the screen moved that could be verified"
        }
        receipt(result, for: step, observed: shifted)
        run.stats.steps.append(StepRecord(atMs: Marks.ms(began - (firstWord ?? run.stats.began)), kind: step.kind, ms: Marks.ms(sent - began), failed: recovering, look: 0))
        if recovering { run.stats.failed += 1 }
        run.stats.lines.append("On this Mac, no model: \(step.summary) (\(step.note)) · sent in \(Marks.ms(sent - began)) ms · \(shifted ? "a change was seen" : "no effect was seen, so the model is asked")")
        if case .click(let point, _, _) = step.move { lastClick = Turn.Click(point: point, label: step.note) }
        // Done, unless nothing moved or they said more meanwhile: then the model carries on, told what was tried.
        if shifted, settled, words == run.tried { end(.finished(""), outcome: "finished", in: run); return .over }
        return .again
    }

    /// The click before was said to have changed nothing, and by now something did.
    func correct() {
        guard let last = done.last, last.hasSuffix(Self.unmoved) else { return }
        done[done.count - 1] = last.dropLast(Self.unmoved.count) + "; the screen changed a moment later"
    }

    func end(_ status: Status, outcome: String, near point: CGPoint? = nil, shown: Bool = false, in run: RunState) {
        guard run.generation == runner, !Task.isCancelled else { return }
        preview(nil, in: run)
        trouble = nil
        hands.finish()
        finishTiming(outcome)
        expireAnswer()
        current.outcome = outcome
        if case .finished(let reply) = status {
            current.reply = reply; current.state = outcome == Self.stuck ? .paused : .finished; current.nextCheck = nil
        } else {
            hands.rest(); work.cancel(); pauseParked(outcome); current.state = .paused
        }
        checkpoint()
        memory.snapshot()
        ran = true; lastResult = nil
        if let next = nextTask() { activate(next) } else { job = nil }
        switch status {
        case .finished(let answer): if !shown { screen?.answer(answer, on: run.display, near: point ?? run.lastTarget, asking: false) }
        case .failed: screen?.resetReply()
        default: break
        }
        report(status)
    }

    /// Whether anything came of a click just made: yes as soon as anything on the screen changes, no after a fifth of a second without.
    func landed(in run: RunState) async -> Bool {
        guard let index = run.clicked, index == done.count - 1, let missed else { return true }
        let began = clock
        while await missed() {
            guard clock - began < 0.2, !Task.isCancelled else { return false }
            try? await Task.sleep(for: .milliseconds(8))
        }
        return true
    }

    /// Ends the plan in hand and, if it did anything, lets the screen catch up before the next look.
    func close(_ thought: Thought, in run: RunState) async throws {
        // They went on talking, or put their words differently: what this plan would still have done must not be lost with it.
        if keepsWork, held || !whole(thought), case let left = unbegun(), !left.isEmpty { owed = left }
        inHand = nil
        write(nil, in: run)
        preview(nil, in: run)
        thought.task?.cancel()
        run.plan = nil
        if let failure = thought.failure {
            run.acts = []; run.slow = false; run.turned = false; run.opening = false
            try await reconnect(failure, from: thought, in: run)
            return
        }
        if thought.finished { run.disconnects = 0 }
        if thought.answer != nil, fits(thought) { run.answered = true }
        try await rest(thought, in: run)
    }

    // A decision model's step is done and the writer's plan from the same picture may still add to it: look again now and keep that plan in play.
    func park(_ thought: Thought, in run: RunState) async throws {
        inHand = nil
        write(nil, in: run)
        preview(nil, in: run)
        run.plan = nil
        thought.parked = true; thought.doneCount = done.count
        run.thoughts.insert(thought, at: 0)
        try await rest(thought, in: run)
    }

    // The pause before the next look, once a plan's actions have been carried out.
    private func rest(_ thought: Thought, in run: RunState) async throws {
        guard !run.acts.isEmpty else { return }
        let whole = thought.modelMs.map { "whole reply \($0) ms" } ?? "reply cut short"
        run.stats.lines.append("L\(described(thought, in: run).dropFirst()) · screenshot \(thought.shotMs) ms\(thought.seen.detail) · first command \(thought.firstMs ?? 0) ms after the picture · \(whole)\(thought.thought.detail) · actions \(Marks.ms(clock - run.actStart)) ms (\(run.acts.joined(separator: ", ")))")
        let step: Settle = run.slow ? .open : run.turned ? .turn : .step, waited = clock
        run.acts = []; run.slow = false; run.turned = false; run.opening = false
        if let calm { await calm(run.lastAct, step) } else { try await Task.sleep(for: .milliseconds(step == .open ? 900 : 150)) }
        try Task.checkCancellation()
        run.stats.loop.measure(.settle, since: waited)
        // Said on the click's own line: it adds no step.
        var still = false
        if let index = run.clicked, index == done.count - 1, let missed {
            still = await missed()
            if !run.stats.steps.isEmpty { run.stats.steps[run.stats.steps.count - 1].changed = !still }
        }
        if still, let index = run.clicked {
            done[index] += Self.unmoved
            // A decision model tends to take its own click for the end of it. Whether it was is worth the writer's thought.
            writerContinuation = true
            // A plan kept from before the click counted on it: its “done” is not used.
            if thought.parked { thought.doneCount = -1 }
            run.stats.lines[run.stats.lines.count - 1] += " · nothing changed after the click"
            trace?(done[index])
        }
        run.clicked = nil
        run.stats.lines[run.stats.lines.count - 1] += " · next look \(Marks.ms(clock - waited)) ms later\(calm == nil ? " (fixed pause)" : " (screen settled)")"
    }

    // Keep the regular check for speech, layout and cursor updates, but let a ready command end the idle tick.
    func idle(_ thought: Thought?, for interval: Double) async throws {
        guard wakeOnCommand, let thought, thought.final, settled, !provisional, !held else {
            return try await beat(interval)
        }
        let tick = Task { [beat] in try await beat(interval) }
        thought.tick = tick
        await withTaskCancellationHandler { _ = await tick.result } onCancel: { tick.cancel() }
        thought.tick = nil
        try Task.checkCancellation()
    }
}
