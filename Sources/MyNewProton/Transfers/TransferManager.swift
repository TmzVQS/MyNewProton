import AppKit
import Foundation
import ProtonDriveSDK
import QuickLookThumbnailing
import UniformTypeIdentifiers

/// One upload or download, as shown in the Transfers list.
struct Transfer: Identifiable, Codable, Equatable {
    enum Direction: String, Codable { case upload, download }
    enum State: Codable, Equatable {
        case queued, running, paused, done, cancelled
        case failed(String)
        var isActive: Bool { self == .queued || self == .running || self == .paused }
    }
    enum Origin: Codable, Equatable { case user, sync(String) }

    var id = UUID()
    var direction: Direction
    var name: String
    var size: Int64
    var localPath: String
    /// upload: destination folder; download: the file's node uid.
    var remoteId: String
    /// download: revision to fetch; upload: revision to replace (new version of an existing file).
    var revisionId: String?
    var modified: Date?
    var origin: Origin = .user
    var state: State = .queued
    var bytesDone: Int64 = 0
    var addedAt = Date()
    var finishedAt: Date?
    /// Set when an upload finished: the new node / revision (used by sync).
    var resultNodeId: String?
    var resultRevisionId: String?
    /// For sync downloads: move the result here after success.
    var conflictPolicy: ConflictPolicy = .keepBoth

    enum ConflictPolicy: String, Codable { case keepBoth, replace }

    var fraction: Double { size > 0 ? min(1, Double(bytesDone) / Double(size)) : (state == .done ? 1 : 0) }
}

@MainActor
final class TransferManager: ObservableObject {
    @Published private(set) var transfers: [Transfer] = []
    @Published var paused = UserDefaults.standard.bool(forKey: "transfersPaused") {
        didSet { UserDefaults.standard.set(paused, forKey: "transfersPaused"); paused ? pauseRunning() : pump() }
    }
    @Published private(set) var speed: Double = 0

    var maxParallel: Int { max(1, min(6, UserDefaults.standard.integer(forKey: "parallelTransfers").nonZero ?? 3)) }

    private unowned let model: AppModel
    private var uploads: [UUID: UploadOperation] = [:]
    private var downloads: [UUID: DownloadOperation] = [:]
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var completion: [UUID: (Transfer) -> Void] = [:]
    private var activity: NSObjectProtocol?
    private var lastSave = Date.distantPast
    private var speedSamples: [(Date, Int64)] = []

    init(model: AppModel) {
        self.model = model
        transfers = SecureStore.load([Transfer].self, from: "transfers") ?? []
        // Whatever was running when the app quit starts again.
        for index in transfers.indices where transfers[index].state == .running {
            transfers[index].state = .queued
            transfers[index].bytesDone = 0
        }
    }

    var active: [Transfer] { transfers.filter { $0.state.isActive } }
    var activeCount: Int { transfers.filter { $0.state.isActive }.count }
    var overallFraction: Double {
        let list = active
        let total = list.reduce(Int64(0)) { $0 + $1.size }
        guard total > 0 else { return 0 }
        return Double(list.reduce(Int64(0)) { $0 + $1.bytesDone }) / Double(total)
    }

    // MARK: Queueing

    func resumeAfterLaunch() { pump() }

    @discardableResult
    func enqueue(_ transfer: Transfer, onFinish: ((Transfer) -> Void)? = nil) -> UUID {
        transfers.append(transfer)
        if let onFinish { completion[transfer.id] = onFinish }
        save(force: true)
        pump()
        return transfer.id
    }

    /// Uploads files and folders chosen by the user (or dropped) into a Drive folder.
    func upload(urls: [URL], to folderId: String) {
        Task {
            for url in urls {
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
                if isDirectory.boolValue {
                    await uploadFolder(url, into: folderId)
                } else {
                    enqueueFileUpload(url, into: folderId)
                }
            }
        }
    }

    private func enqueueFileUpload(_ url: URL, into folderId: String) {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        enqueue(Transfer(direction: .upload, name: url.lastPathComponent, size: Int64(values?.fileSize ?? 0),
                         localPath: url.path, remoteId: folderId, modified: values?.contentModificationDate))
    }

