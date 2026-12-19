import Foundation
import CryptoKit
import Observation
import Synchronization

nonisolated struct ReplayIntent: Sendable, Equatable {
    var source: String
    var trackID: String
    var title: String
    var artist: String
    var frames: Int
    var model: String
    var quality: String
    var continuous: Bool
    var batteryUpgrades: Bool
    var idleMinutes: Int
    var limit: Int64
    var action: Action = .normal
    enum Action { case normal, bypass, rebuild }
}

/// Availability and permission are separate. A beta build cannot itself grant
/// permission to retain a subscription recording.
@Observable
final class ReplayControl {
    static let shared = ReplayControl()
    #if PRISM_REPLAY
    nonisolated static let available = true
    #else
    nonisolated static let available = false
    #endif
    #if PRISM_REPLAY && PRISM_LOCAL_ENCLAVE && PRISM_SERVICE_REPLAY
    static let musicAllowed = true
    static let spotifyAllowed = true
    #else
    static let musicAllowed = false
    static let spotifyAllowed = false
    #endif
    nonisolated static let intent = Mutex<ReplayIntent?>(nil)
    private static let prefs = UserDefaults.standard
    var enabled = prefs.bool(forKey: "replay.enabled") {
        didSet {
            save(enabled, "enabled")
            if enabled { refresh() }
        }
    }
    var music = prefs.bool(forKey: "replay.musicConsentV1") { didSet { save(music, "musicConsentV1") } }
    var spotify = prefs.bool(forKey: "replay.spotifyConsentV1") { didSet { save(spotify, "spotifyConsentV1") } }
    var continuous = prefs.bool(forKey: "replay.continuous") { didSet { save(continuous, "continuous") } }
    var batteryUpgrades = prefs.bool(forKey: "replay.batteryUpgrades") { didSet { save(batteryUpgrades, "batteryUpgrades") } }
    var capacityGB = prefs.object(forKey: "replay.capacityGB") as? Int ?? 10 {
        didSet { save(capacityGB, "capacityGB"); refresh() }
    }
    var maxMinutes = prefs.object(forKey: "replay.maxMinutes") as? Int ?? 20 {
        didSet { save(maxMinutes, "maxMinutes") }
    }
    var idleMinutes = prefs.object(forKey: "replay.idleMinutes") as? Int ?? 15 {
        didSet { save(idleMinutes, "idleMinutes") }
    }
    var status = "Live"
    var message = ""
    var entries: [ReplayEntry] = []
    var currentID: UUID?

    func songCount(for model: String? = nil) -> Int {
        var songs = Set<[String]>()
        for entry in entries where model == nil || entry.model == model {
            songs.insert([entry.source, entry.trackID])
        }
        return songs.count
    }

    var hasTrack: Bool { selection != nil }
    var hitRate: Double { attempts == 0 ? 0 : Double(hits) / Double(attempts) }
    var secondsSaved = 0.0
    private var hits = 0
    private var attempts = 0
    private var selection: ReplayIntent?
    private var lastUpdate = Date.distantPast

    private(set) var store = ReplayStore.shared
    #if PRISM_REPLAY
    func useTemporaryCache() {
        do {
            publish(nil)
            let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            store = ReplayStore(root: root, vault: try ReplayVault(root: root, key: SymmetricKey(size: .bits256)))
            entries = []
            message = "Temporary local cache. Service caching requires persistent storage."
            refresh()
        } catch { message = "Could not create temporary storage." }
    }

    func localResult(_ entry: ReplayEntry, hit: Bool) {
        attempts += 1
        if hit { hits += 1; secondsSaved += entry.processingSeconds ?? 0 }
        refresh()
    }
    #endif
    private init() {
        guard Self.available else { return }
        if !Self.musicAllowed && !Self.spotifyAllowed {
            message = "Subscription caching is unavailable pending permission review."
        }
        if enabled { refresh() }
    }

    private func save(_ value: Any, _ key: String) {
        Self.prefs.set(value, forKey: "replay." + key)
        publish(nil)
    }

    private func publish(_ next: ReplayIntent?) {
        guard selection != next else { return }
        selection = next
        currentID = nil
        status = "Live"
        Self.intent.withLock { $0 = next }
    }

    func update(_ player: NowPlaying, model: SeparationModel, mode: LatencyMode) {
        if enabled, Date().timeIntervalSince(lastUpdate) > 60 { refresh() }
        guard enabled, store === ReplayStore.shared, player.isPlaying, let source = player.bundleID,
              (source == NowPlaying.music && music && Self.musicAllowed) ||
              (source == NowPlaying.spotify && spotify && Self.spotifyAllowed),
              model == .roformer || model == .instHQ3,
              let track = player.track, !track.id.isEmpty, track.id != track.title,
              Self.validTrack(source: source, id: track.id),
              let seconds = track.duration, seconds.isFinite, seconds > 0,
              seconds < Double(Int.max / ReplayIndex.rate),
              maxMinutes == 0 || seconds <= Double(maxMinutes) * 60 else { publish(nil); return }
        var next = ReplayIntent(source: source, trackID: track.id, title: track.title, artist: track.artist,
            frames: Int((seconds * Double(ReplayIndex.rate)).rounded()), model: model.rawValue,
            quality: model == .roformer ? mode.title : "Inst HQ3", continuous: continuous,
            batteryUpgrades: batteryUpgrades, idleMinutes: idleMinutes, limit: limit)
        if selection?.source == source, selection?.trackID == track.id, selection?.model == next.model {
            next.action = selection?.action ?? .normal
        }
        publish(next)
    }

