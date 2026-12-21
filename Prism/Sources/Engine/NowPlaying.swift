import AppKit
import CryptoKit
import Foundation
import os
import Synchronization

/// One transport identity, independent of the output device and model.
/// Search hint only. Neither a verified audio position nor capture evidence.
nonisolated final class ReplayPositionClock: Sendable, Equatable {
    static func == (lhs: ReplayPositionClock, rhs: ReplayPositionClock) -> Bool { lhs === rhs }
    private struct Reading {
        var seconds: Double?
        var stamp = -Double.infinity
        var playing = false
    }
    private let reading = Mutex(Reading())

    func transport(playing: Bool, seconds: Double?, at stamp: Double) {
        guard stamp.isFinite else { return }
        reading.withLock { value in
            guard stamp >= value.stamp else { return }
            let previous = value.seconds.map { $0 + (value.playing ? stamp - value.stamp : 0) }
            let next = seconds ?? previous
            value = Reading(seconds: next.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil },
                            stamp: stamp, playing: playing)
        }
    }

    func observe(seconds: Double, at stamp: Double) {
        guard seconds.isFinite, seconds >= 0, stamp.isFinite else { return }
        reading.withLock { value in
            guard value.playing, stamp >= value.stamp else { return }
            value.seconds = seconds
            value.stamp = stamp
        }
    }

    func estimate(at now: Double = ProcessInfo.processInfo.systemUptime) -> Double? {
        reading.withLock { value in
            let age = now - value.stamp
            guard value.playing, let seconds = value.seconds, (0...8).contains(age) else { return nil }
            return seconds + age
        }
    }
}

nonisolated let prismLog = Logger(subsystem: "com.mattfalconer.Prism", category: "live")

/// Music's preferences are hints. An unknown style may still blend songs.
nonisolated enum MusicTransition: Equatable, Sendable {
    case off, crossfade(seconds: Int?), autoMix, other

    static func read(_ value: (String) -> NSNumber?) -> Self {
        // The legacy key can remain true with the master switch off.
        let master = value("TransitionsEnabled")
        guard (master ?? value("crossfadeEnabled"))?.boolValue == true else { return .off }
        let style = value("TransitionStyle")?.doubleValue
        if style == 1 { return .autoMix }
        guard style == 0 || (master == nil && style == nil) else { return .other }
        let seconds = value("crossfadeSeconds").flatMap { Int(exactly: $0.doubleValue) }
        return .crossfade(seconds: seconds.flatMap { (1...12).contains($0) ? $0 : nil })
    }

    var title: String? {
        switch self {
        case .off: nil
        case .crossfade(let seconds): "Crossfade enabled" + (seconds.map { " · \($0)s" } ?? "")
        case .autoMix: "AutoMix enabled"
        case .other: "Song transitions enabled"
        }
    }
}

/// Follows Spotify and Apple Music through the notifications they broadcast, so the pipeline can
/// hold on pause (instant, no latency on resume) and drop stale audio on a skip or seek.
@Observable
final class NowPlaying {
    struct Track: Equatable {
        var id: String
        var title: String
        var artist: String
        var album: String
        var duration: Double?
        var artwork: URL?
    }

    enum Event { case paused, resumed, jumped, ended }

    private(set) var track: Track?
    private(set) var isPlaying = false
    private(set) var stopped = false
    private(set) var transportStamp = ProcessInfo.processInfo.systemUptime
    /// True when macOS refused to let Prism control the player (Automation permission).
    private(set) var automationDenied = false
    private let readPreference: ((String) -> NSNumber?)?
    @ObservationIgnored private var readingTransitions = false
    private(set) var awaitingTransitionSetting = false
    private(set) var musicTransition: MusicTransition = .off
    /// A global EQ hint only. Per-track processing can differ, so audio still has to match.
    private(set) var musicEQKey: String?
    @ObservationIgnored var shouldMonitorMusicEQ: () -> Bool = { false }
    @ObservationIgnored var onMusicEQChange: (() -> Void)?
    @ObservationIgnored private var eqRequest: UUID?

