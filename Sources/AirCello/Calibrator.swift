import Foundation

/// Walks the player through five short holds and turns them into a `Calibration`.
public struct Calibrator: Sendable {
    public enum Step: Int, CaseIterable, Sendable { case soft, firm, low, high, open }
    public enum Phase: Equatable, Sendable { case ready, hold, finished }

    /// Time to read and get into position, then time that counts.
    public static let readySeconds = 2.6
    public static let holdSeconds = 2.0

    public private(set) var step = Step.soft
    public private(set) var phase = Phase.ready
    /// Why the current step runs again.
    public private(set) var retry: String?
    public private(set) var result: Calibration?
    private var phaseStarted: Double
    private var muscles: [[Double]] = []
    private var poses: [ArmPose] = []
    private var soft: [Double] = [], firm: [Double] = []
    private var restTwist = 0.0, low = 0.0, high = 0.0

    public init(at time: Double) { phaseStarted = time }

    /// 0 to 1 through the current phase.
    public func progress(at time: Double) -> Double {
        clamp((time - phaseStarted) / (phase == .ready ? Self.readySeconds : Self.holdSeconds))
    }

    public mutating func receive(muscles value: [Double]) { if phase == .hold { muscles.append(value) } }
    public mutating func receive(pose: ArmPose) { if phase == .hold { poses.append(pose) } }

    public mutating func tick(at time: Double) {
        switch phase {
        case .finished: return
        case .ready:
            guard time - phaseStarted >= Self.readySeconds else { return }
            muscles.removeAll(); poses.removeAll()
            phase = .hold
            phaseStarted = time
        case .hold:
            guard time - phaseStarted >= Self.holdSeconds else { return }
            let problem = finishStep()
            retry = problem
            phaseStarted = time
            if problem != nil { phase = .ready }
            else if let next = Step(rawValue: step.rawValue + 1) { step = next; phase = .ready }
            else { phase = .finished }
        }
    }

    private mutating func finishStep() -> String? {
        guard poses.count >= 20, muscles.count >= 20 else { return "too little arrived from the band. once more." }
        let elevation = median(poses.map(\.elevation))
        switch step {
        case .soft:
            soft = middle(muscles)
            restTwist = middleTwist()
        case .firm:
            firm = middle(muscles)
            guard firm.reduce(0, +) > soft.reduce(0, +) * 1.25 else {
                return "that felt almost as loose. press much harder."
            }
        case .low: low = elevation
        case .high:
            high = elevation
            guard high - low >= 15 else { return "your arm was almost as low. lift it higher." }
        case .open:
            let open = middleTwist()
            guard abs(ArmPose.turn(from: restTwist, to: open)) >= 20 else {
                return "that was barely a turn. turn your wrist further."
            }
            result = Calibration(softMuscles: soft, firmMuscles: firm, lowElevation: low, highElevation: high,
                                 restTwist: restTwist, openTwist: open)
        }
        return nil
    }

    private func middle(_ rows: [[Double]]) -> [Double] {
        (0..<(rows.first?.count ?? 0)).map { channel in median(rows.map { $0[channel] }) }
    }

    /// Averages around the first value, so a hold near ±180° doesn't come out as 0°.
    private func middleTwist() -> Double {
        let first = poses[0].twist
        return first + median(poses.map { ArmPose.turn(from: first, to: $0.twist) })
    }

    private func median(_ values: [Double]) -> Double { values.sorted()[values.count / 2] }
}
