import Foundation
import Observation
import UIKit

@MainActor
@Observable
public final class AlbumDetailViewModel {
    public let albumId: String
    public let initialSummary: JMAlbumSummary?

    public private(set) var detail: JMAlbumDetail?
    public private(set) var isLoading: Bool = false
    public private(set) var errorMessage: String?
    public private(set) var isOfflineDetail: Bool = false
    public private(set) var isFavorite: Bool = false
    public private(set) var isTogglingFavorite: Bool = false
    public private(set) var isLiked: Bool = false
    public private(set) var isTogglingLike: Bool = false
    public private(set) var previewComments: [JMCommentItem] = []
    public private(set) var commentTotalCount: Int = 0
    public private(set) var isLoadingPreviewComments: Bool = false
    public private(set) var downloadedChapterIds: Set<String> = []

    public var isDescriptionExpanded: Bool = false
    public var copiedIdFeedback: Bool = false
    public var toastMessage: String?

    private let appState: AppState?
    private let apiClient: JMApiClient
    private let downloadManager: DownloadManager?
    private let documentsURL: URL?
    private let normalizedInputId: String
    private var loadTask: Task<Void, Never>?
    private var loadGeneration: Int = 0
    private var downloadedScanTask: Task<Void, Never>?
    private var downloadedScanGeneration: UInt64 = 0
    private var copyFeedbackTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?
    private var cloudFavoriteOverride: Bool?
    private var likeOverride: Bool?
    private var likesDelta: Int = 0
    private var likeMutationVersion: UInt64 = 0
    private var favoriteMutationVersion: UInt64 = 0
    private var hasLoadedPreviewComments: Bool = false

