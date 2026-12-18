import Accelerate
import Foundation
import MLX
import Synchronization

/// UVR Inst HQ3's published ConvTDFNet, adapted from the mlx-audio-separator MLX implementation.
private struct InstHQ3 {
    static let fftSize = 6_144
    static let hop = 1_024
    static let frameMultiple = 32  // five stride-two encoder stages
    private static let frequencies = 3_072
    private let spectral = SpectralTransform(nFFT: fftSize, hop: hop)
    private let first: Convolution
    private let encoder: [SpectralBlock]
    private let down: [Convolution]
    private let bottleneck: SpectralBlock
    private let up: [Convolution]
    private let decoder: [SpectralBlock]
    private let last: Convolution
    private let dtype: DType

    init(weights url: URL, dtype: DType) throws {
        let weights = try loadArrays(url: url)
        self.dtype = dtype
        first = try Convolution("first_conv", norm: "first_norm", weights: weights, dtype: dtype)
        encoder = try (0..<5).map { try SpectralBlock("enc_\($0)", weights: weights, dtype: dtype) }
        down = try (0..<5).map {
            try Convolution("ds_\($0)_conv", norm: "ds_\($0)_norm", stride: 2, weights: weights, dtype: dtype)
        }
        bottleneck = try SpectralBlock("bottleneck", weights: weights, dtype: dtype)
        up = try (0..<5).map {
            try Convolution("us_\($0)_conv", norm: "us_\($0)_norm", stride: 2, transposed: true, weights: weights, dtype: dtype)
        }
        decoder = try (0..<5).map { try SpectralBlock("dec_\($0)", weights: weights, dtype: dtype) }
        last = try Convolution("final_conv", weights: weights, dtype: dtype)

        // Materialise folded weights in a single batched eval rather than once per layer.
        var toEval: [MLXArray] = []
        toEval.append(contentsOf: first.materializedWeights)
        for block in encoder { toEval.append(contentsOf: block.materializedWeights) }
        for conv in down { toEval.append(contentsOf: conv.materializedWeights) }
        toEval.append(contentsOf: bottleneck.materializedWeights)
        for conv in up { toEval.append(contentsOf: conv.materializedWeights) }
        for block in decoder { toEval.append(contentsOf: block.materializedWeights) }
        toEval.append(contentsOf: last.materializedWeights)
        eval(toEval)
    }

    func callAsFunction(_ mix: MLXArray, output: Range<Int>, partialISTFT: Bool = true) -> MLXArray {
        let bins = Self.frequencies
        let inputLength = mix.dim(1)
        let requiredFrames = (inputLength + Self.hop - 1) / Self.hop + 1
        let frameMultiple = Self.frameMultiple
        let frames = (requiredFrames + frameMultiple - 1) / frameMultiple * frameMultiple
        let length = (frames - 1) * Self.hop
        let extensionLength = length - inputLength
        let input = extensionLength == 0 ? mix : padded(mix, widths: [0, [extensionLength, 0]])
        let spectrum = spectral.stft(input)
        let real = spectrum.realPart()[0..., 0..., 3..<bins]
        let imaginary = spectrum.imaginaryPart()[0..., 0..., 3..<bins]
        // ConvTDFNet packs [left real, left imaginary, right real, right imaginary] at each bin.
        let interleaved = stacked([real, imaginary], axis: -1).transposed(1, 2, 0, 3)
            .reshaped(1, frames, bins - 3, 4).asType(dtype)
        let features = padded(interleaved, widths: [0, 0, [3, 0], 0])
        var x = first(features)
        var skips: [MLXArray] = []
        for i in encoder.indices {
            x = encoder[i](x)
            skips.append(x)
            x = down[i](x)
        }
        x = bottleneck(x)
        for i in decoder.indices {
            x = decoder[i](up[i](x) * skips[skips.count - 1 - i])
        }
        let targetRange = (output.lowerBound + extensionLength)..<(output.upperBound + extensionLength)
        let raw = last(x)
        if !partialISTFT {
            let predicted = raw.asType(.float32).reshaped(frames, bins, 2, 2).transposed(2, 0, 1, 3)
            let complex = predicted[0..., 0..., 0..., 0]
                + predicted[0..., 0..., 0..., 1] * MLXArray(real: 0, imaginary: 1)
            let outputSpectrum = padded(complex, widths: [0, 0, [0, 1]])
            return spectral.istft(outputSpectrum, length: length)[0..., targetRange]
        }
        // Only run float32 conversion, complex packing, and inverse STFT on frames covering `output`.
        let half = Self.fftSize / 2
        let f0 = max(0, (targetRange.lowerBound + half - Self.fftSize + Self.hop) / Self.hop)
        let f1 = min(frames, (targetRange.upperBound - 1 + half) / Self.hop + 1)
        let used = f1 - f0
        // The network predicts the instrumental spectrum directly, including its phase.
        let predicted = raw[0..., f0..<f1, 0..., 0...]
            .asType(.float32)
            .reshaped(used, bins, 2, 2)
            .transposed(2, 0, 1, 3)
        let complex = predicted[0..., 0..., 0..., 0]
            + predicted[0..., 0..., 0..., 1] * MLXArray(real: 0, imaginary: 1)
        let outputSpectrum = padded(complex, widths: [0, 0, [0, 1]])
        return spectral.istft(outputSpectrum, firstFrame: f0, totalFrames: frames, samples: targetRange)
    }
}

