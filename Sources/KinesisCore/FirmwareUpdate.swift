import Foundation

// The band's own update service, as Meta's phone app uses it. Ported from band-core's `ota.rs`
// (896kb, MIT, https://gitlab.com/896kb/band-core at c94a5d4), which updated a real band with it.
// Here it has updated one real band, from 770435744 to build 75, on the second try.

/// One firmware package, read and checked, with this band's key for it.
public struct FirmwarePlan: Sendable {
    /// Meta's `target_version`. Both items are announced to the band under it.
    public let version: UInt64
    public let firmware: Data
    /// The gesture models that belong to the firmware, when the package has them.
    public let models: Data?
    /// The key the package is encrypted with.
    public let keyID: UInt64
    /// That key, wrapped by Meta for this one band. Only the band can open it.
    public let wrappedKey: Data?

    public init(version: UInt64, firmware: Data, models: Data?, keyID: UInt64, wrappedKey: Data?) {
        self.version = version
        self.firmware = firmware
        self.models = models
        self.keyID = keyID
        self.wrappedKey = wrappedKey
    }
}

/// How much charge an update needs. The band only checks for itself when an update starts.
public enum FirmwarePower {
    /// Off its charger, the band needs this much to start.
    public static let toStart = 50
    /// And still this much when it is told to install.
    public static let toInstall = 30

    public static func allows(level: Int?, charging: Bool?, atLeast minimum: Int) -> Bool {
        charging == true || (level ?? 0) >= minimum
    }
}

public enum FirmwareFailure: Error, Sendable, Equatable {
    /// The band takes no update now. 3 is power, 4 is trial firmware.
    case unavailable(reason: UInt64)
    /// The band lacks the package's key, and Meta gave none.
    case noKey
    case keyRefused(code: UInt64?)
    case startRefused(code: UInt64?)
    case transferFailed
    /// The band checked an item and turned it down.
    case notVerified(code: UInt64?)
    case installRefused(code: UInt64)
    case lowBattery
    case noAnswer
    /// The band still holds an earlier update that it doesn't let go of.
    case stuck
    case unreadable
}

public enum FirmwareOutcome: Sendable, Equatable {
    /// The band was told to install and restarts. Only its version afterwards proves the update.
    case installing
    /// Everything was sent and checked, then discarded. Nothing was installed.
    case rehearsed
    case cancelled
    case alreadyInstalled
    case failed(FirmwareFailure)
}

public struct FirmwareItem: Sendable, Equatable {
    public enum Kind: Sendable { case firmware, models }
    public enum Stage: Sendable { case waiting, sending, checking, done }
    public let kind: Kind
    public let size: Int
    /// Bytes the band has acknowledged.
    public let sent: Int
    public let stage: Stage

    public init(kind: Kind, size: Int, sent: Int, stage: Stage) {
        self.kind = kind
        self.size = size
        self.sent = sent
        self.stage = stage
    }
}

public struct FirmwareProgress: Sendable, Equatable {
    public let items: [FirmwareItem]
    /// Stopping now leaves the band as it is. False from the moment it is told to install.
    public let cancellable: Bool
    /// Nil while the update runs.
    public let outcome: FirmwareOutcome?

    public init(items: [FirmwareItem], cancellable: Bool, outcome: FirmwareOutcome? = nil) {
        self.items = items
        self.cancellable = cancellable
        self.outcome = outcome
    }
}

/// The band's answer to an update-status request (`DeviceInfoResponse` in `emg_ota.proto`).
struct FirmwareStatus {
    enum State: UInt64 { case unavailable, idle, inProgress, ready }
    let state: State?
    let reason: UInt64
    let keyID: UInt64
    /// The firmware the band runs, and the one it holds. They are the same when nothing is staged.
    let active: UInt64?
    let latest: UInt64?

    init(_ info: ProtoFields) {
        var versions: [UInt64: UInt64] = [:]
        for item in info.repeated(5) {
            guard let item = try? ProtoFields(item), let kind = try? item.integer(1),
                  let version = try? item.integer(2) else { continue }
            versions[kind] = version
        }
        state = State(rawValue: (try? info.integer(4)) ?? 0)
        reason = (try? info.integer(7)) ?? 0
        keyID = (try? info.integer(6)) ?? 0
        active = versions[0]
        latest = versions[1]
    }

