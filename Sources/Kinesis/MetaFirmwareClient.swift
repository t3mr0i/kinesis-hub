import Foundation
import KinesisCore

/// The firmware Meta offers one band. The link is signed and short-lived, so it isn't kept.
struct FirmwareOffer: Sendable, Equatable {
    let version: UInt64
    /// The build number Meta's own app shows, such as "70".
    var build: String?
    var size: Int?
    var notes: String?
    /// SHA-256 of the package, in hex.
    let checksum: String
    /// The key the package needs. The band gets it wrapped, for itself alone.
    var keyID: UInt64?
    let link: URL
    /// The Meta host that made the offer. It also hands out the key.
    let host: String

    /// Build numbers Meta has shown for the versions seen so far.
    private static let builds: [UInt64: String] = [1_003_366_292: "64", 1_054_928_927: "70", 1_107_599_527: "75"]

    static func name(of version: UInt64, build: String? = nil) -> String {
        (build ?? builds[version]).map { "build \($0)" } ?? "version \(version)"
    }
    var name: String { Self.name(of: version, build: build) }
}

/// Asks Meta for firmware. Every call uses the person's own sign-in, and only for their own band.
protocol BandFirmwareClient: Sendable {
    /// Nil when Meta answers that it has nothing for this band.
    func offer(serial: String) async throws -> FirmwareOffer?
    func download(_ offer: FirmwareOffer, progress: @escaping @Sendable (Double) -> Void) async throws -> Data
    func wrappedKey(_ keyID: UInt64, serial: String, from host: String) async throws -> Data
}

/// The queries Meta's phone app sends, ported from air-gestures-android's `firmware.rs`
/// (896kb, MIT). Tokens, serials, keys and links never reach a log or an error text.
struct MetaFirmwareClient: BandFirmwareClient {
    static let hosts = ["ar-genai.graph.meta.com", "ar.graph.meta.com"]
    private static let userAgent = "Dalvik/2.1.0 (Linux; U; Android 14) [FBAN/StellaForAndroid;FBAV/295.0.0.37.164;FBPN/com.facebook.stella;FBLC/en_US;FBSN/Android]"
    private static let largest = 128 << 20
    /// Keeps no cache, cookies or files.
    private static let web = URLSession(configuration: .ephemeral)
    let session: MetaSession

    /// A query stored on Meta's side, by its id.
    struct Query {
        let name: String
        let id: String
        static let system = Query(name: "FetchSystemUpdates", id: "29744781653741296994778085945")
        static let constellation = Query(name: "FetchConstellationUpdates", id: "155904535318377635033579516369")
        static let key = Query(name: "FetchEncryptedKEKInfoByKEKId", id: "313699925716490204858433749875")
    }

    // MARK: - requests (pure, covered by tests)

    /// Version "1" asks for the whole current build, whatever the band runs.
    static func offerQueries(serial: String) -> [(Query, [String: Any])] {
        [(.system, ["fetch_request": ["topology_fetch_update_info": [[
            "custom_ota_fetch_type": "CERES_USER_INSIGHTS_NO_DEVICE_IDENTITY", "full_update_only": true,
            "device_serial_number": serial, "device_type": "ota.ceres_p1.user", "fw_version": "1",
        ] as [String: Any]]]]),
         (.constellation, ["fetch_request": ["constellation_updates_request_info": [[
            "device_type": "ota.ceres.user", "device_serial": serial, "device_ota_session_id": UUID().uuidString.lowercased(),
            "device_firmware_version": "1", "device_feature_list": [Any](), "device_artifact_list": [Any](),
            "device_firmware_full_update_only": true, "device_firmware_rollout_token": NSNull(),
            "device_manage_mode": NSNull(), "constellation_device_type": NSNull(),
            "constellation_device_firmware_version": NSNull(), "constellation_device_serial": NSNull(),
            "supports_firmware_manifest_v1": true,
         ] as [String: Any]]]])]
    }

