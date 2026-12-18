import AVFoundation
import Foundation
import MLX
import Testing
@testable import StemSeparation

/// Model tests need local files:
///   STEM_SW_CHECKPOINT  BS-Roformer-SW.ckpt
///   STEM_SW_SAFETENSORS mlx-audio-separator's converted weights (reference for the converter)
///   STEM_SW_PARITY      folder with clip.wav and ref/clip_(<stem>)_BS-Roformer-SW.wav from the Python CLI
@Suite(.serialized) struct StemSeparationTests {
    nonisolated static let env = ProcessInfo.processInfo.environment
    nonisolated static let checkpoint = env["STEM_SW_CHECKPOINT"].map(URL.init(fileURLWithPath:))
    nonisolated static let reference = env["STEM_SW_SAFETENSORS"].map(URL.init(fileURLWithPath:))
    nonisolated static let parity = env["STEM_SW_PARITY"].map(URL.init(fileURLWithPath:))

    @Test func stftRoundTripIsLossless() {
        let transform = SpectralTransform(nFFT: 2048, hop: 512)
        for length in [44_100, 409_600, 5_000] {
            let signal = MLXRandom.uniform(low: -1, high: 1, [2, length])
            let restored = transform.istft(transform.stft(signal), length: length)
            let error = abs(restored - signal).max().item(Float.self)
            #expect(error < 1e-4, "length \(length): max error \(error)")
        }
    }

    @Test func stftSubrangeMatchesFullReconstruction() {
        let transform = SpectralTransform(nFFT: 2048, hop: 512)
        let length = 44_100
        let signal = MLXRandom.uniform(low: -1, high: 1, [2, length])
        let spectrum = transform.stft(signal)
        let frames = spectrum.dim(1)
        let full = transform.istft(spectrum, length: length)
        let half = transform.nFFT / 2, hop = transform.hop
        // Test left edge, interior (constant COLA fast path), and right edge.
        for range in [0 ..< 4_096, 10_000 ..< 22_050, (length - 4_096) ..< length] {
            let f0 = max(0, (range.lowerBound + half - transform.nFFT + hop) / hop)
            let f1 = min(frames, (range.upperBound - 1 + half) / hop + 1)
            let slice = transform.istft(spectrum[0..., f0 ..< f1, 0...], firstFrame: f0, totalFrames: frames, samples: range)
            let expected = full[0..., range]
            let error = abs(slice - expected).max().item(Float.self)
            #expect(error < 1e-4, "range \(range): max error \(error)")
        }
    }

    @Test(.enabled(if: reference != nil))
    func minimumStepControlsReadinessAcrossResets() throws {
        let separator = try ChunkSeparator(weights: Self.reference!, precision: .bfloat16)
        let plan = StreamingPlan.seconds(context: 6, step: 1, lookahead: 0.5)
        let stream = StreamingSeparator(separator: separator, plan: plan)
        let samples = [Float](repeating: 0, count: plan.latency)

        stream.minimumStep = 2 * plan.step
        stream.append(left: samples, right: samples)
        #expect(!stream.canProcess)
        #expect(stream.requiredPending == plan.latency + plan.step)
        stream.append(left: Array(samples.prefix(plan.step)), right: Array(samples.prefix(plan.step)))
        #expect(stream.canProcess)

        stream.reset()
        #expect(stream.pending == 0)
        #expect(stream.effectiveStep == 2 * plan.step)
        stream.minimumStep = plan.context
        #expect(stream.effectiveStep == plan.context - plan.lookahead - plan.crossfade - 88_200)
        stream.minimumStep = 0
        #expect(stream.requiredPending == plan.latency)
    }