    var clean: Bool { state == .idle && (latest == nil || latest == active) }
}

/// One run of an update. It hands out `RpcRequest` bodies and reads the matching responses.
/// The session frames, encrypts and routes them. The order is: status, the key if the band lacks
/// it, then start, transfer and verify for each item, and last commit. All of it happens in one
/// connection, because the band refuses to install what an earlier connection sent.
struct FirmwareJob {
    enum Mode { case update, rehearse, cancel }

    /// Bytes per chunk, and at most this many chunks in flight. Links dropped with 17 in flight.
    static let chunkSize = 950
    static let maxWindow = 8
    /// Seconds after which a chunk counts as lost, once the band answered one sent after it.
    static let replyTime = 5.0
    static let chunkRetries = 4
    /// The link delivers everything in order, so silence means the band is busy, and more chunks
    /// only add to its work. A real one took 3 seconds per chunk for a while. After this long
    /// without any answer the oldest chunk goes out again, and after `chunkRetries` of those it's over.
    static let quietTime = 15.0
    /// Seconds for a whole step, such as checking an item.
    static let stepTime = 30.0
    /// Meta's app leaves out a models bundle smaller than this.
    static let smallestModels = 10 * 1024

    private enum Step: Equatable {
        case firstStatus, resetEarlier, statusAfterReset, installKey, statusAfterKey
        case start, transferInfo, verify, commit
        case discard, lastStatus
        /// The abort after a failure.
        case rescue
    }
    private struct Item {
        let kind: FirmwareItem.Kind
        let data: Data
        let md5: Data
        var number: UInt64 { kind == .firmware ? 0 : 2 }
    }
    private struct Chunk {
        /// One per try. A slow band may still answer an earlier one.
        var ids: [UInt64]
        var sentAt: Double
    }
    private struct Transfer {
        let id: UInt64
        var next = 0
        var window = 0
        var pending: [Int: Chunk] = [:]
        /// When the band last answered a chunk, and the newest request it answered.
        var heardAt: Double
        var heard: UInt64 = 0
        /// Chunks sent again since then only to get an answer.
        var nudges = 0
    }

    let mode: Mode
    private let plan: FirmwarePlan?
    private let items: [Item]
    private var current = 0
    private var waiting: (id: UInt64, deadline: Double, step: Step)?
    private var transfer: Transfer?
    private var transferIDs: UInt64 = 0
    /// The band was told to start receiving, so there is something to discard after a failure.
    private var started = false
    private var failure: FirmwareFailure?
    private(set) var outcome: FirmwareOutcome?

    init(plan: FirmwarePlan, rehearse: Bool) {
        self.plan = plan
        mode = rehearse ? .rehearse : .update
        var items = [Item(kind: .firmware, data: plan.firmware, md5: plan.firmware.md5)]
        if let models = plan.models, models.count > Self.smallestModels {
            items.append(Item(kind: .models, data: models, md5: models.md5))
        }
        self.items = items
    }

    /// Drops whatever update the band holds.
    static func cancelling() -> FirmwareJob { FirmwareJob() }
    private init() {
        plan = nil
        mode = .cancel
        items = []
    }

    /// False from the moment commit is sent.
    var cancellable: Bool { outcome != .installing && waiting?.step != .commit }

    var progress: FirmwareProgress {
        FirmwareProgress(items: items.enumerated().map { index, item in
            let size = item.data.count
            if index < current { return FirmwareItem(kind: item.kind, size: size, sent: size, stage: .done) }
            guard index == current else { return FirmwareItem(kind: item.kind, size: size, sent: 0, stage: .waiting) }
            if let transfer {
                return FirmwareItem(kind: item.kind, size: size, sent: acknowledged(transfer), stage: .sending)
            }
            let checking = waiting?.step == .verify
            return FirmwareItem(kind: item.kind, size: size, sent: checking ? size : 0, stage: checking ? .checking : .waiting)
        }, cancellable: cancellable, outcome: outcome)
    }

