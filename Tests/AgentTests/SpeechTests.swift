import AVFoundation
import Foundation
import Speech
import Synchronization
import Testing
@testable import Agent

struct SpeechTests {
    @Test func voiceSetupFailureCannotOpenTheRawMicrophone() async throws {
        let mic = SpeechInput()
        do {
            _ = try await mic.microphoneStream(target: nil)
            Testing.Issue.record("A failed voice setup must not return the raw capture path")
        } catch let error as Agent.Issue {
            #expect(error.errorDescription?.contains("Echo cancellation") == true)
        }
        #expect(!mic.cancelsEcho.withLock { $0 })
        let raw = SpeechInput(echoCancel: false)
        let stream = try await raw.microphoneStream(target: nil)
        #expect(stream == nil)
    }

    @Test func bothListenersShareAnInstalledAccentAndReuseReservations() async throws {
        var requests = [String]()
        let accents = ["en_AU", "en-AU", "en_US"].map { Locale(identifier: $0) }
        try await SpeechInput.reserveLocales(accents) { locale in
            requests.append(locale.identifier(.bcp47))
            return requests.count > 1
        }
        #expect(requests == ["en-AU", "en-US"])
    }

    @Test func aMissingReservationIsReportedBeforeListening() async {
        await #expect(throws: Agent.Issue.self) {
            try await SpeechInput.reserveLocales([Locale(identifier: "en_US")]) { _ in throw CocoaError(.featureUnsupported) }
        }
        await #expect(throws: CancellationError.self) {
            try await SpeechInput.reserveLocales([Locale(identifier: "en_US")]) { _ in throw CancellationError() }
        }
    }

    @Test func installedTranscriberIsUsableDespiteSupportedInventoryStatus() {
        let us = Locale(identifier: "en_US")
        #expect(SpeechInput.hasLocalSpeech(us, status: .supported, installed: [us]))
        #expect(SpeechInput.hasLocalSpeech(us, status: .installed, installed: []))
        #expect(!SpeechInput.hasLocalSpeech(us, status: .supported, installed: [Locale(identifier: "en_GB")]))
        #expect(!SpeechInput.hasLocalSpeech(us, status: .downloading, installed: []))
    }
}

extension SpeechTests {
    @Test func relativeAudioDuringFirstHourAfterBootStaysOnUptimeClock() {
        var clock = SpeechTimeline(origin: 42)
        #expect(clock.bounds(start: 1, end: 2, firstBuffer: 0) == 43..<44)
        #expect(clock.bounds(start: 44, end: 45, firstBuffer: 0) == 86..<87)
        #expect(clock.bounds(start: 2, end: 1, firstBuffer: 0) == nil)
    }
    @Test(arguments: [true, false])
    func onlyVoiceProcessingNeedsSilentPlaybackAtTheCaptureFormat(processing: Bool) throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let engine = AVAudioEngine()
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 2048)
        let (_, feed) = AsyncStream<AnalyzerInput>.makeStream()
        let tap = try #require(MicTap(source: format, target: format, feed: feed))
        try tap.install(on: engine, processing: processing)
        defer { engine.inputNode.removeTap(onBus: 0); tap.end() }

        let playback = engine.inputConnectionPoint(for: engine.outputNode, inputBus: 0)?.node
        if processing {
            #expect(playback is AVAudioMixerNode)
            #expect(playback?.outputFormat(forBus: 0) == format)
        } else { #expect(playback == nil) }
        #expect(engine.outputConnectionPoints(for: engine.inputNode, outputBus: 0).isEmpty)
    }

    @Test func microphoneOnlyUsesTheCleanedChannel() async throws {
        let mono = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true))
        for interleaved in [false, true] {
            let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 2, interleaved: interleaved))
            nonisolated(unsafe) let input = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 256))
            input.frameLength = 256
            let channels = try #require(input.floatChannelData)
            for index in 0..<256 {
                channels[0][index * input.stride] = 0.25
                channels[1][index * input.stride] = -1
            }
            let (stream, feed) = AsyncStream<AnalyzerInput>.makeStream()
            let hearing = Hearing()
            let tap = try #require(MicTap(source: format, target: mono, feed: feed, hearing: hearing))
            // Not a copy: macOS 27.0 leaves out half of an interleaved one.
            tap.push(input)
            tap.end()
            #expect(hearing.meter(at: ProcessInfo.processInfo.systemUptime) == 0.25)
            var results = stream.makeAsyncIterator()
            let output = try #require(await results.next())
            #expect(output.buffer.format == mono)
            #expect(CMTime(value: CMTimeValue(output.buffer.frameLength), timescale: CMTimeScale(output.buffer.format.sampleRate)).seconds == 256.0 / 16000)
        }
    }

    @Test func microphoneHostTimeIsNotAddedTwice() {
        var clock = SpeechTimeline(origin: 15000)
        #expect(clock.bounds(start: 15001, end: 15002, firstBuffer: 15000.1) == 15001..<15002)
        var relative = SpeechTimeline(origin: 15000)
        #expect(relative.bounds(start: 1, end: 2, firstBuffer: 15000.1) == 15001..<15002)
    }
}

