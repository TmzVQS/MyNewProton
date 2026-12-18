import SwiftUI

struct MainView: View {
    @ObservedObject var model = AppModel.shared
    @StateObject private var browser = BrowserModel(section: .myFiles, model: AppModel.shared)
    @State private var section: SidebarSection = .myFiles

    var body: some View {
        NavigationSplitView {
            SidebarView(selection: $section)
                .navigationSplitViewColumnWidth(min: 210, ideal: Theme.sidebarWidth, max: 300)
        } detail: {
            switch section {
            case .transfers: TransfersView(transfers: model.transfers)
            case .sync: SyncView(sync: model.sync)
            default: BrowserView(browser: browser)
            }
        }
        .onChange(of: section) { _, newValue in
            if newValue != .transfers && newValue != .sync { browser.show(newValue) }
        }
        .onAppear { browser.show(section) }
        .onReceive(NotificationCenter.default.publisher(for: .showSection)) { note in
            if let target = note.object as? SidebarSection { section = target }
        }
    }
}

extension Notification.Name {
    static let showSection = Notification.Name("MyNewProton.showSection")
}

struct SidebarView: View {
    @Binding var selection: SidebarSection
    @ObservedObject var model = AppModel.shared
    @ObservedObject var transfers: TransferManager = AppModel.shared.transfers
    @ObservedObject var finder = FinderActivity.shared

    var body: some View {
        VStack(spacing: 0) {
            List(selection: $selection) {
                Section {
                    row(.myFiles)
                    row(.computers)
                    row(.sharedByMe)
                    row(.sharedWithMe)
                    row(.trash)
                } header: { Text("Drive") }
                Section {
                    row(.transfers, badge: transfers.activeCount + finder.upload.filesLeft + finder.download.filesLeft)
                    row(.sync)
                } header: { Text("Sur ce Mac") }
            }
            .listStyle(.sidebar)

            if transfers.activeCount == 0, finder.isActive {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Image(systemName: "arrow.up.arrow.down.circle.fill").foregroundStyle(Theme.accent)
                        Text("Finder : \(finder.upload.filesLeft + finder.download.filesLeft) fichier(s)")
                            .font(.caption.weight(.medium))
                        Spacer()
                    }
                    ProgressView(value: finder.upload.active ? finder.upload.fraction : finder.download.fraction)
                        .progressViewStyle(.linear)
                }
                .padding(.horizontal, 14).padding(.vertical, 8)
                .contentShape(Rectangle())
                .onTapGesture { selection = .transfers }
            }

            if transfers.activeCount > 0 {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Image(systemName: transfers.paused ? "pause.circle.fill" : "arrow.up.arrow.down.circle.fill")
                            .foregroundStyle(Theme.accent)
                        Text(transfers.paused ? "Transferts en pause" : "\(transfers.activeCount) transfert(s)")
                            .font(.caption.weight(.medium))
                        Spacer()
                        if !transfers.paused, transfers.speed > 0 {
                            Text(Format.rate(transfers.speed)).font(.caption2).foregroundStyle(.secondary).monospacedDigit()
                        }
                    }
                    ProgressView(value: transfers.overallFraction).progressViewStyle(.linear)
                }
                .padding(.horizontal, 14).padding(.vertical, 8)
                .contentShape(Rectangle())
                .onTapGesture { selection = .transfers }
            }

            Divider()
            AccountFooter()
        }
    }

    /// The badge goes before the tag: put after it, it wraps the row and the row can no longer be selected.
    private func row(_ item: SidebarSection, badge: Int = 0) -> some View {
        Label(item.title, systemImage: item.symbol).badge(badge).tag(item)
    }
}

struct AccountFooter: View {
    @ObservedObject var model = AppModel.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let profile = model.profile {
                if profile.maxSpace > 0 {
                    VStack(alignment: .leading, spacing: 4) {
                        ProgressView(value: min(1, Double(profile.usedSpace) / Double(profile.maxSpace)))
                            .tint(Double(profile.usedSpace) / Double(profile.maxSpace) > 0.9 ? .orange : Theme.accent)
                        Text("\(Format.size(profile.usedSpace)) sur \(Format.size(profile.maxSpace))")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
                HStack(spacing: 8) {
                    ZStack {
                        Circle().fill(Theme.gradient).frame(width: 28, height: 28)
                        Text(String(profile.displayName.prefix(1)).uppercased())
                            .font(.caption.weight(.bold)).foregroundStyle(.white)
                    }
                    VStack(alignment: .leading, spacing: 0) {
                        Text(profile.displayName).font(.callout.weight(.medium)).lineLimit(1)
                        Text(profile.email).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Menu {
                        Button("Verrouiller maintenant") { AppLock.shared.lock() }
                            .disabled(!AppLock.shared.isEnabled)
                        SettingsLink { Text("Réglages…") }
                        Divider()
                        Button("Se déconnecter…") { confirmSignOut() }
                    } label: {
                        Image(systemName: "ellipsis.circle").font(.title3)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                }
            }
        }
        .padding(12)
    }

    private func confirmSignOut() {
        let alert = NSAlert()
        alert.messageText = "Se déconnecter ?"
        alert.informativeText = "La session de l'appli sera fermée chez Proton, et tout ce qu'elle garde sur ce Mac sera effacé (file de transferts, état de synchronisation). Vos fichiers synchronisés restent dans leurs dossiers."
        alert.addButton(withTitle: "Se déconnecter")
        alert.addButton(withTitle: "Annuler")
        if alert.runModal() == .alertFirstButtonReturn { AppModel.shared.signOut() }
    }
}
