import Foundation
import Testing
@testable import KinesisCore

/// The same numbers every run.
struct Seeded: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// Runs a whole study and makes up its signal. Each move gets its own strength per electrode
/// when `differs`, and the same one otherwise. The band's clock starts at an unrelated time.
func madeUpStudy(seed: UInt64, differs: Bool, dropping: Double = 0, blocks: Int = 8) throws
    -> (study: GestureStudy, batches: [EMGBatch], arrivals: [Double]) {
    var random = Seeded(state: seed)
    var study = GestureStudy(blocks: blocks, using: &random)
    var now = 5000.0
    study.start(at: now)
    while study.phase != .finished { now += 0.02; study.tick(at: now) }
    let bandStart = 77.0, macStart = 5000.0
    var batches: [EMGBatch] = [], arrivals: [Double] = []
    let step = EMGBatch.durationUs / 1_000_000
    var cue = 0
    for sequence in 0..<Int((now + 1 - macStart) / step) {
        let host = macStart + Double(sequence) * step
        while cue + 1 < study.cues.count, study.cues[cue + 1].at <= host { cue += 1 }
        let current = study.cues[cue], into = host - current.at
        let place = differs ? StudyMove.allCases.firstIndex(of: current.move)! : 0
        let active = (0.35...0.9).contains(into)
        if Double.random(in: 0..<1, using: &random) < dropping { continue }
        var bytes = Data()
        for _ in 0..<EMGBatch.sampleCount {
            for channel in 0..<EMGBatch.channelCount {
                // Rest is move 8 and stays quiet; the others each lead on another electrode.
                let strength = active && place != 8 ? (channel == place ? 900.0 : 300) : 60
                let noise = Double(random.next() >> 32) / Double(UInt32.max) * 2 - 1
                let value = UInt16(32768 + strength * noise)
                bytes.append(UInt8(truncatingIfNeeded: value)); bytes.append(UInt8(value >> 8))
            }
        }
        let payload = BandWire.field(1, UInt64(sequence + 1)) + BandWire.field(2, UInt64((bandStart + Double(sequence) * step) * 1_000_000)) + BandWire.field(3, bytes)
        batches.append(try EMGBatch(payload: payload, configuration: .observed))
        // Most batches come late, some hardly at all.
        arrivals.append(host + 0.004 + (sequence.isMultiple(of: 5) ? 0 : Double.random(in: 0...0.2, using: &random)))
    }
    return (study, batches, arrivals)
}