    nonisolated static func musicEQName(_ key: String?) -> String? {
        guard let key, key.hasPrefix("on:") else { return nil }
        let parts = key.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        return parts.count == 3 ? String(parts[2]) : nil
    }

    nonisolated static func eqKey(preset: String, levels: [Double]) -> String? {
        // Preamp followed by bands 1–10. Custom presets can change without being renamed.
        guard !preset.isEmpty, levels.count == 11, levels.allSatisfy(\.isFinite) else { return nil }
        let payload = levels.map { String($0 == 0 ? 0 : $0.bitPattern, radix: 16) }.joined(separator: ",")
        let hash = SHA256.hash(data: Data(payload.utf8)).map { String(format: "%02x", $0) }.joined()
        return "on:\(hash):\(preset)"
    }

    nonisolated static func readMusicEQ() -> String? {
        // Never launch Music or request Automation access on behalf of the monitor.
        let id = "com.apple.Music"
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty,
              AEDeterminePermissionToAutomateTarget(NSAppleEventDescriptor(bundleIdentifier: id).aeDesc,
                                                    typeWildCard, typeWildCard, false) == noErr else { return nil }
        let source = """
        if application id "com.apple.Music" is not running then return {}
        with timeout of 1 second
            tell application "Music"
                if not EQ enabled then return {"off"}
                set p to properties of current EQ preset
                return {name of p, preamp of p, band 1 of p, band 2 of p, band 3 of p, band 4 of p, band 5 of p, band 6 of p, band 7 of p, band 8 of p, band 9 of p, band 10 of p}
            end tell
        end timeout
        """
        var error: NSDictionary?
        guard let result = NSAppleScript(source: source)?.executeAndReturnError(&error),
              error == nil, let name = result.atIndex(1)?.stringValue else { return nil }
        if result.numberOfItems == 1, name == "off" { return "off" }
        guard result.numberOfItems == 12 else { return nil }
        return eqKey(preset: name, levels: (2...12).compactMap { result.atIndex($0)?.doubleValue })
    }

    private func refreshMusicEQ() {
        guard shouldMonitorMusicEQ() else {
            eqRequest = nil
            musicEQKey = nil
            return
        }
        guard eqRequest == nil else { return }
        let request = UUID()
        eqRequest = request
        Self.scripts.async { [weak self] in
            let key = Self.readMusicEQ()
            Task { @MainActor [weak self] in
                guard let self, eqRequest == request else { return }
                eqRequest = nil
                guard shouldMonitorMusicEQ(), musicEQKey != key else { return }
                musicEQKey = key
                onMusicEQChange?()
            }
        }
    }

    var allowsOverlap: Bool { musicTransition != .off }
    @ObservationIgnored private var transitionPoll: Task<Void, Never>?

