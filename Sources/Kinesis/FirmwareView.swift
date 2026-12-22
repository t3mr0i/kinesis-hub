import KinesisCore
import SwiftUI

/// Opens the update dialog over the window. It watches the updater on its own, so the
/// window doesn't redraw with every bit of progress.
struct FirmwareSheet: ViewModifier {
    @ObservedObject var model: BandModel
    @ObservedObject var firmware: FirmwareUpdater
    func body(content: Content) -> some View {
        content.sheet(isPresented: Binding(get: { firmware.stage != nil }, set: { if !$0 { firmware.close() } })) {
            Group {
                if firmware.stage == .needsSignIn {
                    MetaLoginView(purpose: .firmware, onSession: { firmware.signedIn($0) }, onCancel: { firmware.close() })
                } else {
                    FirmwareView(model: model, firmware: firmware)
                }
            }.interactiveDismissDisabled(!firmware.closable)
        }
    }
}

/// The band's update, from the check to the new version. One headline says where it is, one
/// line says what that means for you, and the pill at the bottom right is the next step.
struct FirmwareView: View {
    @ObservedObject var model: BandModel
    @ObservedObject var firmware: FirmwareUpdater
    @State private var understood: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Scroll views do not draw offscreen, so the render gallery turns this off.
    private let scrolls: Bool

