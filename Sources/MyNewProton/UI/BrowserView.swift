import SwiftUI
import UniformTypeIdentifiers

struct BrowserView: View {
    @ObservedObject var browser: BrowserModel
    @ObservedObject var model = AppModel.shared
    @State private var sheet: BrowserSheet?
    @State private var dropTargeted = false
    @State private var sortOrder = [KeyPathComparator(\DriveItem.name, comparator: .localizedStandard)]

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ZStack {
                content
                if dropTargeted {
                    RoundedRectangle(cornerRadius: 14)
                        .strokeBorder(Theme.accent, style: StrokeStyle(lineWidth: 3, dash: [8, 6]))
                        .background(Theme.accentSoft.clipShape(RoundedRectangle(cornerRadius: 14)))
                        .overlay(Label("Déposer pour téléverser dans « \(browser.title) »", systemImage: "arrow.up.doc")
                            .font(.title3.weight(.semibold)).foregroundStyle(Theme.accent))
                        .padding(10)
                        .allowsHitTesting(false)
                }
            }
            .onDrop(of: [.fileURL], isTargeted: browser.canCreate ? $dropTargeted : .constant(false)) { providers in
                guard browser.canCreate, let folder = browser.currentFolder else { return false }
                Task { @MainActor in
                    var urls: [URL] = []
                    for provider in providers {
                        if let url = try? await provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier) as? Data,
                           let fileURL = URL(dataRepresentation: url, relativeTo: nil) { urls.append(fileURL) }
                    }
                    model.transfers.upload(urls: urls, to: folder.id)
                    model.showToast(urls.count == 1 ? "Téléversement de « \(urls[0].lastPathComponent) »" : "\(urls.count) éléments ajoutés aux transferts")
                }
                return true
            }
        }
        .navigationTitle(browser.title)
        .searchable(text: $browser.search, placement: .toolbar, prompt: "Rechercher dans ce dossier")
        .toolbar { toolbar }
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .newFolder: NameSheet(title: "Nouveau dossier", initial: "Nouveau dossier", action: "Créer") { name in
                Task { await browser.createFolder(named: name) }
            }
            case .rename(let item): NameSheet(title: "Renommer", initial: item.name, action: "Renommer", selectStem: !item.isFolder) { name in
                Task { await browser.rename(item, to: name) }
            }
            case .move(let items): MoveSheet(items: items) { target in
                Task { await browser.move(items, to: target) }
            }
            case .info(let item): InfoSheet(item: item)
            }
        }
        .onKeyPress(.space) {
            guard let item = browser.selectedItems.first, !item.isFolder else { return .ignored }
            QuickLookCoordinator.shared.open(item, preview: true)
            return .handled
        }
        .onDeleteCommand {
            let list = browser.selectedItems
            if browser.isTrash { confirmDelete(list) } else { Task { await browser.trash(list) } }
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 6) {
            if browser.path.count > 1 || (browser.section == .computers && !browser.path.isEmpty) {
                ForEach(Array(browser.path.enumerated()), id: \.offset) { index, crumb in
                    if index > 0 { Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary) }
                    Button(crumb.name) { browser.jump(toCrumb: index) }
                        .buttonStyle(.plain)
                        .font(index == browser.path.count - 1 ? .headline : .body)
                        .foregroundStyle(index == browser.path.count - 1 ? .primary : .secondary)
                        .lineLimit(1)
                }
            } else {
                Text(browser.title).font(.headline)
            }
            Spacer()
            if browser.isLoading { ProgressView().controlSize(.small) }
            Text(countLabel).font(.caption).foregroundStyle(.secondary)
            if browser.isTrash, !browser.items.isEmpty {
                Button("Vider la corbeille…") { confirmEmptyTrash() }
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 38)
    }

    private var countLabel: String {
        if browser.showsComputersList { return browser.devices.count == 1 ? "1 ordinateur" : "\(browser.devices.count) ordinateurs" }
        let count = browser.visibleItems.count
        return count == 1 ? "1 élément" : "\(count) éléments"
    }

    // MARK: Content

    @ViewBuilder private var content: some View {
        if let error = browser.error {
            ContentUnavailableView {
                Label("Chargement impossible", systemImage: "wifi.exclamationmark")
            } description: { Text(error) } actions: {
                Button("Réessayer") { browser.reload() }
            }
        } else if browser.showsComputersList {
            devicesList
        } else if !browser.isLoading && browser.visibleItems.isEmpty {
            emptyState
        } else if browser.gridMode {
            grid
        } else {
            table
        }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label(browser.search.isEmpty ? emptyTitle : "Aucun résultat",
                  systemImage: browser.search.isEmpty ? (browser.isTrash ? "trash" : "folder") : "magnifyingglass")
        } description: {
            Text(browser.search.isEmpty ? emptyText : "Aucun élément de ce dossier ne correspond à « \(browser.search) ».")
        } actions: {
            if browser.canCreate && browser.search.isEmpty {
                Button("Téléverser des fichiers…") { pickAndUpload(folders: false) }
            }
        }
    }

    private var emptyTitle: String {
        switch browser.section {
        case .trash: return "La corbeille est vide"
        case .sharedByMe: return "Rien de partagé"
        case .sharedWithMe: return "Personne ne vous a partagé de fichiers"
        default: return "Ce dossier est vide"
        }
    }

    private var emptyText: String {
        browser.canCreate ? "Glissez des fichiers ici depuis le Finder, ou utilisez le bouton +." : ""
    }

    private var devicesList: some View {
        List(browser.devices) { device in
            HStack(spacing: 12) {
                Image(systemName: "desktopcomputer").font(.title2).foregroundStyle(Theme.accent)
                VStack(alignment: .leading) {
                    Text(device.name).font(.body.weight(.medium))
                    if let last = device.lastSync {
                        Text("Dernière synchro : \(Format.date(last))").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { browser.openDevice(device) }
        }
        .overlay {
            if browser.devices.isEmpty && !browser.isLoading {
                ContentUnavailableView("Aucun ordinateur", systemImage: "desktopcomputer",
                                       description: Text("Les ordinateurs sauvegardés avec l'appli Proton Drive apparaissent ici."))
            }
        }
    }

    private var table: some View {
        Table(browser.visibleItems, selection: $browser.selection, sortOrder: $sortOrder) {
            TableColumn("Nom", value: \.name, comparator: .localizedStandard) { item in
                HStack(spacing: 10) {
                    ThumbnailView(item: item, image: browser.thumbnails[item.id], size: 22)
                    Text(item.name).lineLimit(1).truncationMode(.middle)
                    if item.isShared {
                        Image(systemName: "person.2.fill").font(.caption2).foregroundStyle(.secondary)
                            .help("Partagé")
                    }
                }
            }
            .width(min: 220, ideal: 420)
            TableColumn(browser.isTrash ? "Supprimé" : "Modifié", value: \.modified) { item in
                Text(Format.date(item.trashed ?? item.modified)).foregroundStyle(.secondary)
            }
            .width(min: 120, ideal: 170)
            TableColumn("Taille", value: \.size) { item in
                Text(item.isFolder ? "—" : Format.size(item.size)).foregroundStyle(.secondary).monospacedDigit()
            }
            .width(min: 70, ideal: 90)
        }
        .onChange(of: sortOrder) { _, order in
            guard let first = order.first else { return }
            if first.keyPath == \DriveItem.modified { browser.sortKey = .modified }
            else if first.keyPath == \DriveItem.size { browser.sortKey = .size }
            else { browser.sortKey = .name }
            browser.ascending = first.order == .forward
        }
        .contextMenu(forSelectionType: String.self) { ids in
            menu(for: browser.items.filter { ids.contains($0.id) })
        } primaryAction: { ids in
            if let item = browser.items.first(where: { ids.contains($0.id) }) { browser.open(item) }
        }
    }

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 132, maximum: 170), spacing: 14)], spacing: 14) {
                ForEach(browser.visibleItems) { item in
                    GridTile(item: item, image: browser.thumbnails[item.id], selected: browser.selection.contains(item.id))
                        .onTapGesture(count: 2) { browser.open(item) }
                        .simultaneousGesture(TapGesture().onEnded {
                            if NSEvent.modifierFlags.contains(.command) {
                                if browser.selection.contains(item.id) { browser.selection.remove(item.id) }
                                else { browser.selection.insert(item.id) }
                            } else {
                                browser.selection = [item.id]
                            }
                        })
                        .contextMenu {
                            let targets = browser.selection.contains(item.id) ? browser.selectedItems : [item]
                            menu(for: targets)
                        }
                }
            }
            .padding(16)
        }
        .background(Color(nsColor: .textBackgroundColor))
        .onTapGesture { browser.selection = [] }
    }

    // MARK: Menus

    @ViewBuilder private func menu(for items: [DriveItem]) -> some View {
        if items.isEmpty {
            if browser.canCreate {
                Button("Nouveau dossier…") { sheet = .newFolder }
                Button("Téléverser des fichiers…") { pickAndUpload(folders: false) }
                Button("Téléverser un dossier…") { pickAndUpload(folders: true) }
            }
        } else if browser.isTrash {
            Button("Restaurer") { Task { await browser.restore(items) } }
            Divider()
            Button("Supprimer définitivement…", role: .destructive) { confirmDelete(items) }
        } else {
            if items.count == 1, let item = items.first {
                Button(item.isFolder ? "Ouvrir" : "Ouvrir avec l'app par défaut") { browser.open(item) }
                if !item.isFolder {
                    Button("Aperçu") { QuickLookCoordinator.shared.open(item, preview: true) }
                }
            }
            Button(items.count == 1 ? "Télécharger…" : "Télécharger \(items.count) éléments…") { pickAndDownload(items) }
            if items.count == 1, let item = items.first, item.isFolder {
                Button("Synchroniser avec un dossier du Mac…") { addSync(for: item) }
            }
            Divider()
            if items.count == 1, let item = items.first {
                Button("Renommer…") { sheet = .rename(item) }
                Button("Informations") { sheet = .info(item) }
            }
            if browser.section != .sharedWithMe {
                Button("Déplacer vers…") { sheet = .move(items) }
                Divider()
                Button("Mettre à la corbeille", role: .destructive) { Task { await browser.trash(items) } }
            }
        }
    }

    // MARK: Toolbar

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Button { browser.goBack() } label: { Image(systemName: "chevron.left") }
                .disabled(!browser.canGoBack).help("Précédent")
                .keyboardShortcut("[", modifiers: .command)
            Button { browser.goForward() } label: { Image(systemName: "chevron.right") }
                .disabled(!browser.canGoForward).help("Suivant")
                .keyboardShortcut("]", modifiers: .command)
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Picker("Affichage", selection: $browser.gridMode) {
                Image(systemName: "list.bullet").tag(false)
                Image(systemName: "square.grid.2x2").tag(true)
            }
            .pickerStyle(.segmented)
            .help("Liste ou grille")

            Button { browser.reload() } label: { Image(systemName: "arrow.clockwise") }
                .help("Actualiser")
                .keyboardShortcut("r", modifiers: .command)

            if browser.canCreate {
                Menu {
                    Button("Téléverser des fichiers…") { pickAndUpload(folders: false) }
                        .keyboardShortcut("u", modifiers: .command)
                    Button("Téléverser un dossier…") { pickAndUpload(folders: true) }
                    Divider()
                    Button("Nouveau dossier…") { sheet = .newFolder }
                        .keyboardShortcut("n", modifiers: [.command, .shift])
                } label: {
                    Label("Nouveau", systemImage: "plus")
                }
                .help("Nouveau dossier ou téléversement")
            }
        }
    }

    // MARK: Actions

    private func pickAndUpload(folders: Bool) {
        guard let folder = browser.currentFolder else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = !folders
        panel.canChooseDirectories = folders
        panel.allowsMultipleSelection = true
        panel.prompt = "Téléverser"
        panel.message = "Choisissez ce qui sera chiffré puis envoyé dans « \(folder.name) »"
        guard panel.runModal() == .OK else { return }
        model.transfers.upload(urls: panel.urls, to: folder.id)
        model.showToast(panel.urls.count == 1 ? "Téléversement de « \(panel.urls[0].lastPathComponent) »" : "\(panel.urls.count) éléments ajoutés aux transferts")
    }

    private func pickAndDownload(_ items: [DriveItem]) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Télécharger ici"
        panel.message = "Où enregistrer les fichiers déchiffrés ?"
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.transfers.download(items, to: url)
        model.showToast(items.count == 1 ? "Téléchargement de « \(items[0].name) »" : "\(items.count) éléments ajoutés aux transferts")
    }

    private func addSync(for folder: DriveItem) {
        NotificationCenter.default.post(name: .showSection, object: SidebarSection.sync)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            NotificationCenter.default.post(name: .newSyncPair, object: folder)
        }
    }

    private func confirmDelete(_ items: [DriveItem]) {
        guard !items.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = items.count == 1 ? "Supprimer définitivement « \(items[0].name) » ?" : "Supprimer définitivement \(items.count) éléments ?"
        alert.informativeText = "Cette action est irréversible."
        alert.alertStyle = .critical
        alert.addButton(withTitle: "Supprimer")
        alert.addButton(withTitle: "Annuler")
        if alert.runModal() == .alertFirstButtonReturn { Task { await browser.deletePermanently(items) } }
    }

    private func confirmEmptyTrash() {
        let alert = NSAlert()
        alert.messageText = "Vider la corbeille ?"
        alert.informativeText = "Les \(browser.items.count) éléments de la corbeille seront supprimés définitivement."
        alert.alertStyle = .critical
        alert.addButton(withTitle: "Vider")
        alert.addButton(withTitle: "Annuler")
        if alert.runModal() == .alertFirstButtonReturn { Task { await browser.emptyTrash() } }
    }
}

