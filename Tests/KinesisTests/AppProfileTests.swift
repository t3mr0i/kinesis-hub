import AppKit
import Foundation
import Testing
import KinesisCore
@testable import Kinesis

/// A connected band with controls on, a clock it can move, and a record of what reached the Mac.
@MainActor private struct AppRig {
    final class Clock { var now = 100.0; var sequence: UInt64 = 0 }
    let clock = Clock()
    let connection = RecordedConnection()
    let controls = RecordingControls()
    let defaults: MemoryDefaults
    let model: BandModel

    init(defaults: MemoryDefaults = MemoryDefaults()) {
        self.defaults = defaults
        defaults.set(true, forKey: "setupCompleted")
        let clock = clock
        model = BandModel(defaults: defaults, connection: connection, controls: controls, clock: { clock.now })
        model.selectedAddress = "test-band"
        model.connect()
        connection.send(.connected)
        connection.send(.heartbeat)
        connection.send(.handedness(.right))
        model.toggleControls()
    }

    func gesture(_ finger: String, _ action: String) {
        clock.now += 1
        clock.sequence += 1
        connection.send(.gesture(BandGesture(sequence: clock.sequence, timestampUs: clock.sequence * 1000, finger: finger,
                                             action: action, receivedAt: clock.now)), at: clock.now)
    }
}

@Test @MainActor func anAppsOwnActionRunsOnlyWhileItIsInFront() async throws {
    let rig = AppRig()
    rig.model.addProfile(bundleID: "com.apple.Safari", name: "Safari")
    rig.gesture("thumb", "right")
    rig.model.appCameToFront("com.apple.Safari")
    #expect(rig.model.activeApp == "com.apple.Safari")
    rig.gesture("thumb", "right")
    // What the app does not set stays as it is everywhere.
    rig.gesture("thumb", "up")
    // An app without a profile gets the everywhere actions back.
    rig.model.appCameToFront("com.apple.finder")
    #expect(rig.model.activeApp == nil)
    rig.gesture("thumb", "right")
    #expect(rig.controls.actions == [.nextDesktop, .nextTab, .missionControl, .nextDesktop])
    await rig.model.shutdown()
}

@Test @MainActor func anAppCanSwitchAGestureOffAndTakeItBack() async throws {
    let rig = AppRig()
    let swipe = RecognizedGesture.swipe(.up)
    rig.model.addProfile(bundleID: "com.example.game", name: "Game")
    rig.model.appCameToFront("com.example.game")
    let off: MacAction = .none
    rig.model.setAction(off, for: swipe, in: "com.example.game")
    #expect(rig.model.overrides(swipe, in: "com.example.game"))
    rig.gesture("thumb", "up")
    #expect(rig.controls.actions.isEmpty)
    rig.model.setAction(nil, for: swipe, in: "com.example.game")
    #expect(!rig.model.overrides(swipe, in: "com.example.game"))
    rig.gesture("thumb", "up")
    #expect(rig.controls.actions == [.missionControl])
    // The everywhere setting never changed.
    #expect(rig.model.mappings[.up] == .missionControl)
    await rig.model.shutdown()
}

@Test @MainActor func appProfilesSurviveARelaunchAndAreForgottenWhenRemoved() async throws {
    let defaults = MemoryDefaults()
    let first = AppRig(defaults: defaults)
    first.model.addProfile(bundleID: "com.apple.Music", name: "Music")
    first.model.setTurnTarget(.brightness, for: "index", in: "com.apple.Music")
    await first.model.shutdown()
    let second = AppRig(defaults: defaults)
    #expect(second.model.action(for: .swipe(.right), in: "com.apple.Music") == .nextTrack)
    #expect(second.model.turnTarget(for: "index", in: "com.apple.Music") == .brightness)
    #expect(second.model.turnTarget(for: "index") == .volume)
    second.model.appCameToFront("com.apple.Music")
    second.model.removeProfile("com.apple.Music")
    #expect(second.model.activeApp == nil && second.model.appProfiles.isEmpty)
    await second.model.shutdown()
}

@Test func aProfileKeepsWhatItKnowsWhenOneActionIsUnknown() throws {
    let json = #"{"bundleID":"a.b","name":"A","actions":{"swipe.left":"previousTab","swipe.up":"fromTheFuture"},"turns":{"index":"scroll"}}"#
    let profile = try JSONDecoder().decode(AppProfile.self, from: Data(json.utf8))
    #expect(profile.actions == ["swipe.left": .previousTab] && profile.turns == ["index": .scroll] && profile.shortcuts.isEmpty)
}

@Test @MainActor func everyActionInThePickerCanReachTheMac() throws {
    for action in MacAction.allCases where action != .none && !action.usesRecordedShortcut && !action.isKinesisSwitch {
        if action.scrollLines != nil { continue }
        let (down, up) = try MacShortcuts.events(for: action)
        #expect(down.type != up.type || down.type.rawValue == NSEvent.EventType.systemDefined.rawValue, "\(action)")
    }
}
