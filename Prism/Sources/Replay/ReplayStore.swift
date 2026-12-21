import Foundation
import OSLog
import Synchronization
#if PRISM_LOCAL_ENCLAVE && PRISM_REPLAY
import StemSeparation
#endif

/// The directory name is stable because the vault authenticates each relative path.
/// Only the catalog commit makes a staged recording visible to readers.
nonisolated final class ReplayStore: @unchecked Sendable {
    #if PRISM_PLAYER_PROBE
    static let shared = ReplayStore(root: FileManager.default.temporaryDirectory.appending(path: PlayerProbe.service))
    #elseif PRISM_LOCAL_ENCLAVE && PRISM_REPLAY
    #if PRISM_REPLAY_AUDIT
    // A validation run must never migrate the user's catalog. Match the probe's
    // isolated namespace so its cleanup command can remove the test key too.
    private static let auditService: String? = {
        let args = CommandLine.arguments
        guard let flag = args.firstIndex(of: "--audit-cache") else { return nil }
        guard args.indices.contains(flag + 1), let id = UUID(uuidString: args[flag + 1])
        else { preconditionFailure("Expected a test cache UUID") }
        return "dev.lospi.Prism.Probe." + id.uuidString
    }()
    static let shared = ReplayStore(root: auditService.map { FileManager.default.temporaryDirectory.appending(path: $0) }
        ?? URL.cachesDirectory.appending(path: "Prism/LocalEnclave-v1"))
    #else
    static let shared = ReplayStore(root: URL.cachesDirectory.appending(path: "Prism/LocalEnclave-v1"))
    #endif
    #else
    static let shared = ReplayStore(root: URL.cachesDirectory.appending(path: "Prism/Replay-v1"))
    #endif
    let root: URL
    let queue = DispatchQueue(label: "Prism.replay.store", qos: .utility)
    private var opened: (ReplayVault, ReplayCatalog)?
    private var active: [UUID: ReplayEntry] = [:]
    private var lastMaintenance = Date.distantPast

    private let supplied: ReplayVault?
    init(root: URL, vault: ReplayVault? = nil) {
        self.root = root
        self.supplied = vault
    }

    func open() throws -> (ReplayVault, ReplayCatalog) {
        dispatchPrecondition(condition: .onQueue(queue))
        if let opened { return opened }
        let vault: ReplayVault
        #if PRISM_LOCAL_ENCLAVE && PRISM_REPLAY
        if self === Self.shared {
            #if PRISM_PLAYER_PROBE
            let service = PlayerProbe.service
            #elseif PRISM_REPLAY_AUDIT
            let service = Self.auditService ?? ((Bundle.main.bundleIdentifier ?? "dev.lospi.Prism") + ".LocalAudio")
            #else
            let service = (Bundle.main.bundleIdentifier ?? "dev.lospi.Prism") + ".LocalAudio"
            #endif
            vault = try ReplayEnclave(service: service).open(root: root)
        } else {
            vault = try supplied ?? ReplayVault(root: root)
        }
        #else
        vault = try supplied ?? ReplayVault(root: root)
        #endif
        let catalog: ReplayCatalog
        #if PRISM_LOCAL_ENCLAVE && PRISM_REPLAY
        if self === Self.shared {
            // Digest each installed model at most once, and only if there is a legacy version to validate.
            var installed: [String: String?] = [:]
            catalog = try ReplayCatalog(root: root, vault: vault) { entry in
                let weights: URL
                let channels: Int
                switch entry.model {
                case SeparationModel.roformer.rawValue:
                    weights = ModelLocation.sw
                    channels = BSRoformerConfig.sw.instruments.count * 2
                case SeparationModel.instHQ3.rawValue:
                    weights = ModelLocation.hq3
                    channels = 4
                default:
                    return false
                }
                if installed[entry.model] == nil {
                    do { installed[entry.model] = .some(try ModelLocation.sha256(of: weights)) }
                    catch CocoaError.fileNoSuchFile { installed[entry.model] = .some(nil) }
                    catch CocoaError.fileReadNoSuchFile { installed[entry.model] = .some(nil) }
                }
                if let expected = installed[entry.model] ?? nil, entry.weights != expected { return false }
                return try Self.validateRecording(entry, vault: vault, channels: channels)
            }
        } else {
            catalog = try ReplayCatalog(root: root, vault: vault)
        }
        #else
        catalog = try ReplayCatalog(root: root, vault: vault)
        #endif
        opened = (vault, catalog)
        return (vault, catalog)
    }

    #if PRISM_LOCAL_ENCLAVE && PRISM_REPLAY
    private static func validateRecording(_ entry: ReplayEntry, vault: ReplayVault, channels: Int) throws -> Bool {
        do {
            _ = try ReplayReader(entry: entry, vault: vault, channels: channels)
            let prefix = entry.id.uuidString + "/"
            let index = try JSONDecoder().decode(ReplayIndex.self, from: vault.read(prefix + "index"))
            for (offset, end) in zip(index.offsets, index.offsets.dropFirst() + [index.frames]) {
                let audio = try vault.audioInfo(prefix + String(offset))
                guard audio.channels == channels, audio.frames == end - offset else { return false }
            }
            return true
        } catch let error as ReplayVaultError {
            switch error {
            case .notFound, .unsupportedFormat, .corrupt, .authenticationFailed: return false
            default: throw error
            }
        } catch is DecodingError {
            return false
        } catch is ReplayMatcher.Reference.DecodingError {
            return false
        } catch is ReplayError {
            return false
        }
    }
    #endif

    func maintain(limit: Int64, force: Bool = false) throws {
        dispatchPrecondition(condition: .onQueue(queue))
        guard active.isEmpty, force || Date().timeIntervalSince(lastMaintenance) > 900 else { return }
        try open().1.maintain(limit: limit)
        lastMaintenance = Date()
    }

    func stage(_ entry: ReplayEntry) { active[entry.id] = entry }
    func isActive(_ id: UUID) -> Bool { active[id] != nil }

    /// Only for a user-confirmed full deletion. This store owns its entire
    /// directory. Deletion must also work after key loss or manifest damage.
    func deleteAll() throws {
        dispatchPrecondition(condition: .onQueue(queue))
        invalidate(source: nil)
        opened = nil
        lastMaintenance = .distantPast
        do { try FileManager.default.removeItem(at: root) }
        catch CocoaError.fileNoSuchFile { return }
    }

    func invalidate(source: String?) {
        dispatchPrecondition(condition: .onQueue(queue))
        for (id, owner) in active where source == nil || owner.source == source {
            finish(id, committed: false)
        }
    }

    func invalidate(model: String) {
        dispatchPrecondition(condition: .onQueue(queue))
        for (id, owner) in active where owner.model == model {
            finish(id, committed: false)
        }
    }

    func finish(_ id: UUID, committed: Bool) {
        active.removeValue(forKey: id)
        if !committed { try? FileManager.default.removeItem(at: root.appending(path: id.uuidString)) }
    }
}