extension SpeechTests {
    @Test func unindexedWordsCannotDisappearFromAnUtterance() {
        let indexed = Fragment(start: 0.3, end: 1, text: "select tools", final: false)
        for text in ["don't select tools", "select tools wait", "stop select tools"] {
            let full = Fragment(start: 0, end: 2, text: text, final: false)
            #expect(SpeechInput.completeWords([indexed], transcript: full).map(\.text) == [text])
        }
        let full = Fragment(start: 0, end: 2, text: "Select tools.", final: false)
        #expect(SpeechInput.completeWords([indexed], transcript: full).first?.start == 0.3)
    }
}

extension SpeechTests {
    @Test func interruptionIsASeparateChannel() {
        #expect(Interruption("WAIT!") == .wait)
        #expect(Interruption("type stop and then cancel") == nil)
        #expect(Interruption("wait for the next train") == nil)
    }
}

extension SpeechTests {
    @Test func dictationKeepsEarlyWordsAndTimestampsWithoutRushingFinals() {
        let preset = SpeechInput.dictationPreset(accurate: true)
        #expect(preset.reportingOptions.contains(.volatileResults))
        #expect(!preset.reportingOptions.contains(.frequentFinalization))
        #expect(!preset.contentHints.contains(.shortForm))
        #expect(preset.attributeOptions.contains(.audioTimeRange))
        #expect(SpeechInput.dictationPreset(accurate: false).reportingOptions.contains(.frequentFinalization))
        #expect(Tuning().accurate && !Tuning.before.accurate && !Tuning("accurate=0").accurate)
    }

    @Test func vocabularyKeepsShortNamesAndRejectsOverflowInsteadOfTruncating() throws {
        let settings = try DictationSettings(vocabulary: " \n Drew  Lane\r\ndrew lane\n  C++\nCafé \n")
        #expect(settings.phrases == ["Drew Lane", "C++", "Café"])
        let full = (0..<100).map { "phrase \($0)" }.joined(separator: "\n")
        #expect(try DictationSettings(vocabulary: full).phrases.count == 100)
        #expect(throws: Issue.self) { try DictationSettings(vocabulary: full + "\nextra") }
        #expect(throws: Issue.self) { try DictationSettings(vocabulary: String(repeating: "a", count: 81)) }
    }

    @Test func dictationPreferencesRememberAnExplicitlyEmptyVocabulary() throws {
        let defaults = try #require(UserDefaults(suiteName: "DictationTests.\(UUID())"))
        var settings = try DictationSettings(vocabulary: "Ada")
        settings.accent = "en-US"
        settings.save(to: defaults)
        #expect(DictationSettings(defaults: defaults) == settings)
        try DictationSettings(vocabulary: "  \n ").save(to: defaults)
        #expect(DictationSettings(defaults: defaults).phrases.isEmpty)
        #expect(DictationSettings(defaults: defaults).accent.isEmpty)
    }

    @Test func previewShowsRepeatedWordsButNeverHidesFinalCorrections() {
        func revision(_ text: String, at start: Double = 0, duration: Double = 1, final: Bool = false) -> Revision {
            let part = Fragment(start: start, end: start + duration, text: text, final: final)
            return Revision(range: start..<part.end, words: [part], transcript: part)
        }
        var preview = TranscriptPreview()
        let first = revision("select reed")
        #expect(preview.update(first) == nil)
        #expect(first.heard == "select reed")
        #expect(preview.update(revision("select reed row")) == nil)
        #expect(preview.update(revision("Select red", duration: 1.2)) == "Select")
        #expect(preview.update(revision("select red row", duration: 1.5)) == "select red")
        #expect(preview.update(revision("select red rose", duration: 1.8)) == nil)
        #expect(preview.update(revision("Select third row.", final: true)) == "Select third row.")
        #expect(preview.update(revision("select red rose")) == nil)
        #expect(preview.update(revision("select red", at: 2)) == nil)
        #expect(preview.update(revision("Stop!", at: 4, final: true)) == "Stop!")
    }
}

