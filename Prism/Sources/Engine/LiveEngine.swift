import Accelerate
import AudioToolbox
import Foundation
import MLX
import StemSeparation
import Synchronization
import os

/// The offline replay probe drives the same render callback without opening a device.
nonisolated protocol EngineTap: AnyObject {
    var sampleRate: Double { get }
    var outputDeviceName: String { get }
    var outputDeviceID: AudioObjectID { get }
    var deviceID: AudioObjectID { get }
    func start(_ render: @escaping ProcessTap.Render) throws
    func stop()
}

extension ProcessTap: EngineTap {}

/// A worker publishes the input and output cursors for the next audible frame
/// together. A newer skip or trim supersedes an unconsumed earlier one.
/// Both clocks are in device frames, including when the model runs at 44.1 kHz.
nonisolated final class PlaybackBoundary: Sendable {
    private let pair = Atomic<UInt128>(.max)

    func publish(output: Int, consumed: Int, retained: Int = 0) {
        pair.store(UInt128(output) << 64 | UInt128(consumed - retained), ordering: .releasing)
    }

    func take() -> (output: Int, input: Int)? {
        guard pair.load(ordering: .acquiring) != .max else { return nil }
        let value = pair.exchange(.max, ordering: .acquiring)
        return (Int(value >> 64), Int(truncatingIfNeeded: value))
    }
}

#if PRISM_REPLAY
/// The submitted separator belongs exclusively to this job until the result
/// is published. Only the worker consumes results and writes the audio rings.
nonisolated private final class ServiceInference: Sendable {
    private let result = Mutex<[[Float]]?>(nil)
    private let wake: DispatchSemaphore

    init(stream: StreamingSeparator, wake: DispatchSemaphore) {
        self.wake = wake
        DispatchQueue.global(qos: .userInteractive).async { [self] in
            let block = stream.process()
            result.withLock { $0 = block }
            wake.signal()
        }
    }

    var finished: Bool { result.withLock { $0 != nil } }

    /// A flush shares the worker's wake signal with completion. Recheck both
    /// predicates after every wake, including unrelated control changes.
    func wait(untilDiscarded discard: () -> Bool = { false }) -> [[Float]]? {
        while true {
            if let block = result.withLock({ $0 }) { return block }
            if discard() { return nil }
            wake.wait()
        }
    }
}
#endif

