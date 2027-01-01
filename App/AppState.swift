import Foundation
import Observation
import SwiftData
import UIKit

// MARK: - Hashable Conformances for Navigation Models

extension JMCategoryRef: Hashable {
    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(title)
    }
}

extension JMAlbumSummary: Hashable {
    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(name)
        hasher.combine(author)
        hasher.combine(description)
        hasher.combine(image)
        hasher.combine(category)
        hasher.combine(categorySub)
        hasher.combine(tags)
    }
}

extension JMChapterSummary: Hashable {
    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(sort)
        hasher.combine(name)
    }
}

// MARK: - Navigation & Download Queue Models

public struct JMReaderContext: Hashable, Sendable, Codable {
    public var albumId: String
    public var albumTitle: String
    public var chapterId: String
    public var chapterTitle: String
    public var chapterSort: Int
    public var chapters: [JMChapterSummary]
    public var initialPageIndex: Int

    public init(
        albumId: String,
        albumTitle: String,
        chapterId: String,
        chapterTitle: String,
        chapterSort: Int = 1,
        chapters: [JMChapterSummary] = [],
        initialPageIndex: Int = 0
    ) {
        self.albumId = albumId
        self.albumTitle = albumTitle
        self.chapterId = chapterId
        self.chapterTitle = chapterTitle
        self.chapterSort = chapterSort
        self.chapters = chapters
        self.initialPageIndex = max(0, initialPageIndex)
    }

    private enum CodingKeys: String, CodingKey {
        case albumId
        case albumTitle
        case chapterId
        case chapterTitle
        case chapterSort
        case chapters
        case initialPageIndex
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.albumId = try container.decode(String.self, forKey: .albumId)
        self.albumTitle = try container.decode(String.self, forKey: .albumTitle)
        self.chapterId = try container.decode(String.self, forKey: .chapterId)
        self.chapterTitle = try container.decode(String.self, forKey: .chapterTitle)
        self.chapterSort = try container.decodeIfPresent(Int.self, forKey: .chapterSort) ?? 1
        self.chapters = try container.decodeIfPresent([JMChapterSummary].self, forKey: .chapters) ?? []
        self.initialPageIndex = max(0, try container.decodeIfPresent(Int.self, forKey: .initialPageIndex) ?? 0)
    }
}

public enum JMRootTab: String, CaseIterable, Hashable, Sendable, Identifiable {
    case home
    case account
    case settings

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .home:
            return "首页"
        case .account:
            return "我的"
        case .settings:
            return "设置"
        }
    }

    public var symbolName: String {
        switch self {
        case .home:
            return "books.vertical"
        case .account:
            return "person.crop.circle"
        case .settings:
            return "gearshape"
        }
    }
}

public enum JMRoute: Hashable, Sendable {
    case album(id: String, summary: JMAlbumSummary? = nil)
    case reader(JMReaderContext)
    case discovery(JMDiscoveryMode)
    case bookshelf
    case settings
    case favorites
    case history
    case dailyCheckIn
}

public struct JMHomeSearchRequest: Equatable, Sendable {
    public let id: UUID
    public let query: String
    public let sort: JMSortOrder
    public let allowDirectRedirect: Bool

    public init(
        id: UUID = UUID(),
        query: String,
        sort: JMSortOrder = .latest,
        allowDirectRedirect: Bool = false
    ) {
        self.id = id
        self.query = query
        self.sort = sort
        self.allowDirectRedirect = allowDirectRedirect
    }
}

public struct JMQueuedChapterDownload: Identifiable, Hashable, Sendable, Codable {
    public var id: String { "\(albumId):\(chapterId)" }
    public let albumId: String
    public let albumTitle: String
    public let chapterId: String
    public let chapterTitle: String
    public let chapterSort: Int
    public let enqueuedAt: Date

    public init(
        albumId: String,
        albumTitle: String,
        chapterId: String,
        chapterTitle: String,
        chapterSort: Int,
        enqueuedAt: Date = Date()
    ) {
        self.albumId = albumId
        self.albumTitle = albumTitle
        self.chapterId = chapterId
        self.chapterTitle = chapterTitle
        self.chapterSort = chapterSort
        self.enqueuedAt = enqueuedAt
    }
}

// MARK: - Global App State

@MainActor
@Observable
public final class AppState {
    public static let appearanceModeDefaultsKey = "jmreader.appearance.mode"
    public static let lastDailyCheckInDatesDefaultsKey = "jmreader.account.last_daily_checkin_dates"
    public static let clipboardDetectionEnabledDefaultsKey = "jmreader.clipboard.detection_enabled"
    public static let clipboardAutoSearchEnabledDefaultsKey = "jmreader.clipboard.auto_search_enabled"
    public static let autoDailyCheckInEnabledDefaultsKey = "jmreader.account.auto_daily_checkin_enabled"
    public static let autoCheckInFailureRetryCooldown: TimeInterval = 60

    public var currentApiDomain: String
    public var currentImageDomain: String
    public var appVersion: String
    public var isAppLocked: Bool

    public var appearanceMode: JMAppearanceMode {
        didSet {
            userDefaults.set(appearanceMode.rawValue, forKey: Self.appearanceModeDefaultsKey)
            applyAppearanceToWindows()
        }
    }

    public var isClipboardDetectionEnabled: Bool {
        didSet {
            userDefaults.set(isClipboardDetectionEnabled, forKey: Self.clipboardDetectionEnabledDefaultsKey)
            if !isClipboardDetectionEnabled {
                clipboardInspectionGeneration &+= 1
                clipboardInspectionTask?.cancel()
                clipboardInspectionTask = nil
                pendingInspectionChangeCount = nil
                detectedClipboardAlbumId = nil
            } else if !oldValue {
                lastPasteboardChangeCount = nil
                pendingInspectionChangeCount = nil
            }
        }
    }

    public var isClipboardAutoSearchEnabled: Bool {
        didSet {
            userDefaults.set(isClipboardAutoSearchEnabled, forKey: Self.clipboardAutoSearchEnabledDefaultsKey)
        }
    }

    public var isAutoDailyCheckInEnabled: Bool {
        didSet {
            userDefaults.set(isAutoDailyCheckInEnabled, forKey: Self.autoDailyCheckInEnabledDefaultsKey)
        }
    }

    public var isAutoUpdateCheckEnabled: Bool {
        didSet {
            userDefaults.set(isAutoUpdateCheckEnabled, forKey: JMAppUpdateChecker.autoCheckEnabledDefaultsKey)
        }
    }

    public private(set) var currentUser: JMUserProfile? = nil
    public var isLoggedIn: Bool { currentUser != nil }
    public private(set) var isAuthenticatingAccount: Bool = false
    public var isLoginSheetPresented: Bool = false
    public private(set) var historyRevision: Int = 0

    public private(set) var dailyCheckInInfo: JMDailyCheckInInfo? = nil
    public private(set) var isLoadingDailyCheckIn: Bool = false
    public private(set) var isPerformingDailyCheckIn: Bool = false
    public private(set) var lastDailyCheckInMessage: String? = nil
    public private(set) var dailyCheckInRevision: Int = 0
    public var autoCheckInToastMessage: String? = nil

    public var selectedRootTab: JMRootTab = .home
    public var navigationPath: [JMRoute] = []
    public var isHomeShowingSearchResults: Bool = false
    public private(set) var pendingHomeSearchRequest: JMHomeSearchRequest? = nil
    public var detectedClipboardAlbumId: String? = nil
    public var queuedDownloads: [JMQueuedChapterDownload] = []
    public var chapterStatuses: [String: JMDownloadStatus] = [:]
    public var downloadSnapshots: [String: JMChapterDownloadSnapshot] = [:]
    public var activeDownloadCount: Int = 0
    public var offlineStorageBytes: Int64 = 0
    public var downloadConcurrency: Int = DownloadManager.defaultMaxConcurrentImages
    public private(set) var downloadManager: DownloadManager? = nil

    public var imageDomainLatencies: [String: JMDomainLatency] = [:]
    public var apiDomainLatencies: [String: JMDomainLatency] = [:]
    public var isMeasuringDomains: Bool = false

    public var availableUpdate: JMAppRelease? = nil {
        didSet {
            guard oldValue?.id != availableUpdate?.id else { return }
            let nextReleaseId = availableUpdate?.id
            if let activeDownloadId = downloadingIPAReleaseId, activeDownloadId != nextReleaseId {
                cancelIPADownload()
            }
            if let cachedReleaseId = downloadedIPAReleaseId, cachedReleaseId != nextReleaseId {
                invalidateDownloadedIPA()
            }
        }
    }
    public var latestCheckedRelease: JMAppRelease? = nil
    public private(set) var isCheckingForUpdate: Bool = false
    public private(set) var updateStatusMessage: String? = nil
    public private(set) var isDownloadingIPA: Bool = false
    public private(set) var ipaDownloadProgress: Double? = nil
    public private(set) var downloadedIPAFileURL: URL? = nil
    public private(set) var downloadedIPAReleaseId: String? = nil
    public private(set) var ipaDownloadCompletionCount: UInt64 = 0
    public var updateErrorMessage: String? = nil
    public var isUpdateSheetPresented: Bool = false

