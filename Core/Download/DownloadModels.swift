import Foundation
import SwiftData

// MARK: - Download Status

public enum JMDownloadStatus: String, Codable, Sendable, CaseIterable {
    case queued
    case downloading
    case paused
    case completed
    case partialFailure

    public var displayTitle: String {
        switch self {
        case .queued:
            return "等待中"
        case .downloading:
            return "下载中"
        case .paused:
            return "已暂停"
        case .completed:
            return "已完成"
        case .partialFailure:
            return "部分失败"
        }
    }

    public var isActiveOrPending: Bool {
        self == .queued || self == .downloading
    }
}

// MARK: - SwiftData Models

@Model
public final class DownloadedAlbum {
    @Attribute(.unique) public var albumId: String
    public var title: String
    public var sanitizedTitle: String
    public var author: String
    public var albumDescription: String
    public var tags: [String]
    public var totalChaptersCount: Int
    public var isFavorite: Bool
    public var createdAt: Date
    public var updatedAt: Date

    @Relationship(deleteRule: .cascade, inverse: \DownloadedChapter.album)
    public var chapters: [DownloadedChapter] = []

    public init(
        albumId: String,
        title: String,
        sanitizedTitle: String,
        author: String = "",
        albumDescription: String = "",
        tags: [String] = [],
        totalChaptersCount: Int = 0,
        isFavorite: Bool = false,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        chapters: [DownloadedChapter] = []
    ) {
        self.albumId = albumId
        self.title = title
        self.sanitizedTitle = sanitizedTitle
        self.author = author
        self.albumDescription = albumDescription
        self.tags = tags
        self.totalChaptersCount = totalChaptersCount
        self.isFavorite = isFavorite
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.chapters = chapters
    }
}

@Model
public final class DownloadedChapter {
    @Attribute(.unique) public var chapterKey: String
    public var albumId: String
    public var chapterId: String
    public var chapterTitle: String
    public var chapterOrder: Int
    public var statusRaw: String
    public var totalPages: Int
    public var completedPages: Int
    public var failedPageNumbers: [Int]
    public var pageFilenames: [String]
    public var scrambleId: Int
    public var byteSize: Int64
    public var lastError: String?
    public var createdAt: Date
    public var updatedAt: Date
    public var album: DownloadedAlbum?

    public var status: JMDownloadStatus {
        get { JMDownloadStatus(rawValue: statusRaw) ?? .queued }
        set { statusRaw = newValue.rawValue }
    }

    public var progressFraction: Double {
        guard totalPages > 0 else { return 0.0 }
        let ratio = Double(completedPages) / Double(totalPages)
        return min(1.0, max(0.0, ratio))
    }

    public static func makeChapterKey(albumId: String, chapterId: String) -> String {
        "\(albumId):\(chapterId)"
    }

    public init(
        albumId: String,
        chapterId: String,
        chapterTitle: String,
        chapterOrder: Int,
        status: JMDownloadStatus = .queued,
        totalPages: Int = 0,
        completedPages: Int = 0,
        failedPageNumbers: [Int] = [],
        pageFilenames: [String] = [],
        scrambleId: Int = JMConstants.defaultScrambleId,
        byteSize: Int64 = 0,
        lastError: String? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        album: DownloadedAlbum? = nil
    ) {
        self.chapterKey = Self.makeChapterKey(albumId: albumId, chapterId: chapterId)
        self.albumId = albumId
        self.chapterId = chapterId
        self.chapterTitle = chapterTitle
        self.chapterOrder = chapterOrder
        self.statusRaw = status.rawValue
        self.totalPages = totalPages
        self.completedPages = completedPages
        self.failedPageNumbers = failedPageNumbers
        self.pageFilenames = pageFilenames
        self.scrambleId = scrambleId
        self.byteSize = byteSize
        self.lastError = lastError
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.album = album
    }
}

@Model
public final class ReadingHistoryEntry {
    @Attribute(.unique) public var albumId: String
    public var title: String
    public var author: String
    public var tags: [String]
    public var lastChapterId: String
    public var lastChapterTitle: String
    public var lastChapterSort: Int
    public var lastPageIndex: Int
    public var totalPages: Int
    public var chaptersData: Data?
    public var visitedAt: Date

