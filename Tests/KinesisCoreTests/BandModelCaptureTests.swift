import Foundation
import Testing
@testable import KinesisCore

/// A newer-firmware band: 40 settings, with the two the model needs renumbered to 28/29
/// (they were 27/28 on the firmware kinesis was first written against). The capture must find
/// them by name, so nothing here depends on those numbers except this table.
private let collectionID: UInt64 = 28
private let modelID: UInt64 = 29
private let settingCount: UInt64 = 40

private func settingName(_ id: UInt64) -> String {
    switch id {
    case collectionID: "data-collection"
    case modelID: "data-collection-model"
    default: "setting-\(id)"
    }
}

/// The read value field for a setting: boolean (8) for collection, enum (11) otherwise.
private func readField(_ id: UInt64) -> Int { id == collectionID ? 8 : 11 }

private func sample(sequence: UInt64 = 0, count: Int = 100, value: Float = -log(100)) throws -> BandInferenceSample {
    var data = Data()
    for _ in 0..<count {
        var bits = value.bitPattern.littleEndian
        withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
    }
    return try BandInferenceSample(payload: BandWire.field(1, sequence) + BandWire.field(2, 1_000_000 + sequence * 156_250)
        + BandWire.field(3, data) + BandWire.field(7, 84_000) + BandWire.field(10, 3))
}

/// Response layouts match the observed RPC/Uniband schema, including omitted zero defaults.
private func reply(_ request: BandModelCapture.Request, readback: UInt64? = nil, code: UInt64 = 0) -> Data {
    let payload: Data
    switch request.operation {
    case .streams(let enabled):
        payload = BandWire.field(5, [3, 4, 6, 22, 23].reduce(into: Data()) { $0 += BandWire.field($1, ($1 == 3 || $1 == 6 || enabled) ? 1 : 0) })
    case .count:
        payload = BandWire.field(14, BandWire.field(1, BandWire.field(1, settingCount)))
    case .lookup:
        let id = request.setting
        payload = BandWire.field(14, BandWire.field(2, BandWire.field(4, id) + BandWire.field(3, Data(settingName(id).utf8))))
    case .write:
        let id = request.setting
        payload = BandWire.field(14, BandWire.field(3, BandWire.field(1, id) + BandWire.field(2, 1) + BandWire.field(3, code)))
    case .snapshot:
        let id = request.setting
        // A band in its normal mode, unless the test says otherwise.
        let v = readback ?? (id == collectionID ? 0 : 2)
        let scalar = v == 0 ? Data() : BandWire.field(1, v)
        payload = BandWire.field(14, BandWire.field(3, BandWire.field(1, id) + BandWire.field(3, code)
            + BandWire.field(readField(id), scalar)))
    case .read(_, let value):
        let id = request.setting
        let v = readback ?? value
        let scalar = v == 0 ? Data() : BandWire.field(1, v)
        payload = BandWire.field(14, BandWire.field(3, BandWire.field(1, id) + BandWire.field(3, code)
            + BandWire.field(readField(id), scalar)))
    case .config: payload = BandWire.field(6, BandWire.field(46, BandWire.field(3, 2) + BandWire.field(5, 9)))
    }
    return BandWire.field(1, request.id) + BandWire.field(2, 1) + payload
}

private func prepare(_ capture: BandModelCapture, model: UInt64? = nil) throws {
    try capture.start(at: 0)
    var now = 0.0
    while let request = capture.next(at: now) {
        let readback: UInt64? = request.operation == .snapshot(.model) ? model : nil
        #expect(capture.receive(channel: request.channel & 0x7fff, payload: reply(request, readback: readback), at: now + 0.01))
        now += 0.02
    }
}

/// Runs a restore to its end and returns the operations it sent.
private func restored(_ capture: BandModelCapture, from start: Double, dropping dropped: BandModelCapture.Operation? = nil) -> [BandModelCapture.Operation] {
    capture.restore(at: start)
    var seen: [BandModelCapture.Operation] = []
    var now = start
    var dropOnce = dropped
    while let request = capture.next(at: now) {
        seen.append(request.operation)
        if request.operation == dropOnce {
            dropOnce = nil
            now += 6       // no answer: the request times out
            continue
        }
        capture.receive(channel: request.channel & 0x7fff, payload: reply(request), at: now + 0.01)
        now += 0.02
    }
    return seen
}

