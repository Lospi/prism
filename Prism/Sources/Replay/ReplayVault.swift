import Compression
import CryptoKit
import Foundation
import Security

/// Encrypted, local-only file store for Instant Replay.
///
/// Every file is sealed with AES-GCM under a per-file key derived from one device-local master
/// key, so data cannot be read or silently altered without that key. Files are written
/// atomically (temp file, fsync, rename), so a crash leaves either the old file or the new one.
/// The root directory is excluded from backups.
///
/// Audio is stored as lossless planar `Float` in fixed-size frame blocks. Each block is
/// compressed and sealed on its own, so `readAudio(_:frames:)` decodes only the blocks it needs.
///
/// The vault does no cataloguing, eviction or lifecycle work: it maps relative paths to sealed
/// files. The authenticated relative path prevents a different valid block or
/// recording from being substituted after a successful match.
///
/// The class keeps no mutable state, so one instance can be shared across threads.
nonisolated final class ReplayVault: Sendable {
    let root: URL
    /// Where the master key came from. Shown in diagnostics; changes nothing here.
    let keyProtection: KeyProtection

    private let masterKey: SymmetricKey
    private let audioCodec: ReplayVault.AudioCodec
    private let audioBlockFrames: Int
    private let dataBlockBytes: Int

    nonisolated enum KeyProtection: Sendable, Equatable {
        /// Data protection keychain, `AfterFirstUnlockThisDeviceOnly`, not synchronizable.
        case thisDeviceOnly
        #if PRISM_LOCAL_ENCLAVE
        case secureEnclave
        #endif
        /// A key supplied by the caller, for tests and benchmarks.
        case provided
    }

    /// Opens the vault at `root` with the device's Keychain key, creating both if needed.
    convenience init(root: URL) throws {
        let (key, protection) = try VaultKeychain.loadOrCreateKey()
        try self.init(root: root, key: key, protection: protection)
    }

    /// Opens the vault with an explicit key. Tests and benchmarks use this so they never touch
    /// the user's Keychain. `audioCodec` and `audioBlockFrames` apply only to new writes. Reads
    /// use whatever settings the file header records.
    init(
        root: URL,
        key: SymmetricKey,
        protection: KeyProtection = .provided,
        audioCodec: ReplayVault.AudioCodec = .default,
        audioBlockFrames: Int = 16_384,
        dataBlockBytes: Int = 1 << 20
    ) throws {
        guard key.bitCount == 256 else { throw ReplayVaultError.invalidKey }
        precondition(audioBlockFrames > 0 && dataBlockBytes > 0)
        self.root = root.standardizedFileURL
        self.masterKey = key
        self.keyProtection = protection
        self.audioCodec = audioCodec
        self.audioBlockFrames = audioBlockFrames
        self.dataBlockBytes = dataBlockBytes
        try Self.prepareDirectory(self.root)
    }

    /// Separate key domain for resumable local imports, including temporary sessions.
    func localResumeKey() -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: masterKey, salt: Data("Prism.LocalResume.v1".utf8),
                               info: Data("segment vault".utf8), outputByteCount: 32)
    }

    private func pathKey(_ path: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: masterKey, info: Data(path.utf8), outputByteCount: 32)
    }

    // MARK: - Public API

    func write(_ data: Data, to path: String) throws {
        let url = try fileURL(for: path)
        let blockSize = dataBlockBytes
        let count = data.count
        let blockCount = (count + blockSize - 1) / blockSize
        let header = Header(
            kind: .data, transform: .none, algorithm: .lzfse, fileID: Self.randomFileID(),
            channelCount: 0, blockSize: UInt32(blockSize), length: UInt64(count))
        let key = header.fileKey(master: pathKey(path))
        let headerBytes = header.encoded
        let blocks = try data.withUnsafeBytes { raw -> [Data] in
            let base = raw.baseAddress
            return try Self.parallelMap(blockCount) { i in
                let start = i * blockSize
                let length = min(blockSize, count - start)
                let plain = Self.pack(
                    UnsafeRawBufferPointer(start: base.map { $0 + start }, count: length),
                    algorithm: .lzfse)
                return try Self.seal(plain, key: key, nonce: .block(i), header: headerBytes)
            }
        }
        try writeContainer(header: header, key: key, blocks: blocks, to: url)
    }

    func read(_ path: String) throws -> Data {
        let file = try OpenFile(url: try fileURL(for: path), master: pathKey(path), expect: .data)
        let total = Int(file.header.length)
        let blockSize = Int(file.header.blockSize)
        var out = Data(count: total)
        try out.withUnsafeMutableBytes { dst in
            nonisolated(unsafe) let target = dst.baseAddress
            try Self.parallelFor(file.blockCount) { i in
                let plain = try file.openBlock(i)
                let start = i * blockSize
                let length = min(blockSize, total - start)
                try Self.unpack(plain, algorithm: file.header.algorithm, into: target! + start, count: length)
            }
        }
        return out
    }

    /// Writes planar audio, one array per channel. All channels must have the same length.
    func writeAudio(_ channels: [[Float]], to path: String) throws {
        let url = try fileURL(for: path)
        let frames = channels.first?.count ?? 0
        guard channels.allSatisfy({ $0.count == frames }) else { throw ReplayVaultError.unequalChannelLengths }
        guard channels.count <= Header.maxChannels else { throw ReplayVaultError.tooManyChannels }
        let blockFrames = audioBlockFrames
        let blockCount = channels.isEmpty ? 0 : (frames + blockFrames - 1) / blockFrames
        let header = Header(
            kind: .audio, transform: audioCodec.transform, algorithm: audioCodec.algorithm,
            fileID: Self.randomFileID(), channelCount: UInt32(channels.count),
            blockSize: UInt32(blockFrames), length: UInt64(frames))
        let key = header.fileKey(master: pathKey(path))
        let headerBytes = header.encoded
        let codec = audioCodec
        let blocks = try Self.parallelMap(blockCount) { i in
            let start = i * blockFrames
            let length = min(blockFrames, frames - start)
            let plain = FloatCodec.encodeBlock(channels, start: start, frames: length, codec: codec)
            return try Self.seal(plain, key: key, nonce: .block(i), header: headerBytes)
        }
        try writeContainer(header: header, key: key, blocks: blocks, to: url)
    }

    func readAudio(_ path: String) throws -> [[Float]] {
        let file = try OpenFile(url: try fileURL(for: path), master: pathKey(path), expect: .audio)
        return try decodeAudio(file, frames: 0 ..< Int(file.header.length))
    }

    /// Reads only `frames` (clamped to the file), decoding just the blocks that overlap them.
    func readAudio(_ path: String, frames: Range<Int>) throws -> [[Float]] {
        let file = try OpenFile(url: try fileURL(for: path), master: pathKey(path), expect: .audio)
        let total = Int(file.header.length)
        let lower = min(max(frames.lowerBound, 0), total)
        let upper = min(max(frames.upperBound, lower), total)
        return try decodeAudio(file, frames: lower ..< upper)
    }

    /// Channel and frame counts from the authenticated header and index, without decoding audio.
    func audioInfo(_ path: String) throws -> (channels: Int, frames: Int) {
        let file = try OpenFile(url: try fileURL(for: path), master: pathKey(path), expect: .audio)
        return (Int(file.header.channelCount), Int(file.header.length))
    }

    // MARK: - Audio decoding

    private func decodeAudio(_ file: OpenFile, frames range: Range<Int>) throws -> [[Float]] {
        let channelCount = Int(file.header.channelCount)
        let blockFrames = Int(file.header.blockSize)
        let total = Int(file.header.length)
        let outFrames = range.count
        guard outFrames > 0, channelCount > 0 else {
            return [[Float]](repeating: [], count: channelCount)
        }

        // Decode into one planar scratch buffer so blocks can run in parallel. Each block writes
        // its own frame range, so threads never share memory.
        let planar = UnsafeMutablePointer<Float>.allocate(capacity: channelCount * outFrames)
        defer { planar.deallocate() }
        nonisolated(unsafe) let pointers = (0 ..< channelCount).map { planar + $0 * outFrames }
        let firstBlock = range.lowerBound / blockFrames
        let lastBlock = (range.upperBound - 1) / blockFrames
        try Self.parallelFor(lastBlock - firstBlock + 1) { offset in
            let block = firstBlock + offset
            let blockStart = block * blockFrames
            let blockLength = min(blockFrames, total - blockStart)
            let plain = try file.openBlock(block)
            let copyStart = max(range.lowerBound, blockStart)
            let copyEnd = min(range.upperBound, blockStart + blockLength)
            try FloatCodec.decodeBlock(
                plain, channels: channelCount, frames: blockLength,
                transform: file.header.transform, algorithm: file.header.algorithm,
                copy: (copyStart - blockStart) ..< (copyEnd - blockStart),
                into: pointers, at: copyStart - range.lowerBound)
        }
        return pointers.map { Array(UnsafeBufferPointer(start: $0, count: outFrames)) }
    }

    // MARK: - Container writing

    private func writeContainer(header: Header, key: SymmetricKey, blocks: [Data], to url: URL) throws {
        var lengths = Data(capacity: blocks.count * 4)
        for block in blocks {
            guard block.count <= Int(UInt32.max) else { throw ReplayVaultError.blockTooLarge }
            lengths.appendLE(UInt32(block.count))
        }
        let headerBytes = header.encoded
        let index = try Self.seal(lengths, key: key, nonce: .index, header: headerBytes)
        try AtomicFile.write(url: url, parts: [headerBytes, index] + blocks)
    }

    // MARK: - Paths and directories

    /// Resolves a relative path such as `"spotify/abc/stems.prv"` under the root and creates
    /// its parent directories. Rejects absolute paths, `.`/`..`, empty components and names
    /// beginning with `.` (that namespace holds temporary files).
    private func fileURL(for path: String) throws -> URL {
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !path.isEmpty,
              components.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") && !$0.contains("\0") })
        else { throw ReplayVaultError.invalidPath(path) }
        var url = root
        for component in components.dropLast() {
            url.appendPathComponent(String(component), isDirectory: true)
        }
        try Self.prepareDirectory(url)
        return url.appendingPathComponent(String(components.last!), isDirectory: false)
    }

    private static func prepareDirectory(_ url: URL) throws {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
            return
        }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        // Time Machine skips everything under an excluded directory. Marking each directory the
        // vault creates also covers subtrees that a caller moves elsewhere.
        var excluded = URLResourceValues()
        excluded.isExcludedFromBackup = true
        var mutable = url
        try mutable.setResourceValues(excluded)
    }

    private static func randomFileID() -> Data {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    }

    // MARK: - Sealing

    fileprivate nonisolated enum NonceDomain {
        case index
        case block(Int)

        /// 4-byte domain followed by an 8-byte counter. The key is unique to each file and each
        /// (domain, counter) pair is used once per file, so a nonce never repeats under a key.
        var nonce: AES.GCM.Nonce {
            var bytes = Data(capacity: 12)
            switch self {
            case .index:
                bytes.appendLE(UInt32(0)); bytes.appendLE(UInt64(0))
            case .block(let i):
                bytes.appendLE(UInt32(1)); bytes.appendLE(UInt64(i))
            }
            return try! AES.GCM.Nonce(data: bytes)
        }
    }

    fileprivate static let tagSize = 16

    /// Returns ciphertext followed by the tag. The nonce is implicit and the header is the
    /// associated data, so changing any header byte breaks every block's authentication.
    fileprivate static func seal(_ plain: Data, key: SymmetricKey, nonce: NonceDomain, header: Data) throws -> Data {
        let box = try AES.GCM.seal(plain, using: key, nonce: nonce.nonce, authenticating: header)
        var out = box.ciphertext
        out.append(box.tag)
        return out
    }

    fileprivate static func open(_ sealed: Data, key: SymmetricKey, nonce: NonceDomain, header: Data) throws -> Data {
        guard sealed.count >= tagSize else { throw ReplayVaultError.corrupt("sealed segment too short") }
        do {
            let box = try AES.GCM.SealedBox(
                nonce: nonce.nonce, ciphertext: sealed.prefix(sealed.count - tagSize), tag: sealed.suffix(tagSize))
            return try AES.GCM.open(box, using: key, authenticating: header)
        } catch {
            throw ReplayVaultError.authenticationFailed
        }
    }

    // MARK: - Byte payloads

    /// Payload layout: one flag byte (0 = stored, 1 = compressed), then the bytes.
    fileprivate static func pack(_ raw: UnsafeRawBufferPointer, algorithm: ReplayVault.Algorithm) -> Data {
        if let compressed = Compressor.compress(raw, algorithm: algorithm) {
            var out = Data(capacity: compressed.count + 1)
            out.append(1)
            out.append(compressed)
            return out
        }
        var out = Data(capacity: raw.count + 1)
        out.append(0)
        if raw.count > 0 { out.append(raw.bindMemory(to: UInt8.self)) }
        return out
    }

    fileprivate static func unpack(_ payload: Data, algorithm: ReplayVault.Algorithm, into dst: UnsafeMutableRawPointer, count: Int) throws {
        guard let flag = payload.first else { throw ReplayVaultError.corrupt("empty block") }
        let body = payload.dropFirst()
        switch flag {
        case 0:
            guard body.count == count else { throw ReplayVaultError.corrupt("stored block size") }
            body.withUnsafeBytes { if count > 0 { dst.copyMemory(from: $0.baseAddress!, byteCount: count) } }
        case 1:
            try body.withUnsafeBytes { src in
                try Compressor.decompress(src, algorithm: algorithm, into: dst, count: count)
            }
        default:
            throw ReplayVaultError.corrupt("unknown block flag")
        }
    }

    // MARK: - Parallelism

    /// Runs `body` for each index on all cores. Rethrows the first error.
    fileprivate static func parallelFor(_ count: Int, _ body: (Int) throws -> Void) throws {
        if count <= 1 {
            for i in 0 ..< count { try body(i) }
            return
        }
        let failure = FirstError()
        withoutActuallyEscaping(body) { body in
            nonisolated(unsafe) let work = body
            DispatchQueue.concurrentPerform(iterations: count) { i in
                guard !failure.isSet else { return }
                do { try work(i) } catch { failure.set(error) }
            }
        }
        if let error = failure.value { throw error }
    }

    fileprivate static func parallelMap<T>(_ count: Int, _ body: (Int) throws -> T) throws -> [T] {
        let results = UnsafeMutableBufferPointer<T?>.allocate(capacity: count)
        results.initialize(repeating: nil)
        defer { results.deinitialize(); results.deallocate() }
        nonisolated(unsafe) let slots = results
        try parallelFor(count) { i in slots[i] = try body(i) }
        return results.map { $0! }
    }
}

