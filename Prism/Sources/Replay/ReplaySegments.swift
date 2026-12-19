import Accelerate
import CryptoKit
import Foundation

/// Identifies an authorized PCM recording and separation target in `ReplaySegmentStore`.
nonisolated struct ReplaySegmentKey: Codable, Hashable, Sendable {
    var source: String
    var trackID: String
    var model: String
    var weights: String
    var quality: String
    var sampleRate: Int
    var stemChannels: Int

    init(
        source: String,
        trackID: String,
        model: String,
        weights: String,
        quality: String,
        sampleRate: Int = 44_100,
        stemChannels: Int
    ) {
        self.source = source
        self.trackID = trackID
        self.model = model
        self.weights = weights
        self.quality = quality
        self.sampleRate = sampleRate
        self.stemChannels = stemChannels
    }

    fileprivate var storageHash: String {
        var payload = Data()
        for field in [source, trackID, model, weights, quality, String(sampleRate), String(stemChannels)] {
            var length = UInt32(field.utf8.count).littleEndian
            withUnsafeBytes(of: &length) { payload.append(contentsOf: $0) }
            payload.append(contentsOf: field.utf8)
        }
        return SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
    }
}

nonisolated enum ReplaySegmentStatus: String, Codable, Sendable, Equatable {
    /// Captured on an initial listen. Encrypted and persisted, but never served before independent verification.
    case provisional
    /// Confirmed against an independent subsequent listen's matching dry PCM at the exact source offset.
    case verified
}

nonisolated struct ReplaySegmentSummary: Codable, Identifiable, Sendable, Equatable {
    var id: UUID
    var startFrame: Int
    var frameCount: Int
    var status: ReplaySegmentStatus
    var capturedListenID: UUID
    var verifiedListenID: UUID?
    var bytes: Int64
    var createdAt: Date
    var verifiedAt: Date?

    var endFrame: Int { startFrame + frameCount }
    var range: Range<Int> { startFrame..<endFrame }
}

nonisolated enum ReplayContaminationReason: Sendable, Equatable {
    case nonFiniteSamples
    case clipping
    case prolongedSilence
    case insufficientSignal
    case stereoMismatch
    case dryMismatch(ReplayMatcher.Rejection?)
    case offsetMismatch(expected: Int, matched: Int)
}

nonisolated enum ReplaySegmentRejection: Sendable, Equatable {
    case invalidWindow
    case windowTooShort(frames: Int, minimum: Int)
    case sameListen(listenID: UUID)
    case uncovered(Range<Int>)
    case unverified(Range<Int>)
    case contaminated(Range<Int>, ReplayContaminationReason)
    case corruptSegment(id: UUID, range: Range<Int>)
}

nonisolated enum ReplaySegmentError: Error, Sendable, Equatable {
    case invalidSubdirectory(String)
    case invalidKey(String)
    case invalidWindow(String)
    case manifestUnreadable
    case unsupportedVersion(Int)
}

nonisolated enum ReplayProvisionalResult: Sendable, Equatable {
    case stored(segments: [ReplaySegmentSummary], skippedVerified: [Range<Int>])
    case alreadyVerified(Range<Int>)
    case rejected(ReplaySegmentRejection)
}

nonisolated struct ReplayVerificationResult: Sendable, Equatable {
    var requestedRange: Range<Int>
    var promoted: [ReplaySegmentSummary]
    var alreadyVerified: [Range<Int>]
    var unverifiedRanges: [Range<Int>]
    var rejections: [ReplaySegmentRejection]
    var gain: Float?

    var isFullyVerified: Bool {
        unverifiedRanges.isEmpty && rejections.isEmpty
    }
}

nonisolated struct ReplayVerifiedSpan: Sendable, Equatable {
    var range: Range<Int>
    var stems: [[Float]]
    var gain: Float
    var segmentIDs: [UUID]
}

nonisolated enum ReplayServeResult: Sendable, Equatable {
    case served(stems: [[Float]], range: Range<Int>, gain: Float, segmentIDs: [UUID])
    case rejected(ReplaySegmentRejection)
}

nonisolated struct ReplayReconstruction: Sendable, Equatable {
    var requestedRange: Range<Int>
    var spans: [ReplayVerifiedSpan]
    var missingRanges: [Range<Int>]
    var rejections: [ReplaySegmentRejection]

    var isComplete: Bool {
        missingRanges.isEmpty && rejections.isEmpty && spans.count == 1 && spans[0].range == requestedRange
    }

    var contiguousStems: [[Float]]? {
        isComplete ? spans[0].stems : nil
    }
}

nonisolated struct ReplaySegmentCoverage: Sendable, Equatable {
    var verifiedRanges: [Range<Int>]
    var provisionalRanges: [Range<Int>]
    var missingRanges: [Range<Int>]
    var segments: [ReplaySegmentSummary]
}

