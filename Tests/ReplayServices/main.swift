import CryptoKit
import Foundation
import Synchronization

// Transport evidence is independent of frame totals. A terminal timestamp
// alone, a stale sample, or an unconfirmed resume must never authorize a save.
func checkBoundaries() {
    func fresh() -> ReplayPass { ReplayPass(frames: 4 * ReplayIndex.rate, now: 0) }
    // Only the initial offset can be corrected. A Music clock that remains
    // at zero through 1.107 s can still start moving on the following poll.
    for (delay, firstMovement) in [(0.0, 0.5), (0.23, 0.5), (0.41, 0.5), (0.5, 0.6),
                                   (0.7, 0.8), (1.107, 1.14), (1.9, 2.0),
                                   (2.5, 2.6), (3.0, 3.125), (3.0, 3.75)] {
        let opening = ReplayPass(frames: 4 * ReplayIndex.rate, now: 0, musicOpening: true)
        opening.observe(position: 0, now: 0.01)
        if delay >= 0.8 {
            opening.observe(position: 0, now: 0.8)
        }
        if delay >= 1.107 {
            opening.observe(position: 0, now: 1.107)
        }
        if delay == 3 {
            opening.observe(position: 0, now: 3)
        }
        precondition(opening.awaitingClock && opening.valid)
        opening.observe(position: firstMovement - delay, now: firstMovement)
        precondition(!opening.awaitingClock && opening.valid && opening.lateOrigin == nil)
        for i in 1...4 { opening.observe(position: Double(i), now: Double(i) + delay) }
        opening.end(now: 4 + delay)
        precondition(opening.ended)
    }
    for (position, time) in [(0.9, 0.9), (0.6, 0.1)] {
        let bad = ReplayPass(frames: 4 * ReplayIndex.rate, now: 0, musicOpening: true)
        bad.observe(position: position, now: time)
        bad.resolveOpening(recovered: false)
        precondition(!bad.valid)
    }
    for (position, time) in [(0.0, 3.001), (0.125, 3.25), (0.875, 3.875)] {
        let bad = ReplayPass(frames: 4 * ReplayIndex.rate, now: 0, musicOpening: true)
        bad.observe(position: 0, now: 1.107)
        bad.observe(position: 0, now: 3)
        precondition(bad.awaitingClock && bad.valid)
        bad.observe(position: position, now: time)
        precondition(!bad.valid)
    }
    // Diagnostic beta observations at 14:56 and 14:57. A silent gap
    // is not required, but duplicated script results are not independent.
    for delay in [0.484, 0.604, 1.343, 1.522128] {
        let clock = ReplayPass(frames: 4 * ReplayIndex.rate, now: 0, musicOpening: true)
        clock.observe(position: delay + 0.3, now: 0.3)
        clock.observe(position: delay + 0.34, now: 0.34)
        precondition(clock.needsConfirmation)
        precondition(clock.bufferedStart(onset: nil, estimate: 100, floor: 0, continuous: true) == nil)
        clock.observe(position: delay + 0.85, now: 0.85)
        precondition(!clock.needsConfirmation)
        precondition(clock.bufferedStart(onset: nil, estimate: 100, floor: 0, continuous: true) == 100)
        precondition(clock.bufferedStart(onset: nil, estimate: 100, floor: 101, continuous: true) == nil)
        precondition(clock.bufferedStart(onset: nil, estimate: 100, floor: 0, continuous: false) == nil)
        precondition(clock.bufferedStart(onset: 99, estimate: 100, floor: 0, continuous: true) == 99)
        clock.resolveOpening(recovered: true)
        clock.observe(position: 3.2, now: 3.2 - delay)
        if delay > 1.5 { clock.observe(position: 4, now: 4 - delay + 0.28) }
        clock.end(now: 4)
        precondition(clock.ended)
    }
    let disagree = ReplayPass(frames: 4 * ReplayIndex.rate, now: 0, musicOpening: true)
    disagree.observe(position: 0.9, now: 0.3)
    disagree.observe(position: 1.5, now: 0.8)
    precondition(!disagree.valid)
    let expired = ReplayPass(frames: 4 * ReplayIndex.rate, now: 0, musicOpening: true)
    expired.resolveOpening(recovered: false)
    expired.observe(position: 0.82, now: 0)
    precondition(!expired.valid)
    let seek = ReplayPass(frames: 4 * ReplayIndex.rate, now: 0, musicOpening: true)
    seek.observe(position: 0.1, now: 0.51)
    seek.observe(position: 0.6, now: 1.51)
    precondition(!seek.valid)
    let missing = fresh()
    missing.end(now: 4)
    precondition(!missing.ended)
    let late = fresh()
    late.observe(position: 1, now: 1)
    precondition(!late.valid)
    let stale = fresh()
    stale.observe(position: 0, now: 0)
    stale.observe(position: 3, now: 3)
    stale.end(now: 4)
    precondition(!stale.ended)
    let duplicate = fresh()
    precondition(duplicate.claim() && !duplicate.claim())
    let paused = fresh()
    paused.observe(position: 0, now: 0)
    paused.observe(position: 2, now: 2)
    paused.pause(now: 2.5)
    paused.resume(now: 5)
    paused.end(now: 6.5)
    precondition(!paused.ended)
    let gap = fresh()
    for i in 0..<4 { gap.observe(position: Double(i), now: Double(i)) }
    gap.cancel()
    gap.end(now: 4)
    precondition(!gap.ended)
    let overrun = fresh()
    for i in 0..<4 { overrun.observe(position: Double(i), now: Double(i)) }
    overrun.end(now: 4.5)
    precondition(!overrun.ended)

    // Music held its final rounded playhead while the notification was
    // still in flight. Only the intervening steady-state polls are synthetic.
    let held = ReplayPass(frames: 8_461_291, now: 110193.973926, musicOpening: true)
    held.observe(position: 0.513, now: 110194.176130)
    held.observe(position: 1.177, now: 110194.840167)
    held.resolveOpening(recovered: true)
    for second in 2...188 {
        held.observe(position: Double(second), now: 110193.663 + Double(second))
    }
    held.observe(position: 188.679993, now: 110382.343208)
    held.observe(position: 189.679993, now: 110383.343404)
    held.observe(position: 191.072006, now: 110384.734905)
    held.observe(position: 191.865997, now: 110385.843299)
    precondition(held.valid && !held.ended && held.confirmedEnd == nil)
    held.end(now: 110386.153313)
    precondition(held.ended)
}
checkBoundaries()