// MARK: - Errors

nonisolated enum ReplayVaultError: Error, Equatable, Sendable {
    case invalidPath(String)
    case invalidKey
    case notFound(String)
    case unequalChannelLengths
    case tooManyChannels
    case blockTooLarge
    /// Wrong magic, an unknown version, or a call that expected the other file kind.
    case unsupportedFormat(String)
    /// Structure that does not add up, such as a wrong size or a bad block flag.
    case corrupt(String)
    /// The data failed AES-GCM authentication. It was altered, truncated within a block, or
    /// sealed with another key, for example after the Keychain item was lost.
    case authenticationFailed
    case keychain(OSStatus)
    case io(String)
}

// MARK: - Codec selection

nonisolated extension ReplayVault {
    nonisolated enum Transform: UInt8, Sendable, CaseIterable {
        /// Bytes as they are.
        case none = 0
        /// Byte planes: every sample's byte 0, then byte 1, and so on.
        case shuffle = 1
        /// Map float bits to monotonic integers, take first differences, zigzag, byte-plane.
        case delta1 = 2
        /// The same with second-order prediction (2·x[n-1] − x[n-2]).
        case delta2 = 3
    }

    nonisolated enum Algorithm: UInt8, Sendable, CaseIterable {
        case store = 0
        case lz4 = 1
        case lzfse = 2
        case zlib = 3
        case lzma = 4
        case lzbitmap = 5

        var compression: compression_algorithm? {
            switch self {
            case .store: nil
            case .lz4: COMPRESSION_LZ4
            case .lzfse: COMPRESSION_LZFSE
            case .zlib: COMPRESSION_ZLIB
            case .lzma: COMPRESSION_LZMA
            case .lzbitmap: COMPRESSION_LZBITMAP
            }
        }
    }

    nonisolated struct AudioCodec: Sendable, Equatable, CustomStringConvertible {
        var transform: ReplayVault.Transform
        var algorithm: ReplayVault.Algorithm

        /// Provisional choice from the phase 2 benchmark (`Tests/ReplayVault/run.sh --bench`) on a
        /// synthetic 4-stem signal. It gets close to LZFSE/zlib ratios (about 0.63 of raw) and
        /// decodes at about 1.4 GiB/s on one core. Rerun the benchmark on real separated stems
        /// before freezing the format. Every file records its codec, so changing this keeps old
        /// files readable.
        static let `default` = AudioCodec(transform: .shuffle, algorithm: .lzbitmap)

        var description: String { "\(transform)+\(algorithm)" }
    }
}