    init(model: BandModel, firmware: FirmwareUpdater, scrolls: Bool = true, understood: Bool = false) {
        self.model = model
        self.firmware = firmware
        self.scrolls = scrolls
        _understood = State(initialValue: understood)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if firmware.stage != .available {
                BandArtwork().frame(width: 190, height: 150).frame(maxWidth: .infinity).padding(.bottom, 22)
            }
            if let current = firmware.step {
                StepLine(steps: FirmwareUpdater.Step.allCases.map { ($0.rawValue, mark($0, current)) })
                    .padding(.bottom, 18)
                    .accessibilityElement(children: .ignore).accessibilityLabel("Update step: \(current.rawValue)")
            }
            Text(headline).font(.system(size: 26)).tracking(-0.9).contentTransition(.opacity)
                .fixedSize(horizontal: false, vertical: true)
            Text(detail).font(.system(size: 13.5)).foregroundStyle(failed ? KinesisStyle.warning : KinesisStyle.secondary)
                .lineSpacing(4).fixedSize(horizontal: false, vertical: true).padding(.top, 10)
            middle
            Spacer(minLength: 24)
            buttons
        }
        .animation(reduceMotion ? nil : KinesisMotion.settle, value: firmware.stage)
        .padding(.horizontal, 40).padding(.top, firmware.stage == .available ? 40 : 28).padding(.bottom, 28)
        .frame(width: 520, height: 520, alignment: .topLeading)
        .background(KinesisStyle.paper).foregroundStyle(KinesisStyle.ink)
    }

    // MARK: words

    private var failed: Bool { if case .failed = firmware.stage { true } else { false } }
    private var newName: String { firmware.offer?.name ?? "the new version" }
    /// What the band runs, by the name the offer gives it when it is the same version.
    private var currentName: String {
        guard let version = model.deviceInfo.flatMap({ UInt64($0.version) }) else { return "its current version" }
        return version == firmware.offer?.version ? newName : FirmwareOffer.name(of: version)
    }

    private var headline: String {
        switch firmware.stage {
        case nil, .checking, .needsSignIn: "looking for an update"
        case .upToDate: "your band is up to date"
        case .nothingOffered: "no update for your band"
        case .available: "\(newName) is ready"
        case .downloading: "downloading \(newName)"
        case .sending: checking ? "your band is checking it" : "sending to your band"
        case .cancelling: "stopping"
        case .restarting(false): "your band is installing"
        case .restarting(true): "your band isn’t back yet"
        case .installed: "your band runs \(newName)"
        case .rehearsed: "the rehearsal worked"
        case .failed(.meta) where firmware.step == .download: "the download stopped"
        case .failed(.unchanged): "the update didn’t take"
        case .failed(.noSerial), .failed(.meta): "the check didn’t work"
        case .failed: "the update stopped"
        }
    }

    private var checking: Bool {
        firmware.items.contains { $0.stage == .checking } || (!firmware.items.isEmpty && firmware.items.allSatisfy { $0.stage == .done })
    }

    private var detail: String {
        switch firmware.stage {
        case nil, .checking, .needsSignIn: "asking meta what it has for your band. nothing changes yet."
        case .upToDate: "it runs \(currentName), and meta offers nothing newer."
        case .nothingOffered: "meta has no firmware for this band right now. it still runs \(currentName)."
        case .available: "your band runs \(currentName)." + (size.map { " the update is \($0) and takes about 20 minutes to send." } ?? "")
        case .downloading: "from meta to this Mac. your band isn’t touched yet."
        case .sending: "keep your band close to this Mac, and the Mac awake. until the install you can stop, and your band stays as it is."
        case .cancelling: "your band is dropping what it received. it keeps \(currentName)."
        case .restarting(false):
            model.awaitingSystemPairing ? "macOS is asking to connect to your band. confirm the request to finish."
                : "it restarts by itself, and kinesis connects again. this can’t be stopped now. give it a few minutes, and leave the band on and close by."
        case .restarting(true):
            "put it on its charger and leave it for a few minutes. kinesis keeps looking for it. if it stays away, a factory reset is the last thing to try. you would have to pair it again."
        case .installed: "it restarted, connected again, and reported the new version itself."
        case .rehearsed: "your band received the update, checked it, and dropped it again. nothing was installed. it still runs \(currentName)."
        case .failed(.meta(let message)) where firmware.step == .download: "\(message) your band keeps the version it has."
        case .failed(let problem): Self.words(for: problem)
        }
    }

    private var size: String? { firmware.offer?.size.map { Int64($0).formatted(.byteCount(style: .file)) } }

    /// Says what happened, that the band is all right where that is so, and what to do.
    static func words(for problem: FirmwareUpdater.Problem) -> String {
        let safe = "your band keeps the version it has."
        return switch problem {
        case .noSerial: "your band hasn’t said which one it is. connect it and try again."
        case .meta(let message): message
        case .badPackage: "the download isn’t what meta announced, so kinesis didn’t send it. \(safe) try again later."
        case .interrupted: "the connection to your band ended before it was complete. \(safe) keep it close and try again."
        case .couldNotStart(let reason): "\(reason) \(safe)"
        case .unchanged(let version):
            "your band is back, but it "
                + (version.map { "still runs \(FirmwareOffer.name(of: $0))." } ?? "doesn’t say which version it runs.")
                + " you can use it as before. check again another day; if it ends like this twice, leave it at this version."
        case .band(let failure):
            switch failure {
            case .lowBattery: "your band’s battery is too low to install. \(safe) charge it and try again."
            case .unavailable(reason: 3), .startRefused(code: 201), .installRefused(code: 201):
                "your band wants more charge first. \(safe) put it on its charger and try again."
            case .unavailable: "your band takes no update right now. \(safe) restart it and try again."
            case .noKey, .keyRefused: "your band didn’t accept the key meta sent for it. \(safe)"
            case .startRefused(code: 202): "your band turned this version down because it is older. \(safe)"
            case .startRefused: "your band turned the update down. \(safe)"
            case .notVerified: "your band checked the update and turned it down. \(safe) trying again sends it fresh. if that ends the same way, leave it at this version."
            case .installRefused: "your band checked the update, but didn’t install it. \(safe)"
            case .transferFailed, .noAnswer, .unreadable: "your band stopped answering as expected. \(safe) keep it close and try again."
            case .stuck: "your band still holds an earlier update and doesn’t let go of it. restart the band, then try again."
            }
        }
    }

    // MARK: parts

    @ViewBuilder private var middle: some View {
        switch firmware.stage {
        case .checking: ProgressView().controlSize(.small).padding(.top, 24)
        case .available: offer
        case .downloading(let fraction): bar(fraction, note: Self.percent(fraction))
        case .sending: bar(sent, note: sendingNote)
        case .restarting(true):
            GuideLink(title: "how to factory reset", url: PairingPresentation.factoryResetGuide).padding(.top, 16)
        case .cancelling, .restarting(false): ProgressView().controlSize(.small).padding(.top, 24)
        default: EmptyView()
        }
    }

    private var offer: some View {
        VStack(alignment: .leading, spacing: 18) {
            if let notes = firmware.offer?.notes {
                VStack(alignment: .leading, spacing: 7) {
                    SectionLabel(text: "what meta says")
                    let text = Text(notes).font(KinesisType.body).lineSpacing(4).frame(maxWidth: .infinity, alignment: .leading)
                    if scrolls {
                        ScrollView { text }.scrollBounceBehavior(.basedOnSize).frame(maxHeight: 84).fixedSize(horizontal: false, vertical: true)
                    } else {
                        text.lineLimit(4)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 7) {
                SectionLabel(text: "before you start")
                Text("an update can go wrong and leave your band broken for good. there is no way back to the old version. kinesis has only done this with a simulated band so far.")
                    .font(KinesisType.body).lineSpacing(4).fixedSize(horizontal: false, vertical: true)
            }
            if let blocker = firmware.blocker {
                Label(blocker, systemImage: "exclamationmark.circle").font(KinesisType.caption).foregroundStyle(KinesisStyle.warning)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                HStack(spacing: 12) {
                    Toggle("I know the risk", isOn: $understood).toggleStyle(KinesisToggleStyle())
                    Text("i know the risk and want to go ahead.").font(KinesisType.label)
                }
            }
        }.padding(.top, 22)
    }

    private var sent: Double {
        let size = firmware.items.reduce(0) { $0 + $1.size }
        return size == 0 ? 0 : Double(firmware.items.reduce(0) { $0 + $1.sent }) / Double(size)
    }

    /// The way the band's column writes its battery.
    static func percent(_ fraction: Double) -> String { fraction.formatted(.percent.precision(.fractionLength(0)).rounded(rule: .down)) }

    private var sendingNote: String {
        guard !firmware.items.isEmpty else { return "getting your band ready" }
        var note = Self.percent(sent)
        if let seconds = firmware.secondsLeft {
            note += seconds < 90 ? " · about a minute left" : " · about \(Int((seconds / 60).rounded())) minutes left"
        }
        return note
    }

    private func bar(_ fraction: Double, note: String) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    PillSurface(fill: KinesisStyle.tray)
                    Capsule().fill(KinesisStyle.accent).frame(width: fraction > 0 ? max(8, geometry.size.width * min(1, fraction)) : 0)
                }
            }.frame(height: 8).animation(reduceMotion ? nil : KinesisMotion.settle, value: fraction)
            Text(note).font(KinesisType.caption).monospacedDigit().foregroundStyle(KinesisStyle.secondary)
        }
        .padding(.top, 26)
        .accessibilityElement(children: .ignore).accessibilityLabel("Progress").accessibilityValue(note)
    }

    private var buttons: some View {
        HStack(spacing: 14) {
            Spacer()
            switch firmware.stage {
            case .available:
                quiet("not now") { firmware.close() }
                if model.developerMode {
                    Button("rehearse") { firmware.install(rehearse: true) }.buttonStyle(KinesisButtonStyle())
                        .help("sends the update and has the band check it, then drops it instead of installing.")
                        .disabled(!ready)
                }
                Button("install \(newName)") { firmware.install() }.buttonStyle(KinesisButtonStyle(prominent: true)).disabled(!ready)
            case .downloading: Button("stop") { firmware.cancel() }.buttonStyle(KinesisButtonStyle())
            case .sending: Button("stop") { firmware.cancel() }.buttonStyle(KinesisButtonStyle()).disabled(!firmware.cancellable)
            case .cancelling, .restarting(false): EmptyView()
            case nil, .checking, .needsSignIn: quiet("cancel") { firmware.close() }
            case .failed(.unchanged): done
            case .failed:
                quiet("close") { firmware.close() }
                Button("try again") { firmware.check() }.buttonStyle(KinesisButtonStyle(prominent: true)).keyboardShortcut(.defaultAction)
            case .restarting(true): Button("close") { firmware.close() }.buttonStyle(KinesisButtonStyle())
            case .upToDate, .nothingOffered, .installed, .rehearsed: done
            }
        }.frame(minHeight: 40)
    }

    private var ready: Bool { understood && firmware.blocker == nil }
    private var done: some View {
        Button("done") { firmware.close() }.buttonStyle(KinesisButtonStyle(prominent: true)).keyboardShortcut(.defaultAction)
    }

    private func quiet(_ title: String, _ action: @escaping () -> Void) -> some View {
        Button(title, action: action).buttonStyle(.plain).font(KinesisType.caption).foregroundStyle(KinesisStyle.secondary)
    }

    private func mark(_ step: FirmwareUpdater.Step, _ current: FirmwareUpdater.Step) -> StepDot.Mark {
        let all = FirmwareUpdater.Step.allCases
        if step != current { return all.firstIndex(of: step)! < all.firstIndex(of: current)! ? .done : .upcoming }
        switch firmware.stage {
        case .failed: return .failed
        case .installed, .rehearsed: return .done
        default: return .current
        }
    }
}
