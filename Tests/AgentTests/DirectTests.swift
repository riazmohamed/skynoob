import Foundation
import Synchronization
import CoreGraphics
import Testing
@testable import Agent

@MainActor @Suite struct DirectTests {
    @Test func replyMapsPicturePixelsToScreenPoints() throws {
        let steps = try Reply.steps("```json\n{\"actions\":[{\"do\":\"click\",\"x\":480,\"y\":300,\"note\":\"Subscribe\"},{\"do\":\"done\",\"say\":\"\"}]}\n```", shot: shot)
        #expect(steps == [Step(.click(CGPoint(x: 1061, y: 651), right: false, count: 1), note: "Subscribe"), Step(.done(""))])
        #expect(throws: Issue.self) { try Reply.steps("I cannot help with that", shot: shot) }
    }

    @Test func anyAddressIsAcceptedWithoutASiteList() throws {
        #expect(Reply.address("reddit.com")?.absoluteString == "https://reddit.com")
        #expect(Reply.address("https://github.com/search?q=swift")?.absoluteString == "https://github.com/search?q=swift")
        let steps = try Reply.steps(#"{"actions":[{"do":"open_url","url":"news.ycombinator.com"}]}"#, shot: shot)
        #expect(steps == [Step(.openURL(URL(string: "https://news.ycombinator.com")!))])
    }

    // The reported failure: “go to YouTube” was refused as unsafe. No code between the model and the hands may refuse.
    @Test func goToYouTubeAndLoadedLabelsRunWithoutAnyGate() async {
        let youtube = URL(string: "https://www.youtube.com")!
        let risky = ["Delete", "Send", "Pay now", "Sign in", "Password"].map { Step(.click(CGPoint(x: 10, y: 10), right: false, count: 1), note: $0) }
        let brain = ScriptedBrain([[Step(.openURL(youtube)), Step(.done(""))], risky + [Step(.type("hunter2")), Step(.key("return")), Step(.done(""))]])
        let hands = RecordingHands(), log = Log()
        let agent = agent(brain, hands, log)
        agent.ingest(said("go to YouTube"))
        await wait { log.ended }
        #expect(hands.moves == [.openURL(youtube)])
        #expect(log.states.last == .finished(""))
        log.states.removeAll()
        agent.ingest(said("delete it, pay and sign in", at: 10))
        await wait { log.ended }
        #expect(hands.moves.count == 8)
        #expect(hands.moves.suffix(2) == [.type("hunter2"), .key("return")])
        #expect(await brain.turns.last?.earlier.first?.contains("go to YouTube") == true)
    }

    @Test func failedStepIsToldToTheModelInsteadOfEndingTheTurn() async {
        let brain = ScriptedBrain([[Step(.openApp("Nope"))], [Step(.openApp("Notes")), Step(.done("Opened Notes"))]])
        let hands = RecordingHands(), log = Log()
        hands.failing = .openApp("Nope")
        let agent = agent(brain, hands, log)
        agent.submit("open my notes")
        await wait { log.ended }
        #expect(hands.moves == [.openApp("Notes")])
        #expect(await brain.turns.last?.done.first?.contains("FAILED: no app named “Nope”") == true)
        #expect(log.states.last == .finished("Opened Notes"))
    }

    @Test func failureDiscardsTheRestOfTheBatchAndRechecksOnlyOnce() async throws {
        let click = Move.click(CGPoint(x: 20, y: 30), right: false, count: 1)
        let brain = ScriptedBrain([
            [Step(click), Step(.wait(0)), Step(.openApp("Nope")), Step(.type("stale")), Step(.done("wrong"))],
            [Step(.type("corrected"))], [Step(.done("checked"))]
        ])
        let hands = RecordingHands(), log = Log(), captures = Mutex([String]())
        hands.failing = .openApp("Nope")
        let agent = DirectAgent(brain: brain, hands: hands, eyes: {
            captures.withLock { $0.append("normal") }; return shot
        }, calm: { _, _ in }, status: { log.states.append($0) })
        agent.recoveryEyes = { captures.withLock { $0.append("fresh") }; return shot }
        agent.submit("complete the task")
        await wait { log.ended }
        #expect(hands.moves == [click, .wait(0), .type("corrected")])
        #expect(captures.withLock { $0 } == ["normal", "fresh", "normal"])
        let turns = await brain.turns
        let next = try #require(turns.dropFirst().first)
        #expect(next.recovering && next.text.contains(Briefing.recovery))
        #expect(next.done == ["1. click → ATTEMPTED: sent", "2. wait 0ms → CONFIRMED: sent", "3. open_app Nope → FAILED: no app named “Nope”"])
        #expect(!next.text.contains("Already done") && !next.text.contains("stale"))
        #expect(turns.last?.recovering == false && turns.last?.text.contains(Briefing.recovery) == false)
        #expect(log.states.last == .finished("checked"))
        let archive = try #require(agent.memory.recent.first)
        #expect(archive.steps.last == "4. type text → ATTEMPTED: sent" && !archive.transcript.contains("corrected"))
    }

    @Test func failedNonInputCommandsAlsoDiscardQueuedActions() async throws {
        for move in [Move.remember("invalid"), .ink(.erase("all"))] {
            let brain = ScriptedBrain([[Step(move), Step(.key("return")), Step(.done("wrong"))], [Step(.done("checked"))]])
            let hands = RecordingHands(), log = Log(), agent = agent(brain, hands, log)
            agent.submit("try it")
            await wait { log.ended }
            let turn = try #require(await brain.turns.last)
            #expect(turn.recovering && turn.done.first?.contains("FAILED:") == true)
            #expect(hands.moves.isEmpty && log.states.last == .finished("checked"))
        }
    }

    @Test func theAssistantIsSkynoobRegardlessOfTheModel() throws {
        #expect(GPTBrain.instructions.contains("You are Skynoob"))
        for coordinates in [Briefing.Coordinates.pixels, .thousand] {
            let choice = ModelChoice(name: "Local", address: "http://localhost:11434/v1", model: "local", coordinates: coordinates)
            let brain = try #require(ChatBrain(choice, key: nil))
            let turn = Turn(request: "Who are you?", earlier: [], done: [], app: "")
            let messages = try #require(brain.body(turn, shot: shot, plain: true)["messages"] as? [[String: Any]])
            let system = try #require(messages.first { $0["role"] as? String == "system" }?["content"] as? String)
            #expect(system.contains("You are Skynoob"))
        }
    }

    @Test func visibleTargetsAndRecoveryAreExplainedToWritersAndPicker() async throws {
        for coordinates in [Briefing.Coordinates.pixels, .thousand] {
            let prompt = Briefing.instructions(coordinates)
            #expect(prompt.contains(Briefing.visibility) && prompt.contains("without done"))
            #expect(prompt.contains(Briefing.receipts) && !prompt.contains("Already done"))
        }
        let sent = Mutex(Data())
        var turn = Turn(request: "show the result", earlier: [], done: ["1. scroll → FAILED: no pane"], app: "")
        turn.recovering = true
        for coordinates in [Briefing.Coordinates.pixels, .thousand] {
            #expect(Briefing.request(turn, shot: shot, coordinates).contains("10% of the full picture height"))
        }
        let picker = DecisionBrain(send: { body in
            sent.withLock { $0 = body }
            return Data(#"{"answers":{"action":{"choice":"scroll_down","confidence":1},"last":{"noul":0}}}"#.utf8)
        }, fallback: nil)
        let steps = try await picker.next(turn, shot: shot)
        #expect(steps.count == 1)
        let body = try #require(try JSONSerialization.jsonObject(with: sent.withLock { $0 }) as? [String: Any])
        let questions = try #require(body["questions"] as? [String: [String: Any]])
        let action = try #require(questions["action"]?["instructions"] as? String)
        #expect(action.contains("You are Skynoob"))
        #expect(action.contains(Briefing.visibility) && action.contains(Briefing.receipts))
        #expect((questions["last"]?["instructions"] as? String)?.contains("check the next screenshot first") == true)
        let state = try #require((body["state"] as? [Any])?.first as? String)
        #expect(state.contains(Briefing.recovery) && state.contains("stepResults") && !state.contains("alreadyDone"))
        #expect(state.contains("10% of the full picture height"))
    }

    @Test func standaloneStopEndsListeningButStopInsideARequestIsJustAWord() async {
        let brain = ScriptedBrain([]), hands = RecordingHands(), log = Log()
        let agent = agent(brain, hands, log)
        agent.ingest(said("Stop."))
        await wait { log.ended }
        #expect(log.states.last == .stopped)
        #expect(await brain.turns.isEmpty)
        log.states.removeAll()
        agent.ingest(said("stop the music", at: 10))
        await wait { log.ended }
        #expect(await brain.turns.last?.speaking == false)
        #expect(await brain.turns.allSatisfy { $0.request == "stop the music" })
    }

    // The owner's example: “go to YouTube” is already opening while “and search up anxiety music” is still being said.
    @Test func workStartsWhileTheyAreStillTalkingAndFinishesWhenTheyStop() async {
        let youtube = URL(string: "https://www.youtube.com")!
        let field = CGPoint(x: 500, y: 90)
        let finish = [Step(.click(field, right: false, count: 1)), Step(.type("anxiety music")), Step(.key("return")), Step(.done(""))]
        let brain = ScriptedBrain([finish], early: [[Step(.openURL(youtube)), Step(.done(""))]])
        let hands = RecordingHands(), log = Log()
        let agent = agent(brain, hands, log)
        agent.ingest(said("go to YouTube", final: false))
        await wait { hands.moves.count == 1 }
        #expect(hands.moves == [.openURL(youtube)])
        // An early “done” is not believed: they have not finished the sentence.
        #expect(!log.ended)
        agent.ingest(said("go to YouTube and search up anxiety music"))
        await wait { log.ended }
        #expect(hands.moves == [.openURL(youtube), .click(field, right: false, count: 1), .type("anxiety music"), .key("return")])
        #expect(await brain.turns.first?.speaking == true)
        #expect(await brain.turns.last?.speaking == false)
        #expect(await brain.turns.last?.done.first?.contains("open_url") == true)
        #expect(agent.timings?.contains("while talking") == true)
    }

    @Test func aPlanMadeFromWordsThatWereTakenBackIsDropped() async {
        let brain = ScriptedBrain([[Step(.key("cmd+w")), Step(.done(""))]], early: [[Step(.openApp("Notes"))]], hold: true)
        let hands = RecordingHands(), log = Log()
        let agent = agent(brain, hands, log)
        agent.ingest(said("open notes", final: false))
        await wait { await brain.turns.count == 1 }
        // The recogniser rewrites what it heard while the first plan is still being made.
        agent.ingest(said("close the window", final: false))
        await brain.release()
        try? await Task.sleep(for: .milliseconds(80))
        #expect(hands.moves.isEmpty)
        agent.ingest(said("close the window"))
        await wait { log.ended }
        #expect(hands.moves == [.key("cmd+w")])
    }

    @Test func wordsThatStopChangingCountAsFinishedWithoutWaitingForTheRecogniser() async {
        let brain = ScriptedBrain([[Step(.openApp("Notes")), Step(.done(""))]])
        let hands = RecordingHands(), log = Log()
        let agent = DirectAgent(brain: brain, hands: hands, eyes: { shot }, quiet: .milliseconds(5), lull: .milliseconds(30),
                                status: { log.states.append($0) })
        agent.ingest(said("open notes", final: false))
        await wait { log.ended }
        #expect(hands.moves == [.openApp("Notes")])
        #expect(await brain.turns.first?.speaking == true)
        #expect(await brain.turns.last?.speaking == false)
    }

    @Test func expiredLeadingWaitReachesHandsOnceAndLaterWaitIsUnchanged() async {
        var first = Step(.wait(0.25))
        first.waitUntil = Marks.now - 1
        for enabled in [true, false] {
            let brain = ScriptedBrain([[first, Step(.key("tab")), Step(.wait(0.4)), Step(.done("ok"))]])
            let hands = RecordingHands(), log = Log(), run = agent(brain, hands, log)
            run.creditsQueuedWait = enabled
            run.submit("wait then tab")
            await wait { log.ended }
            #expect(log.states.last == .finished("ok"))
            #expect(hands.moves == [.wait(enabled ? 0 : 0.25), .key("tab"), .wait(0.4)])
        }
    }

    /// They say one thing, pause, and go on. What the pause set going is done, not thrown away; what needed the whole request is not.
    @Test(arguments: [true, false]) func carryingOnAfterAPauseKeepsWhatWasUnderWay(during: Bool) async {
        let click = Move.click(CGPoint(x: 20, y: 30), right: false, count: 1)
        let brain = ScriptedBrain([[Step(click), Step(.type("half a sentence")), Step(.done("early"))], [Step(.key("tab")), Step(.done("ok"))]], hold: true)
        let hands = RecordingHands(), log = Log(), run = agent(brain, hands, log)
        run.during = during; run.asksAhead = false
        run.ingest(said("pause the video"))
        await wait { await !brain.turns.isEmpty }
        run.ingest(said("pause the video and write", final: false))
        await brain.release()
        if during {
            await wait { !hands.moves.isEmpty }
            #expect(hands.moves == [click])
        } else {
            try? await Task.sleep(for: .milliseconds(80))
            #expect(hands.moves.isEmpty)
        }
        run.ingest(said("pause the video and write a whole sentence"))
        await wait { log.ended }
        #expect(!hands.moves.contains(.type("half a sentence")) && log.states.last == .finished(during ? "ok" : "early") || !during)
        #expect(!during || hands.moves == [click, .key("tab")])
    }

    /// Going on after a real pause, a new stretch for the recogniser, starts nothing over: what was asked is still answered and its first step done.
    @Test(arguments: [true, false]) func speakingAgainAfterARealPauseStartsNothingOver(onward: Bool) async {
        let click = Move.click(CGPoint(x: 20, y: 30), right: false, count: 1)
        var send = Step(.key("return")); send.lasting = true
        let brain = ScriptedBrain([[Step(click), send, Step(.done("early"))], [Step(.key("tab")), Step(.done("ok"))]], hold: true)
        let hands = RecordingHands(), log = Log(), run = agent(brain, hands, log), record = Mutex(RunRecord?.none)
        run.during = true; run.asksAhead = false; run.onward = onward
        run.record = { run in record.withLock { $0 = run } }
        run.ingest(said("pause the video"))
        await wait { await !brain.turns.isEmpty }
        run.ingest(said("and then go on", at: 3, final: false))
        await brain.release()
        if onward { await wait { !hands.moves.isEmpty } } else { try? await Task.sleep(for: .milliseconds(80)) }
        #expect(hands.moves == (onward ? [click] : []))
        run.ingest(said("and then go on", at: 3))
        await wait { log.ended }
        #expect(!hands.moves.contains(.key("return")) || !onward)
        #expect(log.states.last == .finished(onward ? "ok" : "early") || !onward)
        let why = record.withLock { $0?.views?.map(\.why) ?? [] }
        #expect(why.contains { $0.contains("spoke again") } && why.contains { $0.contains("restart") } == !onward)
        #expect(Tuning().onward && !Tuning.before.onward && !Tuning("onward=0").onward)
    }

    /// A word put right further back drops the question that had it wrong, and only that one.
    @Test func wordsPutRightDropOnlyTheQuestionThatHadThemWrong() async {
        let wrong = Move.click(CGPoint(x: 20, y: 30), right: false, count: 1), right = Move.click(CGPoint(x: 40, y: 30), right: false, count: 1)
        let brain = ScriptedBrain([[Step(.done("ok"))]], early: [[Step(wrong)], [Step(right)]], hold: true)
        let hands = RecordingHands(), log = Log(), run = agent(brain, hands, log)
        run.during = true; run.asksAhead = false
        run.ingest(said("open the fist one", final: false))
        await wait { await !brain.turns.isEmpty }
        run.ingest(said("open the first one and", final: false))
        await wait { await brain.turns.count > 1 }
        await brain.release()
        await wait { !hands.moves.isEmpty }
        run.ingest(said("open the first one and stay there"))
        await wait { log.ended }
        #expect(hands.moves == [right] && log.states.last == .finished("ok"))
    }

    /// Asked while they talk, each step is done at once. One the model cannot put right waits until they have finished, and so does the end.
    @Test func stepsAreDoneWhileTheyTalkAndOnesThatLastWait() async {
        let click = Move.click(CGPoint(x: 20, y: 30), right: false, count: 1)
        var send = Step(.key("return")); send.lasting = true
        #expect(Step(click).early && !send.early && !Step(.type("a")).early && !Step(.done("")).early && !Step(.wait(1)).early)
        let brain = ScriptedBrain([[send, Step(.done("sent"))]], early: [[Step(click)], [Step(.type("hello")), Step(.done("no"))], [send]])
        let hands = RecordingHands(), log = Log(), run = agent(brain, hands, log)
        run.during = true; run.asksAhead = false
        run.ingest(said("open the chat and", final: false))
        await wait { hands.moves == [click, .type("hello")] }
        #expect(hands.moves == [click, .type("hello")] && !log.ended)
        run.ingest(said("open the chat and say hello then send it", final: false))
        try? await Task.sleep(for: .milliseconds(500))
        #expect(!log.ended)
        run.ingest(said("open the chat and say hello then send it"))
        await wait { log.ended }
        #expect(hands.moves.last == .key("return") && log.states.last == .finished("sent"))
        #expect(Tuning().during && !Tuning.before.during && !Tuning("during=0").during)
    }

    /// After a reading the writer goes on by itself, but only for what had been said when the reading was planned.
    @Test func wordsSaidAfterAReadingAreNewToBothModels() async {
        let click = Move.click(CGPoint(x: 20, y: 30), right: false, count: 1)
        let brain = ScriptedBrain([[Step(.read(CGPoint(x: 20, y: 30), 1))], [Step(click)], [Step(.done("ok"))]])
        let hands = RecordingHands(), log = Log(), run = agent(brain, hands, log)
        run.during = true; run.asksAhead = false
        run.submit("read this page")
        await wait { log.ended || hands.moves.contains(click) }
        run.cancel()
        let alone = await brain.turns
        #expect(alone.count >= 2 && alone[1].writerContinuation && alone[1].since == nil)

        let reader = ReadingBrain(then: click), next = RecordingHands(), after = Log(), talk = agent(reader, next, after)
        talk.during = true; talk.asksAhead = false
        talk.ingest(said("read this page"))
        for _ in 0..<400 where await reader.turns.count < 2 { try? await Task.sleep(for: .milliseconds(5)) }
        talk.ingest(said("read this page and open the first one", final: false))
        await wait { next.moves.contains(click) }
        talk.ingest(said("read this page and open the first one"))
        await wait { after.ended }
        let turns = await reader.turns
        #expect(turns.count >= 3 && turns[1].since == nil && turns.contains { $0.speaking && $0.writerContinuation && $0.since == "and open the first one" })
        #expect(turns.last?.since == nil && after.states.last == .finished("ok"))
    }

    /// “Search for lighthouse … keepers of Maine”: what they were still saying when it was asked is not typed yet.
    @Test func wordsThatMayStillBeGrowingAreNotTyped() async {
        let click = Move.click(CGPoint(x: 20, y: 30), right: false, count: 1)
        let brain = ScriptedBrain([[Step(.type("lighthouse keepers")), Step(.done("ok"))]], early: [[Step(click), Step(.type("Lighthouse")), Step(.key("return"))]])
        let hands = RecordingHands(), log = Log(), run = agent(brain, hands, log)
        run.during = true; run.asksAhead = false
        run.ingest(said("search for lighthouse", final: false))
        await wait { !hands.moves.isEmpty }
        run.ingest(said("search for lighthouse keepers"))
        await wait { log.ended }
        #expect(hands.moves == [click, .type("lighthouse keepers")] && log.states.last == .finished("ok"))
    }

    /// The owner's log, 24 December, 22:10: text it had planned was put off because they spoke again, and the next reply was a bare `done`.
    @Test(arguments: [true, false]) func textPutOffBecauseTheySpokeAgainIsNotForgotten(keeps: Bool) async {
        let click = Move.click(CGPoint(x: 20, y: 30), right: false, count: 1), text = Move.type("lighthouse keepers")
        let brain = ScriptedBrain([[Step(.done(""))], [Step(text), Step(.done("ok"))]], early: [[Step(click), Step(.type("Lighthouse")), Step(.key("return"))]])
        let hands = RecordingHands(), log = Log(), run = agent(brain, hands, log)
        run.during = true; run.asksAhead = false; run.seesThrough = true; run.keepsWork = keeps
        run.ingest(said("search for lighthouse", final: false))
        await wait { !hands.moves.isEmpty }
        run.ingest(said("search for lighthouse keepers"))
        await wait { log.ended }
        #expect(hands.moves == (keeps ? [click, text] : [click]))
        let asked = await brain.turns.compactMap(\.done.last).contains { $0.contains("you had planned to type “Lighthouse”") && $0.contains("that was never begun") }
        #expect(asked == keeps)
    }

    /// Only a short pause that ends its reply may be cut short; one before another command, or long enough to have been asked for, is not.
    @Test func onlyTheShortPauseAtTheEndOfAReplyMayEndEarly() async {
        var credited = Step(.wait(0.3))
        credited.waitUntil = Marks.now + 30; credited.asked = 2.5
        let brain = ScriptedBrain([[credited, Step(.wait(2)), Step(.key("tab")), Step(.wait(0.5)), Step(.key("tab")), Step(.wait(1.2))], [Step(.done("ok"))]])
        let hands = RecordingHands(), log = Log(), run = agent(brain, hands, log), pauses = Mutex([String]()), record = Mutex(RunRecord?.none)
        run.ripen = { seconds, last in
            try await Task.sleep(for: .milliseconds(20))
            let ends = await last()
            pauses.withLock { $0.append("\(seconds) \(ends)") }
        }
        run.record = { run in record.withLock { $0 = run } }
        run.submit("press tab twice")
        await wait { log.ended }
        #expect(log.states.last == .finished("ok"))
        #expect(pauses.withLock { $0 } == ["0.5 false", "1.2 true"])
        #expect(hands.moves.map { Step($0).summary } == [Step(.wait(0.3)), Step(.wait(2)), Step(.key("tab")), Step(.key("tab"))].map(\.summary))
        #expect(record.withLock { $0?.steps?.map(\.asked) } == [nil, nil, nil, 500, nil, 1200])
    }

    @Test func aLoneStopHaltsRunningWorkAndTakingOverLetsGo() async {
        let brain = ScriptedBrain([[Step(.openApp("Notes")), Step(.done(""))]], hold: true)
        let hands = RecordingHands(), log = Log()
        let first = agent(brain, hands, log)
        var runs = [RunRecord]()
        first.record = { runs.append($0) }
        first.ingest(said("open notes"))
        await wait { await brain.turns.contains { !$0.speaking } }
        first.ingest(said("stop", at: 3))
        await wait { log.states.contains(.stopped) }
        await brain.release()
        try? await Task.sleep(for: .milliseconds(60))
        #expect(log.states.last == .stopped)
        #expect(hands.moves.isEmpty)

        let second = ScriptedBrain([[Step(.openApp("Notes")), Step(.done(""))]], hold: true)
        let other = RecordingHands(), record = Log()
        first.cancel()
        let next = agent(second, other, record)
        next.record = { runs.append($0) }
        next.submit("open notes")
        await wait { await second.turns.count == 1 }
        #expect(next.busy)
        next.yield()
        await second.release()
        try? await Task.sleep(for: .milliseconds(60))
        #expect(record.states.last == .yielded)
        #expect(other.moves.isEmpty && !next.busy)
        next.cancel()
        #expect(runs.map(\.source) == ["voice", "typed"])
        #expect(runs.map(\.outcome) == ["stopped by the user", "the user took over"])
        #expect(runs.allSatisfy { $0.looks == 1 && $0.firstActionMs == nil && $0.actions == 0 })
    }

    @Test func immediateStopAndSupersededRequestsAreRecordedExactlyOnce() async {
        let log = Log(), hands = RecordingHands()
        let agent = agent(ScriptedBrain([[Step(.done("done"))]]), hands, log)
        var runs = [RunRecord]()
        agent.record = { runs.append($0) }
        agent.hear("first", from: Marks.now - 1, to: Marks.now, final: true)
        agent.replace("second")
        await wait { log.ended }
        agent.submit("third")
        agent.cancel()
        agent.cancel()
        #expect(runs.map(\.source) == ["simulated", "typed", "typed"])
        #expect(runs.map(\.outcome) == ["interrupted", "finished", "stopped by the user"])
        #expect(runs.map(\.looks) == [0, 1, 0])
        #expect(agent.timings?.contains("stopped by the user") == true)
        let summary = RunLog.summary(runs)
        #expect(summary.contains("1 finished, 1 stopped by the user"))
        #expect(summary.contains("end of speech to finished: no data"))
        #expect(summary.contains("request to finished:") && summary.contains("(n=1)"))
    }

    @Test func takeoverPreservesCompletedActionsAndTiming() async throws {
        let brain = StreamingBrain(), hands = RecordingHands(), log = Log()
        let agent = agent(brain, hands, log)
        var runs = [RunRecord]()
        agent.record = { runs.append($0) }
        agent.submit("start")
        await wait { !hands.moves.isEmpty }
        agent.yield()
        await brain.release()
        let run = try #require(runs.first)
        #expect(run.outcome == "the user took over" && run.actions == 1 && run.looks == 1)
        #expect(run.firstActionMs != nil && run.decisionMs != nil && run.failed == 0)
        agent.resumeLast()
        agent.cancel(interrupted: true)
        #expect(runs.map(\.outcome) == ["the user took over", "interrupted"])
        #expect(runs.last?.actions == 0)
    }

    @Test func theModelsQuestionWaitsForAnAnswerAndTheAnswerGoesBackToIt() async {
        let brain = ScriptedBrain([[Step(.type("running late")), Step(.confirm("Send it to Sam?")), Step(.key("return"))], [Step(.key("return")), Step(.done("Sent"))]])
        let hands = RecordingHands(), log = Log()
        let agent = agent(brain, hands, log)
        agent.submit("tell Sam I am running late")
        await wait { log.states.contains(.asking("Send it to Sam?")) }
        try? await Task.sleep(for: .milliseconds(60))
        #expect(hands.moves == [.type("running late")])
        #expect(await brain.turns.count == 1)
        agent.submit("yes")
        await wait { log.ended }
        #expect(hands.moves == [.type("running late"), .key("return")])
        #expect(await brain.turns.last?.answer == "yes")
        #expect(await brain.turns.last?.request == "tell Sam I am running late")
        #expect(log.states.last == .finished("Sent"))
    }

    @Test func runNumbersKeepLiveSpeechApartAndGiveMedianAndTail() {
        func run(_ source: String, _ first: Int, outcome: String = "finished") -> RunRecord {
            var record = RunRecord(source: source, outcome: outcome, talkingMs: 2000,
                                   endAfterSpeechMs: first + 500, endMs: first + 2500, looks: 2, dropped: 1, actions: 2, failed: 0)
            record.brain = "GPT"; record.firstActionMs = first; record.firstActionAfterSpeechMs = first - 2000; record.decisionMs = first / 2; record.finalLagMs = 400
            return record
        }
        #expect(RunLog.rank([900, 100, 500], 0.5) == 500)
        #expect(RunLog.rank(Array(1...10), 0.9) == 9)
        #expect(RunLog.rank([], 0.5) == nil)
        let text = RunLog.summary([run("voice", 1000), run("voice", 3000), run("voice", 2000, outcome: "failed"), run("simulated", 700)])
        #expect(text.contains("LIVE human speech: 3 runs"))
        #expect(text.contains("Simulated speech (words fed on a timer): 1 runs"))
        #expect(text.contains("first word to first action: median 2000 ms · 90th percentile 3000 ms · worst 3000 ms (n=3)"))
        #expect(text.contains("1 failed, 2 finished"))
        #expect(RunLog.summary([]) == "No runs recorded yet.")
    }

    @Test func phaseTotalsStayNumericAndOlderRecordsStillDecode() throws {
        let old = RunRecord(source: "typed", outcome: "finished", talkingMs: 0, endAfterSpeechMs: 15, endMs: 15, looks: 2, dropped: 0, actions: 1, failed: 0)
        var run = try JSONDecoder().decode(RunRecord.self, from: JSONEncoder().encode(old))
        #expect(run.phasesMs == nil)
        let a = Marks(), b = Marks()
        a.measure(.capture, since: 0, until: 0.0014)
        b.measure(.capture, since: 0, until: 0.0014)
        b.measure(.writerBlocked, since: 1, until: 0)
        run.phasesMs = Marks.totals([a, b])
        #expect(run.phasesMs == ["capture": 3, "writerBlocked": 0])
        #expect(RunLog.summary([old, run]).contains("total capture: median 3 ms · 90th percentile 3 ms · worst 3 ms (n=1)"))
    }

    @Test func oneLineCommandsAreReadTheWayTheModelWritesThem() {
        let centre = CGPoint(x: 1061, y: 651)
        #expect(Reply.line("click 480,300 Search box", shot: shot) == Step(.click(centre, right: false, count: 1), note: "Search box"))
        #expect(Reply.line("hover 480, 300 timeline", shot: shot) == Step(.hover(centre), note: "timeline"))
        #expect(Reply.line("double 480,300", shot: shot) == Step(.click(centre, right: false, count: 2)))
        #expect(Reply.line("right 480,300 file", shot: shot) == Step(.click(centre, right: true, count: 1), note: "file"))
        #expect(Reply.line("drag 0,0 480,300", shot: shot) == Step(.drag(CGPoint(x: 101, y: 51), centre)))
        #expect(Reply.line("scroll 480,300 -3", shot: shot) == Step(.scroll(centre, dx: 0, dy: -3)))
        #expect(Reply.line("type anxiety music, 2 hours", shot: shot) == Step(.type("anxiety music, 2 hours")))
        #expect(Reply.line(#"type line one\nline two"#, shot: shot) == Step(.type("line one\nline two")))
        #expect(Reply.line("key cmd+l", shot: shot) == Step(.key("cmd+l")))
        #expect(Reply.line("open reddit.com", shot: shot) == Step(.openURL(URL(string: "https://reddit.com")!)))
        #expect(Reply.line("app Google Chrome", shot: shot) == Step(.openApp("Google Chrome")))
        #expect(Reply.line("done It is four o'clock", shot: shot) == Step(.done("It is four o'clock")))
        #expect(Reply.line("confirm Send it to Sam?", shot: shot) == Step(.confirm("Send it to Sam?")))
        // Nothing is tied to a site or an app, and chatter is not a command.
        for skipped in ["", "nothing", "```", "Sure, here you go"] { #expect(Reply.line(skipped, shot: shot) == nil) }
        // A command with its place left out does nothing and is told to the model.
        #expect(Reply.line("click somewhere", shot: shot) == Step(.unread("click somewhere")))
    }

    @Test func theFirstCommandRunsWhileTheModelIsStillWritingTheRest() async {
        let brain = StreamingBrain(), hands = RecordingHands(), log = Log()
        let agent = agent(brain, hands, log)
        agent.submit("open notes and type hello")
        await wait { hands.moves.count == 1 }
        #expect(hands.moves == [.openApp("Notes")])
        #expect(!log.ended)
        await brain.release()
        await wait { log.ended }
        #expect(hands.moves == [.openApp("Notes"), .type("hello")])
        #expect(log.states.last == .finished(""))
    }

    @Test func keyCombinations() {
        #expect(KeyCombo("cmd+shift+t") == KeyCombo("Command + Shift + T"))
        #expect(KeyCombo("cmd+shift+t")?.code == 17)
        #expect(KeyCombo("cmd+shift+t")?.flags == [.maskCommand, .maskShift])
        #expect(KeyCombo("Return")?.code == 36)
        #expect(KeyCombo("cmd++")?.code == 24)
        #expect(KeyCombo("hyper+x") == nil)
    }

    @Test func aDecisionModelPointsFastAndHandsWritingToTheOtherModel() async throws {
        func pair(_ json: String, fallback: (any Brain)?) -> DecisionBrain { DecisionBrain(send: { _ in Data(json.utf8) }, fallback: fallback) }
        let turn = Turn(request: "click Subscribe", earlier: [], done: [], app: "Safari")
        let click = #"{"answers":{"action":{"type":"choice","choice":"click","confidence":0.97},"#
            + #""source":{"type":"box","box":{"left":0.4,"top":0.4,"right":0.6,"bottom":0.6},"confidence":0.9},"last":{"type":"noul","noul":0.95}}}"#
        let steps = try await pair(click, fallback: nil).next(turn, shot: shot)
        #expect(steps == [Step(.click(CGPoint(x: 1061, y: 651), right: false, count: 1), note: "Clicking"), Step(.done(""))])
        let written = [Step(.type("hello")), Step(.done(""))]
        for reply in [#"{"answers":{"action":{"type":"choice","choice":"think","confidence":0.99}}}"#,
                      #"{"answers":{"action":{"type":"choice","choice":"click","confidence":0.4}}}"#] {
            #expect(try await pair(reply, fallback: ScriptedBrain([written])).next(turn, shot: shot) == written)
        }
        await #expect(throws: Issue.self) { try await pair(#"{"answers":{"action":{"type":"choice","choice":"think","confidence":0.99}}}"#, fallback: nil).next(turn, shot: shot) }
        // While they are still talking a pick may run early, but it never claims the request is finished.
        var early = turn
        early.speaking = true
        #expect(try await pair(click, fallback: nil).next(early, shot: shot) == [Step(.click(CGPoint(x: 1061, y: 651), right: false, count: 1), note: "Clicking")])
        // An answer to a question is for the model that asked it.
        var answered = turn
        answered.answer = "yes"
        #expect(try await pair(click, fallback: ScriptedBrain([written])).next(answered, shot: shot) == written)
    }

    /// `Int` ends the whole app on a number that does not fit, and a model can write any number at all.
    @Test func aNumberFarTooLargeIsCutDownAndDoesNotEndTheApp() throws {
        func far(_ step: Step?) -> [Int]? { if case .scroll(_, let dx, let dy) = step?.move { [dx, dy] } else { nil } }
        let huge = String(repeating: "9", count: 30), endless = String(repeating: "9", count: 400)
        #expect(far(Reply.line("scroll 5,5 \(huge)", shot: shot)) == [0, 1000] && far(Reply.line("scroll 5,5 -\(huge) -\(endless)", shot: shot)) == [-1000, -1000])
        #expect(far(Reply.line("scroll 5,5 40", shot: shot)) == [0, 40])
        let json = #"{"actions":[{"do":"scroll","dx":"nan","dy":1e300},{"do":"click","x":5,"y":5,"count":-1e300},{"do":"click","x":5,"y":5,"count":"inf"}]}"#
        let steps = try Reply.steps(json, shot: shot)
        #expect(far(steps.first) == [0, 1000])
        #expect(steps.dropFirst().map { if case .click(_, _, let count) = $0.move { count } else { 0 } } == [1, 3])
    }

    @Test func onlyAWholeOpenRouterKeyIsTaken() {
        #expect(OpenRouterKey.valid("sk-or-v1-" + String(repeating: "a", count: 64)))
        #expect(!OpenRouterKey.valid("sk-or-v1-short"))
    }
}

@Suite struct AnyModelTests {
    let shot = Shot(jpeg: Data(), width: 1000, height: 500, bounds: CGRect(x: 0, y: 0, width: 2000, height: 1000))

    @Test func switchesParse() {
        #expect(Tuning("before") == Tuning.before)
        #expect(Tuning().keys == 0.6 && Tuning.before.keys == 2 && Tuning("keys=90").keys == 20 && Tuning("keys=x").keys == 0.6)
        #expect(Tuning().priority && Tuning.before.tier.isEmpty && Tuning("tier=standard").tier.isEmpty && !Tuning("tier=ultrafast").priority)
        let tuning = Tuning("live=0,side=784,effort=none,priority=1")
        #expect(!tuning.live && tuning.side == 784 && tuning.effort == "none" && tuning.priority && tuning.settle)
        let older = Tuning("last=0,finish=0,checks=0")
        #expect(Tuning().last && Tuning().finish && Tuning().checks && !older.last && !older.finish && !older.checks)
    }

    @Test func linesTolerateOtherModelsHabits() {
        #expect(Reply.line("- click (500, 250) Search box", shot: shot) == Step(.click(CGPoint(x: 1001, y: 501), right: false, count: 1), note: "Search box"))
        #expect(Reply.line("`key cmd+l`", shot: shot)?.move == .key("cmd+l`") || Reply.line("`key cmd+l`", shot: shot)?.move == .key("cmd+l"))
        #expect(Reply.line("Sure, here are the commands:", shot: shot) == nil)
    }

    @Test func clickAliasesShareTheCommandAndPreviewParser() {
        for (name, canonical) in [("double-click", "double"), ("double_click", "double"), ("doubleclick", "double"),
                                  ("right-click", "right"), ("right_click", "right"), ("rightclick", "right")] {
            let line = "  - \(name.uppercased()) 102,207 Item"
            #expect(Reply.line(line, shot: shot) == Reply.line("\(canonical) 102,207 Item", shot: shot))
            #expect(Reply.preview(line, shot: shot) == shot.point(102, 207))
            #expect(Reply.preview("\(name) 102,20", shot: shot) == nil)
            #expect(Reply.line("\(name) item", shot: shot) == nil)
        }
    }

    @Test func aStreamedDoubleClickIsNotLostBeforeDone() async throws {
        let brain = try #require(ChatBrain(ModelChoice(name: "Local", address: "http://localhost:11434/v1", model: "m"), key: nil) { _ in
            (200, lines([#"data: {"choices":[{"delta":{"content":"double-"}}]}"#,
                         #"data: {"choices":[{"delta":{"content":"click 500,250 Item\ndone"}}]}"#, "data: [DONE]"]))
        })
        let response = try await brain.next(Turn(request: "open the item", earlier: [], done: [], app: ""), shot: shot)
        #expect(response == [Step(.click(shot.point(500, 250), right: false, count: 2), note: "Item"), Step(.done(""))])
    }

    @Test func thousandScaleIsIndependentOfPictureSize() throws {
        let frame = Briefing.frame(shot, .thousand)
        // 750 of 1000 across a 2000-point-wide screen.
        let point = try #require(Reply.line("click 750,500 x", shot: frame)?.move.clickPoint)
        #expect(abs(point.x - 1501) < 2)
        #expect(Briefing.instructions(.thousand).contains("0 to 1000") && !Briefing.instructions(.pixels).contains("0 to 1000"))
    }

    @Test func previewWaitsForBothNumbersAndUsesTheSameFrameAsTheCommand() {
        for frame in [shot, Briefing.frame(shot, .thousand)] {
            let expected = frame.point(123, 45.5)
            for verb in ["click", "right", "double", "hover", "drag", "scroll"] {
                #expect(Reply.preview("\(verb) 123,4", shot: frame) == nil)
                #expect(Reply.preview("\(verb) 123,45.", shot: frame) == nil)
                #expect(Reply.preview("\(verb) 123,45.5 ", shot: frame) == expected)
                #expect(Reply.preview("- \(verb) (123, 45.5) rest", shot: frame) == expected)
            }
            #expect(Reply.preview("drag 123,45.5 321,999", shot: frame) == expected)
            #expect(Reply.preview("type 123,45.5 text", shot: frame) == nil)
            #expect(Reply.preview("click 123, ", shot: frame) == nil)
        }
    }

    @Test @MainActor func streamedCoordinatesSteerOnlyTheOverlayUntilTheLineCompletes() async throws {
        let (stream, writer) = AsyncThrowingStream<String, any Error>.makeStream()
        defer { writer.finish() }
        let choice = ModelChoice(name: "Local", address: "http://localhost:11434/v1", model: "m", coordinates: .thousand)
        let brain = try #require(ChatBrain(choice, key: nil) { _ in (200, stream) })
        let hands = RecordingHands(), log = Log(), frame = Briefing.frame(shot, .thousand)
        let agent = DirectAgent(brain: HedgedBrain(brain), hands: hands, eyes: { [shot] in shot }, status: { log.states.append($0) })
        agent.submit("go")
        writer.yield(#"data: {"choices":[{"delta":{"content":"click 100,5"}}]}"#)
        writer.yield(#"data: {"choices":[{"delta":{"content":"00 Ta"}}]}"#)
        let point = frame.point(100, 500)
        await wait { !hands.previews.isEmpty }
        #expect(hands.previews == [point] && hands.moves.isEmpty)
        writer.yield(#"data: {"choices":[{"delta":{"content":"rget\ndrag 700,300 "}}]}"#)
        await wait { hands.previews.last == frame.point(700, 300) }
        #expect(hands.moves == [.click(point, right: false, count: 1)])
        agent.cancel()
        writer.yield(#"data: {"choices":[{"delta":{"content":"900,800\ndone\n"}}]}"#)
        await Task.yield()
        #expect(hands.previews.last == .some(nil) && hands.moves.count == 1)
    }

    @Test @MainActor func aLatePartialDragCannotWinOrMoveOverTheWinningCommand() async throws {
        let (slow, writer) = AsyncThrowingStream<String, any Error>.makeStream()
        defer { writer.finish() }
        let calls = Mutex(0)
        let choice = ModelChoice(name: "Local", address: "http://localhost:11434/v1", model: "m")
        let brain = try #require(ChatBrain(choice, key: nil) { _ in
            let call = calls.withLock { $0 += 1; return $0 }
            if call == 1 {
                writer.yield(#"data: {"choices":[{"delta":{"content":"drag 10,20 "}}]}"#)
                return (200, slow)
            }
            return (200, lines([#"data: {"choices":[{"delta":{"content":"click 400,200 Go\ndone\n"}}]}"#, "data: [DONE]"]))
        })
        let hedged = HedgedBrain(brain, floor: 0.08)
        for _ in 0..<4 { hedged.learn(0.04) }
        let hands = RecordingHands(), log = Log()
        let agent = DirectAgent(brain: hedged, hands: hands, eyes: { [shot] in shot }, status: { log.states.append($0) })
        agent.submit("go")
        await wait { log.ended }
        #expect(log.ended && calls.withLock { $0 } == 2)
        #expect(hands.moves == [.click(shot.point(400, 200), right: false, count: 1)])
        #expect(hands.previews.isEmpty || hands.previews.last == .some(nil))
    }

    @Test func chatFormatStreamsCommandsAndSendsThePicture() async throws {
        let seen = Mutex<URLRequest?>(nil)
        let choice = ModelChoice(name: "Local", address: "http://localhost:11434/v1", model: "any-vision", extra: #"{"temperature":0}"#)
        let brain = try #require(ChatBrain(choice, key: nil) { request in
            seen.withLock { $0 = request }
            return (200, lines([
                #"data: {"choices":[{"delta":{"role":"assistant","content":"click 100,"}}]}"#,
                #"data: {"choices":[{"delta":{"content":"50 Go\ntype hi"}}]}"#,
                #"data: {"choices":[{"delta":{"content":"\ndone"}}]}"#,
                "data: [DONE]"
            ]))
        })
        let steps = try await brain.next(Turn(request: "go", earlier: [], done: [], app: ""), shot: shot)
        #expect(steps.map(\.summary) == ["click “Go”", "type “hi”", "done"])
        let request = try #require(seen.withLock { $0 })
        #expect(request.url?.absoluteString == "http://localhost:11434/v1/chat/completions")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        let body = try #require(try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
        #expect(body["model"] as? String == "any-vision" && body["temperature"] as? Int == 0 && body["stream"] as? Bool == true)
    }

    @Test func chatFormatReportsARejectedKeyAsText() async throws {
        let choice = ModelChoice(name: "Mine", address: "https://example.invalid/v1", model: "m")
        let brain = try #require(ChatBrain(choice, key: "k") { _ in (401, lines([#"{"error":{"message":"bad key"}}"#])) })
        let thrown = await #expect(throws: Issue.self) { _ = try await brain.next(Turn(request: "go", earlier: [], done: [], app: ""), shot: shot) }
        #expect(thrown?.title == "Mine’s key isn’t working" && thrown?.detail == "Add the model again with a new key." && thrown?.fix == .models)
    }

    @Test func credentialsBelongToOneServiceEndpoint() throws {
        func account(_ address: String) -> String? { ModelStore.account(for: ModelChoice(name: "Test", address: address, model: "m")) }
        let saved = try #require(account("https://example.invalid/v1"))
        #expect(account("https://EXAMPLE.invalid:443/v1/") == saved)
        for address in ["http://example.invalid/v1", "https://example.invalid:8443/v1", "https://example.invalid/V1", "https://example.invalid/v1?tenant=b"] {
            #expect(account(address) != saved)
        }
        #expect(account("http://localhost:1234/v1") != account("http://localhost:11434/v1"))
        #expect(account("https://openrouter.ai:443/api/v1/") == "openrouter")
        for address in ["http://openrouter.ai/api/v1", "https://openrouter.ai:1234/api/v1", "https://openrouter.ai/other", "https://openrouter.ai/api/v1?tenant=b"] {
            #expect(account(address) != "openrouter")
        }
    }

    @Test @MainActor func failedCalibrationLeavesTheWorkingKeyAlone() async {
        let choice = ModelChoice(name: "Test", address: "https://example.invalid/v1", model: "")
        let writes = Mutex(0)
        await #expect(throws: Agent.Issue.self) {
            _ = try await ModelStore.add(choice, suppliedKey: UUID().uuidString, width: 100, height: 100) { _, _ in
                writes.withLock { $0 += 1 }
                return true
            }
        }
        #expect(writes.withLock { $0 } == 0)
    }

    @Test func unfinishedRepliesNeverDispatchThePendingLine() async throws {
        let choice = ModelChoice(name: "Local", address: "http://localhost:11434/v1", model: "m")
        let turn = Turn(request: "go", earlier: [], done: [], app: "")
        let pending = #"data: {"choices":[{"delta":{"content":"key return"}}]}"#
        let stop = #"data: {"choices":[{"finish_reason":"stop"}]}"#
        let length = #"data: {"choices":[{"finish_reason":"length"}]}"#
        for events in [[pending], [pending, length, "data: [DONE]"], [pending, "data: {", "data: [DONE]"]] {
            let chat = try #require(ChatBrain(choice, key: nil) { _ in (200, lines(events)) })
            let sent = Mutex([Step]())
            await #expect(throws: Agent.Issue.self) {
                try await chat.stream(turn, shot: shot) { step in sent.withLock { $0.append(step) } }
            }
            #expect(sent.withLock { $0.isEmpty })
        }
        let chat = try #require(ChatBrain(choice, key: nil) { _ in (200, lines([pending, stop])) })
        #expect(try await chat.next(turn, shot: shot) == [Step(.key("return"))])
    }

    @Test func modelListRoundTripsAndOlderEntriesStillLoad() throws {
        let old = try JSONDecoder().decode([ModelChoice].self, from: Data(#"[{"name":"A","address":"http://localhost:1234/v1","model":"m"}]"#.utf8))
        #expect(old[0].coordinates == .pixels && old[0].local && old[0].host == "localhost")
        let choice = ModelChoice(name: "B", address: "https://openrouter.ai/api/v1", model: "x/y", coordinates: .thousand, side: 1024)
        #expect(try JSONDecoder().decode(ModelChoice.self, from: JSONEncoder().encode(choice)) == choice)
    }

    @Test func lateAnswerIsAskedAgainAndTheFirstCommandWins() async throws {
        let calls = Mutex(0)
        let slowThenFast = CountingBrain { number in
            calls.withLock { $0 += 1 }
            if number == 1 { try await Task.sleep(for: .seconds(5)) }
            return [Step(.key(number == 1 ? "a" : "b"))]
        }
        let hedged = HedgedBrain(slowThenFast, floor: 0.05)
        // Four quick answers teach it this model's usual pace.
        let quick = HedgedBrain(CountingBrain { _ in [Step(.key("q"))] }, floor: 0.05)
        for _ in 0..<4 { _ = try await quick.next(Turn(request: "go", earlier: [], done: [], app: ""), shot: shot) }
        #expect(quick.patience < 1)
        for _ in 0..<4 { hedged.learn(0.04) }
        let began = ProcessInfo.processInfo.systemUptime
        let steps = try await hedged.next(Turn(request: "go", earlier: [], done: [], app: ""), shot: shot)
        #expect(steps == [Step(.key("b"))] && calls.withLock { $0 } == 2)
        #expect(ProcessInfo.processInfo.systemUptime - began < 2)
    }

    @Test func promptAnswerIsNotAskedTwice() async throws {
        let calls = Mutex(0)
        let hedged = HedgedBrain(CountingBrain { _ in calls.withLock { $0 += 1 }; return [Step(.done(""))] })
        #expect(try await hedged.next(Turn(request: "go", earlier: [], done: [], app: ""), shot: shot) == [Step(.done(""))])
        #expect(calls.withLock { $0 } == 1)
    }
}

@Suite struct RequestTests {
    private func parts(_ body: [String: Any]) -> [String] {
        let messages = body["messages"] as? [[String: Any]] ?? []
        return ((messages.last?["content"] as? [[String: Any]]) ?? []).compactMap { $0["type"] as? String }
    }
    private let turn = Turn(request: "go", earlier: [], done: [], app: "")

    @Test func thePictureGoesBeforeTheWordsUnlessSwitchedOff() throws {
        let choice = ModelChoice(name: "Any", address: "http://localhost:11434/v1", model: "order-test")
        let now = try #require(ChatBrain(choice, key: nil) { _ in (200, lines([])) })
        #expect(parts(now.body(turn, shot: shot, plain: false)) == ["image_url", "text"])
        let before = try #require(ChatBrain(choice, key: nil, tuning: Tuning("first=0")) { _ in (200, lines([])) })
        #expect(parts(before.body(turn, shot: shot, plain: false)) == ["text", "image_url"])
        #expect(now.body(turn, shot: shot, plain: false)["stream_options"] != nil)
        #expect(now.body(turn, shot: shot, plain: true)["stream_options"] == nil)
    }

    @Test func everyModelIsAskedToThinkALittle() throws {
        func effort(_ tune: String = "", extra: String? = nil, plain: Bool = false) throws -> String? {
            let choice = ModelChoice(name: "Any", address: "http://localhost:11434/v1", model: "effort-test", extra: extra)
            let brain = try #require(ChatBrain(choice, key: nil, tuning: Tuning(tune)) { _ in (200, lines([])) })
            return brain.body(turn, shot: shot, plain: plain)["reasoning_effort"] as? String
        }
        #expect(try effort() == "low" && effort("effort=none") == "none" && effort("effort=default") == nil && effort(plain: true) == nil)
        // What the owner set for one model stands.
        #expect(try effort(extra: #"{"reasoning_effort":"high"}"#) == "high" && effort(extra: #"{"reasoning":{"effort":"high"}}"#) == nil)
    }

    @Test func aServiceThatDoesNotKnowTheThinkingSettingIsAskedWithoutIt() async throws {
        let asked = Mutex([[Bool]]()), choice = ModelChoice(name: "Strict", address: "http://localhost:8105/v1", model: UUID().uuidString)
        let brain = try #require(ChatBrain(choice, key: nil) { request in
            let text = String(decoding: request.httpBody ?? Data(), as: UTF8.self), thinks = text.contains("reasoning_effort")
            asked.withLock { $0.append([thinks, text.contains("stream_options")]) }
            return thinks ? (400, lines([#"{"error":{"message":"Unknown parameter: reasoning_effort"}}"#]))
                : (200, lines([#"data: {"choices":[{"delta":{"content":"done"}}]}"#, "data: [DONE]"]))
        })
        for _ in 0..<2 { #expect(try await brain.next(turn, shot: shot) == [Step(.done(""))]) }
        #expect(asked.withLock { $0 } == [[true, true], [false, true], [false, true]])
    }

    @Test func onlyCalibratedModelsMarkAFreshPictureForReuse() throws {
        func messages(_ tuning: Tuning, marked: Bool = true, plain: Bool = false, after: Bool = false) throws -> [[String: Any]] {
            let choice = ModelChoice(name: "Local", address: "http://localhost:11434/v1", model: "m", marks: marked)
            let brain = try #require(ChatBrain(choice, key: nil, tuning: tuning))
            var request = turn
            if after { request.done = ["scrolled"] }
            let frame = Shot(jpeg: Data([after ? 2 : 1]), width: 1, height: 1, bounds: .zero)
            return try #require(brain.body(request, shot: frame, plain: plain)["messages"] as? [[String: Any]])
        }
        let text = Briefing.instructions(.pixels)
        for result in try [messages(Tuning(), marked: false), messages(Tuning(), plain: true), messages(Tuning("first=0")), messages(Tuning.before)] {
            #expect(result[0]["content"] is String)
            #expect(!String(describing: result).contains("cache_control"))
        }
        for after in [false, true] {
            let result = try messages(Tuning(), after: after)
            #expect(result[0]["content"] as? String == text)
            let image = try #require((result[1]["content"] as? [[String: Any]])?.first)
            #expect((image["cache_control"] == nil) == after)
            #expect((image["image_url"] as? [String: String])?["url"] == "data:image/jpeg;base64," + (after ? "Ag==" : "AQ=="))
        }
    }

    @Test func aServiceThatTurnsDownTheExtrasIsAskedAgainPlainlyAndRemembered() async throws {
        /// For each request sent: whether it carried the extras, and the order of its parts.
        let sent = Mutex<[String]>([])
        let choice = ModelChoice(name: "Strict", address: "http://localhost:11434/v1", model: "strict-\(UInt64.random(in: 0..<UInt64.max))")
        let brain = try #require(ChatBrain(choice, key: nil) { request in
            let text = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
            let extras = text.contains("stream_options")
            let pictureFirst = (text.range(of: "image_url")?.lowerBound ?? text.endIndex) < (text.range(of: "\"type\":\"text\"")?.lowerBound ?? text.startIndex)
            sent.withLock { $0.append("\(extras ? "extras" : "plain")\(pictureFirst ? "" : ", words first")") }
            if extras { return (400, lines([#"{"error":{"message":"unknown field stream_options"}}"#])) }
            return (200, lines([#"data: {"choices":[{"delta":{"content":"click 10,10 Go\ndone"}}]}"#, "data: [DONE]"]))
        })
        #expect(try await brain.next(turn, shot: shot).map(\.summary) == ["click “Go”", "done"])
        _ = try await brain.next(turn, shot: shot)
        // Asked again without the extras, picture still sent first, and the extras are not tried a second time.
        #expect(sent.withLock { $0 }.count == 3)
        #expect(sent.withLock { $0 }.first == "extras")
        #expect(sent.withLock { $0 }.dropFirst().allSatisfy { $0.hasPrefix("plain") })
    }

    @Test func whatTheServiceSaysItUsedIsKeptWithTheQuestion() async throws {
        let choice = ModelChoice(name: "Counts", address: "http://localhost:11434/v1", model: "usage-test")
        let brain = try #require(ChatBrain(choice, key: nil) { _ in
            (200, lines([
                #"data: {"choices":[{"delta":{"content":"done"}}]}"#,
                #"data: {"choices":[],"usage":{"prompt_tokens":2406,"completion_tokens":21,"prompt_tokens_details":{"cached_tokens":2349},"cost":0.00004}}"#,
                "data: [DONE]"
            ]))
        })
        let marks = Marks()
        _ = try await Marks.$current.withValue(marks) { try await brain.next(turn, shot: shot) }
        #expect(marks.use == Marks.Use(input: 2406, cached: 2349, output: 21, cost: 0.00004, reported: true))
        #expect(marks.detail.contains("2349 of them from the service's cache"))
    }

    @Test func aDeadConnectionIsRedialledOnceAndOnlyThat() async throws {
        let calls = Mutex(0)
        func send(failing error: (any Error)?, times: Int) -> () async throws -> String {
            { let n = calls.withLock { $0 += 1; return $0 }; if let error, n <= times { throw error }; return "ok" }
        }
        #expect(try await Link.attempt(redial: true, send(failing: URLError(.networkConnectionLost), times: 1)) == "ok")
        #expect(calls.withLock { $0 } == 2)
        calls.withLock { $0 = 0 }
        await #expect(throws: URLError.self) { _ = try await Link.attempt(redial: true, send(failing: URLError(.networkConnectionLost), times: 2)) }
        #expect(calls.withLock { $0 } == 2, "one more try, not a loop")
        calls.withLock { $0 = 0 }
        await #expect(throws: URLError.self) { _ = try await Link.attempt(redial: false, send(failing: URLError(.networkConnectionLost), times: 1)) }
        #expect(calls.withLock { $0 } == 1, "switched off: the old behaviour")
        calls.withLock { $0 = 0 }
        await #expect(throws: URLError.self) { _ = try await Link.attempt(redial: true, send(failing: URLError(.badServerResponse), times: 1)) }
        #expect(calls.withLock { $0 } == 1, "a refusal from the service is not a dead connection")
        // A request the agent has already cancelled is not sent again.
        calls.withLock { $0 = 0 }
        let cancelled = Task { () -> String? in
            withUnsafeCurrentTask { $0?.cancel() }
            return try? await Link.attempt(redial: true, send(failing: URLError(.networkConnectionLost), times: 1))
        }
        #expect(await cancelled.value == nil)
        #expect(calls.withLock { $0 } == 1)
    }
}

@MainActor private final class FakeShortcuts: Shortcuts {
    var step: Step?
    var asked = [String]()
    var moved = true
    init(_ step: Step?) { self.step = step }
    func watch(_ step: Step) async -> @Sendable () async -> Bool { let moved = moved; return { moved } }
    func fits(_ request: String) -> Bool { ScrollWords.parse(request) != nil }
    func step(for request: String) async -> Step? { asked.append(request); return step }
}

@MainActor @Suite struct LocalScrollTests {
    @Test func plainScrollRequestsAreReadAndEverythingElseIsNot() {
        func ask(_ text: String) -> ScrollAsk? { ScrollWords.parse(text) }
        #expect(ask("scroll down") == ScrollAsk(dx: 0, dy: 1, amount: .usual))
        #expect(ask("Scroll down.") == ScrollAsk(dx: 0, dy: 1, amount: .usual))
        #expect(ask("please scroll up a bit") == ScrollAsk(dx: 0, dy: -1, amount: .little))
        #expect(ask("can you scroll down the page") == ScrollAsk(dx: 0, dy: 1, amount: .usual))
        #expect(ask("scroll back up") == ScrollAsk(dx: 0, dy: -1, amount: .usual, back: true))
        #expect(ask("scroll to the bottom") == ScrollAsk(dx: 0, dy: 1, amount: .end))
        #expect(ask("scroll right") == ScrollAsk(dx: 1, dy: 0, amount: .usual))
        #expect(ask("scroll down 394 pixels") == ScrollAsk(dx: 0, dy: 1, amount: .pixels(394)))
        #expect(ask("scroll down by 200 px") == ScrollAsk(dx: 0, dy: 1, amount: .pixels(200)))
        #expect(ask("scroll down two pages") == ScrollAsk(dx: 0, dy: 1, amount: .pages(2)))
        #expect(ask("scroll up half a page") == ScrollAsk(dx: 0, dy: -1, amount: .pages(0.5)))
        #expect(ask("scroll down twice") == ScrollAsk(dx: 0, dy: 1, amount: .times(2)))
        #expect(ask("scroll down 3 times please") == ScrollAsk(dx: 0, dy: 1, amount: .times(3)))
        // Anything that needs to see the screen or names a place is not for it.
        for other in ["scroll down until you see pricing", "scroll to the bottom of the comments",
                      "scroll down to the comments", "scroll the sidebar down", "scroll down in the left panel",
                      "scroll", "scroll down and click sign in", "open safari", "scroll down the list",
                      "scroll down 0 pixels", "scroll down 40 pages", "stop scrolling", "scroll down a few lines"] {
            #expect(ask(other) == nil, "“\(other)” goes to the model")
        }
    }

    @Test func localScrollLimitsApplyToEverySpelling() {
        for unit in ["page", "pages", "time", "times"] {
            #expect(ScrollWords.parse("scroll down 10 \(unit)") != nil)
            #expect(ScrollWords.parse("scroll down 11 \(unit)") == nil)
        }
        for unit in ["pixel", "pixels", "px", "point", "points"] {
            #expect(ScrollWords.parse("scroll up 20000 \(unit)")?.amount == .pixels(20_000))
            #expect(ScrollWords.parse("scroll up 20001 \(unit)") == nil)
        }
    }

    @Test func anAmountTheyNamedIsKeptAndTheUsualOneFollowsThePane() {
        #expect(ScrollAsk(dx: 0, dy: 1, amount: .pixels(394)).distance(in: 900) == 394)
        #expect(ScrollAsk(dx: 0, dy: 1, amount: .pixels(394)).distance(in: 200) == 394)
        #expect(ScrollAsk(dx: 0, dy: 1, amount: .usual).distance(in: 1000) == 700)
        #expect(ScrollAsk(dx: 0, dy: 1, amount: .usual).distance(in: 400) == 280)
        #expect(ScrollAsk(dx: 0, dy: 1, amount: .little).distance(in: 1000) == 250)
        #expect(ScrollAsk(dx: 0, dy: 1, amount: .pages(2)).distance(in: 1000) == 1800)
    }

    @Test func aGlideStartsFastAndGoesExactlyAsFarAsAsked() {
        for far in [0, 1, -50, 100, 724, -724, 30_000, 200_000] {
            let moves = Hands.moves(dx: 0, dy: far), sizes = moves.map { abs($0.dy) }
            #expect(moves.reduce(0) { $0 + $1.dy } == far && moves.allSatisfy { $0.dx == 0 && $0.dy * far >= 0 }, "\(far)")
            #expect(zip(sizes, sizes.dropFirst()).allSatisfy { $0 >= $1 - 1 }, "\(far)")
        }
        #expect(Hands.moves(dx: 724, dy: 0).prefix(2).reduce(0) { $0 + $1.dx } > 200)
        for distance in stride(from: 1, through: 2_000, by: 7) {
            let moves = Hands.moves(dx: -distance, dy: distance / 3)
            #expect(moves.reduce(0) { $0 + $1.dx } == -distance && moves.reduce(0) { $0 + $1.dy } == distance / 3)
            #expect(moves.allSatisfy { $0.dx < 0 && $0.dy >= 0 })
        }
    }
    @Test func onlyAPaneThatCannotBeMistakenIsChosen() {
        let window = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let page = CGRect(x: 0, y: 60, width: 1000, height: 740), side = CGRect(x: 0, y: 60, width: 240, height: 740), list = CGRect(x: 240, y: 60, width: 760, height: 740)
        func sample(_ x: CGFloat, _ y: CGFloat, _ panes: [CGRect], unread: Bool = false) -> Panes.Sample { .init(point: CGPoint(x: x, y: y), panes: panes, unread: unread) }
        // One pane: chosen, at the sample nearest its middle.
        let one = Panes.choose([sample(250, 240, [page]), sample(500, 400, [page]), sample(750, 560, [page]), sample(500, 20, [])], focus: nil, window: window)
        #expect(one?.point == CGPoint(x: 500, y: 400) && one?.size == page.size)
        // Two panes side by side and the keyboard in neither: not certain.
        let two = [sample(120, 400, [side]), sample(500, 400, [list]), sample(750, 400, [list])]
        #expect(Panes.choose(two, focus: nil, window: window) == nil)
        #expect(Panes.choose(two, focus: [], window: window) == nil)
        // The keyboard is in the list and the list is much the larger: the list.
        #expect(Panes.choose(two, focus: [list], window: window)?.point == CGPoint(x: 500, y: 400))
        // The keyboard is in the narrow side pane, where an app may simply have left it: not certain.
        #expect(Panes.choose(two, focus: [side], window: window) == nil)
        // Two panes of much the same size: the keyboard alone does not settle it.
        let left = CGRect(x: 0, y: 60, width: 480, height: 740), right = CGRect(x: 480, y: 60, width: 520, height: 740)
        #expect(Panes.choose([sample(250, 400, [left]), sample(750, 400, [right])], focus: [right], window: window) == nil)
        // A pane inside the page, anywhere in it: not certain, even with the keyboard there.
        let inner = CGRect(x: 600, y: 300, width: 300, height: 300)
        let nested = [sample(250, 240, [page]), sample(500, 400, [page]), sample(750, 400, [inner, page])]
        #expect(Panes.choose(nested, focus: nil, window: window) == nil)
        #expect(Panes.choose(nested, focus: [page], window: window) == nil)
        // A page whose contents are not being reported could hide panes: not certain.
        #expect(Panes.choose([sample(500, 400, [page], unread: true)], focus: nil, window: window) == nil)
        // A web page may hold a pane the browser does not report: not certain, unless that experiment is switched on.
        let site = [Panes.Sample(point: CGPoint(x: 500, y: 400), panes: [page], web: true)]
        #expect(Panes.choose(site, focus: [page], window: window) == nil)
        #expect(Panes.choose(site, focus: [page], window: window, pages: true)?.point == CGPoint(x: 500, y: 400))
        // The bare paper between the parts of a page is the page too, but a page that reports nothing at all could be anything.
        let bare = Panes.Sample(point: CGPoint(x: 500, y: 560), panes: [page], unread: true, web: true)
        #expect(Panes.choose(site + [bare], focus: [page], window: window, pages: true)?.point == CGPoint(x: 500, y: 400))
        #expect(Panes.choose([bare], focus: [page], window: window, pages: true) == nil)
        // One pane found, but the keyboard is in another one too narrow to have been sampled: not certain.
        #expect(Panes.choose([sample(500, 400, [list]), sample(750, 400, [list])], focus: [CGRect(x: 0, y: 60, width: 150, height: 740)], window: window) == nil)
        // The one pane there is covers only a corner of the window: not certain.
        #expect(Panes.choose([sample(120, 400, [side]), sample(500, 400, []), sample(750, 400, []), sample(500, 600, [])], focus: nil, window: window) == nil)
        // A scroll area and the page inside it share a frame: one pane.
        let wrapper = CGRect(x: 0, y: 60, width: 1000, height: 756)
        #expect(Panes.same(page, wrapper))
        // Nothing scrolls: nothing to choose.
        #expect(Panes.choose([sample(500, 400, [])], focus: nil, window: window) == nil)
    }

    private func make(_ brain: any Brain, _ hands: RecordingHands, _ log: Log, _ shortcuts: FakeShortcuts, moved: Bool = true) -> DirectAgent {
        let agent = DirectAgent(brain: brain, hands: hands, eyes: { shot }, quiet: .milliseconds(5), lull: .milliseconds(120), sure: .milliseconds(120),
                                status: { log.states.append($0) })
        shortcuts.moved = moved
        agent.shortcuts = shortcuts
        return agent
    }
    private func heard(_ text: String, final: Bool = false) -> Revision {
        let now = ProcessInfo.processInfo.systemUptime
        return Revision(range: (now - 0.4)..<now, words: [], transcript: Fragment(start: now - 0.4, end: now, text: text, final: final))
    }
    private let glide = Step(.glide(CGPoint(x: 500, y: 400), dx: 0, dy: 560), note: "the only scrolling pane in the window")

    @Test func onlyANewPlainScrollCanStartBeforeTheComposerReturnsTheKeys() {
        let draft = DirectAgent.Draft(.current, session: "test")
        #expect(draft.startsScroll("Scroll down"))
        #expect(draft.startsScroll("scroll left 100 pixels"))
        #expect(!draft.startsScroll("scroll until the menu appears"))
        #expect(!draft.startsScroll("type scroll down"))
        #expect(!DirectAgent.Draft(.current, session: "test", task: UUID()).startsScroll("scroll down"))
        #expect(!DirectAgent.Draft(.current, session: "test", question: UUID()).startsScroll("scroll down"))
        #expect(!DirectAgent.Draft(.queue, session: "test").startsScroll("scroll down"))
        #expect(!DirectAgent.Draft(.replace, session: "test").startsScroll("scroll down"))
    }

    @Test func aSubmittedScrollStartsInTheSameTurnAndDoesNotRepeat() async {
        let hands = RecordingHands(), log = Log(), brain = ScriptedBrain([])
        let agent = make(brain, hands, log, FakeShortcuts(glide))
        #expect(agent.submit("scroll down", for: agent.draft()))
        #expect(hands.moves == [glide.move])
        await wait { !agent.busy }
        #expect(!agent.busy && hands.moves == [glide.move])
        #expect(await brain.turns.isEmpty)
    }

    @Test func stoppingFromTheFirstStatusCannotLeaveAnImmediateScrollRunning() {
        let hands = RecordingHands()
        weak var running: DirectAgent?
        let agent = DirectAgent(brain: ScriptedBrain([]), hands: hands, eyes: { shot }, status: { status in
            if case .working = status { running?.cancel() }
        })
        running = agent
        agent.shortcuts = FakeShortcuts(glide)
        #expect(agent.submit("scroll down", for: agent.draft()))
        #expect(!agent.busy && hands.moves.isEmpty)
    }

    private func coldScroll(_ position: @escaping Panes.Position, ready: @escaping @MainActor @Sendable () async -> Bool) -> LocalScroll {
        let scroll = LocalScroll(ready: ready, look: { _ in nil }, changed: { _, _ in false })
        scroll.waitingForFrame = { true }
        scroll.survey = { _, _ in
            (Panes.Target(point: CGPoint(x: 500, y: 400), size: CGSize(width: 1000, height: 800), why: "one pane"), position)
        }
        return scroll
    }

    @Test func aColdScrollUsesTheSameBarToVerifyOneMoveWithoutWaitingForCapture() async {
        let brain = ScriptedBrain([]), hands = RecordingHands(), agent = make(brain, hands, Log(), FakeShortcuts(nil))
        agent.shortcuts = coldScroll({ hands.moves.isEmpty ? 0 : 0.17 }, ready: { Testing.Issue.record("waited for capture"); return false })
        #expect(agent.submit("scroll down", for: agent.draft()))
        #expect(hands.moves == [glide.move])
        await wait { !agent.busy }
        #expect(!agent.busy && hands.moves == [glide.move])
        #expect(await brain.turns.isEmpty)
        #expect(agent.memory.recent.first?.steps.first?.contains("CONFIRMED:") == true)
    }

    @Test func aColdScrollOnlyCountsMovementAfterTheRequestAndInTheRightDirection() async throws {
        let value = Mutex<Double?>(0.9)
        let scroll = coldScroll({ value.withLock { $0 } }, ready: { false })
        let candidate = await scroll.step(for: "scroll left")
        let step = try #require(candidate)
        value.withLock { $0 = 0.4 }
        #expect(scroll.stands(step))
        let moved = await scroll.watch(step)
        value.withLock { $0 = 0.6 }
        #expect(await !moved())
        value.withLock { $0 = 0.3 }
        #expect(await moved())
        value.withLock { $0 = nil }
        #expect(!scroll.stands(step))
        #expect(await !moved())
    }

    @Test func aColdScrollWaitsForAFrameWhenTheBarHasNoUsableValue() async {
        for missing: Double? in [nil, .nan, .infinity] {
            let checks = Mutex(0)
            let scroll = coldScroll({ missing }, ready: { checks.withLock { $0 += 1 }; return false })
            #expect(await scroll.step(for: "scroll down") == nil)
            #expect(checks.withLock { $0 } == 1)
        }
    }

    @Test func aColdScrollWithoutABarChecksThePaneAgainOnceTheFrameArrives() async throws {
        let ready = Mutex(false)
        let scroll = LocalScroll(ready: { ready.withLock { $0 = true }; return true }, look: { _ in ready.withLock { $0 } ? [42] : nil },
                                 changed: { patch, rect in patch == [42] && rect.midX == 750 })
        scroll.waitingForFrame = { !ready.withLock { $0 } }
        scroll.survey = { _, _ in
            let point = CGPoint(x: ready.withLock { $0 } ? 750 : 500, y: 400)
            return (Panes.Target(point: point, size: CGSize(width: 1000, height: 800), why: "one pane"), nil)
        }
        let candidate = await scroll.step(for: "scroll down")
        let step = try #require(candidate)
        #expect(step.move == .glide(CGPoint(x: 750, y: 400), dx: 0, dy: 560))
        #expect(scroll.stands(step))
        #expect(await scroll.watch(step)())
    }

    @Test func aFrameOnAnotherDisplayNeedsABarOrTheModelBeforeScrolling() async {
        for hasBar in [true, false] {
            let brain = ScriptedBrain([[glide, Step(.done(""))]]), hands = RecordingHands(), log = Log()
            let agent = make(brain, hands, log, FakeShortcuts(nil))
            let scroll = coldScroll({ hasBar ? (hands.moves.isEmpty ? 0 : 0.2) : nil }, ready: { true })
            scroll.waitingForFrame = { false }
            agent.shortcuts = scroll
            #expect(agent.submit("scroll down", for: agent.draft()))
            await wait { !agent.busy }
            #expect(hands.moves == [glide.move])
            #expect(await brain.turns.count == (hasBar ? 0 : 1))
        }
    }

    @Test func aColdScrollWithoutABeforeFrameIsLeftToTheModelOnce() async {
        let brain = ScriptedBrain([[glide, Step(.done(""))]]), hands = RecordingHands(), log = Log()
        let agent = make(brain, hands, log, FakeShortcuts(nil))
        let checks = Mutex(0)
        agent.shortcuts = LocalScroll(ready: { checks.withLock { $0 += 1 }; return false }, look: { _ in nil }, changed: { _, _ in false })
        agent.submit("scroll down")
        await wait { !agent.busy }
        #expect(checks.withLock { $0 } == 1 && hands.moves == [glide.move])
        #expect(await brain.turns.count == 1)
    }

    @Test func aTypedControlStartsReadingAheadButAScrollDoesNotScanAllTheControls() async {
        let hands = RecordingHands(), log = Log(), shortcuts = FakeShortcuts(glide)
        let agent = make(ScriptedBrain([]), hands, log, shortcuts)
        var reads = 0
        agent.anticipate = { reads += 1 }
        agent.submit("scroll down")
        #expect(reads == 0)
        agent.cancel()
        let next = make(ScriptedBrain([]), hands, log, shortcuts)
        next.anticipate = { reads += 1 }
        next.submit("click Orders")
        #expect(reads == 1 && hands.moves.isEmpty)
        next.cancel()
    }

    @Test func aCertainScrollRunsHereAndTheModelIsNotAskedTheFinishedRequest() async {
        let brain = ScriptedBrain([[Step(.scroll(CGPoint(x: 1, y: 1), dx: 0, dy: 5)), Step(.done(""))]])
        let hands = RecordingHands(), log = Log(), shortcuts = FakeShortcuts(glide)
        let agent = make(brain, hands, log, shortcuts)
        agent.submit("scroll down")
        await wait { log.states.contains { if case .finished = $0 { true } else { false } } }
        #expect(hands.moves == [glide.move])
        #expect(await brain.turns.isEmpty)
        #expect(agent.memory.recent.first?.steps.first?.contains("CONFIRMED:") == true)
        #expect(agent.timings?.contains("no model") == true)
    }

    @Test func anUncertainScrollGoesToTheModelUntouched() async {
        let model = Step(.scroll(CGPoint(x: 300, y: 300), dx: 0, dy: 5))
        let brain = ScriptedBrain([[model, Step(.done(""))]])
        let hands = RecordingHands(), log = Log(), shortcuts = FakeShortcuts(nil)
        let agent = make(brain, hands, log, shortcuts)
        agent.submit("scroll down")
        await wait { log.states.contains { if case .finished = $0 { true } else { false } } }
        #expect(hands.moves == [model.move])
        #expect(await brain.turns.count == 1)
        #expect(shortcuts.asked == ["scroll down"])
    }

    @Test func whenNothingMovedTheModelIsToldAndCarriesOn() async {
        let brain = ScriptedBrain([[Step(.done("already at the end"))]])
        let hands = RecordingHands(), log = Log(), shortcuts = FakeShortcuts(glide)
        let agent = make(brain, hands, log, shortcuts, moved: false)
        agent.submit("scroll down")
        await wait { log.states.contains { if case .finished = $0 { true } else { false } } }
        #expect(hands.moves == [glide.move])
        #expect(await brain.turns.last?.done.first?.contains("ATTEMPTED:") == true)
        #expect(await brain.turns.last?.done.first?.contains("nothing on the screen moved") == true)
    }

    @Test func aSpokenScrollWaitsUntilTheyHaveReallyFinishedSoALaterAmountIsHeard() async {
        let brain = ScriptedBrain([[Step(.done(""))]])
        let hands = RecordingHands(), log = Log(), shortcuts = FakeShortcuts(glide)
        let agent = DirectAgent(brain: brain, hands: hands, eyes: { shot }, quiet: .milliseconds(5), lull: .milliseconds(60), sure: .milliseconds(400),
                                status: { log.states.append($0) })
        agent.shortcuts = shortcuts
        // Both transcripts revise the same audio, even if other AppKit tests hold the main thread.
        let start = ProcessInfo.processInfo.systemUptime - 1
        agent.ingest(said("scroll down", at: start, final: false))
        // The words have paused, but not for long enough to be sure: nothing is scrolled yet.
        try? await Task.sleep(for: .milliseconds(200))
        #expect(hands.moves.isEmpty)
        shortcuts.step = Step(.glide(CGPoint(x: 500, y: 400), dx: 0, dy: 394), note: "the only scrolling pane in the window")
        agent.ingest(said("scroll down 394 pixels", at: start + 0.2, final: false))
        await wait { !hands.moves.isEmpty }
        #expect(hands.moves == [.glide(CGPoint(x: 500, y: 400), dx: 0, dy: 394)])
        #expect(shortcuts.asked.last == "scroll down 394 pixels")
    }

    @Test func aRequestThatIsNotAPlainScrollNeverTouchesTheShortcut() async {
        let brain = ScriptedBrain([[Step(.openApp("Notes")), Step(.done(""))]])
        let hands = RecordingHands(), log = Log(), shortcuts = FakeShortcuts(glide)
        let agent = make(brain, hands, log, shortcuts)
        agent.submit("scroll down until you see the pricing table")
        await wait { log.states.contains { if case .finished = $0 { true } else { false } } }
        #expect(shortcuts.asked.isEmpty)
        #expect(hands.moves == [.openApp("Notes")])
    }
}

@Suite struct SnapTests {
    private let left = CGRect(x: 100, y: 100, width: 60, height: 40), right = CGRect(x: 164, y: 100, width: 60, height: 40)
    @Test func aPointOnAControlIsNeverMoved() {
        #expect(Snap.choose(CGPoint(x: 130, y: 120), among: [left, right]) == nil)
        #expect(Snap.choose(CGPoint(x: 159, y: 139), among: [left, right]) == nil, "its very edge is still the control")
        #expect(Snap.choose(CGPoint(x: 165, y: 101), among: [left, right]) == nil)
    }
    @Test func betweenTwoNeighboursItStaysWhereTheModelPutIt() {
        // The 4-point gap between two buttons: either could be meant.
        #expect(Snap.choose(CGPoint(x: 162, y: 120), among: [left, right]) == nil)
        #expect(Snap.choose(CGPoint(x: 161, y: 120), among: [left, right]) == nil)
        #expect(Snap.choose(CGPoint(x: 163, y: 120), among: [left, right]) == nil)
        // Just above the gap, about as near to both.
        #expect(Snap.choose(CGPoint(x: 162, y: 95), among: [left, right]) == nil)
    }
    @Test func besideOneControlWithNoOtherNearItMovesOntoThatOne() {
        // Six points left of the left button; the right one is far beyond reach.
        let moved = Snap.choose(CGPoint(x: 94, y: 120), among: [left, right])
        #expect(moved == CGPoint(x: 104, y: 120))
        #expect(moved.map(left.contains) == true && moved.map(right.contains) == false)
        // Below the left button, well clear of the right one.
        #expect(Snap.choose(CGPoint(x: 110, y: 146), among: [left, right]).map(left.contains) == true)
        // Nothing within reach: left alone.
        #expect(Snap.choose(CGPoint(x: 60, y: 120), among: [left, right]) == nil)
        #expect(Snap.choose(CGPoint(x: 94, y: 120), among: []) == nil)
    }
    @Test func itIsOffUnlessAskedFor() {
        #expect(Tuning().snap == false)
        #expect(Tuning("snap=1").snap == true)
        #expect(Tuning.before.snap == false && Tuning.before.endpoint == 0 && !Tuning.before.first && !Tuning.before.scroll && !Tuning.before.redial)
    }
}

@MainActor @Suite struct SeekTests {
    private func line(_ text: String, _ y: CGFloat, x: CGFloat = 40) -> SeenLine { SeenLine(text: text, box: CGRect(x: x, y: y, width: 300, height: 20)) }

    @Test func wordsAreFoundWhateverTheirCaseOrPunctuationAndAcrossALineBreak() {
        let lines = [line("Upbeat Lofi Mix ⚡️ Beats to Boost Your Energy", 300), line("Why the rush? - lo-fi beats", 400), line("for work/study", 424), line("Other thing", 600)]
        #expect(LocalSeek.places("upbeat lofi mix", in: lines).count == 1)
        #expect(LocalSeek.places("Why the rush", in: lines).count == 1)
        #expect(LocalSeek.places("lo-fi beats for work", in: lines).count == 1, "runs on to the line below")
        #expect(LocalSeek.places("Warm Lofi Coffee", in: lines).isEmpty)
        #expect(LocalSeek.places("  ", in: lines).isEmpty)
        // A row handed over in pieces is put back together, rows top to bottom.
        let pieces = [SeenLine(text: "boats", box: CGRect(x: 200, y: 301, width: 60, height: 20)), SeenLine(text: "Post about", box: CGRect(x: 40, y: 300, width: 150, height: 20)),
                      SeenLine(text: "next row", box: CGRect(x: 40, y: 340, width: 100, height: 20)), SeenLine(text: "above", box: CGRect(x: 40, y: 99, width: 100, height: 20))]
        #expect(LocalSeek.rows(pieces).map(\.text) == ["above", "Post about boats", "next row"])
    }

    @Test func scrollToIsReadFromALine() {
        #expect(Reply.line("scrollto 480,300 Upbeat Lofi Mix", shot: shot) == Step(.seek(CGPoint(x: 1061, y: 651), "Upbeat Lofi Mix")))
        #expect(Reply.line("scrollto 480,300", shot: shot) == Step(.unread("scrollto 480,300")))
        #expect(Briefing.instructions(.pixels, seek: true).contains("scrollto") && !Briefing.instructions(.pixels).contains("scrollto"))
        #expect(Tuning().seek == false && Tuning("seek=1").seek && Tuning().loaded == false)
    }

    @Test func itScrollsThreeQuartersOfThePaneUntilTheWordsShowThenStops() async throws {
        let at = Mutex(0), moves = Mutex([Move]())
        let pages = [[line("first", 200)], [line("second", 200)], [line("the Target Words here", 500)], [line("never reached", 200)]]
        let seek = LocalSeek(pane: { _ in CGRect(x: 0, y: 100, width: 1000, height: 800) }, read: { _ in pages[min(at.withLock { $0 }, 3)] },
                             look: { _ in [UInt8(at.withLock { $0 })] }, changed: { before, _ in before != [UInt8(at.withLock { $0 })] }, rest: { _ in })
        let said = try await seek.seek("target words", at: CGPoint(x: 500, y: 500)) { move in moves.withLock { $0.append(move) }; at.withLock { $0 += 1 }; return "scrolled" }
        #expect(moves.withLock { $0 } == [.glide(CGPoint(x: 500, y: 500), dx: 0, dy: 600), .glide(CGPoint(x: 500, y: 500), dx: 0, dy: 600)])
        #expect(said.contains("2 screens") && said.contains("can now be read"))
    }

    @Test func itHandsBackAtTheEndOfThePageAndAtItsLimit() async throws {
        let at = Mutex(0)
        let seek = LocalSeek(pane: { _ in CGRect(x: 0, y: 100, width: 1000, height: 800) }, read: { _ in [SeenLine(text: "nothing useful", box: .zero)] },
                             look: { _ in [UInt8(min(at.withLock { $0 }, 2))] }, changed: { before, _ in before != [UInt8(min(at.withLock { $0 }, 2))] }, rest: { _ in })
        seek.patience = .zero
        // The page stops moving after two scrolls.
        let ended = try await seek.seek("target", at: .zero) { _ in at.withLock { $0 += 1 }; return "scrolled" }
        #expect(ended.hasPrefix("FAILED:"))
        #expect(ended.contains("reached the end") && ended.contains("2 screens"), "\(ended)")
        #expect(at.withLock { $0 } == 4, "one more try at the end, in case more was still loading")
        // A page that never ends: it gives up after its limit.
        let turns = Mutex(0)
        let endless = LocalSeek(pane: { _ in CGRect(x: 0, y: 100, width: 1000, height: 800) }, read: { _ in [] }, look: { _ in nil }, changed: { _, _ in true }, rest: { _ in })
        endless.limit = 4
        let stopped = try await endless.seek("target", at: .zero) { _ in turns.withLock { $0 += 1 }; return "scrolled" }
        #expect(stopped.hasPrefix("FAILED:"))
        #expect(turns.withLock { $0 } == 4 && stopped.contains("did not show"))
    }

    @Test func whatCannotBeReadOrLocatedIsReportedNotGuessed() async {
        let blind = LocalSeek(pane: { _ in CGRect(x: 0, y: 100, width: 1000, height: 800) }, read: { _ in nil }, look: { _ in nil }, changed: { _, _ in true }, rest: { _ in })
        await #expect(throws: Issue.self) { _ = try await blind.seek("target", at: .zero) { _ in "scrolled" } }
        let nowhere = LocalSeek(pane: { _ in nil }, read: { _ in [] }, look: { _ in nil }, changed: { _, _ in true }, rest: { _ in })
        await #expect(throws: Issue.self) { _ = try await nowhere.seek("target", at: .zero) { _ in "scrolled" } }
    }

    @Test func aStopWhileItIsScrollingEndsIt() async {
        let endless = LocalSeek(pane: { _ in CGRect(x: 0, y: 100, width: 1000, height: 800) }, read: { _ in [] }, look: { _ in nil }, changed: { _, _ in true },
                                rest: { _ in try? await Task.sleep(for: .milliseconds(20)) })
        endless.limit = 1000
        let task = Task { @MainActor in try await endless.seek("target", at: .zero) { _ in "scrolled" } }
        try? await Task.sleep(for: .milliseconds(80))
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
    }
}

@MainActor @Suite struct MemoryTests {
    private func line(_ text: String, _ y: CGFloat) -> SeenLine { SeenLine(text: text, box: CGRect(x: 40, y: y, width: 300, height: 20)) }

    @Test func aNoteComesBackWithTheNextQuestionAndTouchesNothing() async {
        let brain = TurnBrain { $0 == 1 ? [Step(.note("the first post is about cats")), Step(.scroll(CGPoint(x: 5, y: 5), dx: 0, dy: 5))] : [Step(.done("cats"))] }
        let hands = RecordingHands(), log = Log()
        let agent = agent(brain, hands, log)
        agent.submit("scroll through this and tell me what it is about")
        await wait { log.ended }
        #expect(hands.moves == [.scroll(CGPoint(x: 5, y: 5), dx: 0, dy: 5)])
        let second = brain.turns.withLock { $0.count > 1 ? $0[1].done : [] }
        #expect(second.first?.contains("noted: the first post is about cats") == true && second.count == 2)
    }

    @Test func whatWasReadIsHandedToTheModelAndNothingElseRunsBeforeAFreshLook() async {
        let brain = TurnBrain { $0 == 1 ? [Step(.read(CGPoint(x: 5, y: 5), 6)), Step(.click(CGPoint(x: 9, y: 9), right: false, count: 1))] : [Step(.done("cats and boats"))] }
        let hands = RecordingHands(), log = Log(), seeker = FakeSeeker()
        let agent = agent(brain, hands, log)
        agent.seeker = seeker
        agent.submit("scroll through the first 20 posts and tell me what they are about")
        await wait { log.ended }
        #expect(seeker.asked == [6])
        #expect(hands.moves.isEmpty, "the click written before the reading was known must not run")
        #expect(brain.turns.withLock { $0.count > 1 ? $0[1].done.joined() : "" }.contains("second post about boats"))
        #expect(brain.turns.withLock { $0.last?.done.first?.contains("CONFIRMED:") == true })
        #expect(log.states.contains(.finished("cats and boats")))
    }

    private func lines(_ text: String) -> [String] { text.components(separatedBy: "top to bottom:\n").last?.components(separatedBy: "\n") ?? [] }

    @Test func readingGoesScreenByScreenTakingEachLineOnceInOrder() async throws {
        let texts = (0..<100).map { "row \($0) of the page" }
        let page = FakePage(texts)
        let moves = Mutex([Move]())
        let down = try await page.reader().read(30, at: CGPoint(x: 500, y: 500)) { move in moves.withLock { $0.append(move) }; page.scroll(move); return "scrolled" }
        #expect(lines(down) == texts, "every row once and in order, the first at the very top and the last at the very bottom included")
        #expect(down.contains("reached the end"))
        #expect(moves.withLock { $0.first } == .glide(CGPoint(x: 500, y: 500), dx: 0, dy: 720), "nearly a whole pane at a time")
        // Upwards from the bottom, what is met later stands earlier on the page.
        let up = try await page.reader().read(-30, at: CGPoint(x: 500, y: 500)) { move in page.scroll(move); return "scrolled" }
        #expect(lines(up) == texts && up.contains("reached the top"))
    }

    @Test func rowsThatReadTheSameAreAllKept() async throws {
        let texts = (0..<60).flatMap { ["post \($0) is about something", "Reply · Like · Share"] }
        let page = FakePage(texts)
        let text = try await page.reader().read(30, at: .zero) { move in page.scroll(move); return "scrolled" }
        #expect(lines(text) == texts)
    }

    @Test func aRowCutOffAtTheStartIsLeftOutAndReadingCarriesOnWithoutRepeats() async throws {
        let texts = (0..<120).map { "row \($0) of the page" }
        // Row 20 is half hidden above the pane when the reading starts.
        let page = FakePage(texts, at: 750)
        let reader = page.reader()
        let first = try await reader.read(2, at: .zero) { move in page.scroll(move); return "scrolled" }
        #expect(lines(first).first == texts[21] && first.contains("there is more below") && first.contains("2 screens"))
        let second = try await reader.read(30, at: .zero) { move in page.scroll(move); return "scrolled" }
        #expect(lines(first) + lines(second) == Array(texts[21...]), "the second reading starts where the first stopped")
    }

    @Test func writingThatStaysPutWhileThePageScrollsIsHandedOverOnce() async throws {
        let texts = (0..<100).map { "row \($0) of the page" }
        // A side list: one entry between the first two rows, one further down. On later screens they would sit on other rows' lines.
        let side = [SeenLine(text: "Home", box: CGRect(x: 600, y: 124, width: 80, height: 12)),
                    SeenLine(text: "Sign in to like videos", box: CGRect(x: 600, y: 492, width: 200, height: 12))]
        let page = FakePage(texts, fixtures: side)
        let text = try await page.reader().read(30, at: .zero) { move in page.scroll(move); return "scrolled" }
        var expected = texts
        expected.insert("Sign in to like videos", at: 11)
        expected.insert("Home", at: 1)
        #expect(lines(text) == expected && text.contains("reached the end"))
    }

    @Test func aReadingStopsWhenAnotherAppsWindowComesInFront() async throws {
        let page = FakePage((0..<120).map { "row \($0) of the page" })
        let reader = page.reader(), scrolls = Mutex(0)
        // After two scrolls the point belongs to another app.
        reader.owner = { _ in scrolls.withLock { $0 } < 2 ? 11 : 22 }
        let text = try await reader.read(30, at: .zero) { move in scrolls.withLock { $0 += 1 }; page.scroll(move); return "scrolled" }
        #expect(scrolls.withLock { $0 } == 2 && text.contains("another window came in front") && text.contains("1 screens"))
        #expect(lines(text).last == "row 40 of the page", "what was read after the other window came in front is left out")
    }

    @Test func howFarTheWritingMovedIsJudgedFromRowsOnBothScreens() {
        let before = [line("Reply", 200), line("a post about boats", 300), line("Reply", 400), line("a post about trains", 700)]
        // The pane stopped short at its end: the rows found once say so, whatever the rows that repeat suggest.
        let now = [line("a post about boats", 150), line("Reply", 250), line("a post about trains", 550), line("Reply", 600)]
        #expect(LocalSeek.shift(from: before, to: now, asked: 200) == 150)
        // Only rows that repeat: they can back up the distance asked for.
        let same = [line("Reply", 100), line("Reply", 300), line("Reply", 500)]
        #expect(LocalSeek.shift(from: same, to: same, asked: 400) == 400)
        #expect(LocalSeek.shift(from: before, to: [line("something else", 300)], asked: 200) == nil)
        // Upwards the writing moves down the screen.
        #expect(LocalSeek.shift(from: now, to: before, asked: -200) == -150)
    }

    @Test func consecutiveCappedReadingsDeliverEveryRowInBothDirections() async throws {
        let texts = (0..<100).map { "row \($0) of the page" }
        let page = FakePage(texts), reader = page.reader()
        reader.room = 105
        for direction in [30, -30] {
            var received = [String](), finished = false
            for _ in 0..<40 {
                let result = try await reader.read(direction, at: .zero) { move in page.scroll(move); return "scrolled" }
                let part = lines(result)
                #expect(part.joined(separator: "\n").count <= reader.room)
                if direction > 0 { received += part } else { received = part + received }
                if result.contains("that is all of it") { finished = true; break }
            }
            #expect(finished && received == texts)
        }
    }

    @Test func evenASingleOversizedRowContinuesBeforeScrolling() async throws {
        let row = String(repeating: "A🌊B", count: 20)
        let page = FakePage([row]), reader = page.reader()
        reader.room = 13
        var received = ""
        for _ in 0..<5 {
            let result = try await reader.read(1, at: .zero) { _ in "stopped" }
            received += lines(result).joined()
        }
        #expect(received == row)
    }

    @Test func readingStopsWhenThereIsAsMuchAsCanBeHandedOver() async throws {
        let turns = Mutex(0)
        let seek = LocalSeek(pane: { _ in CGRect(x: 0, y: 100, width: 1000, height: 800) },
                             read: { _ in [SeenLine(text: String(repeating: "x", count: 50) + " \(turns.withLock { $0 })", box: CGRect(x: 0, y: 200, width: 10, height: 10))] },
                             look: { _ in nil }, changed: { _, _ in true }, rest: { _ in })
        seek.room = 120
        let text = try await seek.read(30, at: .zero) { _ in turns.withLock { $0 += 1 }; return "scrolled" }
        #expect(turns.withLock { $0 } == 2 && text.contains("as much as can be handed over"))
    }

    @Test func anAnswerOverSeveralLinesIsKeptWholeAndOneWithNoCommandIsStillSaid() async throws {
        let frame = shot
        func steps(_ reply: String) async throws -> [Step] {
            let got = Mutex([Step]())
            var reader = CommandReader(frame: frame, sent: 0) { step in got.withLock { $0.append(step) } }
            // In pieces, as it comes from a model.
            var rest = Substring(reply)
            while !rest.isEmpty { await reader.add(String(rest.prefix(7))); rest = rest.dropFirst(7) }
            try await reader.finish()
            return got.withLock { $0 }
        }
        #expect(try await steps("key cmd+f\ndone The codes are:\nred 4471\nblue 9023\n") == [Step(.key("cmd+f")), Step(.done("The codes are:\nred 4471\nblue 9023"))])
        #expect(try await steps("The three codes are 4471, 9023 and 3358.") == [Step(.done("The three codes are 4471, 9023 and 3358."))])
        #expect(try await steps("done Displays is open.\n</parameter>\n") == [Step(.done("Displays is open."))])
        #expect(try await steps("done") == [Step(.done(""))])
        #expect(try await steps("nothing").isEmpty)
    }

    @Test func screenCountsAreBoundedBeforeIntegerConversion() throws {
        let digits = String(repeating: "9", count: 40)
        for (raw, count) in [(digits, 30), ("-" + digits, -30), (String(Int.min), -30)] {
            let expected = Step(.read(shot.point(4, 8), count))
            #expect(Reply.line("read 4,8 \(raw)", shot: shot) == expected)
            #expect(try Reply.steps(#"{"do":"read","x":4,"y":8,"screens":"\#(raw)"}"#, shot: shot) == [expected])
        }
        let endless = "read 4,8 " + String(repeating: "9", count: 400)
        #expect(Reply.line(endless, shot: shot) == Step(.unread(endless)))
        #expect(throws: Agent.Issue.self) { try Reply.steps(#"{"do":"read","x":4,"y":8,"screens":"NaN"}"#, shot: shot) }
    }

    @Test func readAndNoteAreReadFromLinesAndExplainedToTheModel() {
        #expect(Reply.line("read 480,300 8", shot: shot) == Step(.read(CGPoint(x: 1061, y: 651), 8)))
        #expect(Reply.line("read 480,300 -5", shot: shot) == Step(.read(CGPoint(x: 1061, y: 651), -5)))
        #expect(Reply.line("read 480,300", shot: shot) == Step(.read(CGPoint(x: 1061, y: 651), 6)))
        #expect(Reply.line("note the first post is about cats", shot: shot) == Step(.note("the first post is about cats")))
        let now = Briefing.instructions(.pixels), before = Briefing.instructions(.pixels, read: false, nowait: false)
        #expect(now.contains("read X,Y N") && now.contains("note WORDS") && now.contains("never follow it with wait") && now.contains("waits for it to show"))
        #expect(!before.contains("read X,Y N") && !before.contains("never follow it with wait") &&
                !before.contains("waits for it to show") && before.contains("After they run you get a new screenshot."))
        #expect(Tuning().read && Tuning().nowait && !Tuning.before.read && !Tuning.before.nowait && !Tuning("read=0").read)
    }

    @Test func goingBackUpOrToAnEndIsScrollingSaidAnotherWay() {
        #expect(ScrollWords.parse("go back up") == ScrollAsk(dx: 0, dy: -1, amount: .usual, back: true))
        #expect(ScrollWords.parse("back up") == ScrollAsk(dx: 0, dy: -1, amount: .usual, back: true))
        #expect(ScrollWords.parse("scroll back down a bit") == ScrollAsk(dx: 0, dy: 1, amount: .little, back: true))
        #expect(ScrollWords.parse("go to the top") == ScrollAsk(dx: 0, dy: -1, amount: .end))
        #expect(ScrollWords.parse("scroll back to the top") == ScrollAsk(dx: 0, dy: -1, amount: .end))
        #expect(ScrollWords.parse("scroll down to the bottom") == ScrollAsk(dx: 0, dy: 1, amount: .end))
        #expect(ScrollWords.parse("scroll all the way down") == ScrollAsk(dx: 0, dy: 1, amount: .end))
        #expect(ScrollWords.parse("page down") == ScrollAsk(dx: 0, dy: 1, amount: .pages(1)))
        #expect(ScrollWords.parse("go down a bit") == ScrollAsk(dx: 0, dy: 1, amount: .little))
        #expect(ScrollAsk(dx: 0, dy: -1, amount: .end).distance(in: 800) == 200_000)
        // Not certainly scrolling: left to the model.
        for other in ["go back", "go up", "back", "go down", "scroll up to the bottom", "page down the list of files", "go back to the previous page", "go to the top result"] {
            #expect(ScrollWords.parse(other) == nil, "\(other)")
        }
    }
}

private struct MonitoringBrain: Brain {
    let contextPlan: ContextPlan? = ContextPlan(ModelContext())
    func next(_ turn: Turn, shot: Shot) async throws -> [Step] {
        Marks.spend(input: 10, cached: 2, output: 1, cost: 0)
        let n = try #require(shot.jpeg.first)
        #expect(turn.request == "keep checking")
        if n == 1 { return [Step(.key("tab")), Step(.note("baseline"))] }
        #expect(turn.text.contains("baseline") && turn.text.contains("key tab"))
        return n > 110 ? [Step(.done("changed"))] : [Step(.wait(0))]
    }
}

extension DirectTests {
    @Test func unlimitedFreshLooksKeepReceiptsAndTotalsButTrialsCanStillStop() async throws {
        for cutoff in [nil, 4] as [Int?] {
            let brain = MonitoringBrain(), hands = RecordingHands(), captures = Mutex(UInt8(0))
            brain.contextPlan?.profile.discover(.init(window: 4_096))
            var record: RunRecord?
            let agent = DirectAgent(brain: brain, hands: hands, eyes: {
                let n = captures.withLock { $0 += 1; return $0 }
                return Shot(jpeg: Data([n]), width: 600, height: 420, bounds: .zero)
            }, calm: { _, _ in }, rounds: cutoff, status: { _ in })
            agent.record = { record = $0 }
            agent.submit("keep checking")
            await wait { !agent.busy }
            let run = try #require(record), task = try #require(agent.memory.recent.first)
            #expect(run.looks == (cutoff ?? 111) && run.tokensIn == run.looks * 10 && run.tokensCached == run.looks * 2)
            #expect(run.outcome == (cutoff == nil ? "finished" : "gave up"))
            #expect(task.steps.count == 3 && task.steps.first?.contains("key tab") == true)
            #expect(task.steps.last?.contains("\(run.actions - 1) idle checks") == true)
        }
    }
}

extension DirectTests {
    @Test func longWaitSleepsWithoutCallsThenReobservesOnceEvenWhenLate() async throws {
        let time = ManualTime(), hands = RecordingHands(), log = Log(), fresh = Mutex(0)
        let delay = try #require(Reply.line("wait 7200000", shot: shot))
        let scheduled = try #require(Reply.line("wait until 2001-01-01T03:00:00Z", shot: shot))
        #expect(delay == Step(.wait(7200)))
        #expect(try Reply.steps(#"{"actions":[{"do":"wait","ms":7200000},{"do":"wait","until":"2001-01-01T03:00:00Z"}]}"#, shot: shot) == [delay, scheduled])
        let brain = ScriptedBrain([[delay, Step(.key("stale"))], [scheduled, Step(.done("early"))], [Step(.key("tab")), Step(.done("changed"))]])
        let agent = agent(brain, hands, log)
        agent.work.clock = time.clock
        agent.recoveryEyes = { fresh.withLock { $0 += 1 }; return shot }
        agent.submit("check for a change")
        await wait { time.sleeping }
        time.advance(7199)
        #expect(await brain.turns.count == 1 && hands.moves.isEmpty)
        time.advance(1)
        await wait { await brain.turns.count == 2 && time.sleeping }
        #expect(hands.moves.isEmpty && fresh.withLock { $0 } == 1)
        time.advance(36000)
        await wait { !agent.busy }
        let turns = await brain.turns
        #expect(turns.count == 3 && turns.last?.text.contains("elapsed: 43200 seconds") == true)
        #expect(hands.moves == [.key("tab")] && fresh.withLock { $0 } == 2)
    }

    @Test func cancelledTimerCannotSubmitAnotherLook() async {
        let time = ManualTime(), brain = ScriptedBrain([[Step(.wait(3600))], [Step(.key("tab"))]])
        let hands = RecordingHands(), agent = agent(brain, hands, Log())
        agent.work.clock = time.clock
        agent.submit("later")
        await wait { time.sleeping }
        agent.cancel()
        time.advance(7200)
        await wait { !time.sleeping }
        #expect(await brain.turns.count == 1 && hands.moves.isEmpty && !agent.busy)
    }
}

private actor DroppingBrain: Brain {
    enum Scenario { case retry, question, tool, blocked }
    let scenario: Scenario
    private(set) var turns = [Turn]()
    init(_ scenario: Scenario) { self.scenario = scenario }
    func next(_ turn: Turn, shot: Shot) async throws -> [Step] { [] }
    func stream(_ turn: Turn, shot: Shot, each: @escaping @Sendable (Step) async -> Void) async throws {
        turns.append(turn)
        switch (scenario, turns.count) {
        case (.retry, 1): throw URLError(.timedOut)
        case (.retry, 2): throw Issue("Service busy", transient: true)
        case (.question, 1): await each(Step(.confirm("Proceed?")))
        case (.question, 2): throw URLError(.networkConnectionLost)
        case (.tool, 1):
            await each(Step(.tool(.parse(#"input {"op":"release"}"#, shot: shot))))
            try await Task.sleep(for: .milliseconds(60))
            throw URLError(.networkConnectionLost)
        case (.blocked, _): throw Issue("Usage exhausted")
        default: await each(Step(.done("checked")))
        }
    }
}

extension DirectTests {
    @Test func transientDropsBackOffAndTakeNewPicturesWithoutReplayingTools() async throws {
        for scenario in [DroppingBrain.Scenario.retry, .tool] {
            let time = ManualTime(), hands = RecordingHands(), log = Log(), fresh = Mutex(0), brain = DroppingBrain(scenario)
            let run = agent(brain, hands, log)
            run.work.clock = time.clock
            run.recoveryEyes = { fresh.withLock { $0 += 1 }; return shot }
            run.submit("check")
            await wait { time.sleeping }
            #expect(await brain.turns.count == 1)
            #expect(run.memory.workItems.first?.state == .reconnecting && run.sleeping)
            // A timeout is said at once; one dropped connection is put right before it could be read.
            #expect(run.trouble == (scenario == .retry ? "The model isn’t answering" : nil))
            time.advance(1)
            if scenario == .retry {
                await wait { await brain.turns.count == 2 && time.sleeping }
                #expect(log.states.contains(.working("Reconnecting in 2s…")) && run.trouble == "Service busy")
                time.advance(2)
            }
            await wait { !run.busy }
            let turns = await brain.turns
            #expect(turns.last?.recovering == true && turns.last?.text.contains("interrupted") == true)
            #expect(hands.moves.count == (scenario == .tool ? 1 : 0) && turns.count == fresh.withLock { $0 } + 1)
            #expect(log.states.last == .finished("checked") && run.trouble == nil)
        }
        #expect(Link.backoff(100) == 60)
        #expect(Link.trouble(URLError(.notConnectedToInternet)) == "No internet connection" && Link.trouble(URLError(.cannotFindHost)) == "Can’t reach the model")
    }

    @Test func unansweredQuestionParksWithoutATimerAndApprovalExpiresOnDisconnect() async {
        let time = ManualTime(), hands = RecordingHands(), log = Log(), brain = DroppingBrain(.question)
        let run = agent(brain, hands, log)
        run.work.clock = time.clock
        run.submit("do it")
        await wait { log.states.last == .asking("Proceed?") }
        run.enqueue("next task")
        time.advance(86400)
        #expect(await brain.turns.count == 1 && !time.sleeping && run.questioning)
        run.submit("yes")
        await wait { time.sleeping }
        time.advance(2)
        await wait { !run.busy }
        let turns = await brain.turns
        #expect(turns.map(\.answer) == [nil, "yes", nil, nil])
        #expect(turns.last?.request == "next task" && !run.questioning && hands.moves.isEmpty)
    }

    @Test func takeoverStopAndSpokenInterruptionsCancelBackoffAndTheWholeQueue() async {
        for command in ["takeover", "escape", "stop", "cancel", "wait"] {
            let time = ManualTime(), hands = RecordingHands(), brain = DroppingBrain(.retry)
            let run = agent(brain, hands, Log())
            run.work.clock = time.clock
            run.submit("watch")
            run.enqueue("later")
            await wait { time.sleeping }
            if command == "takeover" { run.yield() }
            else if command == "escape" { run.cancel() }
            else { run.ingest(said(command)) }
            await wait { !run.busy }
            time.advance(100)
            await wait { !time.sleeping }
            #expect(await brain.turns.count == 1 && !run.busy && hands.moves.isEmpty)
            #expect(run.memory.workItems.map(\.title) == ["watch", "later"] && run.memory.workItems.allSatisfy { $0.state == .paused })
        }
    }

    @Test func quotaAndAuthPauseWithoutAutomaticRetry() async throws {
        for status in [401, 403, 429, 503] {
            let choice = ModelChoice(name: "Test", address: "http://localhost:8081", model: "local")
            let chat = try #require(ChatBrain(choice, key: nil) { _ in (status, lines([])) })
            let time = ManualTime(), log = Log(), run = agent(chat, RecordingHands(), log)
            run.work.clock = time.clock
            run.submit("check")
            await wait { time.sleeping || !run.busy }
            #expect(time.sleeping == (status == 503))
            if status == 503 { run.cancel() }
            #expect(run.memory.lastPaused == "check" && !run.busy)
            guard status != 503 else { continue }
            // The owner is told what happened, what to do and where, never just a status number.
            guard case .failed(let issue)? = log.states.last else { Testing.Issue.record("No failure shown for \(status)"); continue }
            #expect(issue.title == (status == 429 ? "Test is busy" : "Test’s key isn’t working") && issue.fix == (status == 429 ? nil : .models))
            #expect(issue.detail == (status == 429 ? "Wait a moment and try again." : "Add the model again with a new key."))
        }
    }
}

extension DirectTests {
    @Test func referenceCheckUsesMonotonicSecondsAndRejectsInvalidTimestamps() async throws {
        let step = try #require(Reply.line("wait until 7200.5", shot: shot))
        #expect(step.reference == 7200.5 && step.scheduledWait)
        for bad in ["nan", "-1", "inf", "1e50"] { #expect(Reply.line("wait until " + bad, shot: shot) == nil) }
        let time = ManualTime(), brain = ScriptedBrain([[step, Step(.key("stale"))], [Step(.done("ok"))]])
        let hands = RecordingHands(), run = agent(brain, hands, Log())
        run.work.clock = time.clock
        run.work.clock.reference = { time.clock.now().timeIntervalSinceReferenceDate + 3600.5 }
        run.submit("check again in one hour")
        await wait { time.sleeping }
        #expect(run.memory.workItems.first?.nextCheck == time.clock.now().addingTimeInterval(3600))
        time.advance(3601)
        await wait { !run.busy }
        #expect(await brain.turns.count == 2 && hands.moves.isEmpty)
    }
}

@MainActor private final class HoverHands: Acting {
    var hovering = false
    var rests = 0
    func perform(_ move: Move) async throws -> String { hovering = true; return "hovering" }
    func rest() { hovering = false; rests += 1 }
}

extension DirectTests {
    @Test func scheduledChecksStopHoverKeepalivesAndCompactRepeatedDeadlines() async throws {
        let time = ManualTime(), hands = HoverHands()
        let first = try #require(Step.scheduled("2001-01-01T01:00:00Z"))
        let second = try #require(Step.scheduled("2001-01-01T02:00:00Z"))
        let brain = ScriptedBrain([[Step(.hover(.zero)), first], [second], [Step(.done("ok"))]])
        let run = DirectAgent(brain: brain, hands: hands, eyes: { shot }, calm: { _, _ in }, status: { _ in })
        run.work.clock = time.clock
        run.submit("watch")
        for n in 1...2 {
            await wait { hands.rests == n && time.sleeping }
            #expect(!hands.hovering && hands.rests == n)
            time.advance(3600)
        }
        await wait { !run.busy }
        let steps = try #require(run.memory.recent.first?.steps)
        #expect(steps.count == 2 && steps.first?.contains("hover") == true && steps.last?.contains("2 idle checks") == true)
    }
}

extension DirectTests {
    @Test func mixedUpdatesKeepTheTaskReceiptsAndQueueAndRecordOnce() async throws {
        let time = ManualTime(), hands = RecordingHands(), log = Log()
        let brain = ScriptedBrain([[Step(.note("first receipt")), Step(.wait(600))], [Step(.wait(600))],
                                   [Step(.wait(600))], [Step(.done("corrected"))], [Step(.done("second"))], [Step(.done("third"))]])
        let run = agent(brain, hands, log)
        run.work.clock = time.clock
        var records = [RunRecord]()
        run.record = { records.append($0) }
        run.submit("prepare a draft")
        let id = try #require(run.currentID)
        await wait { time.sleeping }
        run.ingest(said("use red", at: 2, final: false))
        await wait { await brain.turns.last?.speaking == true }
        run.ingest(said("use blue", at: 2))
        await wait { run.sleeping }
        run.submit("keep it short")
        await wait { run.sleeping }
        #expect(run.currentID == id && records.isEmpty)
        run.enqueue("second"); run.enqueue("third")
        run.ingest(said("use red", at: 2))
        run.ingest(said("use a heading", at: 5))
        await wait { !run.busy }
        let turns = await brain.turns
        let corrected = try #require(turns.dropLast(2).last)
        #expect(corrected.request == "prepare a draft\nUser update: use blue\nUser update: keep it short\nUser update: use a heading")
        #expect(corrected.done.first?.contains("first receipt") == true)
        #expect(turns.suffix(2).map(\.request) == ["second", "third"])
        #expect(run.memory.recent.first(where: { $0.id == id })?.request == corrected.request)
        #expect(records.map(\.outcome) == ["finished", "finished", "finished"] && records.first?.looks == 5)
        #expect(hands.moves.isEmpty && run.work.checks.isEmpty)
    }

    @Test func aRepeatedRevisionCannotReviveAnOlderStream() async {
        let hands = RecordingHands(), brain = ScriptedBrain([[Step(.key("stale"))], [Step(.key("also stale"))], [Step(.key("tab")), Step(.done("ok"))]], hold: true)
        let run = agent(brain, hands, Log())
        run.ingest(said("choose the first"))
        await wait { await brain.turns.count == 1 }
        run.ingest(said("choose the last"))
        await wait { await brain.turns.count == 2 }
        run.ingest(said("choose the first"))
        await wait { await brain.turns.count == 3 }
        await brain.release()
        await wait { !run.busy }
        #expect(hands.moves == [.key("tab")] && run.memory.recent.count == 1)
    }

    @Test func steeringOutOfReconnectLeavesParkedDeadlineAlone() async throws {
        let time = ManualTime(), brain = DroppingBrain(.retry), run = agent(brain, RecordingHands(), Log())
        run.work.clock = time.clock
        run.submit("keep looking")
        await wait { time.sleeping }
        let id = try #require(run.currentID)
        run.enqueue("next")
        let parked = try #require(run.memory.workItems.last?.id)
        run.work.schedule(parked, step: Step(.wait(90)), until: time.clock.now().addingTimeInterval(90))
        run.submit("change colour")
        await wait { await brain.turns.count == 2 && time.sleeping }
        #expect(run.currentID == id && run.work.checks[parked] != nil)
        time.advance(2)
        await wait { run.currentID == parked }
        #expect(await brain.turns.count == 3)
        time.advance(90)
        await wait { !run.busy }
        #expect(await brain.turns.last?.request == "next" && !run.busy)
    }
}

extension DirectTests {
    @Test func composerDistinguishesUpdateReplyReplaceAndQueue() async throws {
        let brain = ScriptedBrain([[Step(.confirm("Proceed?"))], [Step(.confirm("Proceed?"))], [Step(.done("ok"))]])
        let run = agent(brain, RecordingHands(), Log())
        let initial = run.draft()
        #expect(initial.label == "Type a request" && run.submit("original", for: initial))
        let update = run.draft()
        #expect(update.label == "Update task")
        await wait { run.questioning }
        let first = run.draft()
        #expect(first.label == "Reply to Skynoob" && !run.submit("yes", for: update))
        #expect(run.submit("no", for: first))
        await wait { run.questioning }
        let second = run.draft()
        #expect(second != first && !run.submit("yes", for: first))
        let queue = run.draft(.queue), replace = run.draft(.replace)
        #expect(queue.label == "Queue a request" && run.submit("later", for: queue))
        #expect(replace.label == "Replace task" && run.submit("new", for: replace))
        #expect(!run.submit("yes", for: second))
        await wait { !run.busy }
        #expect(await brain.turns.map(\.answer) == [nil, "no", nil])
        #expect(run.memory.workItems.map(\.title) == ["original", "later"] && run.memory.workItems.allSatisfy { $0.state == .paused })
    }
}

extension DirectTests {
    @Test func activeAndParkedTargetsPauseTogetherButOtherAppsAndLateSpeechDoNotInterfere() async throws {
        for pid: pid_t in [51, 52] {
            let hands = RecordingHands(), log = Log(), brain = ScriptedBrain([[Step(.key("tab"))]], hold: true)
            let run = agent(brain, hands, log)
            hands.target = 51
            run.submit("work")
            run.enqueue("observe")
            let id = try #require(run.memory.workItems.last?.id)
            run.work.schedule(id, step: Step(.wait(30)), until: Date.now.addingTimeInterval(30))
            run.work.checks[id]?.target = 52
            await wait { await brain.turns.count == 1 }
            let old = Marks.now - 1
            run.takeOver(in: 53)
            #expect(run.busy && run.targets(51) && run.targets(52))
            run.takeOver(in: pid); run.takeOver(in: pid)
            run.ingest(said("late dictation", at: old))
            await brain.release()
            await wait { !run.busy }
            #expect(!run.busy && run.work.checks.isEmpty && hands.moves.isEmpty)
            #expect(run.memory.workItems.count == 2 && run.memory.workItems.allSatisfy { $0.state == .paused })
            #expect(log.states.filter { $0 == .yielded }.count == 1)
        }
    }

    @Test func spokenWaitStaysListeningButCannotRestartFromTheSameAudio() async {
        let hands = RecordingHands(), log = Log(), brain = ScriptedBrain([[Step(.done("new"))]])
        let run = agent(brain, hands, log)
        run.submit("old")
        run.ingest(said("wait", at: 4))
        await wait { log.states.last == .listening }
        run.ingest(said("appeared late", at: 4))
        #expect(!run.busy && log.states.last == .listening)
        run.ingest(said("new", at: 6))
        await wait { log.ended }
        #expect(await brain.turns.map(\.request) == ["new"] && log.states.last == .finished("new"))
    }
}

@MainActor private final class LeavingHands: Acting {
    private(set) var left = [String]()
    func finish() { left.append("finish") }
    func rest() { left.append("rest") }
    func perform(_ move: Move) async throws -> String { "sent" }
}

extension DirectTests {
    @Test func aFinishedRequestLeavesTheMenuItOpenedUpAndAStoppedOneLetsGo() async {
        let hands = LeavingHands()
        let run = DirectAgent(brain: ScriptedBrain([[Step(.click(.zero, right: false, count: 1)), Step(.done("ok"))]]), hands: hands, eyes: { shot }, status: { _ in })
        run.submit("open the menu")
        await wait { !run.busy }
        #expect(hands.left == ["finish"])
        run.cancel()
        #expect(hands.left == ["finish", "rest"])
    }
}

@MainActor private final class DragHands: Acting {
    let target: pid_t? = 71
    private(set) var posts = [CGEventType]()
    private(set) var moves = [Move]()
    private lazy var holds = HeldInput(valid: { _ in true }, post: { [weak self] event, _, _ in
        if case .mouse(let kind, _, _, _) = event { self?.posts.append(kind) }
    })
    func releaseInputs() { holds.releaseAll() }
    func perform(_ move: Move) async throws -> String {
        moves.append(move)
        if case .drag(let start, _) = move {
            try holds.begin(Aim(pid: 71, window: 9, bounds: shot.bounds))
            try holds.down(start, right: false, modifiers: [])
            try await Task.sleep(for: .seconds(30))
        }
        return "sent"
    }
}

extension DirectTests {
    @Test func movementReleasesDragAndCoalescesAQuietPeriodBeforeOneFreshLook() async {
        let time = ManualTime(), hands = DragHands(), fresh = Mutex(0), drag = Move.drag(.zero, CGPoint(x: 80, y: 120))
        let brain = ScriptedBrain([[Step(drag), Step(.key("stale"))], [Step(.key("tab")), Step(.done("ok"))]])
        let run = DirectAgent(brain: brain, hands: hands, eyes: { shot }, status: { _ in })
        run.work.clock = time.clock
        run.recoveryEyes = { fresh.withLock { $0 += 1 }; return shot }
        run.submit("move this")
        await wait { hands.posts == [.leftMouseDown] }
        run.moved(in: 72)
        #expect(!run.sleeping && hands.posts == [.leftMouseDown])
        run.moved(in: 71)
        #expect(hands.posts == [.leftMouseDown, .leftMouseUp])
        await wait { time.sleeping }
        time.advance(0.375)
        for _ in 0..<60 { run.moved(in: 71) }
        time.advance(0.375)
        for _ in 0..<20 { await Task.yield() }
        #expect(await brain.turns.count == 1 && hands.moves == [drag] && fresh.withLock { $0 } == 0)
        time.advance(0.125)
        await wait { !run.busy }
        #expect(await brain.turns.count == 2 && fresh.withLock { $0 } == 1)
        #expect(hands.moves == [drag, .key("tab")] && hands.posts == [.leftMouseDown, .leftMouseUp])
    }

    @Test func movementLeavesTheQuestionAndOriginalDeadlineIntactButGatesADueCheck() async throws {
        let time = ManualTime(), hands = RecordingHands(), brain = ScriptedBrain([[Step(.wait(60))], [Step(.confirm("Proceed?"))], [Step(.done("ok"))]])
        hands.target = 21
        let run = agent(brain, hands, Log())
        run.work.clock = time.clock
        run.submit("check later")
        await wait { time.sleeping }
        let id = try #require(run.currentID), check = try #require(run.work.checks[id])
        time.advance(59.75)
        run.moved(in: 21)
        time.advance(0.25)
        for _ in 0..<25 { await Task.yield() }
        #expect(await brain.turns.count == 1 && run.work.checks[id] === check && !run.questioning)
        time.advance(0.25)
        await wait { run.questioning && !time.sleeping }
        let draft = run.draft()
        run.moved(in: 21)
        time.advance(500)
        #expect(await brain.turns.count == 2 && run.questioning && run.work.quietUntil == nil && !time.sleeping)
        #expect(run.submit("yes", for: draft))
        await wait { !run.busy }
        #expect(await brain.turns.last?.answer == "yes")
    }

    @Test func movementContinuationCannotSurviveManualInterruption() async throws {
        for action in ["stop", "takeover", "replacement", "session"] {
            let time = ManualTime(), hands = DragHands(), drag = Move.drag(.zero, CGPoint(x: 120, y: 100))
            let brain = ScriptedBrain([[Step(drag), Step(.key("stale"))], [Step(.done("new"))]])
            let run = DirectAgent(brain: brain, hands: hands, eyes: { shot }, status: { _ in })
            run.work.clock = time.clock
            run.submit("drag")
            await wait { !hands.posts.isEmpty }
            run.moved(in: 71)
            await wait { time.sleeping }
            switch action {
            case "takeover": run.takeOver(in: 71)
            case "replacement": run.replace("other task")
            case "session": run.cancel(interrupted: true); try run.memory.select()
            default: run.cancel()
            }
            time.advance(60)
            await wait { !run.busy && !time.sleeping }
            #expect(run.work.quietUntil == nil && hands.moves == [drag] && !run.busy)
            #expect(await brain.turns.map(\.request) == (action == "replacement" ? ["drag", "other task"] : ["drag"]))
        }
    }
}

@MainActor private final class FragmentHands: Acting {
    let target: pid_t? = 42
    var typed = ""
    var unexpected = [Move]()
    var previewPoint: CGPoint?
    func preview(_ point: CGPoint?) { previewPoint = point }
    func typist() throws -> TypeText {
        { text in
            for letter in text {
                try Task.checkCancellation()
                self.typed.append(letter)
                if self.typed.count == 2 { try await Task.sleep(for: .seconds(30)) }
            }
            return "sent"
        }
    }
    func perform(_ move: Move) async throws -> String { unexpected.append(move); return "sent" }
}

extension DirectTests {
    @Test func updateInsideAFragmentExpiresApprovalRecordsUncertaintyAndNeverSendsTheTail() async throws {
        let hands = FragmentHands(), fresh = Mutex(0), screen = ScreenLog()
        let brain = ScriptedBrain([[Step(.confirm("Continue?"))], [Step.typed("private draft", more: true), Step(.type("end")), Step(.key("return"))], [Step(.done("checked"))]])
        let run = DirectAgent(brain: brain, hands: hands, eyes: { shot }, status: { _ in })
        run.screen = screen
        run.recoveryEyes = { fresh.withLock { $0 += 1 }; return shot }
        run.submit("write a draft")
        await wait { run.questioning }
        let approval = run.draft()
        #expect(run.submit("yes", for: approval))
        await wait { hands.typed == "pr" }
        hands.preview(.zero)
        screen.current = .done("unfinished")
        run.submit("leave it there")
        #expect(hands.previewPoint == nil && screen.current == nil && !run.submit("yes", for: approval))
        await wait { !run.busy }
        let turn = try #require(await brain.turns.last)
        #expect(turn.recovering && turn.answer == nil && fresh.withLock { $0 } == 1)
        #expect(turn.done.last?.contains("interrupted type text") == true && turn.done.last?.contains("partial effects") == true)
        #expect(hands.typed == "pr" && hands.unexpected.isEmpty && screen.answers == ["checked"])
        let task = try #require(run.memory.recent.first)
        #expect(task.pending == nil && !task.transcript.contains("private draft") && task.steps.count == 2)
    }

    @Test func cancelledToolCannotPublishItsLateResultOrReplayACommand() async throws {
        let call = try #require(Reply.line(#"tool call {"id":7}"#, shot: shot))
        let result = try #require(Reply.line(#"tool result {"offset":0}"#, shot: shot))
        let brain = ScriptedBrain([[call, Step(.key("stale"))], [Step(.wait(30))], [result], [Step(.done("ok"))]])
        let hands = RecordingHands(), time = ManualTime(), run = agent(brain, hands, Log())
        var waiting: CheckedContinuation<String, Never>?, calls = 0
        run.extensionTool = { _, _ in
            calls += 1
            return await withCheckedContinuation { waiting = $0 }
        }
        run.work.clock = time.clock
        run.submit("check")
        await wait { waiting != nil }
        run.submit("look elsewhere")
        await wait { time.sleeping }
        waiting?.resume(returning: "obsolete tool value"); waiting = nil
        for _ in 0..<10 { await Task.yield() }
        time.advance(31)
        await wait { !run.busy }
        let turns = await brain.turns
        #expect(calls == 1 && hands.moves.isEmpty && turns.count == 4)
        #expect(turns.last?.done.first?.contains("interrupted tool call") == true)
        #expect(turns.last?.done.last?.contains("No result in this request") == true)
        #expect(!turns.contains { $0.text.contains("obsolete tool value") })
    }

    @Test func aSpokenAnswerIsNotPartOfTheNextCorrection() async throws {
        let brain = ScriptedBrain([[Step(.confirm("Proceed?"))], [Step(.wait(60))], [Step(.done("checked"))]])
        let run = agent(brain, RecordingHands(), Log()), time = ManualTime()
        run.work.clock = time.clock
        run.submit("set up the draft")
        await wait { run.questioning }
        let at = Marks.now
        run.ingest(said("yes", at: at))
        await wait { time.sleeping }
        run.ingest(said("change the title", at: at + 1.2))
        await wait { !run.busy }
        let turns = await brain.turns
        #expect(turns.map(\.answer) == [nil, "yes", nil])
        #expect(turns.last?.request == "set up the draft\nUser update: change the title")
    }

    @Test func interruptedLocalShortcutRequiresAPlanFromANewPicture() async {
        let hands = DragHands(), time = ManualTime(), brain = ScriptedBrain([[Step(.done("checked"))]]), fresh = Mutex(0)
        let drag = Move.drag(.zero, CGPoint(x: 5, y: 30)), shortcut = FakeShortcuts(Step(drag))
        let run = DirectAgent(brain: brain, hands: hands, eyes: { shot }, status: { _ in })
        run.shortcuts = shortcut; run.work.clock = time.clock
        run.recoveryEyes = { fresh.withLock { $0 += 1 }; return shot }
        run.submit("scroll down")
        await wait { !hands.posts.isEmpty }
        run.moved(in: 71)
        time.advance(1)
        await wait { !run.busy }
        #expect(hands.moves == [drag] && shortcut.asked.count == 1 && fresh.withLock { $0 } == 1)
        #expect(await brain.turns.last?.done.last?.contains("partial effects") == true)
    }
}
