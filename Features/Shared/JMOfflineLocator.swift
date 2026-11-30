import Foundation
import ImageIO
import Observation

@MainActor
@Observable
public final class JMOfflineCoverCacheTracker {
    public static let shared = JMOfflineCoverCacheTracker()

    public private(set) var revisionsByAlbumId: [String: UInt64] = [:]
    @ObservationIgnored private var invalidationHandlers: [(String) -> Void] = []

    private init() {}

    public func registerInvalidationHandler(_ handler: @escaping (String) -> Void) {
        invalidationHandlers.append(handler)
    }

    public func revision(for albumId: String) -> UInt64 {
        let key = normalizedKey(albumId)
        guard !key.isEmpty else { return 0 }
        return revisionsByAlbumId[key] ?? 0
    }

    public func notifyCoverUpdated(albumId: String) {
        let key = normalizedKey(albumId)
        guard !key.isEmpty else { return }
        revisionsByAlbumId[key] = (revisionsByAlbumId[key] ?? 0) &+ 1
        for handler in invalidationHandlers {
            handler(key)
        }
    }

    public func notifyCoversInvalidated(albumIds: [String]) {
        for albumId in albumIds {
            notifyCoverUpdated(albumId: albumId)
        }
    }

    private func normalizedKey(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if let parsed = try? JMIdentifier.parse(trimmed), !parsed.isEmpty {
            return parsed
        }
        return trimmed
    }
}

