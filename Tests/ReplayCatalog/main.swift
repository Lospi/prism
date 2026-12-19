import Foundation

// Standalone harness: Tests/ReplayCatalog/run.sh compiles it with the catalog and the test vault, default MainActor.

nonisolated(unsafe) var failures = 0
nonisolated(unsafe) var checks = 0

func expect(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
    checks += 1
    if !condition() {
        failures += 1
        print("  FAIL line \(line): \(message)")
    }
}

func expectThrows(_ expected: ReplayCatalogError, line: Int = #line, _ body: () throws -> Void) {
    checks += 1
    do {
        try body()
        failures += 1
        print("  FAIL line \(line): expected \(expected), nothing thrown")
    } catch let error as ReplayCatalogError where error == expected {
    } catch {
        failures += 1
        print("  FAIL line \(line): expected \(expected), got \(error)")
    }
}

final class Store {
    let root: URL
    let vault: ReplayVault
    var catalog: ReplayCatalog

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ReplayCatalogTests-\(UUID().uuidString)")
        vault = try ReplayVault(root: root)
        catalog = try ReplayCatalog(root: root, vault: vault)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func reopen() throws { catalog = try ReplayCatalog(root: root, vault: vault) }

    /// Writes `samples` floats of stem data under the entry directory, as the recorder would before commit.
    @discardableResult
    func stage(_ id: UUID = UUID(), samples: Int = 4096) throws -> UUID {
        try vault.writeAudio([[Float](repeating: 0.25, count: samples)], to: "\(id.uuidString)/stems-0")
        return id
    }

    func exists(_ id: UUID) -> Bool { FileManager.default.fileExists(atPath: dir(id).path) }
    func dir(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString) }
    func slot(_ n: Int) -> URL { root.appendingPathComponent("catalog/manifest-\(n)") }
    var ids: [UUID] { catalog.entries.map(\.id) }
}

func entry(
    _ id: UUID,
    source: String = "music",
    track: String = "t1",
    pinned: Bool = false,
    played: TimeInterval = 0,
    createdAt: Date? = Date()
) -> ReplayEntry {
    ReplayEntry(
        id: id, source: source, trackID: track, title: "Title", artist: "Artist", model: "bs-roformer",
        weights: "w1", quality: "balanced", frames: 44_100, pinned: pinned, bytes: 1,
        lastPlayed: Date(timeIntervalSince1970: 1_000 + played), createdAt: createdAt
    )
}

let day: TimeInterval = 24 * 60 * 60
let week: TimeInterval = 7 * day
let appleMusic = "com.apple.Music"
let spotify = "com.spotify.client"

nonisolated struct LegacyEntry: Codable {
    var id: UUID
    var source: String
    var trackID: String
    var title: String
    var artist: String
    var model: String
    var weights: String
    var quality: String
    var frames: Int
    var processingSeconds: Double? = nil
    var pinned: Bool = false
    var bytes: Int64 = 0
    var lastPlayed: Date = Date()
}

nonisolated struct LegacyManifest: Codable {
    var version: Int
    var generation: UInt64
    var entries: [LegacyEntry]
    var exclusions: [LegacyExclusion]
}

nonisolated struct LegacyExclusion: Codable {
    var source: String
    var trackID: String
}

func manifestEntryIDs(in store: Store, slot: Int) -> Set<UUID>? {
    guard let data = try? store.vault.read("catalog/manifest-\(slot)") else { return nil }
    struct DecodedManifest: Decodable { var entries: [ReplayEntry] }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .secondsSince1970
    guard let manifest = try? decoder.decode(DecodedManifest.self, from: data) else { return nil }
    return Set(manifest.entries.map(\.id))
}

let big: Int64 = 1 << 40

func test(_ name: String, _ body: () throws -> Void) {
    print(name)
    do { try body() } catch {
        failures += 1
        print("  FAIL: unexpected error \(error)")
    }
}

test("commit persists and measures size") {
    let s = try Store()
    expect(s.catalog.entries.isEmpty, "fresh store is empty")
    let id = try s.stage()
    try s.catalog.commit(entry(id), replacing: nil, limit: big)
    expect(s.catalog.entries.first?.bytes ?? 0 > 1, "bytes are measured from disk")
    try s.reopen()
    let e = s.catalog.entries.first
    expect(s.ids == [id], "entry survives reopen")
    expect(e?.title == "Title" && e?.frames == 44_100 && e?.lastPlayed == Date(timeIntervalSince1970: 1_000), "fields round-trip")
}

