import AppKit
import CoreServices
import Foundation

/// A Mac folder kept in step with a Drive folder.
struct SyncPair: Identifiable, Codable, Equatable {
    enum Mode: String, Codable, CaseIterable, Identifiable {
        case twoWay, driveToMac, macToDrive
        var id: String { rawValue }
        var label: String {
            switch self {
            case .twoWay: return "Synchronisation dans les deux sens"
            case .driveToMac: return "Copie du Drive sur le Mac (téléchargement seul)"
            case .macToDrive: return "Sauvegarde du Mac vers le Drive (envoi seul)"
            }
        }
        var short: String {
            switch self {
            case .twoWay: return "Deux sens"
            case .driveToMac: return "Drive → Mac"
            case .macToDrive: return "Mac → Drive"
            }
        }
        var symbol: String {
            switch self {
            case .twoWay: return "arrow.triangle.2.circlepath"
            case .driveToMac: return "arrow.down.circle"
            case .macToDrive: return "arrow.up.circle"
            }
        }
    }

    var id = UUID().uuidString
    var localPath: String
    var remoteFolderId: String
    var remoteName: String
    var mode: Mode
    var enabled = true
    var lastSync: Date?
    /// Deletions on one side are applied on the other (to the Trash / the Drive trash).
    var propagateDeletions = true
}

/// What was true the last time a path was in sync on both sides.
struct SyncEntry: Codable, Equatable {
    var isFolder: Bool
    var nodeId: String
    var revisionId: String?
    var localSize: Int64
    var localMtime: Double
}

private struct LocalInfo { let isFolder: Bool; let size: Int64; let mtime: Double }
private struct RemoteInfo { let item: DriveItem }

@MainActor
final class SyncEngine: ObservableObject {
    enum Status: Equatable {
        case idle, scanning, working(Int), paused, error(String)
        var label: String {
            switch self {
            case .idle: return "À jour"
            case .scanning: return "Analyse…"
            case .working(let n): return n == 1 ? "1 élément en cours" : "\(n) éléments en cours"
            case .paused: return "En pause"
            case .error(let message): return message
            }
        }
    }

    @Published private(set) var pairs: [SyncPair] = []
    @Published private(set) var status: [String: Status] = [:]

    private unowned let model: AppModel
    private var bases: [String: [String: SyncEntry]] = [:]
    /// Remote folder ids known to belong to each pair (for routing Drive events).
    private var knownFolders: [String: Set<String>] = [:]
    private var streams: [String: FSEventStreamRef] = [:]
    private var pending: [String: Set<String>] = [:]
    private var scheduled: [String: Task<Void, Never>] = [:]
    private var running: Set<String> = []
    private var rerun: Set<String> = []
    private var timer: Timer?
    private var started = false

    private static let ignoredNames: Set<String> = [".DS_Store", "Icon\r", ".localized", "desktop.ini", "Thumbs.db"]

    init(model: AppModel) {
        self.model = model
        pairs = SecureStore.load([SyncPair].self, from: "sync-pairs") ?? []
        for pair in pairs {
            bases[pair.id] = SecureStore.load([String: SyncEntry].self, from: "sync-\(pair.id)") ?? [:]
            knownFolders[pair.id] = Set(bases[pair.id]!.values.filter(\.isFolder).map(\.nodeId) + [pair.remoteFolderId])
        }
    }

    // MARK: Lifecycle

