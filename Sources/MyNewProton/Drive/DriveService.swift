import Foundation
import ProtonDriveSDK

/// One file or folder as the UI sees it.
struct DriveItem: Identifiable, Hashable, Sendable {
    let id: String                 // SDK node uid
    let parentId: String?
    let name: String
    let isFolder: Bool
    let size: Int64
    let modified: Date
    let mediaType: String
    let revisionId: String?        // active revision (files)
    let hasThumbnail: Bool
    let isShared: Bool
    let trashed: Date?
    let scopeId: String            // event scope of the tree it belongs to
    let sharedBy: String?

    var uid: SDKNodeUid? { SDKNodeUid(sdkCompatibleIdentifier: id) }
    var revisionUid: SDKRevisionUid? { revisionId.flatMap { SDKRevisionUid(sdkCompatibleIdentifier: $0) } }
    var fileExtension: String { (name as NSString).pathExtension.lowercased() }

    static func == (lhs: DriveItem, rhs: DriveItem) -> Bool {
        lhs.id == rhs.id && lhs.name == rhs.name && lhs.revisionId == rhs.revisionId && lhs.parentId == rhs.parentId
            && lhs.trashed == rhs.trashed && lhs.isShared == rhs.isShared
    }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

struct DriveDevice: Identifiable, Sendable {
    let id: String
    let name: String
    let rootFolderId: String
    let lastSync: Date?
}

struct DriveFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private let isoParser: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime]
    return f
}()

/// ISO 8601 with seconds and offset, the format the SDK requires for modification times.
func sdkTimestamp(_ date: Date) -> String {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime]
    f.timeZone = TimeZone.current
    return f.string(from: date)
}

extension DriveItem {
    init?(node: DriveNode) {
        switch node {
        case .folder(let folder):
            guard let name = try? folder.name.get() else { return nil }
            self.init(id: folder.uid.sdkCompatibleIdentifier, parentId: folder.parentUid?.sdkCompatibleIdentifier,
                      name: name, isFolder: true, size: 0, modified: Date(timeIntervalSince1970: folder.creationTime),
                      mediaType: "folder", revisionId: nil, hasThumbnail: false, isShared: folder.isShared,
                      trashed: folder.trashTime.map { Date(timeIntervalSince1970: $0) }, scopeId: folder.treeEventScopeId,
                      sharedBy: folder.membership?.sharedBy.emailAddress)
        case .file(let file):
            guard let name = try? file.name.get() else { return nil }
            let revision = file.activeRevision
            let modified = revision.claimedModificationTime.flatMap { isoParser.date(from: $0) }
                ?? Date(timeIntervalSince1970: revision.creationTime)
            self.init(id: file.uid.sdkCompatibleIdentifier, parentId: file.parentUid?.sdkCompatibleIdentifier,
                      name: name, isFolder: false, size: revision.claimedSize ?? revision.storageSize, modified: modified,
                      mediaType: file.mediaType, revisionId: revision.uid.sdkCompatibleIdentifier,
                      hasThumbnail: revision.thumbnails.contains { $0.type == .thumbnail },
                      isShared: file.isShared, trashed: file.trashTime.map { Date(timeIntervalSince1970: $0) },
                      scopeId: file.treeEventScopeId, sharedBy: file.membership?.sharedBy.emailAddress)
        case .photo(let photo):
            guard let name = try? photo.name.get() else { return nil }
            let revision = photo.activeRevision
            self.init(id: photo.uid.sdkCompatibleIdentifier, parentId: photo.parentUid?.sdkCompatibleIdentifier,
                      name: name, isFolder: false, size: revision.claimedSize ?? revision.storageSize,
                      modified: Date(timeIntervalSince1970: photo.captureTime), mediaType: photo.mediaType,
                      revisionId: revision.uid.sdkCompatibleIdentifier,
                      hasThumbnail: revision.thumbnails.contains { $0.type == .thumbnail }, isShared: photo.isShared,
                      trashed: photo.trashTime.map { Date(timeIntervalSince1970: $0) }, scopeId: photo.treeEventScopeId,
                      sharedBy: nil)
        case .album:
            return nil
        }
    }
}

/// Collects values from the SDK's callback-based enumerations.
private final class Collector<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []
    private(set) var firstError: Error?
    func add(_ item: T) { lock.lock(); items.append(item); lock.unlock() }
    func fail(_ error: Error) { lock.lock(); if firstError == nil { firstError = error }; lock.unlock() }
    var values: [T] { lock.lock(); defer { lock.unlock() }; return items }
}

/// Wraps the SDK client with the operations the app needs.
final class DriveService: @unchecked Sendable {
    let client: ProtonDriveClient
    let keyring: AccountKeyring
    private(set) var rootFolder: DriveItem!

    private let thumbnailCache = NSCache<NSString, NSData>()

    private init(client: ProtonDriveClient, keyring: AccountKeyring) {
        self.client = client
        self.keyring = keyring
        thumbnailCache.totalCostLimit = 64 * 1024 * 1024
    }

