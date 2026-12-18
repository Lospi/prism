import Foundation
import MLX

/// Hyper-parameters of a BS-Roformer checkpoint.
public struct BSRoformerConfig: Sendable {
    public var dim = 256
    public var depth = 12
    public var channels = 2
    public var timeTransformerDepth = 1
    public var freqTransformerDepth = 1
    public var dimHead = 64
    public var heads = 8
    public var maskEstimatorDepth = 2
    public var mlpExpansion = 4
    public var nFFT = 2048
    public var hop = 512
    /// STFT frames per inference chunk (the checkpoint's inference dim_t minus one).
    public var chunkFrames = 800
    public var freqsPerBand: [Int]
    /// Output order of the mask estimators.
    public var instruments: [String]

    /// The 62 bands both published checkpoints use.
    static let standardBands = Array(repeating: 2, count: 24) + Array(repeating: 4, count: 12)
        + Array(repeating: 12, count: 8) + Array(repeating: 24, count: 8)
        + Array(repeating: 48, count: 8) + [128, 129]

    /// BS-Roformer SW by jarredou: six stems, 62 bands.
    public static let sw = BSRoformerConfig(freqsPerBand: standardBands,
                                            instruments: ["bass", "drums", "other", "vocals", "guitar", "piano"])

    /// MVSep Mega v1 by ZFTurbo: 53 instrument categories. They overlap (drums also holds kick, snare,
    /// hh and toms; vocal holds lead-vocal and back-vocal; guitar the electric and acoustic ones), and
    /// most are silent in any one song.
    public static let mega53 = BSRoformerConfig(mlpExpansion: 2, chunkFrames: 1100, freqsPerBand: standardBands, instruments: [
        "accordion", "acoustic-guitar", "back-vocal", "banjo", "bass", "bassoon", "bells", "bowed_strings", "brass",
        "cello", "clarinet", "congas", "digital-piano", "dobro", "double-bass", "drums", "electric-guitar", "flute",
        "french-horn", "glockenspiel", "guitar", "harmonica", "harp", "harpsichord", "hh", "keys", "kick", "lead-vocal",
        "mandolin", "marimba", "oboe", "organ", "percussion", "piano", "saxophone", "sitar", "snare", "strings", "synth",
        "tambourine", "timpani", "toms", "triangle", "trombone", "trumpet", "tuba", "ukulele", "viola", "violin", "vocal",
        "wind", "wind-chimes", "woodwind",
    ])
}

/// Weights keyed by the mlx-audio-separator naming scheme (see `BSRoformerWeights`).
typealias Weights = [String: MLXArray]

enum ModelError: LocalizedError {
    case missingWeight(String)
    var errorDescription: String? {
        switch self {
        case .missingWeight(let key): "The stem model is incomplete (missing \(key))."
        }
    }
}

private func weight(_ weights: Weights, _ key: String) throws -> MLXArray {
    guard let value = weights[key] else { throw ModelError.missingWeight(key) }
    return value
}

// MARK: - Quantization

/// Columns per scale and offset in quantized weights.
let quantizationGroupSize = 64

/// Swaps every linear layer's weight whose input size divides into groups for MLX's affine quantized
/// form: the packed `.weight` plus `.qscales` and `.qbiases`. The few that don't divide keep full precision.
func quantizeLinears(_ weights: Weights, bits: Int) -> Weights {
    var result = weights
    for (key, value) in weights where key.hasSuffix(".weight") && value.ndim == 2 && value.dim(1) % quantizationGroupSize == 0 {
        let prefix = key.dropLast(".weight".count)
        let packed = quantized(value, groupSize: quantizationGroupSize, bits: bits)
        result[key] = packed.wq
        result["\(prefix).qscales"] = packed.scales
        result["\(prefix).qbiases"] = packed.biases
    }
    eval(Array(result.values))
    return result
}

// MARK: - Fused kernels

// Each of these is several element-wise kernels over a large tensor; compiled, MLX fuses them into one
// pass (bit-identical, about 11% off a chunk for the GELU). Traced on first use; the separator runs one
// chunk at a time, so they're never first traced on two threads at once.
private let fusedL2Norm: @Sendable (MLXArray, MLXArray) -> MLXArray = compile(shapeless: true) { x, gain in
    x / maximum(sqrt(sum(x * x, axis: -1, keepDims: true)), 1e-12) * gain
}