    private func acknowledged(_ transfer: Transfer) -> Int {
        transfer.pending.keys.reduce(transfer.next) { $0 - min(Self.chunkSize, items[current].data.count - $1) }
    }

    func owns(_ id: UInt64) -> Bool {
        waiting?.id == id || transfer?.pending.values.contains { $0.ids.contains(id) } == true
    }

    // MARK: requests

    mutating func begin(ids: inout UInt64, at time: Double) -> [Data] {
        [ask(mode == .cancel ? .discard : .firstStatus, ids: &ids, at: time)]
    }

    private mutating func ask(_ step: Step, ids: inout UInt64, at time: Double) -> Data {
        let request: Data
        switch step {
        case .firstStatus, .statusAfterReset, .statusAfterKey, .lastStatus:
            request = BandWire.field(1, Data())
        case .resetEarlier, .discard, .rescue:
            request = BandWire.field(5, Data())
        case .installKey:
            request = BandWire.field(6, BandWire.field(1, plan?.keyID ?? 0) + BandWire.field(2, 0)
                                     + BandWire.field(3, plan?.wrappedKey ?? Data()))
        case .start:
            started = true
            request = BandWire.field(2, BandWire.field(1, itemInfo) + BandWire.field(2, UInt64(items[current].data.count))
                                     + BandWire.field(3, 0) + BandWire.field(4, 0))
        case .verify:
            request = BandWire.field(3, BandWire.field(1, itemInfo))
        case .commit:
            request = BandWire.field(4, BandWire.field(1, 0))
        case .transferInfo:
            // A bulk transfer is its own service, beside the update requests.
            transferIDs += 1
            transfer = Transfer(id: transferIDs, heardAt: time)
            ids += 1
            waiting = (ids, time + Self.stepTime, step)
            let item = items[current]
            return BandWire.field(1, ids) + BandWire.field(9, BandWire.field(1,
                BandWire.field(1, item.md5) + BandWire.field(2, UInt64(item.data.count))
                + BandWire.field(3, 1) + BandWire.field(4, transferIDs)))
        }
        ids += 1
        waiting = (ids, time + Self.stepTime, step)
        return BandWire.field(1, ids) + BandWire.field(7, request)
    }

    private var itemInfo: Data { BandWire.field(1, items[current].number) + BandWire.field(2, plan?.version ?? 0) }

    private func chunk(at offset: Int, of transfer: Transfer, ids: inout UInt64) -> Data {
        let data = items[current].data
        let from = data.startIndex + offset
        let bytes = Data(data[from..<min(from + Self.chunkSize, data.endIndex)])
        ids += 1
        return BandWire.field(1, ids) + BandWire.field(9, BandWire.field(2,
            BandWire.field(1, transfer.id) + BandWire.field(2, UInt64(offset)) + BandWire.field(3, bytes)))
    }

    /// Sends new chunks while the window has room.
    private mutating func fill(ids: inout UInt64, at time: Double) -> [Data] {
        guard var transfer else { return [] }
        let size = items[current].data.count
        var out: [Data] = []
        while transfer.pending.count < transfer.window, transfer.next < size {
            out.append(chunk(at: transfer.next, of: transfer, ids: &ids))
            transfer.pending[transfer.next] = Chunk(ids: [ids], sentAt: time)
            transfer.next = min(transfer.next + Self.chunkSize, size)
        }
        self.transfer = transfer
        return out
    }

    // MARK: answers

