import Foundation
import MLX

/// `torch.stft`/`torch.istft` as BS-Roformer uses them: `center=True` with reflect padding,
/// a periodic Hann window, one-sided spectrum, no normalisation.
///
/// Frames are built from hop-sized blocks, so `nFFT` must be a multiple of `hop`.
struct SpectralTransform {
    let nFFT: Int
    let hop: Int
    private let window: MLXArray
    private let windowSquared: [Float]
    private let leftPadIndices: MLXArray
    /// Exact overlap-added squared Hann envelope in the interior (when `nFFT / hop >= 3`).
    private let interiorEnvelope: Float?

    init(nFFT: Int, hop: Int) {
        precondition(nFFT % hop == 0, "nFFT must be a multiple of hop")
        self.nFFT = nFFT
        self.hop = hop
        let hann = (0..<nFFT).map { 0.5 - 0.5 * cos(2 * Float.pi * Float($0) / Float(nFFT)) }
        window = MLXArray(hann)
        windowSquared = hann.map { $0 * $0 }
        let pad = nFFT / 2
        leftPadIndices = MLXArray((1...pad).reversed().map(Int32.init))
        let k = nFFT / hop
        interiorEnvelope = k >= 3 ? Float(3 * k) / 8 : nil
    }

    private var blocksPerFrame: Int { nFFT / hop }

    /// Number of frames `stft` produces for `length` samples.
    func frameCount(for length: Int) -> Int { 1 + length / hop }

    /// (batch, samples) real → (batch, frames, nFFT/2 + 1) complex.
    func stft(_ signal: MLXArray) -> MLXArray {
        let batch = signal.dim(0), length = signal.dim(1)
        let pad = nFFT / 2
        precondition(length > pad, "signal too short for reflect padding")
        // Reflect padding mirrors around the edge samples without repeating them.
        let left = signal.take(leftPadIndices, axis: 1)
        let right = signal.take(MLXArray((length - pad - 1 ..< length - 1).reversed().map(Int32.init)), axis: 1)
        let padded = concatenated([left, signal, right], axis: 1)

        let frames = frameCount(for: length)
        let k = blocksPerFrame
        let blocks = padded[0..., 0 ..< (frames + k - 1) * hop].reshaped(batch, frames + k - 1, hop)
        // Frame f is blocks f ..< f + k laid end to end.
        let framed = concatenated((0..<k).map { blocks[0..., $0 ..< $0 + frames, 0...] }, axis: -1)
        return rfft(framed * window, axis: -1)
    }

    /// (batch, frames, nFFT/2 + 1) complex → (batch, length) real.
    func istft(_ spectrum: MLXArray, length: Int) -> MLXArray {
        istft(spectrum, firstFrame: 0, totalFrames: spectrum.dim(1), samples: 0 ..< length)
    }

    /// Samples `samples` of the inverse transform of a `totalFrames`-frame spectrum, given only its
    /// frames from `firstFrame` on (enough of them to cover `samples`).
    func istft(_ spectrum: MLXArray, firstFrame: Int, totalFrames: Int, samples: Range<Int>) -> MLXArray {
        let batch = spectrum.dim(0), frames = spectrum.dim(1)
        let k = blocksPerFrame
        let framed = (irfft(spectrum, n: nFFT, axis: -1) * window).reshaped(batch, frames, k, hop)

        // Overlap-add: output block j collects block i of frame j − i.
        var sum = padded(framed[0..., 0..., 0, 0...], widths: [0, [0, k - 1], 0])
        for i in 1..<k {
            sum = sum + padded(framed[0..., 0..., i, 0...], widths: [0, [i, k - 1 - i], 0])
        }
        let signal = sum.reshaped(batch, (frames + k - 1) * hop)

        // Padded position p = n + nFFT/2 sits at p − firstFrame·hop in `signal`.
        let start = samples.lowerBound + nFFT / 2 - firstFrame * hop
        precondition(start >= 0 && start + samples.count <= signal.dim(1), "the frames don't cover the samples")
        let slice = signal[0..., start ..< start + samples.count]
        let envStart = samples.lowerBound + nFFT / 2
        let envEnd = samples.upperBound + nFFT / 2
        // For a periodic Hann window with k >= 3, every interior sample has an exact constant envelope (3k/8).
        if let constant = interiorEnvelope, envStart >= (k - 1) * hop, envEnd <= totalFrames * hop {
            return slice / constant
        }
        let envelope = squaredWindowEnvelope(frames: totalFrames, range: envStart ..< envEnd)
        return slice / maximum(MLXArray(envelope), 1e-11)
    }

    /// Overlap-added squared window over `range`, which `istft` divides out for perfect reconstruction.
    private func squaredWindowEnvelope(frames: Int, range: Range<Int>) -> [Float] {
        let count = range.count
        guard count > 0 else { return [] }
        let k = blocksPerFrame
        let interiorStart = (k - 1) * hop
        let interiorEnd = frames * hop
        if let constant = interiorEnvelope, interiorStart < interiorEnd {
            var envelope = [Float](repeating: constant, count: count)
            // Left edge: positions < (k - 1) * hop
            let leftEnd = min(range.upperBound, interiorStart)
            if range.lowerBound < leftEnd {
                for p in range.lowerBound ..< leftEnd {
                    var sum: Float = 0
                    let fMax = min(frames - 1, p / hop)
                    for f in 0 ... fMax {
                        let idx = p - f * hop
                        if idx < nFFT { sum += windowSquared[idx] }
                    }
                    envelope[p - range.lowerBound] = sum
                }
            }
            // Right edge: positions >= frames * hop
            let rightStart = max(range.lowerBound, interiorEnd)
            if rightStart < range.upperBound {
                for p in rightStart ..< range.upperBound {
                    var sum: Float = 0
                    let fMin = max(0, (p - nFFT) / hop + 1)
                    if fMin <= frames - 1 {
                        for f in fMin ... (frames - 1) {
                            let idx = p - f * hop
                            if idx >= 0 && idx < nFFT { sum += windowSquared[idx] }
                        }
                    }
                    envelope[p - range.lowerBound] = sum
                }
            }
            return envelope
        }
        var envelope = [Float](repeating: 0, count: count)
        let fMin = max(0, (range.lowerBound - nFFT) / hop + 1)
        let fMax = min(frames - 1, (range.upperBound - 1) / hop)
        if fMin <= fMax {
            for f in fMin ... fMax {
                let offset = f * hop
                let lo = max(range.lowerBound, offset)
                let hi = min(range.upperBound, offset + nFFT)
                for p in lo ..< hi { envelope[p - range.lowerBound] += windowSquared[p - offset] }
            }
        }
        return envelope
    }
}