// MARK: - File header

/// Fixed 64-byte little-endian header, stored as plaintext and authenticated as associated data:
///
///     0  magic "PRVAULT1"      8   version u16, kind u8, transform u8, algorithm u8, 3 zero
///     16 file ID (32 bytes, HKDF salt for the file key)
///     48 channel count u32     52  block size u32 (frames for audio, bytes for data)
///     56 length u64 (frames or bytes)
///
/// Next comes the sealed index, one u32 sealed-block length per block plus a tag, and then the
/// sealed blocks back to back.
nonisolated private struct Header {
    nonisolated enum Kind: UInt8 { case data = 0, audio = 1 }

    static let size = 64
    static let magic = Data("PRVAULT1".utf8)
    static let version: UInt16 = 1
    static let maxChannels = 1024

    var kind: Kind
    var transform: ReplayVault.Transform
    var algorithm: ReplayVault.Algorithm
    var fileID: Data
    var channelCount: UInt32
    var blockSize: UInt32
    var length: UInt64

    var blockCount: Int {
        if kind == .audio, channelCount == 0 { return 0 }
        return Int((length + UInt64(blockSize) - 1) / UInt64(blockSize))
    }

    var encoded: Data {
        var d = Data(capacity: Self.size)
        d.append(Self.magic)
        d.appendLE(Self.version)
        d.append(kind.rawValue)
        d.append(transform.rawValue)
        d.append(algorithm.rawValue)
        d.append(contentsOf: [0, 0, 0])
        d.append(fileID)
        d.appendLE(channelCount)
        d.appendLE(blockSize)
        d.appendLE(length)
        return d
    }

    init(kind: Kind, transform: ReplayVault.Transform, algorithm: ReplayVault.Algorithm, fileID: Data,
         channelCount: UInt32, blockSize: UInt32, length: UInt64) {
        self.kind = kind; self.transform = transform; self.algorithm = algorithm; self.fileID = fileID
        self.channelCount = channelCount; self.blockSize = blockSize; self.length = length
    }

    init(decoding d: Data) throws {
        guard d.count == Self.size, d.prefix(8) == Self.magic else {
            throw ReplayVaultError.unsupportedFormat("not a vault file")
        }
        guard d.readLE(UInt16.self, at: 8) == Self.version else {
            throw ReplayVaultError.unsupportedFormat("unknown version")
        }
        guard let kind = Kind(rawValue: d[d.startIndex + 10]),
              let transform = ReplayVault.Transform(rawValue: d[d.startIndex + 11]),
              let algorithm = ReplayVault.Algorithm(rawValue: d[d.startIndex + 12])
        else { throw ReplayVaultError.unsupportedFormat("unknown codec") }
        self.kind = kind
        self.transform = transform
        self.algorithm = algorithm
        fileID = Data(d[(d.startIndex + 16) ..< (d.startIndex + 48)])
        channelCount = d.readLE(UInt32.self, at: 48)
        blockSize = d.readLE(UInt32.self, at: 52)
        length = d.readLE(UInt64.self, at: 56)
        guard blockSize > 0, channelCount <= Self.maxChannels,
              length <= UInt64(Int.max / 8)
        else { throw ReplayVaultError.corrupt("header fields out of range") }
    }

    func fileKey(master: SymmetricKey) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: master, salt: fileID,
            info: Data("Prism.ReplayVault.v1.file".utf8), outputByteCount: 32)
    }
}

