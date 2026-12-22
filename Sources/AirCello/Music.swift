import Foundation

public enum Scale: String, CaseIterable, Codable, Identifiable, Sendable {
    case minorPentatonic, majorPentatonic, minor, major
    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .minorPentatonic: "minor, five notes"
        case .majorPentatonic: "major, five notes"
        case .minor: "minor"
        case .major: "major"
        }
    }

    public var isMinor: Bool { self == .minor || self == .minorPentatonic }

    var steps: [Int] {
        switch self {
        case .minorPentatonic: [0, 3, 5, 7, 10]
        case .majorPentatonic: [0, 2, 4, 7, 9]
        case .minor: [0, 2, 3, 5, 7, 8, 10]
        case .major: [0, 2, 4, 5, 7, 9, 11]
        }
    }
}

public struct Chord: Equatable, Sendable {
    public let name: String
    /// Bass, then the triad, as MIDI notes.
    public let notes: [Int]
}

/// Which notes the arm can reach, and which chords go with them.
public struct Tuning: Codable, Equatable, Sendable {
    /// 0 is C, 11 is B.
    public var root: Int
    public var scale: Scale
    /// Shifts the arm's range, not the chords.
    public var octave: Int

    public init(root: Int = 2, scale: Scale = .minorPentatonic, octave: Int = 0) {
        self.root = root
        self.scale = scale
        self.octave = octave
    }

    public static let octaves = -1...1
    public static let noteNames = ["C", "D♭", "D", "E♭", "E", "F", "F♯", "G", "A♭", "A", "B♭", "B"]
    private static let sharpNames = ["C", "C♯", "D", "D♯", "E", "F", "F♯", "G", "G♯", "A", "A♯", "B"]
    private static let flatNames = ["C", "D♭", "D", "E♭", "E", "F", "G♭", "G", "A♭", "A", "B♭", "B"]

    /// Spells a note the way its key does: C♯ in D major, D♭ in A♭ major.
    public func name(_ note: Int) -> String {
        let majorKey = (root + (scale.isMinor ? 3 : 0)) % 12
        let names = [1, 3, 5, 8, 10].contains(majorKey) ? Self.flatNames : Self.sharpNames
        return names[((note % 12) + 12) % 12]
    }

    /// Two octaves from the lowest to the highest reachable note.
    public var ladder: [Int] {
        let lowest = 36 + root + 12 * octave
        return (0..<2).flatMap { octave in scale.steps.map { lowest + 12 * octave + $0 } } + [lowest + 24]
    }

    /// Four chords that sound good in any order.
    public var chords: [Chord] {
        let degrees: [(offset: Int, minor: Bool)] = scale.isMinor
            ? [(0, true), (8, false), (3, false), (10, false)]
            : [(0, false), (7, false), (9, true), (5, false)]
        return degrees.map { degree in
            let pitch = (root + degree.offset) % 12
            let triad = [pitch, pitch + (degree.minor ? 3 : 4), pitch + 7]
            // Keeps every chord in the same register, so changing chords doesn't jump.
            let upper = triad.map { 53 + ((($0 - 53) % 12) + 12) % 12 }.sorted()
            return Chord(name: name(pitch) + (degree.minor ? "m" : ""),
                         notes: [36 + pitch] + upper)
        }
    }
}

/// Snaps the arm's height to a note. A note holds on a little past its border, so a
/// trembling arm between two notes doesn't flutter.
public struct NotePicker: Sendable {
    static let overlap = 0.18
    public private(set) var index: Int?

    public init() {}
    public mutating func reset() { index = nil }

    /// `position` runs from 0 at the bottom to 1 at the top.
    public mutating func pick(_ position: Double, count: Int) -> Int {
        guard count > 1, position.isFinite else { return index ?? 0 }
        let place = min(1, max(0, position)) * Double(count - 1)
        if let index, index < count, abs(place - Double(index)) <= 0.5 + Self.overlap { return index }
        let next = Int(place.rounded())
        index = next
        return next
    }
}
