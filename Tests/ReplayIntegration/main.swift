import CryptoKit
import Foundation

// Integration harness for the Instant Replay pipeline as it is on disk:
// ReplayCapture (streaming append) -> ReplayVault (sealed files) -> ReplayCatalog (commit)
// -> reopen -> ReplayReader (locate via ReplayMatcher, render with gain and Original pass-through).
// No mocks. Ephemeral keys, temporary roots. Run with Tests/ReplayIntegration/run.sh.

// MARK: - Harness

nonisolated final class Box<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}

var failures: [String] = []
var findings: [String] = []
var checks = 0
var current = ""

func expect(_ condition: Bool, _ message: @autoclosure () -> String) {
    checks += 1
    guard !condition else { return }
    let line = "[\(current)] \(message())"
    failures.append(line)
    print("  FAIL \(line)")
}

/// Behaviour that is not a crash or a contract violation but that a reviewer should know about.
func finding(_ message: String) {
    let line = "[\(current)] \(message)"
    findings.append(line)
    print("  FINDING \(line)")
}

func expectThrows(_ message: String, _ body: () throws -> Void) {
    do {
        try body()
        expect(false, "\(message): expected an error, none thrown")
    } catch {
        checks += 1
    }
}

func section(_ name: String, _ body: () throws -> Void) {
    current = name
    print("▶ \(name)")
    let start = Date()
    do { try body() } catch { expect(false, "unexpected error: \(error)") }
    print(String(format: "  (%.2fs)", Date().timeIntervalSince(start)))
}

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

let rate = ReplayIndex.rate
let stemCount = 4
let fm = FileManager.default
var roots: [URL] = []

func makeRoot() -> URL {
    let url = fm.temporaryDirectory.appendingPathComponent("replay-integration-\(UUID().uuidString)", isDirectory: true)
    roots.append(url)
    return url
}

func makeVault(_ root: URL, _ key: SymmetricKey) throws -> ReplayVault {
    try ReplayVault(root: root, key: key)
}

// MARK: - Synthetic audio

/// Four clean stems (bass, drums, lead, texture) plus a dry stereo mix in the last two channels.
/// Non-repeating, never silent, dry peak below 0.9.
func synth(frames: Int, seed: UInt64) -> [[Float]] {
    var rng = SplitMix(seed)
    var bass = [Float](repeating: 0, count: frames)
    var drums = bass, lead = bass, texture = bass
    let tau = 2 * Float.pi / Float(rate)

    var phase: Float = 0, freq: Float = 55
    for i in 0..<frames {
        if i % 11_025 == 0 { freq = 55 * pow(2, Float(Int(rng.unit() * 24)) / 12) }
        phase += tau * freq
        if phase > 2 * .pi { phase -= 2 * .pi }
        bass[i] = 0.3 * sin(phase) + 0.08 * sin(2 * phase)
    }

    var next = 0, age = Int.max / 2
    for i in 0..<frames {
        if i == next { age = 0; next = i + 4_410 + Int(rng.unit() * 13_230) }
        let env = exp(-Float(age) / 1_500)
        drums[i] = env * (0.35 * rng.signed() + 0.3 * sin(tau * 60 * Float(age)))
        age += 1
    }

    var leadPhase: Float = 0, leadFreq: Float = 220, change = 0
    for i in 0..<frames {
        if i == change { leadFreq = 220 * pow(2, Float(Int(rng.unit() * 24)) / 12); change = i + 4_410 + Int(rng.unit() * 8_820) }
        let vibrato = 1 + 0.004 * sin(tau * 5 * Float(i))
        leadPhase += tau * leadFreq * vibrato
        if leadPhase > 2 * .pi { leadPhase -= 2 * .pi }
        var s: Float = 0
        for h in 1...4 { s += sin(Float(h) * leadPhase) / Float(h) }
        lead[i] = 0.12 * s
    }

    var lp: Float = 0
    for i in 0..<frames {
        lp = 0.9 * lp + 0.1 * rng.signed()
        texture[i] = 0.25 * lp + 0.02 * rng.signed()
    }

    var left = [Float](repeating: 0, count: frames), right = left
    for i in 0..<frames {
        left[i] = 0.3 * (bass[i] + 0.8 * drums[i] + 1.2 * lead[i] + texture[i])
        right[i] = 0.3 * (bass[i] + 1.2 * drums[i] + 0.8 * lead[i] + texture[i])
    }
    let peak = max(left.map(abs).max() ?? 0, right.map(abs).max() ?? 0)
    if peak > 0.9 {
        let scale = 0.9 / peak
        for i in 0..<frames { left[i] *= scale; right[i] *= scale }
    }
    return [bass, drums, lead, texture, left, right]
}

func mono(_ audio: [[Float]], _ range: Range<Int>, gain: Float = 1) -> [Float] {
    let l = audio[stemCount], r = audio[stemCount + 1]
    return range.map { (l[$0] + r[$0]) * 0.5 * gain }
}