@Test func settingsAreFoundByNameAcrossRenumberedFirmware() throws {
    // The two settings the model needs sit at 28/29 here, not the 27/28 kinesis once assumed.
    let capture = BandModelCapture()
    try capture.start(at: 0)
    var ids: [UInt64] = []
    var now = 0.0
    while let request = capture.next(at: now) {
        if case .write(.model, 5) = request.operation { ids.append(request.setting) }
        if case .write(.collection, 1) = request.operation { ids.append(request.setting) }
        #expect(capture.receive(channel: request.channel & 0x7fff, payload: reply(request), at: now + 0.01))
        now += 0.02
    }
    // Writes went to the ids the band named, not to hard-coded numbers.
    #expect(Set(ids) == [collectionID, modelID])
    #expect(capture.status.phase == .preparing)
}

/// Build 75 has no configuration service. The configuration is only kept with a recording, so the
/// model must still start, and the normal mode must still count as restored once it was read back.
@Test(arguments: [true, false]) func aMissingConfigurationStopsNothing(refused: Bool) throws {
    let capture = BandModelCapture()
    var now = 0.0
    func run() throws {
        while let request = capture.next(at: now) {
            if request.operation == .config {
                if refused { #expect(capture.rejected(channel: 7, at: now + 0.01)); now += 0.02 }
                else { now += 2.1 }
            } else {
                capture.receive(channel: request.channel & 0x7fff, payload: reply(request), at: now + 0.01)
                now += 0.02
            }
            if capture.status.phase == .preparing { for index in 0..<5 { capture.receive(try sample(sequence: UInt64(index)), at: now) } }
        }
    }
    try capture.start(at: 0)
    try run()
    #expect(capture.status.phase == .ready && capture.status.problem == nil)
    capture.restore(at: now)
    try run()
    #expect(capture.status.phase == .finished && capture.status.restorationVerified)
    try capture.recoverNormalMode(at: now)
    try run()
    #expect(capture.status.phase == .finished && capture.status.restorationVerified)
}

@Test func restorationWritesBackTheBandsOwnModel() throws {
    let capture = BandModelCapture()
    try prepare(capture, model: 3)
    for i in 0..<5 { capture.receive(try sample(sequence: UInt64(i)), at: 1) }
    _ = capture.next(at: 1)
    #expect(restored(capture, from: 2) == [.write(.model, 3), .write(.collection, 0), .read(.model, 3), .read(.collection, 0), .config, .streams(false)])
    #expect(capture.status.restorationVerified)
}

@Test func aBandLeftInTheRecordingModelGoesBackToTheNormalOne() throws {
    let capture = BandModelCapture()
    try prepare(capture, model: 5)
    #expect(restored(capture, from: 2).prefix(2) == [.write(.model, 2), .write(.collection, 0)])
}

@Test func oneLostRestoreAnswerIsTriedAgain() throws {
    let capture = BandModelCapture()
    try prepare(capture)
    let seen = restored(capture, from: 2, dropping: .write(.model, 2))
    #expect(seen.prefix(2) == [.write(.model, 2), .write(.model, 2)])
    #expect(capture.status.phase == .finished && capture.status.restorationVerified)
}

@Test func inferenceDecodesItsOwnPipelineAndPreservesPayload() throws {
    let value = try sample(sequence: 12)
    #expect(value.pipeline == 3 && value.sequence == 12 && value.timestampUs == 2_875_000)
    #expect(value.latencyUs == 84_000)
    #expect(value.values.count == 100 && abs(value.values[17] + log(100)) < 0.00001)
    #expect(value.isTextDistribution)
    #expect(try BandInferenceSample(payload: value.payload).values == value.values)
    #expect(try !sample(count: 9).isTextDistribution)
    #expect(throws: BandProtocolError.self) { try sample(value: .nan) }
}

@Test func modelReadinessRequiresConfirmedConfigurationAndActualSamples() throws {
    let capture = BandModelCapture()
    try prepare(capture)
    #expect(capture.status.phase == .preparing)
    for i in 0..<5 { capture.receive(try sample(sequence: UInt64(i)), at: 1) }
    #expect(capture.next(at: 1) == nil)
    #expect(capture.status.phase == .ready)
    capture.restore(at: 2)
    var seen: [BandModelCapture.Operation] = []
    var now = 2.0
    while let request = capture.next(at: now) {
        seen.append(request.operation)
        capture.receive(channel: request.channel & 0x7fff, payload: reply(request), at: now + 0.01)
        now += 0.02
    }
    #expect(seen == [.write(.model, 2), .write(.collection, 0), .read(.model, 2), .read(.collection, 0), .config, .streams(false)])
    #expect(capture.status.phase == .finished && capture.status.restorationVerified)
    #expect(!capture.streamWanted && !capture.status.active)
}

@Test func restorationContinuesAfterBadReadbackButDoesNotClaimSuccess() throws {
    let capture = BandModelCapture()
    try prepare(capture)
    capture.restore(at: 1)
    var now = 1.0
    var off = false
    while let request = capture.next(at: now) {
        let wrong = request.operation == .read(.model, 2) ? UInt64(5) : nil
        capture.receive(channel: request.channel & 0x7fff, payload: reply(request, readback: wrong), at: now + 0.01)
        if request.operation == .streams(false) { off = true }
        now += 0.02
    }
    #expect(off && capture.status.phase == .finished)
    #expect(!capture.status.restorationVerified)
    #expect(capture.status.problem?.contains("readback") == true)
}

@Test func cancellationBeforeMutationStillStopsSubscriptionAndIgnoresStaleReplies() throws {
    let capture = BandModelCapture()
    try capture.start(at: 0)
    let old = try #require(capture.next(at: 0))
    capture.restore(at: 0.1)
    let stop = try #require(capture.next(at: 0.1))
    #expect(stop.operation == .streams(false))
    #expect(!capture.receive(channel: old.channel, payload: reply(old), at: 0.11))
    #expect(capture.pending?.id == stop.id)
    capture.receive(channel: stop.channel, payload: reply(stop), at: 0.12)
    _ = capture.next(at: 0.13)
    #expect(capture.status.restorationVerified)
}

@Test func timeoutAfterModelWriteAttemptsRestorationWithBoundedFailure() throws {
    let capture = BandModelCapture()
    try capture.start(at: 0)
    var time = 0.0
    while let request = capture.next(at: time) {
        if case .write(.model, 5) = request.operation { break }
        capture.receive(channel: request.channel, payload: reply(request), at: time + 0.01)
        time += 0.02
    }
    let restoring = try #require(capture.next(at: time + 6))
    #expect(restoring.operation == .write(.model, 2))
    #expect(capture.status.phase == .restoring)
    _ = capture.next(at: time + 50)
    #expect(capture.status.phase == .finished && !capture.status.restorationVerified)
}

@Test func recoveryOnANewConnectionChecksSchemaThenWritesAndReadsNormalSettings() throws {
    let capture = BandModelCapture()
    try capture.recoverNormalMode(at: 0)
    var seen: [BandModelCapture.Operation] = [], now = 0.0
    while let request = capture.next(at: now) {
        seen.append(request.operation)
        capture.receive(channel: request.channel, payload: reply(request), at: now + 0.01)
        now += 0.02
    }
    // count, two name lookups (28 -> collection, 29 -> model), snapshots to learn the value
    // fields, then the writes/reads.
    #expect(seen == [.count, .lookup, .lookup, .snapshot(.model), .snapshot(.collection),
                     .write(.model, 2), .write(.collection, 0),
                     .read(.model, 2), .read(.collection, 0), .config, .streams(false)])
    #expect(capture.status.restorationVerified && !capture.status.active)
    #expect(!capture.streamWanted)
}

