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
    }

    func callAsFunction(_ mix: MLXArray, output: Range<Int>) -> MLXArray {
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
        // The network predicts the instrumental spectrum directly, including its phase.
        let predicted = last(x).asType(.float32).reshaped(frames, bins, 2, 2).transposed(2, 0, 1, 3)
        let complex = predicted[0..., 0..., 0..., 0]
            + predicted[0..., 0..., 0..., 1] * MLXArray(real: 0, imaginary: 1)
        let outputSpectrum = padded(complex, widths: [0, 0, [0, 1]])
        return spectral.istft(outputSpectrum, length: length)[0..., (output.lowerBound + extensionLength)..<(output.upperBound + extensionLength)]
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
        eval(weight, bias)
    }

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
        eval(weight, scale, offset)
    }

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
        worker.lock()
        defer { worker.unlock() }
        let clock = ContinuousClock()
        let started = clock.now
        let range = output ?? 0..<count
        let dry = Array(UnsafeBufferPointer(start: left, count: count))
            + Array(UnsafeBufferPointer(start: right, count: count))
        var peak: Float = 0
        vDSP_maxmgv(dry, 1, &peak, vDSP_Length(dry.count))
        let gain: Float = peak > 0.9 ? 0.9 / peak : 1
        let prepared = clock.now
        var built = prepared
        var evaluated = prepared
        do {
            let backing = try withError {
                let result = model(MLXArray(dry, [2, count]) * gain, output: range) / gain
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
            if backing.allSatisfy(\.isFinite) {
                let dryLeft = dry[range]
                let dryRight = dry[(count + range.lowerBound)..<(count + range.upperBound)]
                let vocals = zip(dryLeft, backing.prefix(range.count)).map { $0 - $1 }
                    + zip(dryRight, backing.suffix(range.count)).map { $0 - $1 }
                timing.withLock {
                    $0 = ChunkSeparator.Timing(prepare: (prepared - started).seconds, graph: (built - prepared).seconds,
                                               gpu: (evaluated - built).seconds, readback: (clock.now - evaluated).seconds)
                }
                return vocals + backing
            }
        } catch {
            // The streaming engine stops after repeated inference failures.
        }
        errors.add(1, ordering: .relaxed)
        return [Float](repeating: 0, count: 4 * range.count)
    }

    public func releaseCache() { Memory.clearCache() }
}
