import Foundation

/// Markdown 编辑的文件读写。
///
/// 预览只读，编辑才写回原件。所有写操作都走 `.atomic`，写前对比文件修改时间，
/// 避免把编辑期间其他应用写入的内容悄悄覆盖掉。
///
/// `nonisolated`：读写要放到 `Task.detached` 里跑，不能绑在主线程。
nonisolated enum MarkdownFileStore {
    enum Failure: Error, LocalizedError, Sendable {
        /// 编辑开始后文件被其他应用（或系统）改动过；需要用户确认才能覆盖。
        case externallyModified
        /// 文件在编辑期间被删除；不再写回，让用户先决定怎么处理。
        case fileMissing
        /// 编辑后的内容超过预览/编辑统一上限，写回前被拦下。
        case tooLarge

        var errorDescription: String? {
            switch self {
            case .externallyModified:
                return nil
            case .fileMissing:
                return R.Strings.previewMarkdownFileMissing.localizedString()
            case .tooLarge:
                return R.Strings.previewMarkdownSaveTooLarge.localizedString()
            }
        }
    }

    struct Snapshot: Sendable {
        /// 已统一成 LF 的编辑文本。
        let text: String
        let lineEnding: MarkdownSource.LineEnding
        let modificationDate: Date?
    }

    /// 只有本地、可写、扩展名为 `.md` / `.markdown` 的文件才允许编辑。
    /// 预览还把 `mdown` / `mkd` 等其它 markdown 变体交给这个控制器，但那些不改写。
    static func isEditableFile(at url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let ext = url.pathExtension.lowercased()
        guard ext == "md" || ext == "markdown" else { return false }

        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              !isDirectory.boolValue
        else { return false }
        return FileManager.default.isWritableFile(atPath: url.path)
    }

    static func loadSnapshot(from url: URL) throws -> Snapshot {
        // 先记时间再读内容：如果外部写入恰好插在两者之间，第一次保存会看出时间不一致
        // 并请用户确认，而不是拿旧内容把新内容覆盖掉。反过来（读完再取时间）会漏掉这次变化。
        let startedAt = modificationDate(of: url)
        let document = try MarkdownSource.loadDocument(from: url)
        return Snapshot(
            text: document.text,
            lineEnding: document.lineEnding,
            modificationDate: startedAt
        )
    }

    /// 原子写回 UTF-8。返回写后的修改时间，供下一轮冲突检测使用。
    static func save(
        _ text: String,
        to url: URL,
        lineEnding: MarkdownSource.LineEnding,
        expectedModificationDate: Date?,
        overwritingExternalChanges: Bool
    ) throws -> Date? {
        guard url.isFileURL, FileManager.default.fileExists(atPath: url.path) else {
            throw Failure.fileMissing
        }
        let current = modificationDate(of: url)
        if !overwritingExternalChanges, current != expectedModificationDate {
            throw Failure.externallyModified
        }

        let data = MarkdownSource.encode(text, lineEnding: lineEnding)
        // 编辑过程中可能把文件写超预览上限；超过后不再写，让用户先精简内容。
        guard data.count <= MarkdownSource.maximumByteCount else {
            throw Failure.tooLarge
        }
        try data.write(to: url, options: .atomic)
        return modificationDate(of: url)
    }

    static func modificationDate(of url: URL) -> Date? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return nil
        }
        return attributes[.modificationDate] as? Date
    }
}