// MARK: - Reading

/// An opened vault file whose header and index have been authenticated. Blocks are read with
/// `pread`, so callers can read different blocks from several threads at once.
nonisolated private final class OpenFile: @unchecked Sendable {
    let header: Header
    let headerBytes: Data
    let key: SymmetricKey
    let blockCount: Int
    private let fd: Int32
    private let offsets: [Int]
    private let lengths: [Int]

    init(url: URL, master: SymmetricKey, expect kind: Header.Kind) throws {
        let fd = Darwin.open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { throw ReplayVaultError.notFound(url.lastPathComponent) }
            throw ReplayVaultError.io("open \(url.lastPathComponent): \(String(cString: strerror(errno)))")
        }
        self.fd = fd
        var ok = false
        defer { if !ok { Darwin.close(fd) } }

        var info = stat()
        guard fstat(fd, &info) == 0 else { throw ReplayVaultError.io("stat") }
        let fileSize = Int(info.st_size)

        headerBytes = try Self.pread(fd, offset: 0, count: Header.size, fileSize: fileSize)
        header = try Header(decoding: headerBytes)
        guard header.kind == kind else {
            throw ReplayVaultError.unsupportedFormat(kind == .audio ? "file holds data, not audio" : "file holds audio, not data")
        }
        key = header.fileKey(master: master)
        blockCount = header.blockCount

        let indexSize = blockCount * 4 + ReplayVault.tagSize
        let sealedIndex = try Self.pread(fd, offset: Header.size, count: indexSize, fileSize: fileSize)
        let index = try ReplayVault.open(sealedIndex, key: key, nonce: .index, header: headerBytes)
        var offsets = [Int](), lengths = [Int]()
        offsets.reserveCapacity(blockCount); lengths.reserveCapacity(blockCount)
        var cursor = Header.size + indexSize
        for i in 0 ..< blockCount {
            let length = Int(index.readLE(UInt32.self, at: i * 4))
            guard length >= ReplayVault.tagSize else { throw ReplayVaultError.corrupt("block length") }
            offsets.append(cursor); lengths.append(length)
            cursor += length
        }
        // The index is authenticated, so its sizes can be trusted: any other file size means
        // the file was truncated or extended.
        guard cursor == fileSize else { throw ReplayVaultError.corrupt("file size does not match index") }
        self.offsets = offsets
        self.lengths = lengths
        ok = true
    }

    deinit { Darwin.close(fd) }

    func openBlock(_ i: Int) throws -> Data {
        let sealed = try Self.pread(fd, offset: offsets[i], count: lengths[i], fileSize: Int.max)
        return try ReplayVault.open(sealed, key: key, nonce: .block(i), header: headerBytes)
    }

    private static func pread(_ fd: Int32, offset: Int, count: Int, fileSize: Int) throws -> Data {
        guard offset + count <= fileSize else { throw ReplayVaultError.corrupt("truncated") }
        var data = Data(count: count)
        let got = data.withUnsafeMutableBytes { buffer -> Int in
            var done = 0
            while done < count {
                let n = Darwin.pread(fd, buffer.baseAddress! + done, count - done, off_t(offset + done))
                if n < 0, errno == EINTR { continue }
                if n <= 0 { break }
                done += n
            }
            return done
        }
        guard got == count else { throw ReplayVaultError.corrupt("truncated") }
        return data
    }
}

