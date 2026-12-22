import Foundation
import Testing
import KinesisCore
@testable import Kinesis

private let old: UInt64 = 1_003_366_292, new: UInt64 = 1_054_928_927
private let serial = "SIMULATED0001"

/// Meta, without Meta. It hands out what the test put in and notes what it was asked.
private final class FakeFirmwareClient: BandFirmwareClient, @unchecked Sendable {
    private let lock = NSLock()
    private var notes: [String] = []
    var asked: [String] { lock.withLock { notes } }
    var offered: FirmwareOffer?
    var archive = Data()
    var failure: Error?
    /// Holds the download until the test lets it go.
    var stalls = false

    private func note(_ text: String) { lock.withLock { notes.append(text) } }
    func offer(serial: String) async throws -> FirmwareOffer? {
        note("offer \(serial)")
        if let failure { throw failure }
        return offered
    }
    func download(_ offer: FirmwareOffer, progress: @escaping @Sendable (Double) -> Void) async throws -> Data {
        note("download")
        progress(0.5)
        if stalls { try await Task.sleep(for: .seconds(600)) }
        return archive
    }
    func wrappedKey(_ keyID: UInt64, serial: String, from host: String) async throws -> Data {
        note("key \(keyID) \(serial) \(host)")
        return Data([1, 2, 3])
    }
}

@MainActor private final class Clock { var now = 100.0 }

/// A connection that takes an update and lets the test play the band.
@MainActor private final class UpdatingConnection: BandConnection {
    private var onEvent: ((BandEvent) -> Void)?
    private var onEnd: ((Error?) -> Void)?
    private(set) var starts = 0, stops = 0, cancels = 0
    private(set) var updates: [(plan: FirmwarePlan, rehearse: Bool)] = []
    var rawEMGMode = false
    func setRawEMGEnabled(_ enabled: Bool) throws { rawEMGMode = enabled }
    func setHandedness(_ hand: BandHand) throws {}
    func resumeCeremony(_ completion: CeremonyCompletion) throws {}
    func start(_ operation: BandOperation, onEvent: @escaping (BandEvent) -> Void, onEnd: @escaping (Error?) -> Void) throws {
        starts += 1
        self.onEvent = onEvent
        self.onEnd = onEnd
    }
    func stop() { stops += 1; drop(nil) }
    func drop(_ error: Error?) {
        let end = onEnd
        onEnd = nil
        onEvent = nil
        end?(error)
    }
    func send(_ payload: BandEvent.Payload, at time: Double = 100) { onEvent?(BandEvent(payload, at: time)) }
    func startFirmwareUpdate(_ plan: FirmwarePlan, rehearse: Bool) throws { updates.append((plan, rehearse)) }
    func cancelFirmwareUpdate() throws { cancels += 1 }

    /// The band connects and says what it runs.
    func connect(version: UInt64, battery: Int = 80, charging: Bool = false) throws {
        send(.deviceInfo(BandDeviceInfo(revision: "1182cad10349+", version: String(version), serial: serial)))
        send(.connected)
        send(.heartbeat)
        send(.batteryStatus(try BandBatteryStatus(response: batteryReply(battery, charging: charging))))
    }
    func progress(_ sent: Int, cancellable: Bool = true, _ outcome: FirmwareOutcome? = nil) {
        send(.firmwareUpdate(FirmwareProgress(items: [FirmwareItem(kind: .firmware, size: 1000, sent: sent, stage: .sending)],
                                              cancellable: cancellable, outcome: outcome)))
    }
}

private func batteryReply(_ level: Int, charging: Bool) -> Data {
    let battery = Data([0x08, UInt8(level), 0x10, charging ? 1 : 0])
    let inner = Data([0x0a, UInt8(battery.count)]) + battery
    return Data([0x08, 1, 0x10, 1, 0x1a, UInt8(inner.count)]) + inner
}

