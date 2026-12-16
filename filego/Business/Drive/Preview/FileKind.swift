import Foundation
import UniformTypeIdentifiers

/// 按系统 UTType 归类文件类型，并补充少量系统未内置的常见扩展名。
nonisolated enum FileKind {
    case folder
    case markdown
    case html
    case image
    case audio
    case video
    case pdf
    case plainText
    case archive
    case other

    init(fileExtension: String) {
        let ext = fileExtension.lowercased()
        switch ext {
        case "md", "markdown", "mdown", "mkd", "mkdn", "mdtext":
            self = .markdown
            return
        case "mkv", "webm", "flv", "wmv":
            self = .video
            return
        case "rar", "7z", "tar", "gz", "tgz", "bz2", "xz":
            self = .archive
            return
        default:
            break
        }
        guard !ext.isEmpty, let ut = UTType(filenameExtension: ext) else {
            self = .other
            return
        }
        if ut.conforms(to: .html) {
            self = .html
        } else if ut.conforms(to: .pdf) {
            self = .pdf
        } else if ut.conforms(to: .image) {
            self = .image
        } else if ut.conforms(to: .audio) {
            self = .audio
        } else if ut.conforms(to: .movie) || ut.conforms(to: .video) {
            self = .video
        } else if ut.conforms(to: .archive) || ut.conforms(to: .zip) || ut.conforms(to: .gzip) {
            self = .archive
        } else if ut.conforms(to: .plainText) || ut.conforms(to: .rtf) {
            self = .plainText
        } else {
            self = .other
        }
    }

    init(fileName: String) {
        self.init(fileExtension: URL(fileURLWithPath: fileName).pathExtension)
    }

    init(node: DriveNode) {
        if node.isFolder {
            self = .folder
        } else {
            self.init(fileName: node.name)
        }
    }

    var symbolName: String {
        switch self {
        case .folder: return "folder.fill"
        case .markdown, .plainText: return "doc.text"
        case .html: return "chevron.left.forwardslash.chevron.right"
        case .image: return "photo"
        case .audio: return "music.note"
        case .video: return "film"
        case .pdf: return "doc.richtext"
        case .archive: return "archivebox"
        case .other: return "doc"
        }
    }
}
