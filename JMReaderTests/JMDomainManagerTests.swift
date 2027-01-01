import XCTest
@testable import JMReader

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ initial: Date = Date(timeIntervalSince1970: 1_763_812_800)) {
        self.current = initial
    }

    func now() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(by interval: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        current = current.addingTimeInterval(interval)
    }
}

private actor MockHTTPTransport: JMHTTPTransport {
    typealias Handler = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    private var recordedRequests: [URLRequest] = []
    private var handler: Handler

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    func setHandler(_ newHandler: @escaping Handler) {
        self.handler = newHandler
    }

    func requests() -> [URLRequest] {
        recordedRequests
    }

    func requestCount() -> Int {
        recordedRequests.count
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        recordedRequests.append(request)
        let currentHandler = handler
        return try await currentHandler(request)
    }
}

private actor MockMetricsHTTPTransport: JMHTTPTransport {
    typealias MetricsHandler = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse, JMHTTPMetrics?)

    private var recordedRequests: [URLRequest] = []
    private var handler: MetricsHandler

    init(handler: @escaping MetricsHandler) {
        self.handler = handler
    }

    func requests() -> [URLRequest] {
        recordedRequests
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response, _) = try await dataWithMetrics(for: request)
        return (data, response)
    }

    func dataWithMetrics(for request: URLRequest) async throws -> (Data, HTTPURLResponse, JMHTTPMetrics?) {
        recordedRequests.append(request)
        let currentHandler = handler
        return try await currentHandler(request)
    }
}