private let fusedGelu: @Sendable (MLXArray) -> MLXArray = compile(shapeless: true) { h in
    0.5 * h * (1 + erf(h / Float(2).squareRoot()))
}

private let fusedMulSigmoid: @Sendable (MLXArray, MLXArray) -> MLXArray = compile(shapeless: true) { a, b in
    a * sigmoid(b)
}

// MARK: - Layers

private struct Linear {
    let weight: MLXArray
    let bias: MLXArray?
    /// Set when `weight` is packed by `quantizeLinears`.
    let quantization: (scales: MLXArray, biases: MLXArray?, bits: Int)?

    var isQuantized: Bool { quantization != nil }

    init(_ w: Weights, _ prefix: String, bias: Bool = true) throws {
        let stored = try StemSeparation.weight(w, "\(prefix).weight")
        if let scales = w["\(prefix).qscales"] {
            // Packed into 32-bit words: (out, in · bits / 32), with one scale per group of inputs.
            let inputs = scales.dim(1) * quantizationGroupSize
            quantization = (scales, w["\(prefix).qbiases"], stored.dim(1) * 32 / inputs)
            weight = stored
        } else {
            quantization = nil
            weight = stored.T
        }
        self.bias = bias ? try StemSeparation.weight(w, "\(prefix).bias") : nil
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        if let quantization {
            let y = quantizedMM(x, weight, scales: quantization.scales, biases: quantization.biases,
                                transpose: true, groupSize: quantizationGroupSize, bits: quantization.bits)
            if let bias { return y + bias }
            return y
        }
        if let bias { return addMM(bias, x, weight) }
        return matmul(x, weight)
    }
}

/// `x / max(‖x‖, ε) · √dim · γ` (lucidrains' RMSNorm, which is an L2 norm in disguise).
private struct L2Norm {
    let gamma: MLXArray

    init(_ w: Weights, _ prefix: String) throws {
        gamma = try weight(w, "\(prefix).weight")
    }

    /// Pre-scaled gain used when batching band-split norms at load time.
    var gain: MLXArray { gamma * Float(gamma.dim(0)).squareRoot() }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        MLXFast.rmsNorm(x, weight: gamma, eps: 1e-12)
    }
}

private struct Attention {
    private enum Projection {
        /// Fused `[Q, K, V, gates]` weight for full-sequence attention; releases original `toQKV`/`toGates`.
        case fused(qkvGates: MLXArray, gatesBias: MLXArray)
        /// Fused weights with split `[Q, gates]` / `[K, V]` for the final time layer's partial-query path.
        case fusedWithQuerySplit(qkvGates: MLXArray, qGates: MLXArray, kv: MLXArray, gatesBias: MLXArray)
        /// Unfused fallback when weights are quantized (or gates lack bias).
        case separate(toQKV: Linear, toGates: Linear)
    }

    let norm: L2Norm
    private let projection: Projection
    let toOut: Linear
    let heads: Int
    let dimHead: Int

    init(_ w: Weights, _ prefix: String, heads: Int, dimHead: Int, supportsQueryRange: Bool = false) throws {
        norm = try L2Norm(w, "\(prefix).norm")
        let toQKV = try Linear(w, "\(prefix).to_qkv", bias: false)
        let toGates = try Linear(w, "\(prefix).to_gates")
        toOut = try Linear(w, "\(prefix).to_out.layers.0", bias: false)
        self.heads = heads
        self.dimHead = dimHead
        if !toQKV.isQuantized, !toGates.isQuantized, let bias = toGates.bias {
            let qkvGates = concatenated([toQKV.weight, toGates.weight], axis: 1)
            if supportsQueryRange {
                let hd = heads * dimHead
                let qGates = concatenated([toQKV.weight[0..., 0 ..< hd], toGates.weight], axis: 1)
                let kv = toQKV.weight[0..., hd ..< 3 * hd]
                projection = .fusedWithQuerySplit(qkvGates: qkvGates, qGates: qGates, kv: kv, gatesBias: bias)
            } else {
                projection = .fused(qkvGates: qkvGates, gatesBias: bias)
            }
        } else {
            projection = .separate(toQKV: toQKV, toGates: toGates)
        }
    }