    private let userDefaults: UserDefaults
    private var modelContext: ModelContext?
    private var reauthDepth: Int = 0
    private var lastPasteboardChangeCount: Int?
    private var pendingInspectionChangeCount: Int?
    private var lastSelfCopiedAlbumId: String?
    private var lastSelfCopiedChangeCount: Int?
    private var clipboardInspectionTask: Task<Void, Never>? = nil
    private var clipboardInspectionGeneration: UInt64 = 0
    private var lastAutoCheckInAttemptDateKeyByUid: [String: String] = [:]
    private var lastAutoCheckInFailureAtByUid: [String: Date] = [:]
    private var autoCheckInToastTask: Task<Void, Never>? = nil
    private var sessionRestoreTask: Task<Void, Never>? = nil
    private var sessionRestoreTaskId: UUID? = nil
    private var networkSyncTask: Task<Void, Never>? = nil
    private var networkSyncTaskId: UUID? = nil
    private var networkWarmUpTask: Task<Void, Never>? = nil
    private var networkWarmUpTaskId: UUID? = nil
    private var connectionWarmUpTask: Task<Void, Never>? = nil
    private var connectionWarmUpTaskId: UUID? = nil
    private var updateCheckTask: Task<Void, Never>? = nil
    private var updateCheckTaskId: UUID? = nil
    private var updateCheckTaskIsManual: Bool = false
    private var ipaDownloadTask: Task<URL?, Never>? = nil
    private var ipaDownloadTaskId: UUID? = nil
    private var downloadingIPAReleaseId: String? = nil
    private var userApiSelectionVersion: UInt64 = 0
    private var userImageSelectionVersion: UInt64 = 0
    private var domainMeasurementDepth: Int = 0
    private var inFlightReloginTask: Task<JMUserProfile, Error>? = nil
    private var inFlightReloginTaskId: UUID? = nil
    private var reloginGeneration: UInt64 = 0
    private var authSessionEpoch: UInt64 = 0
    private var historyCacheByAlbumId: [String: ReadingHistoryEntry] = [:]
    private var lastChaptersSignatureByAlbumId: [String: String] = [:]
    private var pendingHistorySaveTask: Task<Void, Never>? = nil

    public init(
        currentApiDomain: String = JMConstants.builtinApiDomains.first ?? "",
        currentImageDomain: String = JMConstants.builtinImageDomains.first ?? "",
        appVersion: String = JMConstants.appVersion,
        isAppLocked: Bool = false,
        userDefaults: UserDefaults = .standard
    ) {
        self.currentApiDomain = currentApiDomain
        self.currentImageDomain = currentImageDomain
        self.appVersion = appVersion
        self.isAppLocked = isAppLocked
        self.userDefaults = userDefaults
        let rawMode = userDefaults.string(forKey: Self.appearanceModeDefaultsKey)
        self.appearanceMode = rawMode.flatMap(JMAppearanceMode.init(rawValue:)) ?? .system
        self.isClipboardDetectionEnabled = (userDefaults.object(forKey: Self.clipboardDetectionEnabledDefaultsKey) as? Bool) ?? true
        self.isClipboardAutoSearchEnabled = (userDefaults.object(forKey: Self.clipboardAutoSearchEnabledDefaultsKey) as? Bool) ?? true
        self.isAutoDailyCheckInEnabled = (userDefaults.object(forKey: Self.autoDailyCheckInEnabledDefaultsKey) as? Bool) ?? true
        self.isAutoUpdateCheckEnabled = (userDefaults.object(forKey: JMAppUpdateChecker.autoCheckEnabledDefaultsKey) as? Bool) ?? true
    }

    // MARK: - Appearance Management

