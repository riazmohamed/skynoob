import Foundation

/// The speed choices, each switchable on its own so it can be measured against the same tasks.
package struct Tuning: Sendable, Equatable {
    /// Keep the screen streaming and take the newest frame, instead of one capture per look.
    package var live = true
    package var prewarm = true
    package var typing = true
    package var credit = true
    package var deadline = true
    package var wake = true
    /// Longest side of the picture sent to the model, in pixels.
    package var side = 1176
    /// Longest side of the picture a decision model is sent, when that is smaller than `side`; 0 sends it the writer's picture.
    /// The service reads a picture in time that grows with its size. An experiment of 22 December 2026.
    package var glance = 0
    /// How hard the picture is compressed, 0 to 1: lower is fewer bytes to send and a rougher picture. 0.5 since 22 December 2026: about
    /// half the bytes of 0.7, and both models found small controls on real windows as often with it.
    package var quality = 0.5
    /// The writer is sent the picture as WebP, about half the JPEG's bytes at the same sharpness (`LightPicture`). A decision
    /// model keeps the JPEG: its service takes nothing else.
    package var webp = true
    /// After acting, look again once the screen stops changing, instead of after a fixed pause.
    package var settle = true
    /// Ask a second time when an answer is late, and use whichever comes first.
    package var hedge = true
    /// Open the connection to the model before it is needed and keep it open.
    package var warm = true
    /// Reasoning effort after they finish talking, and while they are still talking. `low` since 22 December 2026: sums and long jobs
    /// go wrong far less often, and no slower reply could be measured. While they talk too since 23 December: those answers are used now.
    package var effort = "low", early = "low"
    /// The speed the ChatGPT writer is asked for: a tier the service lists for the model (`priority`, `ultrafast`), or empty for standard.
    /// `priority` since 22 December 2026 by the owner's choice: the first action about 0.3 s sooner, for 2.5 times the plan's allowance.
    package var tier = "priority"
    package var priority: Bool { tier == "priority" }
    /// The dictation engine is told the names on the screen (`Vocabulary`).
    package var hints = true
    /// Which of the ChatGPT plan's models writes.
    package var writer = GPTBrain.model
    /// For the race's `api` arms alone: which of OpenRouter's hosts for the model is asked, such as `openai/fast`.
    package var host = ""
    /// Listen with the Mac's dictation engine (a word update about every 300 ms) instead of the newer transcriber (about once a second).
    package var speech = true
    package var accurate = true
    /// Milliseconds the words must pause before the whole request is put to the model: longer than the 200 to 500 ms between the dictation engine's word updates, so it does not fire mid-sentence.
    package var lull = 500
    /// Milliseconds of real silence at the microphone after which the request is put to the model as finished, without waiting out the lull. 0 turns it off.
    /// The answer is still only believed once the lull has passed with no more speech, so a pause in mid-sentence costs a question, never an action.
    package var endpoint = 220
    /// Milliseconds the words must also have stood still by then. The recogniser revises its last words for a few hundred ms after the voice stops:
    /// shorter asks sooner and more often about words that then change, longer asks later and less often.
    package var steady = 250
    // Independent model experiments; none changes the default request.
    package var route = false, pickerFirst = false, dynamic = false
    package var adaptive = true, forecast = true, screenLead = true
    /// Speed fixes of 21 December, each measured on its own. `last`: whether a step is the last one is asked in the short form; off adds
    /// "more work remains, the result needs verification", which made nearly every step ask for one more look.
    package var last = true
    /// A step the decision model calls the last one ends the request even when it also forecast a writer look; off forces that look.
    package var finish = true
    /// A writer check takes the stream's newest frame like any other look after an action; off takes a slower one-off picture for it.
    package var checks = true
    /// On a finished request the writer starts with the decision model instead of after a head start, so a handover costs no wait of its own.
    package var together = true
    /// After a decision model's step the writer's plan from the same picture stays in play while the next look is taken: if it begins
    /// with that step, the rest of it (often just "done") is used, whichever of the two answers first.
    package var carry = true
    /// The writer is told to write done in the same reply as the command that completes the request, as the first version was, instead of
    /// spending a second reply only to say so.
    package var once = true
    /// While a kept plan is still being written the next look's writer is asked at once as well, not after the short head start: in the
    /// owner's log each of the three looks of that kind needed that writer and had waited 650 ms to ask it.
    package var beside = true
    /// A second attempt at the writer beside a decision model when its reply is late, as the writer alone already gets (`hedge`).
    package var backup = true
    /// How weak a decision model's answer is still acted on follows how often the writer has agreed with it (`Trust`); off keeps 0.7.
    package var trust = true
    /// That mark set by hand, 0.5 to 0.9, instead of learnt: for trying a value. 0 leaves it alone.
    package var floor = 0.0
    /// A scroll the decision model is sure of goes by the usual five notches when it is not sure how far; off hands that step to the writer.
    package var distance = true
    /// When the words change after a request was taken as finished and nothing has been done yet, the next look takes the stream's
    /// newest frame like any first look; off takes a picture of its own for it, which the run log showed costing 0.4 to 1.1 s.
    package var restart = true
    /// Questions about the words so far while more are still arriving. Off, the default since 21 December 2026, asks each time the words
    /// pause: in the owner's log none of 37 such answers was used, and each sent the picture to both models just before the question that mattered.
    package var ahead = false
    /// After the voice stops, real silence ends the request only once the recogniser has reported since: it reports a word some time after
    /// it is said, and 11 of 16 logged requests were asked about without their last words and asked again. The lull still ends it otherwise.
    package var caught = true
    /// The wait before a finished request's plan is believed (`lull`) counts from when the voice stopped at the microphone, once the recogniser
    /// has reported since, instead of from the recogniser's last change, which comes some time after the voice. An experiment of 22 December 2026.
    package var silence = false
    /// The decision model is asked twice at once, with the picture and from the list of controls alone, which is a twentieth of the size and
    /// answered in a third of the time. A sure step on a listed control goes ahead from the list, when that control is what lies at its
    /// point in its window; saying a request is finished always waits for an answer that saw the picture. On since 22 December 2026.
    package var listFirst = true
    /// Send the picture before the words, so a service that remembers the start of a request can reuse the picture from the question asked a moment earlier.
    package var first = true
    /// Try once more on a new connection when a kept-open one turns out to have died under a request.
    package var redial = true
    /// A plain "scroll down" said on its own is carried out on this Mac when only one pane can be meant; anything else goes to the model.
    package var scroll = true
    /// A control named outright, “click the Save button”, is pressed on this Mac when it is the only one of that name (`LocalPress`).
    package var named = true
    /// Everyday commands the app in front lists in its own menus, such as a new tab, back, reload or undo, and opening an app by its exact
    /// name, are carried out on this Mac (`LocalCommand`, `LocalOpen`).
    package var instant = true
    /// The model is told when nothing on the screen changed after a click.
    package var missed = true
    /// Do that in web pages too. A browser does not report a pane inside a page, so the scroll goes to the middle of the page, to whatever scrolls
    /// there, and the model is asked when nothing moved.
    package var pages = true
    /// Experiment, off unless asked for: after opening an address, look only once the browser says the page has loaded and the screen is still.
    package var loaded = false
    /// The model can ask this Mac to scroll through several screens and hand back the writing on them, and can keep notes between screenshots.
    package var read = true
    /// The model is told that a scroll needs no wait after it and that open and app wait for what they open, so it does not add its own.
    package var nowait = true
    /// The settle before the next look goes by the plan's last step: the slow one only when that step opened something. An app or page
    /// opened earlier in the plan was already waited for before the step after it ran.
    package var tail = true
    /// Experiment, off unless asked for: the model may hand over "scroll until these words show" to this Mac, which reads the screen itself between scrolls.
    package var seek = false
    /// Glide as the model writes the label, and time a drag by its distance.
    package var cursor = true
    /// Experiment, off unless asked for: a click that lands on nothing moves onto the one control right beside it, and says so.
    package var snap = false
    /// Optional: hold the right Option key while talking and let go to end the request at once. Hands-free listening is unchanged.
    package var talk = false

    /// After going back or forward the next look takes the stream's newest frame, once the page has had time to change; off takes a slower one-off picture.
    package var history = true
    /// The picture and the list of controls are made ready while the request is still being spoken and while the screen settles after a step,
    /// and used if nothing has been drawn or done since; off starts both when the look is asked for.
    package var ready = true
    /// The controls of a window are read several at a time, in the same order and with the same result as one by one.
    package var wide = true
    /// When the list answer has already handed the look over, the writer's command is taken at once instead of 40 ms later.
    package var handed = true
    /// The short waits between input events end on time, and the one after a shortcut or a scroll is waited out only if more input follows.
    package var brisk = true

    /// Listens to what the Mac plays, whatever the setting says: for checking. The owner's switch is Settings → Hear what this Mac plays.
    package var sound = false

    /// Milliseconds after each typed character. It was 2 until 22 December 2026.
    package var keys = 0.6

    /// A job is seen through: the model can show a progress update without ending it, a `done` that may be only that is checked once
    /// before it ends anything, and an earlier request can be taken up again where it stopped.
    package var whole = true
    /// A follow-up comes with everything the last longer jobs did, a line a step, and looking further back starts with the same list;
    /// off shows an earlier job's first and last steps alone.
    package var deeds = true
    /// What the owner has plainly ordered is not asked about again, and what does need a yes is asked once, after everything else.
    package var ordered = true
    /// An answer on screen stays as first written: only one that may be about a longer job is checked, and it shows once they have stopped talking.
    package var stands = true
    /// It does not end a job in silence when it is stuck or did nothing: it says what is left or asks. Answers to its questions are kept for the whole job.
    package var stuck = true
    /// Steps it had planned when they spoke again or stopped it are not forgotten, and a question stays open while they use the app themselves.
    package var keeps = true
    /// The writer is told what the pages it has left in this request showed, read on this Mac (`Glances`).
    package var glances = true
    /// A click a decision model would repeat on the same thing is left to the writer, which can wait for the first one to take effect.
    package var again = true

    /// A pause the writer asks for at the end of a reply ends as soon as the window being worked in has changed and stood still (`Eyes.ripen`),
    /// instead of always lasting the time asked for. Never longer, and one of 2 s or more, which the owner may have asked for, is kept whole.
    package var ripe = true

    /// Each step is done as soon as it has been said, while they are still talking, and put right if later words take it back. The words so far
    /// are asked about as they arrive, and an answer still counts when they have only gone on. Off: work starts at a pause, and carrying on
    /// after one throws away what was under way.
    package var during = true

    /// After a reading the writer has the next look to itself. Something new said since is put to the decision model as well.
    package var joined = true

    /// Going on after a pause, or the recogniser putting earlier words right, leaves the questions that are out alone; only those about words
    /// that have changed since are dropped. Off: either one starts all of it over.
    package var onward = true

    /// A click or drag planned from a picture gets one new look first when another window lies at its place by now, or that window has moved.
    package var window = true
    /// So does a click whose target has gone from its place since the picture: a page that came in late or was loaded again (`Eyes.gone`).
    package var aim = true
    /// A question still out when the screen turns into something else after a step is asked again of the new one at once, instead of being heard
    /// and then found to be about a page that has gone (`Eyes.turned`).
    package var renew = true
    /// Typed text is read back from the field, and the model is told when it reads something else (`Proof`).
    package var proof = true
    /// Long text is typed a few letters at a time where it can be read back.
    package var bunch = true
    /// The writer is told to note the exact value a later step needs before it leaves the page that shows it.
    package var facts = true
    /// The writer gives a whole pattern on one unmoving view, such as the notes in a grid, in one reply instead of six commands at a time.
    package var batch = true
    /// The decision model's "done" means that nothing is left to tell either, so a question is not closed before the writer has answered it.
    package var told = true

    package init() {}
    /// How the app worked before any of these existed.
    package static var before: Tuning {
        var tuning = Tuning()
        tuning.live = false; tuning.settle = false; tuning.hedge = false; tuning.warm = false
        tuning.tier = ""; tuning.speech = false; tuning.accurate = false; tuning.lull = 450
        tuning.endpoint = 0; tuning.first = false; tuning.redial = false; tuning.scroll = false; tuning.read = false; tuning.nowait = false; tuning.tail = false
        tuning.together = false; tuning.carry = false; tuning.once = false; tuning.backup = false; tuning.trust = false; tuning.restart = false; tuning.distance = false
        tuning.ahead = true; tuning.caught = false; tuning.listFirst = false; tuning.quality = 0.7; tuning.beside = false; tuning.webp = false
        tuning.history = false; tuning.ready = false; tuning.wide = false; tuning.handed = false; tuning.brisk = false; tuning.whole = false
        tuning.deeds = false; tuning.again = false; tuning.ripe = false; tuning.during = false; tuning.joined = false; tuning.onward = false; tuning.keys = 2; tuning.hints = false
        tuning.named = false; tuning.instant = false; tuning.missed = false; tuning.ordered = false; tuning.stands = false; tuning.stuck = false
        tuning.window = false; tuning.aim = false; tuning.renew = false; tuning.proof = false; tuning.facts = false; tuning.told = false
        tuning.bunch = false; tuning.keeps = false; tuning.glances = false; tuning.batch = false
        tuning.cursor = false; tuning.adaptive = false; tuning.forecast = false; tuning.screenLead = false; tuning.dynamic = false
        tuning.prewarm = false; tuning.typing = false; tuning.credit = false; tuning.deadline = false; tuning.wake = false
        tuning.effort = "low"; tuning.early = "low"; tuning.side = 1568
        return tuning
    }
    /// `before`, or a list such as `live=0,side=784,effort=none`; anything not named keeps its default.
    package init(_ text: String) {
        self.init()
        for part in text.split(separator: ",") {
            let pair = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if pair == ["before"] { self = .before; continue }
            guard pair.count == 2 else { continue }
            let on = ["1", "on", "true", "yes"].contains(pair[1].lowercased())
            switch pair[0] {
            case "live": live = on
            case "prewarm": prewarm = on
            case "typing": typing = on
            case "credit": credit = on
            case "deadline": deadline = on
            case "wake": wake = on
            case "settle": settle = on
            case "hedge": hedge = on
            case "warm": warm = on
            case "priority": tier = on ? "priority" : ""
            case "tier": tier = pair[1] == "standard" ? "" : pair[1]
            case "writer": writer = pair[1]
            case "host": host = pair[1]
            case "speech": speech = on
            case "accurate": accurate = on
            case "lull": lull = min(max(Int(pair[1]) ?? lull, 50), 2000)
            case "endpoint": endpoint = (Int(pair[1]) ?? endpoint) <= 0 ? 0 : min(max(Int(pair[1]) ?? endpoint, 80), 1000)
            case "steady": steady = min(max(Int(pair[1]) ?? steady, 0), 1000)
            case "adaptive": adaptive = on
            case "forecast": forecast = on
            case "screenlead": screenLead = on
            case "dynamic": dynamic = on
            case "last": last = on
            case "finish": finish = on
            case "checks": checks = on
            case "together": together = on
            case "carry": carry = on
            case "once": once = on
            case "beside": beside = on
            case "webp": webp = on
            case "backup": backup = on
            case "trust": trust = on
            case "restart": restart = on
            case "ahead": ahead = on
            case "caught": caught = on
            case "listfirst": listFirst = on
            case "silence": silence = on
            case "distance": distance = on
            case "history": history = on
            case "ready": ready = on
            case "wide": wide = on
            case "handed": handed = on
            case "brisk": brisk = on
            case "whole": whole = on
            case "deeds": deeds = on
            case "ordered": ordered = on
            case "stands": stands = on
            case "stuck": stuck = on
            case "again": again = on
            case "ripe": ripe = on
            case "during": during = on
            case "joined": joined = on
            case "onward": onward = on
            case "window": window = on
            case "aim": aim = on
            case "renew": renew = on
            case "proof": proof = on
            case "bunch": bunch = on
            case "keeps": keeps = on
            case "glances": glances = on
            case "facts": facts = on
            case "batch": batch = on
            case "told": told = on
            case "hints": hints = on
            case "sound": sound = on
            case "keys": keys = min(max(Double(pair[1]) ?? keys, 0), 20)
            case "floor": floor = Double(pair[1]).map { $0 <= 0 ? 0 : min(max($0, 0.5), 0.9) } ?? floor
            case "route": route = on
            case "pickerfirst": pickerFirst = on
            case "first": first = on
            case "redial": redial = on
            case "scroll": scroll = on
            case "pages": pages = on
            case "named": named = on
            case "instant": instant = on
            case "missed": missed = on
            case "loaded": loaded = on
            case "seek": seek = on
            case "read": read = on
            case "nowait": nowait = on
            case "tail": tail = on
            case "cursor": cursor = on
            case "snap": snap = on
            case "talk": talk = on
            case "side": side = min(max(Int(pair[1]) ?? side, 320), 3200)
            case "glance": glance = (Int(pair[1]) ?? glance) <= 0 ? 0 : min(max(Int(pair[1]) ?? glance, 320), 3200)
            case "quality": quality = min(max(Double(pair[1]) ?? quality, 0.2), 0.95)
            case "effort": effort = pair[1]
            case "early": early = pair[1]
            default: break
            }
        }
    }
    package var summary: String {
        "screen \(live ? "stream" : "one-off")\(live && prewarm ? " + warm frame" : "") · \(typing ? "streamed" : "whole-line") typing · wait credit \(credit ? (deadline ? "through dispatch" : "through parsing") : "off") · \(wake ? "wake on command" : "poll for commands") · picture \(side) px · \(settle ? "settled look" : "fixed pause") · hedge \(hedge && !route ? "on" : "off")\(route ? " · single route" : "")\(pickerFirst ? " · picker first" : adaptive && !route ? " · adaptive picker" + (forecast ? " + forecast" : "") + (screenLead ? " + screen lead" : "") + (dynamic ? " + dynamic timing" : "") : "") · \(warm ? "warm" : "cold") connection · effort \(effort)/\(early) while talking\(tier.isEmpty ? "" : " · \(tier) tier")\(writer == GPTBrain.model ? "" : " · writer \(writer)") · \(speech ? (accurate ? "dictation" : "original dictation") : "transcriber") speech engine · endpoint \(endpoint == 0 ? "by lull only" : "\(endpoint) ms of silence, words steady \(steady) ms") · \(first ? "picture first" : "words first") · redial \(redial ? "on" : "off") · local scroll \(scroll ? "on" : "off")\(pages ? " · web pages too" : "")\(loaded ? " · waits for pages to load" : "")\(seek ? " · scroll-to-words ON (experiment)" : "")\(cursor ? "" : " · fixed drag, no preview")\(snap ? " · click snap ON (experiment)" : "")\(talk ? " · talk key" : "")"
    }
}
