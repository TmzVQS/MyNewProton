import AppKit
import Combine
import SwiftUI

enum SidebarSection: String, Hashable, CaseIterable, Identifiable {
    case myFiles, computers, sharedByMe, sharedWithMe, trash, transfers, sync
    var id: String { rawValue }
    var title: String {
        switch self {
        case .myFiles: return "Mes fichiers"
        case .computers: return "Ordinateurs"
        case .sharedByMe: return "Partagés"
        case .sharedWithMe: return "Partagés avec moi"
        case .trash: return "Corbeille"
        case .transfers: return "Transferts"
        case .sync: return "Synchronisation"
        }
    }
    var symbol: String {
        switch self {
        case .myFiles: return "folder"
        case .computers: return "desktopcomputer"
        case .sharedByMe: return "person.2"
        case .sharedWithMe: return "person.crop.circle.badge.checkmark"
        case .trash: return "trash"
        case .transfers: return "arrow.up.arrow.down"
        case .sync: return "arrow.triangle.2.circlepath"
        }
    }
}

enum SortKey: String, CaseIterable { case name, modified, size }

/// What one browser pane shows: a folder (with its breadcrumb) or a special list.
@MainActor
final class BrowserModel: ObservableObject {
    @Published private(set) var section: SidebarSection
    @Published private(set) var path: [DriveItem] = []   // breadcrumb; last = current folder
    @Published private(set) var items: [DriveItem] = []
    @Published private(set) var devices: [DriveDevice] = []
    @Published private(set) var isLoading = false
    @Published private(set) var error: String?
    @Published var thumbnails: [String: NSImage] = [:]
    @Published var selection = Set<String>()
    @Published var search = ""
    @Published var sortKey: SortKey = .name
    @Published var ascending = true
    @AppStorage("browserGrid") var gridMode = false

    private var history: [[DriveItem]] = []
    private var forwardStack: [[DriveItem]] = []
    private var loadTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()
    private unowned let model: AppModel

    init(section: SidebarSection, model: AppModel) {
        self.section = section
        self.model = model
        model.$remoteChanges.dropFirst().sink { [weak self] change in
            guard let self else { return }
            if change.folders.contains("*") || change.folders.contains(self.currentFolder?.id ?? "")
                || (self.section == .sharedWithMe && change.folders.contains("shared-with-me"))
                || self.section == .trash || self.section == .sharedByMe {
                self.reload(silently: true)
            }
        }.store(in: &cancellables)
    }

    var currentFolder: DriveItem? { path.last }
    var canGoBack: Bool { !history.isEmpty }
    var canGoForward: Bool { !forwardStack.isEmpty }
    var isTrash: Bool { section == .trash }
    var canCreate: Bool { currentFolder != nil && section != .trash && section != .sharedWithMe }
    var showsComputersList: Bool { section == .computers && path.isEmpty }

    var title: String { path.last?.name ?? section.title }

    var visibleItems: [DriveItem] {
        var list = items
        let query = search.trimmingCharacters(in: .whitespaces)
        if !query.isEmpty { list = list.filter { $0.name.localizedCaseInsensitiveContains(query) } }
        return list.sorted { a, b in
            if a.isFolder != b.isFolder { return a.isFolder }
            let result: Bool
            switch sortKey {
            case .name: result = a.name.localizedStandardCompare(b.name) == .orderedAscending
            case .modified: result = a.modified < b.modified
            case .size: result = a.size < b.size
            }
            return ascending ? result : !result
        }
    }

    var selectedItems: [DriveItem] { items.filter { selection.contains($0.id) } }

    // MARK: Navigation

    func show(_ section: SidebarSection) {
        self.section = section
        history = []
        forwardStack = []
        selection = []
        search = ""
        path = []
        if section == .myFiles, let root = model.drive?.rootFolder {
            path = [DriveItem(id: root.id, parentId: nil, name: "Mes fichiers", isFolder: true, size: 0, modified: root.modified,
                              mediaType: "folder", revisionId: nil, hasThumbnail: false, isShared: false, trashed: nil,
                              scopeId: root.scopeId, sharedBy: nil)]
        }
        reload()
    }

    func open(_ item: DriveItem) {
        guard item.isFolder, !isTrash else {
            if !item.isFolder { QuickLookCoordinator.shared.open(item, preview: false) }
            return
        }
        history.append(path)
        forwardStack = []
        path.append(item)
        selection = []
        search = ""
        reload()
    }

    func openDevice(_ device: DriveDevice) {
        let folder = DriveItem(id: device.rootFolderId, parentId: nil, name: device.name, isFolder: true, size: 0,
                               modified: device.lastSync ?? Date(), mediaType: "folder", revisionId: nil, hasThumbnail: false,
                               isShared: false, trashed: nil, scopeId: "", sharedBy: nil)
        history.append(path)
        forwardStack = []
        path = [folder]
        reload()
    }

