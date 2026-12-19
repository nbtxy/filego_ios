import Foundation

/// 把下载到本地的 .md 文件读成字符串。
///
/// 编码是这里的主要难点：网盘里的 md 不保证是 UTF-8，国内常见 GB18030/GBK 编码的中文文档，
/// 直接按 UTF-8 解会得到乱码——这是「渲染效果不对」的第二大成因。
/// `nonisolated`：读文件 + 猜编码是纯计算，调用方就是要把它甩到主线程之外跑
/// （见 MarkdownPreviewController 的 `Task.detached`）——大文件在主线程解码会卡界面。
/// 本 target 开了 SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor，不写就绑主线程了。
nonisolated enum MarkdownSource {
    /// 超过这个大小就不进 WebView 渲染，降级到 QuickLook 纯文本。
    /// marked + highlight.js 在主线程解析数 MB 文本会明显卡顿。
    static let maximumByteCount = 2 * 1024 * 1024

    enum Failure: Error, LocalizedError, Sendable {
        case tooLarge(Int)
        case undecodable

        var errorDescription: String? {
            switch self {
            case .tooLarge:
                return R.Strings.previewMarkdownTooLarge.localizedString()
            case .undecodable:
                return R.Strings.previewMarkdownUndecodable.localizedString()
            }
        }
    }

    /// 原始换行风格。编辑时在内存里统一成 `\n`，写回时还原，避免一次编辑把
    /// Windows 文件整体改写成 LF（diff 会变成整文件改动）。
    enum LineEnding: Sendable, Equatable {
        case lf
        case crlf
        case cr

        var sequence: String {
            switch self {
            case .lf: return "\n"
            case .crlf: return "\r\n"
            case .cr: return "\r"
            }
        }

        /// 以出现次数最多的换行风格为准；完全没有换行时按 LF 处理。
        static func detect(in text: String) -> LineEnding {
            var crlf = 0
            var lf = 0
            var cr = 0
            let bytes = Array(text.utf8)
            var index = 0
            while index < bytes.count {
                let byte = bytes[index]
                if byte == 0x0D {
                    if index + 1 < bytes.count, bytes[index + 1] == 0x0A {
                        crlf += 1
                        index += 2
                        continue
                    }
                    cr += 1
                } else if byte == 0x0A {
                    lf += 1
                }
                index += 1
            }
            if crlf >= lf, crlf >= cr, crlf > 0 { return .crlf }
            if cr > lf, cr > 0 { return .cr }
            return .lf
        }

        func apply(to text: String) -> String {
            guard self != .lf else { return text }
            return text.replacingOccurrences(of: "\n", with: sequence)
        }
    }

    /// 预览与编辑共用的一次读取结果。`text` 已统一成 LF。
    struct Document: Sendable {
        let text: String
        let lineEnding: LineEnding
    }

    static func loadDocument(from url: URL) throws -> Document {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.count <= maximumByteCount else { throw Failure.tooLarge(data.count) }
        guard let decoded = decode(data) else { throw Failure.undecodable }
        return Document(
            text: normalizeLineEndings(decoded),
            lineEnding: LineEnding.detect(in: decoded)
        )
    }

    static func load(from url: URL) throws -> String {
        try loadDocument(from: url).text
    }

    /// 编辑保存：一律 UTF-8，换行风格沿用编辑开始时的文件。
    static func encode(_ text: String, lineEnding: LineEnding) -> Data {
        Data(lineEnding.apply(to: normalizeLineEndings(text)).utf8)
    }

    // MARK: - 解码

    static func decode(_ data: Data) -> String? {
        if data.isEmpty { return "" }

        let gb18030Raw = CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        )
        let suggested: [UInt] = [
            String.Encoding.utf8.rawValue,
            gb18030Raw,
            String.Encoding.utf16.rawValue,
            String.Encoding.shiftJIS.rawValue,
            String.Encoding.windowsCP1252.rawValue,
        ]
        var converted: NSString?
        let detected = NSString.stringEncoding(
            for: data,
            encodingOptions: [
                .suggestedEncodingsKey: suggested,
                .allowLossyKey: false,
            ],
            convertedString: &converted,
            usedLossyConversion: nil
        )
        if detected != 0, let text = converted as String? {
            return text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
        }
        return String(data: data, encoding: .isoLatin1)
    }

    private static func normalizeLineEndings(_ text: String) -> String {
        guard text.contains("\r") else { return text }
        return text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }
}
