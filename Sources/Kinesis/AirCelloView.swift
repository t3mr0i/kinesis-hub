import AirCello
import SwiftUI

/// The air cello's page: the string, the chords behind it, and its tuning.
struct AirCelloView: View {
    @ObservedObject var model: BandModel
    @StateObject private var game: AirCelloGame
    let back: () -> Void
    @State private var showsHelp = false
    @Environment(\.motionless) private var motionless

    init(model: BandModel, game: AirCelloGame? = nil, back: @escaping () -> Void) {
        self.model = model
        self.back = back
        _game = StateObject(wrappedValue: game ?? AirCelloGame(model: model))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            TimelineView(.animation(paused: motionless)) { _ in
                let time = motionless ? 3.21 : ProcessInfo.processInfo.systemUptime
                VStack(spacing: 14) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 18).fill(KinesisStyle.surface)
                        if let calibrator = game.calibrator {
                            AirCelloFitting(calibrator: calibrator, time: time, cancel: game.cancelFitting)
                        } else { stage(time) }
                    }.frame(height: 344)
                    chords.disabled(game.calibrator != nil)
                }
            }
            footer.disabled(game.calibrator != nil)
            if let problem = game.problem { ErrorNote(text: problem) }
        }
        .onAppear { if !motionless { game.open() } }
        .onDisappear { game.close() }
    }

    // MARK: Top

    private var header: some View {
        HStack(spacing: 12) {
            Button(action: back) { Image(systemName: "chevron.left").font(.system(size: 14, weight: .medium)) }
                .buttonStyle(KinesisIconStyle()).foregroundStyle(KinesisStyle.secondary)
                .help("all experiments").accessibilityLabel("All experiments").padding(.leading, -8)
            VStack(alignment: .leading, spacing: 3) {
                Text("air cello").font(KinesisType.headline).tracking(-0.4)
                Text(status).font(KinesisType.caption).foregroundStyle(KinesisStyle.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            Button("how to play") { showsHelp = true }.buttonStyle(KinesisButtonStyle())
                .popover(isPresented: $showsHelp, arrowEdge: .bottom) { AirCelloHelp(delay: game.pinchDelay.map { $0 + game.audio.delay }) }
            if model.live {
                Button(game.fit == nil ? "fit to you" : "fit again") { game.startFitting() }
                    .buttonStyle(KinesisButtonStyle()).disabled(!game.canFit)
            }
        }
    }

    private var status: String {
        if game.calibrator != nil { return "five short holds, and it knows your arm." }
        if !model.live { return "no band connected. hold the mouse button and drag." }
        if model.linkCongested { return "the radio link is crowded. notes may lag." }
        if game.musclesPaused { return "weak radio, so pressing harder does nothing. reopen in two minutes." }
        if !game.musclesLive { return model.rawEMGError == nil ? "waiting for your muscles" : "playing without muscle data" }
        return "hold thumb and index together. then press harder, or turn your wrist."
    }

    // MARK: Middle

    private func stage(_ time: Double) -> some View {
        let performer = game.performer
        return HStack(spacing: 0) {
            GeometryReader { area in
                AirCelloString(performer: performer,
                               loudness: motionless ? (performer.sound.bowing ? 0.6 : 0) : game.audio.synth.loudness, time: time)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0)
                        .onChanged { drag in
                            game.play(height: AirCelloString.height(at: drag.location.y, in: area.size),
                                      pressure: drag.location.x / max(1, area.size.width))
                        }
                        .onEnded { _ in game.letGo() })
                    .onHover { game.hovering = $0 }
                    .accessibilityElement().accessibilityLabel("String")
                    .accessibilityValue(performer.tuning.name(performer.sound.note))
            }
            AirCelloReadout(performer: performer).padding(.trailing, 30)
        }
    }

    private var chords: some View {
        let performer = game.performer
        return VStack(alignment: .leading, spacing: 8) {
            SectionLabel(text: performer.sound.chordOn ? "chord on · tap your middle finger to stop it" : "chord off · tap your middle finger to add it")
            chordRow(performer)
        }
    }

    private func chordRow(_ performer: Performer) -> some View {
        HStack(spacing: 10) {
            ForEach(Array(performer.tuning.chords.enumerated()), id: \.offset) { index, chord in
                let chosen = index == performer.chordIndex
                let sounding = chosen && performer.sound.chordOn
                Button {
                    if chosen { game.toggleChord() } else { game.selectChord(index) }
                } label: {
                    Text(chord.name).font(.system(size: 17, weight: chosen ? .medium : .regular))
                        .foregroundStyle(sounding ? KinesisStyle.paper : KinesisStyle.ink)
                        .frame(maxWidth: .infinity).frame(height: 42)
                        .background(RoundedRectangle(cornerRadius: 13).fill(sounding ? KinesisStyle.accent : KinesisStyle.tray))
                        .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(chosen ? KinesisStyle.accent : .clear, lineWidth: 1.25))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Chord \(chord.name)")
                .accessibilityValue(sounding ? "sounding" : chosen ? "chosen" : "")
            }
        }
    }

    // MARK: Bottom

    private var footer: some View {
        HStack(spacing: 10) {
            PillMenu(options: (0..<12).map { Choice($0, "in \(Tuning.noteNames[$0])") }, selection: game.tuning.root,
                     select: { game.tuning.root = $0 }, label: "Root note")
            PillMenu(options: Scale.allCases.map { Choice($0, $0.label) }, selection: game.tuning.scale,
                     select: { game.tuning.scale = $0 }, label: "Scale")
            Spacer(minLength: 0)
            PillTray(options: [Choice(-1, "low"), Choice(0, "middle"), Choice(1, "high")], selection: game.tuning.octave,
                     select: { game.tuning.octave = $0 }, label: "Octave")
        }
    }
}

