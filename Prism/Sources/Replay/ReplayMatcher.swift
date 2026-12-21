import Accelerate
import Foundation

/// Finds where a short piece of tapped audio sits inside one known recording, and at what gain.
///
/// Instant Replay phase 1 (identity and position, see INSTANT_REPLAY.md). Both signals are mono, at the same
/// model rate. The matcher never decides which recording is playing from metadata. It answers only whether this
/// audio is this recording, at which frame, and how sure it is.
///
/// Three stages:
/// 1. **Candidates.** A 32-bit spectral fingerprint per hop (the signs of band-energy differences across
///    frequency and time, so it ignores gain) is compared against every reference offset by bit error rate.
///    The best few local minima become candidates.
/// 2. **Position.** Around each candidate, the query is correlated sample by sample against the stored signs of
///    a band-passed reference (1 bit per sample). The best lag gives the start frame, and its sign agreement
///    gives `confidence`.
/// 3. **Identity.** Sign agreement ignores amplitude, so an EQ'd or limited master of the same recording still
///    lines up. At the chosen lag the query's band spectrum is compared with the stored one. After removing each
///    frame's gain, any band that differs systematically (EQ, saturation, added noise or another track mixed in)
///    rejects the match. So does a hop whose gain jumps away from its neighbours (limiting, transient sounds).
///    Gain comes from per-hop energies. The thresholds admit resampling and AAC at 128 kbps or more.
///
/// A match is accepted only when the best lag is confident, clearly better than every rival lag (ratio test),
/// and spectrally and dynamically consistent. Rivals include other candidates anywhere in the track and other lags in the same
/// window outside the correlation's main lobe. Repeated sections, sustained pure tones, crossfades and silence
/// therefore return `nil` instead of a guess. Callers wait for more audio or fall back to live separation. They
/// never take a candidate on a timeout.
///
/// Typical use:
/// - **Startup or relock after a mismatch:** `match(query)`.
/// - **Seek with an automation position:** `match(query, near: estimate)`. The hint window is searched first and
///   the whole track only if that fails. The hint never forces a result, but inside the window it does decide
///   between sections that are sample-identical.
/// - **Continuous verification while locked:** `verify(query, at: expected)`. It searches only ±10 ms around
///   the expected frame, so it is cheap, and it returns `nil` on a seek, a track change or a mismatch.
///
/// The matcher has no mutable state and is `Sendable`. Each call allocates its own scratch, so call it from
/// a background task, never from the audio callback.
nonisolated struct ReplayMatcher: Sendable {
    typealias Match = (frame: Int, gain: Float, confidence: Float)

    /// Acceptance policy. It is not stored in the reference, so thresholds can change without re-capturing.
    nonisolated struct Configuration: Sendable {
        /// Minimum sign-agreement correlation at the chosen lag (1 = identical waveform up to gain).
        var minConfidence: Float = 0.80
        /// Ratio test against the best rival lag: its disagreement `1 - ρ` must be at least
        /// `marginRatio` times the winner's plus `minMargin`. Noise raises both disagreements, so a noisy
        /// query needs a wider gap, while an exact copy (ρ = 1) only needs `minMargin`.
        var marginRatio: Float = 2
        var minMargin: Float = 0.04
        /// Largest accepted systematic deviation of any one band, in dB, after removing the gain of each frame.
        var maxSpectralDeviation: Float = 0.5
        /// Candidate offsets with a higher fingerprint bit error rate are not examined.
        var maxBitErrorRate: Float = 0.38
        /// Largest accepted level step, in dB, between one hop's gain and the median of its neighbours. A user's
        /// volume change is smooth. A limiter or compressor dips the gain on loud moments only.
        var maxLevelDeviation: Float = 1.0
        /// On near-identical signals, a compressed transient can be the only
        /// evidence of a different master. Allow 0.05 dB of band-limited crest drift beyond local gain slope.
        var maxCleanCrestDeviation: Float = 0.05
        /// Fingerprint candidates examined by sample correlation in a whole-track search. Sample-identical
        /// repeats each take a slot, so this is generous: a faded last chorus fingerprints worse than its
        /// unfaded copies, and it must still be examined to be rejected as ambiguous.
        var maxCandidates = 32
        /// Half-width of the window searched around a `near` hint before the whole track is searched.
        var hintRadius: Double = 0.5
        /// Half-width of the window searched by `verify`.
        var verifyRadius: Double = 0.010
        /// Shorter queries are rejected. A hinted search can work with less audio than a whole-track one.
        /// Either needs at least one full analysis window plus a hop (about 58 ms at 44.1 kHz) for the identity check.
        var minHintedQuery: Double = 0.06
        var minGlobalQuery: Double = 0.12
        /// Only the first part of a long query is analyzed, which bounds latency.
        var maxAnalyzedQuery: Double = 3.0
        /// Query audio (after the band-pass) quieter than this mean square is ignored. A query with too little
        /// audio above it is rejected as silence.
        var silenceFloor: Float = 1e-9

        static let `default` = Configuration()
    }

    /// Measurements at one lag, for diagnostics and threshold tuning.
    nonisolated struct Score: Sendable {
        var correlation: Float
        /// Worst band, in dB. `nil` when the query covers no complete analysis frame or no band has signal.
        var spectralDeviation: Float?
        /// Largest local gain step between hops, in dB.
        var levelDeviation: Float?
        /// RMS of the band deviations, for diagnostics.
        var spectralRMS: Float?
        var gain: Float?
    }

    let reference: Reference
    let configuration: Configuration

    /// Builds the compact reference from `reference` (mono, `sampleRate`). Linear in length: about 13 ms per
    /// minute of 44.1 kHz audio on an M1 Pro, single-threaded.
    init(reference: [Float], sampleRate: Double, configuration: Configuration = .default) {
        self.init(reference: Reference(samples: reference, sampleRate: sampleRate), configuration: configuration)
    }

    /// Uses a reference built earlier, for example one restored with `Reference(serialized:)`.
    init(reference: Reference, configuration: Configuration = .default) {
        self.reference = reference
        self.configuration = configuration
    }

    #if PRISM_REPLAY_AUDIT
    /// Live minus reference, after removing common gain. Store only the
    /// strongest bands, never the original level or the spectrum.
    nonisolated struct BandDifference: Sendable, Equatable, CustomStringConvertible {
        let lowerHz, upperHz: Int
        let deltaDB: Float
        var description: String {
            String(format: "%d-%dHz %+.2fdB", lowerHz, upperHz, deltaDB)
        }
    }

    /// Owned by one synchronous invocation. A retry replaces the measurements
    /// with its own best peak even when the caller gets the original rejection.
    nonisolated final class Diagnostics {
        fileprivate(set) var frame: Int?
        fileprivate(set) var confidence: Float?
        fileprivate(set) var rawConfidence: Float?
        fileprivate(set) var attempted: Double?
        fileprivate(set) var applied: Double?
        fileprivate(set) var spectralDeviation: Float?
        fileprivate(set) var bands: [BandDifference] = []

        fileprivate func reset() {
            frame = nil
            confidence = nil
            rawConfidence = nil
            attempted = nil
            applied = nil
            spectralDeviation = nil
            bands = []
        }
    }
    #else
    // No storage or diagnostic work in production.
    nonisolated enum Diagnostics {}
    #endif

    /// Why a query was not accepted. `frame` is the best lag found, for diagnostics only. It must not be used.
    nonisolated enum Rejection: Error, Sendable, Equatable {
        /// Too short, longer than the reference, non-finite, or mostly silent.
        case unusableQuery
        /// No fingerprint candidate (whole-track search) or no lag in the window.
        case noCandidate
        case lowConfidence(frame: Int, confidence: Float)
        /// A second lag correlates almost as well, as in a repeated section or a sustained tone.
        case ambiguous(frame: Int, rival: Int, confidence: Float, rivalConfidence: Float)
        /// The waveform lines up but a band differs: another master, EQ, added sound, or a crossfade.
        #if PRISM_REPLAY_AUDIT
        case spectralMismatch(frame: Int, deviation: Float, bands: [BandDifference] = [])
        #else
        case spectralMismatch(frame: Int, deviation: Float)
        #endif
        /// The waveform lines up but the level jumps between hops: dynamic processing or a transient sound.
        case levelMismatch(frame: Int, deviation: Float)
    }

    /// Finds `query` in the reference.
    ///
    /// - Parameters:
    ///   - query: Mono samples at the reference rate, scaled by any capture gain.
    ///   - near: Optional expected start frame. It only orders the search, so a wrong hint costs time but never
    ///     produces a wrong answer.
    /// - Returns: `frame`, the reference frame aligned with `query[0]`. `gain`, the query level relative to the
    ///   reference (query ≈ gain × reference). `confidence`, the sign-agreement correlation at that frame, from
    ///   `minConfidence` to 1. Returns `nil` when the audio is silent, too short, not this recording (including
    ///   another master), or ambiguous. `explain` gives the reason.
    func match(_ query: [Float], near: Int? = nil) -> Match? {
        try? explain(query, near: near).get()
    }

    /// `match` with the reason for a rejection, for diagnostics and metrics.
    func explain(_ query: [Float], near: Int? = nil,
                 diagnostics: Diagnostics? = nil) -> Result<Match, Rejection> {
        guard let prepared = Query(query, reference: reference, configuration: configuration, diagnostics: diagnostics) else { return .failure(.unusableQuery) }
        let rate = reference.sampleRate
        if let near, prepared.samples >= Int(configuration.minHintedQuery * rate) {
            let windowed = searchWindow(prepared, around: near, radius: Int(configuration.hintRadius * rate))
            if case .success = windowed { return windowed }
        }
        guard prepared.samples >= Int(configuration.minGlobalQuery * rate) else { return .failure(.unusableQuery) }
        return acquire(prepared, playhead: nil)
    }

    /// A player clock is untrusted. Add its neighborhood to the global
    /// candidates, never accept a local winner without testing distant rivals.
    func acquire(_ samples: [Float], playhead: Int,
                 diagnostics: Diagnostics? = nil) -> Result<Match, Rejection> {
        guard let query = Query(samples, reference: reference, configuration: configuration, diagnostics: diagnostics),
              query.samples >= Int(configuration.minGlobalQuery * reference.sampleRate)
        else { return .failure(.unusableQuery) }
        return acquire(query, playhead: playhead)
    }

    private func acquire(_ prepared: Query, playhead: Int?) -> Result<Match, Rejection> {
        let result = searchGlobally(prepared, playhead: playhead)
        // At acquisition there is no trusted position. A fractional correction
        // must win a second whole-track search, including all rival checks.
        let lag: Int
        switch result {
        case .failure(.lowConfidence(let frame, _)): lag = frame
        case .failure(.ambiguous(let frame, _, let winner, let rival)):
            // A fractional phase shift can depress an otherwise distinct peak.
            // Never resolve a tie using the clock. Require a new global win.
            guard let playhead, playhead >= 0, playhead <= reference.frameCount,
                  abs(frame - playhead) <= Int(configuration.hintRadius * reference.sampleRate),
                  winner - rival >= configuration.minMargin else { return result }
            lag = frame
        default: return result
        }
        guard let aligned = prepared.phaseAligned(reference, lag: lag),
              case .success(let match) = searchGlobally(aligned, playhead: playhead),
              match.frame == lag, match.confidence >= 0.99 else { return result }
        #if PRISM_REPLAY_AUDIT
        prepared.diagnostics?.applied = prepared.diagnostics?.attempted
        #endif
        return .success(match)
    }

    /// Confirms that `query` still starts at `frame`, within `Configuration.verifyRadius`. It never searches the
    /// rest of the track. A `nil` means the lock is gone: seek, track change, mismatch, silence or contamination.
    func verify(_ query: [Float], at frame: Int) -> Match? {
        try? explainVerification(query, at: frame).get()
    }

    /// Per-reader history, never a source of position or identity. Only an
    /// adjacent window or a prefix of this same proof may reuse its phase.
    nonisolated struct PhaseHistory {
        fileprivate var span: Range<Int> = 0..<0
        fileprivate var estimate: Double?
        #if PRISM_REPLAY_AUDIT
        fileprivate(set) var attempted: Double?
        fileprivate(set) var rawConfidence: Float?
        #endif
    }

    func explainVerification(_ query: [Float], at frame: Int, diagnostics: Diagnostics? = nil) -> Result<Match, Rejection> {
        var history = PhaseHistory()
        return explainVerification(query, at: frame, history: &history, diagnostics: diagnostics)
    }

    func explainVerification(_ query: [Float], at frame: Int, history: inout PhaseHistory,
                             diagnostics: Diagnostics? = nil) -> Result<Match, Rejection> {
        let adjacent = frame == history.span.upperBound
        let prefix = frame == history.span.lowerBound && query.count <= history.span.count
        let prior = adjacent || prefix ? history.estimate : nil
        history = PhaseHistory()
        guard let prepared = Query(query, reference: reference, configuration: configuration, diagnostics: diagnostics),
              prepared.samples >= Int(configuration.minHintedQuery * reference.sampleRate) else { return .failure(.unusableQuery) }
        let radius = Int(configuration.verifyRadius * reference.sampleRate)
        let result = searchWindow(prepared, around: frame, radius: radius)
        #if PRISM_REPLAY_AUDIT
        switch result {
        case .success(let match): history.rawConfidence = match.confidence
        case .failure(.lowConfidence(_, let score)), .failure(.ambiguous(_, _, let score, _)):
            history.rawConfidence = score
        default: break
        }
        #endif
        // Only close calls can use phase correction. An identity rejection
        // or an exact one-frame seek always stands.
        switch result {
        case .success(let match) where match.frame == frame:
            history.span = frame..<(frame + query.count)
            if let delay = prepared.phaseDelay(reference, lag: frame) {
                history.estimate = Self.smoothed(delay, prior: prior)
            }
            return result
        case .success(let match):
            guard abs(match.frame - frame) == 1, match.confidence < 0.99 else { return result }
        case .failure(.lowConfidence(let lag, _)), .failure(.ambiguous(let lag, _, _, _)):
            guard abs(lag - frame) <= 1 else { return result }
        default: return result
        }
        guard let delay = prepared.phaseDelay(reference, lag: frame) else { return result }
        // A short window can give a noisy estimate, particularly near half
        // a frame. Test the prior independently with every original gate.
        for candidate in [prior, delay].compactMap({ $0 }) {
            #if PRISM_REPLAY_AUDIT
            history.attempted = candidate
            #endif
            guard let aligned = prepared.phaseAligned(reference, delay: candidate),
                  case .success(let match) = searchWindow(aligned, around: frame, radius: radius),
                  match.frame == frame, match.confidence >= 0.99 else { continue }
            history.span = frame..<(frame + query.count)
            #if PRISM_REPLAY_AUDIT
            diagnostics?.applied = candidate
            #endif
            history.estimate = candidate
            return .success(match)
        }
        return result
    }

    private static func smoothed(_ delay: Double, prior: Double?) -> Double {
        guard let prior, abs(prior - delay) < 0.1 else { return delay }
        return prior + (delay - prior) * 0.2
    }

    /// Correlation, deviations and gain of `query` placed at `frame`, with no acceptance decision.
    func score(_ query: [Float], at frame: Int) -> Score? {
        guard let prepared = Query(query, reference: reference, configuration: configuration),
              frame >= 0, frame <= reference.frameCount - prepared.samples else { return nil }
        let deviation = prepared.spectralDeviation(reference, lag: frame)
        return Score(correlation: prepared.correlation(reference, lag: frame),
                     spectralDeviation: deviation?.worst, levelDeviation: prepared.levelDeviation(reference, lag: frame),
                     spectralRMS: deviation?.rms, gain: prepared.gain(reference, lag: frame))
    }

    // MARK: Search

    private func searchWindow(_ query: Query, around center: Int, radius: Int) -> Result<Match, Rejection> {
        guard center >= -radius, center <= reference.frameCount + radius,
              let lags = clampedLags(center - radius, center + radius, query: query) else { return .failure(.noCandidate) }
        return decide(query.scan(reference, lags: lags, keep: 3, words: Query.scanWords), query: query)
    }

    private func searchGlobally(_ query: Query, playhead: Int?) -> Result<Match, Rejection> {
        let hop = reference.hop
        var peaks: [Peak] = []
        for offset in query.candidates(in: reference, configuration: configuration) {
            if let lags = clampedLags((offset - 2) * hop, (offset + 2) * hop, query: query) {
                peaks += query.scan(reference, lags: lags, keep: 2, words: Query.candidateScanWords)
            }
        }
        if let center = playhead, center >= 0, center <= reference.frameCount {
            let radius = Int(configuration.hintRadius * reference.sampleRate)
            if let lags = clampedLags(center - radius, center + radius, query: query) {
                peaks += query.scan(reference, lags: lags, keep: 3, words: Query.scanWords)
            }
        }
        return decide(peaks, query: query)
    }

    private func clampedLags(_ low: Int, _ high: Int, query: Query) -> ClosedRange<Int>? {
        let last = reference.frameCount - query.samples
        let lower = max(0, low), upper = min(last, high)
        return lower <= upper ? lower...upper : nil
    }

    /// Re-scores peaks with the whole analyzed query and requires a confident winner with a clear margin.
    /// The winner must also pass the spectral and level identity checks.
    private func decide(_ peaks: [Peak], query: Query) -> Result<Match, Rejection> {
        var scored: [Peak] = []
        for peak in peaks.sorted(by: { $0.score > $1.score }) where !scored.contains(where: { abs($0.lag - peak.lag) <= Query.mainLobe }) {
            scored.append(Peak(lag: peak.lag, score: query.correlation(reference, lag: peak.lag)))
        }
        scored.sort { $0.score > $1.score }
        #if PRISM_REPLAY_AUDIT
        // Measure even if a confidence or margin gate short-circuits identity.
        // Reuse that measurement below when the gate passes.
        var measured: Query.BandSummary?
        if let audit = query.diagnostics {
            audit.frame = scored.first?.lag
            audit.confidence = scored.first?.score
            if audit.attempted == nil { audit.rawConfidence = audit.confidence }
            measured = scored.first.flatMap { query.spectralDeviation(reference, lag: $0.lag) }
            audit.spectralDeviation = measured?.worst
            audit.bands = measured?.bands ?? []
        }
        #endif
        guard let best = scored.first else { return .failure(.noCandidate) }
        guard best.score >= configuration.minConfidence else {
            return .failure(.lowConfidence(frame: best.lag, confidence: best.score))
        }
        if scored.count > 1, 1 - scored[1].score < configuration.marginRatio * (1 - best.score) + configuration.minMargin {
            return .failure(.ambiguous(frame: best.lag, rival: scored[1].lag, confidence: best.score, rivalConfidence: scored[1].score))
        }
        #if PRISM_REPLAY_AUDIT
        let summary = query.diagnostics == nil ? query.spectralDeviation(reference, lag: best.lag) : measured
        #else
        let summary = query.spectralDeviation(reference, lag: best.lag)
        #endif
        guard let deviation = summary else { return .failure(.unusableQuery) }
        guard deviation.worst <= configuration.maxSpectralDeviation else {
            #if PRISM_REPLAY_AUDIT
            let rejected = deviation.bands.filter { abs($0.deltaDB) > configuration.maxSpectralDeviation }
            return .failure(.spectralMismatch(frame: best.lag, deviation: deviation.worst, bands: rejected))
            #else
            return .failure(.spectralMismatch(frame: best.lag, deviation: deviation.worst))
            #endif
        }
        let level = query.levelDeviation(reference, lag: best.lag, clean: best.score >= 0.99) ?? 0
        guard level <= configuration.maxLevelDeviation else { return .failure(.levelMismatch(frame: best.lag, deviation: level)) }
        guard let gain = query.gain(reference, lag: best.lag) else { return .failure(.unusableQuery) }
        return .success((best.lag, gain, min(best.score, 1)))
    }
}

