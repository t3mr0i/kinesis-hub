import AirCello
import AppKit
import KinesisCore
import SwiftUI

/// The air cello while its page is open: the band plays it, or the mouse and keyboard do.
@MainActor final class AirCelloGame: ObservableObject {
    @Published private(set) var problem: String?
    @Published private(set) var calibrator: Calibrator?
    @Published private(set) var fit: Calibration?
    /// Seconds from the first muscle twitch to the band's pinch message, once measured.
    @Published private(set) var pinchDelay: Double?
    @Published private(set) var musclesLive = false
    @Published var tuning: Tuning {
        didSet {
            guard tuning != oldValue else { return }
            performer.tuning = tuning
            defaults.set(try? JSONEncoder().encode(tuning), forKey: "airCello.tuning")
            push()
        }
    }

    /// Changes over a hundred times a second. The stage reads it once per frame instead of observing it.
    private(set) var performer: Performer
    let audio = AirCelloAudio()
    let model: BandModel
    /// The pointer is over the string, so scrolling belongs to the wrist, not the page.
    var hovering = false
    private let defaults: UserDefaults
    private var envelope = MuscleEnvelope()
    private var timing = PinchTiming()
    private var feel = HandFeel()
    private var lastMuscle = -Double.infinity
    /// The link could not carry the muscle signals too. Notes on time matter more than loudness,
    /// so they stay off for a while, also across switching apps.
    @Published private(set) var musclesPaused = false
    private var crowdedSince: Double?
    /// Seconds a crowded link gets to clear by itself, as it often does right after the start.
    private static let patience = 1.0
    private var pausedAt = -Double.infinity
    static let pause = 120.0
    private var clock: Timer?
    private var monitor: Any?
    private var observers: [NSObjectProtocol] = []
    private var now: Double { ProcessInfo.processInfo.systemUptime }
    private static let holder = "air cello"

    /// Stands in until the first fitting: a comfortable arm and a middling tone.
    private static let guess = Calibration(softMuscles: [], firmMuscles: [], lowElevation: -30, highElevation: 40,
                                           restTwist: 0, openTwist: 70)

    init(model: BandModel, defaults: UserDefaults = .standard) {
        self.model = model
        self.defaults = defaults
        let tuning = defaults.data(forKey: "airCello.tuning").flatMap { try? JSONDecoder().decode(Tuning.self, from: $0) } ?? Tuning()
        self.tuning = tuning
        performer = Performer(tuning: tuning)
        fit = defaults.data(forKey: fitKey).flatMap { try? JSONDecoder().decode(Calibration.self, from: $0) }
    }

    /// The other wrist has other muscles.
    private var fitKey: String { "airCello.fit.\(model.bandHand.rawValue)" }

    private func push() { audio.synth.set(performer.sound) }

    // MARK: Opening and closing

