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

    /// Frame count verified at the end of a clean service capture. Legacy manifests lack this evidence.
    var completeTrackFrames: Int? = nil

    /// nil for older captures and non-Music sources. Unknown EQ never means disabled.
    var musicEQKey: String? = nil

    func matchesMusicEQ(_ key: String?) -> Bool {
        source != "com.apple.Music" || (key?.isEmpty == false && musicEQKey == key)
    }

    var isComplete: Bool {
        frames > 0 && (!Self.serviceSources.contains(source) || completeTrackFrames == frames)
    }

    /// Music can truncate the duration to whole seconds in a player notification.
    /// Only compare the same second, and only when one reading is whole. This
    /// admits a candidate for acoustic verification, never proof of completion.
    static func durationMatches(source: String, frames: Int, reported: Int) -> Bool {
        guard frames > 0, reported > 0 else { return false }
        if abs(frames - reported) <= 44 { return true }
        let second = 44_100
        return source == "com.apple.Music" && frames / second == reported / second &&
            (frames.isMultiple(of: second) || reported.isMultiple(of: second))
    }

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

/// Storage includes every version in the list. A song is ready if at
/// least one of its versions in the selected scope is complete and current.
nonisolated struct ReplayStorageSummary {
    let storedSongs: Int
    let readySongs: Int
    let storedVersions: Int
    let readyVersions: Int
    let bytes: Int64

    init(_ entries: [ReplayEntry], model: String? = nil, musicEQKey: String? = nil, at date: Date = Date()) {
        var stored = Set<[String]>()
        var ready = Set<[String]>()
        var versions = 0, available = 0
        var used: Int64 = 0
        for entry in entries where model == nil || entry.model == model {
            let song = [entry.source, entry.trackID]
            stored.insert(song)
            versions += 1
            used += entry.bytes
            if entry.isComplete && entry.matchesMusicEQ(musicEQKey) && !entry.isExpired(at: date) {
                ready.insert(song)
                available += 1
            }
        }
        storedSongs = stored.count
        readySongs = ready.count
        storedVersions = versions
        readyVersions = available
        bytes = used
    }
}

nonisolated enum ReplayCatalogError: Error, Equatable, Sendable {
    /// No manifest slot could be authenticated and decoded. Nothing was deleted; the caller decides whether to retry or wipe.
    case manifestUnreadable
    /// The manifest was written by a newer format this build cannot interpret.
    case unsupportedVersion(Int)
    case notFound(UUID)
    case duplicate(UUID)
    case versionExists(UUID)
    case incomplete(UUID)
    /// `replacing` must name a different entry of the same source, track, model and Music EQ configuration.
    case invalidReplacement(UUID)
    case excluded(source: String, trackID: String)
    case rebuildNotQueued
    /// Nothing was staged under `root/<id>/` before commit.
    case missingData(UUID)
    /// Pins (and the new entry) leave no room under the limit. Writes should stay suspended.
    case insufficientSpace(required: Int64, limit: Int64)
}

nonisolated struct ReplayExclusion: Codable, Hashable, Identifiable, Sendable {
    let source: String
    let trackID: String
    let title: String?
    let artist: String?

    var id: Self { self }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.source == rhs.source && lhs.trackID == rhs.trackID
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(source)
        hasher.combine(trackID)
    }
}

