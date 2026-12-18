import SwiftUI

struct TransfersView: View {
    @ObservedObject var transfers: TransferManager
    @ObservedObject var finder = FinderActivity.shared

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Transferts").font(.headline)
                    Text(summary).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if transfers.activeCount > 0 {
                    Button(transfers.paused ? "Tout reprendre" : "Tout mettre en pause") {
                        if transfers.paused { transfers.resumeAll() } else { transfers.paused = true }
                    }
                }
                Button("Effacer les terminés") { transfers.clearFinished() }
                    .disabled(!transfers.transfers.contains { !$0.state.isActive })
            }
            .padding(.horizontal, 16).frame(height: 52)
            Divider()
            if finder.isActive {
                FinderActivityBox(finder: finder)
                Divider()
            }
            if transfers.transfers.isEmpty {
                ContentUnavailableView(finder.isActive ? "Aucun transfert depuis l'appli" : "Aucun transfert", systemImage: "arrow.up.arrow.down",
                                       description: Text("Les téléversements et téléchargements apparaissent ici. Ils continuent même fenêtre fermée : l'icône de la barre des menus montre leur avancée."))
            } else {
                List {
                    let active = transfers.transfers.filter { $0.state.isActive }
                    let done = transfers.transfers.filter { !$0.state.isActive }.reversed()
                    if !active.isEmpty {
                        Section("En cours") { ForEach(active) { TransferRow(transfer: $0, transfers: transfers) } }
                    }
                    if !done.isEmpty {
                        Section("Terminés") { ForEach(Array(done)) { TransferRow(transfer: $0, transfers: transfers) } }
                    }
                }
                .listStyle(.inset)
            }
        }
        .navigationTitle("Transferts")
    }

    private var summary: String {
        let active = transfers.activeCount
        if active == 0 { return "Tout est terminé" }
        if transfers.paused { return "\(active) en pause" }
        return "\(active) en cours" + (transfers.speed > 0 ? " · \(Format.rate(transfers.speed))" : "")
    }
}

/// Copies made in the Finder location: sent by the extension, counted by macOS as a whole.
struct FinderActivityBox: View {
    @ObservedObject var finder: FinderActivity

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Depuis le Finder", systemImage: "externaldrive.badge.icloud").font(.subheadline.weight(.semibold))
            if finder.upload.active { line(finder.upload, upload: true) }
            if finder.download.active { line(finder.download, upload: false) }
            Text("Ces fichiers sont envoyés par l'emplacement MyNewProton du Finder. Ils continuent tant que le Mac est allumé, même appli fermée.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func line(_ d: FinderActivity.Direction, upload: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Image(systemName: upload ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                    .foregroundStyle(.white, upload ? Theme.accent : .green)
                Text(upload ? "Envoi vers le Drive" : "Téléchargement")
                Spacer()
                Text(d.filesTotal > 0 ? "\(d.filesLeft) fichier(s) restant(s) sur \(d.filesTotal)" : "\(d.filesLeft) fichier(s) restant(s)")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ProgressView(value: d.fraction).progressViewStyle(.linear)
            Text("\(Format.size(d.bytesDone)) sur \(Format.size(d.bytesTotal)) · \(Int(d.fraction * 100)) %")
                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
        }
    }
}

struct TransferRow: View {
    let transfer: Transfer
    @ObservedObject var transfers: TransferManager

    var body: some View {
        HStack(spacing: 12) {
            ZStack(alignment: .bottomTrailing) {
                FileIcon(kind: FileKind(name: transfer.name, mediaType: "", isFolder: false), size: 28)
                Image(systemName: transfer.direction == .upload ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(.white, transfer.direction == .upload ? Theme.accent : .green)
                    .offset(x: 4, y: 4)
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(transfer.name).lineLimit(1).truncationMode(.middle)
                    if case .sync = transfer.origin {
                        Image(systemName: "arrow.triangle.2.circlepath").font(.caption2).foregroundStyle(.secondary)
                            .help("Synchronisation")
                    }
                }
                if transfer.state == .running || transfer.state == .paused {
                    ProgressView(value: transfer.fraction).progressViewStyle(.linear)
                }
                Text(detail).font(.caption).foregroundStyle(stateColor).lineLimit(1)
            }
            Spacer()
            controls
        }
        .padding(.vertical, 4)
        .contextMenu {
            if transfer.state == .done {
                if transfer.direction == .download {
                    Button("Afficher dans le Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: transfer.localPath)])
                    }
                }
            }
        }
    }

    @ViewBuilder private var controls: some View {
        switch transfer.state {
        case .running, .queued:
            iconButton("pause.fill", "Pause") { transfers.pause(transfer.id) }
            iconButton("xmark", "Annuler") { transfers.cancel(transfer.id) }
        case .paused:
            iconButton("play.fill", "Reprendre") { transfers.resume(transfer.id) }
            iconButton("xmark", "Annuler") { transfers.cancel(transfer.id) }
        case .failed:
            iconButton("arrow.clockwise", "Réessayer") { transfers.retry(transfer.id) }
        case .done:
            if transfer.direction == .download {
                iconButton("magnifyingglass", "Afficher dans le Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: transfer.localPath)])
                }
            }
        case .cancelled:
            EmptyView()
        }
    }

    private func iconButton(_ symbol: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).frame(width: 20, height: 20) }
            .buttonStyle(.borderless)
            .help(help)
    }

    private var detail: String {
        switch transfer.state {
        case .queued: return "En attente · \(Format.size(transfer.size))"
        case .running: return "\(Format.size(transfer.bytesDone)) sur \(Format.size(transfer.size))"
        case .paused: return "En pause · \(Format.size(transfer.bytesDone)) sur \(Format.size(transfer.size))"
        case .done: return (transfer.direction == .upload ? "Envoyé" : "Téléchargé") + " · " + Format.size(transfer.size)
            + (transfer.finishedAt.map { " · " + Format.date($0) } ?? "")
        case .cancelled: return "Annulé"
        case .failed(let message): return "Échec : \(message)"
        }
    }

    private var stateColor: Color {
        switch transfer.state {
        case .failed: return .red
        case .done: return .secondary
        default: return .secondary
        }
    }
}
