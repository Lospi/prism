import Accelerate
import CoreAudio
import CryptoKit
import Darwin
import Foundation

// Standalone physical macOS audio output verification harness for Instant Replay.
// Exercises:
// - Real physical default CoreAudio output device HAL IOProc (output-only, strictly zeroed buffers)
// - Production CoreAudio+Helpers, RingBuffer, StreamResampler
// - Production ReplayVault (ephemeral 256-bit key in temp dir), ReplayCatalog, ReplayStore,
//   ReplayMatcher, ReplayReader, ReplayPipeline
// - Real-time mixer mirroring LiveEngine's feed/mix/priming/gain-ramp/hold/underrun logic
//
// Never touches Keychain, user caches, microphone, system audio settings, or user apps.

// MARK: - Reporting & assertions

var checks = 0
var failures: [String] = []
var findings: [String] = []
var currentSection = ""

func expect(_ condition: Bool, _ message: @autoclosure () -> String) {
    checks += 1
    guard !condition else { return }
    let line = "[\(currentSection)] \(message())"
    failures.append(line)
    print("  FAIL \(line)")
}

func finding(_ message: String) {
    let line = "[\(currentSection)] \(message)"
    findings.append(line)
    print("  FINDING \(line)")
}

func section(_ name: String, _ body: () throws -> Void) {
    currentSection = name
    print("\n▶ \(name)")
    let start = ContinuousClock.now
    do {
        try body()
    } catch {
        expect(false, "unexpected error: \(error)")
    }
    let elapsed = ContinuousClock.now - start
    let secs = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) * 1e-18
    print(String(format: "  (%.2fs)", secs))
}

func residentMemoryMB() -> Double {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
        }
    }
    guard result == KERN_SUCCESS else { return 0 }
    return Double(info.resident_size) / (1024 * 1024)
}

func processCPUSeconds() -> Double {
    Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)) / 1e9
}



func rms(_ samples: ArraySlice<Float>) -> Float {
    guard !samples.isEmpty else { return 0 }
    var sumSq: Float = 0
    samples.withUnsafeBufferPointer { buf in
        vDSP_svesq(buf.baseAddress!, 1, &sumSq, vDSP_Length(buf.count))
    }
    return sqrt(sumSq / Float(samples.count))
}

func maxAbs(_ samples: ArraySlice<Float>) -> Float {
    guard !samples.isEmpty else { return 0 }
    var peak: Float = 0
    samples.withUnsafeBufferPointer { buf in
        vDSP_maxmgv(buf.baseAddress!, 1, &peak, vDSP_Length(buf.count))
    }
    return peak
}

/// Normalized cross-correlation peak in `±maxLag` between `a` and `b`.
func bestCorrelation(_ a: ArraySlice<Float>, _ b: ArraySlice<Float>, maxLag: Int) -> (corr: Double, lag: Int, sdrDb: Double) {
    let x = Array(a), y = Array(b)
    let n = min(x.count, y.count)
    guard n > maxLag * 2 + 16 else { return (0, 0, -.infinity) }
    var bestCorr = -1.0
    var bestLag = 0
    var bestSdr = -Double.infinity
    let span = n - 2 * maxLag
    for lag in -maxLag...maxLag {
        let xStart = maxLag
        let yStart = maxLag + lag
        var dot: Double = 0, ex: Double = 0, ey: Double = 0, err: Double = 0
        for i in 0..<span {
            let xv = Double(x[xStart + i])
            let yv = Double(y[yStart + i])
            dot += xv * yv
            ex += xv * xv
            ey += yv * yv
            let d = xv - yv
            err += d * d
        }
        let denom = sqrt(ex * ey)
        let corr = denom > 1e-12 ? dot / denom : 0
        if corr > bestCorr {
            bestCorr = corr
            bestLag = lag
            bestSdr = err > 1e-15 ? 10 * log10(ey / err) : 120
        }
    }
    return (bestCorr, bestLag, bestSdr)
}

func resampleAll(_ channels: [[Float]], from sourceRate: Double, to targetRate: Double, chunkFrames: Int) -> [[Float]] {
    guard sourceRate != targetRate else { return channels }
    guard let resampler = StreamResampler(from: sourceRate, to: targetRate, channels: channels.count) else {
        fatalError("Failed to create StreamResampler \(sourceRate) -> \(targetRate)")
    }
    var out = Array(repeating: [Float](), count: channels.count)
    let total = channels[0].count
    for start in stride(from: 0, to: total, by: chunkFrames) {
        let end = min(total, start + chunkFrames)
        let block = channels.map { Array($0[start..<end]) }
        let converted = resampler.process(block)
        for c in out.indices { out[c].append(contentsOf: converted[c]) }
    }
    return out
}

// MARK: - Capture helper via production ReplayPipeline

struct CapturedFixture {
    let root: URL
    let key: SymmetricKey
    let intent: ReplayIntent
    let weights: String
    let modelAudio: [[Float]]          // 10ch @ 44.1 kHz
    let deviceDry: [[Float]]           // 2ch @ physical device rate (source input)
    let expectedDeviceAudio: [[Float]] // 10ch @ physical device rate (44.1 kHz -> deviceRate reference)
    let entryBytes: Int64
}