    static func start(keyring: AccountKeyring) async throws -> DriveService {
        // Nothing is stored outside memory by the SDK: no second-level cache, no search index on disk.
        let configuration = ProtonDriveClientConfiguration(baseURL: Config.apiBase.absoluteString,
                                                           clientUID: ClientIdentity.uid)
        let client = try await ProtonDriveClient(
            configuration: configuration,
            httpClient: DriveHttpClient(),
            accountClient: keyring,
            logCallback: { event in
                // SDK logs can contain names: only errors' categories are kept, and only if diagnostics are on.
                if event.level == .error { Log.error("SDK : \(event.category)") }
            },
            recordMetricEventCallback: { _ in /* No telemetry: SDK metrics are dropped here. */ },
            featureFlagProviderCallback: { _, reply in reply(false) })
        let service = DriveService(client: client, keyring: keyring)
        let root = try await client.getMyFilesRootFolder(cancellationToken: UUID())
        guard let item = DriveItem(node: .folder(root)) else { throw DriveFailure(message: "Dossier racine illisible") }
        service.rootFolder = item
        return service
    }

    // MARK: Listing

    func nodes(_ uids: [SDKNodeUid]) async throws -> [DriveItem] {
        guard !uids.isEmpty else { return [] }
        var result: [DriveItem] = []
        for start in stride(from: 0, to: uids.count, by: 150) {
            let batch = Array(uids[start..<min(start + 150, uids.count)])
            let collector = Collector<DriveItem>()
            try await client.enumerateNodes(nodeUids: batch, cancellationToken: UUID()) { result in
                switch result {
                case .success(let node): if let item = DriveItem(node: node) { collector.add(item) }
                case .failure(let error): collector.fail(error)
                }
            }
            result += collector.values
        }
        return result
    }

    func item(_ id: String) async throws -> DriveItem? {
        guard let uid = SDKNodeUid(sdkCompatibleIdentifier: id),
              let node = try await client.getNode(nodeUid: uid, cancellationToken: UUID()) else { return nil }
        return DriveItem(node: node)
    }

    /// Children of a folder; `includeTrashed` also returns those marked as trashed (the contents
    /// of a folder sent to the trash).
    func children(of folderId: String, includeTrashed: Bool = false) async throws -> [DriveItem] {
        guard let uid = SDKNodeUid(sdkCompatibleIdentifier: folderId) else { return [] }
        let uids = Collector<SDKNodeUid>()
        try await client.enumerateFolderChildrenNodeUids(folderUid: uid, cancellationToken: UUID()) { result in
            switch result {
            case .success(let child): uids.add(child)
            case .failure(let error): uids.fail(error)
            }
        }
        if let error = uids.firstError, uids.values.isEmpty { throw error }
        let items = try await nodes(uids.values)
        return includeTrashed ? items : items.filter { $0.trashed == nil }
    }

    func trashItems() async throws -> [DriveItem] {
        let uids = Collector<SDKNodeUid>()
        try await client.enumerateTrashNodeUids(cancellationToken: UUID()) { result in
            if case .success(let uid) = result { uids.add(uid) }
        }
        return try await nodes(uids.values)
    }

    func sharedWithMe() async throws -> [DriveItem] {
        let uids = Collector<SDKNodeUid>()
        try await client.enumerateSharedWithMeNodeUids(cancellationToken: UUID()) { result in
            if case .success(let uid) = result { uids.add(uid) }
        }
        return try await nodes(uids.values).filter { $0.trashed == nil }
    }

    func sharedByMe() async throws -> [DriveItem] {
        let uids = Collector<SDKNodeUid>()
        try await client.enumerateSharedNodeUids(cancellationToken: UUID()) { result in
            if case .success(let uid) = result { uids.add(uid) }
        }
        return try await nodes(uids.values).filter { $0.trashed == nil }
    }

    func devices() async throws -> [DriveDevice] {
        let collector = Collector<DriveDevice>()
        try await client.enumerateDevices(cancellationToken: UUID()) { result in
            if case .success(let device) = result {
                collector.add(DriveDevice(id: device.uid.sdkCompatibleIdentifier,
                                          name: (try? device.name.get()) ?? "Ordinateur",
                                          rootFolderId: device.rootFolderUid.sdkCompatibleIdentifier,
                                          lastSync: device.lastSyncTime.map { Date(timeIntervalSince1970: $0) }))
            }
        }
        return collector.values
    }

    // MARK: Thumbnails