final class JMDomainManagerTests: XCTestCase {
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "test.\(UUID().uuidString)"
    }

    override func tearDown() {
        if let suiteName {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }
        suiteName = nil
        super.tearDown()
    }

    // MARK: - Helpers

    private static func makeResponse(url: URL, statusCode: Int) -> HTTPURLResponse {
        HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        )!
    }

    private static func encryptDomainPayload(servers: [String], prefix: String = "") throws -> Data {
        let payloadObject: [String: [String]] = ["Server": servers]
        let jsonData = try JSONEncoder().encode(payloadObject)
        let key = Data(JMCrypto.md5Hex(JMConstants.domainServerSecret).utf8)
        let cipher = try JMCrypto.encryptAES256ECB(data: jsonData, key: key)
        let text = prefix + cipher.base64EncodedString()
        return Data(text.utf8)
    }

    private static func encryptChapterProbeEnvelope(
        chapterId: String = JMDomainManager.latencyProbeChapterId,
        images: [String],
        timestamp: Int
    ) throws -> Data {
        let chapterPayload: [String: Any] = [
            "id": chapterId,
            "name": "Probe Chapter",
            "series": [],
            "images": images,
        ]
        let jsonData = try JSONSerialization.data(withJSONObject: chapterPayload)
        let key = Data(JMCrypto.token(timestamp: timestamp).utf8)
        let cipher = try JMCrypto.encryptAES256ECB(data: jsonData, key: key)
        let envelope: [String: Any] = [
            "code": 200,
            "data": cipher.base64EncodedString(),
        ]
        return try JSONSerialization.data(withJSONObject: envelope)
    }

    // MARK: - Pools, Builders, Headers & Image Host Registration

    func testBuiltinPoolsAndURLBuildersAndHeaders() async throws {
        let transport = MockHTTPTransport { request in
            (Data(), Self.makeResponse(url: request.url!, statusCode: 404))
        }
        let manager = JMDomainManager(transport: transport, userDefaultsSuiteName: suiteName)

        let apiPool = await manager.apiDomains()
        let imgPool = await manager.imageDomains()
        XCTAssertEqual(apiPool, JMConstants.builtinApiDomains)
        XCTAssertEqual(imgPool, JMConstants.builtinImageDomains)

        let currentApi = await manager.currentApiDomain()
        let currentImg = await manager.currentImageDomain()
        XCTAssertEqual(currentApi, JMConstants.builtinApiDomains[0])
        XCTAssertEqual(currentImg, JMConstants.builtinImageDomains[0])

        let apiUrl = try await manager.apiURL(
            path: "search",
            queryItems: [URLQueryItem(name: "search_query", value: "demo")]
        )
        XCTAssertEqual(apiUrl.absoluteString, "https://\(JMConstants.builtinApiDomains[0])/search?search_query=demo")

        let page1URL = await manager.imageURL(photoId: "JM512345", pageIndex: 1)
        XCTAssertEqual(
            page1URL?.absoluteString,
            "https://cdn-msp.jmapiproxy1.cc/media/photos/512345/00001.webp"
        )

        let page12JPG = await manager.imageURL(photoId: "512345", pageIndex: 12, suffix: "jpg")
        XCTAssertEqual(
            page12JPG?.absoluteString,
            "https://cdn-msp.jmapiproxy1.cc/media/photos/512345/00012.jpg"
        )

        let zeroPage = await manager.imageURL(photoId: "512345", pageIndex: 0)
        XCTAssertNil(zeroPage)

        let fileURL = await manager.imageURL(
            photoId: "512345",
            fileName: "00003.png",
            domain: "https://Custom.CDN.cc/"
        )
        XCTAssertEqual(fileURL?.absoluteString, "https://custom.cdn.cc/media/photos/512345/00003.png")

        let cover = await manager.coverURL(albumId: "JM1203553")
        XCTAssertEqual(
            cover?.absoluteString,
            "https://cdn-msp.jmapiproxy1.cc/media/albums/1203553_3x4.jpg"
        )

        let headers = await manager.imageHeaders()
        XCTAssertEqual(headers["X-Requested-With"], JMConstants.imageRequestedWith)
        XCTAssertEqual(headers["Referer"], "https://\(JMConstants.builtinApiDomains[0])")
        XCTAssertEqual(headers["Accept"], JMConstants.imageAccept)
        XCTAssertEqual(headers["User-Agent"], JMConstants.userAgent)

        let customHeaders = await manager.imageHeaders(refererDomain: "https://Alt.Api.CC/path")
        XCTAssertEqual(customHeaders["Referer"], "https://alt.api.cc")

        await manager.selectApiDomain("https://\(JMConstants.builtinApiDomains[1].uppercased())/")
        let candidates = await manager.candidateApiDomains()
        XCTAssertEqual(candidates.first, JMConstants.builtinApiDomains[1])
        XCTAssertEqual(Set(candidates), Set(JMConstants.builtinApiDomains))
    }

    func testRegisterImageHostPrependingAndDeduplication() async {
        let transport = MockHTTPTransport { request in
            (Data(), Self.makeResponse(url: request.url!, statusCode: 404))
        }
        let manager = JMDomainManager(transport: transport, userDefaultsSuiteName: suiteName)

        let nilResult = await manager.registerImageHost(nil)
        XCTAssertNil(nilResult)

        let emptyResult = await manager.registerImageHost("   ")
        XCTAssertNil(emptyResult)

        let registeredNew = await manager.registerImageHost("https://CDN-MSP.NEW.CC/media")
        XCTAssertEqual(registeredNew, "cdn-msp.new.cc")
        let current1 = await manager.currentImageDomain()
        XCTAssertEqual(current1, "cdn-msp.new.cc")
        let pool1 = await manager.imageDomains()
        XCTAssertEqual(pool1.first, "cdn-msp.new.cc")
        XCTAssertEqual(pool1.count, JMConstants.builtinImageDomains.count + 1)

        // Prepending an already-existing domain moves it to the front without duplicating it.
        let promotedExisting = await manager.registerImageHost("https://cdn-msp2.jmapiproxy2.cc/")
        XCTAssertEqual(promotedExisting, "cdn-msp2.jmapiproxy2.cc")
        let current2 = await manager.currentImageDomain()
        XCTAssertEqual(current2, "cdn-msp2.jmapiproxy2.cc")
        let pool2 = await manager.imageDomains()
        XCTAssertEqual(pool2.first, "cdn-msp2.jmapiproxy2.cc")
        XCTAssertEqual(
            pool2.filter { $0 == "cdn-msp2.jmapiproxy2.cc" }.count,
            1
        )
        XCTAssertEqual(pool2.count, JMConstants.builtinImageDomains.count + 1)
    }

    // MARK: - Dynamic Domain Refresh, TTL Cache & Fallback

    func testRefreshApiDomainsFallbackC01ToC02AndTTLCacheAndForceRefresh() async throws {
        let clock = TestClock()
        let firstRefreshData = try Self.encryptDomainPayload(
            servers: ["https://api-live-1.example.com/", "api-live-2.example.com", "api-live-1.example.com"],
            prefix: "\u{FEFF}🔥"
        )
        let forcedRefreshData = try Self.encryptDomainPayload(
            servers: ["https://api-live-3.example.com"]
        )

        let transport = MockHTTPTransport { request in
            let urlString = request.url?.absoluteString ?? ""
            if urlString == JMConstants.domainServerURLs[0] {
                return (Data("<html>520</html>".utf8), Self.makeResponse(url: request.url!, statusCode: 520))
            }
            if urlString == JMConstants.domainServerURLs[1] {
                return (firstRefreshData, Self.makeResponse(url: request.url!, statusCode: 200))
            }
            XCTFail("Unexpected domain server call: \(urlString)")
            return (Data(), Self.makeResponse(url: request.url!, statusCode: 500))
        }

        let manager = JMDomainManager(
            transport: transport,
            userDefaultsSuiteName: suiteName,
            now: { clock.now() }
        )

        let updated = await manager.refreshApiDomains()
        XCTAssertEqual(
            updated,
            ["api-live-1.example.com", "api-live-2.example.com"] + JMConstants.builtinApiDomains
        )
        let activeAfterFirst = await manager.currentApiDomain()
        XCTAssertEqual(activeAfterFirst, "api-live-1.example.com")
        let countAfterFirst = await transport.requestCount()
        XCTAssertEqual(countAfterFirst, 2) // c01 failed (520) -> c02 succeeded

        // Within 24h TTL: 0 extra network requests on both same and newly instantiated manager.
        clock.advance(by: 3600)
        let cachedResult = await manager.refreshApiDomains()
        XCTAssertEqual(cachedResult, updated)
        let countAfterCacheHit = await transport.requestCount()
        XCTAssertEqual(countAfterCacheHit, 2)

        let reloadedManager = JMDomainManager(
            transport: transport,
            userDefaultsSuiteName: suiteName,
            now: { clock.now() }
        )
        let reloadedInitial = await reloadedManager.apiDomains()
        XCTAssertEqual(reloadedInitial, updated)
        let reloadedCached = await reloadedManager.refreshApiDomains()
        XCTAssertEqual(reloadedCached, updated)
        let countAfterReloadedCacheHit = await transport.requestCount()
        XCTAssertEqual(countAfterReloadedCacheHit, 2)

        // force: true bypasses valid TTL cache.
        await transport.setHandler { request in
            let urlString = request.url?.absoluteString ?? ""
            if urlString == JMConstants.domainServerURLs[0] {
                return (forcedRefreshData, Self.makeResponse(url: request.url!, statusCode: 200))
            }
            return (Data(), Self.makeResponse(url: request.url!, statusCode: 500))
        }
        let forced = await manager.refreshApiDomains(force: true)
        XCTAssertEqual(forced, ["api-live-3.example.com"] + JMConstants.builtinApiDomains)
        let activeAfterForced = await manager.currentApiDomain()
        XCTAssertEqual(activeAfterForced, "api-live-3.example.com")
        let countAfterForce = await transport.requestCount()
        XCTAssertEqual(countAfterForce, 3)

        // Advance clock past 24h TTL -> triggers network fetch again.
        let expiredRefreshData = try Self.encryptDomainPayload(
            servers: ["api-live-4.example.com"]
        )
        await transport.setHandler { request in
            (expiredRefreshData, Self.makeResponse(url: request.url!, statusCode: 200))
        }
        clock.advance(by: JMConstants.domainCacheTTL + 1)
        let afterExpiry = await manager.refreshApiDomains()
        XCTAssertEqual(afterExpiry, ["api-live-4.example.com"] + JMConstants.builtinApiDomains)
        let countAfterExpiry = await transport.requestCount()
        XCTAssertEqual(countAfterExpiry, 4)
    }

    func testRefreshApiDomainsAllServersFailFallsBackToBuiltinDomains() async {
        let transport = MockHTTPTransport { request in
            let urlString = request.url?.absoluteString ?? ""
            if urlString == JMConstants.domainServerURLs[0] {
                return (Data("Cloudflare 520".utf8), Self.makeResponse(url: request.url!, statusCode: 520))
            }
            if urlString == JMConstants.domainServerURLs[1] {
                throw URLError(.timedOut)
            }
            return (Data("not-base64!!!".utf8), Self.makeResponse(url: request.url!, statusCode: 200))
        }

        let manager = JMDomainManager(transport: transport, userDefaultsSuiteName: suiteName)
        let result = await manager.refreshApiDomains()

        XCTAssertEqual(result, JMConstants.builtinApiDomains)
        let current = await manager.currentApiDomain()
        XCTAssertEqual(current, JMConstants.builtinApiDomains[0])
        let count = await transport.requestCount()
        XCTAssertEqual(count, JMConstants.domainServerURLs.count)
    }

    // MARK: - Concurrent Latency Probes

    func testMeasureApiDomainsSelectsFastestValidHostAndRejectsHTMLOrFailoverCodes() async throws {
        let fixedTimestamp = 1_763_812_800
        let fixedDate = Date(timeIntervalSince1970: TimeInterval(fixedTimestamp))
        let healthyPayload = try Self.encryptChapterProbeEnvelope(
            images: ["00001.webp", "00002.webp"],
            timestamp: fixedTimestamp
        )

        let d0 = JMConstants.builtinApiDomains[0]
        let d1 = JMConstants.builtinApiDomains[1]
        let d2 = JMConstants.builtinApiDomains[2]
        let d3 = JMConstants.builtinApiDomains[3]

        let transport = MockHTTPTransport { request in
            let host = request.url?.host ?? ""
            switch host {
            case d0:
                try await Task.sleep(for: .milliseconds(50))
                return (healthyPayload, Self.makeResponse(url: request.url!, statusCode: 200))
            case d1:
                try await Task.sleep(for: .milliseconds(5))
                return (healthyPayload, Self.makeResponse(url: request.url!, statusCode: 200))
            case d2:
                // Fast HTTP 200 HTML error page must be rejected!
                return (
                    Data("<html><body>Cloudflare error</body></html>".utf8),
                    Self.makeResponse(url: request.url!, statusCode: 200)
                )
            case d3:
                return (Data(), Self.makeResponse(url: request.url!, statusCode: 520))
            default:
                return (Data(), Self.makeResponse(url: request.url!, statusCode: 403))
            }
        }

        let manager = JMDomainManager(
            transport: transport,
            userDefaultsSuiteName: suiteName,
            now: { fixedDate }
        )

        let results = await manager.measureApiDomains(timeout: 5.0)
        XCTAssertEqual(results.count, JMConstants.builtinApiDomains.count)

        XCTAssertEqual(results[0].domain, d1)
        XCTAssertTrue(results[0].isReachable)
        XCTAssertEqual(results[0].statusCode, 200)
        XCTAssertNotNil(results[0].latencyMs)

        XCTAssertEqual(results[1].domain, d0)
        XCTAssertTrue(results[1].isReachable)
        XCTAssertEqual(results[1].statusCode, 200)
        XCTAssertNotNil(results[1].latencyMs)

        let rejected = results.suffix(2)
        XCTAssertTrue(rejected.allSatisfy { !$0.isReachable && $0.latencyMs == nil })
        XCTAssertEqual(Set(rejected.map(\.domain)), Set([d2, d3]))

        let promoted = await manager.currentApiDomain()
        XCTAssertEqual(promoted, d1)

        // Speed-test selection must persist across fresh JMDomainManager instances.
        let reloaded = JMDomainManager(
            transport: transport,
            userDefaultsSuiteName: suiteName,
            now: { fixedDate }
        )
        let persistedActive = await reloaded.currentApiDomain()
        XCTAssertEqual(persistedActive, d1)

        // Verify signed GET /chapter?id=422866 probe headers & query.
        let requests = await transport.requests()
        XCTAssertEqual(requests.count, JMConstants.builtinApiDomains.count)
        let expectedToken = JMCrypto.token(timestamp: fixedTimestamp)
        let expectedTokenParam = JMCrypto.tokenParam(timestamp: fixedTimestamp)
        for req in requests {
            XCTAssertEqual(req.httpMethod, "GET")
            XCTAssertEqual(req.url?.path, "/chapter")
            let queryItems = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.queryItems
            XCTAssertEqual(queryItems?.first(where: { $0.name == "id" })?.value, JMDomainManager.latencyProbeChapterId)
            XCTAssertEqual(req.timeoutInterval, 5.0)
            XCTAssertEqual(req.value(forHTTPHeaderField: "token"), expectedToken)
            XCTAssertEqual(req.value(forHTTPHeaderField: "tokenparam"), expectedTokenParam)
            XCTAssertEqual(req.value(forHTTPHeaderField: "User-Agent"), JMConstants.userAgent)
        }
    }

    func testMeasureImageDomainsValidatesMagicBytesRejectsHTMLAndSelectsFastestCDN() async {
        let jpegBytes = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])
        let webpBytes = Data([0x52, 0x49, 0x46, 0x46, 0x24, 0x00, 0x00, 0x00, 0x57, 0x45, 0x42, 0x50])
        let htmlBytes = Data("<html><body>403 Blocked</body></html>".utf8)

        // Verify helper supports PNG and GIF magic bytes as well.
        XCTAssertTrue(JMDomainManager.isValidImageMagic(Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A])))
        XCTAssertTrue(JMDomainManager.isValidImageMagic(Data([0x47, 0x49, 0x46, 0x38, 0x39, 0x61])))
        XCTAssertTrue(JMDomainManager.isValidImageMagic(jpegBytes))
        XCTAssertTrue(JMDomainManager.isValidImageMagic(webpBytes))
        XCTAssertFalse(JMDomainManager.isValidImageMagic(htmlBytes))

        let transport = MockHTTPTransport { request in
            let host = request.url?.host ?? ""
            switch host {
            case "cdn-msp.jmapiproxy1.cc":
                // Fast HTTP 200 HTML error page must be rejected!
                return (htmlBytes, Self.makeResponse(url: request.url!, statusCode: 200))
            case "cdn-msp.jmapiproxy2.cc":
                try await Task.sleep(for: .milliseconds(50))
                return (webpBytes, Self.makeResponse(url: request.url!, statusCode: 200))
            case "cdn-msp2.jmapiproxy2.cc":
                try await Task.sleep(for: .milliseconds(5))
                return (jpegBytes, Self.makeResponse(url: request.url!, statusCode: 200))
            case "cdn-msp.jmapinodeudzn.net":
                return (jpegBytes, Self.makeResponse(url: request.url!, statusCode: 520))
            default:
                throw URLError(.cannotFindHost)
            }
        }

        let manager = JMDomainManager(transport: transport, userDefaultsSuiteName: suiteName)
        let results = await manager.measureImageDomains(timeout: 6.0)

        XCTAssertEqual(results.count, JMConstants.builtinImageDomains.count)
        XCTAssertEqual(results[0].domain, "cdn-msp2.jmapiproxy2.cc")
        XCTAssertTrue(results[0].isReachable)
        XCTAssertEqual(results[0].statusCode, 200)
        XCTAssertNotNil(results[0].latencyMs)

        XCTAssertEqual(results[1].domain, "cdn-msp.jmapiproxy2.cc")
        XCTAssertTrue(results[1].isReachable)
        XCTAssertEqual(results[1].statusCode, 200)
        XCTAssertNotNil(results[1].latencyMs)

        let htmlRejected = results.first { $0.domain == "cdn-msp.jmapiproxy1.cc" }
        XCTAssertEqual(htmlRejected?.isReachable, false)
        XCTAssertNil(htmlRejected?.latencyMs)
        XCTAssertEqual(htmlRejected?.statusCode, 200)

        let statusRejected = results.first { $0.domain == "cdn-msp.jmapinodeudzn.net" }
        XCTAssertEqual(statusRejected?.isReachable, false)
        XCTAssertNil(statusRejected?.latencyMs)
        XCTAssertEqual(statusRejected?.statusCode, 520)

        let promoted = await manager.currentImageDomain()
        XCTAssertEqual(promoted, "cdn-msp2.jmapiproxy2.cc")

        let requests = await transport.requests()
        XCTAssertEqual(requests.count, JMConstants.builtinImageDomains.count)
        for req in requests {
            XCTAssertEqual(req.httpMethod, "GET")
            XCTAssertEqual(req.url?.path, "/media/albums/1203553_3x4.jpg")
            XCTAssertEqual(req.timeoutInterval, 6.0)
            XCTAssertEqual(req.value(forHTTPHeaderField: "X-Requested-With"), JMConstants.imageRequestedWith)
            XCTAssertEqual(req.value(forHTTPHeaderField: "Referer"), "https://\(JMConstants.builtinApiDomains[0])")
        }
    }

    // MARK: - Failover & Rotation

    func testShouldFailoverAndReportFailureRotation() async {
        XCTAssertTrue(JMDomainManager.shouldFailover(statusCode: 403))
        XCTAssertTrue(JMDomainManager.shouldFailover(statusCode: 408))
        XCTAssertTrue(JMDomainManager.shouldFailover(statusCode: 429))
        XCTAssertTrue(JMDomainManager.shouldFailover(statusCode: 520))
        XCTAssertTrue(JMDomainManager.shouldFailover(statusCode: 500))
        XCTAssertTrue(JMDomainManager.shouldFailover(statusCode: 502))
        XCTAssertTrue(JMDomainManager.shouldFailover(statusCode: 503))
        XCTAssertTrue(JMDomainManager.shouldFailover(statusCode: 504))
        XCTAssertTrue(JMDomainManager.shouldFailover(statusCode: 524))
        XCTAssertTrue(JMDomainManager.shouldFailover(statusCode: 599))

        XCTAssertFalse(JMDomainManager.shouldFailover(statusCode: 200))
        XCTAssertFalse(JMDomainManager.shouldFailover(statusCode: 400))
        XCTAssertFalse(JMDomainManager.shouldFailover(statusCode: 401))
        XCTAssertFalse(JMDomainManager.shouldFailover(statusCode: 404))

        // API-specific failover treats HTTP 404 and HTML error pages as dead-domain failures.
        XCTAssertTrue(JMDomainManager.shouldFailoverApi(statusCode: 404))
        XCTAssertTrue(
            JMDomainManager.shouldFailoverApi(
                statusCode: 400,
                data: Data("<html><head><title>400 Bad Request</title></head></html>".utf8)
            )
        )
        XCTAssertFalse(
            JMDomainManager.shouldFailoverApi(
                statusCode: 400,
                data: Data(#"{"code":400,"errorMsg":"Bad parameter"}"#.utf8)
            )
        )
        XCTAssertFalse(
            JMDomainManager.shouldFailoverApi(
                statusCode: 401,
                data: Data(#"{"code":401,"errorMsg":"Unauthorized"}"#.utf8)
            )
        )
        XCTAssertTrue(
            JMDomainManager.shouldFailoverApi(
                statusCode: 401,
                data: Data("<html><head><title>401 Authorization Required</title></head></html>".utf8)
            )
        )

        let transport = MockHTTPTransport { request in
            (Data(), Self.makeResponse(url: request.url!, statusCode: 404))
        }
        let manager = JMDomainManager(transport: transport, userDefaultsSuiteName: suiteName)

        // Non-failover API status (400) must not rotate.
        let unchangedApi = await manager.reportApiFailure(
            failedDomain: JMConstants.builtinApiDomains[0],
            statusCode: 400
        )
        XCTAssertEqual(unchangedApi, JMConstants.builtinApiDomains[0])

        // API HTTP 404 must rotate away from the retired/dead host and cycle through all 4 domains.
        let next1 = await manager.reportApiFailure(failedDomain: JMConstants.builtinApiDomains[0], statusCode: 404)
        XCTAssertEqual(next1, JMConstants.builtinApiDomains[1])

        let next2 = await manager.reportApiFailure(failedDomain: JMConstants.builtinApiDomains[1], statusCode: 520)
        XCTAssertEqual(next2, JMConstants.builtinApiDomains[2])

        let next3 = await manager.reportApiFailure(failedDomain: JMConstants.builtinApiDomains[2], statusCode: nil)
        XCTAssertEqual(next3, JMConstants.builtinApiDomains[3])

        let wrapped = await manager.reportApiFailure(failedDomain: JMConstants.builtinApiDomains[3], statusCode: 503)
        XCTAssertEqual(wrapped, JMConstants.builtinApiDomains[0])

        // Image domain rotation and 404 non-rotation.
        let unchangedImg = await manager.reportImageFailure(
            failedDomain: JMConstants.builtinImageDomains[0],
            statusCode: 404
        )
        XCTAssertEqual(unchangedImg, JMConstants.builtinImageDomains[0])

        let imgNext1 = await manager.reportImageFailure(
            failedDomain: JMConstants.builtinImageDomains[0],
            statusCode: 403
        )
        XCTAssertEqual(imgNext1, JMConstants.builtinImageDomains[1])

        let imgNext2 = await manager.reportImageFailure(
            failedDomain: JMConstants.builtinImageDomains[1],
            statusCode: 520
        )
        XCTAssertEqual(imgNext2, JMConstants.builtinImageDomains[2])

        let imgCandidates = await manager.candidateImageDomains()
        XCTAssertEqual(imgCandidates.first, JMConstants.builtinImageDomains[2])
    }

    func testMeasureApiDomainsRejectsEmptyImagesAndHTMLResponses() async throws {
        let fixedTimestamp = 1_763_812_800
        let fixedDate = Date(timeIntervalSince1970: TimeInterval(fixedTimestamp))
        let emptyChapterPayload = try Self.encryptChapterProbeEnvelope(
            images: [],
            timestamp: fixedTimestamp
        )
        let healthyChapterPayload = try Self.encryptChapterProbeEnvelope(
            images: ["00001.webp", "00002.webp"],
            timestamp: fixedTimestamp
        )

        let d0 = JMConstants.builtinApiDomains[0]
        let d1 = JMConstants.builtinApiDomains[1]
        let d2 = JMConstants.builtinApiDomains[2]
        let transport = MockHTTPTransport { request in
            let host = request.url?.host ?? ""
            if host == d0 {
                // Fast degraded node (like www.cdnutc.cc) returning HTTP 200 valid chapter with images: []
                return (emptyChapterPayload, Self.makeResponse(url: request.url!, statusCode: 200))
            }
            if host == d1 {
                try await Task.sleep(for: .milliseconds(35))
                return (healthyChapterPayload, Self.makeResponse(url: request.url!, statusCode: 200))
            }
            if host == d2 {
                return (
                    Data("<html><head><title>401 Authorization Required</title></head></html>".utf8),
                    Self.makeResponse(url: request.url!, statusCode: 401)
                )
            }
            return (
                Data("<html><head><title>404 Not Found</title></head><body><center><h1>404 Not Found</h1></center><hr><center>nginx</center></body></html>".utf8),
                Self.makeResponse(url: request.url!, statusCode: 404)
            )
        }
        let manager = JMDomainManager(
            transport: transport,
            userDefaultsSuiteName: suiteName,
            now: { fixedDate }
        )
        let results = await manager.measureApiDomains(timeout: 5.0)
        XCTAssertEqual(results.first?.domain, d1)
        XCTAssertEqual(results.first?.isReachable, true)
        XCTAssertEqual(results.first(where: { $0.domain == d0 })?.isReachable, false)
        XCTAssertEqual(results.first(where: { $0.domain == d2 })?.isReachable, false)
        let active = await manager.currentApiDomain()
        XCTAssertEqual(active, d1)
    }

    func testMeasureApiDomainsFallsBackWhenAllNodesReturnEmptyProbeChapter() async throws {
        let fixedTimestamp = 1_763_812_800
        let fixedDate = Date(timeIntervalSince1970: TimeInterval(fixedTimestamp))
        let emptyChapterPayload = try Self.encryptChapterProbeEnvelope(
            images: [],
            timestamp: fixedTimestamp
        )

        let d0 = JMConstants.builtinApiDomains[0]
        let d1 = JMConstants.builtinApiDomains[1]
        let transport = MockHTTPTransport { request in
            let host = request.url?.host ?? ""
            if host == d0 {
                try await Task.sleep(for: .milliseconds(45))
                return (emptyChapterPayload, Self.makeResponse(url: request.url!, statusCode: 200))
            }
            if host == d1 {
                try await Task.sleep(for: .milliseconds(5))
                return (emptyChapterPayload, Self.makeResponse(url: request.url!, statusCode: 200))
            }
            return (Data(), Self.makeResponse(url: request.url!, statusCode: 503))
        }
        let manager = JMDomainManager(
            transport: transport,
            userDefaultsSuiteName: suiteName,
            now: { fixedDate }
        )
        let results = await manager.measureApiDomains(timeout: 5.0)
        XCTAssertEqual(results.first?.domain, d1)
        XCTAssertEqual(results.first?.isReachable, true)
        let active = await manager.currentApiDomain()
        XCTAssertEqual(active, d1)
    }

    func testLegacyUnversionedCacheIsIgnoredAndRefreshed() async throws {
        let clock = TestClock()
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.set(["www.cdnhjk.net", "www.cdngwc.cc"], forKey: "jmreader.domain_manager.api_domains")
        defaults.set(clock.now().timeIntervalSince1970, forKey: "jmreader.domain_manager.api_domains_updated_at")

        let freshPayload = try Self.encryptDomainPayload(servers: ["api-fresh.example.com"])
        let transport = MockHTTPTransport { request in
            (freshPayload, Self.makeResponse(url: request.url!, statusCode: 200))
        }

        let manager = JMDomainManager(
            transport: transport,
            userDefaultsSuiteName: suiteName,
            now: { clock.now() }
        )

        // Legacy unversioned cache must be ignored immediately on init.
        let initialPool = await manager.apiDomains()
        XCTAssertEqual(initialPool, JMConstants.builtinApiDomains)
        XCTAssertFalse(initialPool.contains("www.cdnhjk.net"))
        XCTAssertFalse(initialPool.contains("www.cdngwc.cc"))

        // And refreshApiDomains(force: false) must fetch remote domains instead of trusting legacy TTL.
        let refreshed = await manager.refreshApiDomains(force: false)
        XCTAssertEqual(refreshed.first, "api-fresh.example.com")
        let count = await transport.requestCount()
        XCTAssertEqual(count, 1)
    }

    func testMeasureDomainsWhenAllFailPreservesCurrentDomain() async {
        let transport = MockHTTPTransport { request in
            if request.url?.host == JMConstants.builtinApiDomains[0] {
                throw URLError(.notConnectedToInternet)
            }
            return (Data(), Self.makeResponse(url: request.url!, statusCode: 403))
        }
        let manager = JMDomainManager(transport: transport, userDefaultsSuiteName: suiteName)

        let apiResults = await manager.measureApiDomains()
        XCTAssertEqual(apiResults.count, JMConstants.builtinApiDomains.count)
        XCTAssertTrue(apiResults.allSatisfy { !$0.isReachable && $0.latencyMs == nil })
        XCTAssertNil(apiResults[0].statusCode)
        XCTAssertEqual(apiResults[1].statusCode, 403)
        let currentApi = await manager.currentApiDomain()
        XCTAssertEqual(currentApi, JMConstants.builtinApiDomains[0])

        let imgResults = await manager.measureImageDomains()
        XCTAssertEqual(imgResults.count, JMConstants.builtinImageDomains.count)
        XCTAssertTrue(imgResults.allSatisfy { !$0.isReachable && $0.latencyMs == nil })
        let currentImg = await manager.currentImageDomain()
        XCTAssertEqual(currentImg, JMConstants.builtinImageDomains[0])
    }

    // MARK: - P0-3 Image CDN Persistence & Explicit Selection Protection

    func testSelectImageDomainPersistsAcrossInstancesAndMergesBuiltins() async {
        let transport = MockHTTPTransport { request in
            (Data(), Self.makeResponse(url: request.url!, statusCode: 404))
        }

        let manager1 = JMDomainManager(transport: transport, userDefaultsSuiteName: suiteName)
        let initialExplicit = await manager1.isImageDomainExplicitlySelected()
        XCTAssertFalse(initialExplicit)

        let chosenBuiltin = JMConstants.builtinImageDomains[2]
        await manager1.selectImageDomain("https://\(chosenBuiltin.uppercased())/")

        let active1 = await manager1.currentImageDomain()
        let explicit1 = await manager1.isImageDomainExplicitlySelected()
        let epoch1 = await manager1.candidateImageDomainsWithEpoch().epoch
        XCTAssertEqual(active1, chosenBuiltin)
        XCTAssertTrue(explicit1)
        XCTAssertGreaterThanOrEqual(epoch1, 1)

        // Fresh manager with the same suite restores active image CDN, explicit flag, and epoch.
        let manager2 = JMDomainManager(transport: transport, userDefaultsSuiteName: suiteName)
        let active2 = await manager2.currentImageDomain()
        let explicit2 = await manager2.isImageDomainExplicitlySelected()
        let pool2 = await manager2.imageDomains()
        let epoch2 = await manager2.candidateImageDomainsWithEpoch().epoch
        XCTAssertEqual(active2, chosenBuiltin)
        XCTAssertTrue(explicit2)
        XCTAssertEqual(epoch2, epoch1)
        for builtin in JMConstants.builtinImageDomains {
            XCTAssertTrue(pool2.contains(builtin))
        }

        // Custom domain selection also persists and merges with builtins.
        await manager2.selectImageDomain("https://CDN-CUSTOM.EXAMPLE.COM/")
        let manager3 = JMDomainManager(transport: transport, userDefaultsSuiteName: suiteName)
        let active3 = await manager3.currentImageDomain()
        let pool3 = await manager3.imageDomains()
        XCTAssertEqual(active3, "cdn-custom.example.com")
        XCTAssertEqual(pool3.first, "cdn-custom.example.com")
        for builtin in JMConstants.builtinImageDomains {
            XCTAssertTrue(pool3.contains(builtin))
        }
    }

    func testMeasureImageDomainsPersistsFastestAndProtectsFromRegisterImageHost() async {
        let jpegBytes = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])
        let transport = MockHTTPTransport { request in
            let host = request.url?.host ?? ""
            if host == "cdn-msp2.jmapiproxy2.cc" {
                try await Task.sleep(for: .milliseconds(5))
                return (jpegBytes, Self.makeResponse(url: request.url!, statusCode: 200))
            }
            try await Task.sleep(for: .milliseconds(45))
            return (jpegBytes, Self.makeResponse(url: request.url!, statusCode: 200))
        }

        let manager = JMDomainManager(transport: transport, userDefaultsSuiteName: suiteName)
        let results = await manager.measureImageDomains(timeout: 5.0)
        XCTAssertEqual(results.first?.domain, "cdn-msp2.jmapiproxy2.cc")

        let reloaded = JMDomainManager(transport: transport, userDefaultsSuiteName: suiteName)
        let persistedActive = await reloaded.currentImageDomain()
        let persistedExplicit = await reloaded.isImageDomainExplicitlySelected()
        let persistedPool = await reloaded.imageDomains()
        XCTAssertEqual(persistedActive, "cdn-msp2.jmapiproxy2.cc")
        XCTAssertTrue(persistedExplicit)
        XCTAssertEqual(persistedPool.first, "cdn-msp2.jmapiproxy2.cc")

        // Server img_host from /setting must be added to pool without overwriting speed-tested selection.
        let registered = await reloaded.registerImageHost("https://cdn-server-override.example.com/")
        XCTAssertEqual(registered, "cdn-server-override.example.com")
        let activeAfterRegister = await reloaded.currentImageDomain()
        let poolAfterRegister = await reloaded.imageDomains()
        XCTAssertEqual(activeAfterRegister, "cdn-msp2.jmapiproxy2.cc")
        XCTAssertTrue(poolAfterRegister.contains("cdn-server-override.example.com"))
    }

    func testRegisterImageHostDoesNotOverwriteExplicitSelectionButAddsAndDeduplicates() async throws {
        let fixedTimestamp = 1_763_812_800
        let settingPayload: [String: Any] = [
            "jm3_version": JMConstants.appVersion,
            "img_host": "https://CDN-FROM-SETTING.EXAMPLE.COM/"
        ]
        let plainData = try JSONSerialization.data(withJSONObject: settingPayload)
        let keyData = Data(JMCrypto.md5Hex("\(fixedTimestamp)\(JMConstants.appDataSecret)").utf8)
        let encrypted = try JMCrypto.encryptAES256ECB(data: plainData, key: keyData)
        let envelope: [String: Any] = [
            "code": 200,
            "data": encrypted.base64EncodedString()
        ]
        let settingResponseData = try JSONSerialization.data(withJSONObject: envelope)

        let transport = MockHTTPTransport { request in
            (settingResponseData, Self.makeResponse(url: request.url!, statusCode: 200))
        }

        let manager = JMDomainManager(transport: transport, userDefaultsSuiteName: suiteName)
        let explicitChoice = JMConstants.builtinImageDomains[1]
        await manager.selectImageDomain(explicitChoice)

        // Invoke through JMApiClient.fetchSetting() to verify the full /setting path.
        let apiClient = JMApiClient(
            domainManager: manager,
            transport: transport,
            timestampProvider: { fixedTimestamp }
        )
        _ = try await apiClient.fetchSetting()
        // Calling registerImageHost again with different casing must deduplicate.
        _ = await manager.registerImageHost("cdn-from-setting.example.com")

        let active = await manager.currentImageDomain()
        let pool = await manager.imageDomains()
        XCTAssertEqual(active, explicitChoice)
        XCTAssertEqual(pool.filter { $0 == "cdn-from-setting.example.com" }.count, 1)

        // Verify persistence of both explicit active domain and registered server host across restarts.
        let reloaded = JMDomainManager(transport: transport, userDefaultsSuiteName: suiteName)
        let reloadedActive = await reloaded.currentImageDomain()
        let reloadedPool = await reloaded.imageDomains()
        XCTAssertEqual(reloadedActive, explicitChoice)
        XCTAssertEqual(reloadedPool.filter { $0 == "cdn-from-setting.example.com" }.count, 1)
    }

    func testRegisterImageHostPromotesWhenNoExplicitSelectionExistsAcrossInstances() async {
        let transport = MockHTTPTransport { request in
            (Data(), Self.makeResponse(url: request.url!, statusCode: 404))
        }

        let manager1 = JMDomainManager(transport: transport, userDefaultsSuiteName: suiteName)
        _ = await manager1.registerImageHost("https://cdn-auto-1.example.com/")
        let active1 = await manager1.currentImageDomain()
        let explicit1 = await manager1.isImageDomainExplicitlySelected()
        XCTAssertEqual(active1, "cdn-auto-1.example.com")
        XCTAssertFalse(explicit1)

        // Fresh instance restores server-provided host while keeping explicit flag false.
        let manager2 = JMDomainManager(transport: transport, userDefaultsSuiteName: suiteName)
        let restoredActive = await manager2.currentImageDomain()
        let restoredExplicit = await manager2.isImageDomainExplicitlySelected()
        XCTAssertEqual(restoredActive, "cdn-auto-1.example.com")
        XCTAssertFalse(restoredExplicit)

        // Because user never explicitly picked a CDN, a newer server img_host still promotes to active & front.
        _ = await manager2.registerImageHost("https://cdn-auto-2.example.com/")
        let active2 = await manager2.currentImageDomain()
        let pool2 = await manager2.imageDomains()
        XCTAssertEqual(active2, "cdn-auto-2.example.com")
        XCTAssertEqual(pool2.first, "cdn-auto-2.example.com")
    }

    func testImageFailoverPromotionRespectsEpochAndPersistsRotation() async {
        let transport = MockHTTPTransport { request in
            (Data(), Self.makeResponse(url: request.url!, statusCode: 404))
        }

        let manager = JMDomainManager(transport: transport, userDefaultsSuiteName: suiteName)
        let staleSnapshot = await manager.candidateImageDomainsWithEpoch()

        // Explicit selection bumps epoch, invalidating stale in-flight failover promotions.
        await manager.selectImageDomain(JMConstants.builtinImageDomains[3])
        await manager.promoteImageDomainAfterFailover(
            JMConstants.builtinImageDomains[1],
            expectedEpoch: staleSnapshot.epoch
        )
        let activeAfterStale = await manager.currentImageDomain()
        XCTAssertEqual(activeAfterStale, JMConstants.builtinImageDomains[3])

        // Matching epoch failover promotion + persistent failure rotation survives restart.
        let currentSnapshot = await manager.candidateImageDomainsWithEpoch()
        _ = await manager.reportImageFailure(
            failedDomain: JMConstants.builtinImageDomains[3],
            statusCode: 520,
            persist: true
        )
        await manager.promoteImageDomainAfterFailover(
            JMConstants.builtinImageDomains[1],
            expectedEpoch: currentSnapshot.epoch
        )

        let reloaded = JMDomainManager(transport: transport, userDefaultsSuiteName: suiteName)
        let reloadedActive = await reloaded.currentImageDomain()
        let reloadedPool = await reloaded.imageDomains()
        XCTAssertEqual(reloadedActive, JMConstants.builtinImageDomains[1])
        XCTAssertEqual(reloadedPool.first, JMConstants.builtinImageDomains[1])
    }

    // MARK: - Recovery Coalescing, v1->v2 Migration, Epoch Guards & Non-UTF8 Payload

    func testRefreshApiDomainsForRecoveryCoalescesConcurrentCallers() async throws {
        let clock = TestClock()
        let freshPayload = try Self.encryptDomainPayload(servers: ["api-coalesced.example.com"])

        let transport = MockHTTPTransport { request in
            try await Task.sleep(for: .milliseconds(80))
            return (freshPayload, Self.makeResponse(url: request.url!, statusCode: 200))
        }

        let manager = JMDomainManager(
            transport: transport,
            userDefaultsSuiteName: suiteName,
            now: { clock.now() }
        )

        async let firstCall = manager.refreshApiDomainsForRecovery()
        async let secondCall = manager.refreshApiDomainsForRecovery()

        let (first, second) = await (firstCall, secondCall)
        XCTAssertEqual(first.domains.first, "api-coalesced.example.com")
        XCTAssertEqual(second.domains.first, "api-coalesced.example.com")
        let totalRequests = await transport.requestCount()
        XCTAssertEqual(totalRequests, 1, "Concurrent recovery callers must share a single in-flight refresh")
    }

    func testSchemaV1MigrationCleanupNotBypassedBySelectOrFailover() async throws {
        let clock = TestClock()
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.set(1, forKey: "jmreader.domain_manager.api_domains_schema_version")
        defaults.set(["dead-v1-a.example.com", "dead-v1-b.example.com"], forKey: "jmreader.domain_manager.api_domains")
        defaults.set("dead-v1-a.example.com", forKey: "jmreader.domain_manager.active_api_domain")
        defaults.set(clock.now().timeIntervalSince1970, forKey: "jmreader.domain_manager.api_domains_updated_at")

        let freshPayload = try Self.encryptDomainPayload(servers: ["api-v2-fresh.example.com"])
        let transport = MockHTTPTransport { request in
            (freshPayload, Self.makeResponse(url: request.url!, statusCode: 200))
        }

        let manager = JMDomainManager(
            transport: transport,
            userDefaultsSuiteName: suiteName,
            now: { clock.now() }
        )

        // User selects an existing builtin domain before the first v2 refresh runs.
        let chosen = JMConstants.builtinApiDomains[1]
        await manager.selectApiDomain(chosen)

        // refreshApiDomains(force: false) must NOT resurrect stale v1 domains or skip remote refresh.
        let refreshed = await manager.refreshApiDomains(force: false)
        let requestCount = await transport.requestCount()
        XCTAssertEqual(requestCount, 1)
        XCTAssertFalse(refreshed.contains("dead-v1-a.example.com"))
        XCTAssertFalse(refreshed.contains("dead-v1-b.example.com"))
        XCTAssertTrue(refreshed.contains("api-v2-fresh.example.com"))
    }

    func testEpochGuardsProtectExplicitSelectionAcrossProbesRefreshAndFailureReports() async throws {
        let fixedTimestamp = 1_763_812_800
        let fixedDate = Date(timeIntervalSince1970: TimeInterval(fixedTimestamp))
        let healthyChapter = try Self.encryptChapterProbeEnvelope(
            images: ["00001.webp"],
            timestamp: fixedTimestamp
        )
        let freshPayload = try Self.encryptDomainPayload(servers: ["api-remote-only.example.com"])

        let d0 = JMConstants.builtinApiDomains[0]
        let d2 = JMConstants.builtinApiDomains[2]
        let transport = MockHTTPTransport { request in
            if request.url?.absoluteString == JMConstants.domainServerURLs[0] {
                try await Task.sleep(for: .milliseconds(80))
                return (freshPayload, Self.makeResponse(url: request.url!, statusCode: 200))
            }
            try await Task.sleep(for: .milliseconds(80))
            return (healthyChapter, Self.makeResponse(url: request.url!, statusCode: 200))
        }

        let manager = JMDomainManager(
            transport: transport,
            userDefaultsSuiteName: suiteName,
            now: { fixedDate }
        )

        // 1. Concurrent selectApiDomain during measureApiDomains must not be overwritten.
        let probeTask = Task {
            await manager.measureApiDomains(timeout: 5.0)
        }
        while await transport.requestCount() == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        await manager.selectApiDomain(d2)
        _ = await probeTask.value
        let activeAfterProbe = await manager.currentApiDomain()
        XCTAssertEqual(activeAfterProbe, d2)

        // 2. Concurrent selectApiDomain during refreshApiDomains preserves selection & pool membership.
        let countBeforeRefresh = await transport.requestCount()
        let refreshTask = Task {
            await manager.refreshApiDomains(force: true)
        }
        while await transport.requestCount() == countBeforeRefresh {
            try await Task.sleep(for: .milliseconds(5))
        }
        await manager.selectApiDomain("custom-selected.example.com")
        let poolAfterRefresh = await refreshTask.value
        let activeAfterRefresh = await manager.currentApiDomain()
        XCTAssertEqual(activeAfterRefresh, "custom-selected.example.com")
        XCTAssertTrue(poolAfterRefresh.contains("custom-selected.example.com"))
        XCTAssertTrue(poolAfterRefresh.contains("api-remote-only.example.com"))

        // 3. Stale expectedEpoch on reportApiFailure / reportImageFailure must not rotate active domain.
        let apiSnapshot = await manager.candidateApiDomainsWithEpoch()
        await manager.selectApiDomain(d0)
        let afterStaleApiReport = await manager.reportApiFailure(
            failedDomain: d0,
            statusCode: 520,
            persist: true,
            expectedEpoch: apiSnapshot.epoch
        )
        XCTAssertEqual(afterStaleApiReport, d0)
        let currentApi = await manager.currentApiDomain()
        XCTAssertEqual(currentApi, d0)

        let imgSnapshot = await manager.candidateImageDomainsWithEpoch()
        let chosenImg = JMConstants.builtinImageDomains[2]
        await manager.selectImageDomain(chosenImg)
        let afterStaleImgReport = await manager.reportImageFailure(
            failedDomain: chosenImg,
            statusCode: 520,
            persist: true,
            expectedEpoch: imgSnapshot.epoch
        )
        XCTAssertEqual(afterStaleImgReport, chosenImg)
        let currentImg = await manager.currentImageDomain()
        XCTAssertEqual(currentImg, chosenImg)
    }

    func testRefreshApiDomainsToleratesNonUTF8LeadingObfuscationBytes() async throws {
        let validPayload = try Self.encryptDomainPayload(servers: ["api-nonutf8.example.com"])
        var rawBytes = Data([0xFF, 0xFE, 0x80, 0xC0])
        rawBytes.append(validPayload)
        let payloadBytes = rawBytes

        let transport = MockHTTPTransport { request in
            (payloadBytes, Self.makeResponse(url: request.url!, statusCode: 200))
        }

        let manager = JMDomainManager(transport: transport, userDefaultsSuiteName: suiteName)
        let domains = await manager.refreshApiDomains(force: true)
        XCTAssertEqual(domains.first, "api-nonutf8.example.com")
    }

    func testRegisterImageHostHandlesProtocolRelativeURL() async {
        let transport = MockHTTPTransport { request in
            (Data(), Self.makeResponse(url: request.url!, statusCode: 404))
        }
        let manager = JMDomainManager(transport: transport, userDefaultsSuiteName: suiteName)

        let registered = await manager.registerImageHost("//CDN-PROTO.EXAMPLE.COM/media")
        XCTAssertEqual(registered, "cdn-proto.example.com")
        let current = await manager.currentImageDomain()
        XCTAssertEqual(current, "cdn-proto.example.com")
    }

    // MARK: - Plan B: Metrics, Throughput Ranking, Health Backoff, Custom Domains, Hedging & Warmup

    func testMeasureApiAndImageDomainsPopulateMetricsHeadersAndThroughputFirstWithLatencyFallback() async throws {
        let fixedTimestamp = 1_763_812_800
        let fixedDate = Date(timeIntervalSince1970: TimeInterval(fixedTimestamp))
        let healthyChapter = try Self.encryptChapterProbeEnvelope(
            images: ["00001.webp", "00002.webp"],
            timestamp: fixedTimestamp
        )

        var largeJPEG = Data([0xFF, 0xD8, 0xFF, 0xE0])
        largeJPEG.append(Data(repeating: 0xAB, count: 64 * 1024 - 4))
        let payload64KB = largeJPEG

        let d0 = JMConstants.builtinApiDomains[0]
        let d1 = JMConstants.builtinApiDomains[1]
        let img0 = JMConstants.builtinImageDomains[0]
        let img1 = JMConstants.builtinImageDomains[1]

        let metricsTransport = MockMetricsHTTPTransport { request in
            let host = request.url?.host ?? ""
            let path = request.url?.path ?? ""
            if path == "/chapter" {
                switch host {
                case d0:
                    let metrics = JMHTTPMetrics(
                        connectMs: 120.0,
                        ttfbMs: 85.0,
                        totalMs: 210.0,
                        networkProtocol: "h2",
                        isReusedConnection: false
                    )
                    return (healthyChapter, Self.makeResponse(url: request.url!, statusCode: 200), metrics)
                case d1:
                    // Even with longer wall-clock delay, smaller ttfbMs from metrics must win.
                    try await Task.sleep(for: .milliseconds(15))
                    let metrics = JMHTTPMetrics(
                        connectMs: 0.0,
                        ttfbMs: 25.0,
                        totalMs: 30.0,
                        networkProtocol: "h3",
                        isReusedConnection: true
                    )
                    return (healthyChapter, Self.makeResponse(url: request.url!, statusCode: 200), metrics)
                default:
                    return (Data(), Self.makeResponse(url: request.url!, statusCode: 503), nil)
                }
            } else {
                switch host {
                case img0:
                    // Lower TTFB (15ms), but slow total transfer (postConnect = 400ms -> 160 KB/s).
                    let metrics = JMHTTPMetrics(
                        connectMs: 20.0,
                        ttfbMs: 15.0,
                        totalMs: 420.0,
                        networkProtocol: "h2",
                        isReusedConnection: false
                    )
                    return (payload64KB, Self.makeResponse(url: request.url!, statusCode: 200), metrics)
                case img1:
                    // Higher TTFB (40ms), but much higher throughput (postConnect = 50ms -> 1280 KB/s).
                    let metrics = JMHTTPMetrics(
                        connectMs: 0.0,
                        ttfbMs: 40.0,
                        totalMs: 50.0,
                        networkProtocol: "h3",
                        isReusedConnection: true
                    )
                    return (payload64KB, Self.makeResponse(url: request.url!, statusCode: 200), metrics)
                default:
                    return (Data(), Self.makeResponse(url: request.url!, statusCode: 503), nil)
                }
            }
        }

        let manager = JMDomainManager(
            transport: metricsTransport,
            userDefaultsSuiteName: suiteName,
            now: { fixedDate }
        )

        // Verify imageHeaders includes identity Accept-Encoding.
        let imageHeaders = await manager.imageHeaders()
        XCTAssertEqual(imageHeaders["Accept-Encoding"], JMConstants.imageAcceptEncoding)

        // 1. API probe populates JMDomainLatency metrics fields and sorts by TTFB.
        let apiResults = await manager.measureApiDomains(timeout: 5.0)
        XCTAssertEqual(apiResults.count, JMConstants.builtinApiDomains.count)
        XCTAssertEqual(apiResults[0].domain, d1)
        XCTAssertTrue(apiResults[0].isReachable)
        XCTAssertEqual(apiResults[0].latencyMs, 25.0)
        XCTAssertEqual(apiResults[0].connectMs, 0.0)
        XCTAssertEqual(apiResults[0].ttfbMs, 25.0)
        XCTAssertNil(apiResults[0].throughputKBps)
        XCTAssertEqual(apiResults[0].networkProtocol, "h3")
        XCTAssertTrue(apiResults[0].isReusedConnection)

        XCTAssertEqual(apiResults[1].domain, d0)
        XCTAssertTrue(apiResults[1].isReachable)
        XCTAssertEqual(apiResults[1].latencyMs, 85.0)
        XCTAssertEqual(apiResults[1].connectMs, 120.0)
        XCTAssertEqual(apiResults[1].ttfbMs, 85.0)
        XCTAssertNil(apiResults[1].throughputKBps)
        XCTAssertEqual(apiResults[1].networkProtocol, "h2")
        XCTAssertFalse(apiResults[1].isReusedConnection)

        for unreachable in apiResults.dropFirst(2) {
            XCTAssertFalse(unreachable.isReachable)
            XCTAssertNil(unreachable.connectMs)
            XCTAssertNil(unreachable.ttfbMs)
            XCTAssertNil(unreachable.networkProtocol)
            XCTAssertFalse(unreachable.isReusedConnection)
        }

        // 2. Image probe disables cookies, sends Accept-Encoding: identity, populates metrics,
        //    and ranks by throughput first over lower TTFB.
        let imageResults = await manager.measureImageDomains(timeout: 5.0)
        XCTAssertEqual(imageResults.count, JMConstants.builtinImageDomains.count)
        XCTAssertEqual(imageResults[0].domain, img1)
        XCTAssertTrue(imageResults[0].isReachable)
        XCTAssertEqual(imageResults[0].connectMs, 0.0)
        XCTAssertEqual(imageResults[0].ttfbMs, 40.0)
        XCTAssertEqual(imageResults[0].latencyMs, 40.0)
        XCTAssertEqual(imageResults[0].networkProtocol, "h3")
        XCTAssertTrue(imageResults[0].isReusedConnection)
        XCTAssertEqual(try XCTUnwrap(imageResults[0].throughputKBps), 1280.0, accuracy: 0.1)

        XCTAssertEqual(imageResults[1].domain, img0)
        XCTAssertTrue(imageResults[1].isReachable)
        XCTAssertEqual(imageResults[1].connectMs, 20.0)
        XCTAssertEqual(imageResults[1].ttfbMs, 15.0)
        XCTAssertEqual(imageResults[1].latencyMs, 15.0)
        XCTAssertEqual(imageResults[1].networkProtocol, "h2")
        XCTAssertFalse(imageResults[1].isReusedConnection)
        XCTAssertEqual(try XCTUnwrap(imageResults[1].throughputKBps), 160.0, accuracy: 0.1)

        let activeImg = await manager.currentImageDomain()
        XCTAssertEqual(activeImg, img1)

        let recordedRequests = await metricsTransport.requests()
        let apiProbeRequests = recordedRequests.filter { $0.url?.path == "/chapter" }
        let imageProbeRequests = recordedRequests.filter { $0.url?.path == "/media/albums/1203553_3x4.jpg" }
        XCTAssertEqual(apiProbeRequests.count, JMConstants.builtinApiDomains.count)
        XCTAssertEqual(imageProbeRequests.count, JMConstants.builtinImageDomains.count)
        for req in apiProbeRequests {
            XCTAssertFalse(req.httpShouldHandleCookies)
            XCTAssertEqual(req.cachePolicy, .reloadIgnoringLocalCacheData)
            XCTAssertEqual(req.value(forHTTPHeaderField: "Accept-Encoding"), JMConstants.apiAcceptEncoding)
        }
        for req in imageProbeRequests {
            XCTAssertFalse(req.httpShouldHandleCookies)
            XCTAssertEqual(req.cachePolicy, .reloadIgnoringLocalCacheData)
            XCTAssertEqual(req.value(forHTTPHeaderField: "Accept-Encoding"), JMConstants.imageAcceptEncoding)
        }

        // 3. Mock transport without metrics and < 1KB payload falls back to wall-clock latency ranking.
        let fallbackSuite = "test.\(UUID().uuidString)"
        addTeardownBlock {
            UserDefaults(suiteName: fallbackSuite)?.removePersistentDomain(forName: fallbackSuite)
        }
        let tinyJPEG = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])
        let mockTransport = MockHTTPTransport { request in
            let host = request.url?.host ?? ""
            switch host {
            case img0:
                try await Task.sleep(for: .milliseconds(45))
                return (tinyJPEG, Self.makeResponse(url: request.url!, statusCode: 200))
            case img1:
                try await Task.sleep(for: .milliseconds(5))
                return (tinyJPEG, Self.makeResponse(url: request.url!, statusCode: 200))
            default:
                return (Data(), Self.makeResponse(url: request.url!, statusCode: 503))
            }
        }
        let fallbackManager = JMDomainManager(transport: mockTransport, userDefaultsSuiteName: fallbackSuite)
        let fallbackResults = await fallbackManager.measureImageDomains(timeout: 5.0)
        XCTAssertEqual(fallbackResults[0].domain, img1)
        XCTAssertEqual(fallbackResults[1].domain, img0)
        XCTAssertNil(fallbackResults[0].throughputKBps)
        XCTAssertNil(fallbackResults[1].throughputKBps)
        XCTAssertLessThan(try XCTUnwrap(fallbackResults[0].latencyMs), try XCTUnwrap(fallbackResults[1].latencyMs))
    }

    func testApiAndImageBackoffDemotionExponentialCapRecoveryAndClears() async throws {
        let clock = TestClock()
        let tinyJPEG = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])

        let transport = MockHTTPTransport { request in
            let path = request.url?.path ?? ""
            if path == "/chapter" {
                let ts = Int(clock.now().timeIntervalSince1970)
                let payload = try Self.encryptChapterProbeEnvelope(images: ["00001.webp"], timestamp: ts)
                return (payload, Self.makeResponse(url: request.url!, statusCode: 200))
            }
            return (tinyJPEG, Self.makeResponse(url: request.url!, statusCode: 200))
        }

        let manager = JMDomainManager(
            transport: transport,
            userDefaultsSuiteName: suiteName,
            now: { clock.now() }
        )

        let d0 = JMConstants.builtinApiDomains[0]
        let d1 = JMConstants.builtinApiDomains[1]
        let d2 = JMConstants.builtinApiDomains[2]
        let d3 = JMConstants.builtinApiDomains[3]

        // Non-failover HTTP 400 does not trigger API backoff.
        _ = await manager.reportApiFailure(failedDomain: d0, statusCode: 400)
        let noBackoff400 = await manager.apiDomainBackoffUntil(d0)
        XCTAssertNil(noBackoff400)

        // Exponential backoff progression: 30s -> 60s -> 120s -> 240s -> cap 300s -> cap 300s.
        let t0 = clock.now()
        let expectedDelays: [TimeInterval] = [30, 60, 120, 240, 300, 300]
        for expectedDelay in expectedDelays {
            _ = await manager.reportApiFailure(failedDomain: d0, statusCode: 520)
            let until = await manager.apiDomainBackoffUntil(d0)
            XCTAssertEqual(until, t0.addingTimeInterval(expectedDelay))
        }

        // Backed-off host is demoted behind healthy hosts in candidateApiDomains().
        let candidatesAfterD0Fail = await manager.candidateApiDomains()
        XCTAssertEqual(candidatesAfterD0Fail.last, d0)
        XCTAssertEqual(candidatesAfterD0Fail.first, d1)

        // Back off remaining hosts: d1 at t0 + 10s (until t0 + 40s), d2 & d3 at t0 + 20s (until t0 + 50s).
        // After d3 fails, activeApiDomain wraps to d0 (still backed off until t0 + 300s).
        clock.advance(by: 10)
        _ = await manager.reportApiFailure(failedDomain: d1, statusCode: 503)
        clock.advance(by: 10)
        _ = await manager.reportApiFailure(failedDomain: d2, statusCode: 503)
        _ = await manager.reportApiFailure(failedDomain: d3, statusCode: 503)

        // When ALL API hosts are backed off, candidateApiDomains() still falls back to the full pool.
        let activeWhileAllBackedOff = await manager.currentApiDomain()
        XCTAssertEqual(activeWhileAllBackedOff, d0)
        let allBackedOffCandidates = await manager.candidateApiDomains()
        XCTAssertEqual(allBackedOffCandidates.count, JMConstants.builtinApiDomains.count)
        XCTAssertEqual(Set(allBackedOffCandidates), Set(JMConstants.builtinApiDomains))
        XCTAssertEqual(allBackedOffCandidates.first, d0)

        // At t0 + 45s, non-active d1's backoff (t0 + 40s) has expired while active d0 (t0 + 300s)
        // and d2/d3 (t0 + 50s) remain backed off.
        clock.advance(by: 25)
        let d1AfterExpiry = await manager.apiDomainBackoffUntil(d1)
        let d0StillBackedOff = await manager.apiDomainBackoffUntil(d0)
        XCTAssertNil(d1AfterExpiry)
        XCTAssertNotNil(d0StillBackedOff)

        let candidatesAfterExpiry = await manager.candidateApiDomains()
        XCTAssertEqual(
            candidatesAfterExpiry.first,
            d1,
            "Recovered host must leapfrog still-backed-off active host"
        )

        // Verify backoff clears via reportApiSuccess, selectApiDomain, and reachable measureApiDomains.
        await manager.reportApiSuccess(d0)
        let d0AfterSuccess = await manager.apiDomainBackoffUntil(d0)
        XCTAssertNil(d0AfterSuccess)

        await manager.selectApiDomain(d2)
        let d2AfterSelect = await manager.apiDomainBackoffUntil(d2)
        XCTAssertNil(d2AfterSelect)

        let d3BeforeProbe = await manager.apiDomainBackoffUntil(d3)
        XCTAssertNotNil(d3BeforeProbe)
        _ = await manager.measureApiDomains(timeout: 5.0)
        let d3AfterProbe = await manager.apiDomainBackoffUntil(d3)
        XCTAssertNil(d3AfterProbe)

        // Image domain backoff: 404 does not back off; exponential cap; demotion; all-backed-off fallback; recovery; clears.
        let imgDomains = await manager.imageDomains()
        let img0 = imgDomains[0]
        let img1 = imgDomains[1]
        let img2 = imgDomains[2]
        let img3 = imgDomains[3]

        _ = await manager.reportImageFailure(failedDomain: img0, statusCode: 404)
        let imgNoBackoff404 = await manager.imageDomainBackoffUntil(img0)
        XCTAssertNil(imgNoBackoff404)

        let imgBaseTime = clock.now()
        _ = await manager.reportImageFailure(failedDomain: img0, statusCode: 520)
        let imgFirstBackoff = await manager.imageDomainBackoffUntil(img0)
        XCTAssertEqual(imgFirstBackoff, imgBaseTime.addingTimeInterval(30))

        _ = await manager.reportImageFailure(failedDomain: img0, statusCode: 520)
        let imgSecondBackoff = await manager.imageDomainBackoffUntil(img0)
        XCTAssertEqual(imgSecondBackoff, imgBaseTime.addingTimeInterval(60))

        let imgCandidatesDemoted = await manager.candidateImageDomains()
        XCTAssertEqual(imgCandidatesDemoted.last, img0)
        XCTAssertEqual(imgCandidatesDemoted.first, img1)

        // Back off img1 at +10s (until +40s), then remaining image domains at +20s (until +50s),
        // wrapping activeImageDomain back to img0 (backed off until +60s).
        clock.advance(by: 10)
        _ = await manager.reportImageFailure(failedDomain: img1, statusCode: 503)
        clock.advance(by: 10)
        for domain in imgDomains where domain != img0 && domain != img1 {
            _ = await manager.reportImageFailure(failedDomain: domain, statusCode: 503)
        }
        let activeImgWhileAllBackedOff = await manager.currentImageDomain()
        XCTAssertEqual(activeImgWhileAllBackedOff, img0)
        let allImgBackedOff = await manager.candidateImageDomains()
        XCTAssertEqual(allImgBackedOff.count, imgDomains.count)
        XCTAssertEqual(Set(allImgBackedOff), Set(imgDomains))

        // At imgBaseTime + 45s, non-active img1 recovers ahead of still-backed-off active img0 and img2..img9.
        clock.advance(by: 25)
        let img1Recovered = await manager.imageDomainBackoffUntil(img1)
        let img0StillBackedOff = await manager.imageDomainBackoffUntil(img0)
        XCTAssertNil(img1Recovered)
        XCTAssertNotNil(img0StillBackedOff)
        let imgCandidatesRecovered = await manager.candidateImageDomains()
        XCTAssertEqual(imgCandidatesRecovered.first, img1)

        // Verify image backoff clears via reportImageSuccess, selectImageDomain, and reachable measureImageDomains.
        await manager.reportImageSuccess(img0)
        let img0AfterSuccess = await manager.imageDomainBackoffUntil(img0)
        XCTAssertNil(img0AfterSuccess)

        await manager.selectImageDomain(img2)
        let img2AfterSelect = await manager.imageDomainBackoffUntil(img2)
        XCTAssertNil(img2AfterSelect)

        let img3BeforeProbe = await manager.imageDomainBackoffUntil(img3)
        XCTAssertNotNil(img3BeforeProbe)
        _ = await manager.measureImageDomains(timeout: 5.0)
        let img3AfterProbe = await manager.imageDomainBackoffUntil(img3)
        XCTAssertNil(img3AfterProbe)
    }

    func testCustomApiAndImageDomainsValidationPersistenceRefreshSurvivalAndActiveRemovalFallback() async throws {
        let remotePayload = try Self.encryptDomainPayload(servers: ["api-remote-fresh.example.com"])
        let transport = MockHTTPTransport { request in
            (remotePayload, Self.makeResponse(url: request.url!, statusCode: 200))
        }
        let manager = JMDomainManager(transport: transport, userDefaultsSuiteName: suiteName)

        // Invalid custom API & image domains (including malformed/negative ports, non-HTTP schemes, and invalid DNS labels) must be rejected without crashing.
        let invalidInputs = [
            "",
            "   ",
            "no-dot-host",
            "bad host.example.com",
            "user@api.example.com",
            "bad..example.com",
            ".leading.example.com",
            "trailing.example.com.",
            "api.example.com:99999",
            "api.example.com:-1",
            "api.example.com:0",
            "api.example.com:+443",
            "api.example.com:0443",
            "api.example.com:abc",
            "api.example.com:",
            "api.example.com:80:443",
            "my.scheme://api.example.com",
            "-bad.example.com",
            "bad-.example.com",
            "bad!host$.example.com",
            "123.456.789.0"
        ]
        for invalid in invalidInputs {
            let apiAdded = await manager.addCustomApiDomain(invalid)
            let imgAdded = await manager.addCustomImageDomain(invalid)
            XCTAssertNil(apiAdded, "Expected invalid API domain '\(invalid)' to be rejected")
            XCTAssertNil(imgAdded, "Expected invalid image domain '\(invalid)' to be rejected")
        }

        // Direct apiURL construction with negative/malformed ports must throw cleanly rather than crashing URLComponents.port.
        for badHost in ["api.example.com:-1", "api.example.com:0", "api.example.com:+443", "api.example.com:abc"] {
            do {
                _ = try await manager.apiURL(path: "/setting", domain: badHost)
                XCTFail("Expected invalidURL error for malformed host '\(badHost)'")
            } catch {
                // Expected JMApiError.invalidURL
            }
        }

        // Valid API custom domains normalize, deduplicate, and persist across reloads.
        let apiCustom1 = await manager.addCustomApiDomain("  https://API-CUSTOM-1.EXAMPLE.COM/path?x=1  ")
        XCTAssertEqual(apiCustom1, "api-custom-1.example.com")
        let apiCustom1Dup = await manager.addCustomApiDomain("api-custom-1.example.com")
        XCTAssertEqual(apiCustom1Dup, "api-custom-1.example.com")
        let apiCustom2 = await manager.addCustomApiDomain("api-custom-2.example.com:8443")
        XCTAssertEqual(apiCustom2, "api-custom-2.example.com:8443")

        let customApiList = await manager.customApiDomains()
        XCTAssertEqual(customApiList, ["api-custom-1.example.com", "api-custom-2.example.com:8443"])

        // Select custom API domain as active, then force remote refresh: custom domains must survive
        // and active custom API domain must remain active.
        await manager.selectApiDomain("api-custom-1.example.com")
        let refreshedPool = await manager.refreshApiDomains(force: true)
        XCTAssertTrue(refreshedPool.contains("api-remote-fresh.example.com"))
        XCTAssertTrue(refreshedPool.contains("api-custom-1.example.com"))
        XCTAssertTrue(refreshedPool.contains("api-custom-2.example.com:8443"))
        let activeAfterRefresh = await manager.currentApiDomain()
        XCTAssertEqual(activeAfterRefresh, "api-custom-1.example.com")

        // Persistence across fresh JMDomainManager instance.
        let reloaded1 = JMDomainManager(transport: transport, userDefaultsSuiteName: suiteName)
        let reloadedCustomApi = await reloaded1.customApiDomains()
        let reloadedActiveApi = await reloaded1.currentApiDomain()
        XCTAssertEqual(reloadedCustomApi, ["api-custom-1.example.com", "api-custom-2.example.com:8443"])
        XCTAssertEqual(reloadedActiveApi, "api-custom-1.example.com")

        // Removing the active custom API domain falls back cleanly to a remaining domain.
        await reloaded1.removeCustomApiDomain("https://API-CUSTOM-1.EXAMPLE.COM/")
        let remainingCustomApi = await reloaded1.customApiDomains()
        let remainingApiPool = await reloaded1.apiDomains()
        let fallbackActiveApi = await reloaded1.currentApiDomain()
        XCTAssertEqual(remainingCustomApi, ["api-custom-2.example.com:8443"])
        XCTAssertFalse(remainingApiPool.contains("api-custom-1.example.com"))
        XCTAssertNotEqual(fallbackActiveApi, "api-custom-1.example.com")
        XCTAssertTrue(remainingApiPool.contains(fallbackActiveApi))

        // Adding and removing an actively selected builtin API domain as custom keeps it in apiPool AND active.
        let builtinApi1 = JMConstants.builtinApiDomains[1]
        await reloaded1.selectApiDomain(builtinApi1)
        _ = await reloaded1.addCustomApiDomain(builtinApi1)
        await reloaded1.removeCustomApiDomain(builtinApi1)
        let poolAfterBuiltinCustomRemoval = await reloaded1.apiDomains()
        let activeAfterBuiltinApiCustomRemoval = await reloaded1.currentApiDomain()
        XCTAssertTrue(poolAfterBuiltinCustomRemoval.contains(builtinApi1))
        XCTAssertEqual(activeAfterBuiltinApiCustomRemoval, builtinApi1)

        // Adding and removing an explicitly selected builtin image CDN as custom keeps it active & explicit.
        let builtinImg2 = JMConstants.builtinImageDomains[2]
        await reloaded1.selectImageDomain(builtinImg2)
        _ = await reloaded1.addCustomImageDomain(builtinImg2)
        await reloaded1.removeCustomImageDomain(builtinImg2)
        let imgPoolAfterBuiltinCustomRemoval = await reloaded1.imageDomains()
        let activeAfterBuiltinImgCustomRemoval = await reloaded1.currentImageDomain()
        let explicitAfterBuiltinImgCustomRemoval = await reloaded1.isImageDomainExplicitlySelected()
        XCTAssertTrue(imgPoolAfterBuiltinCustomRemoval.contains(builtinImg2))
        XCTAssertEqual(activeAfterBuiltinImgCustomRemoval, builtinImg2)
        XCTAssertTrue(explicitAfterBuiltinImgCustomRemoval)

        // Valid custom image domains normalize, deduplicate, persist, and fall back on active removal.
        let imgCustom = await reloaded1.addCustomImageDomain("https://CDN-CUSTOM-A.EXAMPLE.COM/media")
        XCTAssertEqual(imgCustom, "cdn-custom-a.example.com")
        _ = await reloaded1.addCustomImageDomain("cdn-custom-a.example.com")
        let customImgList = await reloaded1.customImageDomains()
        XCTAssertEqual(customImgList, ["cdn-custom-a.example.com"])

        await reloaded1.selectImageDomain("cdn-custom-a.example.com")
        let reloaded2 = JMDomainManager(transport: transport, userDefaultsSuiteName: suiteName)
        let persistedCustomImg = await reloaded2.customImageDomains()
        let persistedActiveImg = await reloaded2.currentImageDomain()
        let persistedExplicitImg = await reloaded2.isImageDomainExplicitlySelected()
        XCTAssertEqual(persistedCustomImg, ["cdn-custom-a.example.com"])
        XCTAssertEqual(persistedActiveImg, "cdn-custom-a.example.com")
        XCTAssertTrue(persistedExplicitImg)

        await reloaded2.removeCustomImageDomain("cdn-custom-a.example.com")
        let afterRemoveCustomImg = await reloaded2.customImageDomains()
        let afterRemoveImgPool = await reloaded2.imageDomains()
        let fallbackActiveImg = await reloaded2.currentImageDomain()
        let explicitAfterRemove = await reloaded2.isImageDomainExplicitlySelected()
        XCTAssertTrue(afterRemoveCustomImg.isEmpty)
        XCTAssertFalse(afterRemoveImgPool.contains("cdn-custom-a.example.com"))
        XCTAssertNotEqual(fallbackActiveImg, "cdn-custom-a.example.com")
        XCTAssertTrue(afterRemoveImgPool.contains(fallbackActiveImg))
        XCTAssertFalse(explicitAfterRemove)
    }

    func testRegisterDiscoveredImageHostsDeduplicatesAndPreservesActiveSelection() async {
        let transport = MockHTTPTransport { request in
            (Data(), Self.makeResponse(url: request.url!, statusCode: 404))
        }
        let manager = JMDomainManager(transport: transport, userDefaultsSuiteName: suiteName)

        let emptyResult = await manager.registerDiscoveredImageHosts(["", "   "])
        XCTAssertEqual(emptyResult, [])

        // Default active host is preserved and newly discovered hosts are deduplicated & inserted after it.
        let initialActive = await manager.currentImageDomain()
        let firstDiscovered = await manager.registerDiscoveredImageHosts([
            "https://CDN-SHUNT-A.EXAMPLE.COM/",
            "cdn-shunt-b.example.com",
            "CDN-SHUNT-A.EXAMPLE.COM",
            "   ",
            initialActive
        ])
        XCTAssertEqual(
            firstDiscovered,
            ["cdn-shunt-a.example.com", "cdn-shunt-b.example.com", initialActive]
        )
        let activeAfterFirst = await manager.currentImageDomain()
        let poolAfterFirst = await manager.imageDomains()
        XCTAssertEqual(activeAfterFirst, initialActive)
        XCTAssertEqual(poolAfterFirst.filter { $0 == "cdn-shunt-a.example.com" }.count, 1)
        XCTAssertEqual(poolAfterFirst.filter { $0 == "cdn-shunt-b.example.com" }.count, 1)
        XCTAssertEqual(poolAfterFirst[1], "cdn-shunt-a.example.com")
        XCTAssertEqual(poolAfterFirst[2], "cdn-shunt-b.example.com")

        // Explicit active selection is also preserved when more hosts are discovered later.
        let explicitChoice = JMConstants.builtinImageDomains[2]
        await manager.selectImageDomain(explicitChoice)
        _ = await manager.registerDiscoveredImageHosts([
            "https://cdn-shunt-c.example.com/media",
            "cdn-shunt-a.example.com"
        ])
        let activeAfterExplicit = await manager.currentImageDomain()
        let explicitFlag = await manager.isImageDomainExplicitlySelected()
        let poolAfterExplicit = await manager.imageDomains()
        XCTAssertEqual(activeAfterExplicit, explicitChoice)
        XCTAssertTrue(explicitFlag)
        XCTAssertEqual(poolAfterExplicit.filter { $0 == "cdn-shunt-c.example.com" }.count, 1)
        XCTAssertEqual(poolAfterExplicit.filter { $0 == "cdn-shunt-a.example.com" }.count, 1)

        // Discovered hosts persist across reload.
        let reloaded = JMDomainManager(transport: transport, userDefaultsSuiteName: suiteName)
        let reloadedActive = await reloaded.currentImageDomain()
        let reloadedPool = await reloaded.imageDomains()
        XCTAssertEqual(reloadedActive, explicitChoice)
        XCTAssertTrue(reloadedPool.contains("cdn-shunt-a.example.com"))
        XCTAssertTrue(reloadedPool.contains("cdn-shunt-b.example.com"))
        XCTAssertTrue(reloadedPool.contains("cdn-shunt-c.example.com"))
    }

    func testRefreshApiDomainsStaggeredHedgingFastPrimaryVsStalledPrimary() async throws {
        let serverURLs = [
            "https://svr1.hedge.test/newsvr-2025.txt",
            "https://svr2.hedge.test/newsvr-2025.txt",
            "https://svr3.hedge.test/newsvr-2025.txt"
        ]
        let primaryPayload = try Self.encryptDomainPayload(servers: ["api-primary-fast.example.com"])
        let hedgeWinnerPayload = try Self.encryptDomainPayload(servers: ["api-hedged-winner.example.com"])

        // 1. Fast primary returns immediately: must hit ONLY 1 domain server URL without launching hedges.
        let fastTransport = MockHTTPTransport { request in
            let urlString = request.url?.absoluteString ?? ""
            if urlString == serverURLs[0] {
                return (primaryPayload, Self.makeResponse(url: request.url!, statusCode: 200))
            }
            XCTFail("Fast primary should not trigger secondary domain server: \(urlString)")
            return (Data(), Self.makeResponse(url: request.url!, statusCode: 500))
        }
        let fastManager = JMDomainManager(
            transport: fastTransport,
            userDefaultsSuiteName: suiteName,
            domainServerURLs: serverURLs
        )
        let fastDomains = await fastManager.refreshApiDomains(force: true)
        XCTAssertEqual(fastDomains.first, "api-primary-fast.example.com")
        let fastCount = await fastTransport.requestCount()
        XCTAssertEqual(fastCount, 1)

        // 2. Stalled primary triggers concurrent hedge fallback after 400ms and picks first valid response.
        let hedgeSuite = "test.\(UUID().uuidString)"
        addTeardownBlock {
            UserDefaults(suiteName: hedgeSuite)?.removePersistentDomain(forName: hedgeSuite)
        }
        let stalledTransport = MockHTTPTransport { request in
            let urlString = request.url?.absoluteString ?? ""
            switch urlString {
            case serverURLs[0]:
                // Stalls well beyond hedge delay; must be cancelled once fallback succeeds.
                try await Task.sleep(for: .seconds(5))
                return (primaryPayload, Self.makeResponse(url: request.url!, statusCode: 200))
            case serverURLs[1]:
                return (Data("not-valid-cipher".utf8), Self.makeResponse(url: request.url!, statusCode: 200))
            case serverURLs[2]:
                try await Task.sleep(for: .milliseconds(15))
                return (hedgeWinnerPayload, Self.makeResponse(url: request.url!, statusCode: 200))
            default:
                return (Data(), Self.makeResponse(url: request.url!, statusCode: 500))
            }
        }
        let hedgeManager = JMDomainManager(
            transport: stalledTransport,
            userDefaultsSuiteName: hedgeSuite,
            domainServerURLs: serverURLs
        )
        let start = ContinuousClock.now
        let hedgedDomains = await hedgeManager.refreshApiDomains(force: true)
        let elapsed = start.duration(to: ContinuousClock.now)

        XCTAssertEqual(hedgedDomains.first, "api-hedged-winner.example.com")
        XCTAssertLessThan(elapsed, .seconds(2), "Staggered hedge must finish promptly instead of waiting 5s for stalled primary")
        let requestedURLs = Set((await stalledTransport.requests()).compactMap { $0.url?.absoluteString })
        XCTAssertEqual(requestedURLs, Set(serverURLs))
    }

    func testWarmUpActiveConnectionsSendsHeadRequestsWithoutCookies() async throws {
        let fixedTimestamp = 1_763_812_800
        let fixedDate = Date(timeIntervalSince1970: TimeInterval(fixedTimestamp))
        let transport = MockHTTPTransport { request in
            if request.url?.host == "cdn-warm.example.com" {
                throw URLError(.timedOut)
            }
            return (Data(), Self.makeResponse(url: request.url!, statusCode: 200))
        }
        let manager = JMDomainManager(
            transport: transport,
            userDefaultsSuiteName: suiteName,
            now: { fixedDate }
        )
        await manager.selectApiDomain("api-warm.example.com")
        await manager.selectImageDomain("cdn-warm.example.com")

        await manager.warmUpActiveConnections(timeout: 3.5)

        let requests = await transport.requests()
        XCTAssertEqual(requests.count, 2)

        let apiReq = try XCTUnwrap(requests.first { $0.url?.host == "api-warm.example.com" })
        XCTAssertEqual(apiReq.httpMethod, "HEAD")
        XCTAssertEqual(apiReq.url?.path, "/setting")
        XCTAssertFalse(apiReq.httpShouldHandleCookies)
        XCTAssertEqual(apiReq.timeoutInterval, 3.5)
        XCTAssertEqual(apiReq.value(forHTTPHeaderField: "token"), JMCrypto.token(timestamp: fixedTimestamp))
        XCTAssertEqual(apiReq.value(forHTTPHeaderField: "tokenparam"), JMCrypto.tokenParam(timestamp: fixedTimestamp))
        XCTAssertEqual(apiReq.value(forHTTPHeaderField: "Accept-Encoding"), JMConstants.apiAcceptEncoding)
        XCTAssertEqual(apiReq.value(forHTTPHeaderField: "User-Agent"), JMConstants.userAgent)

        let imgReq = try XCTUnwrap(requests.first { $0.url?.host == "cdn-warm.example.com" })
        XCTAssertEqual(imgReq.httpMethod, "HEAD")
        XCTAssertEqual(imgReq.url?.path, "/media/albums/1203553_3x4.jpg")
        XCTAssertFalse(imgReq.httpShouldHandleCookies)
        XCTAssertEqual(imgReq.timeoutInterval, 3.5)
        XCTAssertEqual(imgReq.value(forHTTPHeaderField: "Accept-Encoding"), JMConstants.imageAcceptEncoding)
        XCTAssertEqual(imgReq.value(forHTTPHeaderField: "Referer"), "https://api-warm.example.com")
        XCTAssertEqual(imgReq.value(forHTTPHeaderField: "X-Requested-With"), JMConstants.imageRequestedWith)
    }

    func testMeasureImageDomainsMixedThroughputAndNilThroughputStrictWeakOrderingAndAutoSelectFalse() async throws {
        let fixedTimestamp = 1_763_812_800
        let fixedDate = Date(timeIntervalSince1970: TimeInterval(fixedTimestamp))
        let healthyChapter = try Self.encryptChapterProbeEnvelope(
            images: ["00001.webp"],
            timestamp: fixedTimestamp
        )

        var largeJPEG = Data([0xFF, 0xD8, 0xFF, 0xE0])
        largeJPEG.append(Data(repeating: 0xCD, count: 64 * 1024 - 4))
        let payload64KB = largeJPEG
        let tinyJPEG = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])

        let d0 = JMConstants.builtinApiDomains[0]
        let d1 = JMConstants.builtinApiDomains[1]
        let img0 = JMConstants.builtinImageDomains[0]
        let img1 = JMConstants.builtinImageDomains[1]
        let img2 = JMConstants.builtinImageDomains[2]
        let img3 = JMConstants.builtinImageDomains[3]

        let transport = MockMetricsHTTPTransport { request in
            let host = request.url?.host ?? ""
            if request.url?.path == "/chapter" {
                switch host {
                case d0:
                    let metrics = JMHTTPMetrics(connectMs: 10, ttfbMs: 90, totalMs: 120, networkProtocol: "h2", isReusedConnection: false)
                    return (healthyChapter, Self.makeResponse(url: request.url!, statusCode: 200), metrics)
                case d1:
                    let metrics = JMHTTPMetrics(connectMs: 0, ttfbMs: 15, totalMs: 25, networkProtocol: "h3", isReusedConnection: true)
                    return (healthyChapter, Self.makeResponse(url: request.url!, statusCode: 200), metrics)
                default:
                    return (Data(), Self.makeResponse(url: request.url!, statusCode: 503), nil)
                }
            }

            // Mixed non-nil throughput (img0, img1) and nil throughput (img2, img3) with inverted TTFBs
            // that previously formed a comparator cycle in sortImageLatencyResults.
            switch host {
            case img0:
                // 160 KB/s, TTFB 50ms
                let metrics = JMHTTPMetrics(connectMs: 0, ttfbMs: 50, totalMs: 400, networkProtocol: "h2", isReusedConnection: true)
                return (payload64KB, Self.makeResponse(url: request.url!, statusCode: 200), metrics)
            case img1:
                // 1280 KB/s, TTFB 200ms (highest throughput despite highest TTFB)
                let metrics = JMHTTPMetrics(connectMs: 0, ttfbMs: 200, totalMs: 50, networkProtocol: "h3", isReusedConnection: true)
                return (payload64KB, Self.makeResponse(url: request.url!, statusCode: 200), metrics)
            case img2:
                // nil throughput (< 1KB payload, nil metrics), fast wall-clock ~15ms (< 50ms < 200ms)
                try await Task.sleep(for: .milliseconds(15))
                return (tinyJPEG, Self.makeResponse(url: request.url!, statusCode: 200), nil)
            case img3:
                // nil throughput, slower wall-clock ~60ms
                try await Task.sleep(for: .milliseconds(60))
                return (tinyJPEG, Self.makeResponse(url: request.url!, statusCode: 200), nil)
            default:
                return (Data(), Self.makeResponse(url: request.url!, statusCode: 503), nil)
            }
        }

        let manager = JMDomainManager(
            transport: transport,
            userDefaultsSuiteName: suiteName,
            now: { fixedDate }
        )

        // 1. autoSelectFastest: false measures & sorts accurately WITHOUT overwriting current active API/image selection.
        await manager.selectApiDomain(d0)
        let apiResultsNoAuto = await manager.measureApiDomains(timeout: 5.0, autoSelectFastest: false)
        XCTAssertEqual(apiResultsNoAuto[0].domain, d1)
        XCTAssertEqual(apiResultsNoAuto[1].domain, d0)
        let apiActiveAfterNoAuto = await manager.currentApiDomain()
        XCTAssertEqual(apiActiveAfterNoAuto, d0, "autoSelectFastest: false must preserve active API domain")

        await manager.selectImageDomain(img0)
        let imgResultsNoAuto = await manager.measureImageDomains(timeout: 5.0, autoSelectFastest: false)
        let reachableDomains = imgResultsNoAuto.prefix(4).map(\.domain)
        XCTAssertEqual(
            reachableDomains,
            [img1, img0, img2, img3],
            "Finite positive throughput must strictly outrank nil throughput, with nil entries ordered by latency"
        )
        XCTAssertEqual(try XCTUnwrap(imgResultsNoAuto[0].throughputKBps), 1280.0, accuracy: 0.1)
        XCTAssertEqual(try XCTUnwrap(imgResultsNoAuto[1].throughputKBps), 160.0, accuracy: 0.1)
        XCTAssertNil(imgResultsNoAuto[2].throughputKBps)
        XCTAssertNil(imgResultsNoAuto[3].throughputKBps)
        XCTAssertLessThan(
            try XCTUnwrap(imgResultsNoAuto[2].latencyMs),
            try XCTUnwrap(imgResultsNoAuto[3].latencyMs)
        )
        let imgActiveAfterNoAuto = await manager.currentImageDomain()
        XCTAssertEqual(imgActiveAfterNoAuto, img0, "autoSelectFastest: false must preserve active image domain")

        // 2. Default autoSelectFastest: true promotes the top-ranked throughput host (img1).
        let imgResultsAuto = await manager.measureImageDomains(timeout: 5.0)
        XCTAssertEqual(imgResultsAuto.first?.domain, img1)
        let imgActiveAfterAuto = await manager.currentImageDomain()
        XCTAssertEqual(imgActiveAfterAuto, img1)
    }
}
