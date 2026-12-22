import Combine
import Foundation
import KinesisCore
import OSLog

/// Runs one firmware update from the check with Meta to the new version's confirmation. The
/// band's side of it lives in `FirmwareJob`; this decides when it may start and what it means.
@MainActor
final class FirmwareUpdater: ObservableObject {
    enum Stage: Equatable {
        case checking, needsSignIn
        /// Meta's current build is the one the band runs, or Meta has none for this band.
        case upToDate, nothingOffered
        case available
        case downloading(Double)
        case sending, cancelling
        /// The band was told to install. `overdue` once it has been gone for longer than it should.
        case restarting(overdue: Bool)
        case installed, rehearsed
        case failed(Problem)
    }

    enum Problem: Equatable {
        case noSerial
        case meta(String)
        /// The download isn't what Meta's offer described. Nothing went to the band.
        case badPackage
        case band(FirmwareFailure)
        /// The connection ended before the band was told to install.
        case interrupted
        case couldNotStart(String)
        /// The band came back with this version instead.
        case unchanged(UInt64?)
    }

    enum Step: String, CaseIterable { case download, send, install }

    /// The dialog shows this. Nil while it is closed.
    @Published private(set) var stage: Stage? {
        didSet {
            switch stage {
            case nil, .checking, .upToDate, .nothingOffered, .available: step = nil
            case .downloading: step = .download
            case .sending: step = .send
            case .restarting: step = .install
            default: break
            }
        }
    }
    /// The step an update is in, or was in when it failed.
    private(set) var step: Step?
    @Published private(set) var offer: FirmwareOffer?
    @Published private(set) var items: [FirmwareItem] = []
    @Published private(set) var cancellable = true
    @Published private(set) var secondsLeft: Double?

    weak var model: BandModel?
    private let connection: any BandConnection
    private let sessionStore: any MetaSessionStoring
    private let client: @Sendable (MetaSession) -> any BandFirmwareClient
    private let clock: () -> Double
    private var task: Task<Void, Never>?
    /// The package, once read. A second try doesn't download it again.
    private var plan: (serial: String, plan: FirmwarePlan)?
    private var restartedAt = 0.0
    /// The version the band reported when it was connected again, once it was.
    private var cameBack: (connected: Bool, version: UInt64?) = (false, nil)
    private var samples: [(at: Double, sent: Int)] = []
    private let log = Logger(subsystem: "local.kinesis-hub", category: "firmware")

    /// A band that restarts is back within about a minute.
    static let restartTime = 180.0

    init(connection: any BandConnection, sessionStore: any MetaSessionStoring,
         client: @escaping @Sendable (MetaSession) -> any BandFirmwareClient, clock: @escaping () -> Double) {
        self.connection = connection
        self.sessionStore = sessionStore
        self.client = client
        self.clock = clock
    }

    /// While the band receives an update its sensors are quiet, and nothing may cut the link.
    var holdsLink: Bool { stage == .sending || stage == .cancelling }
    /// The band is gone because it installs. Its disconnect is no error.
    var restarting: Bool { if case .restarting = stage { true } else { false } }

    /// The dialog can't be closed over work that is under way.
    var closable: Bool {
        switch stage {
        case .downloading, .sending, .cancelling, .restarting(overdue: false): false
        default: true
        }
    }

    /// What has to change before an update can start. Nil when it can.
    var blocker: String? {
        guard let model else { return nil }
        guard model.live else { return "connect your band first." }
        guard !model.rawEMGWanted, !model.modelControlsUnavailable else { return "turn off the live readings first." }
        guard FirmwarePower.allows(level: model.battery, charging: model.charging, atLeast: FirmwarePower.toStart) else {
            return (model.battery.map { "your band is at \(FirmwareView.percent(Double($0) / 100)). " } ?? "")
                + "put it on its charger, or charge it to \(FirmwareView.percent(Double(FirmwarePower.toStart) / 100))."
        }
        return nil
    }

