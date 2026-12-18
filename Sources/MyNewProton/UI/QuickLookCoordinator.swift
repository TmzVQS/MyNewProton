import AppKit
import ProtonDriveSDK
import Quartz

/// Previews (space bar) and "Open" for Drive files. The decrypted copy lives in the
/// app's private temporary folder and is wiped at lock (strict mode), sign-out and
/// next launch.
@MainActor
final class QuickLookCoordinator: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    static let shared = QuickLookCoordinator()

    private var previewURL: URL?
    private var pending: Task<Void, Never>?
    var loadingName: String?

    func open(_ item: DriveItem, preview: Bool) {
        guard !item.isFolder, let drive = AppModel.shared.drive, let revision = item.revisionUid else { return }
        pending?.cancel()
        pending = Task {
            let folder = Config.scratchDirectory.appendingPathComponent("open/\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            let target = folder.appendingPathComponent(item.name.replacingOccurrences(of: "/", with: "-"))
            AppModel.shared.showToast("Déchiffrement de « \(item.name) »…")
            do {
                _ = try await drive.client.downloadFile(revisionUid: revision, destinationUrl: target, cancellationToken: UUID(),
                                                        progressCallback: { _ in }, onRetriableErrorReceived: { _ in })
                guard !Task.isCancelled else { return }
                try? FileManager.default.setAttributes([.modificationDate: item.modified], ofItemAtPath: target.path)
                AppModel.shared.toast = nil
                if preview {
                    show(target)
                } else {
                    NSWorkspace.shared.open(target)
                }
            } catch {
                AppModel.shared.showToast("Ouverture impossible : \(TransferManager.describe(error))")
            }
        }
    }

    private func show(_ url: URL) {
        previewURL = url
        guard let panel = QLPreviewPanel.shared() else { return }
        panel.dataSource = self
        panel.delegate = self
        panel.reloadData()
        panel.makeKeyAndOrderFront(nil)
        panel.sharingType = AppLock.shared.settings.hideFromCapture ? .none : .readOnly
    }

    func close() {
        pending?.cancel()
        if QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared(), panel.isVisible {
            panel.orderOut(nil)
        }
        previewURL = nil
    }

    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated { previewURL == nil ? 0 : 1 }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        MainActor.assumeIsolated { previewURL as NSURL? }
    }
}
