import Foundation

// Replay measured production timelines at device callback granularity. At each
// deadline, only timings that had completed at that instant may affect priming.
func simulate(_ trace: [(Double, Double)], rate: Int, step: Double = 1, overlap: Double = 0.55,
              history: Double? = nil) -> Double {
    var policy = LiveBufferPolicy(step: step, overlap: overlap, condition: .normal, history: history)
    var emitted = 0.0
    var finished = 0.0
    var deadlines: [Double] = []
    for (length, cost) in trace {
        emitted += length
        finished = max(finished, overlap + emitted) + cost
        deadlines.append(finished)
    }
    var start: Int?
    var available = 0, n = 0, elapsed = 0
    let clock = Double(rate)
    for frame in stride(from: 0, through: Int(finished * clock) + 512, by: 512) {
        while n < trace.count && Double(frame) >= deadlines[n] * clock {
            let (length, cost) = trace[n]
            available += Int((length * clock).rounded())
            policy.observe(cost)
            n += 1
        }
        if n == 0 { continue }
        if start == nil {
            let target = Int(policy.target(maximumStep: step < 1 ? step : 6.75) * clock)
            if LivePriming.shouldWait(elapsed: elapsed, delay: frame, available: available, step: Int(step * clock),
                                      target: target, bump: 0, replay: -1, active: true, rate: clock, capacity: rate * 16) {
                elapsed += 512
                continue
            }
            start = frame
        }
        precondition(available >= 512, "underrun at \(Double(frame) / clock) after \(n) chunks, start \(Double(start!) / clock)")
        available -= 512
    }
    return Double(start!) / clock
}

let slowdown = [(1.000, 1.617), (1.696, 2.276), (2.272, 3.548), (3.541, 2.941), (2.944, 2.922)]
let heavy = [(1.001, 2.819), (2.933, 2.583), (2.891, 3.461), (3.456, 3.254), (3.285, 3.237)]
let stable = [(1.001, 1.625), (1.696, 1.585), (1.696, 1.571), (1.685, 1.571), (1.685, 1.660)]
for rate in [44100, 48000, 96000] {
    let steady = simulate(stable, rate: rate)
    let slow = simulate(slowdown, rate: rate)
    let loaded = simulate(heavy, rate: rate)
    let fast = simulate(Array(repeating: (0.3, 0.19), count: 15), rate: rate, step: 0.3, overlap: 0.11)
    precondition(steady < 5.5 && slow > steady && slow < 9 && loaded < 10 && fast < 0.8)
    let balanced = simulate([(2, 1.9), (2, 2.44), (2.44, 2.3), (2.3, 1.8)], rate: rate, step: 2, overlap: 1.05)
    let studio = simulate([(3, 1.6), (3, 2.5), (3, 1.65)], rate: rate, step: 3, overlap: 3.05)
    precondition(balanced > 5.9 && balanced < 7 && studio > 8.55 && studio < 10)
    print(rate, "stable", steady, "slowdown", slow, "loaded", loaded, "HQ3", fast)
}

var policy = LiveBufferPolicy(step: 2, overlap: 1.05, condition: .normal, history: 1.9)
policy.observe(1.1)
let warm = policy.target(maximumStep: 6.25)
for _ in 0..<16 { policy.observe(1.1) }
let fast = policy.target(maximumStep: 6.25)
precondition(fast < warm && policy.minimumStep == 0)
policy.changeCondition(.battery, history: nil)
let battery = policy.target(maximumStep: 6.25)
policy.changeCondition(.constrained, history: nil)
precondition(battery > fast && policy.target(maximumStep: 6.25) > battery)
policy.observe(3.8)
policy.observe(3.8)
precondition(policy.minimumStep > 2)
for _ in 0..<30 { policy.observe(0.5) }
precondition(policy.minimumStep == 0)

func wait(_ elapsed: Int, target: Int = 96000, active: Bool = true, replay: Int = -1) -> Bool {
    LivePriming.shouldWait(elapsed: elapsed, delay: elapsed, available: 4800, step: 6144,
        target: target, bump: 1000, replay: replay, active: active, rate: 48000, capacity: 288000)
}
precondition(!wait(0, replay: 0))
precondition(wait(0, replay: 48000) && !wait(54144, target: 0, replay: 48000))
precondition(wait(96999, replay: 48000) && !wait(97000, replay: 48000))
precondition(!wait(288000 - 6144, target: 480000, replay: 48000))
precondition(wait(6143, target: 0) && !wait(6144, target: 0))
precondition(!wait(1, active: false) && !wait(144000, target: 480000))
precondition(wait(96000) && !wait(97000))
print("PASS history, load, conditions, rebuffer, short tails, native and replay bounds")

