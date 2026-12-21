/// One worker's estimate for a single model and streaming plan, in seconds.
/// The worker publishes only the resulting delay in device frames to the mixer.
nonisolated struct LiveBufferPolicy {
    let step: Double
    let overlap: Double
    private(set) var condition: LiveBufferCondition
    private var prior: Double
    private var average = 0.0
    private var last = 0.0
    private var upper = 0.0
    private var recentLoad = 0.0
    private var previousCost = 0.0
    private var recoveryFloor = 0.0

    init(step: Double, overlap: Double, condition: LiveBufferCondition, history: Double?) {
        self.step = step
        self.overlap = overlap
        self.condition = condition
        prior = history ?? 0
    }

    /// Estimated wait when no saved audio remains to cover live startup.
    /// Use a representative warm chunk at 50% utilization until measured.
    /// Keep this simulation independent of the worker's adaptive state.
    static func estimatedReplayWait(step: Double, overlap: Double, maximumStep: Double,
                                    condition: LiveBufferCondition, history: Double?) -> Double {
        var estimate = Self(step: step, overlap: overlap, condition: condition, history: history)
        estimate.observe(history ?? step / 2)
        return estimate.target(maximumStep: maximumStep, recoveringInstantReplay: true)
    }

    mutating func changeCondition(_ next: LiveBufferCondition, history: Double?) {
        guard next != condition else { return }
        condition = next
        prior = history ?? 0
        // Keep recent measured throughput until new measurements replace it.
    }

    mutating func observe(_ seconds: Double, idleBefore: Double = 0,
                          recoveringInstantReplay: Bool = false) {
        guard seconds.isFinite, seconds > 0 else { return }
        let cost = min(8, seconds)
        if !recoveringInstantReplay {
            recoveryFloor = 0
        } else if overlap >= step, condition == .normal, idleBefore.isFinite, idleBefore >= 12,
                  cost <= 0.65 * step, max(average, prior, recentLoad) < step {
            // The three-sample window has no clock. After a long pause in
            // inference, give the new measurement a fresh window. Keep the
            // on-disk profile intact and never forget an overloaded step.
            // Leave a full step beyond lookahead and collection. Even a
            // healthy start can be followed by a near-deadline chunk.
            recoveryFloor = max(recoveryFloor, overlap + 2 * step)
            // Compare with the pressure the incoming observation would
            // have retained, excluding samples already due to roll off.
            let pressure = max(last, previousCost, last == 0 ? prior : prior * 0.85) / step
            if pressure > 0.65 {
                // Two fast chunks can precede a second GPU spike. The Studio
                // stress trace needs 11.52 s. Retain all but 1/8 of a step
                // of the previous reserve until live audio starts playing.
                recoveryFloor = max(recoveryFloor, overlap + step + reserve(for: pressure) - step / 8)
            }
            prior = 0
            last = 0
            previousCost = 0
        }
        if last == 0 {
            average = cost
        } else {
            average += (cost - average) * (cost > average ? 0.45 : 0.15)
            prior *= 0.85
        }
        // A cold overloaded first chunk cannot distinguish sustained load
        // from a GPU slowing down. Reassess after the second timing. A rise
        // above 20% gets the same allowance until the timing stabilizes.
        let rising = cost > step && (last == 0 || cost > last * 1.2)
        // Even steady catch-up has no spare step to absorb ordinary jitter.
        let sustained = max(average, cost)
        let allowance = rising ? 1.5 : (sustained >= step ? 1.2 : 1)
        upper = max(sustained * allowance, min(prior, 2 * cost))
        // A fast follow-up inference must not release priming immediately
        // after a slow one. Hold the measured pressure for the next two
        // chunks (the most a long plan normally sees while priming).
        recentLoad = max(cost, previousCost, last, prior)
        previousCost = last
        last = cost
    }

    // Prefer measured load. These small safety factors allow for a change
    // in power limits before slower timings appear in the moving average.
    private var pressureFactor: Double {
        switch condition {
        case .normal: 1
        case .battery: 1.05
        case .constrained: 1.15
        }
    }

    private func reserve(for utilization: Double) -> Double {
        step * (1 + min(1, max(0, (utilization - 0.5) / 0.2)))
    }

    // The separator clamps this to the maximum its model context can emit.
    var minimumStep: Double {
        let throughput = average * pressureFactor
        return throughput > step * 1.05 ? throughput * 1.05 : 0
    }

    /// A continuous service hit may be the worker's first audio. Budget for
    /// a switch to live using the model's warm-up and any saved history,
    /// without entering warm-up or replay work into the live measurements.
    func continuousTarget(maximumStep: Double, warmup: Double) -> Double {
        var estimate = self
        if last == 0 {
            estimate.observe(warmup.isFinite && warmup > 0 ? warmup : step)
        }
        estimate.upper = max(estimate.upper, prior)
        return estimate.target(maximumStep: maximumStep)
    }

    /// The next deadline includes both waiting for input and processing it.
    /// Compare with total input-to-speaker delay, so time already spent on
    /// lookahead and inference counts toward the target exactly once.
    func target(maximumStep: Double, recoveringInstantReplay: Bool = false) -> Double {
        // Longer plans can spend a full step collecting new input. Allow
        // half a step for variation in inference, capped by the measured
        // cost so fast models do not inherit a long preset's entire margin.
        let cushion = min(step / 2, max(step / 4, upper * 0.6))
        let cost = upper * pressureFactor
        let nextStep = min(maximumStep, max(step, cost * 1.05))
        let nominal = overlap + nextStep + cost + cushion
        // A long lookahead leaves little room to expand the next chunk:
        // Studio can catch up by only 1.25 s per 3 s step. As the worker
        // rises from half to 70% utilization, grow the reserve from one
        // to two steps. Bound the extra delay even under sustained overload.
        guard maximumStep < 1.5 * step, overlap >= step else { return nominal }
        let utilization = recentLoad * pressureFactor / step
        // A verified instant replay can lose lock without a live buffer.
        // On a healthy GPU keep the measured deadline and jitter cushion,
        // without imposing Studio's extra cold-start reserve a second time.
        // Preserve the full reserve under pressure or on a slow device.
        let floor = recoveringInstantReplay ? recoveryFloor : 0
        if recoveringInstantReplay, condition == .normal, last > 0,
           max(upper, recentLoad) <= 0.65 * step { return max(nominal, floor) }
        return max(nominal, overlap + step + reserve(for: utilization), floor)
    }
}