    var materializedWeights: [MLXArray] {
        switch projection {
        case .fused(let qkvGates, _):
            [qkvGates, toOut.weight]
        case .fusedWithQuerySplit(let qkvGates, let qGates, let kv, _):
            [qkvGates, qGates, kv, toOut.weight]
        case .separate:
            [toOut.weight]
        }
    }

    func callAsFunction(_ input: MLXArray, queryRange: Range<Int>? = nil) -> MLXArray {
        let batch = input.dim(0), length = input.dim(1)
        let hd = heads * dimHead
        let x = norm(input)

        if let queryRange {
            let used = queryRange.count
            let xq = x[0..., queryRange, 0...]
            let q: MLXArray, k: MLXArray, v: MLXArray, gates: MLXArray
            switch projection {
            case .fusedWithQuerySplit(_, let qGatesWeight, let kvWeight, let gatesBias):
                let qg = matmul(xq, qGatesWeight)
                q = RoPE(qg[0..., 0..., 0 ..< hd].reshaped(batch, used, heads, dimHead).transposed(0, 2, 1, 3),
                         dimensions: dimHead, traditional: true, base: 10_000, scale: 1, offset: queryRange.lowerBound)
                gates = sigmoid(qg[0..., 0..., hd...] + gatesBias).transposed(0, 2, 1).expandedDimensions(axis: -1)
                let kv = matmul(x, kvWeight).reshaped(batch, length, 2, heads, dimHead).transposed(2, 0, 3, 1, 4)
                k = RoPE(kv[0], dimensions: dimHead, traditional: true, base: 10_000, scale: 1, offset: 0)
                v = kv[1]
            case .fused(let qkvGatesWeight, let gatesBias):
                let proj = matmul(x, qkvGatesWeight)
                let qkv = proj[0..., 0..., 0 ..< 3 * hd].reshaped(batch, length, 3, heads, dimHead).transposed(2, 0, 3, 1, 4)
                q = RoPE(qkv[0][0..., 0..., queryRange, 0...], dimensions: dimHead, traditional: true,
                         base: 10_000, scale: 1, offset: queryRange.lowerBound)
                k = RoPE(qkv[1], dimensions: dimHead, traditional: true, base: 10_000, scale: 1, offset: 0)
                v = qkv[2]
                gates = sigmoid(proj[0..., queryRange, (3 * hd)...] + gatesBias).transposed(0, 2, 1).expandedDimensions(axis: -1)
            case .separate(let toQKV, let toGates):
                let qkv = toQKV(x).reshaped(batch, length, 3, heads, dimHead).transposed(2, 0, 3, 1, 4)
                q = RoPE(qkv[0][0..., 0..., queryRange, 0...], dimensions: dimHead, traditional: true,
                         base: 10_000, scale: 1, offset: queryRange.lowerBound)
                k = RoPE(qkv[1], dimensions: dimHead, traditional: true, base: 10_000, scale: 1, offset: 0)
                v = qkv[2]
                gates = sigmoid(toGates(xq)).transposed(0, 2, 1).expandedDimensions(axis: -1)
            }
            var out = scaledDotProductAttention(queries: q, keys: k, values: v,
                                                scale: 1 / Float(dimHead).squareRoot(), mask: nil)
            out = (out * gates).transposed(0, 2, 1, 3).reshaped(batch, used, hd)
            return toOut(out)
        }

        let qkv: MLXArray, gates: MLXArray
        switch projection {
        case .fused(let qkvGatesWeight, let gatesBias),
             .fusedWithQuerySplit(let qkvGatesWeight, _, _, let gatesBias):
            let proj = matmul(x, qkvGatesWeight)
            qkv = proj[0..., 0..., 0 ..< 3 * hd].reshaped(batch, length, 3, heads, dimHead).transposed(2, 0, 3, 1, 4)
            gates = sigmoid(proj[0..., 0..., (3 * hd)...] + gatesBias).transposed(0, 2, 1).expandedDimensions(axis: -1)
        case .separate(let toQKV, let toGates):
            // (b, n, 3·h·d) → 3 × (b, h, n, d)
            qkv = toQKV(x).reshaped(batch, length, 3, heads, dimHead).transposed(2, 0, 3, 1, 4)
            // Per-head sigmoid gates: (b, n, h) → (b, h, n, 1).
            gates = sigmoid(toGates(x)).transposed(0, 2, 1).expandedDimensions(axis: -1)
        }
        // Interleaved rotary embeddings, as rotary-embedding-torch applies them.
        let q = RoPE(qkv[0], dimensions: dimHead, traditional: true, base: 10_000, scale: 1, offset: 0)
        let k = RoPE(qkv[1], dimensions: dimHead, traditional: true, base: 10_000, scale: 1, offset: 0)
        var out = scaledDotProductAttention(queries: q, keys: k, values: qkv[2],
                                            scale: 1 / Float(dimHead).squareRoot(), mask: nil)
        out = (out * gates).transposed(0, 2, 1, 3).reshaped(batch, length, hd)
        return toOut(out)
    }
}