func captureFixture(
    root: URL,
    deviceRate: Double,
    deviceBufferFrames: Int,
    seconds: Double,
    seed: UInt64,
    fromNative441k: Bool
) throws -> CapturedFixture {
    let key = SymmetricKey(size: .bits256)
    let vault = try ReplayVault(root: root, key: key)
    let store = ReplayStore(root: root, vault: vault)
    let modelRate = Double(ReplayIndex.rate)
    let stemChannels = 8 // 4 stereo stems

    let modelAudio: [[Float]]
    let deviceDry: [[Float]]
    let expectedDeviceAudio: [[Float]]

    if fromNative441k {
        let modelFrames = Int((seconds * modelRate).rounded())
        let native = synthTrack(frames: modelFrames, sampleRate: modelRate, seed: seed)
        modelAudio = native
        let chunk = max(256, Int((Double(deviceBufferFrames) * modelRate / deviceRate).rounded()))
        expectedDeviceAudio = resampleAll(native, from: modelRate, to: deviceRate, chunkFrames: chunk)
        deviceDry = Array(expectedDeviceAudio.suffix(2))
    } else {
        // Synthesize at physical device rate, then convert through the exact production
        // `StreamResampler(deviceRate -> 44.1 kHz)` used by `LiveEngine`'s capture path.
        let deviceFrames = Int((seconds * deviceRate).rounded())
        let devAll = synthTrack(frames: deviceFrames, sampleRate: deviceRate, seed: seed)
        deviceDry = Array(devAll.suffix(2))
        if deviceRate == modelRate {
            modelAudio = devAll
            expectedDeviceAudio = devAll
        } else {
            let chunk = max(256, deviceBufferFrames)
            modelAudio = resampleAll(devAll, from: deviceRate, to: modelRate, chunkFrames: chunk)
            expectedDeviceAudio = resampleAll(modelAudio, from: modelRate, to: deviceRate, chunkFrames: 2_646)
        }
    }

    let frames = modelAudio[0].count
    let weights = "synthetic-authorized-fixture-v1"
    let intent = ReplayIntent(
        source: "local-test-fixture",
        trackID: "synthetic-track-\(seed)-\(fromNative441k ? "44k" : "dev")",
        title: "Synthetic Device Fixture",
        artist: "Prism Test",
        frames: frames,
        model: "roformer",
        quality: "Responsive",
        continuous: false,
        batteryUpgrades: false,
        idleMinutes: 15,
        limit: 2_000_000_000
    )

    let pipeline = try ReplayPipeline(
        intent: intent, store: store, weights: weights, channels: stemChannels, verifiedStart: true)
    let step = 44_100
    var sent = 0
    while sent < frames {
        let end = min(frames, sent + step)
        let drySlice = [Array(modelAudio[stemChannels][sent..<end]), Array(modelAudio[stemChannels + 1][sent..<end])]
        let route = pipeline.accept(drySlice, sourceFrame: sent)
        guard case .live = route else { throw DeviceTestError.verificationFailed("Expected .live on first capture pass") }
        let block = modelAudio.map { Array($0[sent..<end]) }
        pipeline.capture(block, elapsed: 0.12)
        store.queue.sync {}
        sent = end
    }

    let done = DispatchSemaphore(value: 0)
    nonisolated(unsafe) var committed = false
    pipeline.finish(verifiedEnd: true) { ok in
        committed = ok
        done.signal()
    }
    guard done.wait(timeout: .now() + 60) == .success, committed else {
        throw DeviceTestError.verificationFailed("ReplayPipeline capture commit failed")
    }
    let bytes = try store.queue.sync { try store.open().1.entries.first?.bytes ?? 0 }
    return CapturedFixture(
        root: root,
        key: key,
        intent: intent,
        weights: weights,
        modelAudio: modelAudio,
        deviceDry: deviceDry,
        expectedDeviceAudio: expectedDeviceAudio,
        entryBytes: bytes
    )
}

func makeTempRoot(_ label: String) -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("prism-replay-device-\(label)-\(UUID().uuidString)", isDirectory: true)
    tempRoots.append(url)
    return url
}

var tempRoots: [URL] = []
defer {
    for root in tempRoots { try? FileManager.default.removeItem(at: root) }
}

// MARK: - Run suite

let baselineSnapshot: OutputDeviceSnapshot
do {
    baselineSnapshot = try OutputDeviceSnapshot.inspectDefaultOutput()
} catch {
    print("FAIL Unable to inspect physical default output device: \(error)")
    exit(1)
}

print("=== Prism Instant Replay — Physical macOS Output Device Verification ===")
print("Host device: \(baselineSnapshot.name) (id=\(baselineSnapshot.id), uid=\(baselineSnapshot.uid), transport=\(baselineSnapshot.transportDescription))")
print(String(format: "Device audio: %.0f Hz, buffer=%u frames (%.2f ms), outChannels=%d, latency=%d frames (%.2f ms: dev=%u safety=%u stream=%u), alive=%@, running=%@",
             baselineSnapshot.sampleRate,
             baselineSnapshot.bufferFrameSize,
             baselineSnapshot.nominalCallbackSeconds * 1000,
             baselineSnapshot.outputChannels,
             baselineSnapshot.totalOutputLatencyFrames,
             baselineSnapshot.totalOutputLatencyMs,
             baselineSnapshot.deviceLatencyFrames,
             baselineSnapshot.safetyOffsetFrames,
             baselineSnapshot.streamLatencyFrames,
             baselineSnapshot.isAlive ? "true" : "false",
             baselineSnapshot.isRunningSomewhere ? "true" : "false"))

var mainFixture: CapturedFixture!
let deviceRate = baselineSnapshot.sampleRate
let deviceBuffer = max(256, Int(baselineSnapshot.bufferFrameSize))

