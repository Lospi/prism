import AVFoundation
import CryptoKit
import Foundation

/// Phase 2 measurements: compressed size, encode and decode throughput, write latency including
/// fsync, and random-seek latency, for each codec and block size.
nonisolated enum Bench {
    static func run(file: String?) throws {
        let (audio, label) = try load(file)
        let frames = audio[0].count
        let rate = 44_100.0
        let rawBytes = audio.count * frames * 4
        let mb = Double(rawBytes) / 1_048_576
        print("Input: \(label), \(audio.count) ch × \(frames) frames (\(String(format: "%.1f", Double(frames) / rate)) s at 44.1 kHz), \(String(format: "%.1f", mb)) MiB raw")
        print("Host: \(ProcessInfo.processInfo.activeProcessorCount) cores, macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
        print("Temp volume: \(FileManager.default.temporaryDirectory.path)\n")

        // 1. Codec comparison at the default block size. The data path runs in parallel across cores.
        print("Codec comparison, 16384-frame blocks (best of 3)")
        print(pad("codec", 18) + pad("ratio", 8) + pad("MiB/min", 9) + pad("write MiB/s", 13) + pad("read MiB/s", 12) + pad("1-core enc", 12) + "1-core dec")
        let codecs: [ReplayVault.AudioCodec] = ReplayVault.Transform.allCases.flatMap { t in
            [ReplayVault.Algorithm.store, .lz4, .lzfse, .zlib, .lzbitmap].map { ReplayVault.AudioCodec(transform: t, algorithm: $0) }
        } + [ReplayVault.AudioCodec(transform: .delta1, algorithm: .lzma), ReplayVault.AudioCodec(transform: .delta2, algorithm: .lzma)]
        let minutes = Double(frames) / rate / 60
        for codec in codecs {
            if codec.transform == .none, codec.algorithm != .store, codec.algorithm != .lzfse { continue }
            let s = Scratch("bench"); defer { s.cleanup() }
            let v = try s.vault(codec: codec)
            let quick = codec.algorithm == .lzma
            let write = try best(quick ? 1 : 3) { try v.writeAudio(audio, to: "b.prv") }
            let size = try fileSize(s.url.appendingPathComponent("b.prv"))
            let read = try best(quick ? 1 : 3) { _ = try v.readAudio("b.prv") }
            let single = quick ? (0.0, 0.0) : try singleCore(audio: Array(audio.prefix(2)), frames: min(frames, 44_100 * 20), codec: codec)
            print(pad("\(codec)", 18)
                  + pad(String(format: "%.3f", Double(size) / Double(rawBytes)), 8)
                  + pad(String(format: "%.1f", Double(size) / 1_048_576 / minutes), 9)
                  + pad(String(format: "%.0f", mb / write), 13)
                  + pad(String(format: "%.0f", mb / read), 12)
                  + pad(quick ? "-" : String(format: "%.0f", single.0), 12)
                  + (quick ? "-" : String(format: "%.0f", single.1)))
        }
        print("ratio = stored size / raw float size. 1-core columns: MiB/s of raw audio encoded or decoded in memory on one thread, without I/O.\n")

        // 2. Block size against seek cost and overhead for the default codec.
        print("Block size against random seek, default codec \(ReplayVault.AudioCodec.default), cold open of each file")
        print(pad("block", 8) + pad("ratio", 8) + pad("seek 4096 p50", 15) + pad("p95", 9) + pad("max", 9) + pad("seek 1 s p50", 14) + "p95")
        for block in [4096, 8192, 16_384, 32_768, 65_536] {
            let s = Scratch("seek"); defer { s.cleanup() }
            let v = try s.vault(blockFrames: block)
            try v.writeAudio(audio, to: "s.prv")
            let size = try fileSize(s.url.appendingPathComponent("s.prv"))
            var rng = SplitMix(UInt64(block))
            func seeks(_ length: Int, _ count: Int) throws -> [Double] {
                try (0 ..< count).map { _ in
                    let start = Int(rng.next() % UInt64(frames - length))
                    let t0 = now()
                    _ = try v.readAudio("s.prv", frames: start ..< start + length)
                    return (now() - t0) * 1000
                }
            }
            let short = try seeks(4096, 400).sorted()
            let long = try seeks(44_100, 100).sorted()
            print(pad("\(block)", 8) + pad(String(format: "%.3f", Double(size) / Double(rawBytes)), 8)
                  + pad(ms(pct(short, 0.5)), 15) + pad(ms(pct(short, 0.95)), 9) + pad(ms(short.last!), 9)
                  + pad(ms(pct(long, 0.5)), 14) + ms(pct(long, 0.95)))
        }
        print("Each seek opens the file, authenticates header and index, then preads, decrypts and decodes the overlapping blocks (page cache warm).\n")

        // 3. Write latency for chunk-sized files, as a background writer would produce them.
        print("Chunk write latency, default codec, including fsync and rename")
        for seconds in [1.0, 5.0, 30.0] {
            let length = min(frames, Int(seconds * rate))
            let chunk = slice(audio, 0 ..< length)
            let s = Scratch("chunks"); defer { s.cleanup() }
            let v = try s.vault()
            var times: [Double] = []
            for i in 0 ..< 30 {
                let t0 = now()
                try v.writeAudio(chunk, to: "c/\(i).prv")
                times.append((now() - t0) * 1000)
            }
            times.sort()
            print("  \(String(format: "%4.0f", seconds)) s chunk: p50 \(ms(pct(times, 0.5))), p95 \(ms(pct(times, 0.95))), max \(ms(times.last!))")
        }

        // 4. Raw crypto cost on its own, for context.
        let s = Scratch("crypto"); defer { s.cleanup() }
        let v = try s.vault(codec: ReplayVault.AudioCodec(transform: .none, algorithm: .store))
        let write = try best(3) { try v.writeAudio(audio, to: "p.prv") }
        let read = try best(3) { _ = try v.readAudio("p.prv") }
        print("\nNo compression (AES-GCM + I/O only): write \(String(format: "%.0f", mb / write)) MiB/s, read \(String(format: "%.0f", mb / read)) MiB/s")
    }

    // MARK: - Helpers

    static func load(_ file: String?) throws -> ([[Float]], String) {
        guard let file else {
            return (Signals.stems(seconds: 60), "synthetic 4-stem signal (60 s)")
        }
        let url = URL(fileURLWithPath: file)
        let f = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let count = AVAudioFrameCount(min(f.length, Int64(f.processingFormat.sampleRate * 120)))
        let buffer = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: count)!
        try f.read(into: buffer, frameCount: count)
        let channels = (0 ..< Int(buffer.format.channelCount)).map {
            Array(UnsafeBufferPointer(start: buffer.floatChannelData![$0], count: Int(buffer.frameLength)))
        }
        // Treats the file as one stereo stem repeated four times, so the layout matches separator output.
        let stems = (0 ..< 4).flatMap { _ in channels.count == 1 ? [channels[0], channels[0]] : Array(channels.prefix(2)) }
        return (stems, "\(url.lastPathComponent) at \(Int(f.processingFormat.sampleRate)) Hz, first 2 channels ×4")
    }

    /// One-thread in-memory encode/decode throughput (MiB/s), bypassing files.
    static func singleCore(audio: [[Float]], frames: Int, codec: ReplayVault.AudioCodec) throws -> (Double, Double) {
        // A vault with one huge block and one channel pair keeps the work on a single thread.
        let s = Scratch("single"); defer { s.cleanup() }
        let clipped = slice(audio, 0 ..< frames)
        let v = try s.vault(codec: codec, blockFrames: frames)
        let mb = Double(clipped.count * frames * 4) / 1_048_576
        let enc = try best(3) { try v.writeAudio(clipped, to: "x.prv") }
        let dec = try best(3) { _ = try v.readAudio("x.prv") }
        return (mb / enc, mb / dec)
    }

    static func best(_ n: Int, _ body: () throws -> Void) throws -> Double {
        var result = Double.infinity
        for _ in 0 ..< n {
            let t0 = now()
            try body()
            result = min(result, now() - t0)
        }
        return result
    }

    static func fileSize(_ url: URL) throws -> Int {
        try FileManager.default.attributesOfItem(atPath: url.path)[.size] as! Int
    }

    static func pct(_ sorted: [Double], _ p: Double) -> Double {
        sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * p))]
    }

    static func ms(_ value: Double) -> String { String(format: "%.2fms", value) }
    static func pad(_ s: String, _ n: Int) -> String { s.padding(toLength: max(n, s.count + 1), withPad: " ", startingAt: 0) }
}
