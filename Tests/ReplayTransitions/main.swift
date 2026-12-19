import CryptoKit
import Foundation
import StemSeparation

// Compare the signal at the mixer's inputs to the expected gain envelopes.
// The two "models" intentionally disagree over which stem owns 35% of vocals.
let rate = ReplayIndex.rate
let n = 4 * rate
let audio = synthTrack(frames: n, sampleRate: Double(rate), seed: 451)
let dry = Array(audio.suffix(2))
let vocals = BSRoformerConfig.sw.instruments.firstIndex(of: "vocals")!
let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
defer { try? FileManager.default.removeItem(at: root) }
let vault = try ReplayVault(root: root, key: SymmetricKey(size: .bits256))
let store = ReplayStore(root: root, vault: vault)
let sw = [audio[4], audio[5], audio[2], audio[3], audio[6], audio[7], audio[0], audio[1]]
    + Array(repeating: Array(repeating: Float.zero, count: n), count: 4) + dry
let lead = audio.prefix(2).map { $0.map { $0 * Float(0.65) } }
let hq = lead + (0..<2).map { c in zip(dry[c], lead[c]).map(-) } + dry
precondition(vocals == 3)

func pipeline(_ model: SeparationModel, from: SeparationModel? = nil) throws -> ReplayPipeline {
    let intent = ReplayIntent(source: "com.apple.Music", trackID: "fixture", title: "Fixture", artist: "Test",
        frames: n, model: model.rawValue, quality: "Studio", continuous: false,
        batteryUpgrades: false, idleMinutes: 5, limit: 100_000_000)
    return try ReplayPipeline(intent: intent, store: store, weights: model.rawValue,
        channels: model == .instHQ3 ? 4 : 12, verifiedStart: false, transitionFrom: from?.rawValue, listening: { true })
}

for model in [SeparationModel.instHQ3, .roformer] {
    let writer = try pipeline(model)
    guard case .live = writer.accept(dry) else { fatalError("capture") }
    writer.capture(model == .instHQ3 ? hq : sw, elapsed: 1)
    writer.finishListening()
    store.queue.sync {}
}

func measure(from: SeparationModel, to: SeparationModel, at start: Int) throws {
    let fade = 1323
    let frames = 8820
    let range = start..<(start + frames)
    let new = to == .instHQ3 ? hq : sw
    let newLead = to == .instHQ3 ? 0 : vocals * 2
    let oldLead = from == .instHQ3 ? lead : Array(audio.prefix(2))
    let input = dry.map { Array($0[range]) }
    let stream = try pipeline(to, from: from)
    guard case .cached(let out) = stream.accept(input) else { fatalError("no cache lock at \(start)") }
    precondition(Array(out.suffix(2)) == input)
    var maxError = 0.0, maxStep = 0.0, peak = 0.0, signal = 0.0, noise = 0.0
    for channel in new.indices {
        precondition(out[channel].count == frames)
        precondition(out[channel][fade...].elementsEqual(new[channel][(start+fade)..<range.upperBound]))
    }
    for c in 0..<2 {
        for i in 0..<frames {
            let index = start + i
            let w = min(1, Double(i) / Double(fade))
            let old = Double(oldLead[c][index]), target = Double(new[newLead + c][index])
            let voice = Double(out[newLead + c][i])
            var mix = 0.0
            for channel in stride(from: c, to: new.count - 2, by: 2) { mix += Double(out[channel][i]) }
            let residual = mix - Double(input[c][i])
            maxError = max(maxError, abs(voice - ((1 - w) * old + w * target)), abs(residual))
            if i <= fade {
                signal += mix * mix
                noise += residual * residual
                peak = max(peak, abs(mix), abs(voice), abs(mix - voice))
                // Additional sample step due only to changing mix weights.
                let previous = max(0, Double(i - 1) / Double(fade))
                maxStep = max(maxStep, abs(voice - ((1 - previous) * old + previous * target)))
            }
        }
    }
    let sdr = 10 * log10(signal / max(noise, 1e-30))
    precondition(sdr > 120 && peak < 1 && maxError < 1e-6 && maxStep < 0.0002)
    let next = range.upperBound..<(range.upperBound + 4410)
    guard case .cached(let rest) = stream.accept(dry.map { Array($0[next]) }) else { fatalError("lost lock") }
    precondition(rest == new.map { Array($0[next]) })
    print("PASS", from.rawValue, "to", to.rawValue, "frame", start,
          String(format: "SDR %.1f dB, peak %.4f, extra vocal step %.1f dBFS, max error %.2g", sdr, peak, 20 * log10(maxStep), maxError))
}

for start in [0, rate + 1023, rate * 2 + 619] {
    try measure(from: .instHQ3, to: .roformer, at: start)
    try measure(from: .roformer, to: .instHQ3, at: start)
}

// An unrelated dry signal must never trigger a blend from the old recording.
let foreign = Array(synthTrack(frames: rate, sampleRate: Double(rate), seed: 997).suffix(2))
for (model, destination) in [(SeparationModel.instHQ3, sw), (.roformer, hq)] {
    let original = try ReplayServiceWork.previousReader(store, ReplayIntent(
        source: "com.apple.Music", trackID: "fixture", title: "Fixture", artist: "Test",
        frames: n, model: model.rawValue, quality: "Studio", continuous: false,
        batteryUpgrades: false, idleMinutes: 5, limit: 100_000_000), from: model.rawValue)
    precondition(original != nil)
    let incoming = destination.dropLast(2).map { Array($0.prefix(rate)) } + foreign
    precondition(ReplayServiceWork.crossfade(from: original, into: incoming, dry: foreign) == incoming)
}
print("PASS unrelated recording leaves incoming audio untouched in both directions")