    func refreshMusicTransition() {
        guard bundleID == Self.music else {
            musicTransition = .off
            awaitingTransitionSetting = false
            return
        }
        if let readPreference {
            musicTransition = .read(readPreference)
            return
        }
        refreshMusicEQ()
        // CFPreferences can block on a Media Library consent prompt. Keep
        // at most one read in flight and leave playback responsive.
        guard !readingTransitions else { return }
        readingTransitions = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let next = MusicTransition.read {
                CFPreferencesCopyAppValue($0 as CFString, "com.apple.Music" as CFString) as? NSNumber
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                readingTransitions = false
                guard bundleID == Self.music else { return }
                if musicTransition != next { musicTransition = next }
                awaitingTransitionSetting = false
            }
        }
    }

    private func monitorTransitions() {
        transitionPoll?.cancel()
        transitionPoll = nil
        awaitingTransitionSetting = bundleID == Self.music && readPreference == nil
        refreshMusicTransition()
        guard bundleID == Self.music else { return }
        transitionPoll = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                guard let self, self.bundleID == Self.music else { return }
                self.refreshMusicTransition()
            }
        }
    }

    @ObservationIgnored private var pendingPause: Task<Void, Never>?
    @ObservationIgnored private var segueUntil = 0.0
    @ObservationIgnored private var directCommandUntil = 0.0
    /// The app the notifications should come from (the tapped app). Changing it forgets the last
    /// app's track, so the header and the pause hold never show or act on another app's state.
    var bundleID: String? {
        didSet {
            guard bundleID != oldValue else { return }
            eqRequest = nil
            musicEQKey = nil
            monitorTransitions()
            pendingPause?.cancel()
            pendingPause = nil
            segueUntil = 0
            directCommandUntil = 0
            replayClock = ReplayPositionClock()
            lastPlayhead = nil
            track = nil
            isPlaying = false
            stopped = false
            position = nil
            automationDenied = false
        }
    }
    var onEvent: ((Event) -> Void)?

    @ObservationIgnored private(set) var replayClock = ReplayPositionClock()
    @ObservationIgnored private var lastPlayhead: (seconds: Double, stamp: Double)?
    private var position: Double?
    private var positionStamp = Date()
    private var observers: [NSObjectProtocol] = []
    private var artworkCache: [String: URL] = [:]

    static let spotify = "com.spotify.client"
    static let music = "com.apple.Music"

    init(readPreference: ((String) -> NSNumber?)?) {
        self.readPreference = readPreference
    }

    convenience init() {
        self.init(readPreference: nil)
        let center = DistributedNotificationCenter.default()
        for (name, app) in [("com.spotify.client.PlaybackStateChanged", Self.spotify), ("com.apple.Music.playerInfo", Self.music)] {
            observers.append(center.addObserver(forName: .init(name), object: nil, queue: .main) { [weak self] note in
                nonisolated(unsafe) let info = note.userInfo ?? [:]
                MainActor.assumeIsolated { self?.receive(info, from: app) }
            })
        }
    }

    var supportsTransport: Bool { bundleID == Self.spotify || bundleID == Self.music }

    private func predictedPosition(at date: Date = Date()) -> Double? {
        guard let position else { return nil }
        return isPlaying ? position + date.timeIntervalSince(positionStamp) : position
    }

    #if PROMO
    private var promoLocked = false

    func promoShow(title: String, artist: String, album: String, artwork: URL) {
        promoLocked = true
        bundleID = Self.spotify
        isPlaying = true
        track = Track(id: "promo", title: title, artist: artist, album: album, duration: nil, artwork: artwork)
    }
    #endif

    func receive(_ info: [AnyHashable: Any], from app: String) {
        guard app == bundleID else { return }
        refreshMusicTransition()
        #if PROMO
        if promoLocked { return }
        #endif
        let state = info["Player State"] as? String ?? ""
        let now = ProcessInfo.processInfo.systemUptime
        let nearEnd = track?.duration.flatMap { duration in
            predictedPosition().map { $0 >= duration - 15 }
        } ?? false
        // Music can briefly report a pause while replacing the outgoing
        // player. Hold only if it persists. A direct transport command and
        // a real stop always take effect immediately. Never issue Play.
        if state == "Paused", isPlaying, now >= directCommandUntil,
           nearEnd || now < segueUntil, allowsOverlap {
            guard pendingPause == nil else { return }
            pendingPause = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
                guard let self, self.bundleID == app else { return }
                self.pendingPause = nil
                self.apply(info, from: app)
            }
            return
        }
        pendingPause?.cancel()
        pendingPause = nil
        apply(info, from: app)
    }

    private func apply(_ info: [AnyHashable: Any], from app: String) {
        let state = info["Player State"] as? String ?? ""
        let nowPlaying = state == "Playing"
        let previous = track
        let identity = (info["Track ID"] as? String) ?? Self.persistentID(info["PersistentID"])
        let preserve = app == Self.music && !nowPlaying && identity == nil &&
            (info["Name"] == nil || info["Name"] as? String == previous?.title)
        let id = identity ?? (preserve ? previous?.id : nil) ?? (info["Name"] as? String ?? "")
        let durationMs = (info["Duration"] as? Double) ?? (info["Total Time"] as? Double)
        let expected = predictedPosition()
        // Music's notifications carry no position: keep time from the start of each track instead.
        let newPosition = info["Playback Position"] as? Double
            ?? (app == Self.music ? (previous?.id == id ? expected : 0) : nil)
        let duration = previous?.duration
        // Observers use the current identity to invalidate replay. Publish the
        // new track before delivering a jump, pause or resume.
        var jumped = false
        var looped = false
        var transport: Event?

        if let previous, previous.id != id {
            // A new track. If the last one was nearly over it's a natural segue, and the tail still in
            // the pipeline should play out; otherwise it was a skip. Spotify announces the next track
            // when its crossfade starts (up to 12 s early), and a wrong flush cuts music while a missed
            // one only lets a few seconds of the old song finish, so only a clear skip flushes.
            let skipped = previous.duration.flatMap { duration in expected.map { $0 < duration - 15 } } ?? false
            prismLog.notice("track transition, skipped \(skipped)")
            jumped = skipped
            segueUntil = skipped ? 0 : ProcessInfo.processInfo.systemUptime + 15
        } else if previous != nil, let newPosition, let expected, abs(newPosition - expected) > 1.5 {
            // Back to the start from the last few seconds is the same track looping (repeat one), not a seek.
            looped = newPosition < 3 && duration.map { expected > $0 - 15 } == true
            prismLog.notice("\(looped ? "loop" : "seek", privacy: .public) \(expected) → \(newPosition)")
            jumped = !looped
        }

        if nowPlaying != isPlaying || previous?.id != id {
            // A player that stops at the end of a playlist or album is seconds ahead of what Prism is
            // playing: let that tail play out instead of holding it.
            let reachedEnd = !nowPlaying && (previous?.id == id || state == "Stopped")
                && duration.flatMap { duration in expected.map { $0 > duration - 2.5 } } == true
            if reachedEnd {
                transport = .ended
                prismLog.notice("end of track, letting the tail play out")
            } else {
                transport = nowPlaying ? .resumed : .paused
            }
        }

        if nowPlaying != isPlaying || previous?.id != id || stopped != (state == "Stopped") {
            transportStamp = ProcessInfo.processInfo.systemUptime
        }
        let clockChanged = previous?.id != id || stopped || jumped || looped || state == "Stopped"
        if clockChanged || nowPlaying != isPlaying { lastPlayhead = nil }
        if clockChanged { replayClock = ReplayPositionClock() }
        if clockChanged || nowPlaying != isPlaying || info["Playback Position"] != nil {
            // Music notifications may omit position. Keep the acoustic
            // position on pause instead of replacing it with the UI estimate.
            replayClock.transport(playing: nowPlaying,
                                  seconds: clockChanged ? newPosition : info["Playback Position"] as? Double,
                                  at: ProcessInfo.processInfo.systemUptime)
        }
        stopped = state == "Stopped"
        isPlaying = nowPlaying
        position = newPosition
        positionStamp = Date()
        if !preserve {
            let updated = Track(id: id, title: info["Name"] as? String ?? "", artist: info["Artist"] as? String ?? "",
                      album: info["Album"] as? String ?? "", duration: durationMs.map { $0 / 1000 },
                      artwork: artworkCache[id] ?? (previous?.id == id ? previous?.artwork : nil))
            if updated != previous { track = updated }
        }
        if jumped { onEvent?(.jumped) }
        if let transport { onEvent?(transport) }
        if app == Self.spotify, track?.artwork == nil { fetchSpotifyArtwork(id) }
    }

    /// Spotify's public oEmbed endpoint gives the cover for a track URI without any sign-in.
    private func fetchSpotifyArtwork(_ id: String) {
        guard id.hasPrefix("spotify:track:"),
              let url = URL(string: "https://open.spotify.com/oembed?url=https://open.spotify.com/track/\(id.dropFirst(14))")
        else { return }
        Task {
            guard let (data, _) = try? await URLSession.shared.data(from: url),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let thumbnail = (json["thumbnail_url"] as? String).flatMap(URL.init(string:)) else { return }
            artworkCache[id] = thumbnail
            if track?.id == id { track?.artwork = thumbnail }
        }
    }

    /// Music's PersistentID arrives as a number; AppleScript's `persistent ID` is the same 64 bits in hex.
    private static func persistentID(_ value: Any?) -> String? {
        if let number = value as? NSNumber { return String(format: "%016llX", UInt64(bitPattern: number.int64Value)) }
        return value.map { "\($0)" }
    }

    /// AppleScript isn't safe to run on several threads at once: overlapping calls fail at random.
    private static let scripts = DispatchQueue(label: "com.mattfalconer.Prism.applescript")

    // A script may return an old playhead after a long IPC round trip.
    // Skip that sample without extending the pass's 2.5 s evidence deadline.
    nonisolated static func timelyPositionQuery(start: Double, end: Double) -> Bool {
        (0...0.1).contains(end - start)
    }

    // Capture may expire while transport still needs independent seek readings.
    static func shouldPollReplay(_ pass: ReplayPass?, automationDenied: Bool,
                                 playerRunning: Bool, now: Double) -> Bool {
        guard !automationDenied else {
            if pass?.ended == false { pass?.cancel(reason: "Automation permission denied") }
            return false
        }
        _ = pass?.checkEvidenceDeadline(now: now)
        if !playerRunning {
            prismLog.notice("Skipping position poll: running player lookup empty")
        }
        return playerRunning
    }

    func applyScriptResult(errorNumber: Int?, bundleID: String, pass: ReplayPass?) {
        guard self.bundleID == bundleID else { return }
        if errorNumber == -1743 { // errAEEventNotPermitted
            if pass?.ended == false { pass?.cancel(reason: "Automation permission denied (-1743)") }
            automationDenied = true
        } else if errorNumber == nil {
            automationDenied = false
        }
    }

    private func run(_ source: String, positionQuery: Bool = false, pass: ReplayPass? = nil,
                     then handle: (@Sendable (NSAppleEventDescriptor) -> Void)? = nil) {
        guard let bundleID else { return }
        Self.scripts.async {
            // One fresh reading can still prove the opening. Never repeat a
            // player command or extend the capture window to compensate.
            for _ in 0..<(positionQuery ? 2 : 1) {
                // The player may quit while a poll waits in the serial queue.
                if positionQuery, NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty {
                    prismLog.notice("Skipping queued position poll: running player lookup empty")
                    return
                }
                let started = ProcessInfo.processInfo.systemUptime
                var error: NSDictionary?
                let result = NSAppleScript(source: source)?.executeAndReturnError(&error)
                let completed = ProcessInfo.processInfo.systemUptime
                let errorNumber = error?[NSAppleScript.errorNumber] as? Int
                let worked = error == nil
                #if PRISM_REPLAY_AUDIT
                if let observation = pass?.announcement {
                    let position = result?.atIndex(2)?.doubleValue ?? -1
                    Logger(subsystem: "com.mattfalconer.Prism", category: "audit").notice("query pass=\(observation) start=\(started) end=\(completed) position=\(position) success=\(worked)")
                }
                #endif
                Task { @MainActor in
                    guard worked || errorNumber != nil else { return }
                    self.applyScriptResult(errorNumber: errorNumber, bundleID: bundleID, pass: pass)
                }
                guard let result, worked else { return }
                if positionQuery && !Self.timelyPositionQuery(start: started, end: completed) { continue }
                handle?(result)
                return
            }
        }
    }

    /// Asks the player app to do something (needs Automation permission the first time).
    func send(_ command: String) {
        guard let bundleID, supportsTransport else { return }
        directCommandUntil = ProcessInfo.processInfo.systemUptime + 1
        let app = bundleID == Self.spotify ? "Spotify" : "Music"
        run("tell application \"\(app)\" to \(command)")
    }

    /// Sample the actual playhead separately from the transport UI. Never
    /// substitute predicted time or a fabricated zero for a missing reading.
    func checkReplayPosition(_ pass: ReplayPass?, trackID: String) {
        guard let bundleID, supportsTransport else {
            if pass?.ended == false { pass?.cancel(reason: "Unsupported or missing player") }
            return
        }
        guard Self.shouldPollReplay(pass, automationDenied: automationDenied,
                                    playerRunning: !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty,
                                    now: ProcessInfo.processInfo.systemUptime) else { return }
        let music = bundleID == Self.music
        let script = """
        if application id "\(bundleID)" is not running then return {}
        tell application "\(music ? "Music" : "Spotify")"
            if player state is not playing then return {}
            return {\(music ? "persistent ID" : "id") of current track as string, player position as real}
        end tell
        """
        let clock = replayClock
        run(script, positionQuery: true, pass: pass) { result in
            guard result.numberOfItems == 2, let id = result.atIndex(1)?.stringValue,
                  let position = result.atIndex(2)?.doubleValue else { return }
            let stamp = ProcessInfo.processInfo.systemUptime
            Task { @MainActor in
                guard self.bundleID == bundleID, self.isPlaying, self.track?.id == trackID,
                      self.transportStamp <= stamp, pass?.ended != true else { return }
                guard id == trackID else {
                    // Music's scriptable track can roll over before its player
                    // notification. Never feed that position to the old clock.
                    pass?.observeDifferentTrack(position: position, now: stamp)
                    return
                }
                guard self.replayClock === clock else { return }
                self.observeTransport(position, at: stamp)
                pass?.observe(position: position, now: stamp)
            }
        }
    }

    /// Music can seek without sending a transport notification. Compare
    /// independent player readings, never a prediction from the audio worker.
    func observeTransport(_ seconds: Double, at stamp: Double) {
        guard isPlaying, seconds.isFinite, seconds >= 0, stamp.isFinite else { return }
        let previous = lastPlayhead
        if let previous, stamp <= previous.stamp { return }
        lastPlayhead = (seconds, stamp)
        position = seconds
        positionStamp = Date()
        if let previous, abs(seconds - previous.seconds - (stamp - previous.stamp)) > 1.5 {
            let repeatOne = seconds < 3 && track?.duration.map { previous.seconds > $0 - 2.5 } == true
            replayClock = ReplayPositionClock()
            transportStamp = stamp
            replayClock.transport(playing: true, seconds: seconds, at: stamp)
            onEvent?(repeatOne ? .resumed : .jumped)
        } else {
            replayClock.observe(seconds: seconds, at: stamp)
        }
    }

    /// Asks the player for its state (used when Prism starts mid-song).
    func refresh() {
        guard let bundleID, supportsTransport,
              NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty == false else { return }
        let app = bundleID == Self.spotify ? "Spotify" : "Music"
        let script = """
        tell application "\(app)"
            set t to current track
            return {(player state as string), (name of t), (artist of t), (album of t), (\(app == "Music" ? "persistent ID" : "id") of t as string), (player position), (duration of t)}
        end tell
        """
        run(script) { result in
            guard result.numberOfItems == 7 else { return }
            let values = (1...7).map { result.atIndex($0)?.stringValue ?? "" }
            Task { @MainActor in
                let state = values[0].lowercased().contains("playing") ? "Playing" : "Paused"
                var duration = Double(values[6]) ?? 0
                if app == "Music" { duration *= 1000 }
                self.receive(["Player State": state, "Name": values[1], "Artist": values[2], "Album": values[3],
                              "Track ID": values[4], "Playback Position": Double(values[5]) ?? 0, "Duration": duration],
                             from: bundleID)
            }
        }
    }
}
