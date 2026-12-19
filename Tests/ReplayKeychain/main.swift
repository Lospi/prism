import CryptoKit
import Foundation
import Security

nonisolated enum KeychainHarness {
    nonisolated struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    nonisolated final class ConcurrentState: @unchecked Sendable {
        let lock = NSLock()
        var failures: [String] = []
    }

    static func expect(_ condition: Bool, _ message: @autoclosure () -> String, line: Int = #line) throws {
        if !condition {
            throw Failure(description: "line \(line): \(message())")
        }
    }

    static func statusDescription(_ status: OSStatus) -> String {
        let text = (SecCopyErrorMessageString(status, nil) as String?) ?? "unknown"
        return "\(status) (\(text))"
    }

    static func dataProtectionQuery(service: String, account: String) -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecAttrSynchronizable: kCFBooleanFalse!,
            kSecUseDataProtectionKeychain: kCFBooleanTrue!,
        ]
    }

    static func legacyQuery(service: String, account: String) -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecUseDataProtectionKeychain: kCFBooleanFalse!,
        ]
    }

    static func copyItem(query base: [CFString: Any], includeAttributes: Bool = false) -> (OSStatus, Any?) {
        var query = base
        query[kSecReturnData] = kCFBooleanTrue!
        if includeAttributes {
            query[kSecReturnAttributes] = kCFBooleanTrue!
        }
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return (status, result)
    }

    @discardableResult
    static func deleteEphemeralKey(service: String, account: String) -> OSStatus {
        SecItemDelete(dataProtectionQuery(service: service, account: account) as CFDictionary)
    }

    static func assertIsolatedIdentifier(service: String, account: String) throws {
        try expect(!service.isEmpty && !account.isEmpty, "ephemeral service and account must be non-empty")
        try expect(service != "com.mattfalconer.Prism.ReplayVault", "refusing to touch production service")
        try expect(account != "master-key-v1", "refusing to touch production account")
        try expect(service.contains(".ephemeral-test."), "service must be an isolated ephemeral test identifier")
        try expect(account.hasPrefix("ephemeral-master-key-"), "account must be an isolated ephemeral test identifier")
    }

    static func makeScratchRoot() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("replaykeychain-vault-\(UUID().uuidString)", isDirectory: true)
    }

    static func removeScratchRoot(_ root: URL) {
        try? FileManager.default.removeItem(at: root)
    }

    static func runFailClosed(service: String, account: String) throws {
        try assertIsolatedIdentifier(service: service, account: account)
        let root = makeScratchRoot()
        defer {
            _ = deleteEphemeralKey(service: service, account: account)
            removeScratchRoot(root)
        }

        // 1. ReplayVault(root:) must fail closed with errSecMissingEntitlement (-34018).
        do {
            _ = try ReplayVault(root: root)
            throw Failure(description: "expected ReplayVault(root:) to fail closed without valid Data Protection Keychain entitlements")
        } catch let error as ReplayVaultError {
            guard case .keychain(let status) = error else {
                throw Failure(description: "expected ReplayVaultError.keychain, got \(error)")
            }
            print("  observed ReplayVault(root:) error: ReplayVaultError.keychain(\(statusDescription(status)))")
            try expect(
                status == errSecMissingEntitlement,
                "expected errSecMissingEntitlement (-34018), got \(statusDescription(status))"
            )
        }

        // 2. Confirm no silent downgrade to legacy file-based keychain.
        let (legacyStatus, _) = copyItem(query: legacyQuery(service: service, account: account))
        print("  legacy keychain check: \(statusDescription(legacyStatus))")
        try expect(
            legacyStatus == errSecItemNotFound,
            "unexpected item in legacy keychain: \(statusDescription(legacyStatus))"
        )

        // 3. Confirm no item was created in the Data Protection Keychain.
        let (dpStatus, _) = copyItem(query: dataProtectionQuery(service: service, account: account))
        print("  data protection keychain check: \(statusDescription(dpStatus))")
        try expect(
            dpStatus == errSecItemNotFound || dpStatus == errSecMissingEntitlement,
            "unexpected Data Protection Keychain status: \(statusDescription(dpStatus))"
        )

        // 4. Confirm the vault directory was not created when key initialization failed.
        try expect(
            !FileManager.default.fileExists(atPath: root.path),
            "vault root should not be created when Keychain initialization fails closed"
        )
        print("  ✓ fail-closed verified (no legacy fallback, no key created)")
    }

    static func runDeviceOnly(service: String, account: String, expectedAccessGroup: String? = nil) throws {
        try assertIsolatedIdentifier(service: service, account: account)
        let root = makeScratchRoot()
        defer {
            let cleanupStatus = deleteEphemeralKey(service: service, account: account)
            let (afterStatus, _) = copyItem(query: dataProtectionQuery(service: service, account: account))
            removeScratchRoot(root)
            print("  cleanup: delete=\(statusDescription(cleanupStatus)), verifyMissing=\(statusDescription(afterStatus))")
        }

        // 1. Confirm clean initial state in both Data Protection and legacy keychains.
        let (initialDP, _) = copyItem(query: dataProtectionQuery(service: service, account: account))
        try expect(initialDP == errSecItemNotFound, "ephemeral key already existed: \(statusDescription(initialDP))")
        let (initialLegacy, _) = copyItem(query: legacyQuery(service: service, account: account))
        try expect(initialLegacy == errSecItemNotFound, "ephemeral key existed in legacy keychain: \(statusDescription(initialLegacy))")

        // 2. Create vault using production ReplayVault(root:) -> VaultKeychain.loadOrCreateKey().
        let vault1 = try ReplayVault(root: root)
        try expect(vault1.keyProtection == .thisDeviceOnly, "expected .thisDeviceOnly, got \(vault1.keyProtection)")
        print("  ✓ ReplayVault(root:) created key with protection=\(vault1.keyProtection)")

        // 3. Inspect Keychain item metadata directly for the isolated ephemeral service/account.
        let (attrStatus, attrResult) = copyItem(
            query: dataProtectionQuery(service: service, account: account),
            includeAttributes: true
        )
        try expect(attrStatus == errSecSuccess, "failed to read created key attributes: \(statusDescription(attrStatus))")
        guard let attrs = attrResult as? [CFString: Any] else {
            throw Failure(description: "SecItemCopyMatching did not return attribute dictionary")
        }
        guard let keyData1 = attrs[kSecValueData] as? Data, keyData1.count == 32 else {
            throw Failure(description: "expected 32-byte key in Data Protection Keychain")
        }
        let synchronizable = (attrs[kSecAttrSynchronizable] as? Bool) ?? ((attrs[kSecAttrSynchronizable] as? NSNumber)?.boolValue ?? true)
        let accessible = attrs[kSecAttrAccessible] as? String
        let accessGroup = attrs[kSecAttrAccessGroup] as? String ?? "<none>"
        print("  attributes: synchronizable=\(synchronizable), accessible=\(accessible ?? "<nil>"), accessGroup=\(accessGroup)")
        try expect(synchronizable == false, "key must not be synchronizable")
        try expect(
            accessible == (kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String),
            "expected AfterFirstUnlockThisDeviceOnly, got \(accessible ?? "<nil>")"
        )
        try expect(!accessGroup.isEmpty && accessGroup != "<none>", "expected non-empty access group")
        if let expectedAccessGroup, !expectedAccessGroup.isEmpty {
            try expect(
                accessGroup == expectedAccessGroup,
                "expected accessGroup \(expectedAccessGroup), got \(accessGroup)"
            )
        }

        // Verify the item is NOT in the legacy file-based keychain.
        let (legacyAfterCreate, _) = copyItem(query: legacyQuery(service: service, account: account))
        try expect(
            legacyAfterCreate == errSecItemNotFound,
            "key must not appear in legacy file-based keychain, got \(statusDescription(legacyAfterCreate))"
        )
        print("  ✓ verified Data Protection Keychain metadata (device-only, non-synchronizable, absent from legacy)")

        // 4. Write encrypted data + audio and verify persistence across reopen.
        let payload = Data("Prism ReplayVault device-only Keychain round-trip payload".utf8)
        let audio: [[Float]] = [
            (0 ..< 4096).map { Float(sin(Double($0) * 0.01)) },
            (0 ..< 4096).map { Float(cos(Double($0) * 0.013)) },
        ]
        try vault1.write(payload, to: "meta/manifest.bin")
        try vault1.writeAudio(audio, to: "stems/track.prv")

        let rawDisk = try Data(contentsOf: root.appendingPathComponent("meta/manifest.bin"))
        try expect(rawDisk.range(of: payload) == nil, "plaintext must not appear in sealed vault file")

        let vault2 = try ReplayVault(root: root)
        try expect(vault2.keyProtection == .thisDeviceOnly, "reopened vault must report .thisDeviceOnly")
        let (key2Status, key2Result) = copyItem(query: dataProtectionQuery(service: service, account: account))
        try expect(key2Status == errSecSuccess && (key2Result as? Data) == keyData1, "reopen must reuse existing key")
        try expect(try vault2.read("meta/manifest.bin") == payload, "reopened data read mismatch")
        let readAudio = try vault2.readAudio("stems/track.prv")
        try expect(bitsEqual(readAudio, audio), "reopened audio read mismatch")
        print("  ✓ encrypted write/reopen/read round-trip verified")

        // 5. Simulate key loss: delete key, reopen creates a fresh key, old ciphertext fails authentication.
        let del1 = deleteEphemeralKey(service: service, account: account)
        try expect(del1 == errSecSuccess, "failed to delete key for rotation test: \(statusDescription(del1))")
        let vault3 = try ReplayVault(root: root)
        try expect(vault3.keyProtection == .thisDeviceOnly, "rotated vault must report .thisDeviceOnly")
        do {
            _ = try vault3.read("meta/manifest.bin")
            throw Failure(description: "expected authenticationFailed after key loss (data)")
        } catch let error as ReplayVaultError {
            try expect(error == .authenticationFailed, "expected authenticationFailed, got \(error)")
        }
        do {
            _ = try vault3.readAudio("stems/track.prv")
            throw Failure(description: "expected authenticationFailed after key loss (audio)")
        } catch let error as ReplayVaultError {
            try expect(error == .authenticationFailed, "expected authenticationFailed, got \(error)")
        }
        try vault3.write(Data("post-rotation".utf8), to: "meta/after.bin")
        try expect(try vault3.read("meta/after.bin") == Data("post-rotation".utf8), "post-rotation write/read failed")
        print("  ✓ key loss fails closed with authenticationFailed and clean re-keying works")

        // 6. Exercise concurrent ReplayVault(root:) initialization (errSecDuplicateItem race path).
        let del2 = deleteEphemeralKey(service: service, account: account)
        try expect(del2 == errSecSuccess, "failed to delete key for concurrency test: \(statusDescription(del2))")
        let concurrentRoot = makeScratchRoot()
        defer { removeScratchRoot(concurrentRoot) }
        let state = ConcurrentState()
        let vaults = UnsafeMutableBufferPointer<ReplayVault?>.allocate(capacity: 16)
        vaults.initialize(repeating: nil)
        defer { vaults.deinitialize(); vaults.deallocate() }
        nonisolated(unsafe) let slots = vaults
        DispatchQueue.concurrentPerform(iterations: 16) { i in
            do {
                slots[i] = try ReplayVault(root: concurrentRoot)
            } catch {
                state.lock.withLock { state.failures.append("init \(i): \(error)") }
            }
        }
        try expect(state.failures.isEmpty, "concurrent init failures: \(state.failures.joined(separator: ", "))")
        let marker = Data("concurrent-key-agreement".utf8)
        try vaults[0]!.write(marker, to: "shared.bin")
        for i in 0 ..< 16 {
            try expect(try vaults[i]!.read("shared.bin") == marker, "concurrent vault \(i) used a different key")
        }
        print("  ✓ 16-way concurrent ReplayVault(root:) converged on one Keychain key")

        // 7. Explicit pre-defer cleanup verification.
        let delFinal = deleteEphemeralKey(service: service, account: account)
        try expect(delFinal == errSecSuccess, "final cleanup delete failed: \(statusDescription(delFinal))")
        let (goneStatus, _) = copyItem(query: dataProtectionQuery(service: service, account: account))
        try expect(goneStatus == errSecItemNotFound, "ephemeral key still present after cleanup: \(statusDescription(goneStatus))")
        print("  ✓ ephemeral test key deleted and verified absent")
    }

    static func bitsEqual(_ a: [[Float]], _ b: [[Float]]) -> Bool {
        guard a.count == b.count else { return false }
        for (x, y) in zip(a, b) {
            guard x.count == y.count else { return false }
            for i in x.indices where x[i].bitPattern != y[i].bitPattern { return false }
        }
        return true
    }
}