enum BrowserSheet: Identifiable {
    case newFolder
    case rename(DriveItem)
    case move([DriveItem])
    case info(DriveItem)
    var id: String {
        switch self {
        case .newFolder: return "new"
        case .rename(let item): return "rename-" + item.id
        case .move(let items): return "move-" + items.map(\.id).joined()
        case .info(let item): return "info-" + item.id
        }
    }
}

extension Notification.Name {
    static let newSyncPair = Notification.Name("MyNewProton.newSyncPair")
}

struct ThumbnailView: View {
    let item: DriveItem
    let image: NSImage?
    var size: CGFloat

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: size * 0.18))
            } else {
                FileIcon(kind: FileKind(item: item), size: size)
            }
        }
        .frame(width: size, height: size)
    }
}

struct GridTile: View {
    let item: DriveItem
    let image: NSImage?
    let selected: Bool

    var body: some View {
        VStack(spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color(nsColor: .controlBackgroundColor))
                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(height: 96)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .padding(4)
                } else {
                    FileIcon(kind: FileKind(item: item), size: 52)
                }
            }
            .frame(height: 104)
            .clipped()
            VStack(spacing: 2) {
                Text(item.name)
                    .font(.callout.weight(.medium))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .truncationMode(.middle)
                Text(item.isFolder ? Format.date(item.modified) : Format.size(item.size))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 14).fill(selected ? Theme.accentSoft : .clear))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(selected ? Theme.accent : .clear, lineWidth: 1.5))
        .contentShape(Rectangle())
    }
}