    func thumbnails(for items: [DriveItem]) async -> [String: Data] {
        var found: [String: Data] = [:]
        var missing: [SDKRevisionUid] = []
        var byRevision: [String: String] = [:]
        for item in items where item.hasThumbnail {
            guard let revision = item.revisionId, let uid = item.revisionUid else { continue }
            if let cached = thumbnailCache.object(forKey: revision as NSString) {
                found[item.id] = cached as Data
            } else {
                missing.append(uid)
                byRevision[revision] = item.id
            }
        }
        guard !missing.isEmpty else { return found }
        let collector = Collector<(String, Data)>()
        do {
            try await client.downloadThumbnails(revisionUids: missing, type: .thumbnail, cancellationToken: UUID()) { result in
                if case .success(let value?) = result, case .success(let data) = value.result {
                    collector.add((value.revisionUid.sdkCompatibleIdentifier, data))
                }
            }
        } catch {
            Log.error("Vignettes : échec")
        }
        for (revision, data) in collector.values {
            thumbnailCache.setObject(data as NSData, forKey: revision as NSString, cost: data.count)
            if let id = byRevision[revision] { found[id] = data }
        }
        return found
    }

    // MARK: Changes

    func createFolder(named name: String, in parentId: String) async throws -> DriveItem {
        guard let parent = SDKNodeUid(sdkCompatibleIdentifier: parentId) else { throw DriveFailure(message: "Dossier inconnu") }
        let folder = try await client.createFolder(parentFolderUid: parent, folderName: name,
                                                   lastModificationTime: sdkTimestamp(Date()), cancellationToken: UUID())
        guard let item = DriveItem(node: .folder(folder)) else { throw DriveFailure(message: "Dossier créé mais illisible") }
        return item
    }

    func availableName(_ name: String, in parentId: String, isFolder: Bool) async -> String {
        guard let parent = SDKNodeUid(sdkCompatibleIdentifier: parentId) else { return name }
        return (try? await client.getAvailableName(parentFolderUid: parent, name: name,
                                                   target: isFolder ? .folder : .file, cancellationToken: UUID())) ?? name
    }

    /// Moves and/or renames items. A rename is a move within the same folder.
    func move(_ items: [DriveItem], to targetId: String, renamingTo newName: String? = nil) async throws {
        guard let target = SDKNodeUid(sdkCompatibleIdentifier: targetId) else { return }
        let moves: [NodeMoveItem] = items.compactMap { item in
            guard let uid = item.uid, let parent = item.parentId.flatMap(SDKNodeUid.init(sdkCompatibleIdentifier:)) else { return nil }
            return NodeMoveItem(nodeUid: uid, currentParentUid: parent, currentName: item.name,
                                targetName: newName ?? item.name, newMediaType: nil)
        }
        let failures = Collector<Error>()
        try await client.moveNodes(items: moves, targetParentFolderUid: target, cancellationToken: UUID()) { result in
            switch result {
            case .success(let r): if let error = r.error { failures.add(error) }
            case .failure(let error): failures.add(error)
            }
        }
        if let error = failures.values.first { throw error }
    }

    func rename(_ item: DriveItem, to name: String) async throws {
        guard let parent = item.parentId else { throw DriveFailure(message: "Impossible de renommer la racine") }
        try await move([item], to: parent, renamingTo: name)
    }

    private func perform(_ items: [DriveItem],
                         _ operation: ([SDKNodeUid], UUID, @escaping NodeResultCallback) async throws -> Void) async throws {
        let failures = Collector<Error>()
        try await operation(items.compactMap(\.uid), UUID()) { result in
            switch result {
            case .success(let r): if let error = r.error { failures.add(error) }
            case .failure(let error): failures.add(error)
            }
        }
        if let error = failures.values.first { throw error }
    }

    func trash(_ items: [DriveItem]) async throws {
        try await perform(items) { try await self.client.trash(nodes: $0, cancellationToken: $1, onNodeResult: $2) }
    }

    func restore(_ items: [DriveItem]) async throws {
        try await perform(items) { try await self.client.restore(nodes: $0, cancellationToken: $1, onNodeResult: $2) }
    }

    func deletePermanently(_ items: [DriveItem]) async throws {
        try await perform(items) { try await self.client.delete(nodes: $0, cancellationToken: $1, onNodeResult: $2) }
    }

    func emptyTrash() async throws {
        try await client.emptyTrash(cancellationToken: UUID())
    }

    // MARK: Events

    /// Reads the events of a tree since `cursor` (nil: start from now).
    func events(scope: String, cursor: String?) async throws -> (events: [SDKDriveEvent], cursor: String?) {
        let collector = Collector<SDKDriveEvent>()
        try await client.enumerateEvents(treeEventScopeId: scope, cursor: cursor, cancellationToken: UUID()) { result in
            switch result {
            case .success(let event): collector.add(event)
            case .failure(let error): collector.fail(error)
            }
        }
        if let error = collector.firstError, collector.values.isEmpty { throw error }
        return (collector.values, collector.values.last?.eventId ?? cursor)
    }
}

/// A random identifier for this installation, sent to the SDK as `clientUID`
/// (it lets Proton tell this app's drafts apart). Not linked to the Mac.
enum ClientIdentity {
    static var uid: String {
        if let data = Keychain.read("client-uid"), let value = String(data: data, encoding: .utf8) { return value }
        let value = "mynewproton-" + UUID().uuidString.lowercased()
        Keychain.write("client-uid", Data(value.utf8))
        return value
    }
}
