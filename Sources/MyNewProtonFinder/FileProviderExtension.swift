import FileProvider
import Foundation
import ProtonDriveSDK
import UniformTypeIdentifiers

// The Finder extension: "MyNewProton" under Locations in the Finder, backed by
// "Mes fichiers" on the Drive. macOS keeps a local copy of what is opened and
// syncs changes back through the methods below. It runs in its own sandboxed
// process, with its own session (handed over by the app) and its own keys in memory.

// MARK: - Session

actor ExtensionSession {
    static let shared = ExtensionSession()
    private var drive: DriveService?
    private var starting: Task<DriveService, Error>?

    func service() async throws -> DriveService {
        if let drive { return drive }
        if let starting { return try await starting.value }
        guard let stored = SessionVault.load() else { throw NSFileProviderError(.notAuthenticated) }
        let task = Task { () throws -> DriveService in
            await ApiClient.shared.configure(
                tokens: stored.tokens,
                onTokensChanged: { SessionVault.updateTokens($0) },
                onSessionLost: {
                    SessionVault.delete()
                    Task { await ExtensionSession.shared.reset() }
                },
                storedTokens: {
                    // Bypasses the in-memory copy: another process may have saved newer tokens.
                    Keychain.retry()
                    return SessionVault.load()?.tokens
                })
            let (keyring, _) = try await AccountKeyring.load(keyPassword: stored.keyPassword)
            return try await DriveService.start(keyring: keyring)
        }
        starting = task
        do {
            let service = try await task.value
            drive = service
            starting = nil
            return service
        } catch {
            starting = nil
            throw error
        }
    }

    func reset() {
        drive = nil
        starting = nil
    }
}

// MARK: - Index

/// Parent of each item macOS was told about (opaque node ids only, stored encrypted).
/// macOS does not remove the contents of a folder deleted on the Drive by itself: each
/// descendant must be reported, and the Drive's events only name the folder.
actor ItemIndex {
    static let shared = ItemIndex()
    private var parents: [String: String] = SecureStore.load([String: String].self, from: "finder-index") ?? [:]

    func record(_ items: [DriveItem]) {
        var changed = false
        for item in items {
            if let parent = item.parentId, parents[item.id] != parent {
                parents[item.id] = parent
                changed = true
            }
        }
        if changed { save() }
    }

    /// The items and everything below them that the index knows of.
    func withDescendants(_ ids: Set<String>) -> Set<String> {
        var children: [String: [String]] = [:]
        for (child, parent) in parents { children[parent, default: []].append(child) }
        var result = ids
        var queue = Array(ids)
        while let id = queue.popLast() {
            for child in children[id] ?? [] where !result.contains(child) {
                result.insert(child)
                queue.append(child)
            }
        }
        return result
    }

    func remove(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        for id in ids { parents.removeValue(forKey: id) }
        save()
    }

    func reset() {
        parents = [:]
        SecureStore.remove("finder-index")
    }

    private func save() { SecureStore.save(parents, as: "finder-index") }
}

// MARK: - Items on disk

/// Reads macOS's list of the items of this location present on the disk (identifier and parent).
private final class MaterializedReader: NSObject, NSFileProviderEnumerationObserver, @unchecked Sendable {
    private var pairs: [(String, String)] = []
    private var continuation: CheckedContinuation<[(String, String)], Never>?
    private let enumerator: NSFileProviderEnumerator

    init(_ enumerator: NSFileProviderEnumerator) { self.enumerator = enumerator }

    func read() async -> [(String, String)] {
        await withCheckedContinuation { done in
            continuation = done
            enumerator.enumerateItems(for: self, startingAt: NSFileProviderPage(NSFileProviderPage.initialPageSortedByName as Data))
        }
    }

    func didEnumerate(_ updatedItems: [NSFileProviderItemProtocol]) {
        for item in updatedItems { pairs.append((item.itemIdentifier.rawValue, item.parentItemIdentifier.rawValue)) }
    }

