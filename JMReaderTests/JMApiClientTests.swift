import Foundation
import Security
import XCTest
@testable import JMReader

private struct RecordedRequest: Sendable {
    let url: URL
    let host: String
    let path: String
    let method: String
    let headers: [String: String]
    let queryItems: [String: String]
    let bodyData: Data?

    func header(_ name: String) -> String? {
        if let exact = headers[name] {
            return exact
        }
        return headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    var formItems: [String: String] {
        guard let bodyData,
              let bodyText = String(data: bodyData, encoding: .utf8),
              !bodyText.isEmpty else {
            return [:]
        }
        var components = URLComponents()
        components.percentEncodedQuery = bodyText
        var map: [String: String] = [:]
        for item in components.queryItems ?? [] {
            map[item.name] = item.value ?? ""
        }
        return map
    }
}

private struct MockHTTPResponse: Sendable {
    let statusCode: Int
    let data: Data
    let headers: [String: String]?

    init(statusCode: Int, data: Data, headers: [String: String]? = nil) {
        self.statusCode = statusCode
        self.data = data
        self.headers = headers
    }
}

private actor MockHTTPTransport: JMHTTPTransport {
    typealias Handler = @Sendable (_ request: RecordedRequest, _ callIndex: Int) async throws -> MockHTTPResponse

    private let handler: Handler
    private var recorded: [RecordedRequest] = []

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url else {
            throw JMApiError.invalidURL("<nil>")
        }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var queryMap: [String: String] = [:]
        for item in components?.queryItems ?? [] {
            queryMap[item.name] = item.value ?? ""
        }

        let snapshot = RecordedRequest(
            url: url,
            host: url.host ?? "",
            path: url.path,
            method: request.httpMethod ?? "GET",
            headers: request.allHTTPHeaderFields ?? [:],
            queryItems: queryMap,
            bodyData: request.httpBody
        )
        let index = recorded.count
        recorded.append(snapshot)

        let result = try await handler(snapshot, index)
        guard let httpResponse = HTTPURLResponse(
            url: url,
            statusCode: result.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: result.headers
        ) else {
            throw JMApiError.nonHTTPResponse
        }
        return (result.data, httpResponse)
    }

    func requests() -> [RecordedRequest] {
        recorded
    }

    func requestCount() -> Int {
        recorded.count
    }
}

private final class AtomicIntBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int

    init(_ initialValue: Int) {
        self.value = initialValue
    }

    func next(incrementingBy delta: Int = 1) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let current = value
        value += delta
        return current
    }
}

final class JMApiClientTests: XCTestCase {
    private let fixedTimestamp = 1_763_812_800

    private func makeTestEnvironment(
        fixedTimestamp: Int? = nil,
        timestampProvider: (@Sendable () -> Int)? = nil,
        appVersion: String = JMConstants.appVersion,
        handler: @escaping MockHTTPTransport.Handler
    ) -> (client: JMApiClient, domainManager: JMDomainManager, transport: MockHTTPTransport) {
        let suiteName = "test.JMApiClientTests.\(UUID().uuidString)"
        addTeardownBlock {
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }

        let transport = MockHTTPTransport(handler: handler)
        let domainManager = JMDomainManager(
            transport: transport,
            userDefaultsSuiteName: suiteName
        )
        let tsValue = fixedTimestamp ?? self.fixedTimestamp
        let provider = timestampProvider ?? { tsValue }
        let client = JMApiClient(
            domainManager: domainManager,
            transport: transport,
            appVersion: appVersion,
            timestampProvider: provider
        )
        return (client, domainManager, transport)
    }

    private static func makeEncryptedEnvelope(
        jsonObject: Any,
        timestamp: Int,
        secret: String = JMConstants.appDataSecret,
        prefix: String = "",
        suffix: String = ""
    ) throws -> Data {
        let plainData = try JSONSerialization.data(withJSONObject: jsonObject)
        let keyData = Data(JMCrypto.md5Hex("\(timestamp)\(secret)").utf8)
        let encrypted = try JMCrypto.encryptAES256ECB(data: plainData, key: keyData)
        let envelope: [String: Any] = [
            "code": 200,
            "data": encrypted.base64EncodedString()
        ]
        let envelopeData = try JSONSerialization.data(withJSONObject: envelope)
        let envelopeText = String(decoding: envelopeData, as: UTF8.self)
        return Data((prefix + envelopeText + suffix).utf8)
    }

    private func assertStandardHeaders(
        _ request: RecordedRequest,
        timestamp: Int,
        expectedVersion: String,
        expectedToken: String
    ) {
        XCTAssertEqual(request.method, "GET")
        XCTAssertEqual(request.header("token"), expectedToken)
        XCTAssertEqual(request.header("tokenparam"), "\(timestamp),\(expectedVersion)")
        XCTAssertEqual(request.header("Accept"), "*/*")
        XCTAssertEqual(request.header("Accept-Encoding"), JMConstants.apiAcceptEncoding)
        XCTAssertEqual(request.header("User-Agent"), JMConstants.userAgent)
    }

    // MARK: - /setting