func blocks(_ audio: [[Float]], size: Int, range: Range<Int>? = nil) -> [[[Float]]] {
    let range = range ?? 0..<audio[0].count
    return stride(from: range.lowerBound, to: range.upperBound, by: size).map { start in
        let r = start..<min(range.upperBound, start + size)
        return audio.map { Array($0[r]) }
    }
}

func makeEntry(frames: Int, track: String = "track-1", source: String = "spotify") -> ReplayEntry {
    ReplayEntry(id: UUID(), source: source, trackID: track, title: "Synthetic \(track)", artist: "Harness",
                model: "htdemucs", weights: "test", quality: "high", frames: frames)
}

// MARK: - Capture helpers

func finish(_ capture: ReplayCapture) -> Bool? {
    let box = Box<Bool?>(nil)
    let done = DispatchSemaphore(value: 0)
    capture.complete { ok in
        box.value = ok
        done.signal()
    }
    guard done.wait(timeout: .now() + 120) == .success else { return nil }
    return box.value
}

/// Appends paced so the 3-deep backlog never overflows, then awaits `complete`.
func capture(_ store: ReplayStore, _ entry: ReplayEntry, _ chunks: [[[Float]]], replacing: UUID? = nil,
             limit: Int64 = 1 << 32, pace: Bool = true) -> Bool? {
    let capture = ReplayCapture(store: store, entry: entry, replacing: replacing, limit: limit)
    for block in chunks {
        capture.append(block, elapsed: 0.125)
        if pace { store.queue.sync {} }
    }
    return finish(capture)
}

func entryDir(_ root: URL, _ id: UUID) -> URL { root.appendingPathComponent(id.uuidString) }
func exists(_ url: URL) -> Bool { fm.fileExists(atPath: url.path) }

func catalogEntries(_ store: ReplayStore) throws -> [ReplayEntry] {
    try store.queue.sync { try store.open().1.entries }
}

struct Fixture {
    let root: URL
    let key: SymmetricKey
    let vault: ReplayVault
    let store: ReplayStore
    let entry: ReplayEntry
    let audio: [[Float]]
}

func committedFixture(seconds: Double, seed: UInt64, block: Int = 30_000) throws -> Fixture {
    let root = makeRoot()
    let key = SymmetricKey(size: .bits256)
    let vault = try makeVault(root, key)
    let store = ReplayStore(root: root, vault: vault)
    let frames = Int(seconds * Double(rate))
    let audio = synth(frames: frames, seed: seed)
    let entry = makeEntry(frames: frames)
    let ok = capture(store, entry, blocks(audio, size: block))
    guard ok == true else { throw ReplayError.incomplete }
    return Fixture(root: root, key: key, vault: vault, store: store, entry: entry, audio: audio)
}

/// Reopens from disk with a fresh vault instance and a fresh store, as after relaunch.
func reopen(_ f: Fixture, key: SymmetricKey? = nil) throws -> (ReplayStore, ReplayVault, [ReplayEntry]) {
    let vault = try makeVault(f.root, key ?? f.key)
    let store = ReplayStore(root: f.root, vault: vault)
    return (store, vault, try catalogEntries(store))
}

func compareRender(_ out: [[Float]], _ audio: [[Float]], frame: Int, gain: Float, dry: [[Float]], label: String) {
    let n = dry[0].count
    expect(out.count == stemCount + 2, "\(label): \(out.count) channels")
    guard out.count == stemCount + 2 else { return }
    var worst = 0, mismatches = 0
    for c in 0..<stemCount {
        for i in 0..<n where out[c][i] != audio[c][frame + i] * gain {
            mismatches += 1
            worst = max(worst, i)
        }
    }
    expect(mismatches == 0, "\(label): \(mismatches) stem samples differ (last at \(worst))")
    expect(out[stemCount] == dry[0] && out[stemCount + 1] == dry[1], "\(label): dry channels not passed through")
}

func noise(_ n: Int, seed: UInt64) -> [[Float]] {
    var rng = SplitMix(seed)
    return (0..<2).map { _ in (0..<n).map { _ in 0.3 * rng.signed() } }
}

// MARK: - Main pipeline

let frames = 12 * rate   // 529 200 frames, 24 chunk files with 30 000-frame appends
let appendSize = 30_000  // not chunk aligned: each append writes a 22 050 and a 7 950 frame file
var main: Fixture!

