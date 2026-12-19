#if PRISM_REPLAY
import Foundation
import CryptoKit
import StemSeparation

/// A local import has a decoder clock. Cache pre-crossfade model output so the
/// normal streaming separator can blend a resumed window with a newly computed
/// neighbour. The whole-file digest also covers context outside the window.
nonisolated final class ReplayResume: StreamingChunkModel, @unchecked Sendable {
    private let base: any StreamingChunkModel
    private let plan: StreamingPlan
    private let frames: Int
    private let partial: LocalSegments?
    // StreamingSeparator serializes all calls on its import worker.
    private var cursor = 0
    private(set) var reused = 0
    var stemNames: [String] { base.stemNames }
    var failures: Int { base.failures }
    var lastTiming: ChunkSeparator.Timing { base.lastTiming }
    var cumulativeGPUSeconds: Double { base.cumulativeGPUSeconds }
    func releaseCache() { base.releaseCache() }

    init(_ model: any StreamingChunkModel, plan: StreamingPlan, intent: ReplayIntent,
         weights: String, store: ReplayStore) {
        base = model
        self.plan = plan
        frames = intent.frames
        partial = try? LocalSegments(store: store, intent: intent, weights: weights,
                                     channels: model.stemNames.count * 2, plan: plan)
    }

    func separate(left: UnsafePointer<Float>, right: UnsafePointer<Float>, count: Int,
                  output: Range<Int>?) -> [Float] {
        guard let output else { return base.separate(left: left, right: right, count: count, output: nil) }
        let start = cursor
        cursor += output.count - plan.crossfade
        // The final padded window must always be regenerated.
        guard let partial, start + output.count <= frames, !Task.isCancelled else {
            return base.separate(left: left, right: right, count: count, output: output)
        }
        let dry = [left, right].map { Array(UnsafeBufferPointer(start: $0 + output.lowerBound, count: output.count)) }
        let channels = stemNames.count * 2
        if let prior = try? partial.read(start: start, dry: dry), prior.count == channels,
           prior.allSatisfy({ $0.count == output.count && $0.allSatisfy(\.isFinite) }) {
            reused += 1
            return prior.flatMap { $0 }
        }
        let results = base.separate(left: left, right: right, count: count, output: output)
        if failures == 0, results.count == channels * output.count, !Task.isCancelled {
            let stems = (0..<channels).map { i in Array(results[(i * output.count)..<((i + 1) * output.count)]) }
            try? partial.record(start: start, dry: dry, stems: stems)
        }
        return results
    }

    func complete() { partial?.discard() }
}

/// One bounded resume journal per store. Mutations share the catalog queue
/// so a queued import cannot repopulate a cleared journal.
private nonisolated final class LocalSegments {
    private let store: ReplayStore
    private let segments: ReplaySegmentStore
    private let identity: ReplaySegmentKey
    private let pass = UUID()
    private let allowance: Int64
    private let windowFade: Int

    init(store: ReplayStore, intent: ReplayIntent, weights: String, channels: Int, plan: StreamingPlan) throws {
        guard intent.source == "local" else { throw ReplayError.invalid }
        self.store = store
        windowFade = plan.crossfade
        identity = ReplaySegmentKey(source: "local", trackID: intent.trackID, model: intent.model,
            weights: weights, quality: "\(intent.quality)/\(plan.context)/\(plan.step)/\(plan.lookahead)/\(plan.crossfade)",
            stemChannels: channels)
        let owner = pass, quality = identity.quality
        (segments, allowance) = try store.queue.sync {
            guard !Task.isCancelled else { throw CancellationError() }
            let (vault, catalog) = try store.open()
            let free = intent.limit - catalog.entries.reduce(Int64(0)) { $0 + $1.bytes }
            // Reserve space for the complete writer before retaining partial output.
            let budget = min(intent.limit / 4, free - Int64(intent.frames) * Int64(channels * 4 + 1))
            guard budget > 0 else { throw ReplayError.capacity }
            let secret = vault.localResumeKey()
            let label = [intent.trackID, intent.model, weights, quality, String(channels), String(intent.limit)].joined(separator: "/")
            let name = "v2-" + intent.model + "-" + HMAC<SHA256>.authenticationCode(for: Data(label.utf8), using: secret)
                .map { String(format: "%02x", $0) }.joined()
            guard intent.trackID.count == 64, intent.trackID.allSatisfy(\.isHexDigit) else { throw ReplayError.invalid }
            if !FileManager.default.fileExists(atPath: store.resumeRoot.appending(path: name).path) {
                try store.clearResume()
            }
            let journal = try ReplaySegmentStore(root: store.resumeRoot, key: secret,
                                                 subdirectory: name, maxProvisionalCandidatesPerRange: 1)
            store.resumeOwner = owner
            return (journal, budget)
        }
    }

    // Neighbouring model windows overlap but contain different predictions
    // for the fade. Never use a previous window's tail as the next one's head.
    private func key(_ start: Int) -> ReplaySegmentKey {
        var key = identity
        key.quality += "/window-\(start)"
        return key
    }

    func read(start: Int, dry: [[Float]]) throws -> [[Float]]? {
        try store.queue.sync {
            guard store.resumeOwner == pass else { return nil }
            let result = try segments.serveVerified(for: key(start), listenID: pass, sourceOffset: start,
                                                    dry: dry, applyGain: false, allowPromotion: true)
            guard case .served(let stems, _, _, _) = result else { return nil }
            return stems
        }
    }

    func record(start: Int, dry: [[Float]], stems: [[Float]]) throws {
        try store.queue.sync {
            guard store.resumeOwner == pass else { return }
            let bytes = Int64(stems.count * dry[0].count * 4 + 131_072)
            // Charge skipped and reused windows too, even after repeated cancellation.
            let ordinal = Int64(start / max(1, dry[0].count - windowFade))
            guard ordinal < allowance / bytes,
                  let free = try store.root.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity,
                  free > bytes + 512_000_000 else { return }
            _ = try segments.recordProvisional(for: key(start), listenID: pass, sourceOffset: start, stems: stems, dry: dry)
        }
    }

    func discard() {
        store.queue.sync { if store.resumeOwner == pass { try? store.clearResume() } }
    }
}
#endif