    // MARK: the check

    /// Opens the dialog and asks Meta. This is the only thing that starts a check.
    func open() {
        guard stage == nil else { return }
        check()
    }

    func close() {
        guard closable else { return }
        task?.cancel()
        task = nil
        stage = nil
        offer = nil
        items = []
    }

    /// The band was forgotten: nothing about it stays.
    func forget() {
        close()
        plan = nil
    }

    func signedIn(_ session: MetaSession) {
        guard stage == .needsSignIn else { return }
        model?.keep(session)
        check()
    }

    func check() {
        guard closable else { return }
        guard let info = model?.deviceInfo else { stage = .failed(.noSerial); return }
        guard let session = sessionStore.restoreSession() else { stage = .needsSignIn; return }
        stage = .checking
        let client = client(session)
        run { [weak self] in
            let offer = try await client.offer(serial: info.serial)
            // The dialog may have been closed meanwhile.
            try Task.checkCancellation()
            guard let self else { return }
            self.offer = offer
            guard let offer else { self.stage = .nothingOffered; return }
            // Meta is asked for its current build, so an offer alone doesn't mean it is newer.
            let current = UInt64(info.version).map { $0 >= offer.version } ?? false
            self.log.notice("Meta offers \(offer.version, privacy: .public); the band runs \(info.version, privacy: .public)")
            self.stage = current ? .upToDate : .available
        }
    }

    private func run(_ work: @escaping @MainActor () async throws -> Void) {
        task?.cancel()
        task = Task { [weak self] in
            do { try await work() }
            catch {
                guard !Task.isCancelled, let self else { return }
                switch error {
                case is MetaSessionInvalidError:
                    self.model?.dropMetaSession()
                    self.stage = .needsSignIn
                case is FirmwarePackageError: self.stage = .failed(.badPackage)
                case let error as MetaAuthError: self.stage = .failed(.meta(error.message))
                default: self.stage = .failed(.meta("couldn’t reach meta. check your internet connection and try again."))
                }
            }
        }
    }

    // MARK: the update

    /// Downloads and checks the package, then sends it. A rehearsal has the band discard it at
    /// the end instead of installing it.
    func install(rehearse: Bool = false) {
        guard stage == .available, blocker == nil, let offer, let serial = model?.deviceInfo?.serial,
              let session = sessionStore.restoreSession() else { return }
        if let plan, plan.serial == serial, plan.plan.version == offer.version {
            send(plan.plan, rehearse: rehearse)
            return
        }
        stage = .downloading(0)
        let client = client(session)
        run { [weak self] in
            let archive = try await client.download(offer) { fraction in
                Task { @MainActor in
                    if case .downloading(let shown) = self?.stage, fraction > shown { self?.stage = .downloading(fraction) }
                }
            }
            let package = try await Task.detached {
                guard archive.sha256Hex == offer.checksum else { throw FirmwarePackageError.mismatched }
                let package = try FirmwarePackage(archive: archive)
                guard package.version == offer.version, offer.keyID.map({ $0 == package.keyID }) ?? true else {
                    throw FirmwarePackageError.mismatched
                }
                return package
            }.value
            let key = try await client.wrappedKey(package.keyID, serial: serial, from: offer.host)
            try Task.checkCancellation()
            guard let self else { return }
            let plan = package.plan(wrappedKey: key)
            self.plan = (serial, plan)
            // A different band may have connected meanwhile. The key is for one band only.
            guard self.model?.deviceInfo?.serial == serial else { self.stage = .failed(.interrupted); return }
            self.send(plan, rehearse: rehearse)
        }
    }

    private func send(_ plan: FirmwarePlan, rehearse: Bool) {
        if let blocker { stage = .failed(.couldNotStart(blocker)); return }
        items = []
        samples = []
        secondsLeft = nil
        cancellable = true
        stage = .sending
        do { try connection.startFirmwareUpdate(plan, rehearse: rehearse) }
        catch { stage = .failed(.couldNotStart(error.localizedDescription.lowercased())) }
    }

