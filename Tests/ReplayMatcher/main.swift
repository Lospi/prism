import AVFoundation
import Foundation

// Standalone test and benchmark for ReplayMatcher. Run with Tests/ReplayMatcher/run.sh [--quick].
// Exits non-zero on a hard failure: a wrong position, a wrong recording or an alternate master accepted, or
// contaminated or ambiguous audio accepted.

setvbuf(stdout, nil, _IOLBF, 0)
let quick = CommandLine.arguments.contains("--quick")
let debug = CommandLine.arguments.contains("--debug")
let songCount = quick ? 24 : 100
typealias Match = (frame: Int, gain: Float, confidence: Float)

// MARK: Bookkeeping

/// `ambiguous`: rejected, and the same audio really does occur elsewhere in the track, so rejecting was right.
/// `aliased`: accepted at another position whose audio is identical.
enum Outcome { case correct, rejected, wrong, aliased, ambiguous }

/// Per-scenario tallies. `mustReject` scenarios count any acceptance as a hard failure.
final class Tally {
    let name: String
    let mustReject: Bool
    var counts: [Outcome: Int] = [:]
    var gainErrors: [Float] = []
    var times: [Double] = []
    /// Measurements at the true position, whatever the decision.
    var deviations: [Float] = []
    var deviationRMS: [Float] = []
    var levels: [Float] = []
    var correlations: [Float] = []
    var failures: [String] = []
    var reasons: [String: Int] = [:]
    init(_ name: String, mustReject: Bool) { self.name = name; self.mustReject = mustReject }
    var total: Int { counts.values.reduce(0, +) }
    func add(_ o: Outcome, _ note: @autoclosure () -> String = "") {
        counts[o, default: 0] += 1
        if o == .wrong { failures.append("[\(name)] " + note()) }
    }
}

var tallies: [String: Tally] = [:]
var order: [String] = []
func tally(_ name: String, mustReject: Bool = false) -> Tally {
    if let t = tallies[name] { return t }
    let t = Tally(name, mustReject: mustReject)
    tallies[name] = t
    order.append(name)
    return t
}

// A 160-frame difference in device padding is exactly 73.5 model frames. Repeated short
// verifications must stay on the locked frame, while true one-sample seeks remain visible.
func checkDevicePhase() {
    let song = makeSong(seed: 4, duration: 8)
    let device = StreamResampler(from: sampleRate, to: 96_000, channels: 1)!.process([song.samples])[0]
    func capture(padding: Int) -> [Float] {
        let padded = Array(repeating: Float.zero, count: padding) + device
        return StreamResampler(from: 96_000, to: sampleRate, channels: 1)!.process([padded])[0]
    }
    let reference = capture(padding: 0)
    let matcher = ReplayMatcher(reference: reference, sampleRate: sampleRate)
    let length = Int(0.06 * sampleRate)
    let starts = stride(from: 22_150, to: 260_000, by: length).filter { start in
        matcher.verify(Array(reference[start..<(start + length)]), at: start)?.frame == start
    }
    precondition(starts.count >= 75)
    for padding in [1, 160, 512] {
        let probe = capture(padding: padding)
        let delta = Int((Double(padding) * sampleRate / 96_000).rounded())
        let t = tally("60 ms verify, 96 kHz padding +\(padding)")
        for start in starts {
            let query = Array(probe[(start + delta)..<(start + delta + length)])
            if let match = matcher.verify(query, at: start), match.frame == start {
                t.add(.correct)
            } else {
                t.add(.rejected)
            }
        }
        if (t.counts[.correct] ?? 0) * 100 < starts.count * 85 {
            t.add(.wrong, "Fewer than 85% of clean locks survived fractional alignment")
        }
    }
    let t = tally("60 ms one-frame seek reported as locked", mustReject: true)
    for start in [0] + starts {
        let query = Array(reference[(start + 1)..<(start + 1 + length)])
        t.add(matcher.verify(query, at: start)?.frame == start ? .wrong : .rejected, "missed seek at \(start)")
    }
}

checkDevicePhase()

func time<T>(_ body: () -> T) -> (T, Double) {
    let start = ContinuousClock.now
    let value = body()
    let d = ContinuousClock.now - start
    return (value, Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15)
}

