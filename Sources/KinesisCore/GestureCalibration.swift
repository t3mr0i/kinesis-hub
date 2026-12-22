import Foundation

public extension RecognizedGesture {
    /// A stable name to save a gesture under, such as "swipe.left" or "tap.indexDoubleTap".
    var key: String {
        switch self {
        case .swipe(let direction): "swipe." + direction.rawValue
        case .tap(let tap): "tap." + tap.rawValue
        }
    }

    init?(key: String) {
        let parts = key.split(separator: ".", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return nil }
        if parts[0] == "swipe", let direction = SwipeDirection(rawValue: parts[1]) { self = .swipe(direction) }
        else if parts[0] == "tap", let tap = TapGesture(rawValue: parts[1]) { self = .tap(tap) }
        else { return nil }
    }

    /// A pinch that is held, or its release. Those belong to the dial and to held shortcuts.
    var isPinch: Bool { if case .tap(let tap) = self { tap.isPinch } else { false } }
}

/// How one wearer's gestures come through on one band. The band recognizes gestures by itself
/// and can't be retrained from here, so this corrects what it reports.
public struct GestureFit: Codable, Equatable, Sendable {
    public struct Score: Codable, Equatable, Sendable {
        public let tries: Int
        /// Right as the band reported them, and right once this fit has corrected them.
        public let before: Int
        public let after: Int
        /// Three in four is dependable enough to assign something to.
        public var dependable: Bool { tries > 0 && after * 4 >= tries * 3 }
    }
    /// What the band reports, and what this wearer means by it.
    public var corrections: [String: String]
    /// Reports that tend to follow a gesture by mistake, by the gesture meant.
    public var echoes: [String: [String]]
    public var scores: [String: Score]
    public var date: Date

    public init(corrections: [String: String] = [:], echoes: [String: [String]] = [:],
                scores: [String: Score] = [:], date: Date = Date()) {
        self.corrections = corrections
        self.echoes = echoes
        self.scores = scores
        self.date = date
    }

    public var adjustments: Int { corrections.count + echoes.count }
}

/// Applies a fit to live gestures.
public struct GestureFilter: Sendable {
    /// How long after a gesture its known echo is still ignored.
    public static let echoWindow = 0.6
    public var fit: GestureFit?
    private var last: (gesture: RecognizedGesture, time: Double)?

    public init(fit: GestureFit? = nil) { self.fit = fit }

    public mutating func apply(_ heard: RecognizedGesture, at time: Double) -> RecognizedGesture? {
        guard let fit, !heard.isPinch else { return heard }
        if let last, time - last.time < Self.echoWindow, fit.echoes[last.gesture.key]?.contains(heard.key) == true { return nil }
        let meant = fit.corrections[heard.key].flatMap(RecognizedGesture.init(key:)) ?? heard
        last = (meant, time)
        return meant
    }
}

/// A guided round: it asks for each gesture a few times, notes what the band reported,
/// and works out the fit from that.
public struct GestureCalibration: Sendable {
    public enum Phase: Equatable, Sendable { case ready, moves, turn, result }
    public struct Trial: Sendable {
        public let asked: RecognizedGesture
        /// What came through, in order, in seconds after the first.
        public var heard: [(gesture: RecognizedGesture, after: Double)] = []

        /// The band may report the first tap of a double tap on its own, so there the double tap
        /// counts wherever it comes. Any other gesture has to come first.
        public var answer: RecognizedGesture? {
            if case .tap(let tap) = asked, tap.action == "doubletap", heard.contains(where: { $0.gesture == asked }) { return asked }
            return heard.first?.gesture
        }
        public var hit: Bool { answer == asked }
    }

