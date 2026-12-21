#if PRISM_REPLAY
import AudioToolbox
import CryptoKit
import Foundation
import StemSeparation
import Synchronization

/// End-to-end offline verification using the same model, storage and replay routing as the engine.
/// An isolated directory and ephemeral key keep test material out of the listener's cache.
enum ReplayBench {
    static func run(_ arguments: [String]) -> Int32 {
        do {
            let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let vault = try ReplayVault(root: root, key: SymmetricKey(size: .bits256))
            let store = ReplayStore(root: root, vault: vault)
            let hq = arguments.contains("--hq3")
            let model: SeparationModel = hq ? .instHQ3 : .roformer
            let weights = hq ? ModelLocation.hq3 : ModelLocation.sw
            let digest = try ModelLocation.sha256(of: weights)
            let plan = hq ? SeparationModel.hq3Plan : LatencyMode.responsive.plan
            let separator: ReplayResidentModel
            if hq {
                try ModelLocation.validateHQ3(at: weights)
                separator = ReplayResidentModel(try InstHQ3ChunkSeparator(weights: weights, precision: .float32), model: model)
            } else {
                separator = ReplayResidentModel(try ChunkSeparator(weights: weights, precision: .bfloat16), model: model)
            }
            let channels = separator.stemNames.count * 2
            let dry: [[Float]]
            if let i = arguments.firstIndex(of: "--file"), arguments.indices.contains(i + 1) {
                let audio = try AudioDecoding.read(URL(fileURLWithPath: arguments[i + 1]))
                dry = [audio.left, audio.right]
            } else {
                var seed: UInt64 = 7161
                var samples = [Float]()
                for i in 0..<(ReplayIndex.rate * 6) {
                    seed = seed &* 6364136223846793005 &+ 1
                    let noise = Float(Int32(truncatingIfNeeded: seed >> 32)) / Float(Int32.max)
                    let t = Double(i) / 44_100
                    samples.append(0.1 * noise + 0.25 * Float(sin(t * (1200 + 300 * t))))
                }
                dry = [samples, samples]
            }
            let frames = dry[0].count
            let captureStart = ContinuousClock.now
            guard frames > ReplayIndex.rate else { throw ReplayError.incomplete }
            var intent = ReplayIntent(source: "local-test", trackID: "fixture", title: "Fixture", artist: "",
                                      frames: frames, model: model.rawValue, quality: hq ? "Inst HQ3" : "Responsive",
                                      continuous: false, limit: 2_000_000_000)
            if arguments.contains("--overhead") {
                try measureCapture(dry, intent: intent, store: store, weights: digest,
                                   model: separator, plan: plan)
                return 0
            }
            let blockedSkip = arguments.contains("--blocked-skip")
            let service = blockedSkip || arguments.contains("--service-fixture") || arguments.contains("--paced")
            let listening: (@Sendable () -> Bool)?
            if service {
                intent.source = hq ? "com.spotify.client" : "com.apple.Music"
                intent.musicEQKey = hq ? nil : "off"
                intent.trackID = hq ? "spotify:track:0123456789abcdefghijkl" : "1234567890ABCDEF"
                guard ReplayControl.validTrack(source: intent.source, id: intent.trackID) else { throw ReplayError.invalid }
                let pass = ReplayPass(frames: frames, now: 0)
                intent.pass = pass
                pass.observe(position: 0, now: 0)
                for i in 1...max(1, frames / ReplayIndex.rate) {
                    pass.observe(position: Double(i), now: Double(i))
                }
                listening = { true }
            } else { listening = nil }
            let first = try ReplayPipeline(intent: intent, store: store, weights: digest,
                                           channels: channels, verifiedStart: !service, listening: listening)
            let streaming = StreamingSeparator(separator: separator, plan: plan)
            var sent = 0, emitted = 0
            var hashes = Array(repeating: SHA256(), count: channels)
            while emitted < frames {
                let end = min(frames, sent + plan.step)
                if sent < end {
                    guard case .live(let block) = first.accept(dry.map { Array($0[sent..<end]) }, sourceFrame: sent)
                    else { throw ReplayError.invalid }
                    streaming.append(left: block[0], right: block[1])
                    sent = end
                } else {
                    let zeros = [Float](repeating: 0, count: plan.step)
                    streaming.append(left: zeros, right: zeros)
                }
                if streaming.canProcess {
                    let startedProcessing = ContinuousClock.now
                    let block = streaming.process()
                    let elapsed = (ContinuousClock.now - startedProcessing).seconds
                    guard separator.failures == 0 else { throw ReplayError.invalid }
                    let n = min(block[0].count, frames - emitted)
                    for c in hashes.indices {
                        block[c].prefix(n).withUnsafeBytes { hashes[c].update(bufferPointer: $0) }
                    }
                    first.capture(block, elapsed: elapsed)
                    store.queue.sync {}
                    emitted += n
                }
            }
            let ok = Atomic(false)
            if service {
                intent.pass?.end(now: Double(frames) / Double(ReplayIndex.rate))
                first.finishListening { ok.store($0, ordering: .releasing) }
                intent.pass = nil
            }
            else { first.finish(verifiedEnd: true) { ok.store($0, ordering: .releasing) } }
            store.queue.sync {}
            guard ok.load(ordering: .acquiring) else { throw ReplayError.incomplete }
            print("First pass including storage", ContinuousClock.now - captureStart)
            let bytes = try store.queue.sync { try store.open().1.entries.first?.bytes ?? 0 }
            let clock = ContinuousClock()
            let started = clock.now
            let initialBytes = footprint()
            var peakBytes = initialBytes ?? 0
            let replay = try ReplayPipeline(intent: intent, store: store, weights: digest,
                                            channels: channels, verifiedStart: !service, listening: listening)
            var read = 0
            let gpu = separator.cumulativeGPUSeconds
            var expectedLeft = [Float]()
            var replayHashes = Array(repeating: SHA256(), count: channels)
            for start in stride(from: 0, to: frames, by: 4_410) {
                let end = min(frames, start + 4_410)
                switch replay.accept(dry.map { Array($0[start..<end]) }, sourceFrame: start) {
                case .collecting: continue
                case .live: print("Fallback at frame", start); throw ReplayError.ambiguous
                case .cached(let block):
                    if read == 0 { print("Startup input", end, "frames, offline processing", clock.now - started) }
                    if blockedSkip { expectedLeft += block[0] }
                    let next = read + block[0].count
                    guard block[channels].elementsEqual(dry[0][read..<next]),
                          block[channels + 1].elementsEqual(dry[1][read..<next]) else { throw ReplayError.invalid }
                    peakBytes = max(peakBytes, footprint() ?? 0)
                    for c in replayHashes.indices {
                        block[c].withUnsafeBytes { replayHashes[c].update(bufferPointer: $0) }
                    }
                    read = next
                }
            }
            guard read == frames, gpu == separator.cumulativeGPUSeconds else { throw ReplayError.incomplete }
            print("Replayed", read, "frames,", bytes, "bytes, Original exact, no additional foreground inference")
            if let initialBytes { print("Sampled replay footprint increase (bytes)", peakBytes - initialBytes) }
            let identical = hashes.indices.allSatisfy { hashes[$0].finalize() == replayHashes[$0].finalize() }
            print("All stems bit-identical after gain tracking:", identical)
            guard identical else { throw ReplayError.invalid }
            if service {
                print("Verified complete service capture", intent.source)
                if blockedSkip {
                    try verifyBlockedSkip(dry, expectedLeft: expectedLeft, intent: intent, store: store,
                                          separator: separator, model: model)
                }
                if !arguments.contains("--paced") { return 0 }
            }
            if !service && !arguments.contains("--file") {
                for position in [frames / 2, 0] {
                    let end = position + 22_050
                    let excerpt = dry.map { Array($0[position..<end]) }
                    let seek = try ReplayPipeline(intent: intent, store: store, weights: digest,
                                                  channels: channels, verifiedStart: false)
                    guard case .cached(let block) = seek.accept(excerpt, sourceFrame: position),
                          Array(block.suffix(2)) == excerpt, !seek.isCapturing
                    else { throw ReplayError.ambiguous }
                }
                print("Seek and repeat reacquired without capture")
                let mismatch = dry.map { Array($0.prefix(22_050).reversed()) }
                guard case .live(let intact) = replay.accept(mismatch), intact == mismatch,
                      !replay.isCapturing, !replay.isCached else { throw ReplayError.invalid }
                let opening = dry.map { Array($0.prefix(4_410)) }
                var request = intent
                request.action = .bypass
                let bypass = try ReplayPipeline(intent: request, store: store, weights: digest,
                                                channels: channels, verifiedStart: true)
                guard case .live(let passed) = bypass.accept(opening), passed == opening,
                      !bypass.isCapturing else { throw ReplayError.invalid }
                request.action = .rebuild
                let rebuild = try ReplayPipeline(intent: request, store: store, weights: digest,
                                                 channels: channels, verifiedStart: true)
                guard case .live = rebuild.accept(opening, sourceFrame: 0), rebuild.isCapturing else { throw ReplayError.invalid }
                _ = rebuild.accept(opening, sourceFrame: 0)
                guard !rebuild.isCapturing else { throw ReplayError.invalid }
                rebuild.finish(verifiedEnd: false) { _ in }
                request = intent
                request.source = "another-source"
                let other = try ReplayPipeline(intent: request, store: store, weights: digest,
                                               channels: channels, verifiedStart: false)
                guard case .live = other.accept(opening), !other.isCapturing,
                      try store.queue.sync(execute: { try store.open().1.entries.count }) == 1
                else { throw ReplayError.invalid }
                print("Verified mismatch fallback, bypass, interrupted rebuild and source isolation")
            }
            if arguments.contains("--paced") {
                intent.continuous = arguments.contains("--continuous")
                let blind = arguments.contains("--blind")
                // Enter at an arbitrary non-hop-aligned frame without a playhead hint.
                let excerpt = blind ? dry.map { Array($0.dropFirst(44_137)) } : dry
                let lookup = clock.now
                let fixture = try ReplayPipeline(intent: intent, store: store, weights: digest,
                                                 channels: channels, verifiedStart: false, listening: listening)
                print("Paced candidate open", clock.now - lookup)
                try paced(excerpt, pipeline: fixture, backend: .streaming(separator, plan, model: model),
                          pressure: arguments.contains("--evict"))
            }
            if arguments.contains("--evict") {
                if !arguments.contains("--paced") { separator.evict() }
                guard !separator.isResident else { throw ReplayError.invalid }
                let start = ContinuousClock.now
                let zeros = [Float](repeating: 0, count: plan.context)
                let output = separator.separate(left: zeros, right: zeros, count: plan.context,
                                                output: 0..<plan.step)
                guard separator.isResident, separator.failures == 0,
                      output.count == plan.step * channels else { throw ReplayError.invalid }
                print("Reload and first inference", ContinuousClock.now - start)
            }
            return identical ? 0 : 1
        } catch {
            print("Replay verification failed:", error)
            return 1
        }
    }

