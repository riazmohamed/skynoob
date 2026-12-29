@preconcurrency import AVFoundation
import Speech
import Synchronization

struct SpeechTimeline {
    let origin: Double
    private var offset: Double?
    init(origin: Double) { self.origin = origin }

    mutating func bounds(start: Double, end: Double, firstBuffer: Double?) -> Range<Double>? {
        guard start.isFinite, end.isFinite, start >= 0, end >= start else { return nil }
        // Capture may use host time; file and synthesized input start at zero even just after boot.
        if offset == nil {
            if let firstBuffer, firstBuffer.isFinite, abs(start - firstBuffer) < abs(start) {
                offset = abs(firstBuffer - origin) < 2 ? 0 : origin - firstBuffer
            } else { offset = origin }
        }
        let base = offset ?? origin
        return (base + start)..<(base + end)
    }
}

/// Whether someone is making sound at the microphone, judged by loudness against the room's own quietest recent level.
/// The microphone fills it in and the agent reads it. It knows nothing about words, and steady noise stops counting as sound.
package final class Hearing: Sendable {
    package struct Sound: Sendable, Equatable {
        /// The latest stretch of sound, on the same clock as the recogniser's word times.
        package var start: Double, end: Double
        /// When it was last heard, on the system clock.
        package var at: Double
    }
    private struct State {
        var levels = [(at: Double, level: Float)]()
        var loud = [(at: Double, end: Double, length: Double)]()
        var sound: Sound?
        var heard = 0.0, origin = 0.0
    }
    private let state = Mutex(State())
    package init() {}
    /// Where the recogniser's audio clock starts on the system clock.
    package func begin(at origin: Double) { state.withLock { $0.origin = origin } }
    /// One buffer from the microphone: how loud it is (root mean square), where it ends in the audio, and how long it lasts.
    package func feed(level: Float, audioEnd: Double, length: Double, now: Double) {
        state.withLock { state in
            state.heard = now
            state.levels.append((now, level))
            state.levels.removeAll { now - $0.at > 3 }
            // The quietest moment of the last few seconds is the room. A voice stands well clear of it; a fan or a hum becomes the room.
            let room = state.levels.map(\.level).min() ?? level
            guard level >= max(room * 4, room + 0.0015, 0.0025) else { return }
            let end = state.origin + audioEnd, start = end - length
            if var sound = state.sound, start - sound.end <= 0.15 { sound.end = end; sound.at = now; state.sound = sound }
            else { state.sound = Sound(start: start, end: end, at: now) }
            state.loud.append((now, end, length))
            state.loud.removeAll { now - $0.at > 6 }
        }
    }
    package func meter(at now: Double) -> Float {
        state.withLock { now - $0.heard < 0.15 ? $0.levels.last?.level ?? 0 : 0 }
    }
    /// The latest stretch of sound, or nil when there has been none or the microphone has stopped reporting.
    package func sound(now: Double) -> Sound? { state.withLock { now - $0.heard < 0.5 ? $0.sound : nil } }
    /// Sound heard after a moment on the system clock: how much of it, when it began and when it was last heard.
    package func heard(after since: Double) -> (seconds: Double, first: Double, last: Double)? {
        state.withLock { state in
            let later = state.loud.filter { $0.at - $0.length >= since }
            guard let first = later.first, let last = later.last else { return nil }
            return (later.reduce(0) { $0 + $1.length }, first.at - first.length, last.at)
        }
    }
    /// They are speaking again: a new stretch of sound that began after `end` on the recogniser's clock and is still going on.
    func resumed(after end: Double, now: Double) -> Bool {
        sound(now: now).map { $0.start > end && now - $0.at < 0.3 } ?? false
    }
    /// When sound first began within a stretch of audio, on the recogniser's clock; only the last few seconds are known.
    func onset(in range: Range<Double>) -> Double? {
        state.withLock { state in state.loud.first { $0.end > range.lowerBound }.map { max(range.lowerBound, $0.end - $0.length) } }
            .flatMap { $0 < range.upperBound ? $0 : nil }
    }
}