    private static let groupedIntegerFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = true
        formatter.groupingSeparator = ","
        formatter.groupingSize = 3
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter
    }()

    public init(
        albumId: String,
        initialSummary: JMAlbumSummary? = nil,
        appState: AppState? = nil,
        apiClient: JMApiClient = .shared,
        downloadManager: DownloadManager? = nil,
        documentsURL: URL? = nil
    ) {
        self.albumId = albumId
        self.initialSummary = initialSummary
        self.appState = appState
        self.apiClient = apiClient
        self.downloadManager = downloadManager
        self.documentsURL = documentsURL

        let trimmed = albumId.trimmingCharacters(in: .whitespacesAndNewlines)
        self.normalizedInputId = (try? JMIdentifier.parse(trimmed)) ?? trimmed
    }

    public var resolvedAlbumId: String {
        if let detailId = detail?.id.trimmingCharacters(in: .whitespacesAndNewlines), !detailId.isEmpty {
            return detailId
        }
        return normalizedInputId
    }

    public var resolvedTitle: String {
        if let detailName = detail?.name.trimmingCharacters(in: .whitespacesAndNewlines), !detailName.isEmpty {
            return detailName
        }
        if let summaryName = initialSummary?.name.trimmingCharacters(in: .whitespacesAndNewlines), !summaryName.isEmpty {
            return summaryName
        }
        return "JM\(resolvedAlbumId)"
    }

    public var displayAuthors: [String] {
        if let detail {
            return Self.cleanAuthors(detail.authors)
        }
        if let rawSummaryAuthor = initialSummary?.author {
            let split = rawSummaryAuthor
                .split(separator: ",")
                .map { String($0) }
            return Self.cleanAuthors(split)
        }
        return []
    }

    public var sortedChapters: [JMChapterSummary] {
        guard let detail else { return [] }
        return detail.chapters.sorted { $0.sort < $1.sort }
    }

    public var primaryChapter: JMChapterSummary? {
        sortedChapters.first
    }

    public var trimmedDescription: String {
        let raw = detail?.description ?? initialSummary?.description ?? ""
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var displayLikesText: String {
        let base = detail?.likes.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if base.isEmpty {
            return likesDelta > 0 ? "\(likesDelta)" : "0"
        }
        guard likesDelta != 0 else { return base }
        let hasCommaGrouping = base.contains(",")
        let normalized = hasCommaGrouping ? base.replacingOccurrences(of: ",", with: "") : base
        guard let parsed = Int(normalized) else {
            return base
        }
        let updated = max(0, parsed + likesDelta)
        if hasCommaGrouping {
            return Self.groupedIntegerFormatter.string(from: NSNumber(value: updated)) ?? "\(updated)"
        }
        return "\(updated)"
    }

    public var resolvedCommentTotal: Int {
        max(commentTotalCount, detail?.commentTotal ?? 0, previewComments.count)
    }

    public func isSearchableAuthor(_ author: String) -> Bool {
        let trimmed = author.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed != JMConstants.defaultAuthor
    }

    public func load(force: Bool = false) async {
        if !force, detail != nil, !isOfflineDetail {
            await refreshFavoriteState()
            return
        }

        if !force, let existingTask = loadTask {
            await withTaskCancellationHandler {
                await existingTask.value
            } onCancel: {
                existingTask.cancel()
            }
            return
        }

        loadTask?.cancel()
        loadGeneration += 1
        let generation = loadGeneration
        let startLikeVersion = likeMutationVersion
        let startFavoriteVersion = favoriteMutationVersion

        if !force, detail == nil, let offlineDetail = loadOfflineDetail() {
            detail = offlineDetail
            isOfflineDetail = true
            isLiked = likeOverride ?? offlineDetail.isLiked
            commentTotalCount = max(commentTotalCount, offlineDetail.commentTotal)
            isLoading = false
            errorMessage = nil
            await refreshDownloadedChaptersCache()
        } else {
            isLoading = (detail == nil)
            errorMessage = nil
        }

        await refreshFavoriteState()

        let targetId = albumId
        let client = apiClient
        let task = Task<Void, Never> { @MainActor [weak self] in
            do {
                try Task.checkCancellation()
                let fetched = try await client.fetchAlbum(id: targetId, allowRedirect: true)
                try Task.checkCancellation()
                guard let self, self.loadGeneration == generation else { return }
                self.detail = fetched
                self.isOfflineDetail = false
                self.errorMessage = nil
                self.isLoading = false
                self.loadTask = nil

                if force || self.favoriteMutationVersion == startFavoriteVersion {
                    self.cloudFavoriteOverride = nil
                }
                if force || self.likeMutationVersion == startLikeVersion {
                    self.likeOverride = nil
                    self.likesDelta = 0
                    self.isLiked = fetched.isLiked
                } else if let override = self.likeOverride {
                    self.isLiked = override
                }

                self.commentTotalCount = max(self.commentTotalCount, fetched.commentTotal)
                self.appState?.recordAlbumVisit(detail: fetched)
                await self.refreshFavoriteState()
                await self.refreshDownloadedChaptersCache()
            } catch is CancellationError {
                guard let self, self.loadGeneration == generation else { return }
                self.isLoading = false
                self.loadTask = nil
            } catch let urlError as URLError where urlError.code == .cancelled {
                guard let self, self.loadGeneration == generation else { return }
                self.isLoading = false
                self.loadTask = nil
            } catch {
                guard let self, self.loadGeneration == generation else { return }
                if self.detail == nil, let offlineFallback = self.loadOfflineDetail() {
                    self.detail = offlineFallback
                    self.isOfflineDetail = true
                    self.isLiked = self.likeOverride ?? offlineFallback.isLiked
                    self.commentTotalCount = max(self.commentTotalCount, offlineFallback.commentTotal)
                    self.errorMessage = nil
                    await self.refreshDownloadedChaptersCache()
                } else if self.detail != nil, self.isOfflineDetail {
                    self.errorMessage = nil
                } else {
                    self.errorMessage = error.localizedDescription
                }
                self.isLoading = false
                self.loadTask = nil
            }
        }
        loadTask = task

        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    public func cancelLoading() {
        loadGeneration += 1
        loadTask?.cancel()
        loadTask = nil
        downloadedScanGeneration &+= 1
        downloadedScanTask?.cancel()
        downloadedScanTask = nil
        isLoading = false
    }

    public func handleAuthStateChanged() async {
        cloudFavoriteOverride = nil
        likeOverride = nil
        likesDelta = 0
        favoriteMutationVersion &+= 1
        likeMutationVersion &+= 1

        guard let appState else { return }
        if appState.isLoggedIn {
            await load(force: true)
        } else {
            isLiked = false
            await refreshFavoriteState()
        }
    }

    public func refreshFavoriteState() async {
        if let appState, appState.isLoggedIn, !isOfflineDetail {
            if let override = cloudFavoriteOverride {
                isFavorite = override
            } else if let detail {
                isFavorite = detail.isFavorite
            }
            return
        }
        guard let downloadManager else { return }
        isFavorite = await downloadManager.isFavorite(albumId: resolvedAlbumId)
    }

    public func toggleFavorite() async {
        guard !isTogglingFavorite else { return }

        if let appState, appState.isLoggedIn, (!isOfflineDetail || downloadManager == nil) {
            isTogglingFavorite = true
            defer { isTogglingFavorite = false }

            let targetId = resolvedAlbumId
            let client = apiClient
            do {
                let result = try await appState.performAuthenticated(apiClient: client) {
                    try await client.toggleCloudFavorite(albumId: targetId)
                }
                let updatedFavorite: Bool
                switch result.action {
                case .added:
                    updatedFavorite = true
                    showToast("已加入云端收藏")
                case .removed:
                    updatedFavorite = false
                    showToast("已取消云端收藏")
                case .unknown:
                    updatedFavorite = !isFavorite
                    showToast(result.message.isEmpty ? "已更新云端收藏" : result.message)
                }
                isFavorite = updatedFavorite
                cloudFavoriteOverride = updatedFavorite
                favoriteMutationVersion &+= 1
            } catch {
                showToast("云端收藏操作失败：\(error.localizedDescription)")
            }
            return
        }

        guard let downloadManager else { return }
        isTogglingFavorite = true
        defer { isTogglingFavorite = false }

        let targetDetail = detail ?? JMAlbumDetail(
            id: resolvedAlbumId,
            name: resolvedTitle,
            authors: displayAuthors,
            description: trimmedDescription,
            tags: initialSummary?.tags ?? []
        )

        do {
            let updated = try await downloadManager.toggleFavorite(album: targetDetail)
            isFavorite = updated
            showToast(updated ? "已加入本地收藏" : "已取消本地收藏")
        } catch {
            showToast("收藏操作失败：\(error.localizedDescription)")
        }
    }

    public func toggleLike() async {
        guard !isTogglingLike else { return }

        guard let appState, appState.isLoggedIn else {
            appState?.isLoginSheetPresented = true
            showToast("请先登录账号后点赞")
            return
        }

        isTogglingLike = true
        defer { isTogglingLike = false }

        let targetId = resolvedAlbumId
        let client = apiClient
        do {
            let result = try await appState.performAuthenticated(apiClient: client) {
                try await client.likeAlbum(albumId: targetId)
            }
            let previousLiked = isLiked
            let serverMessage = result.message.trimmingCharacters(in: .whitespacesAndNewlines)

            if result.isSuccess {
                let updatedLiked = result.isLiked ?? !previousLiked
                isLiked = updatedLiked
                likeOverride = updatedLiked
                likeMutationVersion &+= 1
                if updatedLiked != previousLiked {
                    likesDelta += updatedLiked ? 1 : -1
                }
                if !serverMessage.isEmpty {
                    showToast(serverMessage)
                } else {
                    showToast(updatedLiked ? "点赞成功" : "已取消点赞")
                }
            } else {
                if let serverLiked = result.isLiked {
                    isLiked = serverLiked
                    likeOverride = serverLiked
                    likeMutationVersion &+= 1
                }
                showToast(serverMessage.isEmpty ? "点赞操作未成功" : serverMessage)
            }
        } catch {
            showToast("点赞失败：\(error.localizedDescription)")
        }
    }

    public func loadPreviewComments(force: Bool = false) async {
        guard !isOfflineDetail else { return }
        guard force || !hasLoadedPreviewComments else { return }
        guard !isLoadingPreviewComments else { return }

        isLoadingPreviewComments = true
        defer { isLoadingPreviewComments = false }

        do {
            let page = try await apiClient.fetchComments(albumId: resolvedAlbumId, page: 1)
            previewComments = Array(page.items.prefix(3))
            commentTotalCount = max(page.total, detail?.commentTotal ?? 0, page.items.count)
            hasLoadedPreviewComments = true
        } catch {
            // Keep album detail resilient when comments endpoint is temporarily unavailable.
        }
    }

    public func applyCommentsSnapshot(total: Int, items: [JMCommentItem]) {
        previewComments = Array(items.prefix(3))
        commentTotalCount = max(total, items.count)
        hasLoadedPreviewComments = true
    }

    public func verifyChapterIntegrity(chapter: JMChapterSummary, appState: AppState) async {
        guard let manager = downloadManager ?? appState.downloadManager else {
            showToast("下载管理器未就绪")
            return
        }

        do {
            let report = try await manager.verifyChapterIntegrity(
                albumId: resolvedAlbumId,
                chapterId: chapter.id,
                autoRepair: true
            )
            await appState.refreshDownloadState()
            if report.totalPages == 0 {
                showToast("第 \(chapter.sort) 话尚未获取页数清单")
            } else if report.isHealthy {
                showToast("第 \(chapter.sort) 话校验完整（\(report.validPages)/\(report.totalPages) 页）")
            } else {
                showToast("第 \(chapter.sort) 话发现 \(report.missingPageNumbers.count) 缺失/\(report.corruptedPageNumbers.count) 损坏，已触发补下")
            }
        } catch {
            showToast("校验失败：\(error.localizedDescription)")
        }
    }

    public func readerContext(for chapter: JMChapterSummary, initialPageIndex: Int = 0) -> JMReaderContext {
        let chapters = sortedChapters.isEmpty ? [chapter] : sortedChapters
        let trimmedChapterName = chapter.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let chapterTitle = trimmedChapterName.isEmpty ? "第 \(chapter.sort) 话" : trimmedChapterName

        return JMReaderContext(
            albumId: resolvedAlbumId,
            albumTitle: resolvedTitle,
            chapterId: chapter.id,
            chapterTitle: chapterTitle,
            chapterSort: chapter.sort,
            chapters: chapters,
            initialPageIndex: initialPageIndex
        )
    }

    public func isChapterDownloaded(_ chapter: JMChapterSummary) -> Bool {
        if let liveStatus = appState?.chapterStatus(albumId: resolvedAlbumId, chapterId: chapter.id) {
            return liveStatus == .completed
        }
        return downloadedChapterIds.contains(chapter.id)
    }

    public func refreshDownloadedChaptersCache() async {
        let chapters = sortedChapters
        guard !chapters.isEmpty else {
            downloadedScanGeneration &+= 1
            downloadedScanTask?.cancel()
            downloadedScanTask = nil
            downloadedChapterIds = []
            return
        }

        let targetAlbumId = resolvedAlbumId
        let targetTitle = resolvedTitle
        let docsURL = documentsURL

        var completedFromState = Set<String>()
        var chaptersToScan: [JMChapterSummary] = []
        for chapter in chapters {
            if let liveStatus = appState?.chapterStatus(albumId: targetAlbumId, chapterId: chapter.id) {
                if liveStatus == .completed {
                    completedFromState.insert(chapter.id)
                }
            } else {
                chaptersToScan.append(chapter)
            }
        }

        downloadedScanGeneration &+= 1
        let generation = downloadedScanGeneration
        downloadedScanTask?.cancel()

        let completedSnapshot = completedFromState
        let chaptersSnapshot = chaptersToScan

        guard !chaptersSnapshot.isEmpty else {
            downloadedScanTask = nil
            downloadedChapterIds = completedSnapshot
            return
        }

        let scanTask = Task<Void, Never> { @MainActor [weak self] in
            let scannedIds = await Task.detached(priority: .utility) { [chaptersSnapshot, targetAlbumId, targetTitle, docsURL] in
                var found = Set<String>()
                for chapter in chaptersSnapshot {
                    if Task.isCancelled { break }
                    if JMOfflineLocator.isChapterDownloaded(
                        albumId: targetAlbumId,
                        albumTitle: targetTitle,
                        chapterSort: chapter.sort,
                        photoId: chapter.id,
                        documentsURL: docsURL
                    ) {
                        found.insert(chapter.id)
                    }
                }
                return found
            }.value

            guard let self, !Task.isCancelled, self.downloadedScanGeneration == generation else {
                return
            }
            self.downloadedChapterIds = completedSnapshot.union(scannedIds)
            self.downloadedScanTask = nil
        }
        downloadedScanTask = scanTask

        await withTaskCancellationHandler {
            await scanTask.value
        } onCancel: {
            scanTask.cancel()
        }
    }

    private func loadOfflineDetail() -> JMAlbumDetail? {
        let titleHint = initialSummary?.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedHint = (titleHint?.isEmpty == false) ? titleHint : nil

        let candidates = [normalizedInputId, albumId.trimmingCharacters(in: .whitespacesAndNewlines)]
            .filter { !$0.isEmpty }
        for candidate in candidates {
            if let metadata = JMOfflineLocator.loadMetadata(
                albumId: candidate,
                albumTitle: resolvedHint,
                documentsURL: documentsURL
            ) {
                return metadata.toAlbumDetail()
            }
        }
        return nil
    }

    public func copyAlbumId() {
        let code = "JM\(resolvedAlbumId)"
        UIPasteboard.general.string = code
        appState?.registerSelfCopiedAlbumId(resolvedAlbumId)
        copiedIdFeedback = true

        copyFeedbackTask?.cancel()
        copyFeedbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.8))
            guard !Task.isCancelled else { return }
            self?.copiedIdFeedback = false
        }

        showToast("已复制 \(code)")
    }

    public func showToast(_ message: String) {
        toastMessage = message
        toastTask?.cancel()
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.2))
            guard !Task.isCancelled else { return }
            self?.toastMessage = nil
        }
    }

    public func dismissError() {
        errorMessage = nil
    }

    private static func cleanAuthors(_ rawAuthors: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in rawAuthors {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  trimmed != JMConstants.defaultAuthor,
                  seen.insert(trimmed).inserted else {
                continue
            }
            result.append(trimmed)
        }
        return result
    }
}
