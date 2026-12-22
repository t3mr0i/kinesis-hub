import Foundation

/// The moves a gesture study asks for: some the band knows, and some it has no name for.
public enum StudyMove: String, CaseIterable, Codable, Sendable {
    // "Out" slides the thumb toward the fingertip, "in" toward the palm.
    case indexOut, indexIn, middleOut, middleIn, ringOut, ringIn, fist, open, rest

    /// The finger the thumb slides along.
    public var finger: String? {
        switch self {
        case .indexOut, .indexIn: "index"
        case .middleOut, .middleIn: "middle"
        case .ringOut, .ringIn: "ring"
        case .fist, .open, .rest: nil
        }
    }

    /// The swipe the band would call this. On a right hand the fingertips point left.
    public func swipe(on hand: BandHand) -> SwipeDirection? {
        switch self {
        case .indexOut, .middleOut, .ringOut: hand == .right ? .left : .right
        case .indexIn, .middleIn, .ringIn: hand == .right ? .right : .left
        case .fist, .open, .rest: nil
        }
    }
}

/// The order and the timing of a study. Every block asks for every move once, shuffled, so a
/// slow change such as a warming arm or a slipping band can't pass for a difference between moves.
public struct GestureStudy: Sendable {
    public enum Phase: Equatable, Sendable { case ready, running, paused, finished }
    public struct Cue: Codable, Equatable, Sendable {
        public let move: StudyMove
        public let block: Int
        /// When the move was asked for, on the Mac's clock.
        public let at: Double
        public init(move: StudyMove, block: Int, at: Double) { self.move = move; self.block = block; self.at = at }
    }

    public static let blocks = 8
    /// Seconds to see the move, then to do it, then to let go.
    public static let prepare = 1.2, act = 1.3, relax = 0.6
    public static var cueLength: Double { prepare + act + relax }

    public let order: [StudyMove]
    public private(set) var phase = Phase.ready
    public private(set) var index = 0
    public private(set) var cues: [Cue] = []
    private var cueBegan = 0.0

    public init(blocks: Int = GestureStudy.blocks) {
        var generator = SystemRandomNumberGenerator()
        self.init(blocks: blocks, using: &generator)
    }

    public init(blocks: Int, using generator: inout some RandomNumberGenerator) {
        var order: [StudyMove] = []
        for _ in 0..<blocks {
            var block = StudyMove.allCases.shuffled(using: &generator)
            // The same move twice in a row would run together.
            if block.first == order.last { block.swapAt(0, block.count - 1) }
            order += block
        }
        self.order = order
    }

    public var move: StudyMove? { phase == .ready || phase == .finished ? nil : order[index] }
    public var secondsLeft: Double { Double(order.count - index) * Self.cueLength }

    public mutating func start(at time: Double) {
        guard phase == .ready || phase == .paused else { return }
        phase = .running
        cueBegan = time
    }

    /// Stops the clock. The move under way is asked for again afterwards.
    public mutating func pause() {
        guard phase == .running else { return }
        if cues.count > index { cues.removeLast() }
        phase = .paused
    }

    /// True while the move is to be done, not just shown.
    public func acting(at time: Double) -> Bool {
        phase == .running && (Self.prepare..<(Self.prepare + Self.act)).contains(time - cueBegan)
    }

    public mutating func tick(at time: Double) {
        guard phase == .running else { return }
        let elapsed = time - cueBegan
        if elapsed >= Self.prepare, cues.count == index {
            cues.append(Cue(move: order[index], block: index / StudyMove.allCases.count, at: time))
        }
        guard elapsed >= Self.cueLength else { return }
        index += 1
        cueBegan = time
        if index == order.count { phase = .finished }
    }
}

/// One move as the muscles showed it, ready to compare with others.
public struct StudyTrial: Codable, Equatable, Sendable {
    public let move: StudyMove
    public let block: Int
    public let features: [Double]
    /// The first thing the band itself recognized in this time, as a gesture's key.
    public let heard: String?
    public init(move: StudyMove, block: Int, features: [Double], heard: String?) {
        self.move = move; self.block = block; self.features = features; self.heard = heard
    }
}