    nonisolated static func validTrack(source: String, id: String) -> Bool {
        if source == "com.spotify.client" {
            return id.hasPrefix("spotify:track:") && id.count == 36 &&
                id.dropFirst(14).allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
        }
        return source == "com.apple.Music" && id.count == 16 &&
            id.allSatisfy { $0.isHexDigit } && id.contains { $0 != "0" }
    }

    func report(_ value: String, for intent: ReplayIntent, id: UUID?, hit: Bool? = nil, saved: Double = 0) {
        guard selection == intent else { return }
        currentID = id
        status = value
        if let hit { attempts += 1; if hit { hits += 1 } }
        secondsSaved += saved
    }

    var limit: Int64 { Int64(min(100, max(1, capacityGB))) * 1_000_000_000 }

    private func edit(_ operation: @escaping @Sendable (ReplayCatalog) throws -> Void) {
        let store = self.store
        store.queue.async {
            do {
                let catalog = try store.open().1
                try operation(catalog)
                let list = catalog.entries
                Task { @MainActor in
                    let control = ReplayControl.shared
                    guard control.store === store else { return }
                    control.entries = list
                }
            } catch let error as ReplayCatalogError {
                Task { @MainActor in
                    let control = ReplayControl.shared
                    guard control.store === store else { return }
                    switch error {
                    case .insufficientSpace:
                        control.message = "Not enough room. Increase the cache size or remove unused versions."
                    case .notFound, .invalidReplacement, .duplicate:
                        control.message = "These versions changed. Check the cache list and try again."
                    default:
                        control.message = "Could not update the cache. Check storage and Keychain access."
                    }
                }
            } catch {
                Task { @MainActor in if ReplayControl.shared.store === store { ReplayControl.shared.message = "Storage unavailable. Check Keychain access or use the temporary cache." } }
            }
        }
    }

    func refresh() {
        guard enabled else { return }
        let store = self.store
        lastUpdate = Date()
        let budget = limit
        edit { _ in try store.maintain(limit: budget, force: true) }
    }

    func disable(delete: Bool) {
        enabled = false
        #if PRISM_REPLAY
        ReplayLocalPlayer.shared.reset()
        #endif
        let store = self.store
        store.queue.async { store.invalidate(source: nil) }
        if delete {
            clear(source: nil)
        }
    }

    func clear(source: String?) {
        #if PRISM_REPLAY
        if source == nil || source == "local" { ReplayLocalPlayer.shared.reset() }
        #endif
        if selection?.source == source || source == nil { processLive() }
        guard let source else {
            let store = self.store
            store.queue.async {
                do {
                    try store.deleteAll()
                    // A session-only store can hide a persistent catalog after
                    // a Keychain failure. Clear All must remove both roots.
                    if store !== ReplayStore.shared {
                        let persistent = ReplayStore.shared
                        try persistent.queue.sync { try persistent.deleteAll() }
                    }
                    Task { @MainActor in
                        let control = ReplayControl.shared
                        control.entries = []
                        control.hits = 0
                        control.attempts = 0
                        control.secondsSaved = 0
                    }
                } catch {
                    Task { @MainActor in
                        ReplayControl.shared.message = "Instant Replay could not delete all cached files. Try Clear All again."
                    }
                }
            }
            return
        }
        let store = self.store
        edit { catalog in
            store.invalidate(source: source)
            if source == "local" { try store.clearResume() }
            try catalog.clear(source: source)
        }
    }

    func pinAll(_ id: UUID) {
        edit { try $0.pinAll(id) }
    }

    func clear(model: String) {
        #if PRISM_REPLAY
        if ReplayLocalPlayer.shared.track?.entry.model == model { ReplayLocalPlayer.shared.reset() }
        #endif
        if selection?.model == model { processLive() }
        let store = self.store
        edit { catalog in
            store.invalidate(model: model)
            try catalog.clear(model: model)
        }
    }

    func pin(_ id: UUID) {
        edit { catalog in
            if catalog.entries.contains(where: { $0.id == id && $0.pinned }) { try catalog.unpin(id) }
            else { try catalog.pin(id) }
        }
    }
    func remove(_ id: UUID) {
        #if PRISM_REPLAY
        if ReplayLocalPlayer.shared.track?.entry.id == id { ReplayLocalPlayer.shared.reset() }
        #endif
        if currentID == id { processLive() }
        edit { try $0.remove(id) }
    }

    func processLive() { var next = selection; next?.action = .bypass; publish(next) }
    func rebuild() { var next = selection; next?.action = .rebuild; publish(next) }
    func exclude() {
        guard let selected = selection else { return }
        processLive()
        edit { try $0.exclude(source: selected.source, trackID: selected.trackID) }
    }
}
