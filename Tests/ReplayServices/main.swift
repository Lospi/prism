import CryptoKit
import Foundation
import Synchronization

func run(_ source: String, _ id: String) throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let key = SymmetricKey(size: .bits256)
    func fresh() throws -> ReplayStore {
        ReplayStore(root: root, vault: try ReplayVault(root: root, key: key))
    }
    let rate = ReplayIndex.rate
    let data = synthTrack(frames: 4 * rate, sampleRate: Double(rate), seed: 451)
    let dry = Array(data.suffix(2))
    let intent = ReplayIntent(source: source, trackID: id, title: "Fixture", artist: "Test", frames: rate * 30,
        model: "test", quality: "Studio", continuous: false, batteryUpgrades: true, idleMinutes: 5, limit: 100_000_000)
    let store = try fresh()
    let active = Mutex(false)
    func pipeline(_ store: ReplayStore, prior: Int = 0) throws -> ReplayPipeline {
        try ReplayPipeline(intent: intent, store: store, weights: "v1", channels: 8, verifiedStart: false,
            previousFrames: prior, listening: { active.withLock { $0 } })
    }
    do { _ = try pipeline(store); fatalError("inactive capture") } catch ReplayError.invalid {}
    active.withLock { $0 = true }
    let capture = try pipeline(store, prior: 50)
    guard case .live = capture.accept(dry) else { fatalError("expected live") }
    capture.capture(data.map { Array(repeating: Float(0.3), count: 50) + $0 }, elapsed: 1)
    // The final inference can return after pause. Keep only the earlier interval.
    guard case .live = capture.accept(dry) else { fatalError("expected live tail") }
    active.withLock { $0 = false }
    capture.capture(data, elapsed: 1)
    capture.finishListening()
    active.withLock { $0 = true }
    store.queue.sync {}
    let other = try fresh()
    let entries = try other.queue.sync { try other.open().1.entries }
    precondition(entries.count == 1 && entries[0].frames == 4 * rate)
    let hit = try pipeline(other)
    guard case .cached(let block) = hit.accept(dry.map { Array($0.prefix(rate / 2)) }) else { fatalError("no hit") }
    precondition(block == data.map { Array($0.prefix(rate / 2)) })
    precondition(!hit.wantsUpgrade)
    active.withLock { $0 = false }
    guard case .live = hit.accept(dry) else { fatalError("revoked playback") }
    active.withLock { $0 = true }
    let padded = try pipeline(other)
    let silence = [Float](repeating: 0, count: 3_201)
    let opening = dry.map { silence + $0.prefix(8_820) }
    guard case .cached(let aligned) = padded.accept(opening) else { fatalError("silent opening") }
    precondition(aligned == data.map { silence + $0.prefix(8_820) })
    guard case .cached(let continuation) = padded.accept(dry.map { Array($0[8_820..<13_230]) }) else {
        fatalError("position drift after padding")
    }
    precondition(continuation == data.map { Array($0[8_820..<13_230]) })
    // The second seek starts before the interval saved by the first.
    // Preserve both live channels and never render stems outside the overlap.
    for (lead, size) in [(882, 5_292), (3_431, 19_926), (4_410, 24_944)] {
        let negative = try pipeline(other)
        let before = dry.map { Array($0[(rate - lead)..<rate]) }
        let signal = zip(before, dry).map { $0 + $1.prefix(size) }
        guard case .cached(let output) = negative.accept(signal) else { fatalError("negative lag \(lead)") }
        precondition(Array(output.suffix(2)) == signal)
        for c in 0..<8 {
            precondition(output[c] == Array(repeating: Float.zero, count: lead) + data[c].prefix(size))
        }
        guard case .cached(let next) = negative.accept(dry.map { Array($0[size..<(size + 4_410)]) })
        else { fatalError("drift after negative offset") }
        precondition(next == data.map { Array($0[size..<(size + 4_410)]) })
    }
    // A quiet intro has no usable first 60 ms. A negative starting lag
    // forces acquisition through the audible suffix of the same recording.
    let quietRoot = root.appending(path: "quiet")
    let quietStore = ReplayStore(root: quietRoot, vault: try ReplayVault(root: quietRoot, key: key))
    var quietIntent = intent
    quietIntent.trackID += "-quiet"
    func quietPipeline() throws -> ReplayPipeline {
        try ReplayPipeline(intent: quietIntent, store: quietStore, weights: "v1", channels: 8,
                           verifiedStart: false, listening: { true })
    }
    let intro = data.map { Array(repeating: Float(0.0000001), count: 8_820) + $0.dropFirst(8_820) }
    let writer = try quietPipeline()
    guard case .live = writer.accept(Array(intro.suffix(2))) else { fatalError("intro capture") }
    writer.capture(intro, elapsed: 1)
    writer.finishListening()
    quietStore.queue.sync {}
    let quietHit = try quietPipeline()
    let introInput = intro.suffix(2).map { Array(repeating: Float(0.0000001), count: 91) + $0.prefix(19_926) }
    guard case .cached(let recoveredIntro) = quietHit.accept(introInput) else { fatalError("quiet onset") }
    precondition(Array(recoveredIntro.suffix(2)) == introInput)
    precondition(recoveredIntro[0] == Array(repeating: Float.zero, count: 91) + intro[0].prefix(19_926))
    let sliding = try pipeline(other)
    let shifted = dry.map { Array($0[(rate - 3_431)..<rate]) + $0.prefix(rate / 2) }
    for start in stride(from: 0, to: rate / 2, by: 235) {
        let slice = shifted.map { Array($0[start..<(start + 235)]) }
        switch sliding.accept(slice) {
        case .collecting: continue
        case .live: fatalError("sliding probe failed")
        case .cached(let recovered):
            precondition(Array(recovered.suffix(2)) == shifted.map { Array($0.prefix(start + 235)) })
        }
        break
    }
    precondition(sliding.isCached)
    let unbounded = try pipeline(other)
    let early = dry.map { Array($0[(rate - 4_411)..<rate]) + $0.prefix(rate / 2) }
    guard case .live(let earlyOutput) = unbounded.accept(early) else { fatalError("excess preroll") }
    precondition(earlyOutput == early)
    // A valid ending cannot excuse a mismatched onset at a covered frame.
    let contaminated = try pipeline(other)
    var mixed = dry.map { Array($0.prefix(rate / 2)) }
    for c in 0..<2 {
        for i in 0..<4_410 { mixed[c][i] = (mixed[c][i] + dry[c][rate + i]) / 2 }
    }
    guard case .live(let unmodified) = contaminated.accept(mixed) else { fatalError("crossfade") }
    precondition(unmodified == mixed)
    let miss = try pipeline(other)
    let foreign = synthTrack(frames: rate, sampleRate: Double(rate), seed: 994)
    guard case .live(let passed) = miss.accept(Array(foreign.suffix(2))) else { fatalError("wrong audio") }
    precondition(passed == Array(foreign.suffix(2)))
    let transient = Array(foreign.suffix(2)).map { Array($0.prefix(2_646)) }
    guard case .collecting = padded.accept(transient) else { fatalError("played unverified transient") }
    precondition(!padded.isCached)
    guard case .live(let rejected) = padded.accept(Array(foreign.suffix(2))) else { fatalError("false relock") }
    precondition(rejected == zip(transient, foreign.suffix(2)).map { $0 + $1 })
    let seek = try pipeline(other)
    guard case .cached = seek.accept(opening) else { fatalError("seek opening") }
    guard case .collecting = seek.accept(transient) else { fatalError("contaminated seek") }
    let resumed = data.map { Array($0[rate..<(rate + 8_820)]) }
    let guardFrames = [Float](repeating: 0.1, count: 441)
    guard case .cached(let recovered) = seek.accept(resumed.suffix(2).map { guardFrames + $0 }) else {
        fatalError("failed to relock at a verified seek")
    }
    precondition(seek.isCached && recovered == resumed)
    // A callback may include both the last cached samples and a piece of the
    // next live interval. Preserve every unverified sample for live output.
    let overlap = try pipeline(other)
    guard case .cached = overlap.accept(dry.map { Array($0.prefix(rate / 2)) }) else { fatalError("opening") }
    let excess = [Float](repeating: 0.1, count: 93)
    guard case .cached(let rest) = overlap.accept(dry.map { Array($0.dropFirst(rate / 2)) + excess }) else {
        fatalError("last covered window")
    }
    precondition(rest == data.map { Array($0.dropFirst(rate / 2)) })
    guard case .live(let overflow) = overlap.accept([excess, excess]) else { fatalError("lost tail") }
    precondition(overflow == [excess + excess, excess + excess])

    // A second model can have a different stem layout and a shorter observed
    // interval. Even with the same weight label, it cannot hit the first one.
    try other.queue.sync { try other.open().1.pin(entries[0].id) }
    var next = intent
    next.model = "next"
    next.quality = "Inst HQ3"
    func second(_ store: ReplayStore) throws -> ReplayPipeline {
        try ReplayPipeline(intent: next, store: store, weights: "v1", channels: 4,
                           verifiedStart: false, listening: { active.withLock { $0 } })
    }
    let shorter = data.suffix(6).map { Array($0.prefix(3 * rate)) }
    let stream = try second(other)
    guard case .live = stream.accept(Array(shorter.suffix(2))) else { fatalError("cross-model hit") }
    stream.capture(shorter, elapsed: 1)
    stream.finishListening()
    other.queue.sync {}

    let reopened = try fresh()
    let versions = try reopened.queue.sync { try reopened.open().1.entries }
    precondition(versions.count == 2)
    precondition(versions.contains { $0.id == entries[0].id && $0.pinned && $0.frames == 4 * rate })
    precondition(versions.contains { $0.model == next.model && !$0.pinned && $0.frames == 3 * rate })
    let selected = try second(reopened)
    guard case .cached(let alternative) = selected.accept(Array(shorter.suffix(2))) else { fatalError("second model miss") }
    precondition(alternative == shorter)
    func checkOriginal(_ store: ReplayStore) throws {
        let original = try pipeline(store)
        guard case .cached(let audio) = original.accept(dry) else { fatalError("original model miss") }
        precondition(audio == data)
    }
    try checkOriginal(reopened)
    try reopened.queue.sync { try reopened.open().1.clear(model: next.model) }
    let cleared = try fresh()
    let kept = try cleared.queue.sync { try cleared.open().1.entries }
    precondition(kept.count == 1 && kept[0].id == entries[0].id && kept[0].pinned)
    try checkOriginal(cleared)
    try cleared.queue.sync { try cleared.open().1.clear(source: source) }
    let empty = try fresh()
    let remaining = try empty.queue.sync { try empty.open().1.entries }
    precondition(remaining.isEmpty)
    print("PASS", source, "inactive refusal, partial interval, prior tail, reopen, exact audio, revocation, padding, bounded negative lag, quiet onset, sliding probe, crossfade rejection, transient rejection, seek, mismatch, overflow, independent models, switch back, pin, clear by model and source")
}
try run("com.apple.Music", "1234567890ABCDEF")
try run("com.spotify.client", "spotify:track:0123456789abcdefghijkl")
