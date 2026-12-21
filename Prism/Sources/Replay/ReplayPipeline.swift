import Foundation
import OSLog

/// The playback worker owns one selection for an uninterrupted listen.
nonisolated final class ReplayPipeline {
    enum Route {
        case collecting
        case live([[Float]])
        case cached([[Float]])
    }

    private enum State {
        case checking([ReplayReader])
        case cached(ReplayReader)
        case live
        case caching(ReplayCapture)
    }

    private static let checkInterval = 5 * ReplayIndex.rate
    private static let windowSize = 5_292
    private static let verificationLimit = ReplayIndex.rate / 2
    private static let maximumPreroll = 4_410

    let intent: ReplayIntent
    let store: ReplayStore
    private let weights: String
    private let channels: Int
    private let positionHint: (@Sendable () -> Double?)?
    private let listening: (@Sendable () -> Bool)?
    private var state: State = .live
    private var pending: [[Float]] = [[], []]
    private var nextProbe = windowSize
    private enum Acquisition {
        case ordinary, jump, retry
        case probing(remaining: Int)
        case confirming(ReplayReader, frame: Int)
    }
    private var acquisition: Acquisition
    // These samples have already gone to the live separator. Unlike pending,
    // this mono history must never be emitted on a flush or failed match.
    private var liveProbe = [Float]()
    private var expected = 0
    private var nextPeriodicCheck = 0
    private var checkContext = [Float]()
    private var needsPositionCheck = false
    private var recovering = false
    private var usedRecovery = false
    private var processed = 0

    #if PRISM_REPLAY_AUDIT
    private static let auditLog = Logger(subsystem: "com.mattfalconer.Prism", category: "audit")
    private var lastAudit: String?
    private var captureRefusal: String?

    /// Fixed labels and counts only: never IDs, titles, paths or audio.
    /// Repeats of the last event are dropped, so per-block callers stay quiet.
    private func audit(_ event: String) {
        guard event != lastAudit else { return }
        lastAudit = event
        Self.auditLog.notice("replay selection \(event, privacy: .public)")
    }

    private static func auditRefusal(_ event: String) {
        auditLog.notice("replay selection refused: \(event, privacy: .public)")
    }

    private var stateLabel: String {
        switch state {
        case .checking: "checking"
        case .cached: recovering ? "recovering" : "cached"
        case .live: "live"
        case .caching: "caching"
        }
    }
    #endif

    private var reader: ReplayReader? {
        if case .cached(let reader) = state { return reader }
        return nil
    }

    private var writer: ReplayCapture? {
        if case .caching(let writer) = state { return writer }
        return nil
    }

    var isCached: Bool { reader != nil && !recovering && !needsPositionCheck }
    var isCapturing: Bool { writer != nil }
    var verifiedEndSeconds: Double? {
        isCached && expected > 0 ? Double(expected) / Double(ReplayIndex.rate) : nil
    }

    /// A resumed listen must prove the current position with fresh audio.
    /// A known track change, restart or seek belongs to a fresh pipeline.
    func requirePositionCheck() {
        guard listening != nil, reader != nil, !recovering else { return }
        needsPositionCheck = true
        #if PRISM_REPLAY_AUDIT
        audit("cached: resume requires a fresh position check")
        #endif
    }

    private var skipPrevious: Int
    private var observed = 0
    private var checkedDeviceInput = true
    private var sourceFrames: Int?
    private var continuousSource = true
    private var captured = 0
    private var draining = false
    var hasCompleteOutput: Bool { captured == intent.frames }

    // Evidence comes from the worker before conversion, never from the
    // audio callback. Ordinary callers keep the strict full-scale check.
    enum InputCheck {
        case unchecked, clean, rejected(ServiceCaptureOutcome)
    }

    /// Float taps can carry intact peaks above full scale. Look for a flat
    /// ceiling sustained for a quarter millisecond on one channel instead.
    struct PeakMonitor {
        private var runs = [0, 0]
        private var ceilings: [Float] = [0, 0]
        private(set) var peak: Float = 0
        private(set) var longestRun = 0

        mutating func inspect(_ input: [[Float]], rate: Double) -> InputCheck {
            guard input.count == 2, !input[0].isEmpty, input[0].count == input[1].count,
                  rate.isFinite, rate > 0, rate < Double(Int.max)
            else { return .rejected(.malformedAudio) }
            let limit = max(1, Int(ceil(rate / 4000)))
            peak = 0
            longestRun = 0
            for c in 0..<2 {
                var run = runs[c]
                var ceiling = ceilings[c]
                for sample in input[c] {
                    guard sample.isFinite else { return .rejected(.nonfiniteAudio) }
                    let magnitude = abs(sample)
                    if magnitude < 1 { run = 0; continue }
                    // Allow a few Float rounding steps around the first peak.
                    // Comparing with the previous frame could accumulate drift.
                    if run == 0 || abs(magnitude - ceiling) > 8 * Float.ulpOfOne {
                        ceiling = magnitude
                        run = 1
                    } else {
                        run += 1
                    }
                    peak = max(peak, magnitude)
                    longestRun = max(longestRun, run)
                }
                runs[c] = min(run, limit)
                ceilings[c] = ceiling
            }
            if longestRun >= limit || peak >= Float(2).squareRoot() {
                return .rejected(.clippedInput)
            }
            return .clean
        }
    }

    private var loggedPeak = false
    func recordPeak(_ monitor: PeakMonitor, rate: Double, check: InputCheck) {
        guard writer != nil, monitor.longestRun > 0 else { return }
        let rejected: Bool
        if case .rejected = check { rejected = true } else { rejected = false }
        guard !loggedPeak || rejected else { return }
        loggedPeak = true
        Logger(subsystem: "com.mattfalconer.Prism", category: "capture").notice(
            "Device peak \(monitor.peak, privacy: .public), plateau frames \(monitor.longestRun, privacy: .public), Hz \(rate, privacy: .public), rejected \(rejected, privacy: .public)")
    }

    init(intent: ReplayIntent, store: ReplayStore = .shared, weights: String,
         channels: Int, verifiedStart: Bool, previousFrames: Int = 0,
         positionHint: (@Sendable () -> Double?)? = nil,
         listening: (@Sendable () -> Bool)? = nil, retryAfterJump: Bool = false) throws {
        acquisition = retryAfterJump && intent.source == "com.apple.Music" && !intent.allowsOverlap ? .jump : .ordinary
        self.positionHint = positionHint
        self.listening = listening
        self.skipPrevious = previousFrames
        if verifiedStart { self.sourceFrames = 0 }
        let service = intent.source == "com.apple.Music" || intent.source == "com.spotify.client"
        guard service == (listening != nil), previousFrames >= 0,
              !service || (!verifiedStart && listening?() == true) else {
            #if PRISM_REPLAY_AUDIT
            Self.auditRefusal(service ? "service start without confirmed playback access" : "invalid local start")
            #endif
            throw ReplayError.invalid
        }
        #if PRISM_LOCAL_ENCLAVE && PRISM_REPLAY
        #if PRISM_SERVICE_REPLAY
        let storeAllowed = store !== ReplayStore.shared || intent.source == "local" || service
        #else
        let storeAllowed = store !== ReplayStore.shared || intent.source == "local"
        #endif
        guard storeAllowed else {
            #if PRISM_REPLAY_AUDIT
            Self.auditRefusal("source not permitted in the persistent store for this build")
            #endif
            throw ReplayError.invalid
        }
        #endif
        self.intent = intent
        self.store = store
        self.weights = weights
        self.channels = channels
        if intent.allowsOverlap && service {
            #if PRISM_REPLAY_AUDIT
            audit("live: bypass, crossfade or AutoMix enabled")
            #endif
            report("Live", reason: "Crossfade or AutoMix is enabled")
            return
        }
        if intent.source == "com.apple.Music" && intent.musicEQKey?.isEmpty != false {
            #if PRISM_REPLAY_AUDIT
            audit("live: Apple Music EQ unavailable")
            #endif
            report("Live", reason: "Apple Music EQ unavailable")
            return
        }
        if intent.action == .bypass {
            #if PRISM_REPLAY_AUDIT
            audit("live: bypass requested for this listen")
            #endif
            report("Live", reason: "Live processing requested for this listen")
            return
        }

        #if PRISM_REPLAY_AUDIT
        // Counts only: matching slot, stale weights, complete with current weights.
        var census = (matching: 0, stale: 0, compatible: 0)
        #endif
        let (vault, entries, replacement, rebuilding, mayRecord): (ReplayVault, [ReplayEntry], UUID?, Bool, Bool) = try store.queue.sync {
            let (vault, catalog) = try store.open()
            if service { try catalog.expireServices() }
            guard !catalog.excluded(source: intent.source, trackID: intent.trackID) else {
                #if PRISM_REPLAY_AUDIT
                Self.auditRefusal("song excluded from Smart Cache")
                #endif
                throw ReplayError.invalid
            }
            let matching = catalog.entries.filter {
                $0.source == intent.source && $0.trackID == intent.trackID && $0.model == intent.model &&
                $0.matchesMusicEQ(intent.musicEQKey)
            }
            for old in matching where old.weights != weights { try catalog.invalidate(old.id) }
            let compatible = matching.filter { $0.weights == weights && $0.isComplete }
            let entries = compatible.filter {
                !service || ReplayEntry.durationMatches(source: intent.source, frames: $0.frames, reported: intent.frames)
            }
            #if PRISM_REPLAY_AUDIT
            census = (matching.count, matching.count(where: { $0.weights != weights }), compatible.count)
            #endif
            let rebuilding = service && catalog.rebuildQueued(
                source: intent.source, trackID: intent.trackID, model: intent.model, musicEQKey: intent.musicEQKey)
            let replacing = rebuilding || !service && intent.action == .rebuild ? compatible.first?.id : nil
            return (vault, entries, replacing, rebuilding, compatible.isEmpty || !entries.isEmpty)
        }
        #if PRISM_REPLAY_AUDIT
        Self.auditLog.notice("replay selection catalog: matching=\(census.matching, privacy: .public) staleWeights=\(census.stale, privacy: .public) complete=\(census.compatible, privacy: .public) durationMatched=\(entries.count, privacy: .public) rebuildQueued=\(rebuilding, privacy: .public) action=\(String(describing: intent.action), privacy: .public)")
        #endif
        if rebuilding || !service && intent.action == .rebuild {
            beginCapture(replacing: replacement, rebuilding: rebuilding)
            #if PRISM_REPLAY_AUDIT
            audit(writer != nil ? "caching: rebuilding saved version"
                : "rebuild capture refused: \(captureRefusal ?? "unknown")")
            #endif
        }
        if writer == nil {
            let candidates = entries.compactMap { entry -> ReplayReader? in
                do { return try ReplayReader(entry: entry, vault: vault, channels: channels) }
                catch { quarantine(entry.id); return nil }
            }
            if !candidates.isEmpty {
                state = .checking(candidates)
                #if PRISM_REPLAY_AUDIT
                audit("checking: verifying \(candidates.count) saved candidate(s), unreadable=\(entries.count - candidates.count)")
                #endif
                return
            }
            // A duration mismatch may indicate a different recording in the
            // same catalog slot. Preserve its saved version.
            if mayRecord && !rebuilding { beginCapture(replacing: nil, rebuilding: false) }
            #if PRISM_REPLAY_AUDIT
            if writer != nil {
                audit(entries.isEmpty ? "caching: no saved version, writer started"
                    : "caching: saved candidates unreadable (quarantined), writer started")
            } else if !mayRecord {
                audit("live: duration mismatch, saved version preserved, no writer")
            } else if rebuilding {
                audit("live: rebuild queued but no eligible writer")
            } else {
                audit("live: no eligible writer: \(captureRefusal ?? "unknown")")
            }
            #endif
        }
        report(writer == nil ? "Live" : "Caching", hit: false,
               reason: writer == nil ? "No compatible saved version" : nil)
    }

    deinit { writer?.cancel() }

    private func quarantine(_ id: UUID) {
        let store = store
        store.queue.async { try? store.open().1.remove(id) }
    }

    private func report(_ status: String, hit: Bool? = nil, saved: Double = 0, reason: String? = nil) {
        guard store === ReplayStore.shared else { return }
        let id = reader?.entry.id
        Task { @MainActor [intent] in
            ReplayControl.shared.report(status, for: intent, id: id, hit: hit, saved: saved, reason: reason)
        }
    }

    private func recordSync(retry: Bool = false, failure: Bool = false, fallback: Bool = false) {
        guard store === ReplayStore.shared else { return }
        Task { @MainActor [intent] in
            ReplayControl.shared.recordSync(for: intent, retry: retry, failure: failure, fallback: fallback)
        }
    }

    // Signed distance from the first input handed to this pipeline.
    // Negative means the opening is in the separator's still-unemitted tail.
    func alignBufferedOpening(offset: Int) {
        guard writer != nil else { return }
        // If the separator has already emitted the opening, silently using
        // offset zero would substitute later samples for the missing prefix.
        guard observed == 0, captured == 0, offset >= -skipPrevious else {
            intent.pass?.cancel(reason: "buffered opening already emitted")
            invalidateCapture()
            report("Live")
            return
        }
        skipPrevious += offset
        observed -= offset
    }

    // The live mixer consumes each block immediately. Keep only the writer's
    // copy until independent playhead readings confirm the opening.
    private var openingAudio: [[Float]]?
    private var openingCost = 0.0
    var provisionalOpening: Bool { openingAudio != nil }

    func beginProvisionalOpening() {
        guard writer != nil, intent.source == "com.apple.Music", observed == 0,
              captured == 0, openingAudio == nil else { return }
        openingAudio = Array(repeating: [], count: channels + 2)
    }

    func rejectProvisionalOpening() {
        guard provisionalOpening else { return }
        intent.pass?.cancel(reason: "provisional opening rejected")
        invalidateCapture()
        report("Live")
    }

    func resolveProvisionalOpening(offset: Int) {
        guard let held = openingAudio else { return }
        guard let pass = intent.pass, pass.valid, !pass.awaitingClock, !pass.needsConfirmation,
              offset >= -skipPrevious, offset <= observed else {
            rejectProvisionalOpening()
            return
        }
        pass.resolveOpening(recovered: pass.openingOrigin != nil)
        skipPrevious += offset
        observed -= offset
        openingAudio = nil
        if !held[0].isEmpty { capture(held, elapsed: openingCost) }
        openingCost = 0
    }

    private func beginCapture(replacing: UUID?, rebuilding: Bool) {
        if let listening {
            // Same short-circuit order as a single guard: claim() runs last.
            #if PRISM_REPLAY_AUDIT
            let refusal: String? = if !listening() { "playback access ended" }
                else if intent.pass == nil { "no listening pass" }
                else if intent.pass?.frames != intent.frames { "pass duration differs from intent" }
                else if intent.pass?.claim() != true {
                    intent.pass?.valid != true ? "pass invalid" : intent.pass?.ended == true ? "pass ended"
                        : "pass already claimed this listen"
                } else { nil }
            if let refusal {
                captureRefusal = refusal
                ServiceCaptureOutcome.refused.log()
                return
            }
            #else
            guard listening(), intent.pass?.frames == intent.frames, intent.pass?.claim() == true else {
                ServiceCaptureOutcome.refused.log()
                return
            }
            #endif
        } else if sourceFrames != 0 {
            #if PRISM_REPLAY_AUDIT
            captureRefusal = "local start position not verified"
            #endif
            return
        }
        let entry = ReplayEntry(id: UUID(), source: intent.source, trackID: intent.trackID,
                                title: intent.title, artist: intent.artist, model: intent.model,
                                weights: weights, quality: intent.quality, frames: intent.frames,
                                musicEQKey: intent.source == "com.apple.Music" ? intent.musicEQKey : nil)
        state = .caching(ReplayCapture(store: store, entry: entry, replacing: replacing, limit: intent.limit,
                                       rebuilding: rebuilding))
    }

    /// Supply consecutive model-rate tap samples. Local decoder positions
    /// are exact. Service positions can only be established from the audio.
    func accept(_ input: [[Float]], sourceFrame: Int? = nil, deviceCheck: InputCheck = .unchecked) -> Route {
        guard input.count == 2, input[0].count == input[1].count else {
            invalidateCapture(captureOutcome: .malformedAudio)
            return fallback(reason: "Invalid input")
        }
        let count = input[0].count
        if let listening {
            guard listening() else { return fallback(input, reason: "Playback access ended") }
            if case .rejected(let reason) = deviceCheck {
                invalidateCapture(captureOutcome: reason)
                return fallback(input, reason: "Invalid input")
            }
            if case .unchecked = deviceCheck {
                guard input.allSatisfy({ $0.allSatisfy(\.isFinite) }) else {
                    invalidateCapture(captureOutcome: .nonfiniteAudio)
                    return fallback(input, reason: "Invalid input")
                }
                checkedDeviceInput = false
            }
            if let writer, writer.failure != nil || intent.pass?.valid != true {
                invalidateCapture()
            }
            observed += count
            if reader?.entry.isExpired() == true {
                return fallback(input, reason: "Saved version expired")
            }
        } else if continuousSource {
            if case .live = state { return .live(input) }
            if let sourceFrame, sourceFrame >= 0, sourceFrame <= intent.frames - count,
               sourceFrames.map({ $0 == sourceFrame }) ?? true {
                sourceFrames = sourceFrame + count
            } else {
                continuousSource = false
                invalidateCapture()
                return fallback(input, reason: "Decoder position changed")
            }
        }
        switch state {
        case .live, .caching: return .live(input)
        case .checking(let candidates):
            if listening == nil {
                guard continuousSource, let sourceFrame, candidates.count == 1 else { return fallback(input) }
                pending = input
                return render(candidates[0], from: sourceFrame, gain: 1)
            }
            appendPending(input)
            switch acquisition {
            case .ordinary, .jump, .retry: return select(candidates)
            case .probing(let remaining): return probeLive(candidates, remaining: remaining)
            case .confirming(let candidate, let frame):
                guard pending[0].count >= Self.windowSize else { return .collecting }
                let query = mono(0..<Self.windowSize)
                guard !candidate.entry.isExpired(),
                      let proof = candidate.locate(query, at: frame),
                      candidate.verifiesOnset(query[...], at: frame) else {
                    recordSync(failure: true)
                    return fallback(reason: "Saved audio could not be confirmed after live processing")
                }
                return render(candidate, from: frame, gain: proof.gain, verified: query.count)
            }
        case .cached(let reader):
            appendPending(input)
            if listening == nil { return render(reader, from: expected, gain: 1) }
            return continueListening(reader)
        }
    }

    private func appendPending(_ input: [[Float]]) {
        for c in 0..<2 { pending[c].append(contentsOf: input[c]) }
    }

    private func mono(_ range: Range<Int>) -> [Float] {
        zip(pending[0][range], pending[1][range]).map { ($0 + $1) * 0.5 }
    }

    private func hint(startingFramesAgo frames: Int) -> Int? {
        guard let seconds = positionHint?(), seconds.isFinite, seconds >= 0, seconds <= 86_400
        else { return nil }
        return max(0, Int((seconds * Double(ReplayIndex.rate)).rounded()) - frames)
    }

    private func select(_ candidates: [ReplayReader]) -> Route {
        let count = min(pending[0].count, Self.verificationLimit)
        guard count >= nextProbe else { return .collecting }
        let query = mono(0..<count)
        let position = hint(startingFramesAgo: pending[0].count)
        let matches = candidates.compactMap { candidate in
            candidate.locate(query, playhead: position).map { (candidate, $0.frame, $0.gain) }
        }
        if matches.count == 1, let (reader, frame, gain) = matches.first {
            return render(reader, from: frame, gain: gain, verified: count)
        }
        #if PRISM_REPLAY_AUDIT
        // Each locate replaces the reader's result. Snapshot before trying the next stage.
        let finalProbe = count == Self.verificationLimit
        let full = finalProbe ? candidates.map(\.locateOutcome).joined(separator: ",") : ""
        var suffixAudit = "suffix=skipped"
        #endif
        if matches.isEmpty {
            // A clean suffix can identify an independently aligned opening.
            // Preserve unrecorded preroll and prove the entire covered interval.
            let silent = (0..<count).prefix { pending[0][$0] == 0 && pending[1][$0] == 0 }.count
            let offset = count - Self.windowSize
            if offset > 0 {
                let suffix = Array(query[offset...])
                let anchors = candidates.compactMap { candidate in
                    candidate.locate(suffix, playhead: position.map { $0 + offset }).map { (candidate, $0.frame - offset) }
                }
                #if PRISM_REPLAY_AUDIT
                if finalProbe {
                    let outcomes = candidates.map(\.locateOutcome).joined(separator: ",")
                    suffixAudit = "suffix=\(outcomes) anchors=\(anchors.count)"
                }
                #endif
                if anchors.count == 1, let (reader, lag) = anchors.first {
                    let padding = max(0, -lag, silent)
                    let frame = lag + padding
                    if padding <= Self.maximumPreroll, count - padding >= Self.windowSize,
                       let proof = reader.locate(Array(query[padding...]), at: frame),
                       reader.verifiesOnset(query[padding...], at: frame),
                       // Do not treat a stereo cancellation as digital preroll.
                       (padding == silent || query.prefix(padding).contains { abs($0) > 0.000001 } ||
                        pending.allSatisfy { $0.prefix(padding).allSatisfy { abs($0) <= 0.000001 } }) {
                        return render(reader, from: frame, gain: proof.gain, padding: padding, verified: count - padding)
                    }
                    #if PRISM_REPLAY_AUDIT
                    if finalProbe {
                        suffixAudit += " lag=\(lag) padding=\(padding) silent=\(silent)"
                        if padding > Self.maximumPreroll {
                            suffixAudit += " rejected=maximumPreroll"
                        } else if count - padding < Self.windowSize {
                            suffixAudit += " rejected=shortOverlap"
                        } else {
                            suffixAudit += " proof=\(reader.locateOutcome) onset=\(reader.onsetOutcome)"
                            if reader.onsetOutcome == "matched" { suffixAudit += " rejected=stereoCancellation" }
                        }
                    }
                    #endif
                }
            }
        }
        if count == Self.verificationLimit {
            #if PRISM_REPLAY_AUDIT
            audit("verification failed: matches=\(matches.count) of \(candidates.count) candidate(s), full=\(full) \(suffixAudit)")
            #endif
            if case .jump = acquisition {
                acquisition = .retry
                nextProbe = Self.windowSize
                // Keep checking with fresh audio only. The worker separates this
                // prefix once and drains it before publishing any cached block.
                let prefix = pending.map { Array($0.prefix(count)) }
                pending = pending.map { Array($0.dropFirst(count)) }
                recordSync(retry: true)
                #if PRISM_REPLAY_AUDIT
                audit("checking: processing first 500 ms live, retrying after Music jump")
                #endif
                return .live(prefix)
            }
            if case .retry = acquisition {
                // One second has already been checked. Spend at most two more
                // seconds looking for a position while live processing proceeds.
                report("Live", reason: "Checking for a saved version while processing live.")
                return probeLive(candidates, remaining: 4, startingAt: count)
            }
            recordSync(failure: true)
            return fallback(reason: "Saved audio could not be verified")
        }
        nextProbe = min(Self.verificationLimit, count + 1_764)
        return .collecting
    }

    /// Search each fresh half-second once. A match only predicts where to
    /// check the next block. The matched window itself stays entirely live.
    private func probeLive(_ candidates: [ReplayReader], remaining: Int, startingAt start: Int = 0) -> Route {
        var left = remaining
        var offset = start
        let available = pending[0].count
        while offset < available {
            let end = min(available, offset + Self.verificationLimit - liveProbe.count)
            liveProbe.append(contentsOf: mono(offset..<end))
            offset = end
            guard liveProbe.count == Self.verificationLimit else { break }
            let position = hint(startingFramesAgo: available - end + liveProbe.count)
            let matches = candidates.compactMap { candidate in
                candidate.locate(liveProbe, playhead: position).map { (candidate, $0.frame) }
            }
            left -= 1
            recordSync(retry: true)
            #if PRISM_REPLAY_AUDIT
            let outcomes = candidates.map(\.locateOutcome).joined(separator: ",")
            audit("live probe: remaining=\(left) full=\(outcomes)")
            #endif
            if matches.count == 1, let (candidate, frame) = matches.first,
               !candidate.entry.isExpired(),
               frame + liveProbe.count + Self.windowSize <= candidate.entry.frames,
               candidate.verifiesOnset(liveProbe[...], at: frame) {
                acquisition = .confirming(candidate, frame: frame + liveProbe.count)
                #if PRISM_REPLAY_AUDIT
                audit("live probe matched, checking next block")
                #endif
                liveProbe = []
                let prefix = pending.map { Array($0.prefix(end)) }
                pending = pending.map { Array($0.dropFirst(end)) }
                return .live(prefix)
            }
            liveProbe.removeAll(keepingCapacity: left > 0)
            if left == 0 {
                recordSync(failure: true)
                return fallback(reason: "Saved audio could not be verified")
            }
        }
        acquisition = .probing(remaining: left)
        return .live(takeUnverifiedInput() ?? [[], []])
    }

    private func continueListening(_ reader: ReplayReader) -> Route {
        let remaining = reader.entry.frames - expected
        if remaining == 0 { return fallback(reason: "Saved version ended", countFallback: false) }
        let covered = min(remaining, pending[0].count)
        guard covered > 0 else { return .collecting }
        if recovering { return recover(reader, covered: covered) }

        var gain = reader.currentGain
        let end = expected + covered
        if needsPositionCheck {
            let size = min(Self.windowSize, remaining)
            guard covered >= size else { return .collecting }
            guard let proof = reader.locate(mono(0..<size), at: expected) else {
                return startRecovery(reader, covered: covered, discrepancyEnd: size)
            }
            gain = proof.gain
            needsPositionCheck = false
            nextPeriodicCheck = expected + size + Self.checkInterval
        }

        while nextPeriodicCheck <= end {
            let rangeEnd = nextPeriodicCheck - expected
            let rangeStart = rangeEnd - Self.windowSize
            let prior = rangeStart < 0 ? Array(checkContext.suffix(-rangeStart)) : []
            let query = prior + mono(max(0, rangeStart)..<rangeEnd)
            guard let proof = reader.locate(query, at: nextPeriodicCheck - query.count) else {
                return startRecovery(reader, covered: covered, discrepancyEnd: rangeEnd)
            }
            gain = proof.gain
            nextPeriodicCheck += Self.checkInterval
        }
        return render(reader, from: expected, gain: gain)
    }

    private func startRecovery(_ reader: ReplayReader, covered: Int, discrepancyEnd: Int) -> Route {
        if reader.hasSpectralMismatch {
            recordSync(failure: true)
            return fallback(reason: "Playback EQ or recording differs from the saved version")
        }
        if !usedRecovery, discrepancyEnd <= Self.verificationLimit {
            recovering = true
            usedRecovery = true
            #if PRISM_REPLAY_AUDIT
            audit("recovering: sync discrepancy, one resynchronization attempt")
            #endif
            recordSync(retry: true)
            return recover(reader, covered: covered)
        }
        recordSync(failure: true)
        return fallback(reason: "Saved audio is out of sync")
    }

    private func recover(_ reader: ReplayReader, covered: Int) -> Route {
        let size = min(Self.verificationLimit, reader.entry.frames - expected)
        guard covered >= size else { return .collecting }
        let query = mono(0..<size)
        let position = hint(startingFramesAgo: pending[0].count)
        let expectedMatch = reader.locate(query, at: expected)
        let located = reader.hasSpectralMismatch ? nil : expectedMatch ?? reader.locate(query, playhead: position)
        guard let proof = located, reader.verifiesOnset(query[...], at: proof.frame) else {
            recordSync(failure: true)
            return fallback(reason: "Saved audio could not be resynchronized")
        }
        reader.resetGain()
        recovering = false
        needsPositionCheck = false
        #if PRISM_REPLAY_AUDIT
        audit("cached: resynchronized")
        #endif
        return render(reader, from: proof.frame, gain: proof.gain, verified: size)
    }

    private func render(_ reader: ReplayReader, from frame: Int, gain: Float,
                        padding: Int = 0, verified: Int? = nil) -> Route {
        let count = min(reader.entry.frames - frame, pending[0].count - padding)
        guard count > 0 else { return fallback(reason: "Saved version ended", countFallback: false) }
        if let verified {
            nextPeriodicCheck = frame + verified + Self.checkInterval
            while nextPeriodicCheck <= frame + count {
                let end = padding + nextPeriodicCheck - frame
                let query = mono((end - Self.windowSize)..<end)
                guard reader.locate(query, at: nextPeriodicCheck - query.count) != nil else {
                    recordSync(failure: true)
                    return fallback(reason: "Saved audio is out of sync")
                }
                nextPeriodicCheck += Self.checkInterval
            }
        }
        let decoded: [[Float]]
        do {
            let dry = pending.map { Array($0[padding..<(padding + count)]) }
            decoded = try reader.render(dry, frame: frame, gain: gain)
        } catch {
            quarantine(reader.entry.id)
            return fallback(reason: "Saved audio is unreadable")
        }
        guard listening?() != false else { return fallback(reason: "Playback access ended") }
        let acquiring = self.reader == nil
        state = .cached(reader)
        if acquiring {
            let id = reader.entry.id, store = store
            store.queue.async { try? store.open().1.touch(id) }
            report("Cached", hit: true)
            #if PRISM_REPLAY_AUDIT
            audit(padding > 0 ? "cached: verified after digital preroll" : "cached: verified")
            #endif
        }
        if listening != nil {
            if verified != nil { checkContext.removeAll(keepingCapacity: true) }
            let end = padding + count
            let recent = mono(max(padding, end - Self.windowSize)..<end)
            checkContext = Array(checkContext.suffix(Self.windowSize - recent.count)) + recent
        }
        expected = frame + count
        processed += count
        if processed >= ReplayIndex.rate || expected == reader.entry.frames {
            let fraction = Double(processed) / Double(reader.entry.frames)
            report("Cached", saved: fraction * (reader.entry.processingSeconds ?? 0))
            processed = 0
        }
        defer { pending = pending.map { Array($0.dropFirst(padding + count)) } }
        if padding == 0 { return .cached(decoded) }
        let silence = [Float](repeating: 0, count: padding)
        let stems = decoded.prefix(channels).map { silence + $0 }
        let original = (0..<2).map { Array(pending[$0].prefix(padding)) + decoded[channels + $0] }
        return .cached(stems + original)
    }

    private func fallback(_ input: [[Float]]? = nil, reason: String? = nil, countFallback: Bool = true) -> Route {
        if let input { appendPending(input) }
        if reader != nil && countFallback { recordSync(fallback: true) }
        let wasChecking: Bool
        if case .checking = state { wasChecking = true } else { wasChecking = false }
        #if PRISM_REPLAY_AUDIT
        audit("live from \(stateLabel): \(reason ?? "local decoder position unavailable")")
        #endif
        invalidateCapture()
        state = .live
        acquisition = .ordinary
        liveProbe = []
        checkContext.removeAll(keepingCapacity: false)
        report("Live", hit: wasChecking ? false : nil, reason: reason)
        return .live(takeUnverifiedInput() ?? [[], []])
    }

    /// Pass pending but unrendered audio to the worker on a source change.
    func takeUnverifiedInput() -> [[Float]]? {
        guard !pending[0].isEmpty else { return nil }
        defer { pending = [[], []] }
        return pending
    }

    func invalidateCapture(captureOutcome: ServiceCaptureOutcome = .invalidated) {
        openingAudio = nil
        openingCost = 0
        guard let writer else { return }
        #if PRISM_REPLAY_AUDIT
        audit("live: capture interrupted (\(captureOutcome.rawValue))")
        #endif
        writer.cancel(outcome: captureOutcome)
        state = .live
        report("Live", reason: "Capture interrupted")
    }

    func capture(_ block: [[Float]], elapsed: Double) {
        guard let writer, captured < intent.frames else { return }
        guard block.count == channels + 2, let size = block.first?.count,
              block.allSatisfy({ $0.count == size }) else {
            invalidateCapture(captureOutcome: .malformedAudio)
            return
        }
        if let listening {
            // A terminal event may arrive while the last model block is running.
            guard let pass = intent.pass, pass.valid, draining || pass.ended || listening()
            else { invalidateCapture(); return }
            if provisionalOpening {
                // Keep at most two seconds of preceding lookahead plus four
                // seconds of opening audio. Never trim an unverified song.
                let discard = min(size, max(0, skipPrevious - 2 * ReplayIndex.rate))
                skipPrevious -= discard
                guard openingAudio![0].count + size - discard <= 6 * ReplayIndex.rate else {
                    rejectProvisionalOpening()
                    return
                }
                for c in block.indices { openingAudio![c].append(contentsOf: block[c].dropFirst(discard)) }
                openingCost += elapsed
                return
            }
            let start = min(size, skipPrevious)
            skipPrevious -= start
            let n = min(size - start, observed - captured, intent.frames - captured)
            guard n > 0 else { return }
            let span = block.map { Array($0[start..<(start + n)]) }
            writer.append(span, elapsed: elapsed, checkedDeviceInput: checkedDeviceInput)
            captured += n
            return
        }
        let count = min(size, intent.frames - captured)
        writer.append(block.map { Array($0.prefix(count)) }, elapsed: elapsed)
        captured += count
    }

    // A GPU step may straddle the notice. The final samples are already
    // in the device ring, but have not yet reached accept(). Count only the
    // validated prefix of the next conversion that agrees with the clock.
    // No output is synthesized: finishListening still requires every stem.
    var needsBufferedTail: Bool {
        writer != nil && !provisionalOpening && observed < intent.frames &&
        intent.source == "com.apple.Music" && intent.pass?.confirmedEnd != nil
    }

    func accountBufferedTail(frames: Int, check: InputCheck, through stamp: Double) {
        guard needsBufferedTail, case .clean = check, let end = intent.pass?.confirmedEnd else { return }
        let missing = intent.frames - observed
        guard missing > 0, missing <= frames, stamp >= end,
              abs(Double(frames - missing) / Double(ReplayIndex.rate) - (stamp - end)) <= 0.15
        else { return }
        observed += missing
    }

    /// Freeze the input boundary before the previous song's final output
    /// leaves the separator. Never credit padding or the following song.
    func sealForDrain() -> Bool {
        #if PRISM_REPLAY_AUDIT
        if writer != nil, let pass = intent.pass {
            let ended = pass.ended
            let pending = provisionalOpening
            Logger(subsystem: "com.mattfalconer.Prism", category: "audit").notice("seal pass=\(pass.announcement) ended=\(ended) provisional=\(pending) expected=\(self.intent.frames) observed=\(self.observed) captured=\(self.captured) skip=\(self.skipPrevious)")
        }
        #endif
        guard listening != nil, writer != nil, !provisionalOpening, let pass = intent.pass, pass.ended,
              observed >= intent.frames, observed - intent.frames <= pass.maximumExcess else {
            invalidateCapture(captureOutcome: .incomplete)
            return false
        }
        draining = true
        return true
    }

    func finishListening(_ report: @escaping @Sendable (Bool) -> Void = { _ in }) {
        guard sealForDrain(), hasCompleteOutput, skipPrevious == 0, let writer else {
            invalidateCapture(captureOutcome: .incomplete)
            report(false)
            return
        }
        #if PRISM_REPLAY_AUDIT
        audit("caching: complete listen, committing")
        #endif
        state = .live
        writer.completeService(report)
    }

    /// A duration estimate alone is insufficient evidence of a clean ending.
    func finish(verifiedEnd: Bool, report: @escaping @Sendable (Bool) -> Void) {
        guard verifiedEnd, continuousSource, sourceFrames == intent.frames else {
            invalidateCapture()
            report(false)
            return
        }
        guard hasCompleteOutput, let writer else {
            invalidateCapture()
            report(false)
            return
        }
        #if PRISM_REPLAY_AUDIT
        audit("caching: complete decode, committing")
        #endif
        state = .live
        writer.complete(report)
    }
}
