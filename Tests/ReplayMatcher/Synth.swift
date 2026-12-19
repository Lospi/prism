import Foundation

/// Deterministic synthetic "recordings" for matcher tests. Every signal is generated here from a seed, so the
/// suite uses no third-party audio.

let sampleRate = 44_100.0

struct RNG {
    private var state: UInt64
    init(_ seed: UInt64) { state = seed &* 0x9E37_79B9_7F4A_7C15 &+ 0x1234_5678 }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func uniform() -> Float { Float(next() >> 40) / Float(1 << 24) }
    mutating func uniform(_ a: Float, _ b: Float) -> Float { a + (b - a) * uniform() }
    mutating func int(_ range: Range<Int>) -> Int { range.lowerBound + Int(next() % UInt64(range.count)) }
    mutating func gaussian() -> Float {
        let u = max(uniform(), 1e-7), v = uniform()
        return (-2 * log(u)).squareRoot() * cos(2 * .pi * v)
    }
}

private let sineTable: [Float] = (0...4096).map { sin(2 * Float.pi * Float($0) / 4096) }
@inline(__always) func fastSin(_ phase: Float) -> Float {
    let p = (phase - phase.rounded(.down)) * 4096
    let i = Int(p), f = p - Float(i)
    return sineTable[i] + f * (sineTable[i + 1] - sineTable[i])
}

enum Genre: Int, CaseIterable { case electronic, classical, acoustic, vocal, rock, ambient }

struct Song {
    let seed: Int
    let genre: Genre
    var samples: [Float]
    /// True when sections were copied sample-for-sample, so some queries are genuinely ambiguous.
    let exactRepeats: Bool
    /// Seconds of digital silence before the music.
    let silentIntro: Double
}

/// Renders instruments additively into a buffer.
struct Canvas {
    var x: [Float]
    var rng: RNG
    init(seconds: Double, seed: UInt64) {
        x = [Float](repeating: 0, count: Int(seconds * sampleRate))
        rng = RNG(seed)
    }
    var count: Int { x.count }

    mutating func tone(at t: Double, dur: Double, freq: Float, amp: Float, harmonics: [Float],
                       attack: Double = 0.01, release: Double = 0.1, vibrato: Float = 0, vibratoRate: Float = 5,
                       drift: Float = 0) {
        let start = max(0, Int(t * sampleRate))
        let length = Int((dur + release) * sampleRate)
        let attackN = max(1, Int(attack * sampleRate)), holdN = Int(dur * sampleRate), relN = max(1, Int(release * sampleRate))
        var phases = [Float](repeating: rng.uniform(), count: harmonics.count)
        let dt = Float(1 / sampleRate)
        var vphase: Float = rng.uniform()
        for n in 0..<length {
            let i = start + n
            guard i >= 0, i < x.count else { if i >= x.count { break } else { continue } }
            let env: Float = n < attackN ? Float(n) / Float(attackN)
                : n < holdN ? 1 : max(0, 1 - Float(n - holdN) / Float(relN))
            vphase += vibratoRate * dt
            let f = freq * (1 + vibrato * fastSin(vphase) + drift * Float(n) * dt)
            var s: Float = 0
            for h in harmonics.indices {
                phases[h] += f * Float(h + 1) * dt
                if phases[h] > 1 { phases[h] -= 1 }
                s += harmonics[h] * fastSin(phases[h])
            }
            x[i] += amp * env * s
        }
    }

    mutating func kick(at t: Double, amp: Float) {
        let start = max(0, Int(t * sampleRate))
        var phase: Float = 0
        for n in 0..<Int(0.35 * sampleRate) {
            let i = start + n
            guard i < x.count else { break }
            let time = Float(n) / Float(sampleRate)
            phase += (50 + 110 * exp(-time * 30)) / Float(sampleRate)
            x[i] += amp * exp(-time * 9) * fastSin(phase)
        }
    }

    mutating func noiseHit(at t: Double, amp: Float, decay: Float, dur: Double, highpass: Bool, tone: Float = 0) {
        let start = max(0, Int(t * sampleRate))
        var previous: Float = 0, phase: Float = 0
        for n in 0..<Int(dur * sampleRate) {
            let i = start + n
            guard i < x.count else { break }
            let time = Float(n) / Float(sampleRate)
            let white = rng.gaussian()
            let s = highpass ? white - previous : white
            previous = white
            phase += tone / Float(sampleRate)
            x[i] += amp * exp(-time * decay) * (s + (tone > 0 ? 2 * fastSin(phase) : 0))
        }
    }