// MARK: - Atomic writes

nonisolated private enum AtomicFile {
    /// Writes to a hidden temp file in the destination directory, fsyncs it, then renames it
    /// over the destination. Readers see the old file or the complete new one, never a partial
    /// file. A crash can leave a `.rv-tmp-*` file behind for the caller's cleanup to remove.
    ///
    /// This uses `fsync`, not `F_FULLFSYNC`. After power loss the drive cache can still lose a
    /// just-renamed file, but authentication will reject what is left rather than return it.
    static func write(url: URL, parts: [Data]) throws {
        let directory = url.deletingLastPathComponent()
        let temp = directory.appendingPathComponent(".rv-tmp-\(UUID().uuidString)")
        let fd = Darwin.open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ReplayVaultError.io("create temp: \(String(cString: strerror(errno)))") }
        var renamed = false
        defer {
            if !renamed { unlink(temp.path) }
        }
        do {
            defer { Darwin.close(fd) }
            for part in parts {
                try part.withUnsafeBytes { buffer in
                    var done = 0
                    while done < buffer.count {
                        let n = Darwin.write(fd, buffer.baseAddress! + done, buffer.count - done)
                        if n < 0, errno == EINTR { continue }
                        guard n > 0 else { throw ReplayVaultError.io("write: \(String(cString: strerror(errno)))") }
                        done += n
                    }
                }
            }
            guard fsync(fd) == 0 else { throw ReplayVaultError.io("fsync: \(String(cString: strerror(errno)))") }
        }
        guard rename(temp.path, url.path) == 0 else {
            throw ReplayVaultError.io("rename: \(String(cString: strerror(errno)))")
        }
        renamed = true
    }
}