// MARK: - Reference

extension ReplayMatcher {
    /// What the matcher keeps from a recording: about 9.3 KB per second at 44.1 kHz, about 1/20 of the mono
    /// float audio. Per sample it stores one sign bit of the band-passed signal. Per hop it stores a fingerprint
    /// word, peak, energy and a 33-band log spectrum. The audio cannot be rebuilt from it.
    nonisolated struct Reference: Sendable, Equatable {
        static let formatVersion: UInt16 = 3

        let sampleRate: Double
        let frameCount: Int
        /// Analysis window and hop in frames (2048 and 512 at 44.1 or 48 kHz).
        let window: Int
        let hop: Int
        /// One 32-bit fingerprint per analysis frame. Frame `n` covers `[n * hop, n * hop + window)`.
        let fingerprints: [UInt32]
        /// Band levels per analysis frame, `Spectrum.bands` bytes each, in `Spectrum.quantize` units.
        let spectra: [UInt8]
        /// Sum of squared samples for each hop `[h * hop, (h + 1) * hop)`.
        let hopEnergy: [Float]
        /// Peak of the band-limited waveform for each hop, estimated at 4× oversampling (see `TruePeak`).
        let hopPeak: [Float]
        /// Sign of the band-passed signal for each frame, packed little-endian, with one zero word of padding.
        let signs: [UInt64]

        init(samples: [Float], sampleRate: Double) {
            let window = Spectrum.windowLength(for: sampleRate)
            let hop = window / 4
            self.sampleRate = sampleRate
            frameCount = samples.count
            self.window = window
            self.hop = hop
            let analysis = Spectrum(window: window, sampleRate: sampleRate).analyze(samples, start: 0, hop: hop, levels: true)
            fingerprints = analysis.words
            spectra = analysis.levels.map(Spectrum.quantize)
            hopEnergy = samples.withUnsafeBufferPointer { buffer in
                stride(from: 0, to: buffer.count, by: hop).map { start in
                    vDSP.sumOfSquares(UnsafeBufferPointer(rebasing: buffer[start..<min(start + hop, buffer.count)]))
                }
            }
            hopPeak = TruePeak.hopPeaks(samples, hop: hop)
            signs = Whitening.signs(samples, from: 0, count: samples.count).words + [0]
        }

        /// Analyze bounded windows during capture. One previous hop reproduces the
        /// fingerprint delta and filter history, and the next window provides lookahead.
        nonisolated struct Builder {
            private var pending = [Float]()
            fileprivate var processed = 0
            fileprivate var fingerprints = [UInt32]()
            fileprivate var spectra = [UInt8]()
            fileprivate var energies = [Float]()
            fileprivate var peaks = [Float]()
            fileprivate var signs = [UInt64]()
            private static let span = 65_536
            private static let window = Spectrum.windowLength(for: 44_100)
            private static let hop = window / 4

            mutating func append(_ sample: Float) {
                pending.append(sample)
                if pending.count >= Self.span + Self.window + Self.hop { consume(final: false) }
            }

            private mutating func consume(final: Bool) {
                let prefix = processed == 0 ? 0 : Self.hop
                let piece = Reference(samples: pending, sampleRate: 44_100)
                let count = final ? pending.count - prefix : Self.span
                let skip = prefix / Self.hop
                let hops = (count + Self.hop - 1) / Self.hop
                let bands = Int(Spectrum.bands)
                fingerprints += piece.fingerprints.dropFirst(skip).prefix(hops)
                spectra += piece.spectra.dropFirst(skip * bands).prefix(hops * bands)
                peaks += piece.hopPeak.dropFirst(skip).prefix(hops)
                energies += piece.hopEnergy.dropFirst(skip).prefix(hops)
                signs += piece.signs.dropFirst(prefix / 64).prefix((count + 63) / 64)
                processed += count
                if !final { pending.removeFirst(prefix + count - Self.hop) }
            }

            mutating func finish() -> Reference {
                consume(final: true)
                signs.append(0)
                return Reference(builder: self)
            }
        }

        private init(builder: Builder) {
            sampleRate = 44_100
            window = Spectrum.windowLength(for: sampleRate)
            hop = window / 4
            frameCount = builder.processed
            fingerprints = builder.fingerprints
            spectra = builder.spectra
            hopEnergy = builder.energies
            hopPeak = builder.peaks
            signs = builder.signs
        }

        /// Bytes in the serialized form.
        var byteCount: Int { Self.headerSize + fingerprints.count * 4 + spectra.count + hopEnergy.count * 8 + signs.count * 8 }

        // MARK: Serialization

        nonisolated enum DecodingError: Error, Equatable { case truncated, badMagic, unsupportedVersion(UInt16), inconsistent }

        private static let magic: UInt32 = 0x524D_5250 // "PRMR" little-endian
        private static let headerSize = 4 + 2 + 2 + 8 + 8 + 4 + 4 + 4 + 4 + 4

        /// Little-endian binary: header, fingerprints, spectra, energies, peaks, signs. Encrypt and authenticate it at
        /// rest. Decoding checks structure only, not integrity.
        func serialized() -> Data {
            var data = Data(capacity: byteCount)
            func put<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
            put(Self.magic)
            put(Self.formatVersion)
            put(UInt16(Spectrum.bands))
            put(sampleRate.bitPattern)
            put(Int64(frameCount))
            put(UInt32(window))
            put(UInt32(hop))
            put(UInt32(fingerprints.count))
            put(UInt32(hopEnergy.count))
            put(UInt32(signs.count))
            fingerprints.forEach { put($0) }
            data.append(contentsOf: spectra)
            hopEnergy.forEach { put($0.bitPattern) }
            hopPeak.forEach { put($0.bitPattern) }
            signs.forEach { put($0) }
            return data
        }

        init(serialized data: Data) throws(DecodingError) {
            var cursor = data.startIndex
            func take<T: FixedWidthInteger>(_: T.Type) throws(DecodingError) -> T {
                let size = MemoryLayout<T>.size
                guard data.endIndex - cursor >= size else { throw .truncated }
                var value = T.zero
                withUnsafeMutableBytes(of: &value) { _ = data.copyBytes(to: $0, from: cursor..<cursor + size) }
                cursor += size
                return T(littleEndian: value)
            }
            guard try take(UInt32.self) == Self.magic else { throw .badMagic }
            let version = try take(UInt16.self)
            guard version == Self.formatVersion else { throw .unsupportedVersion(version) }
            guard try take(UInt16.self) == Spectrum.bands else { throw .inconsistent }
            let rate = Double(bitPattern: try take(UInt64.self))
            let frames = Int(try take(Int64.self))
            let window = Int(try take(UInt32.self)), hop = Int(try take(UInt32.self))
            let fpCount = Int(try take(UInt32.self)), energyCount = Int(try take(UInt32.self))
            let signCount = Int(try take(UInt32.self))
            guard rate.isFinite, (8000...384000).contains(rate), frames >= 0, frames < Int.max / 2, hop > 0, window == hop * 4,
                  window == Spectrum.windowLength(for: rate),
                  fpCount == Spectrum.frameCount(frames, window: window, hop: hop),
                  energyCount == (frames + hop - 1) / hop,
                  signCount == (frames + 63) / 64 + 1 else { throw .inconsistent }
            let spectraCount = fpCount * Int(Spectrum.bands)
            guard data.endIndex - cursor == fpCount * 4 + spectraCount + energyCount * 8 + signCount * 8 else { throw .truncated }
            var fingerprints = [UInt32](), energies = [Float](), signs = [UInt64]()
            fingerprints.reserveCapacity(fpCount)
            energies.reserveCapacity(energyCount)
            signs.reserveCapacity(signCount)
            for _ in 0..<fpCount { fingerprints.append(try take(UInt32.self)) }
            spectra = [UInt8](data[cursor..<cursor + spectraCount])
            cursor += spectraCount
            for _ in 0..<energyCount {
                let energy = Float(bitPattern: try take(UInt32.self))
                guard energy.isFinite, energy >= 0 else { throw .inconsistent }
                energies.append(energy)
            }
            var peaks = [Float]()
            peaks.reserveCapacity(energyCount)
            for _ in 0..<energyCount {
                let peak = Float(bitPattern: try take(UInt32.self))
                guard peak.isFinite, peak >= 0 else { throw .inconsistent }
                peaks.append(peak)
            }
            hopPeak = peaks
            for _ in 0..<signCount { signs.append(try take(UInt64.self)) }
            sampleRate = rate
            frameCount = frames
            self.window = window
            self.hop = hop
            self.fingerprints = fingerprints
            hopEnergy = energies
            self.signs = signs
        }
    }
}

