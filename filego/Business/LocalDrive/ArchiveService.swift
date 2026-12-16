import Foundation
import StolnkCore
import zlib

/// 本地压缩与解压缩服务：
/// - `.zip`：委托给共享 `StolnkCore.StolnkZipArchive`（基于开源 `ZIPFoundation`，支持流式、ZIP64、GB18030 中文文件名与 Zip-Slip/Zip-Bomb 防护）。
/// - `.tar` / `.tar.gz` / `.tgz` / `.gz`：流式解压并内置溢出与体积安全上限。
nonisolated enum ArchiveService {
    enum ArchiveError: LocalizedError {
        case emptySelection
        case emptyArchive
        case unsupportedFormat
        case unsupportedMethod
        case encryptedArchive
        case corruptedArchive
        case compressionFailed

        var errorDescription: String? {
            switch self {
            case .emptySelection:
                return R.Strings.driveArchiveCompressFailed.localizedString()
            case .emptyArchive:
                return R.Strings.driveArchiveEmpty.localizedString()
            case .unsupportedFormat, .unsupportedMethod:
                return R.Strings.driveArchiveUnsupported.localizedString()
            case .encryptedArchive:
                return R.Strings.driveArchiveEncrypted.localizedString()
            case .corruptedArchive:
                return R.Strings.driveArchiveCorrupted.localizedString()
            case .compressionFailed:
                return R.Strings.driveArchiveCompressFailed.localizedString()
            }
        }
    }

    private enum Format {
        case zip
        case tar
        case tarGz
        case gz

        init?(fileName: String) {
            let lower = fileName.lowercased()
            if lower.hasSuffix(".tar.gz") || lower.hasSuffix(".tgz") {
                self = .tarGz
            } else if lower.hasSuffix(".zip") {
                self = .zip
            } else if lower.hasSuffix(".tar") {
                self = .tar
            } else if lower.hasSuffix(".gz") {
                self = .gz
            } else {
                return nil
            }
        }
    }

    private static let chunkSize = 64 * 1024
    private static let maxTarMetadataBytes: UInt64 = 1 * 1024 * 1024
    private static let maxArchiveEntries: Int = 100_000
    private static let maxExtractedTotalBytes: UInt64 = 8 * 1024 * 1024 * 1024

    /// 已经高度压缩的媒体或归档扩展名：直接 Store（免重复压缩 CPU 开销）。
    private static let storeExtensions: Set<String> = [
        "jpg", "jpeg", "png", "gif", "heic", "webp",
        "mp4", "mov", "m4v", "mkv", "avi",
        "mp3", "m4a", "aac", "flac",
        "zip", "gz", "tgz", "7z", "rar", "xz", "bz2"
    ]

    static func canExtract(fileName: String) -> Bool {
        Format(fileName: fileName) != nil
    }

    static func baseName(forArchive fileName: String) -> String {
        let lower = fileName.lowercased()
        if lower.hasSuffix(".tar.gz") {
            let trimmed = String(fileName.dropLast(".tar.gz".count))
            return trimmed.isEmpty ? "Archive" : trimmed
        }
        let stripped = (fileName as NSString).deletingPathExtension
        return stripped.isEmpty ? "Archive" : stripped
    }

    // MARK: - 压缩 (.zip)

    static func compress(sources: [URL], to destinationZip: URL) throws {
        do {
            try StolnkZipArchive.compress(
                sources: sources,
                to: destinationZip,
                storeExtensions: storeExtensions
            )
        } catch StolnkZipError.emptySelection {
            throw ArchiveError.emptySelection
        } catch {
            throw ArchiveError.compressionFailed
        }
    }

    // MARK: - 解压 (.zip / .tar / .tar.gz / .gz)

    static func extract(archiveAt sourceURL: URL, into destinationRoot: URL) throws {
        guard let format = Format(fileName: sourceURL.lastPathComponent) else {
            throw ArchiveError.unsupportedFormat
        }
        let fm = FileManager.default
        try fm.createDirectory(at: destinationRoot, withIntermediateDirectories: true)

        switch format {
        case .zip:
            do {
                try StolnkZipArchive.extract(
                    zipAt: sourceURL,
                    into: destinationRoot,
                    maxEntries: maxArchiveEntries,
                    maxTotalBytes: maxExtractedTotalBytes
                ) { rawPath in
                    safeDestinationURL(for: rawPath, inside: destinationRoot)
                }
            } catch StolnkZipError.encryptedArchive {
                throw ArchiveError.encryptedArchive
            } catch {
                throw ArchiveError.corruptedArchive
            }
        case .tar:
            try extractTar(at: sourceURL, into: destinationRoot, fileManager: fm)
        case .tarGz:
            let tempTar = fm.temporaryDirectory
                .appendingPathComponent("stolnk-untar-\(UUID().uuidString).tar")
            defer { try? fm.removeItem(at: tempTar) }
            try decompressGzip(at: sourceURL, to: tempTar)
            try extractTar(at: tempTar, into: destinationRoot, fileManager: fm)
        case .gz:
            let outputName = FileNameSanitizer.sanitize(baseName(forArchive: sourceURL.lastPathComponent))
            let target = destinationRoot.appendingPathComponent(outputName)
            try decompressGzip(at: sourceURL, to: target)
        }
    }

    // MARK: - GZIP 与 TAR 解压

    private static func decompressGzip(at sourceURL: URL, to destinationURL: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        fm.createFile(atPath: destinationURL.path, contents: nil)

        let inHandle = try FileHandle(forReadingFrom: sourceURL)
        defer { try? inHandle.close() }
        let outHandle = try FileHandle(forWritingTo: destinationURL)
        defer { try? outHandle.close() }

        var stream = z_stream()
        let initCode = inflateInit2_(
            &stream,
            MAX_WBITS + 32,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard initCode == Z_OK else { throw ArchiveError.corruptedArchive }
        defer { inflateEnd(&stream) }

        var outBuffer = [UInt8](repeating: 0, count: chunkSize)
        let outCapacity = outBuffer.count
        var totalWritten: UInt64 = 0

        while let chunk = try inHandle.read(upToCount: chunkSize), !chunk.isEmpty {
            var finished = false
            try chunk.withUnsafeBytes { inRaw in
                stream.next_in = UnsafeMutablePointer<Bytef>(
                    mutating: inRaw.bindMemory(to: Bytef.self).baseAddress
                )
                stream.avail_in = uInt(chunk.count)

                repeat {
                    var status: Int32 = Z_OK
                    let produced: Int = outBuffer.withUnsafeMutableBufferPointer { outBuf in
                        stream.next_out = outBuf.baseAddress
                        stream.avail_out = uInt(outCapacity)
                        status = inflate(&stream, Z_NO_FLUSH)
                        return outCapacity - Int(stream.avail_out)
                    }
                    if status == Z_NEED_DICT || status == Z_DATA_ERROR || status == Z_MEM_ERROR || status == Z_STREAM_ERROR {
                        throw ArchiveError.corruptedArchive
                    }
                    if produced > 0 {
                        let (nextWritten, overflow) = totalWritten.addingReportingOverflow(UInt64(produced))
                        guard !overflow, nextWritten <= maxExtractedTotalBytes else {
                            throw ArchiveError.corruptedArchive
                        }
                        totalWritten = nextWritten
                        try outHandle.write(contentsOf: outBuffer.prefix(produced))
                    }
                    if status == Z_STREAM_END {
                        finished = true
                        break
                    }
                } while stream.avail_out == 0
            }
            if finished { break }
        }
    }

    private static func copyBounded(
        from inHandle: FileHandle,
        byteCount: UInt64,
        to outHandle: FileHandle
    ) throws {
        var remaining = byteCount
        while remaining > 0 {
            let toRead = Int(min(UInt64(chunkSize), remaining))
            guard let chunk = try inHandle.read(upToCount: toRead), !chunk.isEmpty else {
                throw ArchiveError.corruptedArchive
            }
            try outHandle.write(contentsOf: chunk)
            remaining -= UInt64(chunk.count)
        }
    }

    private static func extractTar(
        at sourceURL: URL,
        into destinationRoot: URL,
        fileManager fm: FileManager
    ) throws {
        let handle = try FileHandle(forReadingFrom: sourceURL)
        defer { try? handle.close() }

        var pendingLongPath: String?
        var entryCount = 0
        var totalWritten: UInt64 = 0

        while let block = try handle.read(upToCount: 512), !block.isEmpty {
            guard block.count == 512 else { throw ArchiveError.corruptedArchive }
            if block.allSatisfy({ $0 == 0 }) { break }

            entryCount += 1
            guard entryCount <= maxArchiveEntries else { throw ArchiveError.corruptedArchive }

            let size = parseTarSize(block.subdata(in: 124..<136))
            let typeFlag = block[156]
            let (rounded, padOverflow) = size.addingReportingOverflow(511)
            guard !padOverflow else { throw ArchiveError.corruptedArchive }
            let paddedSize = rounded & ~UInt64(511)

            if typeFlag == UInt8(ascii: "L") {
                guard paddedSize <= maxTarMetadataBytes else { throw ArchiveError.corruptedArchive }
                if let nameBytes = try handle.read(upToCount: Int(paddedSize)) {
                    let trimmed = nameBytes.prefix(Int(size)).prefix { $0 != 0 }
                    pendingLongPath = String(data: Data(trimmed), encoding: .utf8)
                }
                continue
            }

            if typeFlag == UInt8(ascii: "x") {
                guard paddedSize <= maxTarMetadataBytes else { throw ArchiveError.corruptedArchive }
                if let paxBytes = try handle.read(upToCount: Int(paddedSize)),
                   let paxText = String(data: paxBytes.prefix(Int(size)), encoding: .utf8),
                   let paxPath = parsePaxPath(paxText) {
                    pendingLongPath = paxPath
                }
                continue
            }

            let rawPath: String
            if let override = pendingLongPath {
                rawPath = override
                pendingLongPath = nil
            } else {
                let namePart = tarNullTerminatedString(block.subdata(in: 0..<100))
                let prefixPart = tarNullTerminatedString(block.subdata(in: 345..<500))
                rawPath = prefixPart.isEmpty ? namePart : "\(prefixPart)/\(namePart)"
            }

            let isDirectory = typeFlag == UInt8(ascii: "5") || rawPath.hasSuffix("/")
            let isRegularFile = typeFlag == 0 || typeFlag == UInt8(ascii: "0") || typeFlag == UInt8(ascii: "7")

            if isDirectory {
                if let targetURL = safeDestinationURL(for: rawPath, inside: destinationRoot) {
                    try fm.createDirectory(at: targetURL, withIntermediateDirectories: true)
                }
                if paddedSize > 0 {
                    let cur = try handle.offset()
                    try handle.seek(toOffset: cur + paddedSize)
                }
            } else if isRegularFile {
                let (nextTotal, sizeOverflow) = totalWritten.addingReportingOverflow(size)
                guard !sizeOverflow, nextTotal <= maxExtractedTotalBytes else {
                    throw ArchiveError.corruptedArchive
                }
                totalWritten = nextTotal

                if let targetURL = safeDestinationURL(for: rawPath, inside: destinationRoot) {
                    try fm.createDirectory(
                        at: targetURL.deletingLastPathComponent(),
                        withIntermediateDirectories: true
                    )
                    fm.createFile(atPath: targetURL.path, contents: nil)
                    let outHandle = try FileHandle(forWritingTo: targetURL)
                    defer { try? outHandle.close() }
                    try copyBounded(from: handle, byteCount: size, to: outHandle)
                    let remainder = paddedSize - size
                    if remainder > 0 {
                        let cur = try handle.offset()
                        try handle.seek(toOffset: cur + remainder)
                    }
                } else if paddedSize > 0 {
                    let cur = try handle.offset()
                    try handle.seek(toOffset: cur + paddedSize)
                }
            } else if paddedSize > 0 {
                let cur = try handle.offset()
                try handle.seek(toOffset: cur + paddedSize)
            }
        }
    }

    private static func parseTarSize(_ field: Data) -> UInt64 {
        guard let first = field.first else { return 0 }
        if (first & 0x80) != 0 {
            var value: UInt64 = 0
            for byte in field.dropFirst().suffix(8) {
                value = (value << 8) | UInt64(byte)
            }
            return value
        }
        let text = tarNullTerminatedString(field).trimmingCharacters(in: .whitespaces)
        return UInt64(text, radix: 8) ?? 0
    }

    private static func tarNullTerminatedString(_ data: Data) -> String {
        let slice = Data(data.prefix { $0 != 0 })
        if let utf8 = String(data: slice, encoding: .utf8) { return utf8 }
        let gb18030 = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
            )
        )
        return String(data: slice, encoding: gb18030) ?? String(data: slice, encoding: .isoLatin1) ?? ""
    }

    private static func parsePaxPath(_ pax: String) -> String? {
        var index = pax.startIndex
        while index < pax.endIndex {
            guard let spaceIdx = pax[index...].firstIndex(of: " "),
                  let length = Int(pax[index..<spaceIdx]),
                  length > 0 else { break }
            let recordEnd = pax.utf8.index(index, offsetBy: length, limitedBy: pax.utf8.endIndex)
                .flatMap { String.Index($0, within: pax) } ?? pax.endIndex
            let bodyStart = pax.index(after: spaceIdx)
            if bodyStart < recordEnd {
                var record = String(pax[bodyStart..<recordEnd])
                if record.hasSuffix("\n") { record.removeLast() }
                if record.hasPrefix("path=") {
                    return String(record.dropFirst("path=".count))
                }
            }
            index = recordEnd
        }
        return nil
    }

    /// 过滤 `__MACOSX`、AppleDouble `._*` 与 `..` 路径穿越，确保目标严格位于根目录内。
    private static func safeDestinationURL(for rawPath: String, inside root: URL) -> URL? {
        let normalized = rawPath.replacingOccurrences(of: "\\", with: "/")
        let rawComponents = normalized.split(separator: "/", omittingEmptySubsequences: true)
        guard !rawComponents.isEmpty else { return nil }

        var cleanComponents: [String] = []
        for piece in rawComponents {
            let str = String(piece)
            if str == "." { continue }
            if str == ".." || str == "__MACOSX" || str == ".DS_Store" || str.hasPrefix("._") {
                return nil
            }
            let safe = FileNameSanitizer.sanitize(str)
            guard !safe.isEmpty, safe != ".", safe != ".." else { return nil }
            cleanComponents.append(safe)
        }
        guard !cleanComponents.isEmpty else { return nil }

        let resolvedRoot = root.resolvingSymlinksInPath().standardizedFileURL
        var target = resolvedRoot
        for comp in cleanComponents {
            target.appendPathComponent(comp)
        }
        let rootPath = resolvedRoot.path
        let targetPath = target.standardizedFileURL.path
        guard targetPath.hasPrefix(rootPath + "/") else { return nil }
        return target
    }
}