section("1. Fixture capture & encrypted ReplayReader cold/warm verification") {
    let root = makeTempRoot("main")
    mainFixture = try captureFixture(
        root: root,
        deviceRate: deviceRate,
        deviceBufferFrames: deviceBuffer,
        seconds: 8.0,
        seed: 42,
        fromNative441k: false
    )
    print(String(format: "  Captured %.2fs (%d model frames @ 44.1 kHz, %d device frames @ %.0f Hz), encrypted size %.2f MB",
                 Double(mainFixture.modelAudio[0].count) / Double(ReplayIndex.rate),
                 mainFixture.modelAudio[0].count,
                 mainFixture.deviceDry[0].count,
                 deviceRate,
                 Double(mainFixture.entryBytes) / 1e6))
    expect(mainFixture.entryBytes > 0, "encrypted entry bytes > 0")

    // Reopen fresh from disk and benchmark encrypted ReplayReader cold vs warm chunk reads.
    let reopenStart = ContinuousClock.now
    let vault = try ReplayVault(root: mainFixture.root, key: mainFixture.key)
    let store = ReplayStore(root: mainFixture.root, vault: vault)
    let entries = try store.queue.sync { try store.open().1.entries }
    expect(entries.count == 1, "reopened catalog has 1 entry (got \(entries.count))")
    guard let entry = entries.first else { return }
    let reader = try ReplayReader(entry: entry, vault: vault, channels: 8)
    let reopenMs = (ContinuousClock.now - reopenStart).secondsDouble * 1000

    var coldChunkMs: [Double] = []
    var warmChunkMs: [Double] = []
    var bitExactErrors = 0
    let dryRef = [mainFixture.modelAudio[8], mainFixture.modelAudio[9]]
    let step = 2_646 // 60 ms production ReplayPipeline verification step
    for pos in stride(from: 0, to: entry.frames - step, by: ReplayIndex.chunk) {
        let drySlice = [Array(dryRef[0][pos..<pos + step]), Array(dryRef[1][pos..<pos + step])]
        let t0 = ContinuousClock.now
        let block = try reader.render(drySlice, frame: pos, gain: 1.0)
        coldChunkMs.append((ContinuousClock.now - t0).secondsDouble * 1000)
        for c in 0..<8 {
            for i in 0..<step where block[c][i] != mainFixture.modelAudio[c][pos + i] {
                bitExactErrors += 1
            }
        }
        expect(block[8] == drySlice[0] && block[9] == drySlice[1], "Original pass-through mismatch at \(pos)")
        let t1 = ContinuousClock.now
        _ = try reader.render(drySlice, frame: pos + 64, gain: 1.0)
        warmChunkMs.append((ContinuousClock.now - t1).secondsDouble * 1000)
    }
    let coldSorted = coldChunkMs.sorted()
    let warmSorted = warmChunkMs.sorted()
    print(String(format: "  Cold reopen + ReplayReader init: %.2f ms", reopenMs))
    print(String(format: "  Encrypted chunk decode (cold): p50=%.3f ms max=%.3f ms (n=%d)",
                 coldSorted[coldSorted.count / 2], coldSorted.last ?? 0, coldSorted.count))
    print(String(format: "  Cached chunk render (warm):    p50=%.3f ms max=%.3f ms",
                 warmSorted[warmSorted.count / 2], warmSorted.last ?? 0))
    expect(bitExactErrors == 0, "ReplayReader bit-exact stem errors: \(bitExactErrors)")
}

guard mainFixture != nil else {
    print("Fixture setup failed; aborting.")
    exit(1)
}

// Helper to drain recording ring into stereo planar arrays.
func drain(_ ring: RingBuffer, into dest: inout [[Float]]) {
    let block = ring.readAll()
    guard block.count == 2, !block[0].isEmpty else { return }
    dest[0].append(contentsOf: block[0])
    dest[1].append(contentsOf: block[1])
}