/// The string, the notes the arm can reach, and what is sounding.
struct AirCelloString: View {
    let performer: Performer
    let loudness: Double
    let time: Double

    nonisolated static let inset = 26.0

    /// Where on the string a point of the view lies: 0 at the bottom, 1 at the top.
    static func height(at y: Double, in size: CGSize) -> Double {
        1 - (y - inset) / max(1, size.height - 2 * inset)
    }

    var body: some View {
        Canvas { context, size in
            let ladder = performer.tuning.ladder
            let sound = performer.sound
            let middle = size.width / 2 + 14
            let span = size.height - 2 * Self.inset
            // The wrist opens the tone, and the light with it.
            let glow = KinesisStyle.accent.opacity(0.6 + 0.4 * sound.openness)
            func y(_ place: Double) -> Double { size.height - Self.inset - place * span }

            for (index, note) in ladder.enumerated() {
                let place = y(Double(index) / Double(ladder.count - 1))
                let isRoot = (note - performer.tuning.root) % 12 == 0
                let here = index == performer.noteIndex
                let reach = here ? 128.0 : isRoot ? 104 : 80
                var rung = Path()
                rung.move(to: CGPoint(x: middle - reach, y: place))
                rung.addLine(to: CGPoint(x: middle + reach, y: place))
                context.stroke(rung, with: .linearGradient(
                    Gradient(colors: [.clear, here ? KinesisStyle.accent : KinesisStyle.ink.opacity(isRoot ? 0.42 : 0.22), .clear]),
                    startPoint: CGPoint(x: middle - reach, y: place), endPoint: CGPoint(x: middle + reach, y: place)),
                    lineWidth: here ? 1.5 : 1)
                let label = Text(performer.tuning.name(note))
                    .font(.system(size: here ? 15 : 12, weight: here || isRoot ? .semibold : .regular))
                    .foregroundStyle(here ? KinesisStyle.accent : isRoot ? KinesisStyle.ink : KinesisStyle.secondary)
                context.draw(label, at: CGPoint(x: middle - 122, y: place), anchor: .trailing)
            }

            // The string swings between its two ends, widest where the hand holds it.
            let swing = min(1, loudness * 1.5) * (5 + 13 * sound.pressure)
            let hold = performer.height
            func string(_ phase: Double) -> Path {
                var path = Path()
                for step in 0...90 {
                    let place = Double(step) / 90
                    let rise = place < hold ? place / max(0.05, hold) : (1 - place) / max(0.05, 1 - hold)
                    let ripple = 1 + 0.25 * sin(place * 19 + time * 9)
                    let point = CGPoint(x: middle + swing * sin(min(1, rise) * .pi / 2) * ripple * phase, y: y(place))
                    if step == 0 { path.move(to: point) } else { path.addLine(to: point) }
                }
                return path
            }
            let swinging = swing > 0.3
            if swinging {
                var halo = context
                halo.addFilter(.blur(radius: 12))
                halo.stroke(string(0), with: .color(KinesisStyle.accent.opacity(0.18 + 0.3 * sound.openness)), lineWidth: swing * 1.7)
                for phase in stride(from: -1.0, through: 1, by: 0.25) {
                    context.stroke(string(phase), with: .color(KinesisStyle.accent.opacity(0.28)), lineWidth: 1.2)
                }
            }
            context.stroke(string(swinging ? sin(time * 60) : 0), with: .color(sound.bowing ? glow : KinesisStyle.ink.opacity(0.7)),
                           lineWidth: 1.6 + 1.8 * sound.pressure * (sound.bowing ? 1 : 0))

            // The hand: a ring while it hovers, filled while it holds the string.
            let radius = sound.bowing ? 8 + 8 * sound.pressure : 9
            let circle = Path(ellipseIn: CGRect(x: middle - radius, y: y(hold) - radius, width: 2 * radius, height: 2 * radius))
            context.fill(circle, with: .color(sound.bowing ? KinesisStyle.accent : KinesisStyle.paper))
            if !sound.bowing { context.stroke(circle, with: .color(KinesisStyle.accent), lineWidth: 2) }
        }
    }
}