    /// Karplus–Strong string.
    mutating func pluck(at t: Double, freq: Float, amp: Float, dur: Double) {
        let period = max(2, Int(Float(sampleRate) / freq))
        var line = (0..<period).map { _ in rng.uniform(-1, 1) }
        let start = max(0, Int(t * sampleRate))
        var k = 0
        for n in 0..<Int(dur * sampleRate) {
            let i = start + n
            guard i < x.count else { break }
            let next = (k + 1) % period
            let v = line[k]
            line[k] = 0.996 * 0.5 * (line[k] + line[next])
            k = next
            x[i] += amp * v
        }
    }

    /// Glottal pulse train through three formant resonators, with jitter and vibrato.
    mutating func voice(at t: Double, dur: Double, freq: Float, amp: Float, vowel: Int) {
        let formants: [[Float]] = [[730, 1090, 2440], [270, 2290, 3010], [300, 870, 2240], [530, 1840, 2480], [570, 840, 2410]]
        let f = formants[vowel % formants.count]
        let start = max(0, Int(t * sampleRate))
        var phase: Float = 0, vphase: Float = rng.uniform()
        var y1 = [Float](repeating: 0, count: 3), y2 = y1
        let r: Float = 0.985
        let coeff = f.map { 2 * r * cos(2 * Float.pi * $0 / Float(sampleRate)) }
        let length = Int(dur * sampleRate)
        for n in 0..<length {
            let i = start + n
            guard i < x.count else { break }
            vphase += 5.5 / Float(sampleRate)
            phase += freq * (1 + 0.012 * fastSin(vphase) + 0.002 * rng.gaussian()) / Float(sampleRate)
            var source: Float = 0
            if phase >= 1 { phase -= 1; source = 1 }
            source += 0.02 * rng.gaussian()
            var s: Float = 0
            for k in 0..<3 {
                let y = source + coeff[k] * y1[k] - r * r * y2[k]
                y2[k] = y1[k]; y1[k] = y
                s += y / Float(k + 1)
            }
            let env = min(1, Float(n) / 2000) * min(1, Float(length - n) / 3000)
            x[i] += amp * 0.05 * env * s
        }
    }

    mutating func place(_ block: [Float], at t: Double) {
        let start = max(0, Int(t * sampleRate))
        for n in block.indices where start + n < x.count { x[start + n] += block[n] }
    }
}

private func midi(_ note: Int) -> Float { 440 * pow(2, Float(note - 69) / 12) }
private let scale = [0, 2, 3, 5, 7, 8, 10]