// MARK: - Query

private nonisolated struct Peak {
    var lag: Int
    var score: Float
}

/// The analyzed part of one query: its band-passed signs with a per-word mask, and the raw samples used for
/// fingerprints, spectra and gain.
private nonisolated struct Query {
    /// Lags this close to a peak belong to the same correlation lobe of the band-pass filter.
    static let mainLobe = 24
    /// Words used while scanning a hint window and around each candidate. The winners are re-scored with every word.
    static let scanWords = 256
    static let candidateScanWords = 96

    let raw: [Float]
    var samples: Int { raw.count }
    let bits: Whitening.Bits
    /// Per-word valid-bit mask: zero over silence, partial on the last word.
    let masks: [UInt64]
    let validBits: Int
    /// Non-silent words across the query, including later input on retries.
    let scanIndices: [Int]
    let configuration: ReplayMatcher.Configuration

    #if PRISM_REPLAY_AUDIT
    private(set) var diagnostics: ReplayMatcher.Diagnostics?
    #endif

    init?(_ query: [Float], reference: ReplayMatcher.Reference, configuration: ReplayMatcher.Configuration,
          diagnostics: ReplayMatcher.Diagnostics? = nil) {
        #if PRISM_REPLAY_AUDIT
        diagnostics?.reset()
        self.diagnostics = diagnostics
        #endif
        guard query.count <= reference.frameCount else { return nil }
        let raw = Array(query.prefix(Int(configuration.maxAnalyzedQuery * reference.sampleRate)))
        guard raw.count > 2 * Whitening.reach + 64,
              raw.allSatisfy(\.isFinite) else { return nil }
        let count = raw.count - 2 * Whitening.reach
        let bits = Whitening.signs(raw, from: Whitening.reach, count: count)
        var masks = [UInt64](repeating: 0, count: bits.words.count)
        for word in masks.indices {
            let span = min(64, count - word * 64)
            if bits.wordEnergy[word] > configuration.silenceFloor * Float(span) {
                masks[word] = span == 64 ? ~0 : (1 << UInt64(span)) - 1
            }
        }
        let valid = masks.reduce(0) { $0 + $1.nonzeroBitCount }
        guard valid >= max(512, count / 4) else { return nil }
        self.raw = raw
        self.bits = bits
        self.masks = masks
        validBits = valid
        scanIndices = masks.indices.filter { masks[$0] != 0 }
        self.configuration = configuration
    }

    /// Sign-agreement correlation in [-1, 1] at `lag` over every analyzed word.
    func correlation(_ reference: ReplayMatcher.Reference, lag: Int, full: Bool = true) -> Float {
        guard validBits > 0 else { return -1 }
        let agree = reference.signs.withUnsafeBufferPointer { ref in
            bits.words.withUnsafeBufferPointer { q in
                masks.withUnsafeBufferPointer { m in
                    Self.agreement(ref, q, m, position: lag + Whitening.reach, words: masks.count)
                }
            }
        }
        return 2 * Float(agree) / Float(validBits) - 1
    }

    /// Sign disagreements count zero crossings. Over a single sample they grow approximately
    /// linearly with distance, so the two adjacent scores estimate the fractional delay.
    func phaseAligned(_ reference: ReplayMatcher.Reference, lag: Int) -> Query? {
        guard let delay = phaseDelay(reference, lag: lag) else { return nil }
        return phaseAligned(reference, delay: delay)
    }

    func phaseDelay(_ reference: ReplayMatcher.Reference, lag: Int) -> Double? {
        let last = reference.frameCount - samples
        guard lag >= 0, lag <= last else { return nil }
        let center = correlation(reference, lag: lag)
        guard center >= 0.55, center < 0.99 else { return nil }
        let left = lag > 0 ? correlation(reference, lag: lag - 1) : -1
        let right = lag < last ? correlation(reference, lag: lag + 1) : -1
        let fraction = (1 - center) / (2 - center - max(left, right))
        guard fraction <= 0.6 else { return nil }
        return Double(min(0.5, fraction)) * (left > right ? 1 : -1)
    }

    func phaseAligned(_ reference: ReplayMatcher.Reference, delay: Double) -> Query? {
        // Use linear interpolation at the edges where a full sinc kernel cannot fit.
        let half = 16
        let kernel = (-half...half).map { index -> Float in
            let u = Double(index) - delay
            let w = Double.pi * u / Double(half + 1)
            return Float(sin(.pi * u) / (.pi * u) * (0.42 + 0.5 * cos(w) + 0.08 * cos(2 * w)))
        }
        var shifted = raw
        let neighbor = delay > 0 ? 1 : -1
        for i in 1..<half {
            for index in [i, samples - 1 - i] {
                shifted[index] += Float(abs(delay)) * (raw[index + neighbor] - raw[index])
            }
        }
        shifted.withUnsafeMutableBufferPointer { out in
            vDSP_conv(raw, 1, kernel, 1, out.baseAddress! + half, 1, vDSP_Length(samples - 2 * half), vDSP_Length(kernel.count))
        }
        #if PRISM_REPLAY_AUDIT
        diagnostics?.attempted = delay
        var aligned = Query(shifted, reference: reference, configuration: configuration)
        aligned?.diagnostics = diagnostics
        return aligned
        #else
        return Query(shifted, reference: reference, configuration: configuration)
        #endif
    }

    /// Scans every lag over the scan words, returning the best `keep` peaks at least a main lobe apart.
    func scan(_ reference: ReplayMatcher.Reference, lags: ClosedRange<Int>, keep: Int, words: Int) -> [Peak] {
        // Spread the fixed scan budget over the whole window. Rechecking a
        // longer query must not keep picking lags from the same noisy onset.
        let indices = scanIndices.count <= words ? scanIndices :
            (0..<words).map { scanIndices[$0 * scanIndices.count / words] }
        let valid = indices.reduce(0) { $0 + masks[$1].nonzeroBitCount }
        guard valid > 0 else { return [] }
        var scores = [Int32](repeating: 0, count: lags.count)
        reference.signs.withUnsafeBufferPointer { ref in
            bits.words.withUnsafeBufferPointer { q in
                masks.withUnsafeBufferPointer { m in
                    indices.withUnsafeBufferPointer { k in
                        scores.withUnsafeMutableBufferPointer { out in
                            for index in out.indices {
                                out[index] = Int32(Self.agreement(ref, q, m, k, position: lags.lowerBound + index + Whitening.reach))
                            }
                        }
                    }
                }
            }
        }
        var peaks: [Peak] = []
        var taken = [Bool](repeating: false, count: scores.count)
        for _ in 0..<keep {
            var bestIndex = -1, bestScore = Int32.min
            for index in scores.indices where !taken[index] && scores[index] > bestScore {
                bestIndex = index
                bestScore = scores[index]
            }
            guard bestIndex >= 0 else { break }
            for index in max(0, bestIndex - Self.mainLobe)...min(scores.count - 1, bestIndex + Self.mainLobe) { taken[index] = true }
            peaks.append(Peak(lag: lags.lowerBound + bestIndex, score: 2 * Float(bestScore) / Float(valid) - 1))
        }
        return peaks
    }

    /// Agreeing bits over the word indices in `words` (scan) at reference bit `position`.
    private static func agreement(_ ref: UnsafeBufferPointer<UInt64>, _ q: UnsafeBufferPointer<UInt64>,
                                  _ masks: UnsafeBufferPointer<UInt64>, _ words: UnsafeBufferPointer<Int>, position: Int) -> Int {
        let base = position >> 6, shift = UInt64(position & 63), back = (64 - shift) & 63
        var agree = 0
        for k in words {
            let r = shift == 0 ? ref[base + k] : (ref[base + k] >> shift) | (ref[base + k + 1] << back)
            agree &+= (~(q[k] ^ r) & masks[k]).nonzeroBitCount
        }
        return agree
    }

    /// Agreeing bits over the first `words` words at reference bit `position`.
    private static func agreement(_ ref: UnsafeBufferPointer<UInt64>, _ q: UnsafeBufferPointer<UInt64>,
                                  _ masks: UnsafeBufferPointer<UInt64>, position: Int, words: Int) -> Int {
        let base = position >> 6, shift = UInt64(position & 63)
        var agree = 0
        if shift == 0 {
            for k in 0..<words { agree &+= (~(q[k] ^ ref[base + k]) & masks[k]).nonzeroBitCount }
        } else {
            let back = 64 - shift
            for k in 0..<words {
                let r = (ref[base + k] >> shift) | (ref[base + k + 1] << back)
                agree &+= (~(q[k] ^ r) & masks[k]).nonzeroBitCount
            }
        }
        return agree
    }

    /// Reference fingerprint offsets (in hops) whose bit error rate against this query is lowest.
    func candidates(in reference: ReplayMatcher.Reference, configuration: ReplayMatcher.Configuration) -> [Int] {
        let spectrum = Spectrum(window: reference.window, sampleRate: reference.sampleRate)
        let analysis = spectrum.analyze(raw, start: 0, hop: reference.hop, levels: false)
        let words = analysis.words, energies = analysis.energies
        let floor = configuration.silenceFloor * Float(reference.window)
        // Frame 0 has no predecessor, so its fingerprint is undefined.
        let frames = (1..<max(1, words.count)).filter { energies[$0] > floor && energies[$0 - 1] > floor }
        guard frames.count >= 6 else { return [] }
        let lastOffset = reference.fingerprints.count - words.count
        guard lastOffset >= 0 else { return [] }
        var errors = [Int32](repeating: 0, count: lastOffset + 1)
        reference.fingerprints.withUnsafeBufferPointer { ref in
            words.withUnsafeBufferPointer { q in
                frames.withUnsafeBufferPointer { f in
                    errors.withUnsafeMutableBufferPointer { out in
                        for offset in out.indices {
                            var sum = 0
                            for n in f { sum &+= (q[n] ^ ref[offset + n]).nonzeroBitCount }
                            out[offset] = Int32(sum)
                        }
                    }
                }
            }
        }
        let maxErrors = Int32(configuration.maxBitErrorRate * Float(frames.count * 32))
        var order = errors.indices.filter { errors[$0] <= maxErrors }
        order.sort { errors[$0] < errors[$1] }
        var picked: [Int] = []
        for offset in order where !picked.contains(where: { abs($0 - offset) <= 4 }) {
            picked.append(offset)
            if picked.count == configuration.maxCandidates { break }
        }
        return picked
    }

    struct BandSummary {
        let worst, rms: Float
        #if PRISM_REPLAY_AUDIT
        var bands: [ReplayMatcher.BandDifference] = []
        #endif
    }

    /// Systematic band deviation in dB at `lag`, using the reference frames the query covers completely.
    ///
    /// For each frame, take the level difference in every band where the reference is within 40 dB of that
    /// frame's loudest band, and subtract the frame's median difference. That removes gain, including gain that
    /// changes during the query. Each band's median over time is its systematic deviation. Codec noise and
    /// timing jitter vary from frame to frame and mostly cancel in the medians. EQ, saturation, added noise or a
    /// second track shift a band consistently. Returns the worst band and the RMS over bands.
    func spectralDeviation(_ reference: ReplayMatcher.Reference, lag: Int) -> BandSummary? {
        let hop = reference.hop, window = reference.window, bands = Int(Spectrum.bands)
        guard samples >= window else { return nil }
        let first = (lag + hop - 1) / hop
        let last = min(reference.fingerprints.count - 1, (lag + samples - window) / hop)
        guard first <= last else { return nil }
        let spectrum = Spectrum(window: window, sampleRate: reference.sampleRate)
        let levels = spectrum.analyze(raw, start: first * hop - lag, hop: hop, levels: true).levels
        var perBand = [[Float]](repeating: [], count: bands)
        var frameDifferences: [Float] = [], frameBands: [Int] = []
        var frames = 0
        for (n, frame) in (first...last).enumerated() {
            let base = frame * bands
            var loudest: UInt8 = 0
            for b in 0..<bands { loudest = max(loudest, reference.spectra[base + b]) }
            guard loudest > Spectrum.quantize(-100) else { continue }
            let threshold = max(1, Int(loudest) - Int(40 / Spectrum.step))
            frameDifferences.removeAll(keepingCapacity: true)
            frameBands.removeAll(keepingCapacity: true)
            for b in 0..<bands where Int(reference.spectra[base + b]) >= threshold {
                frameDifferences.append(levels[n * bands + b] - Spectrum.dequantize(reference.spectra[base + b]))
                frameBands.append(b)
            }
            guard frameDifferences.count >= 4 else { continue }
            frames += 1
            let offset = Self.median(frameDifferences)
            for (difference, band) in zip(frameDifferences, frameBands) { perBand[band].append(difference - offset) }
        }
        let minimumCells = min(3, frames)
        let indices = perBand.indices.filter { perBand[$0].count >= max(1, minimumCells) }
        let medians = indices.map { Self.median(perBand[$0]) }
        guard !medians.isEmpty else { return nil }
        let worst = medians.reduce(0) { max($0, abs($1)) }
        let rms = (medians.reduce(0) { $0 + $1 * $1 } / Float(medians.count)).squareRoot()
        #if PRISM_REPLAY_AUDIT
        if diagnostics != nil || worst > configuration.maxSpectralDeviation {
            let binHz = reference.sampleRate / Double(window)
            let strongest = zip(indices, medians)
                .sorted { abs($0.1) > abs($1.1) }.prefix(3)
            let differences = strongest.map { band, delta in
                let low = spectrum.edges[band]
                let high = max(low + 1, spectrum.edges[band + 1])
                return ReplayMatcher.BandDifference(lowerHz: Int((Double(low) * binHz).rounded()),
                    upperHz: Int((Double(high) * binHz).rounded()), deltaDB: delta)
            }
            return BandSummary(worst: worst, rms: rms, bands: differences)
        }
        #endif
        return BandSummary(worst: worst, rms: rms)
    }

    private static func median(_ values: [Float]) -> Float {
        let sorted = values.sorted()
        let middle = sorted.count / 2
        return sorted.count % 2 == 1 ? sorted[middle] : 0.5 * (sorted[middle - 1] + sorted[middle])
    }

    /// Largest difference, in dB, between a hop's level ratio and the median ratio of the hops within ±4 of it.
    /// Hops more than 30 dB below the query's loudest are ignored.
    func levelDeviation(_ reference: ReplayMatcher.Reference, lag: Int, clean: Bool = false) -> Float? {
        let hop = reference.hop
        let first = (lag + hop - 1) / hop, end = (lag + samples) / hop
        guard first < end else { return nil }
        let floor = configuration.silenceFloor * Float(hop)
        let loudest = reference.hopEnergy[first..<end].max() ?? 0
        var ratios: [Float] = []
        var crest: [(hop: Int, rms: Float, change: Float)] = []
        var peakBuffer = [Float](repeating: 0, count: hop)
        raw.withUnsafeBufferPointer { q in
            for h in first..<end where reference.hopEnergy[h] > max(floor, loudest * 1e-3) {
                let start = h * hop - lag
                let queryEnergy = vDSP.sumOfSquares(UnsafeBufferPointer(rebasing: q[start..<start + hop]))
                let powerRatio = max(queryEnergy, 1e-30) / reference.hopEnergy[h]
                let rmsDB = 10 * log10(powerRatio)
                ratios.append(rmsDB)
                // Limiting flattens brief transients without measurably changing hop RMS.
                // Band-limited true peak is invariant to resampling; smooth volume changes shift it by at most half the local gain slope.
                if reference.hopEnergy[h] >= loudest * 0.01, reference.hopPeak[h] > 0,
                   let peak = TruePeak.of(q, start: start, count: hop, filtered: &peakBuffer) {
                    let predicted = reference.hopPeak[h] * powerRatio.squareRoot()
                    let change = 20 * log10(max(peak, 1e-15) / max(predicted, 1e-15))
                    crest.append((h, rmsDB, change))
                }
            }
        }
        var crestDeviation: Float = 0
        var cleanCompression: Float = 0
        for i in crest.indices {
            crestDeviation = max(crestDeviation, abs(crest[i].change))
            let slope: Float
            if crest.count >= 3 {
                let a = i == 0 ? 1 : (i == crest.count - 1 ? i - 2 : i - 1)
                let b = i == 0 ? 2 : (i == crest.count - 1 ? i - 1 : i + 1)
                slope = abs(crest[b].rms - crest[a].rms) / Float(crest[b].hop - crest[a].hop)
            } else if crest.count == 2 {
                slope = abs(crest[1].rms - crest[0].rms) / Float(crest[1].hop - crest[0].hop)
            } else {
                slope = 0
            }
            cleanCompression = max(cleanCompression, max(0, -crest[i].change - 0.55 * slope))
        }
        if clean, cleanCompression > configuration.maxCleanCrestDeviation { return .infinity }
        guard ratios.count >= 3 else { return ratios.isEmpty ? nil : crestDeviation }
        var worst = crestDeviation
        for i in ratios.indices {
            let local = Self.median(Array(ratios[max(0, i - 4)...min(ratios.count - 1, i + 4)]))
            worst = max(worst, abs(ratios[i] - local))
        }
        return worst
    }

    /// Median per-hop amplitude ratio over hops the query covers completely and where both sides have signal.
    func gain(_ reference: ReplayMatcher.Reference, lag: Int) -> Float? {
        let hop = reference.hop
        let first = (lag + hop - 1) / hop, end = (lag + samples) / hop
        let floor = configuration.silenceFloor * Float(hop)
        var ratios: [Float] = []
        raw.withUnsafeBufferPointer { q in
            for h in first..<max(first, end) {
                let referenceEnergy = reference.hopEnergy[h]
                guard referenceEnergy > floor else { continue }
                let start = h * hop - lag
                let queryEnergy = vDSP.sumOfSquares(UnsafeBufferPointer(rebasing: q[start..<start + hop]))
                if queryEnergy > floor { ratios.append((queryEnergy / referenceEnergy).squareRoot()) }
            }
        }
        guard !ratios.isEmpty else { return nil }
        return Self.median(ratios)
    }
}