// Use an actual persisted estimate to check the next session's startup
// decision. No real app preferences or stored model weights are involved.
let suite = "Prism.BufferPolicyTests." + UUID().uuidString
defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
let training = LiveBufferProfiles(defaults: UserDefaults(suiteName: suite)!)
let profile = "roformer/410130/44100/22050/2205"
for sample in slowdown {
    training.record(seconds: sample.1, key: profile, condition: .normal)
}
training.flush()
let later = LiveBufferProfiles(defaults: UserDefaults(suiteName: suite)!)
let estimate = later.estimate(key: profile, condition: .normal)
precondition(estimate == 3.548)
let trained = simulate(stable, rate: 48000, history: estimate)
precondition(trained > simulate(stable, rate: 48000))
print("PASS reopened slowdown history raises startup reserve on the next listen")

// A hit starts without a measured live chunk. When verification ends at a
// crossfade, the queued audio must last until the first separated block.
for rate in [44100.0, 48000.0, 96000.0] {
    for (step, overlap, cost, capacity) in [(1.0, 0.55, 1.62, 16.0), (2, 1.05, 1.9, 16),
                                            (3, 3.05, 1.6, 16), (0.3, 0.11, 0.19, 6)] {
        var hit = LiveBufferPolicy(step: step, overlap: overlap, condition: .normal, history: nil)
        let cold = hit.continuousTarget(maximumStep: 6.75, warmup: cost)
        precondition(hit.minimumStep == 0)
        let first = Int(0.12 * rate)
        var delay = first
        while LivePriming.shouldWait(elapsed: delay - first, delay: delay, available: delay,
            step: Int(step * rate), target: Int(cold * rate), bump: 0, replay: Int((step + overlap) * rate),
            active: true, rate: rate, capacity: Int(capacity * rate)) {
            delay += 512
            precondition(delay < Int(capacity * rate))
        }
        precondition(Double(delay) / rate >= step + overlap + cost + 0.06)
        hit.observe(cost)
        precondition(hit.continuousTarget(maximumStep: 6.75, warmup: 8) == hit.target(maximumStep: 6.75))
    }
}
let cached = LiveBufferPolicy(step: 1, overlap: 0.55, condition: .normal, history: estimate)
precondition(cached.continuousTarget(maximumStep: 6.75, warmup: 0.8) > 7)
print("PASS continuous replay covers the first live block using warm-up or persisted history")

// Replay Studio work in completion order. Recompute deadlines because the
// worker emits more audio when input accumulates during an expensive step.
// The next step cannot begin until both the previous inference and input
// collection finish. Read the output only in complete 512-frame callbacks.
// `idle` is the gap between the last prior inference and the first new one
// (a pause or seek); later gaps are the worker's own wait for input.
func studioRun(_ costs: [Double], rate: Int = 96_000, history: Double? = nil, prior: [Double] = [], recovery: Bool = false,
               idle: Double = 0, condition: LiveBufferCondition = .normal) -> (delay: Double, stalls: Int) {
    var policy = LiveBufferPolicy(step: 3, overlap: 3.05, condition: condition, history: history)
    for cost in prior { policy.observe(cost) }
    let hz = Double(rate)
    var emitted = 0.0, finished = 0.0
    var mixFrame = 0, available = 0, consumed = 0, elapsed = 0, bump = 0
    var playing = false, first: Int?, stalls = 0
    var transition = InstantReplayRecovery()
    if recovery && idle > 0 {
        transition = transition.afterJump(service: true, delay: 0, consumed: 0, written: 100)
    } else if recovery {
        // The prior cached tail drains up to absolute position 100.
        precondition(transition.leaveReplay(service: true, delay: 0, written: 100))
        for _ in 0..<2 {
            precondition(!transition.leaveReplay(service: true, delay: -1, written: 100))
        }
    }
    for (index, cost) in costs.enumerated() {
        let minimum = min(4.25, max(3, policy.minimumStep))
        let start = max(finished, emitted + 3.05 + minimum)
        let length = min(4.25, start - emitted - 3.05)
        let idleBefore = index == 0 ? idle : start - finished
        finished = start + cost
        let priming = transition.isPriming(consumed: 100 + consumed)
        let target = Int((policy.target(maximumStep: 4.25, recoveringInstantReplay: priming) * hz).rounded())
        while Double(mixFrame) < finished * hz {
            defer { mixFrame += 512 }
            if !playing {
                guard available > 0 else { continue }
                if LivePriming.shouldWait(elapsed: elapsed, delay: mixFrame - consumed,
                                          available: available, step: 3 * rate, target: target,
                                          bump: bump, replay: -1, active: true, rate: hz, capacity: rate * 16) {
                    elapsed += 512
                    continue
                }
                if first == nil { first = mixFrame }
                playing = true
            }
            consumed += min(available, 512)
            if available < 512 {
                stalls += 1
                bump = min(3 * rate, bump + 3 * rate / 4)
                elapsed = 0
                playing = false
                available = 0
            } else {
                available -= 512
            }
        }
        policy.observe(cost, idleBefore: idleBefore,
                       recoveringInstantReplay: transition.isPriming(consumed: 100 + consumed))
        available += Int((length * hz).rounded())
        precondition(available <= 16 * rate)
        emitted += length
    }
    // A recorded skip can cut a run short before the first primed callback.
    return (first.map { Double($0) / hz } ?? .infinity, stalls)
}