/// The live pipeline: tap → input ring → worker (resample, separate, resample) → output ring →
/// real-time mixer → speakers.
///
/// Every stem reaches the output ring separately, so gains, mutes and presets act at the speaker
/// end and are heard instantly, whatever the separation latency.
nonisolated final class LiveEngine: @unchecked Sendable {
    /// Gain slots: one per model stem (model order), then the dry mix.
    let stemNames: [String]
    var slotCount: Int { stemNames.count + 1 }

    enum Backend: Sendable {
        case streaming(any StreamingChunkModel, StreamingPlan, model: SeparationModel)
        case native(any NativeSeparator)

        var model: SeparationModel {
            switch self {
            case .streaming(_, _, let model): model
            case .native(let separator): separator.model
            }
        }

        var stemNames: [String] {
            switch self {
            case .streaming(let separator, _, _): separator.stemNames
            case .native(let separator): separator.stemNames
            }
        }

        var isNative: Bool { if case .native = self { true } else { false } }

        var plan: StreamingPlan {
            switch self {
            case .streaming(_, let plan, _): return plan
            case .native(let separator):
                let step = Double(separator.blockSize) / separator.sampleRate
                let lookahead = Double(separator.latencyFrames) / separator.sampleRate
                return .seconds(context: step + lookahead, step: step, lookahead: lookahead, crossfade: 0)
            }
        }

        /// Exact step duration in seconds (without quantizing native 48 kHz blocks through 44.1 kHz).
        var stepSeconds: Double {
            switch self {
            case .streaming(_, let plan, _): Double(plan.step) / StreamingSeparator.sampleRate
            case .native(let separator): Double(separator.blockSize) / separator.sampleRate
            }
        }

        var cumulativeGPUSeconds: Double {
            switch self {
            case .streaming(let separator, _, _): separator.cumulativeGPUSeconds
            case .native: 0
            }
        }

        /// Ring buffer durations sized to each backend's worst-case latency and catch-up headroom,
        /// avoiding over-allocating non-pageable (`mlock`) memory on low-latency models and 96 kHz outputs.
        var ringSeconds: (input: Double, output: Double) {
            switch self {
            case .native: (4, 4)
            case .streaming(_, _, .instHQ3): (6, 6)
            case .streaming: (14, 16)
            }
        }
    }

    // -1 live, 0 immediate replay, positive values retain the live model's lookahead.
    private let replayDelay = Atomic(-1)
    private let replayRecovering = Atomic(false)
    private let recoveryCount = Atomic(0)
    var replayRecoveries: Int { recoveryCount.load(ordering: .relaxed) }
    private let tap: any EngineTap
    private let backend: Backend
    private let silenceBatch: Int
    var isNative: Bool { backend.isNative }
    var separationModel: SeparationModel { backend.model }
    private let inputRing: RingBuffer
    private let outputRing: RingBuffer
    private let rate: Double

    // Shared between the UI and real-time audio thread using lock-free atomic IEEE-754 Float bit patterns.
    private let targetGainBits: UnsafeMutablePointer<Atomic<UInt32>>
    private let currentGains: UnsafeMutablePointer<Float>
    /// Peak level per slot since the UI last read it (pre-fader, so muted stems still show activity).
    private let meterBits: UnsafeMutablePointer<Atomic<UInt32>>
    /// False while no meter window is visible, allowing the RT thread to skip muted-stem peak scans.
    private let meteringEnabled = Atomic<Bool>(true)

    // Control.
    private let hold = Atomic<Bool>(false)
    private let flushRequests = Atomic<Int>(0)
    private let flushBoundary = Mutex((frame: 0, stamp: 0.0, pass: ReplayPass?.none))
    private let playbackBoundary = PlaybackBoundary()
    private let planRequest = Mutex<StreamingPlan?>(nil)
    private let running = Atomic<Bool>(true)
    private let failure = Mutex<String?>(nil)
    /// Wakes the worker early for a flush, a mode change, stop, or hold release.
    private let wake = DispatchSemaphore(value: 0)
    private let workerCompletion = DispatchGroup()
    /// Notifies the owner immediately when the worker records a fatal error.
    var onFailure: (@Sendable (String) -> Void)?

    // Statistics.
    #if PRISM_REPLAY_AUDIT
    struct AuditSample: Codable, Sendable {
        let uptime: Double
        let sample: Double?
        let host: UInt64?
        let hostNow: UInt64
        let gaps, lossEvents, dropped, written, consumed, outputQueued, outputDropped, played: Int
    }

    var auditSample: AuditSample {
        let device = tap as? ProcessTap
        let clock = device?.auditClock
        return AuditSample(uptime: ProcessInfo.processInfo.systemUptime, sample: clock?.sample,
                           host: clock?.host, hostNow: mach_absolute_time(), gaps: device?.inputGaps ?? 0,
                           lossEvents: inputLoss.load(ordering: .acquiring), dropped: inputRing.rejectedFrames,
                           written: inputRing.writePosition, consumed: inputRing.readPosition,
                           outputQueued: outputRing.available, outputDropped: outputRing.rejectedFrames, played: playedFrames.load(ordering: .acquiring))
    }
    #endif
    #if PRISM_PLAYER_PROBE
    var droppedInputFrames: Int { fedFrames.load(ordering: .acquiring) - inputRing.writePosition }
    #endif
    private let fedFrames = Atomic<Int>(0)
    private let inputLoss = Atomic(0)
    private let playedFrames = Atomic<Int>(0)
    private var continuity = OutputContinuity()
    private let gapCount = Atomic(0)
    private let gapFrames = Atomic(0)
    var interruptions: Int { gapCount.load(ordering: .relaxed) }
    var interruptedSeconds: Double { Double(gapFrames.load(ordering: .relaxed)) / rate }
    var renderingReplay: Bool { replayDelay.load(ordering: .acquiring) >= 0 }
    private let underrunCount = Atomic<Int>(0)
    private let chunkMilliseconds = Atomic<Int>(0)
    private let inputActive = Atomic<Bool>(false)
    private let playing = Atomic<Bool>(false)
    private let currentPlan: Mutex<StreamingPlan>
    /// The plan's latency in model samples, for the real-time thread.
    private let planLatency: Atomic<Int>
    /// The plan's step in device frames: the most compute headroom worth buffering.
    private let planStep: Atomic<Int>
    /// Total live latency target, refreshed by each successful inference.
    private let liveTarget = Atomic<Int>(0)
    private let profiles: LiveBufferProfiles?

    // Performance records, drained by the UI's recorder.
    private let chunkRecords = Mutex<[ChunkRecord]>([])
    private let callbackPeakNanos = Atomic<Int>(0)
    /// CPU time the audio thread itself used in the slowest callback: far below the wall time
    /// means the thread was kept waiting (preempted), not slow.
    private let callbackPeakCPUNanos = Atomic<Int>(0)
    private let lateCallbacks = Atomic<Int>(0)
    private let overloads = Atomic<Int>(0)
    private var overloadListener: AudioListener?
    private let callbackFrames = Atomic<Int>(0)
    private let signposter = OSSignposter(subsystem: "com.mattfalconer.Prism", category: .pointsOfInterest)

    // Real-time thread state (touched only by the IO callback).
    private enum OutputState {
        case buffering
        case priming(elapsed: Int, initial: Int)
        case playing
    }
    private var outputState = OutputState.buffering
    private var master: Float = 0
    private var silentRun = 0
    private var pendingSilence = 0
    /// Extra buffering learned from underruns (device frames).
    private var marginBump = 0
    private var lastDiscard = -1
    private let mixLeft: UnsafeMutablePointer<Float>
    private let mixRight: UnsafeMutablePointer<Float>
    private let scratch: UnsafeMutablePointer<Float>
    private static let maxFrames = 4_096


    /// Testing: also copy the speaker feed here, and optionally keep the speakers silent.
    var recording: RingBuffer?
    var silenceOutput = false
    #if PRISM_REPLAY
    // Installed before start and owned exclusively by the worker thereafter.
    var fixturePipeline: ReplayPipeline?
    var fixtureStore: ReplayStore?
    private let memoryWarning = Atomic(false)
    func requestReplayEviction() {
        memoryWarning.store(true, ordering: .releasing)
        wake.signal()
    }
    #endif

    private let verifyResume = Atomic(false)
    private let replaySource: String?
    init(tap: any EngineTap, backend: Backend, replaySource: String? = nil, profiles: LiveBufferProfiles? = nil) {
        self.profiles = profiles
        self.replaySource = replaySource
        // A newly attached player has no lookahead to drain. Feeding startup
        // silence would put live frames ahead of the first replay lookup.
        if replaySource != nil { silentRun = Int.max }
        self.tap = tap
        self.backend = backend
        stemNames = backend.stemNames
        rate = tap.sampleRate
        silenceBatch = Int(rate * (backend.isNative ? 0.02 : 0.15))
        let slots = backend.stemNames.count + 1
        let plan = backend.plan
        let ringSeconds = backend.ringSeconds
        let history = ReplayControl.available && replaySource == "com.apple.Music" && !backend.isNative
            ? Int(rate * 2) : 0
        inputRing = RingBuffer(channels: 2, capacity: Int(rate * ringSeconds.input), history: history)
        outputRing = RingBuffer(channels: slots * 2, capacity: Int(rate * ringSeconds.output))
        targetGainBits = .allocate(capacity: slots)
        currentGains = .allocate(capacity: slots)
        meterBits = .allocate(capacity: slots)
        for slot in 0..<slots {
            let initialGain: Float = slot == slots - 1 ? 0 : 1
            (targetGainBits + slot).initialize(to: Atomic(initialGain.bitPattern))
            currentGains[slot] = initialGain
            (meterBits + slot).initialize(to: Atomic(0))
        }
        mixLeft = .allocate(capacity: Self.maxFrames)
        mixRight = .allocate(capacity: Self.maxFrames)
        scratch = .allocate(capacity: Self.maxFrames * 2)
        currentPlan = Mutex(plan)
        planLatency = Atomic(plan.latency)
        // The native stages emit small blocks, so keep some extra playback headroom.
        let bufferStep = backend.isNative ? 0.128 : Double(plan.step) / StreamingSeparator.sampleRate
        planStep = Atomic(Int(bufferStep * rate))
    }

    deinit {
        let slots = slotCount
        targetGainBits.deinitialize(count: slots)
        targetGainBits.deallocate()
        currentGains.deallocate()
        meterBits.deinitialize(count: slots)
        meterBits.deallocate()
        mixLeft.deallocate()
        mixRight.deallocate()
        scratch.deallocate()
    }

    func setTargetGain(_ gain: Float, forSlot slot: Int) {
        guard slot >= 0, slot < slotCount else { return }
        targetGainBits[slot].store(gain.bitPattern, ordering: .relaxed)
    }

    func takeMeterPeak(forSlot slot: Int) -> Float {
        guard slot >= 0, slot < slotCount else { return 0 }
        return Float(bitPattern: meterBits[slot].exchange(0, ordering: .relaxed))
    }

    func setMeteringEnabled(_ enabled: Bool) {
        meteringEnabled.store(enabled, ordering: .relaxed)
    }

    private func recordMeterPeak(_ peak: Float, forSlot slot: Int) {
        var current = meterBits[slot].load(ordering: .relaxed)
        while peak > Float(bitPattern: current) {
            let (exchanged, original) = meterBits[slot].weakCompareExchange(
                expected: current, desired: peak.bitPattern, ordering: .relaxed)
            if exchanged { break }
            current = original
        }
    }

    var sampleRate: Double { rate }
    var modelSampleRate: Double {
        switch backend {
        case .streaming: StreamingSeparator.sampleRate
        case .native(let separator): separator.sampleRate
        }
    }
    var outputDeviceName: String { tap.outputDeviceName }
    var outputDeviceID: AudioObjectID { tap.outputDeviceID }
    var stepSeconds: Double {
        if isNative { return backend.stepSeconds }
        return Double(currentPlan.withLock { $0.step }) / StreamingSeparator.sampleRate
    }
    var cumulativeGPUSeconds: Double { backend.cumulativeGPUSeconds }

    // MARK: Lifecycle

    // The tap keeps one callback for its lifetime. The current owner retains its
    // predecessor until the serial IO callback acknowledges the last blend.
    private final class Route: @unchecked Sendable {
        let target = Atomic<UnsafeRawPointer?>(nil)
    }
    private var route = Route()
    private var outgoing: LiveEngine?
    private let yieldingMix = Atomic<Bool>(false)
    private let blended = Atomic<Bool>(false)
    private var blendFrames = 0
    var handoffComplete: Bool { blended.load(ordering: .acquiring) }

    func replacement(backend: Backend) -> LiveEngine {
        LiveEngine(tap: tap, backend: backend, replaySource: replaySource, profiles: profiles)
    }

    // Called by the owner on the control thread. Never start a second IOProc.
    func switchReplay(to next: LiveEngine, publish: () -> Void) -> Bool {
        guard tap === next.tap, next !== self, outgoing == nil || handoffComplete,
              route.target.load(ordering: .acquiring) == UnsafeRawPointer(Unmanaged.passUnretained(self).toOpaque()),
              next.route.target.load(ordering: .relaxed) == nil else { return false }
        outgoing = nil
        next.outgoing = self
        next.route = route
        yieldingMix.store(true, ordering: .releasing)
        publish()
        next.startWorker()
        route.target.store(UnsafeRawPointer(Unmanaged.passUnretained(next).toOpaque()), ordering: .releasing)
        return true
    }

    func retireOutgoing() {
        if handoffComplete { outgoing = nil }
    }

    private func startWorker() {
        let plan = currentPlan.withLock { $0 }
        // The worker holds the engine until it has finished its last chunk, so stopping never waits on
        // the GPU and the engine can be let go straight away. (The separator lets one chunk run at a time.)
        let retained = Unmanaged.passRetained(self)
        workerCompletion.enter()
        let thread = Thread {
            let engine = retained.takeRetainedValue()
            defer { engine.workerCompletion.leave() }
            switch engine.backend {
            case .streaming(let separator, _, _): engine.work(separator: separator, plan: plan)
            case .native(let separator):
                do {
                    try engine.work(native: separator)
                } catch {
                    engine.recordFailure(error.localizedDescription)
                }
            }
        }
        thread.name = "Prism separation"
        thread.qualityOfService = .userInteractive
        thread.start()
        if tap.deviceID != kAudioObjectUnknown {
            overloadListener = AudioObjects.listen(tap.deviceID, kAudioDeviceProcessorOverload, queue: .global()) { [weak self] in
                self?.overloads.add(1, ordering: .relaxed)
            }
        }
    }

    func start() throws {
        startWorker()
        let route = self.route
        route.target.store(UnsafeRawPointer(Unmanaged.passUnretained(self).toOpaque()), ordering: .releasing)
        do {
            try tap.start { input, stride, output, frames in
                guard let pointer = route.target.load(ordering: .acquiring) else { return }
                Unmanaged<LiveEngine>.fromOpaque(pointer).takeUnretainedValue().render(input: input, stride: stride, output: output, frames: frames)
            }
        } catch {
            stop()
            throw error
        }
    }

    /// Stops the audio at once (the app is unmuted) and tells the worker to finish; it lets go of the
    /// engine when its current chunk is done.
    func stop() {
        overloadListener = nil
        tap.stop()
        route.target.store(nil, ordering: .releasing)
        outgoing?.stopWorker()
        stopWorker()
    }

    private func stopWorker() {
        running.store(false, ordering: .releasing)
        wake.signal()
    }

    /// The CLI must wait before exiting so MLX can finish using its Metal context.
    func waitForWorker() { workerCompletion.wait() }

    var failureMessage: String? { failure.withLock { $0 } }

    private func recordFailure(_ message: String) {
        let shouldNotify = failure.withLock { existing -> Bool in
            guard existing == nil else { return false }
            existing = message
            return true
        }
        if shouldNotify { onFailure?(message) }
    }

    // MARK: Control (any thread)

    /// Stops the output instantly and freezes the pipeline (the source paused). Resuming plays on
    /// from exactly where it stopped, so pausing costs no latency.
    func setHold(_ value: Bool) {
        outgoing?.setHold(value)
        let wasHeld = hold.exchange(value, ordering: .acquiringAndReleasing)
        if wasHeld && !value {
            verifyResume.store(true, ordering: .releasing)
            wake.signal()
        }
    }

    /// Drops everything in flight (a new track or a seek).
    func flush() {
        outgoing?.flush()
        // A GPU step can finish seconds after a skip. Audio arriving after
        // this point belongs to the new listen, even while the worker is busy.
        let pass = ReplayControl.intent.withLock { $0?.pass }
        flushBoundary.withLock { $0 = (inputRing.writePosition, ProcessInfo.processInfo.systemUptime, pass) }
        flushRequests.add(1, ordering: .releasing)
        wake.signal()
    }

    func setPlan(_ plan: StreamingPlan) { planRequest.withLock { $0 = plan }; wake.signal() }

    /// One model step, timed end to end.
    struct ChunkRecord: Sendable {
        var time: Date
        /// Seconds the chunk emitted (more than the plan's step when catching up).
        var emitted: Double
        /// Input waiting beyond this chunk, seconds (how far behind the worker is).
        var backlog: Double
        /// Separated audio left to play when the chunk landed: zero means it arrived too late.
        var headroom: Double
        var resampleIn: Double
        var prepare: Double
        var graph: Double
        var gpu: Double
        var native: Double = 0
        var readback: Double
        var assemble: Double
        var resampleOut: Double
        var total: Double
        var activeMemory: Int
        var cacheMemory: Int
        /// The most MLX memory in use at once during the chunk.
        var peakMemory: Int
        /// The first chunk after a start, skip or mode change: it lands in an empty buffer by design.
        var afterRestart: Bool
        /// Worker-observed idle time and stale jobs since the last published chunk.
        var idleBefore: Double? = nil
        var discardedChunks: Int? = nil
        var recoveryPriming: Bool? = nil
        var targetSeconds: Double? = nil
    }

    /// Records since the last call.
    func drainChunkRecords() -> [ChunkRecord] { chunkRecords.withLock { records in defer { records = [] }; return records } }

    struct CallbackReport: Sendable {
        /// The slowest callback since the last call, wall clock and the thread's own CPU, seconds.
        var peak: Double
        var peakCPU: Double
        /// The buffer the callback has to fill, frames.
        var frames: Int
        /// Callbacks that took longer than their buffer lasts, and Core Audio's overload count (glitches).
        var late: Int
        var overloads: Int
    }

    func drainCallbackReport() -> CallbackReport {
        return CallbackReport(peak: Double(callbackPeakNanos.exchange(0, ordering: .relaxed)) / 1e9,
                       peakCPU: Double(callbackPeakCPUNanos.exchange(0, ordering: .relaxed)) / 1e9,
                       frames: callbackFrames.load(ordering: .relaxed),
                       late: lateCallbacks.load(ordering: .relaxed), overloads: overloads.load(ordering: .relaxed))
    }

    struct Stats {
        var latency: Double
        var chunkMilliseconds: Int
        var load: Double
        var underruns: Int
        var receivingAudio: Bool
        var playing: Bool
        var held: Bool = false
        var plan: StreamingPlan
    }

    var stats: Stats {
        let plan = currentPlan.withLock { $0 }
        let ms = chunkMilliseconds.load(ordering: .relaxed)
        let latency = Double(inputRing.writePosition - playedFrames.load(ordering: .relaxed)) / rate
        let isHeld = hold.load(ordering: .relaxed)
        return Stats(latency: max(latency, 0), chunkMilliseconds: ms,
                     load: Double(ms) / 1000 / max(stepSeconds, 1e-6),
                     underruns: underrunCount.load(ordering: .relaxed),
                     receivingAudio: inputActive.load(ordering: .relaxed) && !isHeld,
                     playing: playing.load(ordering: .relaxed), held: isHeld, plan: plan)
    }

    // MARK: Worker

    // A model-only intent change must not invalidate the outgoing verified
    // stream. Revocation, track changes and bypass still take effect immediately.
    private func permits(_ old: ReplayIntent, _ current: ReplayIntent?) -> Bool {
        guard let current else { return false }
        return old == current || (yieldingMix.load(ordering: .acquiring) && old.source == current.source && old.trackID == current.trackID
            && old.musicEQKey == current.musicEQKey && old.model != current.model && old.action == .normal && current.action == .normal)
    }

    private func work(separator: any StreamingChunkModel, plan initial: StreamingPlan) {
        var streaming = StreamingSeparator(separator: separator, plan: initial)
        var replay: ReplayPipeline?
        #if PRISM_REPLAY
        replay = fixturePipeline
        let replayStore = fixtureStore ?? ReplayStore.shared
        var discarded: ServiceInference?
        defer { _ = discarded?.wait() }
        #else
        let replayStore = ReplayStore.shared
        #endif
        // The first device callback can begin anywhere inside the HAL buffer.
        // Keep its arbitrary zero padding out of the sample-rate converter so
        // repeated starts have the same phase at the first audible sample.
        let serviceInput = replaySource == "com.apple.Music" || replaySource == "com.spotify.client"
        var awaitingSignal = ReplayControl.available && serviceInput
        var recovery = InstantReplayRecovery()
        var requestedReplay: ReplayIntent?
        var jumpPass: ReplayPass?
        var retiring: ReplayPipeline?
        let processTap = tap as? ProcessTap
        var previousGaps = processTap?.inputGaps ?? 0
        var previousLoss = inputLoss.load(ordering: .acquiring)
        #if PRISM_REPLAY
        // The resident model is prepared before playback, off the audio worker.
        var digest = (separator as? ReplayResidentModel)?.weightsDigest
        #else
        var digest: String?
        #endif
        let captureLog = Logger(subsystem: "com.mattfalconer.Prism", category: "capture")
        var peakMonitor = ReplayPipeline.PeakMonitor()
        var historyFloor = inputRing.readPosition
        func checkContinuity() {
            let gaps = processTap?.inputGaps ?? 0
            let loss = inputLoss.load(ordering: .acquiring)
            if gaps != previousGaps || loss != previousLoss {
                if replay?.isCapturing == true { captureLog.notice("Live: device input discontinuity") }
                peakMonitor = ReplayPipeline.PeakMonitor()
                historyFloor = inputRing.writePosition
                replay?.intent.pass?.cancel(reason: "device input discontinuity")
                replay?.invalidateCapture()
                retiring?.invalidateCapture()
                retiring = nil
            }
            previousGaps = gaps
            previousLoss = loss
        }
        func finishTail(_ block: [[Float]]? = nil, elapsed: Double = 0) {
            guard let prior = retiring else { return }
            if let block { prior.capture(block, elapsed: elapsed) }
            guard prior.hasCompleteOutput else { return }
            prior.finishListening { saved in
                if saved { Task { @MainActor in ReplayControl.shared.refresh() } }
            }
            retiring = nil
        }
        func enterLive() {
            if recovery.leaveReplay(service: serviceInput, delay: replayDelay.load(ordering: .acquiring),
                                    written: outputRing.writePosition) {
                // Arm the fade only once. Further pipeline resets must not
                // rearm it after the callback has drained the cached tail.
                replayRecovering.store(true, ordering: .releasing)
            }
            replayDelay.store(-1, ordering: .releasing)
        }
        func resetReplay(terminal: Bool = false) {
            if terminal, let replay, replay.sealForDrain() {
                retiring?.invalidateCapture()
                retiring = replay
                finishTail()
            } else {
                replay?.invalidateCapture()
            }
            if !terminal {
                retiring?.invalidateCapture()
                retiring = nil
            }
            replay = nil
            requestedReplay = nil
            if terminal {
                enterLive()
            } else {
                recovery.reset()
                replayRecovering.store(false, ordering: .releasing)
                replayDelay.store(-1, ordering: .releasing)
            }
        }
        defer { resetReplay() }
        let toModel = rate == StreamingSeparator.sampleRate ? nil
            : StreamResampler(from: rate, to: StreamingSeparator.sampleRate, channels: 2)
        let fromModel = rate == StreamingSeparator.sampleRate ? nil
            : StreamResampler(from: StreamingSeparator.sampleRate, to: rate, channels: slotCount * 2)
        var input: [[Float]] = [[], []]
        var flushes = flushRequests.load(ordering: .acquiring)
        let clock = ContinuousClock()
        #if PRISM_REPLAY
        var lastPlayback = clock.now
        #endif
        var idleSince = clock.now
        var cacheCleared = false
        var resampleIn = 0.0

        var discardedChunks = 0
        var failedInARow = 0
        var restarted = true
        // Only live work trains history. Continuous service replay also
        // consults it to budget for a transition back to inference.
        let modelRate = StreamingSeparator.sampleRate
        let warmupSeconds = separator.lastTiming.total
        var policy: LiveBufferPolicy?
        var profileKey = ""
        var nextPowerCheck = clock.now
        defer { profiles?.flush() }

        func preparePolicy() {
            guard policy == nil || clock.now >= nextPowerCheck else { return }
            let condition = LiveBufferCondition.current()
            nextPowerCheck = clock.now + .seconds(2)
            if policy == nil {
                let plan = streaming.plan
                profileKey = LiveBufferProfiles.key(model: backend.model.rawValue, context: plan.context,
                                                    step: plan.step, lookahead: plan.lookahead, crossfade: plan.crossfade)
                policy = LiveBufferPolicy(step: Double(plan.step) / modelRate,
                    overlap: Double(plan.lookahead + plan.crossfade) / modelRate,
                    condition: condition, history: profiles?.estimate(key: profileKey, condition: condition))
            } else if condition != policy?.condition {
                policy?.changeCondition(condition, history: profiles?.estimate(key: profileKey, condition: condition))
            }
        }
        var alignment: (ReplayPass, Int)?
        var lastUnsafeInputEnd = inputRing.readPosition
        var openingCursor = 0
        var openingAtStartup = false
        var trimmedFrames = 0
        // Only align a new listen before routing it. A pipeline checking or
        // playing saved audio holds its own input outside streaming.pending.
        // A writer that claimed the pass uses checkOpening instead.
        func recoverOpening(_ pass: ReplayPass, jumping: Bool, boundary: inout Int?, prefix: inout [[Float]]?) {
            guard replay?.intent.pass !== pass, requestedReplay?.pass !== pass,
                  pass.unresolved, let origin = pass.openingOrigin,
                  (!jumping && !awaitingSignal) || (jumping && pass.lateOrigin != nil) else { return }
            let now = ProcessInfo.processInfo.systemUptime
            var recovered = false
            let estimate = inputRing.writePosition - Int(((now - origin) * rate).rounded())
            let cursor = inputRing.readPosition
            // Previously emitted frames must never play twice.
            let pending = Int(Double(streaming.pending) * rate / modelRate)
            let floor = max(historyFloor, lastUnsafeInputEnd)
            let onset = inputRing.opening(near: estimate, rate: rate, floor: floor)
            let candidate = pass.bufferedStart(onset: onset, estimate: estimate,
                                               floor: floor, continuous: !jumping)
            if let start = candidate, start >= cursor - pending {
                if jumping {
                    if start < cursor { prefix = inputRing.recentStereo(from: start) }
                    boundary = start
                    recovered = start >= cursor || prefix != nil
                } else {
                    let offset = Int((Double(start - cursor) * modelRate / rate).rounded())
                    alignment = (pass, offset)
                    recovered = true
                }
                if recovered { captureLog.notice("Recovered buffered Music opening, offset \(start - cursor) device frames") }
            }
            if recovered {
                pass.resolveOpening(recovered: true)
            } else {
                #if PRISM_REPLAY_AUDIT
                let reason = candidate.map { $0 < cursor - pending ? "before pending input" : "prefix unavailable" }
                    ?? "no usable start"
                captureLog.notice("Opening rejected: \(reason, privacy: .public) estimate=\(estimate) onset=\(onset ?? -1) floor=\(floor) cursor=\(cursor) pending=\(pending) trimmed=\(trimmedFrames) jumping=\(jumping)")
                #endif
                pass.cancel(reason: "opening outside retained audio")
            }
        }
        func checkOpening() {
            guard let replay, replay.provisionalOpening, let pass = replay.intent.pass else { return }
            let now = ProcessInfo.processInfo.systemUptime
            guard pass.valid else { replay.rejectProvisionalOpening(); return }
            // The first moving reading can arrive up to 3.75 s after the
            // announcement. Give the independent confirmation one more poll.
            guard let origin = pass.openingOrigin else {
                if now - pass.announcement > 4.5 {
                    captureLog.notice("Live: no confirmed playhead within opening window")
                    replay.rejectProvisionalOpening()
                }
                return
            }
            let estimate = inputRing.writePosition - Int(((now - origin) * rate).rounded())
            let floor = max(historyFloor, lastUnsafeInputEnd)
            let onset = inputRing.opening(near: estimate, rate: rate, floor: floor)
            // On startup the converter has already discarded leading digital
            // padding. Never reach behind the reset cursor for a clock-only
            // correction. Late skips still require an acoustic boundary.
            let start: Int
            if openingAtStartup, pass.lateOrigin == nil, estimate < openingCursor,
               openingCursor >= floor, openingCursor - estimate <= Int(rate * 0.12) {
                start = max(openingCursor, onset ?? openingCursor)
            } else if let buffered = pass.bufferedStart(onset: onset, estimate: estimate,
                                                        floor: floor, continuous: !openingAtStartup || pass.lateOrigin == nil) {
                start = buffered
            } else {
                #if PRISM_REPLAY_AUDIT
                captureLog.notice("Writer opening unavailable estimate=\(estimate) onset=\(onset ?? -1) floor=\(floor) cursor=\(openingCursor) trimmed=\(trimmedFrames)")
                #endif
                replay.rejectProvisionalOpening()
                return
            }
            // A callback may have published the opening since the last read.
            guard start < inputRing.readPosition else {
                if now - pass.announcement > 4.5 { replay.rejectProvisionalOpening() }
                return
            }
            let offset = Int((Double(start - openingCursor) * modelRate / rate).rounded())
            replay.resolveProvisionalOpening(offset: offset)
            if replay.isCapturing {
                captureLog.notice("Verified provisional Music opening, offset \(offset) model frames")
            } else {
                captureLog.notice("Writer rejected verified onset at offset \(offset) model frames")
            }
        }
        var pendingInputFailure: ServiceCaptureOutcome?
        // A second skip can arrive before the worker sees the first natural
        // transition. Recover only the old song's verified, pre-flush input.
        // The result belongs to its writer and must never enter outputRing.
        func finishBeforeSkip(frame: Int, stamp: Double) {
            guard running.load(ordering: .acquiring) else { return }
            if let prior = replay, prior.isCapturing, prior.intent.pass?.ended == true {
                if prior.needsBufferedTail, pendingInputFailure == nil {
                    let count = frame - inputRing.readPosition
                    if count > 0, count <= inputRing.available {
                        let raw = (0..<2).map { channel in
                            [Float](unsafeUninitializedCapacity: count) { buffer, initialized in
                                inputRing.peek(channel: channel, into: buffer.baseAddress!, frames: count)
                                initialized = count
                            }
                        }
                        let check = peakMonitor.inspect(raw, rate: rate)
                        if case .clean = check {
                            let converted = toModel?.process(raw) ?? raw
                            if converted.count == 2, !converted[0].isEmpty {
                                prior.accountBufferedTail(frames: converted[0].count, check: check, through: stamp)
                                if !prior.needsBufferedTail {
                                    streaming.append(left: converted[0], right: converted[1])
                                }
                            }
                        }
                    }
                }
                resetReplay(terminal: true)
            }
            guard retiring != nil, streaming.pending > 0 else { return }
            #if PRISM_REPLAY
            _ = discarded?.wait()
            discarded = nil
            #endif
            let failures = separator.failures
            let tail = streaming.drainPending(nextLeft: [], nextRight: [])
            idleSince = clock.now
            if running.load(ordering: .acquiring), failures == separator.failures {
                finishTail(tail)
            }
        }

        func restart(keepingAfter boundary: Int? = nil, extra: Int = 0) {
            jumpPass = nil
            alignment = nil
            trimmedFrames = 0
            resampleIn = 0
            peakMonitor = ReplayPipeline.PeakMonitor()
            pendingInputFailure = nil
            resetReplay()
            restarted = true
            awaitingSignal = ReplayControl.available && serviceInput
            streaming.reset()
            toModel?.reset()
            fromModel?.reset()
            inputRing.discard(upTo: boundary ?? inputRing.writePosition)
            // A detector may inspect preceding silence, but a negative
            // offset cannot be credited after the separator was reset.
            historyFloor = max(historyFloor, inputRing.readPosition - Int(rate * 0.015))
            playbackBoundary.publish(output: outputRing.writePosition, consumed: inputRing.readPosition, retained: extra)
        }

        while running.load(ordering: .acquiring) {
            checkContinuity()
            if let plan = planRequest.withLock({ request -> StreamingPlan? in defer { request = nil }; return request }) {
                streaming = StreamingSeparator(separator: separator, plan: plan)
                policy = nil
                liveTarget.store(0, ordering: .relaxed)
                planLatency.store(plan.latency, ordering: .relaxed)
                currentPlan.withLock { $0 = plan }
                planStep.store(Int(Double(plan.step) * rate / StreamingSeparator.sampleRate), ordering: .relaxed)
                restart()
            }
            let requested = flushRequests.load(ordering: .acquiring)
            let jumping = requested != flushes
            let mark = jumping ? flushBoundary.withLock { $0 } : nil
            var boundary = serviceInput ? mark?.frame : nil
            var prefix: [[Float]]?
            if replaySource == "com.apple.Music", ReplayControl.available,
               let next = ReplayControl.intent.withLock({ $0 }), next.source == replaySource,
               next.model == backend.model.rawValue, !next.allowsOverlap, let pass = next.pass {
                recoverOpening(pass, jumping: jumping, boundary: &boundary, prefix: &prefix)
            }
            if let mark {
                let afterJump = recovery.afterJump(service: serviceInput, delay: replayDelay.load(ordering: .acquiring),
                                                   consumed: outputRing.readPosition, written: outputRing.writePosition)
                if serviceInput { finishBeforeSkip(frame: mark.frame, stamp: mark.stamp) }
                flushes = requested
                restart(keepingAfter: boundary, extra: prefix?[0].count ?? 0)
                jumpPass = mark.pass
                // Restart cleared the fade and replay delay. Rearm only the
                // reduced live target, past output the callback will discard.
                recovery = afterJump
            }

            if let requestedReplay, replay?.needsBufferedTail != true,
               ReplayControl.intent.withLock({ current in
                current != requestedReplay && !(replay?.isCached == true && self.permits(requestedReplay, current))
            }) {
                if let tail = replay?.takeUnverifiedInput() {
                    streaming.append(left: tail[0], right: tail[1])
                }
                resetReplay(terminal: true)
            }
            #if PRISM_REPLAY
            // If verification fell back to live and a full chunk is already
            // waiting, leave further input in the bounded ring. A second skip
            // can still interrupt the wait even if the model stalls.
            if streaming.canProcess, discarded?.finished == false {
                _ = wake.wait(timeout: .now() + 0.05)
                continue
            }
            #endif
            checkOpening()
            let inputStamp = ProcessInfo.processInfo.systemUptime
            inputRing.readAll(into: &input)
            if let prefix {
                input[0] = prefix[0] + input[0]
                input[1] = prefix[1] + input[1]
            }
            let firstSignal = awaitingSignal
            if awaitingSignal && !input[0].isEmpty {
                let skipped = StreamResampler.trimStartupPadding(&input)
                if skipped > 0 {
                    trimmedFrames += skipped
                    // The untrimmed suffix includes any retained opening prefix.
                    // Do not charge discarded digital silence to playback delay.
                    playbackBoundary.publish(output: outputRing.writePosition,
                                             consumed: inputRing.readPosition, retained: input[0].count)
                }
                awaitingSignal = input[0].isEmpty
                #if PRISM_PLAYER_PROBE
                print("SyncDiag device padding", skipped, "rate", rate)
                #endif
            }
            if !input[0].isEmpty {
                var deviceCheck = ReplayPipeline.InputCheck.unchecked
                if serviceInput, ReplayControl.available {
                    deviceCheck = peakMonitor.inspect(input, rate: rate)
                    if case .rejected(let reason) = deviceCheck {
                        // A recovered opening can include already consumed input.
                        // Never certify a prefix spanning a bad device block.
                        lastUnsafeInputEnd = inputRing.readPosition
                        pendingInputFailure = reason
                    }
                }
                let resampleStarted = clock.now
                let converted = toModel?.process(input) ?? input
                let conversionCost = (clock.now - resampleStarted).seconds
                if let left = converted.first, !left.isEmpty {
                    if ReplayControl.available {
                        var intent = ReplayControl.intent.withLock { $0 }
                        if let prior = requestedReplay, replay?.isCached == true, self.permits(prior, intent) {
                            intent = prior
                        }
                        if intent != requestedReplay {
                            if let tail = replay?.takeUnverifiedInput() {
                                streaming.append(left: tail[0], right: tail[1])
                            }
                            if pendingInputFailure == nil {
                                replay?.accountBufferedTail(frames: left.count, check: deviceCheck, through: inputStamp)
                            }
                            resetReplay(terminal: true)
                            requestedReplay = intent
                            // Consume the retry only for the listen published at this
                            // flush, even if a newer track arrived during inference.
                            let retryAfterJump = jumpPass != nil && jumpPass === intent?.pass
                            jumpPass = nil
                            // A natural segue may still have unprocessed audio. Preserve that tail.
                            if let intent, intent.source == replaySource, intent.model == backend.model.rawValue {
                                if digest == nil {
                                    let file = backend.model == .roformer ? ModelLocation.sw : ModelLocation.hq3
                                    digest = try? ModelLocation.sha256(of: file)
                                }
                                if let digest {
                                    // Only actual rendered intervals are retained. Exclude the old
                                    // track's unprocessed tail when a notification precedes a segue.
                                    replay = try? ReplayPipeline(intent: intent, store: replayStore, weights: digest,
                                                                 channels: stemNames.count * 2, verifiedStart: false,
                                                                 previousFrames: streaming.pending,
                                                                 positionHint: { intent.positionClock?.estimate() },
                                                                 listening: { [weak self] in ReplayControl.intent.withLock { self?.permits(intent, $0) == true } },
                                                                 retryAfterJump: retryAfterJump)
                                    if replay == nil { captureLog.notice("Live: replay pipeline unavailable") }
                                    if let (pass, offset) = alignment, pass === intent.pass {
                                        replay?.alignBufferedOpening(offset: offset)
                                    }
                                    if intent.source == "com.apple.Music", intent.pass?.requiresOpeningProof == true {
                                        openingCursor = inputRing.readPosition - input[0].count
                                        openingAtStartup = firstSignal
                                        replay?.beginProvisionalOpening()
                                    }
                                    alignment = nil
                                }
                            }
                        }
                    }
                    let wasCached = replay?.isCached == true
                    if verifyResume.exchange(false, ordering: .acquiringAndReleasing) {
                        replay?.requirePositionCheck()
                    }
                    if let failure = pendingInputFailure {
                        deviceCheck = .rejected(failure)
                        pendingInputFailure = nil
                    }
                    replay?.recordPeak(peakMonitor, rate: rate, check: deviceCheck)
                    let route = replay?.accept(converted, deviceCheck: deviceCheck) ?? .live(converted)
                    checkOpening()
                    if wasCached && replay?.isCached == false { replayRecovering.store(true, ordering: .releasing) }
                    switch route {
                    case .collecting: break
                    case .cached(let block):
                        guard flushRequests.load(ordering: .acquiring) == flushes else { continue }
                        // Anchor the input timeline, never the delayed output
                        // cursor. A replacement engine shares only this time,
                        // and must prove the new route acoustically from scratch.
                        if let replay, let seconds = replay.verifiedEndSeconds {
                            replay.intent.positionClock?.observe(seconds: seconds, at: inputStamp)
                        }
                        // A natural segue or resume can leave live lookahead.
                        // Drain it in order, once, only after an acoustic hit.
                        if streaming.pending > 0 {
                            #if PRISM_REPLAY
                            _ = discarded?.wait()
                            discarded = nil
                            #endif
                            let failures = separator.failures
                            #if PRISM_REPLAY_AUDIT
                            let pendingFrames = streaming.pending
                            let drainStarted = clock.now
                            #endif
                            let tail = streaming.drainPending(nextLeft: block[block.count - 2],
                                                              nextRight: block[block.count - 1])
                            idleSince = clock.now
                            guard running.load(ordering: .acquiring) else { continue }
                            checkContinuity()
                            #if PRISM_REPLAY_AUDIT
                            let drainSeconds = (clock.now - drainStarted).seconds
                            let ok = failures == separator.failures
                            captureLog.notice("Replay live tail modelFrames=\(pendingFrames) seconds=\(drainSeconds) success=\(ok)")
                            #endif
                            if failures == separator.failures { finishTail(tail) }
                            retiring?.invalidateCapture()
                            retiring = nil
                            guard flushRequests.load(ordering: .acquiring) == flushes else { continue }
                            if let fromModel { fromModel.process(tail, into: outputRing) }
                            else { outputRing.write(tail) }
                            guard let prior = replay?.intent, self.permits(prior, ReplayControl.intent.withLock({ $0 })) else {
                                streaming.append(left: block[block.count - 2], right: block[block.count - 1])
                                continue
                            }
                        }
                        let delay = replay?.intent.continuous == true
                            ? Int(Double(streaming.plan.latency) * rate / StreamingSeparator.sampleRate) : 0
                        if delay > 0 && serviceInput {
                            preparePolicy()
                            if let policy {
                                let seconds = policy.continuousTarget(
                                    maximumStep: Double(streaming.maximumStep) / modelRate,
                                    warmup: warmupSeconds)
                                liveTarget.store(Int((seconds * rate).rounded()), ordering: .releasing)
                            }
                        } else if delay > 0 {
                            // Local replay keeps the nominal preset delay.
                            liveTarget.store(0, ordering: .releasing)
                        }
                        replayRecovering.store(false, ordering: .releasing)
                        #if PRISM_REPLAY_AUDIT
                        if replayDelay.load(ordering: .acquiring) < 0 {
                            let queued = outputRing.available
                            let hz = self.rate
                            captureLog.notice("Replay verified deviceRate=\(hz) queuedFrames=\(queued) continuous=\(delay > 0)")
                        }
                        #endif
                        resampleIn = 0
                        recovery.reset()
                        replayDelay.store(delay, ordering: .releasing)
                        if let fromModel { fromModel.process(block, into: outputRing) }
                        else { outputRing.write(block) }
                    case .live(let samples):
                        resampleIn += conversionCost
                        enterLive()
                        streaming.append(left: samples[0], right: samples[1])
                    }
                }

            }
            #if PRISM_REPLAY
            // While stale GPU work drains, keep pumping the new selection
            // through the normal acoustic checks. Defer all model access,
            // including eviction, and keep the queue bounded to one job.
            if let previous = discarded {
                guard previous.finished else {
                    _ = wake.wait(timeout: .now() + 0.005)
                    continue
                }
                idleSince = clock.now
                discarded = nil
            }
            let pressured = memoryWarning.exchange(false, ordering: .acquiringAndReleasing)
            // Cached playback is active listening even when no GPU work runs.
            if !hold.load(ordering: .acquiring) && inputActive.load(ordering: .relaxed) {
                lastPlayback = clock.now
            }
            if let resident = separator as? ReplayResidentModel, resident.isResident,
               pressured || clock.now - lastPlayback >= .seconds(15 * 60) {
                if replay?.isCached == true || hold.load(ordering: .acquiring) || !inputActive.load(ordering: .relaxed) {
                    resident.evict()
                } else {
                    resident.releaseCache()
                }
            }
            #endif
            guard streaming.canProcess else {
                if !cacheCleared, clock.now - idleSince > .seconds(20) {
                    #if PRISM_REPLAY_AUDIT
                    captureLog.notice("Releasing idle model scratch buffers")
                    #endif
                    separator.releaseCache()
                    cacheCleared = true
                }
                // Sleep until the next step's input should have arrived (it comes in real time).
                // Back off while held or silent so the high-QoS worker doesn't spin the CPU;
                // resume, flush, mode change, or stop wakes it immediately via `wake`, while
                // keeping the real-time audio callback free of semaphore syscalls.
                let stepSeconds = Double(streaming.effectiveStep) / StreamingSeparator.sampleRate
                let timeout: Double
                if hold.load(ordering: .acquiring), inputRing.available == 0 {
                    timeout = 0.5
                } else if !inputActive.load(ordering: .relaxed), inputRing.available == 0 {
                    timeout = min(0.15, max(0.08, stepSeconds * 0.35))
                } else {
                    let activeCap = min(0.2, max(0.05, stepSeconds * 0.25))
                    let missing = Double(streaming.requiredPending - streaming.pending) / StreamingSeparator.sampleRate
                        - Double(inputRing.available) / rate
                    timeout = min(max(missing, 0.002), activeCap)
                }
                let polling = replay != nil && !hold.load(ordering: .relaxed)
                _ = wake.wait(timeout: .now() + (polling ? min(timeout, 0.005) : timeout))
                continue
            }
            preparePolicy()
            let pendingBefore = streaming.pending
            Memory.peakMemory = 0
            let signpost = signposter.beginInterval("chunk")
            let started = clock.now
            let idleBefore = (started - idleSince).seconds
            let failuresBefore = separator.failures
            let block: [[Float]]
            #if PRISM_REPLAY
            if serviceInput, ReplayControl.available {
                let plan = streaming.plan
                let minimumStep = streaming.minimumStep
                let inference = ServiceInference(stream: streaming, wake: wake)
                guard let completed = inference.wait(untilDiscarded: {
                    // A finalized listen still owns its last block. Preserve
                    // that writer's tail handling even on a rapid second skip.
                    flushRequests.load(ordering: .acquiring) != flushes && retiring == nil
                        && !(replay?.isCapturing == true && replay?.intent.pass?.ended == true)
                }) else {
                    discardedChunks += 1
                    discarded = inference
                    streaming = StreamingSeparator(separator: separator, plan: plan)
                    streaming.minimumStep = minimumStep
                    signposter.endInterval("chunk", signpost)
                    #if PRISM_REPLAY_AUDIT
                    captureLog.notice("Jump detached a stale live chunk before replay verification")
                    #endif
                    continue
                }
                block = completed
            } else {
                block = streaming.process()
            }
            #else
            block = streaming.process()
            #endif
            let elapsed = clock.now - started
            if separator.failures != failuresBefore {
                failedInARow += 1
                if failedInARow >= 3 {
                    recordFailure("Prism stopped because the GPU kept reporting errors. Turn Prism on to try again.")
                }
            } else {
                failedInARow = 0
            }
            let timing = separator.lastTiming
            let chunkSeconds = elapsed.seconds
            chunkMilliseconds.store(Int(elapsed.components.attoseconds / 1_000_000_000_000_000 + elapsed.components.seconds * 1000),
                                    ordering: .relaxed)
            idleSince = clock.now
            cacheCleared = false
            // A flush that arrived mid-chunk makes this block stale.
            guard flushRequests.load(ordering: .acquiring) == flushes else {
                discardedChunks += 1
                signposter.endInterval("chunk", signpost)
                checkContinuity()
                if running.load(ordering: .acquiring), separator.failures == failuresBefore {
                    finishTail(block, elapsed: chunkSeconds)
                    if replay?.intent.pass?.ended == true { replay?.capture(block, elapsed: chunkSeconds) }
                } else {
                    resetReplay()
                }
                continue
            }
            // Publish before writing the block. The callback rechecks this
            // target while priming, without stopping an already playing mix.
            let train = separator.failures == failuresBefore && running.load(ordering: .acquiring)
                && !hold.load(ordering: .acquiring) && planRequest.withLock { $0 == nil }
            var recoveryPriming: Bool?
            var targetSeconds: Double?
            if train, var updated = policy {
                let recovering = recovery.isPriming(consumed: outputRing.readPosition)
                recoveryPriming = recovering
                updated.observe(chunkSeconds, idleBefore: idleBefore, recoveringInstantReplay: recovering)
                policy = updated
                streaming.minimumStep = Int((updated.minimumStep * modelRate).rounded())
                planLatency.store(streaming.requiredPending, ordering: .relaxed)
                let seconds = updated.target(maximumStep: Double(streaming.maximumStep) / modelRate,
                                             recoveringInstantReplay: recovering)
                targetSeconds = seconds
                liveTarget.store(Int((seconds * rate).rounded()), ordering: .releasing)
            }
            checkContinuity()
            if separator.failures == failuresBefore {
                // Both writers see the same ordered output. The retired one
                // is capped at the old boundary, the new one skips that tail.
                finishTail(block, elapsed: chunkSeconds)
                replay?.capture(block, elapsed: chunkSeconds)
            } else {
                retiring?.invalidateCapture()
                retiring = nil
                replay?.invalidateCapture()
            }
            let headroom = Double(outputRing.available) / rate
            let outStarted = clock.now
            replayRecovering.store(false, ordering: .releasing)
            if let fromModel {
                fromModel.process(block, into: outputRing)
            } else {
                outputRing.write(block)
            }
            let resampleOut = (clock.now - outStarted).seconds
            signposter.endInterval("chunk", signpost)
            let emitted = Double(block.first?.count ?? 0) / StreamingSeparator.sampleRate
            let record = ChunkRecord(
                time: Date(), emitted: emitted,
                backlog: Double(pendingBefore - streaming.plan.lookahead - streaming.plan.crossfade) / StreamingSeparator.sampleRate - emitted,
                headroom: headroom, resampleIn: resampleIn,
                prepare: timing.prepare, graph: timing.graph, gpu: timing.gpu, readback: timing.readback,
                assemble: elapsed.seconds - timing.total, resampleOut: resampleOut,
                total: resampleIn + elapsed.seconds + resampleOut,
                activeMemory: Memory.activeMemory, cacheMemory: Memory.cacheMemory, peakMemory: Memory.peakMemory,
                afterRestart: restarted, idleBefore: idleBefore, discardedChunks: discardedChunks,
                recoveryPriming: recoveryPriming, targetSeconds: targetSeconds)
            discardedChunks = 0
            restarted = false
            resampleIn = 0
            recordChunk(record)
            if train, inputActive.load(ordering: .relaxed), let policy {
                profiles?.record(seconds: chunkSeconds, key: profileKey, condition: policy.condition)
            }
        }
    }

    private func work(native separator: any NativeSeparator) throws {
        let modelRate = separator.sampleRate
        let blockSize = separator.blockSize
        let toModel = rate == modelRate ? nil : StreamResampler(from: rate, to: modelRate, channels: 2)
        let fromModel = rate == modelRate ? nil : StreamResampler(from: modelRate, to: rate, channels: slotCount * 2)
        if rate != modelRate && (toModel == nil || fromModel == nil) {
            throw NativeSeparatorFailure(operation: "\(separator.model.title) could not convert the output device’s sample rate.")
        }

        var input: [[Float]] = [[], []]
        var pendingLeft: [Float] = []
        var pendingRight: [Float] = []
        pendingLeft.reserveCapacity(blockSize * 8)
        pendingRight.reserveCapacity(blockSize * 8)
        var readHead = 0
        var flushes = flushRequests.load(ordering: .acquiring)
        var restarted = true
        let clock = ContinuousClock()

        while running.load(ordering: .acquiring) {
            let requested = flushRequests.load(ordering: .acquiring)
            if requested != flushes {
                flushes = requested
                inputRing.consume(inputRing.available)
                playbackBoundary.publish(output: outputRing.writePosition, consumed: inputRing.readPosition)
                try separator.reset()
                toModel?.reset()
                fromModel?.reset()
                pendingLeft.removeAll(keepingCapacity: true)
                pendingRight.removeAll(keepingCapacity: true)
                readHead = 0
                restarted = true
            }

            inputRing.readAll(into: &input)
            let inputStarted = clock.now
            if !input[0].isEmpty {
                let converted = toModel?.process(input) ?? input
                if !converted.isEmpty {
                    pendingLeft.append(contentsOf: converted[0])
                    pendingRight.append(contentsOf: converted[1])
                }
            }
            var resampleIn = (clock.now - inputStarted).seconds

            while readHead + blockSize <= pendingLeft.count,
                  running.load(ordering: .acquiring),
                  flushes == flushRequests.load(ordering: .acquiring) {
                let range = readHead..<(readHead + blockSize)
                let started = clock.now
                let block = try separator.process(left: pendingLeft[range], right: pendingRight[range])
                let modelTime = (clock.now - started).seconds
                readHead += blockSize
                chunkMilliseconds.store(Int(modelTime * 1000), ordering: .relaxed)

                guard running.load(ordering: .acquiring),
                      flushes == flushRequests.load(ordering: .acquiring) else { break }
                guard let first = block.first, !first.isEmpty else { continue }
                let headroom = Double(outputRing.available) / rate
                let outStarted = clock.now
                if let fromModel {
                    fromModel.process(block, into: outputRing)
                } else {
                    outputRing.write(block)
                }
                let resampleOut = (clock.now - outStarted).seconds
                recordChunk(ChunkRecord(
                    time: Date(), emitted: Double(first.count) / modelRate,
                    backlog: Double(pendingLeft.count - readHead) / modelRate, headroom: headroom,
                    resampleIn: resampleIn, prepare: 0, graph: 0, gpu: 0, native: modelTime, readback: 0,
                    assemble: 0, resampleOut: resampleOut, total: resampleIn + modelTime + resampleOut,
                    activeMemory: 0, cacheMemory: 0, peakMemory: 0, afterRestart: restarted))
                resampleIn = 0
                // A tiny partial tail when priming finishes (e.g. 2 samples) leaves the next full block
                // landing in a nearly empty ring; keep `afterRestart` until a real block lands.
                if first.count >= blockSize / 2 { restarted = false }
            }
            if readHead > 0 {
                if readHead == pendingLeft.count {
                    pendingLeft.removeAll(keepingCapacity: true)
                    pendingRight.removeAll(keepingCapacity: true)
                    readHead = 0
                } else if readHead >= blockSize * 4 {
                    pendingLeft.removeFirst(readHead)
                    pendingRight.removeFirst(readHead)
                    readHead = 0
                }
            }
            let queued = pendingLeft.count - readHead
            let timeout: Double
            if hold.load(ordering: .acquiring), inputRing.available == 0, queued < blockSize {
                timeout = 0.5
            } else if !inputActive.load(ordering: .relaxed), inputRing.available == 0, queued < blockSize {
                timeout = 0.08
            } else {
                let missing = Double(blockSize - queued) / modelRate - Double(inputRing.available) / rate
                timeout = min(max(missing, 0.002), 0.02)
            }
            _ = wake.wait(timeout: .now() + timeout)
        }
    }

    private func recordChunk(_ record: ChunkRecord) {
        chunkRecords.withLock { records in
            records.append(record)
            if records.count > 600 { records.removeFirst(records.count - 600) }
        }
    }

    // MARK: Real-time

    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    private static func nanos(_ ticks: UInt64) -> UInt64 { ticks * UInt64(timebase.numer) / UInt64(timebase.denom) }

    private func render(input: UnsafePointer<Float>?, stride: Int, output: UnsafeMutablePointer<AudioBufferList>, frames: Int) {
        let buffers = UnsafeMutableAudioBufferListPointer(output)
        for buffer in buffers { if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) } }
        guard frames > 0, frames <= Self.maxFrames else { return }
        let callbackStarted = mach_absolute_time()
        let cpuStarted = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        defer {
            let nanos = Int(Self.nanos(mach_absolute_time() - callbackStarted))
            if nanos > callbackPeakNanos.load(ordering: .relaxed) {
                callbackPeakNanos.store(nanos, ordering: .relaxed)
                callbackPeakCPUNanos.store(Int(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpuStarted), ordering: .relaxed)
            }
            if Double(nanos) > Double(frames) / rate * 1e9 { lateCallbacks.add(1, ordering: .relaxed) }
            callbackFrames.store(frames, ordering: .relaxed)
        }
        feed(input: input, stride: stride, frames: frames)
        if !handoffComplete, let old = outgoing {
            old.feed(input: input, stride: stride, frames: frames)
            // Account for padding on both workers before comparing their delays.
            applyPlaybackBoundary()
            old.applyPlaybackBoundary()
            // Match the two read cursors before fading. A cold lookup can
            // queue extra input while the previous mix keeps playing.
            if blendFrames == 0, !hold.load(ordering: .relaxed),
               replayDelay.load(ordering: .acquiring) == 0,
               old.replayDelay.load(ordering: .acquiring) == 0 {
                let delta = (inputRing.writePosition - playedFrames.load(ordering: .relaxed))
                    - (old.inputRing.writePosition - old.playedFrames.load(ordering: .relaxed))
                if delta >= 0 && outputRing.available >= delta + frames {
                    if delta > 0 {
                        outputRing.consume(delta)
                        playedFrames.add(delta, ordering: .relaxed)
                    }
                    // The stereo blend already ramps the incoming signal.
                    master = 1
                    mix(frames: frames)
                }
            } else {
                mix(frames: frames)
            }
            old.mix(frames: frames)
            if playing.load(ordering: .relaxed) && !hold.load(ordering: .relaxed) {
                let length = max(1, Int(rate * 0.030))
                for i in 0..<min(frames, length - blendFrames) {
                    let weight = Float(blendFrames + i + 1) / Float(length)
                    mixLeft[i] = old.mixLeft[i] * (1 - weight) + mixLeft[i] * weight
                    mixRight[i] = old.mixRight[i] * (1 - weight) + mixRight[i] * weight
                }
                blendFrames += frames
                if blendFrames >= length {
                    old.stopWorker()
                    blended.store(true, ordering: .releasing)
                }
            } else {
                mixLeft.update(from: old.mixLeft, count: frames)
                mixRight.update(from: old.mixRight, count: frames)
            }
        } else {
            mix(frames: frames)
        }
        if let recording {
            for i in 0..<frames { scratch[2 * i] = mixLeft[i]; scratch[2 * i + 1] = mixRight[i] }
            recording.write(interleaved: scratch, stride: 2, frames: frames)
        }
        if silenceOutput { return }
        // Write stereo to the first two channels the device offers.
        var channel = 0
        for buffer in buffers where channel < 2 {
            guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
            let width = Int(buffer.mNumberChannels)
            for c in 0..<width where channel < 2 {
                let source = channel == 0 ? mixLeft : mixRight
                for i in 0..<frames { data[i * width + c] = source[i] }
                channel += 1
            }
        }
        if channel == 1, let data = buffers.first?.mData?.assumingMemoryBound(to: Float.self) {
            // Mono device: fold the right channel in.
            for i in 0..<frames { data[i] = 0.5 * (mixLeft[i] + mixRight[i]) }
        }
    }

    /// Passes the tap's audio to the worker. The first moments of silence are held back, because a
    /// pause notification usually arrives just after the player goes quiet and that silence shouldn't
    /// end up in the pipeline. After that silence is fed, so the last notes leave the model's lookahead
    /// on time, until there's been enough to flush it; beyond that nothing is fed until sound returns.
    private func feed(input: UnsafePointer<Float>?, stride: Int, frames: Int) {
        var peak: Float = 0
        if let input { vDSP_maxmgv(input, 1, &peak, vDSP_Length(frames * stride)) }
        let drain = Int(Double(planLatency.load(ordering: .relaxed)) * rate / StreamingSeparator.sampleRate) + Int(rate * 0.1)
        if peak > 0 {
            if pendingSilence + frames > inputRing.space { inputLoss.add(1, ordering: .releasing) }
            if pendingSilence > 0 {
                inputRing.write(interleaved: nil, stride: 1, frames: pendingSilence)
                fedFrames.add(pendingSilence, ordering: .relaxed)
                pendingSilence = 0
            }
            inputRing.write(interleaved: input, stride: stride, frames: frames)
            fedFrames.add(frames, ordering: .relaxed)
            silentRun = 0
            inputActive.store(true, ordering: .relaxed)
            return
        }
        if hold.load(ordering: .relaxed) {
            pendingSilence = 0
            inputActive.store(false, ordering: .relaxed)
            return
        }
        guard silentRun < drain else {
            inputActive.store(false, ordering: .relaxed)
            return
        }
        silentRun += frames
        pendingSilence += frames
        if pendingSilence >= silenceBatch || silentRun >= drain {
            if pendingSilence > inputRing.space { inputLoss.add(1, ordering: .releasing) }
            inputRing.write(interleaved: nil, stride: 1, frames: pendingSilence)
            fedFrames.add(pendingSilence, ordering: .relaxed)
            pendingSilence = 0
        }
    }

    /// Start from silence at the chosen levels. Ramping from the previous mix
    /// would expose muted stems during the first callback after buffering.
    private func applyStartingGains() {
        for slot in 0..<slotCount {
            currentGains[slot] = Float(bitPattern: targetGainBits[slot].load(ordering: .relaxed))
        }
    }

    private func applyPlaybackBoundary() {
        guard let boundary = playbackBoundary.take() else { return }
        outputRing.discard(upTo: boundary.output)
        playedFrames.store(boundary.input, ordering: .relaxed)
        playing.store(false, ordering: .relaxed)
        outputState = .buffering
        marginBump = 0
        master = 0
    }

    private func mix(frames: Int) {
        var rendered = 0
        defer {
            continuity.record(requested: frames, rendered: rendered,
                              active: silentRun == 0 && inputActive.load(ordering: .relaxed),
                              held: hold.load(ordering: .relaxed))
            gapCount.store(continuity.interruptions, ordering: .relaxed)
            gapFrames.store(continuity.missingFrames, ordering: .relaxed)
        }
        // Never consume output published after a concurrent flush until the
        // matching input cursor has been applied.
        let end = outputRing.writePosition
        applyPlaybackBoundary()
        memset(mixLeft, 0, frames * MemoryLayout<Float>.size)
        memset(mixRight, 0, frames * MemoryLayout<Float>.size)

        let available = max(0, end - outputRing.readPosition)
        switch outputState {
        case .buffering:
            if available > 0 {
                if replayDelay.load(ordering: .acquiring) == 0 {
                    applyStartingGains()
                    outputState = .playing
                    break
                }
                outputState = .priming(elapsed: 0, initial: available)
            }
            playing.store(false, ordering: .relaxed)
            return
        case .priming(let elapsed, let initial):
            let replay = replayDelay.load(ordering: .acquiring)
            let delay = inputRing.writePosition - playedFrames.load(ordering: .relaxed)
            if LivePriming.shouldWait(elapsed: elapsed, delay: replay > 0 ? initial + elapsed : delay,
                                      available: available, step: planStep.load(ordering: .relaxed),
                                      target: liveTarget.load(ordering: .acquiring), bump: marginBump,
                                      replay: replay, active: silentRun == 0 && inputActive.load(ordering: .relaxed),
                                      rate: rate, capacity: outputRing.capacity) {
                outputState = .priming(elapsed: elapsed + frames, initial: initial)
                return
            }
            if replay >= 0 { applyStartingGains() }
            outputState = .playing
        case .playing:
            break
        }

        let held = hold.load(ordering: .relaxed)
        let goal: Float = held ? 0 : 1
        if held && master == 0 { return }
        playing.store(!held, ordering: .relaxed)

        let count = min(frames, available)
        let rampStep: Float = 1 / Float(rate * 0.012)
        let slots = slotCount
        let meterVisible = meteringEnabled.load(ordering: .relaxed)
        for slot in 0..<slots {
            let from = currentGains[slot]
            let to = Float(bitPattern: targetGainBits[slot].load(ordering: .relaxed))
            currentGains[slot] = to
            let activeSlot = from != 0 || to != 0
            guard activeSlot || meterVisible else { continue }
            var peak: Float = 0
            for side in 0..<2 {
                let source = outputRing.readSpan(channel: slot * 2 + side, frames: count, scratch: scratch)
                if meterVisible {
                    var level: Float = 0
                    vDSP_maxmgv(source, 1, &level, vDSP_Length(count))
                    peak = max(peak, level)
                }
                guard activeSlot else { continue }
                let destination = side == 0 ? mixLeft : mixRight
                // Ramp the gain across the buffer so fader moves never click.
                var start = from, step = count > 1 ? (to - from) / Float(count) : 0
                vDSP_vrampmuladd(source, 1, &start, &step, destination, 1, vDSP_Length(count))
            }
            if meterVisible && peak > 0 {
                recordMeterPeak(peak, forSlot: slot)
            }
        }
        // Master fade for hold/resume (skip per-sample work during steady-state unity playback).
        if master != goal {
            var m = master
            for i in 0..<count {
                m += m < goal ? min(rampStep, goal - m) : -min(rampStep, m - goal)
                mixLeft[i] *= m
                mixRight[i] *= m
            }
            master = m
        } else if master != 1 {
            var m = master
            vDSP_vsmul(mixLeft, 1, &m, mixLeft, 1, vDSP_Length(count))
            vDSP_vsmul(mixRight, 1, &m, mixRight, 1, vDSP_Length(count))
        }
        rendered = count
        outputRing.consume(count)
        playedFrames.add(count, ordering: .relaxed)

        // Drain verified audio before re-locking. Fade even when the last
        // verified sample lands exactly at the end of this callback.
        let recovery = count == available && replayRecovering.exchange(false, ordering: .acquiringAndReleasing)
        if count < frames || recovery {
            if count > 0 {
                // Smooth short fade-out so draining to silence (end-of-track or underrun) never clicks.
                let fade = min(count, max(1, Int(rate * 0.003)))
                let start = count - fade
                let scale = 1 / Float(fade)
                for i in 0..<fade {
                    let g = Float(fade - 1 - i) * scale
                    mixLeft[start + i] *= g
                    mixRight[start + i] *= g
                }
            }
            outputState = .buffering
            master = 0
            if recovery {
                recoveryCount.add(1, ordering: .relaxed)
            } else if silentRun == 0 {
                // Starved while the source is still playing: the model fell behind. Buffer a bit more.
                underrunCount.add(1, ordering: .relaxed)
                if replayDelay.load(ordering: .relaxed) < 0 {
                    let step = planStep.load(ordering: .relaxed)
                    marginBump = min(step, marginBump + step / 4)
                }
            }
        }
    }
}