// MARK: - Signal analysis

/// Band-pass `y[n] = x[n+2] + 2x[n+1] - 2x[n-1] - x[n-2]` (zeros at DC and Nyquist, peak near fs/6). It
/// removes the low-frequency energy that would blur the correlation peak, and the top octave where resamplers
/// disagree. Its signs, packed one bit per frame, are the reference used for alignment.
private nonisolated enum Whitening {
    static let reach = 2

    struct Bits {
        var words: [UInt64]
        /// Band-passed energy per 64-bit word, used to mask silence in queries.
        var wordEnergy: [Float]
    }

    /// Signs for frames `from..<from + count` of `x`, with zeros outside `x`.
    static func signs(_ x: [Float], from start: Int, count: Int) -> Bits {
        var words = [UInt64](repeating: 0, count: (count + 63) / 64)
        var energy = [Float](repeating: 0, count: words.count)
        x.withUnsafeBufferPointer { x in
            let n = x.count
            func at(_ i: Int) -> Float { i >= 0 && i < n ? x[i] : 0 }
            for word in words.indices {
                var bits: UInt64 = 0, e: Float = 0
                let first = start + word * 64, span = min(64, count - word * 64)
                if first >= 2 && first + span + 2 <= n {
                    for j in 0..<span {
                        let i = first + j
                        let y = (x[i + 2] - x[i - 2]) + 2 * (x[i + 1] - x[i - 1])
                        if y > 0 { bits |= 1 << UInt64(j) }
                        e += y * y
                    }
                } else {
                    for j in 0..<span {
                        let i = first + j
                        let y = (at(i + 2) - at(i - 2)) + 2 * (at(i + 1) - at(i - 1))
                        if y > 0 { bits |= 1 << UInt64(j) }
                        e += y * y
                    }
                }
                words[word] = bits
                energy[word] = e
            }
        }
        return Bits(words: words, wordEnergy: energy)
    }
}

