import Foundation
import Testing
@testable import KinesisCore

private let newVersion: UInt64 = 1_054_928_927

private func bytes(_ count: Int, seed: UInt8) -> Data {
    Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 8) ^ seed })
}

private func plan(version: UInt64 = newVersion, keyID: UInt64 = 7, key: Data? = Data("wrapped for this band".utf8),
                  models: Data? = bytes(12_345, seed: 9)) -> FirmwarePlan {
    FirmwarePlan(version: version, firmware: bytes(40_000, seed: 3), models: models, keyID: keyID, wrappedKey: key)
}

@Test(arguments: [false, true])
func anUpdateSendsChecksAndInstallsBothItems(newerFirmware: Bool) throws {
    var band = try SimulatedUpdateBand(newerFirmware: newerFirmware)
    try band.battery(80)
    try band.update(plan())
    #expect(band.log == ["status", "start 0", "transfer 0", "verify 0", "start 2", "transfer 2", "verify 2", "commit"])
    #expect(band.received == [0: plan().firmware, 2: plan().models!])
    #expect(band.installed && band.outcome == .installing)
    #expect(band.largestWindow <= FirmwareJob.maxWindow + 1)
    #expect(!band.peer.session.updatingFirmware)
    // Progress only grows, and stopping is ruled out exactly from the install on.
    let sent = band.progress.map { $0.items.reduce(0) { $0 + $1.sent } }
    #expect(sent == sent.sorted() && sent.last == 52_345)
    #expect(band.progress.dropLast(2).allSatisfy { $0.cancellable })
    #expect(band.progress.suffix(2).allSatisfy { !$0.cancellable })
}

@Test func aBandWithoutTheKeyGetsItsOwnFirst() throws {
    var band = try SimulatedUpdateBand()
    band.keyID = 6
    try band.update(plan())
    #expect(band.log.prefix(4) == ["status", "key", "status", "start 0"])
    #expect(band.installed)
}

@Test func aKeyForAnotherBandStopsBeforeAnythingIsSent() throws {
    var band = try SimulatedUpdateBand()
    band.keyID = 6
    try band.update(plan(key: Data("wrapped for another band".utf8)))
    #expect(band.outcome == .failed(.keyRefused(code: 208)))
    #expect(band.log == ["status", "key"] && !band.installed)
    var missing = try SimulatedUpdateBand()
    missing.keyID = 6
    try missing.update(plan(key: nil))
    #expect(missing.outcome == .failed(.noKey) && missing.log == ["status"])
}

@Test func aLostChunkIsSentAgain() throws {
    var band = try SimulatedUpdateBand()
    band.fault = .drops(offset: 950)
    try band.update(plan())
    #expect(band.outcome == nil && band.peer.session.updatingFirmware)
    try band.wait(from: 101, to: 106)
    #expect(band.outcome == .installing && band.installed)
    #expect(band.received[0] == plan().firmware)
}

/// The first try on a real band ended here: it took 3 seconds per chunk, and sending every
/// chunk again after 5 seconds only gave it more to do.
@Test func aBusyBandIsWaitedForAndNotFlooded() throws {
    var band = try SimulatedUpdateBand()
    try band.crawl(band.peer.session.startFirmwareUpdate(plan(), at: 100), pace: 3, from: 100, to: 500)
    #expect(band.outcome == .installing && band.installed)
    #expect(band.repeats == 0)
    #expect(band.received == [0: plan().firmware, 2: plan().models!])
}

@Test func aBandThatGoesSilentMidTransferIsGivenUpOnAndNothingInstalls() throws {
    var band = try SimulatedUpdateBand()
    band.fault = .silent(after: 9_500)
    try band.update(plan())
    #expect(band.outcome == nil)
    // It may only be busy, so it gets more than a minute.
    try band.wait(from: 101, to: 160)
    #expect(band.outcome == nil)
    try band.wait(from: 161, to: 210)
    #expect(band.outcome == .failed(.noAnswer))
    #expect(!band.installed && !band.log.contains("commit"))
    #expect(!band.peer.session.updatingFirmware)
}

@Test func anInterruptedUpdateIsDroppedByTheNextOneBeforeItStartsOver() throws {
    var band = try SimulatedUpdateBand()
    // The band still holds what an earlier connection sent.
    band.state = 3
    band.staged = newVersion
    try band.update(plan())
    #expect(band.log.prefix(4) == ["status", "abort", "status", "start 0"])
    #expect(band.installed)
    var stubborn = try SimulatedUpdateBand()
    stubborn.state = 2
    stubborn.fault = .keepsWhatItHas
    try stubborn.update(plan())
    #expect(stubborn.outcome == .failed(.stuck) && !stubborn.log.contains("start 0"))
}

