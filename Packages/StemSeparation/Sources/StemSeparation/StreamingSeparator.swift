import Accelerate
import Foundation
import MLX
import Synchronization

/// Precision the transformer layers run in. The STFT, masks and inverse STFT always stay in float32.
public enum ComputePrecision: String, Sendable, CaseIterable {
    case float32, float16, bfloat16
    /// bfloat16 maths with the linear layers' weights quantized to 8 or 4 bits (MLX affine, groups of 64).
    case int8, int4

    var dtype: DType {
        switch self {
        case .float32: .float32
        case .float16: .float16
        case .bfloat16, .int8, .int4: .bfloat16
        }
    }

    var bits: Int? {
        switch self {
        case .int8: 8
        case .int4: 4
        default: nil
        }
    }
}

/// Separates a window of 44.1 kHz stereo into planar stereo stems for the streaming engine.
public protocol StreamingChunkModel: Sendable {
    var stemNames: [String] { get }
    var lastTiming: ChunkSeparator.Timing { get }
    var cumulativeGPUSeconds: Double { get }
    var failures: Int { get }
    func separate(left: UnsafePointer<Float>, right: UnsafePointer<Float>, count: Int, output: Range<Int>?) -> [Float]
    func releaseCache()
}

/// Runs BS-Roformer on one stretch of 44.1 kHz stereo at a time, for callers that schedule their own chunks.
public final class ChunkSeparator: StreamingChunkModel, @unchecked Sendable {
    public let config: BSRoformerConfig
    private let model: BSRoformer

    public init(weights url: URL, config: BSRoformerConfig = .sw, precision: ComputePrecision = .float32) throws {
        self.config = config
        let dtype = precision.dtype
        var weights = try loadArrays(url: url).mapValues { $0.dtype == dtype ? $0 : $0.asType(dtype) }
        if let bits = precision.bits { weights = quantizeLinears(weights, bits: bits) }
        model = try BSRoformer(weights: weights, config: config)
    }

    public var stemCount: Int { config.instruments.count }
    public var stemNames: [String] { config.instruments }

    /// Where the last `separate` call spent its time, in seconds.
    public struct Timing: Sendable {
        /// Scaling and copying the input in.
        public var prepare: Double
        /// Building MLX's lazy graph on the CPU.
        public var graph: Double
        /// Running the graph on the GPU (includes any wait for the GPU to be free).
        public var gpu: Double
        /// Copying the stems back out and undoing the scaling.
        public var readback: Double
        public var total: Double { prepare + graph + gpu + readback }
    }

    /// One chunk at a time: a stopping engine's last chunk can still be running as the next one starts.
    private let busy = NSLock()
    private let timing = Mutex(Timing(prepare: 0, graph: 0, gpu: 0, readback: 0))
    private let failureCount = Atomic<Int>(0)
    /// Cumulative GPU eval time (seconds) plus the start instant of any in-flight GPU eval, so
    /// sub-second samplers read true GPU utilisation even when chunks span several seconds.
    private let gpuClock = Mutex<(completed: Double, activeSince: ContinuousClock.Instant?)>((0, nil))

    public var lastTiming: Timing { timing.withLock { $0 } }
    /// Total GPU eval seconds spent by this separator so far, including any chunk currently on the GPU.
    public var cumulativeGPUSeconds: Double {
        gpuClock.withLock { state in
            state.completed + (state.activeSince.map { (ContinuousClock().now - $0).seconds } ?? 0)
        }
    }
    /// Chunks MLX couldn't compute (out of memory, a GPU error). They come back silent instead of
    /// crashing the app; callers watch this count and stop if it keeps rising.
    public var failures: Int { failureCount.load(ordering: .relaxed) }