test("commit rejects missing data and duplicates") {
    let s = try Store()
    expectThrows(.missingData(UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)) {
        try s.catalog.commit(entry(UUID(uuidString: "00000000-0000-0000-0000-000000000001")!), replacing: nil, limit: big)
    }
    let id = try s.stage()
    try s.catalog.commit(entry(id), replacing: nil, limit: big)
    expectThrows(.duplicate(id)) { try s.catalog.commit(entry(id), replacing: nil, limit: big) }
    expect(s.exists(id), "duplicate commit leaves the existing entry's files")
}

test("eviction removes least recently played unpinned entries") {
    let s = try Store()
    let old = try s.stage(), pinned = try s.stage(), recent = try s.stage()
    try s.catalog.commit(entry(old, track: "a", played: 1), replacing: nil, limit: big)
    try s.catalog.commit(entry(pinned, track: "b", pinned: true, played: 0), replacing: nil, limit: big)
    try s.catalog.commit(entry(recent, track: "c", played: 5), replacing: nil, limit: big)
    let each = s.catalog.entries[0].bytes

    let newest = try s.stage()
    try s.catalog.commit(entry(newest, track: "d", played: -100), replacing: nil, limit: each * 3)
    expect(Set(s.ids) == [pinned, recent, newest], "oldest unpinned evicted, pin and new entry kept")
    expect(!s.exists(old), "evicted files deleted")
}

test("pins that fill the budget suspend writes") {
    let s = try Store()
    let a = try s.stage()
    try s.catalog.commit(entry(a, pinned: true), replacing: nil, limit: big)
    let each = s.catalog.entries[0].bytes
    let b = try s.stage()
    expectThrows(.insufficientSpace(required: each * 2, limit: each)) {
        try s.catalog.commit(entry(b, track: "x"), replacing: nil, limit: each)
    }
    expect(s.ids == [a] && s.exists(a), "catalog unchanged")
    expect(!s.exists(b), "rejected staging discarded")
}

test("replacement promotes atomically and keeps the pin") {
    let s = try Store()
    let old = try s.stage()
    try s.catalog.commit(entry(old, pinned: true), replacing: nil, limit: big)
    let other = try s.stage()
    expectThrows(.invalidReplacement(old)) { try s.catalog.commit(entry(other, track: "t2"), replacing: old, limit: big) }
    expect(s.exists(old) && !s.exists(other), "mismatched upgrade discarded, old intact")
    let ghost = UUID()
    let orphanUpgrade = try s.stage()
    expectThrows(.notFound(ghost)) { try s.catalog.commit(entry(orphanUpgrade), replacing: ghost, limit: big) }

    let better = try s.stage(samples: 8192)
    var upgraded = entry(better)
    upgraded.quality = "studio"
    try s.catalog.commit(upgraded, replacing: old, limit: big)
    expect(s.ids == [better] && s.catalog.entries[0].pinned, "upgrade replaces and inherits pin")
    expect(!s.exists(old), "replaced files deleted")
    try s.reopen()
    expect(s.catalog.entries.first?.quality == "studio", "upgrade persisted")
}

test("interrupted upgrade leaves the last good entry") {
    let s = try Store()
    let old = try s.stage()
    try s.catalog.commit(entry(old), replacing: nil, limit: big)
    let staged = try s.stage()  // crash before commit
    try s.reopen()
    expect(s.ids == [old], "old entry still served")
    try s.catalog.maintain(limit: big)
    expect(s.exists(old) && !s.exists(staged), "abandoned staging swept at idle")
}

test("torn manifest write falls back to the previous generation") {
    let s = try Store()
    let a = try s.stage(), b = try s.stage()
    try s.catalog.commit(entry(a, track: "a"), replacing: nil, limit: big)  // generation 1 -> slot 1
    try s.catalog.commit(entry(b, track: "b"), replacing: nil, limit: big)  // generation 2 -> slot 0
    try Data("torn".utf8).write(to: s.slot(0))
    try s.reopen()
    expect(s.ids == [a], "previous generation recovered")
    try s.catalog.touch(a)  // rewrites slot 0, never slot 1
    try s.reopen()
    expect(s.ids == [a], "next write heals the torn slot")

    try Data("x".utf8).write(to: s.slot(0))
    try Data("y".utf8).write(to: s.slot(1))
    expectThrows(.manifestUnreadable) { _ = try ReplayCatalog(root: s.root, vault: s.vault) }
    expect(s.exists(a), "unreadable manifest deletes nothing")
}

