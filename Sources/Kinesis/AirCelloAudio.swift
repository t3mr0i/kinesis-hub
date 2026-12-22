import AVFoundation
import AirCello

/// Plays the synth through a hall and the Mac's current output.
@MainActor
final class AirCelloAudio {
    private(set) var synth: Synth
    let engine = AVAudioEngine()
    private let hall = AVAudioUnitReverb()
    private var source: AVAudioSourceNode?
    private var observer: NSObjectProtocol?
    private(set) var problem: String?

    init() {
        synth = Synth(sampleRate: 48_000)
        hall.loadFactoryPreset(.largeHall)
        hall.wetDryMix = 24
        engine.attach(hall)
    }

    /// Builds the chain for one sample rate. Tests render it into a file the same way.
    func connect(sampleRate: Double) {
        if let source { engine.detach(source) }
        let synth = Synth(sampleRate: sampleRate)
        self.synth = synth
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)!
        let source = Self.makeSource(synth, format: format)
        engine.attach(source)
        engine.connect(source, to: hall, format: format)
        engine.connect(hall, to: engine.mainMixerNode, format: format)
        self.source = source
    }

    /// Outside the main actor, because the audio thread runs this block.
    private nonisolated static func makeSource(_ synth: Synth, format: AVAudioFormat) -> AVAudioSourceNode {
        AVAudioSourceNode(format: format) { _, _, frames, list in
            let buffers = UnsafeMutableAudioBufferListPointer(list)
            guard buffers.count == 2, let left = buffers[0].mData, let right = buffers[1].mData else { return noErr }
            synth.render(left: left.assumingMemoryBound(to: Float.self),
                         right: right.assumingMemoryBound(to: Float.self), frames: Int(frames))
            return noErr
        }
    }

    func start() {
        if observer == nil {
            // Headphones in or out: the engine stops and wants a new chain.
            observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine,
                                                              queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.start() }
            }
        }
        engine.stop()
        let rate = engine.outputNode.outputFormat(forBus: 0).sampleRate
        guard rate > 0 else { problem = "no sound output found."; return }
        if let unit = engine.outputNode.audioUnit {
            // Small buffers keep the string close to the finger.
            var frames: UInt32 = 256
            AudioUnitSetProperty(unit, kAudioDevicePropertyBufferFrameSize, kAudioUnitScope_Global, 0,
                                 &frames, UInt32(MemoryLayout<UInt32>.size))
        }
        connect(sampleRate: rate)
        do { engine.prepare(); try engine.start(); problem = nil }
        catch { problem = "the sound couldn’t start: \(error.localizedDescription)" }
    }

    func stop() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        engine.stop()
    }

    /// Seconds from the synth to the loudspeaker, as macOS reports it.
    var delay: Double { engine.isRunning ? engine.outputNode.presentationLatency + 256 / 48_000 : 0 }
}
