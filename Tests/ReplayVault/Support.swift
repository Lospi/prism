import CryptoKit
import Foundation

/// A fresh temporary directory, removed by `cleanup()`.
nonisolated struct Scratch {
    let url: URL

    init(_ name: String = "vault") {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("replayvault-\(name)-\(UUID().uuidString)", isDirectory: true)
    }

    func cleanup() {
        // Restore permissions a test may have removed so the tree can be deleted.
        if let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil) {
            for case let u as URL in e { chmod(u.path, 0o755) }
        }
        chmod(url.path, 0o755)
        try? FileManager.default.removeItem(at: url)
    }

    /// A vault with an ephemeral key. The Keychain is never touched.
    func vault(key: SymmetricKey = SymmetricKey(size: .bits256), codec: ReplayVault.AudioCodec = .default,
               blockFrames: Int = 16_384, dataBlockBytes: Int = 1 << 20) throws -> ReplayVault {
        try ReplayVault(root: url, key: key, audioCodec: codec,
                        audioBlockFrames: blockFrames, dataBlockBytes: dataBlockBytes)
    }
}

/// Deterministic generator so failures reproduce.
nonisolated struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    init(_ seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

nonisolated enum Signals {
    /// Four stereo stems (vocals, drums, bass, other) at `rate`. Synthetic, but shaped like
    /// separated output: gated vocals with vibrato, decaying noise hits, a low bass line and a
    /// quiet pad with a noise floor. Model output is noisier in the low bits than these clean
    /// sines, so real compression ratios will probably be a little worse.
    static func stems(seconds: Double, rate: Double = 44_100, seed: UInt64 = 1) -> [[Float]] {
        let n = Int(seconds * rate)
        var rng = SplitMix(seed)
        var out = [[Float]](repeating: [Float](repeating: 0, count: n), count: 8)
        func noise() -> Float { Float(Double(rng.next() >> 11) / Double(1 << 53) * 2 - 1) }
        let beat = Int(rate * 0.5)
        for i in 0 ..< n {
            let t = Double(i) / rate
            // Vocals: on for 3 s, off for 1 s.
            let phrase = t.truncatingRemainder(dividingBy: 4) < 3 ? 1.0 : 0.0
            let f0 = 220 * (1 + 0.01 * sin(2 * .pi * 5.5 * t))
            var v = 0.0
            for h in 1 ... 6 { v += sin(2 * .pi * f0 * Double(h) * t) / Double(h * h) }
            let vocal = Float(0.3 * phrase * v) + 1e-4 * noise()
            // Drums: noise hit every half beat with exponential decay.
            let since = Double(i % beat) / rate
            let drum = Float(exp(-since * 25)) * 0.5 * noise() + Float(0.4 * exp(-since * 8) * sin(2 * .pi * 60 * since))
            // Bass.
            let bass = Float(0.35 * sin(2 * .pi * 55 * t) + 0.1 * sin(2 * .pi * 110 * t))
            // Pad.
            let pad = Float(0.08 * (sin(2 * .pi * 261.6 * t) + sin(2 * .pi * 329.6 * t) + sin(2 * .pi * 392 * t))) + 3e-4 * noise()
            let stems: [Float] = [vocal, drum, bass, pad]
            for s in 0 ..< 4 {
                let width: Float = 1 + 0.002 * noise()
                out[2 * s][i] = stems[s]
                out[2 * s + 1][i] = stems[s] * width
            }
        }
        return out
    }

    /// Floats with every awkward bit pattern mixed in.
    static func awkward(frames: Int, channels: Int, seed: UInt64) -> [[Float]] {
        var rng = SplitMix(seed)
        let specials: [Float] = [
            0, -0, .infinity, -.infinity, .nan, Float(bitPattern: 0x7FC0_1234), Float(bitPattern: 0xFFA0_0001),
            .leastNonzeroMagnitude, -.leastNonzeroMagnitude, .greatestFiniteMagnitude, -.greatestFiniteMagnitude,
            .leastNormalMagnitude, 1, -1,
        ]
        return (0 ..< channels).map { _ in
            (0 ..< frames).map { _ in
                switch rng.next() % 4 {
                case 0: specials[Int(rng.next() % UInt64(specials.count))]
                case 1: Float(bitPattern: UInt32(truncatingIfNeeded: rng.next()))
                default: Float(Double(rng.next() >> 11) / Double(1 << 53) * 2 - 1)
                }
            }
        }
    }
}

/// Bitwise equality, so NaN payloads and -0 count.
nonisolated func bitsEqual(_ a: [[Float]], _ b: [[Float]]) -> Bool {
    guard a.count == b.count else { return false }
    for (x, y) in zip(a, b) {
        guard x.count == y.count else { return false }
        for i in x.indices where x[i].bitPattern != y[i].bitPattern { return false }
    }
    return true
}

nonisolated func slice(_ channels: [[Float]], _ range: Range<Int>) -> [[Float]] {
    channels.map { Array($0[range]) }
}

nonisolated func now() -> Double {
    Double(DispatchTime.now().uptimeNanoseconds) / 1e9
}