#if PRISM_REPLAY
/// The worker owns inference and eviction. Readers of counters take a short
/// snapshot so a reload never holds a lock needed by the UI.
nonisolated final class ReplayResidentModel: StreamingChunkModel {
    private struct State: Sendable {
        var loaded: (any StreamingChunkModel)?
        var timing: ChunkSeparator.Timing
        var seconds = 0.0
        var failures = 0
    }
    private let state: Mutex<State>
    private let model: SeparationModel
    let stemNames: [String]
    let weightsDigest: String?
    init(_ loaded: any StreamingChunkModel, model: SeparationModel) {
        // Hash once per loaded model, not once per tap or first eligible song.
        weightsDigest = try? ModelLocation.sha256(of: model == .roformer ? ModelLocation.sw : ModelLocation.hq3)
        stemNames = loaded.stemNames
        self.model = model
        state = Mutex(State(loaded: loaded, timing: loaded.lastTiming))
    }
    var lastTiming: ChunkSeparator.Timing { state.withLock { $0.loaded?.lastTiming ?? $0.timing } }
    var cumulativeGPUSeconds: Double { state.withLock { $0.seconds + ($0.loaded?.cumulativeGPUSeconds ?? 0) } }
    var failures: Int { state.withLock { $0.failures + ($0.loaded?.failures ?? 0) } }
    var isResident: Bool { state.withLock { $0.loaded != nil } }
    func releaseCache() { Memory.clearCache() }

    private static let retirement = DispatchQueue(label: "Prism.replay.retire", qos: .utility)
    private final class Retired: Sendable {
        let value: Mutex<(any StreamingChunkModel)?>
        init(_ model: any StreamingChunkModel) { value = Mutex(model) }
    }
    func evict() {
        // Transfer the last reference off the playback worker before freeing
        // MLX allocations. Synchronous destruction can exhaust the replay buffer.
        let retired = state.withLock { current -> Retired? in
            guard let loaded = current.loaded else { return nil }
            current.timing = loaded.lastTiming
            current.seconds += loaded.cumulativeGPUSeconds
            current.failures += loaded.failures
            current.loaded = nil
            return Retired(loaded)
        }
        guard let retired else { return }
        Self.retirement.async {
            // Empty the box here even if the submitting worker still holds it.
            retired.value.withLock { $0 = nil }
            Memory.clearCache()
        }
    }
    fileprivate func ensureLoaded() throws -> any StreamingChunkModel {
        if let loaded = state.withLock({ $0.loaded }) { return loaded }
        let separator: any StreamingChunkModel
        if model == .instHQ3 {
            try ModelLocation.validateHQ3(at: ModelLocation.hq3)
            separator = try InstHQ3ChunkSeparator(weights: ModelLocation.hq3, precision: .float32)
        } else {
            if let weightsDigest, try ModelLocation.sha256(of: ModelLocation.sw) != weightsDigest {
                throw ReplayError.invalid
            }
            separator = try ChunkSeparator(weights: ModelLocation.sw, precision: .bfloat16)
        }
        state.withLock { $0.loaded = separator }
        return separator
    }
    func separate(left: UnsafePointer<Float>, right: UnsafePointer<Float>, count: Int, output: Range<Int>?) -> [Float] {
        do {
            let separator = try ensureLoaded()
            return separator.separate(left: left, right: right, count: count, output: output)
        } catch {
            state.withLock { $0.failures += 1 }
            return Array(repeating: 0, count: (output?.count ?? count) * stemNames.count * 2)
        }
    }
}
#endif
