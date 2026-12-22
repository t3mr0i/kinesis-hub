import Foundation
import KinesisCore

/// Everything the synth needs to know, in one value.
public struct Sound: Equatable, Sendable {
    /// MIDI note of the string.
    public var note = 50
    public var bowing = false
    /// 0 to 1: how hard the hand presses.
    public var pressure = 0.35
    /// 0 to 1: how far the wrist is turned open.
    public var openness = 0.3
    public var chord: [Int] = []
    public var chordOn = false
    public var volume = 0.8
    public init() {}
}

/// Turns gestures, arm, and muscles into sound. Holds no clock and no hardware.
public struct Performer: Sendable {
    public var tuning: Tuning { didSet { if tuning != oldValue { refresh() } } }
    public var volume = 0.8 { didSet { sound.volume = volume } }
    public private(set) var chordIndex = 0
    /// Where the arm is, 0 at the bottom and 1 at the top.
    public private(set) var height = 0.5
    public private(set) var sound = Sound()
    private var picker = NotePicker()
    private var router = GestureRouter()
    private var middleDown = false

    public init(tuning: Tuning = Tuning()) {
        self.tuning = tuning
        refresh()
    }

    public var noteIndex: Int { picker.index ?? 0 }

    private mutating func refresh() {
        picker.reset()
        move(to: height)
        sound.chord = tuning.chords[chordIndex].notes
    }

    public mutating func move(to height: Double) {
        self.height = clamp(height)
        let ladder = tuning.ladder
        sound.note = ladder[picker.pick(self.height, count: ladder.count)]
    }

    public mutating func press(_ pressure: Double) { sound.pressure = clamp(pressure) }
    public mutating func open(_ openness: Double) { sound.openness = clamp(openness) }
    public mutating func bow(_ on: Bool) { sound.bowing = on }
    public mutating func toggleChord() { sound.chordOn.toggle() }

    public mutating func selectChord(_ index: Int) {
        let count = tuning.chords.count
        chordIndex = ((index % count) + count) % count
        sound.chord = tuning.chords[chordIndex].notes
    }

    public mutating func shiftOctave(_ by: Int) {
        tuning.octave = min(Tuning.octaves.upperBound, max(Tuning.octaves.lowerBound, tuning.octave + by))
    }

    /// Nothing sounds and no finger counts as held.
    public mutating func silence() {
        sound.bowing = false
        sound.chordOn = false
        middleDown = false
        router.reset()
    }

    /// Returns true when this message starts a note.
    @discardableResult
    public mutating func gesture(_ message: BandGesture, now: Double) -> Bool {
        if message.finger == "thumb" {
            if case .swipe(let direction)? = router.gesture(from: message, now: now) {
                switch direction {
                case .left: selectChord(chordIndex - 1)
                case .right: selectChord(chordIndex + 1)
                case .up: shiftOctave(1)
                case .down: shiftOctave(-1)
                }
            }
            return false
        }
        // One pinch can be reported twice, raw and derived. Only changes count.
        let ends = message.isRelease || ["tap", "doubletap"].contains(message.action)
            || ["singleTap", "doubleTap"].contains(message.derivedAction)
        // When the other finger takes over, the band makes up this one's release and marks it
        // synthetic. It still ends the note. A made-up press starts none.
        let starts = !ends && !message.synthetic && (message.action == "press" || ["buttonPress", "buttonHold"].contains(message.derivedAction))
        switch message.finger {
        case "index":
            // A late release still ends the note; a late press doesn't start one.
            if ends { sound.bowing = false }
            else if starts, !sound.bowing, now - message.receivedAt <= 0.35 { sound.bowing = true; return true }
        case "middle":
            if ends { middleDown = false }
            else if starts, !middleDown {
                middleDown = true
                if now - message.receivedAt <= 0.35 { toggleChord() }
            }
        default: break
        }
        return false
    }
}