/// Encrypted segmented cache with progressive cross-listen verification for authorized PCM recordings.
///
/// Storage sits under `<root>/<subdirectory>/` using its own `ReplayVault`, separate from the whole-track
/// catalog store. Provisional segments persist across restarts, require an independent subsequent listen's
/// matching dry PCM at the exact source offset before promotion, and never expose unverified frames.
nonisolated final class ReplaySegmentStore: @unchecked Sendable {
    static let defaultSubdirectory = "segments-v1"

    let root: URL
    let storageRoot: URL
    let subdirectory: String
    let matcherConfiguration: ReplayMatcher.Configuration

    private let vault: ReplayVault
    private let maxProvisionalCandidatesPerRange: Int
    private let queue = DispatchQueue(label: "Prism.replay.segments", qos: .utility)

    private static let formatVersion = 1
    private static let maxSilenceSeconds = 5.0
    private static let silencePeakThreshold: Float = 1e-7
    private static let maxStereoMedianDiff: Float = 0.06
    private static let maxStereoHopDiff: Float = 0.12

    /// Opens or creates the segmented cache under `root/<subdirectory>/`.
    /// Pass an explicit 256-bit `key` in tests so the device Keychain is never touched.
    init(
        root: URL,
        key: SymmetricKey? = nil,
        subdirectory: String = ReplaySegmentStore.defaultSubdirectory,
        matcherConfiguration: ReplayMatcher.Configuration = .default,
        maxProvisionalCandidatesPerRange: Int = 3
    ) throws {
        guard !subdirectory.isEmpty,
              !subdirectory.contains("/"),
              !subdirectory.contains("\0"),
              !subdirectory.hasPrefix(".")
        else {
            throw ReplaySegmentError.invalidSubdirectory(subdirectory)
        }
        precondition(maxProvisionalCandidatesPerRange >= 1)
        self.root = root.standardizedFileURL
        self.subdirectory = subdirectory
        self.storageRoot = self.root.appendingPathComponent(subdirectory, isDirectory: true)
        self.matcherConfiguration = matcherConfiguration
        self.maxProvisionalCandidatesPerRange = maxProvisionalCandidatesPerRange
        if let key {
            self.vault = try ReplayVault(root: storageRoot, key: key)
        } else {
            self.vault = try ReplayVault(root: storageRoot)
        }
    }

    /// Smallest PCM window length that can be independently verified by `ReplayMatcher`.
    func minimumVerifiableFrames(sampleRate: Int) -> Int {
        guard sampleRate > 0 else { return 0 }
        let window = Self.spectrumWindowLength(for: Double(sampleRate))
        let hop = window / 4
        return max(Int(ceil(matcherConfiguration.minHintedQuery * Double(sampleRate))), window + hop)
    }

    // MARK: - Public API

    /// Persists an encrypted provisional stem + dry-reference window at an exact `sourceOffset`.
    ///
    /// Already-verified sub-ranges are left intact. Contaminated or too-short windows are rejected
    /// without mutating storage. Provisional segments are never served until verified by an
    /// independent subsequent listen.
    func recordProvisional(
        for key: ReplaySegmentKey,
        listenID: UUID,
        sourceOffset: Int,
        stems: [[Float]],
        dry: [[Float]]
    ) throws -> ReplayProvisionalResult {
        try validateKey(key)
        return try queue.sync {
            let minFrames = minimumVerifiableFrames(sampleRate: key.sampleRate)
            guard sourceOffset >= 0,
                  dry.count == 2,
                  stems.count == key.stemChannels,
                  let frameCount = dry.first?.count,
                  frameCount > 0,
                  dry[1].count == frameCount,
                  stems.allSatisfy({ $0.count == frameCount }),
                  sourceOffset <= Int.max - frameCount
            else {
                return .rejected(.invalidWindow)
            }
            let requested = sourceOffset..<(sourceOffset + frameCount)
            guard frameCount >= minFrames else {
                return .rejected(.windowTooShort(frames: frameCount, minimum: minFrames))
            }

            if let contamination = inspectSignalHygiene(stems: stems, dry: dry, sampleRate: key.sampleRate) {
                return .rejected(.contaminated(requested, contamination))
            }

            var manifest = try loadOrCreateManifest(for: key)
            let verifiedRanges = Self.coalesce(manifest.segments.filter { $0.status == .verified }.map(\.range))
            let uncovered = Self.subtract(requested, removing: verifiedRanges)
            if uncovered.isEmpty {
                return .alreadyVerified(requested)
            }
            let skippedVerified = Self.intersect(requested, with: verifiedRanges)

            let usableRanges = uncovered.filter { $0.count >= minFrames }
            guard !usableRanges.isEmpty else {
                let longest = uncovered.map(\.count).max() ?? 0
                return .rejected(.windowTooShort(frames: longest, minimum: minFrames))
            }

            var stored: [ReplaySegmentSummary] = []
            var nextSegments = manifest.segments
            var newlyWrittenStorageIDs: [UUID] = []

            do {
                for subRange in usableRanges {
                    let local = (subRange.lowerBound - sourceOffset)..<(subRange.upperBound - sourceOffset)
                    let subDry = [Array(dry[0][local]), Array(dry[1][local])]
                    let mono = Self.mixToMono(subDry)
                    let reference = ReplayMatcher.Reference(samples: mono, sampleRate: Double(key.sampleRate))

                    // Ensure the dry window carries enough matchable audio to be verifiable later.
                    let matcher = ReplayMatcher(reference: reference, configuration: matcherConfiguration)
                    let stereo = StereoProfile(dry: subDry, sampleRate: Double(key.sampleRate))
                    if let failure = verifyAllSubWindows(
                        mono: mono,
                        dry: subDry,
                        localOffset: 0,
                        sourceOffset: subRange.lowerBound,
                        sampleRate: key.sampleRate,
                        matcher: matcher,
                        stereoProfile: stereo
                    ).rejection {
                        throw HygieneAbort(range: subRange, reason: failure)
                    }

                    let subStems = stems.map { Array($0[local]) }
                    let segmentID = UUID()
                    let bytes = try writeSegmentFiles(
                        for: key,
                        storageID: segmentID,
                        stems: subStems,
                        reference: reference,
                        stereo: stereo
                    )
                    newlyWrittenStorageIDs.append(segmentID)

                    // Replace any provisional coverage from the exact same listen overlapping this sub-range.
                    nextSegments = trimSegments(
                        nextSegments,
                        removing: subRange,
                        minFrames: minFrames,
                        matching: { $0.status == .provisional && $0.capturedListenID == listenID }
                    )

                    // Enforce bounded provisional candidates per overlapping range (keep newest).
                    let overlapping = nextSegments
                        .filter { $0.status == .provisional && $0.range.overlaps(subRange) }
                        .sorted { $0.createdAt < $1.createdAt }
                    if overlapping.count >= maxProvisionalCandidatesPerRange {
                        let dropCount = overlapping.count - maxProvisionalCandidatesPerRange + 1
                        let doomed = Set(overlapping.prefix(dropCount).map(\.id))
                        nextSegments = trimSegments(
                            nextSegments,
                            removing: subRange,
                            minFrames: minFrames,
                            matching: { doomed.contains($0.id) }
                        )
                    }

                    let record = SegmentRecord(
                        id: segmentID,
                        storageID: segmentID,
                        storageOffset: 0,
                        startFrame: subRange.lowerBound,
                        frameCount: subRange.count,
                        status: .provisional,
                        capturedListenID: listenID,
                        verifiedListenID: nil,
                        bytes: bytes,
                        createdAt: Date(),
                        verifiedAt: nil
                    )
                    nextSegments.append(record)
                    stored.append(record.summary)
                }

                manifest.segments = Self.sorted(nextSegments)
                try persistManifest(&manifest)
                sweepUnreferencedStorage(for: key, manifest: manifest)
                return .stored(segments: stored, skippedVerified: skippedVerified)
            } catch let abort as HygieneAbort {
                for id in newlyWrittenStorageIDs { removeSegmentDirectory(for: key, storageID: id) }
                return .rejected(.contaminated(abort.range, abort.reason))
            } catch {
                for id in newlyWrittenStorageIDs { removeSegmentDirectory(for: key, storageID: id) }
                throw error
            }
        }
    }

    /// Progressively verifies `dry` at `sourceOffset` against stored segments.
    ///
    /// Provisional segments can only be promoted by an independent listen (`listenID != capturedListenID`)
    /// whose dry PCM matches across every verification sub-window and stereo balance profile.
    func verify(
        for key: ReplaySegmentKey,
        listenID: UUID,
        sourceOffset: Int,
        dry: [[Float]]
    ) throws -> ReplayVerificationResult {
        try validateKey(key)
        return try queue.sync {
            try verifyLocked(for: key, listenID: listenID, sourceOffset: sourceOffset, dry: dry)
        }
    }

    /// Strictly serves verified stems for the exact window `[sourceOffset, sourceOffset + dryCount)`.
    ///
    /// Never outputs any unverified frames: gaps, provisional-only ranges (unless `allowPromotion`
    /// is true and independent verification succeeds), contaminated dry input, or corrupt storage
    /// reject the entire window with zero frames returned.
    func serveVerified(
        for key: ReplaySegmentKey,
        listenID: UUID,
        sourceOffset: Int,
        dry: [[Float]],
        applyGain: Bool = true,
        allowPromotion: Bool = false
    ) throws -> ReplayServeResult {
        try validateKey(key)
        return try queue.sync {
            let reconstruction = try reconstructLocked(
                for: key,
                listenID: listenID,
                sourceOffset: sourceOffset,
                dry: dry,
                applyGain: applyGain,
                allowPromotion: allowPromotion
            )
            if reconstruction.isComplete, let span = reconstruction.spans.first {
                return .served(
                    stems: span.stems,
                    range: span.range,
                    gain: span.gain,
                    segmentIDs: span.segmentIDs
                )
            }
            if let rejection = reconstruction.rejections.first {
                return .rejected(rejection)
            }
            if let missing = reconstruction.missingRanges.first {
                return .rejected(.uncovered(missing))
            }
            return .rejected(.invalidWindow)
        }
    }

    /// Reconstructs verified stems across one or more verified segments overlapping `[sourceOffset, sourceOffset + dryCount)`.
    ///
    /// Missing coverage / gaps and rejected/unverified spans are omitted from `spans` and explicitly
    /// reported in `missingRanges` / `rejections`. Never outputs unverified frames.
    func reconstructVerified(
        for key: ReplaySegmentKey,
        listenID: UUID,
        sourceOffset: Int,
        dry: [[Float]],
        applyGain: Bool = true,
        allowPromotion: Bool = false
    ) throws -> ReplayReconstruction {
        try validateKey(key)
        return try queue.sync {
            try reconstructLocked(
                for: key,
                listenID: listenID,
                sourceOffset: sourceOffset,
                dry: dry,
                applyGain: applyGain,
                allowPromotion: allowPromotion
            )
        }
    }

    /// Returns verified, provisional-only, and missing coverage intervals for `key`.
    func coverage(for key: ReplaySegmentKey, totalFrames: Int? = nil) throws -> ReplaySegmentCoverage {
        try validateKey(key)
        if let totalFrames, totalFrames < 0 {
            throw ReplaySegmentError.invalidWindow("negative totalFrames")
        }
        return try queue.sync {
            guard let manifest = try loadManifest(for: key) else {
                let missing = totalFrames.flatMap { $0 > 0 ? [0..<$0] : [] } ?? []
                return ReplaySegmentCoverage(
                    verifiedRanges: [],
                    provisionalRanges: [],
                    missingRanges: missing,
                    segments: []
                )
            }
            let verified = Self.coalesce(manifest.segments.filter { $0.status == .verified }.map(\.range))
            let provisionalRaw = Self.coalesce(manifest.segments.filter { $0.status == .provisional }.map(\.range))
            let provisionalOnly = provisionalRaw.flatMap { Self.subtract($0, removing: verified) }

            let spanEnd: Int
            if let totalFrames {
                spanEnd = totalFrames
            } else {
                spanEnd = manifest.segments.map(\.endFrame).max() ?? 0
            }
            let missing = spanEnd > 0 ? Self.subtract(0..<spanEnd, removing: verified) : []

            return ReplaySegmentCoverage(
                verifiedRanges: verified,
                provisionalRanges: Self.coalesce(provisionalOnly),
                missingRanges: missing,
                segments: Self.sorted(manifest.segments).map(\.summary)
            )
        }
    }

    /// Deletes all persisted segments and manifests for one recording key.
    func remove(for key: ReplaySegmentKey) throws {
        try validateKey(key)
        try queue.sync {
            let dir = recordingDirectoryURL(for: key)
            do {
                try FileManager.default.removeItem(at: dir)
            } catch CocoaError.fileNoSuchFile {
                return
            }
        }
    }

    /// Deletes the dedicated `<root>/<subdirectory>` directory only, leaving sibling paths under `root` untouched.
    func deleteAll() throws {
        try queue.sync {
            do {
                try FileManager.default.removeItem(at: storageRoot)
            } catch CocoaError.fileNoSuchFile {
                return
            }
        }
    }

    // MARK: - Core Verification & Reconstruction

    private func verifyLocked(
        for key: ReplaySegmentKey,
        listenID: UUID,
        sourceOffset: Int,
        dry: [[Float]]
    ) throws -> ReplayVerificationResult {
        let minFrames = minimumVerifiableFrames(sampleRate: key.sampleRate)
        guard sourceOffset >= 0,
              dry.count == 2,
              let frameCount = dry.first?.count,
              frameCount > 0,
              dry[1].count == frameCount,
              sourceOffset <= Int.max - frameCount
        else {
            return ReplayVerificationResult(
                requestedRange: max(0, sourceOffset)..<max(0, sourceOffset),
                promoted: [],
                alreadyVerified: [],
                unverifiedRanges: [],
                rejections: [.invalidWindow],
                gain: nil
            )
        }
        let requested = sourceOffset..<(sourceOffset + frameCount)
        guard frameCount >= minFrames else {
            return ReplayVerificationResult(
                requestedRange: requested,
                promoted: [],
                alreadyVerified: [],
                unverifiedRanges: [requested],
                rejections: [.windowTooShort(frames: frameCount, minimum: minFrames)],
                gain: nil
            )
        }
        if let contamination = inspectSignalHygiene(stems: nil, dry: dry, sampleRate: key.sampleRate) {
            return ReplayVerificationResult(
                requestedRange: requested,
                promoted: [],
                alreadyVerified: [],
                unverifiedRanges: [requested],
                rejections: [.contaminated(requested, contamination)],
                gain: nil
            )
        }

        guard var manifest = try loadManifest(for: key) else {
            return ReplayVerificationResult(
                requestedRange: requested,
                promoted: [],
                alreadyVerified: [],
                unverifiedRanges: [requested],
                rejections: [],
                gain: nil
            )
        }

        let monoFull = Self.mixToMono(dry)
        var verifiedConfirmed: [Range<Int>] = []
        var promotedSummaries: [ReplaySegmentSummary] = []
        var rejections: [ReplaySegmentRejection] = []
        var gains: [Float] = []

        // 1. Re-verify any already-verified segments overlapping `requested`.
        let verifiedSegments = Self.sorted(manifest.segments.filter { $0.status == .verified && $0.range.overlaps(requested) })
        var verifiedRejection = false
        for seg in verifiedSegments {
            let overlap = max(requested.lowerBound, seg.startFrame)..<min(requested.upperBound, seg.endFrame)
            guard overlap.count >= minFrames else {
                rejections.append(.windowTooShort(frames: overlap.count, minimum: minFrames))
                verifiedRejection = true
                continue
            }
            let outcome = verifyAgainstSegment(
                key: key,
                segment: seg,
                overlap: overlap,
                queryOrigin: sourceOffset,
                monoFull: monoFull,
                dryFull: dry
            )
            switch outcome {
            case .matched(let gain):
                verifiedConfirmed.append(overlap)
                gains.append(gain)
            case .contaminated(let reason):
                rejections.append(.contaminated(overlap, reason))
                verifiedRejection = true
            case .corrupt:
                rejections.append(.corruptSegment(id: seg.id, range: overlap))
                verifiedRejection = true
            }
        }

        // If an already-verified part of this window failed verification, do not promote any provisional
        // segments from the same contaminated dry window.
        if verifiedRejection {
            let remaining = Self.subtract(requested, removing: Self.coalesce(verifiedConfirmed))
            return ReplayVerificationResult(
                requestedRange: requested,
                promoted: [],
                alreadyVerified: Self.coalesce(verifiedConfirmed),
                unverifiedRanges: remaining,
                rejections: rejections,
                gain: gains.isEmpty ? nil : Self.median(gains)
            )
        }

        // 2. Progressively verify unverified sub-ranges against independent provisional candidates.
        let existingVerifiedRanges = Self.coalesce(manifest.segments.filter { $0.status == .verified }.map(\.range))
        var pendingRanges = Self.subtract(requested, removing: existingVerifiedRanges)
        var nextSegments = manifest.segments
        var newlyWrittenStorageIDs: [UUID] = []
        var didMutateManifest = false

        do {
            // Iteratively resolve pending sub-ranges against independent provisional candidates.
            var cursorRanges = pendingRanges
            pendingRanges = []

            while !cursorRanges.isEmpty {
                let target = cursorRanges.removeFirst()
                let overlappingProvisionals = nextSegments
                    .filter { $0.status == .provisional && $0.range.overlaps(target) }
                    .sorted { ($0.startFrame, $0.createdAt) < ($1.startFrame, $1.createdAt) }

                guard !overlappingProvisionals.isEmpty else {
                    pendingRanges.append(target)
                    continue
                }

                // Choose the earliest overlap start among overlapping provisional segments.
                let earliestStart = overlappingProvisionals.map { max(target.lowerBound, $0.startFrame) }.min()!
                if earliestStart > target.lowerBound {
                    pendingRanges.append(target.lowerBound..<earliestStart)
                }

                // Candidates that cover `earliestStart`.
                let coveringHere = overlappingProvisionals.filter {
                    $0.startFrame <= earliestStart && $0.endFrame > earliestStart
                }
                let independent = coveringHere
                    .filter { $0.capturedListenID != listenID }
                    .sorted { ($0.endFrame, $0.createdAt) > ($1.endFrame, $1.createdAt) }

                if independent.isEmpty {
                    let blockEnd = min(target.upperBound, coveringHere.map(\.endFrame).max() ?? target.upperBound)
                    let span = earliestStart..<blockEnd
                    rejections.append(.sameListen(listenID: listenID))
                    pendingRanges.append(span)
                    if blockEnd < target.upperBound {
                        cursorRanges.insert(blockEnd..<target.upperBound, at: 0)
                    }
                    continue
                }

                var matchedCandidate: (segment: SegmentRecord, overlap: Range<Int>, gain: Float)?
                var lastFailure: ReplaySegmentRejection?

                for candidate in independent {
                    let overlapEnd = min(target.upperBound, candidate.endFrame)
                    let overlap = earliestStart..<overlapEnd
                    guard overlap.count >= minFrames else {
                        lastFailure = .windowTooShort(frames: overlap.count, minimum: minFrames)
                        continue
                    }
                    let outcome = verifyAgainstSegment(
                        key: key,
                        segment: candidate,
                        overlap: overlap,
                        queryOrigin: sourceOffset,
                        monoFull: monoFull,
                        dryFull: dry
                    )
                    switch outcome {
                    case .matched(let gain):
                        matchedCandidate = (candidate, overlap, gain)
                    case .contaminated(let reason):
                        lastFailure = .contaminated(overlap, reason)
                    case .corrupt:
                        lastFailure = .corruptSegment(id: candidate.id, range: overlap)
                    }
                    if matchedCandidate != nil { break }
                }

                if let matched = matchedCandidate {
                    let overlap = matched.overlap
                    let candidate = matched.segment
                    let localStart = candidate.storageOffset + (overlap.lowerBound - candidate.startFrame)
                    let localEnd = candidate.storageOffset + (overlap.upperBound - candidate.startFrame)
                    let localInStorage = localStart..<localEnd

                    // Read verified stem slice from provisional encrypted audio file.
                    let stemsPath = segmentStemsPath(for: key, storageID: candidate.storageID)
                    let stemSlice: [[Float]]
                    do {
                        stemSlice = try vault.readAudio(stemsPath, frames: localInStorage)
                    } catch {
                        rejections.append(.corruptSegment(id: candidate.id, range: overlap))
                        pendingRanges.append(overlap)
                        if overlap.upperBound < target.upperBound {
                            cursorRanges.insert(overlap.upperBound..<target.upperBound, at: 0)
                        }
                        continue
                    }
                    guard stemSlice.count == key.stemChannels,
                          stemSlice.allSatisfy({ $0.count == overlap.count && $0.allSatisfy(\.isFinite) })
                    else {
                        rejections.append(.corruptSegment(id: candidate.id, range: overlap))
                        pendingRanges.append(overlap)
                        if overlap.upperBound < target.upperBound {
                            cursorRanges.insert(overlap.upperBound..<target.upperBound, at: 0)
                        }
                        continue
                    }

                    // Normalize verified dry to the stem's 1.0x reference scale so future listens compute exact gain.
                    let qLocal = (overlap.lowerBound - sourceOffset)..<(overlap.upperBound - sourceOffset)
                    let invGain = 1 / matched.gain
                    let normalizedDry: [[Float]] = [
                        dry[0][qLocal].map { $0 * invGain },
                        dry[1][qLocal].map { $0 * invGain },
                    ]
                    let normalizedMono = Self.mixToMono(normalizedDry)
                    let verifiedRef = ReplayMatcher.Reference(samples: normalizedMono, sampleRate: Double(key.sampleRate))
                    let verifiedStereo = StereoProfile(dry: normalizedDry, sampleRate: Double(key.sampleRate))

                    let newID = UUID()
                    let bytes = try writeSegmentFiles(
                        for: key,
                        storageID: newID,
                        stems: stemSlice,
                        reference: verifiedRef,
                        stereo: verifiedStereo
                    )
                    newlyWrittenStorageIDs.append(newID)

                    // Trim/remove all provisional segments overlapping the newly verified span.
                    nextSegments = trimSegments(
                        nextSegments,
                        removing: overlap,
                        minFrames: minFrames,
                        matching: { $0.status == .provisional }
                    )

                    let verifiedRecord = SegmentRecord(
                        id: newID,
                        storageID: newID,
                        storageOffset: 0,
                        startFrame: overlap.lowerBound,
                        frameCount: overlap.count,
                        status: .verified,
                        capturedListenID: candidate.capturedListenID,
                        verifiedListenID: listenID,
                        bytes: bytes,
                        createdAt: candidate.createdAt,
                        verifiedAt: Date()
                    )
                    nextSegments.append(verifiedRecord)
                    promotedSummaries.append(verifiedRecord.summary)
                    gains.append(matched.gain)
                    didMutateManifest = true

                    if overlap.upperBound < target.upperBound {
                        cursorRanges.insert(overlap.upperBound..<target.upperBound, at: 0)
                    }
                } else {
                    // None of the independent candidates covering `earliestStart` matched.
                    let blockEnd = min(target.upperBound, independent.map(\.endFrame).min() ?? target.upperBound)
                    let failedSpan = earliestStart..<blockEnd
                    if let lastFailure {
                        rejections.append(lastFailure)
                    } else {
                        rejections.append(.unverified(failedSpan))
                    }
                    pendingRanges.append(failedSpan)
                    if blockEnd < target.upperBound {
                        cursorRanges.insert(blockEnd..<target.upperBound, at: 0)
                    }
                }
            }

            if didMutateManifest {
                manifest.segments = Self.sorted(nextSegments)
                try persistManifest(&manifest)
                sweepUnreferencedStorage(for: key, manifest: manifest)
            }

            let allConfirmed = Self.coalesce(verifiedConfirmed + promotedSummaries.map(\.range))
            let unverified = Self.subtract(requested, removing: allConfirmed)
            return ReplayVerificationResult(
                requestedRange: requested,
                promoted: promotedSummaries,
                alreadyVerified: Self.coalesce(verifiedConfirmed),
                unverifiedRanges: unverified,
                rejections: rejections,
                gain: gains.isEmpty ? nil : Self.median(gains)
            )
        } catch {
            for id in newlyWrittenStorageIDs { removeSegmentDirectory(for: key, storageID: id) }
            throw error
        }
    }

    private func reconstructLocked(
        for key: ReplaySegmentKey,
        listenID: UUID,
        sourceOffset: Int,
        dry: [[Float]],
        applyGain: Bool,
        allowPromotion: Bool
    ) throws -> ReplayReconstruction {
        let minFrames = minimumVerifiableFrames(sampleRate: key.sampleRate)
        guard sourceOffset >= 0,
              dry.count == 2,
              let frameCount = dry.first?.count,
              frameCount > 0,
              dry[1].count == frameCount,
              sourceOffset <= Int.max - frameCount
        else {
            return ReplayReconstruction(
                requestedRange: max(0, sourceOffset)..<max(0, sourceOffset),
                spans: [],
                missingRanges: [],
                rejections: [.invalidWindow]
            )
        }
        let requested = sourceOffset..<(sourceOffset + frameCount)
        guard frameCount >= minFrames else {
            return ReplayReconstruction(
                requestedRange: requested,
                spans: [],
                missingRanges: [requested],
                rejections: [.windowTooShort(frames: frameCount, minimum: minFrames)]
            )
        }
        if let contamination = inspectSignalHygiene(stems: nil, dry: dry, sampleRate: key.sampleRate) {
            return ReplayReconstruction(
                requestedRange: requested,
                spans: [],
                missingRanges: [requested],
                rejections: [.contaminated(requested, contamination)]
            )
        }

        var rejections: [ReplaySegmentRejection] = []
        if allowPromotion {
            let verification = try verifyLocked(for: key, listenID: listenID, sourceOffset: sourceOffset, dry: dry)
            rejections.append(contentsOf: verification.rejections)
        }

        guard let manifest = try loadManifest(for: key) else {
            return ReplayReconstruction(
                requestedRange: requested,
                spans: [],
                missingRanges: [requested],
                rejections: rejections
            )
        }

        let monoFull = Self.mixToMono(dry)
        let verifiedSegments = Self.sorted(
            manifest.segments.filter { $0.status == .verified && $0.range.overlaps(requested) }
        )

        var rawSpans: [ReplayVerifiedSpan] = []
        var verifiedRanges: [Range<Int>] = []

        for seg in verifiedSegments {
            let overlap = max(requested.lowerBound, seg.startFrame)..<min(requested.upperBound, seg.endFrame)
            guard overlap.count >= minFrames else {
                let r = ReplaySegmentRejection.windowTooShort(frames: overlap.count, minimum: minFrames)
                if !rejections.contains(r) { rejections.append(r) }
                continue
            }

            let outcome = verifyAgainstSegment(
                key: key,
                segment: seg,
                overlap: overlap,
                queryOrigin: sourceOffset,
                monoFull: monoFull,
                dryFull: dry
            )
            let gain: Float
            switch outcome {
            case .matched(let matchedGain):
                gain = matchedGain
            case .contaminated(let reason):
                let r = ReplaySegmentRejection.contaminated(overlap, reason)
                if !rejections.contains(r) { rejections.append(r) }
                continue
            case .corrupt:
                let r = ReplaySegmentRejection.corruptSegment(id: seg.id, range: overlap)
                if !rejections.contains(r) { rejections.append(r) }
                continue
            }

            let localStart = seg.storageOffset + (overlap.lowerBound - seg.startFrame)
            let localEnd = seg.storageOffset + (overlap.upperBound - seg.startFrame)
            let localInStorage = localStart..<localEnd
            let stemsPath = segmentStemsPath(for: key, storageID: seg.storageID)
            let decoded: [[Float]]
            do {
                decoded = try vault.readAudio(stemsPath, frames: localInStorage)
            } catch {
                let r = ReplaySegmentRejection.corruptSegment(id: seg.id, range: overlap)
                if !rejections.contains(r) { rejections.append(r) }
                continue
            }
            guard decoded.count == key.stemChannels,
                  decoded.allSatisfy({ $0.count == overlap.count && $0.allSatisfy(\.isFinite) })
            else {
                let r = ReplaySegmentRejection.corruptSegment(id: seg.id, range: overlap)
                if !rejections.contains(r) { rejections.append(r) }
                continue
            }

            rawSpans.append(ReplayVerifiedSpan(range: overlap, stems: decoded, gain: gain, segmentIDs: [seg.id]))
            verifiedRanges.append(overlap)
        }

        // Report provisional-only ranges that were not served as unverified (never output provisional frames).
        if !allowPromotion {
            let coalescedVerified = Self.coalesce(verifiedRanges)
            let remaining = Self.subtract(requested, removing: coalescedVerified)
            let provisionalRanges = Self.coalesce(
                manifest.segments.filter { $0.status == .provisional }.map(\.range)
            )
            for gap in remaining {
                for provOverlap in Self.intersect(gap, with: provisionalRanges) {
                    let r = ReplaySegmentRejection.unverified(provOverlap)
                    if !rejections.contains(r) { rejections.append(r) }
                }
            }
        }

        // Stitch adjacent verified spans seamlessly, applying gain cleanly.
        let stitched = stitchSpans(rawSpans, applyGain: applyGain)
        let missing = Self.subtract(requested, removing: Self.coalesce(verifiedRanges))

        return ReplayReconstruction(
            requestedRange: requested,
            spans: stitched,
            missingRanges: missing,
            rejections: rejections
        )
    }

    private func stitchSpans(_ spans: [ReplayVerifiedSpan], applyGain: Bool) -> [ReplayVerifiedSpan] {
        guard !spans.isEmpty else { return [] }
        var result: [ReplayVerifiedSpan] = []
        for span in spans {
            var scaled = span.stems
            let previousGain: Float?
            if let last = result.last, last.range.upperBound == span.range.lowerBound {
                previousGain = last.gain
            } else {
                previousGain = nil
            }
            if applyGain {
                let count = span.range.count
                if let prev = previousGain, prev != span.gain {
                    let ramp = Float(min(count, 220))
                    for c in scaled.indices {
                        for i in 0..<count {
                            let scale = prev + (span.gain - prev) * min(1, Float(i + 1) / ramp)
                            scaled[c][i] *= scale
                        }
                    }
                } else if span.gain != 1 {
                    for c in scaled.indices {
                        for i in 0..<count {
                            scaled[c][i] *= span.gain
                        }
                    }
                }
            }

            if var last = result.last, last.range.upperBound == span.range.lowerBound {
                for c in last.stems.indices {
                    last.stems[c].append(contentsOf: scaled[c])
                }
                last.range = last.range.lowerBound..<span.range.upperBound
                last.gain = span.gain
                last.segmentIDs.append(contentsOf: span.segmentIDs)
                result[result.count - 1] = last
            } else {
                result.append(ReplayVerifiedSpan(
                    range: span.range,
                    stems: scaled,
                    gain: span.gain,
                    segmentIDs: span.segmentIDs
                ))
            }
        }
        return result
    }

    // MARK: - Signal Hygiene & Sub-window Verification

    private enum SegmentVerifyOutcome {
        case matched(gain: Float)
        case contaminated(ReplayContaminationReason)
        case corrupt
    }

    private func verifyAgainstSegment(
        key: ReplaySegmentKey,
        segment: SegmentRecord,
        overlap: Range<Int>,
        queryOrigin: Int,
        monoFull: [Float],
        dryFull: [[Float]]
    ) -> SegmentVerifyOutcome {
        let refPath = segmentRefPath(for: key, storageID: segment.storageID)
        let stereoPath = segmentStereoPath(for: key, storageID: segment.storageID)
        let stemsPath = segmentStemsPath(for: key, storageID: segment.storageID)

        let reference: ReplayMatcher.Reference
        let stereo: StereoProfile
        do {
            // Confirm stem audio header exists and is authentic with matching channel count & frame bounds.
            let info = try vault.audioInfo(stemsPath)
            let localEnd = segment.storageOffset + (overlap.upperBound - segment.startFrame)
            guard info.channels == key.stemChannels, localEnd <= info.frames else {
                return .corrupt
            }
            reference = try ReplayMatcher.Reference(serialized: vault.read(refPath))
            guard Int(reference.sampleRate.rounded()) == key.sampleRate,
                  localEnd <= reference.frameCount
            else {
                return .corrupt
            }
            stereo = try StereoProfile(decoding: vault.read(stereoPath))
        } catch {
            return .corrupt
        }

        let qStart = overlap.lowerBound - queryOrigin
        let qEnd = overlap.upperBound - queryOrigin
        let monoSlice = Array(monoFull[qStart..<qEnd])
        let drySlice = [Array(dryFull[0][qStart..<qEnd]), Array(dryFull[1][qStart..<qEnd])]
        let localOffset = segment.storageOffset + (overlap.lowerBound - segment.startFrame)

        let matcher = ReplayMatcher(reference: reference, configuration: matcherConfiguration)
        let check = verifyAllSubWindows(
            mono: monoSlice,
            dry: drySlice,
            localOffset: localOffset,
            sourceOffset: overlap.lowerBound,
            sampleRate: key.sampleRate,
            matcher: matcher,
            stereoProfile: stereo
        )
        if let reason = check.rejection {
            return .contaminated(reason)
        }
        guard let gain = check.gain, gain.isFinite, gain > 0 else {
            return .contaminated(.insufficientSignal)
        }
        return .matched(gain: gain)
    }

    private func verifyAllSubWindows(
        mono: [Float],
        dry: [[Float]],
        localOffset: Int,
        sourceOffset: Int,
        sampleRate: Int,
        matcher: ReplayMatcher,
        stereoProfile: StereoProfile
    ) -> (gain: Float?, rejection: ReplayContaminationReason?) {
        let count = mono.count
        let minFrames = minimumVerifiableFrames(sampleRate: sampleRate)
        guard count >= minFrames else {
            return (nil, .insufficientSignal)
        }

        let subWindow = min(count, max(minFrames, sampleRate / 2))
        let step = max(minFrames / 2, subWindow / 2)

        var ranges: [Range<Int>] = []
        if count <= subWindow {
            ranges.append(0..<count)
        } else {
            var start = 0
            while start + subWindow < count {
                ranges.append(start..<(start + subWindow))
                start += step
            }
            let tailStart = count - subWindow
            if ranges.last?.lowerBound != tailStart {
                ranges.append(tailStart..<count)
            }
        }

        var gains: [Float] = []
        gains.reserveCapacity(ranges.count)

        for sub in ranges {
            let subMono = Array(mono[sub])
            let expectedLocal = localOffset + sub.lowerBound
            guard let match = matcher.verify(subMono, at: expectedLocal) else {
                let detail = diagnoseMismatch(matcher: matcher, query: subMono, at: expectedLocal)
                return (nil, .dryMismatch(detail))
            }
            guard match.frame == expectedLocal else {
                let expectedSource = sourceOffset + sub.lowerBound
                let matchedSource = sourceOffset + sub.lowerBound + (match.frame - expectedLocal)
                return (nil, .offsetMismatch(expected: expectedSource, matched: matchedSource))
            }
            guard match.gain.isFinite, match.gain > 0 else {
                return (nil, .insufficientSignal)
            }
            gains.append(match.gain)
        }

        if !stereoProfile.matches(
            dry: dry,
            localOffset: localOffset,
            maxMedianDiff: Self.maxStereoMedianDiff,
            maxHopDiff: Self.maxStereoHopDiff
        ) {
            return (nil, .stereoMismatch)
        }

        return (Self.median(gains), nil)
    }

    private func diagnoseMismatch(matcher: ReplayMatcher, query: [Float], at frame: Int) -> ReplayMatcher.Rejection? {
        guard let score = matcher.score(query, at: frame) else {
            return .unusableQuery
        }
        if score.correlation < matcherConfiguration.minConfidence {
            return .lowConfidence(frame: frame, confidence: score.correlation)
        }
        if let spectral = score.spectralDeviation, spectral > matcherConfiguration.maxSpectralDeviation {
            return .spectralMismatch(frame: frame, deviation: spectral)
        }
        if let level = score.levelDeviation, level > matcherConfiguration.maxLevelDeviation {
            return .levelMismatch(frame: frame, deviation: level)
        }
        return nil
    }

    private func inspectSignalHygiene(
        stems: [[Float]]?,
        dry: [[Float]],
        sampleRate: Int
    ) -> ReplayContaminationReason? {
        let count = dry[0].count
        let maxSilentFrames = Int(Self.maxSilenceSeconds * Double(sampleRate))
        var silentRun = 0
        var activeSamples = 0

        let left = dry[0]
        let right = dry[1]
        for i in 0..<count {
            let l = left[i]
            let r = right[i]
            guard l.isFinite, r.isFinite else { return .nonFiniteSamples }
            let peak = max(abs(l), abs(r))
            guard peak.isFinite else { return .nonFiniteSamples }
            guard peak < 1 else { return .clipping }
            if peak < Self.silencePeakThreshold {
                silentRun += 1
                if silentRun >= maxSilentFrames { return .prolongedSilence }
            } else {
                silentRun = 0
                activeSamples += 1
            }
        }
        if activeSamples == 0 {
            return .insufficientSignal
        }

        if let stems {
            for channel in stems {
                for sample in channel {
                    guard sample.isFinite else { return .nonFiniteSamples }
                }
            }
        }
        return nil
    }

    // MARK: - Storage & Manifest Persistence

    private nonisolated struct SegmentRecord: Codable, Sendable {
        var id: UUID
        var storageID: UUID
        var storageOffset: Int
        var startFrame: Int
        var frameCount: Int
        var status: ReplaySegmentStatus
        var capturedListenID: UUID
        var verifiedListenID: UUID?
        var bytes: Int64
        var createdAt: Date
        var verifiedAt: Date?

        var endFrame: Int { startFrame + frameCount }
        var range: Range<Int> { startFrame..<endFrame }

        var summary: ReplaySegmentSummary {
            ReplaySegmentSummary(
                id: id,
                startFrame: startFrame,
                frameCount: frameCount,
                status: status,
                capturedListenID: capturedListenID,
                verifiedListenID: verifiedListenID,
                bytes: bytes,
                createdAt: createdAt,
                verifiedAt: verifiedAt
            )
        }
    }

    private nonisolated struct RecordingManifest: Codable, Sendable {
        var version: Int
        var generation: UInt64
        var key: ReplaySegmentKey
        var segments: [SegmentRecord]
    }

    private nonisolated struct HygieneAbort: Error {
        var range: Range<Int>
        var reason: ReplayContaminationReason
    }

    private func validateKey(_ key: ReplaySegmentKey) throws {
        guard !key.source.isEmpty,
              !key.trackID.isEmpty,
              !key.model.isEmpty,
              !key.weights.isEmpty,
              !key.quality.isEmpty,
              (8_000...384_000).contains(key.sampleRate),
              (1...1024).contains(key.stemChannels)
        else {
            throw ReplaySegmentError.invalidKey("empty field or out-of-range audio format")
        }
    }

    private func recordingPrefix(for key: ReplaySegmentKey) -> String {
        "rec/\(key.storageHash)"
    }

    private func recordingDirectoryURL(for key: ReplaySegmentKey) -> URL {
        storageRoot.appendingPathComponent("rec", isDirectory: true)
            .appendingPathComponent(key.storageHash, isDirectory: true)
    }

    private func manifestSlotPath(for key: ReplaySegmentKey, slot: Int) -> String {
        "\(recordingPrefix(for: key))/manifest-\(slot)"
    }

    private func segmentPrefix(for key: ReplaySegmentKey, storageID: UUID) -> String {
        "\(recordingPrefix(for: key))/seg-\(storageID.uuidString)"
    }

    private func segmentStemsPath(for key: ReplaySegmentKey, storageID: UUID) -> String {
        "\(segmentPrefix(for: key, storageID: storageID))/stems"
    }

    private func segmentRefPath(for key: ReplaySegmentKey, storageID: UUID) -> String {
        "\(segmentPrefix(for: key, storageID: storageID))/ref"
    }

    private func segmentStereoPath(for key: ReplaySegmentKey, storageID: UUID) -> String {
        "\(segmentPrefix(for: key, storageID: storageID))/stereo"
    }

    private func writeSegmentFiles(
        for key: ReplaySegmentKey,
        storageID: UUID,
        stems: [[Float]],
        reference: ReplayMatcher.Reference,
        stereo: StereoProfile
    ) throws -> Int64 {
        let stemsPath = segmentStemsPath(for: key, storageID: storageID)
        let refPath = segmentRefPath(for: key, storageID: storageID)
        let stereoPath = segmentStereoPath(for: key, storageID: storageID)
        try vault.writeAudio(stems, to: stemsPath)
        try vault.write(reference.serialized(), to: refPath)
        try vault.write(stereo.encoded(), to: stereoPath)
        return directoryBytes(storageRoot.appendingPathComponent(segmentPrefix(for: key, storageID: storageID), isDirectory: true))
    }

    private func loadOrCreateManifest(for key: ReplaySegmentKey) throws -> RecordingManifest {
        if let existing = try loadManifest(for: key) {
            return existing
        }
        return RecordingManifest(version: Self.formatVersion, generation: 0, key: key, segments: [])
    }

    private func loadManifest(for key: ReplaySegmentKey) throws -> RecordingManifest? {
        let fm = FileManager.default
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970

        var found = false
        var best: RecordingManifest?
        var newer: Int?

        for slot in 0..<2 {
            let path = manifestSlotPath(for: key, slot: slot)
            let url = storageRoot.appendingPathComponent(path)
            guard fm.fileExists(atPath: url.path) else { continue }
            found = true
            guard let data = try? vault.read(path),
                  let manifest = try? decoder.decode(RecordingManifest.self, from: data)
            else { continue }
            guard manifest.version <= Self.formatVersion else {
                newer = manifest.version
                continue
            }
            guard manifest.generation % 2 == UInt64(slot), manifest.key == key else { continue }
            if manifest.generation > best?.generation ?? 0 {
                best = manifest
            }
        }
        if let newer { throw ReplaySegmentError.unsupportedVersion(newer) }
        if let best { return best }
        if found { throw ReplaySegmentError.manifestUnreadable }
        return nil
    }

    private func persistManifest(_ manifest: inout RecordingManifest) throws {
        let nextGeneration = manifest.generation &+ 1
        var updated = manifest
        updated.version = Self.formatVersion
        updated.generation = nextGeneration

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        let encoded = try encoder.encode(updated)
        try vault.write(encoded, to: manifestSlotPath(for: manifest.key, slot: Int(nextGeneration % 2)))
        manifest = updated
    }

    private func removeSegmentDirectory(for key: ReplaySegmentKey, storageID: UUID) {
        let url = storageRoot.appendingPathComponent(segmentPrefix(for: key, storageID: storageID), isDirectory: true)
        try? FileManager.default.removeItem(at: url)
    }

    private func sweepUnreferencedStorage(for key: ReplaySegmentKey, manifest: RecordingManifest) {
        let fm = FileManager.default
        let liveStorageIDs = Set(manifest.segments.map(\.storageID))
        let dir = recordingDirectoryURL(for: key)
        guard let children = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey]) else {
            return
        }
        for child in children {
            let name = child.lastPathComponent
            guard name.hasPrefix("seg-") else { continue }
            let uuidString = String(name.dropFirst(4))
            guard let id = UUID(uuidString: uuidString),
                  id.uuidString == uuidString,
                  !liveStorageIDs.contains(id)
            else { continue }
            try? fm.removeItem(at: child)
        }
    }

    private func directoryBytes(_ url: URL) -> Int64 {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
        guard let walker = fm.enumerator(at: url, includingPropertiesForKeys: keys) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in walker {
            guard let values = try? file.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true
            else { continue }
            total += Int64(values.fileSize ?? 0)
        }
        return total
    }

    // MARK: - Segment Interval Operations

    private func trimSegments(
        _ segments: [SegmentRecord],
        removing cut: Range<Int>,
        minFrames: Int,
        matching predicate: (SegmentRecord) -> Bool
    ) -> [SegmentRecord] {
        var out: [SegmentRecord] = []
        out.reserveCapacity(segments.count)
        for seg in segments {
            guard predicate(seg), seg.range.overlaps(cut) else {
                out.append(seg)
                continue
            }
            if seg.startFrame < cut.lowerBound {
                let leftCount = cut.lowerBound - seg.startFrame
                if leftCount >= minFrames {
                    var left = seg
                    left.id = UUID()
                    left.frameCount = leftCount
                    out.append(left)
                }
            }
            if seg.endFrame > cut.upperBound {
                let rightStart = cut.upperBound
                let rightCount = seg.endFrame - rightStart
                if rightCount >= minFrames {
                    var right = seg
                    right.id = UUID()
                    right.storageOffset += rightStart - seg.startFrame
                    right.startFrame = rightStart
                    right.frameCount = rightCount
                    out.append(right)
                }
            }
        }
        return out
    }

    private static func sorted(_ segments: [SegmentRecord]) -> [SegmentRecord] {
        segments.sorted {
            if $0.startFrame != $1.startFrame { return $0.startFrame < $1.startFrame }
            if $0.status != $1.status { return $0.status == .verified }
            return $0.createdAt < $1.createdAt
        }
    }

    private static func coalesce(_ ranges: [Range<Int>]) -> [Range<Int>] {
        let nonEmpty = ranges.filter { !$0.isEmpty }.sorted { $0.lowerBound < $1.lowerBound }
        var out: [Range<Int>] = []
        for r in nonEmpty {
            if let last = out.last, r.lowerBound <= last.upperBound {
                out[out.count - 1] = last.lowerBound..<max(last.upperBound, r.upperBound)
            } else {
                out.append(r)
            }
        }
        return out
    }

    private static func subtract(_ range: Range<Int>, removing cuts: [Range<Int>]) -> [Range<Int>] {
        guard !range.isEmpty else { return [] }
        var remaining: [Range<Int>] = []
        var cursor = range.lowerBound
        for cut in coalesce(cuts) {
            if cut.upperBound <= cursor { continue }
            if cut.lowerBound >= range.upperBound { break }
            if cut.lowerBound > cursor {
                remaining.append(cursor..<cut.lowerBound)
            }
            cursor = max(cursor, min(range.upperBound, cut.upperBound))
        }
        if cursor < range.upperBound {
            remaining.append(cursor..<range.upperBound)
        }
        return remaining
    }

    private static func intersect(_ range: Range<Int>, with intervals: [Range<Int>]) -> [Range<Int>] {
        var out: [Range<Int>] = []
        for interval in coalesce(intervals) {
            let lo = max(range.lowerBound, interval.lowerBound)
            let hi = min(range.upperBound, interval.upperBound)
            if lo < hi { out.append(lo..<hi) }
        }
        return out
    }

    private static func mixToMono(_ dry: [[Float]]) -> [Float] {
        let n = dry[0].count
        var mono = [Float](repeating: 0, count: n)
        let left = dry[0], right = dry[1]
        for i in 0..<n {
            mono[i] = (left[i] + right[i]) * 0.5
        }
        return mono
    }

    private static func median(_ values: [Float]) -> Float {
        let sorted = values.sorted()
        let mid = sorted.count / 2
        return sorted.count % 2 == 1 ? sorted[mid] : 0.5 * (sorted[mid - 1] + sorted[mid])
    }

    fileprivate static func spectrumWindowLength(for sampleRate: Double) -> Int {
        var length = 256
        while Double(length) < sampleRate * 0.04 { length *= 2 }
        return length
    }
}

