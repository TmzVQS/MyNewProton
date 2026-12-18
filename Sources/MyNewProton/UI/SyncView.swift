import SwiftUI

struct SyncView: View {
    @ObservedObject var sync: SyncEngine
    @State private var adding: DriveItem?
    @State private var showPicker = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Synchronisation").font(.headline)
                    Text("Gardez des dossiers du Mac en phase avec votre Drive").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    showPicker = true
                } label: { Label("Ajouter un dossier", systemImage: "plus") }
            }
            .padding(.horizontal, 16).frame(height: 52)
            Divider()
            if sync.pairs.isEmpty {
                ContentUnavailableView {
                    Label("Aucun dossier synchronisé", systemImage: "arrow.triangle.2.circlepath")
                } description: {
                    Text("Associez un dossier du Mac à un dossier du Drive. Choisissez de synchroniser dans les deux sens, de seulement garder une copie du Drive sur le Mac, ou de seulement sauvegarder le Mac vers le Drive.\nRien n'est jamais écrasé : en cas de conflit, les deux versions sont gardées, et les suppressions vont à la corbeille.")
                } actions: {
                    Button("Ajouter un dossier…") { showPicker = true }
                }
            } else {
                List {
                    ForEach(sync.pairs) { pair in
                        SyncPairRow(pair: pair, status: sync.status[pair.id] ?? .idle, sync: sync)
                    }
                }
                .listStyle(.inset)
            }
        }
        .navigationTitle("Synchronisation")
        .sheet(isPresented: $showPicker) {
            NewSyncSheet(preselected: adding) { local, remote, mode in
                sync.add(localURL: local, remote: remote, mode: mode)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .newSyncPair)) { note in
            adding = note.object as? DriveItem
            showPicker = true
        }
        .onChange(of: showPicker) { _, shown in if !shown { adding = nil } }
    }
}

struct SyncPairRow: View {
    let pair: SyncPair
    let status: SyncEngine.Status
    @ObservedObject var sync: SyncEngine

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: pair.mode.symbol)
                .font(.title2)
                .foregroundStyle(pair.enabled ? Theme.accent : .secondary)
                .frame(width: 30)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Image(systemName: "folder").foregroundStyle(.secondary)
                    Text((pair.localPath as NSString).abbreviatingWithTildeInPath).lineLimit(1).truncationMode(.middle)
                }
                HStack(spacing: 6) {
                    Image(systemName: "icloud").foregroundStyle(.secondary)
                    Text("Drive › \(pair.remoteName)").lineLimit(1)
                    Text("· \(pair.mode.short)").foregroundStyle(.secondary)
                }
                .font(.callout)
                HStack(spacing: 6) {
                    statusIcon
                    Text(statusText).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Toggle("", isOn: Binding(get: { pair.enabled }, set: { sync.setEnabled(pair.id, $0) }))
                .toggleStyle(.switch)
                .labelsHidden()
                .help(pair.enabled ? "Mettre en pause" : "Reprendre")
            Menu {
                Button("Synchroniser maintenant") { sync.syncNow(pair.id) }.disabled(!pair.enabled)
                Button("Afficher dans le Finder") { NSWorkspace.shared.open(URL(fileURLWithPath: pair.localPath)) }
                Menu("Mode") {
                    ForEach(SyncPair.Mode.allCases) { mode in
                        Button {
                            var updated = pair; updated.mode = mode; sync.update(updated)
                        } label: {
                            if mode == pair.mode { Label(mode.label, systemImage: "checkmark") } else { Text(mode.label) }
                        }
                    }
                }
                Toggle("Répercuter les suppressions", isOn: Binding(get: { pair.propagateDeletions }, set: {
                    var updated = pair; updated.propagateDeletions = $0; sync.update(updated)
                }))
                Divider()
                Button("Arrêter de synchroniser…", role: .destructive) { confirmRemove() }
            } label: { Image(systemName: "ellipsis.circle") }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 30)
        }
        .padding(.vertical, 6)
    }

    @ViewBuilder private var statusIcon: some View {
        switch status {
        case .idle: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .scanning, .working: ProgressView().controlSize(.mini)
        case .paused: Image(systemName: "pause.circle.fill").foregroundStyle(.secondary)
        case .error: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
    }

    private var statusText: String {
        if case .idle = status, let last = pair.lastSync { return "À jour · \(Format.date(last))" }
        if !pair.enabled { return "En pause" }
        return status.label
    }

    private func confirmRemove() {
        let alert = NSAlert()
        alert.messageText = "Arrêter de synchroniser ce dossier ?"
        alert.informativeText = "Les fichiers restent tels quels sur le Mac et sur le Drive : seule l'association est supprimée."
        alert.addButton(withTitle: "Arrêter")
        alert.addButton(withTitle: "Annuler")
        if alert.runModal() == .alertFirstButtonReturn { sync.remove(pair.id) }
    }
}

