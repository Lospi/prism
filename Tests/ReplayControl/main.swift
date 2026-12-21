import Foundation

private let control = ReplayControl.shared
private let first = NowPlaying.Track(id: "0123456789abcdef", title: "First Song", artist: "Example Artist", duration: 180.25)
private let second = NowPlaying.Track(id: "fedcba9876543210", title: "Second Song", artist: "Example Artist", duration: 210)
private let spotifyTrack = NowPlaying.Track(id: "spotify:track:abcdefghijklmnopqrstuv", title: "Spotify Song", artist: "Example Artist", duration: 150)

private func require(_ condition: @autoclosure () -> Bool, _ message: String, line: UInt = #line) {
    guard condition() else { fatalError("Line \(line): \(message)") }
}

private func waitFor(_ message: String, _ condition: () -> Bool) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(3)
    while !condition() && clock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    require(condition(), message)
}

private func currentIntent() -> ReplayIntent? { ReplayControl.intent.withLock { $0 } }

private func select(_ player: NowPlaying, _ track: NowPlaying.Track, source: String = NowPlaying.music) {
    player.bundleID = source
    player.track = track
    player.replayClock = ReplayPositionClock()
    control.update(player, model: .roformer, mode: .responsive)
}

private func seedCatalog() throws {
    let store = ReplayStore.shared
    try store.queue.sync {
        let (vault, catalog) = try store.open()
        for (track, model) in [(first, SeparationModel.roformer), (second, .roformer), (second, .instHQ3)] {
            let frames = Int((track.duration! * Double(ReplayIndex.rate)).rounded())
            let entry = ReplayEntry(id: UUID(), source: "com.apple.Music", trackID: track.id, title: track.title,
                                    artist: track.artist, model: model.rawValue, weights: "fixture", quality: "Responsive",
                                    frames: frames, completeTrackFrames: frames, musicEQKey: "off")
            try vault.write(Data("catalog fixture".utf8), to: entry.id.uuidString + "/fixture")
            try catalog.commit(entry, replacing: nil, limit: 10_000_000_000)
        }
    }
}

