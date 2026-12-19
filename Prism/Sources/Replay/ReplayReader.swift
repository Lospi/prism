import Foundation

/// Worker-only decoder. Keep only the most recently read half-second of stems.
/// The last two channels always come from the current tap, including in Original mode.
nonisolated final class ReplayReader {
    let entry: ReplayEntry
    private let index: ReplayIndex
    private let matcher: ReplayMatcher
    private let vault: ReplayVault
    private var loaded = -1
    private var audio = [[Float]]()
    private var lastGain: Float?

    init(entry: ReplayEntry, vault: ReplayVault, channels: Int) throws {
        self.entry = entry
        self.vault = vault
        let prefix = entry.id.uuidString + "/"
        let metadata = try JSONDecoder().decode(ReplayIndex.self, from: vault.read(prefix + "index"))
        guard metadata.channels == channels, metadata.frames == entry.frames,
              metadata.frames > 0, metadata.offsets.first == 0,
              zip(metadata.offsets, metadata.offsets.dropFirst() + [metadata.frames]).allSatisfy({
                  $0 >= 0 && $1 > $0 && $1 - $0 <= ReplayIndex.chunk
              }) else { throw ReplayError.invalid }
        index = metadata
        let reference = try ReplayMatcher.Reference(serialized: vault.read(prefix + "reference"))
        guard reference.frameCount == metadata.frames, reference.sampleRate == Double(ReplayIndex.rate)
        else { throw ReplayError.invalid }
        matcher = ReplayMatcher(reference: reference)
    }

    func locate(_ query: [Float], at expected: Int? = nil) -> (frame: Int, gain: Float)? {
        guard query.count <= entry.frames, query.count > 0,
              expected.map({ $0 >= 0 && $0 <= entry.frames - query.count }) ?? true else {
            #if PRISM_PLAYER_PROBE
            print("SyncDiag bounds", expected ?? -1, query.count, entry.frames)
            #endif
            return nil
        }
        let result = expected.map { matcher.explainVerification(query, at: $0) } ?? matcher.explain(query)
        guard case let .success(match) = result, match.gain.isFinite, match.gain > 0,
              expected == nil || match.frame == expected else {
            #if PRISM_PLAYER_PROBE
            print("SyncDiag locate", expected ?? -1, query.count, result)
            #endif
            return nil
        }
        return (match.frame, match.gain)
    }

    // A fade-in may contain too little signal for a 60 ms identity check.
    // Extend only an unusable query, never a mismatch. Keep its origin fixed
    // and require a separate whole-overlap check at the same frame.
    func verifiesOnset(_ samples: ArraySlice<Float>, at frame: Int) -> Bool {
        var length = 2_646
        let limit = min(samples.count, ReplayIndex.rate / 2)
        while length <= limit {
            switch matcher.explainVerification(Array(samples.prefix(length)), at: frame) {
            case .success(let match):
                return match.frame == frame && match.gain.isFinite && match.gain > 0
            case .failure(.unusableQuery) where length < limit:
                length = min(limit, length + 2_646)
            default:
                return false
            }
        }
        return false
    }

    func resetGain() { lastGain = nil }

    func render(_ dry: [[Float]], frame: Int, gain: Float) throws -> [[Float]] {
        guard dry.count == 2, dry[0].count == dry[1].count,
              frame >= 0, frame <= entry.frames - dry[0].count, gain.isFinite else { throw ReplayError.invalid }
        let n = dry[0].count
        var output = Array(repeating: [Float](repeating: 0, count: n), count: index.channels)
        let initial = lastGain ?? gain
        let ramp = Float(min(n, 220))
        var written = 0
        while written < n {
            let position = frame + written
            var lo = 0, hi = index.offsets.count
            while lo + 1 < hi {
                let mid = (lo + hi) / 2
                if index.offsets[mid] <= position { lo = mid } else { hi = mid }
            }
            let offset = index.offsets[lo]
            if loaded != lo {
                let end = lo + 1 == index.offsets.count ? entry.frames : index.offsets[lo + 1]
                let next = try vault.readAudio(entry.id.uuidString + "/" + String(offset))
                guard next.count == index.channels, next.allSatisfy({ $0.count == end - offset })
                else { throw ReplayError.invalid }
                loaded = lo
                audio = next
            }
            let start = position - offset
            let count = min(n - written, audio[0].count - start)
            for c in output.indices {
                for i in 0..<count {
                    let scale = initial + (gain - initial) * min(1, Float(written + i + 1) / ramp)
                    output[c][written + i] = audio[c][start + i] * scale
                }
            }
            written += count
        }
        lastGain = gain
        return output + dry
    }
}