/// Peak magnitude of the waveform low-passed at 0.7 × Nyquist (about 15.4 kHz at 44.1 kHz), evaluated at 4×
/// oversampling with a 32-tap Blackman-windowed sinc. Sample peaks move by up to ~2 dB when the same audio is
/// resampled, and the top octave differs between resamplers and codecs. This peak is invariant to resampling,
/// so a drop in peak-to-RMS ratio reliably indicates dynamic limiting.
private nonisolated enum TruePeak {
    static let reach = 15
    static let taps = 32
    static let cutoff = 0.7
    /// Kernels for positions i, i + 1/4, i + 1/2, i + 3/4, applied to x[i - 15 ... i + 16].
    static let kernels: [[Float]] = (0...3).map { phase in
        let fraction = Double(phase) / 4
        let raw = (0..<taps).map { p -> Double in
            let u = Double(p - reach) - fraction
            let w = Double.pi * u / Double(reach + 2)
            let window = 0.42 + 0.5 * cos(w) + 0.08 * cos(2 * w)
            let v = cutoff * u
            return (v == 0 ? 1 : sin(Double.pi * v) / (Double.pi * v)) * window
        }
        let sum = raw.reduce(0, +)
        return raw.map { Float($0 / sum) }
    }

    /// Band-limited true peak for every `hop`-sample block of `samples`, zero-padded at the ends.
    static func hopPeaks(_ samples: [Float], hop: Int) -> [Float] {
        let total = samples.count
        guard total > 0 else { return [] }
        let hopCount = (total + hop - 1) / hop
        var peaks = [Float](repeating: 0, count: hopCount)
        let chunkHops = 64
        let chunkSamples = chunkHops * hop
        var padded = [Float](repeating: 0, count: chunkSamples + taps - 1)
        var filtered = [Float](repeating: 0, count: chunkSamples)
        samples.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            var h0 = 0
            while h0 < hopCount {
                let start = h0 * hop
                let count = min(chunkSamples, total - start)
                let hopsHere = (count + hop - 1) / hop
                let low = start - reach
                let high = start + count + taps - reach - 1
                let direct = low >= 0 && high <= total
                if !direct {
                    let needed = count + taps - 1
                    for i in 0..<needed { padded[i] = 0 }
                    let from = max(0, low), to = min(total, high)
                    if from < to {
                        padded.withUnsafeMutableBufferPointer { dst in
                            (dst.baseAddress! + (from - low)).update(from: base + from, count: to - from)
                        }
                    }
                }
                for kernel in kernels {
                    if direct {
                        vDSP_conv(base + low, 1, kernel, 1, &filtered, 1, vDSP_Length(count), vDSP_Length(taps))
                    } else {
                        vDSP_conv(padded, 1, kernel, 1, &filtered, 1, vDSP_Length(count), vDSP_Length(taps))
                    }
                    filtered.withUnsafeBufferPointer { f in
                        for j in 0..<hopsHere {
                            let s = j * hop
                            let n = min(hop, count - s)
                            let m = vDSP.maximumMagnitude(UnsafeBufferPointer(rebasing: f[s..<s + n]))
                            if m > peaks[h0 + j] { peaks[h0 + j] = m }
                        }
                    }
                }
                h0 += hopsHere
            }
        }
        return peaks
    }

    /// Band-limited true peak over `x[start..<start + count]`. Returns `nil` unless the full filter context lies inside `x`.
    static func of(_ x: UnsafeBufferPointer<Float>, start: Int, count: Int, filtered: inout [Float]) -> Float? {
        guard count > 0, let base = x.baseAddress else { return nil }
        let low = start - reach, high = start + count + taps - reach - 1
        guard low >= 0, high <= x.count else { return nil }
        var peak: Float = 0
        for kernel in kernels {
            vDSP_conv(base + low, 1, kernel, 1, &filtered, 1, vDSP_Length(count), vDSP_Length(taps))
            let m = filtered.withUnsafeBufferPointer {
                vDSP.maximumMagnitude(UnsafeBufferPointer(rebasing: $0[0..<count]))
            }
            if m > peak { peak = m }
        }
        return peak
    }
}