    /// Alternate order after warmup. Both arms use the same separator, buffers
    /// and padding. Include the writer drain and final manifest in the timed pass.
    private static func measureCapture(_ dry: [[Float]], intent: ReplayIntent, store: ReplayStore,
                                       weights: String, model: ReplayResidentModel, plan: StreamingPlan) throws {
        func pass(_ index: Int, recording: Bool) throws -> Double {
            let start = ContinuousClock.now
            var request = intent
            request.trackID = "trial-\(index)"
            let pipeline = recording ? try ReplayPipeline(intent: request, store: store, weights: weights,
                channels: model.stemNames.count * 2, verifiedStart: true) : nil
            let stream = StreamingSeparator(separator: model, plan: plan)
            var sent = 0, emitted = 0
            while emitted < intent.frames {
                let end = min(sent + plan.step, intent.frames)
                if end > sent {
                    let input = dry.map { Array($0[sent..<end]) }
                    if let pipeline {
                        guard case .live = pipeline.accept(input, sourceFrame: sent) else { throw ReplayError.invalid }
                    }
                    stream.append(left: input[0], right: input[1])
                    sent = end
                } else {
                    let pad = [Float](repeating: 0, count: plan.step)
                    stream.append(left: pad, right: pad)
                }
                if stream.canProcess {
                    let block = stream.process()
                    guard model.failures == 0 else { throw ReplayError.invalid }
                    pipeline?.capture(block, elapsed: model.lastTiming.total)
                    emitted += block[0].count
                }
            }
            if let pipeline {
                let ok = Atomic(false)
                pipeline.finish(verifiedEnd: true) { ok.store($0, ordering: .releasing) }
                store.queue.sync {}
                guard ok.load(ordering: .acquiring) else { throw ReplayError.incomplete }
            }
            return (ContinuousClock.now - start).seconds
        }
        _ = try pass(-1, recording: false)
        var off = [Double](), on = [Double]()
        for (index, enabled) in [false,true,true,false,false,true,true,false].enumerated() {
            let duration = try pass(index, recording: enabled)
            if enabled { on.append(duration) } else { off.append(duration) }
        }
        print("Capture off", off, "on", on, "overhead percent",
              100 * (on.reduce(0,+) / off.reduce(0,+) - 1))
    }