func percentile<T: BinaryFloatingPoint>(_ v: [T], _ p: Double) -> Double {
    guard !v.isEmpty else { return .nan }
    let s = v.sorted()
    return Double(s[min(s.count - 1, Int((Double(s.count - 1) * p).rounded()))])
}

nonisolated func rms(_ x: ArraySlice<Float>) -> Float {
    guard !x.isEmpty else { return 0 }
    var power: Float = 0
    for sample in x { power += sample * sample }
    return (power / Float(x.count)).squareRoot()
}

/// True when the audio at `a` and `b` is the same (repeated section), so either answer is equally valid.
nonisolated func identical(_ x: [Float], _ a: Int, _ b: Int, _ n: Int) -> Bool {
    guard a >= 0, b >= 0, a + n <= x.count, b + n <= x.count else { return false }
    let scale = max(rms(x[a..<a + n]), 1e-6)
    for i in 0..<n where abs(x[a + i] - x[b + i]) > 1e-3 * scale { return false }
    return true
}

/// Another position whose audio equals `x[s..<s+n]`, if any.
nonisolated func twin(_ x: [Float], _ s: Int, _ n: Int) -> Int? {
    // Silent prefixes can give millions of candidates on long tracks. Probe
    // the loudest sample first. Any identical candidate must be within the
    // normal tolerance even here, since its RMS cannot exceed the track peak.
    let peakIndex = (0..<n).max { abs(x[s + $0]) < abs(x[s + $1]) } ?? 0
    var peak: Float = 1e-6
    for sample in x { peak = max(peak, abs(sample)) }
    let tolerance = 0.002 * peak
    var i = 0
    while i + n <= x.count {
        if abs(i - s) > 64, x[i] == x[s],
           abs(x[i + peakIndex] - x[s + peakIndex]) <= tolerance,
           identical(x, i, s, n) { return i }
        i += 1
    }
    return nil
}

/// A start position whose next `seconds` are not mostly silence.
func audibleStart(_ x: [Float], seconds: Double, rng: inout RNG) -> Int? {
    let n = Int(seconds * sampleRate)
    guard x.count > n + 10 else { return nil }
    for _ in 0..<50 {
        let s = rng.int(0..<(x.count - n))
        if rms(x[s..<s + n]) > 0.01 { return s }
    }
    return nil
}

struct Context {
    var matcher: ReplayMatcher
    var song: Song
    var label: String
}
var ctx: Context!

func measure(_ t: Tally, _ query: [Float], truth: Int) {
    if let score = ctx.matcher.score(query, at: truth) {
        t.correlations.append(score.correlation)
        if let d = score.spectralDeviation { t.deviations.append(d) }
        if let d = score.spectralRMS { t.deviationRMS.append(d) }
        if let d = score.levelDeviation { t.levels.append(d) }
    }
}

/// Runs a query that should be found at `truth` and classifies the answer.
@discardableResult
func expect(_ name: String, _ query: [Float], truth: Int, gain: Float?, near: Int? = nil, tolerance: Int = 0) -> Match? {
    let t = tally(name)
    let x = ctx.song.samples
    measure(t, query, truth: truth)
    let (result, ms) = time { ctx.matcher.explain(query, near: near) }
    t.times.append(ms)
    guard case .success(let r) = result else {
        guard case .failure(let reason) = result else { return nil }
        // Ambiguous: the matcher saw two near-equal lags, and one of them is the truth (or the audio has an exact twin).
        var ambiguous = ctx.song.exactRepeats && twin(x, truth, query.count) != nil
        if case .ambiguous(let a, let b, _, let rho2) = reason, rho2 >= 0.95, abs(a - truth) <= tolerance || abs(b - truth) <= tolerance { ambiguous = true }
        if !ambiguous { t.reasons[reasonName(reason), default: 0] += 1 }
        t.add(ambiguous ? .ambiguous : .rejected)
        if !ambiguous, debug {
            let s = ctx.matcher.score(query, at: truth)
            let hinted = ctx.matcher.match(query, near: truth)
            print("  reject [\(name)] \(ctx.label) at \(truth): ρ \(s?.correlation ?? .nan) worst \(s?.spectralDeviation ?? .nan) level \(s?.levelDeviation ?? .nan) rms \(s?.spectralRMS ?? .nan), hinted \(String(describing: hinted))")
        }
        return nil
    }
    if abs(r.frame - truth) <= tolerance {
        t.add(.correct)
        if let gain { t.gainErrors.append(abs(r.gain / gain - 1)) }
    } else if identical(x, r.frame, truth, query.count) {
        t.add(.aliased)
    } else {
        t.add(.wrong, "\(ctx.label) got \(r.frame) truth \(truth) Δ\(r.frame - truth) conf \(r.confidence)")
    }
    return r
}

