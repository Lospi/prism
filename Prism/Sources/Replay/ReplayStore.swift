import Foundation
import Synchronization

/// The directory name is stable because the vault authenticates each relative path.
/// Only the catalog commit makes a staged recording visible to readers.
nonisolated final class ReplayStore: @unchecked Sendable {
    #if PRISM_PLAYER_PROBE
    static let shared = ReplayStore(root: FileManager.default.temporaryDirectory.appending(path: PlayerProbe.service))
    #elseif PRISM_LOCAL_ENCLAVE && PRISM_REPLAY
    static let shared = ReplayStore(root: URL.cachesDirectory.appending(path: "Prism/LocalEnclave-v1"))
    #else
    static let shared = ReplayStore(root: URL.cachesDirectory.appending(path: "Prism/Replay-v1"))
    #endif
    let root: URL
    let queue = DispatchQueue(label: "Prism.replay.store", qos: .utility)
    private var opened: (ReplayVault, ReplayCatalog)?
    // Only the latest local import may write or remove resume data.
    var resumeOwner: UUID?
    var resumeRoot: URL { root.appending(path: "local-resume") }
    func clearResume() throws {
        dispatchPrecondition(condition: .onQueue(queue))
        resumeOwner = nil
        do { try FileManager.default.removeItem(at: resumeRoot) }
        catch CocoaError.fileNoSuchFile { return }
    }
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
        let catalog = try ReplayCatalog(root: root, vault: vault)
        opened = (vault, catalog)
        return (vault, catalog)
    }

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
        if source == nil || source == "local" { resumeOwner = nil }
        for (id, owner) in active where source == nil || owner.source == source {
            finish(id, committed: false)
        }
    }

    func invalidate(model: String) {
        dispatchPrecondition(condition: .onQueue(queue))
        for (id, owner) in active where owner.model == model {
            finish(id, committed: false)
        }
        // v1 journals predate per-model clearing. Their model is not disclosed.
        if let files = try? FileManager.default.contentsOfDirectory(at: resumeRoot, includingPropertiesForKeys: nil),
           files.contains(where: { $0.lastPathComponent.hasPrefix("v1-") || $0.lastPathComponent.hasPrefix("v2-" + model + "-") }) {
            try? clearResume()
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

nonisolated func captureDiagnostic(_ message: @autoclosure () -> String) {
    #if PRISM_PLAYER_PROBE
    print("CaptureDiag", message())
    #endif
}

/// Capture runs behind the separator. Refuse overload rather than holding unbounded audio.
nonisolated final class ReplayCapture: @unchecked Sendable {
    private let store: ReplayStore
    private let entry: ReplayEntry
    private let replacing: UUID?
    private let limit: Int64
    private let backlog = DispatchSemaphore(value: 3)
    private let cancelled = Atomic(false)
    private var index = ReplayIndex()
    private var silence = 0
    private var reference = ReplayMatcher.Reference.Builder()
    private var bytes: Int64 = 0
    private var processingSeconds = 0.0
    private var closed = false
    private let canPublish: @Sendable () -> Bool

    init(store: ReplayStore, entry: ReplayEntry, replacing: UUID?, limit: Int64,
         canPublish: @escaping @Sendable () -> Bool = { true }) {
        self.canPublish = canPublish
        self.store = store
        self.entry = entry
        self.replacing = replacing
        self.limit = limit
        store.queue.async { store.stage(entry) }
    }

    func append(_ block: [[Float]], elapsed: Double = 0) {
        guard !cancelled.load(ordering: .acquiring), backlog.wait(timeout: .now()) == .success else {
            captureDiagnostic("writer cancelled or overloaded")
            cancel()
            return
        }
        store.queue.async { [self] in
            defer { backlog.signal() }
            guard !closed, !cancelled.load(ordering: .acquiring), store.isActive(entry.id) else { return }
            if elapsed.isFinite && elapsed > 0 { processingSeconds += elapsed }
            do { try write(block) } catch {
                captureDiagnostic("writer frame=\(index.frames) error=\(error)")
                cancel()
            }
        }
    }

    private func write(_ block: [[Float]]) throws {
        guard let count = block.first?.count, count > 0, block.count >= 4,
              block.count.isMultiple(of: 2), block.allSatisfy({ $0.count == count }),
              index.channels == 0 || index.channels == block.count - 2 else { throw ReplayError.invalid }
        let (vault, catalog) = try store.open()
        guard !catalog.excluded(source: entry.source, trackID: entry.trackID) else { throw ReplayError.invalid }
        let pinned = catalog.entries.reduce(Int64(0)) { used, item in
            used + (item.pinned && item.id != replacing ? item.bytes : 0)
        }
        guard pinned < limit, bytes < limit - pinned else { throw ReplayError.capacity }
        index.channels = block.count - 2
        let left = block[index.channels], right = block[index.channels + 1]
        let end = min(count, entry.frames - index.frames)
        guard end > 0 else { throw ReplayError.incomplete }
        for start in stride(from: 0, to: end, by: ReplayIndex.chunk) {
            guard !cancelled.load(ordering: .acquiring) else { throw ReplayError.incomplete }
            let range = start..<min(end, start + ReplayIndex.chunk)
            for i in range {
                guard left[i].isFinite, right[i].isFinite else { throw ReplayError.invalid }
                let peak = max(abs(left[i]), abs(right[i]))
                guard peak.isFinite, peak < 1 else { throw ReplayError.invalid }
                silence = peak < 1e-7 ? silence + 1 : 0
                guard silence < ReplayIndex.rate * 5 else { throw ReplayError.incomplete }
                reference.append((left[i] + right[i]) * 0.5)
            }
            let path = entry.id.uuidString + "/" + String(index.frames)
            let audio = block.dropLast(2).map { Array($0[range]) }
            guard audio.allSatisfy({ $0.allSatisfy(\.isFinite) }) else { throw ReplayError.invalid }
            let free = try store.root.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
            guard let free, free > 512_000_000 else { throw ReplayError.capacity }
            try vault.writeAudio(audio, to: path)
            if replacing != nil {
                guard try vault.readAudio(path) == audio else { throw ReplayError.invalid }
            }
            bytes += Int64(try store.root.appending(path: path).resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
            guard bytes <= limit - pinned else { throw ReplayError.capacity }
            index.offsets.append(index.frames)
            index.frames += range.count
        }
    }

    func cancel() {
        guard !cancelled.exchange(true, ordering: .acquiringAndReleasing) else { return }
        store.queue.async { [self] in
            guard !closed else { return }
            closed = true
            store.finish(entry.id, committed: false)
        }
    }

    func complete(_ report: @escaping @Sendable (Bool) -> Void) {
        finalize(listenedFrames: nil, report)
    }

    // Service entries cover only the observed interval. Never synthesize a
    // decoder boundary or count the advertised duration as captured audio.
    func completeInterval(_ frames: Int, report: @escaping @Sendable (Bool) -> Void) {
        guard ["com.apple.Music", "com.spotify.client"].contains(entry.source),
              frames >= ReplayIndex.rate * 3, frames <= entry.frames else {
            cancel()
            report(false)
            return
        }
        finalize(listenedFrames: frames, report)
    }

    private func finalize(listenedFrames: Int?, _ report: @escaping @Sendable (Bool) -> Void) {
        store.queue.async { [self] in
            guard !closed else { captureDiagnostic("writer closed"); report(false); return }
            closed = true
            var committed = false
            defer {
                if !committed {
                    captureDiagnostic("commit failed frames=\(index.frames) expected=\(listenedFrames ?? entry.frames)")
                }
                store.finish(entry.id, committed: committed)
                report(committed)
            }
            guard store.isActive(entry.id), index.frames == (listenedFrames ?? entry.frames), !cancelled.load(ordering: .acquiring) else { return }
            do {
                let (vault, catalog) = try store.open()
                let prefix = entry.id.uuidString + "/"
                let fingerprint = reference.finish()
                try vault.write(JSONEncoder().encode(index), to: prefix + "index")
                try vault.write(fingerprint.serialized(), to: prefix + "reference")
                reference = .init()
                guard !cancelled.load(ordering: .acquiring),
                      !catalog.excluded(source: entry.source, trackID: entry.trackID) else { return }
                var measured = entry
                measured.frames = index.frames
                measured.processingSeconds = processingSeconds
                if replacing != nil {
                    _ = try ReplayReader(entry: measured, vault: vault, channels: index.channels)
                }
                guard !cancelled.load(ordering: .acquiring), canPublish() else { throw ReplayError.incomplete }
                try catalog.commit(measured, replacing: replacing, limit: limit)
                committed = true
            } catch { captureDiagnostic("commit error=\(error)") }
        }
    }
}
