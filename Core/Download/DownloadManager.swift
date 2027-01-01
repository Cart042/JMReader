import Foundation
import ImageIO
import Network
import SwiftData
import UIKit
import UserNotifications

public struct JMAlbumUpdateCheckResult: Sendable, Equatable, Identifiable {
    public var id: String { albumId }
    public let albumId: String
    public let albumTitle: String
    public let remoteDetail: JMAlbumDetail
    public let newChapters: [JMChapterSummary]

    public var hasUpdates: Bool { !newChapters.isEmpty }

    public init(
        albumId: String,
        albumTitle: String,
        remoteDetail: JMAlbumDetail,
        newChapters: [JMChapterSummary]
    ) {
        self.albumId = albumId
        self.albumTitle = albumTitle
        self.remoteDetail = remoteDetail
        self.newChapters = newChapters
    }
}

public struct JMUpdateCheckSummary: Sendable, Equatable {
    public let results: [JMAlbumUpdateCheckResult]
    public let failedAlbumIds: [String]
    public let totalRequestedCount: Int

    public var succeededCount: Int { results.count }
    public var failedCount: Int { failedAlbumIds.count }
    public var hasFailures: Bool { !failedAlbumIds.isEmpty }

    public init(
        results: [JMAlbumUpdateCheckResult],
        failedAlbumIds: [String],
        totalRequestedCount: Int
    ) {
        self.results = results
        self.failedAlbumIds = failedAlbumIds
        self.totalRequestedCount = totalRequestedCount
    }
}

public enum JMNetworkPathState: Sendable, Equatable {
    case unsatisfied
    case cellularOrExpensive
    case wifi
}

private final class JMNetworkPathMonitorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var monitor: NWPathMonitor?
    private var latestState: JMNetworkPathState?
    private var sequence: UInt64 = 0
    private var onUpdate: (@Sendable (JMNetworkPathState, UInt64) -> Void)?
    private var initialPathWaiters: [UUID: CheckedContinuation<JMNetworkPathState?, Never>] = [:]
    private var cancelledWaiterIds: Set<UUID> = []
    private var isStopped = false
    private let queue = DispatchQueue(
        label: "com.jmcomic.JMReader.download.network_monitor",
        qos: .utility
    )

    init() {
        let pathMonitor = NWPathMonitor()
        self.monitor = pathMonitor
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let state = Self.classify(path)
            self?.handlePathUpdate(state)
        }
        pathMonitor.start(queue: queue)
    }

    func attachHandler(_ handler: @escaping @Sendable (JMNetworkPathState, UInt64) -> Void) -> (state: JMNetworkPathState, sequence: UInt64)? {
        lock.lock()
        defer { lock.unlock() }
        guard !isStopped else { return nil }
        self.onUpdate = handler
        if let latestState {
            return (latestState, sequence)
        }
        return nil
    }

    func currentKnownState() -> (state: JMNetworkPathState, sequence: UInt64)? {
        lock.lock()
        defer { lock.unlock() }
        guard !isStopped, let latestState else { return nil }
        return (latestState, sequence)
    }

    func waitForInitialPath(timeout: Duration = .milliseconds(500)) async -> (state: JMNetworkPathState, sequence: UInt64)? {
        if let known = currentKnownState() {
            return known
        }

        let waiterId = UUID()
        let resolvedState: JMNetworkPathState? = await withTaskGroup(of: JMNetworkPathState?.self) { group in
            group.addTask { [weak self] in
                guard let self else { return nil }
                return await self.registerInitialPathWaiter(id: waiterId)
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            self.cancelInitialPathWaiter(id: waiterId)
            return first
        }
        cleanupWaiterId(waiterId)

        if let known = currentKnownState() {
            return known
        }
        if let resolvedState {
            let currentSeq = currentSequence()
            return (resolvedState, currentSeq)
        }

        if let fallback = currentFallbackPathAndSequence() {
            return (Self.classify(fallback.path), fallback.sequence)
        }
        return nil
    }

    private func currentSequence() -> UInt64 {
        lock.withLock { sequence }
    }

    private func currentFallbackPathAndSequence() -> (path: NWPath, sequence: UInt64)? {
        lock.withLock {
            guard !isStopped, let path = monitor?.currentPath else { return nil }
            return (path, sequence)
        }
    }

    func stop() {
        lock.lock()
        isStopped = true
        let existing = monitor
        monitor = nil
        onUpdate = nil
        let waiters = Array(initialPathWaiters.values)
        initialPathWaiters.removeAll()
        cancelledWaiterIds.removeAll()
        lock.unlock()
        existing?.cancel()
        for waiter in waiters {
            waiter.resume(returning: nil)
        }
    }

    deinit {
        stop()
    }

    private func handlePathUpdate(_ state: JMNetworkPathState) {
        lock.lock()
        guard !isStopped else {
            lock.unlock()
            return
        }
        sequence &+= 1
        let currentSeq = sequence
        latestState = state
        let callback = onUpdate
        let waiters = Array(initialPathWaiters.values)
        initialPathWaiters.removeAll()
        lock.unlock()

        for waiter in waiters {
            waiter.resume(returning: state)
        }
        callback?(state, currentSeq)
    }

    private func registerInitialPathWaiter(id: UUID) async -> JMNetworkPathState? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                lock.lock()
                if isStopped || Task.isCancelled || cancelledWaiterIds.remove(id) != nil {
                    lock.unlock()
                    continuation.resume(returning: nil)
                    return
                }
                if let latestState {
                    lock.unlock()
                    continuation.resume(returning: latestState)
                    return
                }
                initialPathWaiters[id] = continuation
                lock.unlock()
            }
        } onCancel: { [weak self] in
            self?.cancelInitialPathWaiter(id: id)
        }
    }

    private func cancelInitialPathWaiter(id: UUID) {
        lock.lock()
        if let waiter = initialPathWaiters.removeValue(forKey: id) {
            lock.unlock()
            waiter.resume(returning: nil)
            return
        }
        if !isStopped {
            cancelledWaiterIds.insert(id)
        }
        lock.unlock()
    }

    private func cleanupWaiterId(_ id: UUID) {
        lock.lock()
        cancelledWaiterIds.remove(id)
        lock.unlock()
    }

    private static func classify(_ path: NWPath) -> JMNetworkPathState {
        guard path.status == .satisfied else {
            return .unsatisfied
        }
        if path.usesInterfaceType(.cellular) || path.isExpensive {
            return .cellularOrExpensive
        }
        return .wifi
    }
}

@MainActor
private final class JMBackgroundTaskHolder {
    @MainActor
    private final class ActiveAssertion {
        var id: UIBackgroundTaskIdentifier = .invalid
        var isEnded: Bool = false

        func endIfNeeded() {
            guard !isEnded else { return }
            isEnded = true
            let current = id
            id = .invalid
            if current != .invalid {
                UIApplication.shared.endBackgroundTask(current)
            }
        }
    }

    private var activeAssertion: ActiveAssertion?

    nonisolated init() {}

    func beginIfNeeded(name: String, onExpire: @escaping @MainActor () -> Void) {
        guard activeAssertion == nil else { return }
        let assertion = ActiveAssertion()
        activeAssertion = assertion

        let newId = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            // iOS requires endBackgroundTask(_:) to be called synchronously before returning.
            assertion.endIfNeeded()
            if let self, self.activeAssertion === assertion {
                self.activeAssertion = nil
            }
            onExpire()
        }

        if newId == .invalid {
            assertion.isEnded = true
            if activeAssertion === assertion {
                activeAssertion = nil
            }
            return
        }

        assertion.id = newId
        if assertion.isEnded {
            UIApplication.shared.endBackgroundTask(newId)
            assertion.id = .invalid
        }
    }

    func endIfNeeded() {
        guard let assertion = activeAssertion else { return }
        activeAssertion = nil
        assertion.endIfNeeded()
    }
}