func reasonName(_ r: ReplayMatcher.Rejection) -> String {
    switch r {
    case .unusableQuery: "unusable"
    case .noCandidate: "no candidate"
    case .lowConfidence: "low ρ"
    case .ambiguous: "rival lag"
    case .spectralMismatch: "spectrum"
    case .levelMismatch: "level"
    }
}

/// Runs a query that must be rejected. `truth` (when the audio comes from this song) records the measurements.
func refuse(_ name: String, _ query: [Float], truth: Int? = nil, near: Int? = nil, matcher: ReplayMatcher? = nil) {
    let t = tally(name, mustReject: true)
    if let truth {
        measure(t, query, truth: truth)
        if name.contains("limiter") {
            let locked = tally("verify limiter", mustReject: true)
            let accepted = (matcher ?? ctx.matcher).verify(query, at: truth)
            locked.add(accepted == nil ? .rejected : .wrong, "\(ctx.label) verified \(name)")
        }
    }
    switch (matcher ?? ctx.matcher).explain(query, near: near) {
    case .success(let r): t.add(.wrong, "\(ctx.label) accepted \(r)")
    case .failure(let reason): t.add(.rejected); t.reasons[reasonName(reason), default: 0] += 1
    }
}

/// Encodes to AAC with afconvert and decodes with AVAudioFile, which applies the encoder's priming trim.
func aacRoundTrip(_ x: [Float], bitrate: Int) -> [Float]? {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("replay-matcher-\(getpid())")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let wav = dir.appendingPathComponent("in.caf"), m4a = dir.appendingPathComponent("out-\(bitrate).m4a")
    defer { try? FileManager.default.removeItem(at: dir) }
    guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
          let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(x.count)) else { return nil }
    buffer.frameLength = AVAudioFrameCount(x.count)
    x.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: x.count) }
    do {
        let file = try AVAudioFile(forWriting: wav, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        try file.write(from: buffer)
    } catch { return nil }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/afconvert")
    p.arguments = ["-f", "m4af", "-d", "aac", "-b", "\(bitrate)", wav.path, m4a.path]
    guard (try? p.run()) != nil else { return nil }
    p.waitUntilExit()
    guard p.terminationStatus == 0, let file = try? AVAudioFile(forReading: m4a, commonFormat: .pcmFormatFloat32, interleaved: false),
          let out = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
          (try? file.read(into: out)) != nil else { return nil }
    return Array(UnsafeBufferPointer(start: out.floatChannelData![0], count: Int(out.frameLength)))
}

// MARK: Per-recording scenarios

var buildTimes: [Double] = []
var referenceBytesPerSecond: [Double] = []
var previous: (song: Song, matcher: ReplayMatcher)?
var genreCounts: [Genre: Int] = [:]
var totalAudio = 0.0
var durations: [Double] = []
var rng = RNG(2026)
var shortRng = RNG(2027)
let one = Int(sampleRate)
let shortGlobal = Int(0.12 * sampleRate)