/// `variant` changes only the performance details (timing, velocities, noise), like an alternate take of the
/// same arrangement.
func makeSong(seed: Int, duration: Double, variant: Int = 0) -> Song {
    var plan = RNG(UInt64(seed) &* 7919 &+ 17)
    let genre = Genre(rawValue: seed % Genre.allCases.count)!
    let bpm = Double(plan.int(80..<150))
    let beat = 60 / bpm, bar = 4 * beat
    let root = 40 + plan.int(0..<12)
    let silentIntro: Double = genre == .ambient ? Double(plan.int(1..<5)) : (plan.int(0..<4) == 0 ? 0.5 : 0)
    let exactRepeats = genre == .electronic || (genre == .rock && seed % 4 == 0)
    var canvas = Canvas(seconds: duration, seed: UInt64(seed) &* 31 &+ UInt64(variant) &* 1_000_003)
    let progression = (0..<4).map { _ in scale[plan.int(0..<scale.count)] }
    let melody = (0..<16).map { _ in scale[plan.int(0..<scale.count)] + 12 * plan.int(0..<2) }
    var perf = RNG(UInt64(seed) &* 101 &+ UInt64(variant) &* 7_777_777 &+ 5)
    func jitter() -> Double { variant == 0 && genre == .electronic ? 0 : Double(perf.gaussian()) * 0.004 }

    // Renders `bars` bars of section `kind` starting at time zero of a fresh canvas.
    func section(_ kind: Int, bars: Int, index: Int) -> [Float] {
        var c = Canvas(seconds: Double(bars) * bar + 1, seed: UInt64(seed * 1000 + kind * 37 + (exactRepeats ? 0 : index * 7)) &+ UInt64(variant) &* 99_991)
        for b in 0..<bars {
            let t0 = Double(b) * bar
            let chordRoot = root + progression[(b + kind) % 4]
            let chord = [chordRoot, chordRoot + 3 + (kind & 1), chordRoot + 7]
            switch genre {
            case .electronic:
                for k in 0..<4 { c.kick(at: t0 + Double(k) * beat, amp: 0.5) }
                for k in 0..<8 { c.noiseHit(at: t0 + (Double(k) + 0.5) * beat / 2, amp: 0.05, decay: 60, dur: 0.05, highpass: true) }
                for k in 0..<8 { c.tone(at: t0 + Double(k) * beat / 2, dur: beat / 2.2, freq: midi(chordRoot - 12), amp: 0.12, harmonics: [1, 0.5, 0.33, 0.25, 0.2], release: 0.02) }
                c.tone(at: t0, dur: bar * 0.95, freq: midi(chord[1] + 12), amp: 0.04, harmonics: [1, 0.3, 0.1], attack: 0.2, release: 0.3)
                if kind == 1 { for k in 0..<4 { c.tone(at: t0 + Double(k) * beat, dur: beat * 0.8, freq: midi(root + 24 + melody[(b * 4 + k) % 16]), amp: 0.06, harmonics: [1, 0, 0.3, 0, 0.1]) } }
            case .classical:
                for (v, note) in chord.enumerated() {
                    c.tone(at: t0 + jitter(), dur: bar, freq: midi(note + 12 * (v == 0 ? 0 : 1)), amp: 0.05 * Float(1 + b % 3), harmonics: [1, 0.6, 0.4, 0.25, 0.15, 0.1, 0.05], attack: 0.3, release: 0.6, vibrato: 0.004, vibratoRate: 5 + Float(v))
                }
                for k in 0..<4 { c.tone(at: t0 + Double(k) * beat + jitter(), dur: beat * 0.9, freq: midi(root + 24 + melody[(b * 4 + k + kind * 3) % 16]), amp: 0.07, harmonics: [1, 0.5, 0.35, 0.2, 0.12], attack: 0.05, release: 0.2, vibrato: 0.006) }
            case .acoustic:
                for k in 0..<8 where perf.int(0..<5) != 0 {
                    for (s, note) in chord.enumerated() { c.pluck(at: t0 + Double(k) * beat / 2 + Double(s) * 0.012 + jitter(), freq: midi(note + 12), amp: 0.12 * perf.uniform(0.6, 1), dur: beat) }
                }
                for k in 0..<16 { c.noiseHit(at: t0 + Double(k) * beat / 4 + jitter(), amp: 0.015 * perf.uniform(0.5, 1), decay: 40, dur: 0.06, highpass: true) }
            case .vocal:
                for k in 0..<2 { c.voice(at: t0 + Double(k) * 2 * beat + jitter(), dur: 2 * beat * 0.95, freq: midi(root + 12 + melody[(b * 2 + k + kind * 5) % 16]), amp: 0.6, vowel: b * 2 + k) }
                for note in chord { c.tone(at: t0 + jitter(), dur: bar * 0.5, freq: midi(note + 12), amp: 0.03, harmonics: [1, 0.4, 0.2, 0.1], attack: 0.005, release: 0.8) }
            case .rock:
                for k in 0..<4 {
                    c.kick(at: t0 + Double(k) * beat + jitter(), amp: 0.45)
                    if k % 2 == 1 { c.noiseHit(at: t0 + Double(k) * beat + jitter(), amp: 0.12, decay: 18, dur: 0.2, highpass: false, tone: 190) }
                }
                for k in 0..<8 { c.noiseHit(at: t0 + Double(k) * beat / 2 + jitter(), amp: 0.04, decay: 50, dur: 0.06, highpass: true) }
                var guitar = Canvas(seconds: bar + 0.3, seed: UInt64(seed * 13 + b + kind * 1000))
                for note in [chord[0], chord[2], chord[0] + 12] { guitar.tone(at: 0, dur: bar * 0.9, freq: midi(note), amp: 0.25, harmonics: (1...12).map { 1 / Float($0) }, attack: 0.005, release: 0.1) }
                c.place(guitar.x.map { 0.25 * tanh(3 * $0) }, at: t0 + jitter())
                for k in 0..<8 { c.tone(at: t0 + Double(k) * beat / 2 + jitter(), dur: beat / 2.1, freq: midi(chordRoot - 12), amp: 0.1, harmonics: [1, 0.4, 0.15], release: 0.03) }
            case .ambient:
                if b % 2 == 0 { for note in chord { c.tone(at: t0, dur: 2 * bar, freq: midi(note + 12), amp: 0.03, harmonics: [1, 0.2, 0.05], attack: 1.0, release: 1.5, vibrato: 0.002, drift: 0.0004) } }
                for _ in 0..<perf.int(1..<4) { c.tone(at: t0 + Double(perf.uniform(0, Float(bar))), dur: 0.05, freq: midi(root + 36 + melody[perf.int(0..<16)]), amp: 0.05, harmonics: [1, 0, 0.4, 0, 0, 0.2], attack: 0.002, release: 1.2) }
            }
        }
        return c.x
    }

    // Arrangement: verse (A) and chorus (B) sections. Sections are rendered once and copied when the genre uses
    // exact repeats, otherwise rendered again with a fresh performance.
    var t = silentIntro
    var index = 0
    var cache: [Int: [Float]] = [:]
    while t < duration {
        let kind = [0, 1, 0, 1, 1][index % 5]
        let bars = kind == 0 ? 4 : 8
        let block: [Float]
        if exactRepeats, let cached = cache[kind] { block = cached } else {
            block = section(kind, bars: bars, index: index)
            if exactRepeats { cache[kind] = block }
        }
        canvas.place(Array(block.prefix(Int(Double(bars) * bar * sampleRate))), at: t)
        t += Double(bars) * bar
        index += 1
    }
    // Light master: fade out the last 1.5 s, normalize to -1 dBFS peak.
    var x = canvas.x
    let fade = Int(1.5 * sampleRate)
    for n in 0..<min(fade, x.count) { x[x.count - 1 - n] *= Float(n) / Float(fade) }
    let peak = x.reduce(0) { max($0, abs($1)) }
    if peak > 0 { let g = 0.89 / peak; for i in x.indices { x[i] *= g } }
    return Song(seed: seed, genre: genre, samples: x, exactRepeats: exactRepeats, silentIntro: silentIntro)
}