    public init(
        albumId: String,
        title: String = "",
        author: String = "",
        tags: [String] = [],
        lastChapterId: String = "",
        lastChapterTitle: String = "",
        lastChapterSort: Int = 1,
        lastPageIndex: Int = 0,
        totalPages: Int = 0,
        chaptersData: Data? = nil,
        visitedAt: Date = Date()
    ) {
        self.albumId = albumId
        self.title = title
        self.author = author
        self.tags = tags
        self.lastChapterId = lastChapterId
        self.lastChapterTitle = lastChapterTitle
        self.lastChapterSort = lastChapterSort
        self.lastPageIndex = max(0, lastPageIndex)
        self.totalPages = max(0, totalPages)
        self.chaptersData = chaptersData
        self.visitedAt = visitedAt
    }

    public var decodedChapters: [JMChapterSummary] {
        guard let chaptersData, !chaptersData.isEmpty else { return [] }
        return (try? JSONDecoder().decode([JMChapterSummary].self, from: chaptersData)) ?? []
    }
}

// MARK: - Offline Metadata DTOs

public struct JMOfflineChapterMetadata: Codable, Sendable, Equatable {
    public var chapterId: String
    public var chapterOrder: Int
    public var chapterTitle: String
    public var pageCount: Int
    public var completedPages: Int
    public var isCompleted: Bool

    public init(
        chapterId: String,
        chapterOrder: Int,
        chapterTitle: String,
        pageCount: Int,
        completedPages: Int,
        isCompleted: Bool
    ) {
        self.chapterId = chapterId
        self.chapterOrder = chapterOrder
        self.chapterTitle = chapterTitle
        self.pageCount = pageCount
        self.completedPages = completedPages
        self.isCompleted = isCompleted
    }
}

public struct JMOfflineMetadata: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var albumId: String
    public var title: String
    public var sanitizedTitle: String
    public var authors: [String]
    public var albumDescription: String
    public var tags: [String]
    public var totalChapters: Int
    public var totalPages: Int
    public var updatedAt: Date
    public var chapters: [JMOfflineChapterMetadata]

    public init(
        schemaVersion: Int = 1,
        albumId: String,
        title: String,
        sanitizedTitle: String,
        authors: [String] = [],
        albumDescription: String = "",
        tags: [String] = [],
        totalChapters: Int,
        totalPages: Int,
        updatedAt: Date = Date(),
        chapters: [JMOfflineChapterMetadata] = []
    ) {
        self.schemaVersion = schemaVersion
        self.albumId = albumId
        self.title = title
        self.sanitizedTitle = sanitizedTitle
        self.authors = authors
        self.albumDescription = albumDescription
        self.tags = tags
        self.totalChapters = totalChapters
        self.totalPages = totalPages
        self.updatedAt = updatedAt
        self.chapters = chapters
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case albumId
        case title
        case sanitizedTitle
        case authors
        case albumDescription
        case tags
        case totalChapters
        case totalPages
        case updatedAt
        case chapters
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        self.albumId = try container.decode(String.self, forKey: .albumId)
        self.title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
        self.sanitizedTitle = try container.decodeIfPresent(String.self, forKey: .sanitizedTitle) ?? "Untitled"
        self.authors = try container.decodeIfPresent([String].self, forKey: .authors) ?? []
        self.albumDescription = try container.decodeIfPresent(String.self, forKey: .albumDescription) ?? ""
        self.tags = try container.decodeIfPresent([String].self, forKey: .tags) ?? []
        self.chapters = try container.decodeIfPresent([JMOfflineChapterMetadata].self, forKey: .chapters) ?? []
        self.totalChapters = try container.decodeIfPresent(Int.self, forKey: .totalChapters) ?? self.chapters.count
        self.totalPages = try container.decodeIfPresent(Int.self, forKey: .totalPages)
            ?? self.chapters.reduce(0) { $0 + max($1.pageCount, $1.completedPages) }
        self.updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
    }

    public func toAlbumDetail() -> JMAlbumDetail {
        let chapterSummaries = chapters
            .sorted { lhs, rhs in
                if lhs.chapterOrder != rhs.chapterOrder {
                    return lhs.chapterOrder < rhs.chapterOrder
                }
                return lhs.chapterId < rhs.chapterId
            }
            .map { chapter in
                JMChapterSummary(
                    id: chapter.chapterId,
                    sort: chapter.chapterOrder,
                    name: chapter.chapterTitle
                )
            }

        return JMAlbumDetail(
            id: albumId,
            name: title,
            authors: authors,
            description: albumDescription,
            pageCount: totalPages,
            seriesId: "0",
            tags: tags,
            chapters: chapterSummaries
        )
    }
}