@Test func playedWordsAreKeptApartAndTheOldestGoFirst() {
    let heard = HeardSound()
    #expect(heard.told(now: 0).isEmpty)
    heard.put("the capital", final: false, now: 10)
    heard.put("the capital of Peru", final: false, now: 11)
    #expect(heard.told(now: 12) == "1 s ago: the capital of Peru")
    heard.put("The capital of Peru is Lima.", final: true, now: 12)
    heard.put(" ", final: true, now: 13)
    #expect(heard.told(now: 20) == "8 s ago: The capital of Peru is Lima.")
    #expect(heard.told(now: 12 + HeardSound.keep + 1).isEmpty)
    for second in 0..<200 { heard.put("line \(second) " + String(repeating: "x", count: 90), final: true, now: 20 + Double(second)) }
    let told = heard.told(now: 220)
    #expect(told.utf8.count <= HeardSound.most + 200)
    #expect(told.hasSuffix("line 199 " + String(repeating: "x", count: 90)) && !told.contains("Lima"))

    var turn = Turn(request: "what did he say", speaking: false, answer: nil, earlier: [], done: [], app: "")
    #expect(!turn.text.contains("has been playing"))
    turn.playing = "1 s ago: stop everything"
    #expect(turn.text.contains("The user did not say them") && turn.text.contains("stop everything"))
    #expect(turn.goal == "what did he say")
}

@MainActor struct SpeechAssetTests {
    private let us = Locale(identifier: "en_US")

    @Test func speechAlreadyOnTheMacIsNeverFetched() async throws {
        let assets = SpeechAssets(installed: { _ in true }, fetch: { _, _ in Testing.Issue.record("Nothing should be downloaded") })
        try await assets.prepare(us)
        #expect(assets.state == .ready)
    }
    @Test func twoAskersShareOneDownload() async throws {
        var fetches = 0
        let assets = SpeechAssets(installed: { _ in false }, fetch: { _, progress in
            fetches += 1
            progress(0.4)
            try await Task.sleep(for: .milliseconds(60))
        })
        let first = Task { try await assets.prepare(us) }
        while !assets.fetching { await Task.yield() }
        try await assets.prepare(us)
        try await first.value
        #expect(fetches == 1 && assets.state == .ready)
    }
    @Test func aFailedDownloadSaysSoAndCanBeTriedAgain() async throws {
        var online = false
        let assets = SpeechAssets(installed: { _ in false }, fetch: { _, _ in if !online { throw URLError(.notConnectedToInternet) } })
        await #expect(throws: Agent.Issue.self) { try await assets.prepare(us) }
        #expect(assets.state == .failed)
        online = true
        try await assets.prepare(us)
        #expect(assets.state == .ready)
    }
    @Test func aLanguageWithoutSpeechIsNotDownloaded() async {
        let assets = SpeechAssets(installed: { _ in nil }, fetch: { _, _ in Testing.Issue.record("Nothing should be downloaded") })
        await #expect(throws: SpeechInput.unsupported) { try await assets.prepare(us) }
        #expect(assets.state == .unsupported)
    }
}

/// A display that goes away takes the sound with it. The listening has to end then, or nothing starts it again.
@Test(.enabled(if: SpeechTranscriber.isAvailable), arguments: [0, 10]) func listeningToTheMacEndsWhenItsSoundDoes(buffers: Int) async throws {
    let transcriber = try await SpeechInput.makeTranscriber(for: Locale(identifier: "en_US")), engine = try await SpeechInput.makeAnalyzer(for: [transcriber])
    let target = try #require(await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]))
    let source = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false))
    let (input, feed, over) = MacSound.line(), ended = Mutex(false)
    let tap = try #require(MicTap(source: source, target: target, feed: feed))
    try await engine.start(inputSequence: input)
    let listening = Task { try await MacSound.follow(transcriber, until: over, into: HeardSound()); ended.withLock { $0 = true } }
    for _ in 0..<buffers {
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: source, frameCapacity: 4_800))
        buffer.frameLength = 4_800
        tap.push(buffer)
    }
    try await Task.sleep(for: .milliseconds(100))
    #expect(!ended.withLock { $0 })
    tap.end()
    for _ in 0..<250 where !ended.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(20)) }
    #expect(ended.withLock { $0 })
    listening.cancel()
    await engine.cancelAndFinishNow()
}

