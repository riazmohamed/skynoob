import AppKit

/// Requests as tasks: submitting, changing, queueing, stopping and taking them up again.
extension DirectAgent {
    package struct Draft: Equatable {
        package enum Action { case current, queue, replace }
        package let action: Action
        private let session: String
        private let task: UUID?
        private let question: UUID?
        package init(_ action: Action, session: String, task: UUID? = nil, question: UUID? = nil) {
            self.action = action; self.session = session; self.task = task; self.question = question
        }
        package func startsScroll(_ text: String) -> Bool {
            action == .current && task == nil && question == nil && ScrollWords.parse(text) != nil
        }
        package var label: String {
            switch action {
            case .queue: "Queue a request"
            case .replace: "Replace task"
            case .current: question != nil ? "Reply to Skynoob" : task != nil ? "Update task" : "Type a request"
            }
        }
    }

    package func draft(_ action: Draft.Action = .current) -> Draft {
        Draft(action, session: memory.selected, task: busy ? activation : nil, question: questioning ? asked?.id : nil)
    }

    package func submit(_ text: String, for original: Draft) -> Bool {
        guard active, original == draft(original.action), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        switch original.action {
        case .queue: enqueue(text)
        case .replace: replace(text)
        case .current:
            if original.startsScroll(text), !busy, shortcuts?.fits(text) == true { replace(text, immediate: true) }
            else { submit(text) }
        }
        return true
    }

    package func submit(_ request: String) {
        let text = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard active, !text.isEmpty else { return }
        guard busy else { replace(text); return }
        screen?.resetReply()
        settle?.cancel(); settle = nil; held = false; released = nil
        sealSpeech()
        if questioning {
            answer = text; conclude(by: "typed answer")
            if job?.isCancelled == true { startJob() }
            return
        }
        words = updated(text); instructions = words
        wordsAt = clock; lastWord = clock
        settled = true; provisional = false; settledAt = clock
        steer()
    }

    package func replace(_ request: String) { replace(request, immediate: false) }

    private func replace(_ request: String, immediate: Bool) {
        let text = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard active, !text.isEmpty else { return }
        screen?.resetReply()
        halt(outcome: "interrupted"); settle?.cancel(); settle = nil
        sealSpeech(); reset()
        source = .typed; words = text; instructions = text; settled = true
        firstWord = clock; lastWord = clock; wordsAt = clock
        // Read named controls while the request box is closing, as we do while hearing a spoken request.
        if shortcuts != nil, PressWords.parse(text) != nil { anticipate?() }
        begin(immediate: immediate)
    }

    func invalidateRun() {
        let left = unbegun()
        if !left.isEmpty { owed = left }
        inHand = nil
        runner += 1
        job?.cancel()
        if let stats { for question in stats.questions { question.task?.cancel() } }
        work.wake()
        let hadInput = !hands.heldState.isEmpty
        hands.rest()
        // A cancelled send can already have reached the app. Only its redacted dispatch summary is reliable.
        if let pending = current.pending {
            lastResult = nil
            stats?.actions += 1; stats?.failed += 1
            receipt("FAILED: interrupted \(pending). No receipt; check the new picture for partial effects. Do not replay input or tools. Earlier confirmations expired.")
        } else if hadInput || answer != nil {
            receipt("Interrupted. Held input released; check for partial effects. Earlier confirmations expired. Do not replay previous commands.")
        }
    }

    func steer(keepingAnswer: Bool = false) {
        // Only work that has touched the screen needs a picture taken on its own, which is several times slower: until then
        // the stream's newest frame shows the screen as it is, and changed words alone change nothing on it.
        let touched = (!during && (stats?.actions ?? 0) > 0) || current.pending != nil || !hands.heldState.isEmpty
        invalidateRun()
        work.remove(current.id)
        current.nextCheck = nil; current.watching = nil
        current.state = .running; current.outcome = "running"
        if !keepingAnswer { expireAnswer() }
        restarted = true
        if touched || !quickRestart { fresh = true }
        checkpoint()
        startJob()
    }

    package var currentID: String? { busy ? current.id : nil }
    package func targets(_ pid: pid_t) -> Bool {
        busy && (hands.target == pid || parked.values.contains { $0.target == pid } || work.checks.values.contains { $0.target == pid })
    }

    package var movementTarget: pid_t? {
        guard busy, !held, !questioning else { return nil }
        return work.checks[current.id]?.target ?? hands.target
    }

