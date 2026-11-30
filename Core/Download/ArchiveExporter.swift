import CoreGraphics
import Foundation

public enum JMExportFormat: String, CaseIterable, Sendable, Identifiable {
    case cbz
    case pdf

    public var id: String { rawValue }

    public var fileExtension: String {
        switch self {
        case .cbz:
            return "cbz"
        case .pdf:
            return "pdf"
        }
    }

    public var displayTitle: String {
        switch self {
        case .cbz:
            return "CBZ (.cbz)"
        case .pdf:
            return "PDF (.pdf)"
        }
    }
}

public enum JMArchiveExportError: Error, LocalizedError, Sendable, Equatable {
    case noDownloadedPagesFound(albumId: String)
    case invalidSourceImage(path: String)
    case outputCreationFailed(path: String)
    case pdfGenerationFailed(reason: String)
    case archiveTooLargeForZIP32
    case cancelled

    public var errorDescription: String? {
        switch self {
        case let .noDownloadedPagesFound(albumId):
            return "未找到作品 JM\(albumId) 的已下载本地图片页面。"
        case let .invalidSourceImage(path):
            return "无法读取或解码源图片文件：\(path)"
        case let .outputCreationFailed(path):
            return "无法创建导出文件：\(path)"
        case let .pdfGenerationFailed(reason):
            return "PDF 合成失败：\(reason)"
        case .archiveTooLargeForZIP32:
            return "导出体积超出标准 32 位 ZIP/CBZ 归档上限。"
        case .cancelled:
            return "导出操作已取消。"
        }
    }
}

public struct JMExportedArchive: Sendable, Equatable, Identifiable {
    public let id: String
    public let albumId: String
    public let chapterId: String?
    public let format: JMExportFormat
    public let fileURL: URL
    public let pageCount: Int
    public let byteSize: Int64

    public init(
        id: String? = nil,
        albumId: String,
        chapterId: String? = nil,
        format: JMExportFormat,
        fileURL: URL,
        pageCount: Int,
        byteSize: Int64
    ) {
        self.id = id ?? fileURL.path
        self.albumId = albumId
        self.chapterId = chapterId
        self.format = format
        self.fileURL = fileURL
        self.pageCount = pageCount
        self.byteSize = byteSize
    }
}