section("2. Physical output device — Instant Replay (default mode, dynamic mixer, silent hardware)") {
    let rssBefore = residentMemoryMB()
    let vault = try ReplayVault(root: mainFixture.root, key: mainFixture.key)
    let store = ReplayStore(root: mainFixture.root, vault: vault)
    let pipeline = try ReplayPipeline(
        intent: mainFixture.intent, store: store, weights: mainFixture.weights, channels: 8, verifiedStart: true)

    let device = try PhysicalOutputDevice(snapshot: baselineSnapshot)
    let feed = SyntheticFeed(left: mainFixture.deviceDry[0], right: mainFixture.deviceDry[1], sampleRate: deviceRate)
    let engine = ReplayDeviceEngine(device: device, feedSource: feed, pipeline: pipeline)
    let recRing = RingBuffer(channels: 2, capacity: Int(deviceRate * 12))
    engine.recording = recRing

    // Start in Instrumental preset: vocals(0)=0, drums(1)=1, bass(2)=1, other(3)=1, original(4)=0
    engine.setTargetGain(0, forSlot: 0)
    engine.setTargetGain(1, forSlot: 1)
    engine.setTargetGain(1, forSlot: 2)
    engine.setTargetGain(1, forSlot: 3)
    engine.setTargetGain(0, forSlot: 4)

    let cpuBefore = processCPUSeconds()
    let wallStart = ContinuousClock.now
    try engine.start()

    var recorded: [[Float]] = [[], []]
    var switchedToOriginal = false
    var switchedToMute = false
    var switchedToVocals = false

    var originalFrame = 0
    var muteFrame = 0
    var vocalsFrame = 0

    // Drive timeline off actual physical hardware frames rendered (uninterrupted playback across mixer changes).
    let targetTotalFrames = mainFixture.deviceDry[0].count + Int(deviceRate * 0.4)
    while engine.totalRenderedFrames < targetTotalFrames {
        usleep(10_000)
        drain(recRing, into: &recorded)
        let f = engine.totalRenderedFrames
        let t = Double(f) / deviceRate

        if !switchedToOriginal && t >= 2.0 {
            switchedToOriginal = true
            originalFrame = f
            for slot in 0..<4 { engine.setTargetGain(0, forSlot: slot) }
            engine.setTargetGain(1, forSlot: 4)
        } else if !switchedToMute && t >= 3.8 {
            switchedToMute = true
            muteFrame = f
            for slot in 0..<5 { engine.setTargetGain(0, forSlot: slot) }
        } else if !switchedToVocals && t >= 5.2 {
            switchedToVocals = true
            vocalsFrame = f
            engine.setTargetGain(1, forSlot: 0)
            for slot in 1..<5 { engine.setTargetGain(0, forSlot: slot) }
        }
    }

    engine.stop()
    engine.waitForWorker()
    drain(recRing, into: &recorded)

    let wallSecs = (ContinuousClock.now - wallStart).secondsDouble
    let procCPUSecs = processCPUSeconds() - cpuBefore
    let rssAfter = residentMemoryMB()
    let devM = device.metrics()
    let workM = engine.workerMetrics()

    let startupFrames = engine.startupFrame ?? -1
    let startupMs = startupFrames >= 0 ? Double(startupFrames) / deviceRate * 1000 : -1

    print(String(format: "  Hardware IO: %d callbacks, %d frames (min=%d max=%d), nominal=%.2f ms",
                 devM.callbacks, devM.totalFrames, devM.minFrames, devM.maxFrames, devM.nominalIntervalMs))
    print(String(format: "  Callback interval: min=%.2f p50=%.2f p95=%.2f p99=%.2f max=%.2f ms (max@cb#%d)",
                 devM.intervalMinMs, devM.intervalP50Ms, devM.intervalP95Ms, devM.intervalP99Ms,
                 devM.intervalMaxMs, devM.maxIntervalCallbackIndex))
    print(String(format: "  RT callback exec:  p50=%.1f us p95=%.1f us max=%.1f us (max@cb#%d, CPU max=%.1f us, budget=%.0f us)",
                 devM.wallP50Us, devM.wallP95Us, devM.wallMaxUs, devM.maxWallCallbackIndex,
                 devM.cpuMaxUs, devM.nominalIntervalMs * 1000))
    print(String(format: "  Replay timing:     startup=%d frames (%.1f ms), cachedBlocks=%d (%d model frames), liveFallbacks=%d",
                 startupFrames, startupMs, workM.cachedBlocks, workM.cachedModelFrames, workM.liveFallbackCalls))
    print(String(format: "  Worker accept():   p50=%.3f ms p95=%.3f ms max=%.3f ms, resampleOut max=%.3f ms",
                 workM.acceptP50Ms, workM.acceptP95Ms, workM.acceptMaxMs, workM.resampleOutMaxMs))
    let firstUnderrunDesc = engine.firstUnderrunAtFrame.map {
        String(format: "frame %d (t=%.3fs)", $0, Double($0) / deviceRate)
    } ?? "none"
    print(String(format: "  Output ring head:  min=%.2f ms p50=%.2f ms, underruns=%d (first=%@), late=%d, overloads=%d (first@cb#%d), nonZeroOut=%d",
                 workM.minHeadroomAfterFirstMs, workM.p50HeadroomAfterFirstMs,
                 engine.underruns, firstUnderrunDesc, devM.lateCallbacks, devM.processorOverloads, devM.firstOverloadCallbackIndex,
                 devM.nonZeroOutputViolations))
    print(String(format: "  Resource usage:    processCPU=%.2f%% workerCPU=%.2f%% (of 1 core), RSS %.1f -> %.1f MB (delta %+.1f MB)",
                 100 * procCPUSecs / wallSecs, 100 * workM.workerCPUSecs / wallSecs, rssBefore, rssAfter, rssAfter - rssBefore))

    expect(devM.callbacks > 100, "physical HAL fired real-time callbacks (got \(devM.callbacks))")
    expect(devM.nonZeroOutputViolations == 0, "hardware output stayed strictly silent (violations=\(devM.nonZeroOutputViolations))")
    expect(devM.lateCallbacks == 0, "zero late RT callbacks (got \(devM.lateCallbacks))")
    if devM.processorOverloads > 0 {
        finding("CoreAudio reported \(devM.processorOverloads) hardware processor overload(s) (first at callback #\(devM.firstOverloadCallbackIndex), RT max wall=\(String(format: "%.1f", devM.wallMaxUs)) us vs budget \(String(format: "%.0f", devM.nominalIntervalMs * 1000)) us).")
    }
    if engine.underruns > 0 {
        finding("Uninterrupted Instant Replay hit \(engine.underruns) underrun(s) at \(firstUnderrunDesc) (track length \(String(format: "%.3fs", Double(mainFixture.deviceDry[0].count) / deviceRate))): ReplayPipeline.swift:113 coalesces the final tail window up to 5,291 frames (~120 ms) whenever remaining - count < 2,646, which can exceed Instant Replay's ~100 ms initial outputRing headroom near the end of a track.")
    }
    expect(engine.underruns == 0, "zero mixer underruns during uninterrupted playback (got \(engine.underruns) at \(firstUnderrunDesc))")
    expect(workM.liveFallbackCalls == 0, "zero live fallbacks (got \(workM.liveFallbackCalls))")
    expect(startupFrames > 0, "measured startup to first output (got \(startupFrames))")
    expect(startupMs < 250, "startup under 250 ms including hardware IO + 100 ms lock (got \(String(format: "%.1f", startupMs)) ms)")

    // Verify mixer windows against expected stems/dry signal.
    let margin = Int(deviceRate * 0.12) // skip 120 ms around preset transitions (includes 10 ms poll + 1 callback ramp)
    let maxLag = Int(deviceRate * 0.015)

    if startupFrames >= 0 && recorded[0].count > vocalsFrame + margin + Int(deviceRate * 0.8) {
        // 1) Instrumental window (t = startup + 0.2s .. 1.85s): compare against resampled 44.1 kHz -> deviceRate drums+bass+other
        let instStart = startupFrames + Int(deviceRate * 0.2)
        let instEnd = originalFrame - margin
        if instEnd > instStart + Int(deviceRate * 0.3) {
            let recSlice = recorded[0][instStart..<instEnd]
            let refStart = instStart - startupFrames
            let refEnd = min(mainFixture.expectedDeviceAudio[0].count, refStart + (instEnd - instStart))
            var refInst = [Float](repeating: 0, count: refEnd - refStart)
            for i in 0..<refInst.count {
                refInst[i] = mainFixture.expectedDeviceAudio[2][refStart + i]
                    + mainFixture.expectedDeviceAudio[4][refStart + i]
                    + mainFixture.expectedDeviceAudio[6][refStart + i]
            }
            let cmp = bestCorrelation(recSlice, refInst[...], maxLag: maxLag)
            let vsDry = bestCorrelation(recSlice, mainFixture.expectedDeviceAudio[8][refStart..<refEnd], maxLag: maxLag)
            print(String(format: "  Instrumental check: corr=%.5f SDR=%.1f dB (vs dry SDR=%.1f dB, lag=%d)",
                         cmp.corr, cmp.sdrDb, vsDry.sdrDb, cmp.lag))
            expect(cmp.corr > 0.999, "instrumental correlation > 0.999 (got \(cmp.corr))")
            expect(cmp.sdrDb > 40, "instrumental SDR > 40 dB vs model-rate reference (got \(cmp.sdrDb))")
            expect(cmp.sdrDb > vsDry.sdrDb + 20, "vocals truly muted (inst SDR \(cmp.sdrDb) vs dry \(vsDry.sdrDb))")
        }

        // 2) Original window: compare against model-rate resampled dry reference
        let origStart = originalFrame + margin
        let origEnd = muteFrame - margin
        if origEnd > origStart + Int(deviceRate * 0.3) {
            let recSlice = recorded[0][origStart..<origEnd]
            let refStart = origStart - startupFrames
            let refEnd = min(mainFixture.expectedDeviceAudio[8].count, refStart + (origEnd - origStart))
            let cmp = bestCorrelation(recSlice, mainFixture.expectedDeviceAudio[8][refStart..<refEnd], maxLag: maxLag)
            print(String(format: "  Original check:     corr=%.5f SDR=%.1f dB (lag=%d)", cmp.corr, cmp.sdrDb, cmp.lag))
            expect(cmp.corr > 0.999, "Original preset correlation > 0.999 (got \(cmp.corr))")
            expect(cmp.sdrDb > 40, "Original preset SDR > 40 dB vs model-rate reference (got \(cmp.sdrDb))")
        }

        // 3) All-muted window: strictly zero every single sample!
        let mStart = muteFrame + margin
        let mEnd = vocalsFrame - margin
        let mutePeakL = maxAbs(recorded[0][mStart..<mEnd])
        let mutePeakR = maxAbs(recorded[1][mStart..<mEnd])
        print(String(format: "  Mute check:         %d frames, peakL=%.6f peakR=%.6f", mEnd - mStart, mutePeakL, mutePeakR))
        expect(mutePeakL == 0 && mutePeakR == 0, "all-muted window strictly silent (peakL=\(mutePeakL), peakR=\(mutePeakR))")

        // 4) Vocals solo window: compare against model-rate resampled vocals stem
        let vStart = vocalsFrame + margin
        let vEnd = min(recorded[0].count, vocalsFrame + Int(deviceRate * 1.8))
        if vEnd > vStart + Int(deviceRate * 0.3) {
            let recSlice = recorded[0][vStart..<vEnd]
            let refStart = vStart - startupFrames
            let refEnd = min(mainFixture.expectedDeviceAudio[0].count, refStart + (vEnd - vStart))
            let cmp = bestCorrelation(recSlice, mainFixture.expectedDeviceAudio[0][refStart..<refEnd], maxLag: maxLag)
            print(String(format: "  Vocals solo check:  corr=%.5f SDR=%.1f dB (lag=%d)", cmp.corr, cmp.sdrDb, cmp.lag))
            expect(cmp.corr > 0.999, "vocals solo correlation > 0.999 (got \(cmp.corr))")
            expect(cmp.sdrDb > 40, "vocals solo SDR > 40 dB (got \(cmp.sdrDb))")
        }
    }
}

