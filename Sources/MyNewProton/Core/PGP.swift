import CProtonCrypto
import Foundation

struct PGPError: LocalizedError {
    let message: String
    var errorDescription: String? { "OpenPGP : \(message)" }
}

/// Thin Swift layer over Proton's OpenPGP library (the one inside the Drive SDK).
/// Used only to unlock the account keys; everything else is done by the SDK.
final class PGPKey: @unchecked Sendable {
    fileprivate let handle: OpaquePointer

    private init(_ handle: OpaquePointer) { self.handle = handle }
    deinit { pgp_key_destroy(handle) }

    private static func check(_ error: pc_error) throws {
        guard let message = error.message else { return }
        let text = String(decoding: UnsafeBufferPointer(start: message, count: Int(error.message_length)), as: UTF8.self)
        interop_memory_free(UnsafeMutableRawPointer(mutating: message))
        throw PGPError(message: text)
    }

    /// Imports an armored, passphrase-protected private key and unlocks it.
    static func unlock(armored: String, passphrase: Data) throws -> PGPKey {
        let key = Data(armored.utf8)
        var out: OpaquePointer?
        let error = key.withUnsafeBytes { keyBytes in
            passphrase.withUnsafeBytes { passBytes in
                pgp_private_key_import_unlock(keyBytes.bindMemory(to: UInt8.self).baseAddress, keyBytes.count,
                                              passBytes.bindMemory(to: UInt8.self).baseAddress, passBytes.count,
                                              0, &out)
            }
        }
        try check(error)
        guard let out else { throw PGPError(message: "clé introuvable") }
        return PGPKey(out)
    }

    /// Exports the key in binary form. `publicOnly` strips the secret parts.
    func export(publicOnly: Bool) throws -> Data {
        let sink = DataSink()
        let unmanaged = Unmanaged.passRetained(sink)
        defer { unmanaged.release() }
        let writer = pc_writer(sink: UInt(bitPattern: unmanaged.toOpaque()), write: dataSinkWrite)
        try PGPKey.check(pgp_key_export(handle, publicOnly, false, writer))
        return sink.data
    }

    /// Decrypts a small armored message (an address-key token) with `keys`, checking its
    /// detached armored signature against the same keys. Throws if the signature is not valid.
    static func decryptVerified(armoredMessage: String, armoredSignature: String, keys: [PGPKey]) throws -> Data {
        let body = Data(armoredMessage.utf8)
        let signature = Data(armoredSignature.utf8)
        let handles: [OpaquePointer?] = keys.map { $0.handle }
        let sink = DataSink()
        let unmanaged = Unmanaged.passRetained(sink)
        defer { unmanaged.release() }

        var result = pc_plaintext_result(
            has_verification_result: false, verification_result: nil,
            plaintext_buffer: pc_writer(sink: UInt(bitPattern: unmanaged.toOpaque()), write: dataSinkWrite))

        let error: pc_error = handles.withUnsafeBufferPointer { keyPointers in
            signature.withUnsafeBytes { sigBytes in
                body.withUnsafeBytes { bodyBytes in
                    var params = pc_decryption_parameters(
                        decryption_keys_len: keyPointers.count,
                        verification_keys_len: keyPointers.count,
                        password_len: 0,
                        detached_sig_len: sigBytes.count,
                        has_session_key: false,
                        has_verification_context: false,
                        has_verification_time: false,
                        utf8: false,
                        detached_sig_is_encrypted: false,
                        detached_sig_is_armored: true,
                        decryption_keys: keyPointers.baseAddress,
                        verification_keys: keyPointers.baseAddress,
                        session_key: nil,
                        verification_context: nil,
                        verification_time: 0,
                        password: nil,
                        detached_sig: sigBytes.bindMemory(to: UInt8.self).baseAddress)
                    return pgp_decrypt(&params, bodyBytes.bindMemory(to: UInt8.self).baseAddress, bodyBytes.count, 0, &result)
                }
            }
        }
        try check(error)
        guard result.has_verification_result, let verification = result.verification_result else {
            throw PGPError(message: "signature absente")
        }
        defer { pgp_verification_result_destroy(verification) }
        var status: Int32 = -1
        let verifyError = pgp_verification_result_error(verification, &status)
        if let message = verifyError.message { interop_memory_free(UnsafeMutableRawPointer(mutating: message)) }
        guard status == 0 else { throw PGPError(message: "signature du jeton invalide (\(status))") }
        return sink.data
    }
}

private final class DataSink {
    var data = Data()
}

private let dataSinkWrite: @convention(c) (UInt, UnsafePointer<UInt8>?, Int) -> Int64 = { sink, buffer, length in
    guard let buffer, let pointer = UnsafeRawPointer(bitPattern: sink) else { return -1 }
    let target = Unmanaged<DataSink>.fromOpaque(pointer).takeUnretainedValue()
    target.data.append(buffer, count: length)
    return Int64(length)
}