    func open() {
        guard clock == nil else { return }
        fit = defaults.data(forKey: fitKey).flatMap { try? JSONDecoder().decode(Calibration.self, from: $0) }
        audio.start()
        problem = audio.problem
        push()
        let clock = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        RunLoop.main.add(clock, forMode: .common)
        self.clock = clock
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .scrollWheel]) { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) == true } ? nil : event
        }
        // In another app the band goes back to its usual gestures.
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.letBandGo() }
            },
            center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.takeBand() }
            },
        ]
        if NSApp?.isActive == true { takeBand() }
    }

    func close() {
        guard clock != nil else { return }
        letBandGo()
        clock?.invalidate()
        clock = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        audio.stop()
    }

    func takeBand() {
        envelope = MuscleEnvelope()
        model.rawEMGListeners[Self.holder] = { [weak self] batch, time in self?.muscles(batch, at: time) }
        crowdedSince = nil
        musclesPaused = now - pausedAt < Self.pause
        model.beginExperiment { [weak self] in self?.receive($0) }
        if !musclesPaused { model.holdRawEMG(Self.holder, true) }
    }

    func letBandGo() {
        quiet()
        calibrator = nil
        model.endExperiment()
        model.rawEMGListeners[Self.holder] = nil
        if model.rawEMGHolders.contains(Self.holder) { model.holdRawEMG(Self.holder, false) }
        restMuscles()
    }

    func quiet() { feel.noteEnded(); objectWillChange.send(); performer.silence(); push() }

    private func restMuscles() {
        // Without fresh muscle data the tone rests in the middle instead of freezing.
        if musclesLive { musclesLive = false }
        performer.press(0.35)
        push()
    }

    private func tick() {
        if musclesLive, now - lastMuscle > 0.5 { restMuscles() }
        // A lost link never sends the release.
        if !model.live, performer.sound.bowing, !pointing { feel.noteEnded(); performer.bow(false); push() }
        relieveLink()
        guard calibrator != nil else { return }
        guard model.live else { calibrator = nil; return }
        calibrator?.tick(at: now)
        if let result = calibrator?.result {
            fit = result
            defaults.set(try? JSONEncoder().encode(result), forKey: fitKey)
            calibrator = nil
        }
    }

    /// Late data drops pinches and freezes the arm, so a link that stays crowded loses the muscles.
    private func relieveLink() {
        guard model.linkCongested, model.rawEMGHolders.contains(Self.holder) else { crowdedSince = nil; return }
        let since = crowdedSince ?? now
        crowdedSince = since
        guard now - since >= Self.patience else { return }
        crowdedSince = nil
        musclesPaused = true
        pausedAt = now
        calibrator = nil
        model.holdRawEMG(Self.holder, false)
        restMuscles()
    }

    // MARK: Band

    private func muscles(_ batch: EMGBatch, at time: Double) {
        lastMuscle = time
        if !musclesLive { musclesLive = true }
        let levels = envelope.process(batch)
        timing.muscle(envelope.fast, at: time)
        calibrator?.receive(muscles: levels)
        let felt = feel.pressure(levels, at: time)
        guard !pointing else { return }
        performer.press(fit?.pressure(levels) ?? felt)
        push()
    }

    func receive(_ event: BandEvent) {
        switch event.payload {
        case .orientation(_, let values):
            guard let pose = ArmPose(quaternion: values, hand: model.bandHand) else { return }
            calibrator?.receive(pose: pose)
            guard !pointing else { return }
            performer.move(to: (fit ?? Self.guess).height(pose))
            performer.open(feel.openness(pose))
            push()
        case .gesture(let message):
            guard calibrator == nil else { return }
            if performer.gesture(message, now: event.receivedAt) {
                feel.noteBegan(at: event.receivedAt)
                timing.pinch(at: event.receivedAt)
                pinchDelay = timing.typical
            }
            if !performer.sound.bowing { feel.noteEnded() }
            push()
            if tuning != performer.tuning { tuning = performer.tuning }
        default: break
        }
    }

    var canFit: Bool { model.live && musclesLive && calibrator == nil }
    func startFitting() {
        guard canFit else { return }
        quiet()
        calibrator = Calibrator(at: now)
    }
    func cancelFitting() { calibrator = nil }

    // MARK: Mouse and keyboard

    private var pointing = false

    func play(height: Double, pressure: Double) {
        pointing = true
        performer.move(to: height)
        performer.press(pressure)
        performer.bow(true)
        push()
    }

    func letGo() { pointing = false; performer.bow(false); push() }
    func open(by amount: Double) { performer.open(performer.sound.openness + amount); push() }
    func selectChord(_ index: Int) { objectWillChange.send(); performer.selectChord(index); push() }
    func toggleChord() { objectWillChange.send(); performer.toggleChord(); push() }
    func shiftOctave(_ by: Int) { performer.shiftOctave(by); tuning = performer.tuning }

    /// True when the event played something and should go no further.
    private func handle(_ event: NSEvent) -> Bool {
        guard calibrator == nil, let window = event.window, window.isKeyWindow, window.attachedSheet == nil, window.sheetParent == nil else { return false }
        if event.type == .scrollWheel {
            guard hovering else { return false }
            open(by: event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.004 : 0.06))
            return true
        }
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        switch event.keyCode {
        case 49: if !event.isARepeat { toggleChord() }
        case 53: quiet()
        case 123: selectChord(performer.chordIndex - 1)
        case 124: selectChord(performer.chordIndex + 1)
        case 125: shiftOctave(-1)
        case 126: shiftOctave(1)
        default: return false
        }
        return true
    }

    /// Pictures and tests only.
    func show(fit: Calibration?, calibrator: Calibrator? = nil, muscles: Bool = true, pinchDelay: Double? = nil) {
        self.fit = fit
        self.calibrator = calibrator
        self.pinchDelay = pinchDelay
        musclesLive = muscles
    }
}