for index in 0..<songCount {
    // Durations: mostly short to keep the suite quick, plus medium tracks and one long track in ten.
    let duration: Double = index % 10 == 9 ? Double(150 + (index * 37) % 150) : index % 3 == 0 ? Double(25 + index % 35) : Double(6 + index % 12)
    let song = makeSong(seed: index, duration: duration)
    let x = song.samples
    genreCounts[song.genre, default: 0] += 1
    totalAudio += duration
    durations.append(duration)
    let (matcher, buildMs) = time { ReplayMatcher(reference: x, sampleRate: sampleRate) }
    buildTimes.append(buildMs / duration * 60)
    referenceBytesPerSecond.append(Double(matcher.reference.byteCount) / duration)
    ctx = Context(matcher: matcher, song: song, label: "#\(index) \(song.genre) \(Int(duration))s")
    func slice(_ s: Int, _ n: Int, gain: Float = 1) -> [Float] { x[s..<s + n].map { $0 * gain } }

    // 1. Clean queries, random gain, whole-track search; short query with a hint.
    for _ in 0..<3 {
        guard let s = audibleStart(x, seconds: 1, rng: &rng) else { continue }
        let g = rng.uniform(0.05, 1)
        expect("1 s clean, global", slice(s, one, gain: g), truth: s, gain: g)
    }
    if let s = audibleStart(x, seconds: 0.25, rng: &rng) {
        expect("250 ms clean, global", slice(s, one / 4), truth: s, gain: 1)
    }
    if let s = audibleStart(x, seconds: 0.12, rng: &shortRng) {
        let g = shortRng.uniform(0.05, 1)
        expect("120 ms clean, global", slice(s, shortGlobal, gain: g), truth: s, gain: g)
    }
    if let s = audibleStart(x, seconds: 0.1, rng: &rng) {
        expect("100 ms clean, hint within ±0.2 s", slice(s, one / 10, gain: 0.5), truth: s, gain: 0.5, near: s + rng.int(-8820..<8820))
    }

    // 2. Same recording through a different capture path.
    if let s = audibleStart(x, seconds: 1, rng: &rng) {
        expect("1 s via 44.1→48→44.1 kHz resampling", roundTrip(x, start: s, count: one).map { $0 * 0.7 }, truth: s, gain: 0.7)
    }
    if let s = audibleStart(x, seconds: 0.12, rng: &shortRng) {
        expect("120 ms via 44.1→48→44.1 kHz resampling", roundTrip(x, start: s, count: shortGlobal).map { $0 * 0.7 }, truth: s, gain: 0.7)
    }
    if let s = audibleStart(x, seconds: 1, rng: &rng) {
        let q = (0..<one).map { x[s + $0] * (0.3 + 0.3 * Float($0) / Float(one)) }
        expect("1 s with volume ramp 0.3→0.6", q, truth: s, gain: 0.45)
    }

    // 3. Seek with a stale hint, and the first and last second.
    if let s = audibleStart(x, seconds: 1, rng: &rng) {
        expect("1 s after seek, stale hint", slice(s, one), truth: s, gain: 1, near: (s + x.count / 2) % (x.count - one))
    }
    if x.count > 2 * one {
        if rms(x[0..<one]) > 0.005 { expect("1 s at track start", slice(0, one), truth: 0, gain: 1) }
        if rms(x[(x.count - one)...]) > 0.005 { expect("1 s at track end", slice(x.count - one, one), truth: x.count - one, gain: 1) }
    }

    // 4. Continuous verification: consecutive 0.5 s blocks while locked, then a seek.
    do {
        let block = one / 2
        let t = tally("0.5 s verify while locked")
        var p = 0
        while p + block <= x.count {
            let q = slice(p, block)
            let (r, ms) = time { matcher.verify(q, at: p) }
            t.times.append(ms)
            if rms(q[...]) < 1e-4 {
                tally("0.5 s verify over silence", mustReject: true).add(r == nil ? .rejected : .wrong, "\(ctx.label) silent block verified at \(p)")
            } else if let r {
                t.add(r.frame == p ? .correct : .wrong, "\(ctx.label) verify \(r.frame) vs \(p)")
            } else {
                t.add(.rejected)
            }
            p += block
        }
        if x.count > 4 * block, let s = audibleStart(x, seconds: 0.5, rng: &rng) {
            let expected = (s + x.count / 3) % (x.count - block)
            let r = matcher.verify(slice(s, block), at: expected)
            let tt = tally("0.5 s verify after seek", mustReject: true)
            if let r, identical(x, r.frame, s, block) || abs(expected - s) <= 441 { tt.add(.aliased) }
            else { tt.add(r == nil ? .rejected : .wrong, "\(ctx.label) verify accepted after seek: \(String(describing: r))") }
        }
    }

    // 5. Repeated sections, where the song has sample-identical copies.
    if song.exactRepeats {
        var found = 0, tries = 0
        while found < 2, tries < 8, let s = audibleStart(x, seconds: 1, rng: &rng) {
            tries += 1
            guard twin(x, s, one) != nil else { continue }
            found += 1
            let t = tally("exact repeat, no hint", mustReject: true)
            let r = matcher.match(slice(s, one))
            t.add(r == nil ? .ambiguous : .wrong, "\(ctx.label) repeat accepted \(String(describing: r))")
            expect("exact repeat, hint within ±0.2 s", slice(s, one), truth: s, gain: 1, near: s + rng.int(-8820..<8820))
        }
    }

    // 6. Contamination and processing. Position must never be wrong; acceptance is reported.
    if let s = audibleStart(x, seconds: 1, rng: &rng) {
        let clean = slice(s, one)
        let level = rms(clean[...])
        for snr: Float in [40, 20] {
            let sigma = level / pow(10, snr / 20)
            expect("1 s + white noise \(Int(snr)) dB SNR", clean.map { $0 + sigma * rng.gaussian() }, truth: s, gain: 1)
        }
        var beep = clean
        let start = rng.int(0..<(one - 6615))
        for i in 0..<6615 { beep[start + i] += 0.25 * sin(2 * .pi * 880 * Float(i) / Float(sampleRate)) }
        expect("1 s + 150 ms notification tone", beep, truth: s, gain: 1)
        expect("1 s hard-clipped after ×3 gain", clean.map { max(-1, min(1, $0 * 3)) }, truth: s, gain: 3)
        let lo = max(0, s - 4096), hi = min(x.count, s + one + 4096)
        let mild = peakingEQ(Array(x[lo..<hi]), frequency: 1000, gainDB: 1, q: 0.7)
        expect("1 s gentle saturation tanh(2x)", clean.map { tanh(2 * $0) / tanh(2) }, truth: s, gain: 2)
        expect("1 s mild EQ (+1 dB at 1 kHz)", Array(mild[(s - lo)..<(s - lo + one)]), truth: s, gain: 1)
    }

    // 7. Must reject: silence, wrong speed, other recordings, alternate masters and takes, crossfades.
    refuse("silence (zeros, 1 s)", [Float](repeating: 0, count: one))
    refuse("dither only (-90 dBFS, 1 s)", (0..<one).map { _ in 3e-5 * rng.gaussian() })
    if let s = audibleStart(x, seconds: 1.1, rng: &rng) {
        refuse("speed +0.5%", resample(x, start: Double(s), step: 1.005, count: one, cutoff: 0.95))
        refuse("speed −0.1%", resample(x, start: Double(s), step: 0.999, count: one, cutoff: 0.95))
    }
    if let s = audibleStart(x, seconds: 1, rng: &rng) {
        let lo = max(0, s - 4096), hi = min(x.count, s + one + 4096)
        let eq = peakingEQ(Array(x[lo..<hi]), frequency: 3000, gainDB: 3, q: 1)
        refuse("alternate master: +3 dB EQ at 3 kHz", Array(eq[(s - lo)..<(s - lo + one)]), truth: s)
        let air = peakingEQ(Array(x[lo..<hi]), frequency: 6000, gainDB: 2, q: 0.7)
        refuse("alternate master: +2 dB EQ at 6 kHz", Array(air[(s - lo)..<(s - lo + one)]), truth: s)
        // Loudness remaster: +6 dB into a brickwall-style limiter. Above the knee the output approaches a ceiling
        // 1 dB higher, so every sample above the knee is really compressed. (A tanh knee with unit slope barely
        // touches samples just above it, which made the "loudest 5%" case nearly linear.) Knees come from this
        // excerpt's levels so the limiter always engages; one that never engages leaves audio identical up to gain.
        let peak = x[s..<s + one].reduce(0) { max($0, abs($1)) }
        func limit(knee: Float, soft: Bool = false) -> [Float] {
            let headroom = soft ? knee : knee * 0.122
            return x[s..<s + one].map { v in
                let y = 2 * v, a = abs(y)
                return a <= knee ? y : (y < 0 ? -1 : 1) * (knee + headroom * tanh((a - knee) / headroom))
            }
        }
        let sortedLevels = x[s..<s + one].map { 2 * abs($0) }.sorted()
        // Keep the subtle soft-knee regression cases alongside hard limiting.
        refuse("soft limiter on loudest 5% of samples", limit(knee: sortedLevels[Int(0.95 * Double(one))], soft: true), truth: s)
        refuse("soft limiter at 25% of peak", limit(knee: 0.5 * peak, soft: true), truth: s)
        refuse("soft limiter at 40% of peak", limit(knee: 0.8 * peak, soft: true), truth: s)
        refuse("alternate master: limiter on loudest 5% of samples", limit(knee: sortedLevels[Int(0.95 * Double(one))]), truth: s)
        refuse("alternate master: limiter on loudest 1% of samples", limit(knee: sortedLevels[Int(0.99 * Double(one))]), truth: s)
        refuse("peak limiter, knee at 25% of peak", limit(knee: 0.5 * peak), truth: s)
        refuse("peak limiter, knee at 40% of peak", limit(knee: 0.8 * peak), truth: s)
    }
    let take = makeSong(seed: index, duration: min(duration, 20), variant: 1).samples
    if let s = audibleStart(take, seconds: 1, rng: &rng), s + one <= x.count {
        refuse("alternate take of the same arrangement", Array(take[s..<s + one]), truth: s)
    }
    if let prev = previous {
        let p = prev.song.samples
        if let s = audibleStart(p, seconds: 1, rng: &rng) {
            refuse("other recording, global", Array(p[s..<s + one]))
            refuse("other recording, hinted", Array(p[s..<s + one]), near: min(s, x.count - one))
        }
        if let s = audibleStart(x, seconds: 1, rng: &rng) {
            refuse("other recording, global", slice(s, one), matcher: prev.matcher)
        }
        if let s = audibleStart(p, seconds: 0.12, rng: &shortRng) {
            refuse("120 ms other recording, global", Array(p[s..<s + shortGlobal]))
        }
        if let s = audibleStart(x, seconds: 0.12, rng: &shortRng) {
            refuse("120 ms other recording, global", slice(s, shortGlobal), matcher: prev.matcher)
        }
        // Equal-power crossfade: the end of the previous track over the start of this one.
        let tail = p.count - 2 * one
        if tail > 0, let head = audibleStart(Array(x.prefix(4 * one)), seconds: 1, rng: &rng) {
            refuse("crossfade 50/50 with previous track", (0..<one).map { 0.707 * p[tail + $0] + 0.707 * x[head + $0] }, truth: head)
        }
    }

    // 8. Real codec: the reference from the source, the query from an AAC encode of it.
    if index % 4 == 1, let s = audibleStart(x, seconds: 1, rng: &rng) {
        for bitrate in [256_000, 128_000] {
            if let decoded = aacRoundTrip(x, bitrate: bitrate), decoded.count >= s + one {
                expect("1 s via AAC \(bitrate / 1000) kbps", Array(decoded[s..<s + one]), truth: s, gain: 1)
            }
        }
    }

    // 9. Serialization round trip gives the same reference and answers.
    do {
        let data = matcher.reference.serialized()
        let t = tally("serialization round trip")
        if let restored = try? ReplayMatcher.Reference(serialized: data), restored == matcher.reference,
           let s = audibleStart(x, seconds: 1, rng: &rng) {
            let q = slice(s, one)
            let a = matcher.match(q), b = ReplayMatcher(reference: restored).match(q)
            t.add(a?.frame == b?.frame && a?.gain == b?.gain ? .correct : .wrong, "\(ctx.label) restored differs")
        } else { t.add(.wrong, "\(ctx.label) decode failed") }
        if index < 5 {
            let c = tally("corrupt serialized data", mustReject: true)
            var flipped = data
            flipped[30] ^= 0xFF
            for bad in [data.prefix(20), data.dropLast(3), Data([1, 2, 3, 4]) + data.dropFirst(4), flipped] {
                c.add((try? ReplayMatcher.Reference(serialized: Data(bad))) == nil ? .rejected : .wrong, "corrupt data accepted")
            }
        }
    }

    previous = (song, matcher)
    if index % 10 == 9 { print("… \(index + 1)/\(songCount) recordings") }
}