// MARK: - Processing used to build test queries

/// Windowed-sinc evaluation of `x` at fractional positions `start + n * step`, zero-phase, 32 taps per side.
func resample(_ x: [Float], start: Double, step: Double, count: Int, cutoff: Double) -> [Float] {
    let half = 32
    return (0..<count).map { n in
        let t = start + Double(n) * step
        let center = Int(t.rounded(.down))
        var sum: Double = 0
        for k in (center - half + 1)...(center + half) where k >= 0 && k < x.count {
            let u = t - Double(k)
            let w = 0.42 + 0.5 * cos(.pi * u / Double(half)) + 0.08 * cos(2 * .pi * u / Double(half))
            let s = u == 0 ? 1 : sin(.pi * cutoff * u) / (.pi * cutoff * u)
            sum += Double(x[k]) * cutoff * s * w
        }
        return Float(sum)
    }
}

/// `x[start..<start+count]` after a 44.1 → 48 → 44.1 kHz round trip, aligned with the original frames.
func roundTrip(_ x: [Float], start: Int, count: Int) -> [Float] {
    let margin = 200
    let lo = max(0, start - margin), hi = min(x.count, start + count + margin)
    let segment = Array(x[lo..<hi])
    let up = resample(segment, start: 0, step: 44_100.0 / 48_000.0, count: Int(Double(segment.count) * 48_000 / 44_100), cutoff: 0.95)
    let down = resample(up, start: 0, step: 48_000.0 / 44_100.0, count: segment.count, cutoff: 0.95 * 44_100 / 48_000)
    return Array(down[(start - lo)..<(start - lo + count)])
}

/// Peaking EQ (RBJ biquad).
func peakingEQ(_ x: [Float], frequency: Double, gainDB: Double, q: Double) -> [Float] {
    let a = pow(10, gainDB / 40), w = 2 * Double.pi * frequency / sampleRate, alpha = sin(w) / (2 * q)
    let b0 = 1 + alpha * a, b1 = -2 * cos(w), b2 = 1 - alpha * a
    let a0 = 1 + alpha / a, a1 = -2 * cos(w), a2 = 1 - alpha / a
    var y = [Float](repeating: 0, count: x.count)
    var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
    for i in x.indices {
        let xi = Double(x[i])
        let yi = (b0 * xi + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2) / a0
        x2 = x1; x1 = xi; y2 = y1; y1 = yi
        y[i] = Float(yi)
    }
    return y
}
