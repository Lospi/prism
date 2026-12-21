import Foundation
import CryptoKit
import Observation
import Synchronization
#if PRISM_REPLAY_AUDIT
import OSLog
#endif

nonisolated struct ReplayIntent: Sendable, Equatable {
    var source: String
    var trackID: String
    var title: String
    var artist: String
    var frames: Int
    var model: String
    var quality: String
    var continuous: Bool
    var limit: Int64
    var action: Action = .normal
    var pass: ReplayPass? = nil
    var allowsOverlap = false
    var positionClock: ReplayPositionClock? = nil
    var musicEQKey: String? = nil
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
    var continuous = prefs.object(forKey: "replay.continuous") as? Bool ?? true {
        didSet { save(continuous, "continuous") }
    }
    var capacityGB = prefs.object(forKey: "replay.capacityGB") as? Int ?? 10 {
        didSet { save(capacityGB, "capacityGB"); refresh() }
    }
    private(set) var verificationRetries = 0
    private(set) var syncFailures = 0
    private(set) var liveFallbacks = 0
    private(set) var exclusions: [ReplayExclusion] = []
    private var queuedRebuildIDs: Set<UUID> = []
    var rebuildQueued: Bool { selectedVersion.map { queuedRebuildIDs.contains($0.id) } ?? false }
    var currentTrackExcluded: Bool {
        exclusions.contains { $0.source == selection?.source && $0.trackID == selection?.trackID }
    }
    var status = "Live"
    var message = ""
    var entries: [ReplayEntry] = []
    var currentID: UUID?

    private(set) var musicEQKey: String?
    private(set) var musicEQChanged = false

    var musicEQWarning: String? {
        guard let selection, selection.source == NowPlaying.music, !selection.allowsOverlap else { return nil }
        guard let key = selection.musicEQKey else {
            return "Prism can’t check Music’s EQ. Smart Cache needs Automation access to Music."
        }
        if musicEQChanged {
            return "Music’s EQ changed. Prism will process this listen live and check for a matching version at the next song start."
        }
        if key != "off" {
            return "Music’s EQ is on. Prism saves separate versions for each EQ setting. Turn EQ off for more reliable matches."
        }
        if selectedVersion == nil && entries.contains(where: {
            $0.source == selection.source && $0.trackID == selection.trackID && $0.model == selection.model
        }) {
            return "No saved version matches Music’s current EQ. A complete listen can save a new version."
        }
        return nil
    }

    func storageSummary(for model: String? = nil) -> ReplayStorageSummary {
        ReplayStorageSummary(entries, model: model, musicEQKey: musicEQKey)
    }

    var hasTrack: Bool { selection != nil }
    var protectingTransitions: Bool { selection?.allowsOverlap == true }
    var selectedVersion: ReplayEntry? {
        guard let selection else { return nil }
        return entries.first {
            $0.source == selection.source && $0.trackID == selection.trackID &&
                $0.model == selection.model && $0.matchesMusicEQ(selection.musicEQKey) && $0.isComplete && !$0.isExpired()
        }
    }
    var hitRate: Double { attempts == 0 ? 0 : Double(hits) / Double(attempts) }
    var secondsSaved = 0.0
    private var hits = 0
    private var attempts = 0
    private var selection: ReplayIntent?
    private var lastUpdate = Date.distantPast
    @ObservationIgnored private var nextPositionCheck = 0.0

    #if PRISM_REPLAY_AUDIT
    private static let auditLog = Logger(subsystem: "com.mattfalconer.Prism", category: "audit")
    @ObservationIgnored private var lastAudit: [String: String] = [:]

    /// One line per change on each channel. Fixed labels only: never IDs,
    /// titles or paths. update() runs per player tick, so repeats are dropped.
    private func audit(_ channel: String, _ event: String) {
        guard lastAudit[channel] != event else { return }
        lastAudit[channel] = event
        Self.auditLog.notice("replay \(channel, privacy: .public): \(event, privacy: .public)")
    }

    private static func sourceLabel(_ source: String?) -> String {
        switch source {
        case NowPlaying.music: "music"
        case NowPlaying.spotify: "spotify"
        case nil: "none"
        default: "other"
        }
    }

    /// Re-evaluates update()'s eligibility guard in the same order to name the first failure.
    private func ineligibility(_ player: NowPlaying, model: SeparationModel) -> String {
        if !enabled { return "Smart Cache off" }
        if store !== ReplayStore.shared { return "temporary cache active" }
        if player.awaitingTransitionSetting { return "awaiting transition setting" }
        if !player.isPlaying { return "not playing" }
        guard let source = player.bundleID else { return "no player source" }
        if source == NowPlaying.music {
            if !Self.musicAllowed { return "music not permitted in this build" }
            if !music { return "music consent not given" }
        } else if source == NowPlaying.spotify {
            if !Self.spotifyAllowed { return "spotify not permitted in this build" }
            if !spotify { return "spotify consent not given" }
        } else { return "unsupported player" }
        if model != .roformer && model != .instHQ3 { return "unsupported model" }
        guard let track = player.track, !track.id.isEmpty, track.id != track.title,
              Self.validTrack(source: source, id: track.id) else { return "missing or invalid track identity" }
        guard let seconds = track.duration, seconds.isFinite, seconds > 0 else { return "unknown duration" }
        if seconds > 86_400 { return "duration too long" }
        return "unknown"
    }
    #endif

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
        // Revocation is immediate. Unrelated settings must not restart a listen.
        if !enabled || (selection?.source == NowPlaying.music && !music)
            || (selection?.source == NowPlaying.spotify && !spotify) {
            #if PRISM_REPLAY_AUDIT
            if selection != nil { audit("selection", enabled ? "revoked: consent withdrawn" : "revoked: Smart Cache off") }
            #endif
            publish(nil)
        }
    }

    private func publish(_ next: ReplayIntent?) {
        guard selection != next else { return }
        if selection?.pass !== next?.pass, selection?.pass?.ended != true { selection?.pass?.cancel(reason: "selection replaced") }
        if next == nil { musicEQChanged = false }
        selection = next
        currentID = nil
        status = "Live"
        message = next?.allowsOverlap == true ? "Smart Cache is paused while song transitions are enabled." : ""
        Self.intent.withLock { $0 = next }
        #if PRISM_REPLAY_AUDIT
        audit("status", message.isEmpty ? status : "\(status) (\(message))")
        #endif
    }

    func update(_ player: NowPlaying, model: SeparationModel, mode: LatencyMode) {
        if enabled, Date().timeIntervalSince(lastUpdate) > 60 { refresh() }
        let now = ProcessInfo.processInfo.systemUptime
        if player.bundleID == NowPlaying.music, musicEQKey != player.musicEQKey {
            musicEQKey = player.musicEQKey
        }
        if let old = selection, old.source == player.bundleID {
            if old.source == NowPlaying.music && old.musicEQKey != musicEQKey {
                old.pass?.cancel(reason: "Music EQ changed")
                if !player.isPlaying, !player.stopped, player.track?.id == old.trackID,
                   old.model == model.rawValue, enabled, music {
                    var held = old
                    held.musicEQKey = musicEQKey
                    held.action = .bypass
                    held.pass = nil
                    musicEQChanged = true
                    publish(held)
                    return
                }
            }
            if player.stopped || (player.isPlaying && player.track?.id != old.trackID) {
                old.pass?.end(now: player.transportStamp)
            } else if !player.isPlaying, player.track?.id == old.trackID,
                      old.model == model.rawValue, old.source != NowPlaying.music || old.musicEQKey == musicEQKey {
                // Engine hold preserves unplayed frames. A fresh playhead check
                // on resume must still agree with the pre-pause clock.
                old.pass?.pause(now: player.transportStamp)
                nextPositionCheck = 0
                #if PRISM_REPLAY_AUDIT
                audit("selection", "held: paused")
                #endif
                return
            }
        }
        guard enabled, store === ReplayStore.shared, !player.awaitingTransitionSetting, player.isPlaying, let source = player.bundleID,
              (source == NowPlaying.music && music && Self.musicAllowed) ||
              (source == NowPlaying.spotify && spotify && Self.spotifyAllowed),
              model == .roformer || model == .instHQ3,
              let track = player.track, !track.id.isEmpty, track.id != track.title,
              Self.validTrack(source: source, id: track.id),
              let seconds = track.duration, seconds.isFinite, seconds > 0,
              seconds <= 86_400 else {
            #if PRISM_REPLAY_AUDIT
            audit("selection", "disabled: " + ineligibility(player, model: model))
            #endif
            publish(nil)
            return
        }
        var next = ReplayIntent(source: source, trackID: track.id, title: track.title, artist: track.artist,
            frames: Int((seconds * Double(ReplayIndex.rate)).rounded()), model: model.rawValue,
            quality: model == .roformer ? mode.title : "Inst HQ3", continuous: continuous,
            limit: limit)
        next.musicEQKey = source == NowPlaying.music ? musicEQKey : nil
        next.allowsOverlap = player.allowsOverlap
        next.positionClock = player.replayClock
        let sameSong = selection?.source == source && selection?.trackID == track.id
            && selection?.positionClock === player.replayClock
        if !sameSong { musicEQChanged = false }
        else if selection?.musicEQKey != next.musicEQKey, selection?.musicEQKey != nil {
            musicEQChanged = true
        }
        if let old = selection, sameSong, old.model == next.model {
            next.action = old.action
            next.continuous = old.continuous
            next.limit = old.limit
            // A preset change affects the next pass, never restarts this selection.
            next.quality = old.quality
            // Keep the precise clock if a later notification drops the fraction.
            // Allow a newer precise reading to supersede a truncated one.
            if ReplayEntry.durationMatches(source: source, frames: old.frames, reported: next.frames),
               next.frames <= old.frames || next.frames - old.frames <= 44 {
                next.frames = old.frames
            }
            if next.frames == old.frames && old.quality == next.quality {
                next.pass = old.pass
                next.pass?.resume(now: player.transportStamp)
            }
        }
        if next.allowsOverlap || musicEQChanged {
            next.pass = nil
            next.action = .bypass
        } else if source == NowPlaying.music && next.musicEQKey == nil {
            next.pass = nil
        } else if next.pass == nil && next.action != .bypass && !sameSong {
            next.pass = ReplayPass(frames: next.frames, now: now, musicOpening: source == NowPlaying.music)
            if entries.contains(where: { $0.source == source && $0.trackID == track.id &&
                $0.model == next.model && $0.matchesMusicEQ(next.musicEQKey) && queuedRebuildIDs.contains($0.id) }) {
                next.action = .rebuild
            }
            nextPositionCheck = 0
        }
        publish(next)
        #if PRISM_REPLAY_AUDIT
        audit("selection", "active: source=\(Self.sourceLabel(source)) action=\(next.action) overlap=\(next.allowsOverlap) pass=\(next.pass != nil) excluded=\(currentTrackExcluded)")
        #endif
        if !next.allowsOverlap, now >= nextPositionCheck {
            let pass = next.pass
            nextPositionCheck = now + (pass?.valid == true && (pass?.awaitingClock == true || pass?.needsConfirmation == true) ? 0.25 : 0.9)
            player.checkReplayPosition(pass, trackID: track.id)
        }
    }

    nonisolated static func validTrack(source: String, id: String) -> Bool {
        if source == "com.spotify.client" {
            return id.hasPrefix("spotify:track:") && id.count == 36 &&
                id.dropFirst(14).allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
        }
        return source == "com.apple.Music" && id.count == 16 &&
            id.allSatisfy { $0.isHexDigit } && id.contains { $0 != "0" }
    }

    func recordSync(for intent: ReplayIntent, retry: Bool, failure: Bool, fallback: Bool) {
        guard selection == intent else { return }
        if retry { verificationRetries += 1 }
        if failure { syncFailures += 1 }
        if fallback { liveFallbacks += 1 }
    }

    func report(_ value: String, for intent: ReplayIntent, id: UUID?, hit: Bool? = nil, saved: Double = 0, reason: String? = nil) {
        guard selection == intent else { return }
        currentID = id
        status = value
        if protectingTransitions { message = "Smart Cache is paused while song transitions are enabled." }
        else if currentTrackExcluded { message = "This song is excluded from Smart Cache." }
        else if let reason { message = reason }
        else if value == "Caching" { message = "Waiting for a complete listen." }
        else if value == "Live" && intent.action == .bypass { message = "Using live processing for this listen." }
        else { message = "" }
        if let hit { attempts += 1; if hit { hits += 1 } }
        secondsSaved += saved
        #if PRISM_REPLAY_AUDIT
        audit("status", message.isEmpty ? value : "\(value) (\(message))")
        #endif
    }

    var limit: Int64 { Int64(min(100, max(1, capacityGB))) * 1_000_000_000 }

    private func edit(_ operation: @escaping @Sendable (ReplayCatalog) throws -> Void) {
        let store = self.store
        store.queue.async {
            do {
                let catalog = try store.open().1
                try operation(catalog)
                let list = catalog.entries.filter { $0.isComplete && !$0.isExpired() }
                let queue = catalog.queuedRebuildIDs
                let excluded = catalog.excludedSongs
                Task { @MainActor in
                    let control = ReplayControl.shared
                    guard control.store === store else { return }
                    control.entries = list
                    control.queuedRebuildIDs = queue
                    control.exclusions = excluded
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
                        control.exclusions = []
                        control.queuedRebuildIDs = []
                        control.verificationRetries = 0
                        control.syncFailures = 0
                        control.liveFallbacks = 0
                        control.hits = 0
                        control.attempts = 0
                        control.secondsSaved = 0
                    }
                } catch {
                    Task { @MainActor in
                        ReplayControl.shared.message = "Smart Cache could not delete all cached files. Try Clear All again."
                    }
                }
            }
            return
        }
        let store = self.store
        edit { catalog in
            store.invalidate(source: source)
            try catalog.clear(source: source)
        }
    }

    func restore(_ item: ReplayExclusion) {
        edit { try $0.restore(source: item.source, trackID: item.trackID) }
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

    func processLive() {
        #if PRISM_REPLAY_AUDIT
        if selection != nil { audit("selection", "bypass: live processing requested") }
        #endif
        var next = selection; next?.action = .bypass; next?.pass = nil; publish(next)
    }
    func rebuild() {
        guard let selected = selectedVersion, !protectingTransitions else { return }
        edit { try $0.queueRebuild(source: selected.source, trackID: selected.trackID, model: selected.model, musicEQKey: selected.musicEQKey) }
    }
    func exclude() {
        guard let selected = selection else { return }
        processLive()
        edit { try $0.exclude(source: selected.source, trackID: selected.trackID, title: selected.title, artist: selected.artist) }
    }
}