var boundary = InstantReplayRecovery()
var jump = boundary.afterJump(service: true, delay: 0, consumed: 10, written: 40)
precondition(jump.isPriming(consumed: 40))
jump = jump.afterJump(service: true, delay: -1, consumed: 40, written: 80)
precondition(jump.isPriming(consumed: 80))
var heard = jump.afterJump(service: true, delay: -1, consumed: 81, written: 120)
precondition(!heard.isPriming(consumed: 120))
var continuous = jump.afterJump(service: true, delay: 20, consumed: 80, written: 90)
var local = jump.afterJump(service: false, delay: 0, consumed: 80, written: 90)
precondition(!continuous.isPriming(consumed: 90) && !local.isPriming(consumed: 90))
print("PASS explicit skips preserve only verified service recovery through repeated jumps")
precondition(!boundary.leaveReplay(service: false, delay: 0, written: 40))
precondition(!boundary.leaveReplay(service: true, delay: 300, written: 40))
precondition(!boundary.isPriming(consumed: 0))
precondition(boundary.leaveReplay(service: true, delay: 0, written: 40))
precondition(boundary.isPriming(consumed: 32))
precondition(boundary.isPriming(consumed: 40))
// More than one inference can finish before the mixer leaves priming.
precondition(boundary.isPriming(consumed: 40))
precondition(!boundary.isPriming(consumed: 41))
precondition(boundary.leaveReplay(service: true, delay: 0, written: 100))
boundary.reset()
precondition(!boundary.isPriming(consumed: 41))
print("PASS instant replay recovery survives natural transitions until live audio is consumed")

let studioPressure = [2.10, 1.63, 1.77, 2.92, 5.24, 3.23, 2.81, 2.39, 2.78]
let studioSustained = [1.83, 2.37, 3.28, 2.78, 2.88, 3.04, 2.66, 2.40, 3.01, 3.11,
                       3.18, 3.34, 3.27, 3.16, 3.36, 3.48, 3.34, 3.24, 3.54, 3.07]
for rate in [44100, 48000, 96000] {
    let ordinary = studioRun(Array(repeating: 1.6, count: 10), rate: rate)
    let spike = studioRun(studioPressure, rate: rate)
    // A seek resets the rings but retains recent model timings.
    let pressure = studioRun(studioSustained, rate: rate, prior: [3.39, 3.4, 3.37, 3.22, 3.25, 3.34, 2.83, 2.59, 2.57, 2.53, 2.66])
    print("Studio", rate, ordinary, spike, pressure)
    precondition(ordinary.delay < 10 && ordinary.stalls == 0)
    precondition(spike.delay < 12.1 && spike.stalls == 0)
    precondition(pressure.delay < 12.2 && pressure.stalls == 0)
}

