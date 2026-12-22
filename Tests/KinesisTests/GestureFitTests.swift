import Foundation
import Testing
import KinesisCore
@testable import Kinesis

@Test @MainActor func aCalibrationRoundPausesTheMacThenCorrectsItsGestures() async throws {
    final class Clock { var now = 100.0; var sequence: UInt64 = 0 }
    let clock = Clock(), connection = RecordedConnection(), controls = RecordingControls(), defaults = MemoryDefaults()
    defaults.set(true, forKey: "setupCompleted")
    let model = BandModel(defaults: defaults, connection: connection, controls: controls, clock: { clock.now })
    model.selectedAddress = "test-band"
    func link() {
        model.connect()
        connection.send(.connected)
        connection.send(.heartbeat)
        connection.send(.handedness(.right))
    }
    func swipe(_ direction: String) {
        clock.sequence += 1
        connection.send(.gesture(BandGesture(sequence: clock.sequence, timestampUs: clock.sequence * 1000, finger: "thumb",
                                             action: direction, receivedAt: clock.now)), at: clock.now)
    }
    link()
    model.toggleControls()
    model.beginGestureCalibration()
    #expect(model.gestureCalibration?.phase == .ready && !model.controlsEnabled)
    model.toggleControls()
    #expect(!model.controlsEnabled)
    model.startGestureRound()
    // This wearer's left and right come through swapped.
    let swapped = ["left": "right", "right": "left"]
    while let round = model.gestureCalibration, round.phase == .moves {
        guard case .swipe(let direction) = round.moves[round.moveIndex] else { model.skipCalibrationMove(); continue }
        swipe(swapped[direction.rawValue] ?? direction.rawValue)
        clock.now += 1
        connection.send(.heartbeat)
        model.tickGestureCalibration()
    }
    #expect(controls.actions.isEmpty)
    #expect(model.gestureCalibration?.phase == .turn)
    model.skipCalibrationMove()
    model.endGestureCalibration(keep: true)
    #expect(model.controlsEnabled && model.gestureCalibration == nil)
    #expect(model.gestureFit?.corrections == ["swipe.left": "swipe.right", "swipe.right": "swipe.left"])
    clock.now += 1
    swipe("left")
    #expect(controls.actions == [.nextDesktop])

    // It is remembered for this band, not for another one.
    await model.shutdown()
    let second = BandModel(defaults: defaults, connection: RecordedConnection(), controls: RecordingControls(), clock: { clock.now })
    second.selectedAddress = "another-band"
    #expect(second.gestureFit == nil)
    second.selectedAddress = "test-band"
    #expect(second.gestureFit?.corrections.count == 2)
    second.resetGestureFit()
    #expect(second.gestureFit == nil)
    await second.shutdown()
}

@Test @MainActor func stoppingACalibrationKeepsWhatWasThere() async throws {
    let connection = RecordedConnection(), defaults = MemoryDefaults()
    defaults.set(true, forKey: "setupCompleted")
    let model = BandModel(defaults: defaults, connection: connection, controls: RecordingControls(), clock: { 100 })
    model.selectedAddress = "test-band"
    model.beginGestureCalibration()
    #expect(model.gestureCalibration == nil, "there is no band to hear")
    model.connect()
    connection.send(.connected)
    connection.send(.heartbeat)
    connection.send(.handedness(.right))
    model.beginGestureCalibration()
    model.startGestureRound()
    model.endGestureCalibration(keep: true)
    #expect(model.gestureFit == nil && model.gestureCalibration == nil && !model.controlsEnabled)
    await model.shutdown()
}
