import Foundation
import KinesisCore
import simd

/// How the forearm is held, from the band's orientation quaternion alone.
/// Gravity gives both angles, so neither drifts.
public struct ArmPose: Equatable, Sendable {
    /// Degrees above the horizon.
    public var elevation: Double
    /// Degrees the forearm is twisted around its own axis, −180 to 180.
    public var twist: Double

    public init(elevation: Double, twist: Double) {
        self.elevation = elevation
        self.twist = twist
    }

    /// The quaternion arrives as w, x, y, z and turns the band's frame into a world whose
    /// +z is up. The band's y axis runs along the forearm: toward the hand on a right
    /// wrist, toward the elbow on a left one (docs/cursor-orientation.md).
    public init?(quaternion values: SIMD4<Double>, hand: BandHand) {
        guard (0..<4).allSatisfy({ values[$0].isFinite }),
              (0.9...1.1).contains(simd_length_squared(values)) else { return nil }
        let orientation = simd_normalize(simd_quatd(real: values.x, imag: SIMD3(values.y, values.z, values.w)))
        let up = orientation.inverse.act(SIMD3(0, 0, 1))
        let along = hand == .left ? -up.y : up.y
        elevation = asin(max(-1, min(1, along))) * 180 / .pi
        twist = atan2(up.x, up.z) * 180 / .pi
    }

    /// The short way round from one twist to another.
    public static func turn(from: Double, to: Double) -> Double {
        let difference = (to - from).truncatingRemainder(dividingBy: 360)
        return difference > 180 ? difference - 360 : difference < -180 ? difference + 360 : difference
    }
}

/// How strongly each of the eight electrodes is working, smoothed from the raw signal.
public struct MuscleEnvelope: Sendable {
    /// Drops the electrodes' resting voltage and slow shifts from arm movement.
    private static let highPassHertz = 40.0
    private static let sampleRate = 2048.0
    private var lastInput = [Double](repeating: .nan, count: EMGBatch.channelCount)
    private var lastOutput = [Double](repeating: 0, count: EMGBatch.channelCount)
    private var slow = [Double](repeating: 0, count: EMGBatch.channelCount)
    private var lastTimestamp: UInt64?
    /// All channels together, barely smoothed: shows the moment a muscle starts.
    public private(set) var fast = 0.0

    public init() {}

    public mutating func process(_ batch: EMGBatch) -> [Double] {
        // After a gap the filter would ring on the jump, so it starts over.
        if let lastTimestamp, batch.timestampUs < lastTimestamp || batch.timestampUs - lastTimestamp > 50_000 {
            lastInput = lastInput.map { _ in .nan }
        }
        lastTimestamp = batch.timestampUs
        let pole = exp(-2 * .pi * Self.highPassHertz / Self.sampleRate)
        var total = 0.0
        for channel in 0..<EMGBatch.channelCount {
            var energy = 0.0
            for sample in 0..<EMGBatch.sampleCount {
                let input = Double(batch.values[sample * EMGBatch.channelCount + channel])
                if lastInput[channel].isNaN { lastInput[channel] = input; lastOutput[channel] = 0 }
                let output = pole * (lastOutput[channel] + input - lastInput[channel])
                lastInput[channel] = input
                lastOutput[channel] = output
                energy += output * output
            }
            let level = (energy / Double(EMGBatch.sampleCount)).squareRoot()
            total += level
            // Swells fast, fades a little slower, so the tone breathes instead of crackling.
            let seconds = level > slow[channel] ? 0.06 : 0.14
            slow[channel] += (level - slow[channel]) * (1 - exp(-EMGBatch.durationUs / 1e6 / seconds))
        }
        fast += (total - fast) * (1 - exp(-EMGBatch.durationUs / 1e6 / 0.012))
        return slow
    }
}

/// What the player's arm can do, measured once per fit of the band.
public struct Calibration: Codable, Equatable, Sendable {
    public var softMuscles: [Double]
    public var firmMuscles: [Double]
    public var lowElevation: Double
    public var highElevation: Double
    public var restTwist: Double
    public var openTwist: Double

    public init(softMuscles: [Double], firmMuscles: [Double], lowElevation: Double, highElevation: Double,
                restTwist: Double, openTwist: Double) {
        self.softMuscles = softMuscles
        self.firmMuscles = firmMuscles
        self.lowElevation = lowElevation
        self.highElevation = highElevation
        self.restTwist = restTwist
        self.openTwist = openTwist
    }

    /// 0 with the arm at its lowest, 1 at its highest.
    public func height(_ pose: ArmPose) -> Double {
        clamp((pose.elevation - lowElevation) / max(1, highElevation - lowElevation))
    }

    /// 0 at rest, 1 turned all the way open.
    public func openness(_ pose: ArmPose) -> Double {
        let full = ArmPose.turn(from: restTwist, to: openTwist)
        guard abs(full) > 1 else { return 0 }
        return clamp(ArmPose.turn(from: restTwist, to: pose.twist) / full)
    }

    /// 0 for a loose pinch, 1 for a firm one. Electrodes that tell the two apart count most.
    public func pressure(_ muscles: [Double]) -> Double {
        guard muscles.count == softMuscles.count, muscles.count == firmMuscles.count else { return 0 }
        var along = 0.0, length = 0.0
        for index in muscles.indices {
            let span = firmMuscles[index] - softMuscles[index]
            along += (muscles[index] - softMuscles[index]) * span
            length += span * span
        }
        return length > 0 ? clamp(along / length) : 0
    }
}

func clamp(_ value: Double) -> Double { value.isFinite ? min(1, max(0, value)) : 0 }

/// Measures how long the band takes from the first muscle twitch to the pinch message.
/// Both arrive over the same radio, so the radio's own delay is not in this number.
public struct PinchTiming: Sendable {
    private var history: [(time: Double, level: Double)] = []
    public private(set) var measured: [Double] = []

    public init() {}

    public mutating func muscle(_ level: Double, at time: Double) {
        history.append((time, level))
        if let first = history.first, time - first.time > 1.2 { history.removeFirst() }
    }

    public mutating func pinch(at time: Double) {
        let before = history.filter { (0.45...0.9).contains(time - $0.time) }.map(\.level).sorted()
        let recent = history.filter { (0...0.45).contains(time - $0.time) }
        guard before.count >= 20, let peak = recent.map(\.level).max() else { return }
        let quiet = before[before.count / 2]
        // Without a clear rise out of a calm hand the start is a guess, so it isn't counted.
        guard peak > quiet * 1.6, before[before.count * 9 / 10] < quiet + (peak - quiet) * 0.3,
              let start = recent.first(where: { $0.level > quiet + (peak - quiet) * 0.3 }) else { return }
        measured.append(time - start.time)
        if measured.count > 15 { measured.removeFirst() }
    }

    /// The middle one of the last pinches, once there are enough.
    public var typical: Double? {
        measured.count >= 3 ? measured.sorted()[measured.count / 2] : nil
    }
}