section("2b. Physical output device — Hold (pause) and resume transitions") {
    let vault = try ReplayVault(root: mainFixture.root, key: mainFixture.key)
    let store = ReplayStore(root: mainFixture.root, vault: vault)
    let pipeline = try ReplayPipeline(
        intent: mainFixture.intent, store: store, weights: mainFixture.weights, channels: 8, verifiedStart: true)

    let device = try PhysicalOutputDevice(snapshot: baselineSnapshot)
    let feed = SyntheticFeed(left: mainFixture.deviceDry[0], right: mainFixture.deviceDry[1], sampleRate: deviceRate)
    let engine = ReplayDeviceEngine(device: device, feedSource: feed, pipeline: pipeline)
    let recRing = RingBuffer(channels: 2, capacity: Int(deviceRate * 6))
    engine.recording = recRing
    for slot in 0..<4 { engine.setTargetGain(0, forSlot: slot) }
    engine.setTargetGain(1, forSlot: 4)

    try engine.start()
    var recorded: [[Float]] = [[], []]
    var hold1Start = 0, hold1End = 0
    var enteredHold = false, exitedHold = false
    let target = Int(deviceRate * 3.4)
    while engine.totalRenderedFrames < target {
        usleep(10_000)
        drain(recRing, into: &recorded)
        let f = engine.totalRenderedFrames
        let t = Double(f) / deviceRate
        if !enteredHold && t >= 1.2 {
            enteredHold = true
            hold1Start = f
            engine.setHold(true)
            feed.setSilent(true)
        } else if !exitedHold && t >= 1.8 {
            exitedHold = true
            hold1End = f
            feed.setSilent(false)
            engine.setHold(false)
        }
    }
    engine.stop()
    engine.waitForWorker()
    drain(recRing, into: &recorded)

    let devM = device.metrics()
    let workM = engine.workerMetrics()
    let hStart = hold1Start + Int(deviceRate * 0.08)
    let hEnd = hold1End - Int(deviceRate * 0.04)
    let holdPeak = max(maxAbs(recorded[0][hStart..<hEnd]), maxAbs(recorded[1][hStart..<hEnd]))
    let postStart = hold1End + Int(deviceRate * 0.15)
    let postEnd = min(recorded[0].count, postStart + Int(deviceRate * 0.5))
    let postRms = rms(recorded[0][postStart..<postEnd])
    let underrunDetail = engine.firstUnderrunAtFrame.map { String(format: "t=%.3fs", Double($0) / deviceRate) } ?? "none"
    print(String(format: "  Hold/resume: holdPeak=%.6f, postResumeRMS=%.4f, cachedBlocks=%d, liveFallbacks=%d, underruns=%d (%@), late=%d, overloads=%d, nonZeroOut=%d",
                 holdPeak, postRms, workM.cachedBlocks, workM.liveFallbackCalls,
                 engine.underruns, underrunDetail, devM.lateCallbacks, devM.processorOverloads, devM.nonZeroOutputViolations))
    if engine.underruns > 0 {
        finding("Instant Replay hold/resume recorded \(engine.underruns) phase-dependent underrun(s) at \(underrunDetail): the 12 ms hold fade-out reduces outputRing trough headroom (~30-40 ms) below the remaining 60 ms ReplayPipeline verification window needed after resume.")
    }
    expect(holdPeak == 0, "hold faded cleanly to exact silence (peak=\(holdPeak))")
    expect(postRms > 0.01, "audio resumed cleanly after hold release (rms=\(postRms))")
    expect(workM.liveFallbackCalls == 0, "zero live fallbacks across hold/resume")
    expect(devM.lateCallbacks == 0, "zero late RT callbacks")
    expect(devM.nonZeroOutputViolations == 0, "strictly silent hardware output")
}