private func exercise() async throws {
    let player = NowPlaying()
    require(ReplayControl.musicAllowed && ReplayControl.spotifyAllowed, "the harness must compile with both services available")
    require(!control.enabled && !control.music && !control.spotify, "Smart Cache and both source permissions default off")
    require(control.continuous && control.capacityGB == 10, "fresh timing and storage defaults")
    try seedCatalog()

    select(player, first)
    require(currentIntent() == nil, "a disabled cache may not select service audio")
    control.enabled = true
    control.update(player, model: .roformer, mode: .responsive)
    require(currentIntent() == nil, "enabling Smart Cache must not consent to Apple Music")
    control.music = true
    player.awaitingTransitionSetting = true
    control.update(player, model: .roformer, mode: .responsive)
    require(currentIntent() == nil, "a pending Music preference read must keep processing live")
    player.awaitingTransitionSetting = false
    control.update(player, model: .roformer, mode: .responsive)
    require(currentIntent()?.source == NowPlaying.music, "Apple Music requires its own permission")
    select(player, spotifyTrack, source: NowPlaying.spotify)
    require(currentIntent() == nil, "Apple Music consent must not permit Spotify")
    control.spotify = true
    control.update(player, model: .roformer, mode: .responsive)
    require(currentIntent()?.source == NowPlaying.spotify, "Spotify requires its own permission")
    control.spotify = false
    control.update(player, model: .roformer, mode: .responsive)
    require(currentIntent() == nil, "revoking Spotify consent must clear its selection")
    control.continuous = false
    control.capacityGB = 25

    control.refresh()
    try await waitFor("the controller loads the three versions") { control.entries.count == 3 }
    require(control.storageSummary().readySongs == 2, "versions share a unique song count")
    select(player, first)
    guard let original = currentIntent(), let saved = control.selectedVersion else { fatalError("Expected selected version") }
    require(!original.continuous && original.limit == 25_000_000_000, "the intent carries timing and capacity")
    control.report("Caching", for: original, id: nil, hit: false)
    require(control.status == "Caching" && control.currentID == nil, "caching means a live save attempt")
    control.report("Cached", for: original, id: saved.id, hit: true, saved: 2.5)
    require(control.status == "Cached" && control.currentID == saved.id, "cached status points to the rendered version")
    require(control.hitRate == 0.5 && control.secondsSaved == 2.5, "hit rate includes misses and records processing saved")

    control.recordSync(for: original, retry: true, failure: false, fallback: false)
    require(control.verificationRetries == 1 && control.syncFailures == 0 && control.liveFallbacks == 0 &&
            control.status == "Cached", "verification can retry without changing output")
    control.recordSync(for: original, retry: false, failure: true, fallback: false)
    require(control.verificationRetries == 1 && control.syncFailures == 1 && control.liveFallbacks == 0,
            "a sync failure alone does not count as a live output switch")
    control.recordSync(for: original, retry: false, failure: false, fallback: true)
    control.report("Live", for: original, id: nil, reason: "Fixture fallback")
    require(control.verificationRetries == 1 && control.syncFailures == 1 && control.liveFallbacks == 1 &&
            control.status == "Live" && control.currentID == nil, "a live fallback clears the rendered version")

    control.processLive()
    require(currentIntent()?.action == .bypass && currentIntent()?.pass == nil, "listener bypass cancels the capture")
    require(original.pass?.valid == false, "the superseded pass must be cancelled")
    control.recordSync(for: original, retry: true, failure: true, fallback: true)
    control.report("Cached", for: original, id: saved.id)
    require(control.status == "Live" && control.verificationRetries == 1 && control.syncFailures == 1 &&
            control.liveFallbacks == 1, "superseded reports must not update output status or counters")
    control.update(player, model: .roformer, mode: .studio)
    require(currentIntent()?.action == .bypass && currentIntent()?.quality == "Responsive",
            "same-song metadata and preset changes preserve this listen's bypass and preset")
    player.isPlaying = false
    control.update(player, model: .roformer, mode: .studio)
    player.isPlaying = true
    control.update(player, model: .roformer, mode: .studio)
    require(currentIntent()?.action == .bypass, "pause and resume on the same clock preserve the bypass")
    let held = currentIntent()
    control.capacityGB = 10
    control.continuous = true
    control.update(player, model: .roformer, mode: .studio)
    require(currentIntent() == held, "storage and timing settings must not restart a listen")
    control.capacityGB = 25
    control.continuous = false
    select(player, first)
    require(currentIntent()?.action == .normal && currentIntent()?.pass != nil,
            "a new position clock allows fresh selection of the same song")

    player.allowsOverlap = true
    control.update(player, model: .roformer, mode: .responsive)
    require(control.protectingTransitions && control.status == "Live" && currentIntent()?.action == .bypass &&
            currentIntent()?.pass == nil && control.selectedVersion?.id == saved.id,
            "transition protection uses live processing and retains the saved version")
    control.rebuild()
    let queuedDuringTransitions = try ReplayStore.shared.queue.sync {
        try ReplayStore.shared.open().1.rebuildQueued(
            source: NowPlaying.music, trackID: first.id, model: SeparationModel.roformer.rawValue, musicEQKey: "off")
    }
    require(!queuedDuringTransitions, "transition protection must not queue a rebuild")
    player.allowsOverlap = false
    control.update(player, model: .roformer, mode: .responsive)
    require(!control.protectingTransitions && currentIntent()?.action == .bypass,
            "disabling transitions does not switch modes in the current listen")
    select(player, first)
    require(currentIntent()?.action == .normal && currentIntent()?.pass != nil,
            "the next eligible listen resumes normal cache selection")

    let beforeEQ = currentIntent()
    player.musicEQKey = "on:test:Rock"
    control.update(player, model: .roformer, mode: .responsive)
    require(beforeEQ?.pass?.valid == false && currentIntent()?.action == .bypass &&
            currentIntent()?.pass == nil && control.musicEQChanged, "EQ change stops the existing pass")
    require(control.selectedVersion == nil && control.storageSummary().readySongs == 0 &&
            control.musicEQWarning != nil, "other EQ versions cannot be selected")
    select(player, first)
    require(currentIntent()?.pass != nil && !control.musicEQChanged, "fresh pass uses new EQ")
    player.isPlaying = false
    player.musicEQKey = "off"
    control.update(player, model: .roformer, mode: .responsive)
    player.isPlaying = true
    control.update(player, model: .roformer, mode: .responsive)
    require(currentIntent()?.action == .bypass && currentIntent()?.pass == nil,
            "EQ change while paused cannot reuse the held pass")
    player.musicEQKey = nil
    control.update(player, model: .roformer, mode: .responsive)
    require(currentIntent()?.pass == nil && control.selectedVersion == nil, "unknown EQ fails closed")
    player.musicEQKey = "off"
    select(player, first)
    require(control.selectedVersion?.id == saved.id, "restoring EQ recovers original version")
    control.rebuild()
    try await waitFor("the controller exposes the queued replacement") { control.rebuildQueued }
    require(currentIntent()?.action == .normal && control.selectedVersion?.id == saved.id,
            "queueing rebuild preserves the current selection and version")
    select(player, second)
    control.exclude()
    try await waitFor("the excluded track is removed across both models") {
        control.currentTrackExcluded && control.entries.count == 1
    }
    require(control.exclusions.first?.title == second.title && control.exclusions.first?.artist == second.artist,
            "excluded song metadata must be available for settings")
    require(control.selectedVersion == nil && currentIntent()?.action == .bypass, "excluding immediately uses live processing")
    select(player, first)
    require(currentIntent()?.action == .rebuild && control.selectedVersion?.id == saved.id,
            "rebuild starts on the next listen while retaining the old version")
    print("Verified independent opt-ins, status and sync counters, bypass, transitions, queued rebuild and exclusions.")
}

