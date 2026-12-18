import Foundation

/// Tokens of the app's own Proton session (created by the web sign-in).
struct SessionTokens: Codable, Sendable {
    var uid: String
    var accessToken: String
    var refreshToken: String
}

struct ApiError: LocalizedError {
    let status: Int
    let code: Int?
    let message: String?
    var errorDescription: String? { message ?? "Erreur du serveur (\(status))" }
}

/// Every request of the app goes through here (the SDK's too, via `DriveHttpClient`):
/// - only `*.proton.me` hosts are reachable;
/// - the session headers and the honest app identifier are added;
/// - an expired access token is refreshed once, then the request is replayed;
/// - nothing is cached or stored by URLSession (ephemeral configuration, no cookies).
actor ApiClient {
    static let shared = ApiClient()

    nonisolated let session: URLSession
    private var tokens: SessionTokens?
    private var refreshTask: Task<Bool, Never>?
    /// Called when the session is gone (refresh refused): the app signs out.
    private var onSessionLost: (@Sendable () -> Void)?
    private var onTokensChanged: (@Sendable (SessionTokens) -> Void)?
    /// Reads the tokens saved by another process sharing the session (the Finder extension
    /// runs in several processes): its refresh may have replaced ours.
    private var storedTokens: (@Sendable () -> SessionTokens?)?

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.timeoutIntervalForRequest = 60
        config.httpMaximumConnectionsPerHost = 8
        config.httpAdditionalHeaders = ["User-Agent": Config.userAgent]
        session = URLSession(configuration: config, delegate: HostGuard(), delegateQueue: nil)
    }

    func configure(tokens: SessionTokens?,
                   onTokensChanged: @escaping @Sendable (SessionTokens) -> Void,
                   onSessionLost: @escaping @Sendable () -> Void,
                   storedTokens: (@Sendable () -> SessionTokens?)? = nil) {
        self.tokens = tokens
        self.storedTokens = storedTokens
        self.onTokensChanged = onTokensChanged
        self.onSessionLost = onSessionLost
    }

    func setTokens(_ tokens: SessionTokens?) { self.tokens = tokens }
    var currentTokens: SessionTokens? { tokens }

    // MARK: Requests

    nonisolated func makeURL(_ pathOrURL: String) throws -> URL {
        let url: URL?
        if pathOrURL.hasPrefix("https://") {
            url = URL(string: pathOrURL)
        } else {
            let relative = pathOrURL.hasPrefix("/") ? String(pathOrURL.dropFirst()) : pathOrURL
            url = URL(string: relative, relativeTo: Config.apiBase)?.absoluteURL
        }
        guard let url, url.scheme == "https", Config.isAllowedHost(url.host) else {
            throw ApiError(status: 0, code: nil, message: "Adresse refusée (hors de proton.me)")
        }
        return url
    }

    private func authorize(_ request: inout URLRequest, authenticated: Bool) {
        request.setValue(Config.appVersionHeader, forHTTPHeaderField: "x-pm-appversion")
        if authenticated, let tokens {
            request.setValue(tokens.uid, forHTTPHeaderField: "x-pm-uid")
            request.setValue("Bearer \(tokens.accessToken)", forHTTPHeaderField: "Authorization")
        }
    }

    /// Sends a request whose body is in memory and returns the whole response.
    func send(method: String, path: String, body: Data? = nil, headers: [(String, String)] = [],
              authenticated: Bool = true) async throws -> (Data, HTTPURLResponse) {
        var attempt = 0
        while true {
            var request = URLRequest(url: try makeURL(path))
            request.httpMethod = method
            request.httpBody = body
            for (name, value) in headers { request.addValue(value, forHTTPHeaderField: name) }
            if body != nil, request.value(forHTTPHeaderField: "Content-Type") == nil {
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
            authorize(&request, authenticated: authenticated)
            let usedToken = tokens?.accessToken
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            if http.statusCode == 401, authenticated, attempt == 0, await refresh(rejected: usedToken) {
                attempt += 1
                continue
            }
            if http.statusCode == 429 || http.statusCode == 503, attempt < 3 {
                attempt += 1
                let wait = Double(http.value(forHTTPHeaderField: "Retry-After") ?? "") ?? Double(2 << attempt)
                try await Task.sleep(nanoseconds: UInt64(min(wait, 60) * 1_000_000_000))
                continue
            }
            return (data, http)
        }
    }

    /// Request with a streamed body (uploads to storage). Replayed after a refresh only
    /// when `bodyFactory` can produce a fresh stream.
    func send(method: String, url: String, bodyStream: InputStream, headers: [(String, String)]) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: try makeURL(url))
        request.httpMethod = method
        request.httpBodyStream = bodyStream
        for (name, value) in headers { request.addValue(value, forHTTPHeaderField: name) }
        authorize(&request, authenticated: true)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        if http.statusCode == 401 { _ = await refresh(rejected: request.value(forHTTPHeaderField: "Authorization")?.replacingOccurrences(of: "Bearer ", with: "")) }
        return (data, http)
    }

    /// Streams the response body (downloads from storage).
    func bytes(method: String, url: String, body: Data?, headers: [(String, String)]) async throws -> (URLSession.AsyncBytes, HTTPURLResponse) {
        var attempt = 0
        while true {
            var request = URLRequest(url: try makeURL(url))
            request.httpMethod = method
            if let body, !body.isEmpty { request.httpBody = body }
            for (name, value) in headers { request.addValue(value, forHTTPHeaderField: name) }
            authorize(&request, authenticated: true)
            let usedToken = tokens?.accessToken
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            if http.statusCode == 401, attempt == 0, await refresh(rejected: usedToken) {
                attempt += 1
                continue
            }
            return (bytes, http)
        }
    }

    /// JSON helper for the account endpoints.
    func json(_ method: String, _ path: String, body: [String: Any]? = nil, authenticated: Bool = true) async throws -> [String: Any] {
        let data = try body.map { try JSONSerialization.data(withJSONObject: $0) }
        let (response, http) = try await send(method: method, path: path, body: data, authenticated: authenticated)
        let object = (try? JSONSerialization.jsonObject(with: response)) as? [String: Any] ?? [:]
        guard (200..<300).contains(http.statusCode) else {
            throw ApiError(status: http.statusCode, code: object["Code"] as? Int, message: object["Error"] as? String)
        }
        return object
    }

    // MARK: Session refresh

    private func refresh(rejected: String?) async -> Bool {
        if let current = tokens?.accessToken, current != rejected { return true }
        if let refreshTask { return await refreshTask.value }
        let task = Task<Bool, Never> { await self.performRefresh() }
        refreshTask = task
        let result = await task.value
        refreshTask = nil
        return result
    }

    /// True when another process already renewed the session: its tokens are used.
    private func adoptStoredTokens(replacing current: SessionTokens) -> Bool {
        guard let stored = storedTokens?(), stored.uid == current.uid,
              stored.refreshToken != current.refreshToken else { return false }
        tokens = stored
        Log.info("Session renouvelée par un autre processus")
        return true
    }

    private func performRefresh() async -> Bool {
        guard let current = tokens else { return false }
        if adoptStoredTokens(replacing: current) { return true }
        do {
            var request = URLRequest(url: try makeURL("auth/v4/refresh"))
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: [
                "ResponseType": "token", "GrantType": "refresh_token", "RefreshToken": current.refreshToken,
            ])
            authorize(&request, authenticated: true)
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return false }
            guard (200..<300).contains(http.statusCode),
                  let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let access = object["AccessToken"] as? String else {
                Log.error("Rafraîchissement de session refusé (\(http.statusCode))")
                if adoptStoredTokens(replacing: current) { return true }
                if (400..<500).contains(http.statusCode), http.statusCode != 429 {
                    tokens = nil
                    onSessionLost?()
                }
                return false
            }
            let renewed = SessionTokens(uid: object["UID"] as? String ?? current.uid,
                                        accessToken: access,
                                        refreshToken: object["RefreshToken"] as? String ?? current.refreshToken)
            tokens = renewed
            onTokensChanged?(renewed)
            Log.info("Session rafraîchie")
            return true
        } catch {
            Log.error("Rafraîchissement impossible : réseau")
            return false
        }
    }
}

/// Refuses any redirect that would leave proton.me.
final class HostGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(Config.isAllowedHost(request.url?.host) && request.url?.scheme == "https" ? request : nil)
    }
}