// Optional measured Studio session at 96 kHz. Hold the observed inference
// durations fixed and exclude resampler work, jitter and other worker costs.
if let path = CommandLine.arguments.dropFirst().first {
    let data = try Data(contentsOf: URL(fileURLWithPath: path))
    var costs: [Double] = []
    var prior: [Double] = []
    var lastCompletion: Double?
    let instantMode = CommandLine.arguments.contains("--instant")
    var sawReplay = false
    var idle = 0.0
    func report(_ costs: [Double], prior: [Double], idle: Double) {
        let baseline = studioRun(costs, prior: prior)
        if !baseline.delay.isFinite {
            print("Trace ended before simulated startup, retaining", costs.count, "timings")
        } else {
            print("Measured session", costs.count, baseline)
        }
        if idle > 0 {
            print("Simulated instant skip", studioRun(costs, prior: prior, recovery: true, idle: idle))
        }
    }
    for line in data.split(separator: 10) {
        let row = try JSONSerialization.jsonObject(with: line) as! [String: Any]
        if row["replaySelected"] as? Bool == true { sawReplay = true }
        guard row["type"] as? String == "chunk" else { continue }
        let total = row["total"] as! Double
        let completion = (row["time"] as? Double).map { $0 / 1000 }
        if row["afterRestart"] as? Bool == true && !costs.isEmpty {
            report(costs, prior: prior, idle: idle)
            idle = 0
            if instantMode, sawReplay, let completion, let lastCompletion {
                idle = max(0, completion - total - lastCompletion)
            }
            prior += costs
            costs.removeAll()
        }
        lastCompletion = completion
        sawReplay = false
        costs.append(total - (row["resampleIn"] as! Double) - (row["resampleOut"] as! Double))
    }
    if !costs.isEmpty { report(costs, prior: prior, idle: idle) }
}

for hz in [44_100, 48_000, 96_000] {
    let costs = Array(repeating: 1.8, count: 10)
    let recovery = studioRun(costs, rate: hz, recovery: true)
    precondition(recovery.stalls == 0 && recovery.delay < studioRun(costs, rate: hz).delay - 1)
    // December 20 cached-to-live transition, measured chunk totals
    // rounded up. Exclude the 2.823 s of audio already queued at fallback.
    let measured = [1.942, 1.885, 1.873, 1.888] + Array(repeating: 1.9, count: 6)
    let resumed = studioRun(measured, rate: hz, recovery: true)
    precondition(resumed.stalls == 0 && resumed.delay - 2.823 < 6.4)
    print("Studio replay recovery", hz, resumed, "estimated gap", resumed.delay - 2.823)
    let slow = studioRun(studioPressure, rate: hz, recovery: true)
    precondition(slow == studioRun(studioPressure, rate: hz))
    var meter = OutputContinuity()
    meter.record(requested: 512, rendered: 0, active: true, held: false)
    precondition(meter.interruptions == 0)
    meter.record(requested: 512, rendered: 512, active: true, held: false)
    // A recovery that never enters the underrun path.
    for _ in 0..<100 { meter.record(requested: 512, rendered: 0, active: true, held: false) }
    precondition(meter.interruptions == 1 && meter.missingFrames == 51200)
    meter.record(requested: 512, rendered: 480, active: true, held: false)
    precondition(meter.interruptions == 2 && meter.missingFrames == 51232)
    meter.record(requested: 512, rendered: 0, active: false, held: false)
    meter.record(requested: 512, rendered: 0, active: true, held: true)
    meter.record(requested: 512, rendered: 0, active: true, held: false)
    precondition(meter.interruptions == 2 && meter.missingFrames == 51232)
}
print("PASS instant fallback reserve, active output gaps, partial buffers, silence and hold")

