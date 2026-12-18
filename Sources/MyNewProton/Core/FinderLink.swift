import CryptoKit
import FileProvider
import Foundation
import Security

/// What the app and its Finder extension (File Provider) share.
enum FinderLink {
    static let appIdentifier = "app.mynewproton"
    static let extensionIdentifier = "app.mynewproton.finder"
    static let serviceName = NSFileProviderServiceName("app.mynewproton.control")
    static let domain = NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier("drive"), displayName: "MyNewProton")

    /// Code requirement for the other side of the XPC link: its bundle identifier, signed with
    /// the same certificate as this process. Nothing else may hand a session to the extension.
    static func peerRequirement(for identifier: String) -> String {
        var selfCode: SecCode?
        var staticCode: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &selfCode) == errSecSuccess, let selfCode,
              SecCodeCopyStaticCode(selfCode, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let certificates = (info as? [String: Any])?[kSecCodeInfoCertificates as String] as? [SecCertificate],
              let leaf = certificates.first else {
            return "identifier \"\(identifier)\""
        }
        let hash = Insecure.SHA1.hash(data: SecCertificateCopyData(leaf) as Data).map { String(format: "%02x", $0) }.joined()
        return "identifier \"\(identifier)\" and certificate leaf = H\"\(hash)\""
    }
}

/// Commands the app sends to the extension.
@objc(MNPFinderControl) protocol FinderControl {
    /// Hands over a session of its own (JSON `StoredSession`).
    func install(session: Data, reply: @escaping (Bool) -> Void)
    /// Whether the extension has a session.
    func status(reply: @escaping (Bool) -> Void)
    /// Forgets the session (sign-out, Finder integration turned off).
    func forget(reply: @escaping () -> Void)
}

