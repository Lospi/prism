struct Identity: StreamingChunkModel {
    let stemNames = ["mix"]
    let lastTiming = ChunkSeparator.Timing()
    let cumulativeGPUSeconds = 0.0
    let failures = 0
    func releaseCache() {}
    func separate(left: UnsafePointer<Float>, right: UnsafePointer<Float>, count: Int, output: Range<Int>?) -> [Float] {
        let range = output ?? (0..<count)
        return range.map { left[$0] } + range.map { right[$0] }
    }
}

enum Scenario: CaseIterable { case buffered, retiring, short, interrupted, invalid }
func verify(_ scenario: Scenario) throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let vault = try ReplayVault(root: root, key: SymmetricKey(size: .bits256))
    let store = ReplayStore(root: root, vault: vault)
    let n = ReplayIndex.rate
    let rate = Double(n)
    let pass = ReplayPass(frames: 4*n, now: 0, musicOpening: true)
    var intent = ReplayIntent(source: "com.apple.Music", trackID: "fixture", title: "", artist: "",
        frames: 4*n, model: "test", quality: "Studio", continuous: false, limit: 50_000_000)
    intent.pass = pass
    var replay: ReplayPipeline? = try ReplayPipeline(intent: intent, store: store, weights: "test", channels: 2,
        verifiedStart: false, previousFrames: 0, listening: { true })
    var retiring: ReplayPipeline?
    var requestedReplay: ReplayIntent? = intent
    var recovery = InstantReplayRecovery()
    let serviceInput = true
    let outputRing = RingBuffer(channels: 4, capacity: n*3)
    let replayRecovering = Atomic(false), replayDelay = Atomic(0), running = Atomic(true)
    let inputRing = RingBuffer(channels: 2, capacity: n*3)
    let toModel: StreamResampler? = nil
    let pendingInputFailure: ServiceCaptureOutcome? = nil
    var peakMonitor = ReplayPipeline.PeakMonitor()
    let separator = Identity()
    let streaming = StreamingSeparator(separator: separator, plan: .seconds(context: 6, step: 2, lookahead: 1, crossfade: 0))
    let clock = ContinuousClock()
    var idleSince = clock.now
// WORKER
    _ = idleSince
    let dry = Array(synthTrack(frames: 4*n, sampleRate: rate, seed: 451).suffix(2))
    let split = scenario == .retiring ? 4*n : 3*n
    let initial = dry.map { Array($0.prefix(split)) }
    pass.observe(position: 0.2, now: 0.2)
    for i in 1...4 { pass.observe(position: Double(i), now: Double(i)) }
    _ = replay!.accept(initial)
    streaming.append(left: initial[0], right: initial[1])
    replay!.capture(streaming.process(), elapsed: 0.1)
    if scenario != .interrupted { pass.end(now: 4.437) }
    if scenario == .retiring { resetReplay(terminal: true) }
    var buffered = dry.map { Array($0.dropFirst(split)) }
    if scenario == .short { buffered = buffered.map { Array($0.dropLast()) } }
    if scenario == .invalid { buffered[0][0] = .nan }
    inputRing.write(buffered)
    let boundary = inputRing.writePosition
    inputRing.write([[Float]](repeating: [Float](repeating: 0.4, count: n), count: 2))
    finishBeforeSkip(frame: boundary, stamp: 4)
    resetReplay()
    precondition(!recovery.isPriming(consumed: 0) && requestedReplay == nil && inputRing.readPosition == 0)
    let entries = try store.queue.sync { try store.open().1.entries }
    if scenario == .buffered || scenario == .retiring {
        precondition(entries.count == 1 && entries[0].isComplete)
        let reader = try ReplayReader(entry: entries[0], vault: vault, channels: 2)
        let saved = try reader.render(dry, frame: 0, gain: 1)
        precondition(saved == dry + dry)
        if scenario == .buffered {
            try verifyLivePrefix(intent: intent, store: store, dry: dry)
            try verifyLateHandoff(intent: intent, store: store, dry: dry)
            for opening in [Opening.cached, .mismatch, .writer, .unowned] {
                try verifyOpening(opening, intent: intent, store: store, dry: dry)
            }
            store.queue.sync {}
        }
    } else {
        precondition(entries.isEmpty)
    }
    print("PASS", scenario)
}
for scenario in Scenario.allCases { try verify(scenario) }

// Use a short step so the separator emits live audio before the last probe.
// The drain must contain only the remaining live frames, even when the
// final read straddles the transition into the predicted cached interval.
func verifyLateHandoff(intent: ReplayIntent, store: ReplayStore, dry: [[Float]]) throws {
    let rate = ReplayIndex.rate
    let half = rate / 2
    let streaming = StreamingSeparator(separator: Identity(), plan: .seconds(context: 6, step: 1, lookahead: 0.5, crossfade: 0))
    var request = intent
    request.pass = ReplayPass(frames: request.frames, now: 0, musicOpening: true)
    let pipeline = try ReplayPipeline(intent: request, store: store, weights: "test", channels: 2,
                                      verifiedStart: false, listening: { true }, retryAfterJump: true)
    let foreign = Array(synthTrack(frames: 5 * half, sampleRate: Double(rate), seed: 742).suffix(2))
    let input = (0..<2).map { foreign[$0] + dry[$0][rate..<(2 * rate)] }
    var output = [[Float]](repeating: [], count: 4)
    func emit(_ block: [[Float]]) {
        for c in output.indices { output[c] += block[c] }
    }
    for i in 0..<6 {
        let end = (i + 1) * half + (i == 5 ? 377 : 0)
        guard case .live(let block) = pipeline.accept(input.map { Array($0[(i * half)..<end]) }) else {
            throw ReplayError.invalid
        }
        streaming.append(left: block[0], right: block[1])
        if streaming.canProcess { emit(streaming.process()) }
    }
    precondition(!output[0].isEmpty && !pipeline.isCached)
    guard case .cached(let block) = pipeline.accept(input.map { Array($0.dropFirst(6 * half + 377)) }) else {
        throw ReplayError.invalid
    }
    emit(streaming.drainPending(nextLeft: block[2], nextRight: block[3]))
    emit(block)
    precondition(output == input + input && streaming.pending == 0 && pipeline.takeUnverifiedInput() == nil)
    print("PASS final probe after live output, exact separator drain and cached handoff")
}

