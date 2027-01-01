import XCTest
import UIKit
@testable import JMReader

private struct RecordedImageRequest: Sendable {
    let url: URL
    let host: String
    let path: String
    let headers: [String: String]
    let httpShouldHandleCookies: Bool

    func header(_ name: String) -> String? {
        if let exact = headers[name] {
            return exact
        }
        return headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}

private struct MockImageResponse: Sendable {
    let statusCode: Int
    let data: Data
}

private actor MockImageHTTPTransport: JMHTTPTransport {
    typealias Handler = @Sendable (_ request: RecordedImageRequest, _ callIndex: Int) async throws -> MockImageResponse

    private var handler: Handler
    private var recorded: [RecordedImageRequest] = []

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    func setHandler(_ newHandler: @escaping Handler) {
        self.handler = newHandler
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url else {
            throw JMImageError.invalidURL("<nil>")
        }
        let snapshot = RecordedImageRequest(
            url: url,
            host: url.host ?? "",
            path: url.path,
            headers: request.allHTTPHeaderFields ?? [:],
            httpShouldHandleCookies: request.httpShouldHandleCookies
        )
        let index = recorded.count
        recorded.append(snapshot)

        let result = try await handler(snapshot, index)
        let response = HTTPURLResponse(
            url: url,
            statusCode: result.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        )!
        return (result.data, response)
    }

    func requests() -> [RecordedImageRequest] {
        recorded
    }

    func requestCount() -> Int {
        recorded.count
    }
}

final class JMImageLoaderTests: XCTestCase {
    // 8x12 lossless WebP fixture (top 6 rows red, bottom 6 rows blue)
    private let webpFixtureData = Data(
        base64Encoded: "UklGRigAAABXRUJQVlA4TBsAAAAvB8ACAA8Q87//8x8OFKRtwNS/6V0REf0PHQcA"
    )!

    private func makeTestEnvironment(
        memoryCacheLimit: Int = JMImageLoader.defaultMemoryCacheLimit,
        memoryCacheTotalCostLimit: Int = JMImageLoader.defaultMemoryCacheTotalCostLimit,
        diskCacheLimitBytesOverride: Int64? = nil,
        suiteName overrideSuiteName: String? = nil,
        cacheDir overrideCacheDir: URL? = nil,
        handler: @escaping MockImageHTTPTransport.Handler
    ) -> (loader: JMImageLoader, domainManager: JMDomainManager, transport: MockImageHTTPTransport, cacheDir: URL, suiteName: String) {
        let suiteName = overrideSuiteName ?? "test.JMImageLoaderTests.\(UUID().uuidString)"
        let tempDir = overrideCacheDir ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("JMImageLoaderTests-\(UUID().uuidString)", isDirectory: true)

        if overrideSuiteName == nil {
            addTeardownBlock {
                UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
                UserDefaults.standard.removePersistentDomain(forName: suiteName)
            }
        }
        if overrideCacheDir == nil {
            addTeardownBlock {
                try? FileManager.default.removeItem(at: tempDir)
            }
        }

        let transport = MockImageHTTPTransport(handler: handler)
        let domainManager = JMDomainManager(
            transport: transport,
            userDefaultsSuiteName: suiteName
        )
        let loader = JMImageLoader(
            domainManager: domainManager,
            transport: transport,
            cacheDirectoryURL: tempDir,
            memoryCacheLimit: memoryCacheLimit,
            outputFormat: .png,
            memoryCacheTotalCostLimit: memoryCacheTotalCostLimit,
            userDefaultsSuiteName: suiteName,
            diskCacheLimitBytesOverride: diskCacheLimitBytesOverride
        )
        return (loader, domainManager, transport, tempDir, suiteName)
    }

    // MARK: - Headers & Dynamic Referer

    func testLoadPageAttachesXRequestedWithAndDynamicRefererHeaders() async throws {
        let fixture = webpFixtureData
        let env = makeTestEnvironment { _, _ in
            MockImageResponse(statusCode: 200, data: fixture)
        }

        let img1 = try await env.loader.loadPage(aid: 350000, photoId: "350000", filename: "00001.webp")
        XCTAssertEqual(img1.cgImage?.width, 8)
        XCTAssertEqual(img1.cgImage?.height, 12)

        await env.domainManager.selectApiDomain("https://www.cdnutc.cc/")
        let img2 = try await env.loader.loadPage(aid: 350000, photoId: "350000", pageIndex: 2)
        XCTAssertEqual(img2.cgImage?.width, 8)

        let requests = await env.transport.requests()
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[0].path, "/media/photos/350000/00001.webp")
        XCTAssertEqual(requests[0].header("X-Requested-With"), "com.JMComic3.app")
        XCTAssertEqual(requests[0].header("Referer"), "https://\(JMConstants.builtinApiDomains[0])")

