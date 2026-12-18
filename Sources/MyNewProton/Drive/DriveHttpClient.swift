import Foundation
import ProtonDriveSDK

/// The HTTP transport the Drive SDK uses. Everything goes through `ApiClient`,
/// so the host allow-list, session headers and refresh apply to the SDK too.
final class DriveHttpClient: HttpClientProtocol, @unchecked Sendable {
    private func flatten(_ headers: [(String, [String])]) -> [(String, String)] {
        headers.flatMap { name, values in values.map { (name, $0) } }
            // The app sets these itself.
            .filter { !["authorization", "x-pm-uid", "x-pm-appversion"].contains($0.0.lowercased()) }
    }

    private func responseHeaders(_ http: HTTPURLResponse) -> [(String, [String])] {
        http.allHeaderFields.compactMap { key, value in
            guard let name = key as? String else { return nil }
            return (name, ["\(value)"])
        }
    }

    func requestDriveApi(method: String, relativePath: String, content: Data,
                         headers: [(String, [String])]) async -> Result<HttpClientResponse, NSError> {
        do {
            let (data, http) = try await ApiClient.shared.send(
                method: method, path: relativePath, body: content.isEmpty ? nil : content, headers: flatten(headers))
            return .success(HttpClientResponse(data: data, headers: responseHeaders(http), statusCode: http.statusCode))
        } catch {
            return .failure(error as NSError)
        }
    }

    func requestUploadToStorage(method: String, url: String, content: StreamForUpload,
                                headers: [(String, [String])]) async -> Result<HttpClientResponse, NSError> {
        do {
            // StreamForUpload feeds its bound stream from the main run loop.
            await MainActor.run { content.openOutputStream() }
            let (data, http) = try await ApiClient.shared.send(method: method, url: url, bodyStream: content.input,
                                                               headers: flatten(headers))
            return .success(HttpClientResponse(data: data, headers: responseHeaders(http), statusCode: http.statusCode))
        } catch {
            return .failure(error as NSError)
        }
    }

    func requestSmallUpload(method: String, url: String, content: Data, metadata: Data,
                            headers: [(String, [String])]) async -> Result<HttpClientResponse, NSError> {
        // `content` is the complete multipart body; `metadata` is a side channel the
        // transport does not need (and must not log). Never resent automatically.
        do {
            let (data, http) = try await ApiClient.shared.send(method: method, path: url, body: content,
                                                               headers: flatten(headers))
            return .success(HttpClientResponse(data: data, headers: responseHeaders(http), statusCode: http.statusCode))
        } catch {
            return .failure(error as NSError)
        }
    }

    func requestDownloadFromStorage(method: String, url: String, content: Data, headers: [(String, [String])],
                                    downloadStreamCreator: @Sendable @escaping (URLSession.AsyncBytes) -> AnyAsyncSequence<UInt8>) async -> Result<HttpClientStream, NSError> {
        do {
            let (bytes, http) = try await ApiClient.shared.bytes(method: method, url: url, body: content,
                                                                 headers: flatten(headers))
            return .success(HttpClientStream(source: .stream(downloadStreamCreator(bytes)),
                                             headers: responseHeaders(http), statusCode: http.statusCode))
        } catch {
            return .failure(error as NSError)
        }
    }
}