private struct FeedForward {
    let norm: L2Norm
    let up: Linear
    let down: Linear

    init(_ w: Weights, _ prefix: String) throws {
        norm = try L2Norm(w, "\(prefix).net.layers.0")
        up = try Linear(w, "\(prefix).net.layers.1")
        down = try Linear(w, "\(prefix).net.layers.4")
    }

    var materializedWeights: [MLXArray] { [up.weight, down.weight] }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        // Exact (erf) GELU, matching PyTorch's default.
        down(fusedGelu(up(norm(x))))
    }
}

private struct Transformer {
    let layers: [(attention: Attention, feedForward: FeedForward)]

    init(_ w: Weights, _ prefix: String, depth: Int, config: BSRoformerConfig, supportsQueryRange: Bool = false) throws {
        layers = try (0..<depth).map { i in
            (try Attention(w, "\(prefix).layers_\(i).attn", heads: config.heads, dimHead: config.dimHead,
                           supportsQueryRange: supportsQueryRange && i == depth - 1),
             try FeedForward(w, "\(prefix).layers_\(i).ff"))
        }
    }

    var materializedWeights: [MLXArray] {
        layers.flatMap { $0.attention.materializedWeights + $0.feedForward.materializedWeights }
    }

    func callAsFunction(_ input: MLXArray, queryRange: Range<Int>? = nil) -> MLXArray {
        var x = input
        for (i, layer) in layers.enumerated() {
            if let queryRange, i == layers.count - 1 {
                x = layer.attention(x, queryRange: queryRange) + x[0..., queryRange, 0...]
                x = layer.feedForward(x) + x
            } else {
                x = layer.attention(x) + x
                x = layer.feedForward(x) + x
            }
        }
        return x
    }
}

/// Consecutive bands of the same width projected in one batched matmul instead of one op per band.
private enum BandSplitGroup {
    case batched(count: Int, width: Int, gain: MLXArray, weight: MLXArray, bias: MLXArray)
    case single(norm: L2Norm, linear: Linear)

    var materializedWeights: [MLXArray] {
        switch self {
        case .batched(_, _, let gain, let weight, let bias): [gain, weight, bias]
        case .single(_, let linear): [linear.weight]
        }
    }

    func callAsFunction(_ chunk: MLXArray) -> MLXArray {
        switch self {
        case .batched(let count, let width, let gain, let weight, let bias):
            let batch = chunk.dim(0), frames = chunk.dim(1)
            let x = chunk.reshaped(batch, frames, count, width).transposed(0, 2, 1, 3)
            return (matmul(fusedL2Norm(x, gain), weight) + bias).transposed(0, 2, 1, 3)
        case .single(let norm, let linear):
            return linear(norm(chunk)).expandedDimensions(axis: -2)
        }
    }
}

/// One small MLP per band, ending in a GLU (fallback when weights are quantized).
private struct MaskEstimator {
    let bands: [(first: Linear, last: Linear)]