    func finishEnumerating(upTo nextPage: NSFileProviderPage?) {
        if let nextPage {
            enumerator.enumerateItems(for: self, startingAt: nextPage)
        } else {
            finish()
        }
    }

    func finishEnumeratingWithError(_ error: Error) { finish() }

    private func finish() {
        enumerator.invalidate()
        continuation?.resume(returning: pairs)
        continuation = nil
    }
}

/// `ids` plus every item on the disk below them.
private func withLocalDescendants(_ ids: Set<String>, domain: NSFileProviderDomain) async -> Set<String> {
    guard !ids.isEmpty, let manager = NSFileProviderManager(for: domain) else { return ids }
    let pairs = await MaterializedReader(manager.enumeratorForMaterializedItems()).read()
    var children: [String: [String]] = [:]
    for (child, parent) in pairs { children[parent, default: []].append(child) }
    var result = ids
    var queue = Array(ids)
    while let id = queue.popLast() {
        for child in children[id] ?? [] where !result.contains(child) {
            result.insert(child)
            queue.append(child)
        }
    }
    return result
}

// MARK: - Helpers

private func driveId(_ identifier: NSFileProviderItemIdentifier, _ drive: DriveService) -> String? {
    switch identifier {
    case .rootContainer: return drive.rootFolder.id
    case .trashContainer, .workingSet: return nil
    default: return identifier.rawValue
    }
}

private func providerError(_ error: Error) -> Error {
    if error is NSFileProviderError { return error }
    if let api = error as? ApiError, api.status == 401 { return NSFileProviderError(.notAuthenticated) }
    if let url = error as? URLError {
        switch url.code {
        case .notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotConnectToHost, .cannotFindHost:
            return NSFileProviderError(.serverUnreachable)
        default: break
        }
    }
    if let cocoa = error as NSError?, cocoa.domain == NSCocoaErrorDomain { return cocoa }
    Log.error("Finder : \(type(of: error))")
    // macOS only understands its own error types; the system retries later.
    return NSFileProviderError(.cannotSynchronize)
}

final class ProviderItem: NSObject, NSFileProviderItem {
    let item: DriveItem
    private let rootId: String

    init(_ item: DriveItem, rootId: String) {
        self.item = item
        self.rootId = rootId
    }

    var itemIdentifier: NSFileProviderItemIdentifier {
        item.id == rootId ? .rootContainer : NSFileProviderItemIdentifier(item.id)
    }
    var parentItemIdentifier: NSFileProviderItemIdentifier {
        guard let parent = item.parentId, parent != rootId, item.id != rootId else { return .rootContainer }
        return NSFileProviderItemIdentifier(parent)
    }
    var filename: String { item.id == rootId ? "MyNewProton" : item.name }
    var contentType: UTType {
        item.isFolder ? .folder : (UTType(filenameExtension: item.fileExtension) ?? .data)
    }
    var documentSize: NSNumber? { item.isFolder ? nil : NSNumber(value: item.size) }
    var contentModificationDate: Date? { item.modified }
    var capabilities: NSFileProviderItemCapabilities {
        if item.id == rootId { return [.allowsReading, .allowsContentEnumerating, .allowsAddingSubItems] }
        if item.isFolder {
            return [.allowsReading, .allowsContentEnumerating, .allowsAddingSubItems, .allowsRenaming, .allowsReparenting, .allowsDeleting]
        }
        return [.allowsReading, .allowsWriting, .allowsRenaming, .allowsReparenting, .allowsDeleting, .allowsEvicting]
    }
    var itemVersion: NSFileProviderItemVersion {
        let content = item.isFolder ? "dossier" : (item.revisionId ?? "")
        let metadata = "\(item.name)|\(item.parentId ?? "")|\(Int(item.modified.timeIntervalSince1970))|\(item.size)"
        return NSFileProviderItemVersion(contentVersion: Data(content.utf8), metadataVersion: Data(metadata.utf8))
    }
}

