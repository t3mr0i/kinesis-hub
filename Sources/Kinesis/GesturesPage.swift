import SwiftUI
import KinesisCore

struct GesturesPage: View {
    @ObservedObject var model: BandModel
    @State private var family: String
    /// The app being edited. Nil edits what gestures do everywhere.
    @State private var app: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(model: BandModel, family: String = "swipe", app: String? = nil) {
        self.model = model
        _family = State(initialValue: family)
        _app = State(initialValue: app)
    }

    /// Only a pinch can hold a shortcut down, and a pinch's release can't be a switch. The band's
    /// own switches belong everywhere: one that worked in a single app could not be undone in another.
    /// In an app, the first choice, nil, is to do what the gesture does everywhere.
    private func actions(for gesture: RecognizedGesture) -> [Choice<MacAction?>] {
        var tapAction: String?
        if case .tap(let tap) = gesture { tapAction = tap.action }
        let own: [Choice<MacAction?>] = MacAction.allCases.filter { action in
            if action == .holdShortcut { return tapAction == "hold" }
            return !action.isKinesisSwitch || (app == nil && tapAction != "holdrelease")
        }.map { Choice($0, $0.title.lowercased(), group: $0.group) }
        guard app != nil else { return own }
        return [Choice(nil, "as everywhere · " + model.label(of: model.action(for: gesture), for: gesture))] + own
    }

    private var fitDetail: String {
        guard let fit = model.gestureFit else {
            return "kinesis learns how your gestures come through."
        }
        let day = fit.date.formatted(date: .abbreviated, time: .omitted)
        let changes = fit.adjustments == 0 ? "nothing to correct" : fit.adjustments == 1 ? "1 correction" : "\(fit.adjustments) corrections"
        return "calibrated \(day) for your \(model.bandHand.rawValue) wrist. \(changes)."
    }

    private var profile: AppProfile? { model.profile(for: app) }