section("3. Physical output device — Continuous Playback mode (retained lookahead)") {
    var intent = mainFixture.intent
    intent.continuous = true
    let vault = try ReplayVault(root: mainFixture.root, key: mainFixture.key)
    let store = ReplayStore(root: mainFixture.root, vault: vault)
    let pipeline = try ReplayPipeline(
        intent: intent, store: store, weights: mainFixture.weights, channels: 8, verifiedStart: true)

    let device = try PhysicalOutputDevice(snapshot: baselineSnapshot)
    let feed = SyntheticFeed(left: mainFixture.deviceDry[0], right: mainFixture.deviceDry[1], sampleRate: deviceRate)
    let engine = ReplayDeviceEngine(device: device, feedSource: feed, pipeline: pipeline)
    for slot in 0..<4 { engine.setTargetGain(0, forSlot: slot) }
    engine.setTargetGain(1, forSlot: 4)

    try engine.start()
    let target = Int(deviceRate * 4.5)
    while engine.totalRenderedFrames < target { usleep(10_000) }
    engine.stop()
    engine.waitForWorker()

    let devM = device.metrics()
    let workM = engine.workerMetrics()
    let startupFrames = engine.startupFrame ?? -1
    let startupMs = startupFrames >= 0 ? Double(startupFrames) / deviceRate * 1000 : -1
    print(String(format: "  Continuous startup: %d frames (%.1f ms), cachedBlocks=%d, underruns=%d, late=%d, overloads=%d, nonZeroOut=%d",
                 startupFrames, startupMs, workM.cachedBlocks, engine.underruns,
                 devM.lateCallbacks, devM.processorOverloads, devM.nonZeroOutputViolations))
    expect(startupMs > 1_500 && startupMs < 3_500, "Continuous Playback retains model buffering (got \(String(format: "%.1f", startupMs)) ms)")
    expect(engine.underruns == 0, "zero underruns in Continuous Playback (got \(engine.underruns))")
    expect(devM.lateCallbacks == 0, "zero late callbacks (got \(devM.lateCallbacks))")
    expect(devM.processorOverloads == 0, "zero CoreAudio overloads (got \(devM.processorOverloads))")
    expect(devM.nonZeroOutputViolations == 0, "strictly silent hardware output")
    expect(workM.liveFallbackCalls == 0, "zero live fallbacks (got \(workM.liveFallbackCalls))")
}

section("4a. Physical output device — Blind mid-track start (seek with clean boundary / verifiedStart=false)") {
    let seekOffsetFrames = Int(deviceRate * 4.5)
    let sliceDry = [
        Array(mainFixture.deviceDry[0][seekOffsetFrames...]),
        Array(mainFixture.deviceDry[1][seekOffsetFrames...]),
    ]
    let vault = try ReplayVault(root: mainFixture.root, key: mainFixture.key)
    let store = ReplayStore(root: mainFixture.root, vault: vault)
    let pipeline = try ReplayPipeline(
        intent: mainFixture.intent, store: store, weights: mainFixture.weights, channels: 8, verifiedStart: false)

    let device = try PhysicalOutputDevice(snapshot: baselineSnapshot)
    let feed = SyntheticFeed(left: sliceDry[0], right: sliceDry[1], sampleRate: deviceRate)
    let engine = ReplayDeviceEngine(device: device, feedSource: feed, pipeline: pipeline)
    let recRing = RingBuffer(channels: 2, capacity: Int(deviceRate * 5))
    engine.recording = recRing
    for slot in 0..<4 { engine.setTargetGain(0, forSlot: slot) }
    engine.setTargetGain(1, forSlot: 4)

    try engine.start()
    var recorded: [[Float]] = [[], []]
    let target = Int(deviceRate * 2.6)
    while engine.totalRenderedFrames < target {
        usleep(10_000)
        drain(recRing, into: &recorded)
    }
    engine.stop()
    engine.waitForWorker()
    drain(recRing, into: &recorded)

    let devM = device.metrics()
    let workM = engine.workerMetrics()
    let startupFrames = engine.startupFrame ?? -1
    let startupMs = startupFrames >= 0 ? Double(startupFrames) / deviceRate * 1000 : -1
    print(String(format: "  Blind mid-track lock (at +4.5s): isCached=%@, startup=%d frames (%.1f ms), cachedBlocks=%d, liveFallbacks=%d, underruns=%d, late=%d, overloads=%d, nonZeroOut=%d",
                 pipeline.isCached ? "true" : "false", startupFrames, startupMs,
                 workM.cachedBlocks, workM.liveFallbackCalls, engine.underruns,
                 devM.lateCallbacks, devM.processorOverloads, devM.nonZeroOutputViolations))
    print("  Transitions: \(workM.routeTransitions.prefix(8).joined(separator: " -> "))")
    expect(pipeline.isCached, "blind mid-track start acquired cached lock")
    expect(workM.liveFallbackCalls == 0, "blind mid-track start zero live fallbacks (got \(workM.liveFallbackCalls))")
    expect(engine.underruns == 0, "blind mid-track start zero underruns (got \(engine.underruns))")
    expect(devM.lateCallbacks == 0, "zero late callbacks")
    expect(devM.processorOverloads == 0, "zero CoreAudio overloads")
    expect(devM.nonZeroOutputViolations == 0, "strictly silent hardware output")

    if startupFrames >= 0, recorded[0].count > startupFrames + Int(deviceRate * 1.2) {
        let len = Int(deviceRate * 1.0)
        let recSlice = recorded[0][(startupFrames + Int(deviceRate * 0.1))..<(startupFrames + Int(deviceRate * 0.1) + len)]
        let refStart = seekOffsetFrames + Int(deviceRate * 0.1)
        let refSlice = mainFixture.expectedDeviceAudio[8][refStart..<(refStart + len)]
        let cmp = bestCorrelation(recSlice, refSlice, maxLag: Int(deviceRate * 0.015))
        print(String(format: "  Blind mid-track alignment: corr=%.5f SDR=%.1f dB (lag=%d)", cmp.corr, cmp.sdrDb, cmp.lag))
        expect(cmp.corr > 0.999 && cmp.sdrDb > 40, "blind mid-track audio aligned (corr=\(cmp.corr), SDR=\(cmp.sdrDb) dB)")
    }
}