// MARK: - Enumeration

final class FolderEnumerator: NSObject, NSFileProviderEnumerator {
    private let container: NSFileProviderItemIdentifier
    private let domain: NSFileProviderDomain

    init(container: NSFileProviderItemIdentifier, domain: NSFileProviderDomain) {
        self.container = container
        self.domain = domain
    }

    func invalidate() {}

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        let container = container
        Task {
            do {
                let drive = try await ExtensionSession.shared.service()
                guard let id = driveId(container, drive) else {
                    observer.finishEnumerating(upTo: nil)
                    return
                }
                let rootId = drive.rootFolder.id
                // A folder in the Drive's trash has no contents here (its children are not
                // marked as trashed themselves).
                if id != rootId, (try await drive.item(id))?.trashed != nil {
                    throw NSFileProviderError(.noSuchItem)
                }
                let children = try await drive.children(of: id)
                await ItemIndex.shared.record(children)
                observer.didEnumerate(children.map { ProviderItem($0, rootId: rootId) })
                observer.finishEnumerating(upTo: nil)
            } catch {
                observer.finishEnumeratingWithError(providerError(error))
            }
        }
    }

    /// Remote changes come from the Drive's event stream; the sync anchor is the event cursor.
    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        guard container == .workingSet else {
            observer.finishEnumeratingChanges(upTo: anchor, moreComing: false)
            return
        }
        let domain = domain
        Task {
            do {
                let drive = try await ExtensionSession.shared.service()
                let rootId = drive.rootFolder.id
                // An empty anchor dates from before the extension had a session: start over.
                guard let cursor = String(data: anchor.rawValue, encoding: .utf8), !cursor.isEmpty else {
                    observer.finishEnumeratingWithError(NSFileProviderError(.syncAnchorExpired))
                    return
                }
                let result = try await drive.events(scope: drive.rootFolder.scopeId, cursor: cursor)
                var updated: [SDKNodeUid] = []
                var deleted: [NSFileProviderItemIdentifier] = []
                for event in result.events {
                    switch event.kind {
                    case .nodeUpdated(let node, _, let trashed, _):
                        if trashed {
                            deleted.append(NSFileProviderItemIdentifier(node.sdkCompatibleIdentifier))
                        } else {
                            updated.append(node)
                        }
                    case .nodeDeleted(let node, _):
                        deleted.append(NSFileProviderItemIdentifier(node.sdkCompatibleIdentifier))
                    case .continuityLost, .scopeAccessLost:
                        observer.finishEnumeratingWithError(NSFileProviderError(.syncAnchorExpired))
                        return
                    case .sharedWithMeUpdated, .cursorAdvanced:
                        break
                    }
                }
                var items = try await drive.nodes(updated).filter { $0.id != rootId }
                // An item inside a folder deleted in this same batch is deleted too: reporting
                // it as updated would make macOS keep it and refuse to remove the folder.
                var gone = Set(deleted.map(\.rawValue)).union(items.filter { $0.trashed != nil }.map(\.id))
                var changed = true
                while changed {
                    changed = false
                    for item in items where !gone.contains(item.id) {
                        if let parent = item.parentId, gone.contains(parent) {
                            gone.insert(item.id)
                            changed = true
                        }
                    }
                }
                // Folders moved to the Drive's trash: their contents, as the Drive still lists them.
                var queue = items.filter { $0.trashed != nil && $0.isFolder }.map(\.id)
                while let folder = queue.popLast(), gone.count < 20_000 {
                    for child in (try? await drive.children(of: folder, includeTrashed: true)) ?? [] where !gone.contains(child.id) {
                        gone.insert(child.id)
                        if child.isFolder { queue.append(child.id) }
                    }
                }
                gone = await ItemIndex.shared.withDescendants(gone)
                gone = await withLocalDescendants(gone, domain: domain)
                items.removeAll { gone.contains($0.id) }
                await ItemIndex.shared.record(items)
                await ItemIndex.shared.remove(gone)
                let deletedIds = gone.subtracting([rootId]).map { NSFileProviderItemIdentifier($0) }
                if !items.isEmpty { observer.didUpdate(items.map { ProviderItem($0, rootId: rootId) }) }
                if !deletedIds.isEmpty { observer.didDeleteItems(withIdentifiers: Array(deletedIds)) }
                let next = result.cursor ?? cursor
                observer.finishEnumeratingChanges(upTo: NSFileProviderSyncAnchor(Data(next.utf8)), moreComing: false)
            } catch {
                observer.finishEnumeratingWithError(providerError(error))
            }
        }
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        Task {
            guard let drive = try? await ExtensionSession.shared.service(),
                  let cursor = try? await drive.events(scope: drive.rootFolder.scopeId, cursor: nil).cursor, !cursor.isEmpty else {
                completionHandler(nil)
                return
            }
            completionHandler(NSFileProviderSyncAnchor(Data(cursor.utf8)))
        }
    }
}

