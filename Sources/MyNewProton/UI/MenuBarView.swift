import SwiftUI

/// The menu bar extra: transfer progress at a glance, available while the window is closed.
struct MenuBarView: View {
    @ObservedObject var model = AppModel.shared
    @ObservedObject var lock = AppLock.shared
    @ObservedObject var transfers: TransferManager = AppModel.shared.transfers
    @ObservedObject var sync: SyncEngine = AppModel.shared.sync
    @ObservedObject var finder = FinderActivity.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("MyNewProton").font(.headline)
                Spacer()
                if lock.isLocked {
                    Label("Verrouillé", systemImage: "lock.fill").font(.caption).foregroundStyle(.secondary)
                }
            }
            if lock.isLocked {
                Text("Déverrouillez l'appli pour voir les détails.")
                    .font(.callout).foregroundStyle(.secondary)
                if transfers.activeCount > 0 && !lock.settings.strict {
                    ProgressView(value: transfers.overallFraction)
                    Text("\(transfers.activeCount) transfert(s) en cours").font(.caption).foregroundStyle(.secondary)
                }
            } else {
                if finder.isActive {
                    let d = finder.upload.active ? finder.upload : finder.download
                    ProgressView(value: d.fraction)
                    Text("Finder : \(finder.upload.filesLeft + finder.download.filesLeft) fichier(s) · \(Format.size(d.bytesDone)) sur \(Format.size(d.bytesTotal))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if transfers.activeCount == 0 {
                    if !finder.isActive {
                        Label("Aucun transfert en cours", systemImage: "checkmark.circle")
                            .foregroundStyle(.secondary)
                    }
                } else {
                    ProgressView(value: transfers.overallFraction)
                    HStack {
                        Text(transfers.paused ? "\(transfers.activeCount) en pause" : "\(transfers.activeCount) en cours")
                        Spacer()
                        if transfers.speed > 0, !transfers.paused { Text(Format.rate(transfers.speed)).monospacedDigit() }
                    }
                    .font(.caption).foregroundStyle(.secondary)
                    ForEach(transfers.active.prefix(4)) { transfer in
                        HStack(spacing: 6) {
                            Image(systemName: transfer.direction == .upload ? "arrow.up" : "arrow.down")
                                .foregroundStyle(Theme.accent)
                            Text(transfer.name).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text("\(Int(transfer.fraction * 100)) %").monospacedDigit().foregroundStyle(.secondary)
                        }
                        .font(.caption)
                    }
                    Button(transfers.paused ? "Tout reprendre" : "Tout mettre en pause") {
                        if transfers.paused { transfers.resumeAll() } else { transfers.paused = true }
                    }
                }
                if !sync.pairs.isEmpty {
                    Divider()
                    let busy = sync.status.values.contains { if case .working = $0 { return true }; if case .scanning = $0 { return true }; return false }
                    Label(busy ? "Synchronisation en cours…" : "\(sync.pairs.count) dossier(s) synchronisé(s)",
                          systemImage: "arrow.triangle.2.circlepath")
                        .font(.callout)
                }
            }
            Divider()
            HStack {
                Button("Ouvrir MyNewProton") { openMainWindow() }
                Spacer()
                if lock.isEnabled && !lock.isLocked {
                    Button { lock.lock() } label: { Image(systemName: "lock") }.help("Verrouiller maintenant")
                }
                Button { NSApp.terminate(nil) } label: { Image(systemName: "power") }.help("Quitter")
            }
        }
        .padding(14)
        .frame(width: 300)
        .tint(Theme.accent)
    }
}

@MainActor
func openMainWindow() {
    NSApp.activate(ignoringOtherApps: true)
    if let window = NSApp.windows.first(where: { $0.identifier?.rawValue.hasPrefix("main") == true || $0.title == "MyNewProton" }) {
        window.makeKeyAndOrderFront(nil)
    } else {
        NotificationCenter.default.post(name: .reopenMainWindow, object: nil)
    }
}

extension Notification.Name {
    static let reopenMainWindow = Notification.Name("MyNewProton.reopenMainWindow")
}
