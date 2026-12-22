import Foundation

/// What the band says about itself while it connects (`DeviceInfoResp`): its firmware and
/// serial number. Field numbers from band-core (896kb, MIT). The serial names one person's
/// band, so it stays out of every description and never reaches a log.
public struct BandDeviceInfo: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// The source revision the firmware was built from, such as `1182cad10349+`.
    public let revision: String
    /// The version Meta counts updates in, such as `1054928927`. Empty when the band leaves it out.
    public let version: String
    public let hardware: String
    public let serial: String

    public init(revision: String, version: String, hardware: String = "", serial: String) {
        self.revision = revision
        self.version = version
        self.hardware = hardware
        self.serial = serial
    }

    /// Finds the info inside an RPC response: the nested message with a printable serial
    /// (field 6) and a revision (field 2).
    init?(response: ProtoFields) {
        guard let found = Self.find(response, depth: 0) else { return nil }
        self = found
    }

    private static func find(_ fields: ProtoFields, depth: Int) -> BandDeviceInfo? {
        if let serial = fields.text(6), (4...64).contains(serial.utf8.count),
           serial.unicodeScalars.allSatisfy({ $0.isASCII && CharacterSet.alphanumerics.contains($0) }),
           let revision = fields.text(2) {
            return BandDeviceInfo(revision: revision, version: fields.text(3) ?? "",
                                  hardware: fields.text(4) ?? "", serial: serial)
        }
        guard depth < 3 else { return nil }
        for bytes in fields.nested {
            if let inner = try? ProtoFields(bytes), let found = find(inner, depth: depth + 1) { return found }
        }
        return nil
    }

    public var description: String { "BandDeviceInfo(revision: \(revision), version: \(version), hardware: \(hardware))" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["revision": revision, "version": version, "hardware": hardware]) }
}