/// Turns voice-processed microphone buffers into what the recogniser wants. Voice processing hands over several channels; the first carries the cleaned voice.
final class MicTap: @unchecked Sendable {
    private let source: AVAudioFormat, mono: AVAudioFormat, target: AVAudioFormat
    private let converter: AVAudioConverter
    private let feed: AsyncStream<AnalyzerInput>.Continuation
    private let hearing: Hearing?
    private var frames = 0.0
    init?(source: AVAudioFormat, target: AVAudioFormat, feed: AsyncStream<AnalyzerInput>.Continuation, hearing: Hearing? = nil) {
        self.hearing = hearing
        guard source.sampleRate > 0, source.channelCount > 0,
              let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: source.sampleRate, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: mono, to: target) else { return nil }
        self.source = source; self.mono = mono; self.target = target; self.converter = converter; self.feed = feed
    }
    func install(on engine: AVAudioEngine, processing: Bool) throws {
        if processing {
            // An empty mixer gives echo cancellation a playback clock without routing the microphone to the speakers.
            engine.connect(engine.mainMixerNode, to: engine.outputNode, format: source)
        }
        engine.inputNode.installTap(onBus: 0, bufferSize: 2048, format: source) { [self] buffer, _ in push(buffer) }
    }
    func push(_ buffer: AVAudioPCMBuffer) {
        let count = Int(buffer.frameLength)
        guard count > 0, let samples = buffer.floatChannelData?[0],
              let single = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: buffer.frameLength),
              let voice = single.floatChannelData?[0] else { return }
        single.frameLength = buffer.frameLength
        let stride = buffer.stride
        var sum: Float = 0
        for index in 0..<count {
            let sample = samples[index * stride]
            voice[index] = sample
            sum += sample * sample
        }
        if let hearing {
            frames += Double(buffer.frameLength)
            hearing.feed(level: (sum / Float(count)).squareRoot(), audioEnd: frames / mono.sampleRate,
                         length: Double(buffer.frameLength) / mono.sampleRate, now: ProcessInfo.processInfo.systemUptime)
        }
        let room = AVAudioFrameCount(Double(buffer.frameLength) * target.sampleRate / mono.sampleRate) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: room) else { return }
        nonisolated(unsafe) var given = false
        var failure: NSError?
        converter.convert(to: out, error: &failure) { _, status in
            if given { status.pointee = .noDataNow; return nil }
            given = true
            status.pointee = .haveData
            return single
        }
        if failure == nil, out.frameLength > 0 { feed.yield(AnalyzerInput(buffer: out)) }
    }
    func end() { feed.finish() }
}