@Test func closingTheLinkMidTransferEndsTheJobWithoutACommit() throws {
    var band = try SimulatedUpdateBand()
    try band.update(plan(), steps: 20)
    #expect(band.peer.session.updatingFirmware)
    _ = try band.peer.session.stop()
    #expect(!band.peer.session.updatingFirmware)
    #expect(try band.peer.session.flushFirmware(at: 130).outgoing.isEmpty)
    #expect(!band.log.contains("commit"))
}

@Test func aRejectedPackageIsDroppedAndNeverInstalled() throws {
    for (fault, failure) in [(SimulatedUpdateBand.Fault.verifyCode(300), FirmwareFailure.notVerified(code: 300)),
                             (.corrupts, .notVerified(code: 300)), (.startCode(201), .startRefused(code: 201)),
                             (.refusesChunks, .transferFailed)] {
        var band = try SimulatedUpdateBand()
        band.fault = fault
        try band.update(plan())
        #expect(band.outcome == .failed(failure))
        #expect(band.log.last == "abort" && !band.log.contains("commit") && !band.installed)
    }
    var older = try SimulatedUpdateBand()
    try older.update(plan(version: 5))
    #expect(older.outcome == .failed(.startRefused(code: 202)) && !older.installed)
}

@Test func aBandThatTakesNoUpdateOrRunsItAlreadyIsLeftAlone() throws {
    var busy = try SimulatedUpdateBand()
    busy.fault = .unavailable(reason: 3)
    try busy.update(plan())
    #expect(busy.outcome == .failed(.unavailable(reason: 3)) && busy.log == ["status"])
    var current = try SimulatedUpdateBand()
    current.active = newVersion
    try current.update(plan())
    #expect(current.outcome == .alreadyInstalled && current.log == ["status"])
    var closed = try SimulatedUpdateBand()
    closed.fault = .closesService
    try closed.update(plan())
    #expect(closed.outcome == .failed(.unreadable) && closed.peer.session.streamsEnabled)
}

@Test func aBatteryThatDrainedDuringTheTransferStopsTheInstall() throws {
    var band = try SimulatedUpdateBand()
    try band.battery(UInt64(FirmwarePower.toInstall - 1))
    try band.update(plan())
    #expect(band.outcome == .failed(.lowBattery))
    #expect(band.log.last == "abort" && !band.log.contains("commit"))
    var charging = try SimulatedUpdateBand()
    try charging.battery(5, charging: true)
    try charging.update(plan())
    #expect(charging.installed)
}

@Test func anInstallThatTheBandRefusesIsAFailureButASilentOneIsNot() throws {
    var refused = try SimulatedUpdateBand()
    refused.fault = .commitCode(205)
    try refused.update(plan())
    #expect(refused.outcome == .failed(.installRefused(code: 205)) && refused.log.last == "commit")
    // No answer can mean that it is restarting. Its version afterwards decides, not this.
    var silent = try SimulatedUpdateBand()
    silent.fault = .ignoresCommit
    try silent.update(plan())
    #expect(silent.outcome == nil)
    #expect(throws: BandProtocolError.self) { try silent.peer.session.cancelFirmwareUpdate(at: 101) }
    try silent.wait(from: 101, to: 131)
    #expect(silent.outcome == .installing && silent.log.last == "commit")
}

@Test func stoppingDropsWhatTheBandReceived() throws {
    var band = try SimulatedUpdateBand()
    try band.update(plan(), steps: 20)
    try band.run(band.peer.session.cancelFirmwareUpdate(at: 101), at: 101)
    #expect(band.outcome == .cancelled)
    #expect(band.log.suffix(2) == ["abort", "status"] && !band.installed && band.state == 1)
    // The same connection can start over.
    try band.update(plan())
    #expect(band.installed)
}

@Test func aRehearsalChecksEverythingAndInstallsNothing() throws {
    var band = try SimulatedUpdateBand()
    try band.update(plan(), rehearse: true)
    #expect(band.outcome == .rehearsed)
    #expect(band.log.suffix(3) == ["verify 2", "abort", "status"])
    #expect(!band.installed && band.state == 1 && band.staged == nil)
}

@Test func motionPausesForTheUpdateAndComesBackAfterwards() throws {
    var band = try SimulatedUpdateBand()
    try band.update(plan(), rehearse: true, steps: 20)
    #expect(band.motion == [0, 0])
    #expect(throws: BandProtocolError.self) { try band.peer.session.setRawEMGEnabled(true, at: 100) }
    #expect(throws: BandProtocolError.self) { try band.peer.session.startFirmwareUpdate(plan(), at: 100) }
    try band.run(band.peer.session.cancelFirmwareUpdate(at: 101), at: 101)
    #expect(band.outcome == .cancelled && band.motion == [1, 1])
}

