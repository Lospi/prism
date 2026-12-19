#if PRISM_REPLAY
import Foundation
import CryptoKit
import Security
import Synchronization

/// The optional enclave probe uses an isolated Keychain item and can exercise muted hardware output.
enum ReplayLocalBench {
    static func run(_ args: [String]) -> Int32 {
        guard let index = args.firstIndex(of: "--replay-local-test"), index + 1 < args.count else { return 2 }
        let url = URL(fileURLWithPath: args[index + 1])
        let model: SeparationModel = args.contains("--hq3") ? .instHQ3 : .roformer
        let done = DispatchSemaphore(value: 0)
        let ok = Atomic(false)
        Task.detached {
            defer { done.signal() }
            do {
                #if PRISM_LOCAL_ENCLAVE
                if let flag = args.firstIndex(of: "--enclave-probe") {
                    guard args.indices.contains(flag + 2), let id = UUID(uuidString: args[flag+1]) else { throw ReplayError.invalid }
                    let service = "dev.lospi.Prism.Probe." + id.uuidString
                    let root = FileManager.default.temporaryDirectory.appending(path: service)
                    let mode = args[flag+2]
                    if mode == "cleanup" {
                        let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword,
                            kSecAttrService: service, kSecAttrAccount: "local-enclave-v1", kSecUseDataProtectionKeychain: false]
                        let status = SecItemDelete(query as CFDictionary)
                        guard status == errSecSuccess || status == errSecItemNotFound else { throw ReplayVaultError.keychain(status) }
                        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
                    } else {
                        guard mode == "create" || mode == "reopen" else { throw ReplayError.invalid }
                        let vault = try ReplayEnclave(service: service).open(root: root)
                        let store = ReplayStore(root: root, vault: vault)
                        let prior = try store.queue.sync { try store.open().1.entries.first?.id }
                        guard (mode == "create") == (prior == nil) else { throw ReplayError.invalid }
                        let began = ContinuousClock.now
                        let entry = try ReplayLocal.prepare(url: url, model: model, store: store, limit: 2_000_000_000)
                        guard prior == nil || entry.id == prior else { throw ReplayError.invalid }
                        print(mode, ContinuousClock.now - began)
                        let track = try LocalTrack(url: url, entry: entry, store: store)
                        var digest = SHA256()
                        for frame in stride(from: 0, to: entry.frames, by: ReplayIndex.chunk) {
                            let block = try await track.read(frame)
                            for samples in block { samples.withUnsafeBytes { digest.update(bufferPointer: $0) } }
                        }
                        print("Rendered", entry.frames, digest.finalize())
                        if mode == "reopen", args.contains("--physical-output") {
                            try await ReplayLocalPlayer.shared.validateOutput(track)
                        }
                    }
                    ok.store(true, ordering: .releasing)
                    return
                }
                #endif
                let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: root) }
                let key = SymmetricKey(size: .bits256)
                let renamed = root.appending(path: "renamed." + url.pathExtension)
                if args.contains("--resume") {
                    let store = ReplayStore(root: root, vault: try ReplayVault(root: root, key: key))
                    let interrupted = Task.detached {
                        try ReplayLocal.prepare(url: url, model: model, store: store, limit: 2_000_000_000, progress: { value in
                            if value > 0 { withUnsafeCurrentTask { $0?.cancel() } }
                        })
                    }
                    do { _ = try await interrupted.value; throw ReplayError.invalid }
                    catch is CancellationError {}
                    guard try store.queue.sync(execute: { try store.open().1.entries.isEmpty }) else { throw ReplayError.invalid }
                }
                if args.contains("--versions") {
                    try verifyVersions(url, model: model, root: root, key: key)
                    ok.store(true, ordering: .releasing)
                    return
                }
                var first: UUID?
                for file in [url, renamed] {
                    let vault = try ReplayVault(root: root, key: key)
                    let store = ReplayStore(root: root, vault: vault)
                    if file == renamed { try FileManager.default.copyItem(at: url, to: renamed) }
                    let began = ContinuousClock.now
                    let reused = Atomic(0)
                    let entry = try ReplayLocal.prepare(url: file, model: model, store: store, limit: 2_000_000_000,
                        resumed: { reused.store($0, ordering: .releasing) })
                    if first == nil && args.contains("--resume") {
                        let windows = reused.load(ordering: .acquiring)
                        print("Verified and reused windows", windows)
                        guard windows > 0, !FileManager.default.fileExists(atPath: store.resumeRoot.path) else { throw ReplayError.invalid }
                    }
                    print(first == nil ? "Prepared" : "Reopened", ContinuousClock.now - began)
                    guard first == nil || first == entry.id, try store.queue.sync(execute: { try store.open().1.entries.count }) == 1
                    else { throw ReplayError.invalid }
                    first = entry.id
                    let track = try LocalTrack(url: file, entry: entry, store: store)
                    let audio = try AudioDecoding.read(file)
                    for frame in stride(from: 0, to: entry.frames, by: ReplayIndex.chunk) {
                        let block = try await track.read(frame)
                        let end = min(entry.frames, frame + ReplayIndex.chunk)
                        guard block.count == track.labels.count * 2,
                              block.allSatisfy({ $0.count == end - frame && $0.allSatisfy(\.isFinite) }),
                              block[block.count-2].elementsEqual(audio.left[frame..<end]),
                              block.last!.elementsEqual(audio.right[frame..<end]) else { throw ReplayError.invalid }
                    }
                    print("Verified", entry.frames, "frames", track.labels)
                }
                ok.store(true, ordering: .releasing)
            } catch { print("Local replay failed", error) }
        }
        // The muted output test uses the same MainActor callbacks as the UI.
        if args.contains("--physical-output") {
            while done.wait(timeout: .now()) == .timedOut {
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
            }
        } else { done.wait() }
        return ok.load(ordering: .acquiring) ? 0 : 1
    }
    /// Verify both inference and reuse with new store instances and an ephemeral key.
    private nonisolated static func verifyVersions(_ url: URL, model: SeparationModel, root: URL, key: SymmetricKey) throws {
        let limit: Int64 = 2_000_000_000
        let alternate: SeparationModel = model == .roformer ? .instHQ3 : .roformer
        func reopen() throws -> ReplayStore {
            ReplayStore(root: root, vault: try ReplayVault(root: root, key: key))
        }
        let original = try ReplayLocal.prepare(url: url, model: model, store: reopen(), limit: limit)
        let initial = try reopen()
        try initial.queue.sync {
            let catalog = try initial.open().1
            try catalog.pin(original.id)
        }
        let second = try ReplayLocal.prepare(url: url, model: alternate, store: reopen(), limit: limit)
        guard original.id != second.id, original.trackID == second.trackID,
              original.frames == second.frames, !second.pinned else { throw ReplayError.invalid }
        for (selected, expected) in [(model, original), (alternate, second)] {
            let hit = try ReplayLocal.prepare(url: url, model: selected, store: reopen(), limit: limit)
            guard hit.id == expected.id, hit.model == selected.rawValue,
                  hit.pinned == (expected.id == original.id) else { throw ReplayError.invalid }
        }
        let checked = try reopen()
        try checked.queue.sync {
            let catalog = try checked.open().1
            guard catalog.entries.count == 2 else { throw ReplayError.invalid }
            try catalog.clear(model: alternate.rawValue)
            guard catalog.entries.map(\.id) == [original.id] else { throw ReplayError.invalid }
        }
        print("Verified independent versions, reuse, pin and model-specific clearing", original.frames)
    }
}
#endif