// MARK: - Float codec

/// Lossless planar float block codec. Each transform works on raw bit patterns and is exactly
/// reversible, including -0, NaN payloads, infinities and subnormals.
nonisolated private enum FloatCodec {
    /// Encodes `frames` frames starting at `start`, as planar data (channel 0, then channel 1,
    /// ...) transformed and packed.
    static func encodeBlock(_ channels: [[Float]], start: Int, frames: Int, codec: ReplayVault.AudioCodec) -> Data {
        let samples = channels.count * frames
        let words = UnsafeMutableBufferPointer<UInt32>.allocate(capacity: samples)
        defer { words.deallocate() }
        for (c, channel) in channels.enumerated() {
            channel.withUnsafeBufferPointer { src in
                let out = words.baseAddress! + c * frames
                let input = UnsafeRawPointer(src.baseAddress! + start).assumingMemoryBound(to: UInt32.self)
                forward(codec.transform, input, out, frames)
            }
        }
        let bytes = UnsafeMutableRawBufferPointer.allocate(byteCount: samples * 4, alignment: 16)
        defer { bytes.deallocate() }
        if codec.transform == .none {
            bytes.copyMemory(from: UnsafeRawBufferPointer(words))
        } else {
            shuffle(UnsafeBufferPointer(words), into: bytes)
        }
        return ReplayVault.pack(UnsafeRawBufferPointer(bytes), algorithm: codec.algorithm)
    }

    static func decodeBlock(
        _ payload: Data, channels: Int, frames: Int, transform: ReplayVault.Transform, algorithm: ReplayVault.Algorithm,
        copy range: Range<Int>, into outputs: [UnsafeMutablePointer<Float>], at outOffset: Int
    ) throws {
        let samples = channels * frames
        let bytes = UnsafeMutableRawBufferPointer.allocate(byteCount: samples * 4, alignment: 16)
        defer { bytes.deallocate() }
        try ReplayVault.unpack(payload, algorithm: algorithm, into: bytes.baseAddress!, count: samples * 4)
        let words = UnsafeMutableBufferPointer<UInt32>.allocate(capacity: samples)
        defer { words.deallocate() }
        if transform == .none {
            UnsafeMutableRawBufferPointer(words).copyMemory(from: UnsafeRawBufferPointer(bytes))
        } else {
            unshuffle(UnsafeRawBufferPointer(bytes), into: words)
        }
        let scratch = UnsafeMutablePointer<UInt32>.allocate(capacity: frames)
        defer { scratch.deallocate() }
        for c in 0 ..< channels {
            let src = words.baseAddress! + c * frames
            let dst = UnsafeMutableRawPointer(outputs[c] + outOffset).assumingMemoryBound(to: UInt32.self)
            if range == 0 ..< frames {
                inverse(transform, src, dst, frames)
            } else {
                // Prediction runs from the block start, so decode the block, then copy the part asked for.
                inverse(transform, src, scratch, frames)
                dst.update(from: scratch + range.lowerBound, count: range.count)
            }
        }
    }

    // Float bits mapped to unsigned integers in numeric order: positives get the top bit set
    // and negatives are inverted. Nearby sample values then have nearby integers.
    @inline(__always) static func order(_ b: UInt32) -> UInt32 { b & 0x8000_0000 != 0 ? ~b : b | 0x8000_0000 }
    @inline(__always) static func unorder(_ o: UInt32) -> UInt32 { o & 0x8000_0000 != 0 ? o & 0x7FFF_FFFF : ~o }
    @inline(__always) static func zigzag(_ d: UInt32) -> UInt32 { (d << 1) ^ UInt32(bitPattern: Int32(bitPattern: d) >> 31) }
    @inline(__always) static func unzigzag(_ z: UInt32) -> UInt32 { (z >> 1) ^ (0 &- (z & 1)) }

    static func forward(_ t: ReplayVault.Transform, _ src: UnsafePointer<UInt32>, _ dst: UnsafeMutablePointer<UInt32>, _ n: Int) {
        switch t {
        case .none, .shuffle:
            dst.update(from: src, count: n)
        case .delta1:
            var prev: UInt32 = 0
            for i in 0 ..< n {
                let o = order(src[i])
                dst[i] = zigzag(o &- prev)
                prev = o
            }
        case .delta2:
            var p1: UInt32 = 0, p2: UInt32 = 0
            for i in 0 ..< n {
                let o = order(src[i])
                dst[i] = zigzag(o &- (p1 &* 2 &- p2))
                p2 = p1; p1 = o
            }
        }
    }

    static func inverse(_ t: ReplayVault.Transform, _ src: UnsafePointer<UInt32>, _ dst: UnsafeMutablePointer<UInt32>, _ n: Int) {
        switch t {
        case .none, .shuffle:
            dst.update(from: src, count: n)
        case .delta1:
            var prev: UInt32 = 0
            for i in 0 ..< n {
                let o = unzigzag(src[i]) &+ prev
                dst[i] = unorder(o)
                prev = o
            }
        case .delta2:
            var p1: UInt32 = 0, p2: UInt32 = 0
            for i in 0 ..< n {
                let o = unzigzag(src[i]) &+ (p1 &* 2 &- p2)
                dst[i] = unorder(o)
                p2 = p1; p1 = o
            }
        }
    }

    static func shuffle(_ words: UnsafeBufferPointer<UInt32>, into bytes: UnsafeMutableRawBufferPointer) {
        let n = words.count
        let out = bytes.bindMemory(to: UInt8.self)
        for i in 0 ..< n {
            let w = words[i]
            out[i] = UInt8(truncatingIfNeeded: w)
            out[n + i] = UInt8(truncatingIfNeeded: w >> 8)
            out[2 * n + i] = UInt8(truncatingIfNeeded: w >> 16)
            out[3 * n + i] = UInt8(truncatingIfNeeded: w >> 24)
        }
    }

    static func unshuffle(_ bytes: UnsafeRawBufferPointer, into words: UnsafeMutableBufferPointer<UInt32>) {
        let n = words.count
        let b = bytes.bindMemory(to: UInt8.self)
        for i in 0 ..< n {
            words[i] = UInt32(b[i]) | UInt32(b[n + i]) << 8 | UInt32(b[2 * n + i]) << 16 | UInt32(b[3 * n + i]) << 24
        }
    }
}

