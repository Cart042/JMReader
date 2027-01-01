import Foundation
import Observation
import UIKit

@MainActor
@Observable
public final class ComicReaderViewModel {
    public typealias ReadingMode = JMReaderReadingMode

    public struct PrefetchedChapterPayload: Sendable, Equatable {
        public let chapterId: String
        public let detail: JMChapterDetail
        public let scrambleId: Int

        public init(chapterId: String, detail: JMChapterDetail, scrambleId: Int) {
            self.chapterId = chapterId
            self.detail = detail
            self.scrambleId = scrambleId
        }
    }

    public enum PageLoadState: Sendable {
        case idle
        case loading
        case loaded(UIImage)
        case failed(String)

        public var image: UIImage? {
            if case let .loaded(image) = self {
                return image
            }
            return nil
        }

        public var errorMessage: String? {
            if case let .failed(message) = self {
                return message
            }
            return nil
        }

        public var isFailed: Bool {
            if case .failed = self {
                return true
            }
            return false
        }

        public var isLoading: Bool {
            if case .loading = self {
                return true
            }
            return false
        }
    }

    public static let defaultAspectRatio: CGFloat = 0.707
    public static let maxRetainedLoadedPages: Int = 13
    public static let retainedLoadedPageRadius: Int = 5
    public nonisolated static let crossChapterPrefetchThresholdPages: Int = 3
    public nonisolated static let crossChapterPrefetchImageCount: Int = 3

    /// JMComic computes per-page slice counts from the chapter's numeric `photoId`,
    /// never the parent series `albumId` on multi-chapter albums.
    public nonisolated static func chapterScrambleAid(photoId: String) -> Int {
        if let parsed = try? JMIdentifier.parse(photoId), let numeric = Int(parsed) {
            return numeric
        }
        let trimmed = photoId.trimmingCharacters(in: .whitespacesAndNewlines)
        return Int(trimmed) ?? 0
    }

    /// Returns `true` when the reader is within the last 3 pages of a chapter and a next chapter exists.
    public nonisolated static func shouldPrefetchNextChapter(
        at pageIndex: Int,
        totalPages: Int,
        hasNextChapter: Bool
    ) -> Bool {
        guard hasNextChapter, totalPages > 0, pageIndex >= 0, pageIndex < totalPages else {
            return false
        }
        return pageIndex >= max(0, totalPages - crossChapterPrefetchThresholdPages)
    }

    public let albumId: String
    public let albumTitle: String
    public let preferences: JMReaderPreferences

    public private(set) var chapters: [JMChapterSummary]
    public private(set) var currentChapterId: String
    public private(set) var currentChapterTitle: String
    public private(set) var currentChapterSort: Int

    public var readingMode: ReadingMode {
        didSet {
            if preferences.readingMode != readingMode {
                preferences.readingMode = readingMode
            }
        }
    }

    public private(set) var isLoadingChapter: Bool = false
    public private(set) var chapterErrorMessage: String?
    public private(set) var isOfflineChapter: Bool = false
    public private(set) var scrambleId: Int = JMConstants.defaultScrambleId

    public private(set) var pageFilenames: [String] = []
    public private(set) var localPageURLs: [URL] = []
    public private(set) var pageStates: [Int: PageLoadState] = [:]
    public private(set) var pageAspectRatios: [Int: CGFloat] = [:]
    public private(set) var layoutRevision: Int = 0
    public private(set) var pageRenderRevision: Int = 0
    public private(set) var prefetchedNextChapter: [String: PrefetchedChapterPayload] = [:]
    @ObservationIgnored public private(set) var mountedPageRange: ClosedRange<Int>? = nil

    public var currentPageIndex: Int = 0

    public private(set) var imageDomains: [String]
    public private(set) var activeImageDomain: String
    public private(set) var latencies: [String: JMDomainLatency] = [:]
    public private(set) var isMeasuringCDN: Bool = false

    private struct PageLoadEntry {
        let token: UUID
        let task: Task<Void, Never>
    }

    private struct PrefetchMetadataEntry {
        let id: UUID
        let task: Task<PrefetchedChapterPayload?, Never>
    }

    private struct PrefetchImagesEntry {
        let id: UUID
        let task: Task<Void, Never>
    }

    private let appState: AppState
    private let apiClient: JMApiClient
    private let imageLoader: JMImageLoader
    private let domainManager: JMDomainManager
    private let documentsURL: URL?