    init(_ w: Weights, _ prefix: String, bandCount: Int) throws {
        bands = try (0..<bandCount).map { i in
            (try Linear(w, "\(prefix).to_freqs_\(i).layers.0"), try Linear(w, "\(prefix).to_freqs_\(i).layers.2"))
        }
    }

    /// (b, t, bands, dim) → (b, t, Σ band inputs)
    func callAsFunction(_ x: MLXArray) -> MLXArray {
        let outputs = bands.enumerated().map { i, mlp in
            let halves = mlp.last(tanh(mlp.first(x[.ellipsis, i, 0...]))).split(parts: 2, axis: -1)
            return fusedMulSigmoid(halves[0], halves[1])
        }
        return concatenated(outputs, axis: -1)
    }
}

/// Consecutive bands with identical MLP dimensions evaluated across all stems in two batched matmuls.
private struct BatchedMaskGroup {
    let bandRange: Range<Int>
    let stems: Int
    let hidden: Int
    let outHalf: Int
    /// `(G, dim, S * hidden)`
    let w1: MLXArray
    /// `(1, G, 1, S * hidden)`
    let b1: MLXArray
    /// `(S, G, hidden, out)`
    let w2: MLXArray
    /// `(1, S, G, 1, out)`
    let b2: MLXArray

    var materializedWeights: [MLXArray] { [w1, b1, w2, b2] }

    /// `(b, t, bands, dim)` → `(b, stems, t, G * outHalf)`
    func callAsFunction(_ x: MLXArray) -> MLXArray {
        let batch = x.dim(0), frames = x.dim(1), g = bandRange.count
        let xg = x[0..., 0..., bandRange, 0...].transposed(0, 2, 1, 3)
        let h1 = tanh(matmul(xg, w1) + b1)
            .reshaped(batch, g, frames, stems, hidden)
            .transposed(0, 3, 1, 2, 4)
        let h2 = matmul(h1, w2) + b2
        let halves = h2.split(parts: 2, axis: -1)
        let gated = fusedMulSigmoid(halves[0], halves[1])
        return gated.transposed(0, 1, 3, 2, 4).reshaped(batch, stems, frames, g * outHalf)
    }
}

// MARK: - Model

/// Band-Split RoFormer (Lu et al., 2023) for music source separation, ported from
/// mlx-audio-separator's MLX implementation (MIT).
final class BSRoformer {
    let config: BSRoformerConfig
    private let spectral: SpectralTransform
    private let bandSplitGroups: [BandSplitGroup]
    private let bandSplitPoints: [Int]
    private let blocks: [(time: Transformer, freq: Transformer)]
    private let finalNorm: L2Norm
    private let batchedMasks: [BatchedMaskGroup]?
    private let maskEstimators: [MaskEstimator]?
    private let computeType: DType