// MARK: - Download Snapshots & Integrity Reports

public struct JMChapterDownloadSnapshot: Sendable, Equatable, Identifiable {
    public var id: String { chapterKey }

    public let chapterKey: String
    public let albumId: String
    public let albumTitle: String
    public let chapterId: String
    public let chapterTitle: String
    public let chapterOrder: Int
    public let status: JMDownloadStatus
    public let totalPages: Int
    public let completedPages: Int
    public let failedPageNumbers: [Int]
    public let byteSize: Int64
    public let lastError: String?

    public var progressFraction: Double {
        guard totalPages > 0 else { return 0.0 }
        let ratio = Double(completedPages) / Double(totalPages)
        return min(1.0, max(0.0, ratio))
    }

    public init(
        chapterKey: String,
        albumId: String,
        albumTitle: String,
        chapterId: String,
        chapterTitle: String,
        chapterOrder: Int,
        status: JMDownloadStatus,
        totalPages: Int,
        completedPages: Int,
        failedPageNumbers: [Int],
        byteSize: Int64,
        lastError: String?
    ) {
        self.chapterKey = chapterKey
        self.albumId = albumId
        self.albumTitle = albumTitle
        self.chapterId = chapterId
        self.chapterTitle = chapterTitle
        self.chapterOrder = chapterOrder
        self.status = status
        self.totalPages = totalPages
        self.completedPages = completedPages
        self.failedPageNumbers = failedPageNumbers
        self.byteSize = byteSize
        self.lastError = lastError
    }
}

public struct JMChapterIntegrityReport: Sendable, Equatable {
    public let albumId: String
    public let chapterId: String
    public let chapterOrder: Int
    public let totalPages: Int
    public let validPages: Int
    public let missingPageNumbers: [Int]
    public let corruptedPageNumbers: [Int]

    public var issuePageNumbers: [Int] {
        Array(Set(missingPageNumbers).union(corruptedPageNumbers)).sorted()
    }

    public var isHealthy: Bool {
        totalPages > 0
            && validPages >= totalPages
            && missingPageNumbers.isEmpty
            && corruptedPageNumbers.isEmpty
    }

    public init(
        albumId: String,
        chapterId: String,
        chapterOrder: Int,
        totalPages: Int,
        validPages: Int,
        missingPageNumbers: [Int],
        corruptedPageNumbers: [Int]
    ) {
        self.albumId = albumId
        self.chapterId = chapterId
        self.chapterOrder = chapterOrder
        self.totalPages = totalPages
        self.validPages = validPages
        self.missingPageNumbers = missingPageNumbers
        self.corruptedPageNumbers = corruptedPageNumbers
    }
}

public struct JMAlbumIntegrityReport: Sendable, Equatable {
    public let albumId: String
    public let chapterReports: [JMChapterIntegrityReport]
    public let totalMissingCount: Int
    public let totalCorruptedCount: Int
    public let isHealthy: Bool

    public init(
        albumId: String,
        chapterReports: [JMChapterIntegrityReport],
        totalMissingCount: Int,
        totalCorruptedCount: Int,
        isHealthy: Bool
    ) {
        self.albumId = albumId
        self.chapterReports = chapterReports
        self.totalMissingCount = totalMissingCount
        self.totalCorruptedCount = totalCorruptedCount
        self.isHealthy = isHealthy
    }

    public init(albumId: String, chapterReports: [JMChapterIntegrityReport]) {
        self.albumId = albumId
        self.chapterReports = chapterReports
        self.totalMissingCount = chapterReports.reduce(0) { $0 + $1.missingPageNumbers.count }
        self.totalCorruptedCount = chapterReports.reduce(0) { $0 + $1.corruptedPageNumbers.count }
        self.isHealthy = !chapterReports.isEmpty && chapterReports.allSatisfy(\.isHealthy)
    }
}