    public static let allMoves: [RecognizedGesture] = SwipeDirection.allCases.map { .swipe($0) }
        + [TapGesture.indexTap, .indexDoubleTap, .middleTap, .middleDoubleTap].map { .tap($0) }
    public static let tries = 4
    public static let turnTries = 2
    /// How long to wait for a gesture, longer when it has just been introduced.
    static let patience = 4.0, firstPatience = 7.0
    /// How long to listen for anything that follows a gesture.
    static let settle = 0.8
    /// Turning less than this is a held pinch, not a turn.
    static let smallestTurn = 12.0
    /// Degrees the dial needs at 1× for its full range: 16 steps of 2°.
    static let fullDial = 32.0

    public private(set) var phase = Phase.ready
    public let moves: [RecognizedGesture]
    /// The finger set to turn the dial, if one is.
    public let turnFinger: String?
    public private(set) var moveIndex = 0
    public private(set) var trials: [Trial] = []
    public private(set) var turns: [Double] = []
    /// Kept from an earlier round, for the gestures this one does not repeat.
    private let earlier: [Trial]
    private var current: Trial?
    private var startedAt = 0.0
    private var firstAt: Double?
    private var turned = 0.0, furthest = 0.0

    public init(moves: [RecognizedGesture] = GestureCalibration.allMoves, turnFinger: String?) {
        self.moves = moves
        self.turnFinger = turnFinger
        earlier = []
    }

    private init(repeating moves: [RecognizedGesture], after round: GestureCalibration) {
        self.moves = moves
        turnFinger = nil
        turns = round.turns
        earlier = round.allTrials.filter { !moves.contains($0.asked) }
    }

    private var allTrials: [Trial] { earlier + trials }
    public var move: RecognizedGesture? { phase == .moves ? moves[moveIndex] : nil }
    /// The tries at the gesture being asked for now.
    public var moveTrials: [Trial] { move.map { move in trials.filter { $0.asked == move } } ?? [] }
    /// What has come through in the try under way.
    public var hearing: RecognizedGesture? { current?.answer }

    public mutating func start(at time: Double) {
        guard phase == .ready, !moves.isEmpty else { return }
        phase = .moves
        ask(at: time)
    }

    private mutating func ask(at time: Double) {
        current = Trial(asked: moves[moveIndex])
        startedAt = time
        firstAt = nil
    }

    /// Starts the current try over, when the band could not have been heard.
    public mutating func hold(at time: Double) {
        if phase == .moves { ask(at: time) }
        turned = 0; furthest = 0
    }

    public mutating func hear(_ gesture: RecognizedGesture, at time: Double) {
        guard phase == .moves, current != nil else { return }
        // A release always follows its pinch and says nothing new.
        if case .tap(let tap) = gesture, tap.action == "holdrelease" { return }
        let first = firstAt ?? time
        firstAt = first
        current?.heard.append((gesture, time - first))
    }

    public mutating func tick(at time: Double) {
        guard phase == .moves, let trial = current else { return }
        let patience = moveTrials.isEmpty ? Self.firstPatience : Self.patience
        guard firstAt.map({ time - $0 >= Self.settle }) ?? (time - startedAt >= patience) else { return }
        trials.append(trial)
        if moveTrials.count >= Self.tries { next(at: time) } else { ask(at: time) }
    }

    /// Goes on without the rest of the current gesture, or without the turn.
    public mutating func skip(at time: Double) {
        switch phase {
        case .moves:
            let move = moves[moveIndex]
            trials.removeAll { $0.asked == move }
            next(at: time)
        case .turn: phase = .result
        default: break
        }
    }

    private mutating func next(at time: Double) {
        if moveIndex + 1 < moves.count {
            moveIndex += 1
            ask(at: time)
        } else {
            current = nil
            phase = turnFinger == nil ? .result : .turn
        }
    }

    public mutating func turn(by degrees: Double) {
        guard phase == .turn, degrees.isFinite else { return }
        turned += degrees
        furthest = max(furthest, abs(turned))
    }

    public mutating func turnEnded() {
        guard phase == .turn else { return }
        if furthest >= Self.smallestTurn { turns.append(furthest) }
        turned = 0; furthest = 0
        if turns.count >= Self.turnTries { phase = .result }
    }