private func tensor(_ weights: [String: MLXArray], _ key: String) throws -> MLXArray {
    guard let value = weights[key] else { throw ModelError.missingWeight(key) }
    return value
}

private struct BatchNorm {
    let scale: MLXArray
    let offset: MLXArray

    init(_ prefix: String, weights: [String: MLXArray]) throws {
        let prefix = prefix + ".bn"
        let mean = try tensor(weights, prefix + ".running_mean")
        let variance = try tensor(weights, prefix + ".running_var")
        scale = try tensor(weights, prefix + ".weight") * rsqrt(variance + 1e-5)
        offset = try tensor(weights, prefix + ".bias") - mean * scale
    }
}

private struct Convolution {
    let weight: MLXArray
    let bias: MLXArray
    let stride: Int
    let transposed: Bool
    let activate: Bool

    init(_ prefix: String, norm: String? = nil, stride: Int = 1, transposed: Bool = false,
         weights: [String: MLXArray], dtype: DType) throws {
        let raw = try tensor(weights, prefix + ".weight")
        let shift = try tensor(weights, prefix + ".bias")
        self.stride = stride
        self.transposed = transposed
        activate = norm != nil
        if let norm {
            let normalization = try BatchNorm(norm, weights: weights)
            weight = (raw * normalization.scale.reshaped(raw.dim(0), 1, 1, 1)).asType(dtype)
            bias = (shift * normalization.scale + normalization.offset).asType(dtype)
        } else {
            weight = raw.asType(dtype)
            bias = shift.asType(dtype)
        }
    }

    var materializedWeights: [MLXArray] { [weight, bias] }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        let y = transposed ? convTransposed2d(x, weight, stride: 2)
            : conv2d(x, weight, stride: IntOrPair(stride), padding: IntOrPair(stride == 1 ? weight.dim(1) / 2 : 0))
        return activate ? maximum(y + bias, 0) : y + bias
    }
}

private struct FrequencyProjection {
    let weight: MLXArray
    let scale: MLXArray
    let offset: MLXArray

    init(_ prefix: String, stage: Int, weights: [String: MLXArray], dtype: DType) throws {
        let normalization = try BatchNorm(prefix + ".tdf_norm\(stage)", weights: weights)
        weight = try tensor(weights, prefix + ".tdf_linear\(stage).weight").T.asType(dtype)
        scale = normalization.scale.asType(dtype)
        offset = normalization.offset.asType(dtype)
    }

    var materializedWeights: [MLXArray] { [weight, scale, offset] }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        let projected = matmul(x.transposed(0, 1, 3, 2), weight).transposed(0, 1, 3, 2)
        return maximum(projected * scale + offset, 0)
    }
}

private struct SpectralBlock {
    let convolutions: [Convolution]
    let reduction: FrequencyProjection
    let restore: FrequencyProjection

    init(_ prefix: String, weights: [String: MLXArray], dtype: DType) throws {
        convolutions = try (0..<3).map {
            try Convolution(prefix + ".tfc.conv_\($0)", norm: prefix + ".tfc.norm_\($0)", weights: weights, dtype: dtype)
        }
        reduction = try FrequencyProjection(prefix, stage: 1, weights: weights, dtype: dtype)
        restore = try FrequencyProjection(prefix, stage: 2, weights: weights, dtype: dtype)
    }

    var materializedWeights: [MLXArray] {
        convolutions.flatMap(\.materializedWeights) + reduction.materializedWeights + restore.materializedWeights
    }