// MARK: - Gain-Invariant Stereo Balance Profile

/// Compact per-hop gain-invariant stereo profile (`leftShare` and `sideShare`).
/// Complements `ReplayMatcher`'s mono verification by rejecting channel swaps, single-channel
/// dropouts, and anti-phase contamination while remaining strictly invariant to uniform volume gain.
private nonisolated struct StereoProfile: Sendable {
    private static let magic: UInt32 = 0x5350_5250 // "PRPS" little-endian
    private static let version: UInt16 = 1

    let hop: Int
    let frameCount: Int
    /// Encoded per hop: 255 = inactive/silent, 0...254 = quantized ratio in [0, 1].
    let leftShare: [UInt8]
    let sideShare: [UInt8]

    init(dry: [[Float]], sampleRate: Double) {
        let window = ReplaySegmentStore.spectrumWindowLength(for: sampleRate)
        let hop = window / 4
        let n = dry[0].count
        let hopCount = n / hop
        var leftShare = [UInt8](repeating: 255, count: hopCount)
        var sideShare = [UInt8](repeating: 255, count: hopCount)
        let floor: Float = 1e-8 * Float(hop)

        let l = dry[0], r = dry[1]
        for h in 0..<hopCount {
            let start = h * hop
            let end = start + hop
            let metrics = Self.hopMetrics(left: l, right: r, range: start..<end)
            if metrics.total > floor {
                leftShare[h] = Self.quantize(metrics.leftShare)
                sideShare[h] = Self.quantize(metrics.sideShare)
            }
        }
        self.hop = hop
        self.frameCount = n
        self.leftShare = leftShare
        self.sideShare = sideShare
    }

    func matches(
        dry: [[Float]],
        localOffset: Int,
        maxMedianDiff: Float,
        maxHopDiff: Float
    ) -> Bool {
        let n = dry[0].count
        guard localOffset >= 0, localOffset + n <= frameCount, hop > 0 else { return false }
        let firstHop = (localOffset + hop - 1) / hop
        let endHop = min(leftShare.count, (localOffset + n) / hop)
        guard firstHop < endHop else { return true }

        let floor: Float = 1e-8 * Float(hop)
        let l = dry[0], r = dry[1]

        struct HopSample {
            var hopIndex: Int
            var total: Float
            var leftShare: Float
            var sideShare: Float
        }

        var measured: [HopSample] = []
        measured.reserveCapacity(endHop - firstHop)
        var maxTotal: Float = 0

        for h in firstHop..<endHop {
            guard leftShare[h] != 255, sideShare[h] != 255 else { continue }
            let qStart = h * hop - localOffset
            let m = Self.hopMetrics(left: l, right: r, range: qStart..<(qStart + hop))
            guard m.total > floor else { continue }
            if m.total > maxTotal { maxTotal = m.total }
            measured.append(HopSample(hopIndex: h, total: m.total, leftShare: m.leftShare, sideShare: m.sideShare))
        }

        guard !measured.isEmpty else { return true }
        // Ignore hops more than 35 dB below the slice's loudest hop.
        let energyGate = max(floor, maxTotal * 3.162e-4)
        var diffs: [Float] = []
        diffs.reserveCapacity(measured.count)
        var severeViolations = 0

        for sample in measured where sample.total >= energyGate {
            let refLeft = Self.dequantize(leftShare[sample.hopIndex])
            let refSide = Self.dequantize(sideShare[sample.hopIndex])
            let diff = max(abs(sample.leftShare - refLeft), abs(sample.sideShare - refSide))
            diffs.append(diff)
            if diff > maxHopDiff { severeViolations += 1 }
        }
        guard !diffs.isEmpty else { return true }

        diffs.sort()
        let mid = diffs.count / 2
        let medianDiff = diffs.count % 2 == 1 ? diffs[mid] : 0.5 * (diffs[mid - 1] + diffs[mid])
        let p90Diff = diffs[min(diffs.count - 1, Int(Float(diffs.count - 1) * 0.9))]
        return medianDiff <= maxMedianDiff && p90Diff <= maxHopDiff && severeViolations <= max(1, diffs.count / 20)
    }

    func encoded() -> Data {
        var data = Data(capacity: 4 + 2 + 2 + 4 + 8 + 4 + leftShare.count * 2)
        func put<T: FixedWidthInteger>(_ v: T) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        put(Self.magic)
        put(Self.version)
        put(UInt16(0))
        put(UInt32(hop))
        put(Int64(frameCount))
        put(UInt32(leftShare.count))
        data.append(contentsOf: leftShare)
        data.append(contentsOf: sideShare)
        return data
    }

    init(decoding data: Data) throws {
        var cursor = data.startIndex
        func take<T: FixedWidthInteger>(_: T.Type) throws -> T {
            let size = MemoryLayout<T>.size
            guard data.endIndex - cursor >= size else { throw ReplayVaultError.corrupt("stereo profile truncated") }
            var value = T.zero
            withUnsafeMutableBytes(of: &value) { _ = data.copyBytes(to: $0, from: cursor..<(cursor + size)) }
            cursor += size
            return T(littleEndian: value)
        }
        guard try take(UInt32.self) == Self.magic else { throw ReplayVaultError.corrupt("stereo magic") }
        guard try take(UInt16.self) == Self.version else { throw ReplayVaultError.corrupt("stereo version") }
        _ = try take(UInt16.self)
        let hop = Int(try take(UInt32.self))
        let frameCount = Int(try take(Int64.self))
        let hopCount = Int(try take(UInt32.self))
        guard hop > 0, frameCount >= 0, hopCount == frameCount / hop,
              data.endIndex - cursor == hopCount * 2
        else { throw ReplayVaultError.corrupt("stereo header mismatch") }
        let left = Array(data[cursor..<(cursor + hopCount)])
        cursor += hopCount
        let side = Array(data[cursor..<(cursor + hopCount)])
        self.hop = hop
        self.frameCount = frameCount
        self.leftShare = left
        self.sideShare = side
    }

    private static func hopMetrics(
        left: [Float],
        right: [Float],
        range: Range<Int>
    ) -> (total: Float, leftShare: Float, sideShare: Float) {
        var eL: Float = 0
        var eR: Float = 0
        var eMid: Float = 0
        var eSide: Float = 0
        for i in range {
            let l = left[i]
            let r = right[i]
            let mid = (l + r) * 0.5
            let side = (l - r) * 0.5
            eL += l * l
            eR += r * r
            eMid += mid * mid
            eSide += side * side
        }
        let total = eL + eR
        let ms = eMid + eSide
        let leftShare = total > 0 ? eL / total : 0.5
        let sideShare = ms > 0 ? eSide / ms : 0
        return (total, leftShare, sideShare)
    }

    private static func quantize(_ value: Float) -> UInt8 {
        UInt8(max(0, min(254, (value * 254).rounded())))
    }

    private static func dequantize(_ byte: UInt8) -> Float {
        Float(byte) / 254
    }
}
