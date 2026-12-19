import Foundation

/// One worker owns this state. A metadata notification may request a lookup,
/// but only a source with verified boundaries can authorize a new recording.
nonisolated final class ReplayPipeline {
    enum Route {
        case collecting
        case live([[Float]])
        case cached([[Float]])
    }

    let intent: ReplayIntent
    let store: ReplayStore
    #if PRISM_SERVICE_REPLAY
    private var serviceWork: ReplayServiceWork?
    private var transition: ReplayReader?
    #endif
    private let weights: String
    private let channels: Int
    private var verifiedStart: Bool
    private var relocking = false
    private var splice: (id: UUID, skip: Int)?
    private var candidates: [ReplayReader] = []
    private var reader: ReplayReader?
    private var pending: [[Float]] = [[], []]
    private var nextStartupProbe = 6_174 // 120 ms of signal after 20 ms of possible preroll
    private var overflowOnFailure: [[Float]]?
    private var expected = 0
    private var tailContext = [Float]()
    private var writer: ReplayCapture?
    private var captured = 0
    private let listening: (@Sendable () -> Bool)?
    private var skipPrevious: Int
    private var observed = 0
    private var sourceFrames = 0
    private var continuousSource = true
    private var live = false
    private var processed = 0
    private var replacement: UUID?
    // Signal recovery to the audio callback even while retaining the reader
    // for a bounded retry. A second window may outlast the output buffer.
    private var retryingVerification = false
    var isCached: Bool { reader != nil && !retryingVerification }
    var isCapturing: Bool { writer != nil }
    private var upgrade: ReplayUpgrade?
    var wantsUpgrade: Bool { upgrade != nil }

    init(intent: ReplayIntent, store: ReplayStore = .shared, weights: String,
         channels: Int, verifiedStart: Bool, previousFrames: Int = 0, transitionFrom: String? = nil,
         listening: (@Sendable () -> Bool)? = nil) throws {
        self.listening = listening
        self.skipPrevious = previousFrames
        let service = intent.source == "com.apple.Music" || intent.source == "com.spotify.client"
        guard service == (listening != nil), previousFrames >= 0,
              !service || (!verifiedStart && listening?() == true) else { throw ReplayError.invalid }
        #if PRISM_LOCAL_ENCLAVE && PRISM_REPLAY
        #if PRISM_SERVICE_REPLAY
        guard store !== ReplayStore.shared || intent.source == "local" || service else { throw ReplayError.invalid }
        #else
        guard store !== ReplayStore.shared || intent.source == "local" else { throw ReplayError.invalid }
        #endif
        #endif
        self.intent = intent
        self.store = store
        self.weights = weights
        self.channels = channels
        self.verifiedStart = verifiedStart
        guard intent.action != .bypass else { live = true; return }
        let (vault, entries): (ReplayVault, [ReplayEntry]) = try store.queue.sync {
            let (vault, catalog) = try store.open()
            if service { try catalog.expireServices() }
            guard !catalog.excluded(source: intent.source, trackID: intent.trackID)
            else { throw ReplayError.invalid }
            let matching = catalog.entries.filter {
                $0.source == intent.source && $0.trackID == intent.trackID && $0.model == intent.model
            }
            for old in matching where old.weights != weights { try catalog.invalidate(old.id) }
            return (vault, matching.filter { $0.weights == weights })
        }
        for entry in entries {
            do { candidates.append(try ReplayReader(entry: entry, vault: vault, channels: channels)) }
            catch { quarantine(entry.id) }
        }
        #if PRISM_SERVICE_REPLAY
        if let listening, intent.action == .normal {
            if let transitionFrom, transitionFrom != intent.model, !candidates.isEmpty {
                transition = try? ReplayServiceWork.previousReader(store, intent, from: transitionFrom)
            }
            serviceWork = ReplayServiceWork(store, intent, entries: entries, listening: listening)
        }
        #endif
        if service && (previousFrames > 0 || intent.action == .rebuild) {
            live = true
            if intent.action == .rebuild { replacement = entries.first?.id }
            if entries.isEmpty || replacement != nil { beginCapture() }
            report(writer == nil ? "Live" : "Caching", hit: false)
        } else if candidates.isEmpty {
            live = true
            if verifiedStart || service { beginCapture() }
            report(writer == nil ? "Live" : "Caching", hit: false)
        } else { report("Syncing") }
    }

    deinit {
        writer?.cancel()
        #if PRISM_SERVICE_REPLAY
        serviceWork?.cancel()
        #endif
    }

    private func quarantine(_ id: UUID) {
        let store = store
        store.queue.async { try? store.open().1.remove(id) }
    }

    private func report(_ status: String, hit: Bool? = nil, saved: Double = 0) {
        guard store === ReplayStore.shared else { return }
        let id = reader?.entry.id
        Task { @MainActor [intent] in
            ReplayControl.shared.report(status, for: intent, id: id, hit: hit, saved: saved)
        }
    }

    private func beginCapture() {
        guard (continuousSource && verifiedStart) || listening?() == true else { return }
        let entry = ReplayEntry(id: UUID(), source: intent.source, trackID: intent.trackID,
                                title: intent.title, artist: intent.artist, model: intent.model,
                                weights: weights, quality: intent.quality, frames: intent.frames)
        writer = ReplayCapture(store: store, entry: entry, replacing: replacement, limit: intent.limit)
    }

    /// Feed consecutive model-rate tap samples, never previously separated audio.
    /// Only a decoder-owned span can attest to continuity. An estimated playhead,
    /// missing timestamp, overlap or gap cannot authorize persistent capture.
    func accept(_ input: [[Float]], sourceFrame: Int? = nil) -> Route {
        if let listening {
            guard listening() else {
                invalidateCapture()
                let tail = takeUnverifiedInput() ?? [[], []]
                reader = nil
                live = true
                return .live([tail[0] + input[0], tail[1] + input[1]])
            }
            observed += input[0].count
            if let reader, reader.entry.isExpired() {
                pending[0] += input[0]
                pending[1] += input[1]
                return fallback()
            }
        } else if continuousSource {
            if sourceFrame == sourceFrames, input.count == 2,
               input[0].count == input[1].count, input[0].count <= intent.frames - sourceFrames {
                sourceFrames += input[0].count
            } else {
                continuousSource = false
                invalidateCapture()
            }
        }
        if live { return .live(input) }
        pending[0].append(contentsOf: input[0])
        pending[1].append(contentsOf: input[1])
        let remaining = reader.map { $0.entry.frames - expected } ?? Int.max
        // The engine normally pads a silent tail to flush live lookahead. A
        // complete replay has no lookahead to drain. Never send padding to MLX.
        if pending[0].count > remaining,
           pending.allSatisfy({ $0[remaining...].allSatisfy { $0 == 0 } }) {
            for channel in pending.indices { pending[channel].removeSubrange(remaining...) }
            if remaining == 0 { return .collecting }
        }
        // A real callback commonly straddles the end of a partial capture.
        // Verify its covered prefix and preserve the remainder for live inference.
        if listening != nil && remaining == 0 { return fallback() }
        let overflow = listening != nil && remaining > 0 && pending[0].count > remaining
            ? pending.map { Array($0.dropFirst(remaining)) } : [[], []]
        if !overflow[0].isEmpty {
            pending = pending.map { Array($0.prefix(remaining)) }
            overflowOnFailure = overflow
        }
        var count = pending[0].count
        guard count >= (reader == nil ? 4_410 : 2_646) || count >= remaining else { return .collecting }
        // Coalesce short tails only within 80 ms. A pair of 60 ms windows
        // can exceed the entire initial playback buffer on a fast device.
        if reader != nil && count < remaining && remaining <= 3_528 { return .collecting }
        var query = zip(pending[0], pending[1]).map { ($0 + $1) * 0.5 }
        var skip = 0
        var padding = 0
        let position: (frame: Int, gain: Float)
        // For a short final block, verify overlapping input but never render
        // the prefix twice. A new search always uses only unplayed samples.
        let prefix = count == remaining ? tailContext : []
        if let reader, let verified = reader.locate(prefix.isEmpty ? query : prefix + query,
                                                    at: expected - prefix.count) {
            retryingVerification = false
            splice = nil
            position = (expected, verified.gain)
        } else {
            if overflowOnFailure != nil { return fallback() }
            if let reader, splice == nil, count <= 4_410 { splice = (reader.entry.id, count + 441) }
            // A short service window may contain only one usable spectrum.
            // Retry the entire unplayed interval at the same position before
            // treating a transient rejection as a seek. Never play on a hint.
            if listening != nil, reader != nil, count < min(5_292, remaining) {
                retryingVerification = true
                return .collecting
            }
            if reader != nil {
                // A discontinuity ends capture eligibility. Keep the input and
                // search every master again without trusting the previous frame.
                invalidateCapture()
                // The failed window may straddle a seek. Keep it intact for
                // live fallback until a fresh suffix proves a position jump.
                reader = nil
                verifiedStart = false
                relocking = true
                report("Syncing")
            }
            var matches = candidates.compactMap { candidate in
                candidate.locate(query, at: verifiedStart ? 0 : nil).map { (candidate, $0) }
            }
            // A service tap can open before the first decoded frame. Search
            // the audible suffix independently and restore the exact stereo
            // silence at output. Never trim a mono cancellation or a fade.
            if matches.isEmpty, listening != nil, !relocking {
                let zeros = pending[0].indices.prefix { pending[0][$0] == 0 && pending[1][$0] == 0 }.count
                if zeros > 0, count - zeros >= 5_292 {
                    let suffix = Array(query.dropFirst(zeros))
                    matches = candidates.compactMap { candidate in
                        candidate.locate(suffix).map { (candidate, $0) }
                    }
                    if matches.count == 1 {
                        padding = zeros
                        skip = zeros
                        query = suffix
                        count = suffix.count
                    }
                }
            }
            // An independently sought stream can begin just before the stored
            // interval. Growing the query at the same origin can never establish
            // a negative lag. Locate a sliding suffix, then prove the entire
            // overlap at its inferred offset. A suffix alone never authorizes
            // trimming a mismatch from inside a cached interval.
            if matches.isEmpty, listening != nil, !relocking,
               count >= nextStartupProbe, count <= ReplayIndex.rate {
                nextStartupProbe = count + 1_764
                let offset = count - 5_292
                let suffix = Array(query[offset...])
                let anchors = candidates.compactMap { candidate in
                    candidate.locate(suffix).map { (candidate, $0.frame - offset) }
                }
                if anchors.count == 1 {
                    let (candidate, lag) = anchors[0]
                    let preroll = max(0, -lag)
                    let frame = max(0, lag)
                    if preroll <= 4_410, count - preroll >= 5_292,
                       let proof = candidate.locate(Array(query[preroll...]), at: frame),
                       candidate.verifiesOnset(query[preroll...], at: frame) {
                        #if PRISM_PLAYER_PROBE
                        print("SyncDiag startup anchor", lag, "preroll", preroll, "count", count)
                        #endif
                        matches = [(candidate, proof)]
                        padding = preroll
                        skip = preroll
                        query.removeFirst(preroll)
                        count -= preroll
                    }
                }
            }
            if matches.isEmpty, let splice, count >= splice.skip + 5_292 {
                let suffix = Array(query.dropFirst(splice.skip))
                let fresh = candidates.compactMap { candidate in
                    candidate.locate(suffix).map { (candidate, $0) }
                }
                if fresh.count == 1, fresh[0].0.entry.id == splice.id,
                   abs(fresh[0].1.frame - expected - splice.skip) > 4_410 {
                    matches = fresh
                    skip = splice.skip
                    query = suffix
                    count = suffix.count
                }
            }
            guard matches.count == 1 else {
                if count < ReplayIndex.rate / 2 { return .collecting }
                // Only an independently verified new pass may introduce another master.
                if matches.isEmpty && verifiedStart { beginCapture() }
                return fallback(keepCapture: writer != nil)
            }
            let (selected, result) = matches[0]
            position = result
            retryingVerification = false
            reader = selected
            splice = nil
            if relocking { selected.resetGain() }
            if verifiedStart && position.frame == 0 {
                replacement = selected.entry.id
                if intent.action == .rebuild {
                    beginCapture()
                    return fallback(keepCapture: true)
                }
                let ladder = ["Responsive", "Balanced", "Studio"]
                if let from = ladder.firstIndex(of: selected.entry.quality),
                   let to = ladder.firstIndex(of: intent.quality), to > from,
                   ReplayUpgrade.permitted(intent) {
                    beginCapture()
                    if let writer { upgrade = ReplayUpgrade(intent: intent, writer: writer) }
                }
            }
            let id = selected.entry.id, store = store
            store.queue.async { try? store.open().1.touch(id) }
            report("Cached", hit: relocking ? nil : true)
        }
        guard let reader else { return fallback() }
        do {
            if listening != nil && reader.entry.isExpired() { return fallback() }
            let verified = skip == 0 ? pending : pending.map { Array($0.dropFirst(skip)) }
            let decoded = try reader.render(verified, frame: position.frame, gain: position.gain)
            #if PRISM_SERVICE_REPLAY
            let block = ReplayServiceWork.crossfade(from: transition, into: decoded, dry: verified)
            transition = nil
            serviceWork?.submit(verified, entry: reader.entry, frame: position.frame)
            #else
            let block = decoded
            #endif
            if listening?() == false { return fallback() }
            upgrade?.submit(verified)
            expected = position.frame + count
            let left = reader.entry.frames - expected
            tailContext = left > 0 && left < 2_646 ? Array(query.suffix(2_646 - left)) : []
            overflowOnFailure = nil
            // Uncovered preroll has no trustworthy stems. Preserve timing
            // and the live Original channels without duplicating the dry
            // mix into any isolated channel.
            let originalPrefix = padding > 0 ? pending.map { Array($0.prefix(padding)) } : []
            pending = overflow
            if listening != nil && expected == reader.entry.frames {
                #if PRISM_SERVICE_REPLAY
                serviceWork = nil
                #endif
            }
            processed += count
            if processed >= ReplayIndex.rate || expected == reader.entry.frames {
                let fraction = Double(processed) / Double(reader.entry.frames)
                let saved = wantsUpgrade ? 0 : fraction * (reader.entry.processingSeconds ?? 0)
                report(wantsUpgrade ? "Upgrading" : "Cached", saved: saved)
                processed = 0
            }
            if padding > 0 {
                let silence = [Float](repeating: 0, count: padding)
                var padded = block.map { silence + $0 }
                for channel in 0..<2 {
                    padded[channels + channel].replaceSubrange(0..<padding, with: originalPrefix[channel])
                }
                return .cached(padded)
            }
            return .cached(block)
        } catch {
            #if PRISM_PLAYER_PROBE
            print("SyncDiag decode", error)
            #endif
            quarantine(reader.entry.id)
            return fallback()
        }
    }

    private func fallback(keepCapture: Bool = false) -> Route {
        if let overflowOnFailure {
            for i in 0..<2 { pending[i] += overflowOnFailure[i] }
            self.overflowOnFailure = nil
        }
        #if PRISM_PLAYER_PROBE
        print("SyncDiag fallback", expected, pending[0].count, candidates.count, relocking)
        #endif
        let wasLocked = reader != nil || relocking
        reader = nil
        candidates.removeAll()
        live = true
        if !keepCapture { invalidateCapture() }
        report(keepCapture ? "Caching" : "Live", hit: wasLocked ? nil : false)
        defer { pending = [[], []] }
        return .live(pending)
    }

    /// Source or policy changes can arrive halfway through verification.
    /// Preserve that audio for live separation unless the engine explicitly flushed.
    func takeUnverifiedInput() -> [[Float]]? {
        guard !pending[0].isEmpty else { return nil }
        defer { pending = [[], []] }
        return pending
    }

    func invalidateCapture() {
        writer?.cancel()
        writer = nil
        #if PRISM_SERVICE_REPLAY
        serviceWork?.cancel()
        serviceWork = nil
        #endif
        upgrade?.cancel()
        upgrade = nil
    }

    func capture(_ block: [[Float]], elapsed: Double) {
        guard let writer, block.count == channels + 2, captured < intent.frames else { return }
        if let listening {
            // A pause can arrive during inference. Discard that late result and
            // let the worker finalize only the interval accepted before pause.
            guard listening() else { return }
            guard let size = block.first?.count else { invalidateCapture(); return }
            let start = min(size, skipPrevious)
            skipPrevious -= start
            let n = min(size - start, observed - captured, intent.frames - captured)
            guard n > 0 else { return }
            let span = block.map { Array($0[start..<(start + n)]) }
            writer.append(span, elapsed: elapsed)
            captured += n
            if captured == intent.frames { finishListening() }
            return
        }
        writer.append(block, elapsed: elapsed)
        captured += block[0].count
    }

    func finishListening(_ report: @escaping @Sendable (Bool) -> Void = { _ in }) {
        guard listening != nil, let writer else { report(false); return }
        self.writer = nil
        writer.completeInterval(captured, report: report)
    }

    /// A duration estimate alone is insufficient evidence of a clean ending.
    func finish(verifiedEnd: Bool, report: @escaping @Sendable (Bool) -> Void) {
        guard verifiedEnd, continuousSource, sourceFrames == intent.frames else {
            invalidateCapture()
            report(false)
            return
        }
        if let upgrade {
            self.upgrade = nil
            writer = nil
            upgrade.finish(report)
            return
        }
        guard captured >= intent.frames, let writer else {
            invalidateCapture()
            report(false)
            return
        }
        self.writer = nil
        writer.complete(report)
    }
}