    func start() {
        guard !started else { return }
        started = true
        for pair in pairs where pair.enabled {
            watch(pair)
            schedule(pair.id, delay: 2)
        }
        timer = Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pairs.filter(\.enabled).forEach { self?.schedule($0.id, delay: 0) } }
        }
    }

    func stop(forget: Bool) {
        started = false
        timer?.invalidate()
        timer = nil
        for id in Array(streams.keys) { unwatch(id) }
        for task in scheduled.values { task.cancel() }
        scheduled.removeAll()
        running.removeAll()
        if forget {
            for pair in pairs { SecureStore.remove("sync-\(pair.id)") }
            SecureStore.remove("sync-pairs")
            pairs = []
            bases = [:]
            knownFolders = [:]
            status = [:]
        }
    }

    // MARK: Pairs

    func add(localURL: URL, remote: DriveItem, mode: SyncPair.Mode) {
        let pair = SyncPair(localPath: localURL.path, remoteFolderId: remote.id, remoteName: remote.name, mode: mode)
        pairs.append(pair)
        bases[pair.id] = [:]
        knownFolders[pair.id] = [remote.id]
        persistPairs()
        if started {
            watch(pair)
            schedule(pair.id, delay: 0)
        }
    }

    func remove(_ id: String) {
        unwatch(id)
        scheduled[id]?.cancel()
        pairs.removeAll { $0.id == id }
        bases[id] = nil
        knownFolders[id] = nil
        status[id] = nil
        SecureStore.remove("sync-\(id)")
        persistPairs()
    }

    func setEnabled(_ id: String, _ enabled: Bool) {
        guard let index = pairs.firstIndex(where: { $0.id == id }) else { return }
        pairs[index].enabled = enabled
        persistPairs()
        if enabled {
            watch(pairs[index])
            schedule(id, delay: 0)
        } else {
            unwatch(id)
            status[id] = .paused
        }
    }

    func update(_ pair: SyncPair) {
        guard let index = pairs.firstIndex(where: { $0.id == pair.id }) else { return }
        pairs[index] = pair
        persistPairs()
        schedule(pair.id, delay: 0)
    }

    func syncNow(_ id: String) { schedule(id, delay: 0) }

    /// Remote folders changed (from Drive events).
    func remoteChanged(folders: Set<String>) {
        for pair in pairs where pair.enabled {
            if folders.contains("*") || !folders.isDisjoint(with: knownFolders[pair.id] ?? []) {
                schedule(pair.id, delay: 1)
            }
        }
    }

    private func persistPairs() { SecureStore.save(pairs, as: "sync-pairs") }

    // MARK: Local watching (FSEvents)

    private func watch(_ pair: SyncPair) {
        guard streams[pair.id] == nil else { return }
        let info = Unmanaged.passRetained(WatchToken(id: pair.id)).toOpaque()
        var context = FSEventStreamContext(version: 0, info: info, retain: nil, release: { pointer in
            if let pointer { Unmanaged<WatchToken>.fromOpaque(pointer).release() }
        }, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            let id = Unmanaged<WatchToken>.fromOpaque(info).takeUnretainedValue().id
            Task { @MainActor in AppModel.shared.sync.localChanged(id) }
        }
        guard let stream = FSEventStreamCreate(nil, callback, &context, [pair.localPath] as CFArray,
                                               FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 2.0,
                                               FSEventStreamCreateFlags(kFSEventStreamCreateFlagNoDefer)) else { return }
        FSEventStreamSetDispatchQueue(stream, DispatchQueue.main)
        FSEventStreamStart(stream)
        streams[pair.id] = stream
    }

    private func unwatch(_ id: String) {
        guard let stream = streams.removeValue(forKey: id) else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }

    fileprivate func localChanged(_ id: String) { schedule(id, delay: 3) }

    private func schedule(_ id: String, delay: Double) {
        guard started, model.drive != nil else { return }
        if running.contains(id) { rerun.insert(id); return }
        scheduled[id]?.cancel()
        scheduled[id] = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            guard !Task.isCancelled else { return }
            await self?.cycle(id)
        }
    }

    // MARK: Reconciliation

    private func cycle(_ id: String) async {
        guard let pair = pairs.first(where: { $0.id == id }), pair.enabled, let drive = model.drive else { return }
        running.insert(id)
        defer {
            running.remove(id)
            if rerun.remove(id) != nil { schedule(id, delay: 1) }
        }
        let root = URL(fileURLWithPath: pair.localPath, isDirectory: true)
        guard FileManager.default.fileExists(atPath: root.path) else {
            status[id] = .error("Dossier du Mac introuvable")
            return
        }
        status[id] = .scanning
        let local = Self.scanLocal(root)
        let remote: [String: RemoteInfo]
        do {
            remote = try await scanRemote(drive: drive, folderId: pair.remoteFolderId)
        } catch {
            status[id] = .error("Drive inaccessible")
            return
        }
        knownFolders[id] = Set(remote.values.filter { $0.item.isFolder }.map { $0.item.id } + [pair.remoteFolderId])

        var base = bases[id] ?? [:]
        let busy = pending[id] ?? []
        var actions = 0
        let paths = Set(local.keys).union(remote.keys).union(base.keys).subtracting(busy).sorted()
        // Paths whose parent folder will be removed as a whole are skipped.
        var removedFolders: [String] = []
        func underRemoved(_ path: String) -> Bool { removedFolders.contains { path.hasPrefix($0 + "/") } }

        for path in paths where !underRemoved(path) {
            let l = local[path], r = remote[path], b = base[path]
            let localURL = root.appendingPathComponent(path)

            // Folders
            if l?.isFolder == true || r?.item.isFolder == true || (l == nil && r == nil && b?.isFolder == true) {
                switch (l, r) {
                case (.some, .some(let r)):
                    base[path] = SyncEntry(isFolder: true, nodeId: r.item.id, revisionId: nil, localSize: 0, localMtime: 0)
                case (.some, nil):
                    if b != nil, pair.mode != .macToDrive {
                        // Deleted on the Drive.
                        if pair.propagateDeletions, !Self.hasLocalChanges(under: path, local: local, base: base) {
                            try? await NSWorkspace.shared.recycle([localURL])
                            removedFolders.append(path)
                            Self.dropBase(under: path, from: &base)
                            actions += 1
                        } else { base[path] = nil }
                    } else if pair.mode != .driveToMac {
                        guard let parentId = remoteParentId(of: path, pair: pair, base: base) else { continue }
                        if let folder = try? await drive.createFolder(named: (path as NSString).lastPathComponent, in: parentId) {
                            base[path] = SyncEntry(isFolder: true, nodeId: folder.id, revisionId: nil, localSize: 0, localMtime: 0)
                            actions += 1
                        }
                    }
                case (nil, .some(let r)):
                    if b != nil, pair.mode != .driveToMac {
                        // Deleted on the Mac.
                        if pair.propagateDeletions, pair.mode == .twoWay,
                           !Self.hasRemoteChanges(under: path, remote: remote, base: base) {
                            try? await drive.trash([r.item])
                            removedFolders.append(path)
                            Self.dropBase(under: path, from: &base)
                            actions += 1
                        } else if pair.mode == .macToDrive {
                            base[path] = nil
                        }
                    } else if pair.mode != .macToDrive {
                        try? FileManager.default.createDirectory(at: localURL, withIntermediateDirectories: true)
                        base[path] = SyncEntry(isFolder: true, nodeId: r.item.id, revisionId: nil, localSize: 0, localMtime: 0)
                        actions += 1
                    }
                case (nil, nil):
                    base[path] = nil
                }
                continue
            }

            // Files
            let localChanged = l != nil && (b == nil || l!.size != b!.localSize || abs(l!.mtime - b!.localMtime) > 1)
            let remoteChanged = r != nil && (b == nil || r!.item.revisionId != b!.revisionId)

            switch (l, r) {
            case let (.some(l), .some(r)):
                if b == nil {
                    if l.size == r.item.size {
                        // Same name and size on both sides at first sight: taken as the same file.
                        base[path] = SyncEntry(isFolder: false, nodeId: r.item.id, revisionId: r.item.revisionId,
                                               localSize: l.size, localMtime: l.mtime)
                    } else {
                        actions += conflict(pair: pair, path: path, local: l, remote: r, root: root, base: &base)
                    }
                } else if localChanged && remoteChanged {
                    actions += conflict(pair: pair, path: path, local: l, remote: r, root: root, base: &base)
                } else if localChanged, pair.mode != .driveToMac {
                    upload(pair: pair, path: path, url: localURL, local: l, replacing: r.item, parentId: nil)
                    actions += 1
                } else if remoteChanged, pair.mode != .macToDrive {
                    download(pair: pair, path: path, item: r.item, to: localURL)
                    actions += 1
                } else if localChanged, pair.mode == .driveToMac, remoteChanged == false {
                    // Drive → Mac only: the Drive version wins.
                    download(pair: pair, path: path, item: r.item, to: localURL)
                    actions += 1
                }
            case let (.some(l), nil):
                if b != nil, !localChanged {
                    // Deleted on the Drive.
                    if pair.mode == .macToDrive {
                        upload(pair: pair, path: path, url: localURL, local: l, replacing: nil,
                               parentId: remoteParentId(of: path, pair: pair, base: base))
                        actions += 1
                    } else if pair.propagateDeletions {
                        try? await NSWorkspace.shared.recycle([localURL])
                        base[path] = nil
                        actions += 1
                    } else { base[path] = nil }
                } else if pair.mode != .driveToMac {
                    upload(pair: pair, path: path, url: localURL, local: l, replacing: nil,
                           parentId: remoteParentId(of: path, pair: pair, base: base))
                    actions += 1
                }
            case let (nil, .some(r)):
                if b != nil, !remoteChanged {
                    // Deleted on the Mac.
                    if pair.mode == .twoWay, pair.propagateDeletions {
                        try? await drive.trash([r.item])
                        base[path] = nil
                        actions += 1
                    } else if pair.mode == .driveToMac {
                        download(pair: pair, path: path, item: r.item, to: localURL)
                        actions += 1
                    } else { base[path] = nil }
                } else if pair.mode != .macToDrive {
                    download(pair: pair, path: path, item: r.item, to: localURL)
                    actions += 1
                }
            case (nil, nil):
                base[path] = nil
            }
        }

        bases[id] = base
        SecureStore.save(base, as: "sync-\(id)")
        if let index = pairs.firstIndex(where: { $0.id == id }) {
            pairs[index].lastSync = Date()
            persistPairs()
        }
        refreshStatus(id)
        if actions > 0 { Log.info("Synchronisation : \(actions) action(s)") }
    }

    /// Both sides changed: the Drive version keeps the name, the Mac version is kept
    /// next to it as "nom (conflit Mac).ext" and sent to the Drive too. Nothing is lost.
    private func conflict(pair: SyncPair, path: String, local: LocalInfo, remote: RemoteInfo, root: URL,
                          base: inout [String: SyncEntry]) -> Int {
        let original = root.appendingPathComponent(path)
        let ext = original.pathExtension
        let stem = original.deletingPathExtension().lastPathComponent
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH'h'mm"
        let stamp = formatter.string(from: Date())
        let conflictName = ext.isEmpty ? "\(stem) (conflit Mac \(stamp))" : "\(stem) (conflit Mac \(stamp)).\(ext)"
        let conflictURL = uniqueURL(original.deletingLastPathComponent().appendingPathComponent(conflictName))
        do {
            try FileManager.default.moveItem(at: original, to: conflictURL)
        } catch { return 0 }
        base[path] = nil
        if pair.mode != .macToDrive { download(pair: pair, path: path, item: remote.item, to: original) }
        // The renamed copy is picked up as a new local file at the next pass.
        model.showToast("Conflit sur « \((path as NSString).lastPathComponent) » : les deux versions sont gardées")
        return 1
    }

    private func remoteParentId(of path: String, pair: SyncPair, base: [String: SyncEntry]) -> String? {
        let parent = (path as NSString).deletingLastPathComponent
        if parent.isEmpty { return pair.remoteFolderId }
        return base[parent]?.nodeId
    }

    private func upload(pair: SyncPair, path: String, url: URL, local: LocalInfo, replacing: DriveItem?, parentId: String?) {
        guard replacing != nil || parentId != nil else { return }
        pending[pair.id, default: []].insert(path)
        refreshStatus(pair.id)
        let transfer = Transfer(direction: .upload, name: url.lastPathComponent, size: local.size, localPath: url.path,
                                remoteId: replacing?.parentId ?? parentId ?? "", revisionId: replacing?.revisionId,
                                modified: Date(timeIntervalSince1970: local.mtime), origin: .sync(pair.id))
        model.transfers.enqueue(transfer) { [weak self] finished in
            guard let self else { return }
            self.pending[pair.id]?.remove(path)
            if finished.state == .done, let node = finished.resultNodeId {
                self.bases[pair.id]?[path] = SyncEntry(isFolder: false, nodeId: node, revisionId: finished.resultRevisionId,
                                                      localSize: local.size, localMtime: local.mtime)
                if let base = self.bases[pair.id] { SecureStore.save(base, as: "sync-\(pair.id)") }
            }
            self.refreshStatus(pair.id)
        }
    }

    private func download(pair: SyncPair, path: String, item: DriveItem, to url: URL) {
        pending[pair.id, default: []].insert(path)
        refreshStatus(pair.id)
        var transfer = Transfer(direction: .download, name: item.name, size: item.size, localPath: url.path,
                                remoteId: item.id, revisionId: item.revisionId, modified: item.modified, origin: .sync(pair.id))
        transfer.conflictPolicy = .replace
        model.transfers.enqueue(transfer) { [weak self] finished in
            guard let self else { return }
            self.pending[pair.id]?.remove(path)
            if finished.state == .done,
               let values = try? URL(fileURLWithPath: finished.localPath).resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) {
                self.bases[pair.id]?[path] = SyncEntry(isFolder: false, nodeId: item.id, revisionId: item.revisionId,
                                                      localSize: Int64(values.fileSize ?? 0),
                                                      localMtime: values.contentModificationDate?.timeIntervalSince1970 ?? 0)
                if let base = self.bases[pair.id] { SecureStore.save(base, as: "sync-\(pair.id)") }
            }
            self.refreshStatus(pair.id)
        }
    }

    private func refreshStatus(_ id: String) {
        guard let pair = pairs.first(where: { $0.id == id }) else { return }
        if !pair.enabled { status[id] = .paused; return }
        let count = pending[id]?.count ?? 0
        status[id] = count > 0 ? .working(count) : .idle
    }

    // MARK: Scans

    private static func scanLocal(_ root: URL) -> [String: LocalInfo] {
        var result: [String: LocalInfo] = [:]
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .isPackageKey, .isSymbolicLinkKey]
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys,
                                                              options: [.skipsHiddenFiles]) else { return [:] }
        let rootPath = root.standardizedFileURL.path
        for case let url as URL in enumerator {
            let name = url.lastPathComponent
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { continue }
            if ignoredNames.contains(name) || name.hasPrefix("~$") || name.hasPrefix(".~lock") || name.hasSuffix(".tmp")
                || values.isSymbolicLink == true {
                if values.isDirectory == true { enumerator.skipDescendants() }
                continue
            }
            if values.isPackage == true { enumerator.skipDescendants(); continue }   // bundles (.app…) are not synced
            let path = String(url.standardizedFileURL.path.dropFirst(rootPath.count + 1))
            guard !path.isEmpty else { continue }
            result[path] = LocalInfo(isFolder: values.isDirectory == true, size: Int64(values.fileSize ?? 0),
                                     mtime: values.contentModificationDate?.timeIntervalSince1970 ?? 0)
        }
        return result
    }

    private func scanRemote(drive: DriveService, folderId: String) async throws -> [String: RemoteInfo] {
        var result: [String: RemoteInfo] = [:]
        var queue: [(String, String)] = [(folderId, "")]
        var seenLowercased = Set<String>()
        while !queue.isEmpty {
            let (id, prefix) = queue.removeFirst()
            for child in try await drive.children(of: id) {
                guard !child.name.contains("/"), !Self.ignoredNames.contains(child.name) else { continue }
                let path = prefix.isEmpty ? child.name : prefix + "/" + child.name
                // The Mac's file system ignores case: two names differing only by case can't coexist.
                guard seenLowercased.insert(path.lowercased()).inserted else { continue }
                result[path] = RemoteInfo(item: child)
                if child.isFolder { queue.append((child.id, path)) }
            }
        }
        return result
    }

    private static func hasLocalChanges(under folder: String, local: [String: LocalInfo], base: [String: SyncEntry]) -> Bool {
        let prefix = folder + "/"
        for (path, info) in local where path.hasPrefix(prefix) && !info.isFolder {
            guard let entry = base[path] else { return true }
            if entry.localSize != info.size || abs(entry.localMtime - info.mtime) > 1 { return true }
        }
        return false
    }

    private static func hasRemoteChanges(under folder: String, remote: [String: RemoteInfo], base: [String: SyncEntry]) -> Bool {
        let prefix = folder + "/"
        for (path, info) in remote where path.hasPrefix(prefix) && !info.item.isFolder {
            guard let entry = base[path], entry.revisionId == info.item.revisionId else { return true }
        }
        return false
    }

    private static func dropBase(under folder: String, from base: inout [String: SyncEntry]) {
        base[folder] = nil
        for key in base.keys where key.hasPrefix(folder + "/") { base[key] = nil }
    }
}

private final class WatchToken {
    let id: String
    init(id: String) { self.id = id }
}