    private var chapterGeneration: Int = 0
    private var chapterLoadTask: Task<Void, Never>?
    private var eagerInitialPageTask: Task<Void, Never>?
    private var pageLoadTasks: [Int: PageLoadEntry] = [:]
    private var prefetchMetadataTasks: [String: PrefetchMetadataEntry] = [:]
    private var prefetchImageTasks: [String: PrefetchImagesEntry] = [:]
    private var pendingInitialPageIndex: Int
    private var lastPreloadedIndex: Int?
    private var lastPreloadChapterId: String?

    public init(
        appState: AppState,
        context: JMReaderContext,
        readingMode: ReadingMode? = nil,
        apiClient: JMApiClient = .shared,
        imageLoader: JMImageLoader = .shared,
        domainManager: JMDomainManager = .shared,
        documentsURL: URL? = nil,
        preferences: JMReaderPreferences = .shared
    ) {
        self.appState = appState
        self.albumId = context.albumId
        self.albumTitle = context.albumTitle
        self.preferences = preferences
        self.chapters = context.chapters.sorted { lhs, rhs in
            if lhs.sort != rhs.sort {
                return lhs.sort < rhs.sort
            }
            return lhs.id < rhs.id
        }
        self.currentChapterId = context.chapterId
        self.currentChapterTitle = context.chapterTitle.isEmpty
            ? "第\(context.chapterSort)話"
            : context.chapterTitle
        self.currentChapterSort = context.chapterSort
        self.readingMode = readingMode ?? preferences.readingMode
        self.apiClient = apiClient
        self.imageLoader = imageLoader
        self.domainManager = domainManager
        self.documentsURL = documentsURL
        self.imageDomains = JMConstants.builtinImageDomains
        self.activeImageDomain = appState.currentImageDomain
        self.pendingInitialPageIndex = max(0, context.initialPageIndex)
    }

    public var totalPages: Int {
        isOfflineChapter ? localPageURLs.count : pageFilenames.count
    }

    public var scrambleSeedAid: Int {
        Self.chapterScrambleAid(photoId: currentChapterId)
    }

    public var currentChapterIndex: Int? {
        chapters.firstIndex { chapter in
            if chapter.id == currentChapterId {
                return true
            }
            if let lhs = Int(chapter.id), let rhs = Int(currentChapterId) {
                return lhs == rhs
            }
            return false
        }
    }

    public var previousChapter: JMChapterSummary? {
        guard let idx = currentChapterIndex, idx > 0 else { return nil }
        return chapters[idx - 1]
    }

    public var nextChapter: JMChapterSummary? {
        guard let idx = currentChapterIndex, idx + 1 < chapters.count else { return nil }
        return chapters[idx + 1]
    }

    public var hasPreviousChapter: Bool {
        previousChapter != nil
    }

    public var hasNextChapter: Bool {
        nextChapter != nil
    }

    public var nextChapterDisplayTitle: String? {
        guard let nextChapter else { return nil }
        let trimmed = nextChapter.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "第 \(nextChapter.sort) 话" : trimmed
    }

    public var failedPageIndices: [Int] {
        (0..<totalPages).filter { index in
            pageState(for: index).isFailed
        }
    }

    public var activeCDNShortHost: String {
        Self.shortHostName(for: activeImageDomain)
    }

    public nonisolated static func shortHostName(for domain: String) -> String {
        let normalized = JMIdentifier.normalizeDomain(domain)
        guard !normalized.isEmpty else { return "CDN" }
        if normalized.hasPrefix("cdn-") {
            return String(normalized.dropFirst("cdn-".count))
        }
        return normalized
    }

    public func pageState(for index: Int) -> PageLoadState {
        pageStates[index] ?? .idle
    }

    public func aspectRatio(for index: Int) -> CGFloat {
        pageAspectRatios[index] ?? Self.defaultAspectRatio
    }

    public func recordAspectRatio(for index: Int, image: UIImage) {
        guard image.size.width > 0, image.size.height > 0 else { return }
        let ratio = image.size.width / image.size.height
        if ratio.isFinite, ratio > 0 {
            if let existing = pageAspectRatios[index], abs(existing - ratio) < 0.0005 {
                return
            }
            pageAspectRatios[index] = ratio
            bumpLayoutRevision()
            bumpPageRenderRevision()
        }
    }

    public func updateMountedPageRange(_ range: ClosedRange<Int>?) {
        mountedPageRange = range
    }

