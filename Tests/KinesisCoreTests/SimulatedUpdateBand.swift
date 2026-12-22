import CryptoKit
import Foundation
import Testing
@testable import KinesisCore

/// A band that answers the update service, behind the real encrypted link. It keeps the rules the
/// real one is known for: it wants a key, checks what it received, refuses older firmware, and
/// installs only what arrived in the same connection. Its messages follow band-core's `ota.proto`.
struct SimulatedUpdateBand {
    enum Fault: Equatable {
        case startCode(UInt64), verifyCode(UInt64), keyCode(UInt64), commitCode(UInt64)
        case unavailable(reason: UInt64)
        /// Answers nothing more once it has this many bytes.
        case silent(after: Int)
        /// Loses the first try of the chunk at this offset.
        case drops(offset: Int)
        case refusesChunks, closesService, ignoresCommit, keepsWhatItHas
        /// Flips a byte on its way into memory.
        case corrupts
    }

    var peer: EnrolledPeer
    let newerFirmware: Bool
    var fault: Fault?
    var active: UInt64 = 1_003_366_292
    var staged: UInt64?
    /// 1 idle, 2 in progress, 3 ready.
    var state: UInt64 = 1
    var keyID: UInt64 = 7
    /// The wrapped key only this band can open.
    var ownKey = Data("wrapped for this band".utf8)

    private(set) var received: [UInt64: Data] = [:]
    /// Every request in order, for tests that check what was and wasn't sent.
    private(set) var log: [String] = []
    private(set) var installed = false
    private(set) var largestWindow = 0
    private(set) var events: [BandEvent] = []
    /// The gyro and orientation flags the app last asked for.
    private(set) var motion: [UInt64] = [1, 1]
    private var item: UInt64 = 0
    private var version: UInt64 = 0
    private var transfer: (id: UInt64, size: Int, md5: Data) = (0, 0, Data())
    private var memory = Data()
    private var dropped = false
    /// Chunks that arrived although the band had them already.
    private(set) var repeats = 0
    private var offsets: Set<Int> = []

    init(newerFirmware: Bool = false) throws {
        self.newerFirmware = newerFirmware
        peer = try EnrolledPeer(newerFirmware: newerFirmware)
        _ = try peer.send(try peer.result(0x03001000))
        _ = try peer.send(try peer.proof())
        _ = try peer.send(try frame(0x8001, 0x02001000, BandWire.field(1, 1) + BandWire.field(2, Data(repeating: 1, count: 16))))
        let info = BandWire.field(2, Data("1182cad10349+".utf8)) + BandWire.field(3, Data("1003366292".utf8))
            + BandWire.field(4, Data("ceres".utf8)) + BandWire.field(6, Data("SIMULATED0001".utf8))
        _ = try hear(try frame(3, 0x02000315, BandWire.field(1, 1) + BandWire.field(2, 1) + BandWire.field(4, info)), at: 100)
        _ = try hear(try frame(5, 0x02000315, BandWire.field(1, 3) + BandWire.field(2, 1)
            + BandWire.field(5, BandWire.field(3, 1) + BandWire.field(6, 1) + BandWire.field(8, 1))), at: 100)
        // The hand it is set to, which the app asks for on the same channel as updates.
        _ = try hear(try frame(6, 0x02000315, BandWire.field(1, 1) + BandWire.field(2, 1) + BandWire.field(6, BandWire.field(10, 0))), at: 100)
        #expect(peer.session.streamsEnabled)
    }

    /// Newer firmware tags its channels, and the session has to see through that.
    private func frame(_ channel: UInt16, _ kind: UInt32, _ payload: Data = Data()) throws -> Data {
        try BandWire.frame(channel: newerFirmware ? channel | 0x1c00 : channel, words: [kind], payload: payload)
    }

    /// The app hears one frame from the band. Returns what it says back.
    private mutating func hear(_ frame: Data, at time: Double) throws -> [DataXFrame] {
        let result = try peer.session.feed(peer.sender.encrypt(frame), at: time)
        events += result.events
        return try peer.requests(result.outgoing)
    }

    mutating func battery(_ level: UInt64, charging: Bool = false, at time: Double = 100) throws {
        let asked = try #require(try peer.requests(peer.session.queryBatteryStatus(at: time)).first)
        let id = try ProtoFields(asked.payload).integer(1)
        _ = try hear(try frame(asked.channel & 0x7fff, 0x02000315, BandWire.field(1, id) + BandWire.field(2, 1)
            + BandWire.field(3, BandWire.field(1, BandWire.field(1, level) + BandWire.field(2, charging ? 1 : 0)))), at: time)
    }

    /// Plays both sides until neither has anything left to say.
    mutating func run(_ result: (outgoing: Data, events: [BandEvent]), at time: Double = 100, steps: Int = .max) throws {
        events += result.events
        var waiting = try peer.requests(result.outgoing)
        var step = 0
        while !waiting.isEmpty, step < steps {
            step += 1
            largestWindow = max(largestWindow, waiting.count)
            for reply in try answer(waiting.removeFirst()) { waiting += try hear(reply, at: time) }
        }
    }

    /// A busy band: it takes one message every `pace` seconds, while the app's clock runs on.
    mutating func crawl(_ result: (outgoing: Data, events: [BandEvent]), pace: Double, from start: Double, to end: Double) throws {
        events += result.events
        var waiting = try peer.requests(result.outgoing)
        var free = start + pace
        for time in stride(from: start, through: end, by: 1) where outcome == nil {
            if time >= free, !waiting.isEmpty {
                for reply in try answer(waiting.removeFirst()) { waiting += try hear(reply, at: time) }
                free = time + pace
            }
            let late = try peer.session.flushFirmware(at: time)
            events += late.events
            waiting += try peer.requests(late.outgoing)
        }
    }

