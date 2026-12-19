import Foundation

// MARK: - Deterministic synthetic 4-stem stereo fixture

nonisolated struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    init(_ seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func unit() -> Float { Float(next() >> 40) / Float(1 << 24) }
    mutating func signed() -> Float { unit() * 2 - 1 }
}

/// Generates 4 stereo stems (vocals L/R, drums L/R, bass L/R, other L/R) + dry L/R (10 channels)
/// at `sampleRate`. Non-repeating, spectrally rich, peak < 0.85, dry == exact sum of stems.
func synthTrack(frames: Int, sampleRate: Double, seed: UInt64) -> [[Float]] {
    var rng = SplitMix(seed)
    let tau = 2 * Float.pi / Float(sampleRate)
    let rateInt = Int(sampleRate.rounded())

    var vocalsL = [Float](repeating: 0, count: frames)
    var vocalsR = vocalsL
    var drumsL = vocalsL, drumsR = vocalsL
    var bassL = vocalsL, bassR = vocalsL
    var otherL = vocalsL, otherR = vocalsL

    // Vocals: melodic vibrato lead (distinct upper-mid harmonic content, panned slightly)
    var vPhase: Float = 0, vFreq: Float = 330, vChange = 0
    for i in 0..<frames {
        if i == vChange {
            vFreq = 260 * pow(2, Float(Int(rng.unit() * 20)) / 12)
            vChange = i + rateInt / 8 + Int(rng.unit() * Float(rateInt / 4))
        }
        let vib = 1 + 0.006 * sin(tau * 5.5 * Float(i))
        vPhase += tau * vFreq * vib
        if vPhase > 2 * .pi { vPhase -= 2 * .pi }
        var s: Float = 0
        for h in 1...4 { s += sin(Float(h) * vPhase) / Float(h) }
        let env: Float = 0.75 + 0.25 * sin(tau * 1.3 * Float(i))
        vocalsL[i] = 0.14 * env * s
        vocalsR[i] = 0.12 * env * s
    }

    // Drums: randomized transient hits + band-limited broadband noise bursts (<12 kHz so 96 kHz -> 44.1 kHz has no ultrasonic loss)
    var nextHit = 0, age = Int.max / 2
    let decay = Float(sampleRate) * 0.035
    let drumAlpha = min(1.0, Float(2 * Double.pi * 8_000 / sampleRate))
    var dLp1L: Float = 0, dLp2L: Float = 0, dLp1R: Float = 0, dLp2R: Float = 0
    for i in 0..<frames {
        if i == nextHit {
            age = 0
            nextHit = i + rateInt / 10 + Int(rng.unit() * Float(rateInt / 4))
        }
        let env = exp(-Float(age) / decay)
        let kick = 0.22 * sin(tau * 62 * Float(age))
        dLp1L += drumAlpha * (rng.signed() - dLp1L); dLp2L += drumAlpha * (dLp1L - dLp2L)
        dLp1R += drumAlpha * (rng.signed() - dLp1R); dLp2R += drumAlpha * (dLp1R - dLp2R)
        drumsL[i] = env * (kick + 0.35 * dLp2L)
        drumsR[i] = env * (kick + 0.35 * dLp2R)
        age += 1
    }

    // Bass: low-end stepped harmonic bassline
    var bPhase: Float = 0, bFreq: Float = 55
    let bStep = max(1, rateInt / 4)
    for i in 0..<frames {
        if i % bStep == 0 {
            bFreq = 55 * pow(2, Float(Int(rng.unit() * 19)) / 12)
        }
        bPhase += tau * bFreq
        if bPhase > 2 * .pi { bPhase -= 2 * .pi }
        let s = 0.16 * sin(bPhase) + 0.05 * sin(2 * bPhase)
        bassL[i] = s
        bassR[i] = s * 0.95
    }

    // Other: band-limited filtered stereo texture (<10 kHz)
    let texAlpha = min(1.0, Float(2 * Double.pi * 6_000 / sampleRate))
    var lp1L: Float = 0, lp2L: Float = 0, lp1R: Float = 0, lp2R: Float = 0
    for i in 0..<frames {
        lp1L += texAlpha * (rng.signed() - lp1L); lp2L += texAlpha * (lp1L - lp2L)
        lp1R += texAlpha * (rng.signed() - lp1R); lp2R += texAlpha * (lp1R - lp2R)
        otherL[i] = 0.28 * lp2L
        otherR[i] = 0.28 * lp2R
    }

    var dryL = [Float](repeating: 0, count: frames)
    var dryR = dryL
    for i in 0..<frames {
        dryL[i] = vocalsL[i] + drumsL[i] + bassL[i] + otherL[i]
        dryR[i] = vocalsR[i] + drumsR[i] + bassR[i] + otherR[i]
    }
    let peak = max(dryL.map(abs).max() ?? 0, dryR.map(abs).max() ?? 0)
    if peak > 0.82 {
        let scale = 0.82 / peak
        for i in 0..<frames {
            vocalsL[i] *= scale; vocalsR[i] *= scale
            drumsL[i] *= scale; drumsR[i] *= scale
            bassL[i] *= scale; bassR[i] *= scale
            otherL[i] *= scale; otherR[i] *= scale
            dryL[i] *= scale; dryR[i] *= scale
        }
    }
    return [vocalsL, vocalsR, drumsL, drumsR, bassL, bassR, otherL, otherR, dryL, dryR]
}