/// A stored zip with one firmware item, as Meta packs it.
private func package(version: UInt64 = new, keyID: UInt64 = 7) -> Data {
    let firmware = Data(repeating: 5, count: 1000)
    let manifest = Data(#"{"items":[{"path":"fw","size":1000,"digest":"\#(firmware.sha256Hex)","version":\#(version),"item_type":1}],"kek_version":\#(keyID)}"#.utf8)
    func little(_ value: Int, _ count: Int) -> Data { Data((0..<count).map { UInt8(value >> ($0 * 8) & 0xff) }) }
    var out = Data(), directory = Data()
    for (name, data) in [("manifest.json", manifest), ("fw", firmware)] {
        let common = little(0, 10) + little(data.count, 4) + little(data.count, 4) + little(name.utf8.count, 2)
        directory += little(0x02014b50, 4) + little(0, 6) + common + little(0, 12) + little(out.count, 4) + Data(name.utf8)
        out += little(0x04034b50, 4) + little(0, 4) + common + little(0, 2) + Data(name.utf8) + data
    }
    return out + directory + little(0x06054b50, 4) + little(0, 4) + little(2, 2) + little(2, 2)
        + little(directory.count, 4) + little(out.count, 4) + little(0, 2)
}

private func offer(_ archive: Data, version: UInt64 = new) -> FirmwareOffer {
    FirmwareOffer(version: version, build: "70", size: archive.count, notes: "Better gestures.", checksum: archive.sha256Hex,
                  keyID: 7, link: URL(string: "https://example.invalid/fw.zip")!, host: "one.invalid")
}

@MainActor private struct Stage {
    let connection = UpdatingConnection()
    let client = FakeFirmwareClient()
    let store = SavedSessionStore()
    let clock = Clock()
    let model: BandModel
    var firmware: FirmwareUpdater { model.firmware }

    init(signedIn: Bool = true, version: UInt64 = old, battery: Int = 80, charging: Bool = false) throws {
        let defaults = MemoryDefaults()
        defaults.set(true, forKey: "setupCompleted")
        if signedIn { store.saved = MetaSession(accessToken: "test", userID: "1") }
        client.archive = package()
        client.offered = offer(client.archive)
        model = BandModel(defaults: defaults, connection: connection, controls: RecordingControls(),
                          firmwareClient: { [client] _ in client }, sessionStore: store, clock: { [clock] in clock.now })
        model.selectedAddress = "test-band"
        model.connect()
        try connection.connect(version: version, battery: battery, charging: charging)
    }

    /// Runs the check and the download, up to the moment the band gets its first byte.
    func startSending() async throws {
        firmware.open()
        try await settle { firmware.stage == .available }
        firmware.install()
        try await settle { !connection.updates.isEmpty }
    }
}

@MainActor private func settle(_ condition: () -> Bool) async throws {
    var turns = 0
    while !condition(), turns < 2000 { try await Task.sleep(for: .milliseconds(5)); turns += 1 }
    #expect(condition())
}

@Test @MainActor func anUpdateRunsFromTheCheckToTheConfirmedVersion() async throws {
    let stage = try Stage()
    let (model, firmware, connection) = (stage.model, stage.firmware, stage.connection)
    #expect(model.firmwareText == "build 64 · revision 1182cad10349+")
    // Connecting alone never asks Meta anything.
    #expect(stage.client.asked.isEmpty && firmware.stage == nil)
    try await stage.startSending()
    #expect(stage.client.asked == ["offer \(serial)", "download", "key 7 \(serial) one.invalid"])
    #expect(connection.updates[0].plan.version == new && connection.updates[0].plan.wrappedKey == Data([1, 2, 3]))
    #expect(!connection.updates[0].rehearse && firmware.stage == .sending)
    connection.progress(400)
    #expect(firmware.items.first?.sent == 400 && !firmware.closable)
    firmware.close()
    #expect(firmware.stage == .sending)
    connection.progress(1000, cancellable: false)
    connection.progress(1000, cancellable: false, .installing)
    #expect(firmware.stage == .restarting(overdue: false))
    // The restart drops the link. That is no error, and the model connects again by itself.
    connection.drop(KinesisError(message: "gone"))
    #expect(model.error == nil && firmware.stage == .restarting(overdue: false))
    try await settle { connection.starts == 2 }
    try connection.connect(version: new)
    #expect(firmware.stage == .installed)
    #expect(model.firmwareText.hasPrefix("build 70"))
    firmware.close()
    #expect(firmware.stage == nil)
    await model.shutdown()
}

@Test @MainActor func onlyTheVersionTheBandReportsDecidesWhetherItWorked() async throws {
    let stage = try Stage()
    let (firmware, connection) = (stage.firmware, stage.connection)
    try await stage.startSending()
    connection.progress(1000, cancellable: false, .installing)
    connection.drop(nil)
    try await settle { connection.starts == 2 }
    // Back at once with the old version: it may not have restarted yet.
    try connection.connect(version: old)
    #expect(firmware.stage == .restarting(overdue: false))
    stage.clock.now += FirmwareUpdater.restartTime + 1
    firmware.tick()
    #expect(firmware.stage == .failed(.unchanged(old)))
    await stage.model.shutdown()
}

@Test @MainActor func aBandThatStaysAwayIsReportedAndStillRecognisedLater() async throws {
    let stage = try Stage()
    let (firmware, connection) = (stage.firmware, stage.connection)
    try await stage.startSending()
    // The link drops after the band was told to install, before it answered.
    connection.progress(1000, cancellable: false)
    connection.drop(KinesisError(message: "gone"))
    #expect(firmware.stage == .restarting(overdue: false))
    stage.clock.now += FirmwareUpdater.restartTime + 1
    firmware.tick()
    #expect(firmware.stage == .restarting(overdue: true) && firmware.closable)
    try await settle { connection.starts == 2 }
    try connection.connect(version: new)
    #expect(firmware.stage == .installed)
    await stage.model.shutdown()
}

@Test @MainActor func aLostConnectionStopsTheUpdateAndASecondTryNeedsNoDownload() async throws {
    let stage = try Stage()
    let (firmware, connection) = (stage.firmware, stage.connection)
    try await stage.startSending()
    connection.progress(400)
    connection.drop(KinesisError(message: "gone"))
    #expect(firmware.stage == .failed(.interrupted) && firmware.step == .send)
    try await settle { connection.starts == 2 }
    try connection.connect(version: old)
    firmware.check()
    try await settle { firmware.stage == .available }
    firmware.install()
    #expect(connection.updates.count == 2)
    #expect(stage.client.asked.filter { $0 == "download" }.count == 1)
    await stage.model.shutdown()
}

@Test @MainActor func aQuietBandIsNotReconnectedInTheMiddleOfAnUpdate() async throws {
    let stage = try Stage()
    try await stage.startSending()
    stage.connection.progress(400)
    // Twenty seconds without a heartbeat. The model's own clock runs twice a second or more.
    stage.clock.now += 20
    try await Task.sleep(for: .seconds(1.5))
    #expect(stage.connection.stops == 0 && stage.firmware.stage == .sending)
    await stage.model.shutdown()
}

@Test @MainActor func aLowBatteryBlocksTheStartUnlessItCharges() async throws {
    let stage = try Stage(battery: 49)
    stage.firmware.open()
    try await settle { stage.firmware.stage == .available }
    #expect(stage.firmware.blocker?.contains("49") == true)
    stage.firmware.install()
    #expect(stage.firmware.stage == .available && stage.client.asked.count == 1)
    await stage.model.shutdown()
    let charging = try Stage(battery: 10, charging: true)
    #expect(charging.firmware.blocker == nil)
    await charging.model.shutdown()
}

@Test @MainActor func aPackageThatIsNotTheAnnouncedOneNeverReachesTheBand() async throws {
    for archive in [package() + Data([0]), package(version: 5), package(keyID: 8), Data("junk".utf8)] {
        let stage = try Stage()
        let announced = archive.last == 0 && archive.count == package().count + 1
        stage.client.archive = archive
        // The first differs from its checksum. The others match it, but not the rest of the offer.
        stage.client.offered = offer(announced ? package() : archive)
        stage.firmware.open()
        try await settle { stage.firmware.stage == .available }
        stage.firmware.install()
        try await settle { stage.firmware.stage == .failed(.badPackage) }
        #expect(stage.connection.updates.isEmpty && !stage.client.asked.contains { $0.hasPrefix("key") })
        await stage.model.shutdown()
    }
}

@Test @MainActor func theCheckSaysWhenThereIsNothingToDo() async throws {
    let current = try Stage(version: new)
    current.firmware.open()
    try await settle { current.firmware.stage == .upToDate }
    current.firmware.install()
    #expect(current.connection.updates.isEmpty)
    await current.model.shutdown()
    let nothing = try Stage()
    nothing.client.offered = nil
    nothing.firmware.open()
    try await settle { nothing.firmware.stage == .nothingOffered }
    await nothing.model.shutdown()
}

@Test @MainActor func theCheckAsksForASignInWhenThereIsNoneOrItExpired() async throws {
    let stage = try Stage(signedIn: false)
    stage.firmware.open()
    #expect(stage.firmware.stage == .needsSignIn && stage.client.asked.isEmpty)
    stage.client.failure = MetaSessionInvalidError(message: "expired")
    stage.firmware.signedIn(MetaSession(accessToken: "stale", userID: "1"))
    #expect(stage.model.hasSavedMetaSession)
    try await settle { stage.firmware.stage == .needsSignIn }
    #expect(stage.store.saved == nil && !stage.model.hasSavedMetaSession)
    stage.client.failure = nil
    stage.firmware.signedIn(MetaSession(accessToken: "fresh", userID: "1"))
    try await settle { stage.firmware.stage == .available }
    await stage.model.shutdown()
}

@Test @MainActor func stoppingWorksDuringTheDownloadAndTheTransfer() async throws {
    let stage = try Stage()
    let (firmware, connection) = (stage.firmware, stage.connection)
    stage.client.stalls = true
    firmware.open()
    try await settle { firmware.stage == .available }
    firmware.install()
    try await settle { firmware.stage == .downloading(0.5) }
    firmware.cancel()
    #expect(firmware.stage == .available && connection.updates.isEmpty)
    stage.client.stalls = false
    firmware.install()
    try await settle { !connection.updates.isEmpty }
    connection.progress(400)
    firmware.cancel()
    #expect(firmware.stage == .cancelling && connection.cancels == 1)
    connection.progress(0, .cancelled)
    #expect(firmware.stage == .available)
    // Once it installs there is nothing left to stop.
    firmware.install()
    connection.progress(1000, cancellable: false)
    firmware.cancel()
    #expect(firmware.stage == .sending && connection.cancels == 1)
    connection.progress(1000, cancellable: false, .installing)
    await stage.model.shutdown()
}

@Test @MainActor func whatTheBandRefusesIsSaidInPlainWords() async throws {
    let stage = try Stage()
    try await stage.startSending()
    stage.connection.progress(1000, .failed(.notVerified(code: 300)))
    #expect(stage.firmware.stage == .failed(.band(.notVerified(code: 300))))
    #expect(FirmwareView.words(for: .band(.notVerified(code: 300))).contains("your band keeps the version it has."))
    await stage.model.shutdown()
}

@Test @MainActor func forgettingTheBandForgetsItsFirmware() async throws {
    let stage = try Stage()
    stage.firmware.open()
    try await settle { stage.firmware.stage == .available }
    stage.model.forgetEverything()
    #expect(stage.model.deviceInfo == nil && stage.firmware.stage == nil && stage.firmware.offer == nil)
    await stage.model.shutdown()
}

@Test @MainActor func aBandThatDoesNotSayWhoItIsNeverGetsTheUpdateOfTheOneBefore() async throws {
    let stage = try Stage()
    stage.firmware.open()
    try await settle { stage.firmware.stage == .available }
    stage.connection.drop(nil)
    try await settle { stage.connection.starts == 2 }
    stage.connection.send(.connected)
    stage.connection.send(.heartbeat)
    stage.firmware.install()
    #expect(stage.model.deviceInfo == nil && stage.connection.updates.isEmpty)
    #expect(!stage.client.asked.contains("download"))
    await stage.model.shutdown()
}

// MARK: Meta's requests and answers

@Test func requestsCarryTheSessionInTheHeaderOnly() throws {
    let session = MetaSession(accessToken: "secret-token", userID: "1")
    for (query, variables) in MetaFirmwareClient.offerQueries(serial: serial) {
        let request = try MetaFirmwareClient.request(query, variables, host: MetaFirmwareClient.hosts[0], session: session)
        #expect(request.url?.absoluteString == "https://ar-genai.graph.meta.com/graphql" && request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "OAuth secret-token")
        let body = String(decoding: try #require(request.httpBody), as: UTF8.self)
        #expect(!body.contains("secret-token") && body.contains("client_doc_id=\(query.id)") && body.contains(serial))
        // Asking as version 1 is what makes Meta offer the whole build.
        let info = try #require((variables["fetch_request"] as? [String: [[String: Any]]])?.values.first?.first)
        #expect((info["fw_version"] ?? info["device_firmware_version"]) as? String == "1")
    }
}

@Test func anOfferIsReadWhereverMetaNestsIt() throws {
    let sum = String(repeating: "AB", count: 32)
    let fields = """
    {"file_uri":"https://example.invalid/fw.zip?sig=1","target_version":"1054928927","file_size":4200000,"file_checksum":"\(sum)",
     "kek_id":"7","build_number_display_name":"70","release_notes_cms":"<if-param-isnt-set name=\\"x\\">hidden</if-param-isnt-set><p>Better  gestures.</p><p>Fixes &amp; more</p>"}
    """
    for answer in ["{\"data\":{\"a\":[{\"b\":\(fields)}]}}", "for (;;);{\"data\":{\"c\":{\"firmware\":\(fields)}}}"] {
        let json = try #require(MetaFirmwareClient.json(Data(answer.utf8)))
        let offer = try #require(try MetaFirmwareClient.offer(in: json, host: "h"))
        #expect(offer.version == new && offer.name == "build 70" && offer.size == 4_200_000 && offer.keyID == 7)
        #expect(offer.checksum == sum.lowercased() && offer.notes == "Better gestures.\nFixes & more")
    }
    #expect(try MetaFirmwareClient.offer(in: ["data": ["x": [Any]()]], host: "h") == nil)
    // A link that isn't https, or an offer without a checksum, is not something to install.
    #expect(throws: MetaAuthError.self) { try MetaFirmwareClient.offer(in: ["file_uri": "http://example.invalid", "target_version": "2", "file_checksum": sum], host: "h") }
    #expect(throws: MetaAuthError.self) { try MetaFirmwareClient.offer(in: ["file_uri": "https://example.invalid", "target_version": "2"], host: "h") }
}

@Test func theWrappedKeyIsTakenOnlyInTheKnownForm() throws {
    func answer(_ algorithm: String, _ key: String) -> [String: Any] {
        ["data": ["xar_fetch_encrypted_kek_info_by_kek_id": ["encryption_algo": algorithm, "encrypted_kek": key]]]
    }
    #expect(try MetaFirmwareClient.wrappedKey(in: answer("AES_128", "AQID")) == Data([1, 2, 3]))
    for bad in [answer("AES_256", "AQID"), answer("AES_128", ""), answer("AES_128", "%%"), ["data": NSNull()]] {
        #expect(throws: MetaAuthError.self) { try MetaFirmwareClient.wrappedKey(in: bad) }
    }
}