    /// Separates `count` samples starting at each pointer. Returns the stems back to back,
    /// `[stem0 left, stem0 right, stem1 left, …]`, each `count` samples long.
    /// With `output`, returns only those samples of each stem (the model skips the rest of the work).
    public func separate(left: UnsafePointer<Float>, right: UnsafePointer<Float>, count: Int,
                         output range: Range<Int>? = nil) -> [Float] {
        busy.lock()
        defer { busy.unlock() }
        let clock = ContinuousClock()
        let started = clock.now
        // The model was trained on mixes peaking at 0.9 or less; scale louder chunks down and undo it after.
        var peak: Float = 0, peakRight: Float = 0
        vDSP_maxmgv(left, 1, &peak, vDSP_Length(count))
        vDSP_maxmgv(right, 1, &peakRight, vDSP_Length(count))
        peak = max(peak, peakRight)
        var gain: Float = peak > 0.9 ? 0.9 / peak : 1

        let planar = [Float](unsafeUninitializedCapacity: 2 * count) { buffer, initialized in
            vDSP_vsmul(left, 1, &gain, buffer.baseAddress!, 1, vDSP_Length(count))
            vDSP_vsmul(right, 1, &gain, buffer.baseAddress! + count, 1, vDSP_Length(count))
            initialized = 2 * count
        }
        let padding = max(config.nFFT - count, 0)
        var mix = MLXArray(planar, [2, count])
        if padding > 0 { mix = MLX.padded(mix, widths: [0, [0, padding]]) }
        let prepared = clock.now
        var built = prepared, evaluated = prepared
        var values: [Float]
        do {
            values = try withError {
                let output = range.map { model(mix.expandedDimensions(axis: 0), output: $0)[0] }
                    ?? model(mix.expandedDimensions(axis: 0))[0, 0..., 0..., 0 ..< count]
                built = clock.now
                gpuClock.withLock { $0.activeSince = built }
                do {
                    defer {
                        evaluated = clock.now
                        gpuClock.withLock { state in
                            state.completed += (evaluated - built).seconds
                            state.activeSince = nil
                        }
                    }
                    eval(output)
                }
                return output.asArray(Float.self)
            }
        } catch {
            failureCount.add(1, ordering: .relaxed)
            return [Float](repeating: 0, count: config.instruments.count * 2 * (range?.count ?? count))
        }
        if gain != 1 {
            var undo = 1 / gain
            vDSP_vsmul(values, 1, &undo, &values, 1, vDSP_Length(values.count))
        }
        let finished = clock.now
        timing.withLock {
            $0 = Timing(prepare: (prepared - started).seconds, graph: (built - prepared).seconds,
                        gpu: (evaluated - built).seconds, readback: (finished - evaluated).seconds)
        }
        return values
    }

    /// Frees MLX's buffer cache (call when separation pauses for a while).
    public func releaseCache() { Memory.clearCache() }
}

/// How live separation slices the incoming stream.
///
/// Each chunk feeds the model `context` samples ending `lookahead` samples after the stretch it
/// emits, so the model hears what comes next before committing to a stem. Consecutive emissions
/// overlap by `crossfade` samples, which are blended so chunk seams don't click. From a sample
/// arriving to its stems being ready takes `latency` samples plus the time the model takes.
public struct StreamingPlan: Sendable, Hashable, CustomStringConvertible {
    public var context: Int
    public var step: Int
    public var lookahead: Int
    public var crossfade: Int

    public init(context: Int, step: Int, lookahead: Int, crossfade: Int = 2_048) {
        precondition(step > 0 && lookahead >= 0 && crossfade >= 0 && context >= step + lookahead + crossfade)
        self.context = context
        self.step = step
        self.lookahead = lookahead
        self.crossfade = crossfade
    }

    /// Plan in seconds at 44.1 kHz.
    public static func seconds(context: Double, step: Double, lookahead: Double, crossfade: Double = 0.05) -> StreamingPlan {
        let rate = StreamingSeparator.sampleRate
        return StreamingPlan(context: Int(context * rate), step: Int(step * rate), lookahead: Int(lookahead * rate),
                             crossfade: Int(crossfade * rate))
    }

    public var latency: Int { step + crossfade + lookahead }

    /// Catch-up limit that leaves two seconds of past context when possible.
    public var maximumStep: Int {
        max(step, context - lookahead - crossfade - Int(2 * StreamingSeparator.sampleRate))
    }

