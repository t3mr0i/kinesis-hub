import Foundation

/// Reads pressing and turning without any fitting: both are measured from how the hand was
/// when the note began. That also survives a band that sits a little differently today.
public struct HandFeel: Sendable {
    /// Where a note starts, so there is room both ways.
    public static let startPressure = 0.35
    public static let startOpenness = 0.4
    /// Degrees of wrist turn from the start to fully bright, or fully dark.
    static let turnRange = 40.0
    /// The first moments of a pinch are a burst of muscle, not yet a grip.
    private static let settle = 0.18, measured = 0.32

    private var rest: [Double] = []
    /// The log of the grip notes usually start with.
    private var usual: Double?
    private var beganAt: Double?
    private var starts: [Double] = []
    private var startTwist: Double?

    public init() {}

    public mutating func noteBegan(at time: Double) {
        beganAt = time
        starts = []
        startTwist = nil
    }

    public mutating func noteEnded() { beganAt = nil }

    /// 0 to 1. Twice the usual grip adds about a third.
    public mutating func pressure(_ muscles: [Double], at time: Double) -> Double {
        if rest.count != muscles.count { rest = muscles }
        guard let beganAt else {
            // Falls quickly to a calmer hand and rises slowly, so a pinch on its way hardly counts.
            for index in rest.indices {
                rest[index] += (muscles[index] - rest[index]) * (muscles[index] < rest[index] ? 0.05 : 0.002)
            }
            return Self.startPressure
        }
        var effort = 0.0, calm = 0.0
        for index in muscles.indices {
            effort += max(0, muscles[index] * muscles[index] - rest[index] * rest[index])
            calm += rest[index] * rest[index]
        }
        let grip = log2(max(1e-6, effort.squareRoot() + 0.3 * calm.squareRoot()))
        let age = time - beganAt
        if age < Self.settle { return Self.startPressure }
        if age < Self.measured { starts.append(grip) }
        else if !starts.isEmpty {
            let start = starts.sorted()[starts.count / 2]
            starts = []
            // Leans on this note, and remembers a little of the earlier ones.
            usual = usual.map { $0 + (start - $0) * 0.6 } ?? start
        }
        guard starts.isEmpty, let usual else { return Self.startPressure }
        return clamp(Self.startPressure + 0.36 * (grip - usual))
    }

    /// 0 dark to 1 bright. Turning outward counts down in `twist` on either wrist.
    public mutating func openness(_ pose: ArmPose) -> Double {
        guard beganAt != nil else { return Self.startOpenness }
        guard let startTwist else { self.startTwist = pose.twist; return Self.startOpenness }
        let outward = -ArmPose.turn(from: startTwist, to: pose.twist) / Self.turnRange
        return clamp(Self.startOpenness + outward * (outward > 0 ? 1 - Self.startOpenness : Self.startOpenness))
    }
}
