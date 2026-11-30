import Foundation
import Observation
import SwiftUI

public enum BookshelfFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case downloading
    case favorite

    public var id: String { rawValue }

    public var displayTitle: String {
        switch self {
        case .all:
            return "全部"
        case .downloading:
            return "下载中"
        case .favorite:
            return "已收藏"
        }
    }
}

public enum BookshelfSortOption: String, CaseIterable, Identifiable, Sendable {
    case updatedAt
    case byteSize
    case title

    public var id: String { rawValue }

    public var displayTitle: String {
        switch self {
        case .updatedAt:
            return "最近更新"
        case .byteSize:
            return "占用空间"
        case .title:
            return "标题"
        }
    }

    public var symbolName: String {
        switch self {
        case .updatedAt:
            return "clock"
        case .byteSize:
            return "internaldrive"
        case .title:
            return "textformat.abc"
        }
    }
}

@MainActor
@Observable
public final class BookshelfViewModel {
    public var selectedFilter: BookshelfFilter = .all {
        didSet {
            if selectedFilter != oldValue, isSelectionMode {
                selectedAlbumIds.removeAll()
            }
        }
    }
    public var searchQuery: String = "" {
        didSet {
            if searchQuery != oldValue, isSelectionMode {
                selectedAlbumIds.removeAll()
            }
        }
    }
    public var sortOption: BookshelfSortOption = .updatedAt
    public var expandedAlbumIds: Set<String> = []

    public var isSelectionMode: Bool = false {
        didSet {
            if !isSelectionMode {
                selectedAlbumIds.removeAll()
            }
        }
    }
    public var selectedAlbumIds: Set<String> = []

    public private(set) var isCheckingUpdates: Bool = false
    public private(set) var updateResultsByAlbumId: [String: JMAlbumUpdateCheckResult] = [:]
    public private(set) var isPausedForCellular: Bool = false

    public private(set) var isPerformingAction: Bool = false
    public private(set) var exportingDescription: String? = nil
    public var exportedArchive: JMExportedArchive? = nil

    public private(set) var bannerMessage: String? = nil
    public private(set) var bannerIsError: Bool = false

    private let appState: AppState
    private var bannerDismissTask: Task<Void, Never>?

    public init(appState: AppState) {
        self.appState = appState
    }

    // MARK: - Filtering & Sorting

    public func filteredAndSortedAlbums(from albums: [DownloadedAlbum]) -> [DownloadedAlbum] {
        let filtered = albums.filter { album in
            matches(album, filter: selectedFilter) && matchesSearch(album, query: searchQuery)
        }

        switch sortOption {
        case .updatedAt:
            return filtered.sorted { lhs, rhs in
                if lhs.updatedAt != rhs.updatedAt {
                    return lhs.updatedAt > rhs.updatedAt
                }
                return lhs.albumId < rhs.albumId
            }
        case .byteSize:
            return filtered.sorted { lhs, rhs in
                let lhsSize = albumByteSize(for: lhs)
                let rhsSize = albumByteSize(for: rhs)
                if lhsSize != rhsSize {
                    return lhsSize > rhsSize
                }
                if lhs.updatedAt != rhs.updatedAt {
                    return lhs.updatedAt > rhs.updatedAt
                }
                return lhs.albumId < rhs.albumId
            }
        case .title:
            return filtered.sorted { lhs, rhs in
                let lhsTitle = lhs.title.isEmpty ? "JM\(lhs.albumId)" : lhs.title
                let rhsTitle = rhs.title.isEmpty ? "JM\(rhs.albumId)" : rhs.title
                let comparison = lhsTitle.localizedStandardCompare(rhsTitle)
                if comparison != .orderedSame {
                    return comparison == .orderedAscending
                }
                return lhs.albumId < rhs.albumId
            }
        }
    }

    public func filteredAlbums(from albums: [DownloadedAlbum]) -> [DownloadedAlbum] {
        filteredAndSortedAlbums(from: albums)
    }