public enum StudySignal {
    /// The features' layout. A saved study with another one can't be compared.
    public static let version = 1
    static let channels = EMGBatch.channelCount
    /// Samples on each side of the running mean that is taken off: slower drift than muscle goes.
    static let reach = 20
    /// How long a move is taken to last, inside the time it was asked for.
    static let span = 0.5
    /// A reaction takes at least this long, and the move may end a little late.
    static let earliest = 0.15, latest = 1.6

    /// What the muscles did in the time after `start`, on the band's clock in seconds. Nil when
    /// too much of it was lost on the way. The same steps for every move, rest included.
    public static func features(_ batches: ArraySlice<EMGBatch>, start: Double) -> [Double]? {
        // Stretches of the signal. A busy link drops single batches all the time, often every
        // fourth, so a short gap is bridged and only a long one starts a new stretch.
        var runs: [(times: [Double], values: [Double])] = []
        var last: EMGBatch?
        let step = EMGBatch.sampleIntervalUs / 1_000_000
        for batch in batches {
            let time = Double(batch.timestampUs) / 1_000_000
            guard time >= start + earliest - 0.05, time <= start + latest + 0.05 else { continue }
            if last.map({ batch.sequence <= $0.sequence || batch.sequence - $0.sequence > 4 }) ?? true { runs.append(([], [])) }
            runs[runs.count - 1].times += (0..<EMGBatch.sampleCount).map { time + Double($0) * step }
            runs[runs.count - 1].values += batch.values.map(Double.init)
            last = batch
        }
        // Row by row, one value per electrode: the signal without drift, and its change from the
        // row before. `energy` adds up the change, so any stretch of it is one subtraction.
        var times: [Double] = [], signal: [Double] = [], change: [Double] = [], energy = [0.0]
        for run in runs {
            let count = run.times.count
            guard count > 2 * reach + 1 else { continue }
            var sums = Array(repeating: 0.0, count: channels), before = sums, row = sums
            for index in 0..<(2 * reach * channels) { sums[index % channels] += run.values[index] }
            for index in reach..<(count - reach) {
                var moved = 0.0
                for channel in 0..<channels {
                    sums[channel] += run.values[(index + reach) * channels + channel]
                    row[channel] = run.values[index * channels + channel] - sums[channel] / Double(2 * reach + 1)
                    sums[channel] -= run.values[(index - reach) * channels + channel]
                    moved += (row[channel] - before[channel]) * (row[channel] - before[channel])
                }
                // A step across a gap is no change the muscle made.
                if index > reach, run.times[index] - run.times[index - 1] < 1.5 * step {
                    times.append(run.times[index])
                    signal += row
                    for channel in 0..<channels { change.append(row[channel] - before[channel]) }
                    energy.append(energy[energy.count - 1] + moved)
                }
                before = row
            }
        }
        guard Double(times.count) * step >= 0.35 * (latest - earliest) else { return nil }
        func rows(_ from: Double, _ to: Double) -> Range<Int> { first(from, in: times)..<first(to, in: times) }

        // The half second with the most going on.
        var best: (from: Double, value: Double)?
        for from in stride(from: start + earliest, through: start + latest - span, by: 0.05) {
            let inside = rows(from, from + span)
            guard Double(inside.count) * step >= 0.35 * span else { continue }
            let value = (energy[inside.upperBound] - energy[inside.lowerBound]) / Double(inside.count)
            if value > best?.value ?? -1 { best = (from, value) }
        }
        guard let from = best?.from else { return nil }
        let whole = rows(from, from + span)
        func together(_ data: [Double], _ rows: Range<Int>, _ first: Int, _ second: Int) -> Double {
            var sum = 0.0
            for row in rows { sum += data[row * channels + first] * data[row * channels + second] }
            return sum
        }
        func power(_ data: [Double], _ rows: Range<Int>, _ channel: Int) -> Double {
            log(together(data, rows, channel, channel) / Double(max(1, rows.count)) + 1)
        }
        var features: [Double] = []
        // How strongly each electrode saw it, in the first half and in the second.
        for half in [rows(from, from + span / 2), rows(from + span / 2, from + span)] {
            let used = half.count > 40 ? half : whole
            features += (0..<channels).map { power(signal, used, $0) }
        }
        // The same for its faster part, and which electrodes moved together.
        features += (0..<channels).map { power(change, whole, $0) }
        let squares = (0..<channels).map { together(signal, whole, $0, $0) + 1 }
        for first in 0..<channels {
            for second in (first + 1)..<channels {
                let shared = together(signal, whole, first, second) / (squares[first] * squares[second]).squareRoot()
                features.append(atanh(max(-0.99, min(0.99, shared))))
            }
        }
        return features
    }