    /// The response to one of the job's requests. `powered` says whether the band has the charge
    /// to go through with an install.
    mutating func receive(_ fields: ProtoFields, powered: Bool, ids: inout UInt64, at time: Double) -> [Data] {
        guard outcome == nil, let id = try? fields.integer(1), owns(id) else { return [] }
        guard let step = waiting?.step, waiting?.id == id else {
            return receiveChunk(id, fields, ids: &ids, at: time)
        }
        waiting = nil
        if step == .transferInfo { return receiveTransferInfo(fields, ids: &ids, at: time) }
        guard let response = fields.message(8) else {
            // A commit without a readable answer may still have worked. The version afterwards tells.
            if step == .commit { return finish(.installing) }
            return fail(.unreadable, ids: &ids, at: time)
        }
        let general = Self.result(response.message(1))
        switch step {
        case .firstStatus, .statusAfterReset, .statusAfterKey, .lastStatus:
            guard let info = response.message(2) else { return fail(.unreadable, ids: &ids, at: time) }
            return receiveStatus(FirmwareStatus(info), step, powered: powered, ids: &ids, at: time)
        case .resetEarlier:
            return [ask(.statusAfterReset, ids: &ids, at: time)]
        case .installKey:
            guard general == 0 else { return fail(.keyRefused(code: general), ids: &ids, at: time) }
            return [ask(.statusAfterKey, ids: &ids, at: time)]
        case .start:
            guard general == 0 else { return fail(.startRefused(code: general), ids: &ids, at: time) }
            return [ask(.transferInfo, ids: &ids, at: time)]
        case .verify:
            let code = Self.result(response.message(3)) ?? general
            guard code == 0 else { return fail(.notVerified(code: code), ids: &ids, at: time) }
            current += 1
            return next(powered: powered, ids: &ids, at: time)
        case .commit:
            let code = Self.result(response.message(4)) ?? general
            // Told to install and refused: the band keeps its firmware, and nothing more is sent.
            if let code, code != 0 { return finish(.failed(.installRefused(code: code))) }
            return finish(.installing)
        case .discard:
            return [ask(.lastStatus, ids: &ids, at: time)]
        case .rescue:
            return finish(.failed(failure ?? .unreadable))
        case .transferInfo:
            return []
        }
    }

    /// `Result.resultCode` inside a reply. 0 is OK, and an OK result can arrive empty.
    private static func result(_ reply: ProtoFields?) -> UInt64? {
        guard let result = reply?.message(1) else { return nil }
        return try? result.integer(1)
    }

    private mutating func receiveStatus(_ status: FirmwareStatus, _ step: Step, powered: Bool,
                                        ids: inout UInt64, at time: Double) -> [Data] {
        if step == .lastStatus {
            guard status.clean else { return finish(.failed(.stuck)) }
            return finish(mode == .rehearse ? .rehearsed : .cancelled)
        }
        guard let plan else { return finish(.failed(.unreadable)) }
        if step == .statusAfterKey, status.keyID != plan.keyID { return fail(.keyRefused(code: nil), ids: &ids, at: time) }
        if status.active == plan.version { return finish(.alreadyInstalled) }
        switch status.state {
        case .idle: break
        case .unavailable: return fail(.unavailable(reason: status.reason), ids: &ids, at: time)
        case .inProgress, .ready:
            // Left over from an earlier try. The band can't install it any more, so it goes first.
            guard step == .firstStatus else { return fail(.stuck, ids: &ids, at: time) }
            return [ask(.resetEarlier, ids: &ids, at: time)]
        case nil: return fail(.unreadable, ids: &ids, at: time)
        }
        if status.keyID != plan.keyID {
            guard let key = plan.wrappedKey, !key.isEmpty else { return fail(.noKey, ids: &ids, at: time) }
            return [ask(.installKey, ids: &ids, at: time)]
        }
        return next(powered: powered, ids: &ids, at: time)
    }

    private mutating func next(powered: Bool, ids: inout UInt64, at time: Double) -> [Data] {
        if current < items.count { return [ask(.start, ids: &ids, at: time)] }
        if mode == .rehearse { return [ask(.discard, ids: &ids, at: time)] }
        guard powered else { return fail(.lowBattery, ids: &ids, at: time) }
        return [ask(.commit, ids: &ids, at: time)]
    }

