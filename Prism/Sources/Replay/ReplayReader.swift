import Foundation
#if PRISM_REPLAY_AUDIT
import OSLog
#endif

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
    private var phase = ReplayMatcher.PhaseHistory()

    init(entry: ReplayEntry, vault: ReplayVault, channels: Int) throws {
        guard entry.isComplete else { throw ReplayError.incomplete }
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

    var currentGain: Float { lastGain ?? 1 }
    private(set) var hasSpectralMismatch = false

    #if PRISM_REPLAY_AUDIT
    private(set) var locateOutcome = "skipped"
    private(set) var onsetOutcome = "skipped"

    private static let auditLog = Logger(subsystem: "com.mattfalconer.Prism", category: "audit")

    // Numeric measurements only. Never include a song ID, title or audio.
    private func logProbe(_ diagnostics: ReplayMatcher.Diagnostics, stage: String, count: Int,
                          outcome: String, hint: Int?) {
        func number<T: BinaryFloatingPoint>(_ value: T?) -> String {
            value.map { String(format: "%.4f", Double($0)) } ?? "-"
        }
        let bands = diagnostics.bands.prefix(3).map(\.description).joined(separator: ",")
        let summary = "\(stage) n=\(count) \(outcome) hint=\(hint ?? -1) frame=\(diagnostics.frame ?? -1)"
            + " score=\(number(diagnostics.confidence)) raw=\(number(diagnostics.rawConfidence))"
            + " phaseTried=\(number(diagnostics.attempted)) phaseUsed=\(number(diagnostics.applied))"
            + " worstDB=\(number(diagnostics.spectralDeviation)) bands=\(bands)"
        Self.auditLog.notice("sync probe \(summary, privacy: .public)")
    }

    private static func outcome(_ result: Result<ReplayMatcher.Match, ReplayMatcher.Rejection>,
                                expected: Int?) -> String {
        switch result {
        case .success(let match):
            guard match.gain.isFinite, match.gain > 0 else { return "invalidGain" }
            return expected == nil || match.frame == expected ? "matched" : "unexpectedFrame"
        case .failure(.unusableQuery): return "unusableQuery"
        case .failure(.noCandidate): return "noCandidate"
        case .failure(.lowConfidence): return "lowConfidence"
        case .failure(.ambiguous): return "ambiguous"
        case .failure(.spectralMismatch): return "spectralMismatch"
        case .failure(.levelMismatch): return "levelMismatch"
        }
    }
    #endif

    func locate(_ query: [Float], at expected: Int? = nil, playhead: Int? = nil) -> (frame: Int, gain: Float)? {
        hasSpectralMismatch = false
        #if PRISM_REPLAY_AUDIT
        locateOutcome = "bounds"
        onsetOutcome = "skipped"
        #endif
        if expected == nil { phase = .init() }
        guard query.count <= entry.frames, query.count > 0,
              expected.map({ $0 >= 0 && $0 <= entry.frames - query.count }) ?? true else {
            #if PRISM_PLAYER_PROBE
            print("SyncDiag bounds", expected ?? -1, query.count, entry.frames)
            #endif
            phase = .init()
            return nil
        }
        let result: Result<ReplayMatcher.Match, ReplayMatcher.Rejection>
        #if PRISM_REPLAY_AUDIT
        let diagnostics = ReplayMatcher.Diagnostics()
        if let expected {
            result = matcher.explainVerification(query, at: expected, history: &phase, diagnostics: diagnostics)
        } else if let playhead {
            result = matcher.acquire(query, playhead: playhead, diagnostics: diagnostics)
        } else {
            result = matcher.explain(query, diagnostics: diagnostics)
        }
        locateOutcome = Self.outcome(result, expected: expected)
        logProbe(diagnostics, stage: expected == nil ? "search" : "verify", count: query.count,
                 outcome: locateOutcome, hint: expected ?? playhead)
        #else
        if let expected { result = matcher.explainVerification(query, at: expected, history: &phase) }
        else if let playhead { result = matcher.acquire(query, playhead: playhead) }
        else { result = matcher.explain(query) }
        #endif
        if case .failure(.spectralMismatch) = result { hasSpectralMismatch = true }
        guard case let .success(match) = result, match.gain.isFinite, match.gain > 0,
              expected == nil || match.frame == expected else {
            #if PRISM_PLAYER_PROBE
            print("SyncDiag locate", expected ?? -1, query.count, result)
            #endif
            phase = .init()
            return nil
        }
        return (match.frame, match.gain)
    }

    // A fade-in may contain too little signal for a 60 ms identity check.
    // Extend only an unusable query, never a mismatch. Keep its origin fixed
    // and require a separate whole-overlap check at the same frame.
    func verifiesOnset(_ samples: ArraySlice<Float>, at frame: Int) -> Bool {
        #if PRISM_REPLAY_AUDIT
        onsetOutcome = "tooShort"
        #endif
        var length = 2_646
        let limit = min(samples.count, ReplayIndex.rate / 2)
        while length <= limit {
            // Use the accepted overlap's estimate without replacing the
            // following window's history with this shorter onset.
            var onset = phase
            #if PRISM_REPLAY_AUDIT
            let diagnostics = ReplayMatcher.Diagnostics()
            let result = matcher.explainVerification(Array(samples.prefix(length)), at: frame,
                                                     history: &onset, diagnostics: diagnostics)
            onsetOutcome = Self.outcome(result, expected: frame)
            logProbe(diagnostics, stage: "onset", count: length, outcome: onsetOutcome, hint: frame)
            #else
            let result = matcher.explainVerification(Array(samples.prefix(length)), at: frame, history: &onset)
            #endif
            if case .success(let match) = result, match.frame == frame, match.gain.isFinite, match.gain > 0 {
                return true
            }
            if case .failure(.unusableQuery) = result, length < limit {
                length = min(limit, length + 2_646)
                continue
            }
            phase = .init()
            return false
        }
        phase = .init()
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
