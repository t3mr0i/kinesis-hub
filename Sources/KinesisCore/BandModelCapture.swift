import Foundation
import os

private let log = Logger(subsystem: "local.kinesis-hub", category: "model")

/// Original inference payload plus its schema fields. Output indices are not character labels.
public struct BandInferenceSample: Sendable {
    public let sequence: UInt64
    public let timestampUs: UInt64
    public let pipeline: UInt64
    public let latencyUs: UInt64?
    public let values: [Float]
    public let payload: Data

    public init(payload: Data) throws {
        let fields = try ProtoFields(payload)
        sequence = try fields.requiredInteger(1)
        timestampUs = try fields.requiredInteger(2)
        pipeline = try fields.requiredInteger(10)
        guard sequence <= UInt32.max, pipeline <= UInt32.max else { throw BandProtocolError("Invalid inference sample identifier") }
        latencyUs = fields.contains(7) ? try fields.integer(7) : nil
        let bytes = try fields.bytes(3)
        guard !bytes.isEmpty, bytes.count % 4 == 0, bytes.count <= 4096 else {
            throw BandProtocolError("Invalid inference sample dimensions")
        }
        values = bytes.withUnsafeBytes { raw in
            stride(from: 0, to: bytes.count, by: 4).map {
                Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: $0, as: UInt32.self)))
            }
        }
        guard values.allSatisfy(\.isFinite) else { throw BandProtocolError("Nonfinite inference sample") }
        self.payload = payload
    }

    public var isTextDistribution: Bool {
        pipeline == 3 && values.count == 100 && values.allSatisfy { $0 <= 0.000001 }
            && abs(values.reduce(0.0) { $0 + exp(Double($1)) } - 1) < 0.0001
    }
}

public struct BandModelCaptureStatus: Equatable, Sendable {
    public enum Phase: Sendable { case idle, preparing, ready, restoring, finished }
    public let phase: Phase
    public let message: String
    public let problem: String?
    public let restorationVerified: Bool
    public init(phase: Phase, message: String, problem: String? = nil, restorationVerified: Bool = false) {
        self.phase = phase; self.message = message; self.problem = problem; self.restorationVerified = restorationVerified
    }
    public var active: Bool { phase == .preparing || phase == .ready || phase == .restoring }
    public static let idle = Self(phase: .idle, message: "", problem: nil, restorationVerified: false)
}

/// One of the two settings the built-in model needs. Their numeric ids differ between firmwares
/// (27/28 on the firmware kinesis was written against, 28/29 on newer bands), so they are found
/// by name at runtime and nothing is ever written to a setting not identified by its name.
enum BandModelSetting: Equatable {
    /// `data-collection`, a boolean.
    case collection
    /// `data-collection-model`, an enum.
    case model

    var settingName: String {
        switch self { case .collection: "data-collection"; case .model: "data-collection-model" }
    }
    /// Fallback value fields, used only until the band's own response reveals the real ones (they
    /// differ between firmwares). Write (7 boolean, 10 enum) and read (8, 11).
    var writeField: Int { switch self { case .collection: 7; case .model: 10 } }
    var readField: Int { switch self { case .collection: 8; case .model: 11 } }
}