/// The note in large type, with the two things the hand shapes it with.
private struct AirCelloReadout: View {
    let performer: Performer
    private let width = 142.0

    var body: some View {
        let sound = performer.sound
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(performer.tuning.name(sound.note)).font(.system(size: 62, weight: .light)).tracking(-2)
                    .foregroundStyle(sound.bowing ? KinesisStyle.accent : KinesisStyle.secondary)
                Text("\(sound.note / 12 - 1)").font(.system(size: 20)).foregroundStyle(KinesisStyle.secondary)
            }.frame(height: 64)
            meter("pressure", "loose", "firm", sound.pressure)
            meter("wrist", "dark", "bright", sound.openness)
        }.frame(width: width, alignment: .leading)
    }

    private func meter(_ title: String, _ low: String, _ high: String, _ value: Double) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(KinesisType.label)
            Capsule().fill(KinesisStyle.tray).frame(height: 6)
                .overlay(alignment: .leading) { Capsule().fill(KinesisStyle.accent).frame(width: max(6, width * value), height: 6) }
            HStack { Text(low); Spacer(); Text(high) }.font(KinesisType.micro).foregroundStyle(KinesisStyle.secondary)
        }
        .accessibilityElement(children: .ignore).accessibilityLabel(title).accessibilityValue("\(Int(value * 100)) percent")
    }
}

/// Five short holds that teach the cello this arm.
private struct AirCelloFitting: View {
    let calibrator: Calibrator
    let time: Double
    let cancel: () -> Void

    private var words: (title: String, detail: String) {
        switch calibrator.step {
        case .soft: ("hold loosely", "forearm level. thumb and index finger just touch.")
        case .firm: ("press hard", "same position. squeeze thumb and index finger together.")
        case .low: ("arm down", "as low as is still comfortable. this is your lowest note.")
        case .high: ("arm up", "as high as is still comfortable. this is your highest note.")
        case .open: ("turn your wrist", "forearm level. turn your hand outward, like turning a key.")
        }
    }

    var body: some View {
        let holding = calibrator.phase == .hold
        VStack(spacing: 14) {
            Text("\(calibrator.step.rawValue + 1) of \(Calibrator.Step.allCases.count)").font(KinesisType.micro).foregroundStyle(KinesisStyle.secondary)
            ZStack {
                Circle().stroke(KinesisStyle.tray, lineWidth: 7)
                Circle().trim(from: 0, to: calibrator.progress(at: time))
                    .stroke(holding ? KinesisStyle.accent : KinesisStyle.secondary, style: StrokeStyle(lineWidth: 7, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Text(holding ? "hold" : "get ready").font(KinesisType.lead).foregroundStyle(holding ? KinesisStyle.accent : KinesisStyle.ink)
            }.frame(width: 108, height: 108)
            VStack(spacing: 6) {
                Text(words.title).font(.system(size: 26, weight: .light)).tracking(-0.8)
                Text(words.detail).font(KinesisType.lead).foregroundStyle(KinesisStyle.secondary).multilineTextAlignment(.center)
            }
            Text(calibrator.retry ?? " ").font(KinesisType.label).foregroundStyle(KinesisStyle.warning)
            Button("cancel", action: cancel).buttonStyle(KinesisButtonStyle()).keyboardShortcut(.cancelAction)
        }.padding(20)
    }
}

struct AirCelloHelp: View {
    /// Seconds from pinch to sound, once measured.
    var delay: Double?

    private static let band = [
        ("hold thumb and index together", "play a note"), ("raise and lower your arm", "higher and lower"),
        ("press harder", "louder and rougher"), ("turn your wrist while playing", "out is brighter, in is darker"),
        ("tap the middle finger", "chord on and off"), ("swipe left and right", "change the chord"),
        ("swipe up and down", "change the octave"),
    ]
    private static let mouse = [
        ("hold the mouse button", "play a note"), ("drag up and down", "higher and lower"),
        ("drag to the right", "louder and rougher"), ("scroll over the string", "brighter and darker"),
        ("space", "chord on and off"), ("arrow keys", "chord and octave"), ("esc", "silence"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            table("with the band", Self.band)
            table("with mouse and keys", Self.mouse)
            if let delay {
                Text("your pinches take about \(Int((delay * 1000).rounded())) ms to sound, plus bluetooth.")
                    .font(KinesisType.caption).foregroundStyle(KinesisStyle.secondary)
            }
        }.padding(24).fixedSize()
    }

    private func table(_ title: String, _ rows: [(String, String)]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel(text: title)
            Grid(alignment: .leading, horizontalSpacing: 26, verticalSpacing: 8) {
                ForEach(rows, id: \.0) { row in
                    GridRow { Text(row.0).frame(width: 196, alignment: .leading); Text(row.1).foregroundStyle(KinesisStyle.secondary) }
                }
            }.font(KinesisType.body)
        }
    }
}
