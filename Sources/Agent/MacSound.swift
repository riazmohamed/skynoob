import AVFoundation
import ScreenCaptureKit
import Speech
import Synchronization

/// The words this Mac has been playing, such as a video or a call. Kept in memory only, and apart from what the owner says.
package final class HeardSound: Sendable {
    private struct Line { let at: Double, text: String }
    private let state = Mutex<(lines: [Line], draft: Line?)>(([], nil))
    static let keep = 600.0, most = 6_000
    package init() {}

    /// A draft is replaced by the next one until its words are final.
    func put(_ text: String, final: Bool, now: Double) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        state.withLock { state in
            state.draft = final || text.isEmpty ? nil : Line(at: now, text: text)
            if final, !text.isEmpty { state.lines.append(Line(at: now, text: text)) }
            state.lines.removeAll { now - $0.at > Self.keep }
        }
    }
    /// Oldest first, each line with how long ago it was heard. When there is too much, the oldest goes.
    package func told(now: Double = Marks.now) -> String {
        let all = state.withLock { $0.lines + ($0.draft.map { [$0] } ?? []) }
        var rows = [String](), size = 0
        for line in all.reversed() where now - line.at <= Self.keep {
            let row = "\(max(0, Int(now - line.at))) s ago: \(line.text)"
            guard size + row.utf8.count <= Self.most || rows.isEmpty else { break }
            rows.append(row); size += row.utf8.count
        }
        return rows.reversed().joined(separator: "\n")
    }
}

/// Hands what the Mac plays to the recogniser. True silence is left out after a moment, so nothing is worked out while nothing plays.
private final class SoundFeed: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let tap: MicTap, format: AVAudioFormat, paused: @Sendable () -> Void
    private var quiet = 0.0
    init(tap: MicTap, format: AVAudioFormat, paused: @escaping @Sendable () -> Void) { self.tap = tap; self.format = format; self.paused = paused }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, sample.isValid, sample.numSamples > 0 else { return }
        try? sample.withAudioBufferList { list, _ in
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: list.unsafePointer), let samples = buffer.floatChannelData?[0] else { return }
            let silent = (0..<Int(buffer.frameLength)).allSatisfy { abs(samples[$0]) < 0.0001 }
            let before = quiet
            quiet = silent ? quiet + Double(buffer.frameLength) / format.sampleRate : 0
            if before < 1.5, quiet >= 1.5 { paused() }
            if quiet < 1.5 { tap.push(buffer) }
        }
    }
    func stream(_ stream: SCStream, didStopWithError error: any Error) { tap.end() }
}

/// Listens to what this Mac plays, never to the microphone and never to Skynoob itself. The words are worked out on this Mac; no sound is kept.
package actor MacSound {
    package nonisolated let heard: HeardSound
    private var stream: SCStream?, tap: MicTap?, analyzer: SpeechAnalyzer?
    private var stopped = false
    package init(into heard: HeardSound) { self.heard = heard }

    /// Runs until it is stopped or the sound can no longer be had, for example because a display went away.
    package func listen(settings: DictationSettings = DictationSettings(), ready: @Sendable () -> Void = {}) async throws {
        guard CGPreflightScreenCaptureAccess() else { throw Issue("Screen Recording is off.") }
        guard let locale = await SpeechLanguages.read().locale(for: settings.accent) else { throw SpeechInput.unsupported }
        // The microphone may be fetching the same language just now: giving up meanwhile would leave the Mac's sound unheard for the whole session.
        let ears = try await SpeechInput.fetched(locale) { try await SpeechInput.listeners(for: locale) }
        if let transcriber = ears.transcriber, !ears.onlyStop { try await listen(with: transcriber, ready: ready) }
        else if let dictation = ears.dictation { try await listen(with: dictation, ready: ready) }
    }
    private func listen<Ear: LocaleDependentSpeechModule>(with transcriber: Ear, ready: @Sendable () -> Void) async throws where Ear.Result: SpokenResult {
        let engine = try await SpeechInput.makeAnalyzer(for: [transcriber])
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let target = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]),
              let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false),
              let display = content.displays.first else { throw Issue("Couldn’t hear this Mac’s sound.") }
        let (input, feed, over) = Self.line()
        guard let tap = MicTap(source: format, target: target, feed: feed) else { throw Issue("Couldn’t hear this Mac’s sound.") }
        let config = SCStreamConfiguration()
        config.capturesAudio = true; config.excludesCurrentProcessAudio = true
        config.sampleRate = 48_000; config.channelCount = 1
        // A stream always has a picture too: the smallest there is, once a second, and nothing takes it.
        config.width = 2; config.height = 2; config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        let own = content.applications.filter { $0.processID == getpid() }
        let sink = SoundFeed(tap: tap, format: format) { Task { try? await engine.finalize(through: nil) } }
        let stream = SCStream(filter: SCContentFilter(display: display, excludingApplications: own, exceptingWindows: []), configuration: config, delegate: sink)
        try stream.addStreamOutput(sink, type: .audio, sampleHandlerQueue: DispatchQueue(label: "skynoob.sound", qos: .utility))
        try Task.checkCancellation()
        guard !stopped else { return }
        self.stream = stream; self.tap = tap; analyzer = engine
        do {
            try await engine.start(inputSequence: input)
            try await stream.startCapture()
            guard !stopped else { return await stop() }
            ready()
            try await Self.follow(transcriber, until: over, into: heard)
        } catch { await release(); throw error }
        await release()
    }
    /// The way to the recogniser, and `over`, which ends when the sound does.
    static func line() -> (input: AsyncStream<AnalyzerInput>, feed: AsyncStream<AnalyzerInput>.Continuation, over: AsyncStream<Never>) {
        let (input, feed) = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .bufferingNewest(500)), (over, close) = AsyncStream<Never>.makeStream()
        feed.onTermination = { _ in close.finish() }
        return (input, feed, over)
    }
    /// The recogniser's results stay open when its input ends, and even after it is finished if nothing had played yet, so the sound's own end is waited for too.
    static func follow<Ear: SpeechModule>(_ transcriber: Ear, until over: AsyncStream<Never>, into heard: HeardSound) async throws where Ear.Result: SpokenResult {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                for try await result in transcriber.results { heard.put(String(result.text.characters), final: result.isFinal, now: Marks.now) }
            }
            group.addTask { for await _ in over {} }
            try await group.next()
            group.cancelAll()
        }
    }
    private func release() async {
        let (stream, tap, engine) = (stream, tap, analyzer)
        self.stream = nil; self.tap = nil; analyzer = nil
        tap?.end()
        try? await stream?.stopCapture()
        await engine?.cancelAndFinishNow()
    }
    package func stop() async { stopped = true; await release() }
}