/// Matched RPCs and independent readbacks for one temporary built-in-model recording.
/// It owns no transport: BandSession sends these requests on its existing connection.
final class BandModelCapture {
    enum Operation: Equatable {
        /// `snapshot` reads a setting's value before the recording changes it.
        /// `count` reads how many settings the band has; `lookup` asks one setting its name.
        case streams(Bool), count, lookup, snapshot(BandModelSetting), write(BandModelSetting, UInt64), read(BandModelSetting, UInt64), config
    }
    struct Request {
        let id: UInt64
        let operation: Operation
        /// Nothing on the band changes with these, so a missing answer only skips them: some
        /// settings never answer a lookup, and the configuration is only kept with a recording.
        var optional: Bool { operation == .lookup || operation == .config }
        /// The band setting id the request targets (lookup candidate, or the resolved id).
        let setting: UInt64
        /// The value's write field, once the band's response has revealed it (nil → fallback).
        let writeValueField: Int?
        let deadline: Double
        var channel: UInt16 {
            switch operation { case .streams: 0x8005; case .config: 0x8007; default: 0x8001 }
        }
        func payload(streams: Data) -> Data {
            let arm: Int
            let body: Data
            switch operation {
            case .streams: arm = 4; body = streams
            case .config: arm = 5; body = Data()
            case .count: arm = 14; body = BandWire.field(1, BandWire.field(1, 2))
            case .lookup: arm = 14; body = BandWire.field(2, BandWire.field(1, 2) + BandWire.field(2, setting))
            case .write(let s, let value):
                arm = 14
                body = BandWire.field(3, BandWire.field(1, setting) + BandWire.field(2, 1) + BandWire.field(writeValueField ?? s.writeField, BandWire.field(1, value)))
            case .read, .snapshot: arm = 14; body = BandWire.field(3, BandWire.field(1, setting) + BandWire.field(2, 0))
            }
            return BandWire.field(1, id) + BandWire.field(arm, body)
        }
    }
    private(set) var status = BandModelCaptureStatus.idle
    private(set) var streamWanted = false
    private(set) var streamTouched = false
    private(set) var pending: Request?
    private var operations: [Operation] = []
    private var nextID: UInt64 = 0x10000000
    private var mutated = false
    private var restoreErrors: [String] = []
    private var problem: String?
    private var samples = 0
    private var lastSample = 0.0
    private var deadline = Double.infinity
    private var events: [BandEvent] = []
    private var checkingRecoverySchema = false
    /// Settings still to ask by name, and the ids found once named (nil until found).
    private var candidates: [UInt64] = []
    private var collectionID: UInt64?
    private var modelID: UInt64?
    /// The band's own values before this recording: data collection and its model.
    private var originalCollection: UInt64?
    private var originalModel: UInt64?
    /// Each setting's read value field as revealed by the band (its write field is one lower).
    private var valueFields: [BandModelSetting: Int] = [:]
    /// One retry for a restore step whose answer went missing.
    private var retriedRestore = false

    /// Ids tried first when enumerating the settings table: the two known layouts across firmwares,
    /// so a current band is named in a couple of lookups before the full sweep.
    private static let priorityCandidates: [UInt64] = [28, 29, 27, 26]

    /// What a restore writes back: the band's own values, unless they look like an unfinished
    /// recording (collection on, or the handwriting model), then the known normal ones.
    private var normalCollection: UInt64 { originalCollection.flatMap { $0 == 0 ? $0 : nil } ?? 0 }
    private var normalModel: UInt64 { originalModel.flatMap { $0 == 5 ? nil : $0 } ?? 2 }

    func start(at time: Double) throws {
        guard !status.active else { throw BandProtocolError("A band model recording is already running") }
        problem = nil; restoreErrors = []; mutated = false; samples = 0; lastSample = time
        pending = nil; originalCollection = nil; originalModel = nil; retriedRestore = false
        collectionID = nil; modelID = nil; candidates = []; checkingRecoverySchema = false; valueFields = [:]
        operations = [.streams(true), .count, .lookup, .snapshot(.collection), .snapshot(.model),
                      .write(.collection, 1), .write(.model, 5),
                      .read(.collection, 1), .read(.model, 5), .config]
        deadline = time + 60
        publish(.preparing, "checking the band model…", at: time)
    }

    func recoverNormalMode(at time: Double) throws {
        guard !status.active else { throw BandProtocolError("A band model operation is already running") }
        problem = nil; restoreErrors = []; pending = nil; originalCollection = nil; originalModel = nil
        retriedRestore = false; collectionID = nil; modelID = nil; candidates = []; valueFields = [:]
        mutated = true
        checkingRecoverySchema = true
        // Snapshots first, so each setting's value field is known before anything is written.
        operations = [.count, .lookup, .snapshot(.model), .snapshot(.collection),
                      .write(.model, 2), .write(.collection, 0),
                      .read(.model, 2), .read(.collection, 0), .config, .streams(false)]
        deadline = time + 60
        publish(.restoring, "recovering the band’s normal mode…", at: time)
    }

    func restore(at time: Double) {
        guard status.active, status.phase != .restoring else { return }
        pending = nil
        let canWrite = mutated && collectionID != nil && modelID != nil
        operations = (canWrite ? [.write(.model, normalModel), .write(.collection, normalCollection),
                                  .read(.model, normalModel), .read(.collection, normalCollection), .config] : [])
                     + [.streams(false)]
        deadline = time + 35
        publish(.restoring, "restoring the band’s normal mode…", at: time)
    }