test("manifest is bound to its path") {
    let s = try Store()
    let a = try s.stage()
    try s.catalog.commit(entry(a), replacing: nil, limit: big)  // slot 1 only
    try FileManager.default.copyItem(at: s.slot(1), to: s.slot(0))
    try FileManager.default.removeItem(at: s.slot(1))
    expectThrows(.manifestUnreadable) { _ = try ReplayCatalog(root: s.root, vault: s.vault) }
}

test("maintain reconciles files, sizes, orphans and budget") {
    let s = try Store()
    let gone = try s.stage(), kept = try s.stage(), pinned = try s.stage(), stale = try s.stage()
    try s.catalog.commit(entry(gone, track: "g"), replacing: nil, limit: big)
    try s.catalog.commit(entry(kept, track: "k", played: 9), replacing: nil, limit: big)
    try s.catalog.commit(entry(pinned, track: "p", pinned: true), replacing: nil, limit: big)
    try s.catalog.commit(entry(stale, track: "s", played: 1), replacing: nil, limit: big)
    let each = s.catalog.entries[0].bytes

    try FileManager.default.removeItem(at: s.dir(gone))
    try s.stage(kept, samples: 1)  // smaller file: re-measured
    let orphan = try s.stage()
    let vaultFile = s.root.appendingPathComponent("vault-key-info")
    try Data("keep".utf8).write(to: vaultFile)
    try FileManager.default.createDirectory(at: s.root.appendingPathComponent("not-a-uuid"), withIntermediateDirectories: true)

    let keptBytes = try {
        let attrs = try FileManager.default.attributesOfItem(atPath: s.dir(kept).appendingPathComponent("stems-0").path)
        return (attrs[.size] as? Int64) ?? 0
    }()
    try s.catalog.maintain(limit: each + keptBytes + 8192)
    expect(!s.ids.contains(gone), "entry with missing files dropped")
    expect(!s.ids.contains(stale) && !s.exists(stale), "budget evicts least recently played")
    expect(s.ids.contains(pinned) && s.ids.contains(kept), "pin and recent entry kept")
    expect(s.catalog.entries.first { $0.id == kept }!.bytes < each, "sizes re-measured")
    expect(!s.exists(orphan), "orphan swept")
    expect(FileManager.default.fileExists(atPath: vaultFile.path), "non-entry files untouched")

    try s.catalog.maintain(limit: 0)
    expect(s.ids == [pinned], "pins survive even over the limit")
}

test("init forgets entries whose directory vanished") {
    let s = try Store()
    let a = try s.stage(), b = try s.stage()
    try s.catalog.commit(entry(a, track: "a"), replacing: nil, limit: big)
    try s.catalog.commit(entry(b, track: "b"), replacing: nil, limit: big)
    try FileManager.default.removeItem(at: s.dir(a))
    try s.reopen()
    expect(s.ids == [b], "missing entry dropped at startup")
}

test("exclusions, clear, touch, pin and remove") {
    let s = try Store()
    let m1 = try s.stage(), m2 = try s.stage(), sp = try s.stage()
    try s.catalog.commit(entry(m1, track: "a", played: 1), replacing: nil, limit: big)
    try s.catalog.commit(entry(m2, track: "b", played: 2), replacing: nil, limit: big)
    try s.catalog.commit(entry(sp, source: "spotify", track: "a", played: 3), replacing: nil, limit: big)

    try s.catalog.exclude(source: "music", trackID: "a")
    expect(s.catalog.excluded(source: "music", trackID: "a") && !s.catalog.excluded(source: "spotify", trackID: "a"), "exclusion is per source")
    expect(!s.ids.contains(m1) && !s.exists(m1), "exclusion deletes stored entry")
    let again = try s.stage()
    expectThrows(.excluded(source: "music", trackID: "a")) { try s.catalog.commit(entry(again, track: "a"), replacing: nil, limit: big) }
    expect(!s.exists(again), "excluded staging discarded")
    try s.reopen()
    expect(s.catalog.excluded(source: "music", trackID: "a"), "exclusion persists")

    try s.catalog.pin(m2)
    expect(s.catalog.entries.first { $0.id == m2 }!.pinned, "pinned")
    try s.catalog.unpin(m2)
    expect(!s.catalog.entries.first { $0.id == m2 }!.pinned, "unpinned")
    try s.catalog.touch(m2)
    expect(s.catalog.entries.first { $0.id == m2 }!.lastPlayed > Date(timeIntervalSinceNow: -60), "touch updates last play")
    expectThrows(.notFound(m1)) { try s.catalog.pin(m1) }

    try s.catalog.clear(source: "music")
    expect(s.ids == [sp] && !s.exists(m2), "clear removes only that source")
    expect(!s.catalog.excluded(source: "music", trackID: "a"), "clear removes that source's exclusions")

    try s.catalog.remove(sp)
    try s.catalog.remove(UUID())
    try s.reopen()
    expect(s.catalog.entries.isEmpty && !s.exists(sp), "remove persists")

    let x = try s.stage()
    try s.catalog.commit(entry(x), replacing: nil, limit: big)
    let stray = try s.stage()
    try s.catalog.exclude(source: "spotify", trackID: "z")
    try s.catalog.clear(source: nil)
    expect(s.catalog.entries.isEmpty && !s.exists(x) && !s.exists(stray), "clear all removes entries and orphans")
    expect(!s.catalog.excluded(source: "spotify", trackID: "z"), "clear all removes exclusions")
}