// MARK: - Extension

final class FileProviderExtension: NSObject, NSFileProviderReplicatedExtension, NSFileProviderThumbnailing, NSFileProviderServicing {
    private let domain: NSFileProviderDomain

    required init(domain: NSFileProviderDomain) {
        self.domain = domain
        super.init()
    }

    func invalidate() {}

    private func run(_ progress: Progress, _ body: @escaping @Sendable () async -> Void) -> Progress {
        Task {
            await body()
            progress.completedUnitCount = progress.totalUnitCount
        }
        return progress
    }

    func item(for identifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest,
              completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void) -> Progress {
        run(Progress(totalUnitCount: 1)) {
            do {
                let drive = try await ExtensionSession.shared.service()
                guard let id = driveId(identifier, drive), let item = try await drive.item(id), item.trashed == nil else {
                    throw NSFileProviderError(.noSuchItem)
                }
                if let parent = item.parentId, parent != drive.rootFolder.id, (try await drive.item(parent))?.trashed != nil {
                    throw NSFileProviderError(.noSuchItem)
                }
                completionHandler(ProviderItem(item, rootId: drive.rootFolder.id), nil)
            } catch {
                completionHandler(nil, providerError(error))
            }
        }
    }

    func fetchContents(for itemIdentifier: NSFileProviderItemIdentifier, version requestedVersion: NSFileProviderItemVersion?,
                       request: NSFileProviderRequest,
                       completionHandler: @escaping (URL?, NSFileProviderItem?, Error?) -> Void) -> Progress {
        let progress = Progress(totalUnitCount: 100)
        let domain = domain
        return run(progress) {
            do {
                let drive = try await ExtensionSession.shared.service()
                guard let id = driveId(itemIdentifier, drive), let item = try await drive.item(id), !item.isFolder else {
                    throw NSFileProviderError(.noSuchItem)
                }
                let folder = (try? NSFileProviderManager(for: domain)?.temporaryDirectoryURL()) ?? FileManager.default.temporaryDirectory
                let file = folder.appendingPathComponent(UUID().uuidString)
                try await drive.downloadFile(item, to: file) { value in
                    progress.completedUnitCount = min(99, Int64(value.fractionCompleted * 100))
                }
                completionHandler(file, ProviderItem(item, rootId: drive.rootFolder.id), nil)
            } catch {
                completionHandler(nil, nil, providerError(error))
            }
        }
    }

