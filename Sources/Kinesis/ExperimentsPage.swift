import SwiftUI

/// What the experiments page can open. A new one needs a case here and its own view.
enum Experiment: String, CaseIterable, Identifiable {
    case airCello = "air cello"
    var id: String { rawValue }

    var detail: String {
        switch self {
        case .airCello: "raise your arm for higher notes, pinch to play, press harder to make it louder."
        }
    }
}

/// Games and toys that play with what the band measures. One is open at a time.
struct ExperimentsPage: View {
    @ObservedObject var model: BandModel
    @State private var open: Experiment?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Hands in a staged game, for the render gallery.
    private let cello: AirCelloGame?

    init(model: BandModel, cello: AirCelloGame? = nil) {
        self.model = model
        self.cello = cello
        _open = State(initialValue: cello == nil ? nil : .airCello)
    }

    var body: some View {
        switch open {
        case .airCello: AirCelloView(model: model, game: cello, back: { show(nil) })
        case nil: list
        }
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 26) {
            Text("play with your band.").font(KinesisType.title).tracking(-1.2).reveal(0)
            VStack(spacing: 14) {
                ForEach(Experiment.allCases) { experiment in
                    ExperimentCard(experiment: experiment) { show(experiment) }
                }
            }.reveal(1)
            Text("while you play, gestures go to the game and not to your mac.")
                .font(KinesisType.caption).foregroundStyle(KinesisStyle.secondary).reveal(2)
        }
    }

    private func show(_ next: Experiment?) {
        withAnimation(reduceMotion ? nil : KinesisMotion.select) { open = next }
    }
}

private struct ExperimentCard: View {
    let experiment: Experiment
    let open: () -> Void
    @State private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: open) {
            HStack(spacing: 24) {
                picture.frame(width: 150, height: 130)
                VStack(alignment: .leading, spacing: 8) {
                    Text(experiment.rawValue).font(KinesisType.headline).tracking(-0.4)
                    Text(experiment.detail).font(KinesisType.body).foregroundStyle(KinesisStyle.secondary)
                        .lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                }.multilineTextAlignment(.leading)
                Spacer(minLength: 8)
                Image(systemName: "arrow.right").font(.system(size: 14)).foregroundStyle(hovered ? KinesisStyle.accent : KinesisStyle.secondary)
            }
            .padding(.trailing, 24)
            .background(RoundedRectangle(cornerRadius: 18).fill(KinesisStyle.surface))
            .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(hovered ? KinesisStyle.accent.opacity(0.5) : KinesisStyle.line, lineWidth: 0.75))
            .contentShape(RoundedRectangle(cornerRadius: 18))
        }
        .buttonStyle(KinesisPressStyle())
        .onHover { hovered = $0 }
        .animation(reduceMotion ? nil : KinesisMotion.settle, value: hovered)
    }

    @ViewBuilder private var picture: some View {
        switch experiment {
        case .airCello:
            Canvas { context, size in
                for reach in [-26.0, -13, 0, 13, 26] {
                    var string = Path()
                    string.move(to: CGPoint(x: size.width / 2, y: 16))
                    string.addQuadCurve(to: CGPoint(x: size.width / 2, y: size.height - 16),
                                        control: CGPoint(x: size.width / 2 + reach * 1.6, y: size.height / 2))
                    context.stroke(string, with: .color(KinesisStyle.accent.opacity(reach == 0 ? 1 : 0.32)), lineWidth: reach == 0 ? 2 : 1.2)
                }
                context.fill(Path(ellipseIn: CGRect(x: size.width / 2 - 8, y: size.height / 2 - 8, width: 16, height: 16)),
                             with: .color(KinesisStyle.accent))
            }.accessibilityHidden(true)
        }
    }
}
