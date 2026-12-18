import CryptoKit
import Foundation
import Security

/// The app's secrets, kept together in ONE Keychain item ("MyNewProton" / "vault").
///
/// Without an Apple developer account, macOS ties a Keychain item to the exact build
/// that may read it, and asks the user again after each update. With a single item
/// that is read once at launch and kept in memory, that question comes once per
/// update instead of once per secret.
enum Keychain {
    #if FINDER_EXTENSION
    // The Finder extension keeps its own item (and its own session), readable by it alone.
    private static let service = "MyNewProton Finder"
    #else
    private static let service = "MyNewProton"
    #endif
    private static let vaultAccount = "vault"
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: Data]?
    nonisolated(unsafe) private static var refused = false

    /// nil when the Keychain refused to give the item (user clicked "Refuser"): nothing is
    /// written then, so a refusal can never wipe the stored session.
    private static func loadVault() -> [String: Data]? {
        if let cache { return cache }
        if refused { return nil }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: vaultAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        var vault: [String: Data] = [:]
        if status == errSecSuccess, let data = result as? Data,
           let decoded = try? PropertyListDecoder().decode([String: Data].self, from: data) {
            vault = decoded
        } else if status != errSecItemNotFound {
            Log.error("Trousseau inaccessible (\(status))")
            refused = true
            return nil
        }
        cache = vault
        return vault
    }

    /// False when the user refused access to the Keychain item.
    static var isAvailable: Bool {
        lock.lock(); defer { lock.unlock() }
        return loadVault() != nil
    }

    /// Asks again (after a refusal).
    static func retry() {
        lock.lock(); cache = nil; refused = false; lock.unlock()
    }

    @discardableResult
    private static func storeVault(_ vault: [String: Data]) -> Bool {
        cache = vault
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: vaultAccount,
        ]
        if vault.isEmpty {
            SecItemDelete(query as CFDictionary)
            return true
        }
        guard let data = try? PropertyListEncoder().encode(vault) else { return false }
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            add[kSecAttrLabel as String] = service
            return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
        }
        return status == errSecSuccess
    }

    static func read(_ account: String) -> Data? {
        lock.lock(); defer { lock.unlock() }
        return loadVault()?[account]
    }

    @discardableResult
    static func write(_ account: String, _ data: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard var vault = loadVault() else { return false }
        vault[account] = data
        return storeVault(vault)
    }

    static func delete(_ account: String) {
        lock.lock(); defer { lock.unlock() }
        guard var vault = loadVault(), vault.removeValue(forKey: account) != nil else { return }
        storeVault(vault)
    }
}

/// Encrypted small files in Application Support (sync state, transfer queue…).
/// The AES-256 key lives in the Keychain, so the files are unreadable without it
/// and become garbage once the key is deleted at sign-out.
enum SecureStore {
    private static let keyAccount = "local-storage-key"

    private static func key() -> SymmetricKey {
        if let data = Keychain.read(keyAccount), data.count == 32 { return SymmetricKey(data: data) }
        let key = SymmetricKey(size: .bits256)
        Keychain.write(keyAccount, key.withUnsafeBytes { Data($0) })
        return key
    }

    static func url(_ name: String) -> URL { Config.supportDirectory.appendingPathComponent(name + ".enc") }

    static func save<T: Encodable>(_ value: T, as name: String) {
        do {
            let plain = try JSONEncoder().encode(value)
            let sealed = try AES.GCM.seal(plain, using: key())
            guard let combined = sealed.combined else { return }
            try combined.write(to: url(name), options: [.atomic, .completeFileProtection])
        } catch {
            Log.error("SecureStore: écriture impossible (\(name))")
        }
    }

    static func load<T: Decodable>(_ type: T.Type, from name: String) -> T? {
        guard let combined = try? Data(contentsOf: url(name)),
              let box = try? AES.GCM.SealedBox(combined: combined),
              let plain = try? AES.GCM.open(box, using: key()) else { return nil }
        return try? JSONDecoder().decode(type, from: plain)
    }

    static func remove(_ name: String) { try? FileManager.default.removeItem(at: url(name)) }

    /// Forgets everything stored locally: the key and every encrypted file.
    static func eraseAll() {
        Keychain.delete(keyAccount)
        let dir = Config.supportDirectory
        if let items = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for item in items where item.pathExtension == "enc" { try? FileManager.default.removeItem(at: item) }
        }
    }
}

