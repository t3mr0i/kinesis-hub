import Foundation
@testable import KinesisCore
import simd
import Testing
@testable import AirCello

/// `#expect` can't call something that changes a value directly.
private func run<T>(_ body: () -> T) -> T { body() }

private func gesture(_ finger: String, _ action: String, derived: String = "unknown", _ sequence: UInt64 = 1, at time: Double = 10) -> BandGesture {
    BandGesture(sequence: sequence, timestampUs: sequence, finger: finger, action: action, derivedAction: derived, receivedAt: time)
}

private func batch(_ sequence: UInt64, loudness: [Double]) throws -> EMGBatch {
    var bytes = Data()
    for sample in 0..<16 {
        for channel in 0..<8 {
            // 200 Hz around the resting value, like a working muscle.
            let phase = Double(sequence * 16 + UInt64(sample)) / 2048 * 200 * 2 * .pi
            let value = UInt16(32768 + loudness[channel] * sin(phase))
            withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) }
        }
    }
    let payload = BandWire.field(1, sequence) + BandWire.field(2, sequence * 7812) + BandWire.field(3, bytes)
    return try EMGBatch(payload: payload, configuration: .observed)
}

@Test func ladderAndChordsStayInKey() {
    #expect(Tuning().ladder == [38, 41, 43, 45, 48, 50, 53, 55, 57, 60, 62])
    #expect(Tuning().chords.map(\.name) == ["Dm", "B♭", "F", "C"])
    #expect(Tuning(root: 0, scale: .major).chords.map(\.name) == ["C", "G", "Am", "F"])
    #expect(Tuning(root: 2, scale: .major).name(61) == "C♯" && Tuning(root: 8, scale: .major).name(61) == "D♭")
    for root in 0..<12 {
        for scale in Scale.allCases {
            let full: Scale = scale.isMinor ? .minor : .major
            let key = Set(full.steps.map { (root + $0) % 12 })
            let tuning = Tuning(root: root, scale: scale)
            #expect(tuning.ladder == tuning.ladder.sorted() && tuning.ladder.last! - tuning.ladder.first! == 24)
            for chord in tuning.chords {
                #expect(chord.notes.count == 4 && Set(chord.notes.map { $0 % 12 }).isSubset(of: key))
                #expect(tuning.name(chord.notes[0]) == chord.name.replacingOccurrences(of: "m", with: ""))
            }
        }
    }
}

@Test func aTremblingArmKeepsItsNote() {
    var picker = NotePicker()
    #expect(run { picker.pick(0.5, count: 11) } == 5)
    for shake in [0.549, 0.555, 0.545, 0.56] {
        let index = picker.pick(shake, count: 11)
        #expect(index == 5)
    }
    #expect(run { picker.pick(0.58, count: 11) } == 6)
    #expect(run { picker.pick(1.4, count: 11) } == 10)
    #expect(run { picker.pick(-2, count: 11) } == 0)
}

@Test func poseReadsHeightAndTwistOnBothWrists() throws {
    func pose(up: Double, twist: Double, hand: BandHand) throws -> ArmPose {
        let raise = simd_quatd(angle: up * .pi / 180, axis: SIMD3(1, 0, 0))
        let turn = simd_quatd(angle: twist * .pi / 180, axis: SIMD3(0, 1, 0))
        let q = raise * turn
        return try #require(ArmPose(quaternion: SIMD4(q.real, q.imag.x, q.imag.y, q.imag.z), hand: hand))
    }
    #expect(abs(try pose(up: 30, twist: 0, hand: .right).elevation - 30) < 1e-6)
    #expect(abs(try pose(up: 30, twist: 0, hand: .left).elevation + 30) < 1e-6)
    // Raising the arm must not look like a twist, or turning like raising.
    let level = try pose(up: 0, twist: 50, hand: .right), raised = try pose(up: 40, twist: 50, hand: .right)
    #expect(abs(level.elevation) < 1e-6 && abs(raised.elevation - 40) < 1e-6)
    #expect(abs(level.twist - raised.twist) < 1e-6 && abs(abs(level.twist) - 50) < 1e-6)
    #expect(ArmPose(quaternion: .zero, hand: .right) == nil)
    #expect(abs(ArmPose.turn(from: 170, to: -170) - 20) < 1e-9)
}