    private func uploadFolder(_ url: URL, into parentId: String) async {
        guard let drive = model.drive else { return }
        do {
            let name = await drive.availableName(url.lastPathComponent, in: parentId, isFolder: true)
            let folder = try await drive.createFolder(named: name, in: parentId)
            let children = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey],
                                                                         options: [.skipsHiddenFiles])) ?? []
            for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                if (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                    await uploadFolder(child, into: folder.id)
                } else {
                    enqueueFileUpload(child, into: folder.id)
                }
            }
            model.notifyLocalChange(folders: [parentId])
        } catch {
            model.showToast("Impossible de créer le dossier « \(url.lastPathComponent) »")
        }
    }

    /// Downloads files or whole folders into a local folder.
    func download(_ items: [DriveItem], to directory: URL) {
        Task {
            for item in items {
                if item.isFolder {
                    await downloadFolder(item, into: directory)
                } else {
                    enqueue(Transfer(direction: .download, name: item.name, size: item.size,
                                     localPath: directory.appendingPathComponent(item.name).path,
                                     remoteId: item.id, revisionId: item.revisionId, modified: item.modified))
                }
            }
        }
    }

    private func downloadFolder(_ folder: DriveItem, into directory: URL) async {
        guard let drive = model.drive else { return }
        let target = uniqueURL(directory.appendingPathComponent(folder.name, isDirectory: true))
        do {
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            let children = try await drive.children(of: folder.id)
            for child in children {
                if child.isFolder {
                    await downloadFolder(child, into: target)
                } else {
                    enqueue(Transfer(direction: .download, name: child.name, size: child.size,
                                     localPath: target.appendingPathComponent(child.name).path,
                                     remoteId: child.id, revisionId: child.revisionId, modified: child.modified))
                }
            }
        } catch {
            model.showToast("Impossible de télécharger « \(folder.name) »")
        }
    }

    // MARK: Control

    func pause(_ id: UUID) {
        guard let index = transfers.firstIndex(where: { $0.id == id }) else { return }
        if transfers[index].state == .running {
            Task {
                try? await uploads[id]?.pause()
                try? await downloads[id]?.pause()
            }
        }
        if transfers[index].state.isActive { transfers[index].state = .paused }
        save(force: true)
    }

    func resume(_ id: UUID) {
        guard let index = transfers.firstIndex(where: { $0.id == id }) else { return }
        if uploads[id] != nil || downloads[id] != nil {
            transfers[index].state = .running
            Task {
                try? await uploads[id]?.resume()
                try? await downloads[id]?.resume()
            }
        } else {
            transfers[index].state = .queued
        }
        save(force: true)
        pump()
    }

    func retry(_ id: UUID) {
        guard let index = transfers.firstIndex(where: { $0.id == id }) else { return }
        transfers[index].state = .queued
        transfers[index].bytesDone = 0
        pump()
    }

    func cancel(_ id: UUID) {
        guard let index = transfers.firstIndex(where: { $0.id == id }) else { return }
        transfers[index].state = .cancelled
        transfers[index].finishedAt = Date()
        Task {
            try? await uploads[id]?.cancel()
            try? await downloads[id]?.cancel()
        }
        tasks[id]?.cancel()
        save(force: true)
        pump()
    }

    func clearFinished() {
        transfers.removeAll { !$0.state.isActive }
        save(force: true)
    }

    func cancelAll(forget: Bool) {
        for transfer in transfers where transfer.state.isActive { cancel(transfer.id) }
        if forget {
            transfers = []
            SecureStore.remove("transfers")
        }
    }

    /// Strict lock: everything stops; queued work restarts after unlock.
    func suspendForLock() {
        for id in tasks.keys { tasks[id]?.cancel() }
        for index in transfers.indices where transfers[index].state == .running {
            transfers[index].state = .queued
            transfers[index].bytesDone = 0
        }
        uploads.removeAll()
        downloads.removeAll()
        tasks.removeAll()
        save(force: true)
    }

    private func pauseRunning() {
        for transfer in transfers where transfer.state == .running { pause(transfer.id) }
        for index in transfers.indices where transfers[index].state == .queued { transfers[index].state = .paused }
    }

    func resumeAll() {
        paused = false
        for index in transfers.indices where transfers[index].state == .paused { resume(transfers[index].id) }
    }

    // MARK: Engine

    private func pump() {
        guard !paused, model.drive != nil else { updateActivity(); return }
        let running = transfers.filter { $0.state == .running }.count
        var slots = maxParallel - running
        for index in transfers.indices where slots > 0 && transfers[index].state == .queued {
            transfers[index].state = .running
            slots -= 1
            start(transfers[index])
        }
        updateActivity()
    }

    /// Keeps the Mac from idle-sleeping while something is transferring (like Proton's app).
    private func updateActivity() {
        let busy = transfers.contains { $0.state == .running }
        if busy, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled],
                                                             reason: "Transferts MyNewProton")
        } else if !busy, let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
            speed = 0
        }
    }

    private func start(_ transfer: Transfer) {
        let id = transfer.id
        tasks[id] = Task { [weak self] in
            guard let self else { return }
            do {
                switch transfer.direction {
                case .upload: try await self.runUpload(transfer)
                case .download: try await self.runDownload(transfer)
                }
                self.finish(id, state: .done)
            } catch is CancellationError {
                // cancelled or suspended: state already set
            } catch {
                if let index = self.transfers.firstIndex(where: { $0.id == id }), self.transfers[index].state == .running {
                    self.finish(id, state: .failed(Self.describe(error)))
                }
            }
        }
    }

    private func finish(_ id: UUID, state: Transfer.State) {
        uploads[id] = nil
        downloads[id] = nil
        tasks[id] = nil
        guard let index = transfers.firstIndex(where: { $0.id == id }) else { return }
        if transfers[index].state == .cancelled { return }
        transfers[index].state = state
        transfers[index].finishedAt = Date()
        if state == .done { transfers[index].bytesDone = transfers[index].size }
        let finished = transfers[index]
        completion.removeValue(forKey: id)?(finished)
        if case .sync = finished.origin {} else if state == .done, finished.direction == .upload {
            model.notifyLocalChange(folders: [finished.remoteId])
        }
        // Keep the list short: the last 200 finished transfers.
        let finishedIds = transfers.filter { !$0.state.isActive }.map(\.id)
        if finishedIds.count > 200 {
            let drop = Set(finishedIds.prefix(finishedIds.count - 200))
            transfers.removeAll { drop.contains($0.id) }
        }
        save(force: true)
        pump()
    }

    private func progress(_ id: UUID, _ progress: FileOperationProgress) {
        guard let index = transfers.firstIndex(where: { $0.id == id }) else { return }
        if let done = progress.bytesCompleted { transfers[index].bytesDone = done }
        if let total = progress.bytesTotal, total > 0 { transfers[index].size = total }
        let now = Date()
        let total = transfers.filter { $0.state == .running }.reduce(Int64(0)) { $0 + $1.bytesDone }
        speedSamples.append((now, total))
        speedSamples.removeAll { now.timeIntervalSince($0.0) > 4 }
        if let first = speedSamples.first, now.timeIntervalSince(first.0) > 0.5 {
            speed = max(0, Double(total - first.1) / now.timeIntervalSince(first.0))
        }
        save(force: false)
    }

    private func save(force: Bool) {
        guard force || Date().timeIntervalSince(lastSave) > 5 else { return }
        lastSave = Date()
        SecureStore.save(transfers, as: "transfers")
    }

    // MARK: Upload / download

    private func runUpload(_ transfer: Transfer) async throws {
        guard let drive = model.drive else { throw CancellationError() }
        let url = URL(fileURLWithPath: transfer.localPath)
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let size = Int64(values.fileSize ?? 0)
        let modified = sdkTimestamp(values.contentModificationDate ?? Date())
        let thumbnails = await Self.thumbnails(for: url)
        let id = transfer.id
        let onProgress: ProgressCallback = { [weak self] value in Task { @MainActor in self?.progress(id, value) } }

        let operation: UploadOperation
        if let revision = transfer.revisionId.flatMap(SDKRevisionUid.init(sdkCompatibleIdentifier:)) {
            operation = try await drive.client.uploadNewRevisionOperation(
                currentActiveRevisionUid: revision, fileURL: url, fileSize: size, modificationTime: modified,
                thumbnails: thumbnails, cancellationToken: UUID(), progressCallback: onProgress)
        } else {
            guard let parent = SDKNodeUid(sdkCompatibleIdentifier: transfer.remoteId) else { throw DriveFailure(message: "Dossier de destination inconnu") }
            var name = transfer.name
            if case .user = transfer.origin {
                name = await drive.availableName(name, in: transfer.remoteId, isFolder: false)
            }
            let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
            operation = try await drive.client.uploadFileOperation(
                parentFolderUid: parent, name: name, url: url, fileSize: size, modificationTime: modified,
                mediaType: mime, thumbnails: thumbnails, overrideExistingDraft: true,
                cancellationToken: UUID(), progressCallback: onProgress)
        }
        uploads[id] = operation
        if transfers.first(where: { $0.id == id })?.state == .paused { try? await operation.pause() }
        let result = try await drive.client.startUpload(operation: operation, onRetriableErrorReceived: { _ in })
        if let index = transfers.firstIndex(where: { $0.id == id }) {
            transfers[index].resultNodeId = result.nodeUid.sdkCompatibleIdentifier
            transfers[index].resultRevisionId = result.revisionUid.sdkCompatibleIdentifier
        }
    }

    private func runDownload(_ transfer: Transfer) async throws {
        guard let drive = model.drive else { throw CancellationError() }
        var revisionId = transfer.revisionId
        if revisionId == nil { revisionId = try await drive.item(transfer.remoteId)?.revisionId }
        guard let revision = revisionId.flatMap(SDKRevisionUid.init(sdkCompatibleIdentifier:)) else {
            throw DriveFailure(message: "Fichier introuvable sur le Drive")
        }
        let id = transfer.id
        // Decrypted bytes first land in the private scratch folder, then move into place.
        let partial = Config.scratchDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: partial) }
        let operation = try await drive.client.downloadFileOperation(
            revisionUid: revision, destinationUrl: partial, cancellationToken: UUID(),
            progressCallback: { [weak self] value in Task { @MainActor in self?.progress(id, value) } })
        downloads[id] = operation
        if transfers.first(where: { $0.id == id })?.state == .paused { try? await operation.pause() }
        if let issue = try await operation.awaitDownloadWithResilience(operationalResilience: BasicOperationalResilience.default,
                                                                       onRetriableErrorReceived: { _ in }) {
            Log.error("Téléchargement : vérification d'intégrité incomplète")
            _ = issue
        }
        var destination = URL(fileURLWithPath: transfer.localPath)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: destination.path) {
            if transfer.conflictPolicy == .replace {
                try FileManager.default.removeItem(at: destination)
            } else {
                destination = uniqueURL(destination)
            }
        }
        try FileManager.default.moveItem(at: partial, to: destination)
        if let modified = transfer.modified {
            try? FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: destination.path)
        }
        if let index = transfers.firstIndex(where: { $0.id == id }) { transfers[index].localPath = destination.path }
    }

    // MARK: Helpers

    static func describe(_ error: Error) -> String {
        if let error = error as? ProtonDriveSDKError { return error.localizedDescription }
        if let error = error as? URLError {
            switch error.code {
            case .notConnectedToInternet, .networkConnectionLost: return "Pas de connexion Internet"
            case .timedOut: return "Délai dépassé"
            default: return "Erreur réseau"
            }
        }
        return error.localizedDescription
    }

    /// JPEG thumbnail (≤ 512 px, < 60 KB), made locally with Quick Look, for images, videos and PDFs.
    nonisolated static func thumbnails(for url: URL) async -> [ThumbnailData] {
        guard let type = UTType(filenameExtension: url.pathExtension),
              type.conforms(to: .image) || type.conforms(to: .movie) || type.conforms(to: .pdf) else { return [] }
        let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 512, height: 512), scale: 1,
                                                   representationTypes: .thumbnail)
        guard let representation = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request) else { return [] }
        let image = representation.cgImage
        let bitmap = NSBitmapImageRep(cgImage: image)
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

/// "photo.jpg" → "photo 2.jpg" when the name is taken, like the Finder.
func uniqueURL(_ url: URL) -> URL {
    guard FileManager.default.fileExists(atPath: url.path) else { return url }
    let ext = url.pathExtension
    let base = url.deletingPathExtension().lastPathComponent
    let dir = url.deletingLastPathComponent()
    var counter = 2
    while true {
        let name = ext.isEmpty ? "\(base) \(counter)" : "\(base) \(counter).\(ext)"
        let candidate = dir.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        counter += 1
    }
}

extension Int {
    var nonZero: Int? { self == 0 ? nil : self }
}
