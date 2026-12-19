import CryptoKit
import Foundation

nonisolated enum Tests {
    nonisolated final class Results: @unchecked Sendable {
        let lock = NSLock()
        var passed = 0
        var failures: [String] = []
    }

    static func run() -> Bool {
        let results = Results()
        let cases: [(String, () throws -> Void)] = [
            ("data round trip", dataRoundTrip),
            ("paths", paths),
            ("audio round trip, every codec, bit-exact", audioRoundTripAllCodecs),
            ("audio block boundaries and shapes", audioShapes),
            ("ranged audio reads", rangedReads),
            ("kind mismatch and missing files", kindAndMissing),
            ("tampering is rejected", tampering),
            ("wrong key and lost key", wrongKey),
            ("blocks cannot move between or within files", blockSwaps),
            ("atomic overwrite and failed writes", atomicity),
            ("leftover temp files are ignored", abandonedTemp),
            ("reject substitution of whole authenticated files", directoryRename),
            ("backup exclusion", backupExclusion),
            ("concurrent readers and writers", concurrency),
        ]
        for (name, body) in cases {
            do {
                try body()
                results.passed += 1
                print("  ✓ \(name)")
            } catch {
                results.failures.append(name)
                print("  ✗ \(name): \(error)")
            }
        }
        print("\n\(results.passed) passed, \(results.failures.count) failed")
        return results.failures.isEmpty
    }

    nonisolated struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    static func expect(_ condition: Bool, _ message: @autoclosure () -> String, line: Int = #line) throws {
        if !condition { throw Failure(description: "line \(line): \(message())") }
    }

    static func expectThrows(_ expected: ((ReplayVaultError) -> Bool)? = nil, line: Int = #line,
                             _ body: () throws -> Void) throws {
        do {
            try body()
        } catch let error as ReplayVaultError {
            if let expected, !expected(error) { throw Failure(description: "line \(line): unexpected \(error)") }
            return
        } catch {
            throw Failure(description: "line \(line): non-vault error \(error)")
        }
        throw Failure(description: "line \(line): expected an error")
    }

    // MARK: - Cases

    static func dataRoundTrip() throws {
        let s = Scratch(); defer { s.cleanup() }
        let v = try s.vault(dataBlockBytes: 1 << 20)
        var rng = SplitMix(7)
        let random = Data((0 ..< (3 << 20) + 12_345).map { _ in UInt8(truncatingIfNeeded: rng.next()) })
        let text = Data(String(repeating: "manifest entry\n", count: 200_000).utf8)
        for (name, payload) in [("empty", Data()), ("one", Data([42])), ("random", random), ("text", text)] {
            try v.write(payload, to: "data/\(name).bin")
            try expect(try v.read("data/\(name).bin") == payload, "\(name) differs")
        }
        let textSize = try FileManager.default.attributesOfItem(atPath: s.url.appendingPathComponent("data/text.bin").path)[.size] as! Int
        try expect(textSize < text.count / 10, "repetitive data should compress, got \(textSize)")
        // Overwrite with a different size.
        try v.write(Data([1, 2, 3]), to: "data/random.bin")
        try expect(try v.read("data/random.bin") == Data([1, 2, 3]), "overwrite")
    }

    static func paths() throws {
        let s = Scratch(); defer { s.cleanup() }
        let v = try s.vault()
        try v.write(Data([1]), to: "a/b/c/d/e.bin")
        try expect(FileManager.default.fileExists(atPath: s.url.appendingPathComponent("a/b/c/d/e.bin").path), "nested")
        for bad in ["", "/abs", "a//b", "a/", "../x", "a/../b", "./a", ".hidden", "a/.rv-tmp-x", "a/\0b"] {
            try expectThrows({ if case .invalidPath = $0 { true } else { false } }) { try v.write(Data([1]), to: bad) }
            try expectThrows({ if case .invalidPath = $0 { true } else { false } }) { _ = try v.read(bad) }
        }
        // Nothing escaped the root.
        try expect(!FileManager.default.fileExists(atPath: s.url.deletingLastPathComponent().appendingPathComponent("x").path), "escape")
        // Unicode and spaces are fine.
        try v.write(Data([9]), to: "spotify/Beyoncé – Halo (Live)/stems 1.prv")
        try expect(try v.read("spotify/Beyoncé – Halo (Live)/stems 1.prv") == Data([9]), "unicode path")
    }

    static func audioRoundTripAllCodecs() throws {
        let s = Scratch(); defer { s.cleanup() }
        let music = Signals.stems(seconds: 1.3)
        let awkward = Signals.awkward(frames: 20_000, channels: 3, seed: 3)
        let key = SymmetricKey(size: .bits256)
        for transform in ReplayVault.Transform.allCases {
            for algorithm in ReplayVault.Algorithm.allCases {
                let codec = ReplayVault.AudioCodec(transform: transform, algorithm: algorithm)
                let v = try s.vault(key: key, codec: codec, blockFrames: 4096)
                for (name, audio) in [("music", music), ("awkward", awkward)] {
                    let path = "codec/\(codec)/\(name).prv"
                    try v.writeAudio(audio, to: path)
                    try expect(bitsEqual(try v.readAudio(path), audio), "\(codec) \(name) not bit-exact")
                }
            }
        }
        // A vault with another default codec still reads a file written with any codec.
        let reader = try s.vault(key: key, codec: ReplayVault.AudioCodec(transform: .none, algorithm: .store))
        try expect(bitsEqual(try reader.readAudio("codec/delta2+zlib/music.prv"), music), "cross-codec read")
    }

    static func audioShapes() throws {
        let s = Scratch(); defer { s.cleanup() }
        let block = 1024
        let v = try s.vault(blockFrames: block)
        for frames in [0, 1, block - 1, block, block + 1, 3 * block, 3 * block + 7] {
            for channels in [1, 2, 8] {
                let audio = Signals.awkward(frames: frames, channels: channels, seed: UInt64(frames * 10 + channels))
                try v.writeAudio(audio, to: "shape/\(frames)x\(channels).prv")
                try expect(bitsEqual(try v.readAudio("shape/\(frames)x\(channels).prv"), audio), "\(frames)x\(channels)")
                let info = try v.audioInfo("shape/\(frames)x\(channels).prv")
                try expect(info.channels == channels && info.frames == frames, "info \(info)")
            }
        }
        try v.writeAudio([], to: "shape/none.prv")
        try expect(try v.readAudio("shape/none.prv").isEmpty, "zero channels")
        try expectThrows({ $0 == .unequalChannelLengths }) { try v.writeAudio([[1, 2], [1]], to: "shape/bad.prv") }
        try expectThrows({ $0 == .tooManyChannels }) { try v.writeAudio(Array(repeating: [], count: 1025), to: "shape/many.prv") }
    }

    static func rangedReads() throws {
        let s = Scratch(); defer { s.cleanup() }
        let block = 4096
        for codec in [ReplayVault.AudioCodec.default, ReplayVault.AudioCodec(transform: .delta2, algorithm: .lzfse), ReplayVault.AudioCodec(transform: .none, algorithm: .store)] {
            let v = try s.vault(codec: codec, blockFrames: block)
            let audio = Signals.stems(seconds: 1.0)
            let frames = audio[0].count
            try v.writeAudio(audio, to: "r.prv")
            var rng = SplitMix(11)
            var ranges: [Range<Int>] = [0 ..< 0, 0 ..< 1, block - 1 ..< block + 1, block ..< 2 * block, frames - 1 ..< frames, 0 ..< frames]
            for _ in 0 ..< 200 {
                let a = Int(rng.next() % UInt64(frames))
                let b = min(frames, a + Int(rng.next() % UInt64(3 * block)))
                ranges.append(a ..< b)
            }
            for r in ranges {
                try expect(bitsEqual(try v.readAudio("r.prv", frames: r), slice(audio, r)), "\(codec) range \(r)")
            }
            // Out-of-range requests clamp.
            try expect(bitsEqual(try v.readAudio("r.prv", frames: frames - 5 ..< frames + 100), slice(audio, frames - 5 ..< frames)), "clamp high")
            try expect(try v.readAudio("r.prv", frames: frames + 10 ..< frames + 20).allSatisfy(\.isEmpty), "past end")
            try expect(bitsEqual(try v.readAudio("r.prv", frames: -50 ..< 3), slice(audio, 0 ..< 3)), "clamp low")
        }
    }

    static func kindAndMissing() throws {
        let s = Scratch(); defer { s.cleanup() }
        let v = try s.vault()
        try v.write(Data([1, 2]), to: "d.bin")
        try v.writeAudio([[1, 2]], to: "a.prv")
        try expectThrows({ if case .unsupportedFormat = $0 { true } else { false } }) { _ = try v.readAudio("d.bin") }
        try expectThrows({ if case .unsupportedFormat = $0 { true } else { false } }) { _ = try v.read("a.prv") }
        try expectThrows({ if case .notFound = $0 { true } else { false } }) { _ = try v.read("missing.bin") }
        try expectThrows({ if case .notFound = $0 { true } else { false } }) { _ = try v.readAudio("nope/missing.prv") }
        // A plain file that isn't a vault file.
        try Data("hello world, not a vault file at all, long enough for a header....".utf8)
            .write(to: s.url.appendingPathComponent("plain.bin"))
        try expectThrows({ if case .unsupportedFormat = $0 { true } else { false } }) { _ = try v.read("plain.bin") }
    }

    /// Flips every byte position class (header, index, block body, tag) and checks that a read
    /// never returns data.
    static func tampering() throws {
        let s = Scratch(); defer { s.cleanup() }
        let v = try s.vault(blockFrames: 1024)
        let audio = Signals.stems(seconds: 0.2)
        try v.writeAudio(audio, to: "t.prv")
        let url = s.url.appendingPathComponent("t.prv")
        let original = try Data(contentsOf: url)

        var positions = Array(0 ..< 64)                          // whole header
        positions += Array(64 ..< 64 + 48)                       // index
        positions += stride(from: 200, to: original.count, by: max(1, original.count / 300)).map { $0 }
        positions.append(original.count - 1)                     // last tag byte
        for p in positions {
            var d = original
            d[p] ^= 0x01
            try d.write(to: url)
            try expectThrows { _ = try v.readAudio("t.prv") }
            // Ranged reads of the first block must not succeed either when the header or index changes.
            if p < 64 + 48 { try expectThrows { _ = try v.readAudio("t.prv", frames: 0 ..< 10) } }
        }
        // Truncation and extension.
        for cut in [0, 10, 63, 64, 100, original.count - 1] {
            try original.prefix(cut).write(to: url)
            try expectThrows { _ = try v.readAudio("t.prv") }
        }
        var longer = original; longer.append(0)
        try longer.write(to: url)
        try expectThrows({ if case .corrupt = $0 { true } else { false } }) { _ = try v.readAudio("t.prv") }
        // Restored file reads again.
        try original.write(to: url)
        try expect(bitsEqual(try v.readAudio("t.prv"), audio), "restore")
    }

    static func wrongKey() throws {
        let s = Scratch(); defer { s.cleanup() }
        let a = try s.vault()
        try a.write(Data("secret".utf8), to: "k.bin")
        try a.writeAudio([[0.5, -0.5]], to: "k.prv")
        // Simulates the Keychain item being lost and a new key generated.
        let b = try s.vault()
        try expectThrows({ $0 == .authenticationFailed }) { _ = try b.read("k.bin") }
        try expectThrows({ $0 == .authenticationFailed }) { _ = try b.readAudio("k.prv") }
        try expectThrows({ $0 == .invalidKey }) {
            _ = try ReplayVault(root: s.url, key: SymmetricKey(size: .bits128))
        }
        // Ciphertext does not contain the plaintext.
        let raw = try Data(contentsOf: s.url.appendingPathComponent("k.bin"))
        try expect(raw.range(of: Data("secret".utf8)) == nil, "plaintext visible")
    }

    static func blockSwaps() throws {
        let s = Scratch(); defer { s.cleanup() }
        let v = try s.vault(codec: ReplayVault.AudioCodec(transform: .none, algorithm: .store), blockFrames: 256)
        // Uncompressed equal-size blocks so swapped bytes line up exactly.
        let a = Signals.awkward(frames: 1024, channels: 1, seed: 1)
        let b = Signals.awkward(frames: 1024, channels: 1, seed: 2)
        try v.writeAudio(a, to: "a.prv")
        try v.writeAudio(b, to: "b.prv")
        let ua = s.url.appendingPathComponent("a.prv"), ub = s.url.appendingPathComponent("b.prv")
        let da = try Data(contentsOf: ua), db = try Data(contentsOf: ub)
        try expect(da.count == db.count, "sizes match")
        let indexEnd = 64 + 4 * 4 + 16
        let blockLength = (da.count - indexEnd) / 4

        // Block 1 of b pasted into a.
        var mixed = da
        mixed.replaceSubrange(indexEnd + blockLength ..< indexEnd + 2 * blockLength,
                              with: db[indexEnd + blockLength ..< indexEnd + 2 * blockLength])
        try mixed.write(to: ua)
        try expectThrows({ $0 == .authenticationFailed }) { _ = try v.readAudio("a.prv", frames: 256 ..< 512) }

        // Blocks 0 and 1 of a swapped.
        var reordered = da
        let b0 = da[indexEnd ..< indexEnd + blockLength], b1 = da[indexEnd + blockLength ..< indexEnd + 2 * blockLength]
        reordered.replaceSubrange(indexEnd ..< indexEnd + blockLength, with: b1)
        reordered.replaceSubrange(indexEnd + blockLength ..< indexEnd + 2 * blockLength, with: b0)
        try reordered.write(to: ua)
        try expectThrows({ $0 == .authenticationFailed }) { _ = try v.readAudio("a.prv", frames: 0 ..< 10) }

        // a's header and index grafted onto b's blocks.
        var grafted = db
        grafted.replaceSubrange(0 ..< indexEnd, with: da[0 ..< indexEnd])
        try grafted.write(to: ua)
        try expectThrows({ $0 == .authenticationFailed }) { _ = try v.readAudio("a.prv") }
    }

    static func atomicity() throws {
        let s = Scratch(); defer { s.cleanup() }
        let v = try s.vault()
        let first = Signals.stems(seconds: 0.5, seed: 1)
        let second = Signals.stems(seconds: 0.7, seed: 2)
        try v.writeAudio(first, to: "song/stems.prv")
        try v.writeAudio(second, to: "song/stems.prv")
        try expect(bitsEqual(try v.readAudio("song/stems.prv"), second), "overwrite")
        let dir = s.url.appendingPathComponent("song")
        try expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["stems.prv"], "only the final file remains")

        // A write that fails (read-only directory) leaves the old file intact and no temp behind.
        chmod(dir.path, 0o555)
        defer { chmod(dir.path, 0o755) }
        try expectThrows({ if case .io = $0 { true } else { false } }) { try v.writeAudio(first, to: "song/stems.prv") }
        try expect(bitsEqual(try v.readAudio("song/stems.prv"), second), "old file intact after failure")
        try expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["stems.prv"], "no temp after failure")
        // The final file is private to the user.
        chmod(dir.path, 0o755)
        let mode = try FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent("stems.prv").path)[.posixPermissions] as! Int
        try expect(mode & 0o077 == 0, "file mode \(String(mode, radix: 8))")
    }

    static func abandonedTemp() throws {
        let s = Scratch(); defer { s.cleanup() }
        let v = try s.vault()
        try v.write(Data([1, 2, 3]), to: "x/y.bin")
        // Simulates a crash between creating the temp file and renaming it.
        let temp = s.url.appendingPathComponent("x/.rv-tmp-\(UUID().uuidString)")
        try Data(repeating: 0xAB, count: 1000).write(to: temp)
        try expect(try v.read("x/y.bin") == Data([1, 2, 3]), "live file unaffected")
        try v.write(Data([4]), to: "x/y.bin")
        try expect(try v.read("x/y.bin") == Data([4]), "write after crash")
        try expect(FileManager.default.fileExists(atPath: temp.path), "the vault leaves cleanup to the caller")
    }

    static func directoryRename() throws {
        let s = Scratch(); defer { s.cleanup() }
        let v = try s.vault()
        let audio = Signals.stems(seconds: 0.3)
        try v.writeAudio(audio, to: "staging/abc/stems.prv")
        try v.write(Data("ref".utf8), to: "staging/abc/reference.bin")
        try FileManager.default.createDirectory(at: s.url.appendingPathComponent("entries"), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: s.url.appendingPathComponent("staging/abc"),
                                         to: s.url.appendingPathComponent("entries/abc"))
        try expectThrows { _ = try v.readAudio("entries/abc/stems.prv") }
        try expectThrows { _ = try v.read("entries/abc/reference.bin") }
    }

    static func backupExclusion() throws {
        let s = Scratch(); defer { s.cleanup() }
        let v = try s.vault()
        try v.write(Data([1]), to: "one/two/f.bin")
        for path in ["", "one", "one/two"] {
            let url = path.isEmpty ? s.url : s.url.appendingPathComponent(path)
            let values = try url.resourceValues(forKeys: [.isExcludedFromBackupKey])
            try expect(values.isExcludedFromBackup == true, "\(path.isEmpty ? "root" : path) not excluded")
        }
    }

    static func concurrency() throws {
        let s = Scratch(); defer { s.cleanup() }
        let v = try s.vault(blockFrames: 2048)
        let audio = Signals.stems(seconds: 0.5)
        try v.writeAudio(audio, to: "shared.prv")
        let failures = Results()
        DispatchQueue.concurrentPerform(iterations: 64) { i in
            do {
                if i % 4 == 0 {
                    // Rewrites the shared file with identical content while others read it.
                    try v.writeAudio(audio, to: "shared.prv")
                    try v.write(Data("\(i)".utf8), to: "own/\(i).bin")
                    guard try v.read("own/\(i).bin") == Data("\(i)".utf8) else { throw Failure(description: "own \(i)") }
                } else {
                    let start = (i * 997) % (audio[0].count - 3000)
                    guard bitsEqual(try v.readAudio("shared.prv", frames: start ..< start + 3000), slice(audio, start ..< start + 3000))
                    else { throw Failure(description: "read \(i)") }
                }
            } catch {
                failures.lock.withLock { failures.failures.append("\(i): \(error)") }
            }
        }
        try expect(failures.failures.isEmpty, failures.failures.joined(separator: ", "))
    }
}