@Test func pinchPlaysOnceEvenWhenReportedTwice() {
    var player = Performer()
    #expect(run { player.gesture(gesture("index", "press", 1), now: 10) } == true)
    #expect(run { player.gesture(gesture("index", "unknown", derived: "buttonPress", 2), now: 10) } == false)
    #expect(player.sound.bowing)
    player.gesture(gesture("index", "unknown", derived: "buttonHold", 3), now: 10)
    #expect(player.sound.bowing)
    // Even a very late release ends the note.
    player.gesture(gesture("index", "release", 4, at: 5), now: 10)
    #expect(!player.sound.bowing)
    #expect(run { player.gesture(gesture("index", "press", 5, at: 9), now: 10) } == false)
    #expect(!player.sound.bowing)
}

@Test func middleTogglesChordAndSwipesChangeIt() {
    var player = Performer()
    player.gesture(gesture("middle", "press", 1), now: 10)
    player.gesture(gesture("middle", "unknown", derived: "buttonPress", 2), now: 10)
    #expect(player.sound.chordOn)
    player.gesture(gesture("middle", "release", 3), now: 10)
    #expect(player.sound.chordOn)
    player.gesture(gesture("middle", "press", 4), now: 10)
    #expect(!player.sound.chordOn)
    let before = player.sound.chord
    player.gesture(gesture("thumb", "right", 5), now: 10)
    #expect(player.chordIndex == 1 && player.sound.chord != before)
    player.gesture(gesture("thumb", "unknown", derived: "buttonRight", 6), now: 10)
    #expect(player.chordIndex == 1)
    let note = player.sound.note
    player.gesture(gesture("thumb", "up", 7), now: 10)
    #expect(player.sound.note == note + 12)
    player.shiftOctave(5)
    #expect(player.tuning.octave == 1)
}

@Test func calibrationLearnsTheArmAndAsksAgainWhenUnclear() throws {
    let loose = [40.0, 60, 30, 80, 50, 40, 30, 20], tight = [90.0, 300, 60, 500, 70, 60, 90, 40]
    var time = 0.0, sequence: UInt64 = 0
    var calibrator = Calibrator(at: time), envelope = MuscleEnvelope()
    var weakFirst = true, sawRetry = false
    while calibrator.phase != .finished, time < 60 {
        time += 16.0 / 2048
        sequence += 1
        let step = calibrator.step
        let loud = step == .firm && !weakFirst ? tight : loose
        calibrator.receive(muscles: envelope.process(try batch(sequence, loudness: loud)))
        // The rest twist sits at the ±180° seam on purpose.
        calibrator.receive(pose: ArmPose(elevation: step == .low ? -35 : step == .high ? 45 : 0,
                                         twist: step == .open ? -110 : sequence % 2 == 0 ? 179 : -179))
        calibrator.tick(at: time)
        if calibrator.retry != nil, step == .firm { sawRetry = true; weakFirst = false }
    }
    let result = try #require(calibrator.result)
    #expect(sawRetry)
    #expect(result.height(ArmPose(elevation: -35, twist: 0)) == 0 && result.height(ArmPose(elevation: 45, twist: 0)) == 1)
    #expect(abs(result.height(ArmPose(elevation: 5, twist: 0)) - 0.5) < 0.01)
    #expect(result.openness(ArmPose(elevation: 0, twist: 180)) < 0.03 && result.openness(ArmPose(elevation: 0, twist: -110)) > 0.99)
    // Turning the other way stays dark instead of jumping to bright.
    #expect(result.openness(ArmPose(elevation: 0, twist: 120)) == 0)
    var levels: [Double] = []
    var pressures: [Double] = []
    for share in [0.0, 0.5, 1] {
        for _ in 0..<150 {
            sequence += 1
            levels = envelope.process(try batch(sequence, loudness: zip(loose, tight).map { $0 + ($1 - $0) * share }))
        }
        pressures.append(result.pressure(levels))
    }
    #expect(pressures[0] < 0.05 && abs(pressures[1] - 0.5) < 0.08 && pressures[2] > 0.95)
    #expect(try JSONDecoder().decode(Calibration.self, from: JSONEncoder().encode(result)) == result)
}

@Test func pinchTimingFindsTheMuscleStart() {
    var timing = PinchTiming()
    for start in [1.0, 3, 5] {
        for step in 0..<190 {
            let time = start + Double(step) / 128
            timing.muscle(time >= start + 1.2 ? 400 : 60 + Double(step % 5), at: time)
            if step == 170 { timing.pinch(at: time) }
        }
    }
    let typical = timing.typical ?? 0
    #expect(abs(typical - (170.0 / 128 - 1.2)) < 0.02)
}
