import AppKit
import Foundation
import ProtonDriveSDK
import QuickLookThumbnailing
import UniformTypeIdentifiers

/// Whole-file upload and download, used by the Finder extension (the app's transfer queue
/// drives the SDK operations itself, to pause and resume them).
extension DriveService {
    /// Uploads `url` as a new file in `parentId`, or as a new revision when `revisionId` is given.
    /// Returns the node id.
    func uploadFile(at url: URL, name: String, to parentId: String, replacing revisionId: String?,
                    onProgress: @escaping ProgressCallback = { _ in }) async throws -> String {
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let size = Int64(values.fileSize ?? 0)
        let modified = sdkTimestamp(values.contentModificationDate ?? Date())
        let thumbnails = await Self.uploadThumbnails(for: url)
        let operation: UploadOperation
        if let revision = revisionId.flatMap(SDKRevisionUid.init(sdkCompatibleIdentifier:)) {
            operation = try await client.uploadNewRevisionOperation(
                currentActiveRevisionUid: revision, fileURL: url, fileSize: size, modificationTime: modified,
                thumbnails: thumbnails, cancellationToken: UUID(), progressCallback: onProgress)
        } else {
            guard let parent = SDKNodeUid(sdkCompatibleIdentifier: parentId) else { throw DriveFailure(message: "Dossier de destination inconnu") }
            let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
            operation = try await client.uploadFileOperation(
                parentFolderUid: parent, name: name, url: url, fileSize: size, modificationTime: modified,
                mediaType: mime, thumbnails: thumbnails, overrideExistingDraft: true,
                cancellationToken: UUID(), progressCallback: onProgress)
        }
        let result = try await client.startUpload(operation: operation, onRetriableErrorReceived: { _ in })
        return result.nodeUid.sdkCompatibleIdentifier
    }

    /// Downloads and decrypts the active revision of a file to `destination`.
    func downloadFile(_ item: DriveItem, to destination: URL, onProgress: @escaping ProgressCallback = { _ in }) async throws {
        guard let revision = item.revisionUid else { throw DriveFailure(message: "Fichier introuvable sur le Drive") }
        let operation = try await client.downloadFileOperation(revisionUid: revision, destinationUrl: destination,
                                                               cancellationToken: UUID(), progressCallback: onProgress)
        if try await operation.awaitDownloadWithResilience(operationalResilience: BasicOperationalResilience.default,
                                                           onRetriableErrorReceived: { _ in }) != nil {
            Log.error("Téléchargement : vérification d'intégrité incomplète")
        }
    }

    /// JPEG thumbnail (≤ 512 px, < 60 KB), made locally with Quick Look, for images, videos and PDFs.
    static func uploadThumbnails(for url: URL) async -> [ThumbnailData] {
        guard let type = UTType(filenameExtension: url.pathExtension),
              type.conforms(to: .image) || type.conforms(to: .movie) || type.conforms(to: .pdf) else { return [] }
        let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 512, height: 512), scale: 1,
                                                   representationTypes: .thumbnail)
        guard let representation = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request) else { return [] }
        let bitmap = NSBitmapImageRep(cgImage: representation.cgImage)
        var quality = 0.75
        while quality > 0.1 {
            if let data = bitmap.representation(using: .jpeg, properties: [.compressionFactor: quality]), data.count < 60_000 {
                return [ThumbnailData(type: .thumbnail, data: data)]
            }
            quality -= 0.15
        }
        return []
    }
}
