import AirCello
import AppKit
import AVFoundation
import KinesisCore
import SwiftUI
import Testing
@testable import Kinesis

private let fit = Calibration(softMuscles: [Double](repeating: 50, count: 8), firmMuscles: [Double](repeating: 200, count: 8),
                              lowElevation: -30, highElevation: 45, restTwist: 0, openTwist: 70)

@MainActor private func liveModel(_ connection: RecordedConnection, _ controls: RecordingControls) -> BandModel {
    let defaults = MemoryDefaults()
    defaults.set(true, forKey: "setupCompleted")
    defaults.set(try? JSONEncoder().encode(BandDevice(address: UUID().uuidString, name: "Meta Band 00BC")), forKey: "band")
    let model = BandModel(defaults: defaults, connection: connection, controls: controls, clock: { 100 })
    model.connect()
    connection.send(.connected)
    connection.send(.heartbeat)
    connection.send(.handedness(.right))
    model.toggleControls()
    return model
}

private func gesture(_ finger: String, _ action: String, _ sequence: UInt64) -> BandEvent.Payload {
    .gesture(BandGesture(sequence: sequence, timestampUs: sequence, finger: finger, action: action, receivedAt: 100))
}

@MainActor @Test func playingKeepsGesturesAwayFromTheMac() {
    let connection = RecordedConnection(), controls = RecordingControls()
    let model = liveModel(connection, controls)
    #expect(model.controlsEnabled)
    let game = AirCelloGame(model: model, defaults: MemoryDefaults())
    game.show(fit: fit)
    game.takeBand()
    #expect(model.rawEMGWanted && model.wantedMotionStreams.orientation && !model.canUseAirCursor)

    func pose(_ degrees: Double, _ stamp: UInt64) {
        let half = degrees * .pi / 360
        connection.send(.orientation(timestamp: stamp, values: SIMD4(cos(half), sin(half), 0, 0)))
    }
    pose(45, 1_000_000)
    #expect(game.performer.sound.note == game.tuning.ladder.last)
    pose(-30, 1_000_100)
    #expect(game.performer.sound.note == game.tuning.ladder.first)
    connection.send(gesture("index", "press", 1))
    #expect(game.performer.sound.bowing)
    connection.send(gesture("index", "release", 2))
    #expect(!game.performer.sound.bowing)
    connection.send(gesture("thumb", "right", 3))
    #expect(game.performer.chordIndex == 1 && controls.actions.isEmpty)

    // Back to normal: the same swipe reaches the Mac again, and the band stops sending muscles.
    connection.send(gesture("index", "press", 4))
    game.letBandGo()
    #expect(!game.performer.sound.bowing && !model.rawEMGWanted && !model.wantedMotionStreams.orientation)
    connection.send(gesture("thumb", "right", 5))
    #expect(game.performer.chordIndex == 1 && controls.actions.count == 1)
}

/// The air cello's pages, light and dark. Runs only when KINESIS_RENDER_DIR names a directory.
@MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["KINESIS_RENDER_DIR"] != nil)) func experimentsRenderForReview() throws {
    let folder = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["KINESIS_RENDER_DIR"]))
    let model = liveModel(RecordedConnection(), RecordingControls())
    model.developerMode = true
    func game(_ fit: Calibration?, calibrator: Calibrator? = nil, _ change: (AirCelloGame) -> Void = { _ in }) -> AirCelloGame {
        let game = AirCelloGame(model: model, defaults: MemoryDefaults())
        game.show(fit: fit, calibrator: calibrator, pinchDelay: fit == nil ? nil : 0.09)
        change(game)
        return game
    }
    let calibrator = Calibrator(at: 1.9)
    let playing = game(fit) { $0.play(height: 0.62, pressure: 0.75); $0.open(by: 0.4); $0.toggleChord() }
    let major = game(fit) { $0.tuning = Tuning(root: 2, scale: .major, octave: 1); $0.play(height: 0.3, pressure: 0.2) }
    let states: [(String, AirCelloGame?)] = [("list", nil), ("ready", game(nil)), ("playing", playing), ("major", major),
                                             ("fitting", game(nil, calibrator: calibrator))]
    for (name, game) in states {
        for (mode, scheme, appearance) in [("light", ColorScheme.light, NSAppearance.Name.aqua), ("dark", .dark, .darkAqua)] {
            var png: Data?
            NSAppearance(named: appearance)?.performAsCurrentDrawingAppearance {
                let view = MainView(model: model, page: .experiments, scrolls: false, cello: game)
                    .frame(width: 920, height: 660).environment(\.colorScheme, scheme).environment(\.motionless, true)
                let renderer = ImageRenderer(content: view)
                renderer.scale = 1.5
                png = renderer.cgImage.flatMap { NSBitmapImageRep(cgImage: $0).representation(using: .png, properties: [:]) }
            }
            try #require(png).write(to: folder.appendingPathComponent("experiments-\(name)-\(mode).png"))
        }
    }
    let help = ImageRenderer(content: AirCelloHelp(delay: 0.096).background(KinesisStyle.paper).environment(\.colorScheme, .light))
    help.scale = 1.5
    try #require(help.cgImage.flatMap { NSBitmapImageRep(cgImage: $0).representation(using: .png, properties: [:]) })
        .write(to: folder.appendingPathComponent("experiments-help.png"))
}