// MARK: - Compression

nonisolated private enum Compressor {
    /// Returns nil when compression would not save space, so the caller stores the bytes as-is.
    static func compress(_ raw: UnsafeRawBufferPointer, algorithm: ReplayVault.Algorithm) -> Data? {
        guard let alg = algorithm.compression, raw.count > 64 else { return nil }
        let capacity = raw.count - 1
        var out = Data(count: capacity)
        let written = out.withUnsafeMutableBytes { dst in
            compression_encode_buffer(
                dst.bindMemory(to: UInt8.self).baseAddress!, capacity,
                raw.bindMemory(to: UInt8.self).baseAddress!, raw.count, nil, alg)
        }
        guard written > 0 else { return nil }
        out.count = written
        return out
    }

    static func decompress(_ src: UnsafeRawBufferPointer, algorithm: ReplayVault.Algorithm, into dst: UnsafeMutableRawPointer, count: Int) throws {
        guard let alg = algorithm.compression, src.count > 0, count > 0 else {
            throw ReplayVaultError.corrupt("compressed block with no algorithm")
        }
        // Decode into one spare byte: a full buffer would hide a block that expands past `count`.
        let scratch = UnsafeMutablePointer<UInt8>.allocate(capacity: count + 1)
        defer { scratch.deallocate() }
        let got = compression_decode_buffer(
            scratch, count + 1, src.bindMemory(to: UInt8.self).baseAddress!, src.count, nil, alg)
        guard got == count else { throw ReplayVaultError.corrupt("decompressed size") }
        dst.copyMemory(from: scratch, byteCount: count)
    }
}