    private static func footprint() -> UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : nil
    }

    /// Keep the preceding song's model call in flight across an explicit jump.
    /// The isolated catalog and mixer are real. Only the tap and stale inference are simulated.
    private static func verifyBlockedSkip(_ dry: [[Float]], expectedLeft: [Float], intent: ReplayIntent,
                                          store: ReplayStore, separator: ReplayResidentModel,
                                          model: SeparationModel) throws {
        let tap = ReplayTestTap()
        let blocked = BlockedInference(separator)
        let resident = ReplayResidentModel(blocked, model: model)
        let plan = model == .roformer ? LatencyMode.studio.plan : SeparationModel.hq3Plan
        let engine = LiveEngine(tap: tap, backend: .streaming(resident, plan, model: model),
                                replaySource: intent.source)
        engine.fixtureStore = store
        for slot in 0..<engine.slotCount { engine.setTargetGain(slot == 0 ? 1 : 0, forSlot: slot) }
        try engine.start()
        defer {
            blocked.resume.signal()
            engine.stop()
            engine.waitForWorker()
            ReplayControl.intent.withLock { $0 = nil }
        }

        let old = [Float](repeating: 0.125, count: 882)
        for _ in 0..<(plan.latency / 441 + 5) { _ = tap.render(old) }
        guard blocked.started.wait(timeout: .now() + 3) == .success else {
            print("Previous inference did not start")
            throw ReplayError.incomplete
        }
        ReplayControl.intent.withLock { $0 = intent }
        engine.flush()
        var offset: Int?
        var checked = 0
        let start = ContinuousClock.now
        for frame in stride(from: 0, to: min(dry[0].count - 440, 88_200), by: 441) {
            let deadline = start + .milliseconds(frame / 441 * 10)
            let remaining = (deadline - ContinuousClock.now).seconds
            if remaining > 0 { Thread.sleep(forTimeInterval: remaining) }
            var input = [Float]()
            for i in frame..<(frame + 441) { input += [dry[0][i], dry[1][i]] }
            let output = tap.render(input)
            if offset == nil && output.contains(where: { $0 != 0 }) {
                guard engine.renderingReplay, !blocked.finished.load(ordering: .acquiring) else {
                    throw ReplayError.invalid
                }
                offset = frame
                print("Cached output while previous inference blocked at", frame / 441 * 10, "ms")
            }
            if frame == 33_075 {
                guard offset != nil else {
                    print("No verified output within 750 ms of skip")
                    throw ReplayError.incomplete
                }
                blocked.resume.signal()
            }
            if let offset, frame - offset >= 882 {
                for i in 0..<441 where output[i * 2] != expectedLeft[frame - offset + i] {
                    print("Wrong cached stem sample at", frame + i)
                    throw ReplayError.invalid
                }
                checked += 441
            }
        }
        guard checked >= 44_100, blocked.finished.load(ordering: .acquiring),
              blocked.calls.load(ordering: .acquiring) == 1, engine.renderingReplay,
              engine.stats.underruns == 0 else { throw ReplayError.invalid }
        print("PASS blocked skip,", checked, "exact solo frames across stale completion")
    }

    private static func paced(_ dry: [[Float]], pipeline: ReplayPipeline, backend: LiveEngine.Backend,
                              pressure: Bool) throws {
        let tap = ReplayTestTap()
        let engine = LiveEngine(tap: tap, backend: backend)
        engine.fixturePipeline = pipeline
        for slot in 0..<engine.slotCount { engine.setTargetGain(slot == engine.slotCount - 1 ? 1 : 0, forSlot: slot) }
        let before = engine.cumulativeGPUSeconds
        try engine.start()
        defer { engine.stop(); engine.waitForWorker() }
        let clock = ContinuousClock()
        let start = clock.now
        var offset: Int?
        var errors = 0
        var mutedFrames = 0
        let cpu = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
        let frames = dry[0].count
        for frame in stride(from: 0, to: frames + 441_000, by: 441) {
            if pressure && frame == 44_100 { engine.requestReplayEviction() }
            // Mute everything, then restore Original, allowing one callback per ramp.
            if let offset, frame - offset == 88_200 { engine.setTargetGain(0, forSlot: engine.slotCount - 1) }
            if let offset, frame - offset == 132_300 { engine.setTargetGain(1, forSlot: engine.slotCount - 1) }
            let count = min(441, max(0, frames - frame))
            var input = [Float](repeating: 0, count: 882)
            for i in 0..<count {
                input[2 * i] = dry[0][frame + i]
                input[2 * i + 1] = dry[1][frame + i]
            }
            let out = tap.render(input)
            if offset == nil && out.contains(where: { $0 != 0 }) { offset = frame }
            if let offset {
                let index = frame - offset
                if index >= frames { break }
                if index > 88_200 && index < 132_300 {
                    mutedFrames += 441
                    if out.contains(where: { $0 != 0 }) { errors += 441 }
                } else if index > 600 && index != 88_200 && index != 132_300 {
                    // A partial last callback has the mixer's deliberate 3 ms
                    // drain fade. Validate every faded sample and its silent padding.
                    let valid = min(441, frames - index)
                    let fade = valid < 441 ? min(valid, 132) : 0
                    for i in 0..<valid {
                        let gain: Float = i < valid - fade ? 1 : Float(valid - i - 1) * (1 / Float(fade))
                        if out[2 * i] != dry[0][index + i] * gain ||
                           out[2 * i + 1] != dry[1][index + i] * gain { errors += 1 }
                    }
                    if out.dropFirst(valid * 2).contains(where: { $0 != 0 }) { errors += 1 }
                }
            }
            let wait = (start + .milliseconds((frame / 441 + 1) * 10) - clock.now).seconds
            if wait > 0 { Thread.sleep(forTimeInterval: wait) }
        }
        print("Paced mixer startup (frames)", offset ?? -1, "wrong frames after fade", errors,
              "underruns", engine.stats.underruns)
        let used = Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID) - cpu) / 1e9
        print("Muted frames checked", mutedFrames, "process CPU (% of one core)", 100 * used / (clock.now - start).seconds,
              "additional inference seconds", engine.cumulativeGPUSeconds - before)
        guard offset != nil, errors == 0, before == engine.cumulativeGPUSeconds,
              engine.stats.underruns == 0 else { throw ReplayError.invalid }
    }
}

