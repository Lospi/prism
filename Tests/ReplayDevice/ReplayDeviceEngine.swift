import Accelerate
import AudioToolbox
import Foundation
import Synchronization

/// Lock-free synthetic interleaved stereo source read by the real-time HAL IOProc thread.
/// Pre-allocated before `start()`, so the audio callback never allocates or locks.
nonisolated final class SyntheticFeed: @unchecked Sendable {
    let sampleRate: Double
    let frames: Int
    private let primary: UnsafeMutablePointer<Float>
    private let foreign: UnsafeMutablePointer<Float>?
    private let foreignFrames: Int

    private let cursor = Atomic<Int>(0)
    private let fedTotal = Atomic<Int>(0)
    private let seekRequest = Atomic<Int>(-1)
    private let useForeign = Atomic<Bool>(false)
    private let silent = Atomic<Bool>(false)

    init(left: [Float], right: [Float], sampleRate: Double, foreign: [[Float]]? = nil) {
        precondition(left.count == right.count)
        self.sampleRate = sampleRate
        self.frames = left.count
        primary = .allocate(capacity: max(1, frames * 2))
        for i in 0..<frames {
            primary[2 * i] = left[i]
            primary[2 * i + 1] = right[i]
        }
        if let foreign, foreign.count == 2, foreign[0].count == foreign[1].count, !foreign[0].isEmpty {
            foreignFrames = foreign[0].count
            let ptr = UnsafeMutablePointer<Float>.allocate(capacity: foreignFrames * 2)
            for i in 0..<foreignFrames {
                ptr[2 * i] = foreign[0][i]
                ptr[2 * i + 1] = foreign[1][i]
            }
            self.foreign = ptr
        } else {
            self.foreign = nil
            self.foreignFrames = 0
        }
    }

    deinit {
        primary.deallocate()
        foreign?.deallocate()
    }

    var currentFrame: Int { cursor.load(ordering: .acquiring) }
    var totalFedFrames: Int { fedTotal.load(ordering: .acquiring) }
    var finished: Bool { cursor.load(ordering: .acquiring) >= frames && !useForeign.load(ordering: .acquiring) }

    func seek(to frame: Int) {
        seekRequest.store(max(0, min(frames, frame)), ordering: .releasing)
    }

    func switchToForeign(_ enabled: Bool) {
        useForeign.store(enabled, ordering: .releasing)
        if enabled { seekRequest.store(0, ordering: .releasing) }
    }

    func setSilent(_ enabled: Bool) {
        silent.store(enabled, ordering: .releasing)
    }

    /// Real-time thread: fills `destination` with `count` interleaved stereo frames.
    func next(into destination: UnsafeMutablePointer<Float>, frames count: Int) {
        let seek = seekRequest.exchange(-1, ordering: .acquiring)
        var pos = seek >= 0 ? seek : cursor.load(ordering: .relaxed)

        if silent.load(ordering: .relaxed) {
            memset(destination, 0, count * 2 * MemoryLayout<Float>.size)
            fedTotal.add(count, ordering: .relaxed)
            return
        }

        let foreignMode = useForeign.load(ordering: .relaxed) && foreign != nil
        let limit = foreignMode ? foreignFrames : frames
        let src = foreignMode ? foreign! : primary

        let available = max(0, min(count, limit - pos))
        if available > 0 {
            destination.update(from: src + pos * 2, count: available * 2)
        }
        if available < count {
            memset(destination + available * 2, 0, (count - available) * 2 * MemoryLayout<Float>.size)
        }
        pos = min(limit, pos + available)
        cursor.store(pos, ordering: .releasing)
        fedTotal.add(count, ordering: .relaxed)
    }
}

/// Worker-side replay telemetry collected during a physical output device run.
nonisolated struct WorkerMetrics: Sendable {
    let collectingCalls: Int
    let cachedBlocks: Int
    let cachedModelFrames: Int
    let liveFallbackCalls: Int
    let liveFallbackModelFrames: Int
    let acceptP50Ms: Double
    let acceptP95Ms: Double
    let acceptMaxMs: Double
    let resampleOutMaxMs: Double
    let minHeadroomAfterFirstMs: Double
    let p50HeadroomAfterFirstMs: Double
    let workerCPUSecs: Double
    let routeTransitions: [String]
}