/// Short-time band energies, their quantized levels, and Haitsma–Kalker style fingerprint bits.
private nonisolated struct Spectrum {
    static let bands: UInt16 = 33
    /// Level quantization step in dB. Byte 0 means at or below -110 dB relative to a full-scale window.
    static let step: Float = 0.5

    let window: Int
    private let log2n: vDSP_Length
    private let hann: [Float]
    /// FFT bin boundaries of the bands, log-spaced from 300 Hz to 8 kHz (or 45% of the rate).
    let edges: [Int]

    static func windowLength(for sampleRate: Double) -> Int {
        var length = 256
        while Double(length) < sampleRate * 0.04 { length *= 2 }
        return length
    }

    static func frameCount(_ samples: Int, window: Int, hop: Int) -> Int {
        samples >= window ? (samples - window) / hop + 1 : 0
    }

    static func quantize(_ level: Float) -> UInt8 { UInt8(max(0, min(255, ((level + 110) / step).rounded()))) }
    static func dequantize(_ byte: UInt8) -> Float { Float(byte) * step - 110 }

    init(window: Int, sampleRate: Double) {
        self.window = window
        log2n = vDSP_Length(window.trailingZeroBitCount)
        hann = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: window, isHalfWindow: false)
        let low = 300.0, high = min(8000, sampleRate * 0.45)
        edges = (0...Int(Self.bands)).map { band in
            let frequency = low * pow(high / low, Double(band) / Double(Self.bands))
            return min(window / 2 - 1, max(1, Int((frequency * Double(window) / sampleRate).rounded())))
        }
    }

    struct Analysis {
        /// Fingerprint per frame. Word 0 is 0 because it has no previous frame.
        var words: [UInt32]
        /// Total band energy per frame, comparable with `window × mean square`.
        var energies: [Float]
        /// Band levels in dB, `bands` per frame, when requested.
        var levels: [Float]
    }

    /// Frames at `start + n * hop` that lie inside `x`.
    func analyze(_ x: [Float], start: Int, hop: Int, levels wantLevels: Bool) -> Analysis {
        let bands = Int(Self.bands)
        let frames = start >= 0 ? Self.frameCount(x.count - start, window: window, hop: hop) : 0
        guard frames > 0, let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return Analysis(words: [], energies: [], levels: []) }
        defer { vDSP_destroy_fftsetup(setup) }
        let half = window / 2
        // Normalizes so a full-scale sine filling one band reads about 0 dB.
        let scale = 1 / Float(window * window)
        var frame = [Float](repeating: 0, count: window)
        var real = [Float](repeating: 0, count: half), imag = [Float](repeating: 0, count: half)
        var power = [Float](repeating: 0, count: half)
        var previous = [Float](repeating: 0, count: bands), current = previous
        var words = [UInt32](repeating: 0, count: frames), energies = [Float](repeating: 0, count: frames)
        var levels = [Float](repeating: 0, count: wantLevels ? frames * bands : 0)
        x.withUnsafeBufferPointer { x in
            real.withUnsafeMutableBufferPointer { re in
                imag.withUnsafeMutableBufferPointer { im in
                    var split = DSPSplitComplex(realp: re.baseAddress!, imagp: im.baseAddress!)
                    for n in 0..<frames {
                        let offset = start + n * hop
                        vDSP.multiply(UnsafeBufferPointer(rebasing: x[offset..<offset + window]), hann, result: &frame)
                        frame.withUnsafeBytes { bytes in
                            vDSP_ctoz(bytes.bindMemory(to: DSPComplex.self).baseAddress!, 2, &split, 1, vDSP_Length(half))
                        }
                        vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(kFFTDirection_Forward))
                        im[0] = 0 // packed Nyquist; bin 0 is outside every band
                        vDSP_zvmags(&split, 1, &power, 1, vDSP_Length(half))
                        var total: Float = 0
                        for b in 0..<bands {
                            var sum: Float = 0
                            for k in edges[b]..<max(edges[b] + 1, edges[b + 1]) { sum += power[k] }
                            current[b] = sum
                            total += sum
                            if wantLevels { levels[n * bands + b] = 10 * log10(sum * scale + 1e-30) }
                        }
                        energies[n] = total / Float(window)
                        if n > 0 {
                            var word: UInt32 = 0
                            for m in 0..<32 where (current[m] - current[m + 1]) - (previous[m] - previous[m + 1]) > 0 {
                                word |= 1 << UInt32(m)
                            }
                            words[n] = word
                        }
                        swap(&previous, &current)
                    }
                }
            }
        }
        return Analysis(words: words, energies: energies, levels: levels)
    }
}