    func next(at time: Double) -> Request? {
        guard status.active else { return nil }
        if time >= deadline {
            // The whole operation ran out of time: never a retry, and never verified.
            fail("the band model operation timed out", at: time, retry: false)
            if status.phase == .restoring, time >= deadline {
                operations = []; pending = nil; complete(at: time); return nil
            }
        }
        if let pending, time >= pending.deadline {
            log.error("Band model request unanswered: \(String(describing: pending.operation), privacy: .public), setting \(pending.setting, privacy: .public)")
            if pending.optional {
                self.pending = nil
            } else {
                fail("the band did not answer a model request", at: time)
            }
        }
        guard pending == nil, status.active else { return nil }
        while let operation = operations.first {
            if operation == .lookup {
                if collectionID != nil, modelID != nil {
                    operations.removeFirst(); checkingRecoverySchema = false; continue
                }
                guard !candidates.isEmpty else {
                    fail("the band’s model controls weren’t found", at: time, retry: false)
                    return nextAfterFailure(at: time)
                }
                let candidate = candidates.removeFirst()
                return send(.lookup, setting: candidate, deadline: time + 1.5)
            }
            operations.removeFirst()
            let settingID: UInt64
            switch operation {
            case .snapshot(let s), .write(let s, _), .read(let s, _):
                guard let id = id(of: s) else {
                    // Never write to a setting not identified by name.
                    fail("the band’s model controls weren’t found", at: time, retry: false)
                    return nextAfterFailure(at: time)
                }
                settingID = id
            default: settingID = 0
            }
            if case .streams(let wanted) = operation { streamTouched = true; streamWanted = wanted }
            if case .write = operation { mutated = true }
            return send(operation, setting: settingID, deadline: time + (operation == .config ? 2 : 5))
        }
        if status.phase == .restoring { complete(at: time) }
        else if status.phase == .preparing, samples >= 5, time - lastSample < 2 {
            deadline = time + 360
            publish(.ready, "band model ready", at: time)
        } else if status.phase == .ready, time - lastSample > 3 {
            fail("the band model stopped sending samples", at: time)
        }
        return nil
    }

    /// After a failure that switched to restoring, the restore's first request.
    private func nextAfterFailure(at time: Double) -> Request? {
        if status.active, pending == nil, !operations.isEmpty { return next(at: time) }
        if status.phase == .restoring, operations.isEmpty { complete(at: time) }
        return nil
    }

    private func send(_ operation: Operation, setting: UInt64, deadline: Double) -> Request {
        nextID += 1
        // A write puts the value in the field one below the read field the band revealed.
        var writeValueField: Int?
        if case .write(let s, _) = operation { writeValueField = valueFields[s].map { $0 - 1 } ?? s.writeField }
        let request = Request(id: nextID, operation: operation, setting: setting, writeValueField: writeValueField, deadline: deadline)
        pending = request
        return request
    }

    private func id(of setting: BandModelSetting) -> UInt64? {
        switch setting { case .collection: collectionID; case .model: modelID }
    }

