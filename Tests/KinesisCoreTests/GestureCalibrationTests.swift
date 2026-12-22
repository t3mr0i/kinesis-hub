import Foundation
import Testing
@testable import KinesisCore

private let left = RecognizedGesture.swipe(.left), right = RecognizedGesture.swipe(.right), up = RecognizedGesture.swipe(.up)
private let tap = RecognizedGesture.tap(.indexTap), double = RecognizedGesture.tap(.indexDoubleTap)

/// Runs a whole round. `answers` gives what the band reports for each try, in seconds after the gesture.
private func round(_ moves: [RecognizedGesture], turnFinger: String? = nil,
                   answers: (RecognizedGesture, Int) -> [(RecognizedGesture, Double)]) -> GestureCalibration {
    var round = GestureCalibration(moves: moves, turnFinger: turnFinger)
    var now = 10.0
    round.start(at: now)
    while round.phase == .moves {
        for (gesture, after) in answers(round.moves[round.moveIndex], round.moveTrials.count) { round.hear(gesture, at: now + after) }
        now += 10
        round.tick(at: now)
    }
    return round
}

@Test func aCleanRoundChangesNothing() {
    let fit = round(GestureCalibration.allMoves) { move, _ in [(move, 0)] }.fit()
    #expect(fit.adjustments == 0 && fit.scores.count == 8)
    #expect(fit.scores.values.allSatisfy { $0.before == 4 && $0.after == 4 && $0.dependable })
    var filter = GestureFilter(fit: fit)
    #expect(filter.apply(left, at: 1) == left && filter.apply(right, at: 1.1) == right)
}

@Test func swappedSwipesAreSwappedBack() {
    let fit = round([left, right, up]) { move, _ in [(move == left ? right : move == right ? left : move, 0)] }.fit()
    #expect(fit.corrections == ["swipe.left": "swipe.right", "swipe.right": "swipe.left"])
    #expect(fit.scores["swipe.left"] == .init(tries: 4, before: 0, after: 4))
    var filter = GestureFilter(fit: fit)
    #expect(filter.apply(left, at: 1) == right && filter.apply(right, at: 2) == left && filter.apply(up, at: 3) == up)
}

@Test func aReportThatAlsoMeansItselfIsLeftAlone() {
    // Up arrives as left, but so does left. Correcting it would break the swipe that works.
    let done = round([left, up]) { _, _ in [(left, 0)] }
    #expect(done.fit().corrections.isEmpty)
    #expect(done.weakMoves == [up])
}

@Test func anEchoIsIgnoredOnlyRightAfterItsGesture() {
    let fit = round([right, tap]) { move, attempt in move == right && attempt < 3 ? [(right, 0), (tap, 0.2)] : [(move, 0)] }.fit()
    #expect(fit.echoes == ["swipe.right": ["tap.indexTap"]])
    var filter = GestureFilter(fit: fit)
    #expect(filter.apply(right, at: 1) == right)
    #expect(filter.apply(tap, at: 1.2) == nil)
    #expect(filter.apply(tap, at: 1.7) == tap)
}

@Test func aDoubleTapThatStartsWithATapStillCountsAndIsNeverSilenced() {
    let fit = round([tap, double]) { move, _ in move == double ? [(tap, 0), (double, 0.2)] : [(tap, 0), (double, 0.3)] }.fit()
    #expect(fit.scores["tap.indexDoubleTap"]?.after == 4)
    #expect(fit.echoes.isEmpty && fit.corrections.isEmpty)
}

@Test func silenceIsAMissAndALinkGapIsNot() {
    var round = GestureCalibration(moves: [left], turnFinger: nil)
    round.start(at: 0)
    round.hold(at: 6)
    round.tick(at: 12)
    #expect(round.moveTrials.isEmpty)
    round.tick(at: 13.1)
    #expect(round.moveTrials.count == 1 && round.moveTrials[0].answer == nil)
    round.hear(left, at: 14)
    round.tick(at: 14.5)
    #expect(round.moveTrials.count == 1)
    round.tick(at: 14.9)
    #expect(round.moveTrials.map(\.hit) == [false, true])
}

@Test func theDialFollowsAComfortableTurn() {
    var done = round([left], turnFinger: "index") { move, _ in [(move, 0)] }
    #expect(done.phase == .turn && done.sensitivity == nil)
    done.turn(by: 5); done.turnEnded()
    #expect(done.turns.isEmpty)
    for _ in 0..<2 { done.turn(by: 40); done.turn(by: 24); done.turn(by: -30); done.turnEnded() }
    #expect(done.phase == .result && done.turns == [64, 64])
    #expect(done.sensitivity == 0.5)
}

@Test func aTapHeldTooLongIsNamedButNeverTurnedIntoAPinch() {
    let held = round([tap, left]) { move, attempt in
        move == tap ? [(.tap(.indexHold), 0), (.tap(.indexHoldRelease), 0.3)] : attempt == 0 ? [(move, 0)] : []
    }
    #expect(held.fit().corrections.isEmpty)
    #expect(held.usualMistake(for: tap) == .tap(.indexHold))
    #expect(held.usualMistake(for: left) == nil)
}

@Test func practicingWeakGesturesKeepsTheRest() {
    let first = round([left, right]) { move, _ in move == right ? [] : [(move, 0)] }
    #expect(first.weakMoves == [right])
    var second = first.practicingWeakMoves(at: 500)
    #expect(second.moves == [right])
    var now = 500.0
    while second.phase == .moves { second.hear(right, at: now); now += 10; second.tick(at: now) }
    let scores = second.fit().scores
    #expect(scores["swipe.left"]?.after == 4 && scores["swipe.right"]?.after == 4 && second.weakMoves.isEmpty)
}

@Test func gestureKeysRoundTrip() {
    for move in SwipeDirection.allCases.map(RecognizedGesture.swipe) + TapGesture.allCases.map(RecognizedGesture.tap) {
        #expect(RecognizedGesture(key: move.key) == move)
    }
    #expect(RecognizedGesture(key: "swipe.sideways") == nil && RecognizedGesture(key: "x") == nil)
}