// Pause and resume into Instant Replay recovery. A measured Studio session
// timed [2.254, 2.696] s, sat idle 26 s, then ran warm at about 1.69 s with
// a 2.128 s p90 on disk. Before ageing, those stale timings held the first
// live block to 12.05 s.
let stalePrior = [2.254, 2.696]
let resumedFresh = [1.705, 1.678, 1.686] + Array(repeating: 1.69, count: 7)
for hz in [44_100, 48_000, 96_000] {
    func resume(_ costs: [Double], idle: Double = 26, recovery: Bool = true,
                prior: [Double] = stalePrior, condition: LiveBufferCondition = .normal) -> (delay: Double, stalls: Int) {
        studioRun(costs, rate: hz, history: 2.128, prior: prior, recovery: recovery, idle: idle, condition: condition)
    }
    let stale = resume(resumedFresh, idle: 0)
    let aged = resume(resumedFresh)
    let freshOnly = studioRun(resumedFresh, rate: hz, recovery: true)
    let warm = [1.70, 1.69]
    let laterSpike = resumedFresh + [2.771, 1.70, 1.69]
    let healthy = resume(laterSpike, prior: warm)
    precondition(healthy.stalls == 0 && healthy.delay < 9.1)
    precondition(healthy.delay < resume(laterSpike, recovery: false, prior: warm).delay)
    precondition(stale.stalls == 0 && stale.delay > 12 && stale.delay < 12.1)
    precondition(aged.stalls == 0 && stale.delay - aged.delay >= 0.35)
    // Safety floor: ageing must not collapse to fresh-only timing, which
    // stalls once the GPU slows after two healthy chunks.
    precondition(freshOnly.delay < 8.8 && aged.delay > freshOnly.delay)
    var stressed: [(delay: Double, stalls: Int)] = []
    for stress in [studioPressure, studioSustained] {
        let trace = [1.705, 1.678] + stress
        precondition(studioRun(trace, rate: hz, recovery: true).stalls > 0)
        stressed.append(resume(trace))
        precondition(stressed.last!.stalls == 0 && stressed.last!.delay < stale.delay)
    }

    // Anything short of a long idle, a healthy fresh timing, verified
    // recovery and normal power keeps the conservative estimate exactly.
    precondition(resume(resumedFresh, idle: 11.9) == stale)
    precondition(resume(resumedFresh, recovery: false) == resume(resumedFresh, idle: 0, recovery: false))
    for condition in [LiveBufferCondition.battery, .constrained] {
        precondition(resume(resumedFresh, condition: condition) == resume(resumedFresh, idle: 0, condition: condition))
    }
    let overloaded = [3.39, 3.4, 3.37, 3.22, 3.25]
    precondition(resume(resumedFresh, prior: overloaded) == resume(resumedFresh, idle: 0, prior: overloaded))
    let slowFirst = [2.4] + resumedFresh
    precondition(resume(slowFirst) == resume(slowFirst, idle: 0))
    print("Studio resume", hz, "stale", stale, "aged", aged, "fresh only", freshOnly, "stress", stressed)
}

// The same boundaries on the policy alone, at the moment of the first fresh timing.
func resumedTarget(_ cost: Double, idle: Double, recovering: Bool = true, prior: [Double] = stalePrior,
                   condition: LiveBufferCondition = .normal) -> Double {
    var policy = LiveBufferPolicy(step: 3, overlap: 3.05, condition: condition, history: 2.128)
    for previous in prior { policy.observe(previous) }
    policy.observe(cost, idleBefore: idle, recoveringInstantReplay: recovering)
    return policy.target(maximumStep: 4.25, recoveringInstantReplay: recovering)
}
let staleTarget = resumedTarget(1.705, idle: 0)
precondition(resumedTarget(1.705, idle: 26) < staleTarget)
precondition(resumedTarget(1.705, idle: 12) < staleTarget)
precondition(resumedTarget(1.95, idle: 26) < resumedTarget(1.95, idle: 0))
precondition(resumedTarget(1.705, idle: 11.99) == staleTarget)
precondition(resumedTarget(1.96, idle: 26) == resumedTarget(1.96, idle: 0))
precondition(resumedTarget(1.705, idle: 26, recovering: false) == resumedTarget(1.705, idle: 0, recovering: false))
precondition(resumedTarget(1.705, idle: 26, condition: .battery) == resumedTarget(1.705, idle: 0, condition: .battery))
precondition(resumedTarget(1.705, idle: 26, prior: [3.39, 3.4, 3.37])
             == resumedTarget(1.705, idle: 0, prior: [3.39, 3.4, 3.37]))
print("PASS idle resume ages stale Studio timings only on verified healthy recovery, with a stress floor")

for (step, overlap, maximumStep, expected) in [
    (1.0, 0.55, 6.75, 2.35), (2.0, 1.05, 6.25, 4.65),
    (3.0, 3.05, 4.25, 8.45), (0.3, 0.11, 0.3, 0.65)
] {
    let estimate = LiveBufferPolicy.estimatedReplayWait(step: step, overlap: overlap, maximumStep: maximumStep,
                                                        condition: .normal, history: nil)
    precondition(abs(estimate - expected) < 0.0001)
}
let studioWait = LiveBufferPolicy.estimatedReplayWait(step: 3, overlap: 3.05, maximumStep: 4.25,
                                                      condition: .normal, history: 1.743)
precondition(abs(studioWait - 8.8388) < 0.0001)
precondition(LiveBufferPolicy.estimatedReplayWait(step: 3, overlap: 3.05, maximumStep: 4.25,
                                                  condition: .battery, history: 1.743) > studioWait)
precondition(LiveBufferProfiles.key(model: "roformer", context: 410130, step: 132300, lookahead: 132300,
                                    crossfade: 2205) == "roformer/410130/132300/132300/2205")
print("PASS Instant Replay wait estimates, measured Studio recovery, power conditions and profile key")
