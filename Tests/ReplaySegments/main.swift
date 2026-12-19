import CryptoKit
import Foundation

// Standalone integration suite for ReplaySegments (Phase 2).
// Exercises real ReplayVault encryption, dedicated subdirectory below caller-provided root,
// provisional persistence across listens/reopens, independent progressive verification,
// contamination rejection, gap handling, zero unverified output, and multi-segment reconstruction.

// MARK: - Minimal Harness

var checks = 0
var failures: [String] = []
var current = ""
var tempRoots: [URL] = []
let fm = FileManager.default

func expect(_ condition: Bool, _ message: @autoclosure () -> String) {
    checks += 1
    guard !condition else { return }
    let line = "[\(current)] \(message())"
    failures.append(line)
    print("  FAIL \(line)")
}

func expectThrows(_ message: String, _ body: () throws -> Void) {
    do {
        try body()
        expect(false, "\(message): expected error, none thrown")
    } catch {
        checks += 1
    }
}

func section(_ name: String, _ body: () throws -> Void) {
    current = name
    print("▶ \(name)")
    let t0 = Date()
    do {
        try body()
    } catch {
        expect(false, "unexpected error: \(error)")
    }
    print(String(format: "  (%.2fs)", Date().timeIntervalSince(t0)))
}

func makeRoot() -> URL {
    let url = fm.temporaryDirectory.appendingPathComponent("replay-segments-\(UUID().uuidString)", isDirectory: true)
    tempRoots.append(url)
    return url
}

// MARK: - Deterministic Synthetic PCM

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

let sampleRate = 44_100
let stemChannels = 4

nonisolated struct TrackAudio {
    var stems: [[Float]] // 4 planar channels
    var dry: [[Float]]   // 2 stereo channels

    func slice(_ range: Range<Int>, gain: Float = 1) -> (stems: [[Float]], dry: [[Float]]) {
        let s = stems.map { Array($0[range]) }
        let d = dry.map { ch in ch[range].map { $0 * gain } }
        return (s, d)
    }
}

/// Generates non-repeating stereo dry + 4 distinct planar stems with peak well below 0.9.
func synthTrack(frames: Int, seed: UInt64) -> TrackAudio {
    var rng = SplitMix(seed)
    var bass = [Float](repeating: 0, count: frames)
    var drums = bass
    var lead = bass
    var pad = bass
    let tau = 2 * Float.pi / Float(sampleRate)

    var phase: Float = 0, freq: Float = 55
    for i in 0..<frames {
        if i % 9_000 == 0 { freq = 55 * pow(2, Float(Int(rng.unit() * 24)) / 12) }
        phase += tau * freq
        if phase > 2 * .pi { phase -= 2 * .pi }
        bass[i] = 0.24 * sin(phase) + 0.06 * sin(2 * phase)
    }

    var nextHit = 0, age = Int.max / 2
    for i in 0..<frames {
        if i == nextHit { age = 0; nextHit = i + 3_900 + Int(rng.unit() * 10_500) }
        let env = exp(-Float(age) / 1_300)
        drums[i] = env * (0.28 * rng.signed() + 0.22 * sin(tau * 65 * Float(age)))
        age += 1
    }

    var leadPhase: Float = 0, leadFreq: Float = 220, nextNote = 0
    for i in 0..<frames {
        if i == nextNote {
            leadFreq = 220 * pow(2, Float(Int(rng.unit() * 24)) / 12)
            nextNote = i + 4_410 + Int(rng.unit() * 7_500)
        }
        let vib = 1 + 0.004 * sin(tau * 5.2 * Float(i))
        leadPhase += tau * leadFreq * vib
        if leadPhase > 2 * .pi { leadPhase -= 2 * .pi }
        var s: Float = 0
        for h in 1...4 { s += sin(Float(h) * leadPhase) / Float(h) }
        lead[i] = 0.11 * s
    }

    var lp: Float = 0
    for i in 0..<frames {
        lp = 0.84 * lp + 0.16 * rng.signed()
        pad[i] = 0.16 * lp
    }

    // Distinct stereo panning so stereo profile is informative.
    var left = [Float](repeating: 0, count: frames)
    var right = [Float](repeating: 0, count: frames)
    for i in 0..<frames {
        left[i] = 0.72 * bass[i] + 0.85 * drums[i] + 0.90 * lead[i] + 0.35 * pad[i]
        right[i] = 0.72 * bass[i] + 0.55 * drums[i] + 0.35 * lead[i] + 0.90 * pad[i]
    }
    return TrackAudio(stems: [bass, drums, lead, pad], dry: [left, right])
}