// Drive the real separator's short live tail into the first cached block.
// A worker read straddles the retry boundary, so dropping its remainder
// or draining the whole read twice would shift both the mix and Original.
func verifyLivePrefix(intent: ReplayIntent, store: ReplayStore, dry: [[Float]]) throws {
    let rate = ReplayIndex.rate
    let live = Array(synthTrack(frames: rate, sampleRate: Double(rate), seed: 987).suffix(2))
        .map { Array($0.prefix(rate / 2)) }
    let clean = dry.map { Array($0[rate..<(rate + rate / 2)]) }
    var request = intent
    request.pass = ReplayPass(frames: request.frames, now: 0, musicOpening: true)
    let pipeline = try ReplayPipeline(intent: request, store: store, weights: "test", channels: 2,
                                      verifiedStart: false, listening: { true }, retryAfterJump: true)
    let streaming = StreamingSeparator(separator: Identity(), plan: .seconds(context: 6, step: 2, lookahead: 1))
    let input = (0..<2).map { live[$0] + clean[$0].prefix(377) }
    guard case .live(let prefix) = pipeline.accept(input), prefix == live else { throw ReplayError.invalid }
    streaming.append(left: prefix[0], right: prefix[1])
    guard case .cached(let block) = pipeline.accept(clean.map { Array($0.dropFirst(377)) }) else {
        throw ReplayError.invalid
    }
    let tail = streaming.drainPending(nextLeft: block[2], nextRight: block[3])
    precondition(streaming.pending == 0 && pipeline.takeUnverifiedInput() == nil)
    for channel in 0..<4 {
        precondition(tail[channel] + block[channel] == live[channel % 2] + clean[channel % 2])
    }
    print("PASS ordered live prefix and verified cached continuation across a split read")
}

// Exercise the same two paths the worker evaluates after Music confirms
// its clock. Keep the input cursor well past the opening, as on rapid skips.
enum Opening { case cached, mismatch, writer, unowned }
func verifyOpening(_ scenario: Opening, intent: ReplayIntent, store: ReplayStore, dry: [[Float]]) throws {
    let rate = 96_000.0, modelRate = 44_100.0
    let inputRing = RingBuffer(channels: 2, capacity: 192_000, history: 192_000)
    let streaming = StreamingSeparator(separator: Identity(), plan: .seconds(context: 6, step: 2, lookahead: 1))
    let captureLog = Logger(subsystem: "Prism.Tests", category: "opening")
    let awaitingSignal = false, historyFloor = 0, lastUnsafeInputEnd = 0
    var alignment: (ReplayPass, Int)?
    var boundary: Int?
    var prefix: [[Float]]?
    var request = intent
    if scenario == .writer { request.trackID = "uncached" }
    let start = ProcessInfo.processInfo.systemUptime - 0.70
    let pass = ReplayPass(frames: request.frames, now: start, musicOpening: true)
    request.pass = pass
    let requestedReplay: ReplayIntent? = scenario == .unowned ? nil : request
    let replay = try requestedReplay.map {
        try ReplayPipeline(intent: $0, store: store, weights: "test", channels: 2,
                           verifiedStart: false, listening: { true })
    }
    replay?.beginProvisionalOpening()
    let padding = [Float](repeating: 0, count: 4_800)
    inputRing.write(dry.map { padding + $0.prefix(62_400) })
    var device = inputRing.readAll()
    let trimmedFrames = StreamResampler.trimStartupPadding(&device)
    let openingCursor = inputRing.readPosition - device[0].count
    let openingAtStartup = true
    precondition(trimmedFrames == padding.count)
// OPENING
    switch scenario {
    case .cached:
        guard case .cached = replay!.accept(dry.map { Array($0.prefix(22_050)) }) else { throw ReplayError.invalid }
    case .mismatch:
        let other = synthTrack(frames: 22_050, sampleRate: modelRate, seed: 88)
        let samples = Array(other.suffix(2))
        guard case .live(let returned) = replay!.accept(samples), returned == samples else { throw ReplayError.invalid }
    case .writer:
        let converted = StreamResampler(from: rate, to: modelRate, channels: 2)!.process(device)
        guard case .live = replay!.accept(converted) else { throw ReplayError.invalid }
        streaming.append(left: converted[0], right: converted[1])
    case .unowned: break
    }
    pass.observe(position: 0.06, now: start + 0.06)
    pass.observe(position: 0.70, now: start + 0.70)
    precondition(pass.openingOrigin != nil)
    recoverOpening(pass, jumping: false, boundary: &boundary, prefix: &prefix)
    checkOpening()
    precondition(alignment == nil && boundary == nil && prefix == nil)
    switch scenario {
    case .unowned:
        precondition(!pass.valid, "A genuinely unavailable opening must still be rejected")
    case .writer:
        precondition(pass.valid && replay!.isCapturing && !replay!.provisionalOpening && !pass.requiresOpeningProof)
        replay!.invalidateCapture()
    case .cached, .mismatch:
        precondition(pass.valid && !replay!.isCapturing && replay!.isCached == (scenario == .cached))
    }
    print("PASS 96 kHz worker opening", scenario)
}