    public func count(for filter: BookshelfFilter, in albums: [DownloadedAlbum]) -> Int {
        albums.reduce(into: 0) { count, album in
            if matches(album, filter: filter) {
                count += 1
            }
        }
    }

    private func matches(_ album: DownloadedAlbum, filter: BookshelfFilter) -> Bool {
        switch filter {
        case .all:
            return !album.chapters.isEmpty && album.chapters.allSatisfy { $0.status == .completed }
        case .downloading:
            return album.chapters.contains { $0.status != .completed }
        case .favorite:
            return album.isFavorite
        }
    }

    private func matchesSearch(_ album: DownloadedAlbum, query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }

        if album.title.localizedCaseInsensitiveContains(trimmed) {
            return true
        }
        if album.author.localizedCaseInsensitiveContains(trimmed) {
            return true
        }
        if album.albumId.localizedCaseInsensitiveContains(trimmed) {
            return true
        }
        if "JM\(album.albumId)".localizedCaseInsensitiveContains(trimmed) {
            return true
        }
        let compactQuery = trimmed.replacingOccurrences(of: " ", with: "")
        if compactQuery != trimmed,
           "JM\(album.albumId)".localizedCaseInsensitiveContains(compactQuery) {
            return true
        }
        if album.tags.contains(where: { $0.localizedCaseInsensitiveContains(trimmed) }) {
            return true
        }
        return false
    }

    public func albumByteSize(for album: DownloadedAlbum) -> Int64 {
        album.chapters.reduce(Int64(0)) { $0 + max(0, $1.byteSize) }
    }

    // MARK: - Multi-Select Batch Operations

    public func isSelected(_ albumId: String) -> Bool {
        selectedAlbumIds.contains(albumId)
    }

    public func toggleSelection(_ albumId: String) {
        if selectedAlbumIds.contains(albumId) {
            selectedAlbumIds.remove(albumId)
        } else {
            selectedAlbumIds.insert(albumId)
        }
    }

    public func selectAll(in albums: [DownloadedAlbum]) {
        selectedAlbumIds = Set(albums.map(\.albumId))
    }

    public func clearSelection() {
        selectedAlbumIds.removeAll()
    }

    public func isAllSelected(in albums: [DownloadedAlbum]) -> Bool {
        guard !albums.isEmpty else { return false }
        return albums.allSatisfy { selectedAlbumIds.contains($0.albumId) }
    }

    public func selectedCount(in albums: [DownloadedAlbum]) -> Int {
        albums.reduce(into: 0) { count, album in
            if selectedAlbumIds.contains(album.albumId) {
                count += 1
            }
        }
    }

    public func selectedByteSize(in albums: [DownloadedAlbum]) -> Int64 {
        albums.reduce(Int64(0)) { sum, album in
            guard selectedAlbumIds.contains(album.albumId) else { return sum }
            return sum + albumByteSize(for: album)
        }
    }

    public func deleteSelectedAlbums(from albums: [DownloadedAlbum]) async {
        guard let manager = appState.downloadManager else { return }
        let targetAlbums = albums.filter { selectedAlbumIds.contains($0.albumId) }
        let targetIds = targetAlbums.map(\.albumId)
        guard !targetIds.isEmpty else { return }

        let freedBytes = targetAlbums.reduce(Int64(0)) { sum, album in
            sum + albumByteSize(for: album)
        }

        isPerformingAction = true
        defer { isPerformingAction = false }

        do {
            try await manager.deleteAlbums(albumIds: targetIds)
            for albumId in targetIds {
                expandedAlbumIds.remove(albumId)
                selectedAlbumIds.remove(albumId)
                updateResultsByAlbumId.removeValue(forKey: albumId)
            }
            isSelectionMode = false
            await appState.refreshDownloadState()
            if freedBytes > 0 {
                let sizeText = ByteCountFormatter.string(fromByteCount: freedBytes, countStyle: .file)
                showBanner("已删除 \(targetIds.count) 部作品，释放 \(sizeText)", isError: false)
            } else {
                showBanner("已删除 \(targetIds.count) 部离线作品", isError: false)
            }
        } catch {
            showBanner("批量删除失败：\(error.localizedDescription)", isError: true)
        }
    }

    // MARK: - Ongoing-Series Update Check & Cellular State

    public func updateResult(for albumId: String) -> JMAlbumUpdateCheckResult? {
        guard let result = updateResultsByAlbumId[albumId], result.hasUpdates else {
            return nil
        }
        return result
    }

    public func checkUpdates(for albums: [DownloadedAlbum]) async {
        guard !isCheckingUpdates else { return }
        guard let manager = appState.downloadManager else { return }

        let candidateAlbums = albums.filter { !$0.chapters.isEmpty }
        let targetIds = Array(Set(candidateAlbums.map(\.albumId))).sorted()
        guard !targetIds.isEmpty else {
            showBanner("暂无可检查更新的离线作品", isError: false)
            return
        }

        isCheckingUpdates = true
        defer { isCheckingUpdates = false }

        let summary = await manager.checkForNewChaptersSummary(albumIds: targetIds)
        if summary.results.isEmpty && summary.hasFailures {
            showBanner("检查更新失败，请检查网络连接", isError: true)
            return
        }

        var updatedCount = 0
        for result in summary.results {
            if result.hasUpdates {
                updateResultsByAlbumId[result.albumId] = result
                updatedCount += 1
            } else {
                updateResultsByAlbumId.removeValue(forKey: result.albumId)
            }
        }

        if summary.hasFailures {
            if updatedCount > 0 {
                showBanner(
                    "发现 \(updatedCount) 部作品有新章节，另有 \(summary.failedCount) 部检查失败",
                    isError: true
                )
            } else {
                showBanner(
                    "已完成 \(summary.succeededCount)/\(summary.totalRequestedCount) 部检查（暂无更新），\(summary.failedCount) 部检查失败",
                    isError: true
                )
            }
        } else if updatedCount > 0 {
            showBanner("发现 \(updatedCount) 部作品有新章节", isError: false)
        } else {
            showBanner("全部离线作品均为最新", isError: false)
        }
    }

    public func downloadNewChapters(for albumId: String) async {
        guard let manager = appState.downloadManager,
              let result = updateResultsByAlbumId[albumId],
              result.hasUpdates else {
            return
        }

        do {
            _ = try await manager.enqueue(album: result.remoteDetail, chapters: result.newChapters)
            updateResultsByAlbumId.removeValue(forKey: albumId)
            await appState.refreshDownloadState()
            await refreshCellularPauseState()
            showBanner("已将 \(result.newChapters.count) 话新章节加入下载队列", isError: false)
        } catch {
            showBanner("补下新章节失败：\(error.localizedDescription)", isError: true)
        }
    }

    public func refreshCellularPauseState() async {
        guard let manager = appState.downloadManager else {
            isPausedForCellular = false
            return
        }
        isPausedForCellular = await manager.isPausedForCellular()
    }

    public func sortedChapters(for album: DownloadedAlbum) -> [DownloadedChapter] {
        album.chapters.sorted { lhs, rhs in
            if lhs.chapterOrder != rhs.chapterOrder {
                return lhs.chapterOrder < rhs.chapterOrder
            }
            return lhs.chapterId < rhs.chapterId
        }
    }

    public func aggregateStatus(for album: DownloadedAlbum) -> JMDownloadStatus? {
        let chapters = album.chapters
        guard !chapters.isEmpty else { return nil }
        if chapters.contains(where: { $0.status == .downloading }) {
            return .downloading
        }
        if chapters.contains(where: { $0.status == .queued }) {
            return .queued
        }
        if chapters.contains(where: { $0.status == .partialFailure }) {
            return .partialFailure
        }
        if chapters.contains(where: { $0.status == .paused }) {
            return .paused
        }
        return .completed
    }

    public func albumProgress(for album: DownloadedAlbum) -> (completedPages: Int, totalPages: Int, byteSize: Int64) {
        var completed = 0
        var total = 0
        var bytes: Int64 = 0
        for chapter in album.chapters {
            completed += max(0, chapter.completedPages)
            total += max(chapter.totalPages, chapter.completedPages)
            bytes += max(0, chapter.byteSize)
        }
        return (completed, total, bytes)
    }

    public func isExpanded(_ albumId: String) -> Bool {
        expandedAlbumIds.contains(albumId)
    }

    public func toggleExpanded(_ albumId: String) {
        if expandedAlbumIds.contains(albumId) {
            expandedAlbumIds.remove(albumId)
        } else {
            expandedAlbumIds.insert(albumId)
        }
    }

    public func syncDefaultExpansion(for albums: [DownloadedAlbum]) {
        for album in albums where !expandedAlbumIds.contains(album.albumId) {
            if album.chapters.contains(where: { $0.status != .completed }) || album.chapters.count <= 3 {
                expandedAlbumIds.insert(album.albumId)
            }
        }
    }

    // MARK: - Navigation Contexts

    public func readerContext(for album: DownloadedAlbum, chapter: DownloadedChapter) -> JMReaderContext {
        let metadata = JMOfflineLocator.loadMetadata(albumId: album.albumId, albumTitle: album.title)
        let chaptersFromMetadata = metadata?.chapters.map {
            JMChapterSummary(id: $0.chapterId, sort: $0.chapterOrder, name: $0.chapterTitle)
        } ?? []

        let chaptersFromModel = sortedChapters(for: album).map {
            JMChapterSummary(id: $0.chapterId, sort: $0.chapterOrder, name: $0.chapterTitle)
        }

        var mergedById: [String: JMChapterSummary] = [:]
        for item in chaptersFromModel {
            mergedById[item.id] = item
        }
        for item in chaptersFromMetadata where mergedById[item.id] == nil {
            mergedById[item.id] = item
        }

        let orderedChapters = mergedById.values.sorted { lhs, rhs in
            if lhs.sort != rhs.sort {
                return lhs.sort < rhs.sort
            }
            return lhs.id < rhs.id
        }

        let resolvedTitle = chapter.chapterTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return JMReaderContext(
            albumId: album.albumId,
            albumTitle: album.title,
            chapterId: chapter.chapterId,
            chapterTitle: resolvedTitle.isEmpty ? "第 \(chapter.chapterOrder) 话" : resolvedTitle,
            chapterSort: chapter.chapterOrder,
            chapters: orderedChapters.isEmpty
                ? [JMChapterSummary(id: chapter.chapterId, sort: chapter.chapterOrder, name: chapter.chapterTitle)]
                : orderedChapters
        )
    }

    public func summary(for album: DownloadedAlbum) -> JMAlbumSummary {
        JMAlbumSummary(
            id: album.albumId,
            name: album.title,
            author: album.author,
            description: album.albumDescription,
            tags: album.tags
        )
    }

    public func albumDetail(for album: DownloadedAlbum) -> JMAlbumDetail {
        if let metadata = JMOfflineLocator.loadMetadata(albumId: album.albumId, albumTitle: album.title) {
            return metadata.toAlbumDetail()
        }
        let chapters = sortedChapters(for: album).map {
            JMChapterSummary(id: $0.chapterId, sort: $0.chapterOrder, name: $0.chapterTitle)
        }
        let authors = album.author
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let totalPages = album.chapters.reduce(0) { $0 + max($1.totalPages, $1.completedPages) }
        return JMAlbumDetail(
            id: album.albumId,
            name: album.title,
            authors: authors,
            description: album.albumDescription,
            pageCount: totalPages,
            tags: album.tags,
            chapters: chapters,
            isFavorite: album.isFavorite
        )
    }

    // MARK: - Queue Controls

    public func resumeAll() async {
        guard let manager = appState.downloadManager else { return }
        await manager.resumeAll()
        await appState.refreshDownloadState()
        showBanner("已恢复全部下载任务", isError: false)
    }

    public func pauseAll() async {
        guard let manager = appState.downloadManager else { return }
        await manager.pauseAll()
        await appState.refreshDownloadState()
        showBanner("已暂停全部下载任务", isError: false)
    }

    public func togglePauseResumeAlbum(_ album: DownloadedAlbum) async {
        guard let manager = appState.downloadManager else { return }
        let hasActiveOrPending = album.chapters.contains { $0.status.isActiveOrPending }
        if hasActiveOrPending {
            await manager.pauseAlbum(albumId: album.albumId)
            showBanner("已暂停 JM\(album.albumId) 下载", isError: false)
        } else {
            await manager.resumeAlbum(albumId: album.albumId)
            showBanner("已继续 JM\(album.albumId) 下载", isError: false)
        }
        await appState.refreshDownloadState()
    }

    public func togglePauseResumeChapter(_ chapter: DownloadedChapter) async {
        guard let manager = appState.downloadManager else { return }
        switch chapter.status {
        case .queued, .downloading:
            await manager.pauseChapter(albumId: chapter.albumId, chapterId: chapter.chapterId)
        case .paused:
            await manager.resumeChapter(albumId: chapter.albumId, chapterId: chapter.chapterId)
        case .partialFailure:
            await manager.retryFailedPages(albumId: chapter.albumId, chapterId: chapter.chapterId)
        case .completed:
            break
        }
        await appState.refreshDownloadState()
    }

    public func retryChapter(_ chapter: DownloadedChapter) async {
        guard let manager = appState.downloadManager else { return }
        await manager.retryFailedPages(albumId: chapter.albumId, chapterId: chapter.chapterId)
        await appState.refreshDownloadState()
    }

    public func toggleFavorite(_ album: DownloadedAlbum) async {
        guard let manager = appState.downloadManager else { return }
        do {
            let detail = albumDetail(for: album)
            let isFav = try await manager.toggleFavorite(album: detail)
            await appState.refreshDownloadState()
            showBanner(isFav ? "已加入本地收藏" : "已取消本地收藏", isError: false)
        } catch {
            showBanner("收藏状态更新失败：\(error.localizedDescription)", isError: true)
        }
    }

    // MARK: - Integrity Check & Repair

    public func verifyAlbumIntegrity(_ album: DownloadedAlbum) async {
        guard let manager = appState.downloadManager else { return }
        isPerformingAction = true
        defer { isPerformingAction = false }

        do {
            let report = try await manager.verifyAlbumIntegrity(albumId: album.albumId, autoRepair: true)
            await appState.refreshDownloadState()
            if report.chapterReports.isEmpty {
                showBanner("JM\(album.albumId) 暂无可校验的章节", isError: false)
            } else if report.isHealthy {
                showBanner("JM\(album.albumId) 校验完成：全部章节完整无损", isError: false)
            } else {
                showBanner(
                    "JM\(album.albumId) 校验完成：\(report.totalMissingCount) 页缺失、\(report.totalCorruptedCount) 页损坏，已加入单独补下",
                    isError: false
                )
            }
        } catch {
            showBanner("校验失败：\(error.localizedDescription)", isError: true)
        }
    }

    public func verifyChapterIntegrity(_ chapter: DownloadedChapter) async {
        guard let manager = appState.downloadManager else { return }
        isPerformingAction = true
        defer { isPerformingAction = false }

        do {
            let report = try await manager.verifyChapterIntegrity(
                albumId: chapter.albumId,
                chapterId: chapter.chapterId,
                autoRepair: true
            )
            await appState.refreshDownloadState()
            if report.totalPages == 0 {
                showBanner("第 \(report.chapterOrder) 话尚未获取页数清单，请联网恢复下载", isError: true)
            } else if report.isHealthy {
                showBanner(
                    "第 \(report.chapterOrder) 话校验通过（\(report.validPages)/\(report.totalPages) 页完整）",
                    isError: false
                )
            } else {
                showBanner(
                    "第 \(report.chapterOrder) 话发现 \(report.missingPageNumbers.count) 页缺失、\(report.corruptedPageNumbers.count) 页损坏，已触发单独补下",
                    isError: false
                )
            }
        } catch {
            showBanner("章节校验失败：\(error.localizedDescription)", isError: true)
        }
    }

    // MARK: - Export (.cbz / .pdf)

    public func exportAlbum(_ album: DownloadedAlbum, format: JMExportFormat) async {
        guard exportingDescription == nil else { return }
        exportingDescription = "正在导出 JM\(album.albumId) \(format.displayTitle)..."
        defer { exportingDescription = nil }

        let chapters = sortedChapters(for: album).map {
            (chapterOrder: $0.chapterOrder, chapterId: $0.chapterId)
        }
        let metadata = exportMetadata(for: album)

        let activeExcludedURLs = Set([exportedArchive?.fileURL].compactMap { $0 })
        await Task.detached(priority: .utility) {
            ArchiveExporter.cleanupTemporaryExports(olderThan: 3600, excluding: activeExcludedURLs)
        }.value

        do {
            let archive = try await ArchiveExporter.exportAlbum(
                albumId: album.albumId,
                albumTitle: album.title,
                chapters: chapters.isEmpty ? nil : chapters,
                format: format,
                metadata: metadata
            )
            exportedArchive = archive
            showBanner("已生成 \(archive.fileURL.lastPathComponent)（\(archive.pageCount) 页）", isError: false)
        } catch {
            showBanner("导出失败：\(error.localizedDescription)", isError: true)
        }
    }

    public func exportChapter(
        _ album: DownloadedAlbum,
        chapter: DownloadedChapter,
        format: JMExportFormat
    ) async {
        guard exportingDescription == nil else { return }
        exportingDescription = "正在导出第 \(chapter.chapterOrder) 话 \(format.displayTitle)..."
        defer { exportingDescription = nil }

        let metadata = exportMetadata(for: album)

        let activeExcludedURLs = Set([exportedArchive?.fileURL].compactMap { $0 })
        await Task.detached(priority: .utility) {
            ArchiveExporter.cleanupTemporaryExports(olderThan: 3600, excluding: activeExcludedURLs)
        }.value

        do {
            let archive = try await ArchiveExporter.exportChapter(
                albumId: album.albumId,
                albumTitle: album.title,
                chapterOrder: chapter.chapterOrder,
                chapterId: chapter.chapterId,
                format: format,
                metadata: metadata
            )
            exportedArchive = archive
            showBanner("已生成 \(archive.fileURL.lastPathComponent)（\(archive.pageCount) 页）", isError: false)
        } catch {
            showBanner("导出失败：\(error.localizedDescription)", isError: true)
        }
    }

    internal func exportMetadata(
        for album: DownloadedAlbum,
        documentsURL: URL? = nil
    ) -> JMOfflineMetadata {
        let diskMetadata = JMOfflineLocator.loadMetadata(
            albumId: album.albumId,
            albumTitle: album.title,
            documentsURL: documentsURL
        )

        let diskTitle = diskMetadata?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let modelTitle = album.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle = !modelTitle.isEmpty ? modelTitle : (!diskTitle.isEmpty ? diskTitle : "JM\(album.albumId)")

        let diskSanitized = diskMetadata?.sanitizedTitle.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let modelSanitized = album.sanitizedTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedSanitized: String
        if !modelSanitized.isEmpty {
            resolvedSanitized = modelSanitized
        } else if !diskSanitized.isEmpty {
            resolvedSanitized = diskSanitized
        } else {
            resolvedSanitized = JMOfflineLocator.sanitizeTitle(resolvedTitle)
        }

        let diskAuthors = (diskMetadata?.authors ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let modelAuthors = album.author
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let resolvedAuthors = !diskAuthors.isEmpty ? diskAuthors : modelAuthors

        let diskDescription = diskMetadata?.albumDescription.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let modelDescription = album.albumDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedDescription = !diskDescription.isEmpty ? diskDescription : modelDescription

        let diskTags = (diskMetadata?.tags ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let modelTags = album.tags
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let resolvedTags = !diskTags.isEmpty ? diskTags : modelTags

        var chaptersById: [String: JMOfflineChapterMetadata] = [:]
        for item in diskMetadata?.chapters ?? [] {
            chaptersById[item.chapterId] = item
        }
        for chapter in sortedChapters(for: album) {
            let existing = chaptersById[chapter.chapterId]
            let existingTitle = existing?.chapterTitle.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let modelChapterTitle = chapter.chapterTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedChapterTitle = !modelChapterTitle.isEmpty ? modelChapterTitle : existingTitle
            chaptersById[chapter.chapterId] = JMOfflineChapterMetadata(
                chapterId: chapter.chapterId,
                chapterOrder: chapter.chapterOrder,
                chapterTitle: resolvedChapterTitle,
                pageCount: max(chapter.totalPages, existing?.pageCount ?? 0),
                completedPages: max(chapter.completedPages, existing?.completedPages ?? 0),
                isCompleted: chapter.status == .completed || (existing?.isCompleted ?? false)
            )
        }

        let mergedChapters = chaptersById.values.sorted { lhs, rhs in
            if lhs.chapterOrder != rhs.chapterOrder {
                return lhs.chapterOrder < rhs.chapterOrder
            }
            return lhs.chapterId < rhs.chapterId
        }
        let mergedTotalPages = max(
            diskMetadata?.totalPages ?? 0,
            mergedChapters.reduce(0) { $0 + max($1.pageCount, $1.completedPages) }
        )

        return JMOfflineMetadata(
            schemaVersion: diskMetadata?.schemaVersion ?? 1,
            albumId: album.albumId,
            title: resolvedTitle,
            sanitizedTitle: resolvedSanitized,
            authors: resolvedAuthors,
            albumDescription: resolvedDescription,
            tags: resolvedTags,
            totalChapters: max(diskMetadata?.totalChapters ?? 0, album.totalChaptersCount, mergedChapters.count),
            totalPages: mergedTotalPages,
            updatedAt: diskMetadata?.updatedAt ?? album.updatedAt,
            chapters: mergedChapters
        )
    }

    // MARK: - Deletion

    public func deleteAlbum(_ album: DownloadedAlbum) async {
        guard let manager = appState.downloadManager else { return }
        do {
            try await manager.deleteAlbum(albumId: album.albumId)
            expandedAlbumIds.remove(album.albumId)
            selectedAlbumIds.remove(album.albumId)
            updateResultsByAlbumId.removeValue(forKey: album.albumId)
            await appState.refreshDownloadState()
            showBanner("已删除 JM\(album.albumId) 本地文件", isError: false)
        } catch {
            showBanner("删除失败：\(error.localizedDescription)", isError: true)
        }
    }

    public func deleteChapter(_ chapter: DownloadedChapter) async {
        guard let manager = appState.downloadManager else { return }
        do {
            try await manager.deleteChapter(albumId: chapter.albumId, chapterId: chapter.chapterId)
            await appState.refreshDownloadState()
            showBanner("已删除第 \(chapter.chapterOrder) 话本地文件", isError: false)
        } catch {
            showBanner("删除失败：\(error.localizedDescription)", isError: true)
        }
    }

    // MARK: - Banner Helpers

    public func showBanner(_ message: String, isError: Bool) {
        bannerMessage = message
        bannerIsError = isError
        bannerDismissTask?.cancel()
        bannerDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(3.5))
            guard !Task.isCancelled else { return }
            self?.bannerMessage = nil
        }
    }

    public func dismissBanner() {
        bannerDismissTask?.cancel()
        bannerMessage = nil
    }
}