@Test func smallModelsAreLeftOutAsMetasAppDoes() throws {
    var band = try SimulatedUpdateBand()
    try band.update(plan(models: bytes(900, seed: 1)))
    #expect(band.installed && !band.log.contains("start 2"))
}

@Test func deviceInfoReachesTheAppWithoutItsSerialInAnyDescription() throws {
    let band = try SimulatedUpdateBand()
    let info = try #require(band.events.lazy.compactMap { if case .deviceInfo(let info) = $0.payload { info } else { nil } }.first)
    #expect(info.version == "1003366292" && info.revision == "1182cad10349+" && info.serial == "SIMULATED0001")
    var dumped = ""
    dump(info, to: &dumped)
    for text in ["\(info)", String(reflecting: info), String(describing: BandEvent.Payload.deviceInfo(info)), dumped] {
        #expect(!text.contains("SIMULATED0001"))
    }
}

// MARK: the package

/// A stored (uncompressed) zip, or a deflated one made with the system's own compressor.
func zip(_ files: [(String, Data)], deflate: Bool = false) throws -> Data {
    func little(_ value: Int, _ count: Int) -> Data { Data((0..<count).map { UInt8(value >> ($0 * 8) & 0xff) }) }
    var out = Data(), directory = Data()
    for (name, data) in files {
        let packed = deflate ? try (data as NSData).compressed(using: .zlib) as Data : data
        let common = little(deflate ? 8 : 0, 2) + little(0, 8) + little(packed.count, 4) + little(data.count, 4) + little(name.utf8.count, 2)
        directory += little(0x02014b50, 4) + little(20, 2) + little(20, 2) + little(0, 2) + common + little(0, 12) + little(out.count, 4) + Data(name.utf8)
        out += little(0x04034b50, 4) + little(20, 2) + little(0, 2) + common + little(0, 2) + Data(name.utf8) + packed
    }
    return out + directory + little(0x06054b50, 4) + little(0, 4) + little(files.count, 2) + little(files.count, 2)
        + little(directory.count, 4) + little(out.count, 4) + little(0, 2)
}

private func manifest(_ items: [(path: String, data: Data, type: Int, version: UInt64)]) -> Data {
    Data("""
    {"items":[\(items.map { #"{"path":"\#($0.path)","size":\#($0.data.count),"digest":"\#($0.data.sha256Hex)","version":\#($0.version),"item_type":\#($0.type)}"# }.joined(separator: ","))],"kek_version":7}
    """.utf8)
}

@Test(arguments: [false, true]) func aPackageIsReadAndEveryItemChecked(deflate: Bool) throws {
    let firmware = bytes(20_000, seed: 3), models = bytes(12_000, seed: 5)
    let listing = manifest([("fw.bin", firmware, 1, newVersion), ("ml.bin", models, 2, newVersion)])
    let package = try FirmwarePackage(archive: zip([("manifest.json", listing), ("fw.bin", firmware), ("ml.bin", models)], deflate: deflate))
    #expect(package.version == newVersion && package.keyID == 7)
    #expect(package.firmware == firmware && package.models == models)
}

@Test func aDamagedPackageNeverBecomesAPlan() throws {
    let firmware = bytes(2_000, seed: 3), other = bytes(2_000, seed: 4)
    let good = manifest([("fw.bin", firmware, 1, newVersion)])
    let archive = try zip([("manifest.json", good), ("fw.bin", firmware)])
    #expect(throws: Never.self) { try FirmwarePackage(archive: archive) }
    var bad = [Data(), Data("not a zip".utf8), archive.dropLast(30), Data(archive.dropFirst(40))]
    bad.append(try zip([("manifest.json", good), ("fw.bin", other)]))
    bad.append(try zip([("manifest.json", good)]))
    bad.append(try zip([("fw.bin", firmware)]))
    // No firmware, an unknown kind of item, and two versions in one package.
    bad.append(try zip([("manifest.json", manifest([("fw.bin", firmware, 2, newVersion)])), ("fw.bin", firmware)]))
    bad.append(try zip([("manifest.json", manifest([("fw.bin", firmware, 1, newVersion), ("x", other, 3, newVersion)])), ("fw.bin", firmware), ("x", other)]))
    bad.append(try zip([("manifest.json", manifest([("fw.bin", firmware, 1, newVersion), ("x", other, 2, 5)])), ("fw.bin", firmware), ("x", other)]))
    for archive in bad { #expect(throws: FirmwarePackageError.damaged) { try FirmwarePackage(archive: archive) } }
}
