import AppKit
import CryptoKit
import Foundation
import ProtonDriveSDK

/// What the Keychain keeps between launches: the app's own session and the key
/// passphrase handed over by the web sign-in. Never the account password.
struct StoredSession: Codable {
    var tokens: SessionTokens
    var keyPassword: String
}

enum SessionVault {
    private static let account = "session"
    static func load() -> StoredSession? {
        Keychain.read(account).flatMap { try? JSONDecoder().decode(StoredSession.self, from: $0) }
    }
    static func save(_ session: StoredSession) {
        if let data = try? JSONEncoder().encode(session) { Keychain.write(account, data) }
    }
    static func updateTokens(_ tokens: SessionTokens) {
        guard var stored = load() else { return }
        stored.tokens = tokens
        save(stored)
    }
    static func delete() { Keychain.delete(account) }
}

/// Sign-in through Proton's web page ("session fork"), the flow Proton documents
/// for third-party Drive apps: the user signs in on account.proton.me in their
/// browser (password, 2FA…), and this app receives a new session of its own plus
/// the key passphrase, encrypted with a key that never leaves the Mac.
enum WebSignIn {
    struct Pending {
        let selector: String
        let url: URL
        let key: SymmetricKey
    }

    static func start() async throws -> Pending {
        let response = try await ApiClient.shared.json("GET", "auth/v4/sessions/forks", authenticated: false)
        guard let selector = response["Selector"] as? String, let userCode = response["UserCode"] as? String else {
            throw ApiError(status: 0, code: nil, message: "Réponse inattendue du serveur de connexion")
        }
        let key = SymmetricKey(size: .bits256)
        let base64Key = key.withUnsafeBytes { Data($0) }.base64EncodedString()
        let payload = "0:\(userCode):\(base64Key):\(Config.authClientId)"
        let encoded = payload.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? payload
        guard let url = URL(string: "desktop/login?app=drive&pv=3#payload=\(encoded)", relativeTo: Config.accountBase)?.absoluteURL else {
            throw ApiError(status: 0, code: nil, message: "Adresse de connexion invalide")
        }
        return Pending(selector: selector, url: url, key: key)
    }

    /// Waits until the user has signed in in the browser (up to 10 minutes).
    static func wait(for pending: Pending) async throws -> StoredSession {
        try await Task.sleep(nanoseconds: 3_000_000_000)
        let deadline = Date().addingTimeInterval(600)
        let path = "auth/v4/sessions/forks/" + (pending.selector.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? pending.selector)
        while Date() < deadline {
            try Task.checkCancellation()
            let (data, http) = try await ApiClient.shared.send(method: "GET", path: path, authenticated: false)
            if http.statusCode == 422 {
                try await Task.sleep(nanoseconds: 3_000_000_000)
                continue
            }
            let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            guard http.statusCode == 200,
                  let uid = object["UID"] as? String,
                  let access = object["AccessToken"] as? String,
                  let payload = object["Payload"] as? String else {
                throw ApiError(status: http.statusCode, code: object["Code"] as? Int, message: object["Error"] as? String)
            }
            let keyPassword = try decryptPayload(payload, key: pending.key)
            return StoredSession(tokens: SessionTokens(uid: uid, accessToken: access, refreshToken: object["RefreshToken"] as? String ?? ""),
                                 keyPassword: keyPassword)
        }
        throw ApiError(status: 0, code: nil, message: "La connexion a expiré : recommencez.")
    }

    private static func decryptPayload(_ base64: String, key: SymmetricKey) throws -> String {
        guard let blob = Data(base64Encoded: base64), blob.count > 28 else { throw PGPError(message: "jeton de connexion illisible") }
        let nonce = try AES.GCM.Nonce(data: blob.prefix(12))
        let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: blob.dropFirst(12).dropLast(16), tag: blob.suffix(16))
        let plain = try AES.GCM.open(box, using: key, authenticating: Data("fork".utf8))
        guard let json = try JSONSerialization.jsonObject(with: plain) as? [String: Any],
              let keyPassword = json["keyPassword"] as? String else { throw PGPError(message: "jeton de connexion incomplet") }
        return keyPassword
    }

    /// Ends the session on Proton's side (best effort), then the caller wipes local data.
    static func revoke() async {
        _ = try? await ApiClient.shared.send(method: "DELETE", path: "auth/v4")
    }
}

/// Profile shown in the sidebar.
struct AccountProfile: Sendable {
    var displayName: String
    var email: String
    var usedSpace: Int64
    var maxSpace: Int64
}

/// The account's addresses and their unlocked keys, served to the SDK.
/// The keys only live in memory and are dropped when the app locks in strict mode
/// or signs out.
final class AccountKeyring: AccountClientProtocol, @unchecked Sendable {
    struct AddressEntry {
        let address: AccountClientAddress
        let email: String
        let privateKeys: [Data]      // unlocked, binary, same order as address.keys
        let publicKeys: [Data]
        let primaryIndex: Int
    }

    private let lock = NSLock()
    private var addresses: [String: AddressEntry] = [:]
    private var defaultAddressId: String?
    private var foreignKeysCache: [String: [Data]] = [:]

