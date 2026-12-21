import Foundation

nonisolated enum ReplayIndex { static let rate = 44_100 }

@main
struct MusicTransitions {
    static func main() async throws {
        precondition(NowPlaying.timelyPositionQuery(start: 8, end: 8.02))
        precondition(!NowPlaying.timelyPositionQuery(start: 8, end: 8.576))
        precondition(!NowPlaying.timelyPositionQuery(start: 8, end: 7))
        replayClockHandoff()
        recordedPollGaps()
        replayEvidenceDeadline()
        automationRevocation()
        preferenceModes()
        playheadRollover()
        delayedMusicNotifications()
        earlyMusicNotification()
        heldFinalPosition()
        delayedEndpointEvidence()
        try await preferenceRefresh()
        try await playbackTransitions()
        print("PASS Music transition detection, early notification, playhead rollover, held final position, preference refresh, segue, pause, skip, end and source change")
    }

    // Recorded positions bracketing one missed lookup, with time relative
    // to the last good sample. Recreate only the preceding steady clock.
    private static func recordedPollGaps() {
        let gaps = [
            (337.653992, 2.017453, 339.670990),
            (178.514999, 2.014721, 180.529999),
            (130.802002, 2.015092, 132.817001),
            (183.363007, 1.999917, 185.363007)
        ]
        for (before, gap, after) in gaps {
            for seek in [false, true] {
                let pass = ReplayPass(frames: 400 * ReplayIndex.rate, now: 0, musicOpening: true)
                pass.observe(position: 0.25, now: 0.25)
                for second in 1...Int(before) {
                    pass.observe(position: Double(second), now: Double(second))
                }
                pass.observe(position: before, now: before)
                precondition(pass.openingOrigin == 0)
                precondition(!NowPlaying.shouldPollReplay(pass, automationDenied: false,
                                                         playerRunning: false, now: before + 1))
                precondition(pass.valid && !pass.ended)
                precondition(NowPlaying.shouldPollReplay(pass, automationDenied: false,
                                                        playerRunning: true, now: before + gap))
                pass.observe(position: after + (seek ? 1 : 0), now: before + gap)
                precondition(pass.valid == !seek)
            }
        }
        print("PASS four recorded Music poll gaps and seeks during missed polls")
    }

    private static func replayEvidenceDeadline() {
        let opening = ReplayPass(frames: 10 * ReplayIndex.rate, now: 0, musicOpening: true)
        precondition(opening.checkEvidenceDeadline(now: 3.75))
        precondition(!opening.checkEvidenceDeadline(now: 3.751) && !opening.valid)

        let pass = ReplayPass(frames: 10 * ReplayIndex.rate, now: 0)
        pass.observe(position: 0.5, now: 0.5)
        for stamp in [1.5, 2.5, 3.0, 3.001] {
            precondition(!NowPlaying.shouldPollReplay(pass, automationDenied: false,
                                                     playerRunning: false, now: stamp))
            precondition(pass.valid == (stamp <= 3))
        }
        // Transport updates still run, but cannot revive a stale capture.
        precondition(NowPlaying.shouldPollReplay(pass, automationDenied: false, playerRunning: true, now: 4))
        pass.observe(position: 4, now: 4)
        precondition(!pass.valid && !pass.ended)

        let resumed = ReplayPass(frames: 3 * ReplayIndex.rate, now: 0, musicOpening: true)
        resumed.observe(position: 0.25, now: 0.25)
        resumed.observe(position: 0.5, now: 0.5)
        resumed.pause(now: 1)
        precondition(!resumed.checkEvidenceDeadline(now: 10) && resumed.valid)
        resumed.resume(now: 11)
        precondition(resumed.checkEvidenceDeadline(now: 12.5))
        resumed.observe(position: 2.5, now: 12.5)
        resumed.observe(position: 2.9, now: 12.9)
        resumed.end(now: 13)
        precondition(!resumed.checkEvidenceDeadline(now: 20) && resumed.ended)
    }

    private static func automationRevocation() {
        let denied = ReplayPass(frames: 10 * ReplayIndex.rate, now: 0)
        precondition(!NowPlaying.shouldPollReplay(denied, automationDenied: true, playerRunning: false, now: 0))
        precondition(!denied.valid)

        let player = NowPlaying { _ in nil }
        player.bundleID = NowPlaying.music
        let pass = ReplayPass(frames: 10 * ReplayIndex.rate, now: 0)
        player.applyScriptResult(errorNumber: -1712, bundleID: NowPlaying.music, pass: pass)
        precondition(!player.automationDenied && pass.valid)
        player.applyScriptResult(errorNumber: -1743, bundleID: NowPlaying.music, pass: pass)
        precondition(player.automationDenied && !pass.valid)
        player.bundleID = NowPlaying.spotify
        player.applyScriptResult(errorNumber: -1743, bundleID: NowPlaying.music, pass: pass)
        precondition(!player.automationDenied)
    }