/// A short piece through the real sound chain, hall included.
@MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["KINESIS_RENDER_DIR"] != nil)) func airCelloDemoRenders() throws {
    let output = AirCelloAudio()
    let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
    try output.engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
    output.connect(sampleRate: 48_000)
    try output.engine.start()
    let url = URL(fileURLWithPath: ProcessInfo.processInfo.environment["KINESIS_RENDER_DIR"]!).appendingPathComponent("air-cello-demo.wav")
    let file = try AVAudioFile(forWriting: url, settings: format.settings)
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
    var player = Performer()
    // Ladder step, seconds, pressure from and to, wrist from and to, chord.
    let piece: [(Int?, Double, Double, Double, Double, Double, Int)] = [
        (nil, 1.2, 0, 0, 0.2, 0.2, 0),
        (5, 1.4, 0.1, 0.5, 0.2, 0.3, 0), (6, 0.5, 0.5, 0.5, 0.3, 0.3, 0), (8, 1.9, 0.4, 0.9, 0.3, 0.7, 0),
        (7, 0.6, 0.6, 0.5, 0.6, 0.5, 1), (6, 0.6, 0.5, 0.5, 0.5, 0.4, 1), (5, 2.0, 0.6, 0.2, 0.4, 0.2, 1),
        (3, 0.7, 0.3, 0.5, 0.3, 0.4, 2), (4, 0.7, 0.5, 0.6, 0.4, 0.5, 2), (6, 1.8, 0.5, 1.0, 0.5, 1.0, 2),
        (7, 0.9, 0.9, 0.7, 0.9, 0.7, 3), (4, 1.8, 0.6, 0.3, 0.6, 0.3, 3),
        (0, 3.0, 0.3, 1.0, 0.1, 0.8, 0), (nil, 3.0, 0, 0, 0.2, 0.2, 0),
    ]
    var peak: Float = 0
    for (index, part) in piece.enumerated() {
        player.selectChord(part.6)
        if player.sound.chordOn != (index < piece.count - 1) { player.toggleChord() }
        if let step = part.0 { player.move(to: Double(step) / 10) }
        let blocks = Int(part.1 * 48_000 / 512)
        for block in 0..<blocks {
            let t = Double(block) / Double(blocks)
            // A short lift of the finger before every phrase.
            player.bow(part.0 != nil && !(part.1 > 1.3 && t > 0.93))
            player.press(part.2 + (part.3 - part.2) * t)
            player.open(part.4 + (part.5 - part.4) * t)
            output.synth.set(player.sound)
            #expect(try output.engine.renderOffline(512, to: buffer) == .success)
            for frame in 0..<Int(buffer.frameLength) { peak = max(peak, abs(buffer.floatChannelData![0][frame])) }
            try file.write(from: buffer)
        }
    }
    #expect(peak > 0.1 && peak < 1)
    print("demo peak \(peak)")
}

/// Plays through this Mac's real sound output, turned all the way down. Off by default: a build
/// machine may have no output.
@MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["KINESIS_RENDER_DIR"] != nil)) func airCelloReachesTheSoundOutput() async throws {
    let audio = AirCelloAudio()
    audio.start()
    #expect(audio.problem == nil)
    var player = Performer()
    player.volume = 0
    player.bow(true)
    audio.synth.set(player.sound)
    try await Task.sleep(for: .seconds(1))
    #expect(audio.synth.loudness > 0.01)
    print("output delay \(audio.delay)")
    audio.stop()
    audio.start()
    #expect(audio.problem == nil && audio.engine.isRunning)
    audio.stop()
}