    func jump(toCrumb index: Int) {
        guard index < path.count - 1 else { return }
        history.append(path)
        forwardStack = []
        path = Array(path.prefix(index + 1))
        selection = []
        reload()
    }

    func goBack() {
        guard let previous = history.popLast() else { return }
        forwardStack.append(path)
        path = previous
        selection = []
        reload()
    }

    func goForward() {
        guard let next = forwardStack.popLast() else { return }
        history.append(path)
        path = next
        selection = []
        reload()
    }

    func goUp() {
        guard path.count > 1 else { return }
        jump(toCrumb: path.count - 2)
    }

    // MARK: Loading

    func reload(silently: Bool = false) {
        loadTask?.cancel()
        guard let drive = model.drive else { return }
        if !silently { isLoading = true; error = nil }
        let section = self.section
        let folder = currentFolder
        loadTask = Task {
            do {
                var result: [DriveItem] = []
                if let folder {
                    result = try await drive.children(of: folder.id)
                } else {
                    switch section {
                    case .computers:
                        let list = try await drive.devices()
                        if !Task.isCancelled { devices = list }
                    case .sharedByMe: result = try await drive.sharedByMe()
                    case .sharedWithMe: result = try await drive.sharedWithMe()
                    case .trash: result = try await drive.trashItems()
                    default: break
                    }
                }
                guard !Task.isCancelled else { return }
                items = result
                selection = selection.intersection(Set(result.map(\.id)))
                isLoading = false
                error = nil
                await loadThumbnails(for: result)
            } catch {
                guard !Task.isCancelled else { return }
                isLoading = false
                if !silently { self.error = "Impossible de charger ce dossier. Vérifiez la connexion." }
            }
        }
    }

    private func loadThumbnails(for list: [DriveItem]) async {
        guard let drive = model.drive else { return }
        let wanted = list.filter { $0.hasThumbnail && thumbnails[$0.id] == nil }
        for start in stride(from: 0, to: wanted.count, by: 30) {
            guard !Task.isCancelled else { return }
            let batch = Array(wanted[start..<min(start + 30, wanted.count)])
            let data = await drive.thumbnails(for: batch)
            for (id, bytes) in data { if let image = NSImage(data: bytes) { thumbnails[id] = image } }
        }
    }

    // MARK: Actions

    func createFolder(named name: String) async {
        guard let drive = model.drive, let folder = currentFolder else { return }
        do {
            let created = try await drive.createFolder(named: name, in: folder.id)
            items.append(created)
            selection = [created.id]
        } catch {
            model.showToast("Impossible de créer le dossier : \(TransferManager.describe(error))")
        }
    }

    func rename(_ item: DriveItem, to name: String) async {
        guard let drive = model.drive, name != item.name, !name.isEmpty else { return }
        do {
            try await drive.rename(item, to: name)
            reload(silently: true)
        } catch {
            model.showToast("Impossible de renommer : \(TransferManager.describe(error))")
        }
    }

    func move(_ list: [DriveItem], to folder: DriveItem) async {
        guard let drive = model.drive else { return }
        do {
            try await drive.move(list, to: folder.id)
            items.removeAll { item in list.contains { $0.id == item.id } }
            model.showToast(list.count == 1 ? "Déplacé vers « \(folder.name) »" : "\(list.count) éléments déplacés")
        } catch {
            model.showToast("Déplacement impossible : \(TransferManager.describe(error))")
            reload(silently: true)
        }
    }

    func trash(_ list: [DriveItem]) async {
        guard let drive = model.drive, !list.isEmpty else { return }
        do {
            try await drive.trash(list)
            items.removeAll { item in list.contains { $0.id == item.id } }
            model.showToast(list.count == 1 ? "« \(list[0].name) » mis à la corbeille" : "\(list.count) éléments mis à la corbeille")
        } catch {
            model.showToast("Mise à la corbeille impossible : \(TransferManager.describe(error))")
        }
    }

    func restore(_ list: [DriveItem]) async {
        guard let drive = model.drive else { return }
        do {
            try await drive.restore(list)
            items.removeAll { item in list.contains { $0.id == item.id } }
            model.showToast(list.count == 1 ? "« \(list[0].name) » restauré" : "\(list.count) éléments restaurés")
        } catch {
            model.showToast("Restauration impossible : \(TransferManager.describe(error))")
        }
    }

    func deletePermanently(_ list: [DriveItem]) async {
        guard let drive = model.drive else { return }
        do {
            try await drive.deletePermanently(list)
            items.removeAll { item in list.contains { $0.id == item.id } }
        } catch {
            model.showToast("Suppression impossible : \(TransferManager.describe(error))")
        }
    }

    func emptyTrash() async {
        guard let drive = model.drive else { return }
        do {
            try await drive.emptyTrash()
            items = []
            model.showToast("Corbeille vidée")
        } catch {
            model.showToast("Impossible de vider la corbeille : \(TransferManager.describe(error))")
        }
    }
}