    private static func replayClockHandoff() {
        let clock = ReplayPositionClock()
        precondition(clock.estimate(at: 10) == nil)
        clock.transport(playing: true, seconds: 0, at: 10)
        clock.observe(seconds: 28.25, at: 38)
        // The worker supplies model seconds, independent of either device rate.
        precondition(clock.estimate(at: 40.5) == 30.75)
        clock.observe(seconds: 100, at: 37)
        precondition(clock.estimate(at: 40.5) == 30.75)
        precondition(clock.estimate(at: 37) == nil && clock.estimate(at: 47) == nil)
        clock.transport(playing: false, seconds: nil, at: 41)
        clock.observe(seconds: 12, at: 42)
        precondition(clock.estimate(at: 42) == nil)
        clock.transport(playing: true, seconds: nil, at: 55)
        precondition(clock.estimate(at: 56) == 32.25)
        clock.observe(seconds: .nan, at: 56)
        precondition(clock.estimate(at: 56) == 32.25)

        let player = NowPlaying { _ in nil }
        player.bundleID = NowPlaying.music
        func notify(_ id: String, _ position: Double) {
            player.receive(["Player State": "Playing", "Track ID": id,
                            "Playback Position": position, "Total Time": 240_000.0], from: NowPlaying.music)
        }
        notify("A", 20)
        let fromSpeakers = player.replayClock
        notify("A", 20.1)
        precondition(player.replayClock === fromSpeakers)
        notify("A", 100)
        precondition(player.replayClock !== fromSpeakers)
        let afterSeek = player.replayClock
        notify("B", 0)
        precondition(player.replayClock !== afterSeek)
        afterSeek.observe(seconds: 118, at: ProcessInfo.processInfo.systemUptime)
        precondition((player.replayClock.estimate() ?? 999) < 1)
        let beforeSeek = player.replayClock
        var jumps = 0
        player.onEvent = { if case .jumped = $0 { jumps += 1 } }
        let now = ProcessInfo.processInfo.systemUptime
        player.observeTransport(30, at: now)
        player.observeTransport(31, at: now + 1)
        precondition(player.replayClock === beforeSeek && jumps == 0)
        player.observeTransport(90, at: now + 2)
        precondition(player.replayClock !== beforeSeek && jumps == 1)
        player.observeTransport(30, at: now + 1)
        precondition(jumps == 1)
        player.bundleID = nil
        precondition(player.replayClock.estimate() == nil)
        print("PASS replay clock across routes, delayed updates, pause, resume, seek and identity changes")
    }

    // The announcement was early and the worker still had audio queued
    // from before the announcement. Both intervals precede this song.
    private static func earlyMusicNotification() {
        let pass = ReplayPass(frames: 8_622_917, now: 113812.145962, musicOpening: true)
        pass.observe(position: 0, now: 113812.291744)
        precondition(pass.awaitingClock && pass.openingOrigin == nil)
        pass.observe(position: 0.405, now: 113812.823424)
        precondition(pass.needsConfirmation && pass.openingOrigin == nil)
        pass.observe(position: 0.929, now: 113813.347671)
        guard let origin = pass.openingOrigin else { fatalError("missing confirmed Music start") }
        precondition(abs(origin - 113812.418548) < 0.001)

        // Project the confirmed origin onto a recorded 96 kHz tap sample.
        let estimate = 114_059_776 - Int(((113813.322716 - origin) * 96_000).rounded())
        let cursor = 113_867_776
        let start = pass.bufferedStart(onset: nil, estimate: estimate, floor: cursor, continuous: true)
        precondition(start == estimate && estimate - cursor == 105_200)
        precondition(pass.bufferedStart(onset: nil, estimate: estimate, floor: estimate + 1, continuous: true) == nil)
    }