section("streaming capture commits") {
    let root = makeRoot()
    let key = SymmetricKey(size: .bits256)
    let vault = try makeVault(root, key)
    let store = ReplayStore(root: root, vault: vault)
    let audio = synth(frames: frames, seed: 1)
    let entry = makeEntry(frames: frames)
    let started = Date()
    let ok = capture(store, entry, blocks(audio, size: appendSize))
    print(String(format: "  captured %.1fs of 6-channel audio in %.2fs", Double(frames) / Double(rate), Date().timeIntervalSince(started)))
    expect(ok == true, "complete reported \(String(describing: ok))")
    let entries = try catalogEntries(store)
    expect(entries.count == 1 && entries.first?.id == entry.id, "catalog has \(entries.map(\.id))")
    expect((entries.first?.bytes ?? 0) > 0, "entry bytes not measured")
    let dir = entryDir(root, entry.id)
    expect(exists(dir.appendingPathComponent("index")), "index missing")
    expect(exists(dir.appendingPathComponent("reference")), "reference missing")
    let reference = try ReplayMatcher.Reference(serialized: vault.read(entry.id.uuidString + "/reference"))
    let signal = mono(audio, 0..<frames)
    let matcher = ReplayMatcher(reference: signal, sampleRate: Double(rate))
    expect(reference == matcher.reference, "incremental reference differs from whole-file analysis")
    let q = Array(signal.prefix(rate))
    expect(matcher.verify(q, at: Int.max) == nil, "oversized position accepted")
    expect(matcher.verify(q, at: Int.min) == nil, "negative position accepted")
    expect(matcher.match(q, near: Int.max)?.frame == 0, "out-of-range hint prevented global recovery")

    let index = try JSONDecoder().decode(ReplayIndex.self, from: vault.read(entry.id.uuidString + "/index"))
    var expected: [Int] = []
    for start in stride(from: 0, to: frames, by: appendSize) {
        for sub in stride(from: start, to: min(frames, start + appendSize), by: ReplayIndex.chunk) { expected.append(sub) }
    }
    expect(index.offsets == expected, "offsets \(index.offsets.prefix(6))… expected \(expected.prefix(6))…")
    expect(index.channels == stemCount && index.frames == frames, "index channels \(index.channels) frames \(index.frames)")
    let files = try fm.contentsOfDirectory(atPath: dir.path).filter { Int($0) != nil }
    expect(files.count == expected.count, "\(files.count) chunk files, expected \(expected.count)")
    let raw = Double(frames * stemCount * 4)
    print(String(format: "  on disk %.1f MB (raw stems %.1f MB)", Double(entries.first?.bytes ?? 0) / 1e6, raw / 1e6))
    main = Fixture(root: root, key: key, vault: vault, store: store, entry: entry, audio: audio)
}

guard main != nil else {
    print("Main capture failed; cannot continue.\n\(failures.joined(separator: "\n"))")
    exit(1)
}

var reader: ReplayReader!

section("reopen from disk") {
    let (_, vault, entries) = try reopen(main)
    guard let entry = entries.first(where: { $0.id == main.entry.id }) else {
        expect(false, "entry missing after reopen")
        return
    }
    expect(entry.frames == frames && entry.trackID == main.entry.trackID, "entry fields changed: \(entry)")
    reader = try ReplayReader(entry: entry, vault: vault, channels: stemCount)
    expectThrows("reader with wrong channel count") { _ = try ReplayReader(entry: entry, vault: vault, channels: 2) }
    var altered = entry
    altered.frames -= 1
    expectThrows("reader with entry frames not matching index") { _ = try ReplayReader(entry: altered, vault: vault, channels: stemCount) }
}

section("locate") {
    guard let reader else { expect(false, "no reader"); return }
    let second = rate
    let positions = [0, ReplayIndex.chunk - 1, 3 * second, Int(7.3 * Double(second)), 100_003, frames - second]
    for position in positions {
        for gain: Float in [1, 0.5, 1.7] {
            let query = mono(main.audio, position..<position + second, gain: gain)
            let t = Date()
            let hit = reader.locate(query)
            let ms = Date().timeIntervalSince(t) * 1000
            expect(hit?.frame == position, "global locate at \(position) gain \(gain) -> \(String(describing: hit))")
            if let hit { expect(abs(hit.gain / gain - 1) < 0.01, "gain at \(position): \(hit.gain) expected \(gain)") }
            if position == 3 * second && gain == 1 { print(String(format: "  global 1 s query: %.1f ms", ms)) }
            let verified = reader.locate(query, at: position)
            expect(verified?.frame == position, "verify at \(position) gain \(gain) -> \(String(describing: verified))")
        }
    }
    // Short query, only usable with an expected position.
    let short = mono(main.audio, 200_000..<200_000 + rate / 10)
    expect(reader.locate(short, at: 200_000)?.frame == 200_000, "100 ms verify failed")
    // Wrong expectation: seek happened.
    let query = mono(main.audio, 200_000..<200_000 + rate)
    expect(reader.locate(query, at: 200_000 + 4_410) == nil, "verify accepted a 100 ms wrong position")
    expect(reader.locate(query, at: 50_000) == nil, "verify accepted a far wrong position")
    expect(reader.locate(query, at: -1) == nil, "negative expected accepted")
    expect(reader.locate(query, at: frames) == nil, "expected past end accepted")
    expect(reader.locate([]) == nil, "empty query accepted")
    expect(reader.locate([Float](repeating: 0.1, count: frames + 1)) == nil, "over-long query accepted")
}