    /// A pinch's release does nothing of its own while the pinch is holding a shortcut.
    private func releaseLetsGo(_ finger: String) -> Bool { model.action(for: .tap(.hold(finger)), in: app) == .holdShortcut }

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            Text("little moves. your rules.").font(KinesisType.title).tracking(-1.2).reveal(0)
            VStack(alignment: .leading, spacing: 14) {
                AppScopeBar(model: model, app: $app)
                PillTray(options: ["swipe", "tap", "pinch"].map { Choice($0, $0) }, selection: family,
                         select: { family = $0 }, label: "Gesture family")
            }.reveal(1)
            VStack(alignment: .leading, spacing: 7) {
                Text(family == "swipe" ? "a shortcut at your fingertips." : family == "tap" ? "a quick touch, once or twice." : "hold it, or hold it and turn.")
                    .font(KinesisType.headline).tracking(-0.4)
                Text(family == "swipe" ? "slide your thumb across your index finger in any direction." : family == "tap" ? "tap your thumb to your index or middle finger." : "hold your thumb on a finger. a finger can act when you pinch, or turn like a dial as you turn your wrist.")
                    .font(KinesisType.caption).foregroundStyle(KinesisStyle.secondary)
            }.reveal(2)
            GestureLight(model: model) { fires in
            VStack(spacing: 2) {
                if family == "swipe" {
                    ForEach(SwipeDirection.allCases) { direction in
                        assignment(direction.label, symbol: direction.symbol, gesture: .swipe(direction),
                                   trigger: fires[.swipe(direction)] ?? 0)
                    }
                } else if family == "tap" {
                    ForEach(TapGesture.allCases.filter { !$0.isPinch }) { tap in
                        assignment(tap.label, symbol: tap.symbol, gesture: .tap(tap),
                                   trigger: fires[.tap(tap)] ?? 0)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 28) {
                        ForEach(["index", "middle"], id: \.self) { finger in
                            pinchSection(finger, fires: fires)
                        }
                    }
                }
            }
            }
            // A new family's rows arrive the same way a page does.
            .reveal(3).id(family).transition(.asymmetric(insertion: .identity, removal: .opacity.animation(.easeOut(duration: 0.1))))
            if let profile {
                OpenRow(title: "only in \(profile.name)", detail: "these take over while \(profile.name) is in front. anything set to “as everywhere” stays the same.") {
                    Button("remove \(profile.name)") {
                        app = nil
                        model.removeProfile(profile.bundleID)
                    }.buttonStyle(KinesisButtonStyle())
                }.reveal(4)
            }
            Text(model.live ? "perform a gesture and its row lights up." : "connect your band to try them as you edit.")
                .font(KinesisType.micro).foregroundStyle(KinesisStyle.secondary).padding(.top, -10).reveal(4)
            if app == nil {
                OpenRow(title: "fit to you", detail: fitDetail) {
                    HStack(spacing: 14) {
                        if model.gestureFit != nil {
                            Button("reset") { model.resetGestureFit() }
                                .buttonStyle(.plain).font(KinesisType.caption).foregroundStyle(KinesisStyle.secondary)
                        }
                        Button(model.gestureFit == nil ? "calibrate" : "calibrate again") { model.beginGestureCalibration() }
                            .buttonStyle(KinesisButtonStyle()).disabled(!model.live)
                    }
                }.reveal(4)
            }
            Text(family == "swipe" ? "desktop actions use the Mac’s Control + arrow shortcuts. window and tab actions stay in the current app." : family == "tap" ? "single taps start with no action." : "a pinch’s release fires when you let go. hold a shortcut to keep keys down for as long as you pinch, like a push-to-talk key. for pinch + turn, volume follows your audio output, including AirPods; brightness controls your Mac’s display, and external displays may not respond.")
                .font(KinesisType.caption).foregroundStyle(KinesisStyle.secondary).lineSpacing(4).reveal(5)
        }
        .animation(reduceMotion ? nil : KinesisMotion.settle, value: family)
        .animation(reduceMotion ? nil : KinesisMotion.settle, value: app)
    }

    private func assignment(_ label: String, symbol: String, gesture: RecognizedGesture, trigger: Int) -> some View {
        let selection = model.action(for: gesture, in: app)
        let inherits = app != nil && !model.overrides(gesture, in: app)
        return VStack(spacing: 2) {
            row(symbol: symbol, title: label.lowercased(), trigger: trigger) {
                PillMenu(options: actions(for: gesture), selection: inherits ? nil : selection,
                         select: { model.setAction($0, for: gesture, in: app) }, label: label, quiet: inherits)
            }
            if selection.usesRecordedShortcut && !inherits {
                // The keys sit under the gesture, as in System Settings: click, then press them.
                OpenRow(title: "shortcut",
                        detail: selection == .holdShortcut ? "pressed when the hold starts, let go when you release."
                                                           : "click, hold the modifiers, press the key, then let go. esc cancels, delete clears.") {
                    ShortcutRecorder(shortcut: model.recordedShortcut(for: gesture, in: app),
                                     record: { model.setRecordedShortcut($0, for: gesture, in: app) },
                                     label: label + " shortcut")
                }
                .padding(.leading, 36)
                .transition(.opacity)
            }
        }
    }

    /// One finger on the pinch tab: whether its pinch acts or turns, and what it does.
    private func pinchSection(_ finger: String, fires: [RecognizedGesture: Int]) -> some View {
        let mode = model.pinchMode(for: finger)
        let hold = TapGesture.hold(finger), release = TapGesture.holdRelease(finger)
        return VStack(alignment: .leading, spacing: 2) {
            OpenRow(symbol: "hand.pinch", title: finger + " " + mode.title,
                    detail: app == nil ? nil : "choose pinch or pinch + turn under everywhere.") {
                if app == nil {
                    PillTray(options: PinchMode.allCases.map { Choice($0, $0.title) }, selection: mode,
                             select: { model.setPinchMode($0, for: finger) }, label: finger.capitalized + " finger pinch")
                }
            }
            Group {
                if mode == .pinch {
                    assignment("Pinch", symbol: hold.symbol, gesture: .tap(hold), trigger: fires[.tap(hold)] ?? 0)
                    if releaseLetsGo(finger) {
                        row(symbol: release.symbol, title: "release", trigger: fires[.tap(release)] ?? 0) {
                            Text("lets go of the shortcut").font(KinesisType.label).foregroundStyle(KinesisStyle.secondary)
                        }
                    } else {
                        assignment("Release", symbol: release.symbol, gesture: .tap(release), trigger: fires[.tap(release)] ?? 0)
                    }
                } else {
                    row(symbol: "dial.low", title: "turn", held: model.dialEngaged && model.live && model.dialFinger == finger) {
                        let own = profile?.turns[finger]
                        PillMenu(options: turns(finger), selection: app == nil ? model.turnTarget(for: finger) : own,
                                 select: { model.setTurnTarget($0, for: finger, in: app) },
                                 label: finger.capitalized + " dial controls", quiet: app != nil && own == nil)
                    }
                    if app == nil {
                    let sensitivity = model.turnSensitivity(for: finger)
                    VStack(alignment: .leading, spacing: 14) {
                        HStack {
                            Text("sensitivity").font(KinesisType.body)
                            Spacer()
                            Text(sensitivity.formatted(.number.precision(.fractionLength(2))) + "×")
                                .font(KinesisType.label).monospacedDigit().contentTransition(.numericText())
                                .animation(KinesisMotion.settle, value: sensitivity)
                        }
                        PillSlider(value: Binding(get: { model.turnSensitivity(for: finger) },
                                                  set: { model.setTurnSensitivity($0, for: finger) }),
                                   range: 0.5...4, step: 0.25, label: finger.capitalized + " dial sensitivity")
                        HStack {
                            Text("more precise")
                            Spacer()
                            Text("less movement")
                        }.font(KinesisType.micro).foregroundStyle(KinesisStyle.secondary)
                    }.padding(.top, 10).padding(.bottom, 6)
                    }
                }
            }
            .padding(.leading, 36)
        }
    }

    private func turns(_ finger: String) -> [Choice<DialTarget?>] {
        let own: [Choice<DialTarget?>] = DialTarget.allCases.map { Choice($0, $0.title.lowercased()) }
        guard app != nil else { return own }
        return [Choice(nil, "as everywhere · " + model.turnTarget(for: finger).title.lowercased())] + own
    }

    private func row<Control: View>(symbol: String, title: String, trigger: Int = 0, held: Bool = false,
                                    @ViewBuilder control: @escaping () -> Control) -> some View {
        Flash(trigger: trigger, held: held) { glow in
            OpenRow(symbol: symbol, title: title, glow: glow) { control() }
        }
    }
}