    public func applyAppearanceToWindows(forceDarkReader: Bool = false) {
        let style: UIUserInterfaceStyle = forceDarkReader ? .dark : appearanceMode.userInterfaceStyle
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows where window.overrideUserInterfaceStyle != style {
                window.overrideUserInterfaceStyle = style
            }
        }
    }

    // MARK: - Navigation

    public var isReaderOnTop: Bool {
        if case .reader = navigationPath.last {
            return true
        }
        return false
    }

    public var shouldShowRootTabBar: Bool {
        navigationPath.isEmpty && !(selectedRootTab == .home && isHomeShowingSearchResults)
    }

    public func navigate(to route: JMRoute) {
        navigationPath.append(route)
    }

    public func popToRoot() {
        navigationPath.removeAll()
    }

    public func openHomeSearch(
        query: String,
        sort: JMSortOrder = .latest,
        allowDirectRedirect: Bool = false
    ) {
        let normalized = SearchViewModel.normalizeQuery(query)
        guard !normalized.isEmpty else { return }
        pendingHomeSearchRequest = JMHomeSearchRequest(
            query: normalized,
            sort: sort,
            allowDirectRedirect: allowDirectRedirect
        )
        if !allowDirectRedirect {
            isHomeShowingSearchResults = true
        }
        selectedRootTab = .home
        popToRoot()
    }

    @discardableResult
    public func consumePendingHomeSearchRequest() -> JMHomeSearchRequest? {
        let request = pendingHomeSearchRequest
        pendingHomeSearchRequest = nil
        return request
    }

    // MARK: - Clipboard Inspection

    public func registerSelfCopiedPasteboard(changeCount: Int? = nil) {
        let resolvedChangeCount = changeCount ?? UIPasteboard.general.changeCount
        lastSelfCopiedAlbumId = nil
        lastSelfCopiedChangeCount = resolvedChangeCount
        lastPasteboardChangeCount = resolvedChangeCount

        clipboardInspectionGeneration &+= 1
        clipboardInspectionTask?.cancel()
        clipboardInspectionTask = nil
        pendingInspectionChangeCount = nil
        detectedClipboardAlbumId = nil
    }

    public func registerSelfCopiedAlbumId(_ albumId: String, pasteboardChangeCount: Int? = nil) {
        let normalized = normalizedIdentifier(albumId)
        guard !normalized.isEmpty else { return }

        let resolvedChangeCount = pasteboardChangeCount ?? UIPasteboard.general.changeCount
        lastSelfCopiedAlbumId = normalized
        lastSelfCopiedChangeCount = resolvedChangeCount
        lastPasteboardChangeCount = resolvedChangeCount

        clipboardInspectionGeneration &+= 1
        clipboardInspectionTask?.cancel()
        clipboardInspectionTask = nil
        pendingInspectionChangeCount = nil
        if detectedClipboardAlbumId == normalized {
            detectedClipboardAlbumId = nil
        }
    }

    public func inspectClipboardIfChanged() {
        guard !isAppLocked else { return }
        guard UIApplication.shared.applicationState == .active else { return }
        guard isClipboardDetectionEnabled else {
            clipboardInspectionGeneration &+= 1
            clipboardInspectionTask?.cancel()
            clipboardInspectionTask = nil
            pendingInspectionChangeCount = nil
            detectedClipboardAlbumId = nil
            return
        }

        let pasteboard = UIPasteboard.general
        let changeCount = pasteboard.changeCount
        guard changeCount != lastPasteboardChangeCount,
              changeCount != pendingInspectionChangeCount else {
            return
        }
        if let selfCopyCount = lastSelfCopiedChangeCount {
            if changeCount == selfCopyCount {
                clipboardInspectionGeneration &+= 1
                clipboardInspectionTask?.cancel()
                clipboardInspectionTask = nil
                pendingInspectionChangeCount = nil
                lastPasteboardChangeCount = changeCount
                detectedClipboardAlbumId = nil
                return
            }
            lastSelfCopiedAlbumId = nil
            lastSelfCopiedChangeCount = nil
        }

        guard pasteboard.hasStrings else {
            clipboardInspectionGeneration &+= 1
            clipboardInspectionTask?.cancel()
            clipboardInspectionTask = nil
            pendingInspectionChangeCount = nil
            lastPasteboardChangeCount = changeCount
            detectedClipboardAlbumId = nil
            return
        }

        clipboardInspectionGeneration &+= 1
        let generation = clipboardInspectionGeneration
        pendingInspectionChangeCount = changeCount
        clipboardInspectionTask?.cancel()
        clipboardInspectionTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.clipboardInspectionGeneration == generation {
                    self.clipboardInspectionTask = nil
                    if self.pendingInspectionChangeCount == changeCount {
                        self.pendingInspectionChangeCount = nil
                    }
                }
            }

            let hasCandidatePattern = await Self.clipboardMatchesCandidatePattern()
            guard let self,
                  !Task.isCancelled,
                  self.clipboardInspectionGeneration == generation,
                  !self.isAppLocked,
                  self.isClipboardDetectionEnabled,
                  UIApplication.shared.applicationState == .active,
                  UIPasteboard.general.changeCount == changeCount else {
                return
            }

            guard hasCandidatePattern else {
                self.lastPasteboardChangeCount = changeCount
                self.detectedClipboardAlbumId = nil
                return
            }

            if let selfCopyCount = self.lastSelfCopiedChangeCount {
                if changeCount == selfCopyCount {
                    self.lastPasteboardChangeCount = changeCount
                    self.detectedClipboardAlbumId = nil
                    return
                }
                self.lastSelfCopiedAlbumId = nil
                self.lastSelfCopiedChangeCount = nil
            }

            let rawText = UIPasteboard.general.string
            self.evaluateClipboardText(rawText, pasteboardChangeCount: changeCount)
        }
    }

    public func evaluateClipboardText(_ raw: String?, pasteboardChangeCount: Int? = nil) {
        guard isClipboardDetectionEnabled else {
            detectedClipboardAlbumId = nil
            return
        }

        if let pasteboardChangeCount {
            if let selfCopyCount = lastSelfCopiedChangeCount {
                if pasteboardChangeCount == selfCopyCount {
                    lastPasteboardChangeCount = pasteboardChangeCount
                    detectedClipboardAlbumId = nil
                    return
                }
                lastSelfCopiedAlbumId = nil
                lastSelfCopiedChangeCount = nil
            }
            if pasteboardChangeCount == lastPasteboardChangeCount {
                return
            }
            lastPasteboardChangeCount = pasteboardChangeCount
        }

        guard let match = JMClipboardParser.extractMatch(from: raw) else {
            detectedClipboardAlbumId = nil
            return
        }
        let albumId = match.albumId

        if albumId == lastSelfCopiedAlbumId {
            detectedClipboardAlbumId = nil
            return
        }
        lastSelfCopiedAlbumId = nil
        lastSelfCopiedChangeCount = nil

        if isClipboardAutoSearchEnabled && !isReaderOnTop {
            detectedClipboardAlbumId = nil
            openHomeSearch(query: albumId, sort: .latest, allowDirectRedirect: false)
        } else {
            detectedClipboardAlbumId = albumId
        }
    }

    public func dismissClipboardBanner() {
        detectedClipboardAlbumId = nil
    }

    private nonisolated static func clipboardMatchesCandidatePattern() async -> Bool {
        let disqualifyingPatterns: Set<PartialKeyPath<UIPasteboard.DetectedValues>> = [
            \.emailAddresses,
            \.flightNumbers,
            \.shipmentTrackingNumbers
        ]
        do {
            let matched = try await UIPasteboard.general.detectedPatterns(for: disqualifyingPatterns)
            return matched.isDisjoint(with: disqualifyingPatterns)
        } catch {
            return false
        }
    }

    public func searchDetectedClipboardAlbum() {
        guard let albumId = detectedClipboardAlbumId else { return }
        detectedClipboardAlbumId = nil
        openHomeSearch(query: albumId, sort: .latest, allowDirectRedirect: false)
    }

    public func openDetectedClipboardAlbum() {
        guard let albumId = detectedClipboardAlbumId else { return }
        detectedClipboardAlbumId = nil
        if case let .album(currentId, _) = navigationPath.last, currentId == albumId {
            return
        }
        navigate(to: .album(id: albumId, summary: nil))
    }

    // MARK: - Download Queue & Persistent DownloadManager

    public func attachDownloadManager(_ manager: DownloadManager) {
        self.downloadManager = manager
    }

    public func refreshDownloadState() async {
        guard let manager = downloadManager else { return }
        let snapshots = await manager.snapshots()
        var nextStatuses: [String: JMDownloadStatus] = [:]
        var nextSnapshots: [String: JMChapterDownloadSnapshot] = [:]
        var activeCount = 0
        var totalBytes: Int64 = 0

        nextStatuses.reserveCapacity(snapshots.count)
        nextSnapshots.reserveCapacity(snapshots.count)

        for snapshot in snapshots {
            nextStatuses[snapshot.chapterKey] = snapshot.status
            nextSnapshots[snapshot.chapterKey] = snapshot
            if snapshot.status.isActiveOrPending {
                activeCount += 1
            }
            totalBytes += max(0, snapshot.byteSize)
        }

        chapterStatuses = nextStatuses
        downloadSnapshots = nextSnapshots
        activeDownloadCount = activeCount
        offlineStorageBytes = totalBytes
    }

    public func updateDownloadConcurrency(_ count: Int) async {
        let clamped = min(max(count, DownloadManager.minConcurrentImages), DownloadManager.maxConcurrentImagesLimit)
        downloadConcurrency = clamped
        UserDefaults.standard.set(clamped, forKey: DownloadManager.concurrencyDefaultsKey)
        if let manager = downloadManager {
            await manager.setMaxConcurrentImages(clamped)
        }
    }

    public func chapterStatus(albumId: String, chapterId: String) -> JMDownloadStatus? {
        let key = normalizedChapterKey(albumId: albumId, chapterId: chapterId)
        return chapterStatuses[key]
    }

    public func chapterSnapshot(albumId: String, chapterId: String) -> JMChapterDownloadSnapshot? {
        let key = normalizedChapterKey(albumId: albumId, chapterId: chapterId)
        return downloadSnapshots[key]
    }

    @discardableResult
    public func enqueueDownloads(album: JMAlbumDetail, chapters: [JMChapterSummary]) -> Int {
        guard let manager = downloadManager else {
            var existingKeys = Set(queuedDownloads.map { "\($0.albumId):\($0.chapterId)" })
            var addedCount = 0

            for chapter in chapters {
                let key = "\(album.id):\(chapter.id)"
                guard existingKeys.insert(key).inserted else { continue }
                queuedDownloads.append(
                    JMQueuedChapterDownload(
                        albumId: album.id,
                        albumTitle: album.name,
                        chapterId: chapter.id,
                        chapterTitle: chapter.name,
                        chapterSort: chapter.sort
                    )
                )
                addedCount += 1
            }

            return addedCount
        }

        let cleanAlbumId = normalizedIdentifier(album.id)
        var seenKeys = Set<String>()
        var chaptersToEnqueue: [JMChapterSummary] = []

        for chapter in chapters {
            let cleanChapterId = normalizedIdentifier(chapter.id)
            let key = DownloadedChapter.makeChapterKey(albumId: cleanAlbumId, chapterId: cleanChapterId)
            guard seenKeys.insert(key).inserted else { continue }

            if let currentStatus = chapterStatuses[key],
               currentStatus.isActiveOrPending || currentStatus == .completed {
                continue
            }

            chapterStatuses[key] = .queued
            chaptersToEnqueue.append(chapter)

            if !queuedDownloads.contains(where: { $0.albumId == cleanAlbumId && $0.chapterId == cleanChapterId }) {
                queuedDownloads.append(
                    JMQueuedChapterDownload(
                        albumId: cleanAlbumId,
                        albumTitle: album.name,
                        chapterId: cleanChapterId,
                        chapterTitle: chapter.name,
                        chapterSort: chapter.sort
                    )
                )
            }
        }

        activeDownloadCount = chapterStatuses.values.filter(\.isActiveOrPending).count

        if !chaptersToEnqueue.isEmpty {
            Task { [weak self] in
                _ = try? await manager.enqueue(album: album, chapters: chaptersToEnqueue)
                await self?.refreshDownloadState()
            }
        }

        return chaptersToEnqueue.count
    }

    public func isChapterQueued(albumId: String, chapterId: String) -> Bool {
        if downloadManager != nil {
            return chapterStatus(albumId: albumId, chapterId: chapterId)?.isActiveOrPending == true
        }
        return queuedDownloads.contains { $0.albumId == albumId && $0.chapterId == chapterId }
    }

    private func normalizedIdentifier(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let parsed = try? JMIdentifier.parse(trimmed), !parsed.isEmpty {
            return parsed
        }
        return trimmed
    }

    private func normalizedChapterKey(albumId: String, chapterId: String) -> String {
        DownloadedChapter.makeChapterKey(
            albumId: normalizedIdentifier(albumId),
            chapterId: normalizedIdentifier(chapterId)
        )
    }

    // MARK: - Domain Management & Sync

    public func syncNetworkState(
        domainManager: JMDomainManager = .shared,
        apiClient: JMApiClient = .shared
    ) async {
        if let existingTask = networkSyncTask {
            await existingTask.value
            return
        }

        let taskId = UUID()
        let task = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.networkSyncTaskId == taskId {
                    self.networkSyncTask = nil
                    self.networkSyncTaskId = nil
                }
            }

            self.currentApiDomain = await domainManager.currentApiDomain()
            self.currentImageDomain = await domainManager.currentImageDomain()
            self.appVersion = await apiClient.currentAppVersion()

            _ = await domainManager.refreshApiDomains(force: false)
            self.currentApiDomain = await domainManager.currentApiDomain()

            let setting = try? await apiClient.fetchSetting(bypassCache: true)
            self.currentApiDomain = await domainManager.currentApiDomain()
            self.currentImageDomain = await domainManager.currentImageDomain()
            self.appVersion = await apiClient.currentAppVersion()

            if let setting {
                self.launchPostSettingWarmUp(
                    setting: setting,
                    domainManager: domainManager,
                    apiClient: apiClient
                )
            }
        }

        networkSyncTask = task
        networkSyncTaskId = taskId
        await task.value
    }

    private func launchPostSettingWarmUp(
        setting: JMSetting,
        domainManager: JMDomainManager,
        apiClient: JMApiClient
    ) {
        networkWarmUpTask?.cancel()
        let warmUpId = UUID()
        networkWarmUpTaskId = warmUpId
        networkWarmUpTask = Task<Void, Never> { @MainActor [weak self] in
            defer {
                if let self, self.networkWarmUpTaskId == warmUpId {
                    self.networkWarmUpTask = nil
                    self.networkWarmUpTaskId = nil
                }
            }

            async let discoveredHosts: [String] = apiClient.discoverImageShuntHosts(from: setting)
            async let warmUp: Void = domainManager.warmUpActiveConnections()
            _ = await (discoveredHosts, warmUp)

            guard !Task.isCancelled, let self else { return }
            self.currentApiDomain = await domainManager.currentApiDomain()
            self.currentImageDomain = await domainManager.currentImageDomain()
        }
    }

    @discardableResult
    public func addCustomApiDomain(
        _ rawDomain: String,
        domainManager: JMDomainManager = .shared
    ) async -> String? {
        let added = await domainManager.addCustomApiDomain(rawDomain)
        currentApiDomain = await domainManager.currentApiDomain()
        return added
    }

    public func removeCustomApiDomain(
        _ domain: String,
        domainManager: JMDomainManager = .shared
    ) async {
        let normalized = JMIdentifier.normalizeDomain(domain)
        await domainManager.removeCustomApiDomain(domain)
        let remaining = Set(await domainManager.apiDomains())
        if !normalized.isEmpty, !remaining.contains(normalized) {
            apiDomainLatencies.removeValue(forKey: normalized)
        }
        if domain != normalized, !remaining.contains(domain) {
            apiDomainLatencies.removeValue(forKey: domain)
        }
        currentApiDomain = await domainManager.currentApiDomain()
    }

    @discardableResult
    public func addCustomImageDomain(
        _ rawDomain: String,
        domainManager: JMDomainManager = .shared
    ) async -> String? {
        let added = await domainManager.addCustomImageDomain(rawDomain)
        currentImageDomain = await domainManager.currentImageDomain()
        return added
    }

    public func removeCustomImageDomain(
        _ domain: String,
        domainManager: JMDomainManager = .shared
    ) async {
        let normalized = JMIdentifier.normalizeDomain(domain)
        await domainManager.removeCustomImageDomain(domain)
        let remaining = Set(await domainManager.imageDomains())
        if !normalized.isEmpty, !remaining.contains(normalized) {
            imageDomainLatencies.removeValue(forKey: normalized)
        }
        if domain != normalized, !remaining.contains(domain) {
            imageDomainLatencies.removeValue(forKey: domain)
        }
        currentImageDomain = await domainManager.currentImageDomain()
    }

    public func selectImageDomain(
        _ domain: String,
        domainManager: JMDomainManager = .shared
    ) async {
        userImageSelectionVersion &+= 1
        await domainManager.selectImageDomain(domain)
        currentImageDomain = await domainManager.currentImageDomain()
        scheduleConnectionWarmUp(domainManager: domainManager)
    }

    @discardableResult
    public func cycleNextImageDomain(
        domainManager: JMDomainManager = .shared
    ) async -> String {
        let domains = await domainManager.imageDomains()
        let active = await domainManager.currentImageDomain()
        guard !domains.isEmpty else {
            currentImageDomain = active
            return active
        }

        let nextDomain: String
        if let index = domains.firstIndex(of: active) {
            nextDomain = domains[(index + 1) % domains.count]
        } else {
            nextDomain = domains[0]
        }

        userImageSelectionVersion &+= 1
        await domainManager.selectImageDomain(nextDomain)
        let resolved = await domainManager.currentImageDomain()
        currentImageDomain = resolved
        scheduleConnectionWarmUp(domainManager: domainManager)
        return resolved
    }

    @discardableResult
    public func measureAndSelectFastestImageDomain(
        domainManager: JMDomainManager = .shared
    ) async -> [JMDomainLatency] {
        beginDomainMeasurement()
        defer { endDomainMeasurement() }

        let results = await domainManager.measureImageDomains()
        guard !Task.isCancelled else { return results }
        var mapped: [String: JMDomainLatency] = [:]
        for entry in results {
            mapped[entry.domain] = entry
        }
        imageDomainLatencies = mapped
        currentImageDomain = await domainManager.currentImageDomain()
        return results
    }

    public func selectApiDomain(
        _ domain: String,
        domainManager: JMDomainManager = .shared
    ) async {
        userApiSelectionVersion &+= 1
        await domainManager.selectApiDomain(domain)
        currentApiDomain = await domainManager.currentApiDomain()
        scheduleConnectionWarmUp(domainManager: domainManager)
    }

    @discardableResult
    public func cycleNextApiDomain(
        domainManager: JMDomainManager = .shared
    ) async -> String {
        let domains = await domainManager.apiDomains()
        let active = await domainManager.currentApiDomain()
        guard !domains.isEmpty else {
            currentApiDomain = active
            return active
        }

        let nextDomain: String
        if let index = domains.firstIndex(of: active) {
            nextDomain = domains[(index + 1) % domains.count]
        } else {
            nextDomain = domains[0]
        }

        userApiSelectionVersion &+= 1
        await domainManager.selectApiDomain(nextDomain)
        let resolved = await domainManager.currentApiDomain()
        currentApiDomain = resolved
        scheduleConnectionWarmUp(domainManager: domainManager)
        return resolved
    }

    @discardableResult
    public func measureAndSelectFastestApiDomain(
        domainManager: JMDomainManager = .shared
    ) async -> [JMDomainLatency] {
        beginDomainMeasurement()
        defer { endDomainMeasurement() }

        let results = await domainManager.measureApiDomains()
        guard !Task.isCancelled else { return results }
        var mapped: [String: JMDomainLatency] = [:]
        for entry in results {
            mapped[entry.domain] = entry
        }
        apiDomainLatencies = mapped
        currentApiDomain = await domainManager.currentApiDomain()
        return results
    }

    @discardableResult
    public func measureAllDomainsConcurrently(
        domainManager: JMDomainManager = .shared,
        apiClient: JMApiClient = .shared
    ) async -> (apiResults: [JMDomainLatency], imageResults: [JMDomainLatency]) {
        beginDomainMeasurement()
        defer { endDomainMeasurement() }

        let startApiSelectionVersion = userApiSelectionVersion
        let startImageSelectionVersion = userImageSelectionVersion
        let shouldAutoSelectApi: @Sendable () async -> Bool = { @MainActor [weak self] in
            guard let self else { return false }
            return self.userApiSelectionVersion == startApiSelectionVersion
        }

        async let apiBranch = Self.measureApiAndDiscoverShunts(
            domainManager: domainManager,
            apiClient: apiClient,
            shouldAutoSelectApi: shouldAutoSelectApi
        )
        async let initialImageBranch = domainManager.measureImageDomains()

        let (apiOutcome, initialImageResults) = await (apiBranch, initialImageBranch)
        guard !Task.isCancelled else {
            return (apiResults: apiOutcome.results, imageResults: initialImageResults)
        }

        var apiMapped: [String: JMDomainLatency] = [:]
        for entry in apiOutcome.results {
            apiMapped[entry.domain] = entry
        }
        apiDomainLatencies = apiMapped
        currentApiDomain = await domainManager.currentApiDomain()
        appVersion = await apiClient.currentAppVersion()

        guard !Task.isCancelled else {
            return (apiResults: apiOutcome.results, imageResults: initialImageResults)
        }

        let measuredImageSet = Set(initialImageResults.map(\.domain))
        let hasUnmeasuredDiscoveredHost = apiOutcome.discoveredImageHosts.contains { host in
            let normalized = JMIdentifier.normalizeDomain(host)
            return !normalized.isEmpty && !measuredImageSet.contains(normalized)
        }

        let finalImageResults: [JMDomainLatency]
        if hasUnmeasuredDiscoveredHost {
            let autoSelectImage = (userImageSelectionVersion == startImageSelectionVersion)
            finalImageResults = await domainManager.measureImageDomains(
                autoSelectFastest: autoSelectImage
            )
            guard !Task.isCancelled else {
                return (apiResults: apiOutcome.results, imageResults: finalImageResults)
            }
        } else {
            finalImageResults = initialImageResults
        }

        var imageMapped: [String: JMDomainLatency] = [:]
        for entry in finalImageResults {
            imageMapped[entry.domain] = entry
        }
        imageDomainLatencies = imageMapped
        currentImageDomain = await domainManager.currentImageDomain()

        return (apiResults: apiOutcome.results, imageResults: finalImageResults)
    }

    @discardableResult
    public func refreshApiDomains(
        force: Bool = true,
        domainManager: JMDomainManager = .shared
    ) async -> [String] {
        let updated = await domainManager.refreshApiDomains(force: force)
        currentApiDomain = await domainManager.currentApiDomain()
        return updated
    }

    private func scheduleConnectionWarmUp(domainManager: JMDomainManager) {
        connectionWarmUpTask?.cancel()
        let warmUpId = UUID()
        connectionWarmUpTaskId = warmUpId
        connectionWarmUpTask = Task<Void, Never> { @MainActor [weak self] in
            defer {
                if let self, self.connectionWarmUpTaskId == warmUpId {
                    self.connectionWarmUpTask = nil
                    self.connectionWarmUpTaskId = nil
                }
            }
            guard !Task.isCancelled else { return }
            await domainManager.warmUpActiveConnections()
        }
    }

    private func beginDomainMeasurement() {
        domainMeasurementDepth += 1
        isMeasuringDomains = true
    }

    private func endDomainMeasurement() {
        domainMeasurementDepth = max(0, domainMeasurementDepth - 1)
        isMeasuringDomains = domainMeasurementDepth > 0
    }

    private nonisolated static func measureApiAndDiscoverShunts(
        domainManager: JMDomainManager,
        apiClient: JMApiClient,
        shouldAutoSelectApi: @escaping @Sendable () async -> Bool
    ) async -> (results: [JMDomainLatency], discoveredImageHosts: [String]) {
        var apiResults = await domainManager.measureApiDomains()
        guard !Task.isCancelled else {
            return (results: apiResults, discoveredImageHosts: [])
        }
        if apiResults.allSatisfy({ !$0.isReachable }) {
            _ = await domainManager.refreshApiDomains(force: true)
            guard !Task.isCancelled else {
                return (results: apiResults, discoveredImageHosts: [])
            }
            let autoSelectApi = await shouldAutoSelectApi()
            guard !Task.isCancelled else {
                return (results: apiResults, discoveredImageHosts: [])
            }
            apiResults = await domainManager.measureApiDomains(autoSelectFastest: autoSelectApi)
            guard !Task.isCancelled else {
                return (results: apiResults, discoveredImageHosts: [])
            }
        }
        var discoveredHosts: [String] = []
        if apiResults.contains(where: \.isReachable) {
            discoveredHosts = await apiClient.discoverImageShuntHosts()
        }
        return (results: apiResults, discoveredImageHosts: discoveredHosts)
    }

    // MARK: - Account Authentication & Session Lifecycle

    public func waitForSessionRestoreIfNeeded() async {
        if let restoreTask = sessionRestoreTask {
            await restoreTask.value
        }
    }

    public func restoreAccountSessionIfAvailable(
        apiClient: JMApiClient = .shared,
        accountStore: JMAccountStore = .shared
    ) async {
        if let existingTask = sessionRestoreTask {
            await existingTask.value
            return
        }

        let taskId = UUID()
        let startEpoch = authSessionEpoch
        let task = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.sessionRestoreTaskId == taskId {
                    self.sessionRestoreTask = nil
                    self.sessionRestoreTaskId = nil
                }
            }

            await apiClient.setAuthExpiredHandler { [weak self] in
                await self?.handleAuthSessionExpired(apiClient: apiClient)
            }

            guard self.authSessionEpoch == startEpoch else { return }
            guard let record = accountStore.loadSession() else {
                return
            }

            await apiClient.updateAuthSession(
                jwtToken: record.jwtToken,
                avs: record.avsCookie,
                cookies: record.sessionCookies
            )
            guard self.authSessionEpoch == startEpoch else { return }

            self.reauthDepth += 1
            defer { self.reauthDepth -= 1 }

            do {
                let refreshed = try await apiClient.fetchUserProfile()
                guard self.authSessionEpoch == startEpoch else { return }
                let snapshot = await apiClient.authSnapshot()
                guard self.authSessionEpoch == startEpoch else { return }
                let merged = refreshed.updatingSession(
                    jwtToken: refreshed.jwtToken.isEmpty ? snapshot.jwtToken : refreshed.jwtToken,
                    sessionId: refreshed.sessionId.isEmpty ? snapshot.avs : refreshed.sessionId
                )
                self.currentUser = merged
                let updatedRecord = JMAccountSessionRecord(
                    profile: merged,
                    username: record.username,
                    savedPassword: record.savedPassword,
                    jwtToken: merged.jwtToken,
                    avsCookie: merged.sessionId,
                    sessionCookies: snapshot.cookies,
                    updatedAt: Date()
                )
                try? accountStore.saveSession(updatedRecord)
            } catch let apiError as JMApiError {
                guard self.authSessionEpoch == startEpoch else { return }
                if case .apiError(let code, _) = apiError, code == 401 {
                    if let savedPassword = record.savedPassword, !savedPassword.isEmpty {
                        let loginUsername = record.username.isEmpty ? record.profile.username : record.username
                        if !loginUsername.isEmpty,
                           (try? await self.coalesceRelogin(
                               apiClient: apiClient,
                               accountStore: accountStore,
                               triggeringError: apiError
                           )) != nil {
                            return
                        }
                    }
                    if self.authSessionEpoch == startEpoch {
                        self.currentUser = nil
                        await apiClient.clearAuthSession()
                    }
                } else {
                    self.currentUser = record.profile
                }
            } catch {
                guard self.authSessionEpoch == startEpoch else { return }
                // Preserve cached profile on transient offline/network errors.
                self.currentUser = record.profile
            }
        }

        sessionRestoreTask = task
        sessionRestoreTaskId = taskId
        await task.value
    }

    @discardableResult
    public func login(
        username: String,
        password: String,
        rememberPassword: Bool = true,
        apiClient: JMApiClient = .shared,
        accountStore: JMAccountStore = .shared
    ) async throws -> JMUserProfile {
        isAuthenticatingAccount = true
        defer { isAuthenticatingAccount = false }

        await apiClient.setAuthExpiredHandler { [weak self] in
            await self?.handleAuthSessionExpired(apiClient: apiClient)
        }

        let cleanUsername = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let profile = try await apiClient.login(username: cleanUsername, password: password)
        let snapshot = await apiClient.authSnapshot()
        let resolvedProfile = profile.updatingSession(
            jwtToken: snapshot.jwtToken.isEmpty ? profile.jwtToken : snapshot.jwtToken,
            sessionId: snapshot.avs.isEmpty ? profile.sessionId : snapshot.avs
        )

        authSessionEpoch &+= 1
        reloginGeneration &+= 1
        inFlightReloginTask?.cancel()
        inFlightReloginTask = nil
        inFlightReloginTaskId = nil

        let previousUid = currentUser?.uid
        currentUser = resolvedProfile
        lastAutoCheckInFailureAtByUid.removeValue(forKey: resolvedProfile.uid)
        if previousUid != resolvedProfile.uid {
            dailyCheckInInfo = nil
            lastDailyCheckInMessage = nil
            dismissAutoCheckInToast()
            dailyCheckInRevision &+= 1
        }
        isLoginSheetPresented = false

        let record = JMAccountSessionRecord(
            profile: resolvedProfile,
            username: cleanUsername,
            savedPassword: rememberPassword ? password : nil,
            jwtToken: resolvedProfile.jwtToken,
            avsCookie: resolvedProfile.sessionId,
            sessionCookies: snapshot.cookies,
            updatedAt: Date()
        )
        try? accountStore.saveSession(record)

        return resolvedProfile
    }

    public func logout(
        apiClient: JMApiClient = .shared,
        accountStore: JMAccountStore = .shared
    ) async {
        authSessionEpoch &+= 1
        reloginGeneration &+= 1
        inFlightReloginTask?.cancel()
        inFlightReloginTask = nil
        inFlightReloginTaskId = nil
        await apiClient.logout()
        accountStore.clearSession()
        currentUser = nil
        dailyCheckInInfo = nil
        lastDailyCheckInMessage = nil
        lastAutoCheckInAttemptDateKeyByUid.removeAll()
        lastAutoCheckInFailureAtByUid.removeAll()
        dismissAutoCheckInToast()
        dailyCheckInRevision &+= 1
    }

    // MARK: - Daily Account Check-In

    public var isTodayCheckedIn: Bool {
        isTodayCheckedIn(referenceDate: Date())
    }

    public func isTodayCheckedIn(
        referenceDate: Date,
        timeZone: TimeZone = JMDailyCheckInInfo.serverTimeZone
    ) -> Bool {
        _ = dailyCheckInRevision
        guard let uid = currentUser?.uid.trimmingCharacters(in: .whitespacesAndNewlines),
              !uid.isEmpty else {
            return false
        }
        if let info = dailyCheckInInfo,
           info.isTodayCheckedIn(referenceDate: referenceDate, timeZone: timeZone) {
            return true
        }
        return persistedCheckInDateKey(forUid: uid) == JMDailyCheckInInfo.serverDateKey(
            referenceDate: referenceDate,
            timeZone: timeZone
        )
    }

    @discardableResult
    public func refreshDailyCheckInStatus(
        apiClient: JMApiClient = .shared,
        accountStore: JMAccountStore = .shared,
        referenceDate: Date = Date()
    ) async throws -> JMDailyCheckInInfo {
        guard let uid = currentUser?.uid.trimmingCharacters(in: .whitespacesAndNewlines),
              !uid.isEmpty else {
            throw JMApiError.apiError(code: 401, message: "請先登入會員")
        }

        isLoadingDailyCheckIn = true
        defer { isLoadingDailyCheckIn = false }

        let info = try await performAuthenticated(apiClient: apiClient, accountStore: accountStore) {
            try await apiClient.fetchDailyCheckInInfo(userId: uid)
        }
        dailyCheckInInfo = info
        let todayKey = JMDailyCheckInInfo.serverDateKey(referenceDate: referenceDate)
        let todayNumber = JMDailyCheckInInfo.todayDayNumber(referenceDate: referenceDate)
        if info.isTodayCheckedIn(referenceDate: referenceDate) {
            setPersistedCheckInDateKey(todayKey, forUid: uid)
        } else if info.allDays.contains(where: { $0.dayNumber == todayNumber }) {
            if persistedCheckInDateKey(forUid: uid) == todayKey {
                clearPersistedCheckInDateKey(forUid: uid)
            }
        }
        dailyCheckInRevision &+= 1
        return info
    }

    @discardableResult
    public func performDailyCheckIn(
        apiClient: JMApiClient = .shared,
        accountStore: JMAccountStore = .shared,
        referenceDate: Date = Date()
    ) async throws -> JMDailyCheckInResult {
        guard let uid = currentUser?.uid.trimmingCharacters(in: .whitespacesAndNewlines),
              !uid.isEmpty else {
            throw JMApiError.apiError(code: 401, message: "請先登入會員")
        }
        guard !isPerformingDailyCheckIn else {
            return JMDailyCheckInResult(
                outcome: isTodayCheckedIn(referenceDate: referenceDate) ? .alreadyCheckedIn : .checkedIn,
                message: lastDailyCheckInMessage ?? "正在处理签到请求"
            )
        }

        isPerformingDailyCheckIn = true
        defer { isPerformingDailyCheckIn = false }

        let cachedDailyId = dailyCheckInInfo?.dailyId.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedDailyId = (cachedDailyId?.isEmpty == false) ? cachedDailyId : nil

        let result = try await performAuthenticated(apiClient: apiClient, accountStore: accountStore) {
            try await apiClient.performDailyCheckIn(userId: uid, dailyId: resolvedDailyId)
        }

        lastDailyCheckInMessage = result.message
        let todayKey = JMDailyCheckInInfo.serverDateKey(referenceDate: referenceDate)
        setPersistedCheckInDateKey(todayKey, forUid: uid)
        dailyCheckInRevision &+= 1

        let refreshedInfo = try? await performAuthenticated(apiClient: apiClient, accountStore: accountStore) {
            try await apiClient.fetchDailyCheckInInfo(userId: uid)
        }
        if let refreshedInfo {
            dailyCheckInInfo = refreshedInfo
            dailyCheckInRevision &+= 1
        }
        await refreshUserProfile(apiClient: apiClient, accountStore: accountStore)

        return result
    }

    @discardableResult
    public func performAutoDailyCheckInIfNeeded(
        apiClient: JMApiClient = .shared,
        accountStore: JMAccountStore = .shared,
        referenceDate: Date = Date()
    ) async -> Bool {
        guard isAutoDailyCheckInEnabled else { return false }
        if let restoreTask = sessionRestoreTask {
            await restoreTask.value
        }
        if let syncTask = networkSyncTask {
            await syncTask.value
        }
        guard isAutoDailyCheckInEnabled else { return false }
        guard isLoggedIn,
              let uid = currentUser?.uid.trimmingCharacters(in: .whitespacesAndNewlines),
              !uid.isEmpty else {
            return false
        }
        guard !isTodayCheckedIn(referenceDate: referenceDate) else { return false }
        guard !isPerformingDailyCheckIn else { return false }

        let todayKey = JMDailyCheckInInfo.serverDateKey(referenceDate: referenceDate)
        guard lastAutoCheckInAttemptDateKeyByUid[uid] != todayKey else { return false }
        if let lastFailedAt = lastAutoCheckInFailureAtByUid[uid],
           referenceDate >= lastFailedAt,
           referenceDate.timeIntervalSince(lastFailedAt) < Self.autoCheckInFailureRetryCooldown {
            return false
        }
        lastAutoCheckInAttemptDateKeyByUid[uid] = todayKey

        do {
            let result = try await performDailyCheckIn(
                apiClient: apiClient,
                accountStore: accountStore,
                referenceDate: referenceDate
            )
            lastAutoCheckInFailureAtByUid.removeValue(forKey: uid)
            guard result.outcome == .checkedIn else {
                return false
            }

            let detail = result.message.trimmingCharacters(in: .whitespacesAndNewlines)
            let toast: String
            if detail.isEmpty || detail == "签到成功" {
                toast = "已自动完成今日签到"
            } else {
                toast = "已自动完成今日签到 · \(detail)"
            }
            showAutoCheckInToast(toast)
            return true
        } catch {
            // Clear the daily attempt marker so transient offline/cold-start errors can retry
            // after the short cooldown instead of locking out auto check-in for the entire day.
            lastAutoCheckInAttemptDateKeyByUid.removeValue(forKey: uid)
            lastAutoCheckInFailureAtByUid[uid] = referenceDate
            return false
        }
    }

    public func dismissAutoCheckInToast() {
        autoCheckInToastTask?.cancel()
        autoCheckInToastTask = nil
        autoCheckInToastMessage = nil
    }

    private func showAutoCheckInToast(_ message: String) {
        autoCheckInToastTask?.cancel()
        autoCheckInToastMessage = message
        autoCheckInToastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(3.0))
            guard !Task.isCancelled else { return }
            self?.autoCheckInToastMessage = nil
            self?.autoCheckInToastTask = nil
        }
    }

    private func persistedCheckInDateKey(forUid uid: String) -> String? {
        let map = userDefaults.dictionary(forKey: Self.lastDailyCheckInDatesDefaultsKey) as? [String: String]
        return map?[uid]
    }

    private func setPersistedCheckInDateKey(_ dateKey: String, forUid uid: String) {
        var map = (userDefaults.dictionary(forKey: Self.lastDailyCheckInDatesDefaultsKey) as? [String: String]) ?? [:]
        map[uid] = dateKey
        userDefaults.set(map, forKey: Self.lastDailyCheckInDatesDefaultsKey)
    }

    private func clearPersistedCheckInDateKey(forUid uid: String) {
        var map = (userDefaults.dictionary(forKey: Self.lastDailyCheckInDatesDefaultsKey) as? [String: String]) ?? [:]
        map.removeValue(forKey: uid)
        userDefaults.set(map, forKey: Self.lastDailyCheckInDatesDefaultsKey)
    }

    public func refreshUserProfile(
        apiClient: JMApiClient = .shared,
        accountStore: JMAccountStore = .shared
    ) async {
        let savedRecord = accountStore.loadSession()
        let clientAuthenticated = await apiClient.isAuthenticated()
        guard isLoggedIn || clientAuthenticated || savedRecord != nil else {
            return
        }

        do {
            let refreshed = try await performAuthenticated(apiClient: apiClient, accountStore: accountStore) {
                try await apiClient.fetchUserProfile()
            }
            let snapshot = await apiClient.authSnapshot()
            let merged = refreshed.updatingSession(
                jwtToken: refreshed.jwtToken.isEmpty ? snapshot.jwtToken : refreshed.jwtToken,
                sessionId: refreshed.sessionId.isEmpty ? snapshot.avs : refreshed.sessionId
            )
            currentUser = merged

            let latestSaved = accountStore.loadSession()
            let resolvedUsername: String = {
                if let latestName = latestSaved?.username, !latestName.isEmpty {
                    return latestName
                }
                if !merged.username.isEmpty {
                    return merged.username
                }
                return savedRecord?.username ?? ""
            }()
            let updatedRecord = JMAccountSessionRecord(
                profile: merged,
                username: resolvedUsername,
                savedPassword: latestSaved?.savedPassword ?? savedRecord?.savedPassword,
                jwtToken: merged.jwtToken,
                avsCookie: merged.sessionId,
                sessionCookies: snapshot.cookies,
                updatedAt: Date()
            )
            try? accountStore.saveSession(updatedRecord)
        } catch {
            // `performAuthenticated` clears `currentUser` on unrecoverable 401.
        }
    }

    public func performAuthenticated<T: Sendable>(
        apiClient: JMApiClient = .shared,
        accountStore: JMAccountStore = .shared,
        _ operation: @Sendable () async throws -> T
    ) async throws -> T {
        let epochBeforeRequest = authSessionEpoch
        let reloginGenBeforeRequest = reloginGeneration
        do {
            return try await operation()
        } catch let apiError as JMApiError {
            guard case .apiError(let code, _) = apiError, code == 401 else {
                throw apiError
            }

            if authSessionEpoch != epochBeforeRequest {
                if isLoggedIn {
                    return try await operation()
                }
                throw apiError
            }

            if reloginGeneration == reloginGenBeforeRequest {
                _ = try await coalesceRelogin(
                    apiClient: apiClient,
                    accountStore: accountStore,
                    triggeringError: apiError
                )
            }

            let reloginGenAfterRelogin = reloginGeneration
            do {
                return try await operation()
            } catch let retryError as JMApiError {
                if case .apiError(let retryCode, _) = retryError,
                   retryCode == 401,
                   reloginGeneration == reloginGenAfterRelogin,
                   authSessionEpoch == epochBeforeRequest {
                    currentUser = nil
                    await apiClient.clearAuthSession()
                }
                throw retryError
            }
        }
    }

    private func coalesceRelogin(
        apiClient: JMApiClient,
        accountStore: JMAccountStore,
        triggeringError: JMApiError
    ) async throws -> JMUserProfile {
        if let existingTask = inFlightReloginTask {
            return try await existingTask.value
        }

        guard let savedRecord = accountStore.loadSession(),
              let savedPassword = savedRecord.savedPassword,
              !savedPassword.isEmpty else {
            currentUser = nil
            await apiClient.clearAuthSession()
            throw triggeringError
        }

        let loginUsername = savedRecord.username.isEmpty
            ? (currentUser?.username ?? savedRecord.profile.username)
            : savedRecord.username
        guard !loginUsername.isEmpty else {
            currentUser = nil
            await apiClient.clearAuthSession()
            throw triggeringError
        }

        let taskId = UUID()
        let startEpoch = authSessionEpoch
        let task = Task<JMUserProfile, Error> { @MainActor [weak self] in
            guard let self else { throw triggeringError }
            self.reauthDepth += 1
            defer {
                self.reauthDepth -= 1
                if self.inFlightReloginTaskId == taskId {
                    self.inFlightReloginTask = nil
                    self.inFlightReloginTaskId = nil
                }
            }

            do {
                let relogged = try await apiClient.login(username: loginUsername, password: savedPassword)
                guard self.authSessionEpoch == startEpoch else {
                    return relogged
                }
                let snapshot = await apiClient.authSnapshot()
                guard self.authSessionEpoch == startEpoch else {
                    return relogged
                }
                let merged = relogged.updatingSession(
                    jwtToken: snapshot.jwtToken.isEmpty ? relogged.jwtToken : snapshot.jwtToken,
                    sessionId: snapshot.avs.isEmpty ? relogged.sessionId : snapshot.avs
                )
                self.currentUser = merged
                self.reloginGeneration &+= 1

                let updatedRecord = JMAccountSessionRecord(
                    profile: merged,
                    username: loginUsername,
                    savedPassword: savedPassword,
                    jwtToken: merged.jwtToken,
                    avsCookie: merged.sessionId,
                    sessionCookies: snapshot.cookies,
                    updatedAt: Date()
                )
                try? accountStore.saveSession(updatedRecord)
                return merged
            } catch {
                if self.authSessionEpoch == startEpoch {
                    self.currentUser = nil
                    await apiClient.clearAuthSession()
                }
                throw error
            }
        }

        inFlightReloginTask = task
        inFlightReloginTaskId = taskId
        return try await task.value
    }

    private func handleAuthSessionExpired(apiClient: JMApiClient) async {
        guard reauthDepth == 0 else { return }
        let stillAuthenticated = await apiClient.isAuthenticated()
        if !stillAuthenticated {
            currentUser = nil
        }
    }

    // MARK: - Reading History (SwiftData)

    public func attachModelContext(_ context: ModelContext) {
        pendingHistorySaveTask?.cancel()
        pendingHistorySaveTask = nil
        historyCacheByAlbumId.removeAll()
        lastChaptersSignatureByAlbumId.removeAll()
        self.modelContext = context
    }

    public func recordAlbumVisit(detail: JMAlbumDetail) {
        guard let modelContext else { return }
        let cleanId = normalizedIdentifier(detail.id)
        guard !cleanId.isEmpty else { return }

        let trimmedTitle = detail.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle = trimmedTitle.isEmpty ? "JM\(cleanId)" : trimmedTitle
        let cleanedAuthors = detail.authors
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0 != JMConstants.defaultAuthor }
        let authorText = cleanedAuthors.joined(separator: ", ")
        let now = Date()

        let existing = cachedOrFetchedHistoryEntry(albumId: cleanId, in: modelContext)
        let chaptersSig = detail.chapters.isEmpty ? nil : chaptersSignature(for: detail.chapters)
        let needsChapterEncode: Bool = {
            guard let chaptersSig else { return false }
            return existing?.chaptersData == nil || lastChaptersSignatureByAlbumId[cleanId] != chaptersSig
        }()
        let encodedChapters: Data? = needsChapterEncode ? (try? JSONEncoder().encode(detail.chapters)) : nil
        if let chaptersSig, encodedChapters != nil {
            lastChaptersSignatureByAlbumId[cleanId] = chaptersSig
        }

        let isNewRecord = existing == nil
        if let existing {
            existing.title = resolvedTitle
            if !authorText.isEmpty || existing.author.isEmpty {
                existing.author = authorText
            }
            if !detail.tags.isEmpty {
                existing.tags = detail.tags
            }
            if let encodedChapters {
                existing.chaptersData = encodedChapters
            }
            existing.visitedAt = now
        } else {
            let entry = ReadingHistoryEntry(
                albumId: cleanId,
                title: resolvedTitle,
                author: authorText,
                tags: detail.tags,
                lastChapterId: "",
                lastChapterTitle: "",
                lastChapterSort: 1,
                lastPageIndex: 0,
                totalPages: 0,
                chaptersData: encodedChapters,
                visitedAt: now
            )
            modelContext.insert(entry)
            historyCacheByAlbumId[cleanId] = entry
        }

        historyRevision &+= 1
        persistHistoryChange(immediate: isNewRecord, in: modelContext)
    }

    public func recordReadingProgress(
        albumId: String,
        albumTitle: String,
        chapterId: String,
        chapterTitle: String,
        chapterSort: Int,
        pageIndex: Int,
        totalPages: Int,
        chapters: [JMChapterSummary]
    ) {
        guard let modelContext else { return }
        let cleanAlbumId = normalizedIdentifier(albumId)
        let cleanChapterId = normalizedIdentifier(chapterId)
        guard !cleanAlbumId.isEmpty, !cleanChapterId.isEmpty else { return }

        let trimmedAlbumTitle = albumTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedChapterTitle = chapterTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedChapterTitle = trimmedChapterTitle.isEmpty ? "第 \(chapterSort) 话" : trimmedChapterTitle
        let safeTotalPages = max(0, totalPages)
        let safePageIndex = safeTotalPages > 0
            ? min(max(0, pageIndex), safeTotalPages - 1)
            : max(0, pageIndex)
        let now = Date()

        let existing = cachedOrFetchedHistoryEntry(albumId: cleanAlbumId, in: modelContext)
        let chaptersSig = chapters.isEmpty ? nil : chaptersSignature(for: chapters)
        let needsChapterEncode: Bool = {
            guard let chaptersSig else { return false }
            return existing?.chaptersData == nil || lastChaptersSignatureByAlbumId[cleanAlbumId] != chaptersSig
        }()
        let encodedChapters: Data? = needsChapterEncode ? (try? JSONEncoder().encode(chapters)) : nil
        if let chaptersSig, encodedChapters != nil {
            lastChaptersSignatureByAlbumId[cleanAlbumId] = chaptersSig
        }

        let shouldSaveImmediately: Bool
        if let existing {
            shouldSaveImmediately = existing.lastChapterId != cleanChapterId
            if !trimmedAlbumTitle.isEmpty {
                existing.title = trimmedAlbumTitle
            } else if existing.title.isEmpty {
                existing.title = "JM\(cleanAlbumId)"
            }
            existing.lastChapterId = cleanChapterId
            existing.lastChapterTitle = resolvedChapterTitle
            existing.lastChapterSort = chapterSort
            existing.lastPageIndex = safePageIndex
            existing.totalPages = safeTotalPages
            if let encodedChapters {
                existing.chaptersData = encodedChapters
            }
            existing.visitedAt = now
        } else {
            shouldSaveImmediately = true
            let entry = ReadingHistoryEntry(
                albumId: cleanAlbumId,
                title: trimmedAlbumTitle.isEmpty ? "JM\(cleanAlbumId)" : trimmedAlbumTitle,
                author: "",
                tags: [],
                lastChapterId: cleanChapterId,
                lastChapterTitle: resolvedChapterTitle,
                lastChapterSort: chapterSort,
                lastPageIndex: safePageIndex,
                totalPages: safeTotalPages,
                chaptersData: encodedChapters,
                visitedAt: now
            )
            modelContext.insert(entry)
            historyCacheByAlbumId[cleanAlbumId] = entry
        }

        historyRevision &+= 1
        persistHistoryChange(immediate: shouldSaveImmediately, in: modelContext)
    }

    public func historyEntry(forAlbumId albumId: String) -> ReadingHistoryEntry? {
        _ = historyRevision
        guard let modelContext else { return nil }
        let targetId = normalizedIdentifier(albumId)
        guard !targetId.isEmpty else { return nil }
        return cachedOrFetchedHistoryEntry(albumId: targetId, in: modelContext)
    }

    public func resumePageIndex(forAlbumId albumId: String, chapterId: String) -> Int {
        guard let entry = historyEntry(forAlbumId: albumId) else { return 0 }
        let savedChapterId = normalizedIdentifier(entry.lastChapterId)
        let targetChapterId = normalizedIdentifier(chapterId)
        guard !savedChapterId.isEmpty, !targetChapterId.isEmpty else { return 0 }
        if savedChapterId == targetChapterId {
            return max(0, entry.lastPageIndex)
        }
        if let savedInt = Int(savedChapterId), let targetInt = Int(targetChapterId), savedInt == targetInt {
            return max(0, entry.lastPageIndex)
        }
        return 0
    }

    public func deleteHistoryEntry(albumId: String) {
        guard let modelContext else { return }
        let targetId = normalizedIdentifier(albumId)
        guard !targetId.isEmpty else { return }

        pendingHistorySaveTask?.cancel()
        pendingHistorySaveTask = nil
        historyCacheByAlbumId.removeValue(forKey: targetId)
        lastChaptersSignatureByAlbumId.removeValue(forKey: targetId)

        let descriptor = FetchDescriptor<ReadingHistoryEntry>(
            predicate: #Predicate { $0.albumId == targetId }
        )
        if let matches = try? modelContext.fetch(descriptor) {
            for item in matches {
                modelContext.delete(item)
            }
            try? modelContext.save()
            historyRevision &+= 1
        }
    }

    public func clearAllReadingHistory() {
        guard let modelContext else { return }
        pendingHistorySaveTask?.cancel()
        pendingHistorySaveTask = nil
        historyCacheByAlbumId.removeAll()
        lastChaptersSignatureByAlbumId.removeAll()

        do {
            try modelContext.delete(model: ReadingHistoryEntry.self)
            try modelContext.save()
        } catch {
            if let entries = try? modelContext.fetch(FetchDescriptor<ReadingHistoryEntry>()) {
                for entry in entries {
                    modelContext.delete(entry)
                }
                try? modelContext.save()
            }
        }
        historyRevision &+= 1
    }

    private func chaptersSignature(for chapters: [JMChapterSummary]) -> String {
        "\(chapters.count):\(chapters.first?.id ?? ""):\(chapters.last?.id ?? "")"
    }

    private func cachedOrFetchedHistoryEntry(
        albumId: String,
        in modelContext: ModelContext
    ) -> ReadingHistoryEntry? {
        if let cached = historyCacheByAlbumId[albumId], !cached.isDeleted {
            return cached
        }
        let targetId = albumId
        var descriptor = FetchDescriptor<ReadingHistoryEntry>(
            predicate: #Predicate { $0.albumId == targetId }
        )
        descriptor.fetchLimit = 1
        guard let fetched = try? modelContext.fetch(descriptor).first else {
            historyCacheByAlbumId.removeValue(forKey: albumId)
            return nil
        }
        historyCacheByAlbumId[albumId] = fetched
        return fetched
    }

    public func flushPendingHistorySave() {
        let hadPendingTask = pendingHistorySaveTask != nil
        pendingHistorySaveTask?.cancel()
        pendingHistorySaveTask = nil
        guard let modelContext else { return }
        if hadPendingTask || modelContext.hasChanges {
            try? modelContext.save()
        }
    }

    private func persistHistoryChange(immediate: Bool, in modelContext: ModelContext) {
        if immediate {
            pendingHistorySaveTask?.cancel()
            pendingHistorySaveTask = nil
            try? modelContext.save()
            return
        }

        pendingHistorySaveTask?.cancel()
        pendingHistorySaveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self, let activeContext = self.modelContext else {
                return
            }
            try? activeContext.save()
            self.pendingHistorySaveTask = nil
        }
    }

    // MARK: - App Updates (GitHub Releases & LiveContainer)

    public func validDownloadedIPAURL(for releaseId: String) -> URL? {
        guard downloadedIPAReleaseId == releaseId,
              let url = downloadedIPAFileURL,
              FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        return url
    }

    public func invalidateDownloadedIPA() {
        downloadedIPAFileURL = nil
        downloadedIPAReleaseId = nil
    }

    public func checkForUpdates(
        manual: Bool,
        checker: JMAppUpdateChecker = .shared
    ) async {
        if !manual {
            guard isAutoUpdateCheckEnabled else { return }
            if let existingTask = updateCheckTask {
                await existingTask.value
                return
            }
            guard await checker.shouldPerformAutomaticCheck() else { return }
            guard !Task.isCancelled, isAutoUpdateCheckEnabled else { return }
            if let existingTask = updateCheckTask {
                await existingTask.value
                return
            }
        } else if let existingTask = updateCheckTask {
            if updateCheckTaskIsManual {
                await existingTask.value
                return
            }
            existingTask.cancel()
            updateCheckTask = nil
            updateCheckTaskId = nil
            updateCheckTaskIsManual = false
        }

        let taskId = UUID()
        let task = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.updateCheckTaskId == taskId {
                    self.updateCheckTask = nil
                    self.updateCheckTaskId = nil
                    self.updateCheckTaskIsManual = false
                    self.isCheckingForUpdate = false
                }
            }

            do {
                let result = try await checker.checkForUpdates(force: manual)
                guard !Task.isCancelled, self.updateCheckTaskId == taskId else { return }
                switch result {
                case let .updateAvailable(_, release):
                    if let activeDownloadId = self.downloadingIPAReleaseId, activeDownloadId != release.id {
                        self.cancelIPADownload()
                    }
                    if self.downloadedIPAReleaseId != release.id {
                        self.invalidateDownloadedIPA()
                    }
                    self.availableUpdate = release
                    self.latestCheckedRelease = release
                    self.updateStatusMessage = "发现新版本 v\(release.version)"
                    self.updateErrorMessage = nil
                    if manual {
                        self.isUpdateSheetPresented = true
                    }

                case let .upToDate(currentVersion, latestRelease):
                    let hadAvailableUpdate = self.availableUpdate != nil
                    self.cancelIPADownload()
                    self.invalidateDownloadedIPA()
                    self.availableUpdate = nil
                    self.latestCheckedRelease = latestRelease
                    if manual {
                        self.updateStatusMessage = "当前已是最新版本 (v\(currentVersion))"
                        self.updateErrorMessage = nil
                    } else if hadAvailableUpdate {
                        self.updateStatusMessage = nil
                    }

                case let .noReleasesFound(currentVersion):
                    let hadAvailableUpdate = self.availableUpdate != nil
                    self.cancelIPADownload()
                    self.invalidateDownloadedIPA()
                    self.availableUpdate = nil
                    self.latestCheckedRelease = nil
                    if manual {
                        self.updateStatusMessage = "GitHub 仓库暂无可下载的 Release（当前 v\(currentVersion)）"
                        self.updateErrorMessage = nil
                    } else if hadAvailableUpdate {
                        self.updateStatusMessage = nil
                    }
                }
            } catch is CancellationError {
                return
            } catch let urlError as URLError where urlError.code == .cancelled && Task.isCancelled {
                return
            } catch {
                guard !Task.isCancelled, self.updateCheckTaskId == taskId else { return }
                if manual {
                    self.updateErrorMessage = error.localizedDescription
                }
            }
        }

        updateCheckTask = task
        updateCheckTaskId = taskId
        updateCheckTaskIsManual = manual
        isCheckingForUpdate = true
        if manual {
            updateErrorMessage = nil
        }
        await task.value
    }

    @discardableResult
    public func downloadAvailableUpdateIPA(
        checker: JMAppUpdateChecker = .shared
    ) async -> URL? {
        guard let release = availableUpdate ?? latestCheckedRelease else {
            updateErrorMessage = JMAppUpdateError.missingIPAAsset.localizedDescription
            return nil
        }

        ipaDownloadTask?.cancel()
        let taskId = UUID()
        ipaDownloadTaskId = taskId
        downloadingIPAReleaseId = release.id
        isDownloadingIPA = true
        ipaDownloadProgress = nil
        invalidateDownloadedIPA()
        updateErrorMessage = nil

        let task = Task<URL?, Never> { @MainActor [weak self] in
            guard let self else { return nil }
            defer {
                if self.ipaDownloadTaskId == taskId {
                    self.ipaDownloadTask = nil
                    self.ipaDownloadTaskId = nil
                    self.downloadingIPAReleaseId = nil
                    self.isDownloadingIPA = false
                }
            }

            do {
                let fileURL = try await checker.downloadIPA(for: release) { [weak self] progress in
                    guard let self else { return }
                    let clamped = progress.isFinite ? min(max(progress, 0.0), 1.0) : 0.0
                    Task { @MainActor [weak self] in
                        guard let self, self.ipaDownloadTaskId == taskId, self.isDownloadingIPA else {
                            return
                        }
                        self.ipaDownloadProgress = max(self.ipaDownloadProgress ?? 0.0, clamped)
                    }
                }
                guard !Task.isCancelled,
                      self.ipaDownloadTaskId == taskId,
                      (self.availableUpdate ?? self.latestCheckedRelease)?.id == release.id else {
                    if self.ipaDownloadTaskId == taskId {
                        self.ipaDownloadProgress = nil
                    }
                    return nil
                }
                self.ipaDownloadProgress = 1.0
                self.downloadedIPAFileURL = fileURL
                self.downloadedIPAReleaseId = release.id
                self.ipaDownloadCompletionCount &+= 1
                self.updateErrorMessage = nil
                return fileURL
            } catch is CancellationError {
                if self.ipaDownloadTaskId == taskId {
                    self.ipaDownloadProgress = nil
                }
                return nil
            } catch let urlError as URLError where urlError.code == .cancelled && Task.isCancelled {
                if self.ipaDownloadTaskId == taskId {
                    self.ipaDownloadProgress = nil
                }
                return nil
            } catch {
                guard !Task.isCancelled, self.ipaDownloadTaskId == taskId else {
                    return nil
                }
                self.ipaDownloadProgress = nil
                self.updateErrorMessage = error.localizedDescription
                return nil
            }
        }

        ipaDownloadTask = task
        return await task.value
    }

    public func cancelIPADownload() {
        ipaDownloadTask?.cancel()
        ipaDownloadTask = nil
        ipaDownloadTaskId = nil
        downloadingIPAReleaseId = nil
        isDownloadingIPA = false
        ipaDownloadProgress = nil
    }

    public func ignoreAvailableUpdate(
        checker: JMAppUpdateChecker = .shared
    ) async {
        guard let release = availableUpdate else {
            isUpdateSheetPresented = false
            return
        }
        await checker.ignoreVersion(release.version)
        if availableUpdate?.id == release.id {
            cancelIPADownload()
            invalidateDownloadedIPA()
            availableUpdate = nil
            updateErrorMessage = nil
            updateStatusMessage = "已忽略版本 v\(release.version)"
            isUpdateSheetPresented = false
            await checker.cleanupDownloadedIPAs()
        }
    }
}
