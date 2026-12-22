import Compression
import CryptoKit
import Foundation

/// Why a downloaded package was turned down before anything went to the band.
public enum FirmwarePackageError: Error, Sendable, Equatable {
    case damaged
    /// Unpacked fine, but it doesn't say what Meta's offer said.
    case mismatched
}

/// The package Meta hands out: a zip with `manifest.json` and the items it lists. The items stay
/// encrypted. Only the band can open them, and it checks Meta's signature itself.
/// The manifest's shape is from air-gestures-android's `firmware.rs` (896kb, MIT).
public struct FirmwarePackage: Sendable {
    public let version: UInt64
    public let keyID: UInt64
    public let firmware: Data
    public let models: Data?

    private struct Manifest: Decodable {
        struct Item: Decodable {
            let path: String
            let size: Int
            let digest: String
            let version: UInt64
            let item_type: Int
        }
        let items: [Item]
        let kek_version: UInt64
    }

    /// Reads the zip and checks every item's size and SHA-256 against the manifest.
    public init(archive: Data) throws {
        let zip = try ZipArchive(archive)
        guard let manifest = try? JSONDecoder().decode(Manifest.self, from: zip.file("manifest.json")),
              let version = manifest.items.first?.version,
              manifest.items.allSatisfy({ $0.version == version }) else { throw FirmwarePackageError.damaged }
        var found: [Int: Data] = [:]
        for item in manifest.items {
            let data = try zip.file(item.path)
            // 1 is the firmware, 2 the models. An item this version doesn't know may matter, so it stops here.
            guard [1, 2].contains(item.item_type), found[item.item_type] == nil, !data.isEmpty,
                  data.count == item.size, data.sha256Hex == item.digest.lowercased() else {
                throw FirmwarePackageError.damaged
            }
            found[item.item_type] = data
        }
        guard let firmware = found[1] else { throw FirmwarePackageError.damaged }
        self.version = version
        self.firmware = firmware
        models = found[2]
        keyID = manifest.kek_version
    }

    public func plan(wrappedKey: Data?) -> FirmwarePlan {
        FirmwarePlan(version: version, firmware: firmware, models: models, keyID: keyID, wrappedKey: wrappedKey)
    }
}

extension Data {
    var md5: Data { Data(Insecure.MD5.hash(data: self)) }
    public var sha256Hex: String { SHA256.hash(data: self).map { String(format: "%02x", $0) }.joined() }
}

/// Just enough of a zip reader for a firmware package: stored and deflated files, no zip64.
struct ZipArchive {
    private struct Entry { let method: Int, packed: Int, size: Int, header: Int }
    private let bytes: Data
    private var entries: [String: Entry] = [:]
    /// Far above any band firmware. A header that claims more is not one.
    private static let largest = 128 << 20

    init(_ archive: Data) throws {
        bytes = Data(archive)
        // The directory's end record is 22 bytes plus a comment, at the very end.
        let last = bytes.count - 22
        guard last >= 0, let end = stride(from: last, through: Swift.max(0, last - 0xffff), by: -1)
            .first(where: { read($0, 4) == 0x06054b50 }),
              let count = read(end + 10, 2), var at = read(end + 16, 4) else { throw FirmwarePackageError.damaged }
        for _ in 0..<count {
            guard read(at, 4) == 0x02014b50, let method = read(at + 10, 2), let packed = read(at + 20, 4),
                  let size = read(at + 24, 4), let nameLength = read(at + 28, 2), let extra = read(at + 30, 2),
                  let comment = read(at + 32, 2), let header = read(at + 42, 4),
                  let name = slice(at + 46, nameLength).flatMap({ String(data: $0, encoding: .utf8) }) else {
                throw FirmwarePackageError.damaged
            }
            entries[name] = Entry(method: method, packed: packed, size: size, header: header)
            at += 46 + nameLength + extra + comment
        }
    }

    func file(_ name: String) throws -> Data {
        guard let entry = entries[name], entry.size <= Self.largest, read(entry.header, 4) == 0x04034b50,
              let nameLength = read(entry.header + 26, 2), let extra = read(entry.header + 28, 2),
              let packed = slice(entry.header + 30 + nameLength + extra, entry.packed) else {
            throw FirmwarePackageError.damaged
        }
        switch entry.method {
        case 0 where entry.packed == entry.size: return packed
        case 8 where entry.size > 0 && entry.packed > 0:
            var output = Data(count: entry.size)
            let written = output.withUnsafeMutableBytes { target in
                packed.withUnsafeBytes { source in
                    compression_decode_buffer(target.bindMemory(to: UInt8.self).baseAddress!, entry.size,
                                              source.bindMemory(to: UInt8.self).baseAddress!, entry.packed,
                                              nil, COMPRESSION_ZLIB)
                }
            }
            guard written == entry.size else { throw FirmwarePackageError.damaged }
            return output
        default: throw FirmwarePackageError.damaged
        }
    }

    private func slice(_ offset: Int, _ count: Int) -> Data? {
        guard offset >= 0, count >= 0, offset <= bytes.count - count else { return nil }
        return Data(bytes[offset..<offset + count])
    }

    /// A little-endian number.
    private func read(_ offset: Int, _ count: Int) -> Int? {
        slice(offset, count)?.reversed().reduce(0) { $0 << 8 | Int($1) }
    }
}