    package func moved(in pid: pid_t) {
        guard pid == movementTarget, work.moved() else { return }
        stats?.skipShortcut = true
        // A passive timer or watch keeps its original deadline. Its wake still has to pass the quiet period.
        guard work.checks[current.id] == nil, current.state != .reconnecting else { return }
        invalidateRun()
        screen?.resetReply()
        expireAnswer()
        fresh = true
        startJob()
    }

    package func takeOver(in pid: pid_t) {
        guard targets(pid) else { return }
        // Nothing of its own is under way there while a question waits: looking something up, or doing part of it, is no reason to drop the job.
        if keepsWork, questioning, !parked.values.contains(where: { $0.target == pid }), !work.checks.values.contains(where: { $0.target == pid }) {
            fresh = true
            return
        }
        self.yield()
    }

    package func enqueue(_ request: String) {
        let text = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard active, !text.isEmpty else { return }
        guard busy else { submit(text); return }
        var task = MemoryTask(text, source: Source.typed.rawValue)
        task.order = memory.order(); task.queue = current.queue ?? current.id; task.state = .queued
        task.outcome = "queued"
        memory.checkpoint(&task)
        parked[task.id] = Parked(task: task)
        work.wake()
    }

    package func prioritize(_ id: String) {
        guard var item = parked[id] else { return }
        item.task.order = memory.order(first: true)
        guard memory.checkpoint(&item.task) else { return }
        parked[id] = item
        priority = id
        work.wake()
    }

    package func pauseQueue() {
        guard busy else { return }
        speechThrough = max(speechThrough, clock)
        halt(outcome: "paused by the user"); settle?.cancel(); reset()
        screen?.resetReply(); report(.listening)
    }

    package func resumeLast() {
        if let id = memory.pausedTask?.id { resume(id) }
    }

    package func resume(_ id: String, group: Bool = false) {
        guard active, let selected = memory.unfinished[id], selected.state == nil || selected.state == .paused else { return }
        let tasks = group ? memory.workItems.filter { $0.group == (selected.queue ?? selected.id) && $0.state == .paused }.map(\.id) : [id]
        for key in tasks {
            guard var task = memory.unfinished[key] else { continue }
            let pending = task.pending.map { " No receipt for \($0); it may already have run." } ?? ""
            let schedule = task.nextCheck.map { " Previous check: " + SessionClock.timestamp($0) + "." } ?? ""
            let line = "User resumed this task. Check the new picture for partial effects; do not replay earlier commands. " + expiry
            task.steps.append("\(task.steps.count + 1). " + line + pending + unstarted(&task) + schedule)
            let deadline = task.nextCheck.flatMap { $0 > work.clock.now() && task.watching != true ? $0 : nil }
            task.pending = nil; task.idleCount = nil; task.nextCheck = deadline; task.watching = nil
            task.state = deadline == nil ? .queued : .waiting; task.outcome = "queued"
            if busy { task.queue = current.queue ?? current.id }
            guard memory.checkpoint(&task) else { continue }
            if let deadline {
                var step = Step(.wait(0))
                step.checkAt = deadline
                work.schedule(key, step: step, until: deadline)
            }
            parked[key] = Parked(task: task, steps: task.steps)
        }
        if busy { work.wake() }
        else if let next = nextTask() {
            screen?.resetReply()
            activate(next)
            startJob()
        }
    }

    /// Goes on with an earlier request as the same job, with all its steps and notes. The words that asked for it become part of it.
    private var expiry: String {
        keepsWork ? "What they answered above still stands; a yes to something that cannot be undone has expired." : "Earlier confirmations have expired."
    }

    /// For a job taken up again: what it had planned and not begun. Told once.
    private func unstarted(_ task: inout MemoryTask) -> String {
        defer { task.left = nil }
        return task.left.map { " Planned and never begun: \($0). Do that only if it is still wanted and the picture agrees." } ?? ""
    }

    /// The steps of the plan in hand that would do something and were not begun.
    func unbegun() -> [Step] {
        guard let plan = inHand else { return [] }
        // One that was under way has its own line: it may have run.
        return plan.steps.dropFirst(max(plan.consumed - (done.count > taken || current.pending != nil ? 0 : 1), 0)).filter(\.works)
    }