    mutating func update(_ plan: FirmwarePlan, rehearse: Bool = false, steps: Int = .max) throws {
        try run(peer.session.startFirmwareUpdate(plan, rehearse: rehearse, at: 100), steps: steps)
    }

    /// Lets time pass for the app, in the steps the app's own clock takes.
    mutating func wait(from start: Double, to end: Double) throws {
        for time in stride(from: start, through: end, by: 1) { try run(peer.session.flushFirmware(at: time), at: time) }
    }

    var progress: [FirmwareProgress] {
        events.compactMap { if case .firmwareUpdate(let progress) = $0.payload { progress } else { nil } }
    }
    var outcome: FirmwareOutcome? { progress.last?.outcome }

    // MARK: the band's side

    private mutating func answer(_ request: DataXFrame) throws -> [Data] {
        let fields = try ProtoFields(request.payload)
        let id = BandWire.field(1, try fields.integer(1)) + BandWire.field(2, 1)
        if request.channel == 0x8005 {
            guard let control = try? ProtoFields(fields.bytes(4)), control.contains(3) else { return [] }
            motion = [try control.integer(6), try control.integer(8)]
            return [try frame(5, 0x02000315, id + BandWire.field(5, BandWire.field(3, 1)
                + BandWire.field(6, motion[0]) + BandWire.field(8, motion[1])))]
        }
        guard request.channel == 0x8006 else { return [] }
        if fault == .closesService { return [try frame(6, 0x0300c001)] }
        if case .silent(let bytes) = fault, memory.count >= bytes { return [] }
        if let bulk = try? ProtoFields(fields.bytes(9)) {
            return try receive(bulk).map { [try frame(6, 0x02000315, id + BandWire.field(10, $0))] } ?? []
        }
        guard let update = try? ProtoFields(fields.bytes(7)) else { return [] }
        return try handle(update).map { [try frame(6, 0x02000315, id + BandWire.field(8, $0))] } ?? []
    }

    private func result(_ code: UInt64) -> Data { BandWire.field(1, code == 0 ? Data() : BandWire.field(1, code)) }

    private mutating func handle(_ update: ProtoFields) throws -> Data? {
        if update.contains(1) {
            log.append("status")
            func version(_ kind: UInt64, _ value: UInt64) -> Data { BandWire.field(5, BandWire.field(1, kind) + BandWire.field(2, value)) }
            var info = BandWire.field(4, state) + BandWire.field(6, keyID) + version(0, active) + version(1, staged ?? active)
            if case .unavailable(let reason) = fault { info = BandWire.field(4, 0) + BandWire.field(6, keyID) + BandWire.field(7, reason) }
            return BandWire.field(2, info)
        }
        if update.contains(6) {
            log.append("key")
            let key = try ProtoFields(update.bytes(6))
            if case .keyCode(let code) = fault { return BandWire.field(1, result(code)) }
            guard try key.bytes(3) == ownKey else { return BandWire.field(1, result(208)) }
            keyID = try key.integer(1)
            return BandWire.field(1, result(0))
        }
        if update.contains(2) {
            let start = try ProtoFields(update.bytes(2)), info = try ProtoFields(start.bytes(1))
            item = try info.integer(1)
            version = try info.integer(2)
            log.append("start \(item)")
            if case .startCode(let code) = fault { return BandWire.field(1, result(code)) }
            guard version > active else { return BandWire.field(1, result(202)) }
            state = 2
            return BandWire.field(1, result(0))
        }
        if update.contains(3) {
            log.append("verify \(item)")
            if case .verifyCode(let code) = fault { return BandWire.field(3, result(code)) }
            guard Data(Insecure.MD5.hash(data: memory)) == transfer.md5 else { return BandWire.field(3, result(300)) }
            received[item] = memory
            staged = version
            state = 3
            return BandWire.field(3, result(0))
        }
        if update.contains(4) {
            log.append("commit")
            if fault == .ignoresCommit { return nil }
            if case .commitCode(let code) = fault { return BandWire.field(4, result(code)) }
            installed = state == 3
            return BandWire.field(4, result(installed ? 0 : 205))
        }
        log.append("abort")
        if fault != .keepsWhatItHas { (state, staged, received, memory) = (1, nil, [:], Data()) }
        return BandWire.field(1, result(0))
    }

    private mutating func receive(_ bulk: ProtoFields) throws -> Data? {
        if bulk.contains(1) {
            log.append("transfer \(item)")
            let info = try ProtoFields(bulk.bytes(1))
            transfer = (try info.integer(4), Int(try info.integer(2)), try info.bytes(1))
            memory = Data()
            offsets = []
            return BandWire.field(1, BandWire.field(1, 1) + BandWire.field(2, 16_000) + BandWire.field(3, 0))
        }
        let chunk = try ProtoFields(bulk.bytes(2))
        #expect(try chunk.integer(1) == transfer.id)
        if fault == .refusesChunks { return BandWire.field(3, BandWire.field(2, 1)) }
        let offset = Int(try chunk.integer(2))
        if fault == .drops(offset: offset), !dropped { dropped = true; return nil }
        if !offsets.insert(offset).inserted { repeats += 1 }
        var bytes = try chunk.bytes(3)
        if fault == .corrupts, offset == 0 { bytes[bytes.startIndex] ^= 1 }
        // A chunk that was lost arrives after the ones behind it.
        if memory.count < offset + bytes.count { memory.append(Data(count: offset + bytes.count - memory.count)) }
        memory.replaceSubrange(offset..<offset + bytes.count, with: bytes)
        return BandWire.field(2, BandWire.field(1, transfer.id) + BandWire.field(2, UInt64(offset)))
    }
}