        XCTAssertEqual(requests[1].path, "/media/photos/350000/00002.webp")
        XCTAssertEqual(requests[1].header("X-Requested-With"), "com.JMComic3.app")
        XCTAssertEqual(requests[1].header("Referer"), "https://www.cdnutc.cc")
    }

    // MARK: - HTML Error Rejection & CDN Failover

    func testHTMLResponseTriggersCDNFailoverAndNeverPollutesCache() async throws {
        let fixture = webpFixtureData
        let htmlError = Data("<html><body>Cloudflare Challenge</body></html>".utf8)
        let env = makeTestEnvironment { _, index in
            switch index {
            case 0:
                return MockImageResponse(statusCode: 200, data: htmlError)
            case 1:
                return MockImageResponse(statusCode: 403, data: Data("Forbidden".utf8))
            default:
                return MockImageResponse(statusCode: 200, data: fixture)
            }
        }

        let image = try await env.loader.loadPage(aid: 350000, photoId: "350000", filename: "00001.webp")
        XCTAssertEqual(image.cgImage?.width, 8)
        XCTAssertEqual(image.cgImage?.height, 12)

        let requests = await env.transport.requests()
        XCTAssertEqual(requests.count, 3)
        XCTAssertEqual(requests[0].host, JMConstants.builtinImageDomains[0])
        XCTAssertEqual(requests[1].host, JMConstants.builtinImageDomains[1])
        XCTAssertEqual(requests[2].host, JMConstants.builtinImageDomains[2])

        let activeCDN = await env.domainManager.currentImageDomain()
        XCTAssertEqual(activeCDN, JMConstants.builtinImageDomains[2])

        await env.loader.flushPendingDiskWrites()
        let hasDisk = await env.loader.hasDiskCache(aid: 350000, photoId: "350000", filename: "00001.webp")
        XCTAssertTrue(hasDisk)

        // When every CDN returns HTTP 200 HTML, loader throws and leaves 0 bytes in disk cache.
        let allHTML = makeTestEnvironment { _, _ in
            MockImageResponse(statusCode: 200, data: htmlError)
        }
        do {
            _ = try await allHTML.loader.loadPage(aid: 350000, photoId: "350000", filename: "00001.webp")
            XCTFail("Expected loadPage to throw when all CDNs return HTML")
        } catch {
            // Expected
        }
        await allHTML.loader.flushPendingDiskWrites()
        let leakedDisk = await allHTML.loader.hasDiskCache(aid: 350000, photoId: "350000", filename: "00001.webp")
        XCTAssertFalse(leakedDisk)
        let byteCount = await allHTML.loader.diskCacheByteCount()
        XCTAssertEqual(byteCount, 0)
    }

    // MARK: - NSCache (15 limit), Disk Cache & Corrupt Eviction

    func testMemoryCacheDiskCacheAndCorruptDiskEviction() async throws {
        let fixture = webpFixtureData
        let env = makeTestEnvironment { _, _ in
            MockImageResponse(statusCode: 200, data: fixture)
        }
        XCTAssertEqual(env.loader.memoryCacheLimit, 15)

        // 1. Cold load hits network and populates both memory and disk cache.
        _ = try await env.loader.loadPage(aid: 350000, photoId: "350000", filename: "00001.webp")
        await env.loader.flushPendingDiskWrites()
        let countAfterFirst = await env.transport.requestCount()
        XCTAssertEqual(countAfterFirst, 1)

        let cachedInMem = await env.loader.isPageCachedInMemory(
            aid: 350000,
            photoId: "350000",
            filename: "00001.webp"
        )
        XCTAssertTrue(cachedInMem)

        let diskURL = await env.loader.diskCacheFileURL(
            aid: 350000,
            photoId: "350000",
            filename: "00001.webp"
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: diskURL.path))