    /// Stops a download or a transfer. Not possible once the band installs.
    func cancel() {
        switch stage {
        case .downloading:
            task?.cancel()
            task = nil
            stage = .available
        case .sending where cancellable:
            stage = .cancelling
            do { try connection.cancelFirmwareUpdate() } catch { stage = .sending }
        default: break
        }
    }

    // MARK: what the band says

    func received(_ progress: FirmwareProgress) {
        guard holdsLink else { return }
        if !progress.items.isEmpty { items = progress.items }
        cancellable = progress.cancellable
        measure()
        guard let outcome = progress.outcome else { return }
        switch outcome {
        case .installing: awaitRestart()
        case .rehearsed: stage = .rehearsed
        case .cancelled: stage = .available
        case .alreadyInstalled: stage = .upToDate
        case .failed(let failure): stage = .failed(.band(failure))
        }
    }

    private func awaitRestart() {
        restartedAt = clock()
        cameBack = (false, nil)
        stage = .restarting(overdue: false)
    }

    func bandReported(_ info: BandDeviceInfo) {
        if restarting { cameBack = (false, UInt64(info.version)) }
    }

    /// The band is connected again. Only its own word on what it runs counts.
    func bandConnected() {
        guard restarting else { return }
        cameBack.connected = true
        judge()
    }

    /// The old version right after the install can mean that the band has yet to restart. It only
    /// counts as a failure once the time for that is over.
    private func judge() {
        guard restarting, cameBack.connected, let offer else { return }
        let running = cameBack.version
        guard running == offer.version || clock() - restartedAt >= Self.restartTime else { return }
        log.notice("After the update the band runs \(running ?? 0, privacy: .public), expected \(offer.version, privacy: .public)")
        stage = running == offer.version ? .installed : .failed(.unchanged(running))
        plan = nil
    }

    func connectionEnded() {
        // Gone after it was told to install, but before it answered: it may well be restarting.
        if holdsLink { if cancellable { stage = .failed(.interrupted) } else { awaitRestart() } }
        cameBack = (false, nil)
    }

    func tick() {
        judge()
        if stage == .restarting(overdue: false), clock() - restartedAt >= Self.restartTime { stage = .restarting(overdue: true) }
    }

    /// Quitting stops a transfer cleanly, and waits out the moment the band is told to install.
    func windDown() async {
        cancel()
        let deadline = ContinuousClock.now + .seconds(20)
        while holdsLink && ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(100)) }
    }

    /// The time left at the speed of the last half minute.
    private func measure() {
        guard items.contains(where: { $0.stage == .sending }) else { samples = []; secondsLeft = nil; return }
        let now = clock(), sent = items.reduce(0) { $0 + $1.sent }
        if samples.last?.sent != sent { samples.append((now, sent)) }
        while samples.count > 2, now - samples[0].at > 30 { samples.removeFirst() }
        guard let first = samples.first, now - first.at >= 5, sent > first.sent else { return }
        let left = items.reduce(0) { $0 + $1.size } - sent
        secondsLeft = Double(left) * (now - first.at) / Double(sent - first.sent)
    }

    #if DEBUG
    /// For the render gallery.
    func show(_ stage: Stage, offer: FirmwareOffer?, items: [FirmwareItem] = [], secondsLeft: Double? = nil, cancellable: Bool = true) {
        (self.stage, self.offer, self.items, self.secondsLeft, self.cancellable) = (stage, offer, items, secondsLeft, cancellable)
        switch stage {
        case .failed(.interrupted), .failed(.band), .cancelling, .rehearsed: step = .send
        case .installed, .failed(.unchanged): step = .install
        case .failed(.meta) where offer != nil, .failed(.badPackage): step = .download
        default: break
        }
    }
    #endif
}
