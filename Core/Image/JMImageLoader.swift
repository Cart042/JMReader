import Foundation
import UIKit

private final class JMImageMemoryCacheBox: @unchecked Sendable {
    private let cache: NSCache<NSString, UIImage>

    init(countLimit: Int, totalCostLimit: Int = 0) {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = countLimit
        if totalCostLimit > 0 {
            cache.totalCostLimit = totalCostLimit
        }
        self.cache = cache
    }

    func object(forKey key: String) -> UIImage? {
        cache.object(forKey: key as NSString)
    }

    func setObject(_ image: UIImage, forKey key: String, cost: Int? = nil) {
        if let cost {
            cache.setObject(image, forKey: key as NSString, cost: cost)
        } else {
            cache.setObject(image, forKey: key as NSString)
        }
    }

    func removeAllObjects() {
        cache.removeAllObjects()
    }
}

private final class JMAtomicFailoverCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var counter: UInt64 = 0

    func value() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return counter
    }

    func increment() {
        lock.lock()
        counter &+= 1
        lock.unlock()
    }
}

private final class JMDiskCacheCoordinator: @unchecked Sendable {
    private let lock = NSLock()
    private var generation: UInt64 = 0

    func currentGeneration() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return generation
    }

    func performIfCurrent<T>(expectedGeneration: UInt64, _ body: () -> T) -> T? {
        lock.lock()
        defer { lock.unlock() }
        guard generation == expectedGeneration else { return nil }
        return body()
    }

    func clearCacheDirectory(at cacheDirectoryURL: URL) throws {
        lock.lock()
        defer { lock.unlock() }
        generation &+= 1
        let fm = FileManager.default
        if fm.fileExists(atPath: cacheDirectoryURL.path) {
            try fm.removeItem(at: cacheDirectoryURL)
        }
        try fm.createDirectory(at: cacheDirectoryURL, withIntermediateDirectories: true)
    }

    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}