    private mutating func receiveTransferInfo(_ fields: ProtoFields, ids: inout UInt64, at time: Double) -> [Data] {
        guard var transfer, let info = fields.message(10)?.message(1), let state = try? info.integer(1),
              let memory = try? info.integer(2), let offset = try? info.integer(3) else {
            return fail(.transferFailed, ids: &ids, at: time)
        }
        let size = items[current].data.count
        switch state {
        case 1...3 where state == 3 || offset == UInt64(size):
            // The band already has all of it.
            self.transfer = nil
            return [ask(.verify, ids: &ids, at: time)]
        case 1, 2:
            guard memory >= Self.chunkSize, offset < UInt64(size) else { return fail(.transferFailed, ids: &ids, at: time) }
            transfer.window = min(Int(clamping: memory) / Self.chunkSize, Self.maxWindow)
            transfer.next = Int(offset)
            transfer.heardAt = time
            self.transfer = transfer
            return fill(ids: &ids, at: time)
        default:
            return fail(.transferFailed, ids: &ids, at: time)
        }
    }

    private mutating func receiveChunk(_ id: UInt64, _ fields: ProtoFields, ids: inout UInt64, at time: Double) -> [Data] {
        guard let offset = transfer?.pending.first(where: { $0.value.ids.contains(id) })?.key else { return [] }
        // Field 2 acknowledges the chunk. Field 3 turns it down.
        guard let response = fields.message(10), !response.contains(3), response.contains(2) else {
            return fail(.transferFailed, ids: &ids, at: time)
        }
        transfer?.pending[offset] = nil
        transfer?.heardAt = time
        if let heard = transfer?.heard, id > heard { transfer?.heard = id }
        transfer?.nudges = 0
        if let transfer, transfer.pending.isEmpty, transfer.next >= items[current].data.count {
            self.transfer = nil
            return [ask(.verify, ids: &ids, at: time)]
        }
        return fill(ids: &ids, at: time)
    }

    // MARK: time and failure

    /// Sends late chunks again, and gives up on a band that has gone silent.
    mutating func tick(ids: inout UInt64, at time: Double) -> [Data] {
        guard outcome == nil else { return [] }
        if let waiting, time >= waiting.deadline {
            self.waiting = nil
            switch waiting.step {
            // The band may be restarting already.
            case .commit: return finish(.installing)
            case .rescue: return finish(.failed(failure ?? .noAnswer))
            default: return fail(.noAnswer, ids: &ids, at: time)
            }
        }
        guard let transfer, waiting == nil, !transfer.pending.isEmpty else { return [] }
        let pending = transfer.pending.sorted { $0.key < $1.key }
        // Answers come in order: a later one means the band never got these.
        var again = pending.filter { ($0.value.ids.last ?? 0) < transfer.heard && time - $0.value.sentAt >= Self.replyTime }
        guard again.allSatisfy({ $0.value.ids.count <= Self.chunkRetries }) else { return fail(.noAnswer, ids: &ids, at: time) }
        if again.isEmpty, time - transfer.heardAt >= Self.quietTime * Double(transfer.nudges + 1) {
            guard transfer.nudges < Self.chunkRetries else { return fail(.noAnswer, ids: &ids, at: time) }
            self.transfer?.nudges += 1
            again = [pending[0]]
        }
        return again.map { offset, late in
            let data = chunk(at: offset, of: transfer, ids: &ids)
            self.transfer?.pending[offset] = Chunk(ids: late.ids + [ids], sentAt: time)
            return data
        }
    }

    /// The band closed the service. After commit that can be the restart itself.
    mutating func rejected() { _ = finish(waiting?.step == .commit ? .installing : .failed(.unreadable)) }

    /// Ends the run, and first drops what the band received. Never called after commit.
    private mutating func fail(_ why: FirmwareFailure, ids: inout UInt64, at time: Double) -> [Data] {
        transfer = nil
        guard started else { return finish(.failed(why)) }
        failure = why
        return [ask(.rescue, ids: &ids, at: time)]
    }

    private mutating func finish(_ result: FirmwareOutcome) -> [Data] {
        transfer = nil
        waiting = nil
        outcome = result
        return []
    }
}

private extension ProtoFields {
    func message(_ field: Int) -> ProtoFields? { (try? bytes(field)).flatMap { try? ProtoFields($0) } }
}
