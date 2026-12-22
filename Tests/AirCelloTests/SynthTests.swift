import Foundation
import Testing
@testable import AirCello

private let rate = 48_000.0

private func render(_ synth: Synth, _ sound: Sound, seconds: Double) -> [Float] {
    synth.set(sound)
    var all: [Float] = []
    var left = [Float](repeating: 0, count: 256), right = left
    for _ in 0..<Int(seconds * rate / 256) {
        synth.render(left: &left, right: &right, frames: 256)
        all += left
    }
    return all
}

private func loudness(_ samples: some Collection<Float>) -> Double {
    (samples.reduce(0) { $0 + Double($1 * $1) } / Double(samples.count)).squareRoot()
}

/// Share of the energy that sits in fast changes: higher sounds brighter.
private func brightness(_ samples: [Float]) -> Double {
    loudness(zip(samples.dropFirst(), samples).map { $0 - $1 }) / loudness(samples)
}

private func frequency(_ samples: [Float], near guess: Double) -> Double {
    let window = Array(samples.suffix(9600))
    let center = rate / guess
    let lags = Int(center * 0.8)...Int(center * 1.25)
    let best = lags.max { a, b in
        func match(_ lag: Int) -> Double { (0..<(window.count - lag)).reduce(0) { $0 + Double(window[$1] * window[$1 + lag]) } / Double(window.count - lag) }
        return match(a) < match(b)
    }!
    return rate / Double(best)
}

private func playing(_ note: Int, pressure: Double = 0.4, openness: Double = 0.4) -> Sound {
    var sound = Sound()
    sound.note = note; sound.bowing = true; sound.pressure = pressure; sound.openness = openness
    return sound
}

@Test(arguments: [38, 50, 62]) func playsTheRightPitch(note: Int) {
    // Short enough that the vibrato hasn't started.
    let samples = render(Synth(sampleRate: rate), playing(note), seconds: 0.25)
    let wanted = 440 * pow(2, Double(note - 69) / 12)
    #expect(abs(1200 * log2(frequency(samples, near: wanted) / wanted)) < 15)
}

@Test func pressureGetsLouderAndTheWristBrighter() {
    let levels = [0.0, 0.5, 1].map { loudness(render(Synth(sampleRate: rate), playing(50, pressure: $0), seconds: 0.8).suffix(20_000)) }
    #expect(levels[0] > 0.01 && levels[1] > levels[0] * 1.3 && levels[2] > levels[1] * 1.15)
    let dark = brightness(render(Synth(sampleRate: rate), playing(50, openness: 0), seconds: 0.8))
    let bright = brightness(render(Synth(sampleRate: rate), playing(50, openness: 1), seconds: 0.8))
    #expect(bright > dark * 1.5)
}

@Test func startsStopsAndNeverClips() {
    let synth = Synth(sampleRate: rate)
    #expect(render(synth, Sound(), seconds: 0.1).allSatisfy { $0 == 0 })
    var sound = playing(74, pressure: 1, openness: 1)
    sound.chord = [38, 57, 62, 65]; sound.chordOn = true; sound.volume = 1
    let loud = render(synth, sound, seconds: 1.5)
    #expect(loud.allSatisfy { $0.isFinite && abs($0) < 1 })
    // The start is quick to hear but doesn't click.
    #expect(loudness(loud[2000..<4000]) > 0.02 && loud.prefix(24).allSatisfy { abs($0) < 0.05 })
    sound.bowing = false; sound.chordOn = false
    #expect(loudness(render(synth, sound, seconds: 5).suffix(2000)) < 0.0005)
}