public actor DownloadManager {
    public static let defaultMaxConcurrentImages = 4
    public static let minConcurrentImages = 2
    public static let maxConcurrentImagesLimit = 6
    public static let singleImageTimeout: TimeInterval = 25.0
    public static let maxRetriesPerPage = 3
    public static let concurrencyDefaultsKey = "jmreader.download.max_concurrency"
    public static let wifiOnlyDefaultsKey = "jmreader.download.wifi_only"
    public static let completionNotificationDefaultsKey = "jmreader.download.completion_notifications"

    private static let backgroundTaskName = "com.jmcomic.JMReader.download"
    private static let coverDownloadTimeout: TimeInterval = 15.0
    private static let updateCheckMaxConcurrency = 3

    private struct AlbumCompletionNotificationPayload: Sendable {
        let albumId: String
        let albumTitle: String
        let completedChapters: Int
        let failedChapters: Int
    }

    private struct LocalAlbumCheckTarget: Sendable {
        let index: Int
        let albumId: String
        let localTitle: String
        let localChapterNumericIds: Set<String>
    }

    private struct QueuedChapterWork: Sendable {
        let chapterKey: String
        let albumId: String
        let albumTitle: String
        let sanitizedTitle: String
        let chapterId: String
        let chapterTitle: String
        let chapterOrder: Int
        let pageFilenames: [String]
        let scrambleId: Int
    }

    private struct PendingPageJob: Sendable {
        let pageNumber: Int
        let remoteFilename: String
        let destinationURL: URL
    }

    private enum PageDownloadResult: Sendable {
        case success(Int)
        case skipped
        case failure(pageNumber: Int, errorMessage: String)
    }

    private struct EnqueuePersistResult: Sendable {
        let snapshots: [JMChapterDownloadSnapshot]
        let metadata: JMOfflineMetadata
        let hasQueuedWork: Bool
    }

    private struct CompletedChapterCheckTarget: Sendable {
        let chapterKey: String
        let chapterId: String
        let chapterOrder: Int
        let totalPages: Int
        let albumTitle: String
    }

    private struct CoverFetchEntry {
        let id: UUID
        let task: Task<Void, Never>
    }

    private enum UpdateCheckTaskOutcome: Sendable {
        case success(index: Int, result: JMAlbumUpdateCheckResult)
        case failure(index: Int, albumId: String)
    }

    private struct VerifyChapterState: Sendable {
        let existsInStore: Bool
        let albumTitle: String?
        let sanitizedTitle: String
        let chapterOrder: Int
        let totalPages: Int
        let pageFilenames: [String]
        let status: JMDownloadStatus
    }

    private struct VerifyPersistOutcome: Sendable {
        let metadata: JMOfflineMetadata?
        let didMutate: Bool
        let didQueueRepair: Bool
    }

    private struct ToggleFavoriteOutcome: Sendable {
        let isFavorite: Bool
        let deletedOrphanTitle: String?
    }

    private struct DeleteChapterOutcome: Sendable {
        let albumTitle: String?
        let chapterOrder: Int?
        let metadata: JMOfflineMetadata?
        let didDeleteOrphanAlbum: Bool
    }

    private let modelContainer: ModelContainer
    private let apiClient: JMApiClient
    private let domainManager: JMDomainManager
    private let transport: any JMHTTPTransport
    private let documentsURL: URL?
    private let onStateChange: (@Sendable () async -> Void)?
    private let userDefaultsSuiteName: String?
    private let notificationAuthorizationStatusProvider: (@Sendable () async -> UNAuthorizationStatus)?
    private let networkMonitorBox: JMNetworkPathMonitorBox
    private let backgroundTaskHolder = JMBackgroundTaskHolder()

    private var concurrencyLimit: Int
    private var wifiOnlyEnabled: Bool
    private var completionNotificationsEnabled: Bool
    private var currentNetworkPathState: JMNetworkPathState? = nil
    private var lastAppliedSystemPathSequence: UInt64 = 0
    private var isNetworkPathSimulated: Bool = false
    private var wifiGuardEpoch: UInt64 = 0
    private var isReconcilingCellularGuard: Bool = false
    private var cellularGuardWaiters: [CheckedContinuation<Void, Never>] = []

    private var workerTask: Task<Void, Never>?
    private var activeChapterTask: Task<Void, Never>?
    private var activeChapterKey: String?
    private var activeRunId: UInt64 = 0
    private var queueRevision: UInt64 = 0
    private var foregroundGeneration: UInt64 = 0

    private var stateOpRevision: UInt64 = 0
    private var chapterOpRevision: [String: UInt64] = [:]
    private var albumOpRevision: [String: UInt64] = [:]
    private var pausingAlbumRevisions: [String: UInt64] = [:]
    private var activePauseAllRevision: UInt64? = nil

    private var userPausedChapterKeys: Set<String> = []
    private var pausedForCellularKeys: Set<String> = []
    private var pausedForBackgroundExpiration: Set<String> = []
    private var deletedChapterKeys: Set<String> = []
    private var deletedAlbumIds: Set<String> = []
    private var coverFetchTasks: [String: CoverFetchEntry] = [:]
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []

    public init(
        modelContainer: ModelContainer,
        apiClient: JMApiClient = .shared,
        domainManager: JMDomainManager = .shared,
        transport: any JMHTTPTransport = URLSessionHTTPTransport(),
        documentsURL: URL? = nil,
        maxConcurrentImages: Int = DownloadManager.defaultMaxConcurrentImages,
        onStateChange: (@Sendable () async -> Void)? = nil,
        userDefaultsSuiteName: String? = nil,
        notificationAuthorizationStatusProvider: (@Sendable () async -> UNAuthorizationStatus)? = nil
    ) {
        self.modelContainer = modelContainer
        self.apiClient = apiClient
        self.domainManager = domainManager
        self.transport = transport
        self.documentsURL = documentsURL
        self.concurrencyLimit = Self.clampConcurrency(maxConcurrentImages)
        self.onStateChange = onStateChange
        self.userDefaultsSuiteName = userDefaultsSuiteName
        self.notificationAuthorizationStatusProvider = notificationAuthorizationStatusProvider

        let defaults = Self.makeUserDefaults(suiteName: userDefaultsSuiteName)
        self.wifiOnlyEnabled = defaults.bool(forKey: Self.wifiOnlyDefaultsKey)
        self.completionNotificationsEnabled = defaults.bool(forKey: Self.completionNotificationDefaultsKey)

        let monitorBox = JMNetworkPathMonitorBox()
        self.networkMonitorBox = monitorBox
        let initialKnown = monitorBox.currentKnownState()
        let initialSequence = initialKnown?.sequence ?? 0
        self.currentNetworkPathState = initialKnown?.state
        self.lastAppliedSystemPathSequence = initialSequence

        if let attachedInitial = monitorBox.attachHandler({ [weak self] state, sequence in
            guard let self else { return }
            Task {
                await self.applySystemNetworkPath(state: state, sequence: sequence)
            }
        }), attachedInitial.sequence > initialSequence {
            Task { [weak self] in
                await self?.applySystemNetworkPath(
                    state: attachedInitial.state,
                    sequence: attachedInitial.sequence
                )
            }
        }
    }

    deinit {
        networkMonitorBox.stop()
        let holder = backgroundTaskHolder
        Task { @MainActor in
            holder.endIfNeeded()
        }
    }

    // MARK: - Concurrency, Wi-Fi Guard & Notification Settings

    public func maxConcurrentImages() -> Int {
        concurrencyLimit
    }

    public func setMaxConcurrentImages(_ count: Int) {
        let clamped = Self.clampConcurrency(count)
        concurrencyLimit = clamped
        Self.makeUserDefaults(suiteName: userDefaultsSuiteName).set(clamped, forKey: Self.concurrencyDefaultsKey)
    }

    public func isWifiOnlyEnabled() -> Bool {
        wifiOnlyEnabled
    }

    public func setWifiOnlyEnabled(_ enabled: Bool) async {
        wifiOnlyEnabled = enabled
        Self.makeUserDefaults(suiteName: userDefaultsSuiteName).set(enabled, forKey: Self.wifiOnlyDefaultsKey)

        if enabled {
            await ensureInitialNetworkPathResolvedIfNeeded()
        }
        wifiGuardEpoch &+= 1
        await reconcileCellularGuardState()
    }

    public func isPausedForCellular() -> Bool {
        wifiOnlyEnabled && currentNetworkPathState != .wifi && !pausedForCellularKeys.isEmpty
    }

    public func handleNetworkPathChanged(isCellularOrExpensive: Bool) async {
        await handleNetworkPathChanged(state: isCellularOrExpensive ? .cellularOrExpensive : .wifi)
    }

    public func handleNetworkPathChanged(state: JMNetworkPathState) async {
        isNetworkPathSimulated = true
        networkMonitorBox.stop()
        await applyNetworkPath(state: state)
    }

    public func isCompletionNotificationEnabled() async -> Bool {
        guard completionNotificationsEnabled else { return false }
        let status: UNAuthorizationStatus
        if let provider = notificationAuthorizationStatusProvider {
            status = await provider()
        } else {
            status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        }
        if status == .denied {
            completionNotificationsEnabled = false
            Self.makeUserDefaults(suiteName: userDefaultsSuiteName)
                .set(false, forKey: Self.completionNotificationDefaultsKey)
            return false
        }
        return true
    }

    public func setCompletionNotificationEnabled(_ enabled: Bool) async -> Bool {
        let defaults = Self.makeUserDefaults(suiteName: userDefaultsSuiteName)
        guard enabled else {
            completionNotificationsEnabled = false
            defaults.set(false, forKey: Self.completionNotificationDefaultsKey)
            return false
        }

        let granted = await Self.requestNotificationAuthorization()
        completionNotificationsEnabled = granted
        defaults.set(granted, forKey: Self.completionNotificationDefaultsKey)
        return granted
    }

    public func handleReturnToForeground() async {
        foregroundGeneration &+= 1
        guard !pausedForBackgroundExpiration.isEmpty else { return }
        let candidateKeys = pausedForBackgroundExpiration.filter { key in
            !userPausedChapterKeys.contains(key)
                && !deletedChapterKeys.contains(key)
                && !isKeyInDeletedAlbums(key)
        }
        pausedForBackgroundExpiration.removeAll()
        guard !candidateKeys.isEmpty else { return }

        await ensureInitialNetworkPathResolvedIfNeeded()

        if isBlockedByCellularGuard || (wifiOnlyEnabled && currentNetworkPathState == .unsatisfied) {
            pausedForCellularKeys.formUnion(candidateKeys)
            await notifyStateChange()
            return
        }

        await resumeSpecificPausedKeys(candidateKeys)
    }

    private var isBlockedByCellularGuard: Bool {
        wifiOnlyEnabled && currentNetworkPathState == .cellularOrExpensive
    }

    private func ensureInitialNetworkPathResolvedIfNeeded() async {
        guard wifiOnlyEnabled, !isNetworkPathSimulated, currentNetworkPathState == nil else {
            return
        }
        if let known = networkMonitorBox.currentKnownState() {
            if !isNetworkPathSimulated, currentNetworkPathState == nil {
                currentNetworkPathState = known.state
                lastAppliedSystemPathSequence = max(lastAppliedSystemPathSequence, known.sequence)
            }
            return
        }
        if let resolved = await networkMonitorBox.waitForInitialPath() {
            if !isNetworkPathSimulated, currentNetworkPathState == nil {
                currentNetworkPathState = resolved.state
                lastAppliedSystemPathSequence = max(lastAppliedSystemPathSequence, resolved.sequence)
            }
        }
    }

    private func applySystemNetworkPath(state: JMNetworkPathState, sequence: UInt64) async {
        guard !isNetworkPathSimulated, sequence > lastAppliedSystemPathSequence else { return }
        lastAppliedSystemPathSequence = sequence
        await applyNetworkPath(state: state)
    }

    private func applyNetworkPath(state: JMNetworkPathState) async {
        currentNetworkPathState = state
        wifiGuardEpoch &+= 1
        await reconcileCellularGuardState()
    }

    private func reconcileCellularGuardState() async {
        while isReconcilingCellularGuard {
            await withCheckedContinuation { continuation in
                cellularGuardWaiters.append(continuation)
            }
        }

        isReconcilingCellularGuard = true
        defer {
            isReconcilingCellularGuard = false
            let waiters = cellularGuardWaiters
            cellularGuardWaiters.removeAll()
            for waiter in waiters {
                waiter.resume()
            }
        }

        while true {
            let epoch = wifiGuardEpoch
            if isBlockedByCellularGuard {
                await pauseActiveAndQueuedForCellular()
            } else if !wifiOnlyEnabled || currentNetworkPathState == .wifi {
                if !pausedForCellularKeys.isEmpty {
                    await resumeChaptersPausedForCellular()
                }
            }
            // Note: on `.unsatisfied` with `wifiOnlyEnabled == true`, do NOT resume `pausedForCellularKeys`
            // so transient Cellular -> unsatisfied -> Wi-Fi handoffs preserve cellular-paused downloads.
            if wifiGuardEpoch == epoch {
                break
            }
        }
    }

    // MARK: - Queue Lifecycle & Recovery

    public func recoverInterruptedTasks() async {
        await ensureInitialNetworkPathResolvedIfNeeded()
        let currentActiveKey = activeChapterKey
        let result = await onMainContext { context -> (modified: Bool, hasQueued: Bool) in
            let downloadingRaw = JMDownloadStatus.downloading.rawValue
            let queuedRaw = JMDownloadStatus.queued.rawValue

            let downloadingDescriptor = FetchDescriptor<DownloadedChapter>(
                predicate: #Predicate { $0.statusRaw == downloadingRaw }
            )
            let stuckChapters = (try? context.fetch(downloadingDescriptor)) ?? []
            var modified = false
            let now = Date()

            for chapter in stuckChapters where chapter.chapterKey != currentActiveKey {
                chapter.status = .queued
                chapter.updatedAt = now
                modified = true
            }

            if modified {
                try? context.save()
            }

            let queuedDescriptor = FetchDescriptor<DownloadedChapter>(
                predicate: #Predicate { $0.statusRaw == queuedRaw }
            )
            let queuedChapters = (try? context.fetch(queuedDescriptor)) ?? []
            return (modified, !queuedChapters.isEmpty)
        }

        if result.modified {
            await notifyStateChange()
        }

        if result.hasQueued {
            await ensureInitialNetworkPathResolvedIfNeeded()
            if isBlockedByCellularGuard {
                await reconcileCellularGuardState()
            } else {
                queueRevision &+= 1
                ensureProcessingLoopRunning()
            }
        }
    }

    @discardableResult
    public func enqueue(
        album: JMAlbumDetail,
        chapters: [JMChapterSummary]
    ) async throws -> [JMChapterDownloadSnapshot] {
        let cleanAlbumId = Self.normalizeId(album.id)
        guard !cleanAlbumId.isEmpty else {
            throw JMApiError.invalidIdentifier(album.id)
        }
        guard !chapters.isEmpty else {
            return []
        }

        var deduplicatedChapters: [JMChapterSummary] = []
        var seenChapterIds = Set<String>()
        for chapter in chapters {
            let cleanChapterId = Self.normalizeId(chapter.id)
            guard !cleanChapterId.isEmpty, seenChapterIds.insert(cleanChapterId).inserted else {
                continue
            }
            deduplicatedChapters.append(
                JMChapterSummary(id: cleanChapterId, sort: chapter.sort, name: chapter.name)
            )
        }
        guard !deduplicatedChapters.isEmpty else {
            return []
        }

        let opRev = nextOpRevision()
        albumOpRevision[cleanAlbumId] = opRev
        deletedAlbumIds.remove(cleanAlbumId)
        for chapter in deduplicatedChapters {
            let key = DownloadedChapter.makeChapterKey(albumId: cleanAlbumId, chapterId: chapter.id)
            chapterOpRevision[key] = opRev
            userPausedChapterKeys.remove(key)
            pausedForCellularKeys.remove(key)
            pausedForBackgroundExpiration.remove(key)
            deletedChapterKeys.remove(key)
        }

        let docsURL = self.documentsURL
        let resolvedTitle = album.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "JM\(cleanAlbumId)"
            : album.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let safeTitle = JMOfflineLocator.sanitizeTitle(resolvedTitle)
        let authorText = Self.joinedAuthors(album.authors)
        let descriptionText = album.description.trimmingCharacters(in: .whitespacesAndNewlines)
        let tagsList = album.tags
        let totalChaptersCount = max(album.chapters.count, deduplicatedChapters.count)

        // Step 1: Collect lightweight metadata for already-completed chapters on MainActor.
        let completedCheckTargets = await onMainContext { context -> [CompletedChapterCheckTarget] in
            var targets: [CompletedChapterCheckTarget] = []
            for summary in deduplicatedChapters {
                let key = DownloadedChapter.makeChapterKey(albumId: cleanAlbumId, chapterId: summary.id)
                let descriptor = FetchDescriptor<DownloadedChapter>(
                    predicate: #Predicate { $0.chapterKey == key }
                )
                if let existing = try? context.fetch(descriptor).first,
                   existing.status == .completed,
                   existing.totalPages > 0 {
                    targets.append(
                        CompletedChapterCheckTarget(
                            chapterKey: key,
                            chapterId: existing.chapterId,
                            chapterOrder: summary.sort,
                            totalPages: existing.totalPages,
                            albumTitle: resolvedTitle
                        )
                    )
                }
            }
            return targets
        }

        // Step 2: Validate existing local page images OFF MainActor to avoid UI freezes.
        var verifiedCompleteKeys = Set<String>()
        if !completedCheckTargets.isEmpty {
            verifiedCompleteKeys = await Task.detached(priority: .userInitiated) {
                var validKeys = Set<String>()
                for target in completedCheckTargets {
                    let validCount = DownloadManager.countValidLocalPages(
                        albumId: cleanAlbumId,
                        albumTitle: target.albumTitle,
                        chapterOrder: target.chapterOrder,
                        chapterId: target.chapterId,
                        totalPages: target.totalPages,
                        documentsURL: docsURL
                    )
                    if validCount == target.totalPages {
                        validKeys.insert(target.chapterKey)
                    }
                }
                return validKeys
            }.value
        }

        // Abort if the album was deleted while validating local files off-actor.
        guard !deletedAlbumIds.contains(cleanAlbumId) else {
            return []
        }

        let activeChaptersToPersist = deduplicatedChapters.filter { summary in
            let key = DownloadedChapter.makeChapterKey(albumId: cleanAlbumId, chapterId: summary.id)
            return !deletedChapterKeys.contains(key) && isKeyUntouchedSince(opRev, chapterKey: key, albumId: cleanAlbumId)
        }
        guard !activeChaptersToPersist.isEmpty else {
            return []
        }

        let completeKeysSnapshot = verifiedCompleteKeys
        let persisted = try await tryOnMainContext { context -> EnqueuePersistResult in
            let now = Date()
            let albumDescriptor = FetchDescriptor<DownloadedAlbum>(
                predicate: #Predicate { $0.albumId == cleanAlbumId }
            )
            let albumEntity: DownloadedAlbum
            if let existingAlbum = try context.fetch(albumDescriptor).first {
                existingAlbum.title = resolvedTitle
                existingAlbum.sanitizedTitle = safeTitle
                if !authorText.isEmpty {
                    existingAlbum.author = authorText
                }
                if !descriptionText.isEmpty {
                    existingAlbum.albumDescription = descriptionText
                }
                if !tagsList.isEmpty {
                    existingAlbum.tags = tagsList
                }
                existingAlbum.totalChaptersCount = max(existingAlbum.totalChaptersCount, totalChaptersCount)
                existingAlbum.updatedAt = now
                albumEntity = existingAlbum
            } else {
                let createdAlbum = DownloadedAlbum(
                    albumId: cleanAlbumId,
                    title: resolvedTitle,
                    sanitizedTitle: safeTitle,
                    author: authorText,
                    albumDescription: descriptionText,
                    tags: tagsList,
                    totalChaptersCount: totalChaptersCount,
                    isFavorite: false,
                    createdAt: now,
                    updatedAt: now
                )
                context.insert(createdAlbum)
                albumEntity = createdAlbum
            }

            var orderedSnapshots: [JMChapterDownloadSnapshot] = []
            var hasQueuedWork = false

            for summary in activeChaptersToPersist {
                let key = DownloadedChapter.makeChapterKey(albumId: cleanAlbumId, chapterId: summary.id)
                let trimmedChapterName = summary.name.trimmingCharacters(in: .whitespacesAndNewlines)
                let resolvedChapterTitle = trimmedChapterName.isEmpty
                    ? "第 \(summary.sort) 话"
                    : trimmedChapterName

                let chapterDescriptor = FetchDescriptor<DownloadedChapter>(
                    predicate: #Predicate { $0.chapterKey == key }
                )

                let chapterEntity: DownloadedChapter
                if let existingChapter = try context.fetch(chapterDescriptor).first {
                    existingChapter.chapterOrder = summary.sort
                    if !trimmedChapterName.isEmpty {
                        existingChapter.chapterTitle = trimmedChapterName
                    }
                    if existingChapter.album == nil {
                        existingChapter.album = albumEntity
                    }

                    let alreadyCompleteOnDisk = existingChapter.status == .completed
                        && existingChapter.totalPages > 0
                        && completeKeysSnapshot.contains(key)

                    if alreadyCompleteOnDisk {
                        // All pages are already present and valid on disk.
                    } else if existingChapter.status == .downloading {
                        // Currently active in worker loop.
                    } else {
                        existingChapter.status = .queued
                        existingChapter.lastError = nil
                        existingChapter.updatedAt = now
                        hasQueuedWork = true
                    }
                    chapterEntity = existingChapter
                } else {
                    let createdChapter = DownloadedChapter(
                        albumId: cleanAlbumId,
                        chapterId: summary.id,
                        chapterTitle: resolvedChapterTitle,
                        chapterOrder: summary.sort,
                        status: .queued,
                        createdAt: now,
                        updatedAt: now
                    )
                    context.insert(createdChapter)
                    createdChapter.album = albumEntity
                    chapterEntity = createdChapter
                    hasQueuedWork = true
                }

                orderedSnapshots.append(Self.makeSnapshot(from: chapterEntity, albumTitle: albumEntity.title))
            }

            try context.save()

            let metadata = Self.buildMetadata(from: albumEntity)
            return EnqueuePersistResult(
                snapshots: orderedSnapshots,
                metadata: metadata,
                hasQueuedWork: hasQueuedWork
            )
        }

        if !deletedAlbumIds.contains(cleanAlbumId) {
            JMOfflineLocator.ensureComicsRootExists(documentsURL: docsURL)
            _ = try? JMOfflineLocator.saveMetadata(persisted.metadata, documentsURL: docsURL)
        }

        await notifyStateChange()
        await ensureInitialNetworkPathResolvedIfNeeded()

        guard !deletedAlbumIds.contains(cleanAlbumId) else {
            return persisted.snapshots
        }

        let stillHasActiveWork = persisted.hasQueuedWork && activeChaptersToPersist.contains { summary in
            let key = DownloadedChapter.makeChapterKey(albumId: cleanAlbumId, chapterId: summary.id)
            return !deletedChapterKeys.contains(key) && !userPausedChapterKeys.contains(key)
        }

        if isBlockedByCellularGuard {
            if stillHasActiveWork {
                await reconcileCellularGuardState()
            }
        } else {
            scheduleCoverFetchIfNeeded(albumId: cleanAlbumId, albumTitle: resolvedTitle)
            if stillHasActiveWork {
                queueRevision &+= 1
                ensureProcessingLoopRunning()
            }
        }

        return persisted.snapshots
    }

    // MARK: - Pause / Resume / Retry

    public func pauseChapter(albumId: String, chapterId: String) async {
        let cleanAlbumId = Self.normalizeId(albumId)
        let cleanChapterId = Self.normalizeId(chapterId)
        guard !cleanAlbumId.isEmpty, !cleanChapterId.isEmpty else { return }

        let key = DownloadedChapter.makeChapterKey(albumId: cleanAlbumId, chapterId: cleanChapterId)
        let opRev = nextOpRevision()
        chapterOpRevision[key] = opRev
        userPausedChapterKeys.insert(key)
        pausedForCellularKeys.remove(key)
        pausedForBackgroundExpiration.remove(key)

        if activeChapterKey == key {
            activeChapterTask?.cancel()
        }

        let changed = await onMainContext { context -> Bool in
            let descriptor = FetchDescriptor<DownloadedChapter>(
                predicate: #Predicate { $0.chapterKey == key }
            )
            guard let chapter = try? context.fetch(descriptor).first,
                  chapter.status.isActiveOrPending else {
                return false
            }
            chapter.status = .paused
            chapter.updatedAt = Date()
            try? context.save()
            return true
        }

        if isKeyUntouchedSince(opRev, chapterKey: key, albumId: cleanAlbumId),
           activeChapterKey == key {
            activeChapterTask?.cancel()
        }

        if changed {
            await notifyStateChange()
        }
    }

    public func pauseAlbum(albumId: String) async {
        let cleanAlbumId = Self.normalizeId(albumId)
        guard !cleanAlbumId.isEmpty else { return }

        let opRev = nextOpRevision()
        albumOpRevision[cleanAlbumId] = opRev
        pausingAlbumRevisions[cleanAlbumId] = opRev
        defer {
            if pausingAlbumRevisions[cleanAlbumId] == opRev {
                pausingAlbumRevisions.removeValue(forKey: cleanAlbumId)
            }
        }

        removeAlbumKeys(cleanAlbumId, from: &pausedForCellularKeys)
        removeAlbumKeys(cleanAlbumId, from: &pausedForBackgroundExpiration)

        if let activeKey = activeChapterKey,
           Self.albumIdFromChapterKey(activeKey) == cleanAlbumId,
           !deletedChapterKeys.contains(activeKey),
           !deletedAlbumIds.contains(cleanAlbumId) {
            userPausedChapterKeys.insert(activeKey)
            chapterOpRevision[activeKey] = opRev
            activeChapterTask?.cancel()
        }

        let pausedKeys = await onMainContext { context -> [String] in
            let queuedRaw = JMDownloadStatus.queued.rawValue
            let downloadingRaw = JMDownloadStatus.downloading.rawValue
            let descriptor = FetchDescriptor<DownloadedChapter>(
                predicate: #Predicate {
                    $0.albumId == cleanAlbumId && ($0.statusRaw == queuedRaw || $0.statusRaw == downloadingRaw)
                }
            )
            let matches = (try? context.fetch(descriptor)) ?? []
            guard !matches.isEmpty else { return [] }

            let now = Date()
            var keys: [String] = []
            keys.reserveCapacity(matches.count)
            for chapter in matches {
                chapter.status = .paused
                chapter.updatedAt = now
                keys.append(chapter.chapterKey)
            }
            try? context.save()
            return keys
        }

        for key in pausedKeys {
            guard isKeyUntouchedSince(opRev, chapterKey: key, albumId: cleanAlbumId),
                  !deletedChapterKeys.contains(key),
                  !deletedAlbumIds.contains(cleanAlbumId) else {
                continue
            }
            userPausedChapterKeys.insert(key)
        }

        if let activeKey = activeChapterKey,
           Self.albumIdFromChapterKey(activeKey) == cleanAlbumId,
           isKeyUntouchedSince(opRev, chapterKey: activeKey, albumId: cleanAlbumId),
           !deletedChapterKeys.contains(activeKey),
           !deletedAlbumIds.contains(cleanAlbumId) {
            userPausedChapterKeys.insert(activeKey)
            activeChapterTask?.cancel()
        }

        if !pausedKeys.isEmpty {
            await notifyStateChange()
        }
    }

    public func pauseAll() async {
        let opRev = nextOpRevision()
        let previousPauseAllRev = activePauseAllRevision
        activePauseAllRevision = opRev
        defer {
            if activePauseAllRevision == opRev {
                activePauseAllRevision = previousPauseAllRev
            }
        }

        pausedForCellularKeys.removeAll()
        pausedForBackgroundExpiration.removeAll()

        if let activeKey = activeChapterKey {
            let activeAlbumId = Self.albumIdFromChapterKey(activeKey)
            if !deletedChapterKeys.contains(activeKey) && !deletedAlbumIds.contains(activeAlbumId) {
                userPausedChapterKeys.insert(activeKey)
                chapterOpRevision[activeKey] = opRev
                activeChapterTask?.cancel()
            }
        }

        let pausedKeys = await onMainContext { context -> [String] in
            let queuedRaw = JMDownloadStatus.queued.rawValue
            let downloadingRaw = JMDownloadStatus.downloading.rawValue
            let descriptor = FetchDescriptor<DownloadedChapter>(
                predicate: #Predicate { $0.statusRaw == queuedRaw || $0.statusRaw == downloadingRaw }
            )
            let matches = (try? context.fetch(descriptor)) ?? []
            guard !matches.isEmpty else { return [] }

            let now = Date()
            var keys: [String] = []
            keys.reserveCapacity(matches.count)
            for chapter in matches {
                chapter.status = .paused
                chapter.updatedAt = now
                keys.append(chapter.chapterKey)
            }
            try? context.save()
            return keys
        }

        for key in pausedKeys {
            let aid = Self.albumIdFromChapterKey(key)
            guard isKeyUntouchedSince(opRev, chapterKey: key, albumId: aid),
                  !deletedChapterKeys.contains(key),
                  !deletedAlbumIds.contains(aid) else {
                continue
            }
            userPausedChapterKeys.insert(key)
        }

        if let activeKey = activeChapterKey {
            let activeAlbumId = Self.albumIdFromChapterKey(activeKey)
            if isKeyUntouchedSince(opRev, chapterKey: activeKey, albumId: activeAlbumId),
               !deletedChapterKeys.contains(activeKey),
               !deletedAlbumIds.contains(activeAlbumId) {
                userPausedChapterKeys.insert(activeKey)
                activeChapterTask?.cancel()
            }
        }

        if !pausedKeys.isEmpty {
            await notifyStateChange()
        }
    }

    public func resumeChapter(albumId: String, chapterId: String) async {
        let cleanAlbumId = Self.normalizeId(albumId)
        let cleanChapterId = Self.normalizeId(chapterId)
        guard !cleanAlbumId.isEmpty, !cleanChapterId.isEmpty else { return }

        let key = DownloadedChapter.makeChapterKey(albumId: cleanAlbumId, chapterId: cleanChapterId)
        let opRev = nextOpRevision()
        chapterOpRevision[key] = opRev
        userPausedChapterKeys.remove(key)
        pausedForCellularKeys.remove(key)
        pausedForBackgroundExpiration.remove(key)
        deletedChapterKeys.remove(key)
        deletedAlbumIds.remove(cleanAlbumId)

        let result = await onMainContext { context -> (changed: Bool, shouldQueueLoop: Bool) in
            let descriptor = FetchDescriptor<DownloadedChapter>(
                predicate: #Predicate { $0.chapterKey == key }
            )
            guard let chapter = try? context.fetch(descriptor).first else {
                return (false, false)
            }
            if chapter.status == .paused || chapter.status == .partialFailure {
                chapter.status = .queued
                chapter.lastError = nil
                chapter.updatedAt = Date()
                try? context.save()
                return (true, true)
            }
            return (false, chapter.status == .queued)
        }

        if result.changed {
            await notifyStateChange()
        }
        guard result.shouldQueueLoop,
              isKeyUntouchedSince(opRev, chapterKey: key, albumId: cleanAlbumId),
              !isChapterPausedInMemory(key),
              !deletedChapterKeys.contains(key),
              !deletedAlbumIds.contains(cleanAlbumId) else {
            return
        }

        await ensureInitialNetworkPathResolvedIfNeeded()
        guard isKeyUntouchedSince(opRev, chapterKey: key, albumId: cleanAlbumId),
              !isChapterPausedInMemory(key),
              !deletedChapterKeys.contains(key),
              !deletedAlbumIds.contains(cleanAlbumId) else {
            return
        }

        if isBlockedByCellularGuard {
            await reconcileCellularGuardState()
        } else {
            queueRevision &+= 1
            ensureProcessingLoopRunning()
        }
    }

    public func resumeAlbum(albumId: String) async {
        let cleanAlbumId = Self.normalizeId(albumId)
        guard !cleanAlbumId.isEmpty else { return }

        let opRev = nextOpRevision()
        albumOpRevision[cleanAlbumId] = opRev
        deletedAlbumIds.remove(cleanAlbumId)
        removeAlbumKeys(cleanAlbumId, from: &userPausedChapterKeys)
        removeAlbumKeys(cleanAlbumId, from: &pausedForCellularKeys)
        removeAlbumKeys(cleanAlbumId, from: &pausedForBackgroundExpiration)
        removeAlbumKeys(cleanAlbumId, from: &deletedChapterKeys)

        let result = await onMainContext { context -> (resumedKeys: [String], hasQueued: Bool) in
            let descriptor = FetchDescriptor<DownloadedChapter>(
                predicate: #Predicate { $0.albumId == cleanAlbumId }
            )
            let chapters = (try? context.fetch(descriptor)) ?? []
            let now = Date()
            var resumedKeys: [String] = []
            var hasQueued = false

            for chapter in chapters {
                if chapter.status == .paused || chapter.status == .partialFailure {
                    chapter.status = .queued
                    chapter.lastError = nil
                    chapter.updatedAt = now
                    resumedKeys.append(chapter.chapterKey)
                    hasQueued = true
                } else if chapter.status == .queued {
                    resumedKeys.append(chapter.chapterKey)
                    hasQueued = true
                }
            }

            if !resumedKeys.isEmpty {
                try? context.save()
            }
            return (resumedKeys, hasQueued)
        }

        if !result.resumedKeys.isEmpty {
            await notifyStateChange()
        }

        let stillRunnable = result.hasQueued && result.resumedKeys.contains { key in
            isKeyUntouchedSince(opRev, chapterKey: key, albumId: cleanAlbumId)
                && !isChapterPausedInMemory(key)
                && !deletedChapterKeys.contains(key)
                && !deletedAlbumIds.contains(cleanAlbumId)
        }
        guard stillRunnable else { return }

        await ensureInitialNetworkPathResolvedIfNeeded()
        if isBlockedByCellularGuard {
            await reconcileCellularGuardState()
        } else {
            queueRevision &+= 1
            ensureProcessingLoopRunning()
        }
    }

    public func resumeAll() async {
        let opRev = nextOpRevision()
        userPausedChapterKeys.removeAll()
        pausedForCellularKeys.removeAll()
        pausedForBackgroundExpiration.removeAll()

        let excludedDeletedKeys = deletedChapterKeys
        let excludedDeletedAlbums = deletedAlbumIds

        let result = await onMainContext { context -> (resumedKeys: [String], hasQueued: Bool) in
            let pausedRaw = JMDownloadStatus.paused.rawValue
            let partialRaw = JMDownloadStatus.partialFailure.rawValue
            let queuedRaw = JMDownloadStatus.queued.rawValue
            let descriptor = FetchDescriptor<DownloadedChapter>(
                predicate: #Predicate {
                    $0.statusRaw == pausedRaw || $0.statusRaw == partialRaw || $0.statusRaw == queuedRaw
                }
            )
            let chapters = (try? context.fetch(descriptor)) ?? []
            let now = Date()
            var resumedKeys: [String] = []
            var changed = false

            for chapter in chapters {
                guard !excludedDeletedKeys.contains(chapter.chapterKey),
                      !excludedDeletedAlbums.contains(chapter.albumId) else {
                    continue
                }
                if chapter.status == .paused || chapter.status == .partialFailure {
                    chapter.status = .queued
                    chapter.lastError = nil
                    chapter.updatedAt = now
                    changed = true
                }
                resumedKeys.append(chapter.chapterKey)
            }

            if changed {
                try? context.save()
            }
            return (resumedKeys, !resumedKeys.isEmpty)
        }

        if !result.resumedKeys.isEmpty {
            await notifyStateChange()
        }

        let stillRunnable = result.hasQueued && result.resumedKeys.contains { key in
            let aid = Self.albumIdFromChapterKey(key)
            return isKeyUntouchedSince(opRev, chapterKey: key, albumId: aid)
                && !isChapterPausedInMemory(key)
                && !deletedChapterKeys.contains(key)
                && !deletedAlbumIds.contains(aid)
        }
        guard stillRunnable else { return }

        await ensureInitialNetworkPathResolvedIfNeeded()
        if isBlockedByCellularGuard {
            await reconcileCellularGuardState()
        } else {
            queueRevision &+= 1
            ensureProcessingLoopRunning()
        }
    }

    public func retryFailedPages(albumId: String, chapterId: String) async {
        let cleanAlbumId = Self.normalizeId(albumId)
        let cleanChapterId = Self.normalizeId(chapterId)
        guard !cleanAlbumId.isEmpty, !cleanChapterId.isEmpty else { return }

        let key = DownloadedChapter.makeChapterKey(albumId: cleanAlbumId, chapterId: cleanChapterId)
        let opRev = nextOpRevision()
        chapterOpRevision[key] = opRev
        userPausedChapterKeys.remove(key)
        pausedForCellularKeys.remove(key)
        pausedForBackgroundExpiration.remove(key)
        deletedChapterKeys.remove(key)
        deletedAlbumIds.remove(cleanAlbumId)

        let result = await onMainContext { context -> (changed: Bool, shouldQueueLoop: Bool) in
            let descriptor = FetchDescriptor<DownloadedChapter>(
                predicate: #Predicate { $0.chapterKey == key }
            )
            guard let chapter = try? context.fetch(descriptor).first else {
                return (false, false)
            }
            if chapter.status == .downloading {
                return (false, false)
            }
            chapter.status = .queued
            chapter.lastError = nil
            chapter.updatedAt = Date()
            try? context.save()
            return (true, true)
        }

        if result.changed {
            await notifyStateChange()
        }
        guard result.shouldQueueLoop,
              isKeyUntouchedSince(opRev, chapterKey: key, albumId: cleanAlbumId),
              !isChapterPausedInMemory(key),
              !deletedChapterKeys.contains(key),
              !deletedAlbumIds.contains(cleanAlbumId) else {
            return
        }

        await ensureInitialNetworkPathResolvedIfNeeded()
        if isBlockedByCellularGuard {
            await reconcileCellularGuardState()
        } else {
            queueRevision &+= 1
            ensureProcessingLoopRunning()
        }
    }

    // MARK: - Integrity Verification & Incremental Repair

    public func verifyChapterIntegrity(
        albumId: String,
        chapterId: String,
        autoRepair: Bool = false
    ) async throws -> JMChapterIntegrityReport {
        let cleanAlbumId = Self.normalizeId(albumId)
        let cleanChapterId = Self.normalizeId(chapterId)
        guard !cleanAlbumId.isEmpty else {
            throw JMApiError.invalidIdentifier(albumId)
        }
        guard !cleanChapterId.isEmpty else {
            throw JMApiError.invalidIdentifier(chapterId)
        }

        let docsURL = self.documentsURL
        let key = DownloadedChapter.makeChapterKey(albumId: cleanAlbumId, chapterId: cleanChapterId)

        var state = await onMainContext { context -> VerifyChapterState in
            let descriptor = FetchDescriptor<DownloadedChapter>(
                predicate: #Predicate { $0.chapterKey == key }
            )
            if let chapter = try? context.fetch(descriptor).first {
                return VerifyChapterState(
                    existsInStore: true,
                    albumTitle: chapter.album?.title,
                    sanitizedTitle: chapter.album?.sanitizedTitle ?? "Untitled",
                    chapterOrder: chapter.chapterOrder,
                    totalPages: max(chapter.totalPages, chapter.pageFilenames.count),
                    pageFilenames: chapter.pageFilenames,
                    status: chapter.status
                )
            }

            let albumDescriptor = FetchDescriptor<DownloadedAlbum>(
                predicate: #Predicate { $0.albumId == cleanAlbumId }
            )
            let album = try? context.fetch(albumDescriptor).first
            return VerifyChapterState(
                existsInStore: false,
                albumTitle: album?.title,
                sanitizedTitle: album?.sanitizedTitle ?? "Untitled",
                chapterOrder: 1,
                totalPages: 0,
                pageFilenames: [],
                status: .queued
            )
        }

        // Fall back to metadata.json if SwiftData does not have pageCount yet.
        if state.totalPages == 0,
           let metadata = JMOfflineLocator.loadMetadata(
               albumId: cleanAlbumId,
               albumTitle: state.albumTitle,
               documentsURL: docsURL
           ),
           let metaChapter = metadata.chapters.first(where: { Self.normalizeId($0.chapterId) == cleanChapterId }) {
            state = VerifyChapterState(
                existsInStore: state.existsInStore,
                albumTitle: state.albumTitle ?? metadata.title,
                sanitizedTitle: metadata.sanitizedTitle,
                chapterOrder: metaChapter.chapterOrder,
                totalPages: metaChapter.pageCount,
                pageFilenames: state.pageFilenames,
                status: state.status
            )
        }

        // If page count is still unknown, attempt fetching remote chapter manifest.
        var fetchedFilenames: [String]?
        var fetchedScrambleId: Int?
        if state.totalPages == 0 {
            if let remoteChapter = try? await apiClient.fetchChapter(id: cleanChapterId),
               !remoteChapter.images.isEmpty {
                fetchedFilenames = remoteChapter.images
                fetchedScrambleId = (try? await apiClient.fetchScrambleId(photoId: cleanChapterId))
                    ?? JMConstants.defaultScrambleId
                state = VerifyChapterState(
                    existsInStore: state.existsInStore,
                    albumTitle: state.albumTitle,
                    sanitizedTitle: state.sanitizedTitle,
                    chapterOrder: state.chapterOrder,
                    totalPages: remoteChapter.images.count,
                    pageFilenames: remoteChapter.images,
                    status: state.status
                )
            }
        }

        let titleHint: String? = {
            if let title = state.albumTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
                return title
            }
            return nil
        }()

        let chapterDir = JMOfflineLocator.chapterDirectoryURL(
            albumId: cleanAlbumId,
            albumTitle: titleHint,
            chapterSort: state.chapterOrder,
            photoId: cleanChapterId,
            documentsURL: docsURL
        )

        var validPages = 0
        var missingPages: [Int] = []
        var corruptedPages: [Int] = []
        let fileManager = FileManager.default

        if state.totalPages > 0 {
            for pageNumber in 1...state.totalPages {
                guard let chapterDir else {
                    missingPages.append(pageNumber)
                    continue
                }
                let pageURL = chapterDir.appendingPathComponent(
                    String(format: "%05d.jpg", pageNumber),
                    isDirectory: false
                )
                if !fileManager.fileExists(atPath: pageURL.path) {
                    missingPages.append(pageNumber)
                } else if JMOfflineLocator.isValidLocalImageFile(at: pageURL) {
                    validPages += 1
                } else {
                    corruptedPages.append(pageNumber)
                }
            }
        }

        let report = JMChapterIntegrityReport(
            albumId: cleanAlbumId,
            chapterId: cleanChapterId,
            chapterOrder: state.chapterOrder,
            totalPages: state.totalPages,
            validPages: validPages,
            missingPageNumbers: missingPages,
            corruptedPageNumbers: corruptedPages
        )

        let dirByteSize = chapterDir.map { JMOfflineLocator.directoryByteSize(at: $0) } ?? 0
        var didQueueRepair = false

        if state.existsInStore,
           !deletedChapterKeys.contains(key),
           !deletedAlbumIds.contains(cleanAlbumId) {
            let newFilenames = fetchedFilenames
            let newScrambleId = fetchedScrambleId

            let outcome = await onMainContext { context -> VerifyPersistOutcome in
                let descriptor = FetchDescriptor<DownloadedChapter>(
                    predicate: #Predicate { $0.chapterKey == key }
                )
                guard let chapter = try? context.fetch(descriptor).first else {
                    return VerifyPersistOutcome(metadata: nil, didMutate: false, didQueueRepair: false)
                }
                // Never overwrite live download progress or state if download started concurrently.
                if chapter.status == .downloading {
                    return VerifyPersistOutcome(metadata: nil, didMutate: false, didQueueRepair: false)
                }

                if let newFilenames, chapter.pageFilenames.isEmpty {
                    chapter.pageFilenames = newFilenames
                    chapter.totalPages = newFilenames.count
                }
                if let newScrambleId {
                    chapter.scrambleId = newScrambleId
                }

                chapter.completedPages = report.validPages
                chapter.failedPageNumbers = report.issuePageNumbers
                chapter.byteSize = dirByteSize
                chapter.updatedAt = Date()

                let queuedRepair: Bool
                if report.isHealthy {
                    chapter.status = .completed
                    chapter.lastError = nil
                    queuedRepair = false
                } else if autoRepair {
                    chapter.status = .queued
                    chapter.lastError = nil
                    queuedRepair = true
                } else {
                    if chapter.status == .completed {
                        chapter.status = .partialFailure
                        chapter.lastError = "检测到缺失或损坏页面"
                    }
                    queuedRepair = false
                }

                try? context.save()
                let metadata = chapter.album.map { Self.buildMetadata(from: $0) }
                return VerifyPersistOutcome(metadata: metadata, didMutate: true, didQueueRepair: queuedRepair)
            }

            if outcome.didMutate,
               let updatedMetadata = outcome.metadata,
               !deletedAlbumIds.contains(cleanAlbumId),
               !deletedChapterKeys.contains(key) {
                _ = try? JMOfflineLocator.saveMetadata(updatedMetadata, documentsURL: docsURL)
            }
            if outcome.didMutate {
                await notifyStateChange()
            }
            didQueueRepair = outcome.didQueueRepair
        }

        if didQueueRepair,
           !deletedChapterKeys.contains(key),
           !deletedAlbumIds.contains(cleanAlbumId) {
            let repairRev = nextOpRevision()
            chapterOpRevision[key] = repairRev
            userPausedChapterKeys.remove(key)
            pausedForCellularKeys.remove(key)
            pausedForBackgroundExpiration.remove(key)

            await ensureInitialNetworkPathResolvedIfNeeded()
            if !deletedChapterKeys.contains(key) && !deletedAlbumIds.contains(cleanAlbumId) {
                if isBlockedByCellularGuard {
                    await reconcileCellularGuardState()
                } else {
                    queueRevision &+= 1
                    ensureProcessingLoopRunning()
                }
            }
        }

        return report
    }

    public func verifyAlbumIntegrity(
        albumId: String,
        autoRepair: Bool = false
    ) async throws -> JMAlbumIntegrityReport {
        let cleanAlbumId = Self.normalizeId(albumId)
        guard !cleanAlbumId.isEmpty else {
            throw JMApiError.invalidIdentifier(albumId)
        }

        let docsURL = self.documentsURL
        var chapterIds = await onMainContext { context -> [String] in
            let descriptor = FetchDescriptor<DownloadedChapter>(
                predicate: #Predicate { $0.albumId == cleanAlbumId },
                sortBy: [
                    SortDescriptor(\DownloadedChapter.chapterOrder, order: .forward),
                    SortDescriptor(\DownloadedChapter.chapterId, order: .forward)
                ]
            )
            let chapters = (try? context.fetch(descriptor)) ?? []
            return chapters.map(\.chapterId)
        }

        if chapterIds.isEmpty,
           let metadata = JMOfflineLocator.loadMetadata(albumId: cleanAlbumId, albumTitle: nil, documentsURL: docsURL) {
            chapterIds = metadata.chapters
                .sorted { lhs, rhs in
                    if lhs.chapterOrder != rhs.chapterOrder {
                        return lhs.chapterOrder < rhs.chapterOrder
                    }
                    return lhs.chapterId < rhs.chapterId
                }
                .map(\.chapterId)
        }

        var reports: [JMChapterIntegrityReport] = []
        reports.reserveCapacity(chapterIds.count)
        for chapterId in chapterIds {
            let chapterReport = try await verifyChapterIntegrity(
                albumId: cleanAlbumId,
                chapterId: chapterId,
                autoRepair: autoRepair
            )
            reports.append(chapterReport)
        }

        return JMAlbumIntegrityReport(albumId: cleanAlbumId, chapterReports: reports)
    }

    // MARK: - Favorites & Deletion

    public func toggleFavorite(album: JMAlbumDetail) async throws -> Bool {
        let cleanAlbumId = Self.normalizeId(album.id)
        guard !cleanAlbumId.isEmpty else {
            throw JMApiError.invalidIdentifier(album.id)
        }

        let resolvedTitle = album.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "JM\(cleanAlbumId)"
            : album.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let safeTitle = JMOfflineLocator.sanitizeTitle(resolvedTitle)
        let authorText = Self.joinedAuthors(album.authors)
        let descriptionText = album.description.trimmingCharacters(in: .whitespacesAndNewlines)
        let tagsList = album.tags
        let chaptersCount = album.chapters.count

        let outcome = try await tryOnMainContext { context -> ToggleFavoriteOutcome in
            let now = Date()
            let descriptor = FetchDescriptor<DownloadedAlbum>(
                predicate: #Predicate { $0.albumId == cleanAlbumId }
            )
            if let existing = try context.fetch(descriptor).first {
                existing.isFavorite.toggle()
                if !existing.isFavorite {
                    let chapterDescriptor = FetchDescriptor<DownloadedChapter>(
                        predicate: #Predicate { $0.albumId == cleanAlbumId }
                    )
                    let remainingChapters = (try? context.fetch(chapterDescriptor)) ?? []
                    if existing.chapters.isEmpty && remainingChapters.isEmpty {
                        let orphanTitle = existing.title
                        context.delete(existing)
                        try context.save()
                        return ToggleFavoriteOutcome(isFavorite: false, deletedOrphanTitle: orphanTitle)
                    }
                }
                if existing.title.isEmpty || existing.title == "JM\(cleanAlbumId)" {
                    existing.title = resolvedTitle
                    existing.sanitizedTitle = safeTitle
                }
                if existing.author.isEmpty && !authorText.isEmpty {
                    existing.author = authorText
                }
                if existing.albumDescription.isEmpty && !descriptionText.isEmpty {
                    existing.albumDescription = descriptionText
                }
                if existing.tags.isEmpty && !tagsList.isEmpty {
                    existing.tags = tagsList
                }
                if existing.totalChaptersCount == 0 && chaptersCount > 0 {
                    existing.totalChaptersCount = chaptersCount
                }
                existing.updatedAt = now
                try context.save()
                return ToggleFavoriteOutcome(isFavorite: existing.isFavorite, deletedOrphanTitle: nil)
            } else {
                let created = DownloadedAlbum(
                    albumId: cleanAlbumId,
                    title: resolvedTitle,
                    sanitizedTitle: safeTitle,
                    author: authorText,
                    albumDescription: descriptionText,
                    tags: tagsList,
                    totalChaptersCount: chaptersCount,
                    isFavorite: true,
                    createdAt: now,
                    updatedAt: now
                )
                context.insert(created)
                try context.save()
                return ToggleFavoriteOutcome(isFavorite: true, deletedOrphanTitle: nil)
            }
        }

        if outcome.isFavorite {
            deletedAlbumIds.remove(cleanAlbumId)
        } else if let orphanTitle = outcome.deletedOrphanTitle {
            try await cleanupOrphanAlbumArtifacts(albumId: cleanAlbumId, storedTitle: orphanTitle)
        }

        await notifyStateChange()
        return outcome.isFavorite
    }

    public func isFavorite(albumId: String) async -> Bool {
        let cleanAlbumId = Self.normalizeId(albumId)
        guard !cleanAlbumId.isEmpty else { return false }

        return await onMainContext { context -> Bool in
            let descriptor = FetchDescriptor<DownloadedAlbum>(
                predicate: #Predicate { $0.albumId == cleanAlbumId }
            )
            return (try? context.fetch(descriptor).first?.isFavorite) ?? false
        }
    }

    public func deleteChapter(albumId: String, chapterId: String) async throws {
        let cleanAlbumId = Self.normalizeId(albumId)
        let cleanChapterId = Self.normalizeId(chapterId)
        guard !cleanAlbumId.isEmpty else {
            throw JMApiError.invalidIdentifier(albumId)
        }
        guard !cleanChapterId.isEmpty else {
            throw JMApiError.invalidIdentifier(chapterId)
        }

        let key = DownloadedChapter.makeChapterKey(albumId: cleanAlbumId, chapterId: cleanChapterId)
        let opRev = nextOpRevision()
        chapterOpRevision[key] = opRev
        deletedChapterKeys.insert(key)
        userPausedChapterKeys.remove(key)
        pausedForCellularKeys.remove(key)
        pausedForBackgroundExpiration.remove(key)

        let activeTaskToAwait: Task<Void, Never>?
        if activeChapterKey == key, let task = activeChapterTask {
            task.cancel()
            activeTaskToAwait = task
        } else {
            activeTaskToAwait = nil
        }

        // Wait for the cancelled chapter task (and all child page writes) to finish before deleting disk files.
        if let activeTaskToAwait {
            await activeTaskToAwait.value
        }

        guard deletedChapterKeys.contains(key) else {
            return
        }

        let docsURL = self.documentsURL
        let deletionInfo = try await tryOnMainContext { context -> DeleteChapterOutcome in
            let descriptor = FetchDescriptor<DownloadedChapter>(
                predicate: #Predicate { $0.chapterKey == key }
            )
            let chapter = try context.fetch(descriptor).first
            let albumTitle = chapter?.album?.title
            let chapterOrder = chapter?.chapterOrder

            let parentAlbum: DownloadedAlbum?
            if let directParent = chapter?.album {
                parentAlbum = directParent
            } else {
                let albumDescriptor = FetchDescriptor<DownloadedAlbum>(
                    predicate: #Predicate { $0.albumId == cleanAlbumId }
                )
                parentAlbum = try context.fetch(albumDescriptor).first
            }

            if let chapter {
                if let parentAlbum {
                    parentAlbum.chapters.removeAll { $0.chapterKey == key }
                    parentAlbum.updatedAt = Date()
                }
                context.delete(chapter)
            }

            let remainingDescriptor = FetchDescriptor<DownloadedChapter>(
                predicate: #Predicate { $0.albumId == cleanAlbumId }
            )
            let remainingChapters = ((try? context.fetch(remainingDescriptor)) ?? [])
                .filter { $0.chapterKey != key }

            var didDeleteOrphanAlbum = false
            var updatedMetadata: JMOfflineMetadata? = nil
            if let parentAlbum {
                if remainingChapters.isEmpty && !parentAlbum.isFavorite {
                    context.delete(parentAlbum)
                    didDeleteOrphanAlbum = true
                } else {
                    updatedMetadata = Self.buildMetadata(from: parentAlbum)
                }
            }

            try context.save()
            return DeleteChapterOutcome(
                albumTitle: albumTitle ?? parentAlbum?.title,
                chapterOrder: chapterOrder,
                metadata: updatedMetadata,
                didDeleteOrphanAlbum: didDeleteOrphanAlbum
            )
        }

        if deletionInfo.didDeleteOrphanAlbum {
            try await cleanupOrphanAlbumArtifacts(
                albumId: cleanAlbumId,
                storedTitle: deletionInfo.albumTitle
            )
        } else {
            let fileManager = FileManager.default
            if let chapterDir = JMOfflineLocator.chapterDirectoryURL(
                albumId: cleanAlbumId,
                albumTitle: deletionInfo.albumTitle,
                chapterSort: deletionInfo.chapterOrder ?? 1,
                photoId: cleanChapterId,
                documentsURL: docsURL
            ), fileManager.fileExists(atPath: chapterDir.path) {
                try fileManager.removeItem(at: chapterDir)
            }

            if let metadata = deletionInfo.metadata,
               !deletedAlbumIds.contains(cleanAlbumId),
               let albumDir = JMOfflineLocator.albumDirectoryURL(
                   albumId: cleanAlbumId,
                   albumTitle: deletionInfo.albumTitle,
                   documentsURL: docsURL
               ),
               fileManager.fileExists(atPath: albumDir.path) {
                _ = try? JMOfflineLocator.saveMetadata(metadata, documentsURL: docsURL)
            }
        }

        resumeIdleWaitersIfIdle()
        await notifyStateChange()
    }

    public func deleteAlbum(albumId: String) async throws {
        let cleanAlbumId = Self.normalizeId(albumId)
        guard !cleanAlbumId.isEmpty else {
            throw JMApiError.invalidIdentifier(albumId)
        }
        try await deleteAlbums(albumIds: [cleanAlbumId])
    }

    public func deleteAlbums(albumIds: [String]) async throws {
        var seen = Set<String>()
        var cleanIds: [String] = []
        cleanIds.reserveCapacity(albumIds.count)
        for rawId in albumIds {
            let cleanId = Self.normalizeId(rawId)
            guard !cleanId.isEmpty, seen.insert(cleanId).inserted else { continue }
            cleanIds.append(cleanId)
        }
        guard !cleanIds.isEmpty else { return }

        let opRev = nextOpRevision()
        let targetIdSet = Set(cleanIds)
        var tasksToAwait: [Task<Void, Never>] = []

        for cleanId in cleanIds {
            albumOpRevision[cleanId] = opRev
            deletedAlbumIds.insert(cleanId)
            removeAlbumKeys(cleanId, from: &userPausedChapterKeys)
            removeAlbumKeys(cleanId, from: &pausedForCellularKeys)
            removeAlbumKeys(cleanId, from: &pausedForBackgroundExpiration)
            if let coverEntry = coverFetchTasks.removeValue(forKey: cleanId) {
                coverEntry.task.cancel()
                tasksToAwait.append(coverEntry.task)
            }
        }

        if let activeKey = activeChapterKey,
           targetIdSet.contains(Self.albumIdFromChapterKey(activeKey)) {
            chapterOpRevision[activeKey] = opRev
            deletedChapterKeys.insert(activeKey)
            if let task = activeChapterTask {
                task.cancel()
                tasksToAwait.append(task)
            }
        }

        // Await all cancelled cover/page tasks before removing files so in-flight writes cannot resurrect folders.
        for task in tasksToAwait {
            await task.value
        }

        let stillDeletedIds = cleanIds.filter { deletedAlbumIds.contains($0) }
        guard !stillDeletedIds.isEmpty else {
            resumeIdleWaitersIfIdle()
            return
        }

        let docsURL = self.documentsURL
        let storedTitlesByAlbumId = try await tryOnMainContext { context -> [String: String] in
            var titles: [String: String] = [:]
            for cleanAlbumId in stillDeletedIds {
                let albumDescriptor = FetchDescriptor<DownloadedAlbum>(
                    predicate: #Predicate { $0.albumId == cleanAlbumId }
                )
                let album = try context.fetch(albumDescriptor).first
                if let title = album?.title {
                    titles[cleanAlbumId] = title
                }

                if let album {
                    for chapter in album.chapters {
                        context.delete(chapter)
                    }
                    context.delete(album)
                }

                // Clean up any orphaned chapter rows for this albumId as well.
                let chapterDescriptor = FetchDescriptor<DownloadedChapter>(
                    predicate: #Predicate { $0.albumId == cleanAlbumId }
                )
                let strayChapters = try context.fetch(chapterDescriptor)
                for chapter in strayChapters {
                    context.delete(chapter)
                }
            }

            try context.save()
            return titles
        }

        let fileManager = FileManager.default
        for cleanAlbumId in stillDeletedIds where deletedAlbumIds.contains(cleanAlbumId) {
            var dirsToDelete = JMOfflineLocator.allAlbumDirectoryURLs(albumId: cleanAlbumId, documentsURL: docsURL)
            if let exactDir = JMOfflineLocator.albumDirectoryURL(
                albumId: cleanAlbumId,
                albumTitle: storedTitlesByAlbumId[cleanAlbumId],
                documentsURL: docsURL
            ), !dirsToDelete.contains(where: { $0.standardizedFileURL == exactDir.standardizedFileURL }) {
                dirsToDelete.append(exactDir)
            }

            for dir in dirsToDelete where fileManager.fileExists(atPath: dir.path) {
                try fileManager.removeItem(at: dir)
            }
        }

        await MainActor.run {
            JMOfflineCoverCacheTracker.shared.notifyCoversInvalidated(albumIds: stillDeletedIds)
        }

        resumeIdleWaitersIfIdle()
        await notifyStateChange()
    }

    private func cleanupOrphanAlbumArtifacts(albumId: String, storedTitle: String?) async throws {
        let opRev = nextOpRevision()
        albumOpRevision[albumId] = opRev
        deletedAlbumIds.insert(albumId)
        removeAlbumKeys(albumId, from: &userPausedChapterKeys)
        removeAlbumKeys(albumId, from: &pausedForCellularKeys)
        removeAlbumKeys(albumId, from: &pausedForBackgroundExpiration)

        if let coverEntry = coverFetchTasks.removeValue(forKey: albumId) {
            coverEntry.task.cancel()
            await coverEntry.task.value
        }

        guard deletedAlbumIds.contains(albumId) else { return }

        let docsURL = self.documentsURL
        let fileManager = FileManager.default
        var dirsToDelete = JMOfflineLocator.allAlbumDirectoryURLs(albumId: albumId, documentsURL: docsURL)
        if let exactDir = JMOfflineLocator.albumDirectoryURL(
            albumId: albumId,
            albumTitle: storedTitle,
            documentsURL: docsURL
        ), !dirsToDelete.contains(where: { $0.standardizedFileURL == exactDir.standardizedFileURL }) {
            dirsToDelete.append(exactDir)
        }

        for dir in dirsToDelete where fileManager.fileExists(atPath: dir.path) {
            try fileManager.removeItem(at: dir)
        }

        await MainActor.run {
            JMOfflineCoverCacheTracker.shared.notifyCoverUpdated(albumId: albumId)
        }
    }

    // MARK: - Ongoing-Series Update Check

    public func checkForNewChapters(albumIds: [String]) async -> [JMAlbumUpdateCheckResult] {
        await checkForNewChaptersSummary(albumIds: albumIds).results
    }

    public func checkForNewChaptersSummary(albumIds: [String]) async -> JMUpdateCheckSummary {
        var seen = Set<String>()
        var cleanIds: [String] = []
        cleanIds.reserveCapacity(albumIds.count)
        for rawId in albumIds {
            let cleanId = Self.normalizeId(rawId)
            guard !cleanId.isEmpty, seen.insert(cleanId).inserted else { continue }
            cleanIds.append(cleanId)
        }
        guard !cleanIds.isEmpty else {
            return JMUpdateCheckSummary(results: [], failedAlbumIds: [], totalRequestedCount: 0)
        }

        let targets = await onMainContext { context -> [LocalAlbumCheckTarget] in
            var items: [LocalAlbumCheckTarget] = []
            items.reserveCapacity(cleanIds.count)

            for (index, cleanAlbumId) in cleanIds.enumerated() {
                let albumDescriptor = FetchDescriptor<DownloadedAlbum>(
                    predicate: #Predicate { $0.albumId == cleanAlbumId }
                )
                let album = try? context.fetch(albumDescriptor).first

                let chapterDescriptor = FetchDescriptor<DownloadedChapter>(
                    predicate: #Predicate { $0.albumId == cleanAlbumId }
                )
                let chapters = (try? context.fetch(chapterDescriptor)) ?? []

                var localIds = Set<String>()
                for chapter in chapters {
                    let numericId = Self.normalizedNumericId(chapter.chapterId)
                    if !numericId.isEmpty {
                        localIds.insert(numericId)
                    }
                }
                if let album {
                    for chapter in album.chapters {
                        let numericId = Self.normalizedNumericId(chapter.chapterId)
                        if !numericId.isEmpty {
                            localIds.insert(numericId)
                        }
                    }
                }

                let title = album?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                items.append(
                    LocalAlbumCheckTarget(
                        index: index,
                        albumId: cleanAlbumId,
                        localTitle: title.isEmpty ? "JM\(cleanAlbumId)" : title,
                        localChapterNumericIds: localIds
                    )
                )
            }
            return items
        }

        let apiClient = self.apiClient
        let maxConcurrency = min(Self.updateCheckMaxConcurrency, targets.count)

        let outcomes: [UpdateCheckTaskOutcome] = await withTaskGroup(
            of: UpdateCheckTaskOutcome.self
        ) { group in
            var nextIndex = 0

            func enqueueTarget(_ target: LocalAlbumCheckTarget) {
                group.addTask {
                    guard let remoteDetail = try? await apiClient.fetchAlbum(id: target.albumId) else {
                        return .failure(index: target.index, albumId: target.albumId)
                    }

                    var seenRemoteNumericIds = Set<String>()
                    var newChapters: [JMChapterSummary] = []
                    for remoteChapter in remoteDetail.chapters {
                        let numericId = Self.normalizedNumericId(remoteChapter.id)
                        guard !numericId.isEmpty,
                              seenRemoteNumericIds.insert(numericId).inserted,
                              !target.localChapterNumericIds.contains(numericId) else {
                            continue
                        }
                        newChapters.append(remoteChapter)
                    }
                    newChapters.sort { lhs, rhs in
                        if lhs.sort != rhs.sort {
                            return lhs.sort < rhs.sort
                        }
                        return lhs.id < rhs.id
                    }

                    let remoteName = remoteDetail.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    let resolvedTitle = remoteName.isEmpty ? target.localTitle : remoteName

                    let result = JMAlbumUpdateCheckResult(
                        albumId: target.albumId,
                        albumTitle: resolvedTitle,
                        remoteDetail: remoteDetail,
                        newChapters: newChapters
                    )
                    return .success(index: target.index, result: result)
                }
            }

            while nextIndex < maxConcurrency {
                enqueueTarget(targets[nextIndex])
                nextIndex += 1
            }

            var collected: [UpdateCheckTaskOutcome] = []
            collected.reserveCapacity(targets.count)
            while let item = await group.next() {
                collected.append(item)
                if nextIndex < targets.count {
                    enqueueTarget(targets[nextIndex])
                    nextIndex += 1
                }
            }
            return collected
        }

        var indexedResults: [(Int, JMAlbumUpdateCheckResult)] = []
        var indexedFailures: [(Int, String)] = []
        for outcome in outcomes {
            switch outcome {
            case let .success(index, result):
                indexedResults.append((index, result))
            case let .failure(index, albumId):
                indexedFailures.append((index, albumId))
            }
        }

        return JMUpdateCheckSummary(
            results: indexedResults.sorted { $0.0 < $1.0 }.map(\.1),
            failedAlbumIds: indexedFailures.sorted { $0.0 < $1.0 }.map(\.1),
            totalRequestedCount: targets.count
        )
    }

    // MARK: - Queries & Idle Synchronization

    public func snapshots() async -> [JMChapterDownloadSnapshot] {
        await onMainContext { context in
            let descriptor = FetchDescriptor<DownloadedChapter>(
                sortBy: [
                    SortDescriptor(\DownloadedChapter.createdAt, order: .forward),
                    SortDescriptor(\DownloadedChapter.chapterOrder, order: .forward),
                    SortDescriptor(\DownloadedChapter.chapterId, order: .forward)
                ]
            )
            let chapters = (try? context.fetch(descriptor)) ?? []
            return chapters.map { chapter in
                Self.makeSnapshot(from: chapter, albumTitle: chapter.album?.title ?? "")
            }
        }
    }

    public func waitForIdle() async {
        while workerTask != nil || !coverFetchTasks.isEmpty {
            await withCheckedContinuation { continuation in
                idleWaiters.append(continuation)
            }
        }
    }

    // MARK: - Processing Loop & Chapter Execution

    private func ensureProcessingLoopRunning() {
        guard workerTask == nil else { return }
        workerTask = Task {
            await self.runProcessingLoop()
        }
    }

    private func runProcessingLoop() async {
        await ensureInitialNetworkPathResolvedIfNeeded()
        await beginBackgroundKeepAliveIfNeeded()

        while true {
            if isBlockedByCellularGuard {
                await reconcileCellularGuardState()
                break
            }

            let revisionBeforeClaim = queueRevision
            guard let work = await claimNextQueuedChapter() else {
                if queueRevision != revisionBeforeClaim && !isBlockedByCellularGuard {
                    continue
                }
                break
            }

            let runId = activeRunId
            let chapterKey = work.chapterKey
            let chapterTask = Task<Void, Never> {
                await self.executeChapterDownload(work: work, runId: runId)
            }
            activeChapterKey = chapterKey
            activeChapterTask = chapterTask

            await chapterTask.value

            if activeRunId == runId {
                activeChapterKey = nil
                activeChapterTask = nil
            }
        }

        let exitRevision = queueRevision
        await endBackgroundKeepAliveIfNeeded()
        workerTask = nil
        if queueRevision != exitRevision && !isBlockedByCellularGuard {
            ensureProcessingLoopRunning()
            return
        }
        resumeIdleWaitersIfIdle()
    }

    private func claimNextQueuedChapter() async -> QueuedChapterWork? {
        while true {
            if isBlockedByCellularGuard {
                await reconcileCellularGuardState()
                return nil
            }

            let pausedKeys = userPausedChapterKeys
                .union(pausedForCellularKeys)
                .union(pausedForBackgroundExpiration)
            let deletedKeys = deletedChapterKeys
            let deletedAlbums = deletedAlbumIds
            let pausingAlbums = pausingAlbumRevisions
            let pauseAllRev = activePauseAllRevision
            let keyRevs = chapterOpRevision

            let candidate = await onMainContext { context -> QueuedChapterWork? in
                let queuedRaw = JMDownloadStatus.queued.rawValue
                let descriptor = FetchDescriptor<DownloadedChapter>(
                    predicate: #Predicate { $0.statusRaw == queuedRaw },
                    sortBy: [
                        SortDescriptor(\DownloadedChapter.createdAt, order: .forward),
                        SortDescriptor(\DownloadedChapter.chapterOrder, order: .forward),
                        SortDescriptor(\DownloadedChapter.chapterId, order: .forward)
                    ]
                )
                let chapters = (try? context.fetch(descriptor)) ?? []
                guard let next = chapters.first(where: { chapter in
                    guard !pausedKeys.contains(chapter.chapterKey),
                          !deletedKeys.contains(chapter.chapterKey),
                          !deletedAlbums.contains(chapter.albumId) else {
                        return false
                    }
                    let keyRev = keyRevs[chapter.chapterKey] ?? 0
                    if let pauseAllRev, pauseAllRev >= keyRev {
                        return false
                    }
                    if let albumPauseRev = pausingAlbums[chapter.albumId], albumPauseRev >= keyRev {
                        return false
                    }
                    return true
                }) else {
                    return nil
                }

                next.status = .downloading
                next.lastError = nil
                next.updatedAt = Date()
                try? context.save()

                let albumTitle = next.album?.title ?? ""
                let sanitizedTitle = next.album?.sanitizedTitle
                    ?? JMOfflineLocator.sanitizeTitle(albumTitle.isEmpty ? "JM\(next.albumId)" : albumTitle)

                return QueuedChapterWork(
                    chapterKey: next.chapterKey,
                    albumId: next.albumId,
                    albumTitle: albumTitle,
                    sanitizedTitle: sanitizedTitle,
                    chapterId: next.chapterId,
                    chapterTitle: next.chapterTitle,
                    chapterOrder: next.chapterOrder,
                    pageFilenames: next.pageFilenames,
                    scrambleId: next.scrambleId
                )
            }

            guard let work = candidate else {
                return nil
            }

            // Re-verify against pause/delete/cellular calls that occurred while awaiting MainActor.
            let isDeleted = deletedChapterKeys.contains(work.chapterKey)
                || deletedAlbumIds.contains(work.albumId)
            let isUserPaused = userPausedChapterKeys.contains(work.chapterKey)
                || isAlbumBeingPaused(work.albumId, chapterKey: work.chapterKey)
            let isAutoPaused = pausedForCellularKeys.contains(work.chapterKey)
                || pausedForBackgroundExpiration.contains(work.chapterKey)

            if isBlockedByCellularGuard || isDeleted || isUserPaused || isAutoPaused {
                if !isDeleted {
                    if isBlockedByCellularGuard && !isUserPaused {
                        pausedForCellularKeys.insert(work.chapterKey)
                        pausedForBackgroundExpiration.remove(work.chapterKey)
                    }
                    let key = work.chapterKey
                    await onMainContext { context in
                        let descriptor = FetchDescriptor<DownloadedChapter>(
                            predicate: #Predicate { $0.chapterKey == key }
                        )
                        if let chapter = try? context.fetch(descriptor).first,
                           chapter.status == .downloading {
                            chapter.status = .paused
                            chapter.updatedAt = Date()
                            try? context.save()
                        }
                    }
                    await notifyStateChange()
                }
                if isBlockedByCellularGuard {
                    await reconcileCellularGuardState()
                    return nil
                }
                continue
            }

            activeRunId &+= 1
            await notifyStateChange()
            return work
        }
    }

    private func executeChapterDownload(work: QueuedChapterWork, runId: UInt64) async {
        guard !Task.isCancelled, isRunStillValid(work: work, runId: runId) else {
            return
        }

        let docsURL = self.documentsURL
        JMOfflineLocator.ensureComicsRootExists(documentsURL: docsURL)

        let coverTitleHint = work.albumTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? work.sanitizedTitle
            : work.albumTitle
        scheduleCoverFetchIfNeeded(albumId: work.albumId, albumTitle: coverTitleHint)

        guard let manifest = await resolveChapterManifestIfNeeded(work: work, runId: runId) else {
            return
        }

        guard !Task.isCancelled, isRunStillValid(work: work, runId: runId) else {
            return
        }

        let filenames = manifest.filenames
        let scrambleId = manifest.scrambleId
        let totalPages = filenames.count
        let titleHint = work.albumTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? work.sanitizedTitle
            : work.albumTitle

        guard let chapterDirURL = JMOfflineLocator.chapterDirectoryURL(
            albumId: work.albumId,
            albumTitle: titleHint,
            chapterSort: work.chapterOrder,
            photoId: work.chapterId,
            documentsURL: docsURL
        ) else {
            await finalizeChapterStatus(
                work: work,
                runId: runId,
                status: .partialFailure,
                totalPages: totalPages,
                completedPages: 0,
                failedPages: Array(1...totalPages),
                errorMessage: "无法创建本地章节目录",
                byteSize: 0
            )
            return
        }

        guard !Task.isCancelled, isRunStillValid(work: work, runId: runId) else {
            return
        }

        do {
            try FileManager.default.createDirectory(at: chapterDirURL, withIntermediateDirectories: true)
        } catch {
            await finalizeChapterStatus(
                work: work,
                runId: runId,
                status: .partialFailure,
                totalPages: totalPages,
                completedPages: 0,
                failedPages: Array(1...totalPages),
                errorMessage: error.localizedDescription,
                byteSize: 0
            )
            return
        }

        let scanResult = Self.scanLocalPagesForResume(
            filenames: filenames,
            chapterDirectoryURL: chapterDirURL
        )
        var completedPageNumbers = scanResult.completedPageNumbers
        let pendingJobs = scanResult.pendingJobs

        let initialBytes = JMOfflineLocator.directoryByteSize(at: chapterDirURL)
        await updateChapterProgress(
            work: work,
            runId: runId,
            totalPages: totalPages,
            completedPages: completedPageNumbers.count,
            byteSize: initialBytes
        )

        if pendingJobs.isEmpty {
            await finalizeChapterStatus(
                work: work,
                runId: runId,
                status: .completed,
                totalPages: totalPages,
                completedPages: totalPages,
                failedPages: [],
                errorMessage: nil,
                byteSize: initialBytes
            )
            return
        }

        let failedPages = await downloadPendingPages(
            pendingJobs,
            work: work,
            runId: runId,
            scrambleId: scrambleId,
            totalPages: totalPages,
            chapterDirectoryURL: chapterDirURL,
            completedPageNumbers: &completedPageNumbers
        )

        let finalBytes = JMOfflineLocator.directoryByteSize(at: chapterDirURL)
        guard !Task.isCancelled, isRunStillValid(work: work, runId: runId) else {
            await persistPausedProgressIfNotDeleted(
                work: work,
                completedCount: completedPageNumbers.count,
                byteSize: finalBytes
            )
            return
        }

        if failedPages.isEmpty && completedPageNumbers.count == totalPages {
            await finalizeChapterStatus(
                work: work,
                runId: runId,
                status: .completed,
                totalPages: totalPages,
                completedPages: totalPages,
                failedPages: [],
                errorMessage: nil,
                byteSize: finalBytes
            )
        } else {
            let sortedFailed = failedPages.keys.sorted()
            let errorMessage = sortedFailed.first.flatMap { failedPages[$0] } ?? "部分页面下载失败"
            await finalizeChapterStatus(
                work: work,
                runId: runId,
                status: .partialFailure,
                totalPages: totalPages,
                completedPages: completedPageNumbers.count,
                failedPages: sortedFailed,
                errorMessage: errorMessage,
                byteSize: finalBytes
            )
        }
    }

    private func resolveChapterManifestIfNeeded(
        work: QueuedChapterWork,
        runId: UInt64
    ) async -> (filenames: [String], scrambleId: Int)? {
        var filenames = work.pageFilenames
        var scrambleId = work.scrambleId
        var chapterTitle = work.chapterTitle

        if filenames.isEmpty {
            do {
                let detail = try await apiClient.fetchChapter(id: work.chapterId)
                guard !Task.isCancelled, isRunStillValid(work: work, runId: runId) else {
                    return nil
                }

                let fetchedScramble = (try? await apiClient.fetchScrambleId(photoId: work.chapterId))
                    ?? JMConstants.defaultScrambleId
                guard !Task.isCancelled, isRunStillValid(work: work, runId: runId) else {
                    return nil
                }

                filenames = detail.images
                scrambleId = fetchedScramble
                let trimmedDetailName = detail.name.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedDetailName.isEmpty,
                   (chapterTitle.isEmpty
                    || chapterTitle == "第 \(work.chapterOrder) 话"
                    || chapterTitle == "第\(work.chapterOrder)話") {
                    chapterTitle = trimmedDetailName
                }

                guard !filenames.isEmpty else {
                    await finalizeChapterStatus(
                        work: work,
                        runId: runId,
                        status: .partialFailure,
                        totalPages: nil,
                        completedPages: 0,
                        failedPages: [],
                        errorMessage: "章节图片列表为空",
                        byteSize: 0
                    )
                    return nil
                }

                let capturedFilenames = filenames
                let capturedScramble = scrambleId
                let capturedTitle = chapterTitle
                let key = work.chapterKey
                await onMainContext { context in
                    let descriptor = FetchDescriptor<DownloadedChapter>(
                        predicate: #Predicate { $0.chapterKey == key }
                    )
                    if let chapter = try? context.fetch(descriptor).first {
                        chapter.pageFilenames = capturedFilenames
                        chapter.totalPages = capturedFilenames.count
                        chapter.scrambleId = capturedScramble
                        chapter.chapterTitle = capturedTitle
                        chapter.updatedAt = Date()
                        try? context.save()
                    }
                }
            } catch is CancellationError {
                return nil
            } catch let urlError as URLError where urlError.code == .cancelled {
                return nil
            } catch {
                guard !Task.isCancelled, isRunStillValid(work: work, runId: runId) else {
                    return nil
                }
                await finalizeChapterStatus(
                    work: work,
                    runId: runId,
                    status: .partialFailure,
                    totalPages: nil,
                    completedPages: 0,
                    failedPages: [],
                    errorMessage: error.localizedDescription,
                    byteSize: 0
                )
                return nil
            }
        } else if scrambleId <= 0 {
            scrambleId = (try? await apiClient.fetchScrambleId(photoId: work.chapterId))
                ?? JMConstants.defaultScrambleId
            guard !Task.isCancelled, isRunStillValid(work: work, runId: runId) else {
                return nil
            }
            let capturedScramble = scrambleId
            let key = work.chapterKey
            await onMainContext { context in
                let descriptor = FetchDescriptor<DownloadedChapter>(
                    predicate: #Predicate { $0.chapterKey == key }
                )
                if let chapter = try? context.fetch(descriptor).first {
                    chapter.scrambleId = capturedScramble
                    chapter.updatedAt = Date()
                    try? context.save()
                }
            }
        }

        return (filenames, scrambleId)
    }

    private nonisolated static func scanLocalPagesForResume(
        filenames: [String],
        chapterDirectoryURL: URL
    ) -> (completedPageNumbers: Set<Int>, pendingJobs: [PendingPageJob]) {
        var completedPageNumbers = Set<Int>()
        var pendingJobs: [PendingPageJob] = []
        let fileManager = FileManager.default

        for pageNumber in 1...filenames.count {
            let pageURL = chapterDirectoryURL.appendingPathComponent(
                String(format: "%05d.jpg", pageNumber),
                isDirectory: false
            )
            if fileManager.fileExists(atPath: pageURL.path) {
                if JMOfflineLocator.isValidLocalImageFile(at: pageURL) {
                    completedPageNumbers.insert(pageNumber)
                    continue
                }
                try? fileManager.removeItem(at: pageURL)
            }
            pendingJobs.append(
                PendingPageJob(
                    pageNumber: pageNumber,
                    remoteFilename: filenames[pageNumber - 1],
                    destinationURL: pageURL
                )
            )
        }

        return (completedPageNumbers, pendingJobs)
    }

    private func downloadPendingPages(
        _ pendingJobs: [PendingPageJob],
        work: QueuedChapterWork,
        runId: UInt64,
        scrambleId: Int,
        totalPages: Int,
        chapterDirectoryURL: URL,
        completedPageNumbers: inout Set<Int>
    ) async -> [Int: String] {
        let scrambleAid = Self.chapterScrambleAid(photoId: work.chapterId)
        let maxConcurrency = max(Self.minConcurrentImages, min(Self.maxConcurrentImagesLimit, concurrencyLimit))
        let domainManager = self.domainManager
        let transport = self.transport
        let chapterId = work.chapterId
        let albumId = work.albumId
        let chapterKey = work.chapterKey

        let canCommitWrite: @Sendable () async -> Bool = { [weak self] in
            guard let self else { return false }
            return await self.canCommitPageWrite(
                albumId: albumId,
                chapterKey: chapterKey,
                runId: runId
            )
        }

        func enqueueJob(_ job: PendingPageJob, into group: inout TaskGroup<PageDownloadResult>) {
            group.addTask {
                await DownloadManager.downloadAndSavePage(
                    job: job,
                    chapterId: chapterId,
                    scrambleAid: scrambleAid,
                    scrambleId: scrambleId,
                    domainManager: domainManager,
                    transport: transport,
                    canCommitWrite: canCommitWrite
                )
            }
        }

        var failedPages: [Int: String] = [:]

        await withTaskGroup(of: PageDownloadResult.self) { group in
            var nextIndex = 0
            let initialBatch = min(maxConcurrency, pendingJobs.count)

            while nextIndex < initialBatch {
                enqueueJob(pendingJobs[nextIndex], into: &group)
                nextIndex += 1
            }

            while let result = await group.next() {
                switch result {
                case let .success(pageNumber):
                    completedPageNumbers.insert(pageNumber)
                    failedPages.removeValue(forKey: pageNumber)
                    let currentBytes = JMOfflineLocator.directoryByteSize(at: chapterDirectoryURL)
                    await updateChapterProgress(
                        work: work,
                        runId: runId,
                        totalPages: totalPages,
                        completedPages: completedPageNumbers.count,
                        byteSize: currentBytes
                    )
                case let .failure(pageNumber, errorMessage):
                    failedPages[pageNumber] = errorMessage
                case .skipped:
                    break
                }

                guard !Task.isCancelled, isRunStillValid(work: work, runId: runId) else {
                    group.cancelAll()
                    continue
                }

                if nextIndex < pendingJobs.count {
                    enqueueJob(pendingJobs[nextIndex], into: &group)
                    nextIndex += 1
                }
            }
        }

        return failedPages
    }

    private func persistPausedProgressIfNotDeleted(
        work: QueuedChapterWork,
        completedCount: Int,
        byteSize: Int64
    ) async {
        guard !deletedChapterKeys.contains(work.chapterKey),
              !deletedAlbumIds.contains(work.albumId) else {
            return
        }
        let key = work.chapterKey
        await onMainContext { context in
            let descriptor = FetchDescriptor<DownloadedChapter>(
                predicate: #Predicate { $0.chapterKey == key }
            )
            if let chapter = try? context.fetch(descriptor).first {
                chapter.completedPages = completedCount
                chapter.byteSize = byteSize
                chapter.updatedAt = Date()
                try? context.save()
            }
        }
        await notifyStateChange()
    }

    // MARK: - Single Page Download & Descramble Worker

    private nonisolated static func downloadAndSavePage(
        job: PendingPageJob,
        chapterId: String,
        scrambleAid: Int,
        scrambleId: Int,
        domainManager: JMDomainManager,
        transport: any JMHTTPTransport,
        canCommitWrite: @escaping @Sendable () async -> Bool
    ) async -> PageDownloadResult {
        var triedDomains = Set<String>()
        var lastErrorMessage: String = "下载失败"
        let totalAttempts = 1 + Self.maxRetriesPerPage

        for attempt in 0..<totalAttempts {
            if Task.isCancelled {
                return .skipped
            }
            guard await canCommitWrite() else {
                return .skipped
            }

            let candidates = await domainManager.candidateImageDomains()
            guard !candidates.isEmpty else {
                lastErrorMessage = JMImageError.allDomainsFailed(lastError: "No candidate image CDN domains available").localizedDescription
                break
            }

            let selectedDomain = candidates.first(where: { !triedDomains.contains($0) })
                ?? candidates[attempt % candidates.count]
            triedDomains.insert(selectedDomain)

            guard let url = await domainManager.imageURL(
                photoId: chapterId,
                fileName: job.remoteFilename,
                domain: selectedDomain
            ) else {
                lastErrorMessage = JMImageError.invalidURL(selectedDomain).localizedDescription
                continue
            }

            let headers = await domainManager.imageHeaders()
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.timeoutInterval = Self.singleImageTimeout
            request.httpShouldHandleCookies = false
            for (header, value) in headers {
                request.setValue(value, forHTTPHeaderField: header)
            }
            if request.value(forHTTPHeaderField: "Accept-Encoding") == nil {
                request.setValue(JMConstants.imageAcceptEncoding, forHTTPHeaderField: "Accept-Encoding")
            }

            let data: Data
            let response: HTTPURLResponse
            do {
                (data, response) = try await transport.data(for: request)
            } catch {
                if error is CancellationError || (error as? URLError)?.code == .cancelled || Task.isCancelled {
                    return .skipped
                }
                lastErrorMessage = error.localizedDescription
                if Self.isDomainLevelTransportError(error) {
                    await domainManager.reportImageFailure(failedDomain: selectedDomain, statusCode: nil)
                }
                continue
            }

            if Task.isCancelled {
                return .skipped
            }

            guard response.statusCode == 200 else {
                lastErrorMessage = JMImageError.httpStatus(response.statusCode, domain: selectedDomain).localizedDescription
                await domainManager.reportImageFailure(failedDomain: selectedDomain, statusCode: response.statusCode)
                continue
            }

            guard JMImageDescrambler.isValidImageMagic(data),
                  let sourceFormat = JMImageDescrambler.detectImageFormat(data) else {
                lastErrorMessage = JMImageError.invalidImageMagic.localizedDescription
                await domainManager.reportImageFailure(failedDomain: selectedDomain, statusCode: nil)
                continue
            }

            if sourceFormat == .jpeg {
                guard data.count >= 4,
                      data.suffix(2).elementsEqual([0xFF, 0xD9]) else {
                    lastErrorMessage = JMImageError.decodingFailed.localizedDescription
                    await domainManager.reportImageFailure(failedDomain: selectedDomain, statusCode: nil)
                    continue
                }
            }

            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else {
                lastErrorMessage = JMImageError.decodingFailed.localizedDescription
                await domainManager.reportImageFailure(failedDomain: selectedDomain, statusCode: nil)
                continue
            }

            let processed: (image: UIImage, data: Data)
            do {
                processed = try JMImageDescrambler.descrambleWithImage(
                    data: data,
                    aid: scrambleAid,
                    scrambleId: scrambleId,
                    filename: job.remoteFilename,
                    outputFormat: .defaultJPEG
                )
            } catch {
                lastErrorMessage = error.localizedDescription
                await domainManager.reportImageFailure(failedDomain: selectedDomain, statusCode: nil)
                continue
            }

            var outputData = processed.data
            if JMImageDescrambler.detectImageFormat(outputData) != .jpeg
                || outputData.count < 4
                || !outputData.suffix(2).elementsEqual([0xFF, 0xD9]) {
                do {
                    outputData = try JMImageDescrambler.encodeImage(processed.image, format: .defaultJPEG)
                } catch {
                    lastErrorMessage = error.localizedDescription
                    await domainManager.reportImageFailure(failedDomain: selectedDomain, statusCode: nil)
                    continue
                }
            }

            if Task.isCancelled {
                return .skipped
            }
            guard await canCommitWrite() else {
                return .skipped
            }

            do {
                let parentDir = job.destinationURL.deletingLastPathComponent()
                if !FileManager.default.fileExists(atPath: parentDir.path) {
                    try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
                }
                try outputData.write(to: job.destinationURL, options: [.atomic])
                await domainManager.reportImageSuccess(selectedDomain)
                await domainManager.selectImageDomain(selectedDomain)
                return .success(job.pageNumber)
            } catch {
                lastErrorMessage = error.localizedDescription
                continue
            }
        }

        return .failure(pageNumber: job.pageNumber, errorMessage: lastErrorMessage)
    }

    private nonisolated static func isDomainLevelTransportError(_ error: any Error) -> Bool {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff:
                return false
            default:
                return true
            }
        }
        return true
    }

    // MARK: - Actor State & SwiftData Persistence Helpers

    @discardableResult
    private func nextOpRevision() -> UInt64 {
        stateOpRevision &+= 1
        return stateOpRevision
    }

    private func isKeyUntouchedSince(_ revision: UInt64, chapterKey: String, albumId: String) -> Bool {
        let keyRev = chapterOpRevision[chapterKey] ?? 0
        let albRev = albumOpRevision[albumId] ?? 0
        return keyRev <= revision && albRev <= revision
    }

    private func isChapterPausedInMemory(_ chapterKey: String) -> Bool {
        userPausedChapterKeys.contains(chapterKey)
            || pausedForCellularKeys.contains(chapterKey)
            || pausedForBackgroundExpiration.contains(chapterKey)
    }

    private func isAlbumBeingPaused(_ albumId: String, chapterKey: String) -> Bool {
        let keyRev = chapterOpRevision[chapterKey] ?? 0
        if let pauseAllRev = activePauseAllRevision, pauseAllRev >= keyRev {
            return true
        }
        if let albumPauseRev = pausingAlbumRevisions[albumId], albumPauseRev >= keyRev {
            return true
        }
        return false
    }

    private func isRunStillValid(work: QueuedChapterWork, runId: UInt64) -> Bool {
        activeRunId == runId
            && !isChapterPausedInMemory(work.chapterKey)
            && !isAlbumBeingPaused(work.albumId, chapterKey: work.chapterKey)
            && !deletedChapterKeys.contains(work.chapterKey)
            && !deletedAlbumIds.contains(work.albumId)
    }

    private func canCommitPageWrite(
        albumId: String,
        chapterKey: String,
        runId: UInt64
    ) -> Bool {
        activeRunId == runId
            && !isChapterPausedInMemory(chapterKey)
            && !isAlbumBeingPaused(albumId, chapterKey: chapterKey)
            && !deletedChapterKeys.contains(chapterKey)
            && !deletedAlbumIds.contains(albumId)
    }

    private func updateChapterProgress(
        work: QueuedChapterWork,
        runId: UInt64,
        totalPages: Int,
        completedPages: Int,
        byteSize: Int64
    ) async {
        guard isRunStillValid(work: work, runId: runId) else { return }

        let key = work.chapterKey
        await onMainContext { context in
            let descriptor = FetchDescriptor<DownloadedChapter>(
                predicate: #Predicate { $0.chapterKey == key }
            )
            guard let chapter = try? context.fetch(descriptor).first else { return }
            chapter.totalPages = totalPages
            chapter.completedPages = completedPages
            chapter.byteSize = byteSize
            chapter.updatedAt = Date()
            try? context.save()
        }
        await notifyStateChange()
    }

    private func finalizeChapterStatus(
        work: QueuedChapterWork,
        runId: UInt64,
        status: JMDownloadStatus,
        totalPages: Int?,
        completedPages: Int,
        failedPages: [Int],
        errorMessage: String?,
        byteSize: Int64
    ) async {
        guard isRunStillValid(work: work, runId: runId) else { return }

        let key = work.chapterKey
        let docsURL = self.documentsURL
        let result = await onMainContext { context -> (metadata: JMOfflineMetadata?, notification: AlbumCompletionNotificationPayload?) in
            let descriptor = FetchDescriptor<DownloadedChapter>(
                predicate: #Predicate { $0.chapterKey == key }
            )
            guard let chapter = try? context.fetch(descriptor).first else { return (nil, nil) }
            let now = Date()
            chapter.status = status
            if let totalPages {
                chapter.totalPages = totalPages
            }
            chapter.completedPages = completedPages
            chapter.failedPageNumbers = failedPages
            chapter.byteSize = byteSize
            chapter.lastError = errorMessage
            chapter.updatedAt = now
            chapter.album?.updatedAt = now
            try? context.save()

            let metadata = chapter.album.map { Self.buildMetadata(from: $0) }
            var notification: AlbumCompletionNotificationPayload?
            if let album = chapter.album,
               !album.chapters.isEmpty,
               album.chapters.allSatisfy({ $0.status == .completed || $0.status == .partialFailure }) {
                let completedCount = album.chapters.filter { $0.status == .completed }.count
                let failedCount = album.chapters.filter { $0.status == .partialFailure }.count
                notification = AlbumCompletionNotificationPayload(
                    albumId: album.albumId,
                    albumTitle: album.title,
                    completedChapters: completedCount,
                    failedChapters: failedCount
                )
            }
            return (metadata, notification)
        }

        if let metadata = result.metadata,
           !deletedAlbumIds.contains(work.albumId),
           !deletedChapterKeys.contains(work.chapterKey) {
            _ = try? JMOfflineLocator.saveMetadata(metadata, documentsURL: docsURL)
        }
        await notifyStateChange()

        if let payload = result.notification, await isCompletionNotificationEnabled() {
            let isAppActive = await MainActor.run {
                UIApplication.shared.applicationState == .active
            }
            if !isAppActive {
                await Self.postAlbumCompletionNotification(payload)
            }
        }
    }

    // MARK: - Background Keep-Alive, Cellular Guard & Cover Helpers

    private func beginBackgroundKeepAliveIfNeeded() async {
        let holder = backgroundTaskHolder
        await MainActor.run {
            holder.beginIfNeeded(name: Self.backgroundTaskName) { [weak self] in
                guard UIApplication.shared.applicationState != .active else { return }
                guard let self else { return }
                Task {
                    await self.handleBackgroundTaskExpiration()
                }
            }
        }
        if workerTask == nil {
            await MainActor.run {
                holder.endIfNeeded()
            }
        }
    }

    private func endBackgroundKeepAliveIfNeeded() async {
        let holder = backgroundTaskHolder
        await MainActor.run {
            holder.endIfNeeded()
        }
    }

    internal func handleBackgroundTaskExpiration(
        bypassActiveStateCheckForTesting: Bool = false
    ) async {
        let expForegroundGen = foregroundGeneration

        if !bypassActiveStateCheckForTesting {
            let isAppActive = await MainActor.run {
                UIApplication.shared.applicationState == .active
            }
            guard !isAppActive, foregroundGeneration == expForegroundGen else {
                await endBackgroundKeepAliveIfNeeded()
                return
            }
        }

        let excludedKeys = userPausedChapterKeys.union(deletedChapterKeys)
        let excludedAlbums = deletedAlbumIds

        let pausedKeys = await onMainContext { context -> [String] in
            if !bypassActiveStateCheckForTesting && UIApplication.shared.applicationState == .active {
                return []
            }
            let queuedRaw = JMDownloadStatus.queued.rawValue
            let downloadingRaw = JMDownloadStatus.downloading.rawValue
            let descriptor = FetchDescriptor<DownloadedChapter>(
                predicate: #Predicate { $0.statusRaw == queuedRaw || $0.statusRaw == downloadingRaw }
            )
            let matches = (try? context.fetch(descriptor)) ?? []
            guard !matches.isEmpty else { return [] }

            let now = Date()
            var keys: [String] = []
            keys.reserveCapacity(matches.count)
            for chapter in matches {
                guard !excludedKeys.contains(chapter.chapterKey),
                      !excludedAlbums.contains(chapter.albumId) else {
                    continue
                }
                chapter.status = .paused
                chapter.updatedAt = now
                keys.append(chapter.chapterKey)
            }
            if !keys.isEmpty {
                try? context.save()
            }
            return keys
        }

        let isActiveAfterPersist: Bool
        if bypassActiveStateCheckForTesting {
            isActiveAfterPersist = false
        } else {
            isActiveAfterPersist = await MainActor.run {
                UIApplication.shared.applicationState == .active
            }
        }

        if foregroundGeneration != expForegroundGen || isActiveAfterPersist {
            let keysToRestore = Set(pausedKeys).filter { key in
                !userPausedChapterKeys.contains(key)
                    && !deletedChapterKeys.contains(key)
                    && !isKeyInDeletedAlbums(key)
            }
            await endBackgroundKeepAliveIfNeeded()
            if !keysToRestore.isEmpty {
                if isBlockedByCellularGuard || (wifiOnlyEnabled && currentNetworkPathState == .unsatisfied) {
                    pausedForCellularKeys.formUnion(keysToRestore)
                    await notifyStateChange()
                } else {
                    await resumeSpecificPausedKeys(keysToRestore)
                }
            }
            return
        }

        var didRecordAny = false
        for key in pausedKeys {
            let aid = Self.albumIdFromChapterKey(key)
            guard !userPausedChapterKeys.contains(key),
                  !deletedChapterKeys.contains(key),
                  !deletedAlbumIds.contains(aid) else {
                continue
            }
            if isBlockedByCellularGuard {
                pausedForCellularKeys.insert(key)
            } else {
                pausedForBackgroundExpiration.insert(key)
            }
            didRecordAny = true
        }

        if let activeKey = activeChapterKey {
            let aid = Self.albumIdFromChapterKey(activeKey)
            if !userPausedChapterKeys.contains(activeKey)
                && !deletedChapterKeys.contains(activeKey)
                && !deletedAlbumIds.contains(aid) {
                if isBlockedByCellularGuard {
                    pausedForCellularKeys.insert(activeKey)
                } else {
                    pausedForBackgroundExpiration.insert(activeKey)
                }
                activeChapterTask?.cancel()
                didRecordAny = true
            }
        }

        await endBackgroundKeepAliveIfNeeded()
        if didRecordAny {
            await notifyStateChange()
        }
    }

    private func pauseActiveAndQueuedForCellular() async {
        let excludedKeys = userPausedChapterKeys.union(deletedChapterKeys)
        let excludedAlbums = deletedAlbumIds

        let pausedKeys = await onMainContext { context -> [String] in
            let queuedRaw = JMDownloadStatus.queued.rawValue
            let downloadingRaw = JMDownloadStatus.downloading.rawValue
            let descriptor = FetchDescriptor<DownloadedChapter>(
                predicate: #Predicate { $0.statusRaw == queuedRaw || $0.statusRaw == downloadingRaw }
            )
            let matches = (try? context.fetch(descriptor)) ?? []
            guard !matches.isEmpty else { return [] }

            let now = Date()
            var keys: [String] = []
            keys.reserveCapacity(matches.count)
            for chapter in matches {
                guard !excludedKeys.contains(chapter.chapterKey),
                      !excludedAlbums.contains(chapter.albumId) else {
                    continue
                }
                chapter.status = .paused
                chapter.updatedAt = now
                keys.append(chapter.chapterKey)
            }
            if !keys.isEmpty {
                try? context.save()
            }
            return keys
        }

        var didRecordAny = false
        for key in pausedKeys {
            let aid = Self.albumIdFromChapterKey(key)
            guard !userPausedChapterKeys.contains(key),
                  !deletedChapterKeys.contains(key),
                  !deletedAlbumIds.contains(aid) else {
                continue
            }
            pausedForCellularKeys.insert(key)
            pausedForBackgroundExpiration.remove(key)
            didRecordAny = true
        }

        if let activeKey = activeChapterKey {
            let aid = Self.albumIdFromChapterKey(activeKey)
            if !userPausedChapterKeys.contains(activeKey)
                && !deletedChapterKeys.contains(activeKey)
                && !deletedAlbumIds.contains(aid) {
                pausedForCellularKeys.insert(activeKey)
                pausedForBackgroundExpiration.remove(activeKey)
                activeChapterTask?.cancel()
                didRecordAny = true
            }
        }

        if didRecordAny {
            await notifyStateChange()
        }
    }

    private func resumeChaptersPausedForCellular() async {
        guard !pausedForCellularKeys.isEmpty else { return }
        let candidateKeys = pausedForCellularKeys.filter { key in
            !userPausedChapterKeys.contains(key)
                && !deletedChapterKeys.contains(key)
                && !isKeyInDeletedAlbums(key)
        }
        pausedForCellularKeys.removeAll()
        guard !candidateKeys.isEmpty else { return }
        await resumeSpecificPausedKeys(candidateKeys)
    }

    private func resumeSpecificPausedKeys(_ keys: Set<String>) async {
        let eligibleKeys = keys.filter { key in
            !userPausedChapterKeys.contains(key)
                && !deletedChapterKeys.contains(key)
                && !isKeyInDeletedAlbums(key)
        }
        guard !eligibleKeys.isEmpty else { return }

        let opRev = nextOpRevision()
        for key in eligibleKeys {
            pausedForCellularKeys.remove(key)
            pausedForBackgroundExpiration.remove(key)
        }

        let runningUnCancelledActiveKey: String? = {
            guard let activeKey = activeChapterKey,
                  let activeTask = activeChapterTask,
                  !activeTask.isCancelled else {
                return nil
            }
            return activeKey
        }()
        let result = await onMainContext { context -> (resumedCount: Int, hasQueued: Bool) in
            let pausedRaw = JMDownloadStatus.paused.rawValue
            let queuedRaw = JMDownloadStatus.queued.rawValue
            let descriptor = FetchDescriptor<DownloadedChapter>(
                predicate: #Predicate { $0.statusRaw == pausedRaw || $0.statusRaw == queuedRaw }
            )
            let matches = (try? context.fetch(descriptor)) ?? []
            let now = Date()
            var resumedCount = 0
            var hasQueued = false

            for chapter in matches where eligibleKeys.contains(chapter.chapterKey) {
                if chapter.status == .paused {
                    if chapter.chapterKey == runningUnCancelledActiveKey {
                        chapter.status = .downloading
                    } else {
                        chapter.status = .queued
                        hasQueued = true
                    }
                    chapter.lastError = nil
                    chapter.updatedAt = now
                    resumedCount += 1
                } else if chapter.status == .queued {
                    hasQueued = true
                }
            }

            if resumedCount > 0 {
                try? context.save()
            }
            return (resumedCount, hasQueued)
        }

        if result.resumedCount > 0 {
            await notifyStateChange()
        }

        let stillRunnable = result.hasQueued && eligibleKeys.contains { key in
            let aid = Self.albumIdFromChapterKey(key)
            return isKeyUntouchedSince(opRev, chapterKey: key, albumId: aid)
                && !isChapterPausedInMemory(key)
                && !deletedChapterKeys.contains(key)
                && !deletedAlbumIds.contains(aid)
        }
        if stillRunnable && !isBlockedByCellularGuard {
            queueRevision &+= 1
            ensureProcessingLoopRunning()
        }
    }

    private func scheduleCoverFetchIfNeeded(albumId: String, albumTitle: String) {
        let cleanAlbumId = Self.normalizeId(albumId)
        guard !cleanAlbumId.isEmpty,
              !deletedAlbumIds.contains(cleanAlbumId),
              !isBlockedByCellularGuard,
              coverFetchTasks[cleanAlbumId] == nil else {
            return
        }

        let docsURL = self.documentsURL
        if JMOfflineLocator.existingCoverFileURL(
            albumId: cleanAlbumId,
            albumTitle: albumTitle,
            documentsURL: docsURL
        ) != nil {
            return
        }

        let domainManager = self.domainManager
        let transport = self.transport
        let taskId = UUID()
        let task = Task<Void, Never> { [weak self] in
            let saved = await DownloadManager.downloadAndSaveCover(
                albumId: cleanAlbumId,
                albumTitle: albumTitle,
                documentsURL: docsURL,
                domainManager: domainManager,
                transport: transport,
                canCommitWrite: { [weak self] in
                    guard let self else { return false }
                    return await self.canCommitCoverWrite(albumId: cleanAlbumId)
                }
            )
            await self?.finishCoverFetchTask(albumId: cleanAlbumId, taskId: taskId, didSave: saved)
        }
        coverFetchTasks[cleanAlbumId] = CoverFetchEntry(id: taskId, task: task)
    }

    private func canCommitCoverWrite(albumId: String) -> Bool {
        !deletedAlbumIds.contains(albumId) && !isBlockedByCellularGuard
    }

    private func finishCoverFetchTask(albumId: String, taskId: UUID, didSave: Bool) async {
        if coverFetchTasks[albumId]?.id == taskId {
            coverFetchTasks.removeValue(forKey: albumId)
        }
        if didSave && !deletedAlbumIds.contains(albumId) {
            await MainActor.run {
                JMOfflineCoverCacheTracker.shared.notifyCoverUpdated(albumId: albumId)
            }
            await notifyStateChange()
        }
        resumeIdleWaitersIfIdle()
    }

    private func resumeIdleWaitersIfIdle() {
        guard workerTask == nil, coverFetchTasks.isEmpty else { return }
        let waiters = idleWaiters
        idleWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    private nonisolated static func downloadAndSaveCover(
        albumId: String,
        albumTitle: String,
        documentsURL: URL?,
        domainManager: JMDomainManager,
        transport: any JMHTTPTransport,
        canCommitWrite: @escaping @Sendable () async -> Bool
    ) async -> Bool {
        guard let destinationURL = JMOfflineLocator.coverFileURL(
            albumId: albumId,
            albumTitle: albumTitle,
            documentsURL: documentsURL
        ) else {
            return false
        }

        let candidates = await domainManager.candidateImageDomains()
        guard !candidates.isEmpty else { return false }

        var triedDomains = Set<String>()
        for domain in candidates where triedDomains.insert(domain).inserted {
            if Task.isCancelled { return false }
            guard await canCommitWrite() else { return false }

            guard let url = await domainManager.coverURL(albumId: albumId, domain: domain) else {
                continue
            }
            let headers = await domainManager.imageHeaders()
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.timeoutInterval = Self.coverDownloadTimeout
            request.httpShouldHandleCookies = false
            for (header, value) in headers {
                request.setValue(value, forHTTPHeaderField: header)
            }
            if request.value(forHTTPHeaderField: "Accept-Encoding") == nil {
                request.setValue(JMConstants.imageAcceptEncoding, forHTTPHeaderField: "Accept-Encoding")
            }

            let data: Data
            let response: HTTPURLResponse
            do {
                (data, response) = try await transport.data(for: request)
            } catch {
                if error is CancellationError || (error as? URLError)?.code == .cancelled || Task.isCancelled {
                    return false
                }
                continue
            }

            guard response.statusCode == 200,
                  JMImageDescrambler.isValidImageMagic(data),
                  let format = JMImageDescrambler.detectImageFormat(data) else {
                continue
            }

            if format == .jpeg {
                guard data.count >= 4,
                      data.suffix(2).elementsEqual([0xFF, 0xD9]) else {
                    continue
                }
            }

            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
                  let cgImage = try? JMImageDescrambler.decodeCGImage(data),
                  cgImage.width > 0,
                  cgImage.height > 0 else {
                continue
            }

            let outputData: Data
            if format == .jpeg {
                outputData = data
            } else {
                let image = UIImage(cgImage: cgImage, scale: 1.0, orientation: .up)
                outputData = (try? JMImageDescrambler.encodeImage(image, format: .defaultJPEG)) ?? data
            }

            if Task.isCancelled { return false }
            guard await canCommitWrite() else { return false }

            do {
                let parentDir = destinationURL.deletingLastPathComponent()
                if !FileManager.default.fileExists(atPath: parentDir.path) {
                    try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
                }
                try outputData.write(to: destinationURL, options: [.atomic])
                await domainManager.reportImageSuccess(domain)
                return true
            } catch {
                continue
            }
        }

        return false
    }

    private nonisolated static func requestNotificationAuthorization() async -> Bool {
        do {
            return try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
        } catch {
            return false
        }
    }

    @MainActor
    private static func postAlbumCompletionNotification(_ payload: AlbumCompletionNotificationPayload) async {
        let displayTitle = payload.albumTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "JM\(payload.albumId)"
            : payload.albumTitle.trimmingCharacters(in: .whitespacesAndNewlines)

        let content = UNMutableNotificationContent()
        if payload.failedChapters == 0 {
            content.title = "离线下载完成"
            content.body = "《\(displayTitle)》已完成离线下载（共 \(payload.completedChapters) 话）"
        } else {
            content.title = "离线下载部分失败"
            content.body = "《\(displayTitle)》已完成 \(payload.completedChapters) 话，\(payload.failedChapters) 话有失败页面"
        }
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: "jmreader.download.complete.\(payload.albumId)",
            content: content,
            trigger: nil
        )
        try? await UNUserNotificationCenter.current().add(request)
    }

    private func isKeyInDeletedAlbums(_ chapterKey: String) -> Bool {
        deletedAlbumIds.contains(Self.albumIdFromChapterKey(chapterKey))
    }

    private func removeAlbumKeys(_ albumId: String, from set: inout Set<String>) {
        let prefix = "\(albumId):"
        set = set.filter { !$0.hasPrefix(prefix) }
    }

    private nonisolated static func albumIdFromChapterKey(_ chapterKey: String) -> String {
        if let separator = chapterKey.firstIndex(of: ":") {
            return String(chapterKey[..<separator])
        }
        return chapterKey
    }

    private nonisolated static func makeUserDefaults(suiteName: String?) -> UserDefaults {
        if let suiteName, let suite = UserDefaults(suiteName: suiteName) {
            return suite
        }
        return .standard
    }

    private nonisolated static func normalizedNumericId(_ raw: String) -> String {
        let parsed = normalizeId(raw)
        guard !parsed.isEmpty else { return "" }
        if let numeric = Int(parsed) {
            return String(numeric)
        }
        return parsed
    }

    private func notifyStateChange() async {
        if let onStateChange {
            await onStateChange()
        }
    }

    private func onMainContext<T: Sendable>(
        _ operation: @MainActor @Sendable (ModelContext) -> T
    ) async -> T {
        let container = self.modelContainer
        return await MainActor.run {
            operation(container.mainContext)
        }
    }

    private func tryOnMainContext<T: Sendable>(
        _ operation: @MainActor @Sendable (ModelContext) throws -> T
    ) async throws -> T {
        let container = self.modelContainer
        return try await MainActor.run {
            try operation(container.mainContext)
        }
    }

    // MARK: - Static Helpers

    private nonisolated static func clampConcurrency(_ count: Int) -> Int {
        min(max(count, minConcurrentImages), maxConcurrentImagesLimit)
    }

    private nonisolated static func normalizeId(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if let parsed = try? JMIdentifier.parse(trimmed), !parsed.isEmpty {
            return parsed
        }
        return trimmed
    }

    private nonisolated static func chapterScrambleAid(photoId: String) -> Int {
        if let parsed = try? JMIdentifier.parse(photoId), let numeric = Int(parsed) {
            return numeric
        }
        let trimmed = photoId.trimmingCharacters(in: .whitespacesAndNewlines)
        return Int(trimmed) ?? 0
    }

    private nonisolated static func joinedAuthors(_ authors: [String]) -> String {
        var seen = Set<String>()
        var cleaned: [String] = []
        for raw in authors {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            cleaned.append(trimmed)
        }
        return cleaned.joined(separator: ", ")
    }

    private nonisolated static func countValidLocalPages(
        albumId: String,
        albumTitle: String?,
        chapterOrder: Int,
        chapterId: String,
        totalPages: Int,
        documentsURL: URL?
    ) -> Int {
        guard totalPages > 0,
              let chapterDir = JMOfflineLocator.chapterDirectoryURL(
                  albumId: albumId,
                  albumTitle: albumTitle,
                  chapterSort: chapterOrder,
                  photoId: chapterId,
                  documentsURL: documentsURL
              ) else {
            return 0
        }
        var validCount = 0
        for pageNumber in 1...totalPages {
            let pageURL = chapterDir.appendingPathComponent(
                String(format: "%05d.jpg", pageNumber),
                isDirectory: false
            )
            if JMOfflineLocator.isValidLocalImageFile(at: pageURL) {
                validCount += 1
            }
        }
        return validCount
    }

    @MainActor
    private static func makeSnapshot(
        from chapter: DownloadedChapter,
        albumTitle: String
    ) -> JMChapterDownloadSnapshot {
        JMChapterDownloadSnapshot(
            chapterKey: chapter.chapterKey,
            albumId: chapter.albumId,
            albumTitle: albumTitle,
            chapterId: chapter.chapterId,
            chapterTitle: chapter.chapterTitle,
            chapterOrder: chapter.chapterOrder,
            status: chapter.status,
            totalPages: chapter.totalPages,
            completedPages: chapter.completedPages,
            failedPageNumbers: chapter.failedPageNumbers,
            byteSize: chapter.byteSize,
            lastError: chapter.lastError
        )
    }

    @MainActor
    private static func buildMetadata(from album: DownloadedAlbum) -> JMOfflineMetadata {
        let sortedChapters = album.chapters.sorted { lhs, rhs in
            if lhs.chapterOrder != rhs.chapterOrder {
                return lhs.chapterOrder < rhs.chapterOrder
            }
            return lhs.chapterId < rhs.chapterId
        }

        let authors = album.author
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let chapterMetadata = sortedChapters.map { chapter in
            JMOfflineChapterMetadata(
                chapterId: chapter.chapterId,
                chapterOrder: chapter.chapterOrder,
                chapterTitle: chapter.chapterTitle,
                pageCount: chapter.totalPages,
                completedPages: chapter.completedPages,
                isCompleted: chapter.status == .completed
            )
        }

        let totalPages = chapterMetadata.reduce(0) { $0 + max($1.pageCount, $1.completedPages) }

        return JMOfflineMetadata(
            schemaVersion: 1,
            albumId: album.albumId,
            title: album.title,
            sanitizedTitle: album.sanitizedTitle,
            authors: authors,
            albumDescription: album.albumDescription,
            tags: album.tags,
            totalChapters: max(album.totalChaptersCount, chapterMetadata.count),
            totalPages: totalPages,
            updatedAt: Date(),
            chapters: chapterMetadata
        )
    }
}
