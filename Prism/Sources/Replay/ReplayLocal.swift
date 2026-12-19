#if PRISM_REPLAY
import AVFoundation
import Foundation
import StemSeparation
import Synchronization

/// Offline phase 1 local audio processor for Instant Replay.
///
/// Validates authorized, DRM-free local audio files, identifies them by content SHA-256,
/// returns any compatible cached stems without running inference, and otherwise captures
/// verified frame-aligned stems through `ReplayPipeline`.
nonisolated enum ReplayLocal {
    static let source = "local"

    private static let studioPlan = StreamingPlan.seconds(context: 9.3, step: 3, lookahead: 3)
    private static let minimumVolumeFreeBytes = 512_000_000
    private static let blockedExtensions: Set<String> = ["m4p", "aa", "aax"]
    private static let protectedFormatIDs: Set<AudioFormatID> = [0x6472_6D73, 0x6472_6D69]

    private nonisolated struct ModelSpec {
        let model: SeparationModel
        let weights: URL
        let quality: String
        let plan: StreamingPlan
        let channels: Int
    }

    private nonisolated final class CompletionFlag: Sendable {
        let value = Atomic(false)
    }

    /// Prepares cached stems for a local DRM-free audio file.
    ///
    /// Returns an existing compatible cache entry without loading the model or running
    /// inference. Otherwise decodes the file via `AudioDecoding`, runs separation with
    /// BS-RoFormer SW (Studio) or Inst HQ3, and commits verified frames through `ReplayPipeline`.
    static func prepare(
        url: URL,
        model: SeparationModel,
        store: ReplayStore = .shared,
        limit: Int64,
        resumed: @Sendable (Int) -> Void = { _ in },
        progress: @Sendable (Double) -> Void = { _ in }
    ) throws -> ReplayEntry {
        try Task.checkCancellation()
        guard limit > 0 else { throw ReplayError.capacity }

        let spec = try modelSpec(for: model)

        // Open storage early so Keychain or manifest errors surface before hashing weights or decoding.
        try store.queue.sync { _ = try store.open() }
        try Task.checkCancellation()

        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        try validateFile(at: url)
        try Task.checkCancellation()

        let digest = try weightsDigest(for: spec)
        try Task.checkCancellation()

        let trackID = try ModelLocation.sha256(of: url)
        try Task.checkCancellation()

        let audio = try AudioDecoding.read(url)
        try Task.checkCancellation()

        guard try ModelLocation.sha256(of: url) == trackID else { throw ReplayError.invalid }
        let frames = audio.left.count
        guard audio.right.count == frames else { throw ReplayError.invalid }
        guard frames >= ReplayIndex.rate else { throw ReplayError.incomplete }
        let dry = [audio.left, audio.right]

        let lookup = try lookupCache(
            trackID: trackID,
            frames: frames,
            dry: dry,
            spec: spec,
            digest: digest,
            store: store
        )
        if let hit = lookup.hit {
            progress(1)
            return hit
        }

        try Task.checkCancellation()
        try validateDryAudio(dry)
        try checkCapacity(store: store, limit: limit, replacing: lookup.replacingID)
        try Task.checkCancellation()

        progress(0)

        let rawTitle = url.deletingPathExtension().lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = rawTitle.isEmpty ? url.lastPathComponent : rawTitle
        var intent = ReplayIntent(
            source: Self.source,
            trackID: trackID,
            title: title,
            artist: "",
            frames: frames,
            model: spec.model.rawValue,
            quality: spec.quality,
            continuous: false,
            batteryUpgrades: false,
            idleMinutes: 0,
            limit: limit
        )
        if lookup.replacingID != nil {
            intent.action = .rebuild
        }

        let existingIDs: Set<UUID> = try store.queue.sync {
            try Set(store.open().1.entries.map(\.id))
        }

        let pipeline = try ReplayPipeline(
            intent: intent,
            store: store,
            weights: digest,
            channels: spec.channels,
            verifiedStart: true
        )
        var committed = false
        defer {
            if !committed {
                pipeline.invalidateCapture()
                store.queue.sync {}
            }
        }

        try Task.checkCancellation()
        let separator = try makeSeparator(for: spec)
        defer { separator.releaseCache() }
        guard separator.stemNames.count * 2 == spec.channels else { throw ReplayError.invalid }

        try Task.checkCancellation()
        let resume = ReplayResume(separator, plan: spec.plan, intent: intent, weights: digest, store: store)
        let streaming = StreamingSeparator(separator: resume, plan: spec.plan)

        var sent = 0
        var emitted = 0
        while emitted < frames {
            try Task.checkCancellation()
            if sent < frames {
                let end = min(frames, sent + spec.plan.step)
                let slice = [Array(dry[0][sent..<end]), Array(dry[1][sent..<end])]
                switch pipeline.accept(slice, sourceFrame: sent) {
                case .live(let block):
                    guard pipeline.isCapturing else { throw ReplayError.invalid }
                    streaming.append(left: block[0], right: block[1])
                case .collecting:
                    break
                case .cached:
                    throw ReplayError.invalid
                }
                sent = end
            } else {
                guard pipeline.takeUnverifiedInput() == nil, pipeline.isCapturing else {
                    throw ReplayError.invalid
                }
                if !streaming.canProcess {
                    let needed = max(1, streaming.requiredPending - streaming.pending)
                    let zeros = [Float](repeating: 0, count: needed)
                    streaming.append(left: zeros, right: zeros)
                }
            }

            while streaming.canProcess && emitted < frames {
                try Task.checkCancellation()
                let started = ContinuousClock.now
                let block = streaming.process()
                let delta = ContinuousClock.now - started
                let elapsed = Double(delta.components.seconds) + Double(delta.components.attoseconds) * 1e-18
                try Task.checkCancellation()
                guard separator.failures == 0 else { throw ReplayError.invalid }
                guard block.count == spec.channels + 2,
                      let count = block.first?.count, count > 0,
                      block.allSatisfy({ $0.count == count && $0.allSatisfy(\.isFinite) }) else {
                    throw ReplayError.invalid
                }
                let n = min(count, frames - emitted)
                pipeline.capture(block, elapsed: elapsed)
                store.queue.sync {}
                emitted += n
                let fraction = min(0.99, max(0, Double(emitted) / Double(frames)))
                progress(fraction)
            }
        }

        try Task.checkCancellation()
        let flag = CompletionFlag()
        pipeline.finish(verifiedEnd: true) { success in
            flag.value.store(success, ordering: .releasing)
        }
        store.queue.sync {}

        guard flag.value.load(ordering: .acquiring) else {
            try Task.checkCancellation()
            throw diagnoseFailure(store: store, trackID: trackID, frames: frames, spec: spec, limit: limit, replacing: lookup.replacingID)
        }

        committed = true
        resume.complete()
        resumed(resume.reused)
        let entry: ReplayEntry = try store.queue.sync {
            let catalog = try store.open().1
            let matching = catalog.entries.filter {
                $0.source == Self.source
                    && $0.trackID == trackID
                    && $0.model == spec.model.rawValue
                    && $0.weights == digest
                    && $0.quality == spec.quality
                    && $0.frames == frames
            }
            if let created = matching.first(where: { !existingIDs.contains($0.id) }) {
                return created
            }
            if let latest = matching.max(by: { $0.lastPlayed < $1.lastPlayed }) {
                return latest
            }
            throw ReplayError.incomplete
        }
        progress(1)
        return entry
    }

    // MARK: - Model and weights

    private static func modelSpec(for model: SeparationModel) throws -> ModelSpec {
        switch model {
        case .roformer:
            return ModelSpec(
                model: .roformer,
                weights: ModelLocation.sw,
                quality: "Studio",
                plan: Self.studioPlan,
                channels: BSRoformerConfig.sw.instruments.count * 2
            )
        case .instHQ3:
            return ModelSpec(
                model: .instHQ3,
                weights: ModelLocation.hq3,
                quality: "Inst HQ3",
                plan: SeparationModel.hq3Plan,
                channels: 4
            )
        case .appleAudioMix, .appleSoundIsolation:
            throw ReplayError.invalid
        }
    }

    private static func weightsDigest(for spec: ModelSpec) throws -> String {
        switch spec.model {
        case .instHQ3:
            try ModelLocation.validateHQ3(at: spec.weights)
        case .roformer:
            guard FileManager.default.fileExists(atPath: spec.weights.path) else {
                throw ReplayError.invalid
            }
        case .appleAudioMix, .appleSoundIsolation:
            throw ReplayError.invalid
        }
        return try ModelLocation.sha256(of: spec.weights)
    }

    private static func makeSeparator(for spec: ModelSpec) throws -> any StreamingChunkModel {
        switch spec.model {
        case .instHQ3:
            try ModelLocation.validateHQ3(at: spec.weights)
            return try InstHQ3ChunkSeparator(weights: spec.weights, precision: .float32)
        case .roformer:
            return try ChunkSeparator(weights: spec.weights, precision: .bfloat16)
        case .appleAudioMix, .appleSoundIsolation:
            throw ReplayError.invalid
        }
    }

    // MARK: - File and audio validation

    private static func validateFile(at url: URL) throws {
        guard url.isFileURL else { throw ReplayError.invalid }
        let resolved = url.resolvingSymlinksInPath()
        let values = try resolved.resourceValues(forKeys: [.isRegularFileKey, .isReadableKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isReadable != false, (values.fileSize ?? 0) > 0 else {
            throw ReplayError.invalid
        }
        guard !blockedExtensions.contains(resolved.pathExtension.lowercased()) else {
            throw ReplayError.invalid
        }

        let probe = try AVAudioFile(forReading: url)
        guard !protectedFormatIDs.contains(probe.fileFormat.streamDescription.pointee.mFormatID) else {
            throw ReplayError.invalid
        }
        let format = probe.processingFormat
        guard probe.length > 0 else { throw ReplayError.incomplete }
        guard probe.length <= Int64(UInt32.max),
              format.sampleRate.isFinite, format.sampleRate > 0,
              format.channelCount >= 1,
              let target = AVAudioFormat(standardFormatWithSampleRate: Double(ReplayIndex.rate), channels: 2),
              AVAudioConverter(from: format, to: target) != nil else {
            throw ReplayError.invalid
        }
        let estimatedFrames = Double(probe.length) * Double(ReplayIndex.rate) / format.sampleRate
        guard estimatedFrames.isFinite,
              estimatedFrames > 0,
              estimatedFrames + 4_096 < Double(UInt32.max),
              estimatedFrames < Double(Int.max / 4) else {
            throw ReplayError.invalid
        }
    }

    /// Mirrors `ReplayCapture`'s per-sample integrity rules so clipped, non-finite, or
    /// prolonged-silence inputs fail immediately instead of after GPU separation.
    private static func validateDryAudio(_ dry: [[Float]]) throws {
        guard dry.count == 2 else { throw ReplayError.invalid }
        let left = dry[0]
        let right = dry[1]
        let frames = left.count
        guard right.count == frames, frames >= ReplayIndex.rate else { throw ReplayError.incomplete }

        var silence = 0
        let maxSilence = ReplayIndex.rate * 5
        for i in 0..<frames {
            if i & 0xFFFF == 0 { try Task.checkCancellation() }
            let l = left[i]
            let r = right[i]
            guard l.isFinite, r.isFinite else { throw ReplayError.invalid }
            let peak = max(abs(l), abs(r))
            guard peak.isFinite, peak < 1 else { throw ReplayError.invalid }
            silence = peak < 1e-7 ? silence + 1 : 0
            guard silence < maxSilence else { throw ReplayError.incomplete }
        }
    }

    // MARK: - Cache lookup and storage checks

    private nonisolated struct CacheLookup {
        var hit: ReplayEntry?
        var replacingID: UUID?
    }

    private static func lookupCache(
        trackID: String,
        frames: Int,
        dry: [[Float]],
        spec: ModelSpec,
        digest: String,
        store: ReplayStore
    ) throws -> CacheLookup {
        try store.queue.sync {
            let (vault, catalog) = try store.open()
            guard !catalog.excluded(source: Self.source, trackID: trackID) else {
                throw ReplayError.invalid
            }
            let matching = catalog.entries.filter {
                $0.source == Self.source && $0.trackID == trackID && $0.model == spec.model.rawValue
            }
            for old in matching where old.weights != digest || old.frames != frames {
                try catalog.invalidate(old.id)
            }
            let current = matching.filter { $0.weights == digest && $0.frames == frames }
            let compatible = current
                .filter { $0.quality == spec.quality }
                .sorted { $0.lastPlayed > $1.lastPlayed }

            for entry in compatible {
                do {
                    let reader = try ReplayReader(entry: entry, vault: vault, channels: spec.channels)
                    _ = try reader.render([[dry[0][0]], [dry[1][0]]], frame: 0, gain: 1)
                    if frames > ReplayIndex.chunk {
                        let last = frames - 1
                        _ = try reader.render([[dry[0][last]], [dry[1][last]]], frame: last, gain: 1)
                    }
                    try? catalog.touch(entry.id)
                    let updated = catalog.entries.first { $0.id == entry.id } ?? entry
                    return CacheLookup(hit: updated, replacingID: nil)
                } catch {
                    try catalog.invalidate(entry.id)
                }
            }

            let remaining = catalog.entries.filter {
                $0.source == Self.source
                    && $0.trackID == trackID
                    && $0.model == spec.model.rawValue
                    && $0.weights == digest
                    && $0.frames == frames
            }
            if remaining.count == 1 {
                return CacheLookup(hit: nil, replacingID: remaining[0].id)
            }
            // Clear multiple incompatible entries so ReplayPipeline can capture cleanly.
            for extra in remaining {
                try? catalog.remove(extra.id)
            }
            return CacheLookup(hit: nil, replacingID: nil)
        }
    }

    private static func checkCapacity(store: ReplayStore, limit: Int64, replacing: UUID?) throws {
        guard limit > 0 else { throw ReplayError.capacity }
        try store.queue.sync {
            let (_, catalog) = try store.open()
            let pinned = catalog.entries.reduce(Int64(0)) { used, item in
                used + (item.pinned && item.id != replacing ? item.bytes : 0)
            }
            guard pinned < limit else { throw ReplayError.capacity }
            let free = try store.root.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
            guard let free, free > Self.minimumVolumeFreeBytes else { throw ReplayError.capacity }
        }
    }

    private static func diagnoseFailure(
        store: ReplayStore,
        trackID: String,
        frames: Int,
        spec: ModelSpec,
        limit: Int64,
        replacing: UUID?
    ) -> any Error {
        do {
            return try store.queue.sync {
                let (_, catalog) = try store.open()
                if catalog.excluded(source: Self.source, trackID: trackID) {
                    return ReplayError.invalid
                }
                let free = try store.root.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
                if free == nil || free! <= Self.minimumVolumeFreeBytes {
                    return ReplayError.capacity
                }
                let pinned = catalog.entries.reduce(Int64(0)) { used, item in
                    used + (item.pinned && item.id != replacing ? item.bytes : 0)
                }
                let maxEntryBytes = Int64(frames) * Int64(spec.channels) * 4 + Int64(frames)
                if pinned >= limit || limit - pinned <= maxEntryBytes {
                    return ReplayError.capacity
                }
                return ReplayError.incomplete
            }
        } catch {
            return error
        }
    }
}
#endif
