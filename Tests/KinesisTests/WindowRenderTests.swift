import AppKit
import Metal
import SceneKit
import SwiftUI
import Testing
import KinesisCore
@testable import Kinesis

@MainActor private final class StagedConnection: BandConnection {
    private var onEvent: ((BandEvent) -> Void)?
    private var onEnd: ((Error?) -> Void)?
    var rawEMGMode = false
    func setRawEMGEnabled(_ enabled: Bool) throws { rawEMGMode = enabled }
    func start(_ operation: BandOperation, onEvent: @escaping (BandEvent) -> Void,
               onEnd: @escaping (Error?) -> Void) throws {
        self.onEvent = onEvent
        self.onEnd = onEnd
    }
    func stop() {
        let end = onEnd
        onEnd = nil
        onEvent = nil
        end?(nil)
    }
    func setHandedness(_ hand: BandHand) throws {}
    func resumeCeremony(_ completion: CeremonyCompletion) throws {}
    func send(_ payload: BandEvent.Payload) { onEvent?(BandEvent(payload, at: 100)) }
}

private struct AllowedControls: MacControls {
    var trusted = true
    func requestAccess() {}
    func post(_ action: MacAction) throws {}
    func press(_ shortcut: KeyShortcut, down: Bool) throws {}
    var cursorLocation: CGPoint? { .zero }
    var displaySize: CGSize { CGSize(width: 1600, height: 1000) }
    func moveCursor(to point: CGPoint, dragging button: CGMouseButton?) throws -> CGPoint { point }
    func mouseButton(_ button: CGMouseButton, down: Bool, clicks: Int, at point: CGPoint?) throws {}
}

@MainActor private final class NoSession: MetaSessionStoring {
    var saved: MetaSession?
    func hasSavedSession() -> Bool { saved != nil }
    func saveSession(_ session: MetaSession) { saved = session }
    func restoreSession() -> MetaSession? { saved }
    func deleteSession() { saved = nil }
}

private struct UpdateState {
    let name: String
    let stage: FirmwareUpdater.Stage
    var offer: FirmwareOffer?
    var items: [FirmwareItem] = []
    var secondsLeft: Double?
}