    public func isChapterOffline(_ chapter: JMChapterSummary) -> Bool {
        switch appState.chapterStatus(albumId: albumId, chapterId: chapter.id) {
        case .completed:
            return true
        case .queued, .downloading, .paused, .partialFailure:
            return false
        case nil:
            return JMOfflineLocator.isChapterDownloaded(
                albumId: albumId,
                albumTitle: albumTitle,
                chapterSort: chapter.sort,
                photoId: chapter.id,
                documentsURL: documentsURL
            )
        }
    }

    public func chapterDownloadStatus(_ chapter: JMChapterSummary) -> JMDownloadStatus? {
        appState.chapterStatus(albumId: albumId, chapterId: chapter.id)
    }

    // MARK: - Chapter Lifecycle

    public func loadChapter() async {
        guard !Task.isCancelled else { return }
        let generation = prepareForChapterLoad()
        await performLoadChapter(generation: generation)
    }

    private func performLoadChapter(generation: Int) async {
        guard !Task.isCancelled, generation == chapterGeneration else { return }

        let targetPhotoId = currentChapterId
        await imageLoader.cancelPreloads(forPhotoId: targetPhotoId)
        guard !Task.isCancelled, generation == chapterGeneration else { return }

        await refreshImageDomains()
        guard !Task.isCancelled, generation == chapterGeneration else { return }

        hydrateFromOfflineMetadataIfAvailable(targetPhotoId: targetPhotoId)

        if canReadChapterOffline(chapterId: targetPhotoId) {
            let localFiles = JMOfflineLocator.localPageFileURLs(
                albumId: albumId,
                albumTitle: albumTitle,
                chapterSort: currentChapterSort,
                photoId: targetPhotoId,
                documentsURL: documentsURL
            )

            if !localFiles.isEmpty {
                isOfflineChapter = true
                localPageURLs = localFiles
                let targetIndex = applyPendingInitialPageIndexIfNeeded(totalCount: localFiles.count)
                isLoadingChapter = false
                bumpLayoutRevision()
                bumpPageRenderRevision()
                persistReadingProgress(pageIndex: targetIndex)
                return
            }
        }

        var prefetched = prefetchedNextChapter.removeValue(forKey: targetPhotoId)
        if prefetched == nil, let inflightMetadata = prefetchMetadataTasks[targetPhotoId] {
            let metadataTask = inflightMetadata.task
            let awaitedPayload = await withTaskCancellationHandler {
                await metadataTask.value
            } onCancel: {
                metadataTask.cancel()
            }
            guard !Task.isCancelled, generation == chapterGeneration else { return }
            prefetched = prefetchedNextChapter.removeValue(forKey: targetPhotoId) ?? awaitedPayload
        }

        if let prefetched {
            await applyLoadedChapterDetail(
                prefetched.detail,
                resolvedScrambleId: prefetched.scrambleId,
                targetPhotoId: targetPhotoId,
                generation: generation
            )
            return
        }

        do {
            let apiClient = self.apiClient
            async let chapterFetch = apiClient.fetchChapter(id: targetPhotoId)
            async let scrambleFetch = fetchScrambleIdWithFallback(photoId: targetPhotoId)

            let chapterDetail = try await chapterFetch
            let resolvedScrambleId = await scrambleFetch

            try Task.checkCancellation()
            guard generation == chapterGeneration else { return }

            await applyLoadedChapterDetail(
                chapterDetail,
                resolvedScrambleId: resolvedScrambleId,
                targetPhotoId: targetPhotoId,
                generation: generation
            )
        } catch is CancellationError {
            guard generation == chapterGeneration else { return }
            isLoadingChapter = false
        } catch {
            guard generation == chapterGeneration else { return }
            chapterErrorMessage = error.localizedDescription
            isLoadingChapter = false
        }
    }

    public func switchToChapter(_ chapter: JMChapterSummary) {
        if chapter.id == currentChapterId, chapterErrorMessage == nil {
            return
        }

        appState.flushPendingHistorySave()

        chapterLoadTask?.cancel()
        chapterLoadTask = nil

        // Keep any in-flight/completed prefetch for the target chapter; cancel stale others.
        for (chapterId, entry) in prefetchMetadataTasks where chapterId != chapter.id {
            entry.task.cancel()
            prefetchMetadataTasks.removeValue(forKey: chapterId)
        }
        for (chapterId, entry) in prefetchImageTasks where chapterId != chapter.id {
            entry.task.cancel()
            prefetchImageTasks.removeValue(forKey: chapterId)
        }
        for key in Array(prefetchedNextChapter.keys) where key != chapter.id {
            prefetchedNextChapter.removeValue(forKey: key)
        }

        let previousPhotoId = currentChapterId
        let loader = imageLoader
        Task {
            await loader.cancelPreloads(forPhotoId: previousPhotoId)
        }

        pendingInitialPageIndex = 0
        currentChapterId = chapter.id
        currentChapterSort = chapter.sort
        currentChapterTitle = chapter.name.isEmpty ? "第\(chapter.sort)話" : chapter.name

        let generation = prepareForChapterLoad()
        chapterLoadTask = Task { [weak self] in
            await self?.performLoadChapter(generation: generation)
        }
    }