func makeKey(trackID: String = "authorized-pcm-001") -> ReplaySegmentKey {
    ReplaySegmentKey(
        source: "local-pcm",
        trackID: trackID,
        model: "bs-roformer-sw",
        weights: "sha256:weights-v1",
        quality: "Studio",
        sampleRate: sampleRate,
        stemChannels: stemChannels
    )
}

func approxEqual(_ a: [[Float]], _ b: [[Float]], tolerance: Float = 1e-5) -> Bool {
    guard a.count == b.count else { return false }
    for c in a.indices {
        guard a[c].count == b[c].count else { return false }
        for i in a[c].indices {
            if abs(a[c][i] - b[c][i]) > tolerance { return false }
        }
    }
    return true
}

func scaled(_ stems: [[Float]], by gain: Float) -> [[Float]] {
    stems.map { ch in ch.map { $0 * gain } }
}

func flipByte(_ url: URL, at fraction: Double = 0.5) throws {
    var data = try Data(contentsOf: url)
    let index = max(0, min(data.count - 1, Int(Double(data.count) * fraction)))
    data[index] ^= 0x5A
    try data.write(to: url, options: .atomic)
}

func allFiles(under url: URL) -> [URL] {
    guard let walker = fm.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey]) else { return [] }
    var out: [URL] = []
    for case let file as URL in walker {
        if (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
            out.append(file)
        }
    }
    return out
}

// MARK: - Tests

let trackA = synthTrack(frames: 8 * sampleRate, seed: 101)
let trackB = synthTrack(frames: 8 * sampleRate, seed: 202)
let keyA = makeKey(trackID: "pcm-track-a")

section("dedicated path below caller root and encryption at rest") {
    let root = makeRoot()
    let sibling = root.appendingPathComponent("sibling-keep.txt")
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    try Data("keep".utf8).write(to: sibling)

    let vaultKey = SymmetricKey(size: .bits256)
    let store = try ReplaySegmentStore(root: root, key: vaultKey)
    expect(store.root == root.standardizedFileURL, "root mismatch")
    expect(store.storageRoot == root.standardizedFileURL.appendingPathComponent("segments-v1", isDirectory: true),
           "storageRoot not under dedicated subdirectory")
    expect(fm.fileExists(atPath: store.storageRoot.path), "storageRoot not created")

    expectThrows("invalid subdirectory slash") {
        _ = try ReplaySegmentStore(root: root, key: vaultKey, subdirectory: "a/b")
    }
    expectThrows("invalid hidden subdirectory") {
        _ = try ReplaySegmentStore(root: root, key: vaultKey, subdirectory: ".hidden")
    }

    let listen1 = UUID()
    let win = trackA.slice(0..<(2 * sampleRate))
    let res = try store.recordProvisional(for: keyA, listenID: listen1, sourceOffset: 0, stems: win.stems, dry: win.dry)
    if case .stored(let segments, let skipped) = res {
        expect(segments.count == 1 && segments[0].status == .provisional, "expected 1 provisional segment")
        expect(skipped.isEmpty, "unexpected skipped verified ranges")
    } else {
        expect(false, "expected .stored, got \(res)")
    }

    // Confirm vault files are encrypted (start with PRVAULT1 magic, never plaintext JSON/PCM) and no dry PCM file exists.
    let files = allFiles(under: store.storageRoot)
    expect(files.count >= 4, "expected manifest + stems + ref + stereo files, got \(files.count)")
    for file in files {
        let head = try Data(contentsOf: file).prefix(8)
        expect(head == Data("PRVAULT1".utf8), "file not sealed by ReplayVault: \(file.lastPathComponent)")
        expect(file.lastPathComponent != "dry", "dry PCM must never be stored")
    }

    // Wrong key fails closed without silently wiping.
    let wrongStore = try ReplaySegmentStore(root: root, key: SymmetricKey(size: .bits256))
    expectThrows("wrong key must reject manifest") {
        _ = try wrongStore.coverage(for: keyA)
    }

    // deleteAll removes only storageRoot, never sibling files under caller root.
    try store.deleteAll()
    expect(!fm.fileExists(atPath: store.storageRoot.path), "storageRoot still exists after deleteAll")
    expect(fm.fileExists(atPath: sibling.path), "deleteAll touched sibling outside dedicated subdirectory")
}