struct NameSheet: View {
    let title: String
    @State var initial: String
    let action: String
    var selectStem = false
    let onDone: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title).font(.headline)
            TextField("Nom", text: $initial)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .frame(width: 340)
                .onSubmit(submit)
            HStack {
                Spacer()
                Button("Annuler") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(action, action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(cleaned.isEmpty)
            }
        }
        .padding(20)
        .onAppear { focused = true }
    }

    private var cleaned: String {
        initial.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "/", with: "-")
    }

    private func submit() {
        guard !cleaned.isEmpty else { return }
        onDone(cleaned)
        dismiss()
    }
}

struct InfoSheet: View {
    let item: DriveItem
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                FileIcon(kind: FileKind(item: item), size: 36)
                Text(item.name).font(.headline).lineLimit(2)
            }
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 8) {
                row("Type", item.isFolder ? "Dossier" : (UTType(filenameExtension: item.fileExtension)?.localizedDescription ?? item.mediaType))
                if !item.isFolder { row("Taille", Format.size(item.size)) }
                row(item.isFolder ? "Créé" : "Modifié", Format.date(item.modified))
                row("Partagé", item.isShared ? "Oui" : "Non")
                if let by = item.sharedBy { row("Partagé par", by) }
                row("Chiffrement", "De bout en bout (OpenPGP)")
            }
            HStack { Spacer(); Button("OK") { dismiss() }.keyboardShortcut(.defaultAction) }
        }
        .padding(20)
        .frame(width: 400)
    }

    private func row(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value).textSelection(.enabled)
        }
    }
}