// MARK: - Keychain

nonisolated private enum VaultKeychain {
    static let service = "com.mattfalconer.Prism.ReplayVault"
    static let account = "master-key-v1"

    static func loadOrCreateKey() throws -> (SymmetricKey, ReplayVault.KeyProtection) {
        // Fail closed if signing or Keychain permissions prevent device-only protection.
        (try loadOrCreate(), .thisDeviceOnly)
    }

    private static func baseQuery() -> [CFString: Any] {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecAttrSynchronizable: kCFBooleanFalse!,
        ]
        query[kSecUseDataProtectionKeychain] = kCFBooleanTrue!
        return query
    }

    private static func loadOrCreate() throws -> SymmetricKey {
        if let existing = try load() { return existing }
        let key = SymmetricKey(size: .bits256)
        var add = baseQuery()
        add[kSecValueData] = key.withUnsafeBytes { Data($0) }
        add[kSecAttrLabel] = "Prism Instant Replay cache key"
        add[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(add as CFDictionary, nil)
        switch status {
        case errSecSuccess:
            return key
        case errSecDuplicateItem:
            // Another thread or process created it first. Use theirs.
            guard let raced = try load() else { throw ReplayVaultError.keychain(status) }
            return raced
        default:
            throw ReplayVaultError.keychain(status)
        }
    }

    private static func load() throws -> SymmetricKey? {
        var query = baseQuery()
        query[kSecReturnData] = kCFBooleanTrue!
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data, data.count == 32 else { throw ReplayVaultError.keychain(errSecDecode) }
            return SymmetricKey(data: data)
        case errSecItemNotFound:
            return nil
        default:
            throw ReplayVaultError.keychain(status)
        }
    }
}

// MARK: - Helpers

nonisolated private final class FirstError: @unchecked Sendable {
    private let lock = NSLock()
    private var error: (any Error)?

    var isSet: Bool { lock.withLock { error != nil } }
    var value: (any Error)? { lock.withLock { error } }
    func set(_ e: any Error) { lock.withLock { if error == nil { error = e } } }
}

nonisolated private extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }

    func readLE<T: FixedWidthInteger>(_: T.Type, at offset: Int) -> T {
        var value: T = 0
        Swift.withUnsafeMutableBytes(of: &value) { dst in
            copyBytes(to: dst.bindMemory(to: UInt8.self), from: (startIndex + offset) ..< (startIndex + offset + MemoryLayout<T>.size))
        }
        return T(littleEndian: value)
    }
}