    /// The first place in sorted times that is not before `time`.
    private static func first(_ time: Double, in times: [Double]) -> Int {
        var low = 0, high = times.count
        while low < high {
            let middle = (low + high) / 2
            if times[middle] < time { low = middle + 1 } else { high = middle }
        }
        return low
    }

    /// Cuts a recording into its moves. `arrivals` are when each batch reached the Mac: the
    /// quickest one says how the two clocks relate, however late the others came.
    public static func trials(cues: [GestureStudy.Cue], batches: [EMGBatch], arrivals: [Double],
                              heard: [(key: String, timestampUs: UInt64)]) -> [StudyTrial] {
        guard let offset = zip(batches, arrivals).map({ $1 - Double($0.timestampUs) / 1_000_000 }).min() else { return [] }
        var from = batches.startIndex
        return cues.compactMap { cue in
            let start = cue.at - offset
            while from < batches.endIndex, Double(batches[from].timestampUs) / 1_000_000 < start { from += 1 }
            var to = from
            while to < batches.endIndex, Double(batches[to].timestampUs) / 1_000_000 <= start + latest + 0.1 { to += 1 }
            guard let features = features(batches[from..<to], start: start) else { return nil }
            let answer = heard.first { (start...(start + GestureStudy.act + 0.7)).contains(Double($0.timestampUs) / 1_000_000) }
            return StudyTrial(move: cue.move, block: cue.block, features: features, heard: answer?.key)
        }
    }
}

/// Tells classes apart by how far a sample is from each class's middle, measured in the spread
/// all classes share. That spread is pulled toward an even one, because few tries must do.
struct SharedSpreadClassifier {
    private let classes: [String]
    private let center: [Double], scale: [Double]
    private let weights: [[Double]], bias: [Double]