/// Every state of the update dialog, with a made-up offer.
@MainActor private func firmwareStates() throws -> [UpdateState] {
    let offer = FirmwareOffer(version: 1_054_928_927, build: "70", size: 4_812_345,
                              notes: "This update improves gesture recognition and battery life, and fixes a problem that could keep the band from connecting after a restart.",
                              checksum: "", keyID: 7, link: try #require(URL(string: "https://example.invalid")), host: "")
    func items(_ sent: Int, _ stage: FirmwareItem.Stage) -> [FirmwareItem] {
        [FirmwareItem(kind: .firmware, size: 4_000_000, sent: sent, stage: stage), FirmwareItem(kind: .models, size: 800_000, sent: 0, stage: .waiting)]
    }
    return [
        UpdateState(name: "checking", stage: .checking), UpdateState(name: "current", stage: .upToDate),
        UpdateState(name: "nothing", stage: .nothingOffered),
        UpdateState(name: "ready", stage: .available, offer: offer), UpdateState(name: "ready-agreed", stage: .available, offer: offer),
        UpdateState(name: "ready-developer", stage: .available, offer: offer),
        UpdateState(name: "ready-low-battery", stage: .available, offer: offer),
        UpdateState(name: "downloading", stage: .downloading(0.62), offer: offer),
        UpdateState(name: "sending", stage: .sending, offer: offer, items: items(1_900_000, .sending), secondsLeft: 760),
        UpdateState(name: "checking-on-band", stage: .sending, offer: offer, items: items(4_000_000, .checking)),
        UpdateState(name: "stopping", stage: .cancelling, offer: offer),
        UpdateState(name: "installing", stage: .restarting(overdue: false), offer: offer),
        UpdateState(name: "overdue", stage: .restarting(overdue: true), offer: offer),
        UpdateState(name: "installed", stage: .installed, offer: offer), UpdateState(name: "rehearsed", stage: .rehearsed, offer: offer),
        UpdateState(name: "download-lost", stage: .failed(.meta("couldn’t reach meta. check your internet connection and try again.")), offer: offer),
        UpdateState(name: "interrupted", stage: .failed(.interrupted), offer: offer),
        UpdateState(name: "unchanged", stage: .failed(.unchanged(1_003_366_292)), offer: offer),
        UpdateState(name: "rejected", stage: .failed(.band(.notVerified(code: 300))), offer: offer),
        UpdateState(name: "offline", stage: .failed(.meta("couldn’t reach meta. check your internet connection and try again."))),
    ]
}

/// Draws the whole window in its main states, light and dark. It runs only
/// when KINESIS_RENDER_DIR names a directory. SceneKit and menus draw as
/// placeholders offscreen; everything else is what the app shows.
@Test @MainActor func windowStatesRenderForReview() throws {
    guard let directory = ProcessInfo.processInfo.environment["KINESIS_RENDER_DIR"] else { return }
    let band = "render-\(UUID().uuidString)"
    defer { BandIdentity.delete(for: band) }

    func model(paired: Bool, live: Bool, trusted: Bool = true, turning: Bool = false, emg: Bool = false, battery: Int = 86) throws -> BandModel {
        let defaults = MemoryDefaults()
        defaults.set(true, forKey: "setupCompleted")
        defaults.set(1284, forKey: "totalGestureCount")
        if paired {
            defaults.set(try JSONEncoder().encode(BandDevice(address: band, name: "Meta Band 00BC")), forKey: "band")
            if !BandIdentity.exists(for: band) { try BandIdentity.generate(for: band) }
        }
        let connection = StagedConnection()
        let model = BandModel(defaults: defaults, connection: connection, controls: AllowedControls(trusted: trusted),
                              sessionStore: NoSession(), clock: { 100 })
        if live {
            model.connect()
            connection.send(.deviceInfo(BandDeviceInfo(revision: "1182cad10349+", version: "1003366292", serial: "SIMULATED0001")))
            connection.send(.connected)
            connection.send(.heartbeat)
            connection.send(.battery(battery))
            connection.send(.handedness(.right))
            model.toggleControls()
            // A held pinch lights the accent everywhere it lives: the hand, the electrodes, the row.
            if turning { connection.send(.dialState(true)) }
            if emg {
                model.developerMode = true
                model.rawEMGEnabled = true
                connection.send(.rawEMGState(true))
                connection.send(.rawEMGConfiguration(try readingsConfiguration()))
                for sequence in 0..<128 { connection.send(.rawEMGFrame(readingsPayload(sequence: UInt64(sequence)))) }
            }
        }
        return model
    }

    // The hard cases: a long name, a low battery, a big count, a long error, and the
    // wait for macOS, all at the smallest size the window allows.
    func strained() throws -> BandModel {
        let defaults = MemoryDefaults()
        defaults.set(true, forKey: "setupCompleted")
        defaults.set(1_284_302, forKey: "totalGestureCount")
        defaults.set(try JSONEncoder().encode(BandDevice(address: band, name: "Alexander’s Meta Neural Band 00BC-7F3A")), forKey: "band")
        if !BandIdentity.exists(for: band) { try BandIdentity.generate(for: band) }
        let connection = StagedConnection()
        let model = BandModel(defaults: defaults, connection: connection, controls: AllowedControls(trusted: false),
                              sessionStore: NoSession(), clock: { 100 })
        model.connect()
        connection.send(.connected)
        connection.send(.heartbeat)
        connection.send(.battery(9))
        model.error = "the band stopped answering (CBErrorDomain 7, peripheral disconnected). kinesis will try again in a moment. if this keeps happening, restart the band."
        return model
    }
    func waitingForMacOS() throws -> BandModel {
        let defaults = MemoryDefaults()
        defaults.set(true, forKey: "setupCompleted")
        let unclaimed = "render-unclaimed-\(UUID().uuidString)"
        defaults.set(try JSONEncoder().encode(BandDevice(address: unclaimed, name: "Meta Band 00BC")), forKey: "band")
        let connection = StagedConnection()
        let store = NoSession()
        store.saved = MetaSession(accessToken: "token", userID: "1")
        let model = BandModel(defaults: defaults, connection: connection, controls: AllowedControls(),
                              sessionStore: store, clock: { 100 })
        model.pairBand()
        connection.send(.systemPairingPending)
        return model
    }

    func setup(_ model: BandModel, step: Int) -> some View {
        SetupView(model: model, step: step).background(Field()).foregroundStyle(KinesisStyle.ink)
    }

    func readings(active: Bool) throws -> BandModel {
        let result = try model(paired: true, live: true, emg: active)
        result.developerMode = true
        return result
    }

    func withApps() throws -> BandModel {
        let result = try model(paired: true, live: true)
        result.addProfile(bundleID: "com.apple.Safari", name: "Safari")
        result.addProfile(bundleID: "com.apple.Music", name: "Music")
        result.addProfile(bundleID: "com.apple.Preview", name: "Preview")
        return result
    }
    let inSafari = try withApps()
    inSafari.appCameToFront("com.apple.Safari")

    let smallest = CGSize(width: 920, height: 660)
    var edges: [(String, AnyView)] = [
        ("cursor-ready", AnyView(MainView(model: try readings(active: false), page: .cursor, scrolls: false))),
        ("readings-empty", AnyView(MainView(model: try readings(active: false), page: .readings, scrolls: false))),
        ("readings-synthetic-live", AnyView(MainView(model: try readings(active: true), page: .readings, scrolls: false))),
        ("edge-strained-overview", AnyView(MainView(model: try strained(), scrolls: false))),
        ("edge-strained-band", AnyView(MainView(model: try strained(), page: .band, scrolls: false))),
        ("edge-waiting-for-macos", AnyView(MainView(model: try waitingForMacOS(), page: .band, scrolls: false))),
    ]
    edges.append(("gestures-everywhere", AnyView(MainView(model: try withApps(), page: .gestures, scrolls: false))))
    edges.append(("gestures-safari", AnyView(MainView(model: try withApps(), page: .gestures, scrolls: false, gestures: ("swipe", "com.apple.Safari")))))
    edges.append(("gestures-safari-pinch", AnyView(MainView(model: try withApps(), page: .gestures, scrolls: false, gestures: ("pinch", "com.apple.Safari")))))
    edges.append(("overview-in-safari", AnyView(MainView(model: inSafari, scrolls: false))))
    /// A round in which up arrives as left, a middle tap is mostly missed, and an index tap follows swipes to the right.
    func calibrating(until stop: GestureCalibration.Phase, tries: Int = 0) throws -> BandModel {
        let result = try model(paired: true, live: true)
        var round = GestureCalibration(turnFinger: "index")
        var now = 100.0
        if stop != .ready { round.start(at: now) }
        var done = 0
        while round.phase == .moves, stop != .moves || done < tries {
            let move = round.moves[round.moveIndex], place = round.moveTrials.count
            if move == .swipe(.up) { round.hear(.swipe(.left), at: now) }
            else if move == .swipe(.left) { round.hear(.swipe(.down), at: now) }
            else if move == .swipe(.down) { round.hear(.swipe(.up), at: now) }
            else { round.hear(move == .tap(.middleTap) && place > 0 ? .tap(.middleHold) : move, at: now) }
            if move == .swipe(.right) { round.hear(.tap(.indexTap), at: now + 0.2) }
            now += 10
            round.tick(at: now)
            done += 1
        }
        if stop == .result { for _ in 0..<2 { round.turn(by: 44); round.turnEnded() } }
        result.showCalibration(round)
        return result
    }
    edges.append(("calibrate-ready", AnyView(MainView(model: try calibrating(until: .ready), scrolls: false))))
    edges.append(("calibrate-swipe", AnyView(MainView(model: try calibrating(until: .moves, tries: 6), scrolls: false))))
    edges.append(("calibrate-mismatch", AnyView(MainView(model: try calibrating(until: .moves, tries: 2), scrolls: false))))
    edges.append(("calibrate-turn", AnyView(MainView(model: try calibrating(until: .turn), scrolls: false))))
    edges.append(("calibrate-result", AnyView(MainView(model: try calibrating(until: .result), scrolls: false))))
    func studying(until cue: Int?, acting: Bool = false, result: StudyResult? = nil) throws -> BandModel {
        let band = try model(paired: true, live: true)
        var random = SystemRandomNumberGenerator()
        var study = GestureStudy(blocks: 8, using: &random)
        if let cue {
            var now = 100.0
            study.start(at: now)
            while study.phase != .finished, study.index < cue || study.move != .middleOut { now += 0.1; study.tick(at: now) }
        }
        let run = GestureStudyRun(model: band, study: study, root: FileManager.default.temporaryDirectory.appendingPathComponent("none"))
        run.show(acting: acting, result: result)
        band.showStudy(run)
        return band
    }
    func score(_ right: Int, _ of: Int, _ choices: Int) -> StudyResult.Score { .init(right: right, of: of, choices: choices) }
    let heard = ["index": score(15, 16, 1), "middle": score(9, 16, 1), "ring": score(3, 16, 1)]
    edges.append(("study-ready", AnyView(MainView(model: try studying(until: nil), scrolls: false))))
    edges.append(("study-get-ready", AnyView(MainView(model: try studying(until: 20), scrolls: false))))
    edges.append(("study-now", AnyView(MainView(model: try studying(until: 20, acting: true), scrolls: false))))
    edges.append(("study-result", AnyView(MainView(model: try studying(until: 72, result: StudyResult(finger: score(34, 47, 3), hand: score(21, 23, 3),
        all: score(47, 70, 9), fingerFromEarlier: score(20, 47, 3), handFromEarlier: score(19, 23, 3), bandHeard: ["index": score(15, 16, 1), "middle": score(9, 16, 1), "ring": score(3, 15, 1)], moves: [:], lost: 2)), scrolls: false))))
    edges.append(("study-first-result", AnyView(MainView(model: try studying(until: 72, result: StudyResult(finger: score(18, 48, 3), hand: score(20, 24, 3),
        all: score(25, 72, 9), fingerFromEarlier: nil, handFromEarlier: nil, bandHeard: heard, moves: [:], lost: 0)), scrolls: false))))
    edges.append(("write-ready", AnyView(MainView(model: try readings(active: false), page: .write, scrolls: false))))
    let windows: [(String, AnyView)] = [
        ("overview-live", AnyView(MainView(model: try model(paired: true, live: true), scrolls: false))),
        ("overview-turning", AnyView(MainView(model: try model(paired: true, live: true, turning: true), scrolls: false))),
        ("overview-offline", AnyView(MainView(model: try model(paired: true, live: false), scrolls: false))),
        ("gestures", AnyView(MainView(model: try model(paired: true, live: true), page: .gestures, scrolls: false))),
        ("band-paired", AnyView(MainView(model: try model(paired: true, live: true), page: .band, scrolls: false))),
        ("band-unpaired", AnyView(MainView(model: try model(paired: false, live: false, trusted: false), page: .band, scrolls: false))),
        ("setup-0-fresh", AnyView(setup(try model(paired: false, live: false, trusted: false), step: 0))),
        ("setup-0-connected", AnyView(setup(try model(paired: true, live: true), step: 0))),
        ("setup-1-swipe", AnyView(setup(try model(paired: true, live: true), step: 1))),
        ("setup-2-turn", AnyView(setup(try model(paired: true, live: true), step: 2))),
        ("setup-3-ready", AnyView(setup(try model(paired: true, live: true, trusted: false), step: 3))),
    ]
    // SceneKit does not draw inside ImageRenderer, so the hand is drawn on its own and handed in.
    func hand(dark: Bool, teaching: Bool, pinching: Bool, pose: HandPose? = nil) throws -> NSImage {
        let coordinator = HandSceneView.Coordinator(viewpoint: teaching ? .teaching : .overview)
        coordinator.setBackground(dark: dark)
        if pinching {
            coordinator.rig?.snap(to: .pinchIndex)
            coordinator.setIllumination(SIMD3(1, 1, 0))
        }
        if let pose { coordinator.rig?.snap(to: pose); coordinator.setIllumination(SIMD3(1, 0, 1)) }
        let device = try #require(MTLCreateSystemDefaultDevice())
        let renderer = SCNRenderer(device: device, options: nil)
        renderer.scene = coordinator.scene
        renderer.pointOfView = coordinator.camera
        return renderer.snapshot(atTime: 0, with: CGSize(width: 1050, height: 1050), antialiasingMode: .multisampling4X)
    }
    let updates = try firmwareStates().map { state in
        let band = try model(paired: true, live: true, battery: state.name == "ready-low-battery" ? 31 : 86)
        band.developerMode = state.name == "ready-developer"
        band.firmware.show(state.stage, offer: state.offer, items: state.items, secondsLeft: state.secondsLeft)
        return ("update-\(state.name)", AnyView(FirmwareView(model: band, firmware: band.firmware, scrolls: false, understood: state.name != "ready")))
    }
    // KINESIS_RENDER_ONLY=study draws just the windows whose names start that way.
    let only = ProcessInfo.processInfo.environment["KINESIS_RENDER_ONLY"] ?? ""
    for (name, window) in windows + edges + updates where name.hasPrefix(only) {
        let size = name.hasPrefix("update") ? CGSize(width: 520, height: 520) : name.hasPrefix("edge") ? smallest : CGSize(width: 980, height: 730)
        for (mode, appearance, scheme) in [("light", NSAppearance.Name.aqua, ColorScheme.light), ("dark", .darkAqua, .dark)] {
            var png: Data?
            let standIn = name.hasPrefix("update") ? nil
                : try hand(dark: scheme == .dark, teaching: name.hasPrefix("setup") || name.hasPrefix("calibrate") || name.hasPrefix("study"), pinching: name.hasSuffix("turning"),
                           pose: name.hasPrefix("study") ? HandPose.middleTip.with(roll: GestureStudyView.view) : nil)
            NSAppearance(named: appearance)?.performAsCurrentDrawingAppearance {
                let renderer = ImageRenderer(content: window.frame(width: size.width, height: size.height).environment(\.colorScheme, scheme)
                    .environment(\.handStandIn, standIn).environment(\.motionless, true))
                renderer.scale = 1.5
                if let image = renderer.cgImage {
                    png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
                }
            }
            try #require(png).write(to: URL(fileURLWithPath: directory).appendingPathComponent("window-\(name)-\(mode).png"))
        }
    }
}