        // 2. Remove disk file; second load must still succeed from NSCache with 0 network calls.
        try FileManager.default.removeItem(at: diskURL)
        _ = try await env.loader.loadPage(aid: 350000, photoId: "350000", filename: "00001.webp")
        let countAfterMemoryHit = await env.transport.requestCount()
        XCTAssertEqual(countAfterMemoryHit, 1)

        // 3. Clear memory cache, restore valid disk cache via load, then test fresh loader cold-memory disk hit.
        await env.loader.clearMemoryCache()
        _ = try await env.loader.loadPage(aid: 350000, photoId: "350000", filename: "00001.webp")
        await env.loader.flushPendingDiskWrites()
        let countAfterRefetch = await env.transport.requestCount()
        XCTAssertEqual(countAfterRefetch, 2)

        let coldLoader = JMImageLoader(
            domainManager: env.domainManager,
            transport: env.transport,
            cacheDirectoryURL: env.cacheDir,
            outputFormat: .png,
            userDefaultsSuiteName: env.suiteName
        )
        let diskLoaded = try await coldLoader.loadPage(aid: 350000, photoId: "350000", filename: "00001.webp")
        XCTAssertEqual(diskLoaded.cgImage?.width, 8)
        let countAfterDiskHit = await env.transport.requestCount()
        XCTAssertEqual(countAfterDiskHit, 2)

        // 4. Corrupt the disk cache file with HTML bytes -> loader must reject/evict it and re-fetch cleanly.
        try Data("<html>corrupted cache</html>".utf8).write(to: diskURL, options: .atomic)
        await coldLoader.clearMemoryCache()

        let recovered = try await coldLoader.loadPage(aid: 350000, photoId: "350000", filename: "00001.webp")
        XCTAssertEqual(recovered.cgImage?.width, 8)
        let countAfterEviction = await env.transport.requestCount()
        XCTAssertEqual(countAfterEviction, 3)

