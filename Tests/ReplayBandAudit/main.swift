import Foundation

// Independent noise covers each band. Change just one octave and include
// a gain shift so diagnostics must describe the EQ after normalization.
var rng = RNG(0xBEEF)
let original = (0..<88_200).map { _ in rng.uniform(-0.2, 0.2) }
let matcher = ReplayMatcher(reference: original, sampleRate: sampleRate)
let start = 11_025
let range = start..<(start + 44_100)
precondition(matcher.verify(original[range].map { $0 * 0.5 }, at: start)?.frame == start)
#if PRISM_REPLAY_AUDIT
let measurements = ReplayMatcher.Diagnostics()
let clean = original[range].map { $0 * 0.5 }
let hit = try matcher.acquire(clean, playhead: start, diagnostics: measurements).get()
precondition(measurements.frame == hit.frame && measurements.confidence == hit.confidence)
precondition(measurements.spectralDeviation! <= 0.5 && measurements.bands.count == 3)
#endif
for db in [-4.5, 4.5] {
    let changed = peakingEQ(original, frequency: 4000, gainDB: db, q: 2)
    let query = changed[range].map { $0 * 0.5 }
    let result = matcher.explainVerification(query, at: start)
    #if PRISM_REPLAY_AUDIT
    guard case .failure(.spectralMismatch(let frame, let deviation, let bands)) = result,
          let first = bands.first else { fatalError("Missing spectral diagnostics: \(result)") }
    precondition(frame == start && bands.count == 3)
    precondition(abs(first.deltaDB) == deviation && first.deltaDB.sign == db.sign)
    precondition(first.lowerHz < 4200 && first.upperHz > 3800)
    precondition(String(describing: result).contains(db > 0 ? "Hz +" : "Hz -"))
    guard case .failure(.spectralMismatch(let measuredFrame, let measuredDeviation, let measuredBands)) =
        matcher.explainVerification(query, at: start, diagnostics: measurements) else {
        fatalError("Diagnostics changed the EQ decision")
    }
    precondition(measuredFrame == frame && measuredDeviation == deviation && measuredBands == bands)
    precondition(measurements.frame == frame && measurements.spectralDeviation == deviation)
    precondition(measurements.bands.first == first)
    print(result)
    #else
    guard case .failure(.spectralMismatch(let frame, let deviation)) = result else { fatalError("Expected rejection") }
    precondition(frame == start && deviation > 3)
    #endif
}
print("PASS flat gain, rejected EQ boosts and cuts")