public actor JMImageLoader {
    public static let shared = JMImageLoader()
    public static let defaultMemoryCacheLimit = 15
    public static let defaultMemoryCacheTotalCostLimit = 96 * 1024 * 1024
    public static let defaultPreloadRadius = 3
    public static let defaultForwardPreloadCount = 5
    public static let defaultBackwardPreloadCount = 2
    public static let defaultPreloadConcurrency = 5
    public static let diskCacheLimitMBDefaultsKey = "jmreader.cache.disk_limit_mb"
    public static let diskCacheLimitOptionsMB: [Int] = [250, 500, 1024, 2048]
    public static let defaultDiskCacheLimitMB: Int = 500

    private static let coverMemoryCacheCountLimit = 240
    private static let coverMemoryCacheTotalCostLimit = 64 * 1024 * 1024
    private static let coverMaxPixelSize = 540
    private static let evictionWriteThreshold = 16
    private static let evictionMinInterval: TimeInterval = 30.0

    private enum ImageFetchTarget: Sendable {
        case cdnPool(@Sendable (_ domain: String) async -> URL?)
        case directURL(URL)
    }

    private enum DiskWritePayload: Sendable {
        case rawData(Data)
        case encodeImage(UIImage)
    }

    private struct DecodedNetworkImage: Sendable {
        let image: UIImage
        let diskPayload: DiskWritePayload
    }

    private final class InFlightEntry {
        let id: UUID
        var task: Task<UIImage, Error>?
        var waiters: [UUID: CheckedContinuation<UIImage, Error>] = [:]
        var pendingRegistrations: Int = 0
        var outcome: Result<UIImage, Error>?

        init(id: UUID) {
            self.id = id
        }
    }

    public nonisolated let memoryCacheLimit: Int
    public nonisolated let memoryCacheTotalCostLimit: Int
    public nonisolated let cacheDirectoryURL: URL

    private let domainManager: JMDomainManager
    private let transport: any JMHTTPTransport
    private let memoryCache: JMImageMemoryCacheBox
    private nonisolated let coverMemoryCache: JMImageMemoryCacheBox
    private nonisolated let failoverCounter = JMAtomicFailoverCounter()
    private nonisolated let diskCoordinator = JMDiskCacheCoordinator()
    private let outputFormat: JMImageOutputFormat
    private let requestTimeout: TimeInterval
    private let userDefaultsSuiteName: String?

    private var configuredDiskCacheLimitMB: Int
    private var diskCacheLimitBytesOverride: Int64?
    private var inFlightTasks: [String: InFlightEntry] = [:]
    private var preloadTasks: [String: Task<Void, Never>] = [:]
    private var pendingDiskWrites: [UUID: Task<Void, Never>] = [:]
    private var activeEvictionTask: Task<Void, Never>?
    private var activeEvictionTaskId: UUID?
    private var writesSinceLastEviction: Int = 0
    private var lastEvictionAt: Date?

    public init(
        domainManager: JMDomainManager = .shared,
        transport: any JMHTTPTransport = URLSessionHTTPTransport(),
        cacheDirectoryURL: URL? = nil,
        memoryCacheLimit: Int = JMImageLoader.defaultMemoryCacheLimit,
        outputFormat: JMImageOutputFormat = .defaultJPEG,
        requestTimeout: TimeInterval = 25.0,
        memoryCacheTotalCostLimit: Int = JMImageLoader.defaultMemoryCacheTotalCostLimit,
        userDefaultsSuiteName: String? = nil,
        diskCacheLimitBytesOverride: Int64? = nil
    ) {
        let clampedLimit = max(1, memoryCacheLimit)
        let clampedCostLimit = max(0, memoryCacheTotalCostLimit)
        self.memoryCacheLimit = clampedLimit
        self.memoryCacheTotalCostLimit = clampedCostLimit
        self.domainManager = domainManager
        self.transport = transport
        self.outputFormat = outputFormat
        self.requestTimeout = requestTimeout
        self.userDefaultsSuiteName = userDefaultsSuiteName
        self.configuredDiskCacheLimitMB = Self.loadDiskCacheLimitMB(suiteName: userDefaultsSuiteName)
        self.diskCacheLimitBytesOverride = diskCacheLimitBytesOverride.map { max(Int64(0), $0) }
        self.memoryCache = JMImageMemoryCacheBox(
            countLimit: clampedLimit,
            totalCostLimit: clampedCostLimit
        )
        self.coverMemoryCache = JMImageMemoryCacheBox(
            countLimit: Self.coverMemoryCacheCountLimit,
            totalCostLimit: Self.coverMemoryCacheTotalCostLimit
        )

        let resolvedDirectory: URL
        if let cacheDirectoryURL {
            resolvedDirectory = cacheDirectoryURL
        } else {
            let cachesBase = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            resolvedDirectory = cachesBase.appendingPathComponent("JMImageCache", isDirectory: true)
        }
        self.cacheDirectoryURL = resolvedDirectory
        try? FileManager.default.createDirectory(at: resolvedDirectory, withIntermediateDirectories: true)
    }

    // MARK: - Synchronous Memory Cache & Domain Tracking

    public nonisolated func cachedCoverInMemory(albumId: String) -> UIImage? {
        let cleanAlbumId = Self.normalizedResourceID(albumId)
        guard !cleanAlbumId.isEmpty else { return nil }
        return coverMemoryCache.object(forKey: Self.coverCacheKey(albumId: cleanAlbumId))
    }

    public nonisolated var imageDomainChangeSequence: UInt64 {
        failoverCounter.value()
    }

    // MARK: - Public Loading API

    public func loadPage(
        aid: Int,
        photoId: String,
        filename: String,
        scrambleId: Int = JMConstants.defaultScrambleId
    ) async throws -> UIImage {
        let cleanPhotoId = Self.normalizedResourceID(photoId)
        let cleanFilename = filename
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !cleanPhotoId.isEmpty, !cleanFilename.isEmpty else {
            throw JMImageError.invalidURL("\(photoId)/\(filename)")
        }

        let cacheKey = Self.pageCacheKey(
            aid: aid,
            scrambleId: scrambleId,
            photoId: cleanPhotoId,
            filename: cleanFilename
        )
        let domainManager = self.domainManager
        return try await loadCachedOrFetch(
            cacheKey: cacheKey,
            aid: aid,
            scrambleId: scrambleId,
            filename: cleanFilename,
            isCover: false,
            target: .cdnPool { domain in
                await domainManager.imageURL(photoId: cleanPhotoId, fileName: cleanFilename, domain: domain)
            }
        )
    }

    public func loadPage(
        aid: Int,
        photoId: String,
        pageIndex: Int,
        suffix: String = ".webp",
        scrambleId: Int = JMConstants.defaultScrambleId
    ) async throws -> UIImage {
        guard pageIndex >= 1 else {
            throw JMImageError.invalidURL("\(photoId)/page-\(pageIndex)")
        }
        let trimmedSuffix = suffix.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedSuffix: String
        if trimmedSuffix.isEmpty {
            normalizedSuffix = ".webp"
        } else if trimmedSuffix.hasPrefix(".") {
            normalizedSuffix = trimmedSuffix
        } else {
            normalizedSuffix = ".\(trimmedSuffix)"
        }

        let filename = String(format: "%05d%@", pageIndex, normalizedSuffix)
        return try await loadPage(
            aid: aid,
            photoId: photoId,
            filename: filename,
            scrambleId: scrambleId
        )
    }

    public func loadCover(albumId: String) async throws -> UIImage {
        let cleanAlbumId = Self.normalizedResourceID(albumId)
        guard !cleanAlbumId.isEmpty else {
            throw JMImageError.invalidURL("cover:\(albumId)")
        }

        let cacheKey = Self.coverCacheKey(albumId: cleanAlbumId)
        let domainManager = self.domainManager
        return try await loadCachedOrFetch(
            cacheKey: cacheKey,
            aid: 0,
            scrambleId: JMConstants.defaultScrambleId,
            filename: "cover.jpg",
            isCover: true,
            target: .cdnPool { domain in
                await domainManager.coverURL(albumId: cleanAlbumId, domain: domain)
            }
        )
    }

    public func loadImage(
        from url: URL,
        aid: Int = 0,
        scrambleId: Int = JMConstants.defaultScrambleId,
        filename: String? = nil
    ) async throws -> UIImage {
        let effectiveFilename = filename?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? filename!.trimmingCharacters(in: .whitespacesAndNewlines)
            : url.lastPathComponent
        let cacheKey = "url:\(url.absoluteString):\(aid):\(scrambleId)"

        return try await loadCachedOrFetch(
            cacheKey: cacheKey,
            aid: aid,
            scrambleId: scrambleId,
            filename: effectiveFilename,
            isCover: false,
            target: .directURL(url)
        )
    }

    // MARK: - Reader Preloading

    public static func preloadIndices(
        around currentIndex: Int,
        totalCount: Int,
        radius: Int = JMImageLoader.defaultPreloadRadius
    ) -> [Int] {
        guard totalCount > 0, radius > 0 else { return [] }

        var indices: [Int] = []
        indices.reserveCapacity(radius * 2)

        for offset in 1...radius {
            let forward = currentIndex + offset
            if forward >= 0 && forward < totalCount {
                indices.append(forward)
            }
            let backward = currentIndex - offset
            if backward >= 0 && backward < totalCount {
                indices.append(backward)
            }
        }
        return indices
    }

    public static func preloadIndices(
        around currentIndex: Int,
        totalCount: Int,
        forwardCount: Int,
        backwardCount: Int
    ) -> [Int] {
        let clampedForward = max(0, forwardCount)
        let clampedBackward = max(0, backwardCount)
        guard totalCount > 0, (clampedForward > 0 || clampedBackward > 0) else { return [] }

        var indices: [Int] = []
        indices.reserveCapacity(clampedForward + clampedBackward)

        var nextForward = 1
        var nextBackward = 1

        while nextForward <= clampedForward || nextBackward <= clampedBackward {
            // Interleave 2 forward pages per 1 backward page (+1, +2, -1, +3, +4, -2, +5, ...)
            for _ in 0..<2 where nextForward <= clampedForward {
                let forward = currentIndex + nextForward
                nextForward += 1
                if forward >= 0 && forward < totalCount {
                    indices.append(forward)
                }
            }

            if nextBackward <= clampedBackward {
                let backward = currentIndex - nextBackward
                nextBackward += 1
                if backward >= 0 && backward < totalCount {
                    indices.append(backward)
                }
            }
        }

        return indices
    }

    public func preloadPages(
        around currentIndex: Int,
        filenames: [String],
        aid: Int,
        photoId: String,
        scrambleId: Int = JMConstants.defaultScrambleId,
        radius: Int = JMImageLoader.defaultPreloadRadius
    ) async {
        let indices = Self.preloadIndices(around: currentIndex, totalCount: filenames.count, radius: radius)
        await preloadPageIndices(
            indices,
            filenames: filenames,
            aid: aid,
            photoId: photoId,
            scrambleId: scrambleId
        )
    }

    public func preloadPages(
        around currentIndex: Int,
        filenames: [String],
        aid: Int,
        photoId: String,
        scrambleId: Int = JMConstants.defaultScrambleId,
        forwardCount: Int,
        backwardCount: Int
    ) async {
        let indices = Self.preloadIndices(
            around: currentIndex,
            totalCount: filenames.count,
            forwardCount: forwardCount,
            backwardCount: backwardCount
        )
        await preloadPageIndices(
            indices,
            filenames: filenames,
            aid: aid,
            photoId: photoId,
            scrambleId: scrambleId
        )
    }

    private func preloadPageIndices(
        _ indices: [Int],
        filenames: [String],
        aid: Int,
        photoId: String,
        scrambleId: Int
    ) async {
        guard !indices.isEmpty else { return }

        await withTaskGroup(of: Void.self) { group in
            var nextIndex = 0
            let initialBatch = min(Self.defaultPreloadConcurrency, indices.count)

            while nextIndex < initialBatch {
                let pageIdx = indices[nextIndex]
                let filename = filenames[pageIdx]
                nextIndex += 1
                group.addTask {
                    guard !Task.isCancelled else { return }
                    _ = try? await self.loadPage(
                        aid: aid,
                        photoId: photoId,
                        filename: filename,
                        scrambleId: scrambleId
                    )
                }
            }

            while await group.next() != nil {
                guard !Task.isCancelled else {
                    group.cancelAll()
                    break
                }
                if nextIndex < indices.count {
                    let pageIdx = indices[nextIndex]
                    let filename = filenames[pageIdx]
                    nextIndex += 1
                    group.addTask {
                        guard !Task.isCancelled else { return }
                        _ = try? await self.loadPage(
                            aid: aid,
                            photoId: photoId,
                            filename: filename,
                            scrambleId: scrambleId
                        )
                    }
                }
            }
        }
    }

    public func schedulePreload(
        around currentIndex: Int,
        filenames: [String],
        aid: Int,
        photoId: String,
        scrambleId: Int = JMConstants.defaultScrambleId,
        radius: Int = JMImageLoader.defaultPreloadRadius
    ) {
        let cleanPhotoId = Self.normalizedResourceID(photoId)
        preloadTasks[cleanPhotoId]?.cancel()
        preloadTasks[cleanPhotoId] = Task {
            await self.preloadPages(
                around: currentIndex,
                filenames: filenames,
                aid: aid,
                photoId: cleanPhotoId,
                scrambleId: scrambleId,
                radius: radius
            )
        }
    }

    public func schedulePreload(
        around currentIndex: Int,
        filenames: [String],
        aid: Int,
        photoId: String,
        scrambleId: Int = JMConstants.defaultScrambleId,
        forwardCount: Int,
        backwardCount: Int
    ) {
        let cleanPhotoId = Self.normalizedResourceID(photoId)
        preloadTasks[cleanPhotoId]?.cancel()
        preloadTasks[cleanPhotoId] = Task {
            await self.preloadPages(
                around: currentIndex,
                filenames: filenames,
                aid: aid,
                photoId: cleanPhotoId,
                scrambleId: scrambleId,
                forwardCount: forwardCount,
                backwardCount: backwardCount
            )
        }
    }

    public func cancelPreloads(forPhotoId photoId: String? = nil) {
        if let photoId {
            let cleanPhotoId = Self.normalizedResourceID(photoId)
            preloadTasks.removeValue(forKey: cleanPhotoId)?.cancel()
        } else {
            for task in preloadTasks.values {
                task.cancel()
            }
            preloadTasks.removeAll()
        }
    }

    // MARK: - Cache Inspection & Cleanup

    public func isCachedInMemory(forKey key: String) -> Bool {
        memoryCache.object(forKey: key) != nil || coverMemoryCache.object(forKey: key) != nil
    }

    public func isPageCachedInMemory(
        aid: Int,
        photoId: String,
        filename: String,
        scrambleId: Int = JMConstants.defaultScrambleId
    ) -> Bool {
        let key = pageCacheKey(aid: aid, photoId: photoId, filename: filename, scrambleId: scrambleId)
        return isCachedInMemory(forKey: key)
    }

    public func hasDiskCache(
        aid: Int,
        photoId: String,
        filename: String,
        scrambleId: Int = JMConstants.defaultScrambleId
    ) -> Bool {
        let key = pageCacheKey(aid: aid, photoId: photoId, filename: filename, scrambleId: scrambleId)
        let fileURL = cacheFileURL(forKey: key)
        return diskCoordinator.withLock {
            FileManager.default.fileExists(atPath: fileURL.path)
        }
    }

    public func diskCacheFileURL(
        aid: Int,
        photoId: String,
        filename: String,
        scrambleId: Int = JMConstants.defaultScrambleId
    ) -> URL {
        let key = pageCacheKey(aid: aid, photoId: photoId, filename: filename, scrambleId: scrambleId)
        return cacheFileURL(forKey: key)
    }

    public func clearMemoryCache() {
        memoryCache.removeAllObjects()
        coverMemoryCache.removeAllObjects()
    }

    public func clearDiskCache() throws {
        for task in pendingDiskWrites.values {
            task.cancel()
        }
        activeEvictionTask?.cancel()
        activeEvictionTask = nil
        activeEvictionTaskId = nil
        writesSinceLastEviction = 0

        try diskCoordinator.clearCacheDirectory(at: cacheDirectoryURL)
    }

    public func clearAllCaches() throws {
        clearMemoryCache()
        try clearDiskCache()
    }

    public func diskCacheLimitMB() -> Int {
        configuredDiskCacheLimitMB
    }

    public func setDiskCacheLimitMB(_ limitMB: Int) async {
        let clamped = Self.clampDiskCacheLimitMB(limitMB)
        configuredDiskCacheLimitMB = clamped
        diskCacheLimitBytesOverride = nil
        let defaults = Self.makeUserDefaults(suiteName: userDefaultsSuiteName)
        defaults.set(clamped, forKey: Self.diskCacheLimitMBDefaultsKey)
        await evictDiskCacheIfNeeded()
    }

    public func evictDiskCacheIfNeeded() async {
        while let inFlight = activeEvictionTask {
            await inFlight.value
        }

        let maxBytes = effectiveDiskCacheLimitBytes()
        let cacheDir = cacheDirectoryURL
        let coordinator = diskCoordinator
        let expectedGeneration = coordinator.currentGeneration()
        let taskId = UUID()
        let task = Task.detached(priority: .utility) {
            Self.evictDiskCacheOffActor(
                cacheDirectoryURL: cacheDir,
                maxBytes: maxBytes,
                diskCoordinator: coordinator,
                expectedGeneration: expectedGeneration
            )
        }
        activeEvictionTask = task
        activeEvictionTaskId = taskId
        await task.value
        if activeEvictionTaskId == taskId {
            activeEvictionTask = nil
            activeEvictionTaskId = nil
            lastEvictionAt = Date()
            writesSinceLastEviction = 0
        }
    }

    public func flushPendingDiskWrites() async {
        while !pendingDiskWrites.isEmpty || activeEvictionTask != nil {
            let writeTasks = Array(pendingDiskWrites.values)
            let eviction = activeEvictionTask
            for task in writeTasks {
                await task.value
            }
            if let eviction {
                await eviction.value
            }
        }
    }

    public func diskCacheByteCount() -> Int64 {
        let cacheDir = cacheDirectoryURL
        return diskCoordinator.withLock {
            let fm = FileManager.default
            guard let enumerator = fm.enumerator(
                at: cacheDir,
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
    }

    internal func pageCacheKey(
        aid: Int,
        photoId: String,
        filename: String,
        scrambleId: Int = JMConstants.defaultScrambleId
    ) -> String {
        let cleanPhotoId = Self.normalizedResourceID(photoId)
        let cleanFilename = filename
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return Self.pageCacheKey(
            aid: aid,
            scrambleId: scrambleId,
            photoId: cleanPhotoId,
            filename: cleanFilename
        )
    }

    // MARK: - Private Fetch & Cache Helpers

    private func loadCachedOrFetch(
        cacheKey: String,
        aid: Int,
        scrambleId: Int,
        filename: String,
        isCover: Bool,
        target: ImageFetchTarget
    ) async throws -> UIImage {
        try Task.checkCancellation()

        if isCover {
            if let cached = coverMemoryCache.object(forKey: cacheKey) {
                return cached
            }
        } else {
            if let cached = memoryCache.object(forKey: cacheKey) {
                return cached
            }
        }

        // Deduplicate concurrent disk reads and network fetches for the same key while
        // honoring cooperative cancellation independently per waiter.
        let entry: InFlightEntry
        if let existingEntry = inFlightTasks[cacheKey] {
            entry = existingEntry
        } else {
            let entryId = UUID()
            let newEntry = InFlightEntry(id: entryId)
            inFlightTasks[cacheKey] = newEntry
            entry = newEntry
        }

        let entryId = entry.id
        let waiterId = UUID()
        entry.pendingRegistrations += 1

        if entry.task == nil {
            entry.task = Task<UIImage, Error> {
                do {
                    let image = try await self.resolveFromDiskOrNetwork(
                        cacheKey: cacheKey,
                        aid: aid,
                        scrambleId: scrambleId,
                        filename: filename,
                        isCover: isCover,
                        target: target
                    )
                    self.completeInFlightEntry(cacheKey: cacheKey, entryId: entryId, result: .success(image))
                    return image
                } catch {
                    self.completeInFlightEntry(cacheKey: cacheKey, entryId: entryId, result: .failure(error))
                    throw error
                }
            }
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.registerInFlightWaiter(
                    entry: entry,
                    cacheKey: cacheKey,
                    waiterId: waiterId,
                    continuation: continuation
                )
            }
        } onCancel: {
            Task {
                await self.cancelInFlightWaiter(cacheKey: cacheKey, entryId: entryId, waiterId: waiterId)
            }
        }
    }

    private func registerInFlightWaiter(
        entry: InFlightEntry,
        cacheKey: String,
        waiterId: UUID,
        continuation: CheckedContinuation<UIImage, Error>
    ) {
        entry.pendingRegistrations = max(0, entry.pendingRegistrations - 1)

        if Task.isCancelled {
            continuation.resume(throwing: CancellationError())
            cancelEntryIfUnobserved(entry, cacheKey: cacheKey)
            return
        }

        if let outcome = entry.outcome {
            continuation.resume(with: outcome)
            return
        }

        entry.waiters[waiterId] = continuation
    }

    private func cancelInFlightWaiter(cacheKey: String, entryId: UUID, waiterId: UUID) {
        guard let entry = inFlightTasks[cacheKey], entry.id == entryId else {
            return
        }
        if let continuation = entry.waiters.removeValue(forKey: waiterId) {
            continuation.resume(throwing: CancellationError())
        }
        cancelEntryIfUnobserved(entry, cacheKey: cacheKey)
    }

    private func cancelEntryIfUnobserved(_ entry: InFlightEntry, cacheKey: String) {
        guard entry.waiters.isEmpty, entry.pendingRegistrations == 0, entry.outcome == nil else {
            return
        }
        if inFlightTasks[cacheKey]?.id == entry.id {
            inFlightTasks.removeValue(forKey: cacheKey)
        }
        entry.task?.cancel()
    }

    private func completeInFlightEntry(
        cacheKey: String,
        entryId: UUID,
        result: Result<UIImage, Error>
    ) {
        guard let entry = inFlightTasks[cacheKey], entry.id == entryId else {
            return
        }
        entry.outcome = result
        inFlightTasks.removeValue(forKey: cacheKey)
        let waiters = entry.waiters
        entry.waiters.removeAll()
        for continuation in waiters.values {
            continuation.resume(with: result)
        }
    }

    private func resolveFromDiskOrNetwork(
        cacheKey: String,
        aid: Int,
        scrambleId: Int,
        filename: String,
        isCover: Bool,
        target: ImageFetchTarget
    ) async throws -> UIImage {
        let diskURL = cacheFileURL(forKey: cacheKey)
        let coordinator = diskCoordinator
        if let diskImage = try await Self.runOffActor({
            try Self.readValidDiskImageOffActor(
                fileURL: diskURL,
                isCover: isCover,
                coverMaxPixelSize: Self.coverMaxPixelSize,
                diskCoordinator: coordinator
            )
        }) {
            storeInMemoryCache(diskImage, forKey: cacheKey, isCover: isCover)
            return diskImage
        }

        switch target {
        case let .cdnPool(urlBuilder):
            return try await fetchAcrossCandidateCDNs(
                cacheKey: cacheKey,
                aid: aid,
                scrambleId: scrambleId,
                filename: filename,
                isCover: isCover,
                urlBuilder: urlBuilder
            )
        case let .directURL(url):
            return try await fetchSingleURL(
                url: url,
                cacheKey: cacheKey,
                aid: aid,
                scrambleId: scrambleId,
                filename: filename,
                isCover: isCover
            )
        }
    }

    private func fetchAcrossCandidateCDNs(
        cacheKey: String,
        aid: Int,
        scrambleId: Int,
        filename: String,
        isCover: Bool,
        urlBuilder: @Sendable (_ domain: String) async -> URL?
    ) async throws -> UIImage {
        let snapshot = await domainManager.candidateImageDomainsWithEpoch()
        let candidates = snapshot.domains
        guard !candidates.isEmpty else {
            throw JMImageError.allDomainsFailed(lastError: "No candidate image CDN domains available")
        }

        let headers = await domainManager.imageHeaders()
        let diskURL = cacheFileURL(forKey: cacheKey)
        let outputFmt = outputFormat
        var lastError: Error?

        for domain in candidates {
            try Task.checkCancellation()

            guard let url = await urlBuilder(domain) else {
                lastError = JMImageError.invalidURL(domain)
                continue
            }

            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.timeoutInterval = requestTimeout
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
                if error is CancellationError || (error as? URLError)?.code == .cancelled {
                    throw error
                }
                lastError = error
                if Self.isDomainLevelTransportError(error) {
                    await domainManager.reportImageFailure(
                        failedDomain: domain,
                        statusCode: nil,
                        persist: false,
                        expectedEpoch: snapshot.epoch
                    )
                }
                continue
            }

            guard response.statusCode == 200 else {
                lastError = JMImageError.httpStatus(response.statusCode, domain: domain)
                if JMDomainManager.shouldFailover(statusCode: response.statusCode) {
                    await domainManager.reportImageFailure(
                        failedDomain: domain,
                        statusCode: response.statusCode,
                        persist: true,
                        expectedEpoch: snapshot.epoch
                    )
                }
                continue
            }

            // Reject HTML error/challenge pages returned with HTTP 200 before decoding or disk writes.
            guard JMImageDescrambler.isValidImageMagic(data) else {
                lastError = JMImageError.invalidImageMagic
                // Pass `nil` because shouldFailover(statusCode: 200) is false; invalid magic still requires CDN rotation.
                await domainManager.reportImageFailure(
                    failedDomain: domain,
                    statusCode: nil,
                    persist: true,
                    expectedEpoch: snapshot.epoch
                )
                continue
            }

            let decoded: DecodedNetworkImage
            do {
                decoded = try await Self.runOffActor {
                    try Self.decodeNetworkImageOffActor(
                        data: data,
                        aid: aid,
                        scrambleId: scrambleId,
                        filename: filename,
                        outputFormat: outputFmt,
                        isCover: isCover,
                        coverMaxPixelSize: Self.coverMaxPixelSize
                    )
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                await domainManager.reportImageFailure(
                    failedDomain: domain,
                    statusCode: nil,
                    persist: true,
                    expectedEpoch: snapshot.epoch
                )
                continue
            }

            storeInMemoryCache(decoded.image, forKey: cacheKey, isCover: isCover)
            scheduleAsyncDiskWrite(decoded.diskPayload, to: diskURL, outputFormat: outputFmt)
            await domainManager.reportImageSuccess(domain)
            if domain != candidates.first {
                failoverCounter.increment()
                await domainManager.promoteImageDomainAfterFailover(domain, expectedEpoch: snapshot.epoch)
            }
            return decoded.image
        }

        throw JMImageError.allDomainsFailed(lastError: lastError?.localizedDescription ?? "All image CDN domains failed")
    }

    private func fetchSingleURL(
        url: URL,
        cacheKey: String,
        aid: Int,
        scrambleId: Int,
        filename: String,
        isCover: Bool
    ) async throws -> UIImage {
        try Task.checkCancellation()

        let headers = await domainManager.imageHeaders()
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = requestTimeout
        request.httpShouldHandleCookies = false
        for (header, value) in headers {
            request.setValue(value, forHTTPHeaderField: header)
        }
        if request.value(forHTTPHeaderField: "Accept-Encoding") == nil {
            request.setValue(JMConstants.imageAcceptEncoding, forHTTPHeaderField: "Accept-Encoding")
        }

        let (data, response) = try await transport.data(for: request)
        let domain = url.host ?? ""
        guard response.statusCode == 200 else {
            throw JMImageError.httpStatus(response.statusCode, domain: domain)
        }

        guard JMImageDescrambler.isValidImageMagic(data) else {
            throw JMImageError.invalidImageMagic
        }

        let diskURL = cacheFileURL(forKey: cacheKey)
        let outputFmt = outputFormat
        let decoded = try await Self.runOffActor {
            try Self.decodeNetworkImageOffActor(
                data: data,
                aid: aid,
                scrambleId: scrambleId,
                filename: filename,
                outputFormat: outputFmt,
                isCover: isCover,
                coverMaxPixelSize: Self.coverMaxPixelSize
            )
        }
        storeInMemoryCache(decoded.image, forKey: cacheKey, isCover: isCover)
        scheduleAsyncDiskWrite(decoded.diskPayload, to: diskURL, outputFormat: outputFmt)
        return decoded.image
    }

    private func storeInMemoryCache(_ image: UIImage, forKey key: String, isCover: Bool) {
        let cost = Self.imageMemoryCost(image)
        if isCover {
            coverMemoryCache.setObject(image, forKey: key, cost: cost)
        } else {
            memoryCache.setObject(image, forKey: key, cost: cost)
        }
    }

    private func effectiveDiskCacheLimitBytes() -> Int64 {
        if let override = diskCacheLimitBytesOverride {
            return max(Int64(0), override)
        }
        return Int64(configuredDiskCacheLimitMB) * 1024 * 1024
    }

    private func scheduleAsyncDiskWrite(
        _ payload: DiskWritePayload,
        to diskURL: URL,
        outputFormat: JMImageOutputFormat
    ) {
        let writeId = UUID()
        let cacheDir = cacheDirectoryURL
        let coordinator = diskCoordinator
        let expectedGeneration = coordinator.currentGeneration()

        let task = Task.detached(priority: .utility) {
            let didWrite: Bool
            if Task.isCancelled || coordinator.currentGeneration() != expectedGeneration {
                didWrite = false
            } else {
                let encodedData: Data?
                switch payload {
                case let .rawData(data):
                    encodedData = data
                case let .encodeImage(image):
                    encodedData = try? JMImageDescrambler.encodeImage(image, format: outputFormat)
                }

                if let encodedData, !Task.isCancelled {
                    didWrite = coordinator.performIfCurrent(expectedGeneration: expectedGeneration) {
                        guard !Task.isCancelled else { return false }
                        return Self.writeValidatedDiskDataOffActor(
                            encodedData,
                            to: diskURL,
                            cacheDirectoryURL: cacheDir
                        )
                    } ?? false
                } else {
                    didWrite = false
                }
            }

            await self.finishPendingDiskWrite(
                id: writeId,
                didWrite: didWrite,
                expectedGeneration: expectedGeneration
            )
        }
        pendingDiskWrites[writeId] = task
    }

    private func finishPendingDiskWrite(
        id: UUID,
        didWrite: Bool,
        expectedGeneration: UInt64
    ) {
        pendingDiskWrites.removeValue(forKey: id)
        guard didWrite, diskCoordinator.currentGeneration() == expectedGeneration else { return }
        writesSinceLastEviction += 1
        scheduleThrottledEvictionIfNeeded()
    }

    private func scheduleThrottledEvictionIfNeeded() {
        guard activeEvictionTask == nil else { return }
        let now = Date()
        let intervalElapsed = lastEvictionAt.map { now.timeIntervalSince($0) >= Self.evictionMinInterval } ?? true
        guard writesSinceLastEviction >= Self.evictionWriteThreshold || intervalElapsed else {
            return
        }

        writesSinceLastEviction = 0
        lastEvictionAt = now
        let maxBytes = effectiveDiskCacheLimitBytes()
        let cacheDir = cacheDirectoryURL
        let coordinator = diskCoordinator
        let expectedGeneration = coordinator.currentGeneration()
        let taskId = UUID()
        let task = Task.detached(priority: .utility) {
            Self.evictDiskCacheOffActor(
                cacheDirectoryURL: cacheDir,
                maxBytes: maxBytes,
                diskCoordinator: coordinator,
                expectedGeneration: expectedGeneration
            )
            await self.finishScheduledEviction(taskId: taskId)
        }
        activeEvictionTask = task
        activeEvictionTaskId = taskId
    }

    private func finishScheduledEviction(taskId: UUID) {
        if activeEvictionTaskId == taskId {
            activeEvictionTask = nil
            activeEvictionTaskId = nil
        }
    }

    private nonisolated func cacheFileURL(forKey key: String) -> URL {
        cacheDirectoryURL.appendingPathComponent("\(JMCrypto.md5Hex(key)).img", isDirectory: false)
    }

    // MARK: - Off-Actor Image & Disk Workers

    private nonisolated static func runOffActor<T: Sendable>(
        _ operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try operation()
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private nonisolated static func readValidDiskImageOffActor(
        fileURL: URL,
        isCover: Bool,
        coverMaxPixelSize: Int,
        diskCoordinator: JMDiskCacheCoordinator
    ) throws -> UIImage? {
        try Task.checkCancellation()
        let readGeneration = diskCoordinator.currentGeneration()
        guard let data: Data = diskCoordinator.performIfCurrent(expectedGeneration: readGeneration, {
            guard FileManager.default.fileExists(atPath: fileURL.path) else {
                return nil
            }
            return try? Data(contentsOf: fileURL)
        }) ?? nil else {
            return nil
        }
        try Task.checkCancellation()

        guard JMImageDescrambler.isValidImageMagic(data) else {
            _ = diskCoordinator.performIfCurrent(expectedGeneration: readGeneration) {
                try? FileManager.default.removeItem(at: fileURL)
            }
            return nil
        }

        do {
            let image: UIImage
            if isCover {
                image = try JMImageDescrambler.decodeThumbnailImage(data, maxPixelSize: coverMaxPixelSize)
            } else {
                image = try JMImageDescrambler.decodeImage(data)
            }
            // Touch modification date on disk cache hit so LRU eviction reflects recency.
            _ = diskCoordinator.performIfCurrent(expectedGeneration: readGeneration) {
                try? FileManager.default.setAttributes(
                    [.modificationDate: Date()],
                    ofItemAtPath: fileURL.path
                )
            }
            return image
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            _ = diskCoordinator.performIfCurrent(expectedGeneration: readGeneration) {
                try? FileManager.default.removeItem(at: fileURL)
            }
            return nil
        }
    }

    private nonisolated static func decodeNetworkImageOffActor(
        data: Data,
        aid: Int,
        scrambleId: Int,
        filename: String,
        outputFormat: JMImageOutputFormat,
        isCover: Bool,
        coverMaxPixelSize: Int
    ) throws -> DecodedNetworkImage {
        try Task.checkCancellation()
        if isCover {
            let thumbnail = try JMImageDescrambler.decodeThumbnailImage(
                data,
                maxPixelSize: coverMaxPixelSize
            )
            try Task.checkCancellation()
            return DecodedNetworkImage(image: thumbnail, diskPayload: .rawData(data))
        } else {
            let result = try JMImageDescrambler.descrambleImageForDisplay(
                data: data,
                aid: aid,
                scrambleId: scrambleId,
                filename: filename,
                outputFormat: outputFormat
            )
            try Task.checkCancellation()
            let payload: DiskWritePayload
            if let passthrough = result.passthroughData {
                payload = .rawData(passthrough)
            } else {
                payload = .encodeImage(result.image)
            }
            return DecodedNetworkImage(image: result.image, diskPayload: payload)
        }
    }

    @discardableResult
    private nonisolated static func writeValidatedDiskDataOffActor(
        _ data: Data,
        to fileURL: URL,
        cacheDirectoryURL: URL
    ) -> Bool {
        guard JMImageDescrambler.isValidImageMagic(data) else { return false }
        let fm = FileManager.default
        if !fm.fileExists(atPath: cacheDirectoryURL.path) {
            try? fm.createDirectory(at: cacheDirectoryURL, withIntermediateDirectories: true)
        }
        do {
            try data.write(to: fileURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    private nonisolated static func evictDiskCacheOffActor(
        cacheDirectoryURL: URL,
        maxBytes: Int64,
        diskCoordinator: JMDiskCacheCoordinator,
        expectedGeneration: UInt64
    ) {
        let limit = max(Int64(0), maxBytes)
        _ = diskCoordinator.performIfCurrent(expectedGeneration: expectedGeneration) {
            guard !Task.isCancelled else { return }
            let fm = FileManager.default
            guard let enumerator = fm.enumerator(
                at: cacheDirectoryURL,
                includingPropertiesForKeys: [
                    .isRegularFileKey,
                    .fileSizeKey,
                    .contentModificationDateKey,
                    .creationDateKey,
                ],
                options: [.skipsHiddenFiles]
            ) else {
                return
            }

            struct CacheFileEntry {
                let url: URL
                let size: Int64
                let lastUsed: Date
            }

            var entries: [CacheFileEntry] = []
            var totalBytes: Int64 = 0

            for case let fileURL as URL in enumerator {
                if Task.isCancelled { return }
                guard fileURL.pathExtension.lowercased() == "img",
                      let values = try? fileURL.resourceValues(forKeys: [
                          .isRegularFileKey,
                          .fileSizeKey,
                          .contentModificationDateKey,
                          .creationDateKey,
                      ]),
                      values.isRegularFile == true,
                      let fileSize = values.fileSize else {
                    continue
                }
                let size = Int64(fileSize)
                let lastUsed = values.contentModificationDate ?? values.creationDate ?? .distantPast
                entries.append(CacheFileEntry(url: fileURL, size: size, lastUsed: lastUsed))
                totalBytes += size
            }

            guard totalBytes > limit else { return }

            entries.sort { lhs, rhs in
                if lhs.lastUsed != rhs.lastUsed {
                    return lhs.lastUsed < rhs.lastUsed
                }
                return lhs.url.lastPathComponent < rhs.url.lastPathComponent
            }

            for entry in entries {
                if Task.isCancelled || totalBytes <= limit {
                    break
                }
                if (try? fm.removeItem(at: entry.url)) != nil {
                    totalBytes -= entry.size
                }
            }
        }
    }

    private nonisolated static func makeUserDefaults(suiteName: String?) -> UserDefaults {
        if let suiteName, let suite = UserDefaults(suiteName: suiteName) {
            return suite
        }
        return .standard
    }

    private nonisolated static func clampDiskCacheLimitMB(_ value: Int) -> Int {
        let lower = diskCacheLimitOptionsMB.first ?? 250
        let upper = diskCacheLimitOptionsMB.last ?? 2048
        return min(max(value, lower), upper)
    }

    private nonisolated static func loadDiskCacheLimitMB(suiteName: String?) -> Int {
        let defaults = makeUserDefaults(suiteName: suiteName)
        let stored = defaults.integer(forKey: diskCacheLimitMBDefaultsKey)
        guard stored > 0 else {
            return defaultDiskCacheLimitMB
        }
        return clampDiskCacheLimitMB(stored)
    }

    private nonisolated static func imageMemoryCost(_ image: UIImage) -> Int {
        if let cgImage = image.cgImage {
            return max(1, cgImage.bytesPerRow * cgImage.height)
        }
        let scale = max(1.0, image.scale)
        let width = Int(image.size.width * scale)
        let height = Int(image.size.height * scale)
        return max(1, width * height * 4)
    }

    private nonisolated static func coverCacheKey(albumId: String) -> String {
        "cover:\(albumId)"
    }

    private nonisolated static func pageCacheKey(
        aid: Int,
        scrambleId: Int,
        photoId: String,
        filename: String
    ) -> String {
        "page:\(aid):\(scrambleId):\(photoId):\(filename)"
    }

    private nonisolated static func normalizedResourceID(_ raw: String) -> String {
        if let parsed = try? JMIdentifier.parse(raw), !parsed.isEmpty {
            return parsed
        }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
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
}