section("provisional persistence across reopens and independent verification gate") {
    let root = makeRoot()
    let vaultKey = SymmetricKey(size: .bits256)
    let listen1 = UUID()
    let listen2 = UUID()
    let listen3 = UUID()

    do {
        let store1 = try ReplaySegmentStore(root: root, key: vaultKey)
        let w = trackA.slice(0..<(4 * sampleRate))
        let stored = try store1.recordProvisional(for: keyA, listenID: listen1, sourceOffset: 0, stems: w.stems, dry: w.dry)
        if case .stored(let segs, _) = stored {
            expect(segs.count == 1 && segs[0].range == 0..<(4 * sampleRate), "unexpected provisional range")
        } else {
            expect(false, "provisional store failed: \(stored)")
        }

        // Same listen CANNOT verify or serve its own provisional segment.
        let selfVerify = try store1.verify(for: keyA, listenID: listen1, sourceOffset: 0, dry: w.dry)
        expect(!selfVerify.isFullyVerified && selfVerify.promoted.isEmpty, "same listen promoted provisional segment")
        expect(selfVerify.rejections.contains(.sameListen(listenID: listen1)), "expected sameListen rejection")

        let selfServe = try store1.serveVerified(for: keyA, listenID: listen1, sourceOffset: 0, dry: w.dry, allowPromotion: true)
        if case .rejected(let r) = selfServe {
            expect(r == .sameListen(listenID: listen1), "expected sameListen on serve, got \(r)")
        } else {
            expect(false, "same listen served unverified frames")
        }
    }

    // Reopen fresh store instance from disk with same key: provisional segment must persist and remain unservable before verification.
    let store2 = try ReplaySegmentStore(root: root, key: vaultKey)
    let covBefore = try store2.coverage(for: keyA, totalFrames: 4 * sampleRate)
    expect(covBefore.verifiedRanges.isEmpty, "provisional erroneously marked verified after reopen")
    expect(covBefore.provisionalRanges == [0..<(4 * sampleRate)], "provisional not persisted across reopen")

    let firstHalf = trackA.slice(0..<(2 * sampleRate), gain: 0.5)
    let preServe = try store2.serveVerified(for: keyA, listenID: listen2, sourceOffset: 0, dry: firstHalf.dry, allowPromotion: false)
    if case .rejected(let r) = preServe {
        expect(r == .unverified(0..<(2 * sampleRate)), "expected unverified before verify, got \(r)")
    } else {
        expect(false, "served unverified frames before independent verification")
    }

    // Progressive partial verification: Listen 2 verifies ONLY [0, 2s) at 0.5x gain.
    let ver1 = try store2.verify(for: keyA, listenID: listen2, sourceOffset: 0, dry: firstHalf.dry)
    expect(ver1.isFullyVerified && ver1.promoted.count == 1, "first half verification failed: \(ver1)")
    expect(ver1.promoted.first?.range == 0..<(2 * sampleRate), "promoted range mismatch")
    expect(ver1.promoted.first?.verifiedListenID == listen2, "verifiedListenID mismatch")
    expect(ver1.gain.map { abs($0 - 0.5) < 0.02 } == true, "gain mismatch: \(String(describing: ver1.gain))")

    // Check split coverage: [0, 2s) verified, [2s, 4s) still provisional!
    let covMid = try store2.coverage(for: keyA, totalFrames: 4 * sampleRate)
    expect(covMid.verifiedRanges == [0..<(2 * sampleRate)], "expected [0, 2s) verified, got \(covMid.verifiedRanges)")
    expect(covMid.provisionalRanges == [(2 * sampleRate)..<(4 * sampleRate)], "expected [2s, 4s) provisional, got \(covMid.provisionalRanges)")

    // Serving [0, 4s) without promoting second half must NEVER output unverified frames from [2s, 4s).
    let whole = trackA.slice(0..<(4 * sampleRate))
    let partialRecon = try store2.reconstructVerified(for: keyA, listenID: listen3, sourceOffset: 0, dry: whole.dry, allowPromotion: false)
    expect(!partialRecon.isComplete, "reconstruction should be incomplete while [2s, 4s) is provisional")
    expect(partialRecon.spans.count == 1 && partialRecon.spans[0].range == 0..<(2 * sampleRate), "unexpected spans: \(partialRecon.spans.map(\.range))")
    expect(partialRecon.missingRanges == [(2 * sampleRate)..<(4 * sampleRate)], "expected missing [2s, 4s)")
    expect(partialRecon.spans[0].stems == trackA.slice(0..<(2 * sampleRate)).stems, "verified stems not bit-exact at unit gain after 0.5x verification")

    // Listen 3 verifies remaining [2s, 4s) and serves seamlessly across both verified segments!
    let secondHalf = trackA.slice((2 * sampleRate)..<(4 * sampleRate))
    let ver2 = try store2.verify(for: keyA, listenID: listen3, sourceOffset: 2 * sampleRate, dry: secondHalf.dry)
    expect(ver2.isFullyVerified && ver2.promoted.count == 1, "second half verification failed: \(ver2)")

    // Reopen again and reconstruct across BOTH verified segments.
    let store3 = try ReplaySegmentStore(root: root, key: vaultKey)
    let fullRecon = try store3.reconstructVerified(for: keyA, listenID: UUID(), sourceOffset: 0, dry: whole.dry)
    expect(fullRecon.isComplete, "expected complete reconstruction across both verified segments")
    expect(fullRecon.spans.first?.segmentIDs.count == 2, "expected 2 contributing verified segments")
    expect(fullRecon.contiguousStems == whole.stems, "reconstructed stems across verified segments not bit-exact")

    // Gain scaling at 0.5x on Listen 4.
    let halfGain = trackA.slice(0..<(4 * sampleRate), gain: 0.5)
    let servedHalf = try store3.serveVerified(for: keyA, listenID: UUID(), sourceOffset: 0, dry: halfGain.dry, applyGain: true)
    if case .served(let stems, let range, let gain, let ids) = servedHalf {
        expect(range == 0..<(4 * sampleRate) && ids.count == 2, "served metadata mismatch")
        expect(abs(gain - 0.5) < 0.01, "expected ~0.5 gain, got \(gain)")
        expect(approxEqual(stems, scaled(whole.stems, by: 0.5), tolerance: 1e-3), "scaled stems mismatch")
    } else {
        expect(false, "expected served at 0.5x gain, got \(servedHalf)")
    }

    // Middle-slice progressive verification splits a provisional segment into left + right remainders
    // and sweeps the original provisional storage once both remainders are verified.
    let keyMid = makeKey(trackID: "pcm-middle-split")
    let midListen1 = UUID()
    let seg4 = trackA.slice(0..<(4 * sampleRate))
    let storedMid = try store3.recordProvisional(for: keyMid, listenID: midListen1, sourceOffset: 0, stems: seg4.stems, dry: seg4.dry)
    var provisionalID: UUID?
    if case .stored(let segs, _) = storedMid { provisionalID = segs.first?.id }
    expect(provisionalID != nil, "middle-split provisional not stored")

    let vMid = try store3.verify(for: keyMid, listenID: UUID(), sourceOffset: sampleRate, dry: trackA.slice(sampleRate..<(3 * sampleRate)).dry)
    expect(vMid.isFullyVerified && vMid.promoted.count == 1, "middle [1s, 3s) verify failed")
    let covSplit = try store3.coverage(for: keyMid, totalFrames: 4 * sampleRate)
    expect(covSplit.verifiedRanges == [sampleRate..<(3 * sampleRate)], "expected [1s, 3s) verified")
    expect(covSplit.provisionalRanges == [0..<sampleRate, (3 * sampleRate)..<(4 * sampleRate)], "expected [0, 1s) and [3s, 4s) provisional")

    let vTail = try store3.verify(for: keyMid, listenID: UUID(), sourceOffset: 3 * sampleRate, dry: trackA.slice((3 * sampleRate)..<(4 * sampleRate)).dry)
    let vHead = try store3.verify(for: keyMid, listenID: UUID(), sourceOffset: 0, dry: trackA.slice(0..<sampleRate).dry)
    expect(vTail.isFullyVerified && vHead.isFullyVerified, "remainder verifications failed")
    let reconSplit = try store3.reconstructVerified(for: keyMid, listenID: UUID(), sourceOffset: 0, dry: seg4.dry)
    expect(reconSplit.isComplete && reconSplit.spans.first?.segmentIDs.count == 3, "3-way split reconstruction failed")
    expect(reconSplit.contiguousStems == seg4.stems, "3-way split stems not bit-exact")
    if let provisionalID {
        let leftover = allFiles(under: store3.storageRoot).filter { $0.path.contains("seg-\(provisionalID.uuidString)") }
        expect(leftover.isEmpty, "unreferenced provisional storage was not swept")
    }
}