    init?(_ samples: [(features: [Double], label: String)], shrinkage: Double = 0.4) {
        guard let size = samples.first?.features.count else { return nil }
        let groups = Dictionary(grouping: samples, by: \.label)
        guard groups.count > 1, samples.count > groups.count else { return nil }
        let center = (0..<size).map { index in samples.reduce(0) { $0 + $1.features[index] } / Double(samples.count) }
        let scale = (0..<size).map { index in
            max(1e-6, (samples.reduce(0) { $0 + pow($1.features[index] - center[index], 2) } / Double(samples.count)).squareRoot())
        }
        func even(_ features: [Double]) -> [Double] { (0..<size).map { (features[$0] - center[$0]) / scale[$0] } }
        classes = groups.keys.sorted()
        var means: [[Double]] = []
        var spread = Array(repeating: Array(repeating: 0.0, count: size), count: size)
        for name in classes {
            let rows = groups[name]!.map { even($0.features) }
            let mean = (0..<size).map { index in rows.reduce(0) { $0 + $1[index] } / Double(rows.count) }
            means.append(mean)
            for row in rows {
                let off = (0..<size).map { row[$0] - mean[$0] }
                for i in 0..<size { for j in 0...i { spread[i][j] += off[i] * off[j] } }
            }
        }
        let freedom = Double(samples.count - groups.count)
        let average = (0..<size).reduce(0) { $0 + spread[$1][$1] } / freedom / Double(size)
        for i in 0..<size {
            for j in 0...i { spread[i][j] *= (1 - shrinkage) / freedom }
            spread[i][i] += shrinkage * average + 1e-9
        }
        // Cholesky, in place.
        for i in 0..<size {
            for j in 0...i {
                var sum = spread[i][j]
                for k in 0..<j { sum -= spread[i][k] * spread[j][k] }
                if i == j { guard sum > 0 else { return nil }; spread[i][i] = sum.squareRoot() } else { spread[i][j] = sum / spread[j][j] }
            }
        }
        weights = means.map { mean in
            var x = mean
            for i in 0..<size { for k in 0..<i { x[i] -= spread[i][k] * x[k] }; x[i] /= spread[i][i] }
            for i in stride(from: size - 1, through: 0, by: -1) { for k in (i + 1)..<max(i + 1, size) { x[i] -= spread[k][i] * x[k] }; x[i] /= spread[i][i] }
            return x
        }
        bias = zip(weights, means).map { weight, mean in -0.5 * zip(weight, mean).reduce(0) { $0 + $1.0 * $1.1 } }
        self.center = center; self.scale = scale
    }

    /// The closest class, among those that `allowed` lets in.
    func label(_ features: [Double], among allowed: (String) -> Bool) -> String? {
        let row = features.indices.map { (features[$0] - center[$0]) / scale[$0] }
        let scores = classes.indices.filter { allowed(classes[$0]) }.map { index in
            (classes[index], bias[index] + zip(weights[index], row).reduce(0) { $0 + $1.0 * $1.1 })
        }
        return scores.max { $0.1 < $1.1 }?.0
    }
}

/// What a study found out.
public struct StudyResult: Codable, Equatable, Sendable {
    public struct Score: Codable, Equatable, Sendable {
        public let right: Int
        public let of: Int
        public let choices: Int
        public init(right: Int, of: Int, choices: Int) { self.right = right; self.of = of; self.choices = choices }
        public var share: Double { of == 0 ? 0 : Double(right) / Double(of) }
        /// What guessing would get.
        public var chance: Double { 1 / Double(max(1, choices)) }
        /// Whether guessing would get this many less than once in a hundred studies.
        public var beatsGuessing: Bool {
            guard of > 0, right > 0 else { return false }
            let p = chance
            var term = pow(1 - p, Double(of)), below = 0.0
            for k in 0..<right { below += term; term *= Double(of - k) / Double(k + 1) * p / (1 - p) }
            return 1 - below < 0.01
        }
    }
    /// A swipe's finger, from the muscles alone.
    public let finger: Score
    /// Fist, open hand, or nothing.
    public let hand: Score
    /// Every move against every other.
    public let all: Score
    /// The swipe's finger, by a model that only ever saw earlier rounds.
    public let fingerFromEarlier: Score?
    public let handFromEarlier: Score?
    /// How often each finger's swipes came through on the band by itself, in the right direction.
    public let bandHeard: [String: Score]
    /// Right answers for each move, among all.
    public let moves: [String: Score]
    /// Moves left out because too much of their signal was lost.
    public let lost: Int

    public init(finger: Score, hand: Score, all: Score, fingerFromEarlier: Score?, handFromEarlier: Score?,
                bandHeard: [String: Score], moves: [String: Score], lost: Int) {
        self.finger = finger; self.hand = hand; self.all = all
        self.fingerFromEarlier = fingerFromEarlier; self.handFromEarlier = handFromEarlier
        self.bandHeard = bandHeard; self.moves = moves; self.lost = lost
    }