    func testFetchSettingRegistersImageHostAndUpgradesVersionOnlyWhenNewer() async throws {
        let ts = fixedTimestamp
        let env = makeTestEnvironment(fixedTimestamp: ts) { request, index in
            XCTAssertEqual(request.path, "/setting")
            if index == 0 {
                XCTAssertEqual(request.queryItems["app_img_shunt"], "2")
                XCTAssertEqual(request.queryItems["express"], "")
                let payload: [String: Any] = [
                    "jm3_version": "2.2.0",
                    "img_host": "https://cdn-fresh.example.com/",
                    "logo_path": "/media/logo.png",
                    "main_web_host": "18comic.vip"
                ]
                return MockHTTPResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts)
                )
            } else {
                XCTAssertTrue(request.queryItems.isEmpty)
                let payload: [String: Any] = [
                    "jm3_version": "2.0.9",
                    "img_host": "cdn-second.example.com"
                ]
                return MockHTTPResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts)
                )
            }
        }

        let initialVersion = await env.client.currentAppVersion()
        XCTAssertEqual(initialVersion, JMConstants.appVersion)

        let first = try await env.client.fetchSetting(imageShunt: 2)
        XCTAssertEqual(first.jm3Version, "2.2.0")
        XCTAssertEqual(first.imgHost, "https://cdn-fresh.example.com/")
        XCTAssertEqual(first.logoPath, "/media/logo.png")
        XCTAssertEqual(first.mainWebHost, "18comic.vip")

        let currentImageDomain = await env.domainManager.currentImageDomain()
        XCTAssertEqual(currentImageDomain, "cdn-fresh.example.com")
        let allImageDomains = await env.domainManager.imageDomains()
        XCTAssertEqual(allImageDomains.first, "cdn-fresh.example.com")

        let upgradedVersion = await env.client.currentAppVersion()
        XCTAssertEqual(upgradedVersion, "2.2.0")

        // Older jm3_version ("2.0.9") must NOT downgrade "2.2.0"
        let second = try await env.client.fetchSetting()
        XCTAssertEqual(second.jm3Version, "2.0.9")
        let afterOlderVersion = await env.client.currentAppVersion()
        XCTAssertEqual(afterOlderVersion, "2.2.0")

        let requests = await env.transport.requests()
        XCTAssertEqual(requests.count, 2)
        assertStandardHeaders(
            requests[0],
            timestamp: ts,
            expectedVersion: JMConstants.appVersion,
            expectedToken: JMCrypto.token(timestamp: ts)
        )
        assertStandardHeaders(
            requests[1],
            timestamp: ts,
            expectedVersion: "2.2.0",
            expectedToken: JMCrypto.token(timestamp: ts)
        )
    }

    // MARK: - /latest

    func testFetchLatestDecodesBareArrayAndWrappedResponses() async throws {
        let ts = fixedTimestamp
        let env = makeTestEnvironment(fixedTimestamp: ts) { request, index in
            XCTAssertEqual(request.path, "/latest")
            if index == 0 {
                XCTAssertEqual(request.queryItems["page"], "0")
                let bareArray: [[String: Any]] = [
                    [
                        "id": 500001,
                        "name": "  Latest Comic 1  ",
                        "author": ["Author A", "Author B"],
                        "description": NSNull(),
                        "image": "",
                        "category": ["id": 1, "title": "同人"],
                        "category_sub": ["id": "1", "title": "漢化"],
                        "tags": ["全彩", "中文"]
                    ],
                    [
                        "id": "500002",
                        "name": "Latest Comic 2",
                        "author": "SingleAuthor",
                        "tags": "純愛 短篇"
                    ]
                ]
                return MockHTTPResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: bareArray, timestamp: ts)
                )
            } else {
                XCTAssertEqual(request.queryItems["page"], "1")
                let wrapped: [String: Any] = [
                    "list": [
                        [
                            "id": "500003",
                            "name": "Latest Wrapped",
                            "author": "Author C"
                        ]
                    ]
                ]
                return MockHTTPResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: wrapped, timestamp: ts)
                )
            }
        }

        let page0 = try await env.client.fetchLatest()
        XCTAssertEqual(page0.count, 2)
        XCTAssertEqual(page0[0].id, "500001")
        XCTAssertEqual(page0[0].name, "Latest Comic 1")
        XCTAssertEqual(page0[0].author, "Author A, Author B")
        XCTAssertEqual(page0[0].category?.id, "1")
        XCTAssertEqual(page0[0].categorySub?.title, "漢化")
        XCTAssertEqual(page0[0].tags, ["全彩", "中文"])
        XCTAssertEqual(page0[1].id, "500002")
        XCTAssertEqual(page0[1].author, "SingleAuthor")
        XCTAssertEqual(page0[1].tags, ["純愛", "短篇"])

        let page1 = try await env.client.fetchLatest(page: 1)
        XCTAssertEqual(page1.count, 1)
        XCTAssertEqual(page1[0].id, "500003")

        let requests = await env.transport.requests()
        assertStandardHeaders(
            requests[0],
            timestamp: ts,
            expectedVersion: JMConstants.appVersion,
            expectedToken: JMCrypto.token(timestamp: ts)
        )
    }

    // MARK: - /search

    func testSearchNormalPageAndQueryParams() async throws {
        let ts = fixedTimestamp
        let env = makeTestEnvironment(fixedTimestamp: ts) { request, _ in
            XCTAssertEqual(request.path, "/search")
            XCTAssertEqual(request.queryItems["main_tag"], "3")
            XCTAssertEqual(request.queryItems["search_query"], "MANA")
            XCTAssertEqual(request.queryItems["page"], "2")
            XCTAssertEqual(request.queryItems["o"], JMSortOrder.views.rawValue)
            XCTAssertEqual(request.queryItems["t"], JMTimeRange.month.rawValue)

            let payload: [String: Any] = [
                "search_query": "MANA",
                "total": "177",
                "content": [
                    [
                        "id": "441923",
                        "author": "MANA",
                        "description": "",
                        "name": "[MANA] Example",
                        "image": "",
                        "tags": ["全彩", "中文"]
                    ]
                ]
            ]
            return MockHTTPResponse(
                statusCode: 200,
                data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts)
            )
        }

        let result = try await env.client.search(
            query: "  MANA  ",
            page: 2,
            orderBy: .views,
            timeRange: .month,
            mainTag: 3
        )

        XCTAssertEqual(result.searchQuery, "MANA")
        XCTAssertEqual(result.total, 177)
        XCTAssertEqual(result.page, 2)
        XCTAssertEqual(result.pageCount, 3)
        XCTAssertNil(result.redirectAid)
        XCTAssertNil(result.redirectedAlbum)
        XCTAssertEqual(result.items.count, 1)
        XCTAssertEqual(result.items[0].id, "441923")
    }

    func testSearchRedirectAidAutomaticallyFetchesAlbum() async throws {
        let ts = fixedTimestamp
        let env = makeTestEnvironment(fixedTimestamp: ts) { request, _ in
            switch request.path {
            case "/search":
                XCTAssertEqual(request.queryItems["search_query"], "310311")
                let payload: [String: Any] = [
                    "search_query": "310311",
                    "total": 1,
                    "redirect_aid": "310311",
                    "content": []
                ]
                return MockHTTPResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts)
                )

            case "/album":
                XCTAssertEqual(request.queryItems["id"], "310311")
                let albumPayload: [String: Any] = [
                    "id": 310311,
                    "name": "Redirected Album",
                    "author": ["AuthorX"],
                    "description": "Album desc",
                    "total_views": "1000",
                    "likes": "99",
                    "series": [],
                    "series_id": "0",
                    "comment_total": "4",
                    "total_photos": "24",
                    "addtime": "1700000000",
                    "tags": ["中文", "全彩"],
                    "works": [],
                    "actors": [],
                    "related_list": [],
                    "liked": false,
                    "is_favorite": true
                ]
                return MockHTTPResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: albumPayload, timestamp: ts)
                )

            default:
                XCTFail("Unexpected path: \(request.path)")
                return MockHTTPResponse(statusCode: 404, data: Data())
            }
        }

        let result = try await env.client.search(query: "310311")
        XCTAssertEqual(result.total, 1)
        XCTAssertEqual(result.redirectAid, "310311")
        XCTAssertEqual(result.redirectedAlbum?.id, "310311")
        XCTAssertEqual(result.redirectedAlbum?.name, "Redirected Album")
        XCTAssertEqual(result.items.count, 1)
        XCTAssertEqual(result.items[0].id, "310311")
        XCTAssertEqual(result.items[0].name, "Redirected Album")
        XCTAssertEqual(result.items[0].author, "AuthorX")
        XCTAssertEqual(result.items[0].tags, ["中文", "全彩"])
    }

    // MARK: - /album

    func testFetchAlbumNormalizesJMPrefixAndURLAndSortsDeduplicatesChapters() async throws {
        let ts = fixedTimestamp
        let env = makeTestEnvironment(fixedTimestamp: ts) { request, _ in
            XCTAssertEqual(request.path, "/album")
            XCTAssertEqual(request.queryItems["id"], "12345")
            let payload: [String: Any] = [
                "id": 12345,
                "name": "Multi Chapter Work",
                "author": ["AuthorOne"],
                "description": "Synopsis",
                "total_views": 41314,
                "likes": "918",
                "series": [
                    ["id": "12348", "name": "第3話", "sort": "3"],
                    ["id": "12346", "name": "第1話", "sort": 1],
                    ["id": "12347", "name": "第2話", "sort": "2"],
                    ["id": "12347", "name": "Duplicate ID Chapter 2", "sort": "2"]
                ],
                "series_id": "0",
                "comment_total": "5",
                "total_photos": "120",
                "addtime": 1700000000,
                "tags": ["全彩", "中文"],
                "works": ["OrigWork"],
                "actors": ["Heroine"],
                "related_list": [],
                "liked": 1,
                "is_favorite": false
            ]
            return MockHTTPResponse(
                statusCode: 200,
                data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts)
            )
        }

        let fromPrefix = try await env.client.fetchAlbum(id: "JM12345")
        XCTAssertEqual(fromPrefix.id, "12345")
        XCTAssertEqual(fromPrefix.primaryAuthor, "AuthorOne")
        XCTAssertEqual(fromPrefix.pageCount, 120)
        XCTAssertEqual(fromPrefix.commentTotal, 5)
        XCTAssertTrue(fromPrefix.isLiked)
        XCTAssertFalse(fromPrefix.isFavorite)
        XCTAssertEqual(fromPrefix.chapters.map(\.sort), [1, 2, 3])
        XCTAssertEqual(fromPrefix.chapters.map(\.id), ["12346", "12347", "12348"])

        let fromURL = try await env.client.fetchAlbum(id: "https://18comic.vip/album/12345/multi-chapter")
        XCTAssertEqual(fromURL.id, "12345")

        let count = await env.transport.requestCount()
        XCTAssertEqual(count, 2)
    }

    func testFetchAlbumEmptySeriesSynthesizesSingleChapter() async throws {
        let ts = fixedTimestamp
        let env = makeTestEnvironment(fixedTimestamp: ts) { _, _ in
            let payload: [String: Any] = [
                "id": "22222",
                "name": "Oneshot Title",
                "author": [],
                "description": NSNull(),
                "total_views": "100",
                "likes": "10",
                "series": [],
                "series_id": "0",
                "comment_total": "0",
                "total_photos": "32",
                "tags": [],
                "works": [],
                "actors": [],
                "related_list": [],
                "liked": false,
                "is_favorite": false
            ]
            return MockHTTPResponse(
                statusCode: 200,
                data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts)
            )
        }

        let album = try await env.client.fetchAlbum(id: "22222")
        XCTAssertEqual(album.primaryAuthor, JMConstants.defaultAuthor)
        XCTAssertEqual(album.chapters.count, 1)
        XCTAssertEqual(album.chapters[0], JMChapterSummary(id: "22222", sort: 1, name: "Oneshot Title"))
    }

    func testFetchAlbumSeriesIdRedirectFollowsWhenAllowedAndStopsWhenDisabled() async throws {
        let ts = fixedTimestamp
        let env = makeTestEnvironment(fixedTimestamp: ts) { request, _ in
            let requestedId = request.queryItems["id"]
            if requestedId == "413446" {
                let chapterAsAlbumPayload: [String: Any] = [
                    "id": 413446,
                    "name": "Chapter 2",
                    "author": ["Author"],
                    "series": [],
                    "series_id": "400222",
                    "total_photos": "20",
                    "comment_total": "0",
                    "tags": [],
                    "works": [],
                    "actors": [],
                    "related_list": [],
                    "liked": false,
                    "is_favorite": false
                ]
                return MockHTTPResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: chapterAsAlbumPayload, timestamp: ts)
                )
            } else if requestedId == "400222" {
                // Even if series_id points elsewhere on the redirected album, allowRedirect=false must prevent looping.
                let parentAlbumPayload: [String: Any] = [
                    "id": 400222,
                    "name": "Main Series Album",
                    "author": ["Author"],
                    "series": [
                        ["id": "400222", "name": "第1話", "sort": "1"],
                        ["id": "413446", "name": "第2話", "sort": "2"]
                    ],
                    "series_id": "999999",
                    "total_photos": "60",
                    "comment_total": "12",
                    "tags": ["連載"],
                    "works": [],
                    "actors": [],
                    "related_list": [],
                    "liked": false,
                    "is_favorite": false
                ]
                return MockHTTPResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: parentAlbumPayload, timestamp: ts)
                )
            } else {
                XCTFail("Unexpected album id: \(requestedId ?? "nil")")
                return MockHTTPResponse(statusCode: 404, data: Data())
            }
        }

        let redirected = try await env.client.fetchAlbum(id: "413446", allowRedirect: true)
        XCTAssertEqual(redirected.id, "400222")
        XCTAssertEqual(redirected.name, "Main Series Album")
        XCTAssertEqual(redirected.chapters.count, 2)

        let noRedirect = try await env.client.fetchAlbum(id: "413446", allowRedirect: false)
        XCTAssertEqual(noRedirect.id, "413446")
        XCTAssertEqual(noRedirect.seriesId, "400222")

        let requests = await env.transport.requests()
        XCTAssertEqual(requests.map { $0.queryItems["id"] }, ["413446", "400222", "413446"])
    }

    // MARK: - /chapter

    func testFetchChapterDecodesImagesAndStringOrArrayTags() async throws {
        let ts = fixedTimestamp
        let env = makeTestEnvironment(fixedTimestamp: ts) { request, index in
            XCTAssertEqual(request.path, "/chapter")
            if index == 0 {
                XCTAssertEqual(request.queryItems["id"], "413446")
                let payload: [String: Any] = [
                    "id": 413446,
                    "series": [
                        ["id": "400222", "name": "第1話", "sort": "1"],
                        ["id": "413446", "name": "第2話", "sort": "2"]
                    ],
                    "tags": "慾望 調教 NTL 地鐵 戲劇",
                    "name": "第2話",
                    "images": ["00001.webp", "00002.webp", "00003.webp"],
                    "series_id": "400222",
                    "is_favorite": false,
                    "liked": true
                ]
                return MockHTTPResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts)
                )
            } else {
                XCTAssertEqual(request.queryItems["id"], "413447")
                let payload: [String: Any] = [
                    "id": "413447",
                    "series": [],
                    "tags": ["全彩", "純愛"],
                    "name": "第3話",
                    "images": ["00001.jpg"],
                    "album_id": 400222,
                    "sort": 3,
                    "is_favorite": 1,
                    "liked": 0
                ]
                return MockHTTPResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts)
                )
            }
        }

        let ch1 = try await env.client.fetchChapter(id: "https://18comic.vip/photo/413446")
        XCTAssertEqual(ch1.id, "413446")
        XCTAssertEqual(ch1.seriesId, "400222")
        XCTAssertEqual(ch1.sort, 2)
        XCTAssertEqual(ch1.images, ["00001.webp", "00002.webp", "00003.webp"])
        XCTAssertEqual(ch1.tags, ["慾望", "調教", "NTL", "地鐵", "戲劇"])
        XCTAssertEqual(ch1.series.count, 2)
        XCTAssertFalse(ch1.isFavorite)
        XCTAssertTrue(ch1.isLiked)

        let ch2 = try await env.client.fetchChapter(id: "JM413447")
        XCTAssertEqual(ch2.id, "413447")
        XCTAssertEqual(ch2.seriesId, "400222")
        XCTAssertEqual(ch2.sort, 3)
        XCTAssertEqual(ch2.images, ["00001.jpg"])
        XCTAssertEqual(ch2.tags, ["全彩", "純愛"])
        XCTAssertTrue(ch2.isFavorite)
        XCTAssertFalse(ch2.isLiked)
    }

    // MARK: - /chapter_view_template (Scramble ID)

    func testFetchScrambleIdUsesTemplateSecretCachesResultAndFallsBackWhenAbsent() async throws {
        let ts = fixedTimestamp
        let env = makeTestEnvironment(fixedTimestamp: ts) { request, index in
            XCTAssertEqual(request.path, "/chapter_view_template")
            XCTAssertEqual(request.header("token"), JMCrypto.templateToken(timestamp: ts))
            XCTAssertNotEqual(request.header("token"), JMCrypto.token(timestamp: ts))
            XCTAssertEqual(request.header("tokenparam"), "\(ts),\(JMConstants.appVersion)")
            XCTAssertEqual(request.queryItems["mode"], "vertical")
            XCTAssertEqual(request.queryItems["page"], "0")
            XCTAssertEqual(request.queryItems["app_img_shunt"], "1")
            XCTAssertEqual(request.queryItems["express"], "off")
            XCTAssertEqual(request.queryItems["v"], "\(ts)")

            if index == 0 {
                XCTAssertEqual(request.queryItems["id"], "555666")
                let html = """
                <html><head><script>
                var scramble_id = 350000;
                var aid = 555666;
                </script></head><body>ok</body></html>
                """
                return MockHTTPResponse(statusCode: 200, data: Data(html.utf8))
            } else {
                XCTAssertEqual(request.queryItems["id"], "777888")
                let htmlWithoutScramble = "<html><body><script>var aid = 777888;</script></body></html>"
                return MockHTTPResponse(statusCode: 200, data: Data(htmlWithoutScramble.utf8))
            }
        }

        let first = try await env.client.fetchScrambleId(photoId: "JM555666")
        XCTAssertEqual(first, 350000)

        // Subsequent request for same numeric ID must hit memory cache with 0 network calls.
        let cached = try await env.client.fetchScrambleId(photoId: "555666")
        XCTAssertEqual(cached, 350000)
        let countAfterCache = await env.transport.requestCount()
        XCTAssertEqual(countAfterCache, 1)

        // Missing var scramble_id falls back to default 220980 and caches it.
        let fallback = try await env.client.fetchScrambleId(photoId: "777888")
        XCTAssertEqual(fallback, JMConstants.defaultScrambleId)
        XCTAssertEqual(fallback, 220980)

        let fallbackCached = try await env.client.fetchScrambleId(photoId: "777888")
        XCTAssertEqual(fallbackCached, JMConstants.defaultScrambleId)
        XCTAssertEqual(fallbackCached, 220980)
        let finalCount = await env.transport.requestCount()
        XCTAssertEqual(finalCount, 2)
    }

    func testFetchScrambleIdFailsOverOn403AndFetchLatestToleratesContentWrapper() async throws {
        let ts = fixedTimestamp
        let env = makeTestEnvironment(fixedTimestamp: ts) { request, index in
            switch request.path {
            case "/chapter_view_template":
                XCTAssertEqual(request.header("token"), JMCrypto.templateToken(timestamp: ts))
                if index == 0 {
                    return MockHTTPResponse(statusCode: 403, data: Data("Blocked".utf8))
                }
                return MockHTTPResponse(
                    statusCode: 200,
                    data: Data("var scramble_id = 421926;".utf8)
                )
            case "/latest":
                let wrapped: [String: Any] = [
                    "content": [
                        ["id": 600001, "name": "Content Wrapped Album"]
                    ]
                ]
                return MockHTTPResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: wrapped, timestamp: ts)
                )
            default:
                XCTFail("Unexpected path \(request.path)")
                return MockHTTPResponse(statusCode: 404, data: Data())
            }
        }

        let scramble = try await env.client.fetchScrambleId(photoId: "600001")
        XCTAssertEqual(scramble, 421926)

        let latest = try await env.client.fetchLatest(page: 0)
        XCTAssertEqual(latest.count, 1)
        XCTAssertEqual(latest[0].id, "600001")

        let requests = await env.transport.requests()
        XCTAssertEqual(requests.count, 3)
        XCTAssertNotEqual(requests[0].host, requests[1].host)
        XCTAssertEqual(requests[2].host, requests[1].host)
    }

    // MARK: - Failover, Same-TS Invariant & Error Handling

    func testDomainFailover403Then520Then200UpdatesCurrentApiDomain() async throws {
        let tsCounter = AtomicIntBox(fixedTimestamp)
        let env = makeTestEnvironment(timestampProvider: { tsCounter.next() }) { request, index in
            let requestToken = request.header("token")
            let tokenParam = request.header("tokenparam") ?? ""
            let tsPart = tokenParam.split(separator: ",").first.flatMap { Int($0) }
            let attemptTs = try XCTUnwrap(tsPart)
            XCTAssertEqual(requestToken, JMCrypto.token(timestamp: attemptTs))

            switch index {
            case 0:
                return MockHTTPResponse(statusCode: 403, data: Data("Forbidden".utf8))
            case 1:
                return MockHTTPResponse(statusCode: 520, data: Data("Origin Unknown Error".utf8))
            case 2:
                let payload: [String: Any] = [
                    "id": 98765,
                    "name": "Recovered Album",
                    "author": ["GoodAuthor"],
                    "series": [],
                    "series_id": "0",
                    "total_photos": "10",
                    "comment_total": "0",
                    "tags": [],
                    "works": [],
                    "actors": [],
                    "related_list": [],
                    "liked": false,
                    "is_favorite": false
                ]
                return MockHTTPResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: attemptTs)
                )
            default:
                XCTFail("Unexpected attempt index \(index)")
                return MockHTTPResponse(statusCode: 500, data: Data())
            }
        }

        let initialDomain = await env.domainManager.currentApiDomain()
        let expectedDomains = await env.domainManager.candidateApiDomains()
        XCTAssertGreaterThanOrEqual(expectedDomains.count, 3)

        let album = try await env.client.fetchAlbum(id: "98765")
        XCTAssertEqual(album.id, "98765")
        XCTAssertEqual(album.name, "Recovered Album")

        let requests = await env.transport.requests()
        XCTAssertEqual(requests.count, 3)
        XCTAssertEqual(requests[0].host, initialDomain)
        XCTAssertNotEqual(requests[1].host, requests[0].host)
        XCTAssertNotEqual(requests[2].host, requests[1].host)

        let updatedCurrent = await env.domainManager.currentApiDomain()
        XCTAssertEqual(updatedCurrent, requests[2].host)
    }

    func testBOMAndWarningLogsAroundEnvelopeDecodeCleanlyWhileHTMLTriggersFailover() async throws {
        let ts = fixedTimestamp
        let env = makeTestEnvironment(fixedTimestamp: ts) { _, index in
            if index == 0 {
                let html = "<!DOCTYPE html><html><script>var cfg = {broken: true};</script><body>Just a moment...</body></html>"
                return MockHTTPResponse(statusCode: 200, data: Data(html.utf8))
            }
            let payload: [String: Any] = ["jm3_version": "2.1.13", "img_host": "cdn.ok.test"]
            let dirtyEnvelope = try Self.makeEncryptedEnvelope(
                jsonObject: payload,
                timestamp: ts,
                prefix: "\u{FEFF}  <br />Warning: notice {ignored} \n",
                suffix: "\n  "
            )
            return MockHTTPResponse(statusCode: 200, data: dirtyEnvelope)
        }

        let setting = try await env.client.fetchSetting()
        XCTAssertEqual(setting.jm3Version, "2.1.13")
        let count = await env.transport.requestCount()
        XCTAssertEqual(count, 2)

        // The HTML-returning domain must have been demoted behind the healthy domain.
        let poolAfterHTML = await env.domainManager.apiDomains()
        XCTAssertEqual(poolAfterHTML.last, JMConstants.builtinApiDomains[0])
        let activeAfterHTML = await env.domainManager.currentApiDomain()
        XCTAssertEqual(activeAfterHTML, JMConstants.builtinApiDomains[1])
    }

    func testNginxHTTP404FailsOverDemotesHostAndPersistsHealthyDomain() async throws {
        let ts = fixedTimestamp
        let suiteName = "test.JMApiClientTests.404.\(UUID().uuidString)"
        addTeardownBlock {
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }

        let nginx404HTML = """
        <html>
        <head><title>404 Not Found</title></head>
        <body>
        <center><h1>404 Not Found</h1></center>
        <hr><center>nginx</center>
        </body>
        </html>
        """

        let transport = MockHTTPTransport { request, index in
            if index == 0 {
                return MockHTTPResponse(statusCode: 404, data: Data(nginx404HTML.utf8))
            }
            let payload: [String: Any] = [
                "id": 1488175,
                "name": "Recovered After 404",
                "author": ["R-man"],
                "series": [],
                "series_id": "0",
                "total_photos": "24",
                "comment_total": "0",
                "tags": [],
                "works": [],
                "actors": [],
                "related_list": [],
                "liked": false,
                "is_favorite": false
            ]
            return MockHTTPResponse(
                statusCode: 200,
                data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts)
            )
        }
        let domainManager = JMDomainManager(transport: transport, userDefaultsSuiteName: suiteName)
        let client = JMApiClient(
            domainManager: domainManager,
            transport: transport,
            appVersion: JMConstants.appVersion,
            timestampProvider: { ts }
        )

        let initialDomain = await domainManager.currentApiDomain()
        let album = try await client.fetchAlbum(id: "1488175")
        XCTAssertEqual(album.id, "1488175")
        XCTAssertEqual(album.name, "Recovered After 404")

        let requests = await transport.requests()
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[0].host, initialDomain)
        XCTAssertNotEqual(requests[1].host, initialDomain)

        let activeDomain = await domainManager.currentApiDomain()
        XCTAssertEqual(activeDomain, requests[1].host)
        let pool = await domainManager.apiDomains()
        XCTAssertEqual(pool.last, initialDomain)

        // Fresh manager instance must stay on the healthy failover domain instead of reverting to the 404 host.
        let reloaded = JMDomainManager(transport: transport, userDefaultsSuiteName: suiteName)
        let persistedActive = await reloaded.currentApiDomain()
        XCTAssertEqual(persistedActive, requests[1].host)
    }

    func testHTML401FailsOverWithoutClearingAuthSession() async throws {
        let ts = fixedTimestamp
        let env = makeTestEnvironment(fixedTimestamp: ts) { _, index in
            if index == 0 {
                return MockHTTPResponse(
                    statusCode: 401,
                    data: Data("<html><head><title>401 Authorization Required</title></head><body>nginx</body></html>".utf8)
                )
            }
            let payload: [String: Any] = [
                "status": "ok",
                "msg": "已收藏",
                "type": "add"
            ]
            return MockHTTPResponse(
                statusCode: 200,
                data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts)
            )
        }

        await env.client.updateAuthSession(jwtToken: "jwt_keep", avs: "avs_keep")
        let result = try await env.client.toggleCloudFavorite(albumId: "1488175")
        XCTAssertEqual(result.action, .added)
        let stillAuth = await env.client.isAuthenticated()
        XCTAssertTrue(stillAuth)
        let count = await env.transport.requestCount()
        XCTAssertEqual(count, 2)
    }

    func testInFlightRequestOnPreviousDomainDoesNotRevertExplicitDomainSelection() async throws {
        let ts = fixedTimestamp
        let suiteName = "test.JMApiClientTests.epoch.\(UUID().uuidString)"
        addTeardownBlock {
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }

        let targetSelectedDomain = JMConstants.builtinApiDomains[2]
        let transport = MockHTTPTransport { _, _ in
            try await Task.sleep(for: .milliseconds(80))
            let payload: [String: Any] = ["jm3_version": "2.1.13", "img_host": "cdn.ok.test"]
            return MockHTTPResponse(
                statusCode: 200,
                data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts)
            )
        }
        let domainManager = JMDomainManager(transport: transport, userDefaultsSuiteName: suiteName)
        let client = JMApiClient(
            domainManager: domainManager,
            transport: transport,
            appVersion: JMConstants.appVersion,
            timestampProvider: { ts }
        )

        let initialDomain = await domainManager.currentApiDomain()
        XCTAssertNotEqual(initialDomain, targetSelectedDomain)

        let inFlight = Task {
            try await client.fetchSetting()
        }
        try await Task.sleep(for: .milliseconds(15))
        await domainManager.selectApiDomain(targetSelectedDomain)

        _ = try await inFlight.value

        let finalActive = await domainManager.currentApiDomain()
        XCTAssertEqual(finalActive, targetSelectedDomain)
    }

    func testAllDomainsReturning404TriggersRemoteDomainRefreshRecovery() async throws {
        let ts = fixedTimestamp
        let suiteName = "test.JMApiClientTests.recovery.\(UUID().uuidString)"
        addTeardownBlock {
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }

        let serverPayloadData = try JSONEncoder().encode(["Server": ["api-recovered.example.com"]])
        let key = Data(JMCrypto.md5Hex(JMConstants.domainServerSecret).utf8)
        let encryptedServers = try JMCrypto.encryptAES256ECB(data: serverPayloadData, key: key)
        let remotePayload = Data(encryptedServers.base64EncodedString().utf8)

        let transport = MockHTTPTransport { request, _ in
            if request.url.absoluteString == JMConstants.domainServerURLs[0] {
                return MockHTTPResponse(statusCode: 200, data: remotePayload)
            }
            if request.host == "api-recovered.example.com" {
                let payload: [String: Any] = [
                    "id": "1488175",
                    "name": "Chapter 1",
                    "images": ["00001.webp"],
                    "series": [],
                    "series_id": "0"
                ]
                return MockHTTPResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts)
                )
            }
            return MockHTTPResponse(
                statusCode: 404,
                data: Data("<html><head><title>404 Not Found</title></head><body>nginx</body></html>".utf8)
            )
        }

        let domainManager = JMDomainManager(transport: transport, userDefaultsSuiteName: suiteName)
        let client = JMApiClient(
            domainManager: domainManager,
            transport: transport,
            appVersion: JMConstants.appVersion,
            timestampProvider: { ts }
        )

        let chapter = try await client.fetchChapter(id: "1488175")
        XCTAssertEqual(chapter.id, "1488175")
        XCTAssertEqual(chapter.images, ["00001.webp"])

        let activeAfterRecovery = await domainManager.currentApiDomain()
        XCTAssertEqual(activeAfterRecovery, "api-recovered.example.com")
    }

    func testNonFailoverHTTP400JSONAndAPICodeErrorDoNotRotateDomain() async throws {
        let ts = fixedTimestamp

        // 1. JSON HTTP 400 must throw immediately without rotating domain.
        let env400 = makeTestEnvironment(fixedTimestamp: ts) { _, _ in
            MockHTTPResponse(statusCode: 400, data: Data(#"{"error":"Bad Request"}"#.utf8))
        }
        let initialDomain400 = await env400.domainManager.currentApiDomain()
        do {
            _ = try await env400.client.fetchChapter(id: "123")
            XCTFail("Expected httpStatus 400 error")
        } catch let error as JMApiError {
            guard case let .httpStatus(code, domain, _) = error else {
                return XCTFail("Expected .httpStatus, got \(error)")
            }
            XCTAssertEqual(code, 400)
            XCTAssertEqual(domain, initialDomain400)
        }
        let count400 = await env400.transport.requestCount()
        let currentAfter400 = await env400.domainManager.currentApiDomain()
        XCTAssertEqual(count400, 1)
        XCTAssertEqual(currentAfter400, initialDomain400)

        // 2. API envelope code != 200 must throw apiError immediately without rotating domain.
        let envApiErr = makeTestEnvironment(fixedTimestamp: ts) { _, _ in
            let body = #"{"code": 401, "data": [], "errorMsg": "Token rejected"}"#
            return MockHTTPResponse(statusCode: 200, data: Data(body.utf8))
        }
        let initialDomainApi = await envApiErr.domainManager.currentApiDomain()
        do {
            _ = try await envApiErr.client.fetchSetting()
            XCTFail("Expected apiError")
        } catch let error as JMApiError {
            XCTAssertEqual(error, .apiError(code: 401, message: "Token rejected"))
        }
        let countApi = await envApiErr.transport.requestCount()
        let currentAfterApi = await envApiErr.domainManager.currentApiDomain()
        XCTAssertEqual(countApi, 1)
        XCTAssertEqual(currentAfterApi, initialDomainApi)
    }

    func testTransportURLErrorAndAllDomainsFailed() async throws {
        let env = makeTestEnvironment { _, _ in
            throw URLError(.timedOut)
        }
        let candidates = await env.domainManager.candidateApiDomains()

        do {
            _ = try await env.client.fetchLatest()
            XCTFail("Expected allDomainsFailed")
        } catch let error as JMApiError {
            guard case .allDomainsFailed = error else {
                return XCTFail("Expected .allDomainsFailed, got \(error)")
            }
        }

        let requests = await env.transport.requests()
        let latestAttempts = requests.filter { $0.path == "/latest" }
        let recoveryAttempts = requests.filter { JMConstants.domainServerURLs.contains($0.url.absoluteString) }
        XCTAssertEqual(latestAttempts.count, candidates.count)
        XCTAssertEqual(recoveryAttempts.count, JMConstants.domainServerURLs.count)
    }

    func testInvalidIdentifierThrowsBeforeNetworkRequest() async throws {
        let env = makeTestEnvironment { _, _ in
            XCTFail("Network should not be called for invalid identifier")
            return MockHTTPResponse(statusCode: 200, data: Data())
        }

        do {
            _ = try await env.client.fetchAlbum(id: "not-a-valid-id")
            XCTFail("Expected invalidIdentifier")
        } catch let error as JMApiError {
            XCTAssertEqual(error, .invalidIdentifier("not-a-valid-id"))
        }

        let count = await env.transport.requestCount()
        XCTAssertEqual(count, 0)
    }

    func testFetchChapterFailsOverWhenDegradedDomainReturnsEmptyImages() async throws {
        let ts = fixedTimestamp
        let suiteName = "test.JMApiClientTests.\(UUID().uuidString)"
        addTeardownBlock {
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }

        let emptyChapterJSON: [String: Any] = [
            "id": 1455591,
            "name": "男以稀為貴",
            "series_id": "1455591",
            "series": [],
            "images": [],
        ]
        let healthyChapterJSON: [String: Any] = [
            "id": 1455591,
            "name": "男以稀為貴",
            "series_id": "1455591",
            "series": [],
            "images": ["00001.webp", "00002.webp"],
        ]
        let emptyEnvelope = try Self.makeEncryptedEnvelope(jsonObject: emptyChapterJSON, timestamp: ts)
        let healthyEnvelope = try Self.makeEncryptedEnvelope(jsonObject: healthyChapterJSON, timestamp: ts)

        let d0 = JMConstants.builtinApiDomains[0]
        let d1 = JMConstants.builtinApiDomains[1]
        let transport = MockHTTPTransport { request, _ in
            let host = request.url.host ?? ""
            if host == d0 {
                return MockHTTPResponse(statusCode: 200, data: emptyEnvelope)
            }
            if host == d1 {
                return MockHTTPResponse(statusCode: 200, data: healthyEnvelope)
            }
            return MockHTTPResponse(statusCode: 503, data: Data())
        }
        let domainManager = JMDomainManager(transport: transport, userDefaultsSuiteName: suiteName)
        let client = JMApiClient(
            domainManager: domainManager,
            transport: transport,
            appVersion: JMConstants.appVersion,
            timestampProvider: { ts }
        )

        let chapter = try await client.fetchChapter(id: "1455591")
        XCTAssertEqual(chapter.id, "1455591")
        XCTAssertEqual(chapter.images, ["00001.webp", "00002.webp"])

        let activeDomain = await domainManager.currentApiDomain()
        XCTAssertEqual(activeDomain, d1)

        let pool = await domainManager.apiDomains()
        XCTAssertEqual(pool.first, d1)
        XCTAssertEqual(pool.last, d0)

        // Promotion & demotion must persist across fresh JMDomainManager instances.
        let reloaded = JMDomainManager(transport: transport, userDefaultsSuiteName: suiteName)
        let persistedActive = await reloaded.currentApiDomain()
        XCTAssertEqual(persistedActive, d1)
    }

    func testFetchChapterReturnsEmptyChapterGracefullyWhenAllDomainsReturnEmptyImages() async throws {
        let ts = fixedTimestamp
        let emptyChapterJSON: [String: Any] = [
            "id": 422866,
            "name": "Empty Chapter",
            "series_id": "0",
            "series": [],
            "images": [],
        ]
        let emptyEnvelope = try Self.makeEncryptedEnvelope(jsonObject: emptyChapterJSON, timestamp: ts)

        let env = makeTestEnvironment(fixedTimestamp: ts) { request, _ in
            if request.url.path == "/chapter" {
                return MockHTTPResponse(statusCode: 200, data: emptyEnvelope)
            }
            return MockHTTPResponse(statusCode: 404, data: Data())
        }

        let initialActive = await env.domainManager.currentApiDomain()
        let chapter = try await env.client.fetchChapter(id: "422866")
        XCTAssertEqual(chapter.id, "422866")
        XCTAssertTrue(chapter.images.isEmpty)

        // Do not demote the active domain if every candidate returned empty images.
        let activeAfter = await env.domainManager.currentApiDomain()
        XCTAssertEqual(activeAfter, initialActive)
    }

    // MARK: - Discovery Endpoints (/categories, /categories/filter, /random_recommend)

    func testFetchCategoriesDecodesCategoriesAndThemeBlocks() async throws {
        let ts = fixedTimestamp
        let env = makeTestEnvironment(fixedTimestamp: ts) { request, _ in
            XCTAssertEqual(request.path, "/categories")
            XCTAssertEqual(request.method, "GET")
            let payload: [String: Any] = [
                "categories": [
                    ["id": "0", "name": "最新A漫", "slug": ""],
                    ["id": 1, "name": "同人", "slug": "doujin", "total_albums": "12345"],
                    ["id": "2", "name": "單本", "slug": "single", "total_albums": 6789]
                ],
                "blocks": [
                    [
                        "title": "主題A漫",
                        "content": ["無修正", "劇情向", "全彩"]
                    ],
                    [
                        "id": "blk-2",
                        "title": "角色類型",
                        "tags": ["蘿莉", "御姐", "御姐"]
                    ]
                ]
            ]
            return MockHTTPResponse(
                statusCode: 200,
                data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts)
            )
        }

        let response = try await env.client.fetchCategories()
        XCTAssertEqual(response.categories.count, 3)
        XCTAssertEqual(response.categories[0], JMCategoryItem(id: "0", name: "最新A漫", slug: "0", totalAlbums: 0))
        XCTAssertEqual(response.categories[1], JMCategoryItem(id: "1", name: "同人", slug: "doujin", totalAlbums: 12345))
        XCTAssertEqual(response.categories[2], JMCategoryItem(id: "2", name: "單本", slug: "single", totalAlbums: 6789))

        XCTAssertEqual(response.blocks.count, 2)
        XCTAssertEqual(response.blocks[0].title, "主題A漫")
        XCTAssertEqual(response.blocks[0].tags, ["無修正", "劇情向", "全彩"])
        XCTAssertEqual(response.blocks[1].id, "blk-2")
        XCTAssertEqual(response.blocks[1].tags, ["蘿莉", "御姐"])

        let requests = await env.transport.requests()
        XCTAssertEqual(requests.count, 1)
        assertStandardHeaders(
            requests[0],
            timestamp: ts,
            expectedVersion: JMConstants.appVersion,
            expectedToken: JMCrypto.token(timestamp: ts)
        )
    }

    func testFetchCategoryFilterSendsSlugSortPageAndDecodesItems() async throws {
        let ts = fixedTimestamp
        let env = makeTestEnvironment(fixedTimestamp: ts) { request, _ in
            XCTAssertEqual(request.path, "/categories/filter")
            XCTAssertEqual(request.queryItems["c"], "doujin")
            XCTAssertEqual(request.queryItems["o"], JMSortOrder.weeklyRanking.rawValue)
            XCTAssertEqual(request.queryItems["page"], "3")

            let payload: [String: Any] = [
                "total": "240",
                "tags": ["漢化", "全彩"],
                "content": [
                    [
                        "id": "510001",
                        "name": "Weekly Top 1",
                        "author": "Creator A",
                        "tags": ["全彩"]
                    ],
                    [
                        "id": 510002,
                        "name": "Weekly Top 2",
                        "author": ["Creator B"]
                    ]
                ]
            ]
            return MockHTTPResponse(
                statusCode: 200,
                data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts)
            )
        }

        let page = try await env.client.fetchCategoryFilter(
            categorySlug: "doujin",
            orderBy: .weeklyRanking,
            page: 3
        )
        XCTAssertEqual(page.total, 240)
        XCTAssertEqual(page.page, 3)
        XCTAssertEqual(page.tags, ["漢化", "全彩"])
        XCTAssertEqual(page.items.map(\.id), ["510001", "510002"])
        XCTAssertEqual(page.items[0].author, "Creator A")
        XCTAssertEqual(page.items[1].author, "Creator B")
    }

    func testFetchRandomRecommendDecodesBareArrayAndWrappedContainers() async throws {
        let ts = fixedTimestamp
        let env = makeTestEnvironment(fixedTimestamp: ts) { request, index in
            XCTAssertEqual(request.path, "/random_recommend")
            if index == 0 {
                let bareArray: [[String: Any]] = [
                    ["id": "610001", "name": "Random Pick 1", "author": "Artist 1"],
                    ["id": 610002, "name": "Random Pick 2", "author": "Artist 2"]
                ]
                return MockHTTPResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: bareArray, timestamp: ts)
                )
            } else {
                let wrapped: [String: Any] = [
                    "content": [
                        ["id": "610003", "name": "Wrapped Random Pick", "author": "Artist 3"]
                    ]
                ]
                return MockHTTPResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: wrapped, timestamp: ts)
                )
            }
        }

        let firstBatch = try await env.client.fetchRandomRecommend()
        XCTAssertEqual(firstBatch.map(\.id), ["610001", "610002"])

        let secondBatch = try await env.client.fetchRandomRecommend()
        XCTAssertEqual(secondBatch.map(\.id), ["610003"])
    }

    // MARK: - Community Endpoints (/forum, /comment, /comment_delete, /like)

    func testFetchCommentsGroupsFlatParentCIDRepliesAndSanitizesHTML() async throws {
        let ts = fixedTimestamp
        let env = makeTestEnvironment(fixedTimestamp: ts) { request, _ in
            XCTAssertEqual(request.path, "/forum")
            XCTAssertEqual(request.method, "GET")
            XCTAssertEqual(request.queryItems["mode"], "all")
            XCTAssertEqual(request.queryItems["aid"], "422866")
            XCTAssertEqual(request.queryItems["page"], "1")
            XCTAssertEqual(request.header("Authorization"), "Bearer jwt_comm")
            XCTAssertTrue(request.header("Cookie")?.contains("AVS=avs_comm") == true)

            let payload: [String: Any] = [
                "total": "6",
                "list": [
                    [
                        "CID": "100",
                        "AID": "422866",
                        "UID": "10",
                        "username": "alice",
                        "nickname": "愛麗絲",
                        "photo": "a.jpg",
                        "content": "神作！<br />推薦 JM123456 &amp; 456789",
                        "addtime": "2026-11-30 10:00",
                        "likes": "15",
                        "parent_CID": "0"
                    ],
                    [
                        "CID": "101",
                        "AID": "422866",
                        "UID": "11",
                        "username": "bob",
                        "nickname": "鮑勃",
                        "photo": "b.jpg",
                        "content": "同意樓上",
                        "addtime": "2026-11-30 10:05",
                        "likes": 3,
                        "parent_CID": "100"
                    ],
                    [
                        "CID": "102",
                        "AID": "422866",
                        "UID": "12",
                        "username": "carol",
                        "nickname": "",
                        "photo": "",
                        "content": "我也推一個",
                        "addtime": "2026-11-30 10:10",
                        "likes": "1",
                        "parent_CID": "101"
                    ],
                    [
                        "CID": "200",
                        "AID": "422866",
                        "UID": "20",
                        "username": "dave",
                        "nickname": "戴夫",
                        "photo": "",
                        "content": "<p>第二條主評論</p>",
                        "addtime": "2026-11-30 11:00",
                        "likes": 0,
                        "parent_CID": ""
                    ]
                ]
            ]
            return MockHTTPResponse(
                statusCode: 200,
                data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts)
            )
        }

        await env.client.updateAuthSession(jwtToken: "jwt_comm", avs: "avs_comm")
        let page = try await env.client.fetchComments(albumId: "JM422866", page: 1)

        XCTAssertEqual(page.total, 6)
        XCTAssertEqual(page.page, 1)
        XCTAssertTrue(page.hasMore)
        XCTAssertEqual(page.items.count, 2)

        let first = page.items[0]
        XCTAssertEqual(first.id, "100")
        XCTAssertEqual(first.albumId, "422866")
        XCTAssertEqual(first.userId, "10")
        XCTAssertEqual(first.nickname, "愛麗絲")
        XCTAssertEqual(first.likes, 15)
        XCTAssertNil(first.parentId)
        XCTAssertEqual(first.content, "神作！\n推薦 JM123456 & 456789")
        XCTAssertEqual(first.replies.map(\.id), ["101", "102"])
        XCTAssertEqual(first.replies[0].parentId, "100")
        XCTAssertEqual(first.replies[1].parentId, "101")

        let second = page.items[1]
        XCTAssertEqual(second.id, "200")
        XCTAssertEqual(second.content, "第二條主評論")
        XCTAssertTrue(second.replies.isEmpty)
    }

    func testPostCommentSuccessReplyAndUpstreamRestrictionErrorPassthrough() async throws {
        let ts = fixedTimestamp
        let env = makeTestEnvironment(fixedTimestamp: ts) { request, index in
            XCTAssertEqual(request.path, "/comment")
            XCTAssertEqual(request.method, "POST")
            XCTAssertEqual(request.header("Authorization"), "Bearer jwt_post")

            switch index {
            case 0:
                // Top-level comment success
                XCTAssertEqual(request.formItems["aid"], "422866")
                XCTAssertEqual(request.formItems["comment"], "好看极了")
                XCTAssertNil(request.formItems["comment_id"])
                let payload: [String: Any] = [
                    "status": "ok",
                    "msg": "評論成功",
                    "cid": "9001"
                ]
                return MockHTTPResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts)
                )

            case 1:
                // Reply comment success with comment_id
                XCTAssertEqual(request.formItems["aid"], "422866")
                XCTAssertEqual(request.formItems["comment"], "谢谢推荐")
                XCTAssertEqual(request.formItems["comment_id"], "9001")
                let payload: [String: Any] = [
                    "status": "ok",
                    "msg": "回覆成功",
                    "cid": 9002
                ]
                return MockHTTPResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts)
                )

            case 2:
                // Upstream restriction error inside encrypted payload (status == "fail")
                let payload: [String: Any] = [
                    "status": "fail",
                    "msg": "評論不可包含英文或數字"
                ]
                return MockHTTPResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts)
                )

            default:
                // Upstream non-200 envelope error (code != 200) without crashing decoding
                let body = #"{"code": 400, "data": [], "errorMsg": "發言過於頻繁，請稍後再試"}"#
                return MockHTTPResponse(statusCode: 200, data: Data(body.utf8))
            }
        }

        await env.client.updateAuthSession(jwtToken: "jwt_post", avs: "avs_post")

        let created = try await env.client.postComment(albumId: "JM422866", comment: "好看极了")
        XCTAssertTrue(created.isSuccess)
        XCTAssertEqual(created.status, "ok")
        XCTAssertEqual(created.commentId, "9001")
        XCTAssertEqual(created.message, "評論成功")

        let reply = try await env.client.postComment(
            albumId: "422866",
            comment: "谢谢推荐",
            replyToCommentId: "9001"
        )
        XCTAssertTrue(reply.isSuccess)
        XCTAssertEqual(reply.commentId, "9002")

        let restricted = try await env.client.postComment(albumId: "422866", comment: "test123")
        XCTAssertFalse(restricted.isSuccess)
        XCTAssertEqual(restricted.status, "fail")
        XCTAssertEqual(restricted.message, "評論不可包含英文或數字")
        XCTAssertNil(restricted.commentId)

        let rateLimited = try await env.client.postComment(albumId: "422866", comment: "太快了")
        XCTAssertFalse(rateLimited.isSuccess)
        XCTAssertEqual(rateLimited.status, "fail")
        XCTAssertEqual(rateLimited.message, "發言過於頻繁，請稍後再試")
    }

    func testDeleteCommentSendsCommentIdAndAidAndHandlesFailure() async throws {
        let ts = fixedTimestamp
        let env = makeTestEnvironment(fixedTimestamp: ts) { request, index in
            XCTAssertEqual(request.path, "/comment_delete")
            XCTAssertEqual(request.method, "POST")
            XCTAssertEqual(request.header("Authorization"), "Bearer jwt_del")
            XCTAssertEqual(request.formItems["aid"], "422866")
            XCTAssertEqual(request.formItems["comment_id"], "9001")

            if index == 0 {
                let payload: [String: Any] = ["status": "ok", "msg": "刪除成功"]
                return MockHTTPResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts)
                )
            } else {
                let payload: [String: Any] = ["status": "fail", "msg": "無權限刪除此評論"]
                return MockHTTPResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts)
                )
            }
        }

        await env.client.updateAuthSession(jwtToken: "jwt_del", avs: "avs_del")

        let deleted = try await env.client.deleteComment(albumId: "JM422866", commentId: "9001")
        XCTAssertTrue(deleted.isSuccess)
        XCTAssertEqual(deleted.message, "刪除成功")
        XCTAssertEqual(deleted.commentId, "9001")

        let denied = try await env.client.deleteComment(albumId: "422866", commentId: "9001")
        XCTAssertFalse(denied.isSuccess)
        XCTAssertEqual(denied.message, "無權限刪除此評論")
    }

    func testLikeAlbumSendsFormIdAndParsesSuccessAndAlreadyLiked() async throws {
        let ts = fixedTimestamp
        let env = makeTestEnvironment(fixedTimestamp: ts) { request, index in
            XCTAssertEqual(request.path, "/like")
            XCTAssertEqual(request.method, "POST")
            XCTAssertEqual(request.header("Authorization"), "Bearer jwt_like")
            XCTAssertEqual(request.formItems["id"], "422866")

            if index == 0 {
                let payload: [String: Any] = ["status": "ok", "msg": "喜歡成功！"]
                return MockHTTPResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts)
                )
            } else {
                let payload: [String: Any] = ["status": "fail", "msg": "您已經喜歡過了！"]
                return MockHTTPResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts)
                )
            }
        }

        await env.client.updateAuthSession(jwtToken: "jwt_like", avs: "avs_like")

        let liked = try await env.client.likeAlbum(albumId: "JM422866")
        XCTAssertTrue(liked.isSuccess)
        XCTAssertEqual(liked.status, "ok")
        XCTAssertEqual(liked.isLiked, true)
        XCTAssertEqual(liked.message, "喜歡成功！")

        let alreadyLiked = try await env.client.likeAlbum(albumId: "422866")
        XCTAssertFalse(alreadyLiked.isSuccess)
        XCTAssertEqual(alreadyLiked.status, "fail")
        XCTAssertEqual(alreadyLiked.isLiked, true)
        XCTAssertEqual(alreadyLiked.message, "您已經喜歡過了！")
    }

    // MARK: - JMCommentCarPlateParser & Query Filter Models

    func testCommentCarPlateParserExtractsDeduplicatedPlatesAndIgnoresDatesAndYears() {
        let text = """
        强推 JM123456 和 jm 422866，还有 jm-9876543！
        另外这部 512345 也不错，别忘了 JM123456 重复的。
        发布于 2024 年 20261130，编号 abc123456、123456px、v1.12345、1234 和 13800138000 都不是车牌。
        """
        let extracted = JMCommentCarPlateParser.extractAlbumIds(from: text)
        XCTAssertEqual(extracted, ["123456", "422866", "9876543", "512345"])

        XCTAssertEqual(JMCommentCarPlateParser.extractAlbumIds(from: "2026年 20261130 1234"), [])
        XCTAssertEqual(JMCommentCarPlateParser.extractAlbumIds(from: "看jm42 和 12345 以及 1234567"), ["42", "12345", "1234567"])
    }

    func testTimeRangeAndSearchScopeDisplayTitlesAndIds() {
        XCTAssertEqual(JMTimeRange.all.displayTitle, "全部")
        XCTAssertEqual(JMTimeRange.today.displayTitle, "今日")
        XCTAssertEqual(JMTimeRange.week.displayTitle, "本周")
        XCTAssertEqual(JMTimeRange.month.displayTitle, "本月")
        XCTAssertEqual(JMTimeRange.week.id, "w")

        XCTAssertEqual(JMSearchScope.allCases.map(\.rawValue), [0, 1, 2, 3, 4])
        XCTAssertEqual(JMSearchScope.allCases.map(\.id), [0, 1, 2, 3, 4])
        XCTAssertEqual(JMSearchScope.allCases.map(\.displayTitle), ["全文", "作品", "作者", "标签", "角色"])
    }

    // MARK: - Audited Defect Regression Tests

    func testTransportErrorTriggersDomainServerRecoveryWhileOfflineSkipsRecovery() async throws {
        let ts = fixedTimestamp
        let serverPayloadData = try JSONEncoder().encode(["Server": ["api-transport-recovered.example.com"]])
        let key = Data(JMCrypto.md5Hex(JMConstants.domainServerSecret).utf8)
        let encryptedServers = try JMCrypto.encryptAES256ECB(data: serverPayloadData, key: key)
        let remotePayload = Data(encryptedServers.base64EncodedString().utf8)

        let env = makeTestEnvironment(fixedTimestamp: ts) { request, _ in
            if request.url.absoluteString == JMConstants.domainServerURLs[0] {
                return MockHTTPResponse(statusCode: 200, data: remotePayload)
            }
            if request.host == "api-transport-recovered.example.com" {
                let items: [[String: Any]] = [["id": "880001", "name": "Recovered Latest"]]
                return MockHTTPResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: items, timestamp: ts)
                )
            }
            throw URLError(.cannotFindHost)
        }

        let latest = try await env.client.fetchLatest()
        XCTAssertEqual(latest.map(\.id), ["880001"])
        let activeDomain = await env.domainManager.currentApiDomain()
        XCTAssertEqual(activeDomain, "api-transport-recovered.example.com")

        // Offline errors (.notConnectedToInternet) must NOT trigger newsvr-2025.txt recovery.
        let offlineEnv = makeTestEnvironment(fixedTimestamp: ts) { _, _ in
            throw URLError(.notConnectedToInternet)
        }
        let offlineCandidates = await offlineEnv.domainManager.candidateApiDomains()
        do {
            _ = try await offlineEnv.client.fetchLatest()
            XCTFail("Expected allDomainsFailed when offline")
        } catch is JMApiError {
            // Expected
        }
        let offlineRequests = await offlineEnv.transport.requests()
        XCTAssertEqual(offlineRequests.count, offlineCandidates.count)
        XCTAssertFalse(offlineRequests.contains { JMConstants.domainServerURLs.contains($0.url.absoluteString) })
    }

    func testStale401AuthGenerationProtectsNewSessionAndGuest401DoesNotWipeLogin() async throws {
        let ts = fixedTimestamp
        let expiredCount = AtomicIntBox(0)
        let enteredCount = AtomicIntBox(0)

        let env = makeTestEnvironment(fixedTimestamp: ts) { request, _ in
            XCTAssertEqual(request.header("Authorization"), "Bearer jwt_old")
            _ = enteredCount.next()
            // Wait until both concurrent requests have entered transport with jwt_old.
            while enteredCount.next(incrementingBy: 0) < 2 {
                try await Task.sleep(for: .milliseconds(5))
            }
            if request.path == "/watch_list" {
                // Wait until /favorite's 401 handler has finished installing jwt_new.
                while expiredCount.next(incrementingBy: 0) == 0 {
                    try await Task.sleep(for: .milliseconds(5))
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            return MockHTTPResponse(
                statusCode: 401,
                data: Data(#"{"code":401,"errorMsg":"請先登入會員"}"#.utf8)
            )
        }

        // Case A: Two concurrent requests with old credentials; R1 triggers re-login setting new creds,
        //         then R2 returns 401 and must NOT wipe new creds or re-fire authExpiredHandler.
        await env.client.updateAuthSession(jwtToken: "jwt_old", avs: "avs_old")
        await env.client.setAuthExpiredHandler {
            await env.client.updateAuthSession(jwtToken: "jwt_new", avs: "avs_new")
            _ = expiredCount.next()
        }

        async let fastCall: Void = {
            _ = try? await env.client.fetchFavorites(page: 1)
        }()
        async let slowCall: Void = {
            _ = try? await env.client.fetchWatchHistory(page: 1)
        }()
        _ = await (fastCall, slowCall)

        let snapAfterConcurrent401 = await env.client.authSnapshot()
        XCTAssertEqual(snapAfterConcurrent401.jwtToken, "jwt_new")
        XCTAssertEqual(snapAfterConcurrent401.avs, "avs_new")
        XCTAssertEqual(expiredCount.next(incrementingBy: 0), 1)

        // Case B: Guest request (empty credentials) in flight while user logs in;
        //         when guest request gets 401 it must NOT wipe the newly logged-in session.
        let guestExpiredCount = AtomicIntBox(0)
        let guestLoginInstalled = AtomicIntBox(0)
        let guestEnv = makeTestEnvironment(fixedTimestamp: ts) { _, _ in
            while guestLoginInstalled.next(incrementingBy: 0) == 0 {
                try await Task.sleep(for: .milliseconds(5))
            }
            return MockHTTPResponse(
                statusCode: 401,
                data: Data(#"{"code":401,"errorMsg":"請先登入會員"}"#.utf8)
            )
        }
        await guestEnv.client.setAuthExpiredHandler {
            _ = guestExpiredCount.next()
        }

        let guestTask = Task {
            _ = try? await guestEnv.client.fetchFavorites(page: 1)
        }
        while await guestEnv.transport.requestCount() == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        await guestEnv.client.updateAuthSession(jwtToken: "jwt_fresh", avs: "avs_fresh")
        _ = guestLoginInstalled.next()
        await guestTask.value

        let snapAfterGuest401 = await guestEnv.client.authSnapshot()
        XCTAssertEqual(snapAfterGuest401.jwtToken, "jwt_fresh")
        XCTAssertEqual(snapAfterGuest401.avs, "avs_fresh")
        XCTAssertEqual(guestExpiredCount.next(incrementingBy: 0), 0)
    }

    func testAlbumDetailDeduplicatesChaptersByIdPreservesDecimalAndNonNumericSortsAndSkipsMalformedItems() async throws {
        let ts = fixedTimestamp
        let env = makeTestEnvironment(fixedTimestamp: ts) { _, _ in
            let payload: [String: Any] = [
                "id": "555000",
                "name": "Fractional & Extra Chapters",
                "author": ["Author"],
                "series": [
                    ["id": "c2", "name": "第2話", "sort": "2"],
                    ["id": "c1_5", "name": "第1.5話", "sort": "1.5"],
                    ["id": "c1", "name": "第1話", "sort": "1"],
                    ["id": "c1", "name": "第1話 duplicate id", "sort": "1"],
                    ["name": "Malformed missing id", "sort": "99"],
                    ["id": "c_extra", "name": "番外篇", "sort": "番外"],
                    ["id": "c_sp", "name": "SP特典", "sort": "SP"]
                ],
                "series_id": "0",
                "total_photos": "50",
                "comment_total": "0",
                "tags": [],
                "works": [],
                "actors": [],
                "related_list": [],
                "liked": false,
                "is_favorite": false
            ]
            return MockHTTPResponse(
                statusCode: 200,
                data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts)
            )
        }

        let detail = try await env.client.fetchAlbum(id: "555000")
        XCTAssertEqual(detail.chapters.map(\.id), ["c1", "c1_5", "c2", "c_extra", "c_sp"])
        XCTAssertEqual(detail.chapters[1].sort, 1)
        XCTAssertEqual(detail.chapters[1].sortOrder, 1.5)
        XCTAssertNil(detail.chapters[3].sortOrder)
        XCTAssertNil(detail.chapters[4].sortOrder)
    }

    func testAVSDeletedCookieFilteredAndSessionCookiesReplacedAcrossAccounts() async throws {
        let ts = fixedTimestamp
        let env = makeTestEnvironment(fixedTimestamp: ts) { request, _ in
            if request.path == "/login" {
                let cookieHeader = request.header("Cookie") ?? ""
                XCTAssertFalse(cookieHeader.contains("acctA_token="), "Account A cookies must not leak onto POST /login")
                XCTAssertTrue(cookieHeader.contains("cf_clearance=cf_ok"), "WAF clearance cookie may remain on POST /login")

                let payload: [String: Any] = [
                    "uid": "2002",
                    "username": "acctB",
                    "jwttoken": "jwt_acctB",
                    "s": "profile_avs_valid_999"
                ]
                return MockHTTPResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts),
                    headers: [
                        "Set-Cookie": "AVS=deleted; expires=Thu, 01-Jan-1970 00:00:01 GMT; Max-Age=0; path=/"
                    ]
                )
            }
            let payload: [String: Any] = ["jm3_version": "2.1.13"]
            return MockHTTPResponse(
                statusCode: 200,
                data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts),
                headers: [
                    "Set-Cookie": "ephemeral=gone; expires=Thu, 01-Jan-1970 00:00:01 GMT; path=/"
                ]
            )
        }

        await env.client.updateAuthSession(
            jwtToken: "jwt_acctA",
            avs: "avs_acctA",
            cookies: ["acctA_token": "secretA", "cf_clearance": "cf_ok"]
        )

        // Login as Account B when server sends expired AVS=deleted header.
        let profile = try await env.client.login(username: "acctB", password: "pw")
        XCTAssertEqual(profile.sessionId, "profile_avs_valid_999")
        let snap = await env.client.authSnapshot()
        XCTAssertEqual(snap.avs, "profile_avs_valid_999")
        XCTAssertNil(snap.cookies["acctA_token"], "Account A cookies must be replaced after Account B login")

        // updateAuthSession replaces sessionCookies completely.
        await env.client.updateAuthSession(
            jwtToken: "jwt_acctC",
            avs: "avs_acctC",
            cookies: ["ephemeral": "live"]
        )
        let snapC = await env.client.authSnapshot()
        XCTAssertEqual(snapC.cookies["ephemeral"], "live")
        XCTAssertNil(snapC.cookies["cf_clearance"])

        // Expired Set-Cookie deletes the cookie on commitResponseCookies.
        _ = try await env.client.fetchSetting()
        let snapAfterExpired = await env.client.authSnapshot()
        XCTAssertNil(snapAfterExpired.cookies["ephemeral"])
    }

    func testUnencryptedCode200WithSuccessMessagesAndMissingStatusPayloads() async throws {
        let ts = fixedTimestamp
        let env = makeTestEnvironment(fixedTimestamp: ts) { request, index in
            switch request.path {
            case "/daily_chk":
                if index == 0 {
                    let body = #"{"code":200,"msg":"簽到成功，獲得 10 JCoin","data":[]}"#
                    return MockHTTPResponse(statusCode: 200, data: Data(body.utf8))
                } else {
                    let body = #"{"code":200,"errorMsg":"活動已結束","data":[]}"#
                    return MockHTTPResponse(statusCode: 200, data: Data(body.utf8))
                }
            case "/comment":
                if index == 2 {
                    let body = #"{"code":200,"msg":"留言成功","data":{"status":"ok","cid":"999"}}"#
                    return MockHTTPResponse(statusCode: 200, data: Data(body.utf8))
                } else {
                    // Encrypted [] with envelope errorMsg must be consistently failed (status == "fail", commentId == nil).
                    let keyData = Data(JMCrypto.md5Hex("\(ts)\(JMConstants.appDataSecret)").utf8)
                    let encrypted = try JMCrypto.encryptAES256ECB(data: Data("[]".utf8), key: keyData)
                    let envelope: [String: Any] = [
                        "code": 200,
                        "errorMsg": "發言過於頻繁",
                        "data": encrypted.base64EncodedString()
                    ]
                    return MockHTTPResponse(
                        statusCode: 200,
                        data: try JSONSerialization.data(withJSONObject: envelope)
                    )
                }
            case "/comment_delete":
                // Object without "status" key but with positive msg.
                let payload: [String: Any] = ["msg": "刪除成功"]
                return MockHTTPResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts)
                )
            case "/like":
                switch index {
                case 5:
                    let body = #"{"code":200,"msg":"喜歡成功","data":[]}"#
                    return MockHTTPResponse(statusCode: 200, data: Data(body.utf8))
                case 6:
                    return MockHTTPResponse(
                        statusCode: 200,
                        data: try Self.makeEncryptedEnvelope(jsonObject: [Any](), timestamp: ts)
                    )
                default:
                    let payload: [String: Any] = ["msg": "喜歡成功"]
                    return MockHTTPResponse(
                        statusCode: 200,
                        data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts)
                    )
                }
            default:
                XCTFail("Unexpected path \(request.path)")
                return MockHTTPResponse(statusCode: 404, data: Data())
            }
        }

        let checkInOk = try await env.client.performDailyCheckIn(userId: "100", dailyId: "1")
        XCTAssertEqual(checkInOk.outcome, .checkedIn)
        XCTAssertEqual(checkInOk.message, "簽到成功，獲得 10 JCoin")

        do {
            _ = try await env.client.performDailyCheckIn(userId: "100", dailyId: "1")
            XCTFail("Expected check-in error message to throw")
        } catch let error as JMApiError {
            XCTAssertEqual(error, .apiError(code: 200, message: "活動已結束"))
        }

        let commentOk = try await env.client.postComment(albumId: "422866", comment: "好棒")
        XCTAssertTrue(commentOk.isSuccess)
        XCTAssertEqual(commentOk.commentId, "999")
        XCTAssertEqual(commentOk.message, "留言成功")

        let commentFail = try await env.client.postComment(albumId: "422866", comment: "太快")
        XCTAssertFalse(commentFail.isSuccess)
        XCTAssertEqual(commentFail.status, "fail")
        XCTAssertNil(commentFail.commentId)
        XCTAssertEqual(commentFail.message, "發言過於頻繁")

        let deleteOk = try await env.client.deleteComment(albumId: "422866", commentId: "999")
        XCTAssertTrue(deleteOk.isSuccess)
        XCTAssertEqual(deleteOk.status, "ok")
        XCTAssertEqual(deleteOk.commentId, "999")

        let likeUnencrypted = try await env.client.likeAlbum(albumId: "422866")
        XCTAssertTrue(likeUnencrypted.isSuccess)
        XCTAssertEqual(likeUnencrypted.isLiked, true)

        let likeEncryptedEmptyArray = try await env.client.likeAlbum(albumId: "422866")
        XCTAssertTrue(likeEncryptedEmptyArray.isSuccess)
        XCTAssertEqual(likeEncryptedEmptyArray.isLiked, true)

        let likeNoStatus = try await env.client.likeAlbum(albumId: "422866")
        XCTAssertTrue(likeNoStatus.isSuccess)
        XCTAssertEqual(likeNoStatus.isLiked, true)
    }

    func testForumUnencryptedArrayCommentGroupingDedupPaginationAndLossyLatestDecoding() async throws {
        let ts = fixedTimestamp
        let env = makeTestEnvironment(fixedTimestamp: ts) { request, index in
            switch request.path {
            case "/forum":
                let unencrypted: [String: Any] = [
                    "code": 200,
                    "data": [
                        ["CID": "10", "content": "主樓", "parent_CID": "0"],
                        ["CID": "10", "content": "自回覆重複", "parent_CID": "10"],
                        ["CID": "10", "content": "孤兒重複", "parent_CID": "999"],
                        ["CID": "20", "content": "二樓", "parent_CID": "0"],
                        ["CID": "5", "content": "子評首次", "parent_CID": "10"],
                        ["CID": "5", "content": "子評跨樓重複", "parent_CID": "20"]
                    ]
                ]
                return MockHTTPResponse(
                    statusCode: 200,
                    data: try JSONSerialization.data(withJSONObject: unencrypted)
                )
            case "/latest":
                if index == 1 {
                    let bareWithBad: [[String: Any]] = [
                        ["id": "700001", "name": "Valid 1"],
                        ["ad_banner": true],
                        ["id": "700002", "name": "Valid 2"]
                    ]
                    return MockHTTPResponse(
                        statusCode: 200,
                        data: try Self.makeEncryptedEnvelope(jsonObject: bareWithBad, timestamp: ts)
                    )
                } else {
                    let wrappedWithSiblingString: [String: Any] = [
                        "list": [
                            ["id": "700003", "name": "Valid 3"],
                            ["missing_id": "skip_me"]
                        ],
                        "content": ""
                    ]
                    return MockHTTPResponse(
                        statusCode: 200,
                        data: try Self.makeEncryptedEnvelope(jsonObject: wrappedWithSiblingString, timestamp: ts)
                    )
                }
            default:
                return MockHTTPResponse(statusCode: 404, data: Data())
            }
        }

        let commentPage = try await env.client.fetchComments(albumId: "422866", page: 1)
        XCTAssertEqual(commentPage.items.map(\.id), ["10", "20"])
        XCTAssertEqual(commentPage.items[0].replies.map(\.id), ["5"])
        XCTAssertTrue(commentPage.items[1].replies.isEmpty)

        // Depth-2 pre-nested reply resolution and standalone self-reply handling.
        let deepPreNested = JMCommentItem(
            id: "1",
            content: "root",
            replies: [
                JMCommentItem(
                    id: "2",
                    content: "lvl1",
                    parentId: "1",
                    replies: [JMCommentItem(id: "3", content: "lvl2", parentId: "2")]
                )
            ]
        )
        let replyToLvl2 = JMCommentItem(id: "4", content: "reply to lvl2", parentId: "3")
        let standaloneSelfReply = JMCommentItem(id: "77", content: "self", parentId: "77")
        let groupedDeep = JMCommentPage.groupFlatComments([deepPreNested, replyToLvl2, standaloneSelfReply])
        XCTAssertEqual(groupedDeep.map(\.id), ["1", "77"])
        XCTAssertNil(groupedDeep[1].parentId)
        XCTAssertEqual(groupedDeep[0].replies.map(\.id), ["2", "4"])

        // computeHasMore must not prematurely terminate on variable nested counts or smaller server page sizes.
        XCTAssertTrue(JMCommentPage.computeHasMore(rawItemCount: 13, total: 25, page: 2))
        XCTAssertTrue(JMCommentPage.computeHasMore(rawItemCount: 8, total: 25, page: 3))
        XCTAssertFalse(JMCommentPage.computeHasMore(rawItemCount: 5, total: 25, page: 3, loadedCount: 25))
        XCTAssertTrue(JMCommentPage.computeHasMore(rawItemCount: 13, total: 25, page: 2, loadedCount: 23))

        // Lossy /latest decoding skips malformed items and ignores wrong-type sibling keys.
        let latestBare = try await env.client.fetchLatest(page: 0)
        XCTAssertEqual(latestBare.map(\.id), ["700001", "700002"])

        let latestWrapped = try await env.client.fetchLatest(page: 1)
        XCTAssertEqual(latestWrapped.map(\.id), ["700003"])
    }

    func testCommentCarPlateParserFalsePositiveGuardsAndFullWidthSpace() {
        XCTAssertEqual(JMCommentCarPlateParser.extractAlbumIds(from: "升级到 JM3.0 和 JM2.1.13，比 JM3 稳定"), [])
        XCTAssertEqual(JMCommentCarPlateParser.extractAlbumIds(from: "联系 user_123456，颜色 #123456，日期 2024-123456"), [])
        XCTAssertEqual(JMCommentCarPlateParser.extractAlbumIds(from: "全角空格 jm\u{3000}1234 和 JM12.34"), ["1234"])
        XCTAssertEqual(JMIdentifier.normalizeDomain("//cdn-msp.jmapiproxy1.cc/media/photos"), "cdn-msp.jmapiproxy1.cc")
    }

    func testAccountStoreFallbackProtectionBackupExclusionAndKeychainIsolation() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("JMAccountStoreTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: tempDir)
        }

        // 1. Default serviceName + fallbackDirectoryURL must NEVER touch global Keychain.
        let keychainTouched = AtomicIntBox(0)
        let isolatedStore = JMAccountStore(
            fallbackDirectoryURL: tempDir,
            keychainLoadHandler: { _ in _ = keychainTouched.next(); return nil },
            keychainSaveHandler: { _, _ in _ = keychainTouched.next(); return errSecSuccess },
            keychainDeleteHandler: { _ in _ = keychainTouched.next() }
        )

        let recordA = JMAccountSessionRecord(
            profile: JMUserProfile(uid: "1", username: "alice"),
            username: "alice",
            savedPassword: "secret",
            jwtToken: "jwt_a",
            avsCookie: "avs_a",
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        try isolatedStore.saveSession(recordA)
        XCTAssertEqual(isolatedStore.loadSession()?.jwtToken, "jwt_a")

        let fallbackFileURL = tempDir.appendingPathComponent("account_session.json")
        XCTAssertTrue(
            JMAccountStore.fallbackFileWriteOptions.contains(.atomic)
                && JMAccountStore.fallbackFileWriteOptions.contains(.completeFileProtectionUntilFirstUserAuthentication)
        )
        let resourceValues = try fallbackFileURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(resourceValues.isExcludedFromBackup, true)
        let attributes = try FileManager.default.attributesOfItem(atPath: fallbackFileURL.path)
        if let protection = attributes[.protectionKey] as? FileProtectionType {
            XCTAssertEqual(protection, .completeUntilFirstUserAuthentication)
        } else {
            #if !targetEnvironment(simulator)
            XCTFail("Expected NSFileProtectionCompleteUntilFirstUserAuthentication on device")
            #endif
        }

        isolatedStore.clearSession()
        XCTAssertNil(isolatedStore.loadSession())
        XCTAssertEqual(keychainTouched.next(incrementingBy: 0), 0)

        // 2. Stale Keychain record must not shadow a newer fallback write when Keychain save fails.
        let encoder = JSONEncoder()
        let staleData = try encoder.encode(recordA)
        let deletedFlag = AtomicIntBox(0)
        let recordB = JMAccountSessionRecord(
            profile: JMUserProfile(uid: "1", username: "alice"),
            username: "alice",
            savedPassword: "secret",
            jwtToken: "jwt_b_newer",
            avsCookie: "avs_b_newer",
            updatedAt: Date(timeIntervalSince1970: 1_700_000_500)
        )

        let customServiceStore = JMAccountStore(
            serviceName: "com.jmcomic.test.\(UUID().uuidString)",
            fallbackDirectoryURL: tempDir,
            keychainLoadHandler: { _ in staleData },
            keychainSaveHandler: { _, _ in errSecMissingEntitlement },
            keychainDeleteHandler: { _ in _ = deletedFlag.next() }
        )
        try customServiceStore.saveSession(recordB)
        XCTAssertEqual(deletedFlag.next(incrementingBy: 0), 1, "Fallback save must delete stale Keychain entry")
        // Even if Keychain still returns staleData (e.g. delete denied), loadSession picks newer updatedAt.
        XCTAssertEqual(customServiceStore.loadSession()?.jwtToken, "jwt_b_newer")
    }

    // MARK: - Plan B: Constants, Models, Shunt Discovery, Cache Bypass & Backoff Recovery

    func testConstantsHTTPMetricsTransportDefaultsAndImageShuntDecoding() async throws {
        XCTAssertEqual(JMConstants.apiAcceptEncoding, "gzip, deflate, br")
        XCTAssertEqual(JMConstants.imageAcceptEncoding, "identity")
        XCTAssertEqual(JMConstants.builtinApiDomains.count, 4)
        XCTAssertEqual(JMConstants.builtinImageDomains.count, 10)

        let sessionConfig = URLSessionHTTPTransport.defaultSession.configuration
        XCTAssertNil(sessionConfig.httpCookieStorage)
        XCTAssertFalse(sessionConfig.httpShouldSetCookies)
        XCTAssertNil(sessionConfig.urlCache)

        let defaultMetrics = JMHTTPMetrics()
        XCTAssertNil(defaultMetrics.connectMs)
        XCTAssertNil(defaultMetrics.ttfbMs)
        XCTAssertNil(defaultMetrics.totalMs)
        XCTAssertNil(defaultMetrics.networkProtocol)
        XCTAssertFalse(defaultMetrics.isReusedConnection)

        let fullMetrics = JMHTTPMetrics(
            connectMs: 42.5,
            ttfbMs: 18.0,
            totalMs: 75.5,
            networkProtocol: "h2",
            isReusedConnection: true
        )
        XCTAssertEqual(fullMetrics.connectMs, 42.5)
        XCTAssertEqual(fullMetrics.ttfbMs, 18.0)
        XCTAssertEqual(fullMetrics.totalMs, 75.5)
        XCTAssertEqual(fullMetrics.networkProtocol, "h2")
        XCTAssertTrue(fullMetrics.isReusedConnection)
        XCTAssertEqual(
            fullMetrics,
            JMHTTPMetrics(
                connectMs: 42.5,
                ttfbMs: 18.0,
                totalMs: 75.5,
                networkProtocol: "h2",
                isReusedConnection: true
            )
        )

        // Default JMHTTPTransport.dataWithMetrics(for:) extension delegates to data(for:) with nil metrics.
        let transport: any JMHTTPTransport = MockHTTPTransport { _, _ in
            MockHTTPResponse(statusCode: 200, data: Data("metrics-fallback".utf8))
        }
        let probeURL = try XCTUnwrap(URL(string: "https://example.com/probe"))
        let (data, response, metrics) = try await transport.dataWithMetrics(for: URLRequest(url: probeURL))
        XCTAssertEqual(data, Data("metrics-fallback".utf8))
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertNil(metrics)

        // JMImageShunt & JMSetting.appShunts decoding across key/id/value, title/name, string/int, and malformed items.
        let settingJSON = #"""
        {
            "jm3_version": "2.2.1",
            "img_host": "https://cdn-main.example.com/",
            "app_shunts": [
                {"key": 1, "title": "  线路一  "},
                {"id": "2", "name": "线路二"},
                {"value": "3"},
                {"value": 4, "title": "线路四"},
                {"key": "5", "name": "  线路五 "},
                {"key": "not-a-number", "title": "无效字符串"},
                {"title": "缺少主键"},
                {"key": null, "title": "空主键"},
                12345
            ]
        }
        """#
        let decodedSetting = try JSONDecoder().decode(JMSetting.self, from: Data(settingJSON.utf8))
        XCTAssertEqual(decodedSetting.jm3Version, "2.2.1")
        XCTAssertEqual(decodedSetting.imgHost, "https://cdn-main.example.com/")
        XCTAssertEqual(
            decodedSetting.appShunts,
            [
                JMImageShunt(key: 1, title: "线路一"),
                JMImageShunt(key: 2, title: "线路二"),
                JMImageShunt(key: 3, title: ""),
                JMImageShunt(key: 4, title: "线路四"),
                JMImageShunt(key: 5, title: "线路五")
            ]
        )
        XCTAssertEqual(decodedSetting.appShunts.map(\.id), [1, 2, 3, 4, 5])

        // JMImageShunt Codable round-trip.
        let encodedShunt = try JSONEncoder().encode(JMImageShunt(key: 7, title: "备用节点"))
        let roundTrippedShunt = try JSONDecoder().decode(JMImageShunt.self, from: encodedShunt)
        XCTAssertEqual(roundTrippedShunt, JMImageShunt(key: 7, title: "备用节点"))

        // Missing app_shunts key & default initializer produce empty appShunts.
        let minimalSetting = try JSONDecoder().decode(JMSetting.self, from: Data(#"{"jm3_version":"2.1.13"}"#.utf8))
        XCTAssertTrue(minimalSetting.appShunts.isEmpty)
        XCTAssertTrue(JMSetting().appShunts.isEmpty)
    }

    func testFetchSettingBypassCacheQueryParameterAndAppShuntsDecoding() async throws {
        let ts = fixedTimestamp
        let env = makeTestEnvironment(fixedTimestamp: ts) { request, _ in
            XCTAssertEqual(request.path, "/setting")
            let payload: [String: Any] = [
                "jm3_version": JMConstants.appVersion,
                "img_host": "https://cdn-setting.example.com/",
                "app_shunts": [
                    ["key": 1, "title": "分流1"],
                    ["id": "2", "name": "分流2"]
                ]
            ]
            return MockHTTPResponse(
                statusCode: 200,
                data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts)
            )
        }

        let defaultSetting = try await env.client.fetchSetting()
        XCTAssertEqual(
            defaultSetting.appShunts,
            [JMImageShunt(key: 1, title: "分流1"), JMImageShunt(key: 2, title: "分流2")]
        )

        _ = try await env.client.fetchSetting(bypassCache: true)
        _ = try await env.client.fetchSetting(imageShunt: 2, bypassCache: true)

        let requests = await env.transport.requests()
        XCTAssertEqual(requests.count, 3)
        XCTAssertNil(requests[0].queryItems["t"])
        XCTAssertTrue(requests[0].queryItems.isEmpty)

        XCTAssertEqual(requests[1].queryItems["t"], String(ts))
        XCTAssertNil(requests[1].queryItems["app_img_shunt"])

        XCTAssertEqual(requests[2].queryItems["app_img_shunt"], "2")
        XCTAssertEqual(requests[2].queryItems["express"], "")
        XCTAssertEqual(requests[2].queryItems["t"], String(ts))
    }

    func testDiscoverImageShuntHostsConcurrentlyPreservesSelectionHandlesPartialFailuresAndEmptyShunts() async throws {
        let ts = fixedTimestamp

        // 1. Discovers hosts concurrently from app_shunts, deduplicates deterministically,
        //    tolerates partial shunt failures, and does NOT clobber explicit image selection.
        let env = makeTestEnvironment(fixedTimestamp: ts) { request, _ in
            XCTAssertEqual(request.path, "/setting")
            XCTAssertEqual(request.queryItems["t"], String(ts))
            let shunt = request.queryItems["app_img_shunt"] ?? ""
            switch shunt {
            case "1":
                return MockHTTPResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(
                        jsonObject: ["img_host": "https://cdn-shunt-1.example.com/"],
                        timestamp: ts
                    )
                )
            case "2":
                // Non-failover API error simulates a broken/retired shunt without rotating API domains.
                return MockHTTPResponse(
                    statusCode: 200,
                    data: Data(#"{"code":400,"data":[],"errorMsg":"shunt unavailable"}"#.utf8)
                )
            case "3":
                return MockHTTPResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(
                        jsonObject: ["img_host": "HTTPS://CDN-SHUNT-3.EXAMPLE.COM/media"],
                        timestamp: ts
                    )
                )
            case "4":
                // Duplicate host of shunt 1 in different casing must deduplicate.
                return MockHTTPResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(
                        jsonObject: ["img_host": "CDN-SHUNT-1.EXAMPLE.COM"],
                        timestamp: ts
                    )
                )
            default:
                return MockHTTPResponse(statusCode: 400, data: Data(#"{"error":"unexpected shunt"}"#.utf8))
            }
        }

        let explicitChoice = JMConstants.builtinImageDomains[1]
        await env.domainManager.selectImageDomain(explicitChoice)

        let initialSetting = JMSetting(
            jm3Version: JMConstants.appVersion,
            imgHost: "https://cdn-primary.example.com/",
            appShunts: [
                JMImageShunt(key: 1, title: "A"),
                JMImageShunt(key: 2, title: "B"),
                JMImageShunt(key: 2, title: "B-dup"),
                JMImageShunt(key: 3, title: "C"),
                JMImageShunt(key: 4, title: "D")
            ]
        )

        let discovered = await env.client.discoverImageShuntHosts(from: initialSetting)
        XCTAssertEqual(
            discovered,
            [
                "cdn-primary.example.com",
                "cdn-shunt-1.example.com",
                "cdn-shunt-3.example.com"
            ]
        )

        // Explicit user image domain selection must remain untouched.
        let activeImage = await env.domainManager.currentImageDomain()
        let explicitFlag = await env.domainManager.isImageDomainExplicitlySelected()
        let imagePool = await env.domainManager.imageDomains()
        XCTAssertEqual(activeImage, explicitChoice)
        XCTAssertTrue(explicitFlag)
        XCTAssertTrue(imagePool.contains("cdn-primary.example.com"))
        XCTAssertTrue(imagePool.contains("cdn-shunt-1.example.com"))
        XCTAssertTrue(imagePool.contains("cdn-shunt-3.example.com"))
        XCTAssertEqual(imagePool.filter { $0 == "cdn-shunt-1.example.com" }.count, 1)

        // Duplicate shunt key 2 must only be probed once (4 distinct shunt keys: 1, 2, 3, 4).
        let requests = await env.transport.requests()
        XCTAssertEqual(requests.count, 4)
        XCTAssertEqual(Set(requests.compactMap { $0.queryItems["app_img_shunt"] }), Set(["1", "2", "3", "4"]))

        // 2. Empty app_shunts + empty fallbackShuntIds makes ZERO extra network calls.
        let emptyEnv = makeTestEnvironment(fixedTimestamp: ts) { _, _ in
            XCTFail("Expected zero extra /setting requests when appShunts and fallbackShuntIds are empty")
            return MockHTTPResponse(statusCode: 500, data: Data())
        }
        let noHostResult = await emptyEnv.client.discoverImageShuntHosts(
            from: JMSetting(imgHost: nil, appShunts: []),
            fallbackShuntIds: []
        )
        XCTAssertEqual(noHostResult, [])

        let primaryOnlyResult = await emptyEnv.client.discoverImageShuntHosts(
            from: JMSetting(imgHost: "https://cdn-only-primary.example.com/", appShunts: []),
            fallbackShuntIds: []
        )
        XCTAssertEqual(primaryOnlyResult, ["cdn-only-primary.example.com"])
        let emptyEnvRequestCount = await emptyEnv.transport.requestCount()
        XCTAssertEqual(emptyEnvRequestCount, 0)

        // 3. When initialSetting is nil and server returns empty app_shunts, fallbackShuntIds are probed once each.
        let fallbackEnv = makeTestEnvironment(fixedTimestamp: ts) { request, _ in
            XCTAssertEqual(request.path, "/setting")
            XCTAssertEqual(request.queryItems["t"], String(ts))
            if let shunt = request.queryItems["app_img_shunt"] {
                return MockHTTPResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(
                        jsonObject: ["img_host": "https://cdn-fallback-\(shunt).example.com/"],
                        timestamp: ts
                    )
                )
            }
            return MockHTTPResponse(
                statusCode: 200,
                data: try Self.makeEncryptedEnvelope(
                    jsonObject: ["jm3_version": JMConstants.appVersion, "app_shunts": []],
                    timestamp: ts
                )
            )
        }
        let fallbackDiscovered = await fallbackEnv.client.discoverImageShuntHosts(
            from: nil,
            fallbackShuntIds: [1, 2, 1]
        )
        XCTAssertEqual(
            fallbackDiscovered,
            ["cdn-fallback-1.example.com", "cdn-fallback-2.example.com"]
        )
        let fallbackCount = await fallbackEnv.transport.requestCount()
        XCTAssertEqual(fallbackCount, 3) // 1 initial /setting + 2 unique fallback shunts
    }

    func testSuccessfulApiCallClearsApiDomainBackoff() async throws {
        let ts = fixedTimestamp
        let fixedDate = Date(timeIntervalSince1970: TimeInterval(ts))
        let suiteName = "test.JMApiClientTests.backoff.\(UUID().uuidString)"
        addTeardownBlock {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }

        let transport = MockHTTPTransport { _, _ in
            let payload: [String: Any] = ["jm3_version": JMConstants.appVersion]
            return MockHTTPResponse(
                statusCode: 200,
                data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts)
            )
        }
        let domainManager = JMDomainManager(
            transport: transport,
            userDefaultsSuiteName: suiteName,
            now: { fixedDate }
        )
        let client = JMApiClient(
            domainManager: domainManager,
            transport: transport,
            appVersion: JMConstants.appVersion,
            timestampProvider: { ts }
        )

        // Put every API domain into backoff so the first candidate in fallback order is d0 while backed off.
        let allDomains = await domainManager.apiDomains()
        let d0 = try XCTUnwrap(allDomains.first)
        let d1 = allDomains[1]
        for domain in allDomains {
            _ = await domainManager.reportApiFailure(failedDomain: domain, statusCode: 520)
        }
        let backoffBeforeD0 = await domainManager.apiDomainBackoffUntil(d0)
        let backoffBeforeD1 = await domainManager.apiDomainBackoffUntil(d1)
        XCTAssertNotNil(backoffBeforeD0)
        XCTAssertNotNil(backoffBeforeD1)

        // A successful API call on d0 must invoke reportApiSuccess(d0) and clear d0's backoff.
        _ = try await client.fetchSetting()

        let requests = await transport.requests()
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests[0].host, d0)

        let backoffAfterD0 = await domainManager.apiDomainBackoffUntil(d0)
        let backoffAfterD1 = await domainManager.apiDomainBackoffUntil(d1)
        XCTAssertNil(backoffAfterD0)
        XCTAssertNotNil(backoffAfterD1)
    }

    func testDiscoverImageShuntHostsFromNilDoesNotOverwriteNonExplicitActiveImageDomain() async throws {
        let ts = fixedTimestamp
        let env = makeTestEnvironment(fixedTimestamp: ts) { request, _ in
            XCTAssertEqual(request.path, "/setting")
            XCTAssertEqual(request.queryItems["t"], String(ts))
            if let shunt = request.queryItems["app_img_shunt"] {
                return MockHTTPResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(
                        jsonObject: ["img_host": "https://cdn-shunt-\(shunt).example.com/"],
                        timestamp: ts
                    )
                )
            }
            return MockHTTPResponse(
                statusCode: 200,
                data: try Self.makeEncryptedEnvelope(
                    jsonObject: [
                        "jm3_version": "2.4.0",
                        "img_host": "https://cdn-setting-override.example.com/",
                        "app_shunts": [
                            ["key": 1, "title": "线路1"]
                        ]
                    ],
                    timestamp: ts
                )
            )
        }

        // Move active image domain via failover promotion so hasExplicitImageSelection stays false.
        let initialExplicit = await env.domainManager.isImageDomainExplicitlySelected()
        XCTAssertFalse(initialExplicit)
        let failoverTarget = JMConstants.builtinImageDomains[2]
        let snapshot = await env.domainManager.candidateImageDomainsWithEpoch()
        await env.domainManager.promoteImageDomainAfterFailover(failoverTarget, expectedEpoch: snapshot.epoch)

        let activeBefore = await env.domainManager.currentImageDomain()
        let explicitBefore = await env.domainManager.isImageDomainExplicitlySelected()
        XCTAssertEqual(activeBefore, failoverTarget)
        XCTAssertFalse(explicitBefore)

        // discoverImageShuntHosts(from: nil) must NOT overwrite activeImageDomain even when hasExplicitImageSelection == false.
        let discovered = await env.client.discoverImageShuntHosts(from: nil)
        XCTAssertEqual(
            discovered,
            ["cdn-setting-override.example.com", "cdn-shunt-1.example.com"]
        )

        let activeAfter = await env.domainManager.currentImageDomain()
        let explicitAfter = await env.domainManager.isImageDomainExplicitlySelected()
        let poolAfter = await env.domainManager.imageDomains()
        let versionAfter = await env.client.currentAppVersion()
        XCTAssertEqual(activeAfter, failoverTarget)
        XCTAssertFalse(explicitAfter)
        XCTAssertTrue(poolAfter.contains("cdn-setting-override.example.com"))
        XCTAssertTrue(poolAfter.contains("cdn-shunt-1.example.com"))
        XCTAssertEqual(versionAfter, "2.4.0")
    }

    func testOfflineURLErrorsDoNotQuarantineApiDomains() async throws {
        let ts = fixedTimestamp
        let fixedDate = Date(timeIntervalSince1970: TimeInterval(ts))

        // Offline errors must NOT quarantine/backoff any API domain.
        for offlineCode in [URLError.Code.notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff] {
            let suiteName = "test.JMApiClientTests.offline.\(UUID().uuidString)"
            addTeardownBlock {
                UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
                UserDefaults.standard.removePersistentDomain(forName: suiteName)
            }
            let transport = MockHTTPTransport { _, _ in
                throw URLError(offlineCode)
            }
            let domainManager = JMDomainManager(
                transport: transport,
                userDefaultsSuiteName: suiteName,
                now: { fixedDate }
            )
            let client = JMApiClient(
                domainManager: domainManager,
                transport: transport,
                appVersion: JMConstants.appVersion,
                timestampProvider: { ts }
            )

            do {
                _ = try await client.fetchLatest()
                XCTFail("Expected allDomainsFailed for offline error \(offlineCode)")
            } catch let error as JMApiError {
                guard case .allDomainsFailed = error else {
                    return XCTFail("Expected .allDomainsFailed, got \(error)")
                }
            }

            let allDomains = await domainManager.apiDomains()
            for domain in allDomains {
                let backoffUntil = await domainManager.apiDomainBackoffUntil(domain)
                XCTAssertNil(backoffUntil, "Offline error \(offlineCode) must not quarantine \(domain)")
            }
        }

        // Contrast: domain-level .timedOut DOES quarantine failed API domains.
        let timeoutSuite = "test.JMApiClientTests.timeout.\(UUID().uuidString)"
        addTeardownBlock {
            UserDefaults(suiteName: timeoutSuite)?.removePersistentDomain(forName: timeoutSuite)
            UserDefaults.standard.removePersistentDomain(forName: timeoutSuite)
        }
        let timeoutTransport = MockHTTPTransport { _, _ in
            throw URLError(.timedOut)
        }
        let timeoutDomainManager = JMDomainManager(
            transport: timeoutTransport,
            userDefaultsSuiteName: timeoutSuite,
            now: { fixedDate }
        )
        let timeoutClient = JMApiClient(
            domainManager: timeoutDomainManager,
            transport: timeoutTransport,
            appVersion: JMConstants.appVersion,
            timestampProvider: { ts }
        )
        do {
            _ = try await timeoutClient.fetchLatest()
            XCTFail("Expected allDomainsFailed for timedOut")
        } catch is JMApiError {
            // Expected
        }
        let d0Backoff = await timeoutDomainManager.apiDomainBackoffUntil(JMConstants.builtinApiDomains[0])
        XCTAssertNotNil(d0Backoff, "Domain-level timeout must quarantine the failing API domain")
    }
}