func run(_ source: String, _ id: String) throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let key = SymmetricKey(size: .bits256)
    func fresh() throws -> ReplayStore {
        ReplayStore(root: root, vault: try ReplayVault(root: root, key: key))
    }
    let rate = ReplayIndex.rate
    let data = synthTrack(frames: 4 * rate, sampleRate: Double(rate), seed: 451)
    let dry = Array(data.suffix(2))
    let intent = ReplayIntent(source: source, trackID: id, title: "Fixture", artist: "Test", frames: rate * 4,
        model: "test", quality: "Studio", continuous: false, limit: 100_000_000)
    let store = try fresh()
    let active = Mutex(false)
    func pipeline(_ store: ReplayStore, prior: Int = 0, pass: ReplayPass? = nil,
                  rebuild: Bool = false, hint: (@Sendable () -> Double?)? = nil,
                  retryAfterJump: Bool = false) throws -> ReplayPipeline {
        var request = intent
        request.pass = pass
        if rebuild {
            try store.queue.sync {
                try store.open().1.queueRebuild(source: intent.source, trackID: intent.trackID, model: intent.model,
                    musicEQKey: intent.musicEQKey)
            }
            request.action = .rebuild
        }
        return try ReplayPipeline(intent: request, store: store, weights: "v1", channels: 8, verifiedStart: false,
            previousFrames: prior, positionHint: hint, listening: { active.withLock { $0 } },
            retryAfterJump: retryAfterJump)
    }
    func advance(_ pass: ReplayPass) {
        pass.observe(position: 0.05, now: 0.05)
        for i in 1...3 { pass.observe(position: Double(i), now: Double(i)) }
    }
    func checkContents(_ store: ReplayStore, ids: [UUID]) throws {
        let saved = try store.queue.sync { try store.open().1.entries }
        precondition(saved.map(\.id) == ids && saved.allSatisfy(\.isComplete))
        let files = try FileManager.default.contentsOfDirectory(atPath: root.path)
        precondition(Set(files.compactMap(UUID.init(uuidString:))) == Set(ids), "staged fragments left behind")
    }
    do { _ = try pipeline(store); fatalError("inactive capture") } catch ReplayError.invalid {}
    active.withLock { $0 = true }

    // The device grid can miss peaks that the converter reconstructs.
    // Exercise the same validation, capture and encrypted readback as live use.
    func checkConversion() throws {
        typealias Check = ReplayPipeline.InputCheck
        let left = (0..<192_000).map { i -> Float in i % 4 < 2 ? 0.8 : -0.8 }
        let original = [left, left.map { -0.9 * $0 }]
        guard let converter = StreamResampler(from: 48_000, to: Double(rate), channels: 2)
        else { fatalError("resampler unavailable") }
        let converted = converter.process(original)
        precondition(converted[0].count > rate && converted[0].contains { abs($0) > 1.1 })
        var audio = data
        // A smooth 96 kHz crest with the same peak and 119 consecutive
        // full-scale frames as the reported failure. No captured audio.
        let crestPeak: Float = 1.188571
        let step = acos(1 / Double(crestPeak)) / 59.5
        let crest = (-480..<480).map { crestPeak * Float(cos(step * Double($0))) }
        let center = Array(crest[421...539])
        precondition(center.count == 119 && center.min()! > 1 && center.max() == crestPeak)
        precondition(crest[420] < 1 && crest[540] < 1)
        var peakMonitor = ReplayPipeline.PeakMonitor()
        let stereo = [crest, crest.map { -$0 }]
        for part in [0..<480, 480..<960] {
            let input = stereo.map { Array($0[part]) }
            guard case .clean = peakMonitor.inspect(input, rate: 96_000)
            else { fatalError("smooth over-range peak split across input blocks") }
        }
        let smoothCheck = peakMonitor.inspect(stereo, rate: 96_000)
        guard case .clean = smoothCheck, peakMonitor.peak == crestPeak,
              let downsample = StreamResampler(from: 96_000, to: Double(rate), channels: 2)
        else { fatalError("smooth peak must be accepted") }
        let smooth = downsample.process(stereo)
        precondition(smooth[0].contains { $0 > 1 })
        for channel in 0..<2 {
            audio[8 + channel].replaceSubrange(1000..<(1000 + smooth[channel].count), with: smooth[channel])
            audio[8 + channel].replaceSubrange(rate..<(rate * 2), with: converted[channel].prefix(rate))
        }
        let signal = Array(audio.suffix(2))
        func attempt(_ check: Check, excessive: Bool = false) throws {
            let pass = ReplayPass(frames: intent.frames, now: 0)
            let stream = try pipeline(store, pass: pass)
            advance(pass)
            guard case .live(let output) = stream.accept(signal, deviceCheck: check), output == signal
            else { fatalError("capture altered the live signal") }
            var block = audio
            if excessive { block[9][rate] = 1.5 }
            stream.capture(block, elapsed: 1)
            pass.end(now: 4)
            stream.finishListening()
            store.queue.sync {}
        }
        func inspect(_ input: [[Float]]) -> Check {
            var monitor = ReplayPipeline.PeakMonitor()
            return monitor.inspect(input, rate: 48_000)
        }
        guard case .rejected(.nonfiniteAudio) = inspect([[0], [.nan]]),
              case .rejected(.malformedAudio) = inspect([[0], []]) else { fatalError("invalid input") }

        var isolated = ReplayPipeline.PeakMonitor()
        let isolatedInput: [[Float]] = [[0, 0, 0, 0, 0, 0], [1, 0, -1, 0, 1.01, 0]]
        for _ in 0..<12 {
            guard case .clean = isolated.inspect(isolatedInput, rate: 48_000)
            else { fatalError("isolated peaks should be accepted across calls") }
        }
        let isolatedCheck = isolated.inspect(isolatedInput, rate: 48_000)
        guard case .clean = isolatedCheck else { fatalError("isolated peaks") }

        let alternating: [[Float]] = [
            (0..<24).map { $0.isMultiple(of: 2) ? 1 : 0 },
            (0..<24).map { $0.isMultiple(of: 2) ? 0 : -1 },
        ]
        guard case .clean = inspect(alternating) else { fatalError("channel independence") }
        var clipped = ReplayPipeline.PeakMonitor()
        let plateau = (0..<24).map { $0.isMultiple(of: 2) ? crestPeak : crestPeak.nextUp }
        guard case .clean = clipped.inspect([Array(plateau.prefix(23)), Array(repeating: 0, count: 23)], rate: 96_000),
              case .rejected(.clippedInput) = clipped.inspect([[crestPeak], [0]], rate: 96_000)
        else { fatalError("flat over-range plateau across input blocks") }
        for (sampleRate, threshold) in [(44_100.0, 12), (48_000.0, 12), (96_000.0, 24)] {
            var monitor = ReplayPipeline.PeakMonitor()
            let short = Array(repeating: Float(-1), count: threshold - 1)
            guard case .clean = monitor.inspect([short, Array(repeating: 0, count: short.count)], rate: sampleRate),
                  case .rejected(.clippedInput) = monitor.inspect([[-1], [0]], rate: sampleRate)
            else { fatalError("sustained clipping boundary at \(sampleRate) Hz") }
        }
        let sustained = inspect([Array(repeating: 1, count: 12), Array(repeating: 0, count: 12)])
        let excessivePeak = inspect([[-Float(2).squareRoot()], [0]])
        for check in [sustained, excessivePeak] {
            guard case .rejected(.clippedInput) = check else { fatalError("source clipping") }
            try attempt(check)
            try checkContents(store, ids: [])
        }
        try attempt(.unchecked)
        try checkContents(store, ids: [])
        try attempt(inspect(original), excessive: true)
        try checkContents(store, ids: [])
        try attempt(smoothCheck)
        let reopened = try fresh()
        let (vault, entries) = try reopened.queue.sync {
            let pair = try reopened.open()
            return (pair.0, pair.1.entries)
        }
        precondition(entries.count == 1 && entries[0].isComplete)
        let reader = try ReplayReader(entry: entries[0], vault: vault, channels: 8)
        let rendered = try reader.render(signal, frame: 0, gain: 1)
        precondition(rendered == audio)
        try store.queue.sync { try store.open().1.remove(entries[0].id) }
        try checkContents(store, ids: [])
        print("PASS checked resampling, clipping, invalid input, peak bounds and lossless readback")
    }
    try checkConversion()

    if source == "com.apple.Music" {
        // Never promote an unconfirmed clock or substitute newer audio for
        // one frame that the separator has already emitted.
        for provisional in [false, true] {
            let pass = ReplayPass(frames: intent.frames, now: 0, musicOpening: true)
            let stream = try pipeline(store, prior: 64, pass: pass)
            pass.observe(position: 0.2, now: 0.2)
            if provisional {
                stream.beginProvisionalOpening()
                stream.resolveProvisionalOpening(offset: 0)
            } else {
                pass.observe(position: 0.5, now: 0.5)
                pass.resolveOpening(recovered: true)
                stream.alignBufferedOpening(offset: -65)
            }
            precondition(!pass.valid && !stream.isCapturing)
            try checkContents(store, ids: [])
        }

        // 16:11 Music announced the song before its first moving reading.
        // The input cursor was still earlier. Preserve these measured offsets
        // and the 15,773-frame raw deficit on a shorter four-second fixture.
        let cursor = 113811.32328454168
        let deviceRate = 96_000.0
        let prefixFrames = Int(((113812.4185475 - cursor) * Double(rate)).rounded())
        let previous = synthTrack(frames: prefixFrames, sampleRate: Double(rate), seed: 782)
        let mixed = zip(previous, data).map { $0 + $1 }
        let submitted = intent.frames - 15_773
        let remaining = mixed[0].count - submitted
        enum Tail: CaseIterable { case complete, missingInput, missingOutput }
        for provisional in [true, false] {
            for tail in Tail.allCases {
                let pass = ReplayPass(frames: intent.frames, now: 113812.145962, musicOpening: true)
                let stream = try pipeline(store, prior: 64, pass: pass)
                func feed(_ range: Range<Int>) {
                    let block = mixed.map { Array($0[range]) }
                    let input = Array(block.suffix(2))
                    guard case .live(let output) = stream.accept(input, deviceCheck: .clean),
                          output == input else { fatalError("opening alignment changed live playback") }
                    stream.capture(block, elapsed: 0.1)
                    store.queue.sync {}
                }
                if provisional {
                    stream.beginProvisionalOpening()
                    stream.capture(previous.map { Array($0.prefix(64)) }, elapsed: 0.01)
                    feed(0..<(2 * rate))
                }
                pass.observe(position: 0, now: 113812.291744)
                pass.observe(position: 0.405, now: 113812.823424)
                precondition(pass.needsConfirmation && pass.openingOrigin == nil)
                pass.observe(position: 0.929, now: 113813.347671)
                guard let origin = pass.openingOrigin else { fatalError("missing early Music clock") }
                let estimate = Int(((origin - cursor) * deviceRate).rounded())
                guard let start = pass.bufferedStart(onset: nil, estimate: estimate, floor: 0, continuous: true)
                else { fatalError("unresolved gapless Music opening") }
                let offset = Int((Double(start) * Double(rate) / deviceRate).rounded())
                precondition(offset == prefixFrames && offset > rate)
                if provisional {
                    stream.resolveProvisionalOpening(offset: offset)
                } else {
                    pass.resolveOpening(recovered: true)
                    stream.alignBufferedOpening(offset: offset)
                    stream.capture(previous.map { Array($0.prefix(64)) }, elapsed: 0.01)
                    feed(0..<(2 * rate))
                }
                feed((2 * rate)..<submitted)
                for i in 2...4 { pass.observe(position: Double(i), now: origin + Double(i)) }
                pass.end(now: origin + 4.202503)
                precondition(pass.ended && stream.needsBufferedTail)
                let count = remaining - (tail == .missingInput ? 1 : 0)
                let buffered = mixed.map { Array($0[submitted..<(submitted + count)]) }
                stream.accountBufferedTail(frames: buffered[0].count, check: .clean, through: origin + 4)
                precondition(stream.sealForDrain() == (tail != .missingInput))
                if tail != .missingInput {
                    let output = tail == .missingOutput ? buffered.map { Array($0.dropLast()) } : buffered
                    stream.capture(output, elapsed: 0.1)
                }
                stream.finishListening()
                store.queue.sync {}
                if tail == .complete {
                    let reopened = try fresh()
                    let (vault, entries) = try reopened.queue.sync {
                        let pair = try reopened.open()
                        return (pair.0, pair.1.entries)
                    }
                    precondition(entries.count == 1 && entries[0].isComplete)
                    let reader = try ReplayReader(entry: entries[0], vault: vault, channels: 8)
                    let output = try reader.render(dry, frame: 0, gain: 1)
                    precondition(output.map { $0.map(\.bitPattern) } == data.map { $0.map(\.bitPattern) })
                    try store.queue.sync { try store.open().1.remove(entries[0].id) }
                }
                try checkContents(store, ids: [])
            }
        }
        print("PASS early Music clock, previous-song exclusion, buffered tail and exact encrypted reopen")

        // A held playhead must neither publish a song on its own nor excuse
        // missing audio or a discontinuity before the terminal event.
        enum Ending: CaseIterable {
            case complete, noEvent, wrongPosition, expired, pause, seek, shortInput, shortOutput
        }
        for ending in Ending.allCases {
            let pass = ReplayPass(frames: intent.frames, now: 0, musicOpening: true)
            let stream = try pipeline(store, pass: pass)
            advance(pass)
            pass.observe(position: 3.2, now: 3.2)
            _ = stream.accept(ending == .shortInput ? dry.map { Array($0.dropLast()) } : dry)
            stream.capture(ending == .shortOutput ? data.map { Array($0.dropLast()) } : data, elapsed: 1)
            pass.observe(position: ending == .wrongPosition ? 3.95 : 4, now: 4.31)
            if ending != .wrongPosition {
                precondition(pass.valid && !pass.ended)
                pass.observe(position: 4, now: 4.45)
                precondition(pass.valid && !pass.ended)
            }
            if ending == .pause { pass.pause(now: 4.5) }
            if ending == .seek { pass.observe(position: 1, now: 4.5) }
            if ending != .noEvent { pass.end(now: ending == .expired ? 6.01 : 5.522128) }
            stream.finishListening()
            store.queue.sync {}
            if ending == .complete {
                let reopened = try fresh()
                let (vault, entries) = try reopened.queue.sync {
                    let pair = try reopened.open()
                    return (pair.0, pair.1.entries)
                }
                precondition(entries.count == 1 && entries[0].isComplete && entries[0].frames == intent.frames)
                let reader = try ReplayReader(entry: entries[0], vault: vault, channels: 8)
                let output = try reader.render(dry, frame: 0, gain: 1)
                precondition(output.map { $0.map(\.bitPattern) } == data.map { $0.map(\.bitPattern) })
                try store.queue.sync { try store.open().1.remove(entries[0].id) }
            }
            try checkContents(store, ids: [])
        }
        print("PASS held Music playhead, terminal event, incomplete capture rejection and bit-exact reopen")

        // A late terminal notice can arrive before or after the worker
        // consumes the last input. Never save a truncated or unverified tail.
        for scenario in ["late", "buffered", "short", "clipped", "wrongClock", "extra"] {
            let pass = ReplayPass(frames: intent.frames, now: 0, musicOpening: true)
            let stream = try pipeline(store, pass: pass)
            pass.observe(position: 0.2, now: 0.2)
            pass.observe(position: 0.7, now: 0.7)
            pass.observe(position: 2, now: 2)
            pass.observe(position: 3.7, now: 3.7)
            let count = scenario == "late" ? 4 * rate + rate / 2 : scenario == "extra" ? 5 * rate : 3 * rate
            let input = dry.map { Array(($0 + $0).prefix(count)) }
            _ = stream.accept(input)
            stream.capture(data.map { Array($0.prefix(3 * rate)) }, elapsed: 0.1)
            pass.end(now: 4.5)
            precondition(pass.ended)
            stream.accountBufferedTail(frames: scenario == "short" ? rate - 1 : rate + rate / 2,
                check: scenario == "clipped" ? .rejected(.clippedInput) : .clean,
                through: scenario == "wrongClock" ? 5 : 4.5)
            let success = scenario == "late" || scenario == "buffered"
            precondition(stream.sealForDrain() == success, "unexpected seal: \(scenario)")
            if success {
                stream.capture(data.map { Array($0.suffix(rate)) }, elapsed: 0.1)
                stream.finishListening()
                store.queue.sync {}
                let entries = try store.queue.sync { try store.open().1.entries }
                precondition(entries.count == 1 && entries[0].frames == intent.frames)
                try store.queue.sync { try store.open().1.remove(entries[0].id) }
            }
            try checkContents(store, ids: [])
        }
        print("PASS delayed terminal notice, bounded excess and pending input validation")
        let proofTime = 0.461
        let openingFrames = Int(proofTime * Double(rate))
        // The last case has an opening already in the separator's queue
        // when the notification arrives. Account for it without replaying it.
        for prior in [-1, 0, rate / 4] {
            let confirmed = prior >= 0
            let lead = max(0, prior)
            let delay = Double(lead) / Double(rate)
            let pass = ReplayPass(frames: intent.frames, now: 0, musicOpening: true)
            let stream = try pipeline(store, prior: lead, pass: pass)
            stream.beginProvisionalOpening()
            if lead > 0 {
                stream.capture(data.map { Array($0.prefix(lead)) }, elapsed: 0.02)
            }
            func submit(_ range: Range<Int>) {
                let input = dry.map { Array($0[range]) }
                guard case .live(let output) = stream.accept(input), output == input else {
                    fatalError("provisional Music opening did not play live")
                }
                stream.capture(data.map { Array($0[range]) }, elapsed: 0.05)
            }
            submit(lead..<(lead + openingFrames / 2))
            submit((lead + openingFrames / 2)..<(lead + openingFrames))
            precondition(pass.awaitingClock)
            try checkContents(store, ids: [])

            guard confirmed else {
                pass.cancel()
                stream.invalidateCapture()
                stream.finishListening()
                try checkContents(store, ids: [])
                continue
            }
            pass.observe(position: proofTime + delay, now: proofTime)
            precondition(pass.valid && !pass.awaitingClock)
            precondition(pass.needsConfirmation)
            pass.observe(position: proofTime + delay + 0.2, now: proofTime + 0.2)
            if lead > 0 {
                guard let start = pass.bufferedStart(onset: nil, estimate: rate - lead, floor: 0, continuous: true)
                else { fatalError("consistent gapless playhead did not resolve") }
                stream.resolveProvisionalOpening(offset: start - rate)
            } else {
                stream.resolveProvisionalOpening(offset: 0)
            }
            store.queue.sync {}
            let staged = try FileManager.default.contentsOfDirectory(atPath: root.path)
                .compactMap(UUID.init(uuidString:))
            precondition(staged.count == 1)
            for second in 1...4 {
                pass.observe(position: Double(second), now: Double(second) - delay)
            }
            submit((lead + openingFrames)..<intent.frames)
            pass.end(now: 4 - delay)
            precondition(pass.ended)
            stream.finishListening()
            store.queue.sync {}

            let reopened = try fresh()
            let (vault, entries) = try reopened.queue.sync {
                let (vault, catalog) = try reopened.open()
                return (vault, catalog.entries)
            }
            precondition(entries.count == 1 && entries[0].frames == intent.frames && entries[0].isComplete)
            let reader = try ReplayReader(entry: entries[0], vault: vault, channels: 8)
            let replayed = try reader.render(dry, frame: 0, gain: 1)
            precondition(replayed.map { $0.map(\.bitPattern) } == data.map { $0.map(\.bitPattern) })
            try store.queue.sync { try store.open().1.remove(entries[0].id) }
            try checkContents(store, ids: [])
        }
        print("PASS delayed Music playhead proof, provisional capture cancellation and bit-exact readback")
    }

    enum Interrupted { case noPass, skip, seek, midSong, noEnd, pause, missingInput, missingOutput, lateWithoutAudio }
    func reject(_ reason: Interrupted, in store: ReplayStore, keeping ids: [UUID] = []) throws {
        let pass = ReplayPass(frames: intent.frames, now: 0, musicOpening: reason == .lateWithoutAudio)
        let stream = try pipeline(store, pass: reason == .noPass ? nil : pass, rebuild: !ids.isEmpty)
        let count: Int
        switch reason {
        case .skip, .pause:
            pass.observe(position: 0.05, now: 0.05)
            pass.observe(position: 1, now: 1)
            count = rate
        case .seek:
            pass.observe(position: 0.05, now: 0.05)
            pass.observe(position: 3, now: 1)
            count = intent.frames
        case .midSong:
            pass.observe(position: 2, now: 0.05)
            pass.observe(position: 3, now: 1.05)
            count = intent.frames
        case .lateWithoutAudio:
            pass.observe(position: 0.82, now: 0)
            precondition(pass.valid && pass.lateOrigin == -0.82)
            for i in 1...3 { pass.observe(position: Double(i) + 0.82, now: Double(i)) }
            count = intent.frames
        default:
            advance(pass)
            count = reason == .missingInput ? intent.frames - 1 : intent.frames
        }
        guard case .live = stream.accept(dry.map { Array($0.prefix(count)) }) else { fatalError("expected live") }
        if reason == .noPass { precondition(!stream.isCapturing) }
        let emitted = reason == .missingOutput ? count - 1 : count
        stream.capture(data.map { Array($0.prefix(emitted)) }, elapsed: 1)
        switch reason {
        case .noEnd: break
        case .pause: pass.pause(now: 1)
        case .skip: pass.end(now: 1)
        case .lateWithoutAudio:
            pass.end(now: 3.18)
            precondition(!pass.ended)
        default: pass.end(now: 4)
        }
        stream.finishListening()
        try checkContents(store, ids: ids)
    }
    for reason in [Interrupted.noPass, .skip, .seek, .midSong, .noEnd, .pause, .missingInput, .missingOutput, .lateWithoutAudio] {
        try reject(reason, in: store)
    }

    // Turn transitions on while capturing. The old writer cannot resume
    // when they turn off. A subsequent song may start with a delayed clock.
    let interrupted = ReplayPass(frames: intent.frames, now: 0)
    let first = try pipeline(store, pass: interrupted)
    precondition(first.isCapturing)
    interrupted.cancel()
    _ = first.accept(dry.map { Array($0.prefix(500)) })
    precondition(!first.isCapturing)
    var blendIntent = intent
    blendIntent.allowsOverlap = true
    blendIntent.continuous = true
    let blendStream = try ReplayPipeline(intent: blendIntent, store: store, weights: "v1", channels: 8,
                                   verifiedStart: false, listening: { true })
    precondition(!blendStream.isCapturing)
    let music = source == "com.apple.Music"
    let heard = music ? Int(0.82 * Double(rate)) : 0
    let pass = ReplayPass(frames: intent.frames, now: 0, musicOpening: music)
    let capture = try pipeline(store, prior: heard + 50, pass: pass)
    precondition(capture.isCapturing)
    let input: [[Float]]
    if music {
        let history = 2 * rate
        let ring = RingBuffer(channels: 2, capacity: intent.frames, history: history)
        let quiet = rate / 20
        let priorCount = ring.capacity - heard / 2 - quiet
        let prior = dry.map { Array($0.prefix(rate)) }
        for _ in 0..<(priorCount / rate) {
            ring.write(prior)
            ring.consume(rate)
        }
        ring.write(prior.map { Array($0.prefix(priorCount % rate)) })
        ring.consume(priorCount % rate)
        ring.write(dry.map { [Float](repeating: 0, count: quiet) + $0.prefix(heard) })
        ring.consume(quiet + heard)
        let boundary = ring.readPosition
        pass.observe(position: 0.82, now: 0)
        pass.observe(position: 1.02, now: 0.2)
        guard let origin = pass.lateOrigin,
              let start = ring.opening(near: boundary + Int(origin * Double(rate)), rate: Double(rate), floor: 0),
              let prefix = ring.recentStereo(from: start) else {
            fatalError("late Music notification lost the consumed opening")
        }
        precondition(start == priorCount + quiet)
        precondition(prefix == dry.map { Array($0.prefix(heard)) })
        precondition(ring.recentStereo(from: boundary - history - 1) == nil)
        precondition(ring.opening(near: start, rate: Double(rate), floor: start) == nil)
        precondition(ring.readPosition == boundary)
        let gapless = RingBuffer(channels: 2, capacity: rate, history: history)
        gapless.write([[Float](repeating: 0.2, count: rate), [Float](repeating: 0, count: rate)])
        gapless.consume(rate)
        precondition(gapless.opening(near: rate - heard, rate: Double(rate), floor: 0) == nil)
        pass.resolveOpening(recovered: true)
        for i in 1...3 { pass.observe(position: Double(i) + 0.82, now: Double(i)) }
        ring.write(dry.map { Array($0.dropFirst(heard)) })
        input = ring.readAll()
        precondition(zip(prefix, input).map { $0.0 + $0.1 } == dry)
        // Natural segue already submitted the opening to the live worker.
        capture.alignBufferedOpening(offset: -heard)
    } else {
        advance(pass)
        // The old model step finishes after the new song is already queued.
        let ring = RingBuffer(channels: 2, capacity: intent.frames + 128)
        ring.write(dry.map { Array($0.prefix(500)) })
        ring.consume(400)
        let boundary = ring.writePosition
        ring.write(dry)
        ring.discard(upTo: boundary)
        input = ring.readAll()
    }
    guard case .live(let received) = capture.accept(input), received == dry.map({ Array($0.dropFirst(heard)) }) else {
        fatalError("skip lost the opening or included the previous song")
    }
    capture.capture(data.map { Array(repeating: Float(0.3), count: 50) + $0.prefix(3 * rate) }, elapsed: 1)
    pass.end(now: music ? 3.18 : 4)
    precondition(capture.sealForDrain())
    active.withLock { $0 = false }
    capture.capture(data.map { Array($0.suffix(rate)) }, elapsed: 1)
    capture.finishListening()
    active.withLock { $0 = true }
    store.queue.sync {}
    let other = try fresh()
    let entries = try other.queue.sync { try other.open().1.entries }
    precondition(entries.count == 1 && entries[0].isComplete && entries[0].frames == 4 * rate)
    let withTail = try pipeline(other, prior: rate)
    guard case .cached(let resumedBlock) = withTail.accept(dry.map { Array($0.prefix(rate / 2)) }) else {
        fatalError("queued live lookahead blocked a cache hit")
    }
    precondition(resumedBlock == data.map { Array($0.prefix(rate / 2)) })
    withTail.finishListening()
    let hit = try pipeline(other)
    guard case .cached(let block) = hit.accept(dry.map { Array($0.prefix(rate / 2)) }) else { fatalError("no hit") }
    precondition(block == data.map { Array($0.prefix(rate / 2)) })
    active.withLock { $0 = false }
    guard case .live = hit.accept(dry) else { fatalError("revoked playback") }
    active.withLock { $0 = true }
    // A wrong or malformed clock cannot move the decoded position.
    let selection = rate..<(rate + rate / 4)
    for clock in [1.25, 3.5, -1, .nan, .infinity, Double.greatestFiniteMagnitude] {
        let hinted = try pipeline(other, hint: { clock })
        precondition(hinted.verifiedEndSeconds == nil)
        guard case .cached(let matched) = hinted.accept(dry.map { Array($0[selection]) }) else {
            fatalError("player clock prevented a global hit")
        }
        precondition(hinted.verifiedEndSeconds == 1.25 && matched == data.map { Array($0[selection]) })
    }
    let repeated = dry[0] + dry[0]
    let repeatedMatcher = ReplayMatcher(reference: repeated, sampleRate: Double(rate))
    guard case .failure(.ambiguous) = repeatedMatcher.acquire(Array(dry[0][selection]), playhead: rate)
    else { fatalError("playhead bypassed a distant repeat") }
    let padded = try pipeline(other)
    let silence = [Float](repeating: 0, count: 3_201)
    let opening = dry.map { silence + $0.prefix(8_820) }
    guard case .cached(let aligned) = padded.accept(opening) else { fatalError("silent opening") }
    precondition(aligned == data.map { silence + $0.prefix(8_820) })
    guard case .cached(let continuation) = padded.accept(dry.map { Array($0[8_820..<13_230]) }) else {
        fatalError("position drift after padding")
    }
    precondition(continuation == data.map { Array($0[8_820..<13_230]) })
    // The second seek starts before the interval saved by the first.
    // Preserve both live channels and never render stems outside the overlap.
    for (lead, size) in [(882, 5_292), (3_431, 19_926), (4_410, 24_944)] {
        let negative = try pipeline(other)
        let before = dry.map { Array($0[(rate - lead)..<rate]) }
        let signal = zip(before, dry).map { $0 + $1.prefix(size) }
        guard case .cached(let output) = negative.accept(signal) else { fatalError("negative lag \(lead)") }
        precondition(Array(output.suffix(2)) == signal)
        for c in 0..<8 {
            precondition(output[c] == Array(repeating: Float.zero, count: lead) + data[c].prefix(size))
        }
        guard case .cached(let next) = negative.accept(dry.map { Array($0[size..<(size + 4_410)]) })
        else { fatalError("drift after negative offset") }
        precondition(next == data.map { Array($0[size..<(size + 4_410)]) })
    }
    // A quiet intro has no usable first 60 ms. A negative starting lag
    // forces acquisition through the audible suffix of the same recording.
    let quietRoot = root.appending(path: "quiet")
    let quietStore = ReplayStore(root: quietRoot, vault: try ReplayVault(root: quietRoot, key: key))
    var quietIntent = intent
    quietIntent.trackID += "-quiet"
    func quietPipeline(pass: ReplayPass? = nil) throws -> ReplayPipeline {
        var request = quietIntent
        request.pass = pass
        return try ReplayPipeline(intent: request, store: quietStore, weights: "v1", channels: 8,
                           verifiedStart: false, listening: { true })
    }
    let intro = data.map { Array(repeating: Float(0.0000001), count: 8_820) + $0.dropFirst(8_820) }
    let quietPass = ReplayPass(frames: quietIntent.frames, now: 0)
    let writer = try quietPipeline(pass: quietPass)
    advance(quietPass)
    guard case .live = writer.accept(Array(intro.suffix(2))) else { fatalError("intro capture") }
    writer.capture(intro, elapsed: 1)
    let unpublished = try quietStore.queue.sync { try quietStore.open().1.entries }
    precondition(unpublished.isEmpty, "frame count alone must not publish")
    quietPass.end(now: 4)
    writer.finishListening()
    quietStore.queue.sync {}
    let quietHit = try quietPipeline()
    let introInput = intro.suffix(2).map { Array(repeating: Float(0.0000001), count: 91) + $0.prefix(19_926) }
    guard case .cached(let recoveredIntro) = quietHit.accept(introInput) else { fatalError("quiet onset") }
    precondition(Array(recoveredIntro.suffix(2)) == introInput)
    precondition(recoveredIntro[0] == Array(repeating: Float.zero, count: 91) + intro[0].prefix(19_926))
    let sliding = try pipeline(other)
    let shifted = dry.map { Array($0[(rate - 3_431)..<rate]) + $0.prefix(rate / 2) }
    for start in stride(from: 0, to: rate / 2, by: 235) {
        let slice = shifted.map { Array($0[start..<(start + 235)]) }
        switch sliding.accept(slice) {
        case .collecting: continue
        case .live: fatalError("sliding probe failed")
        case .cached(let recovered):
            precondition(Array(recovered.suffix(2)) == shifted.map { Array($0.prefix(start + 235)) })
        }
        break
    }
    precondition(sliding.isCached)
    let unbounded = try pipeline(other)
    let early = dry.map { Array($0[(rate - 4_411)..<rate]) + $0.prefix(rate / 2) }
    guard case .live(let earlyOutput) = unbounded.accept(early) else { fatalError("excess preroll") }
    precondition(earlyOutput == early)
    // A valid ending cannot excuse a mismatched onset at a covered frame.
    let contaminated = try pipeline(other)
    var mixed = dry.map { Array($0.prefix(rate / 2)) }
    for c in 0..<2 {
        for i in 0..<4_410 { mixed[c][i] = (mixed[c][i] + dry[c][rate + i]) / 2 }
    }
    guard case .live(let unmodified) = contaminated.accept(mixed) else { fatalError("crossfade") }
    precondition(unmodified == mixed)
    let miss = try pipeline(other)
    let foreign = synthTrack(frames: rate, sampleRate: Double(rate), seed: 994)
    guard case .live(let passed) = miss.accept(Array(foreign.suffix(2))) else { fatalError("wrong audio") }
    precondition(passed == Array(foreign.suffix(2)))
    if source == "com.apple.Music" {
        let saved = try other.queue.sync { try other.open().1.entries }
        precondition(saved.first?.musicEQKey == "off")
        for key: String? in [nil, "", "rock"] {
            var different = intent
            different.musicEQKey = key
            different.pass = ReplayPass(frames: intent.frames, now: 0)
            let stream = try ReplayPipeline(intent: different, store: other, weights: "v1", channels: 8,
                verifiedStart: false, listening: { true })
            guard case .live(let output) = stream.accept(dry), output == dry else {
                fatalError("an exact acoustic match must not override an incompatible EQ")
            }
            precondition(stream.isCapturing == (key == "rock"))
            stream.invalidateCapture()
        }
        try checkContents(other, ids: saved.map(\.id))
        let cap = rate / 2
        let stale = foreign.suffix(2).map { Array($0.prefix(cap)) }
        let clean = dry.map { Array($0[rate..<(rate + 8_820)]) }
        let probe = dry.map { Array($0[rate..<(rate + cap)]) }
        let start = rate + cap
        let continuation = dry.map { Array($0[start..<(start + 8_820)]) }
        let ordinary = try pipeline(other)
        guard case .live(let prefix) = ordinary.accept(stale), prefix == stale,
              case .live(let later) = ordinary.accept(probe), later == probe,
              case .live(let tail) = ordinary.accept(continuation), tail == continuation
        else { fatalError("ordinary miss reopened selection") }

        // A second jump replaces the first pipeline with 147 ms still pending.
        let first = try pipeline(other, retryAfterJump: true)
        let interrupted = stale.map { Array($0.prefix(rate * 147 / 1_000)) }
        guard case .collecting = first.accept(interrupted),
              first.takeUnverifiedInput() == interrupted, first.takeUnverifiedInput() == nil
        else { fatalError("interrupted jump lost or duplicated pending input") }

        let next = try pipeline(other, retryAfterJump: true)
        guard case .collecting = next.accept(stale.map { Array($0.dropLast()) }),
              case .live(let released) = next.accept(stale.map { Array($0.suffix(1)) }),
              released == stale, !next.isCached, !next.isCapturing,
              case .collecting = next.accept(clean.map { Array($0.prefix(2_646)) }),
              case .cached(let resumed) = next.accept(clean.map { Array($0.dropFirst(2_646)) }),
              resumed == data.map({ Array($0[rate..<(rate + 8_820)]) }), next.isCached,
              case .cached(let continued) = next.accept(dry.map { Array($0[(rate + 8_820)..<(rate + cap)]) }),
              continued == data.map({ Array($0[(rate + 8_820)..<(rate + cap)]) })
        else { fatalError("post-jump retry lost the live prefix or misaligned cached continuation") }

        // A callback can cross the cap. The surplus belongs to the fresh probe.
        let split = try pipeline(other, retryAfterJump: true)
        let crossing = zip(mixed, clean).map { $0 + $1.prefix(237) }
        guard case .live(let opening) = split.accept(crossing), opening == mixed,
              case .cached(let aligned) = split.accept(clean.map { Array($0.dropFirst(237)) }),
              aligned == data.map({ Array($0[rate..<(rate + 8_820)]) })
        else { fatalError("crossing callback lost or duplicated audio at the retry boundary") }

        // A clean suffix cannot authenticate the mixed onset of the second probe.
        func afterMisses(_ count: Int) throws -> ReplayPipeline {
            let jump = try pipeline(other, retryAfterJump: true)
            guard case .live(let initial) = jump.accept(stale), initial == stale,
                  case .collecting = jump.accept(mixed.map { Array($0.dropLast()) }),
                  case .live(let rejected) = jump.accept(mixed.map { Array($0.suffix(1)) }),
                  rejected == mixed, !jump.isCached, !jump.isCapturing
            else { fatalError("post-jump retry accepted contamination") }
            for _ in 2..<count {
                guard case .live(let passed) = jump.accept(stale), passed == stale
                else { fatalError("late miss interrupted live playback") }
            }
            return jump
        }

        // The first and last late probes play live, even in small callbacks.
        // Only the fresh continuation can be rendered from the saved version.
        for misses in [2, 5] {
            let late = try afterMisses(misses)
            let head = probe.map { Array($0.dropLast()) }
            let boundary = zip(probe, continuation).map { Array($0.suffix(1)) + $1.prefix(237) }
            guard case .live(let passed) = late.accept(head), passed == head,
                  !late.isCached, late.takeUnverifiedInput() == nil,
                  case .live(let last) = late.accept(boundary), last == probe.map({ Array($0.suffix(1)) }),
                  case .collecting = late.accept(continuation.map { Array($0[237..<5_291]) }),
                  case .cached(let saved) = late.accept(continuation.map { Array($0.dropFirst(5_291)) }),
                  saved == data.map({ Array($0[start..<(start + 8_820)]) }), late.isCached
            else { fatalError("late verification duplicated live audio or misaligned the continuation") }
        }

        // Surplus after the second miss is both live output and verification input.
        let crossingRetry = try pipeline(other, retryAfterJump: true)
        let surplus = zip(mixed, probe).map { $0 + $1.prefix(237) }
        let rest = probe.map { Array($0.dropFirst(237)) }
        guard case .live(let firstMiss) = crossingRetry.accept(stale), firstMiss == stale,
              case .live(let secondMiss) = crossingRetry.accept(surplus), secondMiss == surplus,
              crossingRetry.takeUnverifiedInput() == nil,
              case .live(let remainder) = crossingRetry.accept(rest), remainder == rest,
              case .cached(let alignedTail) = crossingRetry.accept(continuation),
              alignedTail == data.map({ Array($0[start..<(start + 8_820)]) })
        else { fatalError("second miss delayed or discarded callback surplus") }

        let changed = try afterMisses(2)
        guard case .live(let matched) = changed.accept(probe), matched == probe,
              case .live(let wrong) = changed.accept(stale), wrong == stale, !changed.isCached
        else { fatalError("late match authorized unrelated audio") }

        let expired = try afterMisses(6)
        guard case .live(let seventh) = expired.accept(probe), seventh == probe,
              case .live(let tail) = expired.accept(continuation), tail == continuation, !expired.isCached
        else { fatalError("jump selection continued past three seconds") }
        print("PASS Music jump replacement, exact live prefix, verified continuation and three-second cutoff")
    } else {
        let jump = try pipeline(other, retryAfterJump: true)
        let clean = dry.map { Array($0.prefix(rate / 2)) }
        guard case .live(let prefix) = jump.accept(mixed), prefix == mixed,
              case .live(let later) = jump.accept(clean), later == clean,
              case .live(let tail) = jump.accept(clean), tail == clean, !jump.isCached
        else { fatalError("Music jump retry enabled for another service") }
    }
    // A pause preserves the choice, then checks only fresh input.
    padded.requirePositionCheck()
    let resumeStart = 13_230
    let resumeEnd = resumeStart + 8_820
    let resume = dry.map { Array($0[resumeStart..<resumeEnd]) }
    guard case .collecting = padded.accept(resume.map { Array($0.prefix(2_646)) }),
          case .cached(let continued) = padded.accept(resume.map { Array($0.dropFirst(2_646)) })
    else { fatalError("pause changed the cached choice") }
    precondition(continued == data.map { Array($0[resumeStart..<resumeEnd]) })

    // A position discrepancy may recover once using the entire held audio.
    // An actual seek notification starts a fresh pipeline independently.
    let shiftedResume = rate..<(rate + rate / 2)
    let shiftedDry = dry.map { Array($0[shiftedResume]) }
    padded.requirePositionCheck()
    guard case .collecting = padded.accept(shiftedDry.map { Array($0.prefix(8_820)) }),
          !padded.isCached,
          case .cached(let recovered) = padded.accept(shiftedDry.map { Array($0.dropFirst(8_820)) })
    else { fatalError("clean position jump did not recover") }
    precondition(recovered == data.map { Array($0[shiftedResume]) })
    padded.requirePositionCheck()
    let secondJump = dry.map { Array($0[2 * rate..<(2 * rate + 8_820)]) }
    guard case .live(let rejected) = padded.accept(secondJump), rejected == secondJump,
          case .live(let stillLive) = padded.accept(shiftedDry), stillLive == shiftedDry
    else { fatalError("a second discrepancy re-entered checking") }
    let sought = try pipeline(other)
    guard case .cached(let freshSeek) = sought.accept(secondJump) else { fatalError("fresh selection after seek") }
    precondition(freshSeek == data.map { Array($0[2 * rate..<(2 * rate + 8_820)]) })

    // A silent or cancelled mono prefix cannot defer a selection past 500 ms.
    let silenceCap = Array(repeating: [Float](repeating: 0, count: rate / 2), count: 2)
    let silent = try pipeline(other, hint: { 1.25 })
    guard case .collecting = silent.accept(silenceCap.map { Array($0.dropLast()) }),
          case .live(let preserved) = silent.accept([[0], [0]]),
          preserved == silenceCap,
          case .live(let stillLive) = silent.accept(shiftedDry), stillLive == shiftedDry
    else { fatalError("silence exceeded the cap or reopened selection") }
    let oversized = try pipeline(other)
    let withLateSignal = zip(silenceCap, shiftedDry).map(+)
    guard case .live(let passed) = oversized.accept(withLateSignal), passed == withLateSignal
    else { fatalError("oversized callback searched after the cap") }

    let opposed = [mixed[0], mixed[0].map { -$0 }]
    let uncertain = try pipeline(other, hint: { 1.25 })
    let opposedAndClean = zip(opposed, shiftedDry).map(+)
    guard case .live(let preserved) = uncertain.accept(opposedAndClean), preserved == opposedAndClean
    else { fatalError("a cancelling stereo prefix was accepted") }

    let held = try pipeline(other)
    let prefix = silenceCap.map { Array($0.prefix(2_646)) }
    guard case .collecting = held.accept(prefix),
          held.takeUnverifiedInput() == prefix, held.takeUnverifiedInput() == nil
    else { fatalError("source change lost or duplicated held input") }

    // A mixed seek prefix cannot be discarded to achieve a late match.
    let spliced = try pipeline(other)
    guard case .cached = spliced.accept(opening) else { fatalError("seek setup") }
    spliced.requirePositionCheck()
    let transient = Array(foreign.suffix(2)).map { Array($0.prefix(4_410)) }
    let mixedSeek = zip(transient, shiftedDry).map(+)
    guard case .collecting = spliced.accept(transient),
          case .live(let passed) = spliced.accept(shiftedDry), passed == mixedSeek
    else { fatalError("recovery dropped an unverified prefix") }
    print("PASS 500 ms selection and recovery, sticky Live, fresh seeks, silence and ordered pending audio")
    // A callback may include both the last cached samples and a piece of the
    // next live interval. Preserve every unverified sample for live output.
    let overlap = try pipeline(other)
    guard case .cached = overlap.accept(dry.map { Array($0.prefix(rate / 2)) }) else { fatalError("opening") }
    let excess = [Float](repeating: 0.1, count: 93)
    guard case .cached(let rest) = overlap.accept(dry.map { Array($0.dropFirst(rate / 2)) + excess }) else {
        fatalError("last covered window")
    }
    precondition(rest == data.map { Array($0.dropFirst(rate / 2)) })
    guard case .live(let overflow) = overlap.accept([excess, excess]) else { fatalError("lost tail") }
    precondition(overflow == [excess + excess, excess + excess])

    // A second model has a different stem layout. Pause time must not count as audio.
    try other.queue.sync { try other.open().1.pin(entries[0].id) }
    var next = intent
    next.model = "next"
    next.quality = "Inst HQ3"
    func second(_ store: ReplayStore, pass: ReplayPass? = nil) throws -> ReplayPipeline {
        var request = next
        request.pass = pass
        return try ReplayPipeline(intent: request, store: store, weights: "v1", channels: 4,
                                  verifiedStart: false, listening: { active.withLock { $0 } })
    }
    let alternate = Array(data.suffix(6))
    let resumedPass = ReplayPass(frames: next.frames, now: 0)
    let stream = try second(other, pass: resumedPass)
    resumedPass.observe(position: 0.05, now: 0.05)
    resumedPass.observe(position: 1, now: 1)
    let split = rate * 3 / 2
    guard case .live = stream.accept(dry.map { Array($0.prefix(split)) }) else { fatalError("cross-model hit") }
    stream.capture(alternate.map { Array($0.prefix(split)) }, elapsed: 1)
    resumedPass.pause(now: 1.5)
    resumedPass.resume(now: 3.5)
    resumedPass.observe(position: 2, now: 4)
    resumedPass.observe(position: 3, now: 5)
    guard case .live = stream.accept(dry.map { Array($0.dropFirst(split)) }) else { fatalError("resume") }
    stream.capture(alternate.map { Array($0.dropFirst(split)) }, elapsed: 1)
    resumedPass.end(now: 6)
    stream.finishListening()
    other.queue.sync {}

    let reopened = try fresh()
    let versions = try reopened.queue.sync { try reopened.open().1.entries }
    precondition(versions.count == 2)
    precondition(versions.contains { $0.id == entries[0].id && $0.pinned && $0.frames == 4 * rate })
    precondition(versions.contains { $0.model == next.model && !$0.pinned && $0.isComplete && $0.frames == 4 * rate })
    let selected = try second(reopened)
    guard case .cached(let alternative) = selected.accept(dry) else { fatalError("second model miss") }
    precondition(alternative == alternate)
    func checkOriginal(_ store: ReplayStore) throws {
        let original = try pipeline(store)
        guard case .cached(let audio) = original.accept(dry) else { fatalError("original model miss") }
        precondition(audio == data)
    }
    try checkOriginal(reopened)
    try reopened.queue.sync { try reopened.open().1.clear(model: next.model) }
    let cleared = try fresh()
    let kept = try cleared.queue.sync { try cleared.open().1.entries }
    precondition(kept.count == 1 && kept[0].id == entries[0].id && kept[0].pinned)
    try checkOriginal(cleared)
    try reject(.missingOutput, in: cleared, keeping: [entries[0].id])
    try reject(.seek, in: cleared, keeping: [entries[0].id])
    try checkOriginal(cleared)
    let delayed = try pipeline(cleared)
    guard case .live = delayed.accept(Array(foreign.suffix(2))) else { fatalError("delayed intro") }
    guard case .live = delayed.accept(dry.map { Array($0.prefix(rate / 2)) }) else { fatalError("probe replayed") }
    let post = dry.map { Array($0[(rate / 2)..<rate]) }
    guard case .live(let afterProbe) = delayed.accept(post), afterProbe == post
    else { fatalError("late audio reopened Live selection") }
    let mismatch = try pipeline(cleared)
    for _ in 0..<7 {
        guard case .live = mismatch.accept(Array(foreign.suffix(2))) else { fatalError("foreign replay") }
        mismatch.capture(foreign, elapsed: 1)
        cleared.queue.sync {}
    }
    mismatch.finishListening()
    cleared.queue.sync {}
    let unchanged = try cleared.queue.sync { try cleared.open().1.entries }
    precondition(unchanged.map(\.id) == kept.map(\.id) && unchanged[0].pinned)
    precondition(unchanged[0].createdAt == kept[0].createdAt)
    try cleared.queue.sync { try cleared.open().1.clear(source: source) }
    let empty = try fresh()
    let remaining = try empty.queue.sync { try empty.open().1.entries }
    precondition(remaining.isEmpty)
    print("PASS", source, "inactive refusal, interruption rejection, late-notification evidence, natural end, delayed drain, pause and resume, failed rebuild, unmatched refusal, prior tail, reopen, exact audio, revocation, padding, bounded negative lag, quiet onset, sliding probe, crossfade rejection, bounded recovery, seek, mismatch, overflow, independent models, switch back, pin, clear by model and source")
}
try run("com.apple.Music", "1234567890ABCDEF")
try run("com.spotify.client", "spotify:track:0123456789abcdefghijkl")