private nonisolated struct ReplayVersionKey: Codable, Hashable, Sendable {
    let source: String
    let trackID: String
    let model: String
    let musicEQKey: String?

    init(source: String, trackID: String, model: String, musicEQKey: String?) {
        self.source = source
        self.trackID = trackID
        self.model = model
        self.musicEQKey = source == "com.apple.Music" ? musicEQKey : nil
    }

    var exclusion: ReplayExclusion { ReplayExclusion(source: source, trackID: trackID, title: nil, artist: nil) }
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
    private var exclusions: Set<ReplayExclusion>
    private var rebuilds: Set<ReplayVersionKey>
    private var generation: UInt64

    private static let formatVersion = 2
    private static let manifestDirectory = "catalog"
    private static func slotPath(_ generation: UInt64) -> String { "\(manifestDirectory)/manifest-\(generation % 2)" }

    init(root: URL, vault: ReplayVault, validateLegacy: (ReplayEntry) throws -> Bool = { _ in true }) throws {
        self.root = root.standardizedFileURL
        self.vault = vault
        try fileManager.createDirectory(at: self.root.appendingPathComponent(Self.manifestDirectory), withIntermediateDirectories: true)
        Self.excludeFromBackup(self.root)

        let (manifest, previous) = try Self.loadManifest(root: self.root, vault: vault, fileManager: fileManager)
        generation = manifest?.generation ?? 0
        exclusions = Set(manifest?.exclusions ?? [])
        rebuilds = Set(manifest?.rebuilds ?? [])
        entries = manifest?.entries ?? []
        deferredPins = manifest?.deferredPins ?? []

        let obsoleteDirectories = ["local-resume", "segments-v1"].map {
            self.root.appendingPathComponent($0)
        }.filter { fileManager.fileExists(atPath: $0.path) }
        if let manifest, manifest.version < Self.formatVersion {
            try migrate(manifest, previous: previous, validate: validateLegacy)
        } else if let previous, previous.version < Self.formatVersion {
            // The first catalog slot was promoted but the previous process did not finish migration.
            try persist(entries: entries, exclusions: exclusions, verifyStaging: true)
            let retained = Set(entries.map(\.id))
            Self.migrationFiles(in: previous).subtracting(retained).forEach(removeDirectory)
        } else if !obsoleteDirectories.isEmpty && previous == nil {
            if manifest == nil {
                try persist(entries: entries, exclusions: exclusions, verifyStaging: true)
            }
            try persist(entries: entries, exclusions: exclusions, verifyStaging: true)
        }
        obsoleteDirectories.forEach { try? fileManager.removeItem(at: $0) }
        try expireServices()
        let present = entries.filter { Self.isDirectory(self.root.appendingPathComponent($0.id.uuidString), fileManager) }
        if present.count != entries.count {
            try persist(entries: present, exclusions: exclusions)
        }
    }

    private func migrate(_ manifest: Manifest, previous: Manifest?, validate: (ReplayEntry) throws -> Bool) throws {
        let now = Date()
        let abandoned = Self.abandonedDestinations(in: manifest)
        var seen = Set<UUID>()
        var versions: [ReplayVersionKey: ReplayEntry] = [:]
        var pins = deferredPins
        let candidates = manifest.entries.sorted {
            ($0.lastPlayed, $0.createdAt ?? .distantPast, $0.id.uuidString) >
                ($1.lastPlayed, $1.createdAt ?? .distantPast, $1.id.uuidString)
        }
        for var entry in candidates where seen.insert(entry.id).inserted {
            let key = entry.versionKey
            guard !abandoned.contains(entry.id), !entry.isExpired(at: now),
                  !exclusions.contains(key.exclusion) else { continue }
            if entry.pinned && !pins.contains(where: { $0.matches(entry) }) {
                pins.append(DeferredPin(entry))
            }
            guard entry.isComplete, !key.source.isEmpty, !key.trackID.isEmpty,
                  !key.model.isEmpty, !entry.weights.isEmpty else { continue }
            entry.bytes = try directorySize(entry.id)
            guard entry.bytes > 0, try validate(entry) else { continue }
            if versions[key] == nil { versions[key] = entry }
        }
        var retained = Set<UUID>()
        let kept = manifest.entries.compactMap { entry -> ReplayEntry? in
            guard var version = versions[entry.versionKey], version.id == entry.id,
                  retained.insert(entry.id).inserted else { return nil }
            version.pinned = version.pinned || pins.contains { $0.matches(version) && !$0.expired(at: now) }
            return version
        }
        pins.removeAll { pin in kept.contains(where: { pin.matches($0) }) }
        try persist(entries: kept, exclusions: exclusions, pins: pins, verifyStaging: true)
        try persist(entries: entries, exclusions: exclusions, verifyStaging: true)
        var discarded = Self.migrationFiles(in: manifest)
        if let previous { discarded.formUnion(Self.migrationFiles(in: previous)) }
        discarded.subtracting(retained).forEach(removeDirectory)
    }

    private static func abandonedDestinations(in manifest: Manifest) -> Set<UUID> {
        let jobs = manifest.migrations ?? []
        let originals = Set(jobs.map(\.entryID) + jobs.compactMap(\.pendingReplacement))
        return Set(jobs.compactMap(\.pendingDestination)).subtracting(originals)
    }

    private static func migrationFiles(in manifest: Manifest) -> Set<UUID> {
        Set(manifest.entries.map(\.id)).union(abandonedDestinations(in: manifest))
    }

    // MARK: Promotion

    /// Promotes the staged directory `root/<entry.id>/` into the catalog, evicting least recently played unpinned entries
    /// to fit `limit`. When `replacing` is given, that entry is superseded atomically and its pin carries over.
    /// On failure the catalog is unchanged; the staged directory is discarded unless it belongs to an existing entry.
    func commit(_ entry: ReplayEntry, replacing: UUID?, limit: Int64, rebuilding: Bool = false) throws {
        guard index(of: entry.id) == nil else { throw ReplayCatalogError.duplicate(entry.id) }
        do {
            try promote(entry, replacing: replacing, limit: limit, rebuilding: rebuilding)
        } catch {
            removeDirectory(entry.id)
            throw error
        }
    }

    private func promote(_ entry: ReplayEntry, replacing: UUID?, limit: Int64, rebuilding: Bool) throws {
        guard !excluded(source: entry.source, trackID: entry.trackID) else {
            throw ReplayCatalogError.excluded(source: entry.source, trackID: entry.trackID)
        }
        let key = entry.versionKey
        guard !rebuilding || rebuilds.contains(key) else { throw ReplayCatalogError.rebuildNotQueued }
        guard entry.isComplete else { throw ReplayCatalogError.incomplete(entry.id) }
        let measured = try directorySize(entry.id)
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

        let priorIndex = next.firstIndex { $0.versionKey == key }
        let replacingIndex = replacing.flatMap { id in next.firstIndex { $0.id == id } }
        if let replacing, replacingIndex == nil, !rebuilding || priorIndex != nil {
            throw ReplayCatalogError.notFound(replacing)
        }
        if let old = replacingIndex {
            let prior = next[old]
            guard prior.versionKey == key else { throw ReplayCatalogError.invalidReplacement(prior.id) }
            if !rebuilding {
                let ladder = ["responsive", "balanced", "studio"]
                let from = ladder.firstIndex(of: prior.quality.lowercased())
                let to = ladder.firstIndex(of: entry.quality.lowercased())
                let downgrades = prior.weights == entry.weights && (from.flatMap { lhs in to.map { $0 < lhs } } ?? false)
                guard !downgrades, !prior.isExpired(), entry.frames >= prior.frames else {
                    throw ReplayCatalogError.invalidReplacement(prior.id)
                }
                promoted.inheritLifetime(prior.createdAt)
            }
            promoted.pinned = promoted.pinned || (prior.pinned && !prior.isExpired())
            obsolete.append(prior.id)
            next.remove(at: old)
        } else if let priorIndex {
            throw ReplayCatalogError.versionExists(next[priorIndex].id)
        }
        next.append(promoted)

        let (kept, evicted) = Self.fit(next, limit: limit, protecting: [promoted.id])
        let total = kept.reduce(Int64(0)) { $0 + $1.bytes }
        guard total <= limit else { throw ReplayCatalogError.insufficientSpace(required: total, limit: limit) }

        let queued = rebuilding ? rebuilds.subtracting([key]) : rebuilds
        try persist(entries: kept, exclusions: exclusions, pins: pins, rebuilds: queued)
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
        try persist(entries: next, exclusions: exclusions, pins: deferredPins.filter { $0.model != model },
                    rebuilds: rebuilds.filter { $0.model != model })
        deleted.forEach { removeDirectory($0.id) }
        try persist(entries: entries, exclusions: exclusions)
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
        try persist(entries: next, exclusions: keptExclusions, pins: deferredPins.filter { !matches($0.source) },
                    rebuilds: rebuilds.filter { !matches($0.source) })
        doomed.forEach(removeDirectory)
        if source == nil { sweepOrphans() }
        // A previous generation must not resurrect deleted listening history.
        try persist(entries: entries, exclusions: exclusions)
    }

    /// Never Cache This Song: records the exclusion and deletes any entries already stored for the track.
    func exclude(source: String, trackID: String, title: String? = nil, artist: String? = nil) throws {
        let doomed = entries.filter { $0.source == source && $0.trackID == trackID }.map(\.id)
        let next = entries.filter { !($0.source == source && $0.trackID == trackID) }
        var nextExclusions = exclusions
        let prior = exclusions.first { $0.source == source && $0.trackID == trackID }
        let saved = entries.first { $0.source == source && $0.trackID == trackID }
        nextExclusions.update(with: ReplayExclusion(source: source, trackID: trackID,
            title: title ?? prior?.title ?? saved?.title, artist: artist ?? prior?.artist ?? saved?.artist))
        try persist(entries: next, exclusions: nextExclusions)
        doomed.forEach(removeDirectory)
        try persist(entries: entries, exclusions: exclusions)
    }

    func excluded(source: String, trackID: String) -> Bool {
        exclusions.contains(ReplayExclusion(source: source, trackID: trackID, title: nil, artist: nil))
    }

    var excludedSongs: [ReplayExclusion] {
        exclusions.sorted { ($0.source, $0.trackID) < ($1.source, $1.trackID) }
    }

    func restore(source: String, trackID: String) throws {
        var next = exclusions
        guard next.remove(ReplayExclusion(source: source, trackID: trackID, title: nil, artist: nil)) != nil else { return }
        try persist(entries: entries, exclusions: next)
    }

    func rebuildQueued(source: String, trackID: String, model: String, musicEQKey: String? = nil) -> Bool {
        rebuilds.contains(ReplayVersionKey(source: source, trackID: trackID, model: model, musicEQKey: musicEQKey))
    }

    var queuedRebuildIDs: Set<UUID> {
        Set(entries.filter { rebuilds.contains($0.versionKey) }.map(\.id))
    }

    func queueRebuild(source: String, trackID: String, model: String, musicEQKey: String? = nil) throws {
        let key = ReplayVersionKey(source: source, trackID: trackID, model: model, musicEQKey: musicEQKey)
        guard !exclusions.contains(key.exclusion) else { throw ReplayCatalogError.excluded(source: source, trackID: trackID) }
        guard !rebuilds.contains(key) else { return }
        try persist(entries: entries, exclusions: exclusions, rebuilds: rebuilds.union([key]))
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
            let size = try directorySize(entry.id)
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
        var exclusions: [ReplayExclusion]
        var migrations: [LegacyJob]?
        var deferredPins: [DeferredPin]?
        var rebuilds: [ReplayVersionKey]?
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
    private func persist(entries: [ReplayEntry], exclusions: Set<ReplayExclusion>, pins: [DeferredPin]? = nil,
                         rebuilds: Set<ReplayVersionKey>? = nil, verifyStaging: Bool = false) throws {
        let keptPins = (pins ?? deferredPins).filter {
            !$0.expired(at: Date()) &&
                !exclusions.contains(ReplayExclusion(source: $0.source, trackID: $0.trackID, title: nil, artist: nil))
        }
        let queued = (rebuilds ?? self.rebuilds).filter { !exclusions.contains($0.exclusion) }
        let next = generation &+ 1
        let manifest = Manifest(
            version: Self.formatVersion,
            generation: next,
            entries: entries,
            exclusions: exclusions.sorted { ($0.source, $0.trackID) < ($1.source, $1.trackID) },
            deferredPins: keptPins,
            rebuilds: queued.sorted { ($0.source, $0.trackID, $0.model) < ($1.source, $1.trackID, $1.model) }
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        let encoded = try encoder.encode(manifest)
        if verifyStaging {
            let staging = "\(Self.manifestDirectory)/migration"
            defer { try? fileManager.removeItem(at: root.appendingPathComponent(staging)) }
            try vault.write(encoded, to: staging)
            guard try vault.read(staging) == encoded else { throw ReplayCatalogError.manifestUnreadable }
        }
        try vault.write(encoded, to: Self.slotPath(next))
        generation = next
        self.entries = entries
        self.exclusions = exclusions
        self.rebuilds = queued
        deferredPins = keptPins
    }

    /// Returns the newest authenticated slot, nil for a fresh store, or throws when slots exist but none is readable.
    private static func loadManifest(root: URL, vault: ReplayVault, fileManager: FileManager) throws -> (Manifest?, Manifest?) {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        var found = false
        var valid: [Manifest] = []
        var newer: Int?
        for slot in 0..<2 {
            let path = "\(manifestDirectory)/manifest-\(slot)"
            guard fileManager.fileExists(atPath: root.appendingPathComponent(path).path) else { continue }
            found = true
            guard let data = try? vault.read(path), let manifest = try? decoder.decode(Manifest.self, from: data) else { continue }
            guard manifest.version <= formatVersion else { newer = manifest.version; continue }
            // A slot must sit at the parity its generation implies; anything else was not written by `persist`.
            guard manifest.generation % 2 == UInt64(slot) else { continue }
            guard manifest.version > 0, manifest.generation > 0 else { continue }
            valid.append(manifest)
        }
        if let newer { throw ReplayCatalogError.unsupportedVersion(newer) }
        if !valid.isEmpty {
            valid.sort { $0.generation > $1.generation }
            return (valid.first, valid.dropFirst().first)
        }
        if found { throw ReplayCatalogError.manifestUnreadable }
        return (nil, nil)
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
    private func directorySize(_ id: UUID) throws -> Int64 {
        let url = root.appendingPathComponent(id.uuidString)
        let properties: URLResourceValues
        do {
            properties = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        } catch CocoaError.fileNoSuchFile {
            return 0
        } catch CocoaError.fileReadNoSuchFile {
            return 0
        }
        guard properties.isDirectory == true, properties.isSymbolicLink != true else { return 0 }

        let keys: [URLResourceKey] = [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey]
        var enumerationError: (any Error)?
        guard let walker = fileManager.enumerator(at: url, includingPropertiesForKeys: keys, errorHandler: { _, error in
            enumerationError = error
            return false
        }) else { throw CocoaError(.fileReadUnknown) }
        var total: Int64 = 0
        for case let file as URL in walker {
            let values = try file.resourceValues(forKeys: Set(keys))
            guard values.isRegularFile == true else { continue }
            total += Int64(values.totalFileAllocatedSize ?? values.fileSize ?? 0)
        }
        if let enumerationError { throw enumerationError }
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
    let musicEQKey: String?
    let createdAt: Date?

    init(_ entry: ReplayEntry) {
        source = entry.source
        trackID = entry.trackID
        model = entry.model
        musicEQKey = entry.versionKey.musicEQKey
        createdAt = entry.createdAt
    }

    func matches(_ entry: ReplayEntry) -> Bool {
        source == entry.source && trackID == entry.trackID && model == entry.model && musicEQKey == entry.versionKey.musicEQKey
    }

    func expired(at date: Date) -> Bool {
        guard ReplayEntry.serviceSources.contains(source) else { return false }
        guard let createdAt else { return true }
        return date.timeIntervalSince(createdAt) >= ReplayEntry.serviceLifetime
    }
}

private extension ReplayEntry {
    nonisolated var versionKey: ReplayVersionKey {
        ReplayVersionKey(source: source, trackID: trackID, model: model, musicEQKey: musicEQKey)
    }
    nonisolated mutating func inheritLifetime(_ date: Date?) {
        guard Self.serviceSources.contains(source), let date else { return }
        createdAt = min(createdAt ?? date, date)
    }
}