test("isExpired enforces fixed 7-day lifetime only for Apple Music and Spotify") {
    let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    for source in [appleMusic, spotify] {
        for pinned in [false, true] {
            let e = entry(UUID(), source: source, pinned: pinned, createdAt: t0)
            expect(!e.isExpired(at: t0.addingTimeInterval(-60)), "\(source) pinned=\(pinned) not expired before creation")
            expect(!e.isExpired(at: t0), "\(source) pinned=\(pinned) not expired at creation")
            expect(!e.isExpired(at: t0.addingTimeInterval(week - 1)), "\(source) pinned=\(pinned) not expired 1s before 7d")
            expect(!e.isExpired(at: t0.addingTimeInterval(week - 0.001)), "\(source) pinned=\(pinned) not expired 1ms before 7d")
            expect(e.isExpired(at: t0.addingTimeInterval(week)), "\(source) pinned=\(pinned) expired at exact 7d")
            expect(e.isExpired(at: t0.addingTimeInterval(week + 1)), "\(source) pinned=\(pinned) expired after 7d")

            let legacy = entry(UUID(), source: source, pinned: pinned, createdAt: nil)
            expect(legacy.isExpired(at: t0), "\(source) pinned=\(pinned) legacy unknown createdAt expires")
            expect(legacy.isExpired(), "\(source) pinned=\(pinned) legacy unknown createdAt expires with default date")
        }
    }

    for source in ["local", "music", "spotify", "com.apple.music", "com.apple.Safari", ""] {
        let old = entry(UUID(), source: source, pinned: false, createdAt: t0)
        let oldPinned = entry(UUID(), source: source, pinned: true, createdAt: t0)
        let legacy = entry(UUID(), source: source, pinned: false, createdAt: nil)
        expect(!old.isExpired(at: t0.addingTimeInterval(365 * day)), "\(source) never expires by age")
        expect(!oldPinned.isExpired(at: t0.addingTimeInterval(365 * day)), "\(source) pinned never expires by age")
        expect(!legacy.isExpired(at: t0), "\(source) with nil createdAt never expires")
    }

    let freshMusic = entry(UUID(), source: appleMusic, createdAt: Date().addingTimeInterval(-day))
    let expiredMusic = entry(UUID(), source: appleMusic, createdAt: Date().addingTimeInterval(-(week + 60)))
    expect(!freshMusic.isExpired(), "default isExpired() keeps fresh service entry")
    expect(expiredMusic.isExpired(), "default isExpired() expires past-7d service entry")
}

test("touches and pin toggles never extend service creation lifetime") {
    let s = try Store()
    let created = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) - 6 * day)
    let m = try s.stage(), sp = try s.stage()
    try s.catalog.commit(entry(m, source: appleMusic, track: "m1", pinned: false, played: 0, createdAt: created), replacing: nil, limit: big)
    try s.catalog.commit(entry(sp, source: spotify, track: "s1", pinned: true, played: 0, createdAt: created), replacing: nil, limit: big)

    try s.catalog.touch(m)
    try s.catalog.pin(m)
    try s.catalog.touch(sp)
    try s.catalog.unpin(sp)
    try s.catalog.pin(sp)
    try s.reopen()

    let loadedM = s.catalog.entries.first { $0.id == m }!
    let loadedSp = s.catalog.entries.first { $0.id == sp }!
    expect(loadedM.createdAt == created, "Apple Music createdAt immutable on touch/pin")
    expect(loadedSp.createdAt == created, "Spotify createdAt immutable on touch/pin")
    expect(loadedM.lastPlayed > created.addingTimeInterval(5 * day), "touch still updates lastPlayed")
    expect(loadedM.pinned && loadedSp.pinned, "pins preserved")

    try s.catalog.expireServices(at: created.addingTimeInterval(week - 1))
    expect(Set(s.ids) == [m, sp] && s.exists(m) && s.exists(sp), "entries survive 1s before 7d")

    try s.catalog.expireServices(at: created.addingTimeInterval(week))
    expect(s.catalog.entries.isEmpty, "touched and pinned service entries expire at 7d from creation")
    expect(!s.exists(m) && !s.exists(sp), "expired service files deleted")
}