section("4b. Physical output device — Unannounced mid-window splice seek (no flush)") {
    let vault = try ReplayVault(root: mainFixture.root, key: mainFixture.key)
    let store = ReplayStore(root: mainFixture.root, vault: vault)
    let pipeline = try ReplayPipeline(
        intent: mainFixture.intent, store: store, weights: mainFixture.weights, channels: 8, verifiedStart: true)

    let device = try PhysicalOutputDevice(snapshot: baselineSnapshot)
    let feed = SyntheticFeed(left: mainFixture.deviceDry[0], right: mainFixture.deviceDry[1], sampleRate: deviceRate)
    let engine = ReplayDeviceEngine(device: device, feedSource: feed, pipeline: pipeline)
    for slot in 0..<4 { engine.setTargetGain(0, forSlot: slot) }
    engine.setTargetGain(1, forSlot: 4)

    try engine.start()
    var didSeek = false
    let seekTargetDeviceFrame = Int(deviceRate * 4.5)
    let target = Int(deviceRate * 3.5)
    while engine.totalRenderedFrames < target {
        usleep(10_000)
        if !didSeek && Double(engine.totalRenderedFrames) / deviceRate >= 1.2 {
            didSeek = true
            feed.seek(to: seekTargetDeviceFrame)
        }
    }
    engine.stop()
    engine.waitForWorker()

    let devM = device.metrics()
    let workM = engine.workerMetrics()
    print(String(format: "  After unannounced splice seek (+3.3 s): isCached=%@, cachedBlocks=%d, liveFallbacks=%d, underruns=%d, late=%d, overloads=%d, nonZeroOut=%d",
                 pipeline.isCached ? "true" : "false",
                 workM.cachedBlocks, workM.liveFallbackCalls, engine.underruns,
                 devM.lateCallbacks, devM.processorOverloads, devM.nonZeroOutputViolations))
    print("  Transitions: \(workM.routeTransitions.prefix(12).joined(separator: " -> "))")
    print("  Recovery fades:", engine.replayRecoveries, "gap in device frames (-1 end if still live):", engine.recoveryGap)
    expect(engine.underruns == 0, "unannounced seek must enter recovery before starvation")
    expect(pipeline.isCached && workM.liveFallbackCalls == 0, "same-recording splice must reacquire cached playback")
    expect(devM.lateCallbacks == 0, "zero late callbacks")
    expect(devM.processorOverloads == 0, "zero CoreAudio overloads")
    expect(devM.nonZeroOutputViolations == 0, "strictly silent hardware output")
}

section("5. Physical output device — Foreign track mismatch fallback") {
    let foreignAll = synthTrack(frames: Int(deviceRate * 4.0), sampleRate: deviceRate, seed: 999)
    let foreignDry = [foreignAll[8], foreignAll[9]]

    let vault = try ReplayVault(root: mainFixture.root, key: mainFixture.key)
    let store = ReplayStore(root: mainFixture.root, vault: vault)
    let pipeline = try ReplayPipeline(
        intent: mainFixture.intent, store: store, weights: mainFixture.weights, channels: 8, verifiedStart: true)

    let device = try PhysicalOutputDevice(snapshot: baselineSnapshot)
    let feed = SyntheticFeed(
        left: mainFixture.deviceDry[0], right: mainFixture.deviceDry[1], sampleRate: deviceRate, foreign: foreignDry)
    let engine = ReplayDeviceEngine(device: device, feedSource: feed, pipeline: pipeline)

    try engine.start()
    var switched = false
    let target = Int(deviceRate * 3.0)
    while engine.totalRenderedFrames < target {
        usleep(10_000)
        if !switched && Double(engine.totalRenderedFrames) / deviceRate >= 1.0 {
            switched = true
            feed.switchToForeign(true)
        }
    }
    engine.stop()
    engine.waitForWorker()

    let devM = device.metrics()
    let workM = engine.workerMetrics()
    let liveSamples = engine.capturedLiveFallbackSamples()
    print(String(format: "  After foreign switch: isCached=%@, cachedBlocks=%d, liveFallbacks=%d (%d model frames), late=%d, overloads=%d, nonZeroOut=%d",
                 pipeline.isCached ? "true" : "false",
                 workM.cachedBlocks, workM.liveFallbackCalls, workM.liveFallbackModelFrames,
                 devM.lateCallbacks, devM.processorOverloads, devM.nonZeroOutputViolations))
    expect(!pipeline.isCached, "foreign audio dropped cached lock")
    expect(workM.liveFallbackCalls > 0 && liveSamples[0].count > ReplayIndex.rate / 2,
           "foreign audio routed to live fallback with intact samples (frames=\(liveSamples[0].count))")
    expect(devM.lateCallbacks == 0, "zero late callbacks")
    expect(devM.processorOverloads == 0, "zero CoreAudio overloads")
    expect(devM.nonZeroOutputViolations == 0, "strictly silent hardware output")
}

