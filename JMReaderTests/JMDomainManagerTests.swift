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
}