/// Standalone mirror of `LiveEngine`'s replay worker + real-time mixer, driven by
/// `PhysicalOutputDevice` (always silent on hardware) and production `RingBuffer`,
/// `StreamResampler`, and `ReplayPipeline`.
nonisolated final class ReplayDeviceEngine: @unchecked Sendable {
    let stemNames: [String]
    var slotCount: Int { stemNames.count + 1 }
    let rate: Double

    private let device: PhysicalOutputDevice
    private let feedSource: SyntheticFeed
    private let pipeline: ReplayPipeline
    private let inputRing: RingBuffer
    private let outputRing: RingBuffer
    private let silenceBatch: Int

    // Plan timing constants matching `LatencyMode.responsive.plan` (44.1 kHz).
    private static let modelRate = Double(ReplayIndex.rate)
    private let requiredPendingModelFrames: Int
    private let planStepDeviceFrames: Int

    // Lock-free atomic state shared between test driver, worker, and RT thread.
    private let replayDelay = Atomic<Int>(-1)
    private let replayRecovering = Atomic(false)
    private let recoveryCount = Atomic(0)
    private let recoveryStart = Atomic(-1)
    private let recoveryEnd = Atomic(-1)
    var recoveryGap: Int {
        let end = recoveryEnd.load(ordering: .relaxed)
        return end < 0 ? -1 : end - recoveryStart.load(ordering: .relaxed)
    }
    var replayRecoveries: Int { recoveryCount.load(ordering: .relaxed) }
    private let targetGainBits: UnsafeMutablePointer<Atomic<UInt32>>
    private let currentGains: UnsafeMutablePointer<Float>
    private let meterBits: UnsafeMutablePointer<Atomic<UInt32>>
    private let meteringEnabled = Atomic<Bool>(true)
    private let hold = Atomic<Bool>(false)
    private let verifyResume = Atomic(false)
    private let flushRequests = Atomic<Int>(0)
    private let discardTarget = Atomic<Int>(-1)
    private let running = Atomic<Bool>(true)
    private let wake = DispatchSemaphore(value: 0)
    private let workerCompletion = DispatchGroup()

    private let fedFrames = Atomic<Int>(0)
    private let playedFrames = Atomic<Int>(0)
    private let underrunCount = Atomic<Int>(0)
    private let firstUnderrunFrame = Atomic<Int>(-1)
    private let inputActive = Atomic<Bool>(false)
    private let playing = Atomic<Bool>(false)
    private let firstOutputFrame = Atomic<Int>(-1)
    private let renderedFrames = Atomic<Int>(0)

    // RT thread private state.
    private enum OutputState {
        case buffering
        case priming(delay: Int, grace: Int)
        case playing
    }
    private var outputState = OutputState.buffering
    private var master: Float = 0
    private var silentRun = 0
    private var pendingSilence = 0
    private var marginBump = 0
    private let feedScratch: UnsafeMutablePointer<Float>
    private let mixLeft: UnsafeMutablePointer<Float>
    private let mixRight: UnsafeMutablePointer<Float>
    private let scratch: UnsafeMutablePointer<Float>
    private static let maxFrames = 8_192

    // Worker telemetry (written only by worker, read only after `waitForWorker()`).
    private var collectingCalls = 0
    private var cachedBlocks = 0
    private var cachedModelFrames = 0
    private var liveFallbackCalls = 0
    private var liveFallbackModelFrames = 0
    private var acceptTimesMs: [Double] = []
    private var resampleOutTimesMs: [Double] = []
    private var headroomAfterFirstMs: [Double] = []
    private var workerCPUSecs = 0.0
    private var routeTransitions: [String] = []
    private var lastRouteKind = ""
    private let liveFallbackSamples = Mutex<[[Float]]>([[], []])

    /// Optional recording ring for offline sample verification (still silent on hardware).
    var recording: RingBuffer?

    init(
        device: PhysicalOutputDevice,
        feedSource: SyntheticFeed,
        pipeline: ReplayPipeline,
        stemNames: [String] = ["vocals", "drums", "bass", "other"],
        responsiveStepSeconds: Double = 1.0,
        responsiveLookaheadSeconds: Double = 0.5,
        responsiveCrossfadeSeconds: Double = 0.05
    ) {
        self.device = device
        self.feedSource = feedSource
        self.pipeline = pipeline
        self.stemNames = stemNames
        self.rate = device.sampleRate
        self.silenceBatch = Int(rate * 0.15)
        let slots = stemNames.count + 1
        self.requiredPendingModelFrames = Int((responsiveStepSeconds + responsiveLookaheadSeconds + responsiveCrossfadeSeconds) * Self.modelRate)
        self.planStepDeviceFrames = Int(responsiveStepSeconds * rate)

        inputRing = RingBuffer(channels: 2, capacity: Int(rate * 14))
        outputRing = RingBuffer(channels: slots * 2, capacity: Int(rate * 16))
        targetGainBits = .allocate(capacity: slots)
        currentGains = .allocate(capacity: slots)
        meterBits = .allocate(capacity: slots)
        for slot in 0..<slots {
            let initialGain: Float = slot == slots - 1 ? 0 : 1
            (targetGainBits + slot).initialize(to: Atomic(initialGain.bitPattern))
            currentGains[slot] = initialGain
            (meterBits + slot).initialize(to: Atomic(0))
        }
        feedScratch = .allocate(capacity: Self.maxFrames * 2)
        feedScratch.initialize(repeating: 0, count: Self.maxFrames * 2)
        mixLeft = .allocate(capacity: Self.maxFrames)
        mixLeft.initialize(repeating: 0, count: Self.maxFrames)
        mixRight = .allocate(capacity: Self.maxFrames)
        mixRight.initialize(repeating: 0, count: Self.maxFrames)
        scratch = .allocate(capacity: Self.maxFrames * 2)
        scratch.initialize(repeating: 0, count: Self.maxFrames * 2)
    }

    deinit {
        let slots = slotCount
        targetGainBits.deinitialize(count: slots)
        targetGainBits.deallocate()
        currentGains.deallocate()
        meterBits.deinitialize(count: slots)
        meterBits.deallocate()
        feedScratch.deallocate()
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

    func setHold(_ value: Bool) {
        let wasHeld = hold.exchange(value, ordering: .acquiringAndReleasing)
        if wasHeld && !value {
            verifyResume.store(true, ordering: .releasing)
            wake.signal()
        }
    }

    func flush() {
        flushRequests.add(1, ordering: .releasing)
        wake.signal()
    }

    var underruns: Int { underrunCount.load(ordering: .relaxed) }
    var firstUnderrunAtFrame: Int? {
        let f = firstUnderrunFrame.load(ordering: .acquiring)
        return f >= 0 ? f : nil
    }
    var startupFrame: Int? {
        let f = firstOutputFrame.load(ordering: .acquiring)
        return f >= 0 ? f : nil
    }
    var totalRenderedFrames: Int { renderedFrames.load(ordering: .acquiring) }
    var totalPlayedFrames: Int { playedFrames.load(ordering: .acquiring) }
    var isPlaying: Bool { playing.load(ordering: .relaxed) }
    var reportedLatencySeconds: Double {
        max(0, Double(fedFrames.load(ordering: .relaxed) - playedFrames.load(ordering: .relaxed)) / rate)
    }

    func capturedLiveFallbackSamples() -> [[Float]] {
        liveFallbackSamples.withLock { $0 }
    }

    func start() throws {
        running.store(true, ordering: .releasing)
        let retained = Unmanaged.passRetained(self)
        workerCompletion.enter()
        let thread = Thread {
            let engine = retained.takeRetainedValue()
            defer { engine.workerCompletion.leave() }
            engine.work()
        }
        thread.name = "Prism replay device worker"
        thread.qualityOfService = .userInteractive
        thread.start()

        do {
            try device.start { [unowned self] frames in
                self.render(frames: frames)
            }
        } catch {
            stop()
            waitForWorker()
            throw error
        }
    }

    func stop() {
        device.stop()
        running.store(false, ordering: .releasing)
        wake.signal()
    }

    func waitForWorker() {
        workerCompletion.wait()
    }

    func workerMetrics() -> WorkerMetrics {
        let sortedAccept = acceptTimesMs.sorted()
        let sortedHeadroom = headroomAfterFirstMs.sorted()
        func pct(_ s: [Double], _ p: Double) -> Double {
            guard !s.isEmpty else { return 0 }
            let i = min(s.count - 1, max(0, Int((Double(s.count - 1) * p).rounded())))
            return s[i]
        }
        return WorkerMetrics(
            collectingCalls: collectingCalls,
            cachedBlocks: cachedBlocks,
            cachedModelFrames: cachedModelFrames,
            liveFallbackCalls: liveFallbackCalls,
            liveFallbackModelFrames: liveFallbackModelFrames,
            acceptP50Ms: pct(sortedAccept, 0.50),
            acceptP95Ms: pct(sortedAccept, 0.95),
            acceptMaxMs: sortedAccept.last ?? 0,
            resampleOutMaxMs: resampleOutTimesMs.max() ?? 0,
            minHeadroomAfterFirstMs: sortedHeadroom.first ?? 0,
            p50HeadroomAfterFirstMs: pct(sortedHeadroom, 0.50),
            workerCPUSecs: workerCPUSecs,
            routeTransitions: routeTransitions
        )
    }

    // MARK: Worker (mirrors LiveEngine.work replay path)

    private func work() {
        let cpuStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        defer {
            workerCPUSecs = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) &- cpuStart) / 1e9
        }
        let toModel = rate == Self.modelRate ? nil
            : StreamResampler(from: rate, to: Self.modelRate, channels: 2)
        let fromModel = rate == Self.modelRate ? nil
            : StreamResampler(from: Self.modelRate, to: rate, channels: slotCount * 2)
        var input: [[Float]] = [[], []]
        var flushes = flushRequests.load(ordering: .acquiring)
        let clock = ContinuousClock()

        while running.load(ordering: .acquiring) {
            let requested = flushRequests.load(ordering: .acquiring)
            if requested != flushes {
                flushes = requested
                toModel?.reset()
                fromModel?.reset()
                inputRing.consume(inputRing.available)
                discardTarget.store(outputRing.writePosition, ordering: .releasing)
            }

            inputRing.readAll(into: &input)
            if !input[0].isEmpty {
                let converted = toModel?.process(input) ?? input
                if let left = converted.first, !left.isEmpty {
                    let t0 = clock.now
                    let wasCached = pipeline.isCached
                    if verifyResume.exchange(false, ordering: .acquiringAndReleasing) {
                        pipeline.requirePositionCheck()
                    }
                    let route = pipeline.accept(converted)
                    if wasCached && !pipeline.isCached { replayRecovering.store(true, ordering: .releasing) }
                    let acceptMs = (clock.now - t0).seconds * 1000
                    acceptTimesMs.append(acceptMs)

                    switch route {
                    case .collecting:
                        collectingCalls += 1
                        let kind = pipeline.isCached ? "collecting(locked)" : "collecting(unlocked)"
                        if kind != lastRouteKind {
                            lastRouteKind = kind
                            routeTransitions.append("\(kind)@cached=\(cachedBlocks),modelFrames=\(cachedModelFrames)")
                        }
                    case .cached(let block):
                        if lastRouteKind != "cached" {
                            lastRouteKind = "cached"
                            routeTransitions.append("cached@block=\(cachedBlocks),n=\(block[0].count),total=\(cachedModelFrames)")
                        }
                        guard flushRequests.load(ordering: .acquiring) == flushes else { continue }
                        let delay = pipeline.intent.continuous
                            ? Int(Double(requiredPendingModelFrames) * rate / Self.modelRate) : 0
                        replayRecovering.store(false, ordering: .releasing)
                        replayDelay.store(delay, ordering: .releasing)
                        if cachedBlocks > 0 {
                            headroomAfterFirstMs.append(Double(outputRing.available) / rate * 1000)
                        }
                        let outStart = clock.now
                        if let fromModel { fromModel.process(block, into: outputRing) }
                        else { outputRing.write(block) }
                        resampleOutTimesMs.append((clock.now - outStart).seconds * 1000)
                        cachedBlocks += 1
                        cachedModelFrames += block[0].count
                    case .live(let samples):
                        // SyntheticFeed pads the rest of the final device callback.
                        if feedSource.finished && cachedModelFrames >= pipeline.intent.frames { continue }
                        if lastRouteKind != "live" {
                            lastRouteKind = "live"
                            routeTransitions.append("live@cached=\(cachedBlocks),n=\(samples[0].count),total=\(cachedModelFrames)")
                        }
                        replayDelay.store(-1, ordering: .releasing)
                        liveFallbackCalls += 1
                        liveFallbackModelFrames += samples[0].count
                        liveFallbackSamples.withLock { buf in
                            buf[0].append(contentsOf: samples[0])
                            buf[1].append(contentsOf: samples[1])
                        }
                    }
                }
            }

            // Mirror `LiveEngine.work`: poll at <= 5 ms while replay is active.
            let timeout: Double
            if hold.load(ordering: .acquiring), inputRing.available == 0 {
                timeout = 0.05
            } else {
                timeout = 0.005
            }
            _ = wake.wait(timeout: .now() + timeout)
        }
    }

    // MARK: Real-time audio thread (mirrors LiveEngine.render / feed / mix)

    private func render(frames: Int) {
        guard frames > 0, frames <= Self.maxFrames else { return }
        let frameIndexBefore = renderedFrames.load(ordering: .relaxed)

        feedSource.next(into: feedScratch, frames: frames)
        feed(input: feedScratch, stride: 2, frames: frames)
        mix(frames: frames)

        if firstOutputFrame.load(ordering: .relaxed) < 0 {
            var peakL: Float = 0, peakR: Float = 0
            vDSP_maxmgv(mixLeft, 1, &peakL, vDSP_Length(frames))
            vDSP_maxmgv(mixRight, 1, &peakR, vDSP_Length(frames))
            if peakL > 0 || peakR > 0 {
                for i in 0..<frames {
                    if mixLeft[i] != 0 || mixRight[i] != 0 {
                        firstOutputFrame.store(frameIndexBefore + i, ordering: .releasing)
                        break
                    }
                }
            }
        }

        if let recording {
            for i in 0..<frames {
                scratch[2 * i] = mixLeft[i]
                scratch[2 * i + 1] = mixRight[i]
            }
            recording.write(interleaved: scratch, stride: 2, frames: frames)
        }
        renderedFrames.add(frames, ordering: .releasing)
        // Hardware output buffers are intentionally untouched (remain strictly zero).
    }

    private func feed(input: UnsafePointer<Float>?, stride: Int, frames: Int) {
        var peak: Float = 0
        if let input { vDSP_maxmgv(input, 1, &peak, vDSP_Length(frames * stride)) }
        let drain = Int(Double(requiredPendingModelFrames) * rate / Self.modelRate) + Int(rate * 0.1)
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

    private func primingMargin(bufferedFrames: Int) -> Int {
        let step = planStepDeviceFrames
        let cushion = Int(rate * 0.25)
        let base = max(cushion, step / 2)
        return min(base + marginBump, step)
    }

    private func applyStartingGains() {
        for slot in 0..<slotCount {
            currentGains[slot] = Float(bitPattern: targetGainBits[slot].load(ordering: .relaxed))
        }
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

    private func mix(frames: Int) {
        let target = discardTarget.exchange(-1, ordering: .acquiring)
        if target >= 0 {
            outputRing.discard(upTo: target)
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
                if recoveryStart.load(ordering: .relaxed) >= 0 && recoveryEnd.load(ordering: .relaxed) < 0 {
                    recoveryEnd.store(renderedFrames.load(ordering: .relaxed), ordering: .relaxed)
                }
                let replayFrames = replayDelay.load(ordering: .acquiring)
                if replayFrames == 0 {
                    applyStartingGains()
                    outputState = .playing
                    break
                }
                let delay = primingMargin(bufferedFrames: available) + max(0, replayFrames - available)
                outputState = .priming(delay: delay, grace: 0)
            }
            playing.store(false, ordering: .relaxed)
            return
        case .priming(let delay, let grace):
            if delay > frames {
                outputState = .priming(delay: delay - frames, grace: grace)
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
                var start = from, step = count > 1 ? (to - from) / Float(count) : 0
                vDSP_vrampmuladd(source, 1, &start, &step, destination, 1, vDSP_Length(count))
            }
            if meterVisible && peak > 0 {
                recordMeterPeak(peak, forSlot: slot)
            }
        }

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
                recoveryStart.store(renderedFrames.load(ordering: .relaxed) + count, ordering: .relaxed)
            } else if silentRun == 0 {
                let count = underrunCount.add(1, ordering: .relaxed).newValue
                if count == 1 {
                    firstUnderrunFrame.store(renderedFrames.load(ordering: .relaxed), ordering: .releasing)
                }
                marginBump += planStepDeviceFrames / 4
            }
        }
    }
}

private nonisolated extension Duration {
    var seconds: Double {
        let c = components
        return Double(c.seconds) + Double(c.attoseconds) * 1e-18
    }
}
