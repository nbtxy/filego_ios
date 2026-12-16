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

    enum Failure: Error, LocalizedError {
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

    static func load(from url: URL) throws -> String {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.count <= maximumByteCount else { throw Failure.tooLarge(data.count) }
        guard let text = decode(data) else { throw Failure.undecodable }
        return normalizeLineEndings(text)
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