if abs(deviceRate - Double(ReplayIndex.rate)) > 1.0 {
    section("6. Cross-rate diagnostic: 44.1 kHz reference replayed via \(Int(deviceRate)) Hz physical device") {
        let root = makeTempRoot("crossrate")
        let cross = try captureFixture(
            root: root,
            deviceRate: deviceRate,
            deviceBufferFrames: deviceBuffer,
            seconds: 5.0,
            seed: 77,
            fromNative441k: true
        )

        // Explain matcher behavior directly on the double-resampled 44.1 -> deviceRate -> 44.1 stream.
        let roundTrip = resampleAll(cross.deviceDry, from: deviceRate, to: Double(ReplayIndex.rate), chunkFrames: deviceBuffer)
        let refMono = zip(cross.modelAudio[8], cross.modelAudio[9]).map { ($0 + $1) * 0.5 }
        let queryMono = zip(roundTrip[0], roundTrip[1]).map { ($0 + $1) * 0.5 }
        let matcher = ReplayMatcher(reference: refMono, sampleRate: Double(ReplayIndex.rate))
        let q1sStart = Array(queryMono.prefix(ReplayIndex.rate))
        let q1sMid = Array(queryMono[ReplayIndex.rate..<(2 * ReplayIndex.rate)])
        let expStart = matcher.explain(q1sStart, near: 0)
        let expMid = matcher.explain(q1sMid)
        print("  Matcher explain (start 1s, near=0): \(expStart)")
        print("  Matcher explain (mid 1s, global):   \(expMid)")
        let scoreAt0 = matcher.score(q1sStart, at: 0)
        if let s = scoreAt0 {
            print(String(format: "  Matcher score at frame 0: corr=%.4f specDev=%@ levelDev=%@",
                         s.correlation,
                         s.spectralDeviation.map { String(format: "%.3f dB", $0) } ?? "nil",
                         s.levelDeviation.map { String(format: "%.3f dB", $0) } ?? "nil"))
        }

        for verifiedStart in [true, false] {
            let vault = try ReplayVault(root: cross.root, key: cross.key)
            let store = ReplayStore(root: cross.root, vault: vault)
            let pipeline = try ReplayPipeline(
                intent: cross.intent, store: store, weights: cross.weights, channels: 8, verifiedStart: verifiedStart)
            let device = try PhysicalOutputDevice(snapshot: baselineSnapshot)
            let feed = SyntheticFeed(left: cross.deviceDry[0], right: cross.deviceDry[1], sampleRate: deviceRate)
            let engine = ReplayDeviceEngine(device: device, feedSource: feed, pipeline: pipeline)

            try engine.start()
            let target = Int(deviceRate * 3.5)
            while engine.totalRenderedFrames < target { usleep(10_000) }
            engine.stop()
            engine.waitForWorker()

            let devM = device.metrics()
            let workM = engine.workerMetrics()
            let startupMs = engine.startupFrame.map { Double($0) / deviceRate * 1000 } ?? -1
            print(String(format: "  verifiedStart=%-5@ -> isCached=%-5@ startup=%.1f ms cachedBlocks=%d (%d frames) liveFallbacks=%d underruns=%d overloads=%d nonZeroOut=%d",
                         verifiedStart ? "true" : "false",
                         pipeline.isCached ? "true" : "false",
                         startupMs, workM.cachedBlocks, workM.cachedModelFrames,
                         workM.liveFallbackCalls, engine.underruns,
                         devM.processorOverloads, devM.nonZeroOutputViolations))
            expect(devM.nonZeroOutputViolations == 0, "cross-rate run strictly silent")
            expect(devM.lateCallbacks == 0 && devM.processorOverloads == 0, "cross-rate run zero RT overloads/late callbacks")
            if workM.liveFallbackCalls > 0 || !pipeline.isCached {
                finding("Cross-rate 44.1 kHz -> \(Int(deviceRate)) Hz -> 44.1 kHz (verifiedStart=\(verifiedStart)) fell back to live (cachedBlocks=\(workM.cachedBlocks), liveFallbacks=\(workM.liveFallbackCalls)); matcher.explain start=\(expStart), mid=\(expMid).")
            }
        }
    }
}

section("7. System audio settings invariance check") {
    let after = try OutputDeviceSnapshot.inspectDefaultOutput()
    expect(after.id == baselineSnapshot.id, "default output device ID unchanged (\(baselineSnapshot.id) -> \(after.id))")
    expect(after.uid == baselineSnapshot.uid, "default output device UID unchanged")
    expect(after.sampleRate == baselineSnapshot.sampleRate, "sample rate unchanged (\(baselineSnapshot.sampleRate) -> \(after.sampleRate))")
    expect(after.bufferFrameSize == baselineSnapshot.bufferFrameSize, "buffer frame size unchanged (\(baselineSnapshot.bufferFrameSize) -> \(after.bufferFrameSize))")
    print("  Verified default output device, UID, sample rate, and buffer size unchanged.")
}

// MARK: - Summary

print("\n=== Summary ===")
print("\(checks) checks, \(failures.count) failures, \(findings.count) findings")
if !findings.isEmpty {
    print("Findings:")
    for item in findings { print("  - \(item)") }
}
if !failures.isEmpty {
    print("Failures:")
    for item in failures { print("  - \(item)") }
}
exit(failures.isEmpty ? 0 : 1)

private nonisolated extension Duration {
    var secondsDouble: Double {
        let c = components
        return Double(c.seconds) + Double(c.attoseconds) * 1e-18
    }
}