    public var description: String {
        let s = { (n: Int) in String(format: "%.2f", Double(n) / StreamingSeparator.sampleRate) }
        return "context \(s(context)) step \(s(step)) lookahead \(s(lookahead)) xfade \(s(crossfade))"
    }
}

/// Separates an endless 44.1 kHz stereo stream in fixed steps.
///
/// Not thread-safe: append and process from one thread.
public final class StreamingSeparator: @unchecked Sendable {
    public static let sampleRate = 44_100.0

    public let separator: any StreamingChunkModel
    public private(set) var plan: StreamingPlan

    /// Input history. `history[0]` is absolute sample `origin`.
    private var historyLeft: [Float] = []
    private var historyRight: [Float] = []
    private var origin = 0
    private var received = 0
    private var emitted = 0
    /// The previous chunk's estimate of the next `crossfade` samples, per output channel.
    private var tail: [[Float]] = []
    private let fadeIn: [Float]
    private let fadeOut: [Float]

    public init(separator: any StreamingChunkModel, plan: StreamingPlan) {
        self.separator = separator
        self.plan = plan
        let fadeIn = (0..<plan.crossfade).map { Float($0 + 1) / Float(plan.crossfade + 1) }
        self.fadeIn = fadeIn
        self.fadeOut = fadeIn.map { 1 - $0 }
    }

    /// Stems plus the dry mix: `[stem0 L, stem0 R, …, mix L, mix R]`.
    public var outputChannels: Int { separator.stemNames.count * 2 + 2 }

    /// Samples received but not yet emitted.
    public var pending: Int { received - emitted }

    /// Optional floor on the step size (model samples), set by callers when the GPU runs slower than
    /// `plan.step` so startups, seeks and silence gaps don't emit a short chunk that guarantees an underrun.
    public var minimumStep: Int = 0

    /// Effective step this separator will wait for before processing.
    public var effectiveStep: Int { min(max(plan.step, minimumStep), maximumStep) }

    /// Samples needed before the next chunk can run.
    public var requiredPending: Int { effectiveStep + plan.crossfade + plan.lookahead }

    /// True once there's enough audio for the next step.
    public var canProcess: Bool { received - emitted >= requiredPending }

    public func append(left: UnsafePointer<Float>, right: UnsafePointer<Float>, count: Int) {
        historyLeft.append(contentsOf: UnsafeBufferPointer(start: left, count: count))
        historyRight.append(contentsOf: UnsafeBufferPointer(start: right, count: count))
        received += count
    }

    public func append(left: [Float], right: [Float]) {
        left.withUnsafeBufferPointer { l in
            right.withUnsafeBufferPointer { r in append(left: l.baseAddress!, right: r.baseAddress!, count: min(l.count, r.count)) }
        }
    }

    /// Forgets everything (a new track, a seek).
    public func reset() {
        historyLeft.removeAll(keepingCapacity: true)
        historyRight.removeAll(keepingCapacity: true)
        origin = 0
        received = 0
        emitted = 0
        tail = []
    }

    /// Finish exactly the unplayed live input before switching to a different
    /// renderer. Context may include its first samples, but never emit them.
    public func drainPending(nextLeft: [Float], nextRight: [Float]) -> [[Float]] {
        var remaining = pending
        var result = [[Float]](repeating: [], count: outputChannels)
        var offset = 0
        while remaining > 0 {
            let needed = max(0, max(remaining, effectiveStep) + plan.lookahead + plan.crossfade - pending)
            if needed > 0 {
                let n = min(needed, min(nextLeft.count, nextRight.count) - offset)
                let zeros = [Float](repeating: 0, count: needed - n)
                append(left: Array(nextLeft[offset..<(offset + n)]) + zeros,
                       right: Array(nextRight[offset..<(offset + n)]) + zeros)
                offset += n
            }
            let block = process()
            let count = min(remaining, block[0].count)
            for channel in result.indices { result[channel] += block[channel].prefix(count) }
            remaining -= count
        }
        reset()
        return result
    }