let args = Array(CommandLine.arguments.dropFirst())
var mode = ""
var service = ""
var account = ""
var expectedAccessGroup = ""

var index = 0
while index < args.count {
    switch args[index] {
    case "--expect-fail-closed":
        mode = "fail-closed"
    case "--verify-device-only":
        mode = "device-only"
    case "--service":
        index += 1
        if index < args.count { service = args[index] }
    case "--account":
        index += 1
        if index < args.count { account = args[index] }
    case "--expected-access-group":
        index += 1
        if index < args.count { expectedAccessGroup = args[index] }
    default:
        fputs("Unknown argument: \(args[index])\n", stderr)
        exit(2)
    }
    index += 1
}

do {
    switch mode {
    case "fail-closed":
        try KeychainHarness.runFailClosed(service: service, account: account)
    case "device-only":
        try KeychainHarness.runDeviceOnly(
            service: service,
            account: account,
            expectedAccessGroup: expectedAccessGroup.isEmpty ? nil : expectedAccessGroup
        )
    default:
        fputs("Usage: ReplayKeychainHarness (--expect-fail-closed | --verify-device-only) --service <id> --account <id> [--expected-access-group <group>]\n", stderr)
        exit(2)
    }
} catch {
    fputs("  ✗ \(error)\n", stderr)
    exit(1)
}