@Test(arguments: [true, false]) func recoveryNeverWritesWhenTheSettingsCannotBeNamed(rejected: Bool) throws {
    // A band whose settings never name themselves as ours: recovery must identify nothing,
    // and so must write nothing, however many settings it asks.
    let capture = BandModelCapture()
    try capture.recoverNormalMode(at: 0)
    var seen: [BandModelCapture.Operation] = []
    var now = 0.0
    while let request = capture.next(at: now) {
        seen.append(request.operation)
        switch request.operation {
        case .lookup where rejected:
            // The setting refuses to describe itself.
            capture.receive(channel: request.channel, payload: BandWire.field(1, request.id) + BandWire.field(2, 2), at: now + 0.01)
        case .lookup:
            // The setting answers, but with a name that is neither of ours.
            let id = request.setting
            let bogus = BandWire.field(14, BandWire.field(2, BandWire.field(4, id) + BandWire.field(3, Data("other-\(id)".utf8))))
            capture.receive(channel: request.channel, payload: BandWire.field(1, request.id) + BandWire.field(2, 1) + bogus, at: now + 0.01)
        default:
            capture.receive(channel: request.channel, payload: reply(request), at: now + 0.01)
        }
        now += 0.02
    }
    #expect(!seen.contains { if case .write = $0 { true } else { false } })
    #expect(capture.status.phase == .finished && !capture.status.restorationVerified)
}
