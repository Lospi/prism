import Foundation
import os
import Synchronization

/// Evidence for one service listen. The player clock alone never promotes a
/// song. The worker must also account for every frame and the emitted tail.
nonisolated final class ReplayPass: Sendable, Equatable {
    static func == (lhs: ReplayPass, rhs: ReplayPass) -> Bool { lhs === rhs }

    private struct State {
        var origin: Double
        var lastSample: Double?
        var pendingEndStamp: Double?
        var waitingForClock: Bool
        var late = false
        var firstMovement: Double?
        var confirmed = false
        var changedTrack = false
        var allowedExcess = ReplayIndex.rate / 4
        var resolved = false
        var recovered = false
        var pausedAt: Double?
        var needsResumeSample = false
        var claimed = false
        var invalid = false
        var ended = false
    }

    private static let evidenceLimit = 2.5
    private static let musicStartupLimit = 3.0
    // Two seconds of input history are available. Only a held endpoint or
    // an independently aligned successor can extend the normal 1.5 s wait.
    private static let musicEndLimit = 2.0
    private static let log = Logger(subsystem: "com.mattfalconer.Prism", category: "capture")
    let announcement: Double
    var unresolved: Bool { state.withLock { !$0.resolved && !$0.claimed && !$0.invalid && !$0.ended } }
    var requiresOpeningProof: Bool { state.withLock { !$0.resolved && !$0.invalid && !$0.ended } }
    // An early or on-time notice can still be consumed after several
    // seconds of unrelated input have accumulated during a model step.
    var openingOrigin: Double? {
        state.withLock { music && !$0.invalid && $0.confirmed ? $0.origin : nil }
    }
    var lateOrigin: Double? {
        state.withLock { !$0.invalid && $0.late ? $0.origin : nil }
    }

    // Only the input worker can confirm that the missing audio is still
    // available. A delayed sample by itself never authorizes promotion.
    func resolveOpening(recovered: Bool) {
        state.withLock { s in
            s.resolved = true
            s.recovered = recovered
            if s.late && !recovered {
                Self.log.notice("Live: late notification without a verified buffered opening")
                invalidate(&s, "late opening without retained input")
            }
        }
    }

    private let state: Mutex<State>
    let frames: Int
    private let duration: Double
    private let music: Bool

    init(frames: Int, now: Double = ProcessInfo.processInfo.systemUptime, musicOpening: Bool = false) {
        self.frames = frames
        music = musicOpening
        announcement = now
        #if PRISM_REPLAY_AUDIT
        Self.log.notice("open pass=\(now) frames=\(frames)")
        #endif
        duration = Double(frames) / Double(ReplayIndex.rate)
        state = Mutex(State(origin: now, waitingForClock: musicOpening, invalid: frames < 3 * ReplayIndex.rate || !now.isFinite))
    }

    var valid: Bool { state.withLock { !$0.invalid } }
    var awaitingClock: Bool { state.withLock { $0.waitingForClock && !$0.invalid } }
    // A second moving observation must be independent of the initial
    // AppleScript request. Queued requests can complete almost together.
    var needsConfirmation: Bool {
        state.withLock { music && !$0.invalid && $0.firstMovement != nil && !$0.confirmed }
    }
    var maximumExcess: Int { state.withLock { $0.allowedExcess } }
    var confirmedEnd: Double? {
        state.withLock { !$0.invalid && $0.ended && $0.confirmed ? $0.origin + duration : nil }
    }

    // An unambiguous acoustic edge remains preferable. Gapless playback
    // can have no digital silence, so permit the measured clock on continuous
    // input only. The caller must also verify retained, unemitted frames.
    func bufferedStart(onset: Int?, estimate: Int, floor: Int, continuous: Bool) -> Int? {
        if let onset { return onset >= floor ? onset : nil }
        guard continuous, estimate >= floor else { return nil }
        return openingOrigin == nil ? nil : estimate
    }

    func observeDifferentTrack(position: Double, now: Double) {
        state.withLock { s in
            guard !s.invalid, !s.ended, !s.waitingForClock else { return }
            let next = now - s.origin - duration
            guard music, s.confirmed, s.pausedAt == nil, !s.needsResumeSample,
                  let last = s.lastSample, now >= last, now - last <= Self.evidenceLimit,
                  now >= (s.pendingEndStamp ?? last),
                  next >= 0, next <= Self.musicEndLimit, position >= 0, abs(position - next) <= 0.15
            else { invalidate(&s, "unexpected track identity change"); return }
            // A new ID can precede the transport notification. It never
            // advances the outgoing clock or closes the pass on its own.
            s.changedTrack = true
        }
    }

    var ended: Bool { state.withLock { $0.ended && !$0.invalid } }

    /// Prevent restarting a writer mid-song after an engine reset or a seek.
    func claim() -> Bool {
        state.withLock {
            guard !$0.claimed, !$0.invalid, !$0.ended else { return false }
            $0.claimed = true
            return true
        }
    }

    // Record the first cause, before the worker discards staging. Reasons
    // come from fixed call-site labels and never include song metadata.
    private func invalidate(_ s: inout State, _ reason: String) {
        guard !s.invalid else { return }
        s.invalid = true
        if s.claimed {
            Self.log.notice("Capture cancelled: \(reason, privacy: .public) pass=\(self.announcement)")
        } else {
            #if PRISM_REPLAY_AUDIT
            Self.log.notice("Pass closed without a writer: \(reason, privacy: .public) pass=\(self.announcement)")
            #endif
        }
    }

    func cancel(reason: String = "explicit cancellation") {
        state.withLock { s in
            guard !s.ended else { return }
            invalidate(&s, reason)
        }
    }

    /// A missed poll supplies no evidence. In particular it cannot advance
    /// lastSample or extend the deadline. The opening has its own grace period.
    @discardableResult
    func checkEvidenceDeadline(now: Double) -> Bool {
        state.withLock { s in
            guard !s.invalid, !s.ended, s.pausedAt == nil else { return false }
            let age = now - (s.lastSample ?? s.origin)
            let limit = s.lastSample == nil && s.waitingForClock
                ? Self.musicStartupLimit + 0.75 : Self.evidenceLimit
            guard age.isFinite, age >= 0, age <= limit else {
                invalidate(&s, "playhead evidence deadline exceeded")
                return false
            }
            return true
        }
    }

    // Never use extrapolated player notifications here. Require a fresh
    // opening reading and repeated independent positions along the same clock.
    func observe(position: Double, now: Double) {
        state.withLock { s in
            guard !s.invalid, !s.ended, s.pausedAt == nil else { return }
            let elapsed = now - s.origin
            #if PRISM_REPLAY_AUDIT
            Self.log.notice("observe pass=\(self.announcement) stamp=\(now) position=\(position)")
            #endif
            guard !s.changedTrack, position.isFinite, position >= 0, position <= duration + 0.15,
                  elapsed >= 0 else { invalidate(&s, "invalid playhead or changed track"); return }
            if let last = s.lastSample {
                guard now >= last, now - last <= Self.evidenceLimit else {
                    invalidate(&s, "playhead evidence deadline exceeded")
                    return
                }
            } else if !s.waitingForClock && position > 0.75 {
                invalidate(&s, "missing opening position")
                return
            }
            // Music can clamp the outgoing playhead until the next notification.
            // Allow frame and Float rounding only. Frozen readings cannot refresh
            // the last moving sample, move the deadline or finish a capture.
            let rounding = 1 / Double(ReplayIndex.rate) + Double(Float(duration).ulp) / 2
            let atEnd = abs(position - duration) <= rounding
            if s.pendingEndStamp != nil || (music && s.confirmed && atEnd && elapsed >= duration) {
                guard atEnd, !s.needsResumeSample, elapsed - duration <= Self.musicEndLimit,
                      s.pendingEndStamp.map({ now >= $0 }) ?? true
                else { invalidate(&s, "invalid held endpoint"); return }
                if s.pendingEndStamp == nil {
                    Self.log.notice("Music playhead at duration, waiting for terminal event")
                }
                s.pendingEndStamp = now
                return
            }
            // Music can announce Playing while its playhead is still at zero.
            // Anchor once to a moving opening clock, never to a later seek.
            if s.waitingForClock {
                let delay = elapsed - position
                // The first moving sample may arrive one poll after the
                // deadline. Bound the inferred start, not just the poll time.
                let moving = position > 0.02
                let deadline = Self.musicStartupLimit + (moving ? 0.75 : 0)
                guard !s.needsResumeSample, elapsed <= deadline,
                      delay <= Self.musicStartupLimit, delay >= -Self.musicEndLimit,
                      elapsed <= 1.5 || position <= 0.75,
                      position <= (delay < -1.5 ? Self.musicEndLimit + 0.75 : 2),
                      s.lastSample != nil || position <= 0.75 || delay < -0.15 else {
                    Self.log.notice("Live: opening outside recovery window, elapsed \(elapsed, privacy: .public)s, position \(position, privacy: .public)s")
                    invalidate(&s, "opening outside recovery window"); return
                }
                if moving {
                    if delay > 0.75 {
                        Self.log.notice("Music playhead started after \(delay, privacy: .public)s")
                    }
                    s.late = delay < -0.15
                    if s.late && s.resolved && !s.recovered {
                        Self.log.notice("Live: playhead arrived after input boundary was processed")
                        invalidate(&s, "late opening after boundary"); return
                    }
                    s.firstMovement = now
                    s.origin = now - position
                    s.waitingForClock = false
                }
            } else if abs(position - elapsed) > 0.15 {
                Self.log.notice("Live: playhead discontinuity")
                invalidate(&s, "playhead discontinuity")
                return
            }
            if let first = s.firstMovement, !s.confirmed, now - first >= 0.15 {
                let candidate = now - position
                if abs(candidate - s.origin) <= 0.04 {
                    s.confirmed = true
                    s.origin = (s.origin + candidate) / 2
                } else {
                    invalidate(&s, "opening clocks disagree")
                    return
                }
            }
            s.lastSample = now
            s.needsResumeSample = false
        }
    }

    func pause(now: Double) {
        state.withLock { s in
            guard s.pausedAt == nil, !s.ended else { return }
            guard s.pendingEndStamp == nil, let last = s.lastSample, now >= last, now - last <= Self.evidenceLimit
            else { invalidate(&s, "pause without recent evidence"); return }
            s.pausedAt = now
        }
    }

    func resume(now: Double) {
        state.withLock { s in
            guard let pause = s.pausedAt else { return }
            guard now >= pause else { invalidate(&s, "resume before pause"); return }
            if let first = s.firstMovement { s.firstMovement = first + (now - pause) }
            s.origin += now - pause
            if let last = s.lastSample { s.lastSample = last + (now - pause) }
            s.pausedAt = nil
            s.needsResumeSample = true
        }
    }

    /// Only a terminal player event may close a pass. No timeout, app exit,
    /// policy change or ordinary pause is an end-of-track signal.
    func end(now: Double) {
        state.withLock { s in
            #if PRISM_REPLAY_AUDIT
            let residual = now - s.origin - duration
            let age = now - (s.lastSample ?? now)
            let valid = !s.invalid
            Self.log.notice("end pass=\(self.announcement) stamp=\(now) residual=\(residual) age=\(age) valid=\(valid)")
            #endif
            guard !s.invalid, !s.ended else { return }
            let delay = now - s.origin - duration
            let endpointEvidence = s.pendingEndStamp != nil || s.changedTrack
            let deadline = s.confirmed ? (endpointEvidence ? Self.musicEndLimit : 1.5) : 0.25
            guard !s.waitingForClock, !s.late || s.recovered, s.pausedAt == nil, !s.needsResumeSample, let last = s.lastSample, now >= last, now - last <= Self.evidenceLimit,
                  now >= (s.pendingEndStamp ?? last),
                  delay >= -0.25, delay <= deadline
            else { invalidate(&s, "unverified terminal boundary"); return }
            if s.confirmed && delay > 0 {
                // Bound any discarded suffix by the actual notification lag.
                s.allowedExcess += Int((delay * Double(ReplayIndex.rate)).rounded())
            }
            s.ended = true
        }
    }
}
