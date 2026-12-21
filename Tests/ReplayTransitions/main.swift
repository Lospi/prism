import CryptoKit
import Foundation

// Compare the signal at the mixer's inputs to the expected gain envelopes.
// The two "models" intentionally disagree over which stem owns 35% of vocals.
let rate = ReplayIndex.rate
let n = 4 * rate
let audio = synthTrack(frames: n, sampleRate: Double(rate), seed: 451)
let dry = Array(audio.suffix(2))
let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
defer { try? FileManager.default.removeItem(at: root) }
let vault = try ReplayVault(root: root, key: SymmetricKey(size: .bits256))
let store = ReplayStore(root: root, vault: vault)
let sw = [audio[4], audio[5], audio[2], audio[3], audio[6], audio[7], audio[0], audio[1]]
    + Array(repeating: Array(repeating: Float.zero, count: n), count: 4) + dry
let lead = audio.prefix(2).map { $0.map { $0 * Float(0.65) } }
let hq = lead + (0..<2).map { c in zip(dry[c], lead[c]).map(-) } + dry

enum SeparationModel: String { case instHQ3 = "inst-hq3", roformer }

func pipeline(_ model: SeparationModel, pass: ReplayPass? = nil, reported: Int = n) throws -> ReplayPipeline {
    var intent = ReplayIntent(source: "com.apple.Music", trackID: "fixture", title: "Fixture", artist: "Test",
        frames: reported, model: model.rawValue, quality: "Studio", continuous: false,
        limit: 100_000_000)
    intent.pass = pass
    return try ReplayPipeline(intent: intent, store: store, weights: model.rawValue,
        channels: model == .instHQ3 ? 4 : 12, verifiedStart: false, listening: { true })
}

for model in [SeparationModel.instHQ3, .roformer] {
    let pass = ReplayPass(frames: n, now: 0)
    let writer = try pipeline(model, pass: pass)
    pass.observe(position: 0.05, now: 0.05)
    for i in 1...3 { pass.observe(position: Double(i), now: Double(i)) }
    guard case .live = writer.accept(dry) else { fatalError("capture") }
    writer.capture(model == .instHQ3 ? hq : sw, elapsed: 1)
    pass.end(now: 4)
    writer.finishListening()
    store.queue.sync {}
}

// Simulate a whole-second Music notification at capture, then a precise
// duration on a later refresh. The saved reader must still match the audio.
let precise = try pipeline(.roformer, reported: n + 35_853)
let excerpt = dry.map { Array($0[rate..<(rate + 8820)]) }
guard case .cached(let recovered) = precise.accept(excerpt) else { fatalError("Music duration truncation") }
precondition(recovered == sw.map { Array($0[rate..<(rate + 8820)]) })
let incompatible = try pipeline(.roformer, reported: n + rate)
guard case .live = incompatible.accept(excerpt) else { fatalError("different duration") }
print("PASS Music duration truncation and different-duration rejection")

for start in [0, rate + 1023, rate * 2 + 619] {
    for (model, expected) in [(SeparationModel.instHQ3, hq), (.roformer, sw)] {
        let range = start..<(start + 8_820)
        let stream = try pipeline(model)
        guard case .cached(let out) = stream.accept(dry.map { Array($0[range]) }) else {
            fatalError("model selection failed")
        }
        precondition(out == expected.map { Array($0[range]) })
    }
}
print("PASS model switches use only the selected version")

// Drive the two service pipelines as the worker does at a metadata change.
// The live route carries stereo input for inference. Cached blocks must carry
// actual isolated channels from the correct recording, in exact sample order.
func testSegues() throws {
    let length = 16 * rate
    let songs = [835, 1221].map { seed in
        synthTrack(frames: length, sampleRate: Double(rate), seed: UInt64(seed))
    }
    func stream(_ track: Int, pass: ReplayPass? = nil, overlap: Bool = true) throws -> ReplayPipeline {
        var request = ReplayIntent(source: "com.apple.Music", trackID: "segue-\(track)", title: "Segue", artist: "Test",
            frames: length, model: "test", quality: "Studio", continuous: true,
            limit: 100_000_000)
        request.allowsOverlap = overlap
        request.pass = pass
        return try ReplayPipeline(intent: request, store: store, weights: "test", channels: 8,
                                  verifiedStart: false, listening: { true })
    }
    for i in songs.indices {
        let pass = ReplayPass(frames: length, now: 0)
        let writer = try stream(i, pass: pass, overlap: false)
        for t in 0..<16 { pass.observe(position: Double(t), now: Double(t)) }
        guard case .live = writer.accept(Array(songs[i].suffix(2))) else { fatalError("seed") }
        writer.capture(songs[i], elapsed: 1)
        pass.end(now: 16)
        writer.finishListening()
        store.queue.sync {}
    }
    let unsafe = try stream(2, pass: ReplayPass(frames: length, now: 0))
    precondition(!unsafe.isCapturing)
    let before = try store.queue.sync { try store.open().1.entries.map(\.id) }
    for trial in 0..<30 {
        let fade = [0, rate / 3, rate, 3 * rate, 6 * rate, 12 * rate][trial % 6]
        let boundary = rate + fade
        let notification = [rate, rate - 891, rate + fade / 2, boundary + 4331, rate][trial / 6]
        let step = [235, 512, 997, 1_024, 3_011][trial % 5]
        let total = boundary + 2 * rate
        let start = length - boundary
        let gain: Float = trial.isMultiple(of: 3) ? 0.5 : 1
        let input = (0..<2).map { c -> [Float] in
            let old = songs[0][8+c], new = songs[1][8+c]
            var channel = Array(old[start...]) + Array(new[fade..<(total-rate)])
            for i in 0..<fade {
                let t = Float(i) / Float(fade)
                let a = trial.isMultiple(of: 2) ? 1 - t : cos(t * .pi / 2)
                let b = trial.isMultiple(of: 2) ? t : sin(t * .pi / 2)
                channel[rate+i] = old[start+rate+i] * a + new[i] * b
            }
            return channel.map { $0 * gain }
        }
        var emitted = 0
        func check(_ block: [[Float]]) {
            let end = emitted + block[0].count
            precondition(block == input.map { Array($0[emitted..<end]) }, "ordering \(trial)")
            emitted = end
        }
        for track in 0...1 {
            let pipe = try stream(track)
            let stop = track == 0 ? notification : total
            for i in stride(from: emitted, to: stop, by: step) {
                let part = input.map { Array($0[i..<min(i + step, stop)]) }
                switch pipe.accept(part) {
                case .collecting, .cached: fatalError("transition-enabled playback should be live only")
                case .live(let samples): check(samples)
                }
                precondition(!pipe.isCapturing)
            }
            precondition(pipe.takeUnverifiedInput() == nil)
            precondition(emitted == stop)
            pipe.finishListening()
        }
    }
    let after = try store.queue.sync { try store.open().1.entries.map(\.id) }
    precondition(Set(before) == Set(after))
    print("PASS 30 segues with early, mid-fade and late metadata, linear and equal-power fades, and uninterrupted Live routing")
}
try testSegues()