    @discardableResult
    func receive(channel: UInt16, payload: Data, at time: Double) -> Bool {
        guard let pending, channel & 0x7fff == pending.channel & 0x7fff else { return false }
        do {
            let fields = try ProtoFields(payload)
            guard try fields.integer(1) == pending.id else { return false }
            let ok = ((try? fields.integer(2)) == 1) && time < pending.deadline
            if !ok { log.error("Band model request refused: \(String(describing: pending.operation), privacy: .public), setting \(pending.setting, privacy: .public)") }
            if !ok, pending.optional {
                self.pending = nil
                return true
            }
            guard ok else { throw BandProtocolError("the band rejected or timed out a model request") }
            switch pending.operation {
            case .streams(let enabled):
                let flags = try ProtoFields(fields.bytes(5))
                guard try [4, 22, 23].allSatisfy({ try flags.integer($0) == (enabled ? 1 : 0) }) else {
                    throw BandProtocolError("the band did not confirm model streams")
                }
            case .count:
                let count = try ProtoFields(ProtoFields(fields.bytes(14)).bytes(1)).integer(1)
                guard count >= 2, count <= 512 else { throw BandProtocolError("model controls are unavailable on this band") }
                var ordered = Self.priorityCandidates.filter { $0 >= 1 && $0 <= count }
                for id in 1...count where !ordered.contains(id) { ordered.append(id) }
                candidates = ordered
            case .lookup:
                let info = try ProtoFields(ProtoFields(fields.bytes(14)).bytes(2))
                if try info.integer(4) == pending.setting {
                    let name = (try? info.bytes(3)) ?? Data()
                    if name == Data(BandModelSetting.collection.settingName.utf8) { collectionID = pending.setting }
                    else if name == Data(BandModelSetting.model.settingName.utf8) { modelID = pending.setting }
                    if collectionID != nil, modelID != nil { checkingRecoverySchema = false }
                }
            case .snapshot(let s), .write(let s, _), .read(let s, _):
                let response = try ProtoFields(ProtoFields(fields.bytes(14)).bytes(3))
                let writing: Bool
                if case .write = pending.operation { writing = true } else { writing = false }
                guard try response.integer(1) == pending.setting, try response.integer(2) == (writing ? 1 : 0), try response.integer(3) == 0 else {
                    throw BandProtocolError("the band refused a model setting")
                }
                if !writing {
                    // The value sits in a type-dependent field (id/status/code are fields 1/2/3).
                    guard let found = response.valueField(excluding: [1, 2, 3]) else {
                        throw BandProtocolError("the band's model setting had no value")
                    }
                    valueFields[s] = found.field
                    let value = try ProtoFields(found.data).integer(1)
                    if case .read(_, let expected) = pending.operation {
                        guard value == expected else { throw BandProtocolError("model setting readback did not match") }
                    }
                    if case .snapshot = pending.operation {
                        switch s { case .collection: originalCollection = value; case .model: originalModel = value }
                    }
                }
            case .config:
                guard (try? ProtoFields(fields.bytes(6))) != nil else { break }
                events.append(BandEvent(.inferenceConfiguration(payload), at: time))
            }
            if pending.operation != .lookup {
                log.info("Band model request answered: \(String(describing: pending.operation), privacy: .public), setting \(pending.setting, privacy: .public)")
            }
            self.pending = nil
        } catch { fail(error.localizedDescription, at: time) }
        return true
    }

    /// The band refused to open the service a request went to: there is no answer to wait for.
    func rejected(channel: UInt16, at time: Double) -> Bool {
        guard let pending, channel & 0x7fff == pending.channel & 0x7fff else { return false }
        log.error("Band model service refused: \(String(describing: pending.operation), privacy: .public)")
        if pending.optional { self.pending = nil } else { fail("the band rejected a model request", at: time) }
        return true
    }

    func receive(_ sample: BandInferenceSample, at time: Double) {
        guard status.active, sample.pipeline == 3, status.phase != .restoring else { return }
        guard sample.isTextDistribution else { fail("the band model output has an unsupported shape", at: time); return }
        samples += 1; lastSample = time
        // A session runs as long as samples keep coming. Silence ends it within seconds.
        if status.phase == .ready { deadline = time + 360 }
    }

    func drainEvents() -> [BandEvent] { defer { events = [] }; return events }

    private func fail(_ message: String, at time: Double, retry: Bool = true) {
        let failed = pending?.operation
        pending = nil
        if retry, status.phase == .restoring, !checkingRecoverySchema, !retriedRestore,
           let failed, failed != .count, failed != .lookup {
            // One dropped packet must not leave the band in the recording's mode.
            retriedRestore = true
            operations.insert(failed, at: 0)
            return
        }
        if status.phase == .restoring {
            restoreErrors.append(message)
            // A restarted app must validate the control schema again before
            // writing values remembered from an earlier connection.
            if checkingRecoverySchema { operations = []; checkingRecoverySchema = false }
        }
        else { problem = message; restore(at: time) }
    }

    private func complete(at time: Double) {
        let verified = restoreErrors.isEmpty
        if !verified { problem = ([problem].compactMap { $0 } + restoreErrors).joined(separator: "; ") }
        log.info("Band model finished: verified \(verified, privacy: .public), \(self.samples, privacy: .public) samples, \(self.problem ?? "no problem", privacy: .public)")
        let message = verified ? (mutated ? "normal band mode restored" : "model unchanged; recording stopped") : "restoration could not be verified"
        publish(.finished, message, verified: verified, at: time)
    }

    private func publish(_ phase: BandModelCaptureStatus.Phase, _ message: String, verified: Bool = false, at time: Double) {
        status = .init(phase: phase, message: message, problem: problem, restorationVerified: verified)
        events.append(BandEvent(.modelCaptureState(status), at: time))
    }
}