    /// Longest stretch one chunk may emit when catching up: whatever leaves the model two seconds
    /// of past context.
    public var maximumStep: Int {
        plan.maximumStep
    }

    /// Runs the model once and returns the next stretch of every output channel: `plan.step`
    /// samples, or more (up to `maximumStep`) when audio has piled up because the model fell
    /// behind, so a slow GPU costs latency rather than dropouts. Call only when `canProcess`.
    public func process() -> [[Float]] {
        precondition(canProcess)
        let step = min(max(effectiveStep, received - emitted - plan.lookahead - plan.crossfade), maximumStep)
        let fade = plan.crossfade
        let end = emitted + step + fade + plan.lookahead
        // Early in a stream there's less history than a full context. Pad it with silence so every
        // chunk costs the same: a short first chunk would finish quickly and set up an underrun
        // when the next, longer one doesn't.
        let start = end - plan.context
        let count = plan.context
        // Only the emitted stretch and its crossfade tail are used, so only those are computed.
        let wanted = (emitted - start) ..< (emitted - start + step + fade)
        let stems: [Float]
        if start >= origin {
            let offset = start - origin
            stems = historyLeft.withUnsafeBufferPointer { l in
                historyRight.withUnsafeBufferPointer { r in
                    separator.separate(left: l.baseAddress! + offset, right: r.baseAddress! + offset, count: count, output: wanted)
                }
            }
        } else {
            let padding = [Float](repeating: 0, count: origin - start)
            let left = padding + historyLeft[0 ..< end - origin], right = padding + historyRight[0 ..< end - origin]
            stems = left.withUnsafeBufferPointer { l in
                right.withUnsafeBufferPointer { r in
                    separator.separate(left: l.baseAddress!, right: r.baseAddress!, count: count, output: wanted)
                }
            }
        }

        let channels = outputChannels
        var output = [[Float]](repeating: [], count: channels)
        var nextTail = [[Float]](repeating: [], count: channels)
        let hasTail = tail.count == channels && fade > 0
        stems.withUnsafeBufferPointer { stemsPtr in
            let src = stemsPtr.baseAddress!
            for c in 0..<(channels - 2) {
                let base = src + c * wanted.count
                var block = [Float](unsafeUninitializedCapacity: step) { dst, initialized in
                    dst.baseAddress!.update(from: base, count: step)
                    initialized = step
                }
                if hasTail {
                    // Blend the previous chunk's estimate into this one: tail * fadeOut + block * fadeIn.
                    block.withUnsafeMutableBufferPointer { dst in
                        vDSP_vmma(tail[c], 1, fadeOut, 1, dst.baseAddress!, 1, fadeIn, 1, dst.baseAddress!, 1, vDSP_Length(fade))
                    }
                }
                output[c] = block
                nextTail[c] = [Float](unsafeUninitializedCapacity: fade) { dst, initialized in
                    dst.baseAddress!.update(from: base + step, count: fade)
                    initialized = fade
                }
            }
        }
        let mixStart = emitted - origin
        output[channels - 2] = [Float](unsafeUninitializedCapacity: step) { dst, initialized in
            historyLeft.withUnsafeBufferPointer { dst.baseAddress!.update(from: $0.baseAddress! + mixStart, count: step) }
            initialized = step
        }
        output[channels - 1] = [Float](unsafeUninitializedCapacity: step) { dst, initialized in
            historyRight.withUnsafeBufferPointer { dst.baseAddress!.update(from: $0.baseAddress! + mixStart, count: step) }
            initialized = step
        }
        tail = nextTail
        emitted += step

        // Drop history the next chunk won't need.
        let keepFrom = max(origin, emitted + plan.latency - plan.context)
        let drop = keepFrom - origin
        if drop > 44_100 {
            historyLeft.removeFirst(drop)
            historyRight.removeFirst(drop)
            origin = keepFrom
        }
        return output
    }
}

extension Duration {
    var seconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}
