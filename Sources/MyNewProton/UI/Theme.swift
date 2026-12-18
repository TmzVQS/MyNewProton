import SwiftUI
import UniformTypeIdentifiers

enum Theme {
    static let accent = Color(red: 0.427, green: 0.290, blue: 1.0)          // violet
    static let accentSoft = Color(red: 0.427, green: 0.290, blue: 1.0).opacity(0.12)
    static let gradient = LinearGradient(colors: [Color(red: 0.55, green: 0.38, blue: 1.0),
                                                  Color(red: 0.33, green: 0.20, blue: 0.86)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing)
    static let sidebarWidth: CGFloat = 230
}

enum Format {
    static let bytes: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowedUnits = [.useKB, .useMB, .useGB, .useTB]
        return f
    }()

    static func size(_ value: Int64) -> String { bytes.string(fromByteCount: value) }

    static func date(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) {
            return "Aujourd'hui, " + date.formatted(date: .omitted, time: .shortened)
        }
        if calendar.isDateInYesterday(date) {
            return "Hier, " + date.formatted(date: .omitted, time: .shortened)
        }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    static func rate(_ bytesPerSecond: Double) -> String {
        size(Int64(bytesPerSecond)) + "/s"
    }
}

/// Icon and tint for a file, from its name and media type.
enum FileKind {
    case folder, image, video, audio, pdf, text, archive, code, spreadsheet, presentation, document, other

    init(item: DriveItem) {
        self.init(name: item.name, mediaType: item.mediaType, isFolder: item.isFolder)
    }

    init(name: String, mediaType: String, isFolder: Bool) {
        if isFolder { self = .folder; return }
        let ext = (name as NSString).pathExtension.lowercased()
        let type = UTType(filenameExtension: ext) ?? UTType(mimeType: mediaType)
        if let type {
            if type.conforms(to: .image) { self = .image; return }
            if type.conforms(to: .movie) || type.conforms(to: .video) { self = .video; return }
            if type.conforms(to: .audio) { self = .audio; return }
            if type.conforms(to: .pdf) { self = .pdf; return }
            if type.conforms(to: .archive) || ["zip", "rar", "7z", "gz", "tar", "dmg", "iso"].contains(ext) { self = .archive; return }
            if type.conforms(to: .sourceCode) || ["json", "xml", "yml", "yaml", "sh", "py", "swift", "kt", "js", "ts", "html", "css"].contains(ext) { self = .code; return }
            if type.conforms(to: .spreadsheet) || ["xlsx", "xls", "csv", "numbers", "ods"].contains(ext) { self = .spreadsheet; return }
            if type.conforms(to: .presentation) || ["pptx", "ppt", "key", "odp"].contains(ext) { self = .presentation; return }
            if ["doc", "docx", "pages", "odt", "rtf"].contains(ext) { self = .document; return }
            if type.conforms(to: .text) { self = .text; return }
        }
        self = .other
    }

    var symbol: String {
        switch self {
        case .folder: return "folder.fill"
        case .image: return "photo.fill"
        case .video: return "film.fill"
        case .audio: return "waveform"
        case .pdf: return "doc.richtext.fill"
        case .text: return "doc.text.fill"
        case .archive: return "archivebox.fill"
        case .code: return "chevron.left.forwardslash.chevron.right"
        case .spreadsheet: return "tablecells.fill"
        case .presentation: return "rectangle.on.rectangle.angled.fill"
        case .document: return "doc.fill"
        case .other: return "doc.fill"
        }
    }

    var tint: Color {
        switch self {
        case .folder: return Theme.accent
        case .image: return .pink
        case .video: return .orange
        case .audio: return .teal
        case .pdf: return .red
        case .text: return .gray
        case .archive: return .brown
        case .code: return .indigo
        case .spreadsheet: return .green
        case .presentation: return .orange
        case .document: return .blue
        case .other: return .secondary
        }
    }
}

struct FileIcon: View {
    let kind: FileKind
    var size: CGFloat = 18

    var body: some View {
        Image(systemName: kind.symbol)
            .font(.system(size: size * 0.8, weight: .medium))
            .foregroundStyle(kind.tint)
            .frame(width: size, height: size)
    }
}