    /// The dial sensitivity at which one comfortable turn covers the full range.
    public var sensitivity: Double? {
        guard !turns.isEmpty else { return nil }
        let comfortable = turns.reduce(0, +) / Double(turns.count)
        return min(4, max(0.5, (Self.fullDial / comfortable * 4).rounded() / 4))
    }

    /// Whether anything came through at all.
    public var heardAnything: Bool { allTrials.contains { !$0.heard.isEmpty } }

    public func fit(date: Date = Date()) -> GestureFit {
        let trials = allTrials
        let byMove = Dictionary(grouping: trials, by: \.asked)
        var fit = GestureFit(date: date)

        // A report stands for another gesture only if it is what that gesture nearly always
        // gives, and nearly never means anything else. Anything less would break a gesture that works.
        var heardAs: [RecognizedGesture: [RecognizedGesture: Int]] = [:]
        for trial in trials { if let answer = trial.answer { heardAs[answer, default: [:]][trial.asked, default: 0] += 1 } }
        for (report, meanings) in heardAs where !report.isPinch {
            let total = meanings.values.reduce(0, +)
            for (meant, count) in meanings where meant != report {
                if count >= 3, count * 4 >= 3 * (byMove[meant]?.count ?? 0), count * 4 >= 3 * total {
                    fit.corrections[report.key] = meant.key
                }
            }
        }

        func corrected(_ gesture: RecognizedGesture) -> RecognizedGesture {
            fit.corrections[gesture.key].flatMap(RecognizedGesture.init(key:)) ?? gesture
        }
        for (move, tries) in byMove {
            var counts: [RecognizedGesture: Int] = [:]
            for trial in tries {
                guard let answer = trial.answer, corrected(answer) == move,
                      let place = trial.heard.firstIndex(where: { $0.gesture == answer }) else { continue }
                let answeredAt = trial.heard[place].after
                let followers = trial.heard[(place + 1)...].filter { $0.after - answeredAt < GestureFilter.echoWindow }.map(\.gesture)
                for follower in Set(followers) where !follower.isPinch && corrected(follower) != move && !Self.sameTap(follower, move) {
                    counts[follower, default: 0] += 1
                }
            }
            let echoes = counts.filter { $0.value >= 2 && $0.value * 2 >= tries.count }.map(\.key.key).sorted()
            if !echoes.isEmpty { fit.echoes[move.key] = echoes }
        }

        for (move, tries) in byMove {
            fit.scores[move.key] = .init(tries: tries.count, before: tries.filter(\.hit).count,
                                         after: tries.filter { $0.answer.map(corrected) == move }.count)
        }
        return fit
    }

    /// A tap and a double tap of one finger: ignoring one after the other would break double taps.
    private static func sameTap(_ a: RecognizedGesture, _ b: RecognizedGesture) -> Bool {
        if case .tap(let first) = a, case .tap(let second) = b { first.finger == second.finger } else { false }
    }

    /// What a gesture comes through as when it goes wrong. Nil if it mostly isn't heard at all.
    public func usualMistake(for move: RecognizedGesture) -> RecognizedGesture? {
        let misses = allTrials.filter { $0.asked == move && !$0.hit }
        let counts = Dictionary(grouping: misses.compactMap(\.answer), by: { $0 }).mapValues(\.count)
        guard let most = counts.max(by: { ($0.value, $1.key.key) < ($1.value, $0.key.key) }),
              most.value * 2 >= misses.count else { return nil }
        return most.key
    }

    /// The gestures that still do not come through dependably.
    public var weakMoves: [RecognizedGesture] {
        let scores = fit().scores
        return Self.allMoves.filter { scores[$0.key].map { !$0.dependable } ?? false }
    }

    /// Another round with only the weak gestures. The rest keep what they have.
    public func practicingWeakMoves(at time: Double) -> GestureCalibration {
        var round = GestureCalibration(repeating: weakMoves, after: self)
        round.start(at: time)
        return round
    }
}
