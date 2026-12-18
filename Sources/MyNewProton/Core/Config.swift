import Foundation

/// Fixed settings. Nothing here is user data.
enum Config {
    static let appName = "MyNewProton"

    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
    }

    /// Honest identification required by Proton for third-party Drive clients:
    /// `external-drive-{name}@{semver}-{channel}`.
    static var appVersionHeader: String { "external-drive-mynewproton@\(version)-stable" }

    /// Client id given to the web sign-in ("fork") page; Proton's own CLI uses the
    /// same value for third-party builds.
    static let authClientId = "external-drive"

    static let apiBase = URL(string: "https://drive-api.proton.me/")!
    static let accountBase = URL(string: "https://account.proton.me/")!

    /// The only hosts the app ever talks to. Every request is checked against this.
    static func isAllowedHost(_ host: String?) -> Bool {
        guard let host = host?.lowercased() else { return false }
        return host == "proton.me" || host.hasSuffix(".proton.me")
    }

    static let userAgent = "MyNewProton/\(version) (macOS)"

    /// Where the app keeps its own small state files (no file contents, no names
    /// in clear: see `SecureStore`).
    static var supportDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("MyNewProton", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Scratch space for previews and in-flight downloads; wiped at launch, at lock
    /// (strict mode) and at sign-out.
    static var scratchDirectory: URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("MyNewProton", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        return dir
    }

    static func wipeScratch() {
        try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory
            .appendingPathComponent("MyNewProton", isDirectory: true))
    }
}