test("expireServices deletes expired service files safely and scrubs both manifest slots") {
    let s = try Store()
    let now = Date()
    let oldService = now.addingTimeInterval(-(week + 60))
    let freshService = now.addingTimeInterval(-2 * day)
    let veryOld = now.addingTimeInterval(-30 * day)

    let expMusic = try s.stage()
    let expMusicPinned = try s.stage()
    let expSpotify = try s.stage()
    let expSpotifyPinned = try s.stage()
    let expVanished = try s.stage()
    let keepMusic = try s.stage()
    let keepSpotify = try s.stage()
    let keepLocal = try s.stage()
    let keepLocalPinned = try s.stage()

    try s.catalog.commit(entry(expMusic, source: appleMusic, track: "m1", createdAt: oldService), replacing: nil, limit: big)
    try s.catalog.commit(entry(expMusicPinned, source: appleMusic, track: "m2", pinned: true, createdAt: oldService), replacing: nil, limit: big)
    try s.catalog.commit(entry(expSpotify, source: spotify, track: "s1", createdAt: oldService), replacing: nil, limit: big)
    try s.catalog.commit(entry(expSpotifyPinned, source: spotify, track: "s2", pinned: true, createdAt: oldService), replacing: nil, limit: big)
    try s.catalog.commit(entry(expVanished, source: spotify, track: "s3", createdAt: oldService), replacing: nil, limit: big)
    try s.catalog.commit(entry(keepMusic, source: appleMusic, track: "m3", createdAt: freshService), replacing: nil, limit: big)
    try s.catalog.commit(entry(keepSpotify, source: spotify, track: "s4", pinned: true, createdAt: freshService), replacing: nil, limit: big)
    try s.catalog.commit(entry(keepLocal, source: "local", track: "l1", createdAt: veryOld), replacing: nil, limit: big)
    try s.catalog.commit(entry(keepLocalPinned, source: "local", track: "l2", pinned: true, createdAt: veryOld), replacing: nil, limit: big)
    try s.catalog.exclude(source: appleMusic, trackID: "blocked")

    // Simulate an already-missing directory for one expired entry, plus unrelated files/staged write.
    try FileManager.default.removeItem(at: s.dir(expVanished))
    let staged = try s.stage()
    let vaultFile = s.root.appendingPathComponent("vault-key-info")
    try Data("keep".utf8).write(to: vaultFile)
    let otherDir = s.root.appendingPathComponent("not-a-uuid")
    try FileManager.default.createDirectory(at: otherDir, withIntermediateDirectories: true)

    try s.catalog.expireServices(at: now)

    let expectedKept: Set<UUID> = [keepMusic, keepSpotify, keepLocal, keepLocalPinned]
    expect(Set(s.ids) == expectedKept, "only expired service entries removed")
    expect(!s.exists(expMusic) && !s.exists(expMusicPinned), "expired Apple Music dirs deleted (including pin)")
    expect(!s.exists(expSpotify) && !s.exists(expSpotifyPinned), "expired Spotify dirs deleted (including pin)")
    expect(s.exists(keepMusic) && s.exists(keepSpotify), "fresh service dirs kept")
    expect(s.exists(keepLocal) && s.exists(keepLocalPinned), "old local dirs kept")
    expect(s.exists(staged), "staged uncommitted dir untouched by expireServices")
    expect(FileManager.default.fileExists(atPath: vaultFile.path) && FileManager.default.fileExists(atPath: otherDir.path), "non-entry files untouched")
    expect(s.catalog.excluded(source: appleMusic, trackID: "blocked"), "Never Cache exclusions preserved")

    expect(manifestEntryIDs(in: s, slot: 0) == expectedKept, "manifest slot 0 scrubbed of expired entries")
    expect(manifestEntryIDs(in: s, slot: 1) == expectedKept, "manifest slot 1 scrubbed of expired entries")
}

test("expireServices preserves files if manifest persistence fails") {
    let s = try Store()
    let old = Date().addingTimeInterval(-(week + 60))
    let exp = try s.stage()
    try s.catalog.commit(entry(exp, source: appleMusic, track: "m1", createdAt: old), replacing: nil, limit: big)

    let catalogDir = s.root.appendingPathComponent("catalog")
    try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: catalogDir.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: catalogDir.path) }

    var threw = false
    do {
        try s.catalog.expireServices()
    } catch {
        threw = true
    }
    expect(threw, "expireServices throws when manifest cannot be persisted")
    expect(s.ids == [exp], "entries unchanged on persist failure")
    expect(s.exists(exp), "files not deleted when persist fails")

    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: catalogDir.path)
    try s.catalog.expireServices()
    expect(s.catalog.entries.isEmpty && !s.exists(exp), "expireServices succeeds once writable")
}