    static func outline(_ steps: [Step], archived: Bool = false) -> String {
        var lines = [String](), typing = ""
        for step in steps {
            guard case .type(let text) = step.move else { lines.append(archived ? step.archivedSummary : step.summary); continue }
            typing += text
            if step.moreText { continue }
            lines.append(archived ? "type text" : "type “\(typing.clipped(200))”"); typing = ""
        }
        // A reply cut short in the middle of its text.
        if !typing.isEmpty { lines.append(archived ? "type text" : "type “\(typing.clipped(200))…”") }
        return lines.prefix(8).joined(separator: ", then ") + (lines.count > 8 ? ", and \(lines.count - 8) more" : "")
    }

    func takeUp(_ earlier: MemoryTask) {
        var task = earlier
        let told = task.reply.isEmpty ? "" : " You had told them: “\(task.reply.clipped(800))”."
        let pending = task.pending.map { " No receipt for \($0); it may already have run." } ?? ""
        task.request += "\nUser update: " + words
        task.steps.append("\(task.steps.count + 1). The job stopped here before it was finished and the user asked you to go on." + told + pending
                          + " Carry on from the new picture and do only what is still missing. Do not replay earlier commands. " + expiry + unstarted(&task))
        task.pending = nil; task.idleCount = nil; task.nextCheck = nil; task.watching = nil; task.reply = ""
        task.source = source.rawValue; task.state = .running; task.outcome = "running"
        task.order = current.order; task.queue = current.queue
        current.reply = "Went on with #\(task.id)."; current.outcome = "finished"; current.state = .finished
        checkpoint()
        parked[task.id] = Parked(task: task, steps: task.steps, stats: stats, target: hands.target, writerContinuation: true,
                                 trail: trail, first: firstWord, last: lastWord)
        activate(task.id)
        // Nothing has been done since the words came, so the stream's newest frame shows the screen as it is.
        fresh = !quickRestart
    }

    func nextTask(betweenPlans: Bool = false) -> String? {
        guard !parked.isEmpty else { return nil }
        let ids = parked.keys.sorted { (parked[$0]?.task.order ?? .max) < (parked[$1]?.task.order ?? .max) }
        if let due = ids.first(where: { work.checks[$0] != nil && work.ready($0) }) { return due }
        if let priority, parked[priority] != nil, work.ready(priority) { return priority }
        if betweenPlans, work.checks[current.id] == nil { return nil }
        if let ready = ids.first(where: { work.ready($0) }) { return ready }
        return betweenPlans ? nil : ids.first
    }

    func handoff(_ next: String) {
        current.state = work.checks[current.id] == nil ? .queued : .waiting
        current.outcome = current.state?.rawValue ?? "queued"
        checkpoint()
        parked[current.id] = Parked(task: current, steps: done, result: lastResult, stats: stats, target: hands.target,
                                    recovering: recovering, writerContinuation: writerContinuation, decisionContinuation: decisionContinuation,
                                    update: update, navigationCheck: navigationCheck, trail: trail, first: firstWord, last: lastWord)
        activate(next)
    }

    func activate(_ id: String) {
        guard let item = parked.removeValue(forKey: id) else { return }
        if priority == id { priority = nil }
        settle?.cancel(); settle = nil; sealSpeech(); reset()
        hands.releaseInputs(); hands.preview(nil)
        (hands as? Hands)?.changeTask(to: item.target)
        activation = UUID()
        current = item.task; recentPlaces = current.places; lastClick = nil; done = item.steps; lastResult = item.result
        current.started = current.started ?? work.clock.now()
        current.state = work.checks[id] == nil ? .running : .waiting
        current.outcome = current.state?.rawValue ?? "running"
        words = current.request; plannedFor = words; settled = true; fresh = true; recovering = item.recovering
        writerContinuation = item.writerContinuation; decisionContinuation = item.decisionContinuation; trail = item.trail
        update = item.update; navigationCheck = item.navigationCheck
        source = item.stats == nil ? .typed : Source(rawValue: current.source) ?? .typed
        instructions = words; firstWord = item.first ?? clock; lastWord = item.last ?? clock; wordsAt = lastWord
        stats = item.stats ?? RunStats()
        checkpoint()
    }

    func begin(immediate: Bool = false) {
        recentPlaces = memory.recent.first?.places ?? []
        lastClick = nil
        activation = UUID()
        current = MemoryTask(words, source: source.rawValue)
        current.started = work.clock.now()
        current.state = .running; current.order = memory.order(); current.queue = current.id
        checkpoint()
        startJob(immediate: immediate)
    }

