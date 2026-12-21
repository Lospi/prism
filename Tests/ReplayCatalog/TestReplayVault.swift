import CryptoKit
import Foundation
import Synchronization

/// Test double with the production `ReplayVault` signature. It binds each file to its relative path with an HMAC
/// instead of encrypting, which is enough to exercise path authentication, corruption and torn writes.
nonisolated final class ReplayVault: Sendable {
    private let root: URL
    private let key = SymmetricKey(data: Data(repeating: 7, count: 32))
    private let blockedWrites = Mutex(Set<String>())

    init(root: URL) throws {
        self.root = root
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func write(_ data: Data, to path: String) throws {
        guard !blockedWrites.withLock({ $0.contains(path) }) else { throw CocoaError(.fileWriteNoPermission) }
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (tag(data, path) + data).write(to: url, options: .atomic)
    }

    func blockWrites(to paths: Set<String>) {
        blockedWrites.withLock { $0 = paths }
    }

    func read(_ path: String) throws -> Data {
        let blob = try Data(contentsOf: root.appendingPathComponent(path))
        guard blob.count >= 32 else { throw CocoaError(.fileReadCorruptFile) }
        let data = blob.dropFirst(32)
        guard blob.prefix(32) == tag(Data(data), path) else { throw CocoaError(.fileReadCorruptFile) }
        return Data(data)
    }

    func writeAudio(_ channels: [[Float]], to path: String) throws {
        try write(JSONEncoder().encode(channels), to: path)
    }

    func readAudio(_ path: String) throws -> [[Float]] {
        try JSONDecoder().decode([[Float]].self, from: read(path))
    }

    private func tag(_ data: Data, _ path: String) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data(path.utf8) + [0] + data, using: key))
    }
}