// MARK: Degenerate inputs

do {
    let x = makeSong(seed: 3, duration: 8).samples
    let m = ReplayMatcher(reference: x, sampleRate: sampleRate)
    let t = tally("degenerate inputs", mustReject: true)
    let cases: [(String, [Float])] = [
        ("empty", []), ("longer than reference", x + x), ("NaN", [Float](repeating: .nan, count: one)),
        ("50 samples", Array(x[10_000..<10_050])), ("inverted polarity", Array(x[10_000..<60_000]).map { -$0 }),
    ]
    for (name, q) in cases { let r = m.match(q); t.add(r == nil ? .rejected : .wrong, "\(name) → \(String(describing: r))") }
    let r = ReplayMatcher(reference: [], sampleRate: sampleRate).match(Array(x.prefix(one)))
    t.add(r == nil ? .rejected : .wrong, "empty reference")
}

// MARK: Long-track benchmark

print("\nBuilding long tracks for scaling…")
struct Scaling { var minutes: Int; var buildMs: Double; var bytes: Int; var cold: Double; var global, global120, hinted, verify: [Double]; var correct, trials: Int; var ambiguous = 0; var correct120 = 0; var trials120 = 0; var ambiguous120 = 0 }
var scaling: [Scaling] = []
for minutes in quick ? [10] : [5, 30] {
    // Concatenated distinct songs, like a long recording with no repeats across songs.
    var x: [Float] = []
    x.reserveCapacity(minutes * 60 * one)
    var seed = 1000
    while x.count < minutes * 60 * one { x += makeSong(seed: seed, duration: 40).samples; seed += 1 }
    let (m, buildMs) = time { ReplayMatcher(reference: x, sampleRate: sampleRate) }
    var s = Scaling(minutes: minutes, buildMs: buildMs, bytes: m.reference.byteCount, cold: 0, global: [], global120: [], hinted: [], verify: [], correct: 0, trials: 0)
    for i in 0..<41 {
        guard let start = audibleStart(x, seconds: 1, rng: &rng) else { continue }
        let q = Array(x[start..<start + one])
        let (r, ms) = time { m.match(q) }
        if i == 0 { s.cold = ms; continue }
        s.global.append(ms)
        s.trials += 1
        var rivalNearIdentical = false
        if case .failure(.ambiguous(let a, let b, _, let rho2)) = m.explain(q), rho2 >= 0.95, a == start || b == start { rivalNearIdentical = true }
        if r?.frame == start { s.correct += 1 } else if r == nil, rivalNearIdentical || twin(x, start, one) != nil { s.ambiguous += 1 } else if debug {
            let sc = m.score(q, at: start)
            print("  long miss at \(start): \(String(describing: r)) ρ \(sc?.correlation ?? .nan) worst \(sc?.spectralDeviation ?? .nan) hinted \(String(describing: m.match(q, near: start)))")
        }
        let q120 = Array(x[start..<start + shortGlobal])
        let (r120, ms120) = time { m.match(q120) }
        s.global120.append(ms120)
        s.trials120 += 1
        var rival120 = false
        if case .failure(.ambiguous(let a, let b, _, let rho2)) = m.explain(q120), rho2 >= 0.95, a == start || b == start { rival120 = true }
        if r120?.frame == start { s.correct120 += 1 } else if let r120, !identical(x, r120.frame, start, shortGlobal) {
            tally("120 ms long track, global").add(.wrong, "\(minutes)m got \(r120.frame) truth \(start)")
        } else if r120 == nil, rival120 || twin(x, start, shortGlobal) != nil { s.ambiguous120 += 1 }
        s.hinted.append(time { m.match(q, near: start + 4410) }.1)
        s.verify.append(time { m.verify(Array(q.prefix(one / 2)), at: start) }.1)
    }
    let foreign = makeSong(seed: 9000 + minutes, duration: 10).samples
    for _ in 0..<20 {
        guard let start = audibleStart(foreign, seconds: 0.12, rng: &shortRng) else { continue }
        let q120 = Array(foreign[start..<start + shortGlobal])
        let t = tally("120 ms wrong track on long ref", mustReject: true)
        switch m.explain(q120) {
        case .success(let r): t.add(.wrong, "\(minutes)m accepted \(r)")
        case .failure(let reason): t.add(.rejected); t.reasons[reasonName(reason), default: 0] += 1
        }
    }
    scaling.append(s)
}

