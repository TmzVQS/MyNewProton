import FileProvider
import Foundation

/// What the Finder location is sending to or fetching from the Drive right now.
/// Those transfers run in the extension, not in the app's queue: macOS sums them up in
/// a global progress per direction, read here once a second.
@MainActor
final class FinderActivity: ObservableObject {
    static let shared = FinderActivity()

    struct Direction: Equatable {
        var active = false
        var filesDone = 0
        var filesTotal = 0
        var bytesDone: Int64 = 0
        var bytesTotal: Int64 = 0
        var fraction: Double { bytesTotal > 0 ? min(1, Double(bytesDone) / Double(bytesTotal)) : 0 }
        var filesLeft: Int { max(filesTotal - filesDone, active ? 1 : 0) }
    }

    @Published private(set) var upload = Direction()
    @Published private(set) var download = Direction()
    var isActive: Bool { upload.active || download.active }

    private var uploadProgress: Progress?
    private var downloadProgress: Progress?
    private var timer: Timer?

    private init() {
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            Task { @MainActor in FinderActivity.shared.refresh() }
        }
        refresh()
    }

    private func refresh() {
        guard UserDefaults.standard.bool(forKey: "finderEnabled"),
              let manager = NSFileProviderManager(for: FinderLink.domain) else {
            uploadProgress = nil; downloadProgress = nil
            if upload != Direction() { upload = Direction() }
            if download != Direction() { download = Direction() }
            return
        }
        if uploadProgress == nil { uploadProgress = manager.globalProgress(for: .uploading) }
        if downloadProgress == nil { downloadProgress = manager.globalProgress(for: .downloading) }
        let up = Self.read(uploadProgress), down = Self.read(downloadProgress)
        if up != upload { upload = up }
        if down != download { download = down }
    }

    private static func read(_ progress: Progress?) -> Direction {
        guard let progress, !progress.isFinished, progress.totalUnitCount > 0,
              progress.completedUnitCount < progress.totalUnitCount else { return Direction() }
        return Direction(active: true,
                         filesDone: progress.fileCompletedCount ?? 0,
                         filesTotal: progress.fileTotalCount ?? 0,
                         bytesDone: progress.completedUnitCount,
                         bytesTotal: progress.totalUnitCount)
    }
}
