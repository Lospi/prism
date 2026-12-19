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
    private let discardTarget = Atomic<Int>(-1)
    private let planRequest = Mutex<StreamingPlan?>(nil)
    private let running = Atomic<Bool>(true)
    private let failure = Mutex<String?>(nil)
    /// Wakes the worker early for a flush, a mode change, stop, or hold release.
    private let wake = DispatchSemaphore(value: 0)
    private let workerCompletion = DispatchGroup()
    /// Notifies the owner immediately when the worker records a fatal error.
    var onFailure: (@Sendable (String) -> Void)?

    // Statistics.
    #if PRISM_PLAYER_PROBE
    var droppedInputFrames: Int { fedFrames.load(ordering: .acquiring) - inputRing.writePosition }
    #endif
    private let fedFrames = Atomic<Int>(0)
    private let playedFrames = Atomic<Int>(0)
    private let underrunCount = Atomic<Int>(0)
    private let chunkMilliseconds = Atomic<Int>(0)
    private let inputActive = Atomic<Bool>(false)
    private let playing = Atomic<Bool>(false)
    private let currentPlan: Mutex<StreamingPlan>
    /// The plan's latency in model samples, for the real-time thread.
    private let planLatency: Atomic<Int>
    /// The plan's step in device frames: the most compute headroom worth buffering.
    private let planStep: Atomic<Int>
    /// Smoothed chunk wall time in device frames, so priming protects chunk #2 when the GPU runs slower than `plan.step`.
    private let expectedChunkFrames = Atomic<Int>(0)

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
        case priming(delay: Int, grace: Int, reserve: Int)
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
    private let memoryWarning = Atomic(false)
    func requestReplayEviction() {
        memoryWarning.store(true, ordering: .releasing)
        wake.signal()
    }
    #endif

    var transitionFrom: String?
    private let replaySource: String?
    init(tap: any EngineTap, backend: Backend, replaySource: String? = nil) {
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
        inputRing = RingBuffer(channels: 2, capacity: Int(rate * ringSeconds.input))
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
    var outputDeviceName: String { tap.outputDeviceName }
    var outputDeviceID: AudioObjectID { tap.outputDeviceID }
    var stepSeconds: Double {
        if isNative { return backend.stepSeconds }
        return Double(currentPlan.withLock { $0.step }) / StreamingSeparator.sampleRate
    }
    var cumulativeGPUSeconds: Double { backend.cumulativeGPUSeconds }

    // MARK: Lifecycle

    func start() throws {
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
        do {
            try tap.start { [unowned self] input, stride, output, frames in
                self.render(input: input, stride: stride, output: output, frames: frames)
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
        let wasHeld = hold.exchange(value, ordering: .acquiringAndReleasing)
        if wasHeld && !value { wake.signal() }
    }

    /// Drops everything in flight (a new track or a seek).
    func flush() { flushRequests.add(1, ordering: .releasing); wake.signal() }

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
        let latency = Double(fedFrames.load(ordering: .relaxed) - playedFrames.load(ordering: .relaxed)) / rate
        let isHeld = hold.load(ordering: .relaxed)
        return Stats(latency: max(latency, 0), chunkMilliseconds: ms,
                     load: Double(ms) / 1000 / max(stepSeconds, 1e-6),
                     underruns: underrunCount.load(ordering: .relaxed),
                     receivingAudio: inputActive.load(ordering: .relaxed) && !isHeld,
                     playing: playing.load(ordering: .relaxed), held: isHeld, plan: plan)
    }

    // MARK: Worker

    private func work(separator: any StreamingChunkModel, plan initial: StreamingPlan) {
        var streaming = StreamingSeparator(separator: separator, plan: initial)
        var replay: ReplayPipeline?
        #if PRISM_REPLAY
        replay = fixturePipeline
        #endif
        // The first device callback can begin anywhere inside the HAL buffer.
        // Keep its arbitrary zero padding out of the sample-rate converter so
        // repeated starts have the same phase at the first audible sample.
        let serviceInput = replaySource == "com.apple.Music" || replaySource == "com.spotify.client"
        var awaitingSignal = ReplayControl.available && serviceInput
        var requestedReplay: ReplayIntent?
        #if PRISM_REPLAY
        // The resident model is prepared before playback, off the audio worker.
        var digest = (separator as? ReplayResidentModel)?.weightsDigest
        #else
        var digest: String?
        #endif
        func resetReplay() {
            replay?.finishListening { saved in
                if saved { Task { @MainActor in ReplayControl.shared.refresh() } }
            }
            replay?.invalidateCapture()
            replay = nil
            requestedReplay = nil
            replayRecovering.store(false, ordering: .releasing)
            replayDelay.store(-1, ordering: .releasing)
        }
        defer { resetReplay() }
        let toModel = rate == StreamingSeparator.sampleRate ? nil
            : StreamResampler(from: rate, to: StreamingSeparator.sampleRate, channels: 2)
        let fromModel = rate == StreamingSeparator.sampleRate ? nil
            : StreamResampler(from: StreamingSeparator.sampleRate, to: rate, channels: slotCount * 2)
        var input: [[Float]] = [[], []]
        var flushes = flushRequests.load(ordering: .acquiring)
        let clock = ContinuousClock()
        var idleSince = clock.now
        var cacheCleared = false
        var resampleIn = 0.0

        var failedInARow = 0
        var restarted = true
        var smoothedChunkSeconds = separator.lastTiming.total
        var hasLiveTiming = false
        func updateAdaptiveFloor() {
            let plan = streaming.plan
            let planSeconds = Double(plan.step) / StreamingSeparator.sampleRate
            streaming.minimumStep = hasLiveTiming && smoothedChunkSeconds > planSeconds * 1.05
                ? Int((smoothedChunkSeconds * 1.05 * StreamingSeparator.sampleRate).rounded()) : 0
            // Silence must drain enough input to complete a chunk at the current step.
            planLatency.store(streaming.requiredPending, ordering: .relaxed)
            expectedChunkFrames.store(Int((smoothedChunkSeconds * rate).rounded()), ordering: .relaxed)
        }
        updateAdaptiveFloor()
        func restart() {
            resetReplay()
            restarted = true
            awaitingSignal = ReplayControl.available && serviceInput
            streaming.reset()
            toModel?.reset()
            fromModel?.reset()
            inputRing.consume(inputRing.available)
            discardTarget.store(outputRing.writePosition, ordering: .releasing)
        }

        while running.load(ordering: .acquiring) {
            if let plan = planRequest.withLock({ request -> StreamingPlan? in defer { request = nil }; return request }) {
                streaming = StreamingSeparator(separator: separator, plan: plan)
                updateAdaptiveFloor()
                currentPlan.withLock { $0 = plan }
                planStep.store(Int(Double(plan.step) * rate / StreamingSeparator.sampleRate), ordering: .relaxed)
                restart()
            }
            let requested = flushRequests.load(ordering: .acquiring)
            if requested != flushes {
                flushes = requested
                restart()
            }

            if let requestedReplay, ReplayControl.intent.withLock({ $0 }) != requestedReplay {
                if let tail = replay?.takeUnverifiedInput() {
                    streaming.append(left: tail[0], right: tail[1])
                }
                resetReplay()
            }
            inputRing.readAll(into: &input)
            let resampleStarted = clock.now
            if awaitingSignal && !input[0].isEmpty {
                let skipped = StreamResampler.trimStartupPadding(&input)
                awaitingSignal = input[0].isEmpty
                #if PRISM_PLAYER_PROBE
                print("SyncDiag device padding", skipped, "rate", rate)
                #else
                _ = skipped
                #endif
            }
            if !input[0].isEmpty {
                let converted = toModel?.process(input) ?? input
                if let left = converted.first, !left.isEmpty {
                    if ReplayControl.available {
                        let intent = ReplayControl.intent.withLock { $0 }
                        if intent != requestedReplay {
                            if let tail = replay?.takeUnverifiedInput() {
                                streaming.append(left: tail[0], right: tail[1])
                            }
                            resetReplay()
                            requestedReplay = intent
                            // A natural segue may still have unprocessed audio. Preserve that tail.
                            if let intent, intent.source == replaySource, intent.model == backend.model.rawValue {
                                if digest == nil {
                                    let file = backend.model == .roformer ? ModelLocation.sw : ModelLocation.hq3
                                    digest = try? ModelLocation.sha256(of: file)
                                }
                                if let digest {
                                    // Only actual rendered intervals are retained. Exclude the old
                                    // track's unprocessed tail when a notification precedes a segue.
                                    replay = try? ReplayPipeline(intent: intent, weights: digest,
                                                                 channels: stemNames.count * 2, verifiedStart: false,
                                                                 previousFrames: streaming.pending, transitionFrom: transitionFrom,
                                                                 listening: { ReplayControl.intent.withLock { $0 == intent } })
                                    transitionFrom = nil
                                }
                            }
                        }
                    }
                    let wasCached = replay?.isCached == true
                    let route = replay?.accept(converted) ?? .live(converted)
                    if wasCached && replay?.isCached == false { replayRecovering.store(true, ordering: .releasing) }
                    switch route {
                    case .collecting: break
                    case .cached(let block):
                        guard flushRequests.load(ordering: .acquiring) == flushes else { continue }
                        let delay = replay?.intent.continuous == true
                            ? Int(Double(streaming.requiredPending) * rate / StreamingSeparator.sampleRate) : 0
                        replayRecovering.store(false, ordering: .releasing)
                        replayDelay.store(delay, ordering: .releasing)
                        if let fromModel { fromModel.process(block, into: outputRing) }
                        else { outputRing.write(block) }
                    case .live(let samples):
                        replayDelay.store(-1, ordering: .releasing)
                        streaming.append(left: samples[0], right: samples[1])
                    }
                }
                resampleIn += (clock.now - resampleStarted).seconds
            }
            #if PRISM_REPLAY
            let pressured = memoryWarning.exchange(false, ordering: .acquiringAndReleasing)
            if let replay, replay.isCached, let resident = separator as? ReplayResidentModel,
               resident.isResident {
                let minutes = min(60, max(0, replay.intent.idleMinutes))
                if pressured || (minutes > 0 && clock.now - idleSince >= .seconds(minutes * 60)) {
                    resident.evict()
                }
            }
            #endif
            guard streaming.canProcess else {
                if !cacheCleared, clock.now - idleSince > .seconds(20) {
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
            let pendingBefore = streaming.pending
            Memory.peakMemory = 0
            let signpost = signposter.beginInterval("chunk")
            let started = clock.now
            let failuresBefore = separator.failures
            let block = streaming.process()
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
            // Fast-rise, slow-decay EMA so priming and the step floor adapt immediately to slow GPUs
            // BEFORE chunk #0 enters the output ring and starts priming.
            if separator.failures == failuresBefore {
                if hasLiveTiming {
                    let alpha = chunkSeconds > smoothedChunkSeconds ? 0.45 : 0.15
                    smoothedChunkSeconds += (chunkSeconds - smoothedChunkSeconds) * alpha
                } else {
                    // The warm-up includes shader compilation. Replace it with the first live timing.
                    smoothedChunkSeconds = chunkSeconds
                    hasLiveTiming = true
                }
                updateAdaptiveFloor()
            }
            idleSince = clock.now
            cacheCleared = false
            // A flush that arrived mid-chunk makes this block stale.
            guard flushRequests.load(ordering: .acquiring) == flushes else { signposter.endInterval("chunk", signpost); continue }
            if separator.failures == failuresBefore { replay?.capture(block, elapsed: chunkSeconds) }
            else { replay?.invalidateCapture() }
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
                afterRestart: restarted)
            restarted = false
            resampleIn = 0
            recordChunk(record)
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
                discardTarget.store(outputRing.writePosition, ordering: .releasing)
                inputRing.consume(inputRing.available)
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
        mix(frames: frames)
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
            inputRing.write(interleaved: nil, stride: 1, frames: pendingSilence)
            fedFrames.add(pendingSilence, ordering: .relaxed)
            pendingSilence = 0
        }
    }

    /// Wait until the next chunk should arrive before the current buffer empties. Keep the
    /// original half-step cushion and grow it after underruns to absorb GPU timing variation.
    private func primingMargin(bufferedFrames: Int, expectedChunkFrames: Int) -> Int {
        let step = planStep.load(ordering: .relaxed)
        let cushion = Int(rate * 0.25)
        let base = max(cushion, step / 2)
        // Native backends have no chunk-time estimate and use the fixed buffer step.
        guard expectedChunkFrames > 0 else { return min(base + marginBump, step) }
        // If one chunk takes longer than `step`, hold playback long enough for chunk #2 to land
        // before chunk #1 runs dry (plus a 250 ms cushion).
        let overrun = max(0, expectedChunkFrames - bufferedFrames + cushion)
        let ceiling = max(step, overrun + step / 2)
        return min(max(base, overrun) + marginBump, ceiling)
    }

    /// Start from silence at the chosen levels. Ramping from the previous mix
    /// would expose muted stems during the first callback after buffering.
    private func applyStartingGains() {
        for slot in 0..<slotCount {
            currentGains[slot] = Float(bitPattern: targetGainBits[slot].load(ordering: .relaxed))
        }
    }

    private func mix(frames: Int) {
        let target = discardTarget.exchange(-1, ordering: .acquiring)
        if target >= 0 {
            outputRing.discard(upTo: target)
            // Discarded audio will never play; count it as gone so the reported delay stays true.
            playedFrames.store(fedFrames.load(ordering: .relaxed), ordering: .relaxed)
            outputState = .buffering
            master = 0
        }
        memset(mixLeft, 0, frames * MemoryLayout<Float>.size)
        memset(mixRight, 0, frames * MemoryLayout<Float>.size)

        let available = outputRing.available
        switch outputState {
        case .buffering:
            if available > 0 {
                let expected = expectedChunkFrames.load(ordering: .relaxed)
                let replayFrames = replayDelay.load(ordering: .acquiring)
                if replayFrames == 0 {
                    applyStartingGains()
                    outputState = .playing
                    break
                }
                let delay = primingMargin(bufferedFrames: available, expectedChunkFrames: expected)
                    + max(0, replayFrames - available)
                // Near saturation the first chunk can cover the estimated GPU
                // time but not the wait for fresh input and a slower second
                // inference. Let the ring actually fill past a step in that
                // case. The grace runs concurrently with production and ends
                // as soon as enough audio arrives. Never wait on a short tail.
                let step = planStep.load(ordering: .relaxed)
                let busy = replayFrames < 0 && expected > step / 2
                let reserve = busy ? max(step, expected) + min(step / 2, Int(rate * 0.25)) : 0
                let grace = busy ? max(step, expected / 2) : expected / 2
                outputState = .priming(delay: delay, grace: grace, reserve: reserve)
            }
            playing.store(false, ordering: .relaxed)
            return
        case .priming(let delay, let grace, let reserve):
            if delay > frames {
                outputState = .priming(delay: delay - frames, grace: grace, reserve: reserve)
            } else if grace > frames, inputActive.load(ordering: .relaxed),
                      available < max(silentRun == 0 ? reserve : 0, expectedChunkFrames.load(ordering: .relaxed)) {
                outputState = .priming(delay: 0, grace: grace - frames, reserve: reserve)
            } else {
                if replayDelay.load(ordering: .acquiring) >= 0 { applyStartingGains() }
                outputState = .playing
            }
            return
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
                marginBump += planStep.load(ordering: .relaxed) / 4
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
    func separate(left: UnsafePointer<Float>, right: UnsafePointer<Float>, count: Int, output: Range<Int>?) -> [Float] {
        do {
            let separator: any StreamingChunkModel
            if let loaded = state.withLock({ $0.loaded }) {
                separator = loaded
            } else {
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
            }
            return separator.separate(left: left, right: right, count: count, output: output)
        } catch {
            state.withLock { $0.failures += 1 }
            return Array(repeating: 0, count: (output?.count ?? count) * stemNames.count * 2)
        }
    }
}
#endif