    // The 15:26 transition arrived 1.522128 s after the predicted end.
    // Only independent endpoint evidence can extend the normal grace period.
    private static func delayedEndpointEvidence() {
        func outgoing() -> ReplayPass {
            let pass = ReplayPass(frames: 10 * ReplayIndex.rate, now: 0, musicOpening: true)
            pass.observe(position: 0.2, now: 0.2)
            for i in 1...9 { pass.observe(position: Double(i), now: Double(i)) }
            pass.observe(position: 9.273572, now: 9.273572)
            return pass
        }
        let held = outgoing()
        held.observe(position: 10, now: 10.283)
        held.end(now: 11.522128)
        precondition(held.ended && held.confirmedEnd == 10)
        let next = outgoing()
        next.observeDifferentTrack(position: 0.6, now: 10.6)
        next.end(now: 11.522128)
        precondition(next.ended)
        let unknown = outgoing()
        unknown.end(now: 11.522128)
        precondition(!unknown.ended)
        let expired = outgoing()
        expired.observe(position: 9.95, now: 9.95)
        expired.observe(position: 10, now: 10.25)
        expired.end(now: 12.001)
        precondition(!expired.ended)
    }

    private static func heldFinalPosition() {
        func pending() -> ReplayPass {
            let pass = ReplayPass(frames: 10 * ReplayIndex.rate, now: 0, musicOpening: true)
            pass.observe(position: 0.2, now: 0.2)
            for second in 1...8 {
                pass.observe(position: Double(second), now: Double(second))
            }
            pass.observe(position: 10, now: 10.25)
            precondition(pass.valid && !pass.ended && pass.confirmedEnd == nil)
            return pass
        }

        let rollover = pending()
        rollover.observeDifferentTrack(position: 0.35, now: 10.35)
        precondition(rollover.valid && !rollover.ended)
        rollover.end(now: 10.5)
        precondition(rollover.ended && rollover.confirmedEnd == 10)

        // A frozen reading cannot extend the last moving sample's freshness.
        let stale = pending()
        stale.observe(position: 10, now: 10.45)
        stale.end(now: 10.51)
        precondition(!stale.valid && !stale.ended)

        let outOfOrder = pending()
        outOfOrder.end(now: 10.2)
        precondition(!outOfOrder.valid && !outOfOrder.ended)
    }

    // Relative query times and positions from three failed gapless openings.
    // Supply uninterrupted playback after the old beta stopped polling.
    private static func delayedMusicNotifications() {
        let cases: [(Int, [(Double, Double)], Double)] = [
            (8_921_121, [(0.366057, 0.944), (0.595065, 1.172)], 202.317337),
            (4_664_589, [(0.330761, 0.935), (0.375054, 0.979), (0.887177, 1.491)], 105.652097),
            (10_120_068, [(0.315320, 0.799), (0.734337, 1.218)], 230.284522)
        ]
        for (frames, readings, terminal) in cases {
            let pass = ReplayPass(frames: frames, now: 0, musicOpening: true)
            for (time, position) in readings { pass.observe(position: position, now: time) }
            let origin = readings[0].0 - readings[0].1
            precondition(abs((pass.lateOrigin ?? 0) - origin) < 0.002)
            pass.resolveOpening(recovered: true)
            let duration = Double(frames) / Double(ReplayIndex.rate)
            for second in 2...Int(duration) {
                pass.observe(position: Double(second), now: origin + Double(second))
            }
            pass.end(now: terminal)
            precondition(pass.ended)
        }
    }

    private static func playheadRollover() {
        func listening() -> ReplayPass {
            let pass = ReplayPass(frames: 10 * ReplayIndex.rate, now: 100, musicOpening: true)
            // The first script response can still describe the previous song.
            pass.observeDifferentTrack(position: 203, now: 100.01)
            precondition(pass.valid && pass.awaitingClock)
            for i in 1...19 {
                let position = Double(i) * 0.5
                pass.observe(position: position, now: 100 + position)
            }
            precondition(pass.valid && !pass.awaitingClock)
            return pass
        }

        let natural = listening()
        natural.observeDifferentTrack(position: 0.2, now: 110.2)
        precondition(natural.valid && !natural.ended)
        natural.end(now: 110.604)
        precondition(natural.ended)

        let early = listening()
        early.observeDifferentTrack(position: 0.1, now: 109.7)
        precondition(!early.valid)

        let skipped = listening()
        skipped.observeDifferentTrack(position: 3, now: 110.2)
        precondition(!skipped.valid)

        let other = ReplayPass(frames: 10 * ReplayIndex.rate, now: 100)
        other.observe(position: 0.1, now: 100.1)
        other.observeDifferentTrack(position: 0, now: 100.2)
        precondition(!other.valid)
    }

