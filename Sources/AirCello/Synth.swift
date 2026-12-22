import Foundation
import os

/// A bowed string and a soft chord behind it, computed sample by sample.
/// `set` may be called from any thread; `render` belongs to the audio thread.
public final class Synth: @unchecked Sendable {
    private let shared = OSAllocatedUnfairLock(initialState: Sound())
    private let rate: Double
    private var sound = Sound()

    // Smoothed controls.
    private var pitch = 50.0
    private var level = 0.0
    private var pressure = 0.0
    private var openness = 0.3
    private var volume = 0.8
    private var bowedFor = 0.0

    private var phases = [0.0, 0.33, 0.71]
    private var vibratoPhase = 0.0
    private var noise: UInt64 = 0x9E37_79B9_7F4A_7C15
    private var noiseLow = 0.0
    private var string = LowPass()
    private var body: [Resonator]
    private var pad: [PadVoice]
    private var padLeft = LowPass(), padRight = LowPass()

    /// Loudness of the string alone, for the picture.
    private let meter = OSAllocatedUnfairLock(initialState: 0.0)

    public init(sampleRate: Double) {
        rate = sampleRate
        // Air, wood, and bridge resonances of a cello, roughly.
        body = [(98, 5, 0.55), (185, 7, 0.75), (230, 9, 0.5), (420, 6, 0.4), (780, 5, 0.3), (2100, 2.2, 0.45)]
            .map { Resonator(frequency: $0.0, q: $0.1, gain: $0.2, rate: sampleRate) }
        pad = (0..<4).map { PadVoice(index: $0) }
    }

    public func set(_ sound: Sound) { shared.withLock { $0 = sound } }
    public var loudness: Double { meter.withLock { $0 } }

    public func render(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int) {
        // Never waits: if the app is writing right now, the last values do for one more buffer.
        if let latest = shared.withLockIfAvailable({ $0 }) { sound = latest }
        let step = 1 / rate
        func ease(_ seconds: Double) -> Double { 1 - exp(-step / seconds) }
        let pitchEase = ease(0.022), controlEase = ease(0.03), volumeEase = ease(0.05)
        let attack = ease(0.045), release = ease(0.13)
        // Drop out of silence straight onto the note. Only a sounding string slides.
        if sound.bowing, level < 0.01 { pitch = Double(sound.note); bowedFor = 0 }
        var peak = 0.0

        for frame in 0..<frames {
            pitch += (Double(sound.note) - pitch) * pitchEase
            pressure += (sound.pressure - pressure) * controlEase
            openness += (sound.openness - openness) * controlEase
            volume += (sound.volume - volume) * volumeEase
            let target = sound.bowing ? 0.13 + 0.87 * pow(pressure, 1.1) : 0
            level += (target - level) * (sound.bowing ? attack : release)
            if sound.bowing { bowedFor += step }

            var mono = 0.0
            if level > 0.00005 {
                // Like a player: the vibrato starts late and grows with pressure.
                vibratoPhase += 5.4 * step
                if vibratoPhase >= 1 { vibratoPhase -= 1 }
                let depth = (0.06 + 0.16 * pressure) * min(1, max(0, (bowedFor - 0.25) / 0.7))
                let frequency = 440 * pow(2, (pitch + depth * sin(2 * .pi * vibratoPhase) - 69) / 12)
                let saw = 0.6 * wave(0, frequency) + 0.28 * wave(1, frequency * 1.0023) + 0.22 * wave(2, frequency * 0.9975)
                let hiss = random()
                noiseLow += (hiss - noiseLow) * 0.25
                let bow = (hiss - noiseLow) * (0.018 + 0.05 * pressure)
                let cutoff = min(9500, 210 * pow(2, openness * 5.2) + frequency * (0.5 + pressure) + 700 * pressure)
                let bright = string.process(saw + bow, cutoff: cutoff, resonance: 0.7 + 0.9 * openness, rate: rate)
                var wood = 0.0
                for index in body.indices { wood += body[index].process(bright) }
                // Pressing harder drives the string into roughness.
                let drive = 1 + 5 * pressure * pressure
                mono = tanh((bright * 0.75 + wood * 0.9) * drive) / (0.55 + 0.45 * drive) * level
            }

            var l = mono * 0.62, r = mono * 0.62
            var padL = 0.0, padR = 0.0
            for index in pad.indices {
                let target = sound.chordOn && index < sound.chord.count ? sound.chord[index] : nil
                let value = pad[index].next(target: target, rate: rate)
                padL += value * pad[index].left
                padR += value * pad[index].right
            }
            let padCutoff = 520 + 900 * openness
            l += padLeft.process(padL, cutoff: padCutoff, resonance: 0.6, rate: rate) * 0.17
            r += padRight.process(padR, cutoff: padCutoff, resonance: 0.6, rate: rate) * 0.17

            left[frame] = Float(limit(l * volume))
            right[frame] = Float(limit(r * volume))
            peak = max(peak, abs(mono))
        }
        let loudest = peak
        _ = meter.withLockIfAvailable { $0 = loudest }
    }