    init(weights w: Weights, config: BSRoformerConfig) throws {
        self.config = config
        computeType = try weight(w, "final_norm.weight").dtype
        spectral = SpectralTransform(nFFT: config.nFFT, hop: config.hop)
        let bandInputs = config.freqsPerBand.map { $0 * 2 * config.channels }
        let rawBandSplit = try bandInputs.indices.map { i in
            (norm: try L2Norm(w, "band_split.to_features_\(i).norm"),
             linear: try Linear(w, "band_split.to_features_\(i).linear"),
             width: bandInputs[i])
        }

        // Group contiguous bands of equal width (when unquantized) into batched projections.
        var groups: [BandSplitGroup] = []
        var points: [Int] = []
        var cursor = 0
        var offset = 0
        while cursor < rawBandSplit.count {
            let item = rawBandSplit[cursor]
            if !item.linear.isQuantized, item.linear.bias != nil {
                var end = cursor + 1
                while end < rawBandSplit.count,
                      rawBandSplit[end].width == item.width,
                      !rawBandSplit[end].linear.isQuantized,
                      rawBandSplit[end].linear.bias != nil {
                    end += 1
                }
                let count = end - cursor
                if count > 1 {
                    let slice = rawBandSplit[cursor ..< end]
                    let gain = stacked(slice.map(\.norm.gain), axis: 0).reshaped(1, count, 1, item.width)
                    let weight = stacked(slice.map(\.linear.weight), axis: 0)
                    let bias = stacked(slice.compactMap(\.linear.bias), axis: 0).reshaped(1, count, 1, config.dim)
                    groups.append(.batched(count: count, width: item.width, gain: gain, weight: weight, bias: bias))
                    offset += count * item.width
                    if end < rawBandSplit.count { points.append(offset) }
                    cursor = end
                    continue
                }
            }
            groups.append(.single(norm: item.norm, linear: item.linear))
            offset += item.width
            cursor += 1
            if cursor < rawBandSplit.count { points.append(offset) }
        }
        bandSplitGroups = groups
        bandSplitPoints = points

        blocks = try (0..<config.depth).map { i in
            (try Transformer(w, "layers_\(i).time_transformer", depth: config.timeTransformerDepth, config: config,
                             supportsQueryRange: i == config.depth - 1),
             try Transformer(w, "layers_\(i).freq_transformer", depth: config.freqTransformerDepth, config: config))
        }
        finalNorm = try L2Norm(w, "final_norm")
        let estimators = try config.instruments.indices.map {
            try MaskEstimator(w, "mask_estimators_\($0)", bandCount: bandInputs.count)
        }

        let canBatchMasks = estimators.allSatisfy { est in
            est.bands.allSatisfy { !$0.first.isQuantized && !$0.last.isQuantized && $0.first.bias != nil && $0.last.bias != nil }
        }
        if canBatchMasks, !estimators.isEmpty {
            let stemCount = estimators.count
            var maskGroups: [BatchedMaskGroup] = []
            var b = 0
            while b < bandInputs.count {
                let hidden = estimators[0].bands[b].first.weight.dim(1)
                let out = estimators[0].bands[b].last.weight.dim(1)
                var end = b + 1
                while end < bandInputs.count,
                      estimators[0].bands[end].first.weight.dim(1) == hidden,
                      estimators[0].bands[end].last.weight.dim(1) == out {
                    end += 1
                }
                let g = end - b
                let w1PerBand = (b ..< end).map { band in
                    concatenated(estimators.map { $0.bands[band].first.weight }, axis: 1)
                }
                let b1PerBand = (b ..< end).map { band in
                    concatenated(estimators.map { $0.bands[band].first.bias! }, axis: 0)
                }
                let w2PerStem = estimators.map { est in
                    stacked((b ..< end).map { est.bands[$0].last.weight }, axis: 0)
                }
                let b2PerStem = estimators.map { est in
                    stacked((b ..< end).map { est.bands[$0].last.bias! }, axis: 0)
                }
                maskGroups.append(BatchedMaskGroup(
                    bandRange: b ..< end, stems: stemCount, hidden: hidden, outHalf: out / 2,
                    w1: stacked(w1PerBand, axis: 0),
                    b1: stacked(b1PerBand, axis: 0).reshaped(1, g, 1, stemCount * hidden),
                    w2: stacked(w2PerStem, axis: 0),
                    b2: stacked(b2PerStem, axis: 0).reshaped(1, stemCount, g, 1, out)
                ))
                b = end
            }
            batchedMasks = maskGroups
            maskEstimators = nil
        } else {
            batchedMasks = nil
            maskEstimators = estimators
        }

        // Materialise stacked/transposed weights once at load time rather than on every chunk.
        var toEval: [MLXArray] = []
        toEval.append(contentsOf: bandSplitGroups.flatMap(\.materializedWeights))
        for block in blocks {
            toEval.append(contentsOf: block.time.materializedWeights)
            toEval.append(contentsOf: block.freq.materializedWeights)
        }
        if let batchedMasks { toEval.append(contentsOf: batchedMasks.flatMap(\.materializedWeights)) }
        eval(toEval)
    }

