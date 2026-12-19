import Foundation

/// One cached recording: complete stems from a clean pass of one track, stored under `root/<id.uuidString>/`.
nonisolated struct ReplayEntry: Codable, Identifiable, Sendable {
    /// Subscription sources whose cached stems expire on a fixed lifetime from creation.
    static let serviceSources: Set<String> = ["com.apple.Music", "com.spotify.client"]
    /// Fixed retention window for subscription service entries, measured from `createdAt`.
    static let serviceLifetime: TimeInterval = 7 * 24 * 60 * 60

    var id: UUID
    var source: String
    var trackID: String
    var title: String
    var artist: String
    var model: String
    var weights: String
    var quality: String
    var frames: Int
    /// Measured first-pass separator time, used to estimate savings on later listens.
    var processingSeconds: Double? = nil
    var pinned: Bool = false
    /// Bytes on disk. The catalog measures the entry's directory and overwrites whatever the caller passed.
    var bytes: Int64 = 0
    var lastPlayed: Date = Date()
    /// Creation time of this cached entry. Immutable on touches; nil indicates a legacy entry without a recorded creation time.
    var createdAt: Date? = Date()

    /// Whether this entry has exceeded its fixed lifetime at `date`.
    /// Applies only to `com.apple.Music` and `com.spotify.client` (including pinned entries);
    /// legacy service entries without a recorded creation time are treated as expired.
    func isExpired(at date: Date = Date()) -> Bool {
        guard Self.serviceSources.contains(source) else { return false }
        guard let createdAt else { return true }
        let age = date.timeIntervalSince(createdAt)
        guard age.isFinite else { return true }
        return age >= Self.serviceLifetime
    }
}

nonisolated enum ReplayCatalogError: Error, Equatable, Sendable {
    /// No manifest slot could be authenticated and decoded. Nothing was deleted; the caller decides whether to retry or wipe.
    case manifestUnreadable
    /// The manifest was written by a newer format this build cannot interpret.
    case unsupportedVersion(Int)
    case notFound(UUID)
    case duplicate(UUID)
    /// `replacing` must name a different entry of the same source, track and model.
    case invalidReplacement(UUID)
    case excluded(source: String, trackID: String)
    /// Nothing was staged under `root/<id>/` before commit.
    case missingData(UUID)
    /// Pins (and the new entry) leave no room under the limit. Writes should stay suspended.
    case insufficientSpace(required: Int64, limit: Int64)
}