public enum JMOfflineLocator {
    private static let supportedImageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "webp", "gif"
    ]

    /// Sanitizes an album title for filesystem directory usage while preserving readability.
    public static func sanitizeTitle(_ raw: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\:?*\"<>|")
            .union(.controlCharacters)

        var mapped = String.UnicodeScalarView()
        mapped.reserveCapacity(raw.unicodeScalars.count)
        for scalar in raw.unicodeScalars {
            if forbidden.contains(scalar) || CharacterSet.whitespacesAndNewlines.contains(scalar) {
                mapped.append(" ")
            } else {
                mapped.append(scalar)
            }
        }

        let collapsed = String(mapped)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !collapsed.isEmpty, collapsed != ".", collapsed != ".." else {
            return "Untitled"
        }

        let maxUTF8Bytes = 180
        if collapsed.utf8.count <= maxUTF8Bytes {
            return collapsed
        }

        var truncated = ""
        var byteCount = 0
        for character in collapsed {
            let charByteCount = String(character).utf8.count
            if byteCount + charByteCount > maxUTF8Bytes {
                break
            }
            truncated.append(character)
            byteCount += charByteCount
        }

        let cleaned = truncated.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "Untitled" : cleaned
    }

    /// Resolves `Documents/Comics/JM{aid}_{sanitizedTitle}/{chapterSort:03}_{photoId}`
    /// with fallback lookup across `Comics/JM{aid}_*/*_{photoId}` if needed.
    public static func chapterDirectoryURL(
        albumId: String,
        albumTitle: String?,
        chapterSort: Int,
        photoId: String,
        documentsURL: URL? = nil
    ) -> URL? {
        guard let cleanAlbumId = normalizedIdentifier(albumId),
              let cleanPhotoId = normalizedIdentifier(photoId) else {
            return nil
        }

        let fileManager = FileManager.default
        guard let baseDocs = documentsURL ?? fileManager.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return nil
        }
        let comicsRoot = baseDocs.appendingPathComponent("Comics", isDirectory: true)

        var exactURL: URL?
        if let rawTitle = albumTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawTitle.isEmpty {
            let safeTitle = sanitizeTitle(rawTitle)
            let albumFolderName = "JM\(cleanAlbumId)_\(safeTitle)"
            let chapterFolderName = String(format: "%03d_%@", max(0, chapterSort), cleanPhotoId)
            let candidate = comicsRoot
                .appendingPathComponent(albumFolderName, isDirectory: true)
                .appendingPathComponent(chapterFolderName, isDirectory: true)

            if isDirectory(candidate, fileManager: fileManager) {
                return candidate
            }
            exactURL = candidate
        }

        if let fallbackURL = findFallbackChapterDirectory(
            comicsRoot: comicsRoot,
            albumId: cleanAlbumId,
            chapterSort: chapterSort,
            photoId: cleanPhotoId,
            fileManager: fileManager
        ) {
            return fallbackURL
        }

        return exactURL
    }

    public static func isChapterDownloaded(
        albumId: String,
        albumTitle: String?,
        chapterSort: Int,
        photoId: String,
        documentsURL: URL? = nil
    ) -> Bool {
        !localPageFileURLs(
            albumId: albumId,
            albumTitle: albumTitle,
            chapterSort: chapterSort,
            photoId: photoId,
            documentsURL: documentsURL
        ).isEmpty
    }

    public static func localPageFileURLs(
        albumId: String,
        albumTitle: String?,
        chapterSort: Int,
        photoId: String,
        documentsURL: URL? = nil
    ) -> [URL] {
        let fileManager = FileManager.default
        guard let directoryURL = chapterDirectoryURL(
            albumId: albumId,
            albumTitle: albumTitle,
            chapterSort: chapterSort,
            photoId: photoId,
            documentsURL: documentsURL
        ) else {
            return []
        }

        return validImageFiles(in: directoryURL, fileManager: fileManager)
    }

    // MARK: - Root, Album, Page & Metadata Helpers

    public static func comicsRootURL(documentsURL: URL? = nil) -> URL? {
        let fileManager = FileManager.default
        guard let baseDocs = documentsURL ?? fileManager.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return nil
        }
        return baseDocs.appendingPathComponent("Comics", isDirectory: true)
    }

    @discardableResult
    public static func ensureComicsRootExists(documentsURL: URL? = nil) -> URL? {
        guard let root = comicsRootURL(documentsURL: documentsURL) else {
            return nil
        }
        let fileManager = FileManager.default
        if !isDirectory(root, fileManager: fileManager) {
            do {
                try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
            } catch {
                return nil
            }
        }
        return root
    }

    /// Resolves `Documents/Comics/JM{aid}_{sanitizedTitle}` with fallback lookup across `JM{aid}_*`.
    public static func albumDirectoryURL(
        albumId: String,
        albumTitle: String?,
        documentsURL: URL? = nil
    ) -> URL? {
        guard let cleanAlbumId = normalizedIdentifier(albumId),
              let comicsRoot = comicsRootURL(documentsURL: documentsURL) else {
            return nil
        }

        let fileManager = FileManager.default
        var exactURL: URL?
        if let rawTitle = albumTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawTitle.isEmpty {
            let safeTitle = sanitizeTitle(rawTitle)
            let candidate = comicsRoot.appendingPathComponent("JM\(cleanAlbumId)_\(safeTitle)", isDirectory: true)
            if isDirectory(candidate, fileManager: fileManager) {
                return candidate
            }
            exactURL = candidate
        }

        let matchingDirs = matchingAlbumDirectories(
            comicsRoot: comicsRoot,
            albumId: cleanAlbumId,
            fileManager: fileManager
        )
        if let preferred = matchingDirs.first(where: { dir in
            fileManager.fileExists(atPath: dir.appendingPathComponent("metadata.json", isDirectory: false).path)
        }) {
            return preferred
        }
        if let nonEmpty = matchingDirs.first(where: { dir in
            let contents = (try? fileManager.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )) ?? []
            return !contents.isEmpty
        }) {
            return nonEmpty
        }
        if let firstMatch = matchingDirs.first {
            return firstMatch
        }

        return exactURL
    }

    public static func pageFileURL(
        albumId: String,
        albumTitle: String?,
        chapterSort: Int,
        photoId: String,
        pageNumber: Int,
        documentsURL: URL? = nil
    ) -> URL? {
        guard pageNumber >= 1,
              let chapterDir = chapterDirectoryURL(
                  albumId: albumId,
                  albumTitle: albumTitle,
                  chapterSort: chapterSort,
                  photoId: photoId,
                  documentsURL: documentsURL
              ) else {
            return nil
        }
        let filename = String(format: "%05d.jpg", pageNumber)
        return chapterDir.appendingPathComponent(filename, isDirectory: false)
    }

    public static func metadataFileURL(
        albumId: String,
        albumTitle: String?,
        documentsURL: URL? = nil
    ) -> URL? {
        guard let albumDir = albumDirectoryURL(
            albumId: albumId,
            albumTitle: albumTitle,
            documentsURL: documentsURL
        ) else {
            return nil
        }
        return albumDir.appendingPathComponent("metadata.json", isDirectory: false)
    }

    /// Resolves `Documents/Comics/JM{aid}_{sanitizedTitle}/cover.jpg`.
    public static func coverFileURL(
        albumId: String,
        albumTitle: String?,
        documentsURL: URL? = nil
    ) -> URL? {
        guard let albumDir = albumDirectoryURL(
            albumId: albumId,
            albumTitle: albumTitle,
            documentsURL: documentsURL
        ) else {
            return nil
        }
        return albumDir.appendingPathComponent("cover.jpg", isDirectory: false)
    }

    /// Checks the preferred album directory and any matching `JM{aid}_*` directories,
    /// returning the first existing, valid, non-empty `cover.jpg` file.
    public static func existingCoverFileURL(
        albumId: String,
        albumTitle: String? = nil,
        documentsURL: URL? = nil
    ) -> URL? {
        guard let cleanAlbumId = normalizedIdentifier(albumId) else {
            return nil
        }

        let fileManager = FileManager.default
        var candidateDirs: [URL] = []

        if let preferredDir = albumDirectoryURL(
            albumId: cleanAlbumId,
            albumTitle: albumTitle,
            documentsURL: documentsURL
        ) {
            candidateDirs.append(preferredDir)
        }

        for matchedDir in allAlbumDirectoryURLs(albumId: cleanAlbumId, documentsURL: documentsURL) {
            if !candidateDirs.contains(where: { $0.standardizedFileURL == matchedDir.standardizedFileURL }) {
                candidateDirs.append(matchedDir)
            }
        }

        for dir in candidateDirs {
            let coverURL = dir.appendingPathComponent("cover.jpg", isDirectory: false)
            if fileManager.fileExists(atPath: coverURL.path),
               isValidLocalImageFile(at: coverURL) {
                return coverURL
            }
        }

        return nil
    }

    public static func loadMetadata(
        albumId: String,
        albumTitle: String? = nil,
        documentsURL: URL? = nil
    ) -> JMOfflineMetadata? {
        guard let fileURL = metadataFileURL(
            albumId: albumId,
            albumTitle: albumTitle,
            documentsURL: documentsURL
        ),
        FileManager.default.fileExists(atPath: fileURL.path),
        let data = try? Data(contentsOf: fileURL) else {
            return nil
        }

        let isoDecoder = JSONDecoder()
        isoDecoder.dateDecodingStrategy = .iso8601
        if let decoded = try? isoDecoder.decode(JMOfflineMetadata.self, from: data) {
            return decoded
        }

        let fallbackDecoder = JSONDecoder()
        return try? fallbackDecoder.decode(JMOfflineMetadata.self, from: data)
    }

    @discardableResult
    public static func saveMetadata(
        _ metadata: JMOfflineMetadata,
        documentsURL: URL? = nil
    ) throws -> URL {
        let trimmedTitle = metadata.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSanitized = metadata.sanitizedTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let titleHint = !trimmedTitle.isEmpty
            ? trimmedTitle
            : (!trimmedSanitized.isEmpty ? trimmedSanitized : "Untitled")

        guard let albumDir = albumDirectoryURL(
            albumId: metadata.albumId,
            albumTitle: titleHint,
            documentsURL: documentsURL
        ) else {
            throw CocoaError(.fileWriteInvalidFileName)
        }

        let fileManager = FileManager.default
        if !isDirectory(albumDir, fileManager: fileManager) {
            try fileManager.createDirectory(at: albumDir, withIntermediateDirectories: true)
        }

        let fileURL = albumDir.appendingPathComponent("metadata.json", isDirectory: false)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let encoded = try encoder.encode(metadata)
        try encoded.write(to: fileURL, options: [.atomic])
        return fileURL
    }

    /// Validates that a local image file is non-empty, passes magic-byte sniffing,
    /// has a complete ImageIO stream, decodes to non-zero pixel dimensions, and
    /// for JPEGs ends with the standard EOI marker (`0xFF, 0xD9`).
    public static func isValidLocalImageFile(at url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true,
              let fileSize = values.fileSize,
              fileSize > 0 else {
            return false
        }

        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              !data.isEmpty,
              JMImageDescrambler.isValidImageMagic(data),
              let format = JMImageDescrambler.detectImageFormat(data) else {
            return false
        }

        if format == .jpeg {
            guard data.count >= 4,
                  data.suffix(2).elementsEqual([0xFF, 0xD9]) else {
                return false
            }
        }

        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else {
            return false
        }

        guard let cgImage = try? JMImageDescrambler.decodeCGImage(data),
              cgImage.width > 0,
              cgImage.height > 0 else {
            return false
        }

        return true
    }

    public static func directoryByteSize(at url: URL) -> Int64 {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: url.path) else {
            return 0
        }

        if !isDirectory(url, fileManager: fileManager) {
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  let fileSize = values.fileSize else {
                return 0
            }
            return Int64(fileSize)
        }

        guard let enumerator = fileManager.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }

        var totalBytes: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  let fileSize = values.fileSize else {
                continue
            }
            totalBytes += Int64(fileSize)
        }
        return totalBytes
    }

    internal static func allAlbumDirectoryURLs(
        albumId: String,
        documentsURL: URL? = nil
    ) -> [URL] {
        guard let cleanAlbumId = normalizedIdentifier(albumId),
              let comicsRoot = comicsRootURL(documentsURL: documentsURL) else {
            return []
        }
        return matchingAlbumDirectories(
            comicsRoot: comicsRoot,
            albumId: cleanAlbumId,
            fileManager: FileManager.default
        )
    }

    // MARK: - Private Helpers

    private static func normalizedIdentifier(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let parsed = try? JMIdentifier.parse(trimmed), !parsed.isEmpty {
            return parsed
        }
        return trimmed
    }

    private static func isDirectory(_ url: URL, fileManager: FileManager) -> Bool {
        var isDir: ObjCBool = false
        return fileManager.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    private static func matchingAlbumDirectories(
        comicsRoot: URL,
        albumId: String,
        fileManager: FileManager
    ) -> [URL] {
        guard isDirectory(comicsRoot, fileManager: fileManager),
              let albumDirs = try? fileManager.contentsOfDirectory(
                  at: comicsRoot,
                  includingPropertiesForKeys: [.isDirectoryKey],
                  options: [.skipsHiddenFiles]
              ) else {
            return []
        }

        let albumPrefix = "JM\(albumId)_"
        let exactAlbumName = "JM\(albumId)"
        return albumDirs
            .filter { url in
                let name = url.lastPathComponent
                guard name.hasPrefix(albumPrefix) || name == exactAlbumName else { return false }
                return isDirectory(url, fileManager: fileManager)
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private static func findFallbackChapterDirectory(
        comicsRoot: URL,
        albumId: String,
        chapterSort: Int,
        photoId: String,
        fileManager: FileManager
    ) -> URL? {
        let matchingAlbumDirs = matchingAlbumDirectories(
            comicsRoot: comicsRoot,
            albumId: albumId,
            fileManager: fileManager
        )
        guard !matchingAlbumDirs.isEmpty else {
            return nil
        }

        let chapterSuffix = "_\(photoId)"
        let preferredChapterName = String(format: "%03d_%@", max(0, chapterSort), photoId)
        var candidateDirs: [URL] = []

        for albumDir in matchingAlbumDirs {
            guard let chapterDirs = try? fileManager.contentsOfDirectory(
                at: albumDir,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }

            let matches = chapterDirs
                .filter { url in
                    let name = url.lastPathComponent
                    guard name.hasSuffix(chapterSuffix) || name == photoId else { return false }
                    return isDirectory(url, fileManager: fileManager)
                }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            candidateDirs.append(contentsOf: matches)
        }

        guard !candidateDirs.isEmpty else { return nil }

        // Prefer a directory that already contains valid page images, then exact sort prefix.
        if let populatedPreferred = candidateDirs.first(where: {
            $0.lastPathComponent == preferredChapterName && !validImageFiles(in: $0, fileManager: fileManager).isEmpty
        }) {
            return populatedPreferred
        }

        if let populated = candidateDirs.first(where: {
            !validImageFiles(in: $0, fileManager: fileManager).isEmpty
        }) {
            return populated
        }

        return candidateDirs.first(where: { $0.lastPathComponent == preferredChapterName }) ?? candidateDirs.first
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
                let comparison = lhs.lastPathComponent.localizedStandardCompare(rhs.lastPathComponent)
                if comparison != .orderedSame {
                    return comparison == .orderedAscending
                }
                return lhs.lastPathComponent < rhs.lastPathComponent
            }
    }
}