    static func request(_ query: Query, _ variables: [String: Any], host: String, session: MetaSession) throws -> URLRequest {
        let json = String(decoding: try JSONSerialization.data(withJSONObject: variables, options: .sortedKeys), as: UTF8.self)
        var request = URLRequest(url: URL(string: "https://\(host)/graphql")!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        request.httpMethod = "POST"
        request.setValue("OAuth " + session.accessToken, forHTTPHeaderField: "Authorization")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue(query.name, forHTTPHeaderField: "X-FB-Friendly-Name")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.httpBody = MetaAuth.urlForm(fields: [
            ("method", "post"), ("pretty", "false"), ("format", "json"), ("server_timestamps", "true"),
            ("locale", "en_US"), ("purpose", "fetch"), ("fb_api_req_friendly_name", query.name),
            ("client_doc_id", query.id), ("variables", json),
        ])
        return request
    }

    // MARK: - answers (pure, covered by tests)

    /// Meta sometimes puts `for (;;);` in front of the JSON.
    static func json(_ data: Data) -> [String: Any]? {
        let prefix = Data("for (;;);".utf8)
        let body = data.starts(with: prefix) ? data.dropFirst(prefix.count) : data
        return (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
    }

    static func offer(in json: Any, host: String) throws -> FirmwareOffer? {
        guard let fields = object(with: "file_uri", in: json) else { return nil }
        guard let link = (fields["file_uri"] as? String).flatMap(URL.init(string:)), link.scheme == "https",
              let version = text(fields["target_version"]).flatMap({ UInt64($0) }),
              let checksum = text(fields["file_checksum"])?.lowercased(), checksum.count == 64 else {
            throw MetaAuthError(message: "meta’s offer isn’t in a form kinesis knows.")
        }
        return FirmwareOffer(version: version, build: text(fields["build_number_display_name"]),
                             size: text(fields["file_size"]).flatMap { Int($0) },
                             notes: text(fields["release_notes_cms"]).flatMap(plain),
                             checksum: checksum, keyID: text(fields["kek_id"]).flatMap { UInt64($0) },
                             link: link, host: host)
    }

    static func wrappedKey(in json: [String: Any]) throws -> Data {
        let data = json["data"] as? [String: Any]
        guard let info = data?["xar_fetch_encrypted_kek_info_by_kek_id"] as? [String: Any],
              info["encryption_algo"] as? String == "AES_128",
              let key = (info["encrypted_kek"] as? String).flatMap({ Data(base64Encoded: $0) }), !key.isEmpty else {
            throw MetaAuthError(message: "meta didn’t return this band’s key for the update.")
        }
        return key
    }

    /// The first object that has `key`, however deep. The two queries nest it differently.
    private static func object(with key: String, in json: Any) -> [String: Any]? {
        if let object = json as? [String: Any] {
            if object[key] is String { return object }
            return object.keys.sorted().lazy.compactMap { Self.object(with: key, in: object[$0]!) }.first
        }
        return (json as? [Any])?.lazy.compactMap { Self.object(with: key, in: $0) }.first
    }

    private static func text(_ value: Any?) -> String? {
        let text = (value as? String) ?? (value as? NSNumber)?.stringValue
        return text?.isEmpty == false ? text : nil
    }

    /// Release notes come as markup. What stays is their text, a line per paragraph.
    static func plain(_ markup: String) -> String? {
        var text = markup.replacingOccurrences(of: "(?s)<if-param-isnt-set.*?</if-param-isnt-set>", with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: "(?i)<br[^>]*>|</(p|li|h[1-6]|div)>", with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
        for (entity, character) in [("&nbsp;", " "), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&amp;", "&")] {
            text = text.replacingOccurrences(of: entity, with: character)
        }
        let lines = text.split(separator: "\n").map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
            .filter { !$0.isEmpty }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    // MARK: - exchanges

    func offer(serial: String) async throws -> FirmwareOffer? {
        var failure: Error?
        var answered = false
        for host in Self.hosts {
            var offers: [FirmwareOffer] = []
            for (query, variables) in Self.offerQueries(serial: serial) {
                do {
                    let json = try await execute(Self.request(query, variables, host: host, session: session))
                    answered = true
                    if let offer = try Self.offer(in: json, host: host) { offers.append(offer) }
                } catch let error as MetaSessionInvalidError {
                    throw error
                } catch {
                    try Task.checkCancellation()
                    failure = error
                }
            }
            // The two ways of asking can offer different builds. The second host is a fallback.
            if let newest = offers.max(by: { $0.version < $1.version }) { return newest }
        }
        if let failure, !answered || failure is MetaAuthError { throw failure }
        return nil
    }

    func wrappedKey(_ keyID: UInt64, serial: String, from host: String) async throws -> Data {
        let variables = ["request": ["device_serial_number": serial, "kek_id": keyID] as [String: Any]]
        return try Self.wrappedKey(in: await execute(Self.request(.key, variables, host: host, session: session)))
    }

    /// The package itself is public and the same for every band, so no sign-in goes with it.
    func download(_ offer: FirmwareOffer, progress: @escaping @Sendable (Double) -> Void) async throws -> Data {
        let (stream, response) = try await Self.web.bytes(from: offer.link)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw MetaAuthError(message: "the download failed (http \(status)). try again.") }
        let expected = offer.size ?? Int(response.expectedContentLength)
        var data = Data()
        for try await byte in stream {
            data.append(byte)
            guard data.count <= Self.largest else { throw MetaAuthError(message: "the download is far larger than a band’s firmware.") }
            if data.count % 65_536 == 0, expected > 0 { progress(min(1, Double(data.count) / Double(expected))) }
        }
        return data
    }

    private func execute(_ request: URLRequest) async throws -> [String: Any] {
        let (data, response) = try await Self.web.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = Self.json(data)
        let error = json?["error"] as? [String: Any] ?? (json?["errors"] as? [[String: Any]])?.first
        if MetaPairClient.isSessionFailure(status: status, error: error) {
            throw MetaSessionInvalidError(message: "your meta session expired. sign in again.")
        }
        guard status == 200, let json else { throw MetaAuthError(message: "meta didn’t answer the check (http \(status)). try again later.") }
        if let error, json["data"] == nil || json["data"] is NSNull {
            throw MetaAuthError(message: "meta turned the check down (code \((error["code"] as? Int).map(String.init) ?? "-")). try again later.")
        }
        return json
    }
}