    func callAsFunction(_ input: MLXArray) -> MLXArray {
        let x = convolutions.reduce(input) { $1($0) }
        return x + restore(reduction(x))
    }
}

/// Runs Inst HQ3 with a rolling audio window and derives vocals as dry mix minus backing.
public final class InstHQ3ChunkSeparator: StreamingChunkModel, @unchecked Sendable {
    public let stemNames = ["vocals", "backing"]
    private let model: InstHQ3
    private let worker = NSLock()
    private let timing = Mutex(ChunkSeparator.Timing(prepare: 0, graph: 0, gpu: 0, readback: 0))
    private let gpuTime = Mutex<(seconds: Double, active: ContinuousClock.Instant?)>((0, nil))
    private let errors = Atomic<Int>(0)

    public init(weights: URL, precision: ComputePrecision = .float32) throws {
        guard precision == .float32 || precision == .float16 else {
            throw HQ3Error.unsupportedPrecision
        }
        model = try InstHQ3(weights: weights, dtype: precision.dtype)
    }

    private enum HQ3Error: LocalizedError {
        case unsupportedPrecision
        var errorDescription: String? { "Inst HQ3 supports f32 and f16 precision." }
    }

    public var lastTiming: ChunkSeparator.Timing { timing.withLock { $0 } }
    public var failures: Int { errors.load(ordering: .relaxed) }
    public var cumulativeGPUSeconds: Double {
        gpuTime.withLock { $0.seconds + ($0.active.map { (ContinuousClock().now - $0).seconds } ?? 0) }
    }

    public func separate(left: UnsafePointer<Float>, right: UnsafePointer<Float>, count: Int, output: Range<Int>?) -> [Float] {
        separate(left: left, right: right, count: count, output: output, partialISTFT: true)
    }

    func separate(left: UnsafePointer<Float>, right: UnsafePointer<Float>, count: Int,
                  output: Range<Int>?, partialISTFT: Bool) -> [Float] {
        worker.lock()
        defer { worker.unlock() }
        let clock = ContinuousClock()
        let started = clock.now
        let range = output ?? 0..<count
        let outCount = range.count
        var peak: Float = 0, peakRight: Float = 0
        vDSP_maxmgv(left, 1, &peak, vDSP_Length(count))
        vDSP_maxmgv(right, 1, &peakRight, vDSP_Length(count))
        peak = max(peak, peakRight)

        // ConvTDFNet has folded BatchNorm biases so zero input yields ~-50 dBFS residual noise.
        // Bypass inference completely on silent windows to eliminate silence crackle and save GPU.
        if peak < 1e-5 {
            timing.withLock {
                $0 = ChunkSeparator.Timing(prepare: (clock.now - started).seconds, graph: 0, gpu: 0, readback: 0)
            }
            return [Float](repeating: 0, count: 4 * outCount)
        }

        // Normalize both loud and quiet inputs toward the model's operating peak (capped at +60 dB)
        // so ConvTDFNet's bias floor scales down proportionally even at very low source volume.
        let maxBoost: Float = 1024
        var gain: Float = min(0.9 / peak, maxBoost)

        let planar = [Float](unsafeUninitializedCapacity: 2 * count) { buffer, initialized in
            let dst = buffer.baseAddress!
            if gain == 1 {
                dst.update(from: left, count: count)
                (dst + count).update(from: right, count: count)
            } else {
                vDSP_vsmul(left, 1, &gain, dst, 1, vDSP_Length(count))
                vDSP_vsmul(right, 1, &gain, dst + count, 1, vDSP_Length(count))
            }
            initialized = 2 * count
        }
        let mix = MLXArray(planar, [2, count])
        let prepared = clock.now
        var built = prepared
        var evaluated = prepared
        do {
            var backing = try withError {
                let result = model(mix, output: range, partialISTFT: partialISTFT)
                built = clock.now
                gpuTime.withLock { $0.active = built }
                do {
                    defer {
                        evaluated = clock.now
                        gpuTime.withLock {
                            $0.seconds += (evaluated - built).seconds
                            $0.active = nil
                        }
                    }
                    eval(result)
                }
                return result.asArray(Float.self)
            }
            if gain != 1 {
                var undo = 1 / gain
                vDSP_vsmul(backing, 1, &undo, &backing, 1, vDSP_Length(backing.count))
            }
            if backing.count == 2 * outCount, backing.allSatisfy(\.isFinite) {
                // Smoothly suppress model bias noise during silent gaps inside loud context windows
                // using a symmetric stereo-linked RMS envelope of the dry input before deriving vocals.
                Self.suppressSilentGaps(backing: &backing, dryLeft: left, dryRight: right, count: count, range: range, gain: gain)
                let stems = [Float](unsafeUninitializedCapacity: 4 * outCount) { buffer, initialized in
                    let dst = buffer.baseAddress!
                    backing.withUnsafeBufferPointer { bBuf in
                        let bLeft = bBuf.baseAddress!
                        let bRight = bLeft + outCount
                        // vDSP_vsub(B, 1, A, 1, C, 1, n) computes C = A - B (vocals = dry - backing).
                        vDSP_vsub(bLeft, 1, left + range.lowerBound, 1, dst, 1, vDSP_Length(outCount))
                        vDSP_vsub(bRight, 1, right + range.lowerBound, 1, dst + outCount, 1, vDSP_Length(outCount))
                        (dst + 2 * outCount).update(from: bLeft, count: outCount)
                        (dst + 3 * outCount).update(from: bRight, count: outCount)
                    }
                    initialized = 4 * outCount
                }
                timing.withLock {
                    $0 = ChunkSeparator.Timing(prepare: (prepared - started).seconds, graph: (built - prepared).seconds,
                                               gpu: (evaluated - built).seconds, readback: (clock.now - evaluated).seconds)
                }
                return stems
            }
        } catch {
            // The streaming engine stops after repeated inference failures.
        }
        errors.add(1, ordering: .relaxed)
        return [Float](repeating: 0, count: 4 * outCount)
    }

