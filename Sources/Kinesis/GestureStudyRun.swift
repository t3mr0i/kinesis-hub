import Foundation
import KinesisCore

/// One study with the band: it runs the cues, keeps the muscle signals of this round, and
/// scores them. Everything it saves stays in the Lab folder on this Mac.
@MainActor final class GestureStudyRun: ObservableObject {
    /// What is kept to compare later rounds with.
    struct Saved: Codable {
        let version: Int
        let date: Date
        let hand: String
        let firmware: String?
        let trials: [StudyTrial]
        let result: StudyResult
    }
    /// Signals on one connection. The band's clock starts over on the next one.
    private struct Stretch {
        var batches: [EMGBatch] = []
        var arrivals: [Double] = []
        var heard: [(key: String, timestampUs: UInt64)] = []
        var cues: [GestureStudy.Cue] = []
    }

    @Published private(set) var study: GestureStudy
    @Published private(set) var acting = false
    @Published private(set) var result: StudyResult?
    @Published private(set) var problem: String?
    /// Samples per second and channel that really arrive, of 2,048.
    @Published private(set) var rate = 0
    @Published private(set) var earlierRounds = 0
    private(set) var folder: URL?
    let hand: BandHand
    private let model: BandModel
    let root: URL
    private let clock: () -> Double
    private var stretches = [Stretch()]
    private var rateWindow: (began: Double, batches: Int)?
    private var lastBatchAt = -Double.infinity
    private static let listener = "gesture study"

    static var labFolder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Kinesis/Lab", isDirectory: true)
    }

    init(model: BandModel, study: GestureStudy = GestureStudy(), root: URL = GestureStudyRun.labFolder,
         clock: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime }) {
        self.model = model; self.study = study; self.root = root; self.clock = clock
        hand = model.bandHand
        earlierRounds = Self.earlier(in: root, hand: hand).count
    }

    /// Asks the band for its muscle signals.
    func open() {
        model.rawEMGListeners[Self.listener] = { [weak self] batch, arrived in self?.receive(batch, at: arrived) }
        model.holdRawEMG(Self.listener, true)
    }

    func close() {
        model.rawEMGListeners[Self.listener] = nil
        model.holdRawEMG(Self.listener, false)
        if folder != nil, result == nil { model.stopRawRecording() }
    }

    /// True while muscle signals keep coming.
    var signal: Bool { model.live && clock() - lastBatchAt < 1.5 }

    private func receive(_ batch: EMGBatch, at time: Double) {
        lastBatchAt = time
        let window = rateWindow ?? (time, 0)
        rateWindow = (window.began, window.batches + 1)
        if time - window.began >= 1 {
            let now = Int(Double(window.batches * EMGBatch.sampleCount) / (time - window.began))
            if now != rate { rate = now }
            rateWindow = (time, 0)
        }
        guard study.phase == .running || study.phase == .paused else { return }
        if let last = stretches[stretches.count - 1].batches.last, batch.timestampUs <= last.timestampUs || batch.sequence <= last.sequence {
            stretches.append(Stretch())
        }
        stretches[stretches.count - 1].batches.append(batch)
        stretches[stretches.count - 1].arrivals.append(time)
    }

    /// Notes what the band recognized by itself.
    func hear(_ gesture: RecognizedGesture, timestampUs: UInt64) {
        guard study.phase == .running, !gesture.isPinch else { return }
        stretches[stretches.count - 1].heard.append((gesture.key, timestampUs))
    }

    func start() {
        guard signal else { return }
        problem = nil
        if study.phase == .ready {
            let name = Date().formatted(.iso8601.year().month().day().dateSeparator(.dash).time(includingFractionalSeconds: false).timeSeparator(.omitted))
                + "-\(UUID().uuidString.prefix(8))-gestures"
            let folder = root.appendingPathComponent(name, isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                self.folder = folder
                let signals = folder.appendingPathComponent("emg.jsonl")
                guard FileManager.default.createFile(atPath: signals.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw CocoaError(.fileWriteUnknown) }
                model.startRawRecording(to: signals)
            } catch { problem = "couldn’t save this round: \(error.localizedDescription)"; return }
        }
        study.start(at: clock())
    }

    func pause() { study.pause(); acting = false }

    func tick() {
        guard study.phase == .running else { return }
        guard signal else {
            pause()
            problem = "the band’s signal stopped. go on when it’s back."
            return
        }
        let now = clock(), before = study.cues.count
        study.tick(at: now)
        if study.cues.count > before { stretches[stretches.count - 1].cues.append(study.cues[before]) }
        let acting = study.acting(at: now)
        if acting != self.acting { self.acting = acting }
        if study.phase == .finished { finish() }
    }

    private func finish() {
        acting = false
        model.stopRawRecording()
        // A cue asked for again after a pause counts once, as it was done last.
        let trials = stretches.flatMap { part in
            let cues = part.cues.filter { study.cues.contains($0) }
            return StudySignal.trials(cues: cues, batches: part.batches, arrivals: part.arrivals, heard: part.heard)
        }
        let result = StudyResult(trials: trials, asked: study.order.count, hand: hand, earlier: Self.earlier(in: root, hand: hand))
        self.result = result
        stretches = [Stretch()]
        guard let folder else { return }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(study.cues).write(to: folder.appendingPathComponent("cues.json"), options: .atomic)
            let saved = Saved(version: StudySignal.version, date: Date(), hand: hand.rawValue,
                              firmware: model.deviceInfo?.version, trials: trials, result: result)
            try encoder.encode(saved).write(to: folder.appendingPathComponent("study.json"), options: .atomic)
            for name in ["cues.json", "study.json"] {
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: folder.appendingPathComponent(name).path)
            }
        } catch { problem = "couldn’t save this round: \(error.localizedDescription)" }
    }

    /// The finished rounds of this hand.
    static func earlier(in root: URL, hand: BandHand) -> [[StudyTrial]] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return folders.filter { $0.lastPathComponent.hasSuffix("-gestures") }.sorted { $0.lastPathComponent < $1.lastPathComponent }.compactMap { folder in
            guard let data = try? Data(contentsOf: folder.appendingPathComponent("study.json")),
                  let saved = try? decoder.decode(Saved.self, from: data),
                  saved.version == StudySignal.version, saved.hand == hand.rawValue else { return nil }
            return saved.trials
        }
    }

    /// Shows a study as it stands, for the render gallery.
    func show(acting: Bool = false, rate: Int = 1418, result: StudyResult? = nil) {
        self.acting = acting; self.rate = rate; self.result = result; lastBatchAt = .infinity
    }
}