section("render seeks across chunk files, gain and Original") {
    guard let reader else { expect(false, "no reader"); return }
    let index = try JSONDecoder().decode(ReplayIndex.self, from: main.vault.read(main.entry.id.uuidString + "/index"))
    var rng = SplitMix(77)
    var renders = 0
    // Straddle every file boundary, alternating forward and backward seeks.
    for (k, offset) in index.offsets.dropFirst().enumerated() {
        let frame = k.isMultiple(of: 2) ? offset - 3 : max(0, offset - 600)
        let n = k.isMultiple(of: 2) ? 7 : 1_200
        let dry = noise(n, seed: UInt64(k))
        compareRender(try reader.render(dry, frame: frame, gain: 1), main.audio, frame: frame, gain: 1, dry: dry, label: "boundary \(offset)")
        renders += 1
    }
    // Random seeks, including spans over three files and backwards jumps.
    for r in 0..<200 {
        let n = 1 + Int(rng.unit() * 50_000)
        let frame = Int(rng.unit() * Float(frames - n))
        let dry = noise(n, seed: UInt64(1_000 + r))
        compareRender(try reader.render(dry, frame: frame, gain: 1), main.audio, frame: frame, gain: 1, dry: dry, label: "random \(frame)+\(n)")
        renders += 1
    }
    // Edges.
    let tail = noise(512, seed: 5)
    compareRender(try reader.render(tail, frame: frames - 512, gain: 1), main.audio, frame: frames - 512, gain: 1, dry: tail, label: "tail")
    let whole = noise(frames, seed: 6)
    compareRender(try reader.render(whole, frame: 0, gain: 1), main.audio, frame: 0, gain: 1, dry: whole, label: "whole track")
    print("  \(renders + 2) renders compared bit-exact")

    // Gain change ramps over 220 frames, then holds.
    let n = 1_024, frame = 300_000
    let dry = noise(n, seed: 9)
    let out = try reader.render(dry, frame: frame, gain: 0.5)
    var rampErrors = 0
    for c in 0..<stemCount {
        for i in 0..<n {
            let scale: Float = 1 + (0.5 - 1) * min(1, Float(i + 1) / 220)
            if out[c][i] != main.audio[c][frame + i] * scale { rampErrors += 1 }
        }
    }
    expect(rampErrors == 0, "gain ramp 1 -> 0.5: \(rampErrors) samples differ")
    let held = try reader.render(dry, frame: frame + n, gain: 0.5)
    compareRender(held, main.audio, frame: frame + n, gain: 0.5, dry: dry, label: "held gain 0.5")
    let mutedDry = noise(64, seed: 10)
    _ = try reader.render(mutedDry, frame: 10, gain: 0) // ramp to 0
    let muted = try reader.render(mutedDry, frame: 74, gain: 0)
    expect(muted.prefix(stemCount).allSatisfy { $0.allSatisfy { $0 == 0 } }, "gain 0 not silent")
    expect(muted[stemCount] == mutedDry[0] && muted[stemCount + 1] == mutedDry[1], "Original not passed through at gain 0")

    // Rejected arguments.
    let ok = noise(16, seed: 11)
    expectThrows("one dry channel") { _ = try reader.render([ok[0]], frame: 0, gain: 1) }
    expectThrows("three dry channels") { _ = try reader.render(ok + [ok[0]], frame: 0, gain: 1) }
    expectThrows("unequal dry") { _ = try reader.render([ok[0], Array(ok[1].prefix(8))], frame: 0, gain: 1) }
    expectThrows("negative frame") { _ = try reader.render(ok, frame: -1, gain: 1) }
    expectThrows("past end") { _ = try reader.render(ok, frame: frames - 15, gain: 1) }
    expectThrows("NaN gain") { _ = try reader.render(ok, frame: 0, gain: .nan) }
    expectThrows("infinite gain") { _ = try reader.render(ok, frame: 0, gain: .infinity) }
    // An empty dry block is accepted? Record what happens.
    do {
        let empty = try reader.render([[], []], frame: 0, gain: 1)
        expect(empty.count == stemCount + 2 && empty.allSatisfy(\.isEmpty), "empty render returned \(empty.map(\.count))")
    } catch {
        finding("render of an empty block throws \(error)")
    }
    // After rejections the reader still renders correctly.
    let after = noise(4_000, seed: 12)
    compareRender(try reader.render(after, frame: 400_000, gain: 1), main.audio, frame: 400_000, gain: 1, dry: after, label: "after rejections")
}

section("mismatch") {
    guard let reader else { expect(false, "no reader"); return }
    let other = synth(frames: 6 * rate, seed: 2)
    var accepted = 0
    for start in stride(from: 0, to: 5 * rate, by: rate / 2) {
        let query = mono(other, start..<start + rate)
        if let hit = reader.locate(query) { accepted += 1; print("  other track matched at \(hit)") }
        if reader.locate(query, at: start) != nil { accepted += 1 }
    }
    expect(accepted == 0, "\(accepted) locates accepted audio from another track")
    expect(reader.locate([Float](repeating: 0, count: rate)) == nil, "silence matched")
    expect(reader.locate([Float](repeating: 0, count: rate), at: 1_000) == nil, "silence verified")
    var rng = SplitMix(3)
    expect(reader.locate((0..<rate).map { _ in 0.2 * rng.signed() }) == nil, "white noise matched")
    let tone = (0..<rate).map { 0.3 * sin(2 * Float.pi * 440 * Float($0) / Float(rate)) }
    expect(reader.locate(tone) == nil, "pure tone matched")
    var nanQuery = mono(main.audio, 0..<rate)
    nanQuery[100] = .nan
    expect(reader.locate(nanQuery) == nil, "NaN query matched")
    // Contaminated: the track under loud unrelated audio (e.g. a notification over it).
    let contaminated = zip(mono(main.audio, 150_000..<150_000 + rate), mono(other, 0..<rate)).map { $0 + 2 * $1 }
    if let hit = reader.locate(contaminated, at: 150_000) { finding("verify accepted audio under 2x louder foreign audio: \(hit)") }
}