section("gaps, missing coverage, and multi-listen progressive gap filling") {
    let root = makeRoot()
    let vaultKey = SymmetricKey(size: .bits256)
    let store = try ReplaySegmentStore(root: root, key: vaultKey)

    let l1 = UUID(), l2 = UUID(), l3 = UUID()
    let s1 = trackA.slice(0..<(2 * sampleRate))
    let s3 = trackA.slice((4 * sampleRate)..<(6 * sampleRate))
    let full6s = trackA.slice(0..<(6 * sampleRate))

    // Listen 1 caches [0, 2s) and [4s, 6s) leaving a 2s gap [2s, 4s).
    _ = try store.recordProvisional(for: keyA, listenID: l1, sourceOffset: 0, stems: s1.stems, dry: s1.dry)
    _ = try store.recordProvisional(for: keyA, listenID: l1, sourceOffset: 4 * sampleRate, stems: s3.stems, dry: s3.dry)

    // Listen 2 verifies the two covered regions; gap [2s, 4s) stays uncovered cleanly.
    let v2 = try store.verify(for: keyA, listenID: l2, sourceOffset: 0, dry: full6s.dry)
    expect(v2.promoted.count == 2, "expected 2 promoted segments, got \(v2.promoted.count)")
    expect(v2.unverifiedRanges == [(2 * sampleRate)..<(4 * sampleRate)], "expected gap [2s, 4s), got \(v2.unverifiedRanges)")
    expect(v2.rejections.isEmpty, "gap should not cause rejection: \(v2.rejections)")

    // Reconstruct across verified segments with gap: returns ONLY the two verified spans + explicit missingRange.
    let gapRecon = try store.reconstructVerified(for: keyA, listenID: l2, sourceOffset: 0, dry: full6s.dry)
    expect(!gapRecon.isComplete && gapRecon.contiguousStems == nil, "gap reconstruction must not claim complete")
    expect(gapRecon.spans.map(\.range) == [0..<(2 * sampleRate), (4 * sampleRate)..<(6 * sampleRate)],
           "unexpected verified spans: \(gapRecon.spans.map(\.range))")
    expect(gapRecon.missingRanges == [(2 * sampleRate)..<(4 * sampleRate)], "missing range mismatch")
    expect(gapRecon.spans[0].stems == s1.stems && gapRecon.spans[1].stems == s3.stems, "span stems not bit-exact")

    // Strict serveVerified refuses any window containing a gap (never outputs unverified frames).
    let serveGap = try store.serveVerified(for: keyA, listenID: l2, sourceOffset: 0, dry: full6s.dry)
    if case .rejected(let r) = serveGap {
        expect(r == .uncovered((2 * sampleRate)..<(4 * sampleRate)), "expected uncovered gap, got \(r)")
    } else {
        expect(false, "serveVerified succeeded across a gap")
    }

    // Listen 2 records full 6s provisionally: already-verified [0, 2s) and [4s, 6s) are skipped, ONLY gap [2s, 4s) is stored!
    let fillGap = try store.recordProvisional(for: keyA, listenID: l2, sourceOffset: 0, stems: full6s.stems, dry: full6s.dry)
    if case .stored(let segs, let skipped) = fillGap {
        expect(segs.count == 1 && segs[0].range == (2 * sampleRate)..<(4 * sampleRate), "expected only gap stored, got \(segs.map(\.range))")
        expect(skipped == [0..<(2 * sampleRate), (4 * sampleRate)..<(6 * sampleRate)], "unexpected skipped: \(skipped)")
    } else {
        expect(false, "expected gap stored, got \(fillGap)")
    }

    // Listen 3 verifies gap and reconstructs entire 6s seamlessly across all 3 verified segments!
    let finalRecon = try store.reconstructVerified(for: keyA, listenID: l3, sourceOffset: 0, dry: full6s.dry, allowPromotion: true)
    expect(finalRecon.isComplete, "expected complete reconstruction after gap verified")
    expect(finalRecon.missingRanges.isEmpty && finalRecon.rejections.isEmpty, "unexpected gaps/rejections")
    expect(finalRecon.spans.first?.segmentIDs.count == 3, "expected 3 stitched segments")
    expect(finalRecon.contiguousStems == full6s.stems, "3-segment stitched reconstruction not bit-exact")

    // Sub-range reconstruction straddling both internal segment seams [1s, 5s).
    let straddle = trackA.slice(sampleRate..<(5 * sampleRate))
    let straddleRecon = try store.reconstructVerified(for: keyA, listenID: UUID(), sourceOffset: sampleRate, dry: straddle.dry)
    expect(straddleRecon.isComplete && straddleRecon.contiguousStems == straddle.stems, "straddling reconstruction failed")
}