    func createItem(basedOn itemTemplate: NSFileProviderItem, fields: NSFileProviderItemFields, contents url: URL?,
                    options: NSFileProviderCreateItemOptions = [], request: NSFileProviderRequest,
                    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        let template = TemplateInfo(itemTemplate)
        return run(Progress(totalUnitCount: 1)) {
            do {
                let drive = try await ExtensionSession.shared.service()
                let rootId = drive.rootFolder.id
                guard let parentId = driveId(template.parent, drive) else { throw NSFileProviderError(.noSuchItem) }
                let existing = try await drive.children(of: parentId).first { $0.name == template.name }

                if template.isFolder {
                    if let existing, existing.isFolder {
                        completionHandler(ProviderItem(existing, rootId: rootId), [], false, nil)
                        return
                    }
                    if existing != nil { throw NSFileProviderError(.filenameCollision) }
                    let folder = try await drive.createFolder(named: template.name, in: parentId)
                    await ItemIndex.shared.record([folder])
                    completionHandler(ProviderItem(folder, rootId: rootId), [], false, nil)
                    return
                }
                guard !template.isSymlink, let url else {
                    // Links and aliases are not something the Drive stores.
                    throw NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError)
                }
                var revision: String?
                if let existing {
                    guard !existing.isFolder, options.contains(.mayAlreadyExist) else { throw NSFileProviderError(.filenameCollision) }
                    revision = existing.revisionId
                }
                let nodeId = try await drive.uploadFile(at: url, name: template.name, to: parentId, replacing: revision)
                guard let created = try await drive.item(nodeId) else { throw NSFileProviderError(.noSuchItem) }
                await ItemIndex.shared.record([created])
                completionHandler(ProviderItem(created, rootId: rootId), [], false, nil)
            } catch {
                completionHandler(nil, [], false, providerError(error))
            }
        }
    }

    func modifyItem(_ item: NSFileProviderItem, baseVersion version: NSFileProviderItemVersion, changedFields: NSFileProviderItemFields,
                    contents newContents: URL?, options: NSFileProviderModifyItemOptions = [], request: NSFileProviderRequest,
                    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        let template = TemplateInfo(item)
        return run(Progress(totalUnitCount: 1)) {
            do {
                let drive = try await ExtensionSession.shared.service()
                let rootId = drive.rootFolder.id
                guard let id = driveId(template.identifier, drive), var current = try await drive.item(id) else {
                    throw NSFileProviderError(.noSuchItem)
                }
                if changedFields.contains(.contents), let newContents, !current.isFolder {
                    // A new revision; the Drive keeps the previous ones in the file's history.
                    _ = try await drive.uploadFile(at: newContents, name: current.name, to: current.parentId ?? rootId,
                                                   replacing: current.revisionId)
                }
                if changedFields.contains(.filename) || changedFields.contains(.parentItemIdentifier), id != rootId {
                    guard let parentId = driveId(template.parent, drive) else { throw NSFileProviderError(.noSuchItem) }
                    if parentId != current.parentId {
                        try await drive.move([current], to: parentId, renamingTo: template.name != current.name ? template.name : nil)
                    } else if template.name != current.name {
                        try await drive.rename(current, to: template.name)
                    }
                }
                current = try await drive.item(id) ?? current
                await ItemIndex.shared.record([current])
                completionHandler(ProviderItem(current, rootId: rootId), [], false, nil)
            } catch {
                completionHandler(nil, [], false, providerError(error))
            }
        }
    }

    /// A deletion in the Finder sends the item to the Drive's trash, where it can be restored.
    func deleteItem(identifier: NSFileProviderItemIdentifier, baseVersion version: NSFileProviderItemVersion,
                    options: NSFileProviderDeleteItemOptions = [], request: NSFileProviderRequest,
                    completionHandler: @escaping (Error?) -> Void) -> Progress {
        run(Progress(totalUnitCount: 1)) {
            do {
                let drive = try await ExtensionSession.shared.service()
                guard let id = driveId(identifier, drive), id != drive.rootFolder.id else {
                    throw NSFileProviderError(.deletionRejected)
                }
                if let item = try await drive.item(id), item.trashed == nil {
                    try await drive.trash([item])
                }
                await ItemIndex.shared.remove(await ItemIndex.shared.withDescendants([id]))
                completionHandler(nil)
            } catch {
                completionHandler(providerError(error))
            }
        }
    }

    func enumerator(for containerItemIdentifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest) throws -> NSFileProviderEnumerator {
        FolderEnumerator(container: containerItemIdentifier, domain: domain)
    }

    // MARK: Thumbnails

    func fetchThumbnails(for itemIdentifiers: [NSFileProviderItemIdentifier], requestedSize size: CGSize,
                         perThumbnailCompletionHandler: @escaping (NSFileProviderItemIdentifier, Data?, Error?) -> Void,
                         completionHandler: @escaping (Error?) -> Void) -> Progress {
        run(Progress(totalUnitCount: Int64(itemIdentifiers.count))) {
            guard let drive = try? await ExtensionSession.shared.service() else {
                completionHandler(NSFileProviderError(.notAuthenticated))
                return
            }
            let uids = itemIdentifiers.compactMap { driveId($0, drive).flatMap(SDKNodeUid.init(sdkCompatibleIdentifier:)) }
            let items = ((try? await drive.nodes(uids)) ?? []).filter(\.hasThumbnail)
            let thumbnails = await drive.thumbnails(for: items)
            for identifier in itemIdentifiers {
                perThumbnailCompletionHandler(identifier, thumbnails[identifier.rawValue], nil)
            }
            completionHandler(nil)
        }
    }

    // MARK: Link with the app

    func supportedServiceSources(for itemIdentifier: NSFileProviderItemIdentifier,
                                 completionHandler: @escaping ([NSFileProviderServiceSource]?, Error?) -> Void) -> Progress {
        completionHandler([ControlService.shared], nil)
        return Progress()
    }
}