@Test func aStudyAsksForEveryMoveOnceInEachBlock() {
    var random = Seeded(state: 3)
    let study = GestureStudy(blocks: 8, using: &random)
    let size = StudyMove.allCases.count
    #expect(study.order.count == 8 * size && study.move == nil)
    for block in 0..<8 { #expect(Set(study.order[(block * size)..<((block + 1) * size)]) == Set(StudyMove.allCases)) }
    #expect(zip(study.order, study.order.dropFirst()).allSatisfy { $0 != $1 })
    #expect(Array(study.order.prefix(size)) != Array(study.order[size..<(2 * size)]))
}

@Test func aPausedMoveIsAskedForAgain() {
    var random = Seeded(state: 4)
    var study = GestureStudy(blocks: 1, using: &random)
    study.start(at: 10)
    study.tick(at: 10.5)
    #expect(study.cues.isEmpty && !study.acting(at: 10.5))
    study.tick(at: 11.3)
    #expect(study.cues.count == 1 && study.acting(at: 11.3))
    study.pause()
    study.tick(at: 60)
    #expect(study.cues.isEmpty && study.phase == .paused && study.index == 0)
    study.start(at: 100)
    study.tick(at: 101.3)
    #expect(study.cues == [.init(move: study.order[0], block: 0, at: 101.3)])
    study.tick(at: 103.2)
    #expect(study.index == 1)
}

@Test func aSwipeOutwardPointsAwayFromTheWearersPalmOnEitherHand() {
    #expect(StudyMove.middleOut.swipe(on: .right) == .left && StudyMove.middleOut.swipe(on: .left) == .right)
    #expect(StudyMove.indexIn.swipe(on: .right) == .right && StudyMove.fist.swipe(on: .right) == nil)
}

/// A study of four rounds, scored. The link drops batches: a few, or as many as a busy one does.
private func scored(_ differs: Bool, seed: UInt64, dropping: Double = 0.02, earlier: [[StudyTrial]] = []) throws -> (StudyResult, [StudyTrial]) {
    let made = try madeUpStudy(seed: seed, differs: differs, dropping: dropping, blocks: 4)
    let trials = StudySignal.trials(cues: made.study.cues, batches: made.batches, arrivals: made.arrivals, heard: [])
    return (StudyResult(trials: trials, asked: made.study.order.count, hand: .right, earlier: earlier), trials)
}

@Test func movesThatDifferAreToldApartNowAndInTheNextRound() throws {
    let (clear, first) = try scored(true, seed: 1)
    #expect(clear.lost == 0 && clear.finger.of == 24 && clear.hand.of == 12 && clear.all.of == 36)
    #expect(clear.finger.share > 0.85 && clear.hand.share > 0.85 && clear.all.share > 0.85)
    #expect(clear.finger.beatsGuessing && clear.hand.beatsGuessing && clear.fingerFromEarlier == nil)
    let (later, _) = try scored(true, seed: 5, dropping: 0.35, earlier: [first])
    #expect(try later.lost == 0 && #require(later.fingerFromEarlier).share > 0.85 && #require(later.handFromEarlier).share > 0.85)
}

/// The judge must not see the answers: over many studies with nothing to tell, it is right as
/// often as guessing, and hardly ever claims more.
@Test func movesThatDoNotDifferAreNotToldApart() {
    var random = Seeded(state: 7)
    var right = [0, 0, 0], of = [0, 0, 0], claims = 0
    for _ in 0..<60 {
        let trials = (0..<4).flatMap { block in
            StudyMove.allCases.map { move in
                StudyTrial(move: move, block: block, features: (0..<8).map { _ in Double(random.next() >> 40) }, heard: nil)
            }
        }
        let result = StudyResult(trials: trials, asked: 36, hand: .right)
        for (place, score) in [result.finger, result.hand, result.all].enumerated() {
            right[place] += score.right
            of[place] += score.of
            claims += score.beatsGuessing ? 1 : 0
        }
    }
    for (place, chance) in [1.0 / 3, 1.0 / 3, 1.0 / 9].enumerated() { #expect(abs(Double(right[place]) / Double(of[place]) - chance) < 0.05) }
    #expect(claims <= 9)
}

@Test func aMoveWithTooLittleSignalIsLeftOutAndNotGuessed() throws {
    let made = try madeUpStudy(seed: 6, differs: true, blocks: 2)
    let lost = made.study.cues[3].at
    let kept = zip(made.batches, made.arrivals).filter { !(lost...(lost + 2)).contains($1) }
    let trials = StudySignal.trials(cues: made.study.cues, batches: kept.map(\.0), arrivals: kept.map(\.1), heard: [])
    #expect(trials.count == 17 && !trials.contains { $0.move == made.study.cues[3].move && $0.block == 0 })
    #expect(StudyResult(trials: trials, asked: 18, hand: .right).lost == 1)
}

@Test func theBandsOwnAnswerBelongsToTheMoveItCameIn() throws {
    let made = try madeUpStudy(seed: 7, differs: true, blocks: 1)
    // The band answers half a second into every swipe, always with "left".
    let heard = made.study.cues.filter { $0.move.finger != nil }.map { cue in
        (key: "swipe.left", timestampUs: UInt64((cue.at + 0.5 - 5000 + 77) * 1_000_000))
    }
    let trials = StudySignal.trials(cues: made.study.cues, batches: made.batches, arrivals: made.arrivals, heard: heard)
    #expect(trials.allSatisfy { ($0.heard != nil) == ($0.move.finger != nil) })
    let result = StudyResult(trials: trials, asked: 9, hand: .right)
    #expect(result.bandHeard["middle"] == .init(right: 1, of: 2, choices: 1))
}

@Test func onlyAClearResultCountsAsBetterThanGuessing() {
    #expect(!StudyResult.Score(right: 16, of: 48, choices: 3).beatsGuessing)
    #expect(!StudyResult.Score(right: 22, of: 48, choices: 3).beatsGuessing)
    #expect(StudyResult.Score(right: 26, of: 48, choices: 3).beatsGuessing)
    #expect(!StudyResult.Score(right: 0, of: 0, choices: 3).beatsGuessing)
}