section("contamination rejection on ingest, verification, and serving") {
    let root = makeRoot()
    let vaultKey = SymmetricKey(size: .bits256)
    let store = try ReplaySegmentStore(root: root, key: vaultKey)
    let l1 = UUID(), l2 = UUID(), l3 = UUID()

    let base = trackA.slice(0..<(3 * sampleRate))

    // 1. Reject NaN, Inf, clipping, pure silence, prolonged silence on provisional ingest.
    do {
        var badDry = base.dry; badDry[0][100] = .nan
        if case .rejected(.contaminated(_, .nonFiniteSamples)) = try store.recordProvisional(for: keyA, listenID: l1, sourceOffset: 0, stems: base.stems, dry: badDry) {
            expect(true, "")
        } else { expect(false, "NaN dry accepted") }

        var badStems = base.stems; badStems[2][500] = .infinity
        if case .rejected(.contaminated(_, .nonFiniteSamples)) = try store.recordProvisional(for: keyA, listenID: l1, sourceOffset: 0, stems: badStems, dry: base.dry) {
            expect(true, "")
        } else { expect(false, "Inf stem accepted") }

        var clipped = base.dry; clipped[1][12_345] = 1.0
        if case .rejected(.contaminated(_, .clipping)) = try store.recordProvisional(for: keyA, listenID: l1, sourceOffset: 0, stems: base.stems, dry: clipped) {
            expect(true, "")
        } else { expect(false, "clipped dry accepted") }

        let silentDry = [[Float](repeating: 0, count: 2 * sampleRate), [Float](repeating: 0, count: 2 * sampleRate)]
        let silentStems = Array(repeating: [Float](repeating: 0, count: 2 * sampleRate), count: stemChannels)
        if case .rejected(.contaminated(_, .insufficientSignal)) = try store.recordProvisional(for: keyA, listenID: l1, sourceOffset: 0, stems: silentStems, dry: silentDry) {
            expect(true, "")
        } else { expect(false, "pure silence accepted") }

        var longSilence = trackA.slice(0..<(7 * sampleRate))
        for i in sampleRate..<(6 * sampleRate + 100) {
            longSilence.dry[0][i] = 0; longSilence.dry[1][i] = 0
        }
        if case .rejected(.contaminated(_, .prolongedSilence)) = try store.recordProvisional(for: keyA, listenID: l1, sourceOffset: 0, stems: longSilence.stems, dry: longSilence.dry) {
            expect(true, "")
        } else { expect(false, "prolonged silence accepted") }
    }

    // 2. Contaminated provisional capture (crossfade with trackB) must NEVER be promoted by clean Listen 2,
    //    yet clean Listen 2 + clean Listen 3 recovers and replaces the contaminated provisional!
    var crossfadeDry = base.dry
    let other = trackB.slice(0..<(3 * sampleRate))
    for i in (2 * sampleRate)..<(3 * sampleRate) {
        let t = Float(i - 2 * sampleRate) / Float(sampleRate)
        crossfadeDry[0][i] = (1 - t) * base.dry[0][i] + t * other.dry[0][i]
        crossfadeDry[1][i] = (1 - t) * base.dry[1][i] + t * other.dry[1][i]
    }
    _ = try store.recordProvisional(for: keyA, listenID: l1, sourceOffset: 0, stems: base.stems, dry: crossfadeDry)

    // Listen 2 presents clean dry: crossfaded provisional MUST fail verification!
    let vCross = try store.verify(for: keyA, listenID: l2, sourceOffset: 0, dry: base.dry)
    expect(!vCross.isFullyVerified && vCross.promoted.isEmpty, "crossfaded provisional was promoted!")
    expect(!vCross.rejections.isEmpty, "expected contamination rejection on crossfade")

    // Listen 2 records clean provisional alongside the bad one; Listen 3 verifies the clean one!
    _ = try store.recordProvisional(for: keyA, listenID: l2, sourceOffset: 0, stems: base.stems, dry: base.dry)
    let vClean = try store.verify(for: keyA, listenID: l3, sourceOffset: 0, dry: base.dry)
    expect(vClean.isFullyVerified && vClean.promoted.count == 1, "clean recovery after bad first listen failed: \(vClean)")
    expect(vClean.promoted[0].capturedListenID == l2 && vClean.promoted[0].verifiedListenID == l3, "wrong candidate promoted")

    // 3. Against verified segment, reject: wrong track, shifted source offset, crossfade tail, channel swap, anti-phase noise.
    let wrongTrack = try store.serveVerified(for: keyA, listenID: UUID(), sourceOffset: 0, dry: other.dry)
    if case .rejected(.contaminated) = wrongTrack { expect(true, "") } else { expect(false, "wrong track served: \(wrongTrack)") }

    // Offset shifted by 500 frames (~11 ms) or even 5 frames!
    let shifted5 = trackA.slice(5..<(3 * sampleRate + 5))
    let serveShift5 = try store.serveVerified(for: keyA, listenID: UUID(), sourceOffset: 0, dry: shifted5.dry)
    if case .rejected(.contaminated(_, .offsetMismatch)) = serveShift5 {
        expect(true, "")
    } else if case .rejected(.contaminated) = serveShift5 {
        expect(true, "")
    } else {
        expect(false, "5-frame offset shift was served: \(serveShift5)")
    }

    let serveCross = try store.serveVerified(for: keyA, listenID: UUID(), sourceOffset: 0, dry: crossfadeDry)
    if case .rejected(.contaminated) = serveCross { expect(true, "") } else { expect(false, "crossfade tail served: \(serveCross)") }

    // Stereo channel swap (mono sum is identical, but L and R are swapped!).
    let swappedDry = [base.dry[1], base.dry[0]]
    let serveSwap = try store.serveVerified(for: keyA, listenID: UUID(), sourceOffset: 0, dry: swappedDry)
    if case .rejected(.contaminated(_, .stereoMismatch)) = serveSwap {
        expect(true, "")
    } else {
        expect(false, "stereo channel swap was served: \(serveSwap)")
    }

    // Anti-phase contamination (+n on L, -n on R cancels in mono sum!).
    var antiPhase = base.dry
    var rng = SplitMix(999)
    for i in 0..<antiPhase[0].count {
        let n = 0.25 * rng.signed()
        antiPhase[0][i] = max(-0.95, min(0.95, antiPhase[0][i] + n))
        antiPhase[1][i] = max(-0.95, min(0.95, antiPhase[1][i] - n))
    }
    let serveAnti = try store.serveVerified(for: keyA, listenID: UUID(), sourceOffset: 0, dry: antiPhase)
    if case .rejected(.contaminated(_, .stereoMismatch)) = serveAnti {
        expect(true, "")
    } else {
        expect(false, "anti-phase contamination was served: \(serveAnti)")
    }

    // After all rejected attacks, clean dry still serves bit-exact stems!
    let cleanAgain = try store.serveVerified(for: keyA, listenID: UUID(), sourceOffset: 0, dry: base.dry)
    if case .served(let stems, _, _, _) = cleanAgain {
        expect(stems == base.stems, "verified segment damaged after rejected attacks")
    } else {
        expect(false, "clean serve failed after attacks: \(cleanAgain)")
    }
}