    public func switchToPreviousChapter() {
        guard let previousChapter else { return }
        switchToChapter(previousChapter)
    }

    public func switchToNextChapter() {
        guard let nextChapter else { return }
        switchToChapter(nextChapter)
    }

    // MARK: - Cross-Chapter Prefetch

    /// Fetches `chapter`'s page list and scramble id, then kicks off decoupled warm-up for its first 3 images.
    public func prefetchChapter(_ chapter: JMChapterSummary) async {
        _ = await fetchPrefetchMetadataAndScheduleImages(for: chapter)
    }

    /// Awaits an in-flight prefetch task for `chapterId`, if one exists (useful for deterministic tests).
    public func waitForPrefetch(chapterId: String, includePreviewImages: Bool = true) async {
        if let metadataEntry = prefetchMetadataTasks[chapterId] {
            _ = await metadataEntry.task.value
        }
        if includePreviewImages, let imageEntry = prefetchImageTasks[chapterId] {
            await imageEntry.task.value
        }
    }

    /// Awaits an in-flight chapter transition task started by `switchToChapter(_:)`.
    public func waitForChapterLoad() async {
        if let task = chapterLoadTask {
            await task.value
        }
    }

    // MARK: - Page Loading & Preload

    public func loadPageIfNeeded(index: Int) async {
        guard index >= 0, index < totalPages else { return }

        switch pageState(for: index) {
        case .loaded, .failed:
            return
        case .loading:
            if let existing = pageLoadTasks[index] {
                await existing.task.value
            }
            return
        case .idle:
            break
        }

        let generation = chapterGeneration
        let token = UUID()
        pageStates[index] = .loading
        bumpPageRenderRevision()

        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.performPageLoad(index: index, generation: generation, token: token)
        }
        pageLoadTasks[index] = PageLoadEntry(token: token, task: task)
        await task.value
        if generation == chapterGeneration, pageLoadTasks[index]?.token == token {
            pageLoadTasks.removeValue(forKey: index)
        }
    }

    public func retryPage(index: Int) async {
        guard index >= 0, index < totalPages else { return }
        pageLoadTasks.removeValue(forKey: index)?.task.cancel()
        pageStates[index] = .idle
        bumpPageRenderRevision()
        await loadPageIfNeeded(index: index)
    }

    public func retryAllFailedPages() async {
        let count = totalPages
        guard count > 0 else { return }

        var indicesToLoad: [Int] = []
        for idx in 0..<count where pageState(for: idx).isFailed {
            pageLoadTasks.removeValue(forKey: idx)?.task.cancel()
            pageStates[idx] = .idle
            indicesToLoad.append(idx)
        }
        if !indicesToLoad.isEmpty {
            bumpPageRenderRevision()
        }

        if currentPageIndex >= 0,
           currentPageIndex < count,
           !indicesToLoad.contains(currentPageIndex) {
            if case .idle = pageState(for: currentPageIndex) {
                indicesToLoad.insert(currentPageIndex, at: 0)
            }
        }

        if !isOfflineChapter, !pageFilenames.isEmpty {
            let aid = scrambleSeedAid
            let photoId = currentChapterId
            let filenames = pageFilenames
            let currentScrambleId = scrambleId
            let currentIdx = min(max(0, currentPageIndex), filenames.count - 1)
            lastPreloadedIndex = currentIdx
            lastPreloadChapterId = photoId
            await imageLoader.schedulePreload(
                around: currentIdx,
                filenames: filenames,
                aid: aid,
                photoId: photoId,
                scrambleId: currentScrambleId,
                forwardCount: JMImageLoader.defaultForwardPreloadCount,
                backwardCount: JMImageLoader.defaultBackwardPreloadCount
            )
        }

        await withTaskGroup(of: Void.self) { group in
            for idx in indicesToLoad {
                group.addTask {
                    await self.loadPageIfNeeded(index: idx)
                }
            }
        }
    }

    public func onPageVisible(_ index: Int, protectedRange: ClosedRange<Int>? = nil) {
        guard index >= 0, index < totalPages else { return }
        if currentPageIndex != index {
            currentPageIndex = index
        }
        persistReadingProgress(pageIndex: index)

        if case .idle = pageState(for: index) {
            Task { [weak self] in
                await self?.loadPageIfNeeded(index: index)
            }
        }

        if !isOfflineChapter,
           !pageFilenames.isEmpty,
           (lastPreloadedIndex != index || lastPreloadChapterId != currentChapterId) {
            lastPreloadedIndex = index
            lastPreloadChapterId = currentChapterId
            let aid = scrambleSeedAid
            let photoId = currentChapterId
            let filenames = pageFilenames
            let currentScrambleId = scrambleId
            let loader = imageLoader
            Task {
                await loader.schedulePreload(
                    around: index,
                    filenames: filenames,
                    aid: aid,
                    photoId: photoId,
                    scrambleId: currentScrambleId,
                    forwardCount: JMImageLoader.defaultForwardPreloadCount,
                    backwardCount: JMImageLoader.defaultBackwardPreloadCount
                )
            }
        }

        if Self.shouldPrefetchNextChapter(
            at: index,
            totalPages: totalPages,
            hasNextChapter: hasNextChapter
        ), let next = nextChapter {
            scheduleNextChapterPrefetch(next)
        }

        trimDistantLoadedPagesIfNeeded(around: index, protectedRange: protectedRange)
    }

    // MARK: - CDN Switching & Latency Probing

    public func refreshImageDomains() async {
        imageDomains = await domainManager.imageDomains()
        let latest = await domainManager.currentImageDomain()
        activeImageDomain = latest
        appState.currentImageDomain = latest
        if !appState.imageDomainLatencies.isEmpty {
            latencies = appState.imageDomainLatencies
        }
    }

    public func selectImageDomain(_ domain: String) async {
        await appState.selectImageDomain(domain, domainManager: domainManager)
        await refreshImageDomains()
        await retryAllFailedPages()
    }

    public func cycleImageDomain() async {
        _ = await appState.cycleNextImageDomain(domainManager: domainManager)
        await refreshImageDomains()
        await retryAllFailedPages()
    }

    public func measureAndSelectFastestCDN() async {
        guard !isMeasuringCDN else { return }
        isMeasuringCDN = true
        defer { isMeasuringCDN = false }

        let results = await appState.measureAndSelectFastestImageDomain(domainManager: domainManager)
        var updated = latencies
        for item in results {
            updated[item.domain] = item
        }
        latencies = updated
        await refreshImageDomains()
        await retryAllFailedPages()
    }

    public func cancelAllTasks() {
        chapterGeneration += 1
        chapterLoadTask?.cancel()
        chapterLoadTask = nil
        eagerInitialPageTask?.cancel()
        eagerInitialPageTask = nil
        cancelInFlightPageTasks()
        for entry in prefetchMetadataTasks.values {
            entry.task.cancel()
        }
        prefetchMetadataTasks.removeAll()
        for entry in prefetchImageTasks.values {
            entry.task.cancel()
        }
        prefetchImageTasks.removeAll()
        mountedPageRange = nil
        lastPreloadedIndex = nil
        lastPreloadChapterId = nil
        let photoId = currentChapterId
        let loader = imageLoader
        Task {
            await loader.cancelPreloads(forPhotoId: photoId)
        }
    }

    // MARK: - Private Helpers

    @discardableResult
    private func prepareForChapterLoad() -> Int {
        chapterGeneration += 1
        let generation = chapterGeneration

        eagerInitialPageTask?.cancel()
        eagerInitialPageTask = nil
        cancelInFlightPageTasks()

        isLoadingChapter = true
        chapterErrorMessage = nil
        isOfflineChapter = false
        scrambleId = JMConstants.defaultScrambleId
        pageFilenames = []
        localPageURLs = []
        pageStates = [:]
        pageAspectRatios = [:]
        mountedPageRange = nil
        currentPageIndex = 0
        lastPreloadedIndex = nil
        lastPreloadChapterId = nil
        bumpLayoutRevision()
        bumpPageRenderRevision()
        return generation
    }

    private func canReadChapterOffline(chapterId: String) -> Bool {
        switch appState.chapterStatus(albumId: albumId, chapterId: chapterId) {
        case .completed, nil:
            return true
        case .queued, .downloading, .paused, .partialFailure:
            return false
        }
    }

    private func shouldSkipPrefetchAsOffline(_ chapter: JMChapterSummary) -> Bool {
        guard canReadChapterOffline(chapterId: chapter.id) else {
            return false
        }
        return JMOfflineLocator.isChapterDownloaded(
            albumId: albumId,
            albumTitle: albumTitle,
            chapterSort: chapter.sort,
            photoId: chapter.id,
            documentsURL: documentsURL
        )
    }

    private func bumpLayoutRevision() {
        layoutRevision &+= 1
    }

    private func bumpPageRenderRevision() {
        pageRenderRevision &+= 1
    }

    private func applyLoadedChapterDetail(
        _ chapterDetail: JMChapterDetail,
        resolvedScrambleId: Int,
        targetPhotoId: String,
        generation: Int
    ) async {
        guard !Task.isCancelled, generation == chapterGeneration else { return }

        let latestApiDomain = await domainManager.currentApiDomain()
        guard !Task.isCancelled, generation == chapterGeneration else { return }
        if !latestApiDomain.isEmpty, appState.currentApiDomain != latestApiDomain {
            appState.currentApiDomain = latestApiDomain
        }

        if chapters.isEmpty, !chapterDetail.series.isEmpty {
            chapters = chapterDetail.series.sorted { lhs, rhs in
                if lhs.sort != rhs.sort {
                    return lhs.sort < rhs.sort
                }
                return lhs.id < rhs.id
            }
        }
        if !chapterDetail.name.isEmpty,
           currentChapterTitle == "第\(currentChapterSort)話" || currentChapterTitle.isEmpty {
            currentChapterTitle = chapterDetail.name
        }

        scrambleId = resolvedScrambleId
        pageFilenames = chapterDetail.images
        let targetIndex = applyPendingInitialPageIndexIfNeeded(totalCount: chapterDetail.images.count)
        isLoadingChapter = false
        bumpLayoutRevision()
        bumpPageRenderRevision()
        persistReadingProgress(pageIndex: targetIndex)

        if !pageFilenames.isEmpty {
            let expectedGeneration = generation
            eagerInitialPageTask?.cancel()
            eagerInitialPageTask = Task { @MainActor [weak self] in
                defer {
                    if let self, self.chapterGeneration == expectedGeneration {
                        self.eagerInitialPageTask = nil
                    }
                }
                guard let self,
                      !Task.isCancelled,
                      self.chapterGeneration == expectedGeneration else {
                    return
                }
                await self.loadPageIfNeeded(index: targetIndex)
            }

            await Task.yield()
            guard !Task.isCancelled, generation == chapterGeneration else { return }

            let seedAid = Self.chapterScrambleAid(photoId: targetPhotoId)
            lastPreloadedIndex = targetIndex
            lastPreloadChapterId = targetPhotoId
            await imageLoader.schedulePreload(
                around: targetIndex,
                filenames: pageFilenames,
                aid: seedAid,
                photoId: targetPhotoId,
                scrambleId: resolvedScrambleId,
                forwardCount: JMImageLoader.defaultForwardPreloadCount,
                backwardCount: JMImageLoader.defaultBackwardPreloadCount
            )
        }
    }

    private func scheduleNextChapterPrefetch(_ chapter: JMChapterSummary) {
        let targetId = chapter.id
        guard !targetId.isEmpty,
              prefetchedNextChapter[targetId] == nil,
              prefetchMetadataTasks[targetId] == nil else {
            return
        }

        guard !shouldSkipPrefetchAsOffline(chapter) else {
            return
        }

        let taskId = UUID()
        let task = Task<PrefetchedChapterPayload?, Never> { [weak self] in
            guard let self else { return nil }
            defer {
                if self.prefetchMetadataTasks[targetId]?.id == taskId {
                    self.prefetchMetadataTasks.removeValue(forKey: targetId)
                }
            }
            return await self.fetchPrefetchMetadataAndScheduleImages(for: chapter)
        }
        prefetchMetadataTasks[targetId] = PrefetchMetadataEntry(id: taskId, task: task)
    }

    private func fetchPrefetchMetadataAndScheduleImages(
        for chapter: JMChapterSummary
    ) async -> PrefetchedChapterPayload? {
        let targetId = chapter.id
        guard !targetId.isEmpty else { return nil }
        if let existing = prefetchedNextChapter[targetId] {
            return existing
        }

        guard !shouldSkipPrefetchAsOffline(chapter) else {
            return nil
        }

        do {
            let apiClient = self.apiClient
            async let chapterFetch = apiClient.fetchChapter(id: targetId)
            async let scrambleFetch = fetchScrambleIdWithFallback(photoId: targetId)

            let detail = try await chapterFetch
            let resolvedScrambleId = await scrambleFetch

            try Task.checkCancellation()
            guard !detail.images.isEmpty else { return nil }

            let payload = PrefetchedChapterPayload(
                chapterId: targetId,
                detail: detail,
                scrambleId: resolvedScrambleId
            )
            prefetchedNextChapter[targetId] = payload
            schedulePrefetchPreviewImages(for: payload)
            return payload
        } catch {
            // Prefetch failures are silent; switching chapters falls back to a normal fetch.
            return nil
        }
    }

    private func schedulePrefetchPreviewImages(for payload: PrefetchedChapterPayload) {
        let targetId = payload.chapterId
        guard !targetId.isEmpty, prefetchImageTasks[targetId] == nil else { return }

        let previewFilenames = Array(payload.detail.images.prefix(Self.crossChapterPrefetchImageCount))
        guard !previewFilenames.isEmpty else { return }

        let seedAid = Self.chapterScrambleAid(photoId: targetId)
        let resolvedScrambleId = payload.scrambleId
        let loader = self.imageLoader
        let taskId = UUID()

        let task = Task<Void, Never> { [weak self] in
            defer {
                if let self, self.prefetchImageTasks[targetId]?.id == taskId {
                    self.prefetchImageTasks.removeValue(forKey: targetId)
                }
            }
            await withTaskGroup(of: Void.self) { group in
                for filename in previewFilenames {
                    group.addTask {
                        guard !Task.isCancelled else { return }
                        _ = try? await loader.loadPage(
                            aid: seedAid,
                            photoId: targetId,
                            filename: filename,
                            scrambleId: resolvedScrambleId
                        )
                    }
                }
            }
        }
        prefetchImageTasks[targetId] = PrefetchImagesEntry(id: taskId, task: task)
    }

    @discardableResult
    private func applyPendingInitialPageIndexIfNeeded(totalCount: Int) -> Int {
        guard totalCount > 0 else {
            pendingInitialPageIndex = 0
            currentPageIndex = 0
            return 0
        }
        let targetIndex = min(max(0, pendingInitialPageIndex), totalCount - 1)
        pendingInitialPageIndex = 0
        currentPageIndex = targetIndex
        return targetIndex
    }

    private func persistReadingProgress(pageIndex: Int) {
        guard totalPages > 0 else { return }
        let clamped = min(max(0, pageIndex), totalPages - 1)
        appState.recordReadingProgress(
            albumId: albumId,
            albumTitle: albumTitle,
            chapterId: currentChapterId,
            chapterTitle: currentChapterTitle,
            chapterSort: currentChapterSort,
            pageIndex: clamped,
            totalPages: totalPages,
            chapters: chapters
        )
    }

    private func hydrateFromOfflineMetadataIfAvailable(targetPhotoId: String) {
        guard let metadata = JMOfflineLocator.loadMetadata(
            albumId: albumId,
            albumTitle: albumTitle,
            documentsURL: documentsURL
        ) else {
            return
        }

        let metadataChapters = metadata.chapters
            .sorted { lhs, rhs in
                if lhs.chapterOrder != rhs.chapterOrder {
                    return lhs.chapterOrder < rhs.chapterOrder
                }
                return lhs.chapterId < rhs.chapterId
            }
            .map {
                JMChapterSummary(
                    id: $0.chapterId,
                    sort: $0.chapterOrder,
                    name: $0.chapterTitle
                )
            }

        if chapters.isEmpty {
            chapters = metadataChapters
        } else if !metadataChapters.isEmpty {
            var merged = chapters
            for candidate in metadataChapters {
                let exists = merged.contains { existing in
                    if existing.id == candidate.id {
                        return true
                    }
                    if let lhsInt = Int(existing.id), let rhsInt = Int(candidate.id) {
                        return lhsInt == rhsInt
                    }
                    return false
                }
                if !exists {
                    merged.append(candidate)
                }
            }
            chapters = merged.sorted { lhs, rhs in
                if lhs.sort != rhs.sort {
                    return lhs.sort < rhs.sort
                }
                return lhs.id < rhs.id
            }
        }

        if let matched = metadata.chapters.first(where: { entry in
            if entry.chapterId == targetPhotoId {
                return true
            }
            if let lhs = Int(entry.chapterId), let rhs = Int(targetPhotoId) {
                return lhs == rhs
            }
            return false
        }) {
            let trimmed = matched.chapterTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty,
               (currentChapterTitle.isEmpty
                || currentChapterTitle == "第\(currentChapterSort)話"
                || currentChapterTitle == "第 \(currentChapterSort) 话") {
                currentChapterTitle = trimmed
            }
        }
    }

    private func fetchScrambleIdWithFallback(photoId: String) async -> Int {
        do {
            return try await apiClient.fetchScrambleId(photoId: photoId)
        } catch {
            return JMConstants.defaultScrambleId
        }
    }

    private func isCurrentPageLoad(index: Int, generation: Int, token: UUID) -> Bool {
        generation == chapterGeneration && pageLoadTasks[index]?.token == token
    }

    private func performPageLoad(index: Int, generation: Int, token: UUID) async {
        defer {
            if isCurrentPageLoad(index: index, generation: generation, token: token) {
                pageLoadTasks.removeValue(forKey: index)
            }
        }

        guard !Task.isCancelled, isCurrentPageLoad(index: index, generation: generation, token: token) else {
            return
        }
        guard index >= 0, index < totalPages else { return }

        do {
            let image: UIImage
            var domainSequenceBefore: UInt64 = 0
            if isOfflineChapter {
                let fileURL = localPageURLs[index]
                image = try await Self.decodeLocalPage(at: fileURL)
            } else {
                domainSequenceBefore = imageLoader.imageDomainChangeSequence
                let filename = pageFilenames[index]
                let seedAid = Self.chapterScrambleAid(photoId: currentChapterId)
                image = try await imageLoader.loadPage(
                    aid: seedAid,
                    photoId: currentChapterId,
                    filename: filename,
                    scrambleId: scrambleId
                )
            }

            guard !Task.isCancelled, isCurrentPageLoad(index: index, generation: generation, token: token) else {
                return
            }
            recordAspectRatio(for: index, image: image)
            pageStates[index] = .loaded(image)
            bumpPageRenderRevision()
            if pageLoadTasks[index]?.token == token {
                pageLoadTasks.removeValue(forKey: index)
            }

            if !isOfflineChapter {
                let knownDomain = appState.currentImageDomain
                if !knownDomain.isEmpty, knownDomain != activeImageDomain {
                    activeImageDomain = knownDomain
                }

                let domainSequenceAfter = imageLoader.imageDomainChangeSequence
                if domainSequenceAfter != domainSequenceBefore || activeImageDomain.isEmpty {
                    let latestDomain = await domainManager.currentImageDomain()
                    guard !Task.isCancelled, generation == chapterGeneration else { return }
                    if latestDomain != activeImageDomain {
                        activeImageDomain = latestDomain
                        appState.currentImageDomain = latestDomain
                    }
                }
            }
        } catch is CancellationError {
            guard isCurrentPageLoad(index: index, generation: generation, token: token) else { return }
            pageStates[index] = .idle
            bumpPageRenderRevision()
        } catch let urlError as URLError where urlError.code == .cancelled {
            guard isCurrentPageLoad(index: index, generation: generation, token: token) else { return }
            pageStates[index] = .idle
            bumpPageRenderRevision()
        } catch {
            guard isCurrentPageLoad(index: index, generation: generation, token: token) else { return }
            pageStates[index] = .failed(error.localizedDescription)
            bumpPageRenderRevision()
        }
    }

    private nonisolated static func decodeLocalPage(at url: URL) async throws -> UIImage {
        try Task.checkCancellation()
        let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            try Task.checkCancellation()
            guard JMImageDescrambler.isValidImageMagic(data) else {
                throw JMImageError.invalidImageMagic
            }
            return try JMImageDescrambler.decodeImage(data)
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private func cancelInFlightPageTasks() {
        for entry in pageLoadTasks.values {
            entry.task.cancel()
        }
        pageLoadTasks.removeAll()
    }

    private func trimDistantLoadedPagesIfNeeded(
        around centerIndex: Int,
        protectedRange: ClosedRange<Int>? = nil
    ) {
        let loadedIndices = pageStates.compactMap { key, value -> Int? in
            if case .loaded = value {
                return key
            }
            return nil
        }
        guard loadedIndices.count > Self.maxRetainedLoadedPages else { return }

        let activeProtectedRange = protectedRange ?? mountedPageRange
        var trimmedAny = false
        for idx in loadedIndices where abs(idx - centerIndex) > Self.retainedLoadedPageRadius {
            if let activeProtectedRange, activeProtectedRange.contains(idx) {
                continue
            }
            pageStates[idx] = .idle
            trimmedAny = true
        }
        if trimmedAny {
            bumpPageRenderRevision()
        }
    }
}
