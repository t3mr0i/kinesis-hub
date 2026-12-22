import SwiftUI
import KinesisCore

/// The guided round that fits gesture recognition to its wearer. It has setup's stage:
/// the hand shows the gesture, you do it, and dots underneath say how it came through.
struct GestureCalibrationView: View {
    @ObservedObject var model: BandModel
    @State private var demo = 0
    @State private var roll = 0.0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @Environment(\.motionless) private var motionless

    var body: some View {
        if let round = model.gestureCalibration {
            VStack(spacing: 0) {
                header(round)
                Spacer(minLength: 10)
                if round.phase == .result { results(round) } else { lesson(round) }
                Spacer(minLength: 10)
                footer(round)
            }
            .frame(maxWidth: 1040).frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.28), value: round.phase)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.28), value: round.moveIndex)
            .task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(100))
                    model.tickGestureCalibration()
                }
            }
            .task(id: "\(round.phase) \(round.moveIndex)") {
                // The hand acts the gesture out until you have done it once.
                while !Task.isCancelled {
                    if !model.dialEngaged { demo += 1 }
                    try? await Task.sleep(for: .seconds(2.6))
                    guard let round = model.gestureCalibration, round.moveTrials.isEmpty else { return }
                }
            }
            .onReceive(model.dialTurns) { delta in
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.08)) { roll = max(-90, min(90, roll + delta)) }
            }
            .onChange(of: model.dialEngaged) { _, engaged in if engaged { roll = 0 } }
            // Closing the window ends the round, so controls do not stay paused for it.
            .onDisappear { if !motionless { model.endGestureCalibration(keep: false) } }
        }
    }

    // MARK: - frame

    private func header(_ round: GestureCalibration) -> some View {
        ZStack {
            HStack(spacing: 5) {
                // The turn comes last, as a step of its own.
                let step = round.phase == .turn ? round.moves.count : round.phase == .result ? steps(round) : round.moveIndex
                ForEach(0..<steps(round), id: \.self) { index in
                    let current = index == step && round.phase != .ready
                    let done = index < step
                    Capsule().fill(current ? KinesisStyle.ink : done ? KinesisStyle.green : KinesisStyle.line)
                        .frame(width: current ? 22 : 6, height: 6)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Step \(min(steps(round), (round.phase == .turn ? round.moves.count : round.moveIndex) + 1)) of \(steps(round))")
            HStack {
                HStack(spacing: 10) {
                    KinesisMark(size: CGSize(width: 30, height: 28))
                    Text("kinesis").font(.system(size: 19, weight: .medium, design: .rounded)).tracking(-0.6)
                }
                Spacer()
                Button(round.phase == .result ? "discard" : "stop") { model.endGestureCalibration(keep: false) }
                    .font(KinesisType.caption).buttonStyle(.plain).foregroundStyle(KinesisStyle.secondary)
                    .keyboardShortcut(.cancelAction)
            }
        }.padding(.horizontal, 40).padding(.top, 34)
    }

    private func steps(_ round: GestureCalibration) -> Int { round.moves.count + (round.turnFinger == nil ? 0 : 1) }

    private func footer(_ round: GestureCalibration) -> some View {
        HStack(spacing: 12) {
            Spacer()
            switch round.phase {
            case .ready:
                next("start") { model.startGestureRound() }.disabled(!model.live)
            case .moves, .turn:
                Button("skip this one") { model.skipCalibrationMove() }
                    .buttonStyle(.plain).font(KinesisType.caption).foregroundStyle(KinesisStyle.secondary).padding(.vertical, 12)
            case .result:
                let weak = round.weakMoves.count
                if weak > 0 {
                    Button(weak == 1 ? "try 1 gesture again" : "try \(weak) gestures again") { model.practiceWeakGestures() }
                        .buttonStyle(KinesisButtonStyle()).disabled(!model.live)
                }
                next("use this") { model.endGestureCalibration(keep: true) }.disabled(!round.heardAnything)
            }
        }.padding(.horizontal, 40).padding(.bottom, 30)
    }

    private func next(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 22) { Text(title); Image(systemName: "arrow.right") }
        }.buttonStyle(KinesisButtonStyle(prominent: true))
    }

    // MARK: - lesson

    private func lesson(_ round: GestureCalibration) -> some View {
        VStack(spacing: 0) {
            stage(round).frame(height: 292)
            VStack(spacing: 12) {
                Text(headline(round)).font(.system(size: 36)).tracking(-1.4).contentTransition(.opacity)
                Text(detail(round)).font(.system(size: 14)).foregroundStyle(KinesisStyle.secondary)
                    .lineSpacing(5).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true).frame(maxWidth: 470)
                Group {
                    if round.phase == .moves {
                        dots(round.moveTrials.map(\.hit), of: GestureCalibration.tries)
                    } else if round.phase == .turn {
                        dots(round.turns.map { _ in true }, of: GestureCalibration.turnTries)
                    }
                }.padding(.top, 10)
                Text(feedback(round)).font(KinesisType.caption).foregroundStyle(KinesisStyle.secondary)
                    .contentTransition(.opacity).frame(height: 18)
            }.padding(.top, 26)
        }
    }

    @ViewBuilder private func stage(_ round: GestureCalibration) -> some View {
        if round.phase == .ready {
            BandArtwork().frame(width: 400, height: 262)
        } else {
            let middle = finger(round) == "middle"
            ZStack {
                Circle().fill(RadialGradient(colors: [KinesisStyle.pool, .clear], center: .center, startRadius: 24, endRadius: 160))
                    .opacity(scheme == .dark ? 1 : 0)
                HandView(scene: HandSceneView(hand: model.bandHand, highlight: middle ? .middle : .index,
                                              gesture: round.move ?? .tap(.hold(middle ? "middle" : "index")), revision: demo,
                                              sustained: round.phase == .turn && model.dialEngaged,
                                              roll: model.dialEngaged ? roll : 0, viewpoint: .teaching, demonstrates: true))
                ElectrodeRing(angle: round.phase == .turn ? roll * 2 : 0, engaged: round.phase == .turn && model.dialEngaged ? 1 : 0)
                    .allowsHitTesting(false)
                if round.phase == .moves { recognized(round).padding(.top, 208) }
            }.frame(width: 292, height: 292)
        }
    }

    /// What the band just recognized, right or wrong: blue when it is the gesture asked for.
    @ViewBuilder private func recognized(_ round: GestureCalibration) -> some View {
        let heard = round.hearing ?? round.moveTrials.last?.answer
        HStack(spacing: 8) {
            if let heard {
                Image(systemName: heard == round.move ? "checkmark.circle.fill" : symbol(heard))
                Text(Self.name(heard))
            } else {
                Text(round.moveTrials.isEmpty ? "waiting for your gesture" : "nothing recognized")
            }
        }
        .font(KinesisType.label)
        .foregroundStyle(heard != nil && heard == round.move ? KinesisStyle.accent : heard == nil ? KinesisStyle.secondary : KinesisStyle.ink)
        .contentTransition(.opacity)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(heard.map { "Recognized: \(Self.name($0))" } ?? "Nothing recognized yet")
    }

    private func finger(_ round: GestureCalibration) -> String {
        if round.phase == .turn { return round.turnFinger ?? "index" }
        if case .tap(let tap)? = round.move { return tap.finger }
        return "index"
    }

    private func dots(_ hits: [Bool], of count: Int) -> some View {
        HStack(spacing: 12) {
            ForEach(0..<count, id: \.self) { index in
                let hit = index < hits.count ? hits[index] : nil
                Image(systemName: hit == nil ? "circle" : hit == true ? "checkmark.circle.fill" : "minus.circle")
                    .font(.system(size: 20, weight: .light))
                    .foregroundStyle(hit == true ? KinesisStyle.green : hit == false ? KinesisStyle.secondary : KinesisStyle.secondary.opacity(0.4))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(hits.count) of \(count) done, \(hits.filter { $0 }.count) recognized")
    }

    // MARK: - words

    private func headline(_ round: GestureCalibration) -> String {
        switch round.phase {
        case .ready: "put your band on."
        case .turn: "pinch, and turn."
        default: Self.name(round.moves[round.moveIndex]) + "."
        }
    }

    private func detail(_ round: GestureCalibration) -> String {
        switch round.phase {
        case .ready:
            return "wear it snug on your \(model.bandHand.rawValue) wrist and rest your arm. do each gesture a few times, the way it feels natural. your Mac won’t react until you’re done."
        case .turn:
            return "hold your thumb on your \(finger(round)) finger, turn your wrist as far as is comfortable, then let go."
        default:
            switch round.moves[round.moveIndex] {
            case .swipe(let direction): return "slide your thumb \(direction.rawValue) across your index finger."
            case .tap(let tap):
                return tap.action == "doubletap" ? "tap your thumb to your \(tap.finger) finger twice, quickly."
                                                 : "tap your thumb to your \(tap.finger) finger once, briefly."
            }
        }
    }

    private func feedback(_ round: GestureCalibration) -> String {
        guard model.live else { return "waiting for your band to come back." }
        guard round.phase == .moves else { return round.turns.isEmpty ? "twice, in whichever direction you like." : "one more." }
        let left = GestureCalibration.tries - round.moveTrials.count - (round.hearing == nil ? 0 : 1)
        let more = left <= 0 ? "that’s all four." : left == 1 ? "one more." : left == 4 ? "four times, with a short pause between." : "\(["two", "three"][left - 2]) more."
        guard let answer = round.hearing ?? round.moveTrials.last?.answer, answer != round.move else { return more }
        return (answer.isPinch ? "that was held. let go a little sooner. " : "that came through as \(Self.name(answer)). ") + more
    }

    static func name(_ gesture: RecognizedGesture) -> String { gesture.label.lowercased() }

    // MARK: - results

    private func results(_ round: GestureCalibration) -> some View {
        let fit = round.fit()
        let shown = GestureCalibration.allMoves.filter { fit.scores[$0.key] != nil }
        return VStack(alignment: .leading, spacing: 0) {
            Text(!round.heardAnything ? "nothing came through." : !round.weakMoves.isEmpty ? "nearly there."
                 : fit.adjustments > 0 ? "ready to fit you." : "a good fit already.")
                .font(.system(size: 36)).tracking(-1.4)
            Text(summary(round, fit)).font(.system(size: 14)).foregroundStyle(KinesisStyle.secondary)
                .lineSpacing(5).fixedSize(horizontal: false, vertical: true).padding(.top, 10).padding(.bottom, 20)
            ForEach(shown, id: \.self) { move in
                if let score = fit.scores[move.key] {
                    HStack(spacing: 14) {
                        Image(systemName: symbol(move)).font(.system(size: 14)).frame(width: 22).foregroundStyle(KinesisStyle.secondary)
                        Text(Self.name(move)).font(.system(size: 15))
                        Spacer()
                        Text(note(move, fit, round)).font(KinesisType.caption).foregroundStyle(KinesisStyle.secondary)
                        Text("\(score.after) of \(score.tries)").font(KinesisType.label).monospacedDigit()
                            .foregroundStyle(score.dependable ? KinesisStyle.green : KinesisStyle.warning)
                            .frame(width: 48, alignment: .trailing)
                    }.padding(.vertical, 9)
                    if move != shown.last || round.sensitivity != nil { Rectangle().fill(KinesisStyle.line).frame(height: 1) }
                }
            }
            if let sensitivity = round.sensitivity {
                HStack(spacing: 14) {
                    Image(systemName: "dial.low").font(.system(size: 14)).frame(width: 22).foregroundStyle(KinesisStyle.secondary)
                    Text("pinch + turn").font(.system(size: 15))
                    Spacer()
                    Text("one comfortable turn covers the range").font(KinesisType.caption).foregroundStyle(KinesisStyle.secondary)
                    Text(sensitivity.formatted(.number.precision(.fractionLength(0...2))) + "×").font(KinesisType.label).monospacedDigit()
                        .frame(width: 48, alignment: .trailing)
                }.padding(.vertical, 9)
            }
        }.frame(width: 560)
    }

    private func summary(_ round: GestureCalibration, _ fit: GestureFit) -> String {
        guard round.heardAnything else { return "check that the band sits snug and its sensors touch your skin, then run it again." }
        let weak = round.weakMoves
        if !weak.isEmpty {
            let names = weak.count > 2 ? "\(weak.count) gestures" : weak.map(Self.name).joined(separator: " and ")
            return "\(names) \(weak.count == 1 ? "isn’t" : "aren’t") dependable yet. try again, or use the rest as it is."
        }
        return fit.adjustments > 0 || round.sensitivity != nil ? "use this, and kinesis corrects what your band reports as noted here."
                                                               : "every gesture came through as you meant it."
    }

    private func note(_ move: RecognizedGesture, _ fit: GestureFit, _ round: GestureCalibration) -> String {
        func names(_ keys: [String]) -> String {
            keys.compactMap(RecognizedGesture.init(key:)).map(Self.name).joined(separator: ", ")
        }
        if let report = fit.corrections.first(where: { $0.value == move.key })?.key { return "corrected from \(names([report]))" }
        if let echoes = fit.echoes[move.key] { return "ignores \(names(echoes)) after it" }
        guard fit.scores[move.key]?.dependable == false else { return "" }
        guard let mistaken = round.usualMistake(for: move) else { return "often not heard" }
        return mistaken.isPinch ? "often a \(Self.name(mistaken)). let go sooner" : "often heard as \(Self.name(mistaken))"
    }

    private func symbol(_ move: RecognizedGesture) -> String {
        switch move {
        case .swipe(let direction): direction.symbol
        case .tap(let tap): tap.symbol
        }
    }
}