section("tampered vault files and manifest slot resilience") {
    let root = makeRoot()
    let vaultKey = SymmetricKey(size: .bits256)
    let store = try ReplaySegmentStore(root: root, key: vaultKey)

    let l1 = UUID(), l2 = UUID()
    let seg1 = trackA.slice(0..<(2 * sampleRate))
    let seg2 = trackA.slice((2 * sampleRate)..<(4 * sampleRate))
    _ = try store.recordProvisional(for: keyA, listenID: l1, sourceOffset: 0, stems: seg1.stems, dry: seg1.dry)
    _ = try store.recordProvisional(for: keyA, listenID: l1, sourceOffset: 2 * sampleRate, stems: seg2.stems, dry: seg2.dry)
    _ = try store.verify(for: keyA, listenID: l2, sourceOffset: 0, dry: trackA.slice(0..<(4 * sampleRate)).dry)

    // Tamper with one manifest slot: alternating slot recovers cleanly!
    let manifests = allFiles(under: store.storageRoot).filter { $0.lastPathComponent.hasPrefix("manifest-") }
    expect(manifests.count == 2, "expected 2 manifest slots, got \(manifests.count)")
    if let firstSlot = manifests.first {
        try flipByte(firstSlot)
    }
    let reopened = try ReplaySegmentStore(root: root, key: vaultKey)
    let cov = try reopened.coverage(for: keyA)
    expect(!cov.segments.isEmpty, "alternating manifest slot did not recover")

    // Tamper with one segment's encrypted stems file: corrupt segment is refused, intact segment still reconstructs!
    let covNow = try reopened.coverage(for: keyA)
    let verifiedSegs = covNow.segments.filter { $0.status == .verified }.sorted { $0.startFrame < $1.startFrame }
    if let firstSeg = verifiedSegs.first {
        let stemFile = allFiles(under: store.storageRoot).first {
            $0.path.contains("seg-\(firstSeg.id.uuidString)") && $0.lastPathComponent == "stems"
        }
        expect(stemFile != nil, "could not locate first segment stems file")
        if let stemFile {
            try flipByte(stemFile)
            let whole = trackA.slice(0..<(4 * sampleRate))
            let recon = try reopened.reconstructVerified(for: keyA, listenID: UUID(), sourceOffset: 0, dry: whole.dry)
            expect(!recon.isComplete, "corrupt segment must not complete reconstruction")
            expect(recon.rejections.contains {
                if case .corruptSegment(let id, _) = $0 { return id == firstSeg.id }
                return false
            }, "expected corruptSegment rejection, got \(recon.rejections)")
            expect(recon.spans.count == 1 && recon.spans[0].range == (2 * sampleRate)..<(4 * sampleRate),
                   "intact second segment should still reconstruct, got \(recon.spans.map(\.range))")
            expect(recon.missingRanges == [0..<(2 * sampleRate)], "corrupt range must be marked missing")
        }
    }

    // Tamper with the remaining manifest slot too: both slots corrupted must fail closed with manifestUnreadable.
    for slot in manifests.dropFirst() { try flipByte(slot) }
    expectThrows("both manifest slots corrupted must fail closed") {
        _ = try reopened.coverage(for: keyA)
    }
}

// Cleanup temporary roots.
for root in tempRoots { try? fm.removeItem(at: root) }

print("\n\(checks) checks, \(failures.count) failures")
if !failures.isEmpty {
    for f in failures { print("FAIL: \(f)") }
    exit(1)
}