    private func startJob(immediate: Bool = false) {
        if stats == nil { stats = RunStats() }
        runner += 1
        let running = Job()
        job = running
        let work: @MainActor @Sendable () async -> Void = { [weak self, runner] in
            while let self, !Task.isCancelled, self.runner == runner, self.job != nil { await self.run(runner) }
        }
        running.task = immediate ? Task.immediate(operation: work) : Task(operation: work)
    }

    package func cancel(interrupted: Bool = false) {
        guard active else { return }
        active = false
        if !busy { hands.rest() }
        screen?.clear()
        halt(outcome: interrupted ? "interrupted" : "stopped by the user"); settle?.cancel(); settle = nil
    }

    /// The user reached into the app the agent is working in: it lets go at once and keeps listening.
    package func yield() {
        guard job != nil else { return }
        screen?.resetReply()
        speechThrough = max(speechThrough, clock)
        halt(outcome: "the user took over"); settle?.cancel()
        reset()
        report(.yielded)
    }

    func halt(outcome: String) {
        guard busy else { return }
        if keepsWork { keepAnswer() }
        invalidateRun(); job = nil; lastResult = nil
        work.cancel()
        finishTiming(outcome)
        pauseParked(outcome)
        current.outcome = outcome; current.state = .paused
        current.left = keepsWork && !owed.isEmpty ? Self.outline(owed, archived: true) : nil
        checkpoint()
    }

    func pauseParked(_ outcome: String) {
        for var item in parked.values {
            item.task.state = .paused; item.task.outcome = outcome
            memory.checkpoint(&item.task)
        }
        parked.removeAll(); priority = nil
    }

    func checkpoint() {
        current.request = words
        current.places = recentPlaces
        memory.checkpoint(&current)
    }

    func receipt(_ result: String, for step: Step? = nil, observed: Bool = false, archive: String? = nil, note: Bool = false) {
        let began = clock
        defer { stats?.loop.measure(.receipt, since: began) }
        let number = "\(done.count + 1). "
        if note { current.notes.append(done.count) }
        // Only the operation's own result reports failure, never a label, typed text or history inside it.
        recovering = result.hasPrefix("FAILED:")
        if !recovering, let step {
            if case .ink = step.move {} else { update?.acted = true }
        }
        nextLook = recovering ? nil : step?.nextLook
        // A settling wait does not transfer ownership of a navigation check.
        switch step?.move {
        case .wait: break
        default:
            navigationCheck = !recovering && step?.historyNavigation == true
            decisionContinuation = !recovering && step?.decisionFollowup == true
            switch step?.move {
            case .tool(let call): writerContinuation = call.name != .input && call.name != .copyRegion
            case .recall, .remember, .read: writerContinuation = true
            default: writerContinuation = note || (!decisionContinuation && step?.historyNavigation == true)
            }
        }
        if recovering { hands.releaseInputs() }
        let detail: String
        if recovering { detail = result }
        else if observed { detail = "CONFIRMED: " + result }
        else if step != nil { detail = "ATTEMPTED: " + result }
        else { detail = result }
        let text = (step.map { $0.summary + " → " } ?? "") + detail
        let idle: Bool
        if case .wait = step?.move { idle = observed && !recovering }
        else { idle = step?.isWatch == true && result == "FAILED: Wait timed out without reliable evidence" }
        if idle, let count = current.idleCount, let last = done.indices.last,
           (text.hasPrefix("wait until ") && done[last].hasPrefix("\(last + 1). wait until ")) ||
           done[last] == "\(last + 1). " + text + (count > 1 ? " (\(count) idle checks)" : "") {
            current.idleCount = count + 1
            done[last] = "\(last + 1). " + text + " (\(count + 1) idle checks)"
            current.steps[last] = done[last]
            current.pending = nil
            checkpoint()
            return
        }
        current.idleCount = idle ? 1 : nil
        done.append(number + text)
        if let step, case .tool(let call) = step.move, call.name != .watch {
            // A workspace mutation has already committed the task and its receipt together.
            if current.pending == nil && current.steps.count == done.count { return }
            current.steps.append(number + step.summary + (recovering ? " failed; check for partial effects" : " completed; do not replay"))
        } else if let step, step.archivedSummary != step.summary {
            current.steps.append(number + step.archivedSummary + " → " + (recovering ? "FAILED: not completed" : detail))
        } else {
            current.steps.append(number + (recovering ? text : archive ?? text))
        }
        current.pending = nil
        checkpoint()
    }
}