test("open expires past-lifetime service entries including pins and deletes their files safely") {
    let s = try Store()
    let oldService = Date().addingTimeInterval(-(week + 60))
    let freshService = Date().addingTimeInterval(-day)
    let veryOld = Date().addingTimeInterval(-30 * day)

    let expMusicPinned = try s.stage()
    let expSpotify = try s.stage()
    let expVanished = try s.stage()
    let keepMusic = try s.stage()
    let keepLocal = try s.stage()

    try s.catalog.commit(entry(expMusicPinned, source: appleMusic, track: "m1", pinned: true, createdAt: oldService), replacing: nil, limit: big)
    try s.catalog.commit(entry(expSpotify, source: spotify, track: "s1", createdAt: oldService), replacing: nil, limit: big)
    try s.catalog.commit(entry(expVanished, source: spotify, track: "s2", createdAt: oldService), replacing: nil, limit: big)
    try s.catalog.commit(entry(keepMusic, source: appleMusic, track: "m2", createdAt: freshService), replacing: nil, limit: big)
    try s.catalog.commit(entry(keepLocal, source: "local", track: "l1", createdAt: veryOld), replacing: nil, limit: big)
    try FileManager.default.removeItem(at: s.dir(expVanished))
    let staged = try s.stage()

    try s.reopen()

    let expectedKept: Set<UUID> = [keepMusic, keepLocal]
    expect(Set(s.ids) == expectedKept, "open drops expired service entries including pins")
    expect(!s.exists(expMusicPinned) && !s.exists(expSpotify), "open deletes expired service directories")
    expect(s.exists(keepMusic) && s.exists(keepLocal), "open keeps non-expired service and local directories")
    expect(s.exists(staged), "open does not sweep unrelated staged directory")
    expect(manifestEntryIDs(in: s, slot: 0) == expectedKept, "open scrubs slot 0")
    expect(manifestEntryIDs(in: s, slot: 1) == expectedKept, "open scrubs slot 1")
}