    public init(trials: [StudyTrial], asked: Int, hand: BandHand, earlier: [[StudyTrial]] = []) {
        let swipes = trials.filter { $0.move.finger != nil }
        let everything = Self.heldOut(trials) { _ in true }
        all = Self.score(everything, choices: StudyMove.allCases.count)
        finger = Self.fingers(Self.heldOut(trials, among: Self.isSwipe))
        self.hand = Self.score(Self.heldOut(trials) { !Self.isSwipe($0) }, choices: 3)
        moves = Dictionary(uniqueKeysWithValues: StudyMove.allCases.map { move in
            (move.rawValue, Self.score(everything.filter { $0.label == move.rawValue }, choices: StudyMove.allCases.count))
        })
        bandHeard = Dictionary(uniqueKeysWithValues: ["index", "middle", "ring"].map { finger in
            let tries = swipes.filter { $0.move.finger == finger }
            let right = tries.filter { trial in trial.heard != nil && trial.heard == trial.move.swipe(on: hand).map { "swipe." + $0.rawValue } }
            return (finger, Score(right: right.count, of: tries.count, choices: 1))
        })
        fingerFromEarlier = Self.carried(from: earlier, to: trials, among: Self.isSwipe).map(Self.fingers)
        handFromEarlier = Self.carried(from: earlier, to: trials) { !Self.isSwipe($0) }.map { Self.score($0, choices: 3) }
        lost = max(0, asked - trials.count)
    }

    typealias Answer = (label: String, answer: String)

    static func isSwipe(_ move: String) -> Bool { StudyMove(rawValue: move)?.finger != nil }

    private static func score(_ answers: [Answer], choices: Int) -> Score {
        Score(right: answers.filter { $0.label == $0.answer }.count, of: answers.count, choices: choices)
    }

    /// Told apart as six swipes, then counted by finger: two directions on one finger look different.
    private static func fingers(_ answers: [Answer]) -> Score {
        func finger(_ move: String) -> String { StudyMove(rawValue: move)?.finger ?? move }
        return score(answers.map { (finger($0.label), finger($0.answer)) }, choices: 3)
    }

    private static func ask(_ model: SharedSpreadClassifier, _ samples: [(features: [Double], label: String)],
                            among allowed: (String) -> Bool) -> [Answer] {
        samples.filter { allowed($0.label) }.compactMap { sample in
            model.label(sample.features, among: allowed).map { (sample.label, $0) }
        }
    }

    /// Each block is judged by a model that learned from the other blocks only. It learns from
    /// every move, for the spread they share, and answers with the allowed ones.
    static func heldOut(_ trials: [StudyTrial], among allowed: (String) -> Bool) -> [Answer] {
        Set(trials.map(\.block)).sorted().flatMap { block -> [Answer] in
            func samples(_ wanted: Bool) -> [(features: [Double], label: String)] {
                trials.filter { ($0.block == block) == wanted }.map { ($0.features, $0.move.rawValue) }
            }
            return SharedSpreadClassifier(samples(false)).map { ask($0, samples(true), among: allowed) } ?? []
        }
    }

    /// Learned on earlier rounds, judged on this one. Each round is measured from its own middle,
    /// because a band put on again sits a little differently. That uses no answers.
    static func carried(from earlier: [[StudyTrial]], to trials: [StudyTrial], among allowed: (String) -> Bool) -> [Answer]? {
        func level(_ round: [StudyTrial]) -> [(features: [Double], label: String)] {
            guard let size = round.first?.features.count else { return [] }
            let count = Double(round.count)
            let middle = (0..<size).map { index in round.reduce(0) { $0 + $1.features[index] } / count }
            let spread = (0..<size).map { index in
                max(1e-6, (round.reduce(0) { $0 + pow($1.features[index] - middle[index], 2) } / count).squareRoot())
            }
            return round.map { trial in ((0..<size).map { (trial.features[$0] - middle[$0]) / spread[$0] }, trial.move.rawValue) }
        }
        let known = earlier.flatMap(level), now = level(trials)
        guard !now.isEmpty, known.first?.features.count == now[0].features.count, let model = SharedSpreadClassifier(known) else { return nil }
        return ask(model, now, among: allowed)
    }
}