    @Test func stftMatchesFramingConvention() {
        // center=True: frame 0 is centred on sample 0, so a lone impulse there lands in frame 0 only.
        let transform = SpectralTransform(nFFT: 2048, hop: 512)
        var samples = [Float](repeating: 0, count: 8_192)
        samples[4_096] = 1
        let spectrum = transform.stft(MLXArray(samples, [1, 8_192]))
        #expect(spectrum.shape == [1, 17, 1025])
        let energy = abs(spectrum).sum(axis: -1)[0].asArray(Float.self)
        #expect(energy.firstIndex(of: energy.max()!) == 8)
    }

    @Test func chunkStartsCoverTheTail() {
        #expect(StemSplitter.chunkStarts(length: 882_000, chunk: 409_600, step: 352_800) == [0, 352_800, 472_400])
        #expect(StemSplitter.chunkStarts(length: 409_600, chunk: 409_600, step: 352_800) == [0])
    }

    @Test func overlapAddStreamsTheSameAsAWholeBuffer() throws {
        let (length, chunk, step, outputs) = (10_000, 1_500, 1_200, 3)
        var chunks: [Int: [Float]] = [:]
        let window = StemSplitter.hamming(chunk)
        for start in StemSplitter.chunkStarts(length: length, chunk: chunk, step: step) {
            chunks[start] = (0..<(outputs * chunk)).map { i in Float.random(in: -1...1) * window[i % chunk] }
        }
        // Reference: accumulate everything, then normalise.
        var sums = [[Float]](repeating: [Float](repeating: 0, count: length), count: outputs)
        var weights = [Float](repeating: 0, count: length)
        for (start, values) in chunks {
            for s in 0..<outputs { for i in 0..<chunk { sums[s][start + i] += values[s * chunk + i] } }
            for i in 0..<chunk { weights[start + i] += window[i] }
        }
        let expected = sums.map { sum in sum.indices.map { sum[$0] / max(weights[$0], 1e-10) * 0.5 } }

        var streamed = [[Float]](repeating: [], count: outputs)
        var next = 0
        try StemSplitter.overlapAdd(length: length, chunk: chunk, step: step, outputs: outputs, gain: 0.5, progress: { _ in },
                                    emit: { start, block in
                                        #expect(start == next)
                                        next = start + block[0].count
                                        for s in 0..<outputs { streamed[s] += block[s] }
                                    }, windowed: { chunks[$0]! })
        #expect(next == length)
        for s in 0..<outputs {
            let worst = zip(streamed[s], expected[s]).map { abs($0 - $1) }.max() ?? 0
            #expect(worst < 1e-5, "output \(s): \(worst)")
        }
    }

    /// STEM_MEGA_SAFETENSORS (converted weights) and STEM_MEGA_PARITY (clip.wav plus
    /// ref/clip_(<stem>)_mega53.wav from mlx-audio-separator) compare MVSep Mega with the Python port.
    nonisolated static let megaWeights = env["STEM_MEGA_SAFETENSORS"].map(URL.init(fileURLWithPath:))
    nonisolated static let megaParity = env["STEM_MEGA_PARITY"].map(URL.init(fileURLWithPath:))

    @Test(.enabled(if: megaWeights != nil && megaParity != nil), .timeLimit(.minutes(10)))
    func megaSeparationMatchesPython() throws {
        let splitter = try StemSplitter(weights: Self.megaWeights!, config: .mega53)
        let mix = try Self.read(Self.megaParity!.appendingPathComponent("clip.wav"))
        let clock = ContinuousClock(), start = clock.now
        let stems = try splitter.separate(left: mix[0], right: mix[1])
        print("Separated \(mix[0].count) samples into \(stems.count) stems in \(clock.now - start)")
        var compared = 0
        for stem in stems {
            let expected = try Self.read(Self.megaParity!.appendingPathComponent("ref/clip_(\(stem.name))_mega53.wav"))
            var energy = 0.0
            for channel in expected { for sample in channel { energy += Double(sample) * Double(sample) } }
            let level = 10 * log10(energy / Double(expected[0].count * 2) + 1e-20)
            guard level > -60 else { continue }   // near-silent categories: the ratio means nothing
            let sdr = Self.sdr(reference: expected, estimate: [stem.left, stem.right])
            print("  \(stem.name): \(String(format: "%.1f", sdr)) dB vs Python (level \(String(format: "%.0f", level)) dB)")
            #expect(sdr > 30, "\(stem.name) differs from the Python reference")
            compared += 1
        }
        #expect(compared >= 5)
    }