/// The persistent index of Instant Replay entries, their pins, eviction order and "Never Cache" exclusions.
///
/// Storage lifecycle:
/// - The caller stages every file of a new entry under `root/<id>/` through the vault, then calls `commit`.
///   Until `commit` succeeds the directory is a staged write that the manifest does not reference.
/// - `commit` promotes by publishing a new manifest. Paths are authenticated by the vault, so nothing is ever renamed:
///   an upgrade is a new id, and the replaced entry's directory is deleted only after the manifest no longer names it.
///   A crash at any point leaves either the old manifest (last good entry intact, staged dir orphaned) or the new one
///   (old dir orphaned). `maintain` sweeps orphans at idle.
/// - The manifest is encrypted by the vault and written to two alternating slots with a generation counter, so a torn
///   write can only damage the slot being written while the other still holds the previous generation.
///
/// Not thread-safe: the owner calls it from one serial queue. `root` must be the vault's root.
nonisolated final class ReplayCatalog {
    private(set) var entries: [ReplayEntry]

    private var deferredPins: [DeferredPin] = []

    private let root: URL
    private let vault: ReplayVault
    private let fileManager = FileManager.default
    private var exclusions: Set<Exclusion>
    private var generation: UInt64

    private static let formatVersion = 1
    private static let manifestDirectory = "catalog"
    private static func slotPath(_ generation: UInt64) -> String { "\(manifestDirectory)/manifest-\(generation % 2)" }

    init(root: URL, vault: ReplayVault) throws {
        self.root = root.standardizedFileURL
        self.vault = vault
        try fileManager.createDirectory(at: self.root.appendingPathComponent(Self.manifestDirectory), withIntermediateDirectories: true)
        Self.excludeFromBackup(self.root)

        let manifest = try Self.loadManifest(root: self.root, vault: vault, fileManager: fileManager)
        generation = manifest?.generation ?? 0
        exclusions = Set(manifest?.exclusions ?? [])

        // Old catalogs included unfinished output alongside readable versions.
        // Retain the source and any preexisting target, even if replacement was requested.
        let legacy = manifest?.migrations ?? []
        let originals = Set(legacy.map(\.entryID) + legacy.compactMap(\.pendingReplacement))
        let staged = Set(legacy.compactMap(\.pendingDestination)).subtracting(originals)
        let now = Date()
        var seen = Set<UUID>()
        let loaded = manifest?.entries ?? []
        let unique = loaded.filter { seen.insert($0.id).inserted }
        var kept: [ReplayEntry] = []
        var discarded: [UUID] = []
        for entry in unique {
            if staged.contains(entry.id) || entry.isExpired(at: now) {
                discarded.append(entry.id)
            } else if Self.isDirectory(self.root.appendingPathComponent(entry.id.uuidString), fileManager) {
                kept.append(entry)
            }
        }
        entries = kept
        deferredPins = manifest?.deferredPins ?? []
        if !legacy.isEmpty || !discarded.isEmpty || deferredPins.contains(where: { $0.expired(at: now) }) {
            try persist(entries: kept, exclusions: exclusions)
            discarded.forEach(removeDirectory)
            // A previous generation must not resurrect expired service history or pending work.
            try persist(entries: entries, exclusions: exclusions)
        } else if kept.count != loaded.count {
            try persist(entries: kept, exclusions: exclusions)
        }
    }

    // MARK: Promotion

    /// Promotes the staged directory `root/<entry.id>/` into the catalog, evicting least recently played unpinned entries
    /// to fit `limit`. When `replacing` is given, that entry is superseded atomically and its pin carries over.
    /// On failure the catalog is unchanged; the staged directory is discarded unless it belongs to an existing entry.
    func commit(_ entry: ReplayEntry, replacing: UUID?, limit: Int64) throws {
        guard index(of: entry.id) == nil else { throw ReplayCatalogError.duplicate(entry.id) }
        do {
            try promote(entry, replacing: replacing, limit: limit)
        } catch {
            removeDirectory(entry.id)
            throw error
        }
    }

    private func promote(_ entry: ReplayEntry, replacing: UUID?, limit: Int64) throws {
        guard !excluded(source: entry.source, trackID: entry.trackID) else {
            throw ReplayCatalogError.excluded(source: entry.source, trackID: entry.trackID)
        }
        let measured = directorySize(entry.id)
        guard measured > 0 else { throw ReplayCatalogError.missingData(entry.id) }

        var promoted = entry
        promoted.bytes = measured
        var next = entries
        var obsolete: [UUID] = []

        var pins = deferredPins
        if let pin = pins.firstIndex(where: { $0.matches(entry) && !$0.expired(at: Date()) }) {
            promoted.pinned = true
            promoted.inheritLifetime(pins[pin].createdAt)
            pins.remove(at: pin)
        }

        if let replacing {
            guard let old = next.firstIndex(where: { $0.id == replacing }) else { throw ReplayCatalogError.notFound(replacing) }
            let prior = next[old]
            let ladder = ["responsive", "balanced", "studio"]
            if prior.weights == entry.weights, let from = ladder.firstIndex(of: prior.quality.lowercased()),
               let to = ladder.firstIndex(of: entry.quality.lowercased()), to < from {
                throw ReplayCatalogError.invalidReplacement(replacing)
            }
            guard prior.sameSong(as: entry), prior.model == entry.model,
                  !prior.isExpired(), entry.frames >= prior.frames else {
                throw ReplayCatalogError.invalidReplacement(replacing)
            }
            promoted.inheritLifetime(prior.createdAt)
            promoted.pinned = promoted.pinned || prior.pinned
            obsolete.append(replacing)
            next.remove(at: old)
        }
        next.append(promoted)

        let (kept, evicted) = Self.fit(next, limit: limit, protecting: [promoted.id])
        let total = kept.reduce(Int64(0)) { $0 + $1.bytes }
        guard total <= limit else { throw ReplayCatalogError.insufficientSpace(required: total, limit: limit) }

        try persist(entries: kept, exclusions: exclusions, pins: pins)
        (obsolete + evicted).forEach(removeDirectory)
    }

    /// Preserve only the pin preference for an incompatible model revision.
    func invalidate(_ id: UUID) throws {
        guard let i = index(of: id) else { return }
        let old = entries[i]
        var pins = deferredPins.filter { !$0.matches(old) }
        if old.pinned && !old.isExpired() { pins.append(DeferredPin(old)) }
        let next = entries.filter { $0.id != id }
        try persist(entries: next, exclusions: exclusions, pins: pins)
        removeDirectory(id)
        try persist(entries: entries, exclusions: exclusions)
    }

    func clear(model: String) throws {
        let next = entries.filter { $0.model != model }
        let deleted = entries.filter { $0.model == model }
        try persist(entries: next, exclusions: exclusions, pins: deferredPins.filter { $0.model != model })
        deleted.forEach { removeDirectory($0.id) }
        try persist(entries: entries, exclusions: exclusions)
    }

    func pinAll(_ id: UUID) throws {
        guard let i = index(of: id) else { throw ReplayCatalogError.notFound(id) }
        var next = entries
        for j in next.indices where next[j].sameSong(as: entries[i]) { next[j].pinned = true }
        try persist(entries: next, exclusions: exclusions)
    }

    // MARK: Listener actions

    func pin(_ id: UUID) throws { try setPinned(id, true) }

    func unpin(_ id: UUID) throws { try setPinned(id, false) }

    func touch(_ id: UUID) throws {
        try update(id) { $0.lastPlayed = Date() }
    }

    /// Removes an entry and its files. Removing an unknown id only sweeps any directory left under that id.
    func remove(_ id: UUID) throws {
        if index(of: id) != nil {
            let next = entries.filter { $0.id != id }
            try persist(entries: next, exclusions: exclusions)
        }
        removeDirectory(id)
        try persist(entries: entries, exclusions: exclusions)
    }

    /// Deletes every entry of `source`, or everything when `source` is nil, together with the matching
    /// "Never Cache" exclusions, since those also identify tracks the listener played.
    func clear(source: String?) throws {
        let matches: (String) -> Bool = { source == nil || $0 == source }
        let doomed = entries.filter { matches($0.source) }.map(\.id)
        let next = entries.filter { !matches($0.source) }
        let keptExclusions = exclusions.filter { !matches($0.source) }
        try persist(entries: next, exclusions: keptExclusions, pins: deferredPins.filter { !matches($0.source) })
        exclusions = keptExclusions
        doomed.forEach(removeDirectory)
        if source == nil { sweepOrphans() }
        // A previous generation must not resurrect deleted listening history.
        try persist(entries: entries, exclusions: exclusions)
    }

    /// Never Cache This Song: records the exclusion and deletes any entries already stored for the track.
    func exclude(source: String, trackID: String) throws {
        let doomed = entries.filter { $0.source == source && $0.trackID == trackID }.map(\.id)
        let next = entries.filter { !($0.source == source && $0.trackID == trackID) }
        var nextExclusions = exclusions
        nextExclusions.insert(Exclusion(source: source, trackID: trackID))
        try persist(entries: next, exclusions: nextExclusions)
        exclusions = nextExclusions
        doomed.forEach(removeDirectory)
        try persist(entries: entries, exclusions: exclusions)
    }

    func excluded(source: String, trackID: String) -> Bool {
        exclusions.contains(Exclusion(source: source, trackID: trackID))
    }

    // MARK: Maintenance

    /// Removes expired subscription service entries (`com.apple.Music` and `com.spotify.client`), including pins,
    /// and deletes their files after publishing the updated manifest.
    func expireServices(at now: Date = Date()) throws {
        let doomed = entries.filter { $0.isExpired(at: now) }.map(\.id)
        let pins = deferredPins.filter { !$0.expired(at: now) }
        guard !doomed.isEmpty || pins.count != deferredPins.count else { return }
        let next = entries.filter { !$0.isExpired(at: now) }
        try persist(entries: next, exclusions: exclusions, pins: pins)
        doomed.forEach(removeDirectory)
        // A previous generation must not resurrect expired service history.
        try persist(entries: entries, exclusions: exclusions)
    }

    /// Idle-time reconciliation. Only call it while no entry is being staged: unreferenced entry directories are deleted.
    /// Expires past-lifetime service entries (including pins), drops entries whose files are gone, re-measures sizes,
    /// sweeps orphans and abandoned writes, then evicts least recently played unpinned entries until the total fits `limit`.
    /// Non-expired pins are never evicted, even over the limit.
    func maintain(limit: Int64) throws {
        try expireServices()
        var next: [ReplayEntry] = []
        var dropped: [UUID] = []
        for var entry in entries {
            let size = directorySize(entry.id)
            if size > 0 {
                entry.bytes = size
                next.append(entry)
            } else {
                dropped.append(entry.id)
            }
        }
        let (kept, evicted) = Self.fit(next, limit: limit, protecting: [])

        let changed = kept.count != entries.count || zip(kept, entries).contains { $0.id != $1.id || $0.bytes != $1.bytes }
        if changed {
            try persist(entries: kept, exclusions: exclusions)
        }
        (dropped + evicted).forEach(removeDirectory)
        sweepOrphans()
    }

    // MARK: Internals

    private nonisolated struct Exclusion: Codable, Hashable, Sendable {
        var source: String
        var trackID: String
    }

    // Decode compatibility only. New manifest writes omit the obsolete queue entirely.
    private nonisolated struct LegacyJob: Codable, Sendable {
        let entryID: UUID
        let pendingDestination: UUID?
        let pendingReplacement: UUID?
    }

    private nonisolated struct Manifest: Codable, Sendable {
        var version: Int
        var generation: UInt64
        var entries: [ReplayEntry]
        var exclusions: [Exclusion]
        var migrations: [LegacyJob]?
        var deferredPins: [DeferredPin]?
    }

    private func index(of id: UUID) -> Int? { entries.firstIndex { $0.id == id } }

    private func setPinned(_ id: UUID, _ pinned: Bool) throws {
        try update(id) { $0.pinned = pinned }
    }

    private func update(_ id: UUID, _ change: (inout ReplayEntry) -> Void) throws {
        guard let i = index(of: id) else { throw ReplayCatalogError.notFound(id) }
        var next = entries
        change(&next[i])
        try persist(entries: next, exclusions: exclusions)
    }

    /// Splits `entries` into those kept and the ids evicted, removing the least recently played unpinned entries first
    /// until the total fits `limit`. The protected entry and pinned entries are never chosen.
    private static func fit(_ entries: [ReplayEntry], limit: Int64, protecting: Set<UUID>) -> ([ReplayEntry], [UUID]) {
        var total = entries.reduce(Int64(0)) { $0 + $1.bytes }
        guard total > limit else { return (entries, []) }
        let candidates = entries
            .filter { !$0.pinned && !protecting.contains($0.id) }
            .sorted { $0.lastPlayed < $1.lastPlayed }
        var evicted = Set<UUID>()
        for candidate in candidates where total > limit {
            evicted.insert(candidate.id)
            total -= candidate.bytes
        }
        return (entries.filter { !evicted.contains($0.id) }, entries.compactMap { evicted.contains($0.id) ? $0.id : nil })
    }

    /// Writes the next generation into the slot not holding the current one. Memory is updated only after this succeeds.
    private func persist(entries: [ReplayEntry], exclusions: Set<Exclusion>,
                         pins: [DeferredPin]? = nil) throws {
        let keptPins = (pins ?? deferredPins).filter {
            !$0.expired(at: Date()) && !exclusions.contains(Exclusion(source: $0.source, trackID: $0.trackID))
        }
        let next = generation &+ 1
        let manifest = Manifest(
            version: Self.formatVersion,
            generation: next,
            entries: entries,
            exclusions: exclusions.sorted { ($0.source, $0.trackID) < ($1.source, $1.trackID) },
            deferredPins: keptPins
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        try vault.write(encoder.encode(manifest), to: Self.slotPath(next))
        generation = next
        self.entries = entries
        deferredPins = keptPins
    }

    /// Returns the newest authenticated slot, nil for a fresh store, or throws when slots exist but none is readable.
    private static func loadManifest(root: URL, vault: ReplayVault, fileManager: FileManager) throws -> Manifest? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        var found = false
        var best: Manifest?
        var newer: Int?
        for slot in 0..<2 {
            let path = "\(manifestDirectory)/manifest-\(slot)"
            guard fileManager.fileExists(atPath: root.appendingPathComponent(path).path) else { continue }
            found = true
            guard let data = try? vault.read(path), let manifest = try? decoder.decode(Manifest.self, from: data) else { continue }
            guard manifest.version <= formatVersion else { newer = manifest.version; continue }
            // A slot must sit at the parity its generation implies; anything else was not written by `persist`.
            guard manifest.generation % 2 == UInt64(slot) else { continue }
            if manifest.generation > best?.generation ?? 0 { best = manifest }
        }
        if let newer { throw ReplayCatalogError.unsupportedVersion(newer) }
        if let best { return best }
        if found { throw ReplayCatalogError.manifestUnreadable }
        return nil
    }

    /// Deletes directories named like entry ids that the manifest does not reference. Other names belong to the vault or
    /// the catalog itself and are left alone.
    private func sweepOrphans() {
        let known = Set(entries.map(\.id))
        let children = (try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        for child in children {
            guard let id = UUID(uuidString: child.lastPathComponent), id.uuidString == child.lastPathComponent,
                  !known.contains(id) else { continue }
            try? fileManager.removeItem(at: child)
        }
    }

    private func removeDirectory(_ id: UUID) {
        try? fileManager.removeItem(at: root.appendingPathComponent(id.uuidString))
    }

    /// Allocated bytes of every regular file under `root/<id>/`, or 0 when the directory is missing or empty.
    private func directorySize(_ id: UUID) -> Int64 {
        let url = root.appendingPathComponent(id.uuidString)
        let keys: [URLResourceKey] = [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey]
        guard Self.isDirectory(url, fileManager),
              let walker = fileManager.enumerator(at: url, includingPropertiesForKeys: keys) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in walker {
            guard let values = try? file.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            total += Int64(values.totalFileAllocatedSize ?? values.fileSize ?? 0)
        }
        return total
    }

    private static func isDirectory(_ url: URL, _ fileManager: FileManager) -> Bool {
        var isDirectory: ObjCBool = false
        return fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    private static func excludeFromBackup(_ url: URL) {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }
}

private nonisolated struct DeferredPin: Codable {
    let source: String
    let trackID: String
    let model: String
    let createdAt: Date?

    init(_ entry: ReplayEntry) {
        source = entry.source
        trackID = entry.trackID
        model = entry.model
        createdAt = entry.createdAt
    }

    func matches(_ entry: ReplayEntry) -> Bool {
        source == entry.source && trackID == entry.trackID && model == entry.model
    }

    func expired(at date: Date) -> Bool {
        guard ReplayEntry.serviceSources.contains(source) else { return false }
        guard let createdAt else { return true }
        return date.timeIntervalSince(createdAt) >= ReplayEntry.serviceLifetime
    }
}

private extension ReplayEntry {
    nonisolated func sameSong(as other: ReplayEntry) -> Bool { source == other.source && trackID == other.trackID }

    nonisolated mutating func inheritLifetime(_ date: Date?) {
        guard Self.serviceSources.contains(source), let date else { return }
        createdAt = min(createdAt ?? date, date)
    }
}