func checkPeriodicVerification() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = ReplayStore(root: root, vault: try ReplayVault(root: root, key: SymmetricKey(size: .bits256)))
    let rate = ReplayIndex.rate
    let duration = 14
    let length = duration * rate
    var rng = SplitMix(0xBEEF)
    let original = (0..<length).map { _ in 0.2 * rng.signed() }
    let dry = [original, original]
    let stems = [original, original, original.map { $0 * 0.5 }, original.map { $0 * 0.5 }]
    let saved = stems + dry
    let intent = ReplayIntent(source: "com.apple.Music", trackID: "1234567890AAAAAA", title: "Periodic", artist: "Test",
        frames: length, model: "test", quality: "Studio", continuous: false, limit: 100_000_000)
    func start(pass: ReplayPass? = nil) throws -> ReplayPipeline {
        var request = intent
        request.pass = pass
        return try ReplayPipeline(intent: request, store: store, weights: "v1", channels: 4,
                                  verifiedStart: false, listening: { true })
    }
    let pass = ReplayPass(frames: length, now: 0)
    let writer = try start(pass: pass)
    for second in 0..<duration { pass.observe(position: Double(second), now: Double(second)) }
    guard case .live = writer.accept(dry), writer.isCapturing else { fatalError("fixture capture") }
    writer.capture(saved, elapsed: 1)
    pass.end(now: Double(duration))
    writer.finishListening()
    store.queue.sync {}

    let opening = 8_820
    let check = opening + 5 * rate
    let checkStart = check - 5_292
    let hit = try start()
    func checkCached(_ stream: ReplayPipeline, _ range: Range<Int>) {
        guard case .cached(let block) = stream.accept(dry.map { Array($0[range]) }),
              block == saved.map({ Array($0[range]) }) else { fatalError("cached playback interrupted") }
    }
    checkCached(hit, 0..<opening)
    for i in stride(from: opening, to: length, by: 2_351) {
        checkCached(hit, i..<min(length, i + 2_351))
    }

    let seek = try start()
    checkCached(seek, 0..<opening)
    checkCached(seek, opening..<checkStart)
    let jump = 7 * rate
    let cap = rate / 2
    let held = dry.map { Array($0[jump..<(jump + 5_292)]) }
    guard case .collecting = seek.accept(held),
          !seek.isCached,
          case .cached(let recovered) = seek.accept(dry.map { Array($0[(jump + 5_292)..<(jump + cap)]) }),
          recovered == saved.map({ Array($0[jump..<(jump + cap)]) })
    else { fatalError("periodic position check did not recover") }

    let eq = try start()
    checkCached(eq, 0..<opening)
    checkCached(eq, opening..<checkStart)
    // A modest one-band boost preserves alignment but fails spectral proof.
    let gain = pow(10.0, 4.5 / 40)
    let w = 2 * Double.pi * 4_000 / Double(rate)
    let alpha = sin(w) / 4
    let b0 = 1 + alpha * gain, b1 = -2 * cos(w), b2 = 1 - alpha * gain
    let a0 = 1 + alpha / gain, a2 = 1 - alpha / gain
    var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
    let equalized = original.map { sample -> Float in
        let x = Double(sample)
        let y = (b0 * x + b1 * x1 + b2 * x2 - b1 * y1 - a2 * y2) / a0
        x2 = x1
        x1 = x
        y2 = y1
        y1 = y
        return Float(y)
    }
    let altered = Array(equalized[checkStart..<check])
    guard case .live(let passed) = eq.accept([altered, altered]), passed == [altered, altered],
          !eq.isCapturing else { fatalError("EQ discrepancy did not switch directly to Live") }
    let preserved = try store.queue.sync { try store.open().1.entries }
    precondition(preserved.count == 1 && preserved[0].isComplete)
    print("PASS periodic checks, uninterrupted matching audio, bounded position recovery and EQ rejection")
}
try checkPeriodicVerification()