        await coldLoader.flushPendingDiskWrites()
        let repairedDiskBytes = try Data(contentsOf: diskURL)
        XCTAssertTrue(JMImageDescrambler.isValidImageMagic(repairedDiskBytes))
    }

    // MARK: - Preloading (±3 Neighbor Pages)

    func testPreloadIndicesAndPreloadPagesWarmsThreePagesForwardAndBackward() async throws {
        XCTAssertEqual(JMImageLoader.preloadIndices(around: 0, totalCount: 10), [1, 2, 3])
        XCTAssertEqual(JMImageLoader.preloadIndices(around: 4, totalCount: 10), [5, 3, 6, 2, 7, 1])
        XCTAssertEqual(JMImageLoader.preloadIndices(around: 9, totalCount: 10), [8, 7, 6])
        XCTAssertEqual(JMImageLoader.preloadIndices(around: 0, totalCount: 0), [])

        let fixture = webpFixtureData
        let env = makeTestEnvironment { _, _ in
            MockImageResponse(statusCode: 200, data: fixture)
        }
        let filenames = (1...10).map { String(format: "%05d.webp", $0) }

        await env.loader.preloadPages(
            around: 4,
            filenames: filenames,
            aid: 500000,
            photoId: "500000"
        )
        await env.loader.flushPendingDiskWrites()

        let requests = await env.transport.requests()
        let fetchedFiles = Set(requests.map { ($0.path as NSString).lastPathComponent })
        XCTAssertEqual(requests.count, 6)
        XCTAssertEqual(
            fetchedFiles,
            Set(["00002.webp", "00003.webp", "00004.webp", "00006.webp", "00007.webp", "00008.webp"])
        )

        for index in [1, 2, 3, 5, 6, 7] {
            let file = filenames[index]
            let inMemory = await env.loader.isPageCachedInMemory(aid: 500000, photoId: "500000", filename: file)
            let onDisk = await env.loader.hasDiskCache(aid: 500000, photoId: "500000", filename: file)
            XCTAssertTrue(inMemory, "Expected \(file) in NSCache")
            XCTAssertTrue(onDisk, "Expected \(file) on disk")
        }

        for index in [0, 4, 8, 9] {
            let file = filenames[index]
            let onDisk = await env.loader.hasDiskCache(aid: 500000, photoId: "500000", filename: file)
            XCTAssertFalse(onDisk, "Did not expect \(file) to be preloaded")
        }
    }

    // MARK: - P0-4 Memory Cost Limit, Async Disk Write & Configurable LRU Disk Cache

    func testMemoryCacheTotalCostLimitConfiguration() async {
        let fixture = webpFixtureData
        let defaultEnv = makeTestEnvironment { _, _ in
            MockImageResponse(statusCode: 200, data: fixture)
        }
        XCTAssertEqual(JMImageLoader.defaultMemoryCacheTotalCostLimit, 96 * 1024 * 1024)
        XCTAssertEqual(defaultEnv.loader.memoryCacheLimit, JMImageLoader.defaultMemoryCacheLimit)
        XCTAssertEqual(defaultEnv.loader.memoryCacheTotalCostLimit, 96 * 1024 * 1024)

        let customEnv = makeTestEnvironment(
            memoryCacheLimit: 8,
            memoryCacheTotalCostLimit: 16 * 1024 * 1024
        ) { _, _ in
            MockImageResponse(statusCode: 200, data: fixture)
        }
        XCTAssertEqual(customEnv.loader.memoryCacheLimit, 8)
        XCTAssertEqual(customEnv.loader.memoryCacheTotalCostLimit, 16 * 1024 * 1024)
    }

    func testAsyncDiskWritePersistsValidMagicBytesAndDecodableImage() async throws {
        let fixture = webpFixtureData
        let env = makeTestEnvironment { _, _ in
            MockImageResponse(statusCode: 200, data: fixture)
        }

        let image = try await env.loader.loadPage(aid: 421926, photoId: "421926", filename: "00001.webp")
        XCTAssertEqual(image.cgImage?.width, 8)
        XCTAssertEqual(image.cgImage?.height, 12)
        let inMemImmediately = await env.loader.isPageCachedInMemory(
            aid: 421926,
            photoId: "421926",
            filename: "00001.webp"
        )
        XCTAssertTrue(inMemImmediately)

        await env.loader.flushPendingDiskWrites()
        let diskURL = await env.loader.diskCacheFileURL(
            aid: 421926,
            photoId: "421926",
            filename: "00001.webp"
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: diskURL.path))
        let persistedBytes = try Data(contentsOf: diskURL)
        XCTAssertTrue(JMImageDescrambler.isValidImageMagic(persistedBytes))
        XCTAssertEqual(JMImageDescrambler.detectImageFormat(persistedBytes), .png)

        let decodedFromDisk = try JMImageDescrambler.decodeImage(persistedBytes)
        XCTAssertEqual(decodedFromDisk.cgImage?.width, 8)
        XCTAssertEqual(decodedFromDisk.cgImage?.height, 12)
    }

    func testDiskCacheLimitContractPersistenceAndClamping() async {
        XCTAssertEqual(JMImageLoader.diskCacheLimitMBDefaultsKey, "jmreader.cache.disk_limit_mb")
        XCTAssertEqual(JMImageLoader.diskCacheLimitOptionsMB, [250, 500, 1024, 2048])
        XCTAssertEqual(JMImageLoader.defaultDiskCacheLimitMB, 500)

        let fixture = webpFixtureData
        let env = makeTestEnvironment { _, _ in
            MockImageResponse(statusCode: 200, data: fixture)
        }

        let initialLimit = await env.loader.diskCacheLimitMB()
        XCTAssertEqual(initialLimit, 500)

        await env.loader.setDiskCacheLimitMB(1024)
        let updatedLimit = await env.loader.diskCacheLimitMB()
        XCTAssertEqual(updatedLimit, 1024)

        // Fresh loader with same UserDefaults suite must restore the persisted MB limit.
        let reloaded = JMImageLoader(
            domainManager: env.domainManager,
            transport: env.transport,
            cacheDirectoryURL: env.cacheDir,
            userDefaultsSuiteName: env.suiteName
        )
        let restoredLimit = await reloaded.diskCacheLimitMB()
        XCTAssertEqual(restoredLimit, 1024)

        // Out-of-bounds values must clamp to the allowed [250, 2048] range.
        await reloaded.setDiskCacheLimitMB(10)
        let minClamped = await reloaded.diskCacheLimitMB()
        XCTAssertEqual(minClamped, 250)

        await reloaded.setDiskCacheLimitMB(9999)
        let maxClamped = await reloaded.diskCacheLimitMB()
        XCTAssertEqual(maxClamped, 2048)
    }

    func testLRUDiskCacheEvictionRespectsByteCapAndKeepsMostRecentlyReadFiles() async throws {
        let fixture = webpFixtureData
        let env = makeTestEnvironment { _, _ in
            MockImageResponse(statusCode: 200, data: fixture)
        }

        // Populate 3 distinct cached page files on disk.
        _ = try await env.loader.loadPage(aid: 500000, photoId: "500000", filename: "00001.webp")
        _ = try await env.loader.loadPage(aid: 500000, photoId: "500000", filename: "00002.webp")
        _ = try await env.loader.loadPage(aid: 500000, photoId: "500000", filename: "00003.webp")
        await env.loader.flushPendingDiskWrites()

        let url1 = await env.loader.diskCacheFileURL(aid: 500000, photoId: "500000", filename: "00001.webp")
        let url2 = await env.loader.diskCacheFileURL(aid: 500000, photoId: "500000", filename: "00002.webp")
        let url3 = await env.loader.diskCacheFileURL(aid: 500000, photoId: "500000", filename: "00003.webp")

        let size1 = Int64((try Data(contentsOf: url1)).count)
        let size2 = Int64((try Data(contentsOf: url2)).count)
        let size3 = Int64((try Data(contentsOf: url3)).count)
        XCTAssertGreaterThan(size1, 0)
        XCTAssertGreaterThan(size2, 0)
        XCTAssertGreaterThan(size3, 0)

        // Assign explicit aging timestamps: page 1 oldest (-300s), page 2 middle (-200s), page 3 newest (-100s).
        let now = Date()
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-300)], ofItemAtPath: url1.path)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-200)], ofItemAtPath: url2.path)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-100)], ofItemAtPath: url3.path)

        // Clear memory cache and read page 1 from disk: disk cache hit must touch page 1's modification date,
        // making page 1 most-recent and leaving page 2 as the least-recently-used file.
        await env.loader.clearMemoryCache()
        let countBeforeHit = await env.transport.requestCount()
        _ = try await env.loader.loadPage(aid: 500000, photoId: "500000", filename: "00001.webp")
        let countAfterHit = await env.transport.requestCount()
        XCTAssertEqual(countAfterHit, countBeforeHit, "Expected disk cache hit with 0 network requests")

        let touchedDate1 = (try FileManager.default.attributesOfItem(atPath: url1.path)[.modificationDate] as? Date) ?? .distantPast
        let date3 = (try FileManager.default.attributesOfItem(atPath: url3.path)[.modificationDate] as? Date) ?? .distantFuture
        XCTAssertGreaterThan(touchedDate1, date3, "Disk cache hit must refresh modification date for LRU recency")

        // Enforce a byte cap that fits exactly pages 1 and 3 (strictly smaller than all 3 files combined).
        let byteCap = size1 + size3
        XCTAssertLessThan(byteCap, size1 + size2 + size3)
        let evictingLoader = JMImageLoader(
            domainManager: env.domainManager,
            transport: env.transport,
            cacheDirectoryURL: env.cacheDir,
            outputFormat: .png,
            userDefaultsSuiteName: env.suiteName,
            diskCacheLimitBytesOverride: byteCap
        )
        await evictingLoader.evictDiskCacheIfNeeded()

        let finalBytes = await evictingLoader.diskCacheByteCount()
        XCTAssertLessThanOrEqual(finalBytes, byteCap)

        let hasPage1 = await evictingLoader.hasDiskCache(aid: 500000, photoId: "500000", filename: "00001.webp")
        let hasPage2 = await evictingLoader.hasDiskCache(aid: 500000, photoId: "500000", filename: "00002.webp")
        let hasPage3 = await evictingLoader.hasDiskCache(aid: 500000, photoId: "500000", filename: "00003.webp")
        XCTAssertTrue(hasPage1, "Most-recently-read page 1 must survive LRU eviction")
        XCTAssertFalse(hasPage2, "Least-recently-used page 2 must be evicted first")
        XCTAssertTrue(hasPage3, "Newer page 3 must survive LRU eviction")
    }

    // MARK: - Cooperative Per-Waiter Cancellation, Synchronized Clear & Zero Cost Limit

    func testInFlightCooperativeCancellationCancelsOnlyCancelledWaiterAndCancelsUnderlyingWhenLastLeaves() async throws {
        let fixture = webpFixtureData
        let cancelledFlag = LockedFlag()

        // 1. Two waiters share one in-flight fetch: cancelling waiter 1 fails waiter 1 immediately
        //    while waiter 2 still receives the decoded image.
        let sharedEnv = makeTestEnvironment { _, _ in
            try await Task.sleep(for: .milliseconds(200))
            return MockImageResponse(statusCode: 200, data: fixture)
        }

        let waiter1 = Task {
            try await sharedEnv.loader.loadPage(aid: 350000, photoId: "350000", filename: "00001.webp")
        }
        let waiter2 = Task {
            try await sharedEnv.loader.loadPage(aid: 350000, photoId: "350000", filename: "00001.webp")
        }

        while await sharedEnv.transport.requestCount() == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(25))
        waiter1.cancel()

        do {
            _ = try await waiter1.value
            XCTFail("Expected waiter1 to fail with CancellationError")
        } catch is CancellationError {
            // Expected
        }

        let waiter2Image = try await waiter2.value
        XCTAssertEqual(waiter2Image.cgImage?.width, 8)
        let sharedRequestCount = await sharedEnv.transport.requestCount()
        XCTAssertEqual(sharedRequestCount, 1)

        // 2. Single waiter cancelled: must fail promptly and propagate cancellation to transport.
        let cancelEnv = makeTestEnvironment { _, _ in
            do {
                try await Task.sleep(for: .seconds(5))
            } catch is CancellationError {
                cancelledFlag.set()
                throw CancellationError()
            }
            return MockImageResponse(statusCode: 200, data: fixture)
        }

        let start = ContinuousClock.now
        let singleWaiter = Task {
            try await cancelEnv.loader.loadPage(aid: 350000, photoId: "350000", filename: "00002.webp")
        }
        while await cancelEnv.transport.requestCount() == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        singleWaiter.cancel()

        do {
            _ = try await singleWaiter.value
            XCTFail("Expected singleWaiter to throw CancellationError")
        } catch is CancellationError {
            // Expected
        }
        let elapsed = start.duration(to: ContinuousClock.now)
        XCTAssertLessThan(elapsed, .seconds(1), "Cancelled waiter must return promptly without waiting on slow transport")

        // Poll briefly for the cancelled transport task to observe cancellation.
        for _ in 0..<40 where !cancelledFlag.isSet {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(cancelledFlag.isSet, "Underlying fetch task must be cancelled when last waiter cancels")
    }

    func testClearDiskCacheSynchronizesAgainstDetachedDiskWritesWithoutResurrection() async throws {
        let fixture = webpFixtureData
        let env = makeTestEnvironment { _, _ in
            MockImageResponse(statusCode: 200, data: fixture)
        }

        for round in 0..<8 {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for page in 1...6 {
                    let filename = String(format: "%05d.webp", round * 10 + page)
                    group.addTask {
                        _ = try await env.loader.loadPage(aid: 421926, photoId: "421926", filename: filename)
                    }
                }
                try await group.waitForAll()
            }

            // Immediately clear disk cache while detached PNG encode/write tasks are racing.
            try await env.loader.clearDiskCache()
            await env.loader.flushPendingDiskWrites()

            let remainingBytes = await env.loader.diskCacheByteCount()
            XCTAssertEqual(remainingBytes, 0, "Pre-clear detached writes must never resurrect files after clearDiskCache() (round \(round))")
        }
    }

    func testMemoryCacheTotalCostLimitZeroMeansUnlimitedNotOneByte() async throws {
        let fixture = webpFixtureData
        let env = makeTestEnvironment(memoryCacheLimit: 10, memoryCacheTotalCostLimit: 0) { _, _ in
            MockImageResponse(statusCode: 200, data: fixture)
        }
        XCTAssertEqual(env.loader.memoryCacheTotalCostLimit, 0)

        _ = try await env.loader.loadPage(aid: 350000, photoId: "350000", filename: "00001.webp")
        let cached = await env.loader.isPageCachedInMemory(aid: 350000, photoId: "350000", filename: "00001.webp")
        XCTAssertTrue(cached, "memoryCacheTotalCostLimit: 0 must act as NSCache unlimited sentinel rather than clamping to 1 byte")
    }

    // MARK: - Plan B: Forward-Biased Preloading, Cookie/Encoding Headers & Backoff Recovery

    func testForwardBiasedPreloadIndicesInterleavingBoundaryClampingAndPreloadPages() async throws {
        XCTAssertEqual(JMImageLoader.defaultForwardPreloadCount, 5)
        XCTAssertEqual(JMImageLoader.defaultBackwardPreloadCount, 2)
        XCTAssertEqual(JMImageLoader.defaultPreloadConcurrency, 5)

        // Middle of chapter: 2 forward : 1 backward interleaving (+1, +2, -1, +3, +4, -2, +5).
        XCTAssertEqual(
            JMImageLoader.preloadIndices(around: 5, totalCount: 20, forwardCount: 5, backwardCount: 2),
            [6, 7, 4, 8, 9, 3, 10]
        )

        // Boundary clamping at start, near start, near end, and end.
        XCTAssertEqual(
            JMImageLoader.preloadIndices(around: 0, totalCount: 10, forwardCount: 5, backwardCount: 2),
            [1, 2, 3, 4, 5]
        )
        XCTAssertEqual(
            JMImageLoader.preloadIndices(around: 1, totalCount: 10, forwardCount: 5, backwardCount: 2),
            [2, 3, 0, 4, 5, 6]
        )
        XCTAssertEqual(
            JMImageLoader.preloadIndices(around: 8, totalCount: 10, forwardCount: 5, backwardCount: 2),
            [9, 7, 6]
        )
        XCTAssertEqual(
            JMImageLoader.preloadIndices(around: 9, totalCount: 10, forwardCount: 5, backwardCount: 2),
            [8, 7]
        )

        // Edge cases: empty chapter, zero/negative counts, and one-sided windows.
        XCTAssertEqual(JMImageLoader.preloadIndices(around: 0, totalCount: 0, forwardCount: 5, backwardCount: 2), [])
        XCTAssertEqual(JMImageLoader.preloadIndices(around: 3, totalCount: 10, forwardCount: 0, backwardCount: 0), [])
        XCTAssertEqual(JMImageLoader.preloadIndices(around: 3, totalCount: 10, forwardCount: -2, backwardCount: -1), [])
        XCTAssertEqual(JMImageLoader.preloadIndices(around: 2, totalCount: 10, forwardCount: 3, backwardCount: 0), [3, 4, 5])
        XCTAssertEqual(JMImageLoader.preloadIndices(around: 5, totalCount: 10, forwardCount: 0, backwardCount: 3), [4, 3, 2])

        // End-to-end forward-biased preloadPages warms exactly +5 forward / -2 backward pages.
        let fixture = webpFixtureData
        let env = makeTestEnvironment { _, _ in
            MockImageResponse(statusCode: 200, data: fixture)
        }
        let filenames = (1...12).map { String(format: "%05d.webp", $0) }

        await env.loader.preloadPages(
            around: 4,
            filenames: filenames,
            aid: 510000,
            photoId: "510000",
            forwardCount: JMImageLoader.defaultForwardPreloadCount,
            backwardCount: JMImageLoader.defaultBackwardPreloadCount
        )
        await env.loader.flushPendingDiskWrites()

        let requests = await env.transport.requests()
        let fetchedFiles = Set(requests.map { ($0.path as NSString).lastPathComponent })
        XCTAssertEqual(requests.count, 7)
        XCTAssertEqual(
            fetchedFiles,
            Set(["00003.webp", "00004.webp", "00006.webp", "00007.webp", "00008.webp", "00009.webp", "00010.webp"])
        )

        for index in [2, 3, 5, 6, 7, 8, 9] {
            let file = filenames[index]
            let inMem = await env.loader.isPageCachedInMemory(aid: 510000, photoId: "510000", filename: file)
            let onDisk = await env.loader.hasDiskCache(aid: 510000, photoId: "510000", filename: file)
            XCTAssertTrue(inMem, "Expected \(file) in memory cache")
            XCTAssertTrue(onDisk, "Expected \(file) in disk cache")
        }
        for index in [0, 1, 4, 10, 11] {
            let file = filenames[index]
            let onDisk = await env.loader.hasDiskCache(aid: 510000, photoId: "510000", filename: file)
            XCTAssertFalse(onDisk, "Did not expect \(file) to be preloaded")
        }
    }

    func testImageRequestsDisableCookiesAndUseIdentityAcceptEncoding() async throws {
        let fixture = webpFixtureData
        let env = makeTestEnvironment { _, _ in
            MockImageResponse(statusCode: 200, data: fixture)
        }

        _ = try await env.loader.loadPage(aid: 350000, photoId: "350000", filename: "00001.webp")
        _ = try await env.loader.loadCover(albumId: "350000")
        let directURL = try XCTUnwrap(URL(string: "https://cdn-direct.example.com/media/photos/350000/00009.webp"))
        _ = try await env.loader.loadImage(from: directURL)

        let requests = await env.transport.requests()
        XCTAssertEqual(requests.count, 3)
        for req in requests {
            XCTAssertFalse(req.httpShouldHandleCookies, "Image request \(req.url.absoluteString) must disable cookies")
            XCTAssertEqual(
                req.header("Accept-Encoding"),
                JMConstants.imageAcceptEncoding,
                "Image request \(req.url.absoluteString) must request identity Accept-Encoding"
            )
        }
    }

    func testSuccessfulCDNFetchClearsImageDomainBackoff() async throws {
        let fixture = webpFixtureData
        let fixedDate = Date(timeIntervalSince1970: 1_763_812_800)
        let suiteName = "test.JMImageLoaderTests.backoff.\(UUID().uuidString)"
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("JMImageLoaderBackoff-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let transport = MockImageHTTPTransport { _, _ in
            MockImageResponse(statusCode: 200, data: fixture)
        }
        let domainManager = JMDomainManager(
            transport: transport,
            userDefaultsSuiteName: suiteName,
            now: { fixedDate }
        )
        let loader = JMImageLoader(
            domainManager: domainManager,
            transport: transport,
            cacheDirectoryURL: tempDir,
            outputFormat: .png,
            userDefaultsSuiteName: suiteName
        )

        // Back off every CDN domain in sequence so d0 wraps back to front while all CDNs are backed off.
        let allDomains = await domainManager.imageDomains()
        let d0 = try XCTUnwrap(allDomains.first)
        let d1 = allDomains[1]
        for domain in allDomains {
            _ = await domainManager.reportImageFailure(failedDomain: domain, statusCode: 520)
        }
        let backoffBeforeD0 = await domainManager.imageDomainBackoffUntil(d0)
        let backoffBeforeD1 = await domainManager.imageDomainBackoffUntil(d1)
        XCTAssertNotNil(backoffBeforeD0)
        XCTAssertNotNil(backoffBeforeD1)

        // 1. Direct success on d0 clears d0's backoff while leaving d1 backed off.
        _ = try await loader.loadPage(aid: 350000, photoId: "350000", filename: "00001.webp")
        let backoffAfterD0 = await domainManager.imageDomainBackoffUntil(d0)
        let backoffAfterD1StillSet = await domainManager.imageDomainBackoffUntil(d1)
        XCTAssertNil(backoffAfterD0)
        XCTAssertNotNil(backoffAfterD1StillSet)

        // 2. Failover from d0 (503) to d1 (200) re-backs off d0 and clears d1's backoff.
        await transport.setHandler { request, _ in
            if request.host == d0 {
                return MockImageResponse(statusCode: 503, data: Data())
            }
            return MockImageResponse(statusCode: 200, data: fixture)
        }
        _ = try await loader.loadPage(aid: 350000, photoId: "350000", filename: "00002.webp")

        let d0BackedOffAgain = await domainManager.imageDomainBackoffUntil(d0)
        let d1ClearedOnFailover = await domainManager.imageDomainBackoffUntil(d1)
        XCTAssertNotNil(d0BackedOffAgain)
        XCTAssertNil(d1ClearedOnFailover)

        // 3. Offline URLError.notConnectedToInternet must NOT quarantine healthy image domains.
        await domainManager.reportImageSuccess(d0)
        await transport.setHandler { _, _ in
            throw URLError(.notConnectedToInternet)
        }
        do {
            _ = try await loader.loadPage(aid: 350000, photoId: "350000", filename: "00003.webp")
            XCTFail("Expected loadPage to fail when offline")
        } catch {
            // Expected
        }
        let d0AfterOffline = await domainManager.imageDomainBackoffUntil(d0)
        let d1AfterOffline = await domainManager.imageDomainBackoffUntil(d1)
        XCTAssertNil(d0AfterOffline, "Offline error must not quarantine d0")
        XCTAssertNil(d1AfterOffline, "Offline error must not quarantine d1")
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    func set() {
        lock.lock()
        flag = true
        lock.unlock()
    }

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return flag
    }
}
