import Foundation
import Security

/// Persists device ed25519 SSH keypair and TOFU host key SHA-256 fingerprints in iOS Keychain.
enum KeychainStore {
    private static let service = "com.nilcoast.muxed"
    private static let devicePrivateKeyAccount = "device_ed25519_private_key"
    private static let devicePublicKeyAccount = "device_ed25519_public_key"
    private static let deviceFingerprintAccount = "device_ed25519_fingerprint"

    struct DeviceKey {
        let privateKeyOpenSSH: String
        let publicKeyOpenSSH: String
        let fingerprintSha256: String
    }

    static func loadOrCreateDeviceKey() throws -> DeviceKey {
        if let priv = readString(account: devicePrivateKeyAccount),
           let pub = readString(account: devicePublicKeyAccount),
           let fp = readString(account: deviceFingerprintAccount) {
            return DeviceKey(privateKeyOpenSSH: priv, publicKeyOpenSSH: pub, fingerprintSha256: fp)
        }
        let kp = try generateEd25519Keypair(comment: "muxed@ios")
        saveString(kp.privateKeyOpenssh, account: devicePrivateKeyAccount)
        saveString(kp.publicKeyOpenssh, account: devicePublicKeyAccount)
        saveString(kp.fingerprintSha256, account: deviceFingerprintAccount)
        return DeviceKey(
            privateKeyOpenSSH: kp.privateKeyOpenssh,
            publicKeyOpenSSH: kp.publicKeyOpenssh,
            fingerprintSha256: kp.fingerprintSha256
        )
    }

    static func pinnedHostKey(host: String, port: UInt16) -> String? {
        readString(account: "hostkey:\(host):\(port)")
    }

    static func pinHostKey(_ sha256: String, host: String, port: UInt16) {
        saveString(sha256, account: "hostkey:\(host):\(port)")
    }

    static func clearPinnedHostKey(host: String, port: UInt16) {
        let account = "hostkey:\(host):\(port)"
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        #if targetEnvironment(simulator)
        simFallbackDelete(account: account)
        #endif
    }

    static func hostPassword(hostId: UUID) -> String? {
        readString(account: "hostpw:\(hostId.uuidString)")
    }

    static func saveHostPassword(_ password: String?, hostId: UUID) {
        let account = "hostpw:\(hostId.uuidString)"
        if let password, !password.isEmpty {
            saveString(password, account: account)
        } else {
            deleteString(account: account)
        }
    }

    static func hostCustomPrivateKey(hostId: UUID) -> String? {
        readString(account: "hostkeypem:\(hostId.uuidString)")
    }

    static func saveHostCustomPrivateKey(_ pem: String?, hostId: UUID) {
        let account = "hostkeypem:\(hostId.uuidString)"
        if let pem, !pem.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            saveString(pem, account: account)
        } else {
            deleteString(account: account)
        }
    }

    static func hostKeyPassphrase(hostId: UUID) -> String? {
        readString(account: "hostkeypass:\(hostId.uuidString)")
    }

    static func saveHostKeyPassphrase(_ passphrase: String?, hostId: UUID) {
        let account = "hostkeypass:\(hostId.uuidString)"
        if let passphrase, !passphrase.isEmpty {
            saveString(passphrase, account: account)
        } else {
            deleteString(account: account)
        }
    }

    static func deleteHostSecrets(hostId: UUID) {
        deleteString(account: "hostpw:\(hostId.uuidString)")
        deleteString(account: "hostkeypem:\(hostId.uuidString)")
        deleteString(account: "hostkeypass:\(hostId.uuidString)")
    }

    private static func deleteString(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        #if targetEnvironment(simulator)
        simFallbackDelete(account: account)
        #endif
    }

    private static func readString(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecSuccess, let data = result as? Data {
            return String(data: data, encoding: .utf8)
        }
        #if targetEnvironment(simulator)
        if status == errSecMissingEntitlement || status == errSecItemNotFound {
            return simFallbackRead(account: account)
        }
        #endif
        return nil
    }

    private static func saveString(_ value: String, account: String) {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(item as CFDictionary, nil)
        }
        #if targetEnvironment(simulator)
        if status == errSecMissingEntitlement {
            simFallbackWrite(value, account: account)
        }
        #endif
    }

    #if targetEnvironment(simulator)
    private static var simStoreURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("zjm-sim-keychain.json")
    }

    private static func simLoadDict() -> [String: String] {
        guard let data = try? Data(contentsOf: simStoreURL),
              let dict = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        return dict
    }

    private static func simSaveDict(_ dict: [String: String]) {
        if let data = try? JSONEncoder().encode(dict) {
            try? data.write(to: simStoreURL, options: .atomic)
        }
    }

    private static func simFallbackRead(account: String) -> String? {
        simLoadDict()[account]
    }

    private static func simFallbackWrite(_ value: String, account: String) {
        var dict = simLoadDict()
        dict[account] = value
        simSaveDict(dict)
    }

    private static func simFallbackDelete(account: String) {
        var dict = simLoadDict()
        dict.removeValue(forKey: account)
        simSaveDict(dict)
    }
    #endif
}