    static func load(keyPassword: String) async throws -> (AccountKeyring, AccountProfile) {
        let userResponse = try await ApiClient.shared.json("GET", "core/v4/users")
        guard let user = userResponse["User"] as? [String: Any] else { throw ApiError(status: 0, code: nil, message: "Profil introuvable") }

        var userKeys: [PGPKey] = []
        for key in user["Keys"] as? [[String: Any]] ?? [] where (key["Active"] as? Int ?? 0) == 1 {
            guard let armored = key["PrivateKey"] as? String else { continue }
            do { userKeys.append(try PGPKey.unlock(armored: armored, passphrase: Data(keyPassword.utf8))) }
            catch { Log.error("Clé de compte non déverrouillée") }
        }
        guard !userKeys.isEmpty else { throw PGPError(message: "impossible de déverrouiller les clés du compte") }

        let addressResponse = try await ApiClient.shared.json("GET", "core/v4/addresses")
        let rawAddresses = (addressResponse["Addresses"] as? [[String: Any]] ?? [])
            .sorted { ($0["Order"] as? Int ?? 0) < ($1["Order"] as? Int ?? 0) }

        let ring = AccountKeyring()
        for raw in rawAddresses {
            guard let id = raw["ID"] as? String, let email = raw["Email"] as? String else { continue }
            var keys: [AccountClientAddress.Key] = []
            var privates: [Data] = []
            var publics: [Data] = []
            var primary: Int?
            for keyDto in raw["Keys"] as? [[String: Any]] ?? [] where (keyDto["Active"] as? Int ?? 0) == 1 {
                guard let keyId = keyDto["ID"] as? String, let armored = keyDto["PrivateKey"] as? String else { continue }
                do {
                    let passphrase: Data
                    if let token = keyDto["Token"] as? String, let signature = keyDto["Signature"] as? String {
                        passphrase = try PGPKey.decryptVerified(armoredMessage: token, armoredSignature: signature, keys: userKeys)
                    } else {
                        passphrase = Data(keyPassword.utf8)
                    }
                    let unlocked = try PGPKey.unlock(armored: armored, passphrase: passphrase)
                    privates.append(try unlocked.export(publicOnly: false))
                    publics.append(try unlocked.export(publicOnly: true))
                } catch {
                    Log.error("Clé d'adresse non déverrouillée : \(error.localizedDescription)")
                    continue
                }
                let flags = keyDto["Flags"] as? Int ?? 3
                if primary == nil, (keyDto["Primary"] as? Int ?? 0) == 1 { primary = keys.count }
                keys.append(.init(addressID: id, addressKeyID: keyId, isActive: true,
                                  isAllowedForEncryption: flags & 2 != 0, isAllowedForVerification: flags & 1 != 0))
            }
            guard let primaryIndex = primary ?? (keys.isEmpty ? nil : 0) else { continue }
            let status: AccountClientAddress.Status = (raw["Status"] as? Int ?? 1) == 1 ? .enabled : .disabled
            let address = AccountClientAddress(addressID: id, order: Int32(raw["Order"] as? Int ?? 0), emailAddress: email,
                                               status: status, primaryKeyIndex: Int32(primaryIndex), keys: keys)
            ring.addresses[id] = AddressEntry(address: address, email: email, privateKeys: privates,
                                              publicKeys: publics, primaryIndex: primaryIndex)
            if ring.defaultAddressId == nil, status == .enabled { ring.defaultAddressId = id }
        }
        guard ring.defaultAddressId != nil else { throw PGPError(message: "aucune adresse utilisable sur ce compte") }

        let drive = user["ProductUsedSpace"] as? [String: Any]
        let profile = AccountProfile(
            displayName: (user["DisplayName"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (user["Name"] as? String ?? ""),
            email: user["Email"] as? String ?? ring.addresses[ring.defaultAddressId!]?.email ?? "",
            usedSpace: (drive?["Drive"] as? NSNumber)?.int64Value ?? (user["UsedSpace"] as? NSNumber)?.int64Value ?? 0,
            maxSpace: (user["MaxDriveSpace"] as? NSNumber)?.int64Value ?? (user["MaxSpace"] as? NSNumber)?.int64Value ?? 0)
        return (ring, profile)
    }

    // MARK: AccountClientProtocol

    func getAddress(addressId: String) -> AccountClientAddress? {
        lock.lock(); defer { lock.unlock() }
        return addresses[addressId]?.address
    }

    func getDefaultAddress() -> AccountClientAddress? {
        lock.lock(); defer { lock.unlock() }
        return defaultAddressId.flatMap { addresses[$0]?.address }
    }

    func getAddressPrimaryPrivateKey(addressId: String) -> Data? {
        lock.lock(); defer { lock.unlock() }
        guard let entry = addresses[addressId] else { return nil }
        return entry.privateKeys[entry.primaryIndex]
    }

    func getAddressPrivateKeys(addressId: String) -> [Data]? {
        lock.lock(); defer { lock.unlock() }
        return addresses[addressId]?.privateKeys
    }

    func getAddressPublicKeysRequest(emailAddress: String) -> [Data] {
        let wanted = emailAddress.lowercased()
        lock.lock()
        if let own = addresses.values.first(where: { $0.email.lowercased() == wanted }) {
            lock.unlock()
            return own.publicKeys
        }
        if let cached = foreignKeysCache[wanted] {
            lock.unlock()
            return cached
        }
        lock.unlock()
        // The SDK asks synchronously (from a background task): fetch the other person's
        // public keys and wait for them.
        let semaphore = DispatchSemaphore(value: 0)
        let box = KeysBox()
        Task.detached {
            let query = wanted.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? wanted
            if let response = try? await ApiClient.shared.json("GET", "core/v4/keys/all?InternalOnly=1&Email=\(query)"),
               let address = response["Address"] as? [String: Any] {
                box.keys = (address["Keys"] as? [[String: Any]] ?? []).compactMap { entry in
                    guard (entry["Flags"] as? Int ?? 0) & 1 != 0 else { return nil }
                    return (entry["PublicKey"] as? String).map { Data($0.utf8) }
                }
            }
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + 30)
        lock.lock(); foreignKeysCache[wanted] = box.keys; lock.unlock()
        return box.keys
    }

    private final class KeysBox: @unchecked Sendable { var keys: [Data] = [] }
}