    /// Clean up to 0.7, then rounds off, and never reaches 1.
    private func limit(_ value: Double) -> Double {
        let size = abs(value)
        guard size > 0.7 else { return value }
        return (value < 0 ? -1 : 1) * (0.7 + 0.28 * tanh((size - 0.7) / 0.28))
    }

    private func wave(_ index: Int, _ frequency: Double) -> Double { saw(&phases[index], frequency / rate) }

    private func random() -> Double {
        noise ^= noise << 13; noise ^= noise >> 7; noise ^= noise << 17
        return Double(Int64(bitPattern: noise)) / Double(Int64.max)
    }
}

/// A sawtooth with its corner rounded, so high notes don't whistle.
private func saw(_ phase: inout Double, _ step: Double) -> Double {
    phase += step
    if phase >= 1 { phase -= 1 }
    var value = 2 * phase - 1
    if phase < step { let t = phase / step; value -= t + t - t * t - 1 }
    else if phase > 1 - step { let t = (phase - 1) / step; value -= t * t + t + t + 1 }
    return value
}

/// State-variable low pass (Zavalishin's form), stable while its cutoff moves.
private struct LowPass {
    private var a = 0.0, b = 0.0
    mutating func process(_ input: Double, cutoff: Double, resonance: Double, rate: Double) -> Double {
        let g = tan(.pi * min(cutoff, rate * 0.45) / rate), k = 1 / resonance
        let high = (input - (k + g) * a - b) / (1 + g * (g + k))
        let band = g * high + a
        a = g * high + band
        let low = g * band + b
        b = g * band + low
        return low
    }
}

private struct Resonator {
    private let b0: Double, a1: Double, a2: Double
    private var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
    init(frequency: Double, q: Double, gain: Double, rate: Double) {
        let w = 2 * .pi * frequency / rate, alpha = sin(w) / (2 * q), a0 = 1 + alpha
        b0 = alpha / a0 * gain; a1 = -2 * cos(w) / a0; a2 = (1 - alpha) / a0
    }
    mutating func process(_ x: Double) -> Double {
        let y = b0 * (x - x2) - a1 * y1 - a2 * y2
        x2 = x1; x1 = x; y2 = y1; y1 = y
        return y
    }
}

/// One chord note. To change notes it dips out, moves, and comes back.
private struct PadVoice {
    let left: Double, right: Double
    private var note = 0
    private var level = 0.0
    private var first: Double, second: Double

    init(index: Int) {
        let place = [0.5, 0.25, 0.75, 0.4][index % 4]
        left = cos(place * .pi / 2); right = sin(place * .pi / 2)
        first = Double(index) * 0.21; second = Double(index) * 0.37 + 0.1
    }

    mutating func next(target: Int?, rate: Double) -> Double {
        if let target, target != note {
            if level < 0.02 { note = target } else { level -= level / (0.035 * rate) }
        } else {
            let goal = target == nil ? 0.0 : 1.0
            level += (goal - level) / ((goal > level ? 0.22 : 0.45) * rate)
        }
        guard level > 0.0001 else { return 0 }
        let step = 440 * pow(2, Double(note - 69) / 12) / rate
        return (saw(&first, step * 1.002) + saw(&second, step * 0.998)) * 0.5 * level
    }
}