/// Folder picker for "Move to…".
struct MoveSheet: View {
    let items: [DriveItem]
    let onMove: (DriveItem) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var path: [DriveItem] = []
    @State private var folders: [DriveItem] = []
    @State private var loading = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(items.count == 1 ? "Déplacer « \(items[0].name) »" : "Déplacer \(items.count) éléments").font(.headline)
            HStack(spacing: 4) {
                ForEach(Array(path.enumerated()), id: \.offset) { index, crumb in
                    if index > 0 { Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary) }
                    Button(crumb.name) { path = Array(path.prefix(index + 1)); load() }
                        .buttonStyle(.plain)
                        .foregroundStyle(index == path.count - 1 ? .primary : .secondary)
                }
            }
            .font(.callout)
            List(folders) { folder in
                HStack {
                    FileIcon(kind: .folder, size: 18)
                    Text(folder.name)
                    Spacer()
                    Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
                .onTapGesture { path.append(folder); load() }
                .disabled(items.contains { $0.id == folder.id })
                .opacity(items.contains { $0.id == folder.id } ? 0.4 : 1)
            }
            .frame(width: 440, height: 300)
            .overlay { if loading { ProgressView() } }
            HStack {
                Spacer()
                Button("Annuler") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Déplacer ici") {
                    if let target = path.last { onMove(target) }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(path.last == nil || items.allSatisfy { $0.parentId == path.last?.id })
            }
        }
        .padding(20)
        .onAppear {
            if let root = AppModel.shared.drive?.rootFolder {
                path = [DriveItem(id: root.id, parentId: nil, name: "Mes fichiers", isFolder: true, size: 0, modified: root.modified,
                                  mediaType: "folder", revisionId: nil, hasThumbnail: false, isShared: false, trashed: nil,
                                  scopeId: root.scopeId, sharedBy: nil)]
                load()
            }
        }
    }

    private func load() {
        guard let folder = path.last, let drive = AppModel.shared.drive else { return }
        loading = true
        Task {
            let list = (try? await drive.children(of: folder.id)) ?? []
            folders = list.filter(\.isFolder).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            loading = false
        }
    }
}