private nonisolated final class BlockedInference: StreamingChunkModel {
    let started = DispatchSemaphore(value: 0)
    let resume = DispatchSemaphore(value: 0)
    let calls = Atomic(0)
    let finished = Atomic(false)
    let stemNames: [String]
    let lastTiming: ChunkSeparator.Timing
    let cumulativeGPUSeconds = 0.0
    let failures = 0

    init(_ model: ReplayResidentModel) {
        stemNames = model.stemNames
        lastTiming = model.lastTiming
    }

    func separate(left: UnsafePointer<Float>, right: UnsafePointer<Float>, count: Int,
                  output: Range<Int>?) -> [Float] {
        if calls.add(1, ordering: .relaxed).newValue == 1 {
            started.signal()
            _ = resume.wait(timeout: .now() + 5)
            finished.store(true, ordering: .releasing)
        }
        return [Float](repeating: 0.75, count: (output?.count ?? count) * stemNames.count * 2)
    }
    func releaseCache() {}
}

private nonisolated final class ReplayTestTap: EngineTap {
    let sampleRate = 44_100.0
    let outputDeviceName = "Replay test"
    let outputDeviceID: AudioObjectID = 0
    let deviceID: AudioObjectID = 0
    private var callback: ProcessTap.Render?
    func start(_ render: @escaping ProcessTap.Render) throws { callback = render }
    func stop() { callback = nil }

    func render(_ input: [Float]) -> [Float] {
        var output = [Float](repeating: 0, count: input.count)
        output.withUnsafeMutableBytes { buffer in
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                mNumberChannels: 2, mDataByteSize: UInt32(buffer.count), mData: buffer.baseAddress))
            input.withUnsafeBufferPointer { callback?($0.baseAddress, 2, &list, input.count / 2) }
        }
        return output
    }
}
#endif
