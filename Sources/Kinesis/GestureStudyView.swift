import SwiftUI
import KinesisCore

/// A guided recording of moves the band has no name for. It has the calibration round's stage:
/// the hand shows the move, you do it when it says now, and the end says what the muscles gave away.
struct GestureStudyView: View {
    @ObservedObject var model: BandModel
    @ObservedObject var run: GestureStudyRun
    @State private var shown = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.motionless) private var motionless
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(spacing: 0) {
            header
            Spacer(minLength: 10)
            if let result = run.result { results(result) } else { lesson }
            Spacer(minLength: 10)
            footer
        }
        .frame(maxWidth: 1040).frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: run.study.phase)
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(20))
                run.tick()
            }
        }
        // The hand shows each move once, and does it again with you.
        .onChange(of: run.study.index) { shown += 1 }
        .onChange(of: run.acting) { _, acting in if acting { shown += 1 } }
        .onChange(of: run.study.phase) { shown += 1 }
        .onDisappear { if !motionless { model.endGestureStudy() } }
    }

    // MARK: - frame

    private var header: some View {
        ZStack {
            let blocks = run.study.order.count / StudyMove.allCases.count
            let block = run.study.index / StudyMove.allCases.count
            HStack(spacing: 5) {
                ForEach(0..<blocks, id: \.self) { index in
                    let current = index == block && run.study.move != nil
                    Capsule().fill(current ? KinesisStyle.ink : index < block ? KinesisStyle.green : KinesisStyle.line)
                        .frame(width: current ? 22 : 6, height: 6)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Round \(min(blocks, block + 1)) of \(blocks)")
            HStack {
                HStack(spacing: 10) {
                    KinesisMark(size: CGSize(width: 30, height: 28))
                    Text("kinesis").font(.system(size: 19, weight: .medium, design: .rounded)).tracking(-0.6)
                }
                Spacer()
                if run.result == nil {
                    Button("stop") { model.endGestureStudy() }
                        .font(KinesisType.caption).buttonStyle(.plain).foregroundStyle(KinesisStyle.secondary)
                        .keyboardShortcut(.cancelAction)
                }
            }
        }.padding(.horizontal, 40).padding(.top, 34)
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Text(signalNote).font(KinesisType.micro).foregroundStyle(KinesisStyle.secondary).monospacedDigit()
            Spacer()
            if run.result != nil {
                if let folder = run.folder {
                    Button("show files") { NSWorkspace.shared.activateFileViewerSelecting([folder]) }.buttonStyle(KinesisButtonStyle())
                }
                Button("done") { model.endGestureStudy() }.buttonStyle(KinesisButtonStyle())
                next("another round") { model.repeatGestureStudy() }.disabled(!model.live)
            } else {
                switch run.study.phase {
                case .running: Button("pause") { run.pause() }.buttonStyle(KinesisButtonStyle())
                case .paused: next("go on") { run.start() }.disabled(!run.signal)
                default: next("start") { run.start() }.disabled(run.rate == 0 || !model.live)
                }
            }
        }.padding(.horizontal, 40).padding(.bottom, 30)
    }

    private var signalNote: String {
        if run.result != nil { return "saved on this Mac only." }
        guard model.live else { return "waiting for your band to come back." }
        guard run.rate > 0 else { return model.rawEMGError?.lowercased() ?? "waiting for muscle signals…" }
        let share = min(100, run.rate * 100 / 2048)
        return "\(share) % of the muscle signal arrives" + (share >= 50 ? ", enough to work with." : ". bring the band closer to your Mac.")
    }

    private func next(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 22) { Text(title); Image(systemName: "arrow.right") }
        }.buttonStyle(KinesisButtonStyle(prominent: true))
    }

    // MARK: - lesson

    private var lesson: some View {
        VStack(spacing: 0) {
            Group {
                if let move = run.study.move {
                    ZStack {
                        Circle().fill(RadialGradient(colors: [KinesisStyle.pool, .clear], center: .center, startRadius: 24, endRadius: 160))
                            .opacity(scheme == .dark ? 1 : 0)
                        HandView(scene: HandSceneView(hand: run.hand, highlight: Self.highlight(move), act: Self.act(move), rest: Self.rest,
                                                      revision: shown, viewpoint: .teaching, demonstrates: true))
                        // The eyes are on the hand, so the sign to move is around it.
                        ElectrodeRing(angle: 0, engaged: 0).opacity(run.acting ? 0 : 1)
                        Circle().strokeBorder(KinesisStyle.accent, lineWidth: 5).padding(6).opacity(run.acting ? 1 : 0)
                        Text(run.study.phase == .paused ? "paused" : run.acting ? "now" : "get ready")
                            .font(KinesisType.label)
                            .foregroundStyle(run.acting ? (scheme == .dark ? Color.black : .white) : KinesisStyle.secondary)
                            .padding(.horizontal, 18).padding(.vertical, 8)
                            .background { if run.acting { Capsule().fill(KinesisStyle.accent) } }
                            .padding(.top, 208)
                    }.frame(width: 292, height: 292)
                } else {
                    BandArtwork().frame(width: 400, height: 262)
                }
            }.frame(height: 292)
            VStack(spacing: 12) {
                Text(headline).font(.system(size: 36)).tracking(-1.4)
                Text(detail).font(.system(size: 14)).foregroundStyle(KinesisStyle.secondary)
                    .lineSpacing(5).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true).frame(maxWidth: 490)
                Text(note).font(KinesisType.caption).foregroundStyle(run.problem == nil ? KinesisStyle.secondary : KinesisStyle.warning)
                    .frame(minHeight: 18)
            }.padding(.top, 26)
        }
    }

    private var headline: String { run.study.move.map { Self.name($0) + "." } ?? "record new gestures." }

    private var detail: String {
        switch run.study.move {
        case .indexOut: "slide your thumb along your index finger, toward the tip."
        case .indexIn: "slide your thumb along your index finger, toward your palm."
        case .middleOut: "slide your thumb along your middle finger, toward the tip."
        case .middleIn: "slide your thumb along your middle finger, toward your palm."
        case .ringOut: "slide your thumb along your ring finger, toward the tip."
        case .ringIn: "slide your thumb along your ring finger, toward your palm."
        case .fist: "close your hand firmly, then let go."
        case .open: "stretch your fingers out as far as they go, then let go."
        case .rest: "do nothing. let your hand hang loose."
        case nil:
            "swipes on three fingers, a fist, an open hand, and nothing at all, each \(run.study.order.count / StudyMove.allCases.count) times in mixed order. "
                + "rest your arm, watch the hand, and move when the ring around it lights up. your Mac won’t react until you’re done."
        }
    }

    private var note: String {
        if let problem = run.problem { return problem }
        let minutes = Int((run.study.secondsLeft / 60).rounded(.up))
        let time = minutes == 1 ? "about a minute" : "about \(minutes) minutes"
        guard run.study.move == nil else { return time + " left" }
        return run.earlierRounds == 0 ? time : time + " · \(run.earlierRounds == 1 ? "1 earlier round" : "\(run.earlierRounds) earlier rounds") to compare with"
    }

    static func name(_ move: StudyMove) -> String {
        switch move {
        case .indexOut: "index, outward"
        case .indexIn: "index, inward"
        case .middleOut: "middle, outward"
        case .middleIn: "middle, inward"
        case .ringOut: "ring, outward"
        case .ringIn: "ring, inward"
        case .fist: "fist"
        case .open: "wide open"
        case .rest: "nothing"
        }
    }

    static func highlight(_ move: StudyMove) -> HandHighlight {
        switch move.finger {
        case "index": .index
        case "middle": .middle
        case "ring": .ring
        default: .none
        }
    }

    /// The stage looks at the hand a little from below, where the thumb meets the fingers.
    static let view: Float = 55
    static let rest = HandPose.relaxed.with(roll: view)

    /// Each move acted out: the poses, and how many milliseconds the hand heads for each.
    static func act(_ move: StudyMove) -> [HandPose.Key] {
        poses(move).map { .init(pose: $0.pose.with(roll: view), hold: $0.hold) }
    }

    private static func poses(_ move: StudyMove) -> [HandPose.Key] {
        func slide(_ from: HandPose, _ to: HandPose) -> [HandPose.Key] { [.init(pose: from, hold: 220), .init(pose: to, hold: 520)] }
        return switch move {
        case .indexOut: slide(.swipeRight, .swipeLeft)
        case .indexIn: slide(.swipeLeft, .swipeRight)
        case .middleOut: slide(.middleBase, .middleTip)
        case .middleIn: slide(.middleTip, .middleBase)
        case .ringOut: slide(.ringBase, .ringTip)
        case .ringIn: slide(.ringTip, .ringBase)
        case .fist: [.init(pose: .fist, hold: 740)]
        case .open: [.init(pose: .open, hold: 740)]
        case .rest: [.init(pose: .relaxed, hold: 100)]
        }
    }

    // MARK: - results

    private func results(_ result: StudyResult) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(verdict(result)).font(.system(size: 36)).tracking(-1.4)
            Text(summary(result)).font(.system(size: 14)).foregroundStyle(KinesisStyle.secondary)
                .lineSpacing(5).fixedSize(horizontal: false, vertical: true).padding(.top, 10).padding(.bottom, 18)
            row("hand.draw", "which finger you swiped", "guessing gets a third", result.finger)
            line
            row("hand.raised", "fist, open hand, or nothing", "guessing gets a third", result.hand)
            line
            row("square.grid.3x3", "all nine moves apart", "guessing gets one in nine", result.all)
            if let finger = result.fingerFromEarlier {
                line
                row("clock.arrow.circlepath", "which finger, going by earlier rounds", "the test that counts", finger)
            }
            if let hand = result.handFromEarlier {
                line
                row("clock.arrow.circlepath", "fist or open, going by earlier rounds", "the test that counts", hand)
            }
            Text("what your band noticed by itself").font(KinesisType.caption).foregroundStyle(KinesisStyle.secondary).padding(.top, 18).padding(.bottom, 4)
            ForEach(["index", "middle", "ring"], id: \.self) { finger in
                if let heard = result.bandHeard[finger] {
                    HStack(spacing: 14) {
                        Image(systemName: "applewatch.radiowaves.left.and.right").font(.system(size: 14)).frame(width: 22).foregroundStyle(KinesisStyle.secondary)
                        Text("\(finger) swipes").font(.system(size: 15))
                        Spacer()
                        Text("\(heard.right) of \(heard.of)").font(KinesisType.label).monospacedDigit().foregroundStyle(KinesisStyle.ink)
                    }.padding(.vertical, 6)
                }
            }
        }.frame(width: 580)
    }

    private var line: some View { Rectangle().fill(KinesisStyle.line).frame(height: 1) }

    private func row(_ symbol: String, _ title: String, _ note: String, _ score: StudyResult.Score) -> some View {
        HStack(spacing: 14) {
            Image(systemName: symbol).font(.system(size: 14)).frame(width: 22).foregroundStyle(KinesisStyle.secondary)
            Text(title).font(.system(size: 15))
            Spacer()
            Text(note).font(KinesisType.caption).foregroundStyle(KinesisStyle.secondary)
            Text("\(score.right) of \(score.of)").font(KinesisType.label).monospacedDigit()
                .foregroundStyle(score.beatsGuessing ? KinesisStyle.green : KinesisStyle.warning)
                .frame(width: 64, alignment: .trailing)
        }.padding(.vertical, 9)
    }

    /// The test against earlier rounds has the last word, once there is one.
    private func verdict(_ result: StudyResult) -> String {
        if let finger = result.fingerFromEarlier, let hand = result.handFromEarlier {
            switch (finger.beatsGuessing, hand.beatsGuessing) {
            case (true, true): return "it lasts from round to round."
            case (true, false): return "the fingers last."
            case (false, true): return "fist and open hand last."
            case (false, false): return result.finger.beatsGuessing || result.hand.beatsGuessing ? "it doesn’t last yet." : "no difference yet."
            }
        }
        switch (result.finger.beatsGuessing, result.hand.beatsGuessing) {
        case (true, true): return "your muscles tell them apart."
        case (true, false): return "the fingers show."
        case (false, true): return "fist and open hand show."
        case (false, false): return "no difference yet."
        }
    }

    private func summary(_ result: StudyResult) -> String {
        let base = "every answer comes from a model that never saw that part of the round. green is clearly better than guessing."
        let lost = result.lost == 0 ? "" : " \(result.lost) \(result.lost == 1 ? "move" : "moves") had too little signal and \(result.lost == 1 ? "is" : "are") left out."
        let again = result.fingerFromEarlier == nil ? " take the band off, put it on again, and run another round to see whether it lasts." : ""
        return base + lost + again
    }
}