nonisolated struct ReplayIndex: Codable {
    var offsets: [Int] = []
    var channels = 0
    var frames = 0
    static let rate = 44_100
    static let chunk = 22_050
}

nonisolated enum ReplayError: Error {
    case incomplete, capacity, invalid, ambiguous
}

nonisolated enum ServiceCaptureOutcome: String {
    case refused, invalidated, incomplete, overloaded, committed
    case clippedInput, excessiveResampledPeak, nonfiniteAudio, malformedAudio, prolongedSilence
    case lowDisk, cacheLimit, excluded, vaultUnavailable, diskWriteFailed, commitFailed

    private static let logger = Logger(subsystem: "com.mattfalconer.Prism", category: "capture")

    func log() {
        Self.logger.notice("Service replay capture: \(self.rawValue, privacy: .public)")
    }
}

nonisolated func captureDiagnostic(_ message: @autoclosure () -> String) {
    #if PRISM_PLAYER_PROBE
    print("CaptureDiag", message())
    #endif
}

/// Capture runs behind the separator. Refuse overload rather than holding unbounded audio.
nonisolated final class ReplayCapture: @unchecked Sendable {
    private let store: ReplayStore
    private let entry: ReplayEntry
    private var isService: Bool { ReplayEntry.serviceSources.contains(entry.source) }
    private let replacing: UUID?
    private let rebuilding: Bool
    private let limit: Int64
    private let backlog = DispatchSemaphore(value: 3)
    private let cancellation = Mutex<ServiceCaptureOutcome?>(nil)
    private var cancellationOutcome: ServiceCaptureOutcome? { cancellation.withLock { $0 } }
    private var index = ReplayIndex()
    private var silence = 0
    private var reference = ReplayMatcher.Reference.Builder()
    private var bytes: Int64 = 0
    private var processingSeconds = 0.0
    private var closed = false
    private let canPublish: @Sendable () -> Bool

    init(store: ReplayStore, entry: ReplayEntry, replacing: UUID?, limit: Int64, rebuilding: Bool = false,
         canPublish: @escaping @Sendable () -> Bool = { true }) {
        self.canPublish = canPublish
        self.store = store
        self.entry = entry
        self.replacing = replacing
        self.rebuilding = rebuilding
        self.limit = limit
        store.queue.async { store.stage(entry) }
    }

    func append(_ block: [[Float]], elapsed: Double = 0, checkedDeviceInput: Bool = false) {
        guard cancellationOutcome == nil, backlog.wait(timeout: .now()) == .success else {
            if !isService { captureDiagnostic("writer cancelled or overloaded") }
            cancel(outcome: .overloaded)
            return
        }
        store.queue.async { [self] in
            defer { backlog.signal() }
            guard !closed, cancellationOutcome == nil, store.isActive(entry.id) else { return }
            if elapsed.isFinite && elapsed > 0 { processingSeconds += elapsed }
            var outcome = ServiceCaptureOutcome.malformedAudio
            do { try write(block, checkedDeviceInput: checkedDeviceInput && isService, outcome: &outcome) } catch {
                if !isService { captureDiagnostic("writer frame=\(index.frames) error=\(error)") }
                cancel(outcome: outcome)
            }
        }
    }

    private func write(_ block: [[Float]], checkedDeviceInput: Bool, outcome: inout ServiceCaptureOutcome) throws {
        guard let count = block.first?.count, count > 0, block.count >= 4,
              block.count.isMultiple(of: 2), block.allSatisfy({ $0.count == count }),
              index.channels == 0 || index.channels == block.count - 2 else { throw ReplayError.invalid }
        outcome = .vaultUnavailable
        let (vault, catalog) = try store.open()
        outcome = .excluded
        guard !catalog.excluded(source: entry.source, trackID: entry.trackID) else { throw ReplayError.invalid }
        let pinned = catalog.entries.reduce(Int64(0)) { used, item in
            used + (item.pinned && item.id != replacing ? item.bytes : 0)
        }
        outcome = .cacheLimit
        guard pinned < limit, bytes < limit - pinned else { throw ReplayError.capacity }
        index.channels = block.count - 2
        // Only a service whose original device samples were checked may
        // retain intersample overshoot. Keep about 3 dB of Float headroom.
        let peakLimit: Float = checkedDeviceInput ? Float(2).squareRoot() : 1
        let left = block[index.channels], right = block[index.channels + 1]
        let end = min(count, entry.frames - index.frames)
        outcome = .incomplete
        guard end > 0 else { throw ReplayError.incomplete }
        for start in stride(from: 0, to: end, by: ReplayIndex.chunk) {
            guard cancellationOutcome == nil else { throw ReplayError.incomplete }
            let range = start..<min(end, start + ReplayIndex.chunk)
            for i in range {
                guard left[i].isFinite, right[i].isFinite else {
                    outcome = .nonfiniteAudio
                    throw ReplayError.invalid
                }
                let peak = max(abs(left[i]), abs(right[i]))
                guard peak < peakLimit else {
                    outcome = checkedDeviceInput ? .excessiveResampledPeak : .clippedInput
                    throw ReplayError.invalid
                }
                silence = peak < 1e-7 ? silence + 1 : 0
                guard silence < ReplayIndex.rate * 5 else {
                    outcome = .prolongedSilence
                    throw ReplayError.incomplete
                }
                reference.append((left[i] + right[i]) * 0.5)
            }
            let path = entry.id.uuidString + "/" + String(index.frames)
            let audio = block.dropLast(2).map { Array($0[range]) }
            outcome = .nonfiniteAudio
            guard audio.allSatisfy({ $0.allSatisfy(\.isFinite) }) else { throw ReplayError.invalid }
            outcome = .lowDisk
            let free = try store.root.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
            guard let free, free > 512_000_000 else { throw ReplayError.capacity }
            outcome = .diskWriteFailed
            try vault.writeAudio(audio, to: path)
            if replacing != nil || rebuilding {
                guard try vault.readAudio(path) == audio else { throw ReplayError.invalid }
            }
            bytes += Int64(try store.root.appending(path: path).resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
            outcome = .cacheLimit
            guard bytes <= limit - pinned else { throw ReplayError.capacity }
            index.offsets.append(index.frames)
            index.frames += range.count
        }
    }

    var failure: ServiceCaptureOutcome? { cancellationOutcome }

    func cancel(outcome: ServiceCaptureOutcome = .invalidated) {
        let didCancel = cancellation.withLock { pending in
            guard pending == nil else { return false }
            pending = outcome
            return true
        }
        guard didCancel else { return }
        store.queue.async { [self] in
            guard !closed else { return }
            closed = true
            if isService { outcome.log() }
            store.finish(entry.id, committed: false)
        }
    }

    func complete(_ report: @escaping @Sendable (Bool) -> Void) {
        finalize(verifiedService: false, report)
    }

    /// Caller has verified both transport boundaries and continuous input.
    func completeService(_ report: @escaping @Sendable (Bool) -> Void) {
        guard ReplayEntry.serviceSources.contains(entry.source), entry.frames >= 3 * ReplayIndex.rate
        else { cancel(outcome: .incomplete); report(false); return }
        finalize(verifiedService: true, report)
    }

    private func finalize(verifiedService: Bool, _ report: @escaping @Sendable (Bool) -> Void) {
        store.queue.async { [self] in
            guard !closed else {
                if !isService { captureDiagnostic("writer closed") }
                report(false)
                return
            }
            closed = true
            var committed = false
            var outcome = ServiceCaptureOutcome.invalidated
            defer {
                if isService { (committed ? outcome : cancellationOutcome ?? outcome).log() }
                else if !committed {
                    captureDiagnostic("commit failed frames=\(index.frames) expected=\(entry.frames)")
                }
                store.finish(entry.id, committed: committed)
                report(committed)
            }
            guard store.isActive(entry.id), cancellationOutcome == nil else { return }
            outcome = .incomplete
            guard index.frames == entry.frames else { return }
            do {
                outcome = .vaultUnavailable
                let (vault, catalog) = try store.open()
                outcome = .diskWriteFailed
                let prefix = entry.id.uuidString + "/"
                let fingerprint = reference.finish()
                try vault.write(JSONEncoder().encode(index), to: prefix + "index")
                try vault.write(fingerprint.serialized(), to: prefix + "reference")
                reference = .init()
                outcome = .invalidated
                guard cancellationOutcome == nil else { return }
                outcome = .excluded
                guard !catalog.excluded(source: entry.source, trackID: entry.trackID) else { return }
                var measured = entry
                if verifiedService { measured.completeTrackFrames = index.frames }
                measured.processingSeconds = processingSeconds
                outcome = .commitFailed
                if replacing != nil || rebuilding {
                    _ = try ReplayReader(entry: measured, vault: vault, channels: index.channels)
                }
                outcome = .invalidated
                guard cancellationOutcome == nil, canPublish() else { throw ReplayError.incomplete }
                outcome = .commitFailed
                try catalog.commit(measured, replacing: replacing, limit: limit, rebuilding: rebuilding)
                committed = true
                outcome = .committed
            } catch {
                if outcome == .commitFailed, case ReplayError.capacity = error { outcome = .cacheLimit }
                if !isService { captureDiagnostic("commit error=\(error)") }
            }
        }
    }
}