/// What is needed from an item template, read once on the calling thread.
private struct TemplateInfo: Sendable {
    let identifier: NSFileProviderItemIdentifier
    let parent: NSFileProviderItemIdentifier
    let name: String
    let isFolder: Bool
    let isSymlink: Bool

    init(_ item: NSFileProviderItem) {
        identifier = item.itemIdentifier
        parent = item.parentItemIdentifier
        name = item.filename
        let type = item.contentType ?? .data
        isFolder = type.conforms(to: .folder) || type.conforms(to: .directory)
        isSymlink = type.conforms(to: .symbolicLink) || type.conforms(to: .aliasFile)
    }
}

/// XPC endpoint through which the app (and only the app: same certificate, its identifier)
/// hands over or withdraws the extension's session.
final class ControlService: NSObject, NSFileProviderServiceSource, NSXPCListenerDelegate, FinderControl {
    static let shared = ControlService()
    private let listener = NSXPCListener.anonymous()
    private var started = false

    var serviceName: NSFileProviderServiceName { FinderLink.serviceName }

    func makeListenerEndpoint() throws -> NSXPCListenerEndpoint {
        if !started {
            started = true
            listener.delegate = self
            listener.resume()
        }
        return listener.endpoint
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.setCodeSigningRequirement(FinderLink.peerRequirement(for: FinderLink.appIdentifier))
        connection.exportedInterface = NSXPCInterface(with: FinderControl.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }

    func install(session: Data, reply: @escaping (Bool) -> Void) {
        guard let stored = try? JSONDecoder().decode(StoredSession.self, from: session) else {
            reply(false)
            return
        }
        SessionVault.save(stored)
        Task {
            await ExtensionSession.shared.reset()
            reply(SessionVault.load() != nil)
        }
    }

    func status(reply: @escaping (Bool) -> Void) {
        reply(SessionVault.load() != nil)
    }

    /// Ends the extension's session on Proton's side, then forgets it.
    func forget(reply: @escaping () -> Void) {
        let stored = SessionVault.load()
        Task {
            if let stored {
                await ApiClient.shared.configure(tokens: stored.tokens, onTokensChanged: { _ in }, onSessionLost: {})
                await WebSignIn.revoke()
            }
            SessionVault.delete()
            Keychain.delete("client-uid")
            await ItemIndex.shared.reset()
            await ExtensionSession.shared.reset()
            await ApiClient.shared.setTokens(nil)
            reply()
        }
    }
}