    /// (batch, channels, samples) → (batch, stems, channels, samples), or only the samples in `output`
    /// (then (batch, stems, channels, output.count)): the transformer still sees every frame, but the
    /// last block's time queries/FFN, last frequency transformer, masks and inverse transform run only
    /// on the frames that reach those samples.
    func callAsFunction(_ audio: MLXArray, output: Range<Int>? = nil) -> MLXArray {
        let batch = audio.dim(0), channels = audio.dim(1), length = audio.dim(2)
        let bins = config.nFFT / 2 + 1

        // Complex spectrum, (b·c, t, f) → features (b, t, f·c·2) ordered [freq][channel][re, im].
        let spectrum = spectral.stft(audio.reshaped(batch * channels, length))
        let frames = spectrum.dim(1)
        let real = spectrum.realPart(), imag = spectrum.imaginaryPart()
        // The transformer runs in the weights' precision; the STFT and masking stay in float32.
        let features = stacked([real, imag], axis: -1)
            .reshaped(batch, channels, frames, bins, 2)
            .transposed(0, 2, 3, 1, 4)
            .reshaped(batch, frames, bins * channels * 2)
            .asType(computeType)

        // Frames whose window touches the requested samples (the STFT is centred: frame f covers
        // samples f·hop − nFFT/2 ..< f·hop + nFFT/2).
        let range = output ?? 0 ..< length
        let half = config.nFFT / 2, hop = config.hop
        let f0 = max(0, (range.lowerBound + half - config.nFFT + hop) / hop)
        let f1 = min(frames, (range.upperBound - 1 + half) / hop + 1)
        let used = f1 - f0

        // Band split → (b, t, bands, dim)
        let splits = split(features, indices: bandSplitPoints, axis: -1)
        var x = concatenated(zip(splits, bandSplitGroups).map { $1($0) }, axis: -2)
        let bands = x.dim(2), dim = config.dim

        for block in blocks.dropLast() {
            var y = x.transposed(0, 2, 1, 3).reshaped(batch * bands, frames, dim)
            y = block.time(y)
            x = y.reshaped(batch, bands, frames, dim).transposed(0, 2, 1, 3)
            y = block.freq(x.reshaped(batch * frames, bands, dim))
            x = y.reshaped(batch, frames, bands, dim)
        }

        // Last block: time attention only needs queries for f0..<f1 (attending to all frames),
        // and both time FFN and freq transformer only run on those `used` frames.
        if let lastBlock = blocks.last {
            let queryRange = (f0 > 0 || f1 < frames) ? (f0 ..< f1) : nil
            var y = x.transposed(0, 2, 1, 3).reshaped(batch * bands, frames, dim)
            y = lastBlock.time(y, queryRange: queryRange)
            x = y.reshaped(batch, bands, used, dim).transposed(0, 2, 1, 3)
            y = lastBlock.freq(x.reshaped(batch * used, bands, dim))
            x = y.reshaped(batch, used, bands, dim)
        }
        x = finalNorm(x)

        // Complex masks (b, s, t, f, c, 2) applied to the mixture spectrum (b, 1, t, f, c).
        let stems = config.instruments.count
        let rawMasks: MLXArray
        if let batchedMasks {
            rawMasks = concatenated(batchedMasks.map { $0(x) }, axis: -1)
        } else {
            rawMasks = stacked(maskEstimators!.map { $0(x) }, axis: 1)
        }
        let masks = rawMasks
            .reshaped(batch, stems, used, bins, channels, 2)
            .asType(.float32)
        let maskReal = masks[.ellipsis, 0], maskImag = masks[.ellipsis, 1]
        let mixReal = real.reshaped(batch, channels, frames, bins)[0..., 0..., f0 ..< f1].transposed(0, 2, 3, 1).expandedDimensions(axis: 1)
        let mixImag = imag.reshaped(batch, channels, frames, bins)[0..., 0..., f0 ..< f1].transposed(0, 2, 3, 1).expandedDimensions(axis: 1)
        let outReal = mixReal * maskReal - mixImag * maskImag
        let outImag = mixReal * maskImag + mixImag * maskReal

        // (b, s, t, f, c) → (b·s·c, t, f) for the inverse transform.
        let toFrames = { (part: MLXArray) in
            part.transposed(0, 1, 4, 2, 3).reshaped(batch * stems * channels, used, bins)
        }
        let separated = toFrames(outReal) + toFrames(outImag) * MLXArray(real: 0, imaginary: 1)
        return spectral.istft(separated, firstFrame: f0, totalFrames: frames, samples: range)
            .reshaped(batch, stems, channels, range.count)
    }
}