// MARK: - Capture rejection

/// Runs a capture expected to be refused and checks nothing is left behind or committed.
func rejected(_ name: String, frames: Int, seed: UInt64 = 4, limit: Int64 = 1 << 32, pace: Bool = true,
              prepare: (ReplayStore, ReplayEntry) throws -> Void = { _, _ in },
              chunks: ([[Float]]) -> [[[Float]]]) throws {
    let root = makeRoot()
    let store = ReplayStore(root: root, vault: try makeVault(root, SymmetricKey(size: .bits256)))
    let entry = makeEntry(frames: frames)
    try prepare(store, entry)
    let audio = synth(frames: frames, seed: seed)
    let ok = capture(store, entry, chunks(audio), limit: limit, pace: pace)
    store.queue.sync {}
    expect(ok == false, "\(name): complete reported \(String(describing: ok))")
    expect(!exists(entryDir(root, entry.id)), "\(name): staged directory left behind")
    expect(try catalogEntries(store).isEmpty, "\(name): catalog not empty")
}

section("bad capture rejection") {
    let n = 2 * rate
    try rejected("NaN in a stem", frames: n) { audio in
        var a = audio; a[1][30_000] = .nan; return blocks(a, size: 22_050)
    }
    try rejected("NaN in right dry channel", frames: n) { audio in
        var a = audio; a[stemCount + 1][5] = .nan; return blocks(a, size: 22_050)
    }
    try rejected("infinity in dry", frames: n) { audio in
        var a = audio; a[stemCount][5] = .infinity; return blocks(a, size: 22_050)
    }
    try rejected("dry clipping at 1.0", frames: n) { audio in
        var a = audio; a[stemCount + 1][40_000] = 1; return blocks(a, size: 22_050)
    }
    try rejected("odd channel count", frames: n) { audio in blocks(Array(audio.dropFirst()), size: 22_050) }
    try rejected("two channels only", frames: n) { audio in blocks(Array(audio.suffix(2)), size: 22_050) }
    try rejected("channel count changes", frames: n) { audio in
        var b = blocks(audio, size: 22_050)
        b[2] = [b[2][0], b[2][1]] + b[2]   // 8 channels mid stream
        return b
    }
    try rejected("unequal channel lengths", frames: n) { audio in
        var b = blocks(audio, size: 22_050)
        b[1][2].removeLast()
        return b
    }
    try rejected("empty block", frames: n) { audio in
        var b = blocks(audio, size: 22_050)
        b.insert(audio.map { _ in [Float]() }, at: 1)
        return b
    }
    try rejected("short capture", frames: n) { audio in Array(blocks(audio, size: 22_050).dropLast()) }
    try rejected("extra block after the end", frames: n) { audio in
        blocks(audio, size: 22_050) + [blocks(audio, size: 1_000)[0]]
    }
    try rejected("over 5 s of dry silence", frames: 8 * rate) { audio in
        var a = audio
        for c in [stemCount, stemCount + 1] { for i in rate..<(7 * rate) { a[c][i] = 0 } }
        return blocks(a, size: 22_050)
    }
    try rejected("size limit", frames: n, limit: 50_000) { audio in blocks(audio, size: 22_050) }
    try rejected("excluded track", frames: n, prepare: { store, entry in
        try store.queue.sync { try store.open().1.exclude(source: entry.source, trackID: entry.trackID) }
    }) { audio in blocks(audio, size: 22_050) }
    try rejected("backlog overflow (unpaced)", frames: 20 * rate, pace: false) { audio in blocks(audio, size: 2_048) }

    // Dry silence just under 5 s is fine.
    do {
        let root = makeRoot()
        let store = ReplayStore(root: root, vault: try makeVault(root, SymmetricKey(size: .bits256)))
        var audio = synth(frames: 8 * rate, seed: 4)
        for c in [stemCount, stemCount + 1] { for i in rate..<(rate + 5 * rate - 10) { audio[c][i] = 0 } }
        let entry = makeEntry(frames: 8 * rate)
        expect(capture(store, entry, blocks(audio, size: 22_050)) == true, "4.99 s silence rejected")
    }
    // A last block that runs past entry.frames is truncated, not refused.
    do {
        let root = makeRoot()
        let store = ReplayStore(root: root, vault: try makeVault(root, SymmetricKey(size: .bits256)))
        let audio = synth(frames: n, seed: 4)
        let entry = makeEntry(frames: n - 1_000)
        expect(capture(store, entry, blocks(audio, size: 22_050)) == true, "overlong final block refused")
    }
    // Cancel mid stream, then complete twice.
    do {
        let root = makeRoot()
        let store = ReplayStore(root: root, vault: try makeVault(root, SymmetricKey(size: .bits256)))
        let audio = synth(frames: n, seed: 4)
        let entry = makeEntry(frames: n)
        let c = ReplayCapture(store: store, entry: entry, replacing: nil, limit: 1 << 32)
        let b = blocks(audio, size: 22_050)
        c.append(b[0]); store.queue.sync {}
        expect(exists(entryDir(root, entry.id)), "first chunk not staged")
        c.cancel()
        for block in b.dropFirst() { c.append(block) }
        expect(finish(c) == false, "complete after cancel succeeded")
        expect(finish(c) == false, "second complete succeeded")
        store.queue.sync {}
        expect(!exists(entryDir(root, entry.id)), "cancelled capture left files")
    }
    // Complete twice on a good capture: the second must not commit again or delete the first.
    do {
        let root = makeRoot()
        let store = ReplayStore(root: root, vault: try makeVault(root, SymmetricKey(size: .bits256)))
        let audio = synth(frames: n, seed: 4)
        let entry = makeEntry(frames: n)
        let c = ReplayCapture(store: store, entry: entry, replacing: nil, limit: 1 << 32)
        for block in blocks(audio, size: 22_050) { c.append(block); store.queue.sync {} }
        expect(finish(c) == true, "good capture refused")
        expect(finish(c) == false, "second complete reported success")
        store.queue.sync {}
        let count = try catalogEntries(store).count
        expect(exists(entryDir(root, entry.id)) && count == 1, "second complete damaged the entry")
    }
    // Idle maintenance during staging must not sweep the staged directory.
    do {
        let root = makeRoot()
        let store = ReplayStore(root: root, vault: try makeVault(root, SymmetricKey(size: .bits256)))
        let audio = synth(frames: n, seed: 4)
        let entry = makeEntry(frames: n)
        let c = ReplayCapture(store: store, entry: entry, replacing: nil, limit: 1 << 32)
        let b = blocks(audio, size: 22_050)
        c.append(b[0]); store.queue.sync {}
        try store.queue.sync { try store.maintain(limit: 1 << 32, force: true) }
        expect(exists(entryDir(root, entry.id)), "maintenance swept a staged capture")
        for block in b.dropFirst() { c.append(block); store.queue.sync {} }
        expect(finish(c) == true, "capture refused after maintenance")
    }
}