    @Test func keyMappingMatchesReference() {
        let cases = [
            "band_split.to_features.3.0.gamma": "band_split.to_features_3.norm.weight",
            "band_split.to_features.3.1.bias": "band_split.to_features_3.linear.bias",
            "layers.4.0.layers.0.0.to_qkv.weight": "layers_4.time_transformer.layers_0.attn.to_qkv.weight",
            "layers.4.1.layers.0.0.to_out.0.weight": "layers_4.freq_transformer.layers_0.attn.to_out.layers.0.weight",
            "layers.4.1.layers.0.1.net.0.gamma": "layers_4.freq_transformer.layers_0.ff.net.layers.0.weight",
            "layers.4.1.layers.0.1.net.4.bias": "layers_4.freq_transformer.layers_0.ff.net.layers.4.bias",
            "mask_estimators.5.to_freqs.61.0.2.weight": "mask_estimators_5.to_freqs_61.layers.2.weight",
            "final_norm.gamma": "final_norm.weight",
        ]
        for (torch, mlx) in cases {
            #expect(StemSplitter.mlxName(forTorchKey: torch, hasLinearTransformers: false) == mlx)
        }
        #expect(StemSplitter.mlxName(forTorchKey: "layers.0.0.layers.0.0.rotary_embed.freqs", hasLinearTransformers: false) == nil)
    }

    @Test(.enabled(if: checkpoint != nil && reference != nil), .timeLimit(.minutes(5)))
    func checkpointConversionMatchesPython() throws {
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("sw-\(UUID()).safetensors")
        defer { try? FileManager.default.removeItem(at: output) }
        let count = try StemSplitter.convertCheckpoint(Self.checkpoint!, to: output)
        let ours = try loadArrays(url: output)
        let theirs = try loadArrays(url: Self.reference!)
        #expect(count == theirs.count)
        #expect(Set(ours.keys) == Set(theirs.keys))
        var worst: Float = 0
        for (key, value) in theirs {
            guard let mine = ours[key] else { continue }
            #expect(mine.shape == value.shape, "\(key)")
            worst = max(worst, abs(mine - value).max().item(Float.self))
        }
        #expect(worst == 0)
    }

    @Test(.enabled(if: reference != nil && parity != nil), .timeLimit(.minutes(5)))
    func separationMatchesPython() throws {
        let splitter = try StemSplitter(weights: Self.reference!)
        let mix = try Self.read(Self.parity!.appendingPathComponent("clip.wav"))
        let clock = ContinuousClock(), start = clock.now
        let stems = try splitter.separate(left: mix[0], right: mix[1])
        print("Separated \(mix[0].count) samples in \(clock.now - start)")
        for stem in stems {
            let expected = try Self.read(Self.parity!.appendingPathComponent("ref/clip_(\(stem.name))_BS-Roformer-SW.wav"))
            let sdr = Self.sdr(reference: expected, estimate: [stem.left, stem.right])
            print("  \(stem.name): \(String(format: "%.1f", sdr)) dB vs Python")
            #expect(sdr > 40, "\(stem.name) differs from the Python reference")
        }
    }

    nonisolated static let hq3Weights = env["STEM_HQ3_SAFETENSORS"].map(URL.init(fileURLWithPath:))