test("expiration unlinks symlinks without deleting external targets") {
    let s = try Store()
    let outside = FileManager.default.temporaryDirectory.appendingPathComponent("ReplayCatalogExternal-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    let sentinel = outside.appendingPathComponent("keep.txt")
    try Data("safe".utf8).write(to: sentinel)
    defer { try? FileManager.default.removeItem(at: outside) }

    let exp = try s.stage()
    try s.catalog.commit(entry(exp, source: appleMusic, track: "m1", createdAt: Date().addingTimeInterval(-(week + 60))), replacing: nil, limit: big)
    try FileManager.default.removeItem(at: s.dir(exp))
    try FileManager.default.createSymbolicLink(at: s.dir(exp), withDestinationURL: outside)

    try s.catalog.expireServices()
    expect(s.catalog.entries.isEmpty && !s.exists(exp), "expired symlink entry removed")
    expect(FileManager.default.fileExists(atPath: sentinel.path), "external symlink target untouched")
}

test("maintain expires service entries before fitting budget") {
    let s = try Store()
    let oldService = Date().addingTimeInterval(-(week + 60))
    let freshService = Date().addingTimeInterval(-day)
    let veryOld = Date().addingTimeInterval(-30 * day)

    let expMusicPinned = try s.stage()
    let expSpotify = try s.stage()
    let keepSpotifyPinned = try s.stage()
    let keepLocal = try s.stage()

    try s.catalog.commit(entry(expMusicPinned, source: appleMusic, track: "m1", pinned: true, createdAt: oldService), replacing: nil, limit: big)
    try s.catalog.commit(entry(expSpotify, source: spotify, track: "s1", createdAt: oldService), replacing: nil, limit: big)
    try s.catalog.commit(entry(keepSpotifyPinned, source: spotify, track: "s2", pinned: true, createdAt: freshService), replacing: nil, limit: big)
    try s.catalog.commit(entry(keepLocal, source: "local", track: "l1", played: 1, createdAt: veryOld), replacing: nil, limit: big)
    let each = s.catalog.entries[0].bytes

    // Budget fits only the two surviving entries; if expired pinned Music weren't expired first, keepLocal would be evicted.
    try s.catalog.maintain(limit: each * 2)

    let expectedKept: Set<UUID> = [keepSpotifyPinned, keepLocal]
    expect(Set(s.ids) == expectedKept, "maintain expires service entries before budget eviction")
    expect(!s.exists(expMusicPinned) && !s.exists(expSpotify), "maintain deletes expired service files")
    expect(s.exists(keepSpotifyPinned) && s.exists(keepLocal), "surviving files kept")
    expect(manifestEntryIDs(in: s, slot: 0) == expectedKept, "maintain scrubs slot 0")
    expect(manifestEntryIDs(in: s, slot: 1) == expectedKept, "maintain scrubs slot 1")

    try s.catalog.maintain(limit: 0)
    expect(s.ids == [keepSpotifyPinned], "non-expired pinned service entry still survives budget limit")
}

test("legacy manifest without createdAt expires service entries but keeps local entries") {
    let s = try Store()
    let legMusic = try s.stage()
    let legMusicPinned = try s.stage()
    let legSpotify = try s.stage()
    let legSpotifyPinned = try s.stage()
    let legLocal = try s.stage()
    let legLocalPinned = try s.stage()

    let legacyNow = Date()
    func legacyItem(_ id: UUID, source: String, track: String, pinned: Bool = false) -> LegacyEntry {
        LegacyEntry(
            id: id, source: source, trackID: track, title: "Legacy", artist: "Artist",
            model: "bs-roformer", weights: "w1", quality: "balanced", frames: 44_100,
            pinned: pinned, bytes: 1024, lastPlayed: legacyNow
        )
    }

    let manifest = LegacyManifest(
        version: 1,
        generation: 1,
        entries: [
            legacyItem(legMusic, source: appleMusic, track: "m1"),
            legacyItem(legMusicPinned, source: appleMusic, track: "m2", pinned: true),
            legacyItem(legSpotify, source: spotify, track: "s1"),
            legacyItem(legSpotifyPinned, source: spotify, track: "s2", pinned: true),
            legacyItem(legLocal, source: "local", track: "l1"),
            legacyItem(legLocalPinned, source: "local", track: "l2", pinned: true),
        ],
        exclusions: []
    )
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .secondsSince1970
    let encoded = try encoder.encode(manifest)
    try s.vault.write(encoded, to: "catalog/manifest-1")

    // Verify decoding produces createdAt == nil on ReplayEntry.
    struct DecodedManifest: Decodable { var entries: [ReplayEntry] }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .secondsSince1970
    let decoded = try decoder.decode(DecodedManifest.self, from: encoded)
    expect(decoded.entries.allSatisfy { $0.createdAt == nil }, "legacy entries decode with nil createdAt")

    try s.reopen()

    let expectedLocal: Set<UUID> = [legLocal, legLocalPinned]
    expect(Set(s.ids) == expectedLocal, "open expires all legacy service entries including pins")
    expect(s.catalog.entries.allSatisfy { $0.createdAt == nil }, "surviving legacy local entries retain nil createdAt")
    expect(!s.exists(legMusic) && !s.exists(legMusicPinned), "legacy Apple Music files deleted")
    expect(!s.exists(legSpotify) && !s.exists(legSpotifyPinned), "legacy Spotify files deleted")
    expect(s.exists(legLocal) && s.exists(legLocalPinned), "legacy local files kept")
    expect(manifestEntryIDs(in: s, slot: 0) == expectedLocal, "legacy open scrubs slot 0")
    expect(manifestEntryIDs(in: s, slot: 1) == expectedLocal, "legacy open scrubs slot 1")

    // Also verify maintain expires nil-createdAt service entries while keeping nil-createdAt local entries.
    let nilMusic = try s.stage()
    try s.catalog.commit(entry(nilMusic, source: appleMusic, track: "m3", pinned: true, createdAt: nil), replacing: nil, limit: big)
    try s.catalog.maintain(limit: big)
    expect(Set(s.ids) == expectedLocal && !s.exists(nilMusic), "maintain expires unknown-createdAt service entry")
}

test("legacy pending outputs are discarded while originals and existing versions survive") {
    let s = try Store()
    let old = try s.stage()
    var other = entry(try s.stage())
    other.model = "hq"
    var staged = other
    staged.id = try s.stage()
    for item in [entry(old, pinned: true), other, staged] {
        try s.catalog.commit(item, replacing: nil, limit: big)
    }
    let data = try s.vault.read("catalog/manifest-1")
    var manifest = try JSONSerialization.jsonObject(with: data) as! [String: Any]
    manifest["migrations"] = [["id": UUID().uuidString, "entryID": old.uuidString,
                               "model": "hq", "replace": true, "pendingDestination": staged.id.uuidString,
                               "pendingReplacement": other.id.uuidString]]
    try s.vault.write(JSONSerialization.data(withJSONObject: manifest), to: "catalog/manifest-1")
    try s.reopen()
    expect(s.ids == [old, other.id], "both existing models kept")
    expect(s.exists(old) && s.exists(other.id) && !s.exists(staged.id), "only staged output discarded")
    expect(s.catalog.entries.map(\.pinned) == [true, false], "pins remain scoped")
    for slot in 0...1 {
        let data = try s.vault.read("catalog/manifest-\(slot)")
        let cleaned = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        expect(cleaned["migrations"] == nil, "legacy jobs omitted from both slots")
    }
    try s.stage(staged.id)
    try FileManager.default.removeItem(at: s.slot(1))
    try s.reopen()
    expect(s.ids == [old, other.id], "fallback cannot resurrect staged data")
}

test("model versions share the budget and preserve individual pins and clears") {
    let s = try Store()
    let old = try s.stage()
    var second = entry(try s.stage(), played: 1)
    second.model = "hq"
    try s.catalog.commit(entry(old, pinned: true), replacing: nil, limit: big)
    try s.catalog.commit(second, replacing: nil, limit: big)
    try s.reopen()
    let budget = s.catalog.entries.reduce(Int64(0)) { $0 + $1.bytes }
    let latest = try s.stage()
    try s.catalog.commit(entry(latest, track: "different", played: 2), replacing: nil, limit: budget)
    expect(s.ids == [old, latest] && !s.exists(second.id), "only unpinned version evicted")
    try s.stage(second.id)
    try s.catalog.commit(second, replacing: nil, limit: big)
    try s.catalog.pinAll(second.id)
    try s.reopen()
    expect(s.catalog.entries.filter(\.pinned).map(\.id) == [old, second.id], "pin all versions for one song")
    try s.catalog.clear(model: second.model)
    try s.reopen()
    expect(s.ids == [old, latest] && !s.exists(second.id), "clear one model only")
}

test("model invalidation preserves scoped pins until expiration") {
    let s = try Store()
    let old = try s.stage()
    try s.catalog.commit(entry(old, source: spotify, pinned: true), replacing: nil, limit: big)
    try s.catalog.invalidate(old)
    try s.reopen()
    let better = try s.stage()
    var item = entry(better, source: spotify)
    item.weights = "new"
    try s.catalog.commit(item, replacing: nil, limit: big)
    expect(s.catalog.entries[0].pinned, "pin follows same model")
    try s.catalog.invalidate(better)
    try s.catalog.expireServices(at: Date().addingTimeInterval(week + 1))
    try s.reopen()
    item.id = try s.stage()
    try s.catalog.commit(item, replacing: nil, limit: big)
    expect(!s.catalog.entries[0].pinned, "expired pin forgotten")
}

test("independently captured service versions keep separate expirations") {
    let s = try Store()
    let original = entry(try s.stage(), source: appleMusic, createdAt: Date().addingTimeInterval(-day))
    var dest = entry(try s.stage(), source: appleMusic)
    dest.model = "hq"
    try s.catalog.commit(original, replacing: nil, limit: big)
    try s.catalog.commit(dest, replacing: nil, limit: big)
    try s.catalog.expireServices(at: Date().addingTimeInterval(6 * day + 1))
    try s.reopen()
    expect(s.ids == [dest.id] && !s.exists(original.id), "only older capture expires")
}

test("cross-model and lower quality replacement refused") {
    let s = try Store()
    let old = try s.stage()
    try s.catalog.commit(entry(old, pinned: true), replacing: nil, limit: big)
    var target = entry(try s.stage())
    target.model = "another-model"
    target.quality = "Studio"
    try s.catalog.commit(target, replacing: nil, limit: big)
    var replacement = target
    replacement.id = try s.stage()
    expectThrows(.invalidReplacement(old)) {
        try s.catalog.commit(replacement, replacing: old, limit: big)
    }
    try s.reopen()
    expect(s.ids == [old, target.id] && !s.exists(replacement.id), "both originals preserved")
    var lesser = target
    lesser.id = try s.stage()
    lesser.quality = "Responsive"
    expectThrows(.invalidReplacement(target.id)) {
        try s.catalog.commit(lesser, replacing: target.id, limit: big)
    }
    expect(!s.exists(lesser.id) && s.exists(target.id), "no downgrades")
}

print(failures == 0 ? "OK: \(checks) checks passed" : "FAILED: \(failures) of \(checks) checks")
exit(failures == 0 ? 0 : 1)