section("replace and evict") {
    let f = try committedFixture(seconds: 3, seed: 20)
    try f.store.queue.sync { try f.store.open().1.pin(f.entry.id) }
    let upgrade = makeEntry(frames: f.entry.frames)
    expect(capture(f.store, upgrade, blocks(f.audio, size: 30_000), replacing: f.entry.id) == true, "replacement refused")
    let entries = try catalogEntries(f.store)
    expect(entries.map(\.id) == [upgrade.id], "after replace: \(entries.map(\.id))")
    expect(entries.first?.pinned == true, "pin not carried over")
    let elapsed = Double(blocks(f.audio, size: 30_000).count) * 0.125
    expect(entries.first?.processingSeconds == elapsed, "lost measured processing time")
    expect(!exists(entryDir(f.root, f.entry.id)), "replaced directory not deleted")

    // Mismatched replacement is refused and leaves the catalog intact.
    let wrong = makeEntry(frames: f.entry.frames, track: "other-track")
    expect(capture(f.store, wrong, blocks(f.audio, size: 30_000), replacing: upgrade.id) == false, "cross-track replacement accepted")
    expect(try catalogEntries(f.store).map(\.id) == [upgrade.id], "catalog changed by refused replacement")
    expect(!exists(entryDir(f.root, wrong.id)), "refused replacement left files")

    // Eviction: an unpinned older entry gives way under the limit.
    let size = entries.first?.bytes ?? 0
    let blocked = ReplayCapture(store: f.store, entry: wrong, replacing: nil, limit: size)
    blocked.append(blocks(f.audio, size: 30_000)[0])
    f.store.queue.sync {}
    expect(!exists(entryDir(f.root, wrong.id)), "wrote audio despite a full pinned budget")
    expect(finish(blocked) == false, "committed despite a full pinned budget")
    try f.store.queue.sync { try f.store.open().1.unpin(upgrade.id) }
    let other = synth(frames: f.entry.frames, seed: 21)
    let second = makeEntry(frames: f.entry.frames, track: "track-2")
    let limit = size + size / 2
    expect(capture(f.store, second, blocks(other, size: 30_000), limit: limit) == true, "second entry refused under limit")
    expect(try catalogEntries(f.store).map(\.id) == [second.id], "eviction did not drop the older entry")
    expect(!exists(entryDir(f.root, upgrade.id)), "evicted directory remains")

    // Orphans are swept at idle.
    let orphan = entryDir(f.root, UUID())
    try fm.createDirectory(at: orphan, withIntermediateDirectories: true)
    try f.store.queue.sync { try f.store.maintain(limit: 1 << 32, force: true) }
    expect(!exists(orphan), "orphan not swept")
    expect(exists(entryDir(f.root, second.id)), "maintenance removed a live entry")
}

