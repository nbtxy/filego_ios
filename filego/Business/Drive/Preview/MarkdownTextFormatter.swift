import Foundation

/// Markdown 工具栏的纯文本变换。
///
/// 只负责算出「替换哪一段、替换成什么、之后选区在哪」，不碰 UIKit。保持无状态，
/// 控制器拿到结果后通过 `UITextView` 的文本输入接口应用，这样编辑动作能进入
/// 系统的 undo 栈，而不是绕过去直接改 `text`。
nonisolated enum MarkdownTextFormatter {
    enum Action: Sendable {
        case bold
        case italic
        case heading
        case bulletList
        case quote
        case inlineCode
        case codeFence
        case link
    }

    struct Edit: Sendable {
        /// 在原文本中要替换的范围（UTF-16）。
        let range: NSRange
        let replacement: String
        /// 应用后在全文中的选区（UTF-16）。
        let selection: NSRange
    }

    static func edit(for action: Action, in text: String, selectedRange: NSRange) -> Edit? {
        let ns = text as NSString
        guard selectedRange.location >= 0,
              selectedRange.length >= 0,
              selectedRange.location <= ns.length,
              selectedRange.length <= ns.length - selectedRange.location
        else { return nil }

        switch action {
        case .bold:
            return wrap(
                ns: ns, range: selectedRange, prefix: "**", suffix: "**",
                placeholder: R.Strings.previewMarkdownPlaceholderBold.localizedString())
        case .italic:
            return wrap(
                ns: ns, range: selectedRange, prefix: "*", suffix: "*",
                placeholder: R.Strings.previewMarkdownPlaceholderItalic.localizedString())
        case .heading:
            return linePrefix(
                "## ", placeholder: R.Strings.previewMarkdownPlaceholderHeading.localizedString(),
                ns: ns, range: selectedRange)
        case .bulletList:
            return linePrefix(
                "- ", placeholder: R.Strings.previewMarkdownPlaceholderBulletList.localizedString(),
                ns: ns, range: selectedRange)
        case .quote:
            return linePrefix(
                "> ", placeholder: R.Strings.previewMarkdownPlaceholderQuote.localizedString(),
                ns: ns, range: selectedRange)
        case .inlineCode:
            return wrap(
                ns: ns, range: selectedRange, prefix: "`", suffix: "`",
                placeholder: R.Strings.previewMarkdownPlaceholderInlineCode.localizedString())
        case .codeFence:
            return codeFence(ns: ns, range: selectedRange)
        case .link:
            return link(ns: ns, range: selectedRange)
        }
    }

    // MARK: - 行内包裹

    private static func wrap(
        ns: NSString,
        range: NSRange,
        prefix: String,
        suffix: String,
        placeholder: String
    ) -> Edit {
        if range.length > 0 {
            let selected = ns.substring(with: range)
            return Edit(
                range: range,
                replacement: prefix + selected + suffix,
                // 保持原来的文本被选中，方便继续加别的格式。
                selection: NSRange(
                    location: range.location + prefix.utf16.count,
                    length: range.length
                )
            )
        }
        let replacement = prefix + placeholder + suffix
        return Edit(
            range: range,
            replacement: replacement,
            selection: NSRange(
                location: range.location + prefix.utf16.count,
                length: placeholder.utf16.count
            )
        )
    }

    private static func link(ns: NSString, range: NSRange) -> Edit {
        let url = "https://"
        if range.length > 0 {
            let selected = ns.substring(with: range)
            let replacement = "[" + selected + "](" + url + ")"
            return Edit(
                range: range,
                replacement: replacement,
                // 有选区时用户下一步大概率要填 URL。
                selection: NSRange(
                    location: range.location + 1 + range.length + 2,
                    length: url.utf16.count
                )
            )
        }
        let placeholder = R.Strings.previewMarkdownPlaceholderLinkText.localizedString()
        let replacement = "[" + placeholder + "](" + url + ")"
        return Edit(
            range: range,
            replacement: replacement,
            selection: NSRange(
                location: range.location + 1,
                length: placeholder.utf16.count
            )
        )
    }

    private static func codeFence(ns: NSString, range: NSRange) -> Edit {
        let fence = "```"
        if range.length > 0 {
            let selected = ns.substring(with: range)
            let body = selected.hasSuffix("\n") ? selected : selected + "\n"
            return Edit(
                range: range,
                replacement: fence + "\n" + body + fence,
                selection: NSRange(
                    location: range.location + fence.utf16.count + 1,
                    length: range.length
                )
            )
        }
        let placeholder = R.Strings.previewMarkdownPlaceholderCodeFence.localizedString()
        return Edit(
            range: range,
            replacement: fence + "\n" + placeholder + "\n" + fence,
            selection: NSRange(
                location: range.location + fence.utf16.count + 1,
                length: placeholder.utf16.count
            )
        )
    }

    // MARK: - 行前缀

    /// 给选区覆盖的每一行加前缀；空行跳过。没有选区时处理光标所在行。
    private static func linePrefix(
        _ prefix: String,
        placeholder: String,
        ns: NSString,
        range: NSRange
    ) -> Edit {
        let prefixLength = prefix.utf16.count

        guard range.length > 0 else {
            let start = lineStart(for: range.location, in: ns)
            let end = lineContentEnd(for: range.location, in: ns)
            let line = ns.substring(with: NSRange(location: start, length: end - start))
            if line.isEmpty {
                return Edit(
                    range: NSRange(location: start, length: 0),
                    replacement: prefix + placeholder,
                    selection: NSRange(location: start + prefixLength, length: placeholder.utf16.count)
                )
            }
            return Edit(
                range: NSRange(location: start, length: 0),
                replacement: prefix,
                selection: NSRange(location: range.location + prefixLength, length: 0)
            )
        }

        let start = lineStart(for: range.location, in: ns)
        let selectionEnd = range.location + range.length
        var blockEnd = selectionEnd
        // 选区以换行结尾时不要把下一行（通常是空行）也算进来。
        if blockEnd > range.location, ns.character(at: blockEnd - 1) == 0x0A {
            blockEnd -= 1
        }
        guard blockEnd > start else {
            return Edit(
                range: NSRange(location: start, length: 0),
                replacement: prefix + placeholder,
                selection: NSRange(location: start + prefixLength, length: placeholder.utf16.count)
            )
        }

        let block = ns.substring(with: NSRange(location: start, length: blockEnd - start))
        let lines = block.components(separatedBy: "\n")
        var origins: [Int] = []
        origins.reserveCapacity(lines.count)
        var cursor = start
        for (index, line) in lines.enumerated() {
            origins.append(cursor)
            cursor += line.utf16.count + (index == lines.count - 1 ? 0 : 1)
        }

        var prefixes = [String](repeating: "", count: lines.count)
        var hasPrefix = false
        for (index, line) in lines.enumerated() where !line.isEmpty {
            prefixes[index] = prefix
            hasPrefix = true
        }
        guard hasPrefix else {
            // 选中的全是空行：退化成在当前行插入模板。
            return Edit(
                range: NSRange(location: start, length: 0),
                replacement: prefix + placeholder,
                selection: NSRange(location: start + prefixLength, length: placeholder.utf16.count)
            )
        }

        let replacement = zip(prefixes, lines)
            .map { $0 + $1 }
            .joined(separator: "\n")

        func shifted(_ position: Int) -> Int {
            var shift = 0
            for (index, inserted) in prefixes.enumerated() where !inserted.isEmpty {
                if position >= origins[index] { shift += prefixLength }
            }
            return position + shift
        }

        let newStart = shifted(range.location)
        let newEnd = shifted(selectionEnd)
        return Edit(
            range: NSRange(location: start, length: blockEnd - start),
            replacement: replacement,
            selection: NSRange(location: newStart, length: max(0, newEnd - newStart))
        )
    }

    private static func lineStart(for location: Int, in ns: NSString) -> Int {
        guard location > 0 else { return 0 }
        let searchRange = NSRange(location: 0, length: min(location, ns.length))
        let newline = ns.range(of: "\n", options: .backwards, range: searchRange)
        return newline.location == NSNotFound ? 0 : newline.location + 1
    }

    private static func lineContentEnd(for location: Int, in ns: NSString) -> Int {
        guard location < ns.length else { return ns.length }
        let searchRange = NSRange(location: location, length: ns.length - location)
        let newline = ns.range(of: "\n", options: [], range: searchRange)
        return newline.location == NSNotFound ? ns.length : newline.location
    }
}
