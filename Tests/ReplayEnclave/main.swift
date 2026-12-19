import Foundation
import Security

let args = CommandLine.arguments
let service = args[1]
precondition(service.hasPrefix("dev.lospi.Prism.Probe.") && UUID(uuidString: String(service.suffix(36))) != nil)
let root = URL(fileURLWithPath: args[2]).appending(path: "cache")
let enclave = ReplayEnclave(service: service)
let item: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service,
    kSecAttrAccount: "local-enclave-v1", kSecUseDataProtectionKeychain: false]
let payload = Data("independent process verification".utf8)
do {
    if args[3] == "cleanup" {
        let result = SecItemDelete(item as CFDictionary)
        precondition(result == errSecSuccess || result == errSecItemNotFound)
        precondition(SecItemCopyMatching(item as CFDictionary, nil) == errSecItemNotFound)
        print("Isolated item removed")
        exit(0)
    }
    let vault = try enclave.open(root: root)
    precondition(vault.keyProtection == .secureEnclave)
    if args[3] == "create" {
        try vault.write(payload, to: "catalog/test")
        try vault.writeAudio([[0.125, -0.5], [0.25, -0.25]], to: "stems")
        print("Created encrypted fixture")
    } else {
        let restored = try vault.read("catalog/test")
        let audio = try vault.readAudio("stems")
        precondition(restored == payload && audio == [[0.125, -0.5], [0.25, -0.25]])
        precondition(SecItemDelete(item as CFDictionary) == errSecSuccess)
        do { _ = try enclave.open(root: root); fatalError("Replaced missing key") }
        catch ReplayVaultError.invalidKey {}
        print("Independent reopen, audio and missing-key checks passed")
    }
} catch { print(error); exit(1) }