// MARK: - Corruption

func flipByte(_ url: URL, at fraction: Double = 0.5) throws {
    var data = try Data(contentsOf: url)
    let i = Int(Double(data.count) * fraction)
    data[i] ^= 0x5A
    try data.write(to: url)
}

section("corruption") {
    let f = try committedFixture(seconds: 4, seed: 30)
    let dir = entryDir(f.root, f.entry.id)
    let prefix = f.entry.id.uuidString + "/"
    let dry = noise(1_000, seed: 31)

    // Flipped byte in one chunk: that chunk fails, the rest still render.
    do {
        let file = dir.appendingPathComponent("30000")
        let backup = try Data(contentsOf: file)
        try flipByte(file)
        let r = try ReplayReader(entry: f.entry, vault: f.vault, channels: stemCount)
        compareRender(try r.render(dry, frame: 0, gain: 1), f.audio, frame: 0, gain: 1, dry: dry, label: "intact chunk")
        expectThrows("render over flipped chunk") { _ = try r.render(dry, frame: 31_000, gain: 1) }
        compareRender(try r.render(dry, frame: 60_000, gain: 1), f.audio, frame: 60_000, gain: 1, dry: dry, label: "chunk after corrupt one")
        try backup.write(to: file)
        compareRender(try r.render(dry, frame: 31_000, gain: 1), f.audio, frame: 31_000, gain: 1, dry: dry, label: "restored chunk")
    }
    // Truncated and deleted chunks.
    do {
        let file = dir.appendingPathComponent("22050")
        let backup = try Data(contentsOf: file)
        try backup.prefix(backup.count - 100).write(to: file)
        let r = try ReplayReader(entry: f.entry, vault: f.vault, channels: stemCount)
        expectThrows("render over truncated chunk") { _ = try r.render(dry, frame: 22_100, gain: 1) }
        try fm.removeItem(at: file)
        let r2 = try ReplayReader(entry: f.entry, vault: f.vault, channels: stemCount)
        expectThrows("render over missing chunk") { _ = try r2.render(dry, frame: 22_100, gain: 1) }
        try backup.write(to: file)
    }
    // A validly sealed chunk with the wrong frame count.
    do {
        let path = prefix + "52050"
        let backup = try f.vault.readAudio(path)
        try f.vault.writeAudio(backup.map { Array($0.prefix(100)) }, to: path)
        let r = try ReplayReader(entry: f.entry, vault: f.vault, channels: stemCount)
        expectThrows("render over short chunk") { _ = try r.render(dry, frame: 52_100, gain: 1) }
        try f.vault.writeAudio(backup.map { _ in [Float](repeating: 0, count: backup[0].count) } + [backup[0]], to: path)
        let r2 = try ReplayReader(entry: f.entry, vault: f.vault, channels: stemCount)
        expectThrows("render over chunk with extra channel") { _ = try r2.render(dry, frame: 52_100, gain: 1) }
        try f.vault.writeAudio(backup, to: path)
    }
    // Whole-file swap of two equal-length chunks, and a chunk moved in from another entry.
    // The vault authenticates each relative path, so both must be refused, never rendered.
    do {
        let a = dir.appendingPathComponent("0"), b = dir.appendingPathComponent("30000")
        let da = try Data(contentsOf: a), db = try Data(contentsOf: b)
        try db.write(to: a); try da.write(to: b)
        let r = try ReplayReader(entry: f.entry, vault: f.vault, channels: stemCount)
        do {
            let out = try r.render(dry, frame: 0, gain: 1)
            let wrong = out[0] == Array(f.audio[0][30_000..<31_000])
            expect(false, "swapped chunk files 0 and 30000 rendered\(wrong ? " the wrong stems silently" : "")")
        } catch { checks += 1 }
        try da.write(to: a); try db.write(to: b)
    }
    // Index and reference.
    for name in ["index", "reference"] {
        let file = dir.appendingPathComponent(name)
        let backup = try Data(contentsOf: file)
        try flipByte(file)
        expectThrows("reader with flipped \(name)") { _ = try ReplayReader(entry: f.entry, vault: f.vault, channels: stemCount) }
        try Data().write(to: file)
        expectThrows("reader with empty \(name)") { _ = try ReplayReader(entry: f.entry, vault: f.vault, channels: stemCount) }
        try backup.write(to: file)
    }
    // Sealed but inconsistent index contents.
    do {
        let original = try f.vault.read(prefix + "index")
        let good = try JSONDecoder().decode(ReplayIndex.self, from: original)
        var forged: [(String, ReplayIndex)] = []
        var gap = good; gap.offsets.remove(at: 1); forged.append(("offset gap over a chunk", gap))
        var start = good; start.offsets[0] = 5; forged.append(("first offset not 0", start))
        var order = good; order.offsets.swapAt(1, 2); forged.append(("offsets out of order", order))
        var frames = good; frames.frames += 1; forged.append(("frames mismatch", frames))
        var empty = good; empty.offsets = []; forged.append(("no offsets", empty))
        var negative = good; negative.offsets[1] = -1; forged.append(("negative offset", negative))
        for (label, index) in forged {
            try f.vault.write(JSONEncoder().encode(index), to: prefix + "index")
            expectThrows("reader with \(label)") { _ = try ReplayReader(entry: f.entry, vault: f.vault, channels: stemCount) }
        }
        try f.vault.write(Data("{".utf8), to: prefix + "index")
        expectThrows("reader with malformed index JSON") { _ = try ReplayReader(entry: f.entry, vault: f.vault, channels: stemCount) }
        try f.vault.write(original, to: prefix + "index")
        // Reference from a different length recording.
        let refBackup = try f.vault.read(prefix + "reference")
        let other = ReplayMatcher.Reference(samples: mono(f.audio, 0..<rate), sampleRate: Double(rate))
        try f.vault.write(other.serialized(), to: prefix + "reference")
        expectThrows("reader with reference of wrong length") { _ = try ReplayReader(entry: f.entry, vault: f.vault, channels: stemCount) }
        try f.vault.write(refBackup, to: prefix + "reference")
    }
    // The fixture still reads after all restorations.
    let r = try ReplayReader(entry: f.entry, vault: f.vault, channels: stemCount)
    compareRender(try r.render(dry, frame: 100_000, gain: 1), f.audio, frame: 100_000, gain: 1, dry: dry, label: "after restore")

    // Wrong key.
    expectThrows("catalog opened with another key") { _ = try reopen(f, key: SymmetricKey(size: .bits256)) }
    expectThrows("reader with another key") {
        _ = try ReplayReader(entry: f.entry, vault: try makeVault(f.root, SymmetricKey(size: .bits256)), channels: stemCount)
    }

    // Manifest slots: gen 1 (commit) in manifest-1, gen 2 (pin) in manifest-0.
    try f.store.queue.sync { try f.store.open().1.pin(f.entry.id) }
    let slot0 = f.root.appendingPathComponent("catalog/manifest-0"), slot1 = f.root.appendingPathComponent("catalog/manifest-1")
    let s0 = try Data(contentsOf: slot0), s1 = try Data(contentsOf: slot1)
    expect(try reopen(f).2.first?.pinned == true, "pin not persisted")
    try flipByte(slot0)
    let fallback = try reopen(f).2
    expect(fallback.map(\.id) == [f.entry.id] && fallback.first?.pinned == false, "torn newest slot did not fall back to previous generation: \(fallback)")
    try flipByte(slot1)
    do {
        _ = try reopen(f)
        expect(false, "both slots corrupt: catalog opened")
    } catch let error as ReplayCatalogError {
        expect(error == .manifestUnreadable, "both slots corrupt threw \(error)")
    }
    expect(exists(dir), "unreadable manifest deleted entry data")
    try s0.write(to: slot0); try s1.write(to: slot1)
    // Swapped slots break the parity rule and must be ignored rather than trusted.
    try s1.write(to: slot0); try s0.write(to: slot1)
    do {
        _ = try reopen(f)
        expect(false, "swapped slots: catalog opened")
    } catch { checks += 1 }
    try s0.write(to: slot0); try s1.write(to: slot1)

    // Entry directory deleted behind the catalog's back is dropped on reopen.
    try fm.removeItem(at: dir)
    expect(try reopen(f).2.isEmpty, "entry with missing directory kept")
}