package actor SpeechInput {
    private var engine: AVAudioEngine?
    private var tap: MicTap?
    private let wantsEchoCancel: Bool
    /// True once the microphone is running with the Mac's own sound cancelled out of it.
    package nonisolated let cancelsEcho = Mutex(false)
    private var analyzer: SpeechAnalyzer?
    private var stopped = false
    private let firstBuffer = Mutex<Double?>(nil)
    var power: Float? { nil }
    private let fast: Bool
    private let settings: DictationSettings?
    private var dictating = false, hinted = [String](), language = "en"
    /// `fast` listens with the Mac's dictation engine, which hands words over about three times as often.
    /// Measuring only: the same microphone path with voice processing left off, so sound from the Mac's own speaker is heard.
    private let processing: Bool
    /// Told whether anyone is making sound, buffer by buffer. Only the voice-processing microphone path reports it.
    private let hearing: Hearing?
    package init(echoCancel: Bool = true, fast: Bool = true, processing: Bool = true, hearing: Hearing? = nil,
                 settings: DictationSettings? = DictationSettings()) {
        self.settings = settings
        wantsEchoCancel = echoCancel; self.fast = fast; self.processing = processing; self.hearing = hearing
    }

    /// Sound to listen to in place of the microphone, for `Tests/VoiceTrial.swift`.
    private var recording: (@Sendable (AVAudioFormat, Hearing?) throws -> AsyncStream<AnalyzerInput>)?
    func listen(to recording: @escaping @Sendable (AVAudioFormat, Hearing?) throws -> AsyncStream<AnalyzerInput>) { self.recording = recording }

    func microphoneStream(target: AVAudioFormat?) throws -> AsyncStream<AnalyzerInput>? {
        if let recording, let target { return try recording(target, hearing) }
        // Only an explicit --raw-mic may select the unprocessed capture provider.
        guard wantsEchoCancel else { return nil }
        do {
            guard let target else { throw Issue("No audio format for on-device speech.") }
            return try cleanVoice(target: target)
        } catch {
            guard processing else { throw error }
            throw Issue("Echo cancellation couldn’t start. Mic off. Try again or choose another audio device.")
        }
    }

    private func cleanVoice(target: AVAudioFormat) throws -> AsyncStream<AnalyzerInput> {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        if processing {
            try input.setVoiceProcessingEnabled(true)
            // Leave the user's music at its own volume while listening.
            input.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min)
        }
        let format = input.outputFormat(forBus: 0)
        let (stream, feed) = AsyncStream<AnalyzerInput>.makeStream()
        guard let tap = MicTap(source: format, target: target, feed: feed, hearing: hearing) else { throw Issue("Microphone format is not usable.") }
        try tap.install(on: engine, processing: processing)
        self.engine = engine; self.tap = tap
        do {
            engine.prepare()
            try engine.start()
            if processing, !input.isVoiceProcessingEnabled || input.isVoiceProcessingBypassed || !engine.outputNode.isVoiceProcessingEnabled {
                throw Issue("Voice processing unavailable.")
            }
            return stream
        } catch {
            stopVoice()
            throw error
        }
    }

    /// `alone`: no transcriber listens alongside to say where a phrase ends, so the dictation engine has to say it itself.
    static func dictationPreset(accurate: Bool, alone: Bool = false) -> DictationTranscriber.Preset {
        // The short-form hint without frequent finals leaves even explicitly finished words provisional.
        var preset: DictationTranscriber.Preset = accurate ? .progressiveLongDictation : .progressiveShortDictation
        if alone { preset.reportingOptions.insert(.frequentFinalization) } else if accurate { preset.reportingOptions.remove(.frequentFinalization) }
        preset.attributeOptions.insert(.audioTimeRange)
        return preset
    }

    /// Nil when its speech is not already on this Mac; nothing is downloaded.
    static func makeDictation(for requested: Locale, accurate: Bool = true, alone: Bool = false) async -> DictationTranscriber? {
        guard let locale = await DictationTranscriber.supportedLocale(equivalentTo: requested) else { return nil }
        let module = DictationTranscriber(locale: locale, preset: dictationPreset(accurate: accurate, alone: alone))
        // As with the transcriber, macOS can report "supported" for speech that is in fact installed.
        let status = await AssetInventory.status(forModules: [module])
        let installed = status == .installed ? [] : await DictationTranscriber.installedLocales
        guard status == .installed || installed.contains(where: { $0.identifier(.bcp47) == locale.identifier(.bcp47) }) else { return nil }
        return module
    }

    static func hasLocalSpeech(_ locale: Locale, status: AssetInventory.Status, installed: [Locale]) -> Bool {
        // macOS can report .supported for a transcriber whose locale is already installed.
        status == .installed || installed.contains(locale)
    }

    static let unsupported = Issue("On-device speech unavailable for this language.", advice: "Choose another in Dictation.")
    static let missing = Issue("On-device speech is not installed.")
    static func makeTranscriber(for requested: Locale) async throws -> SpeechTranscriber {
        guard SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.supportedLocale(equivalentTo: requested) else {
            throw unsupported
        }
        let transcriber = SpeechTranscriber(locale: locale, preset: .timeIndexedProgressiveTranscription)
        let status = await AssetInventory.status(forModules: [transcriber])
        let installed = status == .installed ? [] : await SpeechTranscriber.installedLocales
        guard hasLocalSpeech(locale, status: status, installed: installed) else { throw missing }
        return transcriber
    }

    static func transcribes(_ locale: Locale) async -> Bool {
        guard SpeechTranscriber.isAvailable else { return false }
        return await SpeechTranscriber.supportedLocale(equivalentTo: locale) != nil
    }
    /// The dictation engine supplies the words; the transcriber listens alongside for a lone "stop", which the dictation engine drops.
    struct Ears: Sendable {
        var dictation: DictationTranscriber?, transcriber: SpeechTranscriber?
        /// The transcriber is an English one beside another language: "stop" is the one word it is believed on.
        var onlyStop = false
        var modules: [any LocaleDependentSpeechModule] {
            let both: [(any LocaleDependentSpeechModule)?] = [dictation, transcriber]
            return both.compactMap(\.self)
        }
    }
    /// Apple gives many languages only one of the two engines. The transcriber can do it all; beside the dictation engine an English one hears "stop".
    static func listeners(for locale: Locale, fast: Bool = true, accurate: Bool = true) async throws -> Ears {
        let alone = await !transcribes(locale)
        let dictation = fast ? await makeDictation(for: locale, accurate: accurate, alone: alone) : nil
        guard alone else { return Ears(dictation: dictation, transcriber: try await makeTranscriber(for: locale)) }
        guard fast, await DictationTranscriber.supportedLocale(equivalentTo: locale) != nil else { throw unsupported }
        guard let dictation else { throw missing }
        return Ears(dictation: dictation, transcriber: await stopListener(), onlyStop: true)
    }
    /// Looks again once the language is here, when it was not on this Mac yet. A download already under way is joined.
    static func fetched<Found: Sendable>(_ locale: Locale, by assets: SpeechAssets? = nil, fetching: @MainActor @Sendable () -> Void = {},
                                         _ find: @Sendable () async throws -> Found) async throws -> Found {
        do { return try await find() } catch let gap as Issue where gap == missing {
            await fetching()
            if let assets { try await assets.prepare(locale) } else { try await SpeechAssets.shared.prepare(locale) }
            try Task.checkCancellation()
            return try await find()
        }
    }
    static func stopListener() async -> SpeechTranscriber? {
        guard let english = await stopLocale() else { return nil }
        return try? await makeTranscriber(for: english)
    }
    /// English as it is on this Mac already, or the one to fetch. Nil when this Mac has no transcriber at all.
    static func stopLocale() async -> Locale? {
        guard SpeechTranscriber.isAvailable else { return nil }
        let us = Locale(identifier: "en_US"), here = await SpeechTranscriber.installedLocales.filter { $0.language.languageCode == .english }
        if let known = here.first(where: { $0.region == us.region }) ?? here.first { return known }
        return await SpeechTranscriber.supportedLocale(equivalentTo: us)
    }

    /// macOS lets an app hold only a few languages at once. Those no longer spoken make way.
    static func surplus(_ held: [Locale], for wanted: [Locale], limit: Int) -> [Locale] {
        let needed = Set(wanted.map { $0.identifier(.bcp47) }), others = held.filter { !needed.contains($0.identifier(.bcp47)) }
        return others.count + needed.count > limit ? others : []
    }
    static func makeRoom(for wanted: [Locale]) async {
        for old in surplus(await AssetInventory.reservedLocales, for: wanted, limit: AssetInventory.maximumReservedLocales) {
            await AssetInventory.release(reservedLocale: old)
        }
    }
    static func reserveLocales(_ locales: [Locale], reserve: (Locale) async throws -> Bool = { try await AssetInventory.reserve(locale: $0) }) async throws {
        var seen = Set<String>()
        for locale in locales where seen.insert(locale.identifier(.bcp47)).inserted {
            try Task.checkCancellation()
            // False means this app already has the reservation, not that it failed.
            do { _ = try await reserve(locale) }
            catch is CancellationError { throw CancellationError() }
            catch { throw Issue("Couldn’t reserve on-device speech for \(locale.identifier(.bcp47)). Choose another language in Dictation.") }
        }
        try Task.checkCancellation()
    }

    static func makeAnalyzer(for modules: [any LocaleDependentSpeechModule]) async throws -> SpeechAnalyzer {
        let locales = modules.flatMap { $0.selectedLocales }
        await makeRoom(for: locales)
        try await reserveLocales(locales)
        return SpeechAnalyzer(modules: modules)
    }

    /// Gives the dictation engine new words from the screen. It takes them up where it last settled, so they wait for a pause: false when there was none.
    package func hint(_ words: [String]) async -> Bool {
        guard dictating, let settings, let analyzer, !stopped, words != hinted else { return true }
        guard quiet else { return false }
        hinted = words
        do {
            try await settings.apply(to: analyzer, screen: words)
            // Someone who began to speak meanwhile is not cut in two: the words are then taken up at the end of that sentence.
            if quiet, !stopped { try await analyzer.finalize(through: nil) }
        } catch { return true }
        return true
    }
    /// A question is on show: the phrase before it ends here, so that the answer is one of its own and not the end of the request.
    package func settle() async {
        let now = ProcessInfo.processInfo.systemUptime
        guard let analyzer, !stopped, hearing?.sound(now: now).map({ now - $0.at > 0.3 }) ?? true else { return }
        try? await analyzer.finalize(through: nil)
    }
    private var quiet: Bool {
        let now = ProcessInfo.processInfo.systemUptime
        guard let sound = hearing?.sound(now: now) else { return true }
        return now - sound.at > 0.8
    }

    package func start(hints: [String] = [], audioDuration: (@Sendable (Double) -> Void)? = nil, notice: @MainActor @Sendable (String) -> Void = { _ in },
                       fetching: @MainActor @Sendable () -> Void = {},
                       ready: @MainActor @Sendable () -> Void, receive: @escaping @MainActor @Sendable (Revision) -> Void) async throws {
        var locale = Locale.current
        if fast, let settings {
            guard let found = await SpeechLanguages.read().locale(for: settings.accent) else { throw Self.unsupported }
            if !settings.accent.isEmpty, found.identifier(.bcp47) != settings.accent { await notice("Your speech language isn’t available. Using the Mac’s.") }
            locale = found
        }
        language = locale.language.languageCode?.identifier ?? "en"
        let wanted = locale, fast = fast, accurate = settings != nil
        let ears = try await Self.fetched(wanted, fetching: fetching) { try await Self.listeners(for: wanted, fast: fast, accurate: accurate) }
        // It listens without the one for "stop" this time, and has it the next.
        if ears.transcriber == nil { Task { try? await SpeechAssets.shared.prepare(locale) } }
        let dictation = ears.dictation, modules = ears.modules
        try Task.checkCancellation()
        let allowed = recording != nil ? true : await Permissions.microphone(AVCaptureDevice.authorizationStatus(for: .audio)) {
            await AVCaptureDevice.requestAccess(for: .audio)
        }
        guard allowed else { throw Issue("Microphone is off", advice: "Turn on Skynoob in System Settings.", fix: .open("Open Settings", Doors.microphone)) }
        guard AVCaptureDevice.default(for: .audio) != nil else { throw Issue("No microphone found", advice: "Connect one and try again.") }
        try Task.checkCancellation()
        let engine = try await Self.makeAnalyzer(for: modules)
        if dictation != nil, let settings {
            dictating = true; hinted = hints
            do { try await settings.apply(to: engine, screen: hints) }
            catch { await notice("Dictation couldn’t use the vocabulary. Listening without hints.") }
        }
        let target = wantsEchoCancel ? await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: modules) : nil
        try Task.checkCancellation()
        guard !stopped else { return }
        analyzer = engine
        if let voice = try microphoneStream(target: target) {
            defer { stopVoice() }
            let origin = ProcessInfo.processInfo.systemUptime
            hearing?.begin(at: origin)
            try await engine.start(inputSequence: voice)
            try Task.checkCancellation()
            guard !stopped else { return }
            cancelsEcho.withLock { $0 = processing }
            await ready()
            try await listen(ears, origin: origin, receive: receive)
            return
        }
        // The unprocessed capture provider needs macOS 27.
        throw Issue("--raw-mic needs macOS 27.")
    }

    static func completeWords(_ words: [Fragment], transcript: Fragment) -> [Fragment] {
        // Speech may omit timing on individual runs, including a negation or interruption.
        guard !words.isEmpty, words.map(\.text).joined().tokens == transcript.text.tokens else { return [transcript] }
        return words
    }

    private func listen(_ ears: Ears, origin: Double,
                        receive: @escaping @MainActor @Sendable (Revision) -> Void) async throws {
        guard let transcriber = ears.transcriber else {
            if let dictation = ears.dictation { try await transcribe(dictation.results, origin: origin, receive: receive) }
            return
        }
        guard let dictation = ears.dictation, let analyzer else { return try await transcribe(transcriber.results, origin: origin, receive: receive) }
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await self.transcribe(dictation.results, origin: origin, receive: receive) }
            group.addTask { try await self.transcribe(transcriber.results, origin: origin, signalsFor: analyzer, onlyStop: ears.onlyStop, receive: receive) }
            // Propagate a failed listener without waiting for the other stream to end.
            while try await group.next() != nil {}
        }
    }

    func transcribe<Results: AsyncSequence>(_ results: Results, origin: Double, signalsFor dictation: SpeechAnalyzer? = nil, onlyStop: Bool = false,
                                            receive: @MainActor @Sendable (Revision) -> Void) async throws where Results.Element: SpokenResult {
        var timeline = SpeechTimeline(origin: origin)
        var stretch: (from: Double, voice: Double)?
        for try await result in results {
            try Task.checkCancellation()
            guard !stopped else { return }
            let value = result.text
            let range = result.range
            let word = dictation == nil ? nil : Interruption(String(value.characters), in: language)
            if dictation == nil || (onlyStop ? word == .stop : word != nil) {
                guard range.isValid, var bounds = timeline.bounds(start: range.start.seconds, end: range.end.seconds,
                                                                  firstBuffer: firstBuffer.withLock({ $0 })) else {
                    continue
                }
                let base = bounds.lowerBound - range.start.seconds
                // Until it is final, a phrase is timed from where the last one was settled, silence included: an answer would seem older than its question.
                if result.isFinal { stretch = nil } else {
                    if stretch?.from != bounds.lowerBound { stretch = (bounds.lowerBound, hearing?.onset(in: bounds) ?? bounds.lowerBound) }
                    if let voice = stretch?.voice, voice < bounds.upperBound { bounds = voice..<bounds.upperBound }
                }
                let began = bounds.lowerBound
                let words = value.runs.compactMap { run -> Fragment? in
                    guard let time = run.audioTimeRange, time.isValid, time.start.seconds.isFinite, time.end.seconds.isFinite else { return nil }
                    let start = result.isFinal ? base + time.start.seconds : max(began, base + time.start.seconds)
                    return Fragment(start: start, end: max(start, base + time.end.seconds),
                                    text: String(value[run.range].characters), final: result.isFinal)
                }
                let fallback = Fragment(start: bounds.lowerBound, end: bounds.upperBound, text: String(value.characters), final: result.isFinal)
                await receive(Revision(range: bounds, words: Self.completeWords(words, transcript: fallback), transcript: fallback, language: language))
            }
            // Use the parallel listener's end time, never its other words, to keep separate requests from merging.
            // Not once they have gone on speaking: that ended the phrase in the middle of a word, and the rest of the sentence never came.
            // An English listener does not follow another language well enough to say where its phrases end.
            if let dictation, !onlyStop, settings != nil, result.isFinal, range.isValid, range.end.isNumeric,
               hearing?.resumed(after: origin + range.end.seconds, now: ProcessInfo.processInfo.systemUptime) != true {
                try await dictation.finalize(through: range.end)
            }
        }
    }

    private func stopVoice() {
        cancelsEcho.withLock { $0 = false }
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            tap?.end()
            self.engine = nil; tap = nil
        }
    }

    package func stop() async {
        stopped = true
        stopVoice()
        await analyzer?.cancelAndFinishNow()
        analyzer = nil
    }
}

package extension Revision {
    /// What was heard in this stretch of speech.
    var heard: String { (transcript.map { [$0] } ?? words).map(\.text).joined(separator: " ") }
    /// Whether the recogniser has settled on it.
    var settled: Bool { transcript?.final ?? words.allSatisfy(\.final) }
}

/// What both of the Mac's speech engines report for a stretch of audio.
extension Revision {
    /// For `--hear --words`: each word with the audio time it was given, to check that pauses between words survive.
    package var timing: String {
        "[\(Int(range.lowerBound * 1000) % 1_000_000)–\(Int(range.upperBound * 1000) % 1_000_000)] " + words.map { "\($0.text.trimmingCharacters(in: .whitespaces))@\(Int(($0.start - range.lowerBound) * 1000))-\(Int(($0.end - range.lowerBound) * 1000))" }.joined(separator: " ")
    }
}

protocol SpokenResult {
    var text: AttributedString { get }
    var range: CMTimeRange { get }
    var isFinal: Bool { get }
}
extension SpeechTranscriber.Result: SpokenResult {}
extension DictationTranscriber.Result: SpokenResult {}