// MARK: Report

func fmt(_ v: Double, _ digits: Int = 2) -> String { String(format: "%.\(digits)f", v) }
func pad(_ s: String, _ n: Int) -> String { s.count >= n ? s : s + String(repeating: " ", count: n - s.count) }
func lpad(_ s: String, _ n: Int) -> String { s.count >= n ? s : String(repeating: " ", count: n - s.count) + s }

let host = ProcessInfo.processInfo
var cpu = [CChar](repeating: 0, count: 256), cpuSize = 256
sysctlbyname("machdep.cpu.brand_string", &cpu, &cpuSize, nil, 0)
print("\n=== ReplayMatcher phase 1 results ===")
print("Host: \(String(decoding: cpu.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)), \(host.activeProcessorCount) cores, \(host.operatingSystemVersionString), single-threaded, -O")
print("Recordings: \(songCount) synthetic, \(genreCounts.sorted { $0.key.rawValue < $1.key.rawValue }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")); \(fmt(durations.min()!, 0))–\(fmt(durations.max()!, 0)) s, \(fmt(totalAudio / 60, 1)) min total, 44.1 kHz mono")
print("Reference: build \(fmt(percentile(buildTimes, 0.5), 1)) ms per audio minute (P50), size \(fmt(percentile(referenceBytesPerSecond, 0.5) / 1024, 2)) KiB per second")
print("")
print(pad("scenario", 44) + lpad("n", 6) + lpad("ok", 6) + lpad("rej", 6) + lpad("ambig", 6) + lpad("alias", 6) + lpad("WRONG", 6) + "  details")
var hardFailures = 0
for name in order {
    let t = tallies[name]!
    let c = t.counts[.correct] ?? 0, r = t.counts[.rejected] ?? 0, w = t.counts[.wrong] ?? 0
    let a = t.counts[.aliased] ?? 0, amb = t.counts[.ambiguous] ?? 0
    var notes: [String] = []
    if !t.correlations.isEmpty { notes.append("ρ@truth P5 \(fmt(percentile(t.correlations, 0.05)))") }
    if !t.deviations.isEmpty { notes.append("worst band@truth min \(fmt(percentile(t.deviations, 0))) P50 \(fmt(percentile(t.deviations, 0.5))) P95 \(fmt(percentile(t.deviations, 0.95))) max \(fmt(percentile(t.deviations, 1))) dB") }
    if !t.levels.isEmpty { notes.append("level step@truth P50 \(fmt(percentile(t.levels, 0.5))) max \(fmt(percentile(t.levels, 1))) min \(fmt(percentile(t.levels, 0))) dB") }
    if debug, !t.deviationRMS.isEmpty { notes.append("rms min \(fmt(percentile(t.deviationRMS, 0))) max \(fmt(percentile(t.deviationRMS, 1)))") }
    if !t.reasons.isEmpty { notes.append("rejected by: " + t.reasons.sorted { $0.value > $1.value }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")) }
    if !t.gainErrors.isEmpty { notes.append("gain err P95 \(fmt(percentile(t.gainErrors, 0.95) * 100))%") }
    if !t.times.isEmpty { notes.append("P50 \(fmt(percentile(t.times, 0.5))) P95 \(fmt(percentile(t.times, 0.95))) ms") }
    print(pad(name + (t.mustReject ? " *" : ""), 44) + lpad("\(t.total)", 6) + lpad("\(c)", 6) + lpad("\(r)", 6) + lpad("\(amb)", 6) + lpad("\(a)", 6) + lpad("\(w)", 6) + "  " + notes.joined(separator: ", "))
    hardFailures += w
}
print("* must reject; any acceptance is WRONG")
print("\nLong tracks (concatenated distinct songs), 1 s and 120 ms queries:")
for s in scaling {
    print("  \(s.minutes) min: build \(fmt(s.buildMs, 0)) ms, reference \(fmt(Double(s.bytes) / 1_048_576, 2)) MiB, first match \(fmt(s.cold)) ms, global 1 s P50 \(fmt(percentile(s.global, 0.5))) P95 \(fmt(percentile(s.global, 0.95))) ms (\(s.correct)/\(s.trials), ambig \(s.ambiguous)), global 120 ms P50 \(fmt(percentile(s.global120, 0.5))) P95 \(fmt(percentile(s.global120, 0.95))) ms (\(s.correct120)/\(s.trials120), ambig \(s.ambiguous120)), hinted P95 \(fmt(percentile(s.hinted, 0.95))) ms, verify 0.5 s P95 \(fmt(percentile(s.verify, 0.95))) ms")
}
let failures = order.flatMap { tallies[$0]!.failures }
if !failures.isEmpty {
    print("\nFailures (\(failures.count)), first 30:")
    failures.prefix(30).forEach { print("  " + $0) }
}
print("\nHard failures: \(hardFailures)")
exit(hardFailures == 0 ? 0 : 1)