    private static func preferenceModes() {
        func check(_ inputs: [String: NSNumber], _ expected: MusicTransition) {
            let actual = MusicTransition.read { inputs[$0] }
            precondition(actual == expected, "Expected \(expected) for \(inputs), got \(actual)")
        }

        check([:], .off)
        check(["TransitionsEnabled": 0, "crossfadeEnabled": 1, "TransitionStyle": 1], .off)
        check(["TransitionsEnabled": 1, "crossfadeEnabled": 0, "TransitionStyle": 1], .autoMix)
        check(["TransitionsEnabled": 1, "TransitionStyle": 0, "crossfadeSeconds": 1], .crossfade(seconds: 1))
        check(["TransitionsEnabled": 1, "TransitionStyle": 0, "crossfadeSeconds": 12], .crossfade(seconds: 12))
        check(["TransitionsEnabled": 1, "TransitionStyle": 0, "crossfadeSeconds": 13], .crossfade(seconds: nil))
        check(["TransitionsEnabled": 1, "TransitionStyle": 0, "crossfadeSeconds": 0], .crossfade(seconds: nil))
        check(["TransitionsEnabled": 1, "TransitionStyle": 0], .crossfade(seconds: nil))
        check(["TransitionsEnabled": 1, "TransitionStyle": 2], .other)
        check(["TransitionsEnabled": 1], .other)
        check(["crossfadeEnabled": 1, "crossfadeSeconds": 5], .crossfade(seconds: 5))
        check(["crossfadeEnabled": 1, "TransitionStyle": 1], .autoMix)
        check(["crossfadeEnabled": 0, "TransitionStyle": 0], .off)

        precondition(MusicTransition.off.title == nil)
        precondition(MusicTransition.crossfade(seconds: 5).title == "Crossfade enabled · 5s")
        precondition(MusicTransition.crossfade(seconds: nil).title == "Crossfade enabled")
        precondition(MusicTransition.autoMix.title == "AutoMix enabled")
        precondition(MusicTransition.other.title == "Song transitions enabled")
    }

    private static func preferenceRefresh() async throws {
        var preferences: [String: NSNumber] = ["TransitionsEnabled": 1, "TransitionStyle": 1]
        let player = NowPlaying { preferences[$0] }
        precondition(player.musicTransition == .off && !player.allowsOverlap)
        player.bundleID = NowPlaying.music
        precondition(player.musicTransition == .autoMix && player.allowsOverlap)

        preferences["TransitionStyle"] = 0
        preferences["crossfadeSeconds"] = 7
        player.refreshMusicTransition()
        precondition(player.musicTransition == .crossfade(seconds: 7) && player.allowsOverlap)

        preferences["TransitionsEnabled"] = 0
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        while player.musicTransition != .off && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        precondition(player.musicTransition == .off && !player.allowsOverlap)

        preferences["TransitionsEnabled"] = 1
        player.refreshMusicTransition()
        precondition(player.musicTransition == .crossfade(seconds: 7) && player.allowsOverlap)
        player.bundleID = NowPlaying.spotify
        player.refreshMusicTransition()
        precondition(player.musicTransition == .off && !player.allowsOverlap)
        player.bundleID = NowPlaying.music
        precondition(player.musicTransition == .crossfade(seconds: 7) && player.allowsOverlap)
        preferences["TransitionStyle"] = 2
        player.refreshMusicTransition()
        precondition(player.musicTransition == .other && player.allowsOverlap)
    }

    private static func playbackTransitions() async throws {
        let preferences: [String: NSNumber] = ["TransitionsEnabled": 1, "TransitionStyle": 1]
        let player = NowPlaying { preferences[$0] }
        player.bundleID = NowPlaying.music
        var events: [NowPlaying.Event] = []
        player.onEvent = { events.append($0) }
        func track(_ id: String, _ time: Double) {
            player.receive(["Player State": "Playing", "Track ID": id, "Name": id,
                            "Playback Position": time, "Total Time": 180_000.0], from: NowPlaying.music)
        }
        track("A", 168)
        player.receive(["Player State": "Paused"], from: NowPlaying.music)
        precondition(player.isPlaying)
        track("B", 0)
        try await Task.sleep(for: .milliseconds(250))
        precondition(player.isPlaying && player.track?.id == "B" && !events.contains(.jumped))
        precondition(events == [.resumed, .resumed])
        player.receive(["Player State": "Paused"], from: NowPlaying.music)
        try await Task.sleep(for: .milliseconds(250))
        precondition(!player.isPlaying && events.last == .paused && player.track?.id == "B")
        track("B", 0)
        track("C", 0)
        precondition(events.suffix(2) == [.jumped, .resumed])
        track("C", 179)
        player.receive(["Player State": "Stopped"], from: NowPlaying.music)
        precondition(events.last == .ended && player.stopped)
        track("D", 169)
        player.receive(["Player State": "Paused"], from: NowPlaying.music)
        player.bundleID = nil
        try await Task.sleep(for: .milliseconds(250))
        precondition(player.track == nil)
    }
}