private func reopen(restore: Bool) async throws {
    require(control.enabled && control.music && !control.spotify, "enable and source preferences survive relaunch")
    require(!control.continuous && control.capacityGB == 25, "timing and cache capacity survive relaunch")
    require(control.verificationRetries == 0 && control.syncFailures == 0 && control.liveFallbacks == 0,
            "sync counters are session scoped")
    try await waitFor("the controller reopened the catalog") { control.entries.count == 1 }
    let player = NowPlaying()
    select(player, first)
    require(control.rebuildQueued && currentIntent()?.action == .rebuild && control.selectedVersion != nil,
            "queued rebuild state and previous version survive relaunch")
    select(player, second)
    if restore {
        require(control.currentTrackExcluded && control.exclusions.count == 1 && control.selectedVersion == nil,
                "exclusion and removed versions survive relaunch")
        control.restore(control.exclusions[0])
        try await waitFor("restoring makes a song eligible again") { !control.currentTrackExcluded && control.exclusions.isEmpty }
        require(control.selectedVersion == nil, "restoring eligibility does not restore removed audio")
        print("Verified persisted preferences, queued rebuild, exclusion and restoration.")
    } else {
        require(!control.currentTrackExcluded && control.exclusions.isEmpty && control.selectedVersion == nil,
                "exclusion restoration survives a second relaunch")
        print("Verified restoration across processes.")
    }
}

switch CommandLine.arguments.dropFirst().first {
case "exercise": try await exercise()
case "reopen": try await reopen(restore: true)
case "verifyRestore": try await reopen(restore: false)
default: fatalError("Expected exercise, reopen or verifyRestore")
}