// An explicit Clear All must not rely on being able to decrypt the catalog.
do {
    let fixture = try committedFixture(seconds: 6, seed: 347)
    let locked = ReplayStore(root: fixture.root, vault: try makeVault(fixture.root, SymmetricKey(size: .bits256)))
    do {
        _ = try catalogEntries(locked)
        expect(false, "unexpected access with different key")
    } catch ReplayCatalogError.manifestUnreadable { checks += 1 }
    try locked.queue.sync { try locked.deleteAll() }
    expect(!exists(fixture.root), "confirmed delete retained inaccessible data")
    try locked.queue.sync { try locked.deleteAll() }
    expect(try catalogEntries(locked).isEmpty, "deleted store did not reopen empty")
    try locked.queue.sync { try locked.deleteAll() }
    expect(!exists(fixture.root), "open catalog survived deletion")
    expect(try catalogEntries(locked).isEmpty, "in-memory catalog resurrected entries")
}

// MARK: - Report

for root in roots { try? fm.removeItem(at: root) }
print("\n\(checks) checks, \(failures.count) failures, \(findings.count) findings")
if !findings.isEmpty { print("Findings:\n" + findings.map { "  - " + $0 }.joined(separator: "\n")) }
if !failures.isEmpty { print("Failures:\n" + failures.map { "  - " + $0 }.joined(separator: "\n")) }
exit(failures.isEmpty ? 0 : 1)