struct NewSyncSheet: View {
    var preselected: DriveItem?
    let onAdd: (URL, DriveItem, SyncPair.Mode) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var localURL: URL?
    @State private var remote: DriveItem?
    @State private var mode: SyncPair.Mode = .twoWay
    @State private var choosingRemote = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Nouveau dossier synchronisé").font(.title3.weight(.semibold))

            GroupBox {
                HStack {
                    Image(systemName: "folder.fill").foregroundStyle(Theme.accent)
                    Text(localURL.map { ($0.path as NSString).abbreviatingWithTildeInPath } ?? "Aucun dossier choisi")
                        .foregroundStyle(localURL == nil ? .secondary : .primary)
                        .lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("Choisir…") { pickLocal() }
                }
                .padding(4)
            } label: { Text("Sur le Mac") }

            GroupBox {
                HStack {
                    Image(systemName: "icloud.fill").foregroundStyle(Theme.accent)
                    Text(remote.map { "Drive › \($0.name)" } ?? "Aucun dossier choisi")
                        .foregroundStyle(remote == nil ? .secondary : .primary)
                    Spacer()
                    Button("Choisir…") { choosingRemote = true }
                }
                .padding(4)
            } label: { Text("Sur le Drive") }

            Picker("Mode", selection: $mode) {
                ForEach(SyncPair.Mode.allCases) { mode in
                    Label(mode.label, systemImage: mode.symbol).tag(mode)
                }
            }
            .pickerStyle(.radioGroup)

            Text(explanation).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button("Annuler") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Synchroniser") {
                    if let localURL, let remote { onAdd(localURL, remote, mode) }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(localURL == nil || remote == nil)
            }
        }
        .padding(22)
        .frame(width: 520)
        .onAppear { remote = preselected }
        .sheet(isPresented: $choosingRemote) {
            FolderPickerSheet { remote = $0 }
        }
    }

    private var explanation: String {
        switch mode {
        case .twoWay: return "Les changements faits d'un côté sont reportés de l'autre. Les suppressions partent à la corbeille (du Mac ou du Drive), jamais définitivement."
        case .driveToMac: return "Le Mac garde une copie à jour du dossier du Drive. Ce que vous modifiez sur le Mac n'est pas envoyé."
        case .macToDrive: return "Ce qui est dans le dossier du Mac est sauvegardé sur le Drive. Ce qui change sur le Drive ne revient pas sur le Mac."
        }
    }

    private func pickLocal() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Choisir"
        if panel.runModal() == .OK { localURL = panel.url }
    }
}

/// Picks a Drive folder (used by sync).
struct FolderPickerSheet: View {
    let onPick: (DriveItem) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var path: [DriveItem] = []
    @State private var folders: [DriveItem] = []
    @State private var loading = false
    @State private var newFolderName = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Choisir un dossier du Drive").font(.headline)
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
            }
            .frame(width: 440, height: 280)
            .overlay { if loading { ProgressView() } }
            HStack {
                TextField("Nouveau dossier ici", text: $newFolderName).textFieldStyle(.roundedBorder).frame(width: 200)
                Button("Créer") { createFolder() }.disabled(newFolderName.trimmingCharacters(in: .whitespaces).isEmpty)
                Spacer()
                Button("Annuler") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Choisir ce dossier") {
                    if let target = path.last { onPick(target) }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(path.isEmpty)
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

    private func createFolder() {
        guard let parent = path.last, let drive = AppModel.shared.drive else { return }
        let name = newFolderName.trimmingCharacters(in: .whitespaces)
        Task {
            if let created = try? await drive.createFolder(named: name, in: parent.id) {
                newFolderName = ""
                path.append(created)
                load()
            }
        }
    }
}