    /// Attenuates `backing` smoothly to zero where local stereo `dry` energy drops into near-silence
    /// relative to the model's scaled bias floor (-56 to -76 dBFS in normalized model space over a
    /// symmetric ~23 ms window), leaving audible music untouched at any playback volume.
    private static func suppressSilentGaps(backing: inout [Float], dryLeft: UnsafePointer<Float>,
                                           dryRight: UnsafePointer<Float>, count: Int, range: Range<Int>, gain: Float) {
        let outCount = range.count
        guard outCount > 0 else { return }
        let halfWindow = 512 // ~11.6 ms each side (~23 ms total)
        let invGain = 1.0 / Double(gain)
        let loRMS: Double = 1.5e-4 * invGain // ~-76 dBFS in normalized model space
        let hiRMS: Double = 1.5e-3 * invGain // ~-56 dBFS in normalized model space
        let loSq = loRMS * loRMS
        let hiSq = hiRMS * hiRMS
        let invSpan = 1.0 / (hiRMS - loRMS)

        // Running window [winStart, winEnd) over dry stereo power (0.5 * (L^2 + R^2)).
        var winStart = max(0, range.lowerBound - halfWindow)
        var winEnd = min(count, range.lowerBound + halfWindow + 1)
        var energySum = 0.0
        for j in winStart..<winEnd {
            let l = Double(dryLeft[j]), r = Double(dryRight[j])
            energySum += 0.5 * (l * l + r * r)
        }

        backing.withUnsafeMutableBufferPointer { buf in
            let bLeft = buf.baseAddress!
            let bRight = bLeft + outCount
            for i in 0..<outCount {
                let center = range.lowerBound + i
                let targetStart = max(0, center - halfWindow)
                let targetEnd = min(count, center + halfWindow + 1)
                while winEnd < targetEnd {
                    let l = Double(dryLeft[winEnd]), r = Double(dryRight[winEnd])
                    energySum += 0.5 * (l * l + r * r)
                    winEnd += 1
                }
                while winStart < targetStart {
                    let l = Double(dryLeft[winStart]), r = Double(dryRight[winStart])
                    energySum -= 0.5 * (l * l + r * r)
                    winStart += 1
                }
                let meanSq = max(0.0, energySum) / Double(max(winEnd - winStart, 1))
                if meanSq < hiSq {
                    let gate: Float
                    if meanSq <= loSq {
                        gate = 0
                    } else {
                        let t = (meanSq.squareRoot() - loRMS) * invSpan
                        // Smoothstep (3t^2 - 2t^3) for click-free transitions.
                        gate = Float(t * t * (3.0 - 2.0 * t))
                    }
                    bLeft[i] *= gate
                    bRight[i] *= gate
                }
            }
        }
    }

    public func releaseCache() { Memory.clearCache() }
}