/// Worker-owned boundary between queued instant replay and the first live
/// frame. A song change can replace the pipeline twice while the mixer is
/// still draining the old song. Neither event means live playback has begun.
nonisolated struct InstantReplayRecovery {
    private var endOfReplay: Int?

    /// A jump discards queued output. Carry only the timing eligibility
    /// across that reset, moving its boundary past the discarded frames.
    func afterJump(service: Bool, delay: Int, consumed: Int, written: Int) -> Self {
        let waiting = delay < 0 && endOfReplay.map { consumed <= $0 } == true
        return Self(endOfReplay: service && (delay == 0 || waiting) ? written : nil)
    }

    mutating func leaveReplay(service: Bool, delay: Int, written: Int) -> Bool {
        guard service, delay == 0 else { return false }
        endOfReplay = written
        return true
    }

    mutating func isPriming(consumed: Int) -> Bool {
        guard let boundary = endOfReplay else { return false }
        guard consumed > boundary else { return true }
        reset()
        return false
    }

    mutating func reset() { endOfReplay = nil }
}

/// Pure frame arithmetic for the audio callback. No locks, allocations or I/O.
nonisolated enum LivePriming {
    static func shouldWait(elapsed: Int, delay: Int, available: Int, step: Int,
                           target: Int, bump: Int, replay: Int, active: Bool,
                           rate: Double, capacity: Int) -> Bool {
        if replay == 0 { return false }
        if replay > 0 {
            // Keep room for another step, even with an extreme prior.
            let nominal = replay + min(step, max(Int(rate * 0.25), step / 2))
            let reserve = min(capacity - step, max(target + bump, nominal))
            return delay < reserve && available < capacity - step
        }
        // Native models publish no live target. Preserve their 128 ms cap.
        if target == 0 { return elapsed < min(step, max(Int(rate * 0.25), step / 2) + bump) }
        // Drain a short tail. Never wait forever on an overloaded model or
        // let startup fill the output ring at the expense of later chunks.
        return active && available < capacity / 2 && elapsed < capacity / 2 && delay < target + bump
    }
}

/// Callback-owned accounting. A gap is missing output frames during active
/// listening, irrespective of why the renderer is waiting. Never inspect
/// amplitudes here: a valid muted mix is still rendered audio.
nonisolated struct OutputContinuity {
    private var started = false
    private var missing = false
    private(set) var interruptions = 0
    private(set) var missingFrames = 0

    mutating func record(requested: Int, rendered: Int, active: Bool, held: Bool) {
        if held {
            started = false
            missing = false
            return
        }
        if rendered > 0 {
            started = true
            missing = false
        }
        guard started, rendered < requested else { return }
        // Digital silence while waiting for a new position is not evidence
        // of an interruption. Keep an existing gap open until output resumes.
        guard active else { return }
        if !missing { interruptions += 1 }
        missing = true
        missingFrames += requested - rendered
    }
}
