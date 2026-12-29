import Agent
import AVFoundation

/// Plays the setup's music through the Mac's speakers. The music itself is made in `Ambience`.
@MainActor final class SetupSound {
    private let engine = AVAudioEngine()
    private(set) var music: Ambience?
    private static let key = "muteSetupMusic"
    var muted: Bool {
        get { UserDefaults.standard.bool(forKey: Self.key) }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.key)
            if !newValue { start() }
            music?.play(!newValue)
        }
    }

    /// The sound thread calls this block, so it must belong to no actor.
    private nonisolated static func source(_ music: Ambience, _ format: AVAudioFormat) -> AVAudioSourceNode {
        AVAudioSourceNode(format: format) { _, _, count, buffers in
            let channels = UnsafeMutableAudioBufferListPointer(buffers)
            guard channels.count >= 2, let left = channels[0].mData?.assumingMemoryBound(to: Float.self),
                  let right = channels[1].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            music.render(left: left, right: right, count: Int(count))
            return noErr
        }
    }

    /// Nothing is opened while muted, so a muted setup never touches the speakers.
    func start() {
        guard music == nil, !muted else { return }
        let rate = engine.outputNode.outputFormat(forBus: 0).sampleRate
        guard let format = AVAudioFormat(standardFormatWithSampleRate: rate > 0 ? rate : 44100, channels: 2) else { return }
        let music = Ambience(rate: format.sampleRate)
        let node = Self.source(music, format)
        engine.attach(node)
        do {
            engine.connect(node, to: engine.mainMixerNode, format: format)
            try engine.start()
        } catch { engine.detach(node); return }
        self.music = music
    }
    func stop() {
        engine.stop()
        music = nil
    }
}
