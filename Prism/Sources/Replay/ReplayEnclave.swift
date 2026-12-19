#if PRISM_LOCAL_ENCLAVE
import CryptoKit
import Foundation
import Security

/// Hardware-backed beta. The login Keychain stores a hardware-sealed reference
/// and an ephemeral peer's public point. Neither private key is stored in clear.
nonisolated struct ReplayEnclave {
    let service: String

    private var item: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service,
         kSecAttrAccount: "local-enclave-v1", kSecAttrSynchronizable: false,
         kSecUseDataProtectionKeychain: false]
    }

    func open(root: URL) throws -> ReplayVault {
        let reference: Data
        if let existing = try load() {
            reference = existing
        } else {
            // Never replace a missing key underneath an existing catalog.
            guard !FileManager.default.fileExists(atPath: root.appending(path: "catalog").path)
            else { throw ReplayVaultError.invalidKey }
            let local = try SecureEnclave.P256.KeyAgreement.PrivateKey()
            let peer = P256.KeyAgreement.PrivateKey().publicKey
            let encoded = peer.x963Representation + local.dataRepresentation
            _ = try derive(encoded)
            var request = item
            request[kSecAttrLabel] = "Prism local audio · Secure Enclave reference"
            request[kSecValueData] = encoded
            let status = SecItemAdd(request as CFDictionary, nil)
            guard status == errSecSuccess || status == errSecDuplicateItem else {
                throw ReplayVaultError.keychain(status)
            }
            guard let saved = try load() else { throw ReplayVaultError.invalidKey }
            reference = saved
        }
        return try ReplayVault(root: root, key: derive(reference), protection: .secureEnclave)
    }

    private func load() throws -> Data? {
        var request = item
        request[kSecReturnData] = true
        request[kSecMatchLimit] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw ReplayVaultError.keychain(status) }
        guard let data = value as? Data else { throw ReplayVaultError.invalidKey }
        return data
    }

    private func derive(_ reference: Data) throws -> SymmetricKey {
        guard reference.count > 65 else { throw ReplayVaultError.invalidKey }
        let peer = try P256.KeyAgreement.PublicKey(x963Representation: reference.prefix(65))
        let local = try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: Data(reference.dropFirst(65)))
        let shared = try local.sharedSecretFromKeyAgreement(with: peer)
        return shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(service.utf8),
            sharedInfo: Data("Prism.LocalAudio.v1".utf8), outputByteCount: 32)
    }
}
#endif