    @Test(.enabled(if: hq3Weights != nil), .timeLimit(.minutes(3)))
    func instHQ3ReconstructsDryAndMatchesFullISTFT() throws {
        let count = Int(1.46 * 44_100)
        let step = Int(0.30 * 44_100)
        let lookahead = Int(0.08 * 44_100)
        let xfade = Int(0.03 * 44_100)
        let emitEnd = count - lookahead
        let wanted = (emitEnd - step - xfade)..<emitEnd
        var left = [Float](repeating: 0, count: count)
        var right = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let t = Float(i) / 44_100
            left[i] = 0.45 * sin(2 * .pi * 110 * t) + 0.3 * sin(2 * .pi * 440 * t) + 0.2 * sin(2 * .pi * 1760 * t)
            right[i] = 0.45 * sin(2 * .pi * 110 * t) + 0.3 * sin(2 * .pi * 554.37 * t) + 0.2 * sin(2 * .pi * 2217.46 * t)
        }

        let separator = try InstHQ3ChunkSeparator(weights: Self.hq3Weights!, precision: .float32)
        let partial = left.withUnsafeBufferPointer { l in
            right.withUnsafeBufferPointer { r in
                separator.separate(left: l.baseAddress!, right: r.baseAddress!, count: count, output: wanted, partialISTFT: true)
            }
        }
        let full = left.withUnsafeBufferPointer { l in
            right.withUnsafeBufferPointer { r in
                separator.separate(left: l.baseAddress!, right: r.baseAddress!, count: count, output: wanted, partialISTFT: false)
            }
        }
        #expect(separator.failures == 0)
        let allFinite = partial.allSatisfy(\.isFinite) && full.allSatisfy(\.isFinite)
        #expect(allFinite)
        let n = wanted.count
        var reconErr: Float = 0
        var istftErr: Float = 0
        for i in 0..<n {
            reconErr = max(reconErr, abs((partial[i] + partial[2 * n + i]) - left[wanted.lowerBound + i]))
            reconErr = max(reconErr, abs((partial[n + i] + partial[3 * n + i]) - right[wanted.lowerBound + i]))
            istftErr = max(istftErr, abs(partial[2 * n + i] - full[2 * n + i]))
            istftErr = max(istftErr, abs(partial[3 * n + i] - full[3 * n + i]))
        }
        #expect(reconErr < 1e-5, "vocals + backing diverged from dry: \(reconErr)")
        #expect(istftErr < 1e-5, "partial ISTFT diverged from full ISTFT: \(istftErr)")
    }

    @Test(.enabled(if: hq3Weights != nil), .timeLimit(.minutes(3)))
    func instHQ3EliminatesSilenceAndLowVolumeNoiseFloor() throws {
        let count = Int(1.46 * 44_100)
        let step = Int(0.30 * 44_100)
        let lookahead = Int(0.08 * 44_100)
        let xfade = Int(0.03 * 44_100)
        let emitEnd = count - lookahead
        let wanted = (emitEnd - step - xfade)..<emitEnd
        let n = wanted.count
        let separator = try InstHQ3ChunkSeparator(weights: Self.hq3Weights!, precision: .float32)

        // 1. Pure digital silence must bypass inference and emit exact zeros (no -50 dBFS bias noise).
        let zeros = [Float](repeating: 0, count: count)
        let silentOut = zeros.withUnsafeBufferPointer { z in
            separator.separate(left: z.baseAddress!, right: z.baseAddress!, count: count, output: wanted)
        }
        let silentPeak = silentOut.reduce(Float(0)) { max($0, abs($1)) }
        #expect(silentPeak == 0, "zero-input output had non-zero noise: \(silentPeak)")

        // 2. Quiet-input scaling (-34 dB, -46 dB, -60 dB) must track the scaled reference cleanly.
        var left = [Float](repeating: 0, count: count)
        var right = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let t = Float(i) / 44_100
            left[i] = 0.45 * sin(2 * .pi * 110 * t) + 0.3 * sin(2 * .pi * 440 * t) + 0.2 * sin(2 * .pi * 1760 * t)
            right[i] = 0.45 * sin(2 * .pi * 110 * t) + 0.3 * sin(2 * .pi * 554.37 * t) + 0.2 * sin(2 * .pi * 2217.46 * t)
        }
        let ref = left.withUnsafeBufferPointer { l in
            right.withUnsafeBufferPointer { r in
                separator.separate(left: l.baseAddress!, right: r.baseAddress!, count: count, output: wanted)
            }
        }
        for (scale, minSDR): (Float, Double) in [(0.02, 50.0), (0.005, 50.0), (0.001, 50.0)] {
            let qLeft = left.map { $0 * scale }
            let qRight = right.map { $0 * scale }
            let quiet = qLeft.withUnsafeBufferPointer { l in
                qRight.withUnsafeBufferPointer { r in
                    separator.separate(left: l.baseAddress!, right: r.baseAddress!, count: count, output: wanted)
                }
            }
            let refVocals = [Array(ref[0..<n]).map { $0 * scale }, Array(ref[n..<(2 * n)]).map { $0 * scale }]
            let refBacking = [Array(ref[(2 * n)..<(3 * n)]).map { $0 * scale }, Array(ref[(3 * n)..<(4 * n)]).map { $0 * scale }]
            let estVocals = [Array(quiet[0..<n]), Array(quiet[n..<(2 * n)])]
            let estBacking = [Array(quiet[(2 * n)..<(3 * n)]), Array(quiet[(3 * n)..<(4 * n)])]
            let vocalSDR = Self.sdr(reference: refVocals, estimate: estVocals)
            let backingSDR = Self.sdr(reference: refBacking, estimate: estBacking)
            print("  HQ3 quiet scale=\(scale): vocalsSDR=\(String(format: "%.1f", vocalSDR)) dB backingSDR=\(String(format: "%.1f", backingSDR)) dB")
            #expect(vocalSDR > minSDR, "quiet scale \(scale) vocals SDR too low: \(vocalSDR)")
            #expect(backingSDR > minSDR, "quiet scale \(scale) backing SDR too low: \(backingSDR)")
        }

        // 3. Silent output window inside a loud 1.46 s context window must suppress ConvTDFNet's bias burst.
        var gapLeft = [Float](repeating: 0, count: count)
        var gapRight = [Float](repeating: 0, count: count)
        let loudEnd = Int(0.8 * 44_100)
        for i in 0..<loudEnd {
            let t = Float(i) / 44_100
            gapLeft[i] = 0.7 * sin(2 * .pi * 220 * t)
            gapRight[i] = 0.7 * sin(2 * .pi * 330 * t)
        }
        let gapOut = gapLeft.withUnsafeBufferPointer { l in
            gapRight.withUnsafeBufferPointer { r in
                separator.separate(left: l.baseAddress!, right: r.baseAddress!, count: count, output: wanted)
            }
        }
        let gapPeak = gapOut.reduce(Float(0)) { max($0, abs($1)) }
        #expect(gapPeak < 1e-6, "silent gap inside loud context leaked bias noise: \(gapPeak)")
        #expect(separator.failures == 0)
    }

    // MARK: Helpers

    static func read(_ url: URL) throws -> [[Float]] {
        let file = try AVAudioFile(forReading: url)
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
        try file.read(into: buffer)
        let frames = Int(buffer.frameLength)
        return (0..<Int(buffer.format.channelCount)).map { Array(UnsafeBufferPointer(start: buffer.floatChannelData![$0], count: frames)) }
    }

    static func sdr(reference: [[Float]], estimate: [[Float]]) -> Double {
        var signal = 0.0, noise = 0.0
        for c in 0..<2 {
            let n = min(reference[c].count, estimate[c].count)
            for i in 0..<n {
                let r = Double(reference[c][i]), e = Double(estimate[c][i])
                signal += r * r
                noise += (r - e) * (r - e)
            }
        }
        return 10 * log10(signal / max(noise, 1e-20))
    }
}