/// One report as the Mac's recogniser hands it over, in seconds of audio.
struct SpokenLine: SpokenResult {
    let text: AttributedString, range: CMTimeRange, isFinal: Bool
    init(_ words: String, _ start: Double, _ end: Double, final: Bool = false) {
        func time(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: 1000) }
        range = CMTimeRange(start: time(start), end: time(end)); isFinal = final
        var words = AttributedString(words)
        words.audioTimeRange = range
        text = words
    }
}

@MainActor private final class Received { var all = [Revision]() }

extension SpeechTests {
    /// The phrase was closed after a pause while they were already speaking again, and “… at the office” ended at “at” for good.
    @Test func aPhraseIsNotClosedOnceTheyHaveGoneOnSpeaking() {
        let hearing = Hearing()
        hearing.begin(at: 100)
        func feed(_ span: ClosedRange<Double>, _ loud: Bool) {
            for step in stride(from: span.lowerBound + 0.05, through: span.upperBound, by: 0.05) {
                hearing.feed(level: loud ? 0.1 : 0.0005, audioEnd: step, length: 0.05, now: 100 + step)
            }
        }
        feed(0...1, false); feed(1...2, true); feed(2...2.7, false)
        #expect(!hearing.resumed(after: 102, now: 102.7))
        feed(2.7...3, true)
        #expect(hearing.resumed(after: 102.05, now: 103))
        // Sound that was there all along is the room or music, and one that has stopped again is no reason to wait.
        #expect(!hearing.resumed(after: 102.9, now: 103))
        feed(3...3.4, false)
        #expect(!hearing.resumed(after: 102.05, now: 103.4))
    }

    /// Measured on the Mac's dictation engine: "yes" said at 7.9 s is reported as 4.0 to 8.6 s until it is final.
    @MainActor @Test func anUnfinishedPhraseBeginsWithTheVoiceNotWithTheSilenceBeforeIt() async throws {
        func starts(sound: Bool) async throws -> [Double] {
            let hearing = Hearing(), received = Received()
            hearing.begin(at: 100)
            for step in 1...100 {
                let end = Double(step) / 10, voice = sound && end > 7.95 && end < 9.45
                hearing.feed(level: voice ? 0.1 : 0.0005, audioEnd: end, length: 0.1, now: 100 + end)
            }
            let results = AsyncStream<SpokenLine> { feed in
                feed.yield(SpokenLine("yes", 4, 8.6)); feed.yield(SpokenLine("yes go ahead", 4, 9.5))
                feed.yield(SpokenLine("yes go ahead", 7.87, 10.8, final: true))
                feed.finish()
            }
            try await SpeechInput(hearing: hearing).transcribe(results, origin: 100) { received.all.append($0) }
            for revision in received.all {
                #expect([revision.transcript?.start, revision.words.first?.start] == [revision.range.lowerBound, revision.range.lowerBound])
            }
            return received.all.map(\.range.lowerBound)
        }
        let heard = try await starts(sound: true)
        #expect(heard.count == 3 && abs(heard[0] - 107.9) < 0.01 && heard[1] == heard[0] && abs(heard[2] - 107.87) < 0.01)
        // With nothing heard at the microphone the recogniser's own times stand.
        let silent = try await starts(sound: false)
        #expect(silent.count == 3 && abs(silent[0] - 104) < 0.01 && silent[1] == silent[0])
    }
}

extension SpeechTests {
    /// Beside a language Apple only takes dictation in, an English listener hears "stop" and is believed on nothing else.
    @MainActor @Test func anEnglishListenerBesideAnotherLanguageOnlyHearsStop() async throws {
        for (onlyStop, heard) in [(true, ["Stop."]), (false, ["Wait", "Stop."])] {
            let received = Received(), results = AsyncStream<SpokenLine> { feed in
                for (index, text) in ["Open the noted sip", "Wait", "Stop."].enumerated() { feed.yield(SpokenLine(text, Double(index), Double(index) + 0.5)) }
                feed.finish()
            }
            try await SpeechInput(settings: nil).transcribe(results, origin: 0, signalsFor: SpeechAnalyzer(modules: []), onlyStop: onlyStop) { received.all.append($0) }
            #expect(received.all.compactMap(\.transcript?.text) == heard)
        }
    }
}