public enum ArchiveExporter {
    private static let supportedImageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "webp", "gif"
    ]
    private static let streamChunkSize = 64 * 1024

    private static let zipLocalHeaderSignature: UInt32 = 0x0403_4b50
    private static let zipCentralHeaderSignature: UInt32 = 0x0201_4b50
    private static let zipEndOfCentralDirectorySignature: UInt32 = 0x0605_4b50
    private static let zipVersionNeeded: UInt16 = 20
    private static let zipVersionMadeByUnix: UInt16 = 0x0314
    private static let zipUTF8Flag: UInt16 = 0x0800
    private static let zipCompressionStore: UInt16 = 0
    private static let zipUnixRegularFileAttrs: UInt32 = UInt32(0o100644) << 16

    private static let crc32Table: [UInt32] = (0..<256).map { index in
        var value = UInt32(index)
        for _ in 0..<8 {
            if (value & 1) != 0 {
                value = (value >> 1) ^ 0xEDB8_8320
            } else {
                value >>= 1
            }
        }
        return value
    }

    private enum ZIPArchiveSource {
        case file(URL)
        case data(Data, modificationDate: Date)
    }

    private struct ZIPArchiveEntry {
        let archivePath: String
        let source: ZIPArchiveSource
    }

    private struct CentralDirectoryRecord {
        let nameData: Data
        let dosTime: UInt16
        let dosDate: UInt16
        let crc32: UInt32
        let size: UInt32
        let localHeaderOffset: UInt32
    }

    // MARK: - Temporary Export Cleanup

    private static let activePartFileSafetyAge: TimeInterval = 300

    /// Removes expired temporary export files (or all non-excluded files when `maxAge <= 0`) inside the export directory,
    /// protecting explicitly excluded active files and recently active `.part` staging files.
    public static func cleanupTemporaryExports(
        olderThan maxAge: TimeInterval = 3600,
        outputDirectoryURL: URL? = nil,
        excluding excludedURLs: Set<URL> = []
    ) {
        let directoryURL = resolveOutputDirectoryURL(outputDirectoryURL)
        let fileManager = FileManager.default
        guard isDirectory(directoryURL, fileManager: fileManager),
              let entries = try? fileManager.contentsOfDirectory(
                  at: directoryURL,
                  includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey, .creationDateKey],
                  options: []
              ) else {
            return
        }

        let normalizedExcludedPaths = Set(
            excludedURLs.map { $0.resolvingSymlinksInPath().standardizedFileURL.path }
        )

        let now = Date()
        for fileURL in entries {
            let values = try? fileURL.resourceValues(
                forKeys: [.isDirectoryKey, .contentModificationDateKey, .creationDateKey]
            )
            if values?.isDirectory == true {
                continue
            }

            let normalizedPath = fileURL.resolvingSymlinksInPath().standardizedFileURL.path
            if normalizedExcludedPaths.contains(normalizedPath) {
                continue
            }

            let referenceDate = values?.contentModificationDate
                ?? values?.creationDate
                ?? ((try? fileManager.attributesOfItem(atPath: fileURL.path)[.modificationDate]) as? Date)

            let isPartFile = fileURL.pathExtension.lowercased() == "part"
            if maxAge <= 0 {
                if isPartFile {
                    guard let referenceDate,
                          now.timeIntervalSince(referenceDate) >= activePartFileSafetyAge else {
                        continue
                    }
                }
                try? fileManager.removeItem(at: fileURL)
                continue
            }

            guard let referenceDate else { continue }

            if now.timeIntervalSince(referenceDate) >= maxAge {
                try? fileManager.removeItem(at: fileURL)
            }
        }
    }

    // MARK: - High-Level Album & Chapter Export

    /// Exports an entire downloaded album (or explicit chapter subset) into `.cbz` or `.pdf`.
    public static func exportAlbum(
        albumId: String,
        albumTitle: String,
        chapters: [(chapterOrder: Int, chapterId: String)]? = nil,
        format: JMExportFormat,
        documentsURL: URL? = nil,
        outputDirectoryURL: URL? = nil,
        metadata: JMOfflineMetadata? = nil
    ) async throws -> JMExportedArchive {
        try checkCancellation()

        guard let cleanAlbumId = normalizedIdentifier(albumId) else {
            throw JMArchiveExportError.noDownloadedPagesFound(
                albumId: albumId.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }

        let resolvedDocsURL = try resolveDocumentsURL(documentsURL, albumId: cleanAlbumId)
        let entries: [(archivePath: String, fileURL: URL)]

        if let explicitChapters = chapters {
            let ordered = explicitChapters.enumerated().sorted { lhs, rhs in
                if lhs.element.chapterOrder != rhs.element.chapterOrder {
                    return lhs.element.chapterOrder < rhs.element.chapterOrder
                }
                return lhs.offset < rhs.offset
            }

            var collected: [(archivePath: String, fileURL: URL)] = []
            var seenChapterIds: Set<String> = []

            for (_, chapter) in ordered {
                try checkCancellation()
                guard let cleanChapterId = normalizedIdentifier(chapter.chapterId),
                      seenChapterIds.insert(cleanChapterId).inserted else {
                    continue
                }
                let pageURLs = JMOfflineLocator.localPageFileURLs(
                    albumId: cleanAlbumId,
                    albumTitle: albumTitle,
                    chapterSort: chapter.chapterOrder,
                    photoId: cleanChapterId,
                    documentsURL: resolvedDocsURL
                )
                guard !pageURLs.isEmpty else { continue }

                let folderName = String(format: "%03d_%@", max(0, chapter.chapterOrder), cleanChapterId)
                for pageURL in pageURLs {
                    collected.append((archivePath: "\(folderName)/\(pageURL.lastPathComponent)", fileURL: pageURL))
                }
            }
            entries = collected
        } else {
            entries = try scanAlbumEntries(
                albumId: cleanAlbumId,
                albumTitle: albumTitle,
                documentsURL: resolvedDocsURL
            )
        }

        guard !entries.isEmpty else {
            throw JMArchiveExportError.noDownloadedPagesFound(albumId: cleanAlbumId)
        }

        let outputDirectory = resolveOutputDirectoryURL(outputDirectoryURL)
        let sanitizedTitle = JMOfflineLocator.sanitizeTitle(albumTitle)
        let filename = "JM\(cleanAlbumId)_\(sanitizedTitle).\(format.fileExtension)"
        let destinationURL = outputDirectory.appendingPathComponent(filename, isDirectory: false)

        let comicInfoXML: Data?
        if format == .cbz {
            let resolvedMetadata = metadata ?? JMOfflineLocator.loadMetadata(
                albumId: cleanAlbumId,
                albumTitle: albumTitle,
                documentsURL: resolvedDocsURL
            )
            comicInfoXML = buildComicInfoXML(
                albumId: cleanAlbumId,
                albumTitle: albumTitle,
                pageCount: entries.count,
                metadata: resolvedMetadata,
                chapterOrder: nil,
                chapterId: nil
            )
        } else {
            comicInfoXML = nil
        }

        let byteSize = try buildArchive(
            entries: entries,
            format: format,
            destinationURL: destinationURL,
            comicInfoXML: comicInfoXML
        )
        return JMExportedArchive(
            albumId: cleanAlbumId,
            chapterId: nil,
            format: format,
            fileURL: destinationURL,
            pageCount: entries.count,
            byteSize: byteSize
        )
    }

    /// Exports a single downloaded chapter into `.cbz` or `.pdf`.
    public static func exportChapter(
        albumId: String,
        albumTitle: String,
        chapterOrder: Int,
        chapterId: String,
        format: JMExportFormat,
        documentsURL: URL? = nil,
        outputDirectoryURL: URL? = nil,
        metadata: JMOfflineMetadata? = nil
    ) async throws -> JMExportedArchive {
        try checkCancellation()

        guard let cleanAlbumId = normalizedIdentifier(albumId) else {
            throw JMArchiveExportError.noDownloadedPagesFound(
                albumId: albumId.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        guard let cleanChapterId = normalizedIdentifier(chapterId) else {
            throw JMArchiveExportError.noDownloadedPagesFound(albumId: cleanAlbumId)
        }

        let resolvedDocsURL = try resolveDocumentsURL(documentsURL, albumId: cleanAlbumId)
        let pageURLs = JMOfflineLocator.localPageFileURLs(
            albumId: cleanAlbumId,
            albumTitle: albumTitle,
            chapterSort: chapterOrder,
            photoId: cleanChapterId,
            documentsURL: resolvedDocsURL
        )

        guard !pageURLs.isEmpty else {
            throw JMArchiveExportError.noDownloadedPagesFound(albumId: cleanAlbumId)
        }

        let chapterFolder = String(format: "%03d_%@", max(0, chapterOrder), cleanChapterId)
        let entries = pageURLs.map { (archivePath: "\(chapterFolder)/\($0.lastPathComponent)", fileURL: $0) }

        let outputDirectory = resolveOutputDirectoryURL(outputDirectoryURL)
        let sanitizedTitle = JMOfflineLocator.sanitizeTitle(albumTitle)
        let chapterTag = String(format: "Ch%03d", max(0, chapterOrder))
        let filename = "JM\(cleanAlbumId)_\(sanitizedTitle)_\(chapterTag).\(format.fileExtension)"
        let destinationURL = outputDirectory.appendingPathComponent(filename, isDirectory: false)

        let comicInfoXML: Data?
        if format == .cbz {
            let resolvedMetadata = metadata ?? JMOfflineLocator.loadMetadata(
                albumId: cleanAlbumId,
                albumTitle: albumTitle,
                documentsURL: resolvedDocsURL
            )
            comicInfoXML = buildComicInfoXML(
                albumId: cleanAlbumId,
                albumTitle: albumTitle,
                pageCount: pageURLs.count,
                metadata: resolvedMetadata,
                chapterOrder: chapterOrder,
                chapterId: cleanChapterId
            )
        } else {
            comicInfoXML = nil
        }

        let byteSize = try buildArchive(
            entries: entries,
            format: format,
            destinationURL: destinationURL,
            comicInfoXML: comicInfoXML
        )
        return JMExportedArchive(
            albumId: cleanAlbumId,
            chapterId: cleanChapterId,
            format: format,
            fileURL: destinationURL,
            pageCount: pageURLs.count,
            byteSize: byteSize
        )
    }

    // MARK: - ComicInfo.xml Generation

    internal static func buildComicInfoXML(
        albumId: String,
        albumTitle: String,
        pageCount: Int,
        metadata: JMOfflineMetadata?,
        chapterOrder: Int? = nil,
        chapterId: String? = nil
    ) -> Data {
        let metaTitle = metadata?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let fallbackTitle = albumTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let seriesTitle: String
        if !metaTitle.isEmpty {
            seriesTitle = metaTitle
        } else if !fallbackTitle.isEmpty {
            seriesTitle = fallbackTitle
        } else {
            seriesTitle = "JM\(albumId)"
        }

        let entryTitle: String
        if let chapterId {
            let chapterMetaTitle = metadata?.chapters
                .first(where: { $0.chapterId == chapterId })?
                .chapterTitle
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !chapterMetaTitle.isEmpty {
                entryTitle = chapterMetaTitle
            } else if let chapterOrder, chapterOrder > 0 {
                entryTitle = "\(seriesTitle) - 第 \(chapterOrder) 话"
            } else {
                entryTitle = seriesTitle
            }
        } else {
            entryTitle = seriesTitle
        }

        let writers = orderedUniqueNonEmpty(metadata?.authors ?? []).joined(separator: ", ")
        let summary = metadata?.albumDescription.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let tags = orderedUniqueNonEmpty(metadata?.tags ?? []).joined(separator: ", ")
        let webURL = "https://18comic.vip/album/\(albumId)"
        let notes = "JM\(albumId)"

        var lines: [String] = [
            #"<?xml version="1.0" encoding="UTF-8"?>"#,
            #"<ComicInfo xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xmlns:xsd="http://www.w3.org/2001/XMLSchema">"#,
            "  <Title>\(xmlEscape(entryTitle))</Title>",
            "  <Series>\(xmlEscape(seriesTitle))</Series>"
        ]

        if let chapterOrder {
            lines.append("  <Number>\(max(0, chapterOrder))</Number>")
        }
        if !writers.isEmpty {
            lines.append("  <Writer>\(xmlEscape(writers))</Writer>")
        }
        if !summary.isEmpty {
            lines.append("  <Summary>\(xmlEscape(summary))</Summary>")
        }
        if !tags.isEmpty {
            lines.append("  <Tags>\(xmlEscape(tags))</Tags>")
        }
        lines.append("  <PageCount>\(max(0, pageCount))</PageCount>")
        lines.append("  <Web>\(xmlEscape(webURL))</Web>")
        lines.append("  <Notes>\(xmlEscape(notes))</Notes>")
        lines.append("</ComicInfo>")

        let xmlString = lines.joined(separator: "\n") + "\n"
        return Data(xmlString.utf8)
    }

    // MARK: - CRC-32 & Uncompressed STORE ZIP

    /// Computes standard IEEE 802.3 CRC-32 ("123456789" -> 0xCBF43926).
    public static func crc32(_ data: Data) -> UInt32 {
        updateCRC32(0xFFFF_FFFF, data: data) ^ 0xFFFF_FFFF
    }

    /// Writes a standard PKWARE ZIP archive using uncompressed STORE mode (method 0) and UTF-8 filenames.
    public static func buildUncompressedZIP(
        entries: [(archivePath: String, fileURL: URL)],
        destinationURL: URL
    ) throws -> Int64 {
        let wrapped = entries.map {
            ZIPArchiveEntry(archivePath: $0.archivePath, source: .file($0.fileURL))
        }
        return try buildUncompressedZIP(entries: wrapped, destinationURL: destinationURL)
    }

    private static func buildUncompressedZIP(
        entries: [ZIPArchiveEntry],
        destinationURL: URL
    ) throws -> Int64 {
        try checkCancellation()

        guard entries.count <= Int(UInt16.max) else {
            throw JMArchiveExportError.archiveTooLargeForZIP32
        }

        let fileManager = FileManager.default
        let parentDir = destinationURL.deletingLastPathComponent()
        do {
            try fileManager.createDirectory(at: parentDir, withIntermediateDirectories: true)
        } catch {
            throw JMArchiveExportError.outputCreationFailed(path: destinationURL.path)
        }

        let tempURL = parentDir.appendingPathComponent(".\(destinationURL.lastPathComponent).\(UUID().uuidString).part")
        defer {
            if fileManager.fileExists(atPath: tempURL.path) {
                try? fileManager.removeItem(at: tempURL)
            }
        }

        guard fileManager.createFile(atPath: tempURL.path, contents: nil) else {
            throw JMArchiveExportError.outputCreationFailed(path: destinationURL.path)
        }

        let outputHandle: FileHandle
        do {
            outputHandle = try FileHandle(forWritingTo: tempURL)
        } catch {
            throw JMArchiveExportError.outputCreationFailed(path: destinationURL.path)
        }

        var isOutputClosed = false
        defer {
            if !isOutputClosed {
                try? outputHandle.close()
            }
        }

        var currentOffset: UInt64 = 0
        var records: [CentralDirectoryRecord] = []
        records.reserveCapacity(entries.count)

        for entry in entries {
            try checkCancellation()

            let normalizedPath = normalizeArchivePath(entry.archivePath)
            guard !normalizedPath.isEmpty else {
                throw JMArchiveExportError.outputCreationFailed(path: entry.archivePath)
            }
            let nameData = Data(normalizedPath.utf8)
            guard nameData.count <= Int(UInt16.max) else {
                throw JMArchiveExportError.archiveTooLargeForZIP32
            }

            let modDate: Date
            let entryCRC: UInt32
            let entrySize: UInt32

            switch entry.source {
            case let .file(fileURL):
                let resourceValues = try? fileURL.resourceValues(
                    forKeys: [.isRegularFileKey, .contentModificationDateKey]
                )
                guard resourceValues?.isRegularFile == true else {
                    throw JMArchiveExportError.invalidSourceImage(path: fileURL.path)
                }
                modDate = resourceValues?.contentModificationDate ?? Date()
                (entryCRC, entrySize) = try computeCRC32AndSize(for: fileURL)

            case let .data(payload, payloadModDate):
                guard UInt64(payload.count) <= UInt64(UInt32.max) else {
                    throw JMArchiveExportError.archiveTooLargeForZIP32
                }
                modDate = payloadModDate
                entryCRC = crc32(payload)
                entrySize = UInt32(payload.count)
            }

            let (dosTime, dosDate) = dosDateTime(from: modDate)

            guard currentOffset <= UInt64(UInt32.max) else {
                throw JMArchiveExportError.archiveTooLargeForZIP32
            }
            let localHeaderOffset = UInt32(currentOffset)
            let localHeaderSize = UInt64(30) + UInt64(nameData.count)
            let entrySpan = localHeaderSize + UInt64(entrySize)
            guard currentOffset + entrySpan <= UInt64(UInt32.max) else {
                throw JMArchiveExportError.archiveTooLargeForZIP32
            }

            var localHeader = Data(capacity: 30 + nameData.count)
            localHeader.appendLittleEndian(zipLocalHeaderSignature)
            localHeader.appendLittleEndian(zipVersionNeeded)
            localHeader.appendLittleEndian(zipUTF8Flag)
            localHeader.appendLittleEndian(zipCompressionStore)
            localHeader.appendLittleEndian(dosTime)
            localHeader.appendLittleEndian(dosDate)
            localHeader.appendLittleEndian(entryCRC)
            localHeader.appendLittleEndian(entrySize)
            localHeader.appendLittleEndian(entrySize)
            localHeader.appendLittleEndian(UInt16(nameData.count))
            localHeader.appendLittleEndian(UInt16(0))
            localHeader.append(nameData)

            try writeData(localHeader, to: outputHandle, destinationPath: destinationURL.path)

            switch entry.source {
            case let .file(fileURL):
                try streamFileContents(
                    from: fileURL,
                    expectedByteCount: UInt64(entrySize),
                    to: outputHandle,
                    destinationPath: destinationURL.path
                )
            case let .data(payload, _):
                try writeData(payload, to: outputHandle, destinationPath: destinationURL.path)
            }

            currentOffset += entrySpan
            records.append(
                CentralDirectoryRecord(
                    nameData: nameData,
                    dosTime: dosTime,
                    dosDate: dosDate,
                    crc32: entryCRC,
                    size: entrySize,
                    localHeaderOffset: localHeaderOffset
                )
            )
        }

        guard currentOffset <= UInt64(UInt32.max) else {
            throw JMArchiveExportError.archiveTooLargeForZIP32
        }
        let centralDirectoryOffset = UInt32(currentOffset)
        var centralDirectorySize: UInt64 = 0

        for record in records {
            try checkCancellation()

            var centralHeader = Data(capacity: 46 + record.nameData.count)
            centralHeader.appendLittleEndian(zipCentralHeaderSignature)
            centralHeader.appendLittleEndian(zipVersionMadeByUnix)
            centralHeader.appendLittleEndian(zipVersionNeeded)
            centralHeader.appendLittleEndian(zipUTF8Flag)
            centralHeader.appendLittleEndian(zipCompressionStore)
            centralHeader.appendLittleEndian(record.dosTime)
            centralHeader.appendLittleEndian(record.dosDate)
            centralHeader.appendLittleEndian(record.crc32)
            centralHeader.appendLittleEndian(record.size)
            centralHeader.appendLittleEndian(record.size)
            centralHeader.appendLittleEndian(UInt16(record.nameData.count))
            centralHeader.appendLittleEndian(UInt16(0))
            centralHeader.appendLittleEndian(UInt16(0))
            centralHeader.appendLittleEndian(UInt16(0))
            centralHeader.appendLittleEndian(UInt16(0))
            centralHeader.appendLittleEndian(zipUnixRegularFileAttrs)
            centralHeader.appendLittleEndian(record.localHeaderOffset)
            centralHeader.append(record.nameData)

            let recordSpan = UInt64(centralHeader.count)
            guard centralDirectorySize + recordSpan <= UInt64(UInt32.max),
                  currentOffset + recordSpan <= UInt64(UInt32.max) else {
                throw JMArchiveExportError.archiveTooLargeForZIP32
            }

            try writeData(centralHeader, to: outputHandle, destinationPath: destinationURL.path)
            centralDirectorySize += recordSpan
            currentOffset += recordSpan
        }

        guard currentOffset + 22 <= UInt64(UInt32.max) else {
            throw JMArchiveExportError.archiveTooLargeForZIP32
        }

        var eocd = Data(capacity: 22)
        eocd.appendLittleEndian(zipEndOfCentralDirectorySignature)
        eocd.appendLittleEndian(UInt16(0))
        eocd.appendLittleEndian(UInt16(0))
        eocd.appendLittleEndian(UInt16(records.count))
        eocd.appendLittleEndian(UInt16(records.count))
        eocd.appendLittleEndian(UInt32(centralDirectorySize))
        eocd.appendLittleEndian(centralDirectoryOffset)
        eocd.appendLittleEndian(UInt16(0))

        try writeData(eocd, to: outputHandle, destinationPath: destinationURL.path)
        currentOffset += 22

        do {
            try outputHandle.close()
            isOutputClosed = true
        } catch {
            throw JMArchiveExportError.outputCreationFailed(path: destinationURL.path)
        }

        try atomicallyInstallOutput(from: tempURL, to: destinationURL, fileManager: fileManager)
        return Int64(currentOffset)
    }

    // MARK: - Streaming CoreGraphics PDF Synthesis

    /// Streams ordered page images directly to disk via CoreGraphics PDF context,
    /// decoding and releasing each page inside its own `autoreleasepool`.
    public static func buildPDF(pageFileURLs: [URL], destinationURL: URL) throws -> Int64 {
        try checkCancellation()

        guard !pageFileURLs.isEmpty else {
            throw JMArchiveExportError.pdfGenerationFailed(reason: "没有可用于生成 PDF 的本地图片页面。")
        }

        let fileManager = FileManager.default
        let parentDir = destinationURL.deletingLastPathComponent()
        do {
            try fileManager.createDirectory(at: parentDir, withIntermediateDirectories: true)
        } catch {
            throw JMArchiveExportError.outputCreationFailed(path: destinationURL.path)
        }

        let tempURL = parentDir.appendingPathComponent(".\(destinationURL.lastPathComponent).\(UUID().uuidString).part")
        defer {
            if fileManager.fileExists(atPath: tempURL.path) {
                try? fileManager.removeItem(at: tempURL)
            }
        }

        guard let pdfContext = CGContext(tempURL as CFURL, mediaBox: nil, nil) else {
            throw JMArchiveExportError.outputCreationFailed(path: destinationURL.path)
        }

        var isPDFClosed = false
        defer {
            if !isPDFClosed {
                pdfContext.closePDF()
            }
        }

        for pageURL in pageFileURLs {
            try autoreleasepool {
                try checkCancellation()

                let data: Data
                do {
                    data = try Data(contentsOf: pageURL, options: [.mappedIfSafe])
                } catch {
                    throw JMArchiveExportError.invalidSourceImage(path: pageURL.path)
                }

                guard !data.isEmpty else {
                    throw JMArchiveExportError.invalidSourceImage(path: pageURL.path)
                }

                let cgImage: CGImage
                do {
                    cgImage = try JMImageDescrambler.decodeCGImage(data)
                } catch {
                    throw JMArchiveExportError.invalidSourceImage(path: pageURL.path)
                }

                guard cgImage.width > 0, cgImage.height > 0 else {
                    throw JMArchiveExportError.invalidSourceImage(path: pageURL.path)
                }

                let mediaBox = CGRect(
                    x: 0,
                    y: 0,
                    width: CGFloat(cgImage.width),
                    height: CGFloat(cgImage.height)
                )
                let mediaBoxData = withUnsafeBytes(of: mediaBox) { Data($0) }
                let pageInfo: [CFString: Any] = [
                    kCGPDFContextMediaBox: mediaBoxData as CFData
                ]

                pdfContext.beginPDFPage(pageInfo as CFDictionary)
                pdfContext.draw(cgImage, in: mediaBox)
                pdfContext.endPDFPage()
            }
        }

        try checkCancellation()
        pdfContext.closePDF()
        isPDFClosed = true

        let writtenValues = try? tempURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard writtenValues?.isRegularFile == true,
              let writtenSize = writtenValues?.fileSize,
              writtenSize > 0 else {
            throw JMArchiveExportError.pdfGenerationFailed(reason: "生成的 PDF 文件为空。")
        }

        let verifiedPageCount: Int? = autoreleasepool {
            guard let headerHandle = try? FileHandle(forReadingFrom: tempURL) else {
                return nil
            }
            defer { try? headerHandle.close() }
            guard let header = try? headerHandle.read(upToCount: 5),
                  header == Data("%PDF-".utf8) else {
                return nil
            }
            return CGPDFDocument(tempURL as CFURL)?.numberOfPages
        }
        guard verifiedPageCount == pageFileURLs.count else {
            throw JMArchiveExportError.pdfGenerationFailed(reason: "PDF 页数与源图片数量不一致。")
        }

        try atomicallyInstallOutput(from: tempURL, to: destinationURL, fileManager: fileManager)

        let finalValues = try? destinationURL.resourceValues(forKeys: [.fileSizeKey])
        let finalSize = Int64(finalValues?.fileSize ?? writtenSize)
        guard finalSize > 0 else {
            throw JMArchiveExportError.pdfGenerationFailed(reason: "导出 PDF 文件校验失败。")
        }
        return finalSize
    }

    // MARK: - Private Helpers

    private static func buildArchive(
        entries: [(archivePath: String, fileURL: URL)],
        format: JMExportFormat,
        destinationURL: URL,
        comicInfoXML: Data? = nil
    ) throws -> Int64 {
        switch format {
        case .cbz:
            var zipEntries = entries.map {
                ZIPArchiveEntry(archivePath: $0.archivePath, source: .file($0.fileURL))
            }
            if let comicInfoXML {
                zipEntries.append(
                    ZIPArchiveEntry(
                        archivePath: "ComicInfo.xml",
                        source: .data(comicInfoXML, modificationDate: Date())
                    )
                )
            }
            return try buildUncompressedZIP(entries: zipEntries, destinationURL: destinationURL)
        case .pdf:
            return try buildPDF(pageFileURLs: entries.map(\.fileURL), destinationURL: destinationURL)
        }
    }

    private static func orderedUniqueNonEmpty(_ values: [String]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        result.reserveCapacity(values.count)
        for raw in values {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }

    private static func xmlEscape(_ raw: String) -> String {
        var escaped = ""
        escaped.reserveCapacity(raw.count)
        for scalar in raw.unicodeScalars {
            let value = scalar.value
            let isValidXML10 =
                value == 0x09 || value == 0x0A || value == 0x0D ||
                (value >= 0x20 && value <= 0xD7FF) ||
                (value >= 0xE000 && value <= 0xFFFD) ||
                (value >= 0x10000 && value <= 0x10FFFF)
            guard isValidXML10 else { continue }
            switch scalar {
            case "&":
                escaped.append("&amp;")
            case "<":
                escaped.append("&lt;")
            case ">":
                escaped.append("&gt;")
            case "\"":
                escaped.append("&quot;")
            case "'":
                escaped.append("&apos;")
            default:
                escaped.unicodeScalars.append(scalar)
            }
        }
        return escaped
    }

    private static func checkCancellation() throws {
        if Task.isCancelled {
            throw JMArchiveExportError.cancelled
        }
    }

    private static func normalizedIdentifier(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let parsed = try? JMIdentifier.parse(trimmed), !parsed.isEmpty {
            return parsed
        }
        return trimmed
    }

    private static func resolveDocumentsURL(_ documentsURL: URL?, albumId: String) throws -> URL {
        if let documentsURL {
            return documentsURL
        }
        guard let defaultDocs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            throw JMArchiveExportError.noDownloadedPagesFound(albumId: albumId)
        }
        return defaultDocs
    }

    private static func resolveOutputDirectoryURL(_ outputDirectoryURL: URL?) -> URL {
        if let outputDirectoryURL {
            return outputDirectoryURL
        }
        return FileManager.default.temporaryDirectory.appendingPathComponent("JMExports", isDirectory: true)
    }

    private static func scanAlbumEntries(
        albumId: String,
        albumTitle: String,
        documentsURL: URL
    ) throws -> [(archivePath: String, fileURL: URL)] {
        let fileManager = FileManager.default
        let comicsRoot = documentsURL.appendingPathComponent("Comics", isDirectory: true)
        guard isDirectory(comicsRoot, fileManager: fileManager),
              let topEntries = try? fileManager.contentsOfDirectory(
                  at: comicsRoot,
                  includingPropertiesForKeys: [.isDirectoryKey],
                  options: [.skipsHiddenFiles]
              ) else {
            return []
        }

        let albumPrefix = "JM\(albumId)_"
        let exactAlbumName = "JM\(albumId)"
        let preferredAlbumName = "JM\(albumId)_\(JMOfflineLocator.sanitizeTitle(albumTitle))"

        let matchingAlbumDirs = topEntries
            .filter { url in
                let name = url.lastPathComponent
                guard name.hasPrefix(albumPrefix) || name == exactAlbumName else { return false }
                return isDirectory(url, fileManager: fileManager)
            }
            .sorted { lhs, rhs in
                let lhsPreferred = lhs.lastPathComponent == preferredAlbumName
                let rhsPreferred = rhs.lastPathComponent == preferredAlbumName
                if lhsPreferred != rhsPreferred {
                    return lhsPreferred
                }
                return compareNames(lhs.lastPathComponent, rhs.lastPathComponent)
            }

        var chapterPagesByName: [String: [URL]] = [:]
        for albumDir in matchingAlbumDirs {
            guard let subEntries = try? fileManager.contentsOfDirectory(
                at: albumDir,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }

            for subDir in subEntries {
                try checkCancellation()
                let name = subDir.lastPathComponent
                guard isChapterDirectoryName(name),
                      isDirectory(subDir, fileManager: fileManager) else {
                    continue
                }
                if let existingPages = chapterPagesByName[name], !existingPages.isEmpty {
                    continue
                }
                let pages = validImageFiles(in: subDir, fileManager: fileManager)
                if !pages.isEmpty || chapterPagesByName[name] == nil {
                    chapterPagesByName[name] = pages
                }
            }
        }

        let sortedChapterFolders = chapterPagesByName.keys.sorted(by: compareNames)
        var collected: [(archivePath: String, fileURL: URL)] = []

        for chapterFolder in sortedChapterFolders {
            try checkCancellation()
            guard let pages = chapterPagesByName[chapterFolder], !pages.isEmpty else { continue }
            for pageURL in pages {
                collected.append((archivePath: "\(chapterFolder)/\(pageURL.lastPathComponent)", fileURL: pageURL))
            }
        }

        return collected
    }

    private static func isDirectory(_ url: URL, fileManager: FileManager) -> Bool {
        var isDir: ObjCBool = false
        return fileManager.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    private static func isChapterDirectoryName(_ name: String) -> Bool {
        guard !name.isEmpty, !name.hasPrefix(".") else { return false }
        if let underscoreIndex = name.firstIndex(of: "_") {
            let prefix = name[..<underscoreIndex]
            let suffix = name[name.index(after: underscoreIndex)...]
            return !prefix.isEmpty
                && prefix.allSatisfy { $0.isASCII && $0.isNumber }
                && !suffix.isEmpty
        }
        return name.allSatisfy { $0.isASCII && $0.isNumber }
    }

    private static func validImageFiles(in directoryURL: URL, fileManager: FileManager) -> [URL] {
        guard isDirectory(directoryURL, fileManager: fileManager),
              let entries = try? fileManager.contentsOfDirectory(
                  at: directoryURL,
                  includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                  options: [.skipsHiddenFiles]
              ) else {
            return []
        }

        return entries
            .filter { fileURL in
                let ext = fileURL.pathExtension.lowercased()
                guard supportedImageExtensions.contains(ext) else { return false }
                guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                      values.isRegularFile == true,
                      let fileSize = values.fileSize,
                      fileSize > 0 else {
                    return false
                }
                return true
            }
            .sorted { lhs, rhs in
                compareNames(lhs.lastPathComponent, rhs.lastPathComponent)
            }
    }

    private static func compareNames(_ lhs: String, _ rhs: String) -> Bool {
        let comparison = lhs.localizedStandardCompare(rhs)
        if comparison != .orderedSame {
            return comparison == .orderedAscending
        }
        return lhs < rhs
    }

    private static func normalizeArchivePath(_ raw: String) -> String {
        let slashNormalized = raw.replacingOccurrences(of: "\\", with: "/")
        return String(slashNormalized.drop(while: { $0 == "/" }))
    }

    private static func updateCRC32(_ crc: UInt32, data: Data) -> UInt32 {
        data.withUnsafeBytes { buffer in
            var current = crc
            for byte in buffer {
                let tableIndex = Int((current ^ UInt32(byte)) & 0xFF)
                current = (current >> 8) ^ crc32Table[tableIndex]
            }
            return current
        }
    }

    private static func computeCRC32AndSize(for fileURL: URL) throws -> (crc32: UInt32, size: UInt32) {
        let inputHandle: FileHandle
        do {
            inputHandle = try FileHandle(forReadingFrom: fileURL)
        } catch {
            throw JMArchiveExportError.invalidSourceImage(path: fileURL.path)
        }
        defer {
            try? inputHandle.close()
        }

        var crc: UInt32 = 0xFFFF_FFFF
        var totalBytes: UInt64 = 0

        while true {
            try checkCancellation()
            var finished = false
            try autoreleasepool {
                let chunk: Data?
                do {
                    chunk = try inputHandle.read(upToCount: streamChunkSize)
                } catch {
                    throw JMArchiveExportError.invalidSourceImage(path: fileURL.path)
                }

                guard let chunk, !chunk.isEmpty else {
                    finished = true
                    return
                }

                totalBytes += UInt64(chunk.count)
                if totalBytes > UInt64(UInt32.max) {
                    throw JMArchiveExportError.archiveTooLargeForZIP32
                }
                crc = updateCRC32(crc, data: chunk)
            }
            if finished {
                break
            }
        }

        return (crc ^ 0xFFFF_FFFF, UInt32(totalBytes))
    }

    private static func streamFileContents(
        from fileURL: URL,
        expectedByteCount: UInt64,
        to outputHandle: FileHandle,
        destinationPath: String
    ) throws {
        let inputHandle: FileHandle
        do {
            inputHandle = try FileHandle(forReadingFrom: fileURL)
        } catch {
            throw JMArchiveExportError.invalidSourceImage(path: fileURL.path)
        }
        defer {
            try? inputHandle.close()
        }

        var writtenBytes: UInt64 = 0
        while true {
            try checkCancellation()
            var finished = false
            try autoreleasepool {
                let chunk: Data?
                do {
                    chunk = try inputHandle.read(upToCount: streamChunkSize)
                } catch {
                    throw JMArchiveExportError.invalidSourceImage(path: fileURL.path)
                }

                guard let chunk, !chunk.isEmpty else {
                    finished = true
                    return
                }

                try writeData(chunk, to: outputHandle, destinationPath: destinationPath)
                writtenBytes += UInt64(chunk.count)
            }
            if finished {
                break
            }
        }

        guard writtenBytes == expectedByteCount else {
            throw JMArchiveExportError.invalidSourceImage(path: fileURL.path)
        }
    }

    private static func writeData(_ data: Data, to handle: FileHandle, destinationPath: String) throws {
        guard !data.isEmpty else { return }
        do {
            try handle.write(contentsOf: data)
        } catch {
            throw JMArchiveExportError.outputCreationFailed(path: destinationPath)
        }
    }

    private static func atomicallyInstallOutput(
        from tempURL: URL,
        to destinationURL: URL,
        fileManager: FileManager
    ) throws {
        do {
            if fileManager.fileExists(atPath: destinationURL.path) {
                _ = try fileManager.replaceItemAt(
                    destinationURL,
                    withItemAt: tempURL,
                    backupItemName: nil,
                    options: []
                )
            } else {
                try fileManager.moveItem(at: tempURL, to: destinationURL)
            }
        } catch {
            throw JMArchiveExportError.outputCreationFailed(path: destinationURL.path)
        }
    }

    private static func dosDateTime(from date: Date) -> (time: UInt16, date: UInt16) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone.current
        let components = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)

        let year = min(max(components.year ?? 1980, 1980), 2107)
        let month = min(max(components.month ?? 1, 1), 12)
        let day = min(max(components.day ?? 1, 1), 31)
        let hour = min(max(components.hour ?? 0, 0), 23)
        let minute = min(max(components.minute ?? 0, 0), 59)
        let second = min(max(components.second ?? 0, 0), 59)

        let dosTime = UInt16((hour << 11) | (minute << 5) | (second / 2))
        let dosDate = UInt16(((year - 1980) << 9) | (month << 5) | day)
        return (dosTime, dosDate)
    }
}

private extension Data {
    mutating func appendLittleEndian(_ value: UInt16) {
        var little = value.littleEndian
        Swift.withUnsafeBytes(of: &little) { append(contentsOf: $0) }
    }

    mutating func appendLittleEndian(_ value: UInt32) {
        var little = value.littleEndian
        Swift.withUnsafeBytes(of: &little) { append(contentsOf: $0) }
    }
}
