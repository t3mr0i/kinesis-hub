import Foundation
import Testing
@testable import KinesisCore
@testable import Kinesis

@Test @MainActor func aStudyRecordsScoresAndRemembersOnThisMacOnly() async throws {
    final class Clock { var now = 100.0; var sequence: UInt64 = 0 }
    let clock = Clock(), connection = RecordedConnection(), controls = RecordingControls(), defaults = MemoryDefaults()
    defaults.set(true, forKey: "setupCompleted")
    let model = BandModel(defaults: defaults, connection: connection, controls: controls, clock: { clock.now })
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("study-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    model.selectedAddress = "test-band"
    model.connect()
    for payload in [BandEvent.Payload.connected, .heartbeat, .handedness(.right)] { connection.send(payload, at: clock.now) }
    model.toggleControls()
    #expect(model.controlsEnabled)

    func batch(strength: Int) {
        clock.sequence += 1
        var bytes = Data()
        for sample in 0..<128 {
            let value = UInt16(32768 + (sample.isMultiple(of: 3) ? strength : -strength) + sample % 8)
            withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) }
        }
        connection.send(.rawEMGFrame(BandWire.field(1, clock.sequence) + BandWire.field(2, UInt64(clock.now * 1_000_000)) + BandWire.field(3, bytes)), at: clock.now)
    }
    func round() throws -> GestureStudyRun {
        model.beginGestureStudy(in: root, blocks: 2)
        let run = model.gestureStudy!
        #expect(!model.controlsEnabled && connection.rawEMGMode)
        // Motion makes room only once the muscle signals flow.
        #expect(connection.motionRequests.last != MotionStreams.none)
        connection.send(.rawEMGConfiguration(.observed), at: clock.now)
        connection.send(.rawEMGState(true), at: clock.now)
        #expect(connection.motionRequests.last == MotionStreams.none)
        run.start()
        #expect(run.study.phase == .ready)
        batch(strength: 20)
        run.start()
        #expect(run.study.phase == .running)
        var asked = 0
        while run.study.phase == .running {
            clock.now += EMGBatch.durationUs / 1_000_000
            batch(strength: run.acting ? 400 : 20)
            run.tick()
            if run.study.cues.count > asked {
                asked = run.study.cues.count
                if run.study.move?.finger == "index" {
                    connection.send(.gesture(BandGesture(sequence: clock.sequence, timestampUs: UInt64((clock.now + 0.3) * 1_000_000), finger: "thumb",
                                                         action: "left", receivedAt: clock.now)), at: clock.now)
                }
            }
        }
        return run
    }

    let first = try round()
    #expect(controls.actions.isEmpty)
    let result = try #require(first.result)
    #expect(result.lost == 0 && result.bandHeard["index"]?.right == 2 && result.bandHeard["ring"]?.right == 0 && result.fingerFromEarlier == nil)
    let folder = try #require(first.folder)
    #expect(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)) == ["cues.json", "emg.jsonl", "study.json"])
    for file in ["cues.json", "emg.jsonl", "study.json"] {
        let mode = try FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent(file).path)[.posixPermissions] as? Int
        #expect(mode == 0o600, "\(file)")
    }
    model.endGestureStudy()
    #expect(model.gestureStudy == nil && model.controlsEnabled && !connection.rawEMGMode)
    #expect(connection.motionRequests.last == model.wantedMotionStreams && model.wantedMotionStreams.gyro)
    connection.send(.rawEMGState(false), at: clock.now)

    let second = try round()
    #expect(second.earlierRounds == 1 && second.result?.fingerFromEarlier != nil)
    // The next round starts clean, on the same stream.
    model.repeatGestureStudy()
    #expect(model.gestureStudy !== second && model.gestureStudy?.study.phase == .ready && model.gestureStudy?.earlierRounds == 2)
    #expect(connection.rawEMGMode && connection.motionRequests.last == MotionStreams.none && !model.controlsEnabled)
    model.endGestureStudy()
    connection.send(.rawEMGState(false), at: clock.now)

    // A signal that stops pauses the round instead of recording nothing.
    model.beginGestureStudy(in: root, blocks: 1)
    let third = try #require(model.gestureStudy)
    connection.send(.rawEMGState(true), at: clock.now)
    batch(strength: 20)
    third.start()
    clock.now += 2
    third.tick()
    #expect(third.study.phase == .paused && third.problem != nil)
    model.endGestureStudy()
    #expect(model.controlsEnabled)
    await model.shutdown()
}
