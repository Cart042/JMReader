import Foundation
import SwiftData
import SwiftUI
import UIKit
import XCTest
@testable import JMReader

// MARK: - Stage 5 Mock Transport

private struct Stage5RecordedRequest: Sendable {
    let url: URL
    let path: String
    let method: String
    let headers: [String: String]
    let queryItems: [String: String]
    let bodyString: String

    func header(_ name: String) -> String? {
        if let exact = headers[name] {
            return exact
        }
        return headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}

private struct Stage5MockResponse: Sendable {
    let statusCode: Int
    let data: Data
    let headers: [String: String]

    init(statusCode: Int, data: Data, headers: [String: String] = [:]) {
        self.statusCode = statusCode
        self.data = data
        self.headers = headers
    }
}

private actor Stage5MockTransport: JMHTTPTransport {
    typealias Handler = @Sendable (_ request: Stage5RecordedRequest, _ index: Int) async throws -> Stage5MockResponse

    private var handler: Handler
    private var recorded: [Stage5RecordedRequest] = []

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    func setHandler(_ newHandler: @escaping Handler) {
        self.handler = newHandler
    }

    func requests() -> [Stage5RecordedRequest] {
        recorded
    }

    func reset() {
        recorded.removeAll()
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
        let bodyString = request.httpBody.map { String(decoding: $0, as: UTF8.self) } ?? ""

        let snapshot = Stage5RecordedRequest(
            url: url,
            path: url.path,
            method: request.httpMethod ?? "GET",
            headers: request.allHTTPHeaderFields ?? [:],
            queryItems: queryMap,
            bodyString: bodyString
        )
        let callIndex = recorded.count
        recorded.append(snapshot)

        let payload = try await handler(snapshot, callIndex)
        guard let response = HTTPURLResponse(
            url: url,
            statusCode: payload.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: payload.headers.isEmpty ? nil : payload.headers
        ) else {
            throw JMApiError.nonHTTPResponse
        }
        return (payload.data, response)
    }
}

// MARK: - Stage 5 Feature Tests

final class JMStage5FeatureTests: XCTestCase {
    private let fixedTimestamp = 1_763_812_800

    private func makeIsolatedUserDefaults() -> UserDefaults {
        let suiteName = "test.JMStage5FeatureTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        addTeardownBlock {
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }
        return defaults
    }

    private func makeIsolatedTempDirectory() throws -> URL {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("JMStage5FeatureTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: tempDir)
        }
        return tempDir
    }

    private func makeInMemoryContainer() throws -> ModelContainer {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        return try ModelContainer(
            for: DownloadedAlbum.self,
            DownloadedChapter.self,
            ReadingHistoryEntry.self,
            configurations: config
        )
    }

    private func makeApiEnvironment(
        handler: @escaping Stage5MockTransport.Handler
    ) -> (client: JMApiClient, domainManager: JMDomainManager, transport: Stage5MockTransport) {
        let suiteName = "test.JMStage5FeatureTests.domain.\(UUID().uuidString)"
        addTeardownBlock {
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }

        let transport = Stage5MockTransport(handler: handler)
        let domainManager = JMDomainManager(
            transport: transport,
            userDefaultsSuiteName: suiteName
        )
        let ts = fixedTimestamp
        let client = JMApiClient(
            domainManager: domainManager,
            transport: transport,
            appVersion: JMConstants.appVersion,
            timestampProvider: { ts }
        )
        return (client, domainManager, transport)
    }

    private static func makeEncryptedEnvelope(
        jsonObject: Any,
        timestamp: Int
    ) throws -> Data {
        let plainData = try JSONSerialization.data(withJSONObject: jsonObject)
        let keyData = Data(JMCrypto.md5Hex("\(timestamp)\(JMConstants.appDataSecret)").utf8)
        let encrypted = try JMCrypto.encryptAES256ECB(data: plainData, key: keyData)
        let envelope: [String: Any] = [
            "code": 200,
            "data": encrypted.base64EncodedString()
        ]
        return try JSONSerialization.data(withJSONObject: envelope)
    }

    // MARK: - 1. BookshelfViewModel Filter Contract

    @MainActor
    func testBookshelfFilterCasesAndCompletedOnlyAllFilter() throws {
        XCTAssertEqual(BookshelfFilter.allCases, [.all, .downloading, .favorite])
        XCTAssertEqual(BookshelfFilter.all.displayTitle, "全部")
        XCTAssertEqual(BookshelfFilter.downloading.displayTitle, "下载中")
        XCTAssertEqual(BookshelfFilter.favorite.displayTitle, "已收藏")

        let container = try makeInMemoryContainer()
        let context = container.mainContext

        let completedAlbum = DownloadedAlbum(
            albumId: "100001",
            title: "Completed Comic",
            sanitizedTitle: "Completed Comic",
            isFavorite: false
        )
        let completedCh1 = DownloadedChapter(
            albumId: "100001",
            chapterId: "100002",
            chapterTitle: "第1话",
            chapterOrder: 1,
            status: .completed,
            totalPages: 10,
            completedPages: 10,
            album: completedAlbum
        )
        completedAlbum.chapters = [completedCh1]

        let downloadingAlbum = DownloadedAlbum(
            albumId: "200001",
            title: "Downloading Comic",
            sanitizedTitle: "Downloading Comic",
            isFavorite: true
        )
        let downloadingCh1 = DownloadedChapter(
            albumId: "200001",
            chapterId: "200002",
            chapterTitle: "第1话",
            chapterOrder: 1,
            status: .completed,
            totalPages: 5,
            completedPages: 5,
            album: downloadingAlbum
        )
        let downloadingCh2 = DownloadedChapter(
            albumId: "200001",
            chapterId: "200003",
            chapterTitle: "第2话",
            chapterOrder: 2,
            status: .downloading,
            totalPages: 8,
            completedPages: 3,
            album: downloadingAlbum
        )
        downloadingAlbum.chapters = [downloadingCh1, downloadingCh2]

        let pausedAlbum = DownloadedAlbum(
            albumId: "300001",
            title: "Paused Comic",
            sanitizedTitle: "Paused Comic",
            isFavorite: false
        )
        let pausedCh1 = DownloadedChapter(
            albumId: "300001",
            chapterId: "300002",
            chapterTitle: "第1话",
            chapterOrder: 1,
            status: .paused,
            totalPages: 10,
            completedPages: 4,
            album: pausedAlbum
        )
        pausedAlbum.chapters = [pausedCh1]

        let partialFailureAlbum = DownloadedAlbum(
            albumId: "400001",
            title: "Partial Failure Comic",
            sanitizedTitle: "Partial Failure Comic",
            isFavorite: false
        )
        let partialCh1 = DownloadedChapter(
            albumId: "400001",
            chapterId: "400002",
            chapterTitle: "第1话",
            chapterOrder: 1,
            status: .partialFailure,
            totalPages: 10,
            completedPages: 9,
            failedPageNumbers: [10],
            album: partialFailureAlbum
        )
        partialFailureAlbum.chapters = [partialCh1]

        let emptyFavoriteOnlyAlbum = DownloadedAlbum(
            albumId: "500001",
            title: "Favorite Without Downloads",
            sanitizedTitle: "Favorite Without Downloads",
            isFavorite: true
        )

        for album in [completedAlbum, downloadingAlbum, pausedAlbum, partialFailureAlbum, emptyFavoriteOnlyAlbum] {
            context.insert(album)
        }
        try context.save()

        let allAlbums = [completedAlbum, downloadingAlbum, pausedAlbum, partialFailureAlbum, emptyFavoriteOnlyAlbum]
        let viewModel = BookshelfViewModel(appState: AppState(userDefaults: makeIsolatedUserDefaults()))

        // .all must show ONLY completed downloaded albums and strictly exclude downloading/paused/partialFailure/empty.
        viewModel.selectedFilter = .all
        let allFiltered = viewModel.filteredAlbums(from: allAlbums)
        XCTAssertEqual(allFiltered.map(\.albumId), ["100001"])
        XCTAssertEqual(viewModel.count(for: .all, in: allAlbums), 1)

        // .downloading must include downloading, paused, and partialFailure albums.
        viewModel.selectedFilter = .downloading
        let downloadingFiltered = viewModel.filteredAlbums(from: allAlbums)
        XCTAssertEqual(Set(downloadingFiltered.map(\.albumId)), Set(["200001", "300001", "400001"]))
        XCTAssertEqual(viewModel.count(for: .downloading, in: allAlbums), 3)

        // .favorite must include favorited albums.
        viewModel.selectedFilter = .favorite
        let favoriteFiltered = viewModel.filteredAlbums(from: allAlbums)
        XCTAssertEqual(Set(favoriteFiltered.map(\.albumId)), Set(["200001", "500001"]))
        XCTAssertEqual(viewModel.count(for: .favorite, in: allAlbums), 2)
    }

    // MARK: - 2. Appearance Mode & AppState Persistence

    @MainActor
    func testAppearanceModeDefaultsAndPersistsToUserDefaults() {
        let defaults = makeIsolatedUserDefaults()
        let initialState = AppState(userDefaults: defaults)

        XCTAssertEqual(initialState.appearanceMode, .system)
        XCTAssertNil(initialState.appearanceMode.preferredColorScheme)
        XCTAssertEqual(initialState.appearanceMode.userInterfaceStyle, .unspecified)
        XCTAssertEqual(JMAppearanceMode.system.displayTitle, "跟随系统")
        XCTAssertEqual(JMAppearanceMode.light.displayTitle, "浅色模式")
        XCTAssertEqual(JMAppearanceMode.dark.displayTitle, "深色模式")

        initialState.appearanceMode = .dark
        XCTAssertEqual(defaults.string(forKey: AppState.appearanceModeDefaultsKey), "dark")
        XCTAssertEqual(initialState.appearanceMode.preferredColorScheme, .dark)
        XCTAssertEqual(initialState.appearanceMode.userInterfaceStyle, .dark)

        let restoredDark = AppState(userDefaults: defaults)
        XCTAssertEqual(restoredDark.appearanceMode, .dark)

        restoredDark.appearanceMode = .light
        XCTAssertEqual(defaults.string(forKey: AppState.appearanceModeDefaultsKey), "light")
        XCTAssertEqual(restoredDark.appearanceMode.preferredColorScheme, .light)
        XCTAssertEqual(restoredDark.appearanceMode.userInterfaceStyle, .light)

        let restoredLight = AppState(userDefaults: defaults)
        XCTAssertEqual(restoredLight.appearanceMode, .light)

        restoredLight.appearanceMode = .system
        XCTAssertEqual(defaults.string(forKey: AppState.appearanceModeDefaultsKey), "system")
        XCTAssertNil(restoredLight.appearanceMode.preferredColorScheme)
        restoredLight.applyAppearanceToWindows(forceDarkReader: true)
        restoredLight.applyAppearanceToWindows(forceDarkReader: false)
    }

    // MARK: - 3. Auth, Cloud Favorites, Cloud History & 401 Auto Re-Login

    func testApiClientLoginFavoritesToggleAndWatchHistoryContracts() async throws {
        let ts = fixedTimestamp
        let env = makeApiEnvironment { request, _ in
            switch (request.method, request.path) {
            case ("POST", "/login"):
                // Must omit stale Authorization and stale AVS cookie, while preserving non-AVS cookies.
                XCTAssertNil(request.header("Authorization"))
                let cookieHeader = request.header("Cookie") ?? ""
                XCTAssertFalse(cookieHeader.contains("AVS="))
                XCTAssertTrue(cookieHeader.contains("cf_clearance=cf_ok"))
                XCTAssertEqual(request.header("Content-Type"), "application/x-www-form-urlencoded; charset=utf-8")
                XCTAssertTrue(request.bodyString.contains("username=user%2B1"))
                XCTAssertTrue(request.bodyString.contains("password=pass%2Bword"))

                let payload: [String: Any] = [
                    "uid": 900123,
                    "username": "user+1",
                    "email": "user@example.com",
                    "photo": "avatar_900123.jpg",
                    "is_vip": true,
                    "coin": 120,
                    "exp": 450,
                    "nextLevelExp": 1000,
                    "level": 5,
                    "level_name": "老司機",
                    "gender": "M",
                    "album_favorites": 18,
                    "album_favorites_max": 200,
                    "jwttoken": "jwt_fresh_123"
                ]
                return Stage5MockResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts),
                    headers: ["Set-Cookie": "AVS=avs_fresh_456; path=/; HttpOnly"]
                )

            case ("GET", "/favorite"):
                XCTAssertEqual(request.header("Authorization"), "Bearer jwt_fresh_123")
                XCTAssertTrue((request.header("Cookie") ?? "").contains("AVS=avs_fresh_456"))
                XCTAssertEqual(request.queryItems["page"], "1")
                XCTAssertEqual(request.queryItems["folder_id"], "12")
                XCTAssertEqual(request.queryItems["o"], JMFavoriteSortOrder.updateTime.rawValue)

                let payload: [String: Any] = [
                    "list": [
                        [
                            "id": "421926",
                            "name": "Favorite Album 1",
                            "author": "Author A",
                            "tags": ["全彩", "中文"]
                        ]
                    ],
                    "folder_list": [
                        ["FID": "12", "name": "精选"]
                    ],
                    "total": "25",
                    "count": "20",
                    "page": 1
                ]
                return Stage5MockResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts)
                )

            case ("POST", "/favorite"):
                XCTAssertEqual(request.header("Authorization"), "Bearer jwt_fresh_123")
                XCTAssertTrue((request.header("Cookie") ?? "").contains("AVS=avs_fresh_456"))
                XCTAssertTrue(request.bodyString.contains("aid=421926"))

                let payload: [String: Any] = [
                    "status": "ok",
                    "type": "add",
                    "msg": "收藏成功"
                ]
                return Stage5MockResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts)
                )

            case ("GET", "/watch_list"):
                XCTAssertEqual(request.header("Authorization"), "Bearer jwt_fresh_123")
                XCTAssertTrue((request.header("Cookie") ?? "").contains("AVS=avs_fresh_456"))
                if request.queryItems["page"] == "1" {
                    let objectPayload: [String: Any] = [
                        "list": [
                            ["id": "555001", "name": "History Object Item", "author": "Author H"]
                        ],
                        "total": "30",
                        "page": 1
                    ]
                    return Stage5MockResponse(
                        statusCode: 200,
                        data: try Self.makeEncryptedEnvelope(jsonObject: objectPayload, timestamp: ts)
                    )
                } else {
                    let bareArrayPayload: [[String: Any]] = [
                        ["id": "555002", "name": "History Bare Item", "author": "Author B"]
                    ]
                    return Stage5MockResponse(
                        statusCode: 200,
                        data: try Self.makeEncryptedEnvelope(jsonObject: bareArrayPayload, timestamp: ts)
                    )
                }

            default:
                XCTFail("Unexpected request: \(request.method) \(request.path)")
                return Stage5MockResponse(statusCode: 404, data: Data())
            }
        }

        // Seed stale credentials to prove POST /login strips stale Authorization & AVS.
        await env.client.updateAuthSession(
            jwtToken: "stale_jwt_should_not_be_sent",
            avs: "stale_avs_should_not_be_sent",
            cookies: ["cf_clearance": "cf_ok"]
        )

        let profile = try await env.client.login(username: "user+1", password: "pass+word")
        XCTAssertEqual(profile.uid, "900123")
        XCTAssertEqual(profile.username, "user+1")
        XCTAssertTrue(profile.isVip)
        XCTAssertEqual(profile.coin, 120)
        XCTAssertEqual(profile.level, 5)
        XCTAssertEqual(profile.levelName, "老司機")
        XCTAssertEqual(profile.albumFavorites, 18)
        XCTAssertEqual(profile.albumFavoritesMax, 200)
        XCTAssertEqual(profile.jwtToken, "jwt_fresh_123")
        XCTAssertEqual(profile.sessionId, "avs_fresh_456")

        let authSnap = await env.client.authSnapshot()
        XCTAssertEqual(authSnap.jwtToken, "jwt_fresh_123")
        XCTAssertEqual(authSnap.avs, "avs_fresh_456")

        let favoritesPage = try await env.client.fetchFavorites(page: 1, folderId: "12", orderBy: .updateTime)
        XCTAssertEqual(favoritesPage.items.map(\.id), ["421926"])
        XCTAssertEqual(favoritesPage.folders, [JMFavoriteFolder(id: "12", name: "精选")])
        XCTAssertEqual(favoritesPage.total, 25)
        XCTAssertTrue(favoritesPage.hasMore)

        let toggleResult = try await env.client.toggleCloudFavorite(albumId: "JM421926")
        XCTAssertTrue(toggleResult.isSuccess)
        XCTAssertEqual(toggleResult.action, .added)
        XCTAssertEqual(toggleResult.message, "收藏成功")

        let historyObj = try await env.client.fetchWatchHistory(page: 1)
        XCTAssertEqual(historyObj.items.map(\.id), ["555001"])
        XCTAssertEqual(historyObj.total, 30)
        XCTAssertEqual(historyObj.page, 1)

        let historyBare = try await env.client.fetchWatchHistory(page: 2)
        XCTAssertEqual(historyBare.items.map(\.id), ["555002"])
        XCTAssertEqual(historyBare.total, 1)
        XCTAssertEqual(historyBare.page, 2)
    }

    @MainActor
    func testAppStatePerformAuthenticatedAutoReloginOn401AndClearsWithoutSavedPassword() async throws {
        let ts = fixedTimestamp
        let tempDir = try makeIsolatedTempDirectory()
        let accountStore = JMAccountStore(
            serviceName: "test.JMStage5FeatureTests.account.\(UUID().uuidString)",
            fallbackDirectoryURL: tempDir
        )
        let defaults = makeIsolatedUserDefaults()
        let appState = AppState(userDefaults: defaults)

        let loginAttemptBox = Stage5AtomicCounter()
        let favoriteAttemptBox = Stage5AtomicCounter()

        let env = makeApiEnvironment { request, _ in
            switch (request.method, request.path) {
            case ("POST", "/login"):
                let loginIndex = loginAttemptBox.next()
                let token = loginIndex == 0 ? "jwt_initial" : "jwt_relogged"
                let avs = loginIndex == 0 ? "avs_initial" : "avs_relogged"
                let payload: [String: Any] = [
                    "uid": "777",
                    "username": "autoUser",
                    "level": 3,
                    "jwttoken": token
                ]
                return Stage5MockResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts),
                    headers: ["Set-Cookie": "AVS=\(avs); path=/"]
                )

            case ("GET", "/favorite"):
                let callNum = favoriteAttemptBox.next()
                if callNum == 0 {
                    // First call simulates expired session -> HTTP 401.
                    XCTAssertEqual(request.header("Authorization"), "Bearer jwt_initial")
                    return Stage5MockResponse(
                        statusCode: 401,
                        data: Data("{\"code\":401,\"errorMsg\":\"請先登入會員\"}".utf8)
                    )
                }
                // Retried call must carry the refreshed JWT & AVS cookie.
                XCTAssertEqual(request.header("Authorization"), "Bearer jwt_relogged")
                XCTAssertTrue((request.header("Cookie") ?? "").contains("AVS=avs_relogged"))
                let payload: [String: Any] = [
                    "list": [["id": "888001", "name": "Recovered Favorite"]],
                    "folder_list": [],
                    "total": 1,
                    "count": 1,
                    "page": 1
                ]
                return Stage5MockResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts)
                )

            case ("POST", "/logout"):
                return Stage5MockResponse(statusCode: 200, data: Data("{}".utf8))

            default:
                return Stage5MockResponse(statusCode: 404, data: Data())
            }
        }

        // 1. Login with rememberPassword = true -> saved to JMAccountStore.
        let initialUser = try await appState.login(
            username: "autoUser",
            password: "secret_password",
            rememberPassword: true,
            apiClient: env.client,
            accountStore: accountStore
        )
        XCTAssertTrue(appState.isLoggedIn)
        XCTAssertEqual(initialUser.jwtToken, "jwt_initial")
        XCTAssertEqual(accountStore.loadSession()?.savedPassword, "secret_password")

        // 2. performAuthenticated encounters 401, auto-relogins once, updates session, and retries successfully.
        let apiClient = env.client
        let recoveredPage = try await appState.performAuthenticated(
            apiClient: apiClient,
            accountStore: accountStore
        ) {
            try await apiClient.fetchFavorites(page: 1, folderId: "0", orderBy: .favoriteTime)
        }

        XCTAssertEqual(recoveredPage.items.map(\.id), ["888001"])
        XCTAssertTrue(appState.isLoggedIn)
        XCTAssertEqual(appState.currentUser?.jwtToken, "jwt_relogged")
        XCTAssertEqual(accountStore.loadSession()?.jwtToken, "jwt_relogged")
        XCTAssertEqual(accountStore.loadSession()?.avsCookie, "avs_relogged")
        XCTAssertEqual(loginAttemptBox.current(), 2)
        XCTAssertEqual(favoriteAttemptBox.current(), 2)

        // 3. Logout clears session store and in-memory state.
        await appState.logout(apiClient: apiClient, accountStore: accountStore)
        XCTAssertFalse(appState.isLoggedIn)
        XCTAssertNil(appState.currentUser)
        XCTAssertNil(accountStore.loadSession())

        // 4. Without saved password, a 401 clears currentUser and rethrows without re-login.
        _ = try await appState.login(
            username: "autoUser",
            password: "secret_password",
            rememberPassword: false,
            apiClient: apiClient,
            accountStore: accountStore
        )
        XCTAssertNil(accountStore.loadSession()?.savedPassword)

        await env.transport.setHandler { request, _ in
            if request.path == "/favorite" {
                return Stage5MockResponse(
                    statusCode: 401,
                    data: Data("{\"code\":401,\"errorMsg\":\"Token expired\"}".utf8)
                )
            }
            XCTFail("Should not attempt /login without savedPassword")
            return Stage5MockResponse(statusCode: 500, data: Data())
        }

        do {
            _ = try await appState.performAuthenticated(
                apiClient: apiClient,
                accountStore: accountStore
            ) {
                try await apiClient.fetchFavorites(page: 1, folderId: "0", orderBy: .favoriteTime)
            }
            XCTFail("Expected 401 error to be rethrown")
        } catch let error as JMApiError {
            XCTAssertEqual(error, .apiError(code: 401, message: "Token expired"))
        }
        XCTAssertNil(appState.currentUser)
        XCTAssertFalse(appState.isLoggedIn)
    }

    // MARK: - 4. ReadingHistoryEntry Persistence & Reader Resume

    @MainActor
    func testReadingHistoryUpsertPreservesPageAndResumesInComicReaderViewModel() async throws {
        let container = try makeInMemoryContainer()
        let appState = AppState(userDefaults: makeIsolatedUserDefaults())
        appState.attachModelContext(container.mainContext)

        let chapters = [
            JMChapterSummary(id: "700001", sort: 1, name: "第1话"),
            JMChapterSummary(id: "700002", sort: 2, name: "第2话")
        ]

        // 1. Record reading progress at page 4 (0-indexed).
        appState.recordReadingProgress(
            albumId: "JM700000",
            albumTitle: "Resume Comic",
            chapterId: "700001",
            chapterTitle: "第1话",
            chapterSort: 1,
            pageIndex: 4,
            totalPages: 12,
            chapters: chapters
        )

        let firstEntry = try XCTUnwrap(appState.historyEntry(forAlbumId: "700000"))
        XCTAssertEqual(firstEntry.albumId, "700000")
        XCTAssertEqual(firstEntry.lastChapterId, "700001")
        XCTAssertEqual(firstEntry.lastChapterSort, 1)
        XCTAssertEqual(firstEntry.lastPageIndex, 4)
        XCTAssertEqual(firstEntry.totalPages, 12)
        XCTAssertEqual(firstEntry.decodedChapters, chapters)

        // 2. recordAlbumVisit must update metadata while preserving lastChapterId & lastPageIndex.
        let updatedDetail = JMAlbumDetail(
            id: "700000",
            name: "Resume Comic Updated",
            authors: ["Author Z"],
            tags: ["纯爱", "全彩"],
            chapters: chapters
        )
        appState.recordAlbumVisit(detail: updatedDetail)

        let preservedEntry = try XCTUnwrap(appState.historyEntry(forAlbumId: "700000"))
        XCTAssertEqual(preservedEntry.title, "Resume Comic Updated")
        XCTAssertEqual(preservedEntry.author, "Author Z")
        XCTAssertEqual(preservedEntry.tags, ["纯爱", "全彩"])
        XCTAssertEqual(preservedEntry.lastChapterId, "700001")
        XCTAssertEqual(preservedEntry.lastPageIndex, 4)

        // 3. ComicReaderViewModel resumes at initialPageIndex = 4 and resets to 0 when switching chapters.
        let docsURL = try makeIsolatedTempDirectory()
        let ch1Dir = try XCTUnwrap(
            JMOfflineLocator.chapterDirectoryURL(
                albumId: "700000",
                albumTitle: "Resume Comic Updated",
                chapterSort: 1,
                photoId: "700001",
                documentsURL: docsURL
            )
        )
        let ch2Dir = try XCTUnwrap(
            JMOfflineLocator.chapterDirectoryURL(
                albumId: "700000",
                albumTitle: "Resume Comic Updated",
                chapterSort: 2,
                photoId: "700002",
                documentsURL: docsURL
            )
        )
        try FileManager.default.createDirectory(at: ch1Dir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: ch2Dir, withIntermediateDirectories: true)
        let dummyJPEG = Data([0xFF, 0xD8, 0xFF, 0xE0, 0xFF, 0xD9])
        for index in 1...8 {
            try dummyJPEG.write(to: ch1Dir.appendingPathComponent(String(format: "%05d.jpg", index)))
        }
        for index in 1...4 {
            try dummyJPEG.write(to: ch2Dir.appendingPathComponent(String(format: "%05d.jpg", index)))
        }

        let resumeContext = JMReaderContext(
            albumId: "700000",
            albumTitle: "Resume Comic Updated",
            chapterId: "700001",
            chapterTitle: "第1话",
            chapterSort: 1,
            chapters: chapters,
            initialPageIndex: preservedEntry.lastPageIndex
        )
        let readerVM = ComicReaderViewModel(
            appState: appState,
            context: resumeContext,
            documentsURL: docsURL
        )

        await readerVM.loadChapter()
        XCTAssertEqual(readerVM.totalPages, 8)
        XCTAssertEqual(readerVM.currentPageIndex, 4)

        readerVM.onPageVisible(6)
        let afterScrollEntry = try XCTUnwrap(appState.historyEntry(forAlbumId: "700000"))
        XCTAssertEqual(afterScrollEntry.lastPageIndex, 6)
        XCTAssertEqual(afterScrollEntry.totalPages, 8)

        // Switching to next chapter must start at page 0, NOT pendingInitialPageIndex.
        readerVM.switchToChapter(chapters[1])
        for _ in 0..<80 {
            if !readerVM.isLoadingChapter && readerVM.totalPages == 4 && appState.historyEntry(forAlbumId: "700000")?.lastChapterId == "700002" {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(readerVM.currentChapterId, "700002")
        XCTAssertEqual(readerVM.totalPages, 4)
        XCTAssertEqual(readerVM.currentPageIndex, 0)

        let ch2Entry = try XCTUnwrap(appState.historyEntry(forAlbumId: "700000"))
        XCTAssertEqual(ch2Entry.lastChapterId, "700002")
        XCTAssertEqual(ch2Entry.lastPageIndex, 0)

        // 4. Delete single entry & clear all history.
        appState.recordReadingProgress(
            albumId: "700009",
            albumTitle: "Another Comic",
            chapterId: "700010",
            chapterTitle: "第1话",
            chapterSort: 1,
            pageIndex: 1,
            totalPages: 5,
            chapters: []
        )
        XCTAssertNotNil(appState.historyEntry(forAlbumId: "700009"))

        appState.deleteHistoryEntry(albumId: "700000")
        XCTAssertNil(appState.historyEntry(forAlbumId: "700000"))
        XCTAssertNotNil(appState.historyEntry(forAlbumId: "700009"))

        appState.clearAllReadingHistory()
        XCTAssertNil(appState.historyEntry(forAlbumId: "700009"))
    }

    @MainActor
    func testAlbumDetailRecordsVisitSyncsCloudFavoriteAndRestoresSession() async throws {
        let ts = fixedTimestamp
        let tempDir = try makeIsolatedTempDirectory()
        let accountStore = JMAccountStore(
            serviceName: "test.JMStage5FeatureTests.restore.\(UUID().uuidString)",
            fallbackDirectoryURL: tempDir
        )
        let container = try makeInMemoryContainer()
        let defaults = makeIsolatedUserDefaults()
        let appState = AppState(userDefaults: defaults)
        appState.attachModelContext(container.mainContext)

        let env = makeApiEnvironment { request, _ in
            switch (request.method, request.path) {
            case ("GET", "/user_profile"):
                XCTAssertEqual(request.header("Authorization"), "Bearer saved_jwt")
                let payload: [String: Any] = [
                    "uid": "505",
                    "username": "restoredUser",
                    "level": 4,
                    "coin": 50,
                    "album_favorites": 7,
                    "album_favorites_max": 100
                ]
                return Stage5MockResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts)
                )

            case ("GET", "/album"):
                let payload: [String: Any] = [
                    "id": 919191,
                    "name": "Cloud Fav Album",
                    "author": ["Author Cloud"],
                    "series": [["id": "919192", "name": "第1话", "sort": 1]],
                    "series_id": "0",
                    "total_photos": "12",
                    "comment_total": "0",
                    "tags": ["全彩"],
                    "works": [],
                    "actors": [],
                    "related_list": [],
                    "liked": false,
                    "is_favorite": true
                ]
                return Stage5MockResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts)
                )

            case ("POST", "/favorite"):
                XCTAssertTrue(request.bodyString.contains("aid=919191"))
                let payload: [String: Any] = [
                    "status": "ok",
                    "type": "remove",
                    "msg": "已取消收藏"
                ]
                return Stage5MockResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts)
                )

            default:
                return Stage5MockResponse(statusCode: 404, data: Data())
            }
        }

        let seedProfile = JMUserProfile(uid: "505", username: "restoredUser", jwtToken: "saved_jwt", sessionId: "saved_avs")
        try accountStore.saveSession(
            JMAccountSessionRecord(
                profile: seedProfile,
                username: "restoredUser",
                savedPassword: nil,
                jwtToken: "saved_jwt",
                avsCookie: "saved_avs",
                sessionCookies: ["AVS": "saved_avs"]
            )
        )

        await appState.restoreAccountSessionIfAvailable(apiClient: env.client, accountStore: accountStore)
        XCTAssertTrue(appState.isLoggedIn)
        XCTAssertEqual(appState.currentUser?.coin, 50)
        XCTAssertEqual(appState.currentUser?.albumFavorites, 7)

        let detailVM = AlbumDetailViewModel(
            albumId: "919191",
            appState: appState,
            apiClient: env.client,
            documentsURL: tempDir
        )
        await detailVM.load()

        XCTAssertEqual(detailVM.detail?.id, "919191")
        XCTAssertTrue(detailVM.isFavorite)

        let visitEntry = try XCTUnwrap(appState.historyEntry(forAlbumId: "919191"))
        XCTAssertEqual(visitEntry.title, "Cloud Fav Album")
        XCTAssertEqual(visitEntry.decodedChapters.map(\.id), ["919192"])

        await detailVM.toggleFavorite()
        XCTAssertFalse(detailVM.isFavorite)
        XCTAssertEqual(detailVM.toastMessage, "已取消云端收藏")
    }

    // MARK: - 5. Root Tab Bar Reduction & Pale-Orange Accent Token

    @MainActor
    func testRootTabCasesExcludeBookshelfWhileRouteStillNavigatesToBookshelf() {
        XCTAssertEqual(JMRootTab.allCases, [.home, .account, .settings])
        XCTAssertEqual(JMRootTab.allCases.map(\.title), ["首页", "我的", "设置"])

        let appState = AppState(userDefaults: makeIsolatedUserDefaults())
        XCTAssertEqual(appState.selectedRootTab, .home)
        XCTAssertTrue(appState.navigationPath.isEmpty)

        appState.navigate(to: .bookshelf)
        XCTAssertEqual(appState.navigationPath, [.bookshelf])
    }

    @MainActor
    func testAppStateShouldShowRootTabBarAcrossSearchAndNavigationStates() {
        let appState = AppState(userDefaults: makeIsolatedUserDefaults())

        // Idle Home at root shows the tab bar.
        XCTAssertEqual(appState.selectedRootTab, .home)
        XCTAssertFalse(appState.isHomeShowingSearchResults)
        XCTAssertTrue(appState.navigationPath.isEmpty)
        XCTAssertTrue(appState.shouldShowRootTabBar)

        // Active inline search results on Home hides the tab bar.
        appState.isHomeShowingSearchResults = true
        XCTAssertFalse(appState.shouldShowRootTabBar)

        // Switching to Account or Settings shows the tab bar even if search flag is still set.
        appState.selectedRootTab = .account
        XCTAssertTrue(appState.shouldShowRootTabBar)

        appState.selectedRootTab = .settings
        XCTAssertTrue(appState.shouldShowRootTabBar)

        // Non-empty navigationPath hides the tab bar regardless of tab.
        appState.navigate(to: .favorites)
        XCTAssertFalse(appState.shouldShowRootTabBar)

        // Tag/author jump via openHomeSearch pops to root Home and hides the tab bar immediately.
        appState.isHomeShowingSearchResults = false
        appState.openHomeSearch(query: "纯爱", sort: .latest)
        XCTAssertEqual(appState.selectedRootTab, .home)
        XCTAssertTrue(appState.navigationPath.isEmpty)
        XCTAssertTrue(appState.isHomeShowingSearchResults)
        XCTAssertFalse(appState.shouldShowRootTabBar)

        // Returning from search results back to idle Home restores the tab bar.
        appState.isHomeShowingSearchResults = false
        XCTAssertTrue(appState.shouldShowRootTabBar)

        // Pushing onto navigationPath from idle Home hides the tab bar.
        appState.navigate(to: .album(id: "421926", summary: nil))
        XCTAssertFalse(appState.shouldShowRootTabBar)
    }

    @MainActor
    func testDesignTokensAccentResolvesToPaleOrangeInLightAndDarkTraitCollections() {
        let baseAccent = UIColor(JMDesignTokens.accent)

        for style in [UIUserInterfaceStyle.light, .dark] {
            let traits = UITraitCollection(userInterfaceStyle: style)
            let resolved = baseAccent.resolvedColor(with: traits)

            var red: CGFloat = 0
            var green: CGFloat = 0
            var blue: CGFloat = 0
            var alpha: CGFloat = 0
            XCTAssertTrue(resolved.getRed(&red, green: &green, blue: &blue, alpha: &alpha))

            XCTAssertGreaterThan(red, 0.85)
            XCTAssertGreaterThan(green, 0.45)
            XCTAssertGreaterThan(blue, 0.20)
            XCTAssertGreaterThan(red, green)
            XCTAssertGreaterThan(green, blue)
            XCTAssertEqual(alpha, 1.0, accuracy: 0.001)
        }
    }

    // MARK: - 6. Home Search Routing, Draggable Tab Bar Math & Compiled App Icon

    @MainActor
    func testAppStateOpenHomeSearchRoutesHomeAndFeedsSearchViewModel() async throws {
        let ts = fixedTimestamp
        let appState = AppState(userDefaults: makeIsolatedUserDefaults())
        appState.selectedRootTab = .settings
        appState.navigate(to: .favorites)

        appState.openHomeSearch(query: "  \n\t ", sort: .views)
        XCTAssertNil(appState.pendingHomeSearchRequest)
        XCTAssertEqual(appState.selectedRootTab, .settings)
        XCTAssertEqual(appState.navigationPath, [.favorites])

        appState.openHomeSearch(query: "  纯爱  ", sort: .views, allowDirectRedirect: false)
        XCTAssertEqual(appState.selectedRootTab, .home)
        XCTAssertTrue(appState.navigationPath.isEmpty)

        let request = try XCTUnwrap(appState.consumePendingHomeSearchRequest())
        XCTAssertEqual(request.query, "纯爱")
        XCTAssertEqual(request.sort, .views)
        XCTAssertFalse(request.allowDirectRedirect)
        XCTAssertNil(appState.consumePendingHomeSearchRequest())

        let env = makeApiEnvironment { request, _ in
            XCTAssertEqual(request.path, "/search")
            let q = request.queryItems["search_query"] ?? ""
            let payload: [String: Any] = [
                "search_query": q,
                "total": 1,
                "content": [
                    [
                        "id": q == "纯爱" ? "111222" : "333444",
                        "author": "Author S",
                        "description": "",
                        "name": "Result \(q)",
                        "image": "",
                        "tags": [q]
                    ]
                ]
            ]
            return Stage5MockResponse(
                statusCode: 200,
                data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts)
            )
        }

        let searchVM = SearchViewModel(apiClient: env.client, userDefaults: makeIsolatedUserDefaults())
        searchVM.applyExternalSearch(
            query: request.query,
            sort: request.sort,
            allowDirectRedirect: request.allowDirectRedirect
        )

        for _ in 0..<80 {
            if !searchVM.isLoading && searchVM.hasSearched {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }

        XCTAssertFalse(searchVM.isLoading)
        XCTAssertTrue(searchVM.hasSearched)
        XCTAssertEqual(searchVM.query, "纯爱")
        XCTAssertEqual(searchVM.selectedSort, .views)
        XCTAssertEqual(searchVM.items.map(\.id), ["111222"])
        XCTAssertEqual(searchVM.recentQueries, ["纯爱"])

        searchVM.applyExternalSearch(query: "全彩", sort: .latest)
        for _ in 0..<80 {
            if !searchVM.isLoading && searchVM.items.first?.id == "333444" {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }

        XCTAssertEqual(searchVM.recentQueries, ["全彩", "纯爱"])

        searchVM.removeRecentQuery("纯爱")
        XCTAssertEqual(searchVM.recentQueries, ["全彩"])

        searchVM.clearRecentQueries()
        XCTAssertTrue(searchVM.recentQueries.isEmpty)

        searchVM.applyExternalSearch(query: "   ", sort: .latest)
        XCTAssertTrue(searchVM.query.isEmpty)
        XCTAssertFalse(searchVM.hasSearched)
    }

    func testTabBarDragMathTracksOffsetAndMapsSlots() {
        XCTAssertEqual(JMTabBarDragMath.slotWidth(totalWidth: 300, tabCount: 3), 100, accuracy: 0.001)
        XCTAssertEqual(JMTabBarDragMath.slotWidth(totalWidth: 300, tabCount: 0), 0, accuracy: 0.001)

        XCTAssertEqual(JMTabBarDragMath.clampedPillOffset(rawX: 0, maxX: 200), 0, accuracy: 0.001)
        XCTAssertEqual(JMTabBarDragMath.clampedPillOffset(rawX: 75, maxX: 200), 75, accuracy: 0.001)
        XCTAssertEqual(JMTabBarDragMath.clampedPillOffset(rawX: 200, maxX: 200), 200, accuracy: 0.001)
        XCTAssertEqual(JMTabBarDragMath.clampedPillOffset(rawX: -20, maxX: 200, overscroll: 12), -4, accuracy: 0.001)
        XCTAssertEqual(JMTabBarDragMath.clampedPillOffset(rawX: -120, maxX: 200, overscroll: 12), -12, accuracy: 0.001)
        XCTAssertEqual(JMTabBarDragMath.clampedPillOffset(rawX: 230, maxX: 200, overscroll: 12), 206, accuracy: 0.001)
        XCTAssertEqual(JMTabBarDragMath.clampedPillOffset(rawX: 350, maxX: 200, overscroll: 12), 212, accuracy: 0.001)

        XCTAssertEqual(JMTabBarDragMath.tabIndex(forPillX: -12, slotWidth: 100, tabCount: 3), 0)
        XCTAssertEqual(JMTabBarDragMath.tabIndex(forPillX: 0, slotWidth: 100, tabCount: 3), 0)
        XCTAssertEqual(JMTabBarDragMath.tabIndex(forPillX: 49, slotWidth: 100, tabCount: 3), 0)
        XCTAssertEqual(JMTabBarDragMath.tabIndex(forPillX: 51, slotWidth: 100, tabCount: 3), 1)
        XCTAssertEqual(JMTabBarDragMath.tabIndex(forPillX: 100, slotWidth: 100, tabCount: 3), 1)
        XCTAssertEqual(JMTabBarDragMath.tabIndex(forPillX: 149, slotWidth: 100, tabCount: 3), 1)
        XCTAssertEqual(JMTabBarDragMath.tabIndex(forPillX: 151, slotWidth: 100, tabCount: 3), 2)
        XCTAssertEqual(JMTabBarDragMath.tabIndex(forPillX: 200, slotWidth: 100, tabCount: 3), 2)
        XCTAssertEqual(JMTabBarDragMath.tabIndex(forPillX: 212, slotWidth: 100, tabCount: 3), 2)
    }

    func testMainBundleDeclaresCompiledAppIcon() throws {
        let info = try XCTUnwrap(Bundle.main.infoDictionary)
        let bundleIcons = try XCTUnwrap(info["CFBundleIcons"] as? [String: Any])
        let primaryIcon = try XCTUnwrap(bundleIcons["CFBundlePrimaryIcon"] as? [String: Any])
        XCTAssertEqual(primaryIcon["CFBundleIconName"] as? String, "AppIcon")
        let iconFiles = try XCTUnwrap(primaryIcon["CFBundleIconFiles"] as? [String])
        XCTAssertFalse(iconFiles.isEmpty)
    }

    // MARK: - 7. Daily Account Check-In

    func testDailyCheckInInfoDecodesLiveSchemaAndTodayStatus() throws {
        let json = """
        {
          "daily_id": 74,
          "three_days_coin": "30",
          "three_days_exp": "30",
          "seven_days_coin": "500",
          "seven_days_exp": "500",
          "event_name": "11月-兔兔萬歲",
          "background_pc": "/media/logo/pc/bg_pc.jpg",
          "background_phone": "/media/logo/phone/bg_phone.jpg",
          "currentProgress": "42.86%",
          "record": [
            [
              {"date": "01", "signed": false, "bonus": true},
              {"date": "12", "signed": true, "bonus": false}
            ],
            [
              {"date": "29", "signed": false, "bonus": true},
              {"date": "30", "signed": null, "bonus": false}
            ]
          ],
          "makeup_used": 0,
          "makeup_limit": 5,
          "makeup_available": true
        }
        """

        let info = try JSONDecoder().decode(JMDailyCheckInInfo.self, from: Data(json.utf8))
        XCTAssertEqual(info.dailyId, "74")
        XCTAssertEqual(info.eventName, "11月-兔兔萬歲")
        XCTAssertEqual(info.threeDaysCoin, 30)
        XCTAssertEqual(info.threeDaysExp, 30)
        XCTAssertEqual(info.sevenDaysCoin, 500)
        XCTAssertEqual(info.sevenDaysExp, 500)
        XCTAssertEqual(info.progressFraction, 0.4286, accuracy: 0.0001)
        XCTAssertEqual(info.allDays.count, 4)
        XCTAssertEqual(info.signedDaysCount, 1)
        XCTAssertEqual(info.missedDaysCount, 2)
        XCTAssertEqual(info.allDays.last?.signed, nil)
        XCTAssertTrue(info.makeupAvailable)

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = JMDailyCheckInInfo.serverTimeZone
        let day12 = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 12, hour: 12)))
        let day29 = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 29, hour: 12)))
        let day30 = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 30, hour: 12)))

        XCTAssertTrue(info.isTodayCheckedIn(referenceDate: day12))
        XCTAssertFalse(info.isTodayCheckedIn(referenceDate: day29))
        XCTAssertFalse(info.isTodayCheckedIn(referenceDate: day30))
    }

    func testApiClientDailyCheckInSupportsEncryptedMsgAlreadySignedAndArrayResponses() async throws {
        let ts = fixedTimestamp
        let chkStep = Stage5AtomicCounter()

        let env = makeApiEnvironment { request, _ in
            switch (request.method, request.path) {
            case ("GET", "/daily"):
                XCTAssertEqual(request.queryItems["user_id"], "900123")
                let payload: [String: Any] = [
                    "daily_id": 74,
                    "event_name": "11月-兔兔萬歲",
                    "three_days_coin": "30",
                    "three_days_exp": "30",
                    "seven_days_coin": "500",
                    "seven_days_exp": "500",
                    "currentProgress": "14.3%",
                    "record": [
                        [
                            ["date": "30", "signed": NSNull(), "bonus": false]
                        ]
                    ]
                ]
                return Stage5MockResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts)
                )

            case ("POST", "/daily_chk"):
                XCTAssertTrue(request.bodyString.contains("user_id=900123"))
                XCTAssertTrue(request.bodyString.contains("daily_id=74"))
                let step = chkStep.next()
                switch step {
                case 0:
                    return Stage5MockResponse(
                        statusCode: 200,
                        data: try Self.makeEncryptedEnvelope(jsonObject: ["msg": "Jcoin:10 EXP:10"], timestamp: ts)
                    )
                case 1:
                    return Stage5MockResponse(
                        statusCode: 200,
                        data: try Self.makeEncryptedEnvelope(jsonObject: ["msg": "今天已經簽到過了"], timestamp: ts)
                    )
                case 2:
                    return Stage5MockResponse(
                        statusCode: 200,
                        data: try Self.makeEncryptedEnvelope(jsonObject: ["msg": "今天已经签到过了"], timestamp: ts)
                    )
                case 3:
                    // Unencrypted empty array envelope (venera-jm v1.9.4 compatibility)
                    return Stage5MockResponse(
                        statusCode: 200,
                        data: Data(#"{"code":200,"data":[]}"#.utf8)
                    )
                default:
                    // Encrypted array response
                    return Stage5MockResponse(
                        statusCode: 200,
                        data: try Self.makeEncryptedEnvelope(jsonObject: [Any](), timestamp: ts)
                    )
                }

            default:
                XCTFail("Unexpected request: \(request.method) \(request.path)")
                return Stage5MockResponse(statusCode: 400, data: Data(#"{"error":"unexpected"}"#.utf8))
            }
        }

        await env.client.updateAuthSession(jwtToken: "jwt_ok", avs: "avs_ok")

        // 1. Auto-fetches /daily for daily_id=74, then checks in with reward msg.
        let r1 = try await env.client.performDailyCheckIn(userId: "900123")
        XCTAssertEqual(r1.outcome, .checkedIn)
        XCTAssertEqual(r1.message, "Jcoin:10 EXP:10")
        XCTAssertTrue(r1.confirmedByServerMessage)

        // 2. Traditional Chinese already-checked-in message.
        let r2 = try await env.client.performDailyCheckIn(userId: "900123", dailyId: "74")
        XCTAssertEqual(r2.outcome, .alreadyCheckedIn)
        XCTAssertTrue(r2.isAlreadyCheckedIn)

        // 3. Simplified Chinese already-checked-in message.
        let r3 = try await env.client.performDailyCheckIn(userId: "900123", dailyId: "74")
        XCTAssertEqual(r3.outcome, .alreadyCheckedIn)

        // 4. Unencrypted array envelope {"code":200,"data":[]}.
        let r4 = try await env.client.performDailyCheckIn(userId: "900123", dailyId: "74")
        XCTAssertEqual(r4.outcome, .checkedIn)
        XCTAssertEqual(r4.message, "签到成功")
        XCTAssertFalse(r4.confirmedByServerMessage)

        // 5. Encrypted array response [].
        let r5 = try await env.client.performDailyCheckIn(userId: "900123", dailyId: "74")
        XCTAssertEqual(r5.outcome, .checkedIn)
        XCTAssertFalse(r5.confirmedByServerMessage)
    }

    @MainActor
    func testAppStateDailyCheckInAutoReloginsRefreshesStatsAndClearsOnLogout() async throws {
        let ts = fixedTimestamp
        let defaults = makeIsolatedUserDefaults()
        let tempDir = try makeIsolatedTempDirectory()
        let accountStore = JMAccountStore(fallbackDirectoryURL: tempDir)
        let dailyChkAttempts = Stage5AtomicCounter()

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = JMDailyCheckInInfo.serverTimeZone
        let refDate = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 30, hour: 15)))

        let env = makeApiEnvironment { request, _ in
            switch (request.method, request.path) {
            case ("POST", "/login"):
                let payload: [String: Any] = [
                    "uid": "777001",
                    "username": "checkin_user",
                    "coin": 120,
                    "exp": 450,
                    "level": 5,
                    "jwttoken": "jwt_refreshed"
                ]
                return Stage5MockResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts),
                    headers: ["Set-Cookie": "AVS=avs_refreshed; path=/"]
                )

            case ("GET", "/daily"):
                let signedToday: Any = dailyChkAttempts.current() >= 2 ? true : NSNull()
                let payload: [String: Any] = [
                    "daily_id": 74,
                    "event_name": "11月-签到",
                    "currentProgress": signedToday is Bool ? "14.3%" : "0%",
                    "record": [
                        [
                            ["date": "30", "signed": signedToday, "bonus": false]
                        ]
                    ]
                ]
                return Stage5MockResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts)
                )

            case ("POST", "/daily_chk"):
                let attempt = dailyChkAttempts.next()
                if attempt == 0 {
                    return Stage5MockResponse(
                        statusCode: 401,
                        data: Data(#"{"code":401,"errorMsg":"請先登入會員"}"#.utf8)
                    )
                }
                return Stage5MockResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: ["msg": "Jcoin:10 EXP:10"], timestamp: ts)
                )

            case ("GET", "/user_profile"):
                let payload: [String: Any] = [
                    "uid": "777001",
                    "username": "checkin_user",
                    "coin": 130,
                    "exp": 460,
                    "level": 5
                ]
                return Stage5MockResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts)
                )

            case ("POST", "/logout"):
                return Stage5MockResponse(statusCode: 200, data: Data(#"{"code":200}"#.utf8))

            default:
                XCTFail("Unexpected request: \(request.method) \(request.path)")
                return Stage5MockResponse(statusCode: 400, data: Data(#"{"error":"unexpected"}"#.utf8))
            }
        }

        let appState = AppState(userDefaults: defaults)
        _ = try await appState.login(
            username: "checkin_user",
            password: "secret_password",
            rememberPassword: true,
            apiClient: env.client,
            accountStore: accountStore
        )

        XCTAssertFalse(appState.isTodayCheckedIn(referenceDate: refDate))

        let checkInResult = try await appState.performDailyCheckIn(
            apiClient: env.client,
            accountStore: accountStore,
            referenceDate: refDate
        )
        XCTAssertEqual(checkInResult.outcome, .checkedIn)
        XCTAssertEqual(checkInResult.message, "Jcoin:10 EXP:10")
        XCTAssertTrue(appState.isTodayCheckedIn(referenceDate: refDate))
        XCTAssertEqual(appState.dailyCheckInInfo?.dailyId, "74")
        XCTAssertEqual(appState.currentUser?.coin, 130)
        XCTAssertEqual(appState.currentUser?.exp, 460)

        await appState.logout(apiClient: env.client, accountStore: accountStore)
        XCTAssertNil(appState.dailyCheckInInfo)
        XCTAssertFalse(appState.isTodayCheckedIn(referenceDate: refDate))
    }

    // MARK: - 8. P0-1 Clipboard Toggle & Self-Copy Suppression

    @MainActor
    func testClipboardDetectionTogglePersistsAndSuppressesSelfCopiedAlbumId() {
        let defaults = makeIsolatedUserDefaults()
        let appState = AppState(userDefaults: defaults)

        XCTAssertTrue(appState.isClipboardDetectionEnabled)
        XCTAssertTrue(appState.isClipboardAutoSearchEnabled)
        appState.isClipboardAutoSearchEnabled = false

        appState.evaluateClipboardText("JM421926")
        XCTAssertEqual(appState.detectedClipboardAlbumId, "421926")

        // Turning off detection immediately clears active banner and persists.
        appState.isClipboardDetectionEnabled = false
        XCTAssertNil(appState.detectedClipboardAlbumId)
        XCTAssertEqual(defaults.object(forKey: AppState.clipboardDetectionEnabledDefaultsKey) as? Bool, false)

        appState.evaluateClipboardText("JM999888")
        XCTAssertNil(appState.detectedClipboardAlbumId)

        let restoredDisabled = AppState(userDefaults: defaults)
        XCTAssertFalse(restoredDisabled.isClipboardDetectionEnabled)
        XCTAssertFalse(restoredDisabled.isClipboardAutoSearchEnabled)
        restoredDisabled.evaluateClipboardText("JM999888")
        XCTAssertNil(restoredDisabled.detectedClipboardAlbumId)

        // Re-enabling restores detection, while registerSelfCopiedAlbumId suppresses self-copied IDs.
        restoredDisabled.isClipboardDetectionEnabled = true
        restoredDisabled.registerSelfCopiedAlbumId("421926", pasteboardChangeCount: 100)
        restoredDisabled.evaluateClipboardText("JM421926")
        XCTAssertNil(restoredDisabled.detectedClipboardAlbumId)
        restoredDisabled.evaluateClipboardText("421926")
        XCTAssertNil(restoredDisabled.detectedClipboardAlbumId)

        // A different external album ID is still detected normally.
        restoredDisabled.evaluateClipboardText("JM555666")
        XCTAssertEqual(restoredDisabled.detectedClipboardAlbumId, "555666")

        // Registering the currently-displayed ID as self-copied clears the banner immediately.
        restoredDisabled.registerSelfCopiedAlbumId("JM555666", pasteboardChangeCount: 101)
        XCTAssertNil(restoredDisabled.detectedClipboardAlbumId)

        // AlbumDetailViewModel.copyAlbumId() registers the copied ID with AppState so it never self-triggers.
        let detailVM = AlbumDetailViewModel(albumId: "333444", appState: restoredDisabled)
        detailVM.copyAlbumId()
        XCTAssertTrue(detailVM.copiedIdFeedback)
        XCTAssertEqual(detailVM.toastMessage, "已复制 JM333444")

        restoredDisabled.evaluateClipboardText("JM333444")
        XCTAssertNil(restoredDisabled.detectedClipboardAlbumId)

        restoredDisabled.evaluateClipboardText("JM777888")
        XCTAssertEqual(restoredDisabled.detectedClipboardAlbumId, "777888")
    }

    @MainActor
    func testClipboardAutoSearchSettingDefaultsTrueAndPersists() {
        let defaults = makeIsolatedUserDefaults()
        let appState = AppState(userDefaults: defaults)

        XCTAssertEqual(AppState.clipboardAutoSearchEnabledDefaultsKey, "jmreader.clipboard.auto_search_enabled")
        XCTAssertTrue(appState.isClipboardAutoSearchEnabled)

        appState.isClipboardAutoSearchEnabled = false
        XCTAssertEqual(defaults.object(forKey: AppState.clipboardAutoSearchEnabledDefaultsKey) as? Bool, false)

        let restoredDisabled = AppState(userDefaults: defaults)
        XCTAssertFalse(restoredDisabled.isClipboardAutoSearchEnabled)

        restoredDisabled.isClipboardAutoSearchEnabled = true
        XCTAssertEqual(defaults.object(forKey: AppState.clipboardAutoSearchEnabledDefaultsKey) as? Bool, true)

        let restoredEnabled = AppState(userDefaults: defaults)
        XCTAssertTrue(restoredEnabled.isClipboardAutoSearchEnabled)
    }

    @MainActor
    func testClipboardAutoSearchTriggersHomeSearchForScatteredAndCommentExamples() async throws {
        let ts = fixedTimestamp
        let appState = AppState(userDefaults: makeIsolatedUserDefaults())

        // Seed stale banner & deep non-home navigation state.
        appState.detectedClipboardAlbumId = "421926"
        appState.selectedRootTab = .settings
        appState.navigate(to: .favorites)
        appState.navigate(to: .album(id: "421926", summary: nil))

        // Example 1: scattered digits in comment prose.
        appState.evaluateClipboardText(
            "@！！！: 12级的加里奥48拳打出了799的高额伤害[钱]",
            pasteboardChangeCount: 101
        )
        XCTAssertNil(appState.detectedClipboardAlbumId)
        XCTAssertEqual(appState.selectedRootTab, .home)
        XCTAssertTrue(appState.navigationPath.isEmpty)
        XCTAssertTrue(appState.isHomeShowingSearchResults)

        let firstRequest = try XCTUnwrap(appState.consumePendingHomeSearchRequest())
        XCTAssertEqual(firstRequest.query, "1248799")
        XCTAssertEqual(firstRequest.sort, .latest)
        XCTAssertFalse(firstRequest.allowDirectRedirect)

        // Feed the auto-search request into SearchViewModel and verify `/search` runs without direct redirect.
        let env = makeApiEnvironment { request, _ in
            XCTAssertEqual(request.path, "/search")
            XCTAssertEqual(request.queryItems["search_query"], "1248799")
            let payload: [String: Any] = [
                "search_query": "1248799",
                "total": 1,
                "content": [
                    [
                        "id": "1248799",
                        "author": "Author A",
                        "description": "",
                        "name": "Result 1248799",
                        "image": "",
                        "tags": []
                    ]
                ]
            ]
            return Stage5MockResponse(
                statusCode: 200,
                data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts)
            )
        }
        let searchVM = SearchViewModel(apiClient: env.client, userDefaults: makeIsolatedUserDefaults())
        searchVM.applyExternalSearch(
            query: firstRequest.query,
            sort: firstRequest.sort,
            allowDirectRedirect: firstRequest.allowDirectRedirect
        )
        for _ in 0..<80 {
            if !searchVM.isLoading && searchVM.hasSearched { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(searchVM.hasSearched)
        XCTAssertEqual(searchVM.query, "1248799")
        XCTAssertEqual(searchVM.items.map(\.id), ["1248799"])
        XCTAssertNil(searchVM.pendingDirectRoute)

        // Example 2: embedded full ID with CJK numeral noise in author handle.
        appState.selectedRootTab = .account
        appState.navigate(to: .history)
        appState.evaluateClipboardText(
            "@发现老婆是变态，露出痞颜玩四爱: 1502543",
            pasteboardChangeCount: 102
        )
        XCTAssertNil(appState.detectedClipboardAlbumId)
        XCTAssertEqual(appState.selectedRootTab, .home)
        XCTAssertTrue(appState.navigationPath.isEmpty)

        let secondRequest = try XCTUnwrap(appState.consumePendingHomeSearchRequest())
        XCTAssertNotEqual(secondRequest.id, firstRequest.id)
        XCTAssertEqual(secondRequest.query, "1502543")
        XCTAssertEqual(secondRequest.sort, .latest)
        XCTAssertFalse(secondRequest.allowDirectRedirect)

        // Example 3: single-digit scattered runs across a long comment with trailing zero.
        appState.selectedRootTab = .settings
        appState.navigate(to: .bookshelf)
        appState.evaluateClipboardText(
            "@Spark099: 火影忍者的主线是：1个鸣人，背负4代之子与9尾人柱力的命运，在第7班成长，经历1场忍界大战，集结5影，打破无限月读0",
            pasteboardChangeCount: 103
        )
        XCTAssertNil(appState.detectedClipboardAlbumId)
        XCTAssertEqual(appState.selectedRootTab, .home)
        XCTAssertTrue(appState.navigationPath.isEmpty)

        let thirdRequest = try XCTUnwrap(appState.pendingHomeSearchRequest)
        XCTAssertEqual(thirdRequest.query, "1497150")
        XCTAssertEqual(thirdRequest.sort, .latest)
        XCTAssertFalse(thirdRequest.allowDirectRedirect)

        // Unrelated non-matching clipboard text leaves existing search request and navigation untouched.
        appState.selectedRootTab = .account
        appState.navigate(to: .favorites)
        appState.evaluateClipboardText("今天天气不错，没有编号", pasteboardChangeCount: 104)
        XCTAssertEqual(appState.pendingHomeSearchRequest, thirdRequest)
        XCTAssertEqual(appState.selectedRootTab, .account)
        XCTAssertEqual(appState.navigationPath, [.favorites])
    }

    @MainActor
    func testClipboardAutoSearchFallsBackToBannerWhileReaderIsOnTopAndSupportsBannerSearch() throws {
        let appState = AppState(userDefaults: makeIsolatedUserDefaults())
        let readerContext = JMReaderContext(
            albumId: "421926",
            albumTitle: "Active Reading Album",
            chapterId: "421927",
            chapterTitle: "第1话",
            chapterSort: 1,
            chapters: [JMChapterSummary(id: "421927", sort: 1, name: "第1话")]
        )
        appState.navigate(to: .album(id: "421926", summary: nil))
        appState.navigate(to: .reader(readerContext))
        XCTAssertTrue(appState.isReaderOnTop)

        // While actively reading, clipboard detection falls back to banner without popping the reader.
        appState.evaluateClipboardText(
            "@！！！: 12级的加里奥48拳打出了799的高额伤害[钱]",
            pasteboardChangeCount: 200
        )
        XCTAssertTrue(appState.isReaderOnTop)
        XCTAssertEqual(appState.navigationPath.count, 2)
        XCTAssertNil(appState.pendingHomeSearchRequest)
        XCTAssertEqual(appState.detectedClipboardAlbumId, "1248799")

        // Explicit banner search clears the banner and triggers Home search without direct redirect.
        appState.searchDetectedClipboardAlbum()
        XCTAssertNil(appState.detectedClipboardAlbumId)
        XCTAssertFalse(appState.isReaderOnTop)
        XCTAssertEqual(appState.selectedRootTab, .home)
        XCTAssertTrue(appState.navigationPath.isEmpty)
        XCTAssertTrue(appState.isHomeShowingSearchResults)

        let request = try XCTUnwrap(appState.consumePendingHomeSearchRequest())
        XCTAssertEqual(request.query, "1248799")
        XCTAssertEqual(request.sort, .latest)
        XCTAssertFalse(request.allowDirectRedirect)

        // Calling searchDetectedClipboardAlbum with no active banner is a no-op.
        appState.searchDetectedClipboardAlbum()
        XCTAssertNil(appState.pendingHomeSearchRequest)
    }

    @MainActor
    func testClipboardAutoSearchDisabledUsesBannerOnlyWithoutRouting() {
        let appState = AppState(userDefaults: makeIsolatedUserDefaults())
        appState.isClipboardAutoSearchEnabled = false
        appState.selectedRootTab = .account
        appState.navigate(to: .history)

        appState.evaluateClipboardText(
            "@发现老婆是变态，露出痞颜玩四爱: 1502543",
            pasteboardChangeCount: 300
        )

        XCTAssertEqual(appState.detectedClipboardAlbumId, "1502543")
        XCTAssertNil(appState.pendingHomeSearchRequest)
        XCTAssertEqual(appState.selectedRootTab, .account)
        XCTAssertEqual(appState.navigationPath, [.history])
    }

    @MainActor
    func testClipboardChangeCountDedupSelfCopiedPasteboardAndDisabledDetectionSuppression() throws {
        let appState = AppState(userDefaults: makeIsolatedUserDefaults())
        let scatteredComment = "@！！！: 12级的加里奥48拳打出了799的高额伤害[钱]"

        // 1. Same pasteboardChangeCount is deduplicated and does not re-trigger after consumption.
        appState.evaluateClipboardText(scatteredComment, pasteboardChangeCount: 400)
        let initialRequest = try XCTUnwrap(appState.consumePendingHomeSearchRequest())
        XCTAssertEqual(initialRequest.query, "1248799")

        appState.selectedRootTab = .settings
        appState.navigate(to: .favorites)
        appState.evaluateClipboardText(scatteredComment, pasteboardChangeCount: 400)
        XCTAssertNil(appState.pendingHomeSearchRequest)
        XCTAssertNil(appState.detectedClipboardAlbumId)
        XCTAssertEqual(appState.selectedRootTab, .settings)
        XCTAssertEqual(appState.navigationPath, [.favorites])

        // 2. General self-copy registration prevents re-triggering on self-copied comments.
        appState.detectedClipboardAlbumId = "999888"
        appState.registerSelfCopiedPasteboard(changeCount: 401)
        XCTAssertNil(appState.detectedClipboardAlbumId)

        appState.evaluateClipboardText(scatteredComment, pasteboardChangeCount: 401)
        XCTAssertNil(appState.pendingHomeSearchRequest)
        XCTAssertNil(appState.detectedClipboardAlbumId)

        // Even after toggling detection off and back on, the same self-copied changeCount stays suppressed.
        appState.isClipboardDetectionEnabled = false
        appState.isClipboardDetectionEnabled = true
        appState.evaluateClipboardText(scatteredComment, pasteboardChangeCount: 401)
        XCTAssertNil(appState.pendingHomeSearchRequest)
        XCTAssertNil(appState.detectedClipboardAlbumId)

        // External copy with a newer changeCount clears self-copy suppression and triggers auto-search.
        appState.evaluateClipboardText("@发现老婆是变态，露出痞颜玩四爱: 1502543", pasteboardChangeCount: 402)
        let externalRequest = try XCTUnwrap(appState.consumePendingHomeSearchRequest())
        XCTAssertEqual(externalRequest.query, "1502543")
        XCTAssertFalse(externalRequest.allowDirectRedirect)

        // 3. Disabling clipboard detection suppresses both auto-search and banner mode.
        appState.selectedRootTab = .account
        appState.navigate(to: .bookshelf)
        appState.isClipboardDetectionEnabled = false

        appState.evaluateClipboardText(scatteredComment, pasteboardChangeCount: 403)
        XCTAssertNil(appState.pendingHomeSearchRequest)
        XCTAssertNil(appState.detectedClipboardAlbumId)
        XCTAssertEqual(appState.selectedRootTab, .account)
        XCTAssertEqual(appState.navigationPath, [.bookshelf])

        appState.isClipboardAutoSearchEnabled = false
        appState.evaluateClipboardText("JM1502543", pasteboardChangeCount: 404)
        XCTAssertNil(appState.pendingHomeSearchRequest)
        XCTAssertNil(appState.detectedClipboardAlbumId)
    }

    // MARK: - 9. P0-4 Reader Memory Window Trimming (±5 when > 13 Loaded)

    @MainActor
    func testComicReaderTrimsDistantLoadedPagesBeyondFivePageRadiusWhenExceedingThirteen() async throws {
        let docsURL = try makeIsolatedTempDirectory()
        let chapterDir = try XCTUnwrap(
            JMOfflineLocator.chapterDirectoryURL(
                albumId: "810000",
                albumTitle: "Window Trim Comic",
                chapterSort: 1,
                photoId: "810001",
                documentsURL: docsURL
            )
        )
        try FileManager.default.createDirectory(at: chapterDir, withIntermediateDirectories: true)

        let rendererFormat = UIGraphicsImageRendererFormat.default()
        rendererFormat.scale = 1.0
        let sampleImage = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 60), format: rendererFormat).image { ctx in
            UIColor.systemOrange.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 40, height: 60))
        }
        let sampleJPEG = try XCTUnwrap(sampleImage.jpegData(compressionQuality: 0.8))
        for pageNumber in 1...18 {
            try sampleJPEG.write(to: chapterDir.appendingPathComponent(String(format: "%05d.jpg", pageNumber)))
        }

        let appState = AppState(userDefaults: makeIsolatedUserDefaults())
        let context = JMReaderContext(
            albumId: "810000",
            albumTitle: "Window Trim Comic",
            chapterId: "810001",
            chapterTitle: "第1话",
            chapterSort: 1,
            chapters: [JMChapterSummary(id: "810001", sort: 1, name: "第1话")]
        )
        let readerVM = ComicReaderViewModel(
            appState: appState,
            context: context,
            documentsURL: docsURL
        )

        await readerVM.loadChapter()
        XCTAssertEqual(readerVM.totalPages, 18)

        for idx in 0..<18 {
            await readerVM.loadPageIfNeeded(index: idx)
        }
        XCTAssertEqual((0..<18).filter { readerVM.pageState(for: $0).image != nil }.count, 18)

        // With 18 loaded pages (> 13), focusing page 10 trims anything outside 10 ± 5 (i.e. 5...15 kept).
        readerVM.onPageVisible(10)

        for idx in 0..<18 {
            let isLoaded = readerVM.pageState(for: idx).image != nil
            if (5...15).contains(idx) {
                XCTAssertTrue(isLoaded, "Expected page \(idx) within ±5 window of 10 to stay loaded")
            } else {
                XCTAssertFalse(isLoaded, "Expected distant page \(idx) outside ±5 window of 10 to be trimmed to .idle")
            }
        }
        XCTAssertEqual(readerVM.aspectRatio(for: 0), 40.0 / 60.0, accuracy: 0.01)
        XCTAssertEqual(readerVM.aspectRatio(for: 17), 40.0 / 60.0, accuracy: 0.01)

        // With 11 loaded pages (<= 13), focusing page 5 does NOT trim pages 11...15.
        readerVM.onPageVisible(5)
        for idx in 5...15 {
            XCTAssertNotNil(readerVM.pageState(for: idx).image, "Expected page \(idx) to remain loaded when total loaded <= 13")
        }
    }

    // MARK: - 10. P0-6 Auto Silent Daily Check-In

    @MainActor
    func testAutoDailyCheckInRunsOncePerDayRespectsToggleAndHandlesAlreadySignedOrOffline() async throws {
        let ts = fixedTimestamp
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = JMDailyCheckInInfo.serverTimeZone
        let refDate = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 30, hour: 15)))

        let defaults = makeIsolatedUserDefaults()
        let tempDir = try makeIsolatedTempDirectory()
        let accountStore = JMAccountStore(
            serviceName: "test.JMStage5FeatureTests.autocheckin.\(UUID().uuidString)",
            fallbackDirectoryURL: tempDir
        )
        let checkInCalls = Stage5AtomicCounter()

        let env = makeApiEnvironment { request, _ in
            switch (request.method, request.path) {
            case ("POST", "/login"):
                let payload: [String: Any] = [
                    "uid": "880001",
                    "username": "silent_user",
                    "coin": 100,
                    "exp": 200,
                    "level": 3,
                    "jwttoken": "jwt_silent"
                ]
                return Stage5MockResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts),
                    headers: ["Set-Cookie": "AVS=avs_silent; path=/"]
                )

            case ("GET", "/daily"):
                let payload: [String: Any] = [
                    "daily_id": 88,
                    "event_name": "11月签到",
                    "currentProgress": "10%",
                    "record": [
                        [
                            ["date": "30", "signed": NSNull(), "bonus": false]
                        ]
                    ]
                ]
                return Stage5MockResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts)
                )

            case ("POST", "/daily_chk"):
                _ = checkInCalls.next()
                return Stage5MockResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: ["msg": "Jcoin:10 EXP:10"], timestamp: ts)
                )

            case ("GET", "/user_profile"):
                let payload: [String: Any] = [
                    "uid": "880001",
                    "username": "silent_user",
                    "coin": 110,
                    "exp": 210,
                    "level": 3
                ]
                return Stage5MockResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts)
                )

            default:
                return Stage5MockResponse(statusCode: 404, data: Data())
            }
        }

        let appState = AppState(userDefaults: defaults)
        XCTAssertTrue(appState.isAutoDailyCheckInEnabled)

        // 1. Logged-out state skips silently.
        let loggedOutResult = await appState.performAutoDailyCheckInIfNeeded(
            apiClient: env.client,
            accountStore: accountStore,
            referenceDate: refDate
        )
        XCTAssertFalse(loggedOutResult)
        XCTAssertEqual(checkInCalls.current(), 0)
        XCTAssertNil(appState.autoCheckInToastMessage)

        // 2. Log in, disable toggle -> skips and persists toggle.
        _ = try await appState.login(
            username: "silent_user",
            password: "pw",
            rememberPassword: true,
            apiClient: env.client,
            accountStore: accountStore
        )
        appState.isAutoDailyCheckInEnabled = false
        XCTAssertEqual(defaults.object(forKey: AppState.autoDailyCheckInEnabledDefaultsKey) as? Bool, false)
        XCTAssertFalse(AppState(userDefaults: defaults).isAutoDailyCheckInEnabled)

        let disabledResult = await appState.performAutoDailyCheckInIfNeeded(
            apiClient: env.client,
            accountStore: accountStore,
            referenceDate: refDate
        )
        XCTAssertFalse(disabledResult)
        XCTAssertEqual(checkInCalls.current(), 0)
        XCTAssertNil(appState.autoCheckInToastMessage)

        // 3. Re-enable -> executes once, sets toast with reward hint, marks today checked in.
        appState.isAutoDailyCheckInEnabled = true
        let firstAutoResult = await appState.performAutoDailyCheckInIfNeeded(
            apiClient: env.client,
            accountStore: accountStore,
            referenceDate: refDate
        )
        XCTAssertTrue(firstAutoResult)
        XCTAssertEqual(checkInCalls.current(), 1)
        XCTAssertTrue(appState.isTodayCheckedIn(referenceDate: refDate))
        XCTAssertEqual(appState.autoCheckInToastMessage, "已自动完成今日签到 · Jcoin:10 EXP:10")

        // 4. Repeat call on the same day skips without hitting /daily_chk again.
        appState.dismissAutoCheckInToast()
        XCTAssertNil(appState.autoCheckInToastMessage)
        let secondAutoResult = await appState.performAutoDailyCheckInIfNeeded(
            apiClient: env.client,
            accountStore: accountStore,
            referenceDate: refDate
        )
        XCTAssertFalse(secondAutoResult)
        XCTAssertEqual(checkInCalls.current(), 1)
        XCTAssertNil(appState.autoCheckInToastMessage)

        // 5. Server returns alreadyCheckedIn -> returns false and does not show fresh-checkin toast.
        let alreadyDefaults = makeIsolatedUserDefaults()
        let alreadyStore = JMAccountStore(
            serviceName: "test.JMStage5FeatureTests.already.\(UUID().uuidString)",
            fallbackDirectoryURL: tempDir
        )
        let alreadyEnv = makeApiEnvironment { request, _ in
            switch (request.method, request.path) {
            case ("POST", "/login"):
                return Stage5MockResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(
                        jsonObject: ["uid": "880002", "username": "u2", "jwttoken": "jwt2"],
                        timestamp: ts
                    ),
                    headers: ["Set-Cookie": "AVS=avs2; path=/"]
                )
            case ("GET", "/daily"):
                return Stage5MockResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(
                        jsonObject: ["daily_id": 88, "record": [[["date": "30", "signed": NSNull(), "bonus": false]]]],
                        timestamp: ts
                    )
                )
            case ("POST", "/daily_chk"):
                return Stage5MockResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: ["msg": "今天已經簽到過了"], timestamp: ts)
                )
            case ("GET", "/user_profile"):
                return Stage5MockResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: ["uid": "880002", "username": "u2"], timestamp: ts)
                )
            default:
                return Stage5MockResponse(statusCode: 404, data: Data())
            }
        }
        let alreadyState = AppState(userDefaults: alreadyDefaults)
        _ = try await alreadyState.login(
            username: "u2",
            password: "pw",
            apiClient: alreadyEnv.client,
            accountStore: alreadyStore
        )
        let alreadyResult = await alreadyState.performAutoDailyCheckInIfNeeded(
            apiClient: alreadyEnv.client,
            accountStore: alreadyStore,
            referenceDate: refDate
        )
        XCTAssertFalse(alreadyResult)
        XCTAssertTrue(alreadyState.isTodayCheckedIn(referenceDate: refDate))
        XCTAssertNil(alreadyState.autoCheckInToastMessage)

        // 6. Network failure stays silent and prevents same-day retry spam in memory.
        let offlineDefaults = makeIsolatedUserDefaults()
        let offlineStore = JMAccountStore(
            serviceName: "test.JMStage5FeatureTests.offline.\(UUID().uuidString)",
            fallbackDirectoryURL: tempDir
        )
        let offlineChkCalls = Stage5AtomicCounter()
        let offlineEnv = makeApiEnvironment { request, _ in
            switch (request.method, request.path) {
            case ("POST", "/login"):
                return Stage5MockResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(
                        jsonObject: ["uid": "880003", "username": "u3", "jwttoken": "jwt3"],
                        timestamp: ts
                    ),
                    headers: ["Set-Cookie": "AVS=avs3; path=/"]
                )
            case ("GET", "/daily"), ("POST", "/daily_chk"):
                _ = offlineChkCalls.next()
                throw URLError(.notConnectedToInternet)
            default:
                return Stage5MockResponse(statusCode: 404, data: Data())
            }
        }
        let offlineState = AppState(userDefaults: offlineDefaults)
        _ = try await offlineState.login(
            username: "u3",
            password: "pw",
            apiClient: offlineEnv.client,
            accountStore: offlineStore
        )
        let failFirst = await offlineState.performAutoDailyCheckInIfNeeded(
            apiClient: offlineEnv.client,
            accountStore: offlineStore,
            referenceDate: refDate
        )
        let callsAfterFirstFailure = offlineChkCalls.current()
        XCTAssertFalse(failFirst)
        XCTAssertGreaterThan(callsAfterFirstFailure, 0)
        XCTAssertNil(offlineState.autoCheckInToastMessage)

        let failSecond = await offlineState.performAutoDailyCheckInIfNeeded(
            apiClient: offlineEnv.client,
            accountStore: offlineStore,
            referenceDate: refDate
        )
        XCTAssertFalse(failSecond)
        XCTAssertEqual(offlineChkCalls.current(), callsAfterFirstFailure)
    }

    // MARK: - 11. P0-2 Root 3-Tab Navigation Title & Toolbar Isolation

    @MainActor
    func testRootThreeTabZStackContainerUpdatesNavigationTitleWithoutBleeding() async throws {
        let container = try makeInMemoryContainer()
        let appState = AppState(userDefaults: makeIsolatedUserDefaults())
        appState.attachModelContext(container.mainContext)
        let lockManager = AppLockManager(userDefaults: makeIsolatedUserDefaults())

        let host = UIHostingController(
            rootView: NavigationStack(path: Bindable(appState).navigationPath) {
                JMRootTabContainerView(
                    appState: appState,
                    appLockManager: lockManager,
                    onDownloadConcurrencyChanged: { _ in }
                )
            }
            .modelContainer(container)
        )
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        func findNavController(in vc: UIViewController) -> UINavigationController? {
            if let nav = vc as? UINavigationController { return nav }
            for child in vc.children {
                if let found = findNavController(in: child) { return found }
            }
            return nil
        }

        func pumpRunLoop() async {
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(120))
            host.view.layoutIfNeeded()
        }

        await pumpRunLoop()
        let nav = try XCTUnwrap(findNavController(in: host))

        // Home hides navigation bar
        XCTAssertTrue(nav.isNavigationBarHidden)

        // Switch to Account -> shows nav bar with title "我的"
        appState.selectedRootTab = .account
        await pumpRunLoop()
        XCTAssertFalse(nav.isNavigationBarHidden)
        XCTAssertEqual(nav.topViewController?.navigationItem.title, "我的")

        // Switch to Settings -> shows nav bar with title "设置" (must NOT bleed "我的" from AccountView!)
        appState.selectedRootTab = .settings
        await pumpRunLoop()
        XCTAssertFalse(nav.isNavigationBarHidden)
        XCTAssertEqual(nav.topViewController?.navigationItem.title, "设置")

        // Switch back to Home -> hides nav bar again
        appState.selectedRootTab = .home
        await pumpRunLoop()
        XCTAssertTrue(nav.isNavigationBarHidden)
    }

    // MARK: - 12. P1 Chapter Resume Hook, Advanced Search Filters & Album Like

    @MainActor
    func testAppStateResumePageIndexMatchesSavedChapterAndResetsForOtherChapters() throws {
        let container = try makeInMemoryContainer()
        let appState = AppState(userDefaults: makeIsolatedUserDefaults())
        appState.attachModelContext(container.mainContext)

        // No history recorded yet -> always 0.
        XCTAssertEqual(appState.resumePageIndex(forAlbumId: "700000", chapterId: "700001"), 0)

        let chapters = [
            JMChapterSummary(id: "700001", sort: 1, name: "第1话"),
            JMChapterSummary(id: "700002", sort: 2, name: "第2话")
        ]

        // Album visit alone (without chapter reading progress) -> still 0.
        appState.recordAlbumVisit(
            detail: JMAlbumDetail(id: "700000", name: "Resume Hook Comic", chapters: chapters)
        )
        XCTAssertEqual(appState.resumePageIndex(forAlbumId: "700000", chapterId: "700001"), 0)

        // Record reading progress on chapter 700001 at page index 5.
        appState.recordReadingProgress(
            albumId: "JM700000",
            albumTitle: "Resume Hook Comic",
            chapterId: "700001",
            chapterTitle: "第1话",
            chapterSort: 1,
            pageIndex: 5,
            totalPages: 18,
            chapters: chapters
        )

        // Matching chapter returns saved page index across raw, JM-prefixed, and leading-zero forms.
        XCTAssertEqual(appState.resumePageIndex(forAlbumId: "700000", chapterId: "700001"), 5)
        XCTAssertEqual(appState.resumePageIndex(forAlbumId: "JM700000", chapterId: "JM700001"), 5)
        XCTAssertEqual(appState.resumePageIndex(forAlbumId: "700000", chapterId: "0700001"), 5)

        // Different chapter in the same album or unrelated album returns 0.
        XCTAssertEqual(appState.resumePageIndex(forAlbumId: "700000", chapterId: "700002"), 0)
        XCTAssertEqual(appState.resumePageIndex(forAlbumId: "999999", chapterId: "700001"), 0)

        // Discovery route hides root tab bar automatically via non-empty navigationPath.
        XCTAssertTrue(appState.shouldShowRootTabBar)
        appState.navigate(to: .discovery(.ranking))
        XCTAssertFalse(appState.shouldShowRootTabBar)
        XCTAssertEqual(appState.navigationPath, [.discovery(.ranking)])
    }

    @MainActor
    func testSearchViewModelAdvancedFiltersComposeQueryAndForwardParams() async throws {
        let ts = fixedTimestamp

        // 1. Pure query composition checks.
        XCTAssertEqual(
            SearchViewModel.composeEffectiveQuery(baseQuery: "纯爱", excludedTags: []),
            "纯爱"
        )
        XCTAssertEqual(
            SearchViewModel.composeEffectiveQuery(baseQuery: "纯爱", excludedTags: ["NTR", "-重口", "#血腥"]),
            "纯爱 -NTR -重口 -血腥"
        )
        XCTAssertEqual(
            SearchViewModel.composeEffectiveQuery(baseQuery: "纯爱 -ntr", excludedTags: ["NTR", "猎奇", "猎奇"]),
            "纯爱 -ntr -猎奇"
        )

        // 2. State transitions & HTTP query parameter forwarding.
        let env = makeApiEnvironment { request, _ in
            XCTAssertEqual(request.path, "/search")
            let q = request.queryItems["search_query"] ?? ""
            let payload: [String: Any] = [
                "search_query": q,
                "total": 1,
                "content": [
                    [
                        "id": "512345",
                        "author": "Author Filter",
                        "description": "",
                        "name": "Filtered \(q)",
                        "image": "",
                        "tags": ["纯爱"]
                    ]
                ]
            ]
            return Stage5MockResponse(
                statusCode: 200,
                data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts)
            )
        }

        let searchVM = SearchViewModel(apiClient: env.client, userDefaults: makeIsolatedUserDefaults())
        XCTAssertEqual(searchVM.selectedTimeRange, .all)
        XCTAssertEqual(searchVM.selectedScope, .all)
        XCTAssertTrue(searchVM.excludedTags.isEmpty)

        searchVM.query = "纯爱"
        searchVM.submitSearch(allowDirectRedirect: false)

        func waitForRequestCount(_ expected: Int) async throws -> Stage5RecordedRequest {
            for _ in 0..<80 {
                let recorded = await env.transport.requests()
                if recorded.count >= expected && !searchVM.isLoading {
                    return try XCTUnwrap(recorded.last)
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            let recorded = await env.transport.requests()
            return try XCTUnwrap(recorded.last)
        }

        let firstReq = try await waitForRequestCount(1)
        XCTAssertEqual(firstReq.queryItems["search_query"], "纯爱")
        XCTAssertEqual(firstReq.queryItems["t"], JMTimeRange.all.rawValue)
        XCTAssertEqual(firstReq.queryItems["main_tag"], String(JMSearchScope.all.rawValue))

        // Change time range to .week -> forwards t=w.
        searchVM.changeTimeRange(.week)
        XCTAssertEqual(searchVM.selectedTimeRange, .week)
        let timeReq = try await waitForRequestCount(2)
        XCTAssertEqual(timeReq.queryItems["t"], JMTimeRange.week.rawValue)
        XCTAssertEqual(timeReq.queryItems["main_tag"], String(JMSearchScope.all.rawValue))

        // Change scope to .author -> forwards main_tag=2.
        searchVM.changeScope(.author)
        XCTAssertEqual(searchVM.selectedScope, .author)
        let scopeReq = try await waitForRequestCount(3)
        XCTAssertEqual(scopeReq.queryItems["t"], JMTimeRange.week.rawValue)
        XCTAssertEqual(scopeReq.queryItems["main_tag"], String(JMSearchScope.author.rawValue))

        // Add excluded tags (with normalization & case-insensitive deduplication).
        searchVM.addExcludedTag(" -NTR ")
        XCTAssertEqual(searchVM.excludedTags, ["NTR"])
        let excludeReq1 = try await waitForRequestCount(4)
        XCTAssertEqual(excludeReq1.queryItems["search_query"], "纯爱 -NTR")

        // Duplicate ignored without extra search.
        searchVM.addExcludedTag("ntr")
        XCTAssertEqual(searchVM.excludedTags, ["NTR"])

        searchVM.addExcludedTag("#重口")
        XCTAssertEqual(searchVM.excludedTags, ["NTR", "重口"])
        let excludeReq2 = try await waitForRequestCount(5)
        XCTAssertEqual(excludeReq2.queryItems["search_query"], "纯爱 -NTR -重口")

        // Remove excluded tag -> re-searches with remaining tag only.
        searchVM.removeExcludedTag("NTR")
        XCTAssertEqual(searchVM.excludedTags, ["重口"])
        let removeReq = try await waitForRequestCount(6)
        XCTAssertEqual(removeReq.queryItems["search_query"], "纯爱 -重口")

        // clearExcludedTags removes remaining tags and re-searches with base query.
        searchVM.clearExcludedTags()
        XCTAssertTrue(searchVM.excludedTags.isEmpty)
        let clearedTagReq = try await waitForRequestCount(7)
        XCTAssertEqual(clearedTagReq.queryItems["search_query"], "纯爱")

        // clearSearch resets filter state back to defaults.
        searchVM.clearSearch()
        XCTAssertEqual(searchVM.selectedTimeRange, .all)
        XCTAssertEqual(searchVM.selectedScope, .all)
        XCTAssertTrue(searchVM.excludedTags.isEmpty)
    }

    @MainActor
    func testAlbumDetailViewModelToggleLikeGuardsAuthAndUpdatesStateWithFeedback() async throws {
        let ts = fixedTimestamp
        let tempDir = try makeIsolatedTempDirectory()
        let accountStore = JMAccountStore(
            serviceName: "test.JMStage5FeatureTests.like.\(UUID().uuidString)",
            fallbackDirectoryURL: tempDir
        )
        let likeCallCount = Stage5AtomicCounter()

        let env = makeApiEnvironment { request, _ in
            switch (request.method, request.path) {
            case ("POST", "/login"):
                let payload: [String: Any] = [
                    "uid": "606",
                    "username": "likeUser",
                    "jwttoken": "jwt_like_ok"
                ]
                return Stage5MockResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts),
                    headers: ["Set-Cookie": "AVS=avs_like_ok; path=/"]
                )

            case ("GET", "/album"):
                let payload: [String: Any] = [
                    "id": 654321,
                    "name": "Likeable Album",
                    "author": ["Author L"],
                    "likes": "42",
                    "series": [["id": "654322", "name": "第1话", "sort": 1]],
                    "series_id": "0",
                    "total_photos": "10",
                    "comment_total": "3",
                    "tags": ["全彩"],
                    "works": [],
                    "actors": [],
                    "related_list": [],
                    "liked": false,
                    "is_favorite": false
                ]
                return Stage5MockResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts)
                )

            case ("POST", "/like"):
                XCTAssertEqual(request.header("Authorization"), "Bearer jwt_like_ok")
                XCTAssertTrue(request.bodyString.contains("id=654321"))
                let step = likeCallCount.next()
                let payload: [String: Any] = step == 0
                    ? ["status": "ok", "msg": "感謝您的支持"]
                    : ["status": "ok", "msg": "已取消點讚", "liked": false]
                return Stage5MockResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts)
                )

            default:
                return Stage5MockResponse(statusCode: 404, data: Data())
            }
        }

        let appState = AppState(userDefaults: makeIsolatedUserDefaults())
        let detailVM = AlbumDetailViewModel(
            albumId: "654321",
            appState: appState,
            apiClient: env.client,
            documentsURL: tempDir
        )
        await detailVM.load()

        XCTAssertFalse(detailVM.isLiked)
        XCTAssertEqual(detailVM.displayLikesText, "42")

        // 1. Unauthenticated toggleLike must prompt login sheet, show toast, and skip /like request.
        XCTAssertFalse(appState.isLoginSheetPresented)
        await detailVM.toggleLike()
        XCTAssertTrue(appState.isLoginSheetPresented)
        XCTAssertEqual(detailVM.toastMessage, "请先登录账号后点赞")
        XCTAssertFalse(detailVM.isLiked)
        XCTAssertEqual(likeCallCount.current(), 0)

        // 2. Log in, then toggleLike hits POST /like, updates isLiked & displayLikesText, and displays server message.
        _ = try await appState.login(
            username: "likeUser",
            password: "pw",
            rememberPassword: false,
            apiClient: env.client,
            accountStore: accountStore
        )
        XCTAssertFalse(appState.isLoginSheetPresented)

        await detailVM.toggleLike()
        XCTAssertEqual(likeCallCount.current(), 1)
        XCTAssertTrue(detailVM.isLiked)
        XCTAssertEqual(detailVM.displayLikesText, "43")
        XCTAssertEqual(detailVM.toastMessage, "感謝您的支持")

        // 3. Second toggle respects server-returned liked=false and decrements count back to 42.
        await detailVM.toggleLike()
        XCTAssertEqual(likeCallCount.current(), 2)
        XCTAssertFalse(detailVM.isLiked)
        XCTAssertEqual(detailVM.displayLikesText, "42")
        XCTAssertEqual(detailVM.toastMessage, "已取消點讚")
    }

    // MARK: - 13. Audited Defect Regression Tests

    @MainActor
    func testAutoDailyCheckInRetriesAfterTransientFailureCooldown() async throws {
        let ts = fixedTimestamp
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = JMDailyCheckInInfo.serverTimeZone
        let refDate = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 30, hour: 15)))

        let defaults = makeIsolatedUserDefaults()
        let tempDir = try makeIsolatedTempDirectory()
        let accountStore = JMAccountStore(
            serviceName: "test.JMStage5FeatureTests.autocheckin.retry.\(UUID().uuidString)",
            fallbackDirectoryURL: tempDir
        )
        let shouldFailBox = Stage5AtomicFlag(true)
        let dailyAttempts = Stage5AtomicCounter()

        let env = makeApiEnvironment { request, _ in
            switch (request.method, request.path) {
            case ("POST", "/login"):
                return Stage5MockResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(
                        jsonObject: ["uid": "880099", "username": "retry_user", "jwttoken": "jwt_retry"],
                        timestamp: ts
                    ),
                    headers: ["Set-Cookie": "AVS=avs_retry; path=/"]
                )
            case ("GET", "/daily"):
                _ = dailyAttempts.next()
                if shouldFailBox.get() {
                    throw URLError(.notConnectedToInternet)
                }
                return Stage5MockResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(
                        jsonObject: [
                            "daily_id": 99,
                            "record": [[["date": "30", "signed": NSNull(), "bonus": false]]]
                        ],
                        timestamp: ts
                    )
                )
            case ("POST", "/daily_chk"):
                if shouldFailBox.get() {
                    throw URLError(.notConnectedToInternet)
                }
                return Stage5MockResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: ["msg": "Jcoin:15 EXP:15"], timestamp: ts)
                )
            case ("GET", "/user_profile"):
                return Stage5MockResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(
                        jsonObject: ["uid": "880099", "username": "retry_user", "coin": 15],
                        timestamp: ts
                    )
                )
            default:
                return Stage5MockResponse(statusCode: 404, data: Data())
            }
        }

        let appState = AppState(userDefaults: defaults)
        _ = try await appState.login(
            username: "retry_user",
            password: "pw",
            apiClient: env.client,
            accountStore: accountStore
        )

        // 1. Offline attempt fails silently without locking out the entire day.
        let firstAttempt = await appState.performAutoDailyCheckInIfNeeded(
            apiClient: env.client,
            accountStore: accountStore,
            referenceDate: refDate
        )
        XCTAssertFalse(firstAttempt)
        let attemptsAfterFailure = dailyAttempts.current()
        XCTAssertGreaterThan(attemptsAfterFailure, 0)
        XCTAssertFalse(appState.isTodayCheckedIn(referenceDate: refDate))

        // 2. Within cooldown (< 60s), retry is throttled.
        shouldFailBox.set(false)
        let throttledAttempt = await appState.performAutoDailyCheckInIfNeeded(
            apiClient: env.client,
            accountStore: accountStore,
            referenceDate: refDate.addingTimeInterval(30)
        )
        XCTAssertFalse(throttledAttempt)
        XCTAssertEqual(dailyAttempts.current(), attemptsAfterFailure)

        // 3. After cooldown (>= 60s), retry succeeds once network is back.
        let recoveredAttempt = await appState.performAutoDailyCheckInIfNeeded(
            apiClient: env.client,
            accountStore: accountStore,
            referenceDate: refDate.addingTimeInterval(AppState.autoCheckInFailureRetryCooldown + 1)
        )
        XCTAssertTrue(recoveredAttempt)
        XCTAssertTrue(appState.isTodayCheckedIn(referenceDate: refDate))
        XCTAssertEqual(appState.autoCheckInToastMessage, "已自动完成今日签到 · Jcoin:15 EXP:15")
    }

    @MainActor
    func testAppStatePerformAuthenticatedCoalescesConcurrent401Relogins() async throws {
        let ts = fixedTimestamp
        let tempDir = try makeIsolatedTempDirectory()
        let accountStore = JMAccountStore(
            serviceName: "test.JMStage5FeatureTests.coalesce401.\(UUID().uuidString)",
            fallbackDirectoryURL: tempDir
        )
        let loginCount = Stage5AtomicCounter()

        let env = makeApiEnvironment { request, _ in
            switch (request.method, request.path) {
            case ("POST", "/login"):
                let idx = loginCount.next()
                if idx > 0 {
                    try? await Task.sleep(for: .milliseconds(50))
                }
                let token = idx == 0 ? "jwt_old" : "jwt_new_\(idx)"
                let avs = idx == 0 ? "avs_old" : "avs_new_\(idx)"
                return Stage5MockResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(
                        jsonObject: ["uid": "777", "username": "coalesce", "jwttoken": token],
                        timestamp: ts
                    ),
                    headers: ["Set-Cookie": "AVS=\(avs); path=/"]
                )
            case ("GET", "/favorite"):
                if request.header("Authorization") == "Bearer jwt_old" {
                    return Stage5MockResponse(
                        statusCode: 401,
                        data: Data(#"{"code":401,"errorMsg":"expired"}"#.utf8)
                    )
                }
                return Stage5MockResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(
                        jsonObject: ["list": [["id": "101", "name": "OK"]], "folder_list": [], "total": 1, "page": 1],
                        timestamp: ts
                    )
                )
            default:
                return Stage5MockResponse(statusCode: 404, data: Data())
            }
        }

        let appState = AppState(userDefaults: makeIsolatedUserDefaults())
        _ = try await appState.login(
            username: "coalesce",
            password: "secret",
            rememberPassword: true,
            apiClient: env.client,
            accountStore: accountStore
        )
        XCTAssertEqual(loginCount.current(), 1)

        let client = env.client
        async let r1 = appState.performAuthenticated(apiClient: client, accountStore: accountStore) {
            try await client.fetchFavorites(page: 1, folderId: "0", orderBy: .favoriteTime)
        }
        async let r2 = appState.performAuthenticated(apiClient: client, accountStore: accountStore) {
            try await client.fetchFavorites(page: 1, folderId: "0", orderBy: .favoriteTime)
        }
        async let r3 = appState.performAuthenticated(apiClient: client, accountStore: accountStore) {
            try await client.fetchFavorites(page: 1, folderId: "0", orderBy: .favoriteTime)
        }

        let results = try await [r1, r2, r3]
        XCTAssertEqual(results.map { $0.items.first?.id }, ["101", "101", "101"])
        // Exactly 1 initial login + 1 coalesced re-login across all 3 concurrent 401s.
        XCTAssertEqual(loginCount.current(), 2)
        XCTAssertEqual(appState.currentUser?.jwtToken, "jwt_new_1")
    }

    @MainActor
    func testSearchViewModelExternalSearchFilterResetTokenizationAndScopeGuardedRedirect() async throws {
        let ts = fixedTimestamp

        // 1. Multi-word and comma-separated excluded tag tokenization.
        XCTAssertEqual(
            SearchViewModel.composeEffectiveQuery(baseQuery: "原神", excludedTags: ["NTR 猎奇", "重口，血腥、#猎奇"]),
            "原神 -NTR -猎奇 -重口 -血腥"
        )

        let env = makeApiEnvironment { request, _ in
            XCTAssertEqual(request.path, "/search")
            let q = request.queryItems["search_query"] ?? ""
            return Stage5MockResponse(
                statusCode: 200,
                data: try Self.makeEncryptedEnvelope(
                    jsonObject: [
                        "search_query": q,
                        "total": 1,
                        "content": [
                            ["id": "555111", "name": "Result \(q)", "author": "40010", "tags": []]
                        ]
                    ],
                    timestamp: ts
                )
            )
        }

        let searchVM = SearchViewModel(apiClient: env.client, userDefaults: makeIsolatedUserDefaults())
        searchVM.addExcludedTag("NTR 猎奇, 重口")
        XCTAssertEqual(searchVM.excludedTags, ["NTR", "猎奇", "重口"])

        // 2. Scope-guarded and time-range-guarded direct car-plate redirect.
        searchVM.clearExcludedTags()
        searchVM.selectedScope = .author
        searchVM.query = "40010"
        searchVM.submitSearch(allowDirectRedirect: true)
        XCTAssertNil(searchVM.pendingDirectRoute)

        for _ in 0..<80 {
            if !searchVM.isLoading && searchVM.hasSearched { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let requestsAfterAuthor = await env.transport.requests()
        let authorScopeReq = try XCTUnwrap(requestsAfterAuthor.last)
        XCTAssertEqual(authorScopeReq.queryItems["search_query"], "40010")
        XCTAssertEqual(authorScopeReq.queryItems["main_tag"], String(JMSearchScope.author.rawValue))

        // Time-range filtered numeric search also skips direct car-plate redirect.
        searchVM.selectedScope = .all
        searchVM.selectedTimeRange = .week
        searchVM.query = "40010"
        searchVM.submitSearch(allowDirectRedirect: true)
        XCTAssertNil(searchVM.pendingDirectRoute)
        for _ in 0..<80 {
            let count = await env.transport.requests().count
            if !searchVM.isLoading && count >= 2 { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        // Default filters (.all / .all / no excluded tags) allow direct car-plate jump.
        searchVM.selectedTimeRange = .all
        searchVM.selectedScope = .all
        searchVM.query = "40010"
        searchVM.submitSearch(allowDirectRedirect: true)
        XCTAssertEqual(searchVM.consumePendingDirectRoute(), .album(id: "40010", summary: nil))

        // 3. applyExternalSearch resets stale timeRange, scope, and excludedTags.
        searchVM.selectedTimeRange = .month
        searchVM.selectedScope = .author
        searchVM.addExcludedTag("NTR")
        let countBeforeExternal = await env.transport.requests().count
        searchVM.applyExternalSearch(query: "纯爱", sort: .views, allowDirectRedirect: false)

        XCTAssertEqual(searchVM.selectedTimeRange, .all)
        XCTAssertEqual(searchVM.selectedScope, .all)
        XCTAssertTrue(searchVM.excludedTags.isEmpty)
        XCTAssertEqual(searchVM.selectedSort, .views)

        for _ in 0..<80 {
            let count = await env.transport.requests().count
            if !searchVM.isLoading && count > countBeforeExternal { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let requestsAfterExternal = await env.transport.requests()
        let externalReq = try XCTUnwrap(requestsAfterExternal.last)
        XCTAssertEqual(externalReq.queryItems["search_query"], "纯爱")
        XCTAssertEqual(externalReq.queryItems["t"], JMTimeRange.all.rawValue)
        XCTAssertEqual(externalReq.queryItems["main_tag"], String(JMSearchScope.all.rawValue))

        // 4. Hash-only query in AppState.openHomeSearch does not hide the root tab bar.
        let appState = AppState(userDefaults: makeIsolatedUserDefaults())
        appState.openHomeSearch(query: "###", sort: .latest)
        XCTAssertNil(appState.pendingHomeSearchRequest)
        XCTAssertFalse(appState.isHomeShowingSearchResults)
        XCTAssertTrue(appState.shouldShowRootTabBar)
    }

    @MainActor
    func testAlbumDetailDisplayLikesCommaFormattingAndOptimisticLikePreservation() async throws {
        let ts = fixedTimestamp
        let tempDir = try makeIsolatedTempDirectory()
        let accountStore = JMAccountStore(
            serviceName: "test.JMStage5FeatureTests.likes.comma.\(UUID().uuidString)",
            fallbackDirectoryURL: tempDir
        )
        let likeStep = Stage5AtomicCounter()
        let delayAlbumBox = Stage5AtomicFlag(false)
        let likesPayloadBox = Stage5AtomicString("1,234")
        let likedPayloadBox = Stage5AtomicFlag(false)

        let env = makeApiEnvironment { request, _ in
            switch (request.method, request.path) {
            case ("POST", "/login"):
                return Stage5MockResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(
                        jsonObject: ["uid": "616", "username": "commaUser", "jwttoken": "jwt_comma"],
                        timestamp: ts
                    ),
                    headers: ["Set-Cookie": "AVS=avs_comma; path=/"]
                )
            case ("GET", "/album"):
                if delayAlbumBox.get() {
                    try? await Task.sleep(for: .milliseconds(90))
                }
                let payload: [String: Any] = [
                    "id": 654999,
                    "name": "Comma Likes Album",
                    "author": ["Author C"],
                    "likes": likesPayloadBox.get(),
                    "series": [["id": "655000", "name": "第1话", "sort": 1]],
                    "series_id": "0",
                    "total_photos": "5",
                    "comment_total": "0",
                    "tags": [],
                    "works": [],
                    "actors": [],
                    "related_list": [],
                    "liked": likedPayloadBox.get(),
                    "is_favorite": false
                ]
                return Stage5MockResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts)
                )
            case ("POST", "/like"):
                let step = likeStep.next()
                let isLikedAfter = (step % 2 == 0)
                return Stage5MockResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(
                        jsonObject: ["status": "ok", "msg": "OK", "liked": isLikedAfter],
                        timestamp: ts
                    )
                )
            default:
                return Stage5MockResponse(statusCode: 404, data: Data())
            }
        }

        let appState = AppState(userDefaults: makeIsolatedUserDefaults())
        _ = try await appState.login(
            username: "commaUser",
            password: "pw",
            apiClient: env.client,
            accountStore: accountStore
        )

        // 1. Comma-formatted likes increment & decrement cleanly.
        let detailVM = AlbumDetailViewModel(
            albumId: "654999",
            appState: appState,
            apiClient: env.client,
            documentsURL: tempDir
        )
        await detailVM.load()
        XCTAssertEqual(detailVM.displayLikesText, "1,234")

        await detailVM.toggleLike()
        XCTAssertTrue(detailVM.isLiked)
        XCTAssertEqual(detailVM.displayLikesText, "1,235")

        await detailVM.toggleLike()
        XCTAssertFalse(detailVM.isLiked)
        XCTAssertEqual(detailVM.displayLikesText, "1,234")

        // 2. Boundary decrement "1,000" -> "999".
        likesPayloadBox.set("1,000")
        likedPayloadBox.set(true)
        await detailVM.load(force: true)
        XCTAssertEqual(detailVM.displayLikesText, "1,000")
        XCTAssertTrue(detailVM.isLiked)
        // Consume one toggle (step=2 -> liked=true) isn't a flip; force step=3 -> liked=false via fresh VM with unlike response.
        let unlikeEnv = makeApiEnvironment { request, _ in
            switch (request.method, request.path) {
            case ("GET", "/album"):
                return Stage5MockResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(
                        jsonObject: [
                            "id": 654998,
                            "name": "Boundary Album",
                            "author": [],
                            "likes": "1,000",
                            "series": [["id": "654997", "name": "第1话", "sort": 1]],
                            "series_id": "0",
                            "total_photos": "2",
                            "comment_total": "0",
                            "tags": [],
                            "works": [],
                            "actors": [],
                            "related_list": [],
                            "liked": true,
                            "is_favorite": false
                        ],
                        timestamp: ts
                    )
                )
            case ("POST", "/like"):
                return Stage5MockResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(
                        jsonObject: ["status": "ok", "msg": "已取消", "liked": false],
                        timestamp: ts
                    )
                )
            default:
                return Stage5MockResponse(statusCode: 404, data: Data())
            }
        }
        await unlikeEnv.client.updateAuthSession(jwtToken: "jwt_comma", avs: "avs_comma")
        let boundaryVM = AlbumDetailViewModel(
            albumId: "654998",
            appState: appState,
            apiClient: unlikeEnv.client,
            documentsURL: tempDir
        )
        await boundaryVM.load()
        await boundaryVM.toggleLike()
        XCTAssertFalse(boundaryVM.isLiked)
        XCTAssertEqual(boundaryVM.displayLikesText, "999")

        // 3. Optimistic like tap during background online refresh of an offline album is NOT clobbered.
        let offlineMetadata = JMOfflineMetadata(
            albumId: "654999",
            title: "Comma Likes Album",
            sanitizedTitle: "Comma Likes Album",
            authors: ["Author C"],
            albumDescription: "",
            tags: [],
            totalChapters: 1,
            totalPages: 5,
            chapters: [
                JMOfflineChapterMetadata(
                    chapterId: "655000",
                    chapterOrder: 1,
                    chapterTitle: "第1话",
                    pageCount: 5,
                    completedPages: 5,
                    isCompleted: true
                )
            ]
        )
        _ = try JMOfflineLocator.saveMetadata(offlineMetadata, documentsURL: tempDir)

        likesPayloadBox.set("1,234")
        likedPayloadBox.set(false)
        delayAlbumBox.set(true)

        let offlineFirstVM = AlbumDetailViewModel(
            albumId: "654999",
            initialSummary: JMAlbumSummary(id: "654999", name: "Comma Likes Album"),
            appState: appState,
            apiClient: env.client,
            documentsURL: tempDir
        )
        let loadTask = Task {
            await offlineFirstVM.load()
        }
        for _ in 0..<40 {
            if offlineFirstVM.detail != nil && offlineFirstVM.isOfflineDetail { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(offlineFirstVM.isOfflineDetail)

        await offlineFirstVM.toggleLike()
        XCTAssertTrue(offlineFirstVM.isLiked)

        await loadTask.value
        XCTAssertFalse(offlineFirstVM.isOfflineDetail)
        XCTAssertTrue(offlineFirstVM.isLiked)
        XCTAssertEqual(offlineFirstVM.displayLikesText, "1,235")
    }

    @MainActor
    func testAppStateFlushPendingHistorySavePersistsDebouncedUpdateImmediately() throws {
        let storeDir = try makeIsolatedTempDirectory()
        let storeURL = storeDir.appendingPathComponent("history-flush.sqlite")
        let config = ModelConfiguration(url: storeURL)
        let container = try ModelContainer(
            for: DownloadedAlbum.self,
            DownloadedChapter.self,
            ReadingHistoryEntry.self,
            configurations: config
        )

        let appState = AppState(userDefaults: makeIsolatedUserDefaults())
        appState.attachModelContext(container.mainContext)

        let chapters = [JMChapterSummary(id: "710001", sort: 1, name: "第1话")]
        appState.recordReadingProgress(
            albumId: "710000",
            albumTitle: "Flush Test Comic",
            chapterId: "710001",
            chapterTitle: "第1话",
            chapterSort: 1,
            pageIndex: 1,
            totalPages: 20,
            chapters: chapters
        )

        // Same-chapter page update is debounced (300ms) and leaves unsaved changes in mainContext.
        appState.recordReadingProgress(
            albumId: "710000",
            albumTitle: "Flush Test Comic",
            chapterId: "710001",
            chapterTitle: "第1话",
            chapterSort: 1,
            pageIndex: 7,
            totalPages: 20,
            chapters: chapters
        )
        XCTAssertTrue(container.mainContext.hasChanges)

        // Flushing immediately commits without waiting for the 300ms debounce timer.
        appState.flushPendingHistorySave()
        XCTAssertFalse(container.mainContext.hasChanges)

        let verificationContext = ModelContext(container)
        let fetched = try verificationContext.fetch(
            FetchDescriptor<ReadingHistoryEntry>(predicate: #Predicate { $0.albumId == "710000" })
        )
        XCTAssertEqual(fetched.first?.lastPageIndex, 7)
    }

    @MainActor
    func testDiscoveryViewModelCancelTasksResetsAllLoadingFlagsAndFilterSwitchClearsStaleItems() async throws {
        let ts = fixedTimestamp
        let slowDelayBox = Stage5AtomicFlag(true)
        let shouldFailFilterBox = Stage5AtomicFlag(false)

        let env = makeApiEnvironment { request, _ in
            if slowDelayBox.get() {
                try await Task.sleep(for: .seconds(2))
            }
            switch request.path {
            case "/categories":
                return Stage5MockResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(
                        jsonObject: [
                            "categories": [["id": "1", "name": "同人", "slug": "doujin", "total_albums": 10]],
                            "blocks": []
                        ],
                        timestamp: ts
                    )
                )
            case "/categories/filter":
                if shouldFailFilterBox.get() {
                    throw URLError(.timedOut)
                }
                let slug = request.queryItems["c"] ?? "0"
                return Stage5MockResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(
                        jsonObject: [
                            "total": 2,
                            "content": [
                                ["id": "\(slug)_1", "name": "Item 1"],
                                ["id": "\(slug)_2", "name": "Item 2"]
                            ]
                        ],
                        timestamp: ts
                    )
                )
            default:
                return Stage5MockResponse(statusCode: 404, data: Data())
            }
        }

        let vm = DiscoveryViewModel(mode: .categories, apiClient: env.client)
        vm.loadInitialIfNeeded()
        for _ in 0..<40 {
            if vm.isLoading && vm.isLoadingCategories { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(vm.isLoading)
        XCTAssertTrue(vm.isLoadingCategories)

        // Cancelling tasks mid-flight must immediately clear all loading flags so return never deadlocks.
        vm.cancelTasks()
        XCTAssertFalse(vm.isLoading)
        XCTAssertFalse(vm.isLoadingCategories)
        XCTAssertFalse(vm.isLoadingMore)

        // Reload succeeds once requests complete normally.
        slowDelayBox.set(false)
        vm.loadInitialIfNeeded()
        for _ in 0..<80 {
            if !vm.isLoading && vm.hasLoadedOnce && !vm.items.isEmpty { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(vm.items.map(\.id), ["0_1", "0_2"])

        // Switching category clears stale items immediately and exposes error if new filter fails.
        shouldFailFilterBox.set(true)
        vm.selectCategory(slug: "doujin")
        XCTAssertTrue(vm.items.isEmpty)
        for _ in 0..<80 {
            if !vm.isLoading && vm.errorMessage != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(vm.items.isEmpty)
        XCTAssertNotNil(vm.errorMessage)
    }

    @MainActor
    func testClipboardSelfCopiedAlbumIdExpiresWhenChangeCountChanges() {
        let appState = AppState(userDefaults: makeIsolatedUserDefaults())
        appState.isClipboardAutoSearchEnabled = false

        appState.registerSelfCopiedAlbumId("421926", pasteboardChangeCount: 100)
        // Same pasteboard changeCount keeps suppression active.
        appState.evaluateClipboardText("JM421926", pasteboardChangeCount: 100)
        XCTAssertNil(appState.detectedClipboardAlbumId)

        // Different changeCount with unrelated text expires the self-copied album ID.
        appState.evaluateClipboardText("hello world", pasteboardChangeCount: 101)
        XCTAssertNil(appState.detectedClipboardAlbumId)

        // Later external copy of the same album ID is now detected normally.
        appState.evaluateClipboardText("JM421926", pasteboardChangeCount: 102)
        XCTAssertEqual(appState.detectedClipboardAlbumId, "421926")

        // Direct changeCount bump with the same album ID also expires suppression.
        appState.registerSelfCopiedAlbumId("555666", pasteboardChangeCount: 200)
        appState.evaluateClipboardText("JM555666", pasteboardChangeCount: 200)
        XCTAssertNil(appState.detectedClipboardAlbumId)

        appState.evaluateClipboardText("JM555666", pasteboardChangeCount: 201)
        XCTAssertEqual(appState.detectedClipboardAlbumId, "555666")
    }

    @MainActor
    func testAlbumCommentsViewModelCancellationResetsFlagsAndUsesCumulativePagination() async throws {
        let ts = fixedTimestamp
        let slowBox = Stage5AtomicFlag(true)

        let env = makeApiEnvironment { request, _ in
            XCTAssertEqual(request.path, "/forum")
            if slowBox.get() {
                try await Task.sleep(for: .seconds(2))
            }
            let page = request.queryItems["page"] ?? "1"
            let list: [[String: Any]]
            switch page {
            case "1":
                list = [
                    ["CID": "1", "UID": "10", "username": "u1", "content": "c1", "parent_CID": "0"],
                    ["CID": "2", "UID": "11", "username": "u2", "content": "r1", "parent_CID": "1"],
                    ["CID": "3", "UID": "12", "username": "u3", "content": "c2", "parent_CID": "0"]
                ]
            case "2":
                list = [
                    ["CID": "4", "UID": "13", "username": "u4", "content": "c3", "parent_CID": "0"],
                    ["CID": "5", "UID": "14", "username": "u5", "content": "r2", "parent_CID": "4"],
                    ["CID": "6", "UID": "15", "username": "u6", "content": "r3", "parent_CID": "4"],
                    ["CID": "7", "UID": "16", "username": "u7", "content": "r4", "parent_CID": "4"]
                ]
            default:
                list = [
                    ["CID": "8", "UID": "17", "username": "u8", "content": "c4", "parent_CID": "0"]
                ]
            }
            return Stage5MockResponse(
                statusCode: 200,
                data: try Self.makeEncryptedEnvelope(
                    jsonObject: ["list": list, "total": 8, "page": Int(page) ?? 1],
                    timestamp: ts
                )
            )
        }

        let vm = AlbumCommentsViewModel(albumId: "421926", apiClient: env.client)

        // Cancelled reload resets isLoading via generation-guarded defer.
        let cancelledReload = Task {
            await vm.reload()
        }
        for _ in 0..<40 {
            if vm.isLoading { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(vm.isLoading)
        cancelledReload.cancel()
        await cancelledReload.value
        XCTAssertFalse(vm.isLoading)
        XCTAssertFalse(vm.isLoadingMore)

        // Cumulative count (page 1 = 3, page 2 = +4 -> 7 < 8) keeps hasMore = true even when page 2 * 4 >= 8.
        slowBox.set(false)
        await vm.reload()
        XCTAssertEqual(vm.totalCount, 8)
        XCTAssertTrue(vm.hasMore)

        await vm.loadNextPage()
        XCTAssertEqual(vm.currentPage, 2)
        XCTAssertTrue(vm.hasMore)

        await vm.loadNextPage()
        XCTAssertEqual(vm.currentPage, 3)
        XCTAssertFalse(vm.hasMore)
    }

    // MARK: - Plan B: AppState Custom Domains & Concurrent Speed-Testing

    @MainActor
    func testAppStateCustomApiAndImageDomainAddRemoveAndLatencyPruning() async {
        let appState = AppState(userDefaults: makeIsolatedUserDefaults())
        let suiteName = "test.JMStage5FeatureTests.customdomains.\(UUID().uuidString)"
        addTeardownBlock {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }

        let transport = Stage5MockTransport { _, _ in
            Stage5MockResponse(statusCode: 200, data: Data())
        }
        let domainManager = JMDomainManager(transport: transport, userDefaultsSuiteName: suiteName)

        // 1. Custom API domain: invalid rejected, valid added, selected, then removed with latency pruning & fallback.
        let invalidApi = await appState.addCustomApiDomain("bad host", domainManager: domainManager)
        XCTAssertNil(invalidApi)

        let addedApi = await appState.addCustomApiDomain(
            "https://API-STAGE5.EXAMPLE.COM/path",
            domainManager: domainManager
        )
        XCTAssertEqual(addedApi, "api-stage5.example.com")
        let customApiList = await domainManager.customApiDomains()
        XCTAssertEqual(customApiList, ["api-stage5.example.com"])

        await appState.selectApiDomain("api-stage5.example.com", domainManager: domainManager)
        XCTAssertEqual(appState.currentApiDomain, "api-stage5.example.com")

        let builtinApi = JMConstants.builtinApiDomains[0]
        appState.apiDomainLatencies["api-stage5.example.com"] = JMDomainLatency(
            domain: "api-stage5.example.com",
            latencyMs: 32.0,
            isReachable: true,
            statusCode: 200
        )
        appState.apiDomainLatencies[builtinApi] = JMDomainLatency(
            domain: builtinApi,
            latencyMs: 65.0,
            isReachable: true,
            statusCode: 200
        )

        await appState.removeCustomApiDomain("API-STAGE5.EXAMPLE.COM", domainManager: domainManager)
        let customApiAfterRemove = await domainManager.customApiDomains()
        let apiPoolAfterRemove = await domainManager.apiDomains()
        let resolvedApi = await domainManager.currentApiDomain()
        XCTAssertTrue(customApiAfterRemove.isEmpty)
        XCTAssertFalse(apiPoolAfterRemove.contains("api-stage5.example.com"))
        XCTAssertNil(appState.apiDomainLatencies["api-stage5.example.com"])
        XCTAssertNotNil(appState.apiDomainLatencies[builtinApi])
        XCTAssertEqual(appState.currentApiDomain, resolvedApi)
        XCTAssertNotEqual(appState.currentApiDomain, "api-stage5.example.com")

        // 2. Custom image domain: invalid rejected, valid added, selected, then removed with latency pruning & fallback.
        let invalidImg = await appState.addCustomImageDomain("not-a-domain", domainManager: domainManager)
        XCTAssertNil(invalidImg)

        let addedImg = await appState.addCustomImageDomain(
            "https://CDN-STAGE5.EXAMPLE.COM/media",
            domainManager: domainManager
        )
        XCTAssertEqual(addedImg, "cdn-stage5.example.com")
        let customImgList = await domainManager.customImageDomains()
        XCTAssertEqual(customImgList, ["cdn-stage5.example.com"])

        await appState.selectImageDomain("cdn-stage5.example.com", domainManager: domainManager)
        XCTAssertEqual(appState.currentImageDomain, "cdn-stage5.example.com")

        let builtinImg = JMConstants.builtinImageDomains[0]
        appState.imageDomainLatencies["cdn-stage5.example.com"] = JMDomainLatency(
            domain: "cdn-stage5.example.com",
            latencyMs: 28.0,
            isReachable: true,
            statusCode: 200
        )
        appState.imageDomainLatencies[builtinImg] = JMDomainLatency(
            domain: builtinImg,
            latencyMs: 74.0,
            isReachable: true,
            statusCode: 200
        )

        await appState.removeCustomImageDomain("cdn-stage5.example.com", domainManager: domainManager)
        let customImgAfterRemove = await domainManager.customImageDomains()
        let imgPoolAfterRemove = await domainManager.imageDomains()
        let resolvedImg = await domainManager.currentImageDomain()
        XCTAssertTrue(customImgAfterRemove.isEmpty)
        XCTAssertFalse(imgPoolAfterRemove.contains("cdn-stage5.example.com"))
        XCTAssertNil(appState.imageDomainLatencies["cdn-stage5.example.com"])
        XCTAssertNotNil(appState.imageDomainLatencies[builtinImg])
        XCTAssertEqual(appState.currentImageDomain, resolvedImg)
        XCTAssertNotEqual(appState.currentImageDomain, "cdn-stage5.example.com")
    }

    @MainActor
    func testAppStateMeasureAllDomainsConcurrentlyMeasuresBothPoolsAndRemeasuresOnNewShunts() async throws {
        let ts = fixedTimestamp
        let fixedDate = Date(timeIntervalSince1970: TimeInterval(ts))
        let tinyJPEG = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])
        let chapterPayload = try Self.makeEncryptedEnvelope(
            jsonObject: [
                "id": JMDomainManager.latencyProbeChapterId,
                "name": "Probe Chapter",
                "series": [],
                "images": ["00001.webp"]
            ],
            timestamp: ts
        )
        let d0 = JMConstants.builtinApiDomains[0]
        let d1 = JMConstants.builtinApiDomains[1]
        let img2 = JMConstants.builtinImageDomains[2]

        // Case 1: app_shunts discovers a new image host not in initial image pool -> triggers image re-measurement.
        let initialImageProbeStartedGate = Stage5AsyncGate()
        let suite1 = "test.JMStage5FeatureTests.measureall.shunt.\(UUID().uuidString)"
        addTeardownBlock {
            Task {
                await initialImageProbeStartedGate.open()
            }
            UserDefaults(suiteName: suite1)?.removePersistentDomain(forName: suite1)
            UserDefaults.standard.removePersistentDomain(forName: suite1)
        }
        let transport1 = Stage5MockTransport { request, _ in
            let host = request.url.host ?? ""
            switch request.path {
            case "/chapter":
                // Guarantee initialImageBranch has snapshotted the pre-shunt imagePool before API branch discovers shunts.
                await initialImageProbeStartedGate.wait()
                if host == d1 {
                    try await Task.sleep(for: .milliseconds(5))
                    return Stage5MockResponse(statusCode: 200, data: chapterPayload)
                }
                if host == d0 {
                    try await Task.sleep(for: .milliseconds(45))
                    return Stage5MockResponse(statusCode: 200, data: chapterPayload)
                }
                return Stage5MockResponse(statusCode: 503, data: Data())
            case "/setting":
                if let shunt = request.queryItems["app_img_shunt"] {
                    let shuntHost = shunt == "1"
                        ? "https://cdn-shunt-fast.example.com/"
                        : "https://\(JMConstants.builtinImageDomains[1])/"
                    return Stage5MockResponse(
                        statusCode: 200,
                        data: try Self.makeEncryptedEnvelope(
                            jsonObject: ["img_host": shuntHost],
                            timestamp: ts
                        )
                    )
                }
                return Stage5MockResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(
                        jsonObject: [
                            "jm3_version": "2.3.0",
                            "img_host": "https://\(JMConstants.builtinImageDomains[0])/",
                            "app_shunts": [
                                ["key": 1, "title": "线路一"],
                                ["key": 2, "title": "线路二"]
                            ]
                        ],
                        timestamp: ts
                    )
                )
            case "/media/albums/1203553_3x4.jpg":
                await initialImageProbeStartedGate.open()
                if host == "cdn-shunt-fast.example.com" {
                    try await Task.sleep(for: .milliseconds(2))
                    return Stage5MockResponse(statusCode: 200, data: tinyJPEG)
                }
                if host == img2 {
                    try await Task.sleep(for: .milliseconds(40))
                    return Stage5MockResponse(statusCode: 200, data: tinyJPEG)
                }
                return Stage5MockResponse(statusCode: 503, data: Data())
            default:
                return Stage5MockResponse(statusCode: 404, data: Data())
            }
        }
        let domainManager1 = JMDomainManager(
            transport: transport1,
            userDefaultsSuiteName: suite1,
            now: { fixedDate }
        )
        let apiClient1 = JMApiClient(
            domainManager: domainManager1,
            transport: transport1,
            appVersion: JMConstants.appVersion,
            timestampProvider: { ts }
        )
        let appState1 = AppState(userDefaults: makeIsolatedUserDefaults())
        XCTAssertFalse(appState1.isMeasuringDomains)

        let outcome1 = await appState1.measureAllDomainsConcurrently(
            domainManager: domainManager1,
            apiClient: apiClient1
        )
        XCTAssertFalse(appState1.isMeasuringDomains)
        XCTAssertEqual(outcome1.apiResults.count, JMConstants.builtinApiDomains.count)
        XCTAssertEqual(outcome1.apiResults.first?.domain, d1)
        XCTAssertEqual(appState1.currentApiDomain, d1)
        XCTAssertEqual(appState1.apiDomainLatencies[d1]?.isReachable, true)
        XCTAssertEqual(appState1.appVersion, "2.3.0")

        // Newly discovered shunt host must be present in final measured results and promoted as fastest.
        XCTAssertTrue(outcome1.imageResults.contains { $0.domain == "cdn-shunt-fast.example.com" && $0.isReachable })
        XCTAssertEqual(outcome1.imageResults.first?.domain, "cdn-shunt-fast.example.com")
        XCTAssertEqual(appState1.currentImageDomain, "cdn-shunt-fast.example.com")
        XCTAssertEqual(appState1.imageDomainLatencies["cdn-shunt-fast.example.com"]?.isReachable, true)

        let requests1 = await transport1.requests()
        let img2ProbeCount = requests1.filter {
            $0.path == "/media/albums/1203553_3x4.jpg" && $0.url.host == img2
        }.count
        XCTAssertEqual(img2ProbeCount, 2, "Image pool must be re-measured once new shunt host is discovered")

        // Case 2: No new image hosts discovered -> image pool is measured only once.
        let suite2 = "test.JMStage5FeatureTests.measureall.noshunt.\(UUID().uuidString)"
        addTeardownBlock {
            UserDefaults(suiteName: suite2)?.removePersistentDomain(forName: suite2)
            UserDefaults.standard.removePersistentDomain(forName: suite2)
        }
        let transport2 = Stage5MockTransport { request, _ in
            let host = request.url.host ?? ""
            switch request.path {
            case "/chapter":
                return host == d0
                    ? Stage5MockResponse(statusCode: 200, data: chapterPayload)
                    : Stage5MockResponse(statusCode: 503, data: Data())
            case "/setting":
                return Stage5MockResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(
                        jsonObject: [
                            "jm3_version": JMConstants.appVersion,
                            "img_host": "https://\(JMConstants.builtinImageDomains[0])/",
                            "app_shunts": []
                        ],
                        timestamp: ts
                    )
                )
            case "/media/albums/1203553_3x4.jpg":
                return host == img2
                    ? Stage5MockResponse(statusCode: 200, data: tinyJPEG)
                    : Stage5MockResponse(statusCode: 503, data: Data())
            default:
                return Stage5MockResponse(statusCode: 404, data: Data())
            }
        }
        let domainManager2 = JMDomainManager(
            transport: transport2,
            userDefaultsSuiteName: suite2,
            now: { fixedDate }
        )
        let apiClient2 = JMApiClient(
            domainManager: domainManager2,
            transport: transport2,
            appVersion: JMConstants.appVersion,
            timestampProvider: { ts }
        )
        let appState2 = AppState(userDefaults: makeIsolatedUserDefaults())
        let outcome2 = await appState2.measureAllDomainsConcurrently(
            domainManager: domainManager2,
            apiClient: apiClient2
        )
        XCTAssertFalse(appState2.isMeasuringDomains)
        XCTAssertEqual(outcome2.apiResults.first?.domain, d0)
        XCTAssertEqual(outcome2.imageResults.first?.domain, img2)
        XCTAssertEqual(appState2.currentImageDomain, img2)

        let requests2 = await transport2.requests()
        let totalImageProbes2 = requests2.filter { $0.path == "/media/albums/1203553_3x4.jpg" }.count
        XCTAssertEqual(totalImageProbes2, JMConstants.builtinImageDomains.count, "Image pool should not be re-measured when no new shunt host was discovered")
    }

    @MainActor
    func testAppStateIsMeasuringDomainsRefCountsOverlappingAndConcurrentMeasurements() async throws {
        let ts = fixedTimestamp
        let fixedDate = Date(timeIntervalSince1970: TimeInterval(ts))
        let tinyJPEG = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])
        let chapterPayload = try Self.makeEncryptedEnvelope(
            jsonObject: [
                "id": JMDomainManager.latencyProbeChapterId,
                "name": "Probe Chapter",
                "series": [],
                "images": ["00001.webp"]
            ],
            timestamp: ts
        )
        let emptySettingPayload = try Self.makeEncryptedEnvelope(
            jsonObject: ["jm3_version": JMConstants.appVersion, "app_shunts": []],
            timestamp: ts
        )

        let apiStartedGate = Stage5AsyncGate()
        let apiReleaseGate = Stage5AsyncGate()
        let imageStartedGate = Stage5AsyncGate()
        let imageReleaseGate = Stage5AsyncGate()

        let suite1 = "test.JMStage5FeatureTests.refcount.1.\(UUID().uuidString)"
        let suite2 = "test.JMStage5FeatureTests.refcount.2.\(UUID().uuidString)"
        addTeardownBlock {
            Task {
                await apiStartedGate.open()
                await apiReleaseGate.open()
                await imageStartedGate.open()
                await imageReleaseGate.open()
            }
            UserDefaults(suiteName: suite1)?.removePersistentDomain(forName: suite1)
            UserDefaults(suiteName: suite2)?.removePersistentDomain(forName: suite2)
            UserDefaults.standard.removePersistentDomain(forName: suite1)
            UserDefaults.standard.removePersistentDomain(forName: suite2)
        }

        let transport1 = Stage5MockTransport { request, _ in
            switch request.path {
            case "/chapter":
                await apiStartedGate.open()
                await apiReleaseGate.wait()
                return Stage5MockResponse(statusCode: 200, data: chapterPayload)
            case "/setting":
                return Stage5MockResponse(statusCode: 200, data: emptySettingPayload)
            default:
                return Stage5MockResponse(statusCode: 200, data: tinyJPEG)
            }
        }
        let transport2 = Stage5MockTransport { _, _ in
            await imageStartedGate.open()
            await imageReleaseGate.wait()
            return Stage5MockResponse(statusCode: 200, data: tinyJPEG)
        }

        let domainManager1 = JMDomainManager(
            transport: transport1,
            userDefaultsSuiteName: suite1,
            now: { fixedDate }
        )
        let apiClient1 = JMApiClient(
            domainManager: domainManager1,
            transport: transport1,
            appVersion: JMConstants.appVersion,
            timestampProvider: { ts }
        )
        let domainManager2 = JMDomainManager(
            transport: transport2,
            userDefaultsSuiteName: suite2,
            now: { fixedDate }
        )

        let appState = AppState(userDefaults: makeIsolatedUserDefaults())
        XCTAssertFalse(appState.isMeasuringDomains)

        // Start concurrent API+Image measurement; stays in-flight on apiReleaseGate.
        let concurrentTask = Task {
            await appState.measureAllDomainsConcurrently(
                domainManager: domainManager1,
                apiClient: apiClient1
            )
        }
        await apiStartedGate.wait()
        XCTAssertTrue(appState.isMeasuringDomains)

        // Start overlapping image-only measurement while first measurement is still in-flight.
        let overlappingTask = Task {
            await appState.measureAndSelectFastestImageDomain(domainManager: domainManager2)
        }
        await imageStartedGate.wait()
        XCTAssertTrue(appState.isMeasuringDomains)

        // Finishing the overlapping measurement first must NOT clear isMeasuringDomains prematurely.
        await imageReleaseGate.open()
        _ = await overlappingTask.value
        XCTAssertTrue(appState.isMeasuringDomains, "isMeasuringDomains must remain true while another measurement is active")

        // Once the remaining measurement finishes, isMeasuringDomains returns to false.
        await apiReleaseGate.open()
        _ = await concurrentTask.value
        XCTAssertFalse(appState.isMeasuringDomains)
    }

    private static func makeEncryptedDomainServerPayload(servers: [String]) throws -> Data {
        let payloadObject: [String: [String]] = ["Server": servers]
        let jsonData = try JSONEncoder().encode(payloadObject)
        let key = Data(JMCrypto.md5Hex(JMConstants.domainServerSecret).utf8)
        let cipher = try JMCrypto.encryptAES256ECB(data: jsonData, key: key)
        return Data(cipher.base64EncodedString().utf8)
    }

    @MainActor
    func testAppStateSyncNetworkStateDeduplicatesBypassesCacheWarmsUpAndPreservesExplicitSelection() async throws {
        let ts = fixedTimestamp
        let fixedDate = Date(timeIntervalSince1970: TimeInterval(ts))
        let serverURL = "https://svr1.sync.test/newsvr-2025.txt"
        let domainServerPayload = try Self.makeEncryptedDomainServerPayload(servers: ["api-synced.example.com"])

        let settingStartedGate = Stage5AsyncGate()
        let settingReleaseGate = Stage5AsyncGate()
        let shuntReleaseGate = Stage5AsyncGate()
        let shuntDoneGate = Stage5AsyncGate()
        let apiHeadGate = Stage5AsyncGate()
        let imgHeadGate = Stage5AsyncGate()

        let suiteName = "test.JMStage5FeatureTests.syncnetwork.\(UUID().uuidString)"
        addTeardownBlock {
            Task {
                await settingStartedGate.open()
                await settingReleaseGate.open()
                await shuntReleaseGate.open()
                await shuntDoneGate.open()
                await apiHeadGate.open()
                await imgHeadGate.open()
            }
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }

        let transport = Stage5MockTransport { request, _ in
            if request.url.absoluteString == serverURL {
                return Stage5MockResponse(statusCode: 200, data: domainServerPayload)
            }
            if request.method == "HEAD" {
                if request.path == "/setting" {
                    await apiHeadGate.open()
                } else if request.path == "/media/albums/1203553_3x4.jpg" {
                    await imgHeadGate.open()
                }
                return Stage5MockResponse(statusCode: 200, data: Data())
            }
            if request.path == "/setting" {
                if request.queryItems["app_img_shunt"] == "1" {
                    await shuntReleaseGate.wait()
                    await shuntDoneGate.open()
                    return Stage5MockResponse(
                        statusCode: 200,
                        data: try Self.makeEncryptedEnvelope(
                            jsonObject: ["img_host": "https://cdn-sync-shunt.example.com/"],
                            timestamp: ts
                        )
                    )
                }
                await settingStartedGate.open()
                await settingReleaseGate.wait()
                return Stage5MockResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(
                        jsonObject: [
                            "jm3_version": "2.4.0",
                            "img_host": "https://cdn-sync-server.example.com/",
                            "app_shunts": [
                                ["key": 1, "title": "线路一"]
                            ]
                        ],
                        timestamp: ts
                    )
                )
            }
            return Stage5MockResponse(statusCode: 404, data: Data())
        }

        let domainManager = JMDomainManager(
            transport: transport,
            userDefaultsSuiteName: suiteName,
            domainServerURLs: [serverURL],
            now: { fixedDate }
        )
        let apiClient = JMApiClient(
            domainManager: domainManager,
            transport: transport,
            appVersion: JMConstants.appVersion,
            timestampProvider: { ts }
        )
        let appState = AppState(userDefaults: makeIsolatedUserDefaults())

        // User explicitly selects a CDN before syncNetworkState runs.
        let explicitImg = JMConstants.builtinImageDomains[2]
        await domainManager.selectImageDomain(explicitImg)

        // Launch two concurrent syncNetworkState calls; second call must coalesce onto first task.
        let sync1 = Task {
            await appState.syncNetworkState(domainManager: domainManager, apiClient: apiClient)
        }
        await settingStartedGate.wait()
        let sync2 = Task {
            await appState.syncNetworkState(domainManager: domainManager, apiClient: apiClient)
        }
        await Task.yield()
        await settingReleaseGate.open()

        // syncNetworkState must return promptly without blocking on background shunt discovery (held on shuntReleaseGate).
        await sync1.value
        await sync2.value

        XCTAssertEqual(appState.currentApiDomain, "api-synced.example.com")
        XCTAssertEqual(appState.currentImageDomain, explicitImg)
        XCTAssertEqual(appState.appVersion, "2.4.0")

        // Release background shunt discovery and wait for both shunt discovery & HEAD warmups to complete.
        await shuntReleaseGate.open()
        await shuntDoneGate.wait()
        await apiHeadGate.wait()
        await imgHeadGate.wait()
        for _ in 0..<40 {
            let pool = await domainManager.imageDomains()
            if pool.contains("cdn-sync-shunt.example.com") {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }

        // Explicit image selection must remain preserved while server + shunt hosts were added to the pool.
        let activeImg = await domainManager.currentImageDomain()
        let imgPool = await domainManager.imageDomains()
        XCTAssertEqual(activeImg, explicitImg)
        XCTAssertEqual(appState.currentImageDomain, explicitImg)
        XCTAssertTrue(imgPool.contains("cdn-sync-server.example.com"))
        XCTAssertTrue(imgPool.contains("cdn-sync-shunt.example.com"))

        // Verify deduplication, bypassCache: true (`t=<ts>`), and HEAD warmups.
        let requests = await transport.requests()
        let primarySettingRequests = requests.filter {
            $0.method == "GET" && $0.path == "/setting" && $0.queryItems["app_img_shunt"] == nil
        }
        XCTAssertEqual(primarySettingRequests.count, 1, "Concurrent syncNetworkState calls must deduplicate")
        XCTAssertEqual(primarySettingRequests.first?.queryItems["t"], String(ts))

        let headRequests = requests.filter { $0.method == "HEAD" }
        XCTAssertTrue(headRequests.contains { $0.path == "/setting" && $0.url.host == "api-synced.example.com" })
        XCTAssertTrue(headRequests.contains { $0.path == "/media/albums/1203553_3x4.jpg" && $0.url.host == explicitImg })
    }

    @MainActor
    func testAppStateMeasureAllDomainsConcurrentlyRetriesAfterRefreshAndProtectsMidMeasurementUserSelection() async throws {
        let ts = fixedTimestamp
        let fixedDate = Date(timeIntervalSince1970: TimeInterval(ts))
        let tinyJPEG = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])
        let chapterPayload = try Self.makeEncryptedEnvelope(
            jsonObject: [
                "id": JMDomainManager.latencyProbeChapterId,
                "name": "Probe Chapter",
                "series": [],
                "images": ["00001.webp"]
            ],
            timestamp: ts
        )
        let emptySettingPayload = try Self.makeEncryptedEnvelope(
            jsonObject: ["jm3_version": JMConstants.appVersion, "app_shunts": []],
            timestamp: ts
        )

        // Part A: All initial API domains unreachable -> refreshApiDomains(force: true) -> Phase 2 API retry succeeds.
        let serverURLA = "https://svr1.retry-a.test/newsvr-2025.txt"
        let remotePayloadA = try Self.makeEncryptedDomainServerPayload(servers: ["api-recovered-retry.example.com"])
        let suiteA = "test.JMStage5FeatureTests.measureall.retrya.\(UUID().uuidString)"
        addTeardownBlock {
            UserDefaults(suiteName: suiteA)?.removePersistentDomain(forName: suiteA)
            UserDefaults.standard.removePersistentDomain(forName: suiteA)
        }
        let transportA = Stage5MockTransport { request, _ in
            if request.url.absoluteString == serverURLA {
                return Stage5MockResponse(statusCode: 200, data: remotePayloadA)
            }
            let host = request.url.host ?? ""
            switch request.path {
            case "/chapter":
                return host == "api-recovered-retry.example.com"
                    ? Stage5MockResponse(statusCode: 200, data: chapterPayload)
                    : Stage5MockResponse(statusCode: 503, data: Data())
            case "/setting":
                return Stage5MockResponse(statusCode: 200, data: emptySettingPayload)
            case "/media/albums/1203553_3x4.jpg":
                return host == JMConstants.builtinImageDomains[0]
                    ? Stage5MockResponse(statusCode: 200, data: tinyJPEG)
                    : Stage5MockResponse(statusCode: 503, data: Data())
            default:
                return Stage5MockResponse(statusCode: 404, data: Data())
            }
        }
        let domainManagerA = JMDomainManager(
            transport: transportA,
            userDefaultsSuiteName: suiteA,
            domainServerURLs: [serverURLA],
            now: { fixedDate }
        )
        let apiClientA = JMApiClient(
            domainManager: domainManagerA,
            transport: transportA,
            appVersion: JMConstants.appVersion,
            timestampProvider: { ts }
        )
        let appStateA = AppState(userDefaults: makeIsolatedUserDefaults())

        let outcomeA = await appStateA.measureAllDomainsConcurrently(
            domainManager: domainManagerA,
            apiClient: apiClientA
        )
        XCTAssertFalse(appStateA.isMeasuringDomains)
        XCTAssertEqual(outcomeA.apiResults.first?.domain, "api-recovered-retry.example.com")
        XCTAssertEqual(outcomeA.apiResults.first?.isReachable, true)
        XCTAssertEqual(appStateA.currentApiDomain, "api-recovered-retry.example.com")
        XCTAssertEqual(appStateA.apiDomainLatencies["api-recovered-retry.example.com"]?.isReachable, true)

        let refreshCallsA = (await transportA.requests()).filter { $0.url.absoluteString == serverURLA }
        XCTAssertEqual(refreshCallsA.count, 1)

        // Part B: Mid-measurement explicit user selection protects BOTH Phase 2 API retry AND Phase 2 shunt image re-measure (#18 #1).
        let serverURLB = "https://svr1.retry-b.test/newsvr-2025.txt"
        let userChosenApi = JMConstants.builtinApiDomains[2]
        let userChosenImg = JMConstants.builtinImageDomains[3]
        let remotePayloadB = try Self.makeEncryptedDomainServerPayload(
            servers: ["api-phase2-fast.example.com", userChosenApi]
        )

        let phase1ApiStartedGate = Stage5AsyncGate()
        let phase1ApiReleaseGate = Stage5AsyncGate()
        let initialImageStartedGate = Stage5AsyncGate()

        let suiteB = "test.JMStage5FeatureTests.measureall.retryb.\(UUID().uuidString)"
        addTeardownBlock {
            Task {
                await phase1ApiStartedGate.open()
                await phase1ApiReleaseGate.open()
                await initialImageStartedGate.open()
            }
            UserDefaults(suiteName: suiteB)?.removePersistentDomain(forName: suiteB)
            UserDefaults.standard.removePersistentDomain(forName: suiteB)
        }

        let transportB = Stage5MockTransport { request, _ in
            if request.url.absoluteString == serverURLB {
                return Stage5MockResponse(statusCode: 200, data: remotePayloadB)
            }
            if request.method == "HEAD" {
                return Stage5MockResponse(statusCode: 200, data: Data())
            }
            let host = request.url.host ?? ""
            switch request.path {
            case "/chapter":
                if host == "api-phase2-fast.example.com" {
                    try await Task.sleep(for: .milliseconds(2))
                    return Stage5MockResponse(statusCode: 200, data: chapterPayload)
                }
                await phase1ApiStartedGate.open()
                await phase1ApiReleaseGate.wait()
                return Stage5MockResponse(statusCode: 503, data: Data())
            case "/setting":
                if request.queryItems["app_img_shunt"] == "1" {
                    return Stage5MockResponse(
                        statusCode: 200,
                        data: try Self.makeEncryptedEnvelope(
                            jsonObject: ["img_host": "https://cdn-phase2-shunt-fast.example.com/"],
                            timestamp: ts
                        )
                    )
                }
                return Stage5MockResponse(
                    statusCode: 200,
                    data: try Self.makeEncryptedEnvelope(
                        jsonObject: [
                            "jm3_version": JMConstants.appVersion,
                            "img_host": "https://\(JMConstants.builtinImageDomains[0])/",
                            "app_shunts": [["key": 1, "title": "线路1"]]
                        ],
                        timestamp: ts
                    )
                )
            case "/media/albums/1203553_3x4.jpg":
                await initialImageStartedGate.open()
                if host == "cdn-phase2-shunt-fast.example.com" {
                    try await Task.sleep(for: .milliseconds(2))
                    return Stage5MockResponse(statusCode: 200, data: tinyJPEG)
                }
                if host == userChosenImg {
                    try await Task.sleep(for: .milliseconds(35))
                    return Stage5MockResponse(statusCode: 200, data: tinyJPEG)
                }
                return Stage5MockResponse(statusCode: 503, data: Data())
            default:
                return Stage5MockResponse(statusCode: 404, data: Data())
            }
        }
        let domainManagerB = JMDomainManager(
            transport: transportB,
            userDefaultsSuiteName: suiteB,
            domainServerURLs: [serverURLB],
            now: { fixedDate }
        )
        let apiClientB = JMApiClient(
            domainManager: domainManagerB,
            transport: transportB,
            appVersion: JMConstants.appVersion,
            timestampProvider: { ts }
        )
        let appStateB = AppState(userDefaults: makeIsolatedUserDefaults())

        let measureTask = Task {
            await appStateB.measureAllDomainsConcurrently(
                domainManager: domainManagerB,
                apiClient: apiClientB
            )
        }
        await phase1ApiStartedGate.wait()
        await initialImageStartedGate.wait()

        // User explicitly selects API & image domains while Phase 1 is in flight.
        await appStateB.selectApiDomain(userChosenApi, domainManager: domainManagerB)
        await appStateB.selectImageDomain(userChosenImg, domainManager: domainManagerB)

        // Release Phase 1 API probes so Phase 2 API retry & Phase 2 post-shunt image re-measure both execute.
        await phase1ApiReleaseGate.open()
        let outcomeB = await measureTask.value

        XCTAssertFalse(appStateB.isMeasuringDomains)
        // Phase 2 still measured and recorded the faster hosts in latency results...
        XCTAssertEqual(outcomeB.apiResults.first?.domain, "api-phase2-fast.example.com")
        XCTAssertEqual(appStateB.apiDomainLatencies["api-phase2-fast.example.com"]?.isReachable, true)
        XCTAssertEqual(outcomeB.imageResults.first?.domain, "cdn-phase2-shunt-fast.example.com")
        XCTAssertEqual(appStateB.imageDomainLatencies["cdn-phase2-shunt-fast.example.com"]?.isReachable, true)
        // ...while preserving the user's mid-measurement explicit selections!
        XCTAssertEqual(appStateB.currentApiDomain, userChosenApi)
        let persistedApiB = await domainManagerB.currentApiDomain()
        XCTAssertEqual(persistedApiB, userChosenApi)
        XCTAssertEqual(appStateB.currentImageDomain, userChosenImg)
        let persistedImgB = await domainManagerB.currentImageDomain()
        XCTAssertEqual(persistedImgB, userChosenImg)
    }

    // MARK: - 14. In-App Update (GitHub Releases & LiveContainer)

    private func makeIsolatedUpdateSuiteName(_ label: String) -> String {
        let suiteName = "test.JMStage5FeatureTests.update.\(label).\(UUID().uuidString)"
        addTeardownBlock {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }
        return suiteName
    }

    private func makeMockDownloadSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Stage5MockDownloadURLProtocol.self]
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        let session = URLSession(configuration: configuration)
        addTeardownBlock {
            session.invalidateAndCancel()
        }
        return session
    }

    private func registerMockDownloadRoute(
        host: String,
        behavior: Stage5MockDownloadBehavior,
        onStarted: (@Sendable () -> Void)? = nil,
        onStopped: (@Sendable () -> Void)? = nil
    ) {
        Stage5MockDownloadProtocolRegistry.shared.register(
            host: host,
            behavior: behavior,
            onStarted: onStarted,
            onStopped: onStopped
        )
        addTeardownBlock {
            Stage5MockDownloadProtocolRegistry.shared.unregister(host: host)
        }
    }

    private static func makeGitHubAssetPayload(
        name: String,
        downloadURL: String,
        size: Int64 = 196_608,
        state: String = "uploaded"
    ) -> [String: Any] {
        [
            "name": name,
            "size": size,
            "browser_download_url": downloadURL,
            "state": state
        ]
    }

    private static func makeGitHubReleasePayload(
        tagName: String,
        name: String? = nil,
        body: String = "",
        publishedAt: String? = "2027-01-01T10:00:00Z",
        htmlURL: String? = nil,
        draft: Bool = false,
        prerelease: Bool = false,
        assets: [[String: Any]] = []
    ) -> [String: Any] {
        var payload: [String: Any] = [
            "tag_name": tagName,
            "name": name ?? tagName,
            "body": body,
            "html_url": htmlURL ?? "https://github.com/Cart042/JMReader/releases/tag/\(tagName)",
            "draft": draft,
            "prerelease": prerelease,
            "assets": assets
        ]
        if let publishedAt {
            payload["published_at"] = publishedAt
        }
        return payload
    }

    private static func encodeJSONData(_ object: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: object)
    }

    private static func makeValidMockIPAData(byteCount: Int = 192 * 1024) -> Data {
        let totalCount = max(4, byteCount)
        var bytes = [UInt8](repeating: 0x2A, count: totalCount)
        bytes[0] = 0x50 // 'P'
        bytes[1] = 0x4B // 'K'
        bytes[2] = 0x03
        bytes[3] = 0x04
        for idx in 4..<totalCount {
            bytes[idx] = UInt8(idx & 0xFF)
        }
        return Data(bytes)
    }

    func testAppVersionComparatorNormalizeAndCompareSemVerRules() {
        // normalize strips leading v/V only when bare or followed by an ASCII digit (after optional whitespace).
        XCTAssertEqual(JMAppVersionComparator.normalize("  v1.2.3 \n"), "1.2.3")
        XCTAssertEqual(JMAppVersionComparator.normalize("\tV2.10.0-beta.1  "), "2.10.0-beta.1")
        XCTAssertEqual(JMAppVersionComparator.normalize("v 1.5.0 "), "1.5.0")
        XCTAssertEqual(JMAppVersionComparator.normalize("1.2.0"), "1.2.0")
        XCTAssertEqual(JMAppVersionComparator.normalize("   "), "")
        XCTAssertEqual(JMAppVersionComparator.normalize("v"), "")
        XCTAssertEqual(JMAppVersionComparator.normalize("V"), "")
        XCTAssertEqual(JMAppVersionComparator.normalize("  V \n"), "")
        // Words starting with v/V not followed by a digit remain intact.
        XCTAssertEqual(JMAppVersionComparator.normalize("version-2.0.0"), "version-2.0.0")
        XCTAssertEqual(JMAppVersionComparator.normalize("Version-2.0.0"), "Version-2.0.0")
        XCTAssertEqual(JMAppVersionComparator.normalize("  vnext "), "vnext")
        XCTAssertEqual(JMAppVersionComparator.normalize("nightly"), "nightly")
        XCTAssertEqual(JMAppVersionComparator.normalize("v1.2.0-hotfix"), "1.2.0-hotfix")

        // Multi-digit numeric comparison (1.10.0 > 1.2.0).
        XCTAssertEqual(JMAppVersionComparator.compare("1.10.0", "1.2.0"), 1)
        XCTAssertEqual(JMAppVersionComparator.compare("1.2.0", "1.10.0"), -1)
        XCTAssertEqual(JMAppVersionComparator.compare("v1.10.2", "V1.2.99"), 1)
        XCTAssertEqual(JMAppVersionComparator.compare("2.0.0", "1.99.99"), 1)

        // Trailing zero normalization (1.2 == 1.2.0).
        XCTAssertEqual(JMAppVersionComparator.compare("1.2", "1.2.0"), 0)
        XCTAssertEqual(JMAppVersionComparator.compare("1.2.0.0", "1.2"), 0)
        XCTAssertEqual(JMAppVersionComparator.compare("v1.02.0", "V1.2"), 0)

        // Prerelease vs stable precedence chain:
        // 1.2.0 > 1.2.0-beta.2 > 1.2.0-beta.1 > 1.2.0-alpha.
        XCTAssertEqual(JMAppVersionComparator.compare("1.2.0", "1.2.0-beta.2"), 1)
        XCTAssertEqual(JMAppVersionComparator.compare("1.2.0-beta.2", "1.2.0"), -1)
        XCTAssertEqual(JMAppVersionComparator.compare("1.2.0-beta.2", "1.2.0-beta.1"), 1)
        XCTAssertEqual(JMAppVersionComparator.compare("1.2.0-beta.1", "1.2.0-beta.2"), -1)
        XCTAssertEqual(JMAppVersionComparator.compare("1.2.0-beta.1", "1.2.0-alpha"), 1)
        XCTAssertEqual(JMAppVersionComparator.compare("1.2.0-alpha", "1.2.0-beta.1"), -1)
        XCTAssertEqual(JMAppVersionComparator.compare("1.2.0-beta.10", "1.2.0-beta.2"), 1)
        XCTAssertEqual(JMAppVersionComparator.compare("1.2.0-1", "1.2.0-alpha"), -1)
        XCTAssertEqual(JMAppVersionComparator.compare("1.2.0-beta", "1.2.0-beta.1"), -1)
        XCTAssertEqual(JMAppVersionComparator.compare("v1.2.0-hotfix", "1.2.0"), -1)
        XCTAssertEqual(JMAppVersionComparator.compare("1.2.0", "v1.2.0-hotfix"), 1)
        XCTAssertEqual(JMAppVersionComparator.compare("v1.2.0-hotfix", "1.1.9"), 1)

        // Non-numeric tags compare below positive SemVer releases without mis-stripping "v".
        XCTAssertEqual(JMAppVersionComparator.compare("nightly", "1.0.0"), -1)
        XCTAssertEqual(JMAppVersionComparator.compare("1.0.0", "nightly"), 1)
        XCTAssertEqual(JMAppVersionComparator.compare("version-2.0.0", "1.0.0"), -1)

        // Build metadata ignored (1.2.0+42 == 1.2.0).
        XCTAssertEqual(JMAppVersionComparator.compare("1.2.0+42", "1.2.0"), 0)
        XCTAssertEqual(JMAppVersionComparator.compare("1.2.0+build.1", "1.2.0+build.999"), 0)
        XCTAssertEqual(JMAppVersionComparator.compare("v1.2.0-beta.1+42", "1.2.0-beta.1+99"), 0)

        // JMAppRelease normalizes tagName into version when omitted.
        let release = JMAppRelease(
            tagName: "v1.4.2",
            title: "JMReader v1.4.2",
            releaseNotes: "Notes",
            htmlURL: URL(string: "https://github.com/Cart042/JMReader/releases/tag/v1.4.2")!
        )
        XCTAssertEqual(release.id, "v1.4.2")
        XCTAssertEqual(release.version, "1.4.2")
    }

    func testLiveContainerLinksInstallAndAddSourceURLContracts() throws {
        // 1. installURL(for:) encodes GitHub IPA URL and round-trips via URLComponents.
        let ipaURL = try XCTUnwrap(
            URL(string: "https://github.com/Cart042/JMReader/releases/download/v1.5.0/JMReader-unsigned.ipa")
        )
        let installLink = try XCTUnwrap(JMLiveContainerLinks.installURL(for: ipaURL))
        XCTAssertEqual(installLink.scheme, "livecontainer")
        XCTAssertEqual(installLink.host, "install")
        XCTAssertTrue(installLink.absoluteString.hasPrefix("livecontainer://install?url="))
        let installComponents = try XCTUnwrap(URLComponents(url: installLink, resolvingAgainstBaseURL: false))
        XCTAssertEqual(
            installComponents.queryItems?.first(where: { $0.name == "url" })?.value,
            ipaURL.absoluteString
        )

        // Supports http URLs with query params, literal '+', '#', and existing '%2B' cleanly (+ -> %2B).
        let specialIPAURL = try XCTUnwrap(
            URL(string: "http://releases.example.com/v1.5.0+42/JMReader+unsigned%2B1.ipa?token=a+b&sig=123#frag")
        )
        let specialInstallLink = try XCTUnwrap(JMLiveContainerLinks.installURL(for: specialIPAURL))
        let specialInstallComponents = try XCTUnwrap(URLComponents(url: specialInstallLink, resolvingAgainstBaseURL: false))
        let specialInstallEncodedQuery = try XCTUnwrap(specialInstallComponents.percentEncodedQuery)
        XCTAssertFalse(specialInstallEncodedQuery.contains("+"), "Literal '+' must be percent-encoded as %2B")
        XCTAssertTrue(specialInstallEncodedQuery.contains("%2B"))
        XCTAssertTrue(specialInstallEncodedQuery.contains("%252B"))
        XCTAssertTrue(specialInstallEncodedQuery.contains("%23"))
        XCTAssertEqual(
            specialInstallComponents.queryItems?.first(where: { $0.name == "url" })?.value,
            specialIPAURL.absoluteString
        )

        // Rejects non-http(s) schemes and hostless URLs.
        XCTAssertNil(JMLiveContainerLinks.installURL(for: URL(string: "file:///tmp/JMReader-unsigned.ipa")!))
        XCTAssertNil(JMLiveContainerLinks.installURL(for: URL(string: "javascript:alert(1)")!))
        XCTAssertNil(JMLiveContainerLinks.installURL(for: URL(string: "ftp://example.com/JMReader-unsigned.ipa")!))
        XCTAssertNil(JMLiveContainerLinks.installURL(for: URL(string: "livecontainer://install?url=https://a.test/x.ipa")!))
        XCTAssertNil(JMLiveContainerLinks.installURL(for: URL(string: "https:///no-host.ipa")!))

        // 2. addSourceURL encodes default JMConstants.liveContainerSourceURL and round-trips cleanly.
        let defaultSourceLink = try XCTUnwrap(JMLiveContainerLinks.addSourceURL())
        XCTAssertEqual(defaultSourceLink.scheme, "livecontainer")
        XCTAssertEqual(defaultSourceLink.host, "source")
        XCTAssertTrue(defaultSourceLink.absoluteString.hasPrefix("livecontainer://source?url="))
        let sourceComponents = try XCTUnwrap(URLComponents(url: defaultSourceLink, resolvingAgainstBaseURL: false))
        XCTAssertEqual(
            sourceComponents.queryItems?.first(where: { $0.name == "url" })?.value,
            JMConstants.liveContainerSourceURL
        )

        // Trims surrounding whitespace and encodes '+' -> '%2B', '#', and existing '%2B' losslessly.
        let specialSourceRaw = "https://example.com/altstore+source%2B1.json?v=1+2&ref=main#latest"
        let customSourceLink = try XCTUnwrap(
            JMLiveContainerLinks.addSourceURL(sourceURLString: "  \(specialSourceRaw) \n")
        )
        let customSourceComponents = try XCTUnwrap(URLComponents(url: customSourceLink, resolvingAgainstBaseURL: false))
        let customSourceEncodedQuery = try XCTUnwrap(customSourceComponents.percentEncodedQuery)
        XCTAssertFalse(customSourceEncodedQuery.contains("+"), "Literal '+' must be percent-encoded as %2B")
        XCTAssertTrue(customSourceEncodedQuery.contains("%2B"))
        XCTAssertTrue(customSourceEncodedQuery.contains("%252B"))
        XCTAssertTrue(customSourceEncodedQuery.contains("%23"))
        XCTAssertEqual(
            customSourceComponents.queryItems?.first(where: { $0.name == "url" })?.value,
            specialSourceRaw
        )

        // Rejects empty, malformed, hostless, and non-http(s) source URLs.
        XCTAssertNil(JMLiveContainerLinks.addSourceURL(sourceURLString: ""))
        XCTAssertNil(JMLiveContainerLinks.addSourceURL(sourceURLString: "   \n"))
        XCTAssertNil(JMLiveContainerLinks.addSourceURL(sourceURLString: "not a valid url"))
        XCTAssertNil(JMLiveContainerLinks.addSourceURL(sourceURLString: "file:///etc/hosts"))
        XCTAssertNil(JMLiveContainerLinks.addSourceURL(sourceURLString: "javascript:alert(1)"))
        XCTAssertNil(JMLiveContainerLinks.addSourceURL(sourceURLString: "ftp://example.com/altstore-source.json"))
        XCTAssertNil(JMLiveContainerLinks.addSourceURL(sourceURLString: "https://"))
    }

    func testAppUpdateCheckerAssetSelectionUpToDateFallbackAndRateLimitErrors() async throws {
        let suiteName = makeIsolatedUpdateSuiteName("checker-core")
        let fixedDate = Date(timeIntervalSince1970: 1_770_000_000)
        let currentVersionBox = Stage5AtomicString("1.2.0")

        // Pre-serialize all JSON fixtures as Sendable Data.
        let preferredReleaseData = try Self.encodeJSONData(
            Self.makeGitHubReleasePayload(
                tagName: "v1.5.0",
                name: "JMReader v1.5.0",
                body: "## Highlights\n- LiveContainer updates",
                publishedAt: "2027-01-01T10:00:00Z",
                assets: [
                    Self.makeGitHubAssetPayload(
                        name: "altstore-source.json",
                        downloadURL: "https://github.com/Cart042/JMReader/releases/download/v1.5.0/altstore-source.json",
                        size: 2048
                    ),
                    Self.makeGitHubAssetPayload(
                        name: "JMReader-other.ipa",
                        downloadURL: "https://github.com/Cart042/JMReader/releases/download/v1.5.0/JMReader-other.ipa",
                        size: 111_111
                    ),
                    Self.makeGitHubAssetPayload(
                        name: JMConstants.preferredIPAAssetName,
                        downloadURL: "https://github.com/Cart042/JMReader/releases/download/v1.5.0/stale-upload.ipa",
                        size: 222_222,
                        state: "new"
                    ),
                    Self.makeGitHubAssetPayload(
                        name: JMConstants.preferredIPAAssetName,
                        downloadURL: "https://github.com/Cart042/JMReader/releases/download/v1.5.0/JMReader-unsigned.ipa",
                        size: 333_333,
                        state: "uploaded"
                    )
                ]
            )
        )

        let fallbackAssetReleaseData = try Self.encodeJSONData(
            Self.makeGitHubReleasePayload(
                tagName: "v1.6.0",
                name: "JMReader v1.6.0",
                body: "Fallback IPA name",
                publishedAt: "2027-01-02T12:30:00.250Z",
                assets: [
                    Self.makeGitHubAssetPayload(
                        name: "checksums.txt",
                        downloadURL: "https://github.com/Cart042/JMReader/releases/download/v1.6.0/checksums.txt",
                        size: 512
                    ),
                    Self.makeGitHubAssetPayload(
                        name: "JMReader-custom-first.ipa",
                        downloadURL: "https://github.com/Cart042/JMReader/releases/download/v1.6.0/JMReader-custom-first.ipa",
                        size: 444_444
                    ),
                    Self.makeGitHubAssetPayload(
                        name: "JMReader-custom-second.ipa",
                        downloadURL: "https://github.com/Cart042/JMReader/releases/download/v1.6.0/JMReader-custom-second.ipa",
                        size: 555_555
                    )
                ]
            )
        )

        let fallbackListWithDraftsData = try Self.encodeJSONData([
            Self.makeGitHubReleasePayload(
                tagName: "v3.0.0",
                name: "Unpublished Draft",
                draft: true,
                prerelease: false,
                assets: [
                    Self.makeGitHubAssetPayload(
                        name: JMConstants.preferredIPAAssetName,
                        downloadURL: "https://github.com/Cart042/JMReader/releases/download/v3.0.0/JMReader-unsigned.ipa"
                    )
                ]
            ),
            Self.makeGitHubReleasePayload(
                tagName: "v2.1.0-beta.1",
                name: "Beta 1",
                body: "Prerelease notes",
                draft: false,
                prerelease: true,
                assets: [
                    Self.makeGitHubAssetPayload(
                        name: JMConstants.preferredIPAAssetName,
                        downloadURL: "https://github.com/Cart042/JMReader/releases/download/v2.1.0-beta.1/JMReader-unsigned.ipa",
                        size: 666_666
                    )
                ]
            ),
            Self.makeGitHubReleasePayload(
                tagName: "v2.0.0",
                name: "Older Published",
                draft: false,
                prerelease: false
            )
        ])

        let onlyDraftsListData = try Self.encodeJSONData([
            Self.makeGitHubReleasePayload(tagName: "v9.0.0", draft: true)
        ])
        let emptyListData = Data("[]".utf8)

        let transport = Stage5MockTransport { _, _ in
            Stage5MockResponse(statusCode: 200, data: preferredReleaseData)
        }
        let checker = JMAppUpdateChecker(
            transport: transport,
            currentVersionProvider: { currentVersionBox.get() },
            userDefaultsSuiteName: suiteName,
            now: { fixedDate }
        )

        // 1. Newer release picks uploaded JMReader-unsigned.ipa over earlier .ipa and non-uploaded assets.
        let result1 = try await checker.checkForUpdates(force: true)
        guard case let .updateAvailable(currentVer1, release1) = result1 else {
            XCTFail("Expected .updateAvailable, got \(result1)")
            return
        }
        XCTAssertEqual(currentVer1, "1.2.0")
        XCTAssertEqual(release1.tagName, "v1.5.0")
        XCTAssertEqual(release1.version, "1.5.0")
        XCTAssertEqual(release1.title, "JMReader v1.5.0")
        XCTAssertEqual(release1.releaseNotes, "## Highlights\n- LiveContainer updates")
        XCTAssertNotNil(release1.publishedAt)
        XCTAssertFalse(release1.isPrerelease)
        XCTAssertEqual(release1.ipaFileName, JMConstants.preferredIPAAssetName)
        XCTAssertEqual(
            release1.ipaDownloadURL?.absoluteString,
            "https://github.com/Cart042/JMReader/releases/download/v1.5.0/JMReader-unsigned.ipa"
        )
        XCTAssertEqual(release1.ipaSizeBytes, 333_333)

        let recordedRequests1 = await transport.requests()
        let firstReq = try XCTUnwrap(recordedRequests1.first)
        XCTAssertEqual(firstReq.url.absoluteString, JMConstants.githubLatestReleaseURL)
        XCTAssertEqual(firstReq.header("Accept"), "application/vnd.github+json")
        XCTAssertEqual(firstReq.header("X-GitHub-Api-Version"), "2022-11-28")
        XCTAssertEqual(firstReq.header("User-Agent"), "JMReader/1.2.0")

        // 2. When preferred name is absent, falls back to the first .ipa asset.
        await transport.setHandler { _, _ in
            Stage5MockResponse(statusCode: 200, data: fallbackAssetReleaseData)
        }
        let result2 = try await checker.checkForUpdates(force: true)
        guard case let .updateAvailable(_, release2) = result2 else {
            XCTFail("Expected .updateAvailable for fallback IPA asset, got \(result2)")
            return
        }
        XCTAssertEqual(release2.ipaFileName, "JMReader-custom-first.ipa")
        XCTAssertEqual(
            release2.ipaDownloadURL?.absoluteString,
            "https://github.com/Cart042/JMReader/releases/download/v1.6.0/JMReader-custom-first.ipa"
        )
        XCTAssertEqual(release2.ipaSizeBytes, 444_444)
        XCTAssertNotNil(release2.publishedAt)

        // 3. Equal (1.6 == 1.6.0) and older (1.6.0 < 2.0.0) return .upToDate.
        currentVersionBox.set("1.6")
        let equalResult = try await checker.checkForUpdates(force: true)
        guard case let .upToDate(equalCurrent, equalLatest) = equalResult else {
            XCTFail("Expected .upToDate for equal version, got \(equalResult)")
            return
        }
        XCTAssertEqual(equalCurrent, "1.6")
        XCTAssertEqual(equalLatest?.version, "1.6.0")

        currentVersionBox.set("2.0.0")
        let olderResult = try await checker.checkForUpdates(force: true)
        guard case let .upToDate(olderCurrent, olderLatest) = olderResult else {
            XCTFail("Expected .upToDate for newer local version, got \(olderResult)")
            return
        }
        XCTAssertEqual(olderCurrent, "2.0.0")
        XCTAssertEqual(olderLatest?.version, "1.6.0")

        // 4. 404 on /releases/latest falls back to /releases?per_page=10 picking first non-draft release.
        currentVersionBox.set("1.2.0")
        await transport.reset()
        await transport.setHandler { request, _ in
            if request.url.absoluteString == JMConstants.githubLatestReleaseURL {
                return Stage5MockResponse(statusCode: 404, data: Data("{\"message\":\"Not Found\"}".utf8))
            }
            if request.url.absoluteString == JMConstants.githubReleasesListURL {
                return Stage5MockResponse(statusCode: 200, data: fallbackListWithDraftsData)
            }
            XCTFail("Unexpected fallback URL: \(request.url.absoluteString)")
            return Stage5MockResponse(statusCode: 500, data: Data())
        }
        let fallbackResult = try await checker.checkForUpdates(force: true)
        guard case let .updateAvailable(fallbackCur, fallbackRelease) = fallbackResult else {
            XCTFail("Expected .updateAvailable from fallback list, got \(fallbackResult)")
            return
        }
        XCTAssertEqual(fallbackCur, "1.2.0")
        XCTAssertEqual(fallbackRelease.tagName, "v2.1.0-beta.1")
        XCTAssertEqual(fallbackRelease.version, "2.1.0-beta.1")
        XCTAssertTrue(fallbackRelease.isPrerelease)
        let fallbackRequests = await transport.requests()
        XCTAssertEqual(
            fallbackRequests.map(\.url.absoluteString),
            [JMConstants.githubLatestReleaseURL, JMConstants.githubReleasesListURL]
        )

        // 5. Fallback list with only drafts or empty array returns .noReleasesFound.
        await transport.setHandler { request, _ in
            if request.url.absoluteString == JMConstants.githubLatestReleaseURL {
                return Stage5MockResponse(statusCode: 404, data: Data())
            }
            return Stage5MockResponse(statusCode: 200, data: onlyDraftsListData)
        }
        let draftsOnlyResult = try await checker.checkForUpdates(force: true)
        XCTAssertEqual(draftsOnlyResult, .noReleasesFound(currentVersion: "1.2.0"))

        await transport.setHandler { request, _ in
            if request.url.absoluteString == JMConstants.githubLatestReleaseURL {
                return Stage5MockResponse(statusCode: 404, data: Data())
            }
            return Stage5MockResponse(statusCode: 200, data: emptyListData)
        }
        let emptyResult = try await checker.checkForUpdates(force: true)
        XCTAssertEqual(emptyResult, .noReleasesFound(currentVersion: "1.2.0"))

        // 6. HTTP 429 and 403 rate-limit variants throw .rateLimited; plain 403 throws .httpStatus(403).
        let rateLimitResponses: [Stage5MockResponse] = [
            Stage5MockResponse(statusCode: 429, data: Data()),
            Stage5MockResponse(statusCode: 403, data: Data(), headers: ["X-RateLimit-Remaining": "0"]),
            Stage5MockResponse(statusCode: 403, data: Data(), headers: ["Retry-After": "60"]),
            Stage5MockResponse(statusCode: 403, data: Data("{\"message\":\"API rate limit exceeded\"}".utf8))
        ]
        for response in rateLimitResponses {
            await transport.setHandler { _, _ in response }
            do {
                _ = try await checker.checkForUpdates(force: true)
                XCTFail("Expected JMAppUpdateError.rateLimited for HTTP \(response.statusCode)")
            } catch let error as JMAppUpdateError {
                XCTAssertEqual(error, .rateLimited)
            }
        }

        await transport.setHandler { _, _ in
            Stage5MockResponse(statusCode: 403, data: Data("{\"message\":\"Forbidden\"}".utf8))
        }
        do {
            _ = try await checker.checkForUpdates(force: true)
            XCTFail("Expected JMAppUpdateError.httpStatus(403)")
        } catch let error as JMAppUpdateError {
            XCTAssertEqual(error, .httpStatus(403))
        }
    }

    func testAppUpdateCheckerIgnoredVersionAndAutomaticCooldownWithBackwardClockGuard() async throws {
        let suiteName = makeIsolatedUpdateSuiteName("checker-cooldown-ignore")
        let t0 = Date(timeIntervalSince1970: 1_770_000_000)
        let clock = Stage5AtomicDate(t0)

        let release150Data = try Self.encodeJSONData(
            Self.makeGitHubReleasePayload(
                tagName: "v1.5",
                name: "Release 1.5",
                assets: [
                    Self.makeGitHubAssetPayload(
                        name: JMConstants.preferredIPAAssetName,
                        downloadURL: "https://github.com/Cart042/JMReader/releases/download/v1.5/JMReader-unsigned.ipa"
                    )
                ]
            )
        )
        let release160Data = try Self.encodeJSONData(
            Self.makeGitHubReleasePayload(
                tagName: "v1.6.0",
                name: "Release 1.6.0",
                assets: [
                    Self.makeGitHubAssetPayload(
                        name: JMConstants.preferredIPAAssetName,
                        downloadURL: "https://github.com/Cart042/JMReader/releases/download/v1.6.0/JMReader-unsigned.ipa"
                    )
                ]
            )
        )

        let transport = Stage5MockTransport { _, _ in
            Stage5MockResponse(statusCode: 200, data: release150Data)
        }
        let checker = JMAppUpdateChecker(
            transport: transport,
            currentVersionProvider: { "1.0.0" },
            userDefaultsSuiteName: suiteName,
            now: { clock.get() }
        )

        // Default auto-check enabled & no prior check -> shouldPerformAutomaticCheck() == true.
        let initialEnabled = await checker.isAutoCheckEnabled()
        let initialLastChecked = await checker.lastCheckedAt()
        let initialShouldCheck = await checker.shouldPerformAutomaticCheck()
        XCTAssertTrue(initialEnabled)
        XCTAssertNil(initialLastChecked)
        XCTAssertTrue(initialShouldCheck)

        // Disabling auto-check suppresses shouldPerformAutomaticCheck().
        await checker.setAutoCheckEnabled(false)
        let disabledEnabled = await checker.isAutoCheckEnabled()
        let disabledShouldCheck = await checker.shouldPerformAutomaticCheck()
        XCTAssertFalse(disabledEnabled)
        XCTAssertFalse(disabledShouldCheck)

        await checker.setAutoCheckEnabled(true)
        let reenabledShouldCheck = await checker.shouldPerformAutomaticCheck()
        XCTAssertTrue(reenabledShouldCheck)

        // Ignore version v1.5.0 (normalized to "1.5.0") suppresses automatic check for v1.5 (trailing-zero equal).
        await checker.ignoreVersion("  v1.5.0 ")
        let persistedIgnored = await checker.ignoredVersion()
        XCTAssertEqual(persistedIgnored, "1.5.0")

        let autoSuppressedResult = try await checker.checkForUpdates(force: false)
        guard case let .upToDate(suppressedCurrent, suppressedRelease) = autoSuppressedResult else {
            XCTFail("Expected ignored version to suppress force:false check to .upToDate, got \(autoSuppressedResult)")
            return
        }
        XCTAssertEqual(suppressedCurrent, "1.0.0")
        XCTAssertEqual(suppressedRelease?.tagName, "v1.5")

        // Manual check (force: true) still surfaces the ignored release.
        let manualIgnoredResult = try await checker.checkForUpdates(force: true)
        guard case let .updateAvailable(manualCurrent, manualRelease) = manualIgnoredResult else {
            XCTFail("Expected force:true check to bypass ignored version, got \(manualIgnoredResult)")
            return
        }
        XCTAssertEqual(manualCurrent, "1.0.0")
        XCTAssertEqual(manualRelease.tagName, "v1.5")

        // A newer release (v1.6.0) is NOT suppressed by ignoring 1.5.0.
        await transport.setHandler { _, _ in
            Stage5MockResponse(statusCode: 200, data: release160Data)
        }
        let newerThanIgnoredResult = try await checker.checkForUpdates(force: false)
        guard case let .updateAvailable(_, newerRelease) = newerThanIgnoredResult else {
            XCTFail("Expected newer v1.6.0 to surface despite ignored 1.5.0, got \(newerThanIgnoredResult)")
            return
        }
        XCTAssertEqual(newerRelease.version, "1.6.0")

        // Clearing ignored version restores automatic surfacing of v1.5.
        await checker.clearIgnoredVersion()
        let clearedIgnored = await checker.ignoredVersion()
        XCTAssertNil(clearedIgnored)
        await transport.setHandler { _, _ in
            Stage5MockResponse(statusCode: 200, data: release150Data)
        }
        let unignoredResult = try await checker.checkForUpdates(force: false)
        guard case let .updateAvailable(_, unignoredRelease) = unignoredResult else {
            XCTFail("Expected .updateAvailable after clearIgnoredVersion, got \(unignoredResult)")
            return
        }
        XCTAssertEqual(unignoredRelease.tagName, "v1.5")

        // Verify lastCheckedAt recorded at t0 and cooldown window boundaries.
        let lastCheckedAtValue = await checker.lastCheckedAt()
        let recordedLastChecked = try XCTUnwrap(lastCheckedAtValue)
        XCTAssertEqual(recordedLastChecked.timeIntervalSince1970, t0.timeIntervalSince1970, accuracy: 0.001)

        // Within cooldown (6 hours and cooldown - 1s) -> false.
        clock.set(t0.addingTimeInterval(6 * 60 * 60))
        let midCooldownShouldCheck = await checker.shouldPerformAutomaticCheck()
        XCTAssertFalse(midCooldownShouldCheck)

        clock.set(t0.addingTimeInterval(JMConstants.updateCheckCooldown - 1))
        let justBeforeExpiryShouldCheck = await checker.shouldPerformAutomaticCheck()
        XCTAssertFalse(justBeforeExpiryShouldCheck)

        // At cooldown boundary (elapsed == 12h) -> true.
        clock.set(t0.addingTimeInterval(JMConstants.updateCheckCooldown))
        let atBoundaryShouldCheck = await checker.shouldPerformAutomaticCheck()
        XCTAssertTrue(atBoundaryShouldCheck)

        // Backward-clock guard (elapsed < 0) -> true (never stuck in cooldown).
        clock.set(t0.addingTimeInterval(-120))
        let backwardClockShouldCheck = await checker.shouldPerformAutomaticCheck()
        XCTAssertTrue(backwardClockShouldCheck)
    }

    func testAppUpdateCheckerDownloadIPAValidArchiveProgressInvalidMagicAndCleanup() async throws {
        let suiteName = makeIsolatedUpdateSuiteName("checker-download-ipa")
        let cacheDir = try makeIsolatedTempDirectory()
        let downloadSession = makeMockDownloadSession()
        let transport = Stage5MockTransport { _, _ in
            Stage5MockResponse(statusCode: 200, data: Data())
        }
        let checker = JMAppUpdateChecker(
            transport: transport,
            downloadSession: downloadSession,
            currentVersionProvider: { "1.2.0" },
            userDefaultsSuiteName: suiteName,
            cacheDirectoryURL: cacheDir
        )

        // 1. Missing IPA asset throws .missingIPAAsset; non-http(s) URL throws .invalidURL.
        let missingAssetRelease = JMAppRelease(
            tagName: "v1.5.0",
            title: "No IPA",
            releaseNotes: "",
            htmlURL: URL(string: "https://github.com/Cart042/JMReader/releases/tag/v1.5.0")!,
            ipaDownloadURL: nil
        )
        do {
            _ = try await checker.downloadIPA(for: missingAssetRelease)
            XCTFail("Expected JMAppUpdateError.missingIPAAsset")
        } catch let error as JMAppUpdateError {
            XCTAssertEqual(error, .missingIPAAsset)
        }

        let invalidSchemeRelease = JMAppRelease(
            tagName: "v1.5.0",
            title: "File IPA",
            releaseNotes: "",
            htmlURL: URL(string: "https://github.com/Cart042/JMReader/releases/tag/v1.5.0")!,
            ipaDownloadURL: URL(string: "file:///tmp/JMReader-unsigned.ipa")!
        )
        do {
            _ = try await checker.downloadIPA(for: invalidSchemeRelease)
            XCTFail("Expected JMAppUpdateError.invalidURL")
        } catch let error as JMAppUpdateError {
            XCTAssertEqual(error, .invalidURL)
        }

        // 2. Valid PK\x03\x04 IPA download streams monotonic progress, writes atomically, and cleans stale files.
        let validHost = "ipa-valid-\(UUID().uuidString.lowercased()).test"
        let validIPAData = Self.makeValidMockIPAData(byteCount: 192 * 1024)
        let chunkSize = 64 * 1024
        let validChunks: [Data] = [
            validIPAData.subdata(in: 0..<chunkSize),
            validIPAData.subdata(in: chunkSize..<(chunkSize * 2)),
            validIPAData.subdata(in: (chunkSize * 2)..<validIPAData.count)
        ]
        registerMockDownloadRoute(
            host: validHost,
            behavior: .complete(
                statusCode: 200,
                headers: ["Content-Length": "\(validIPAData.count)"],
                chunks: validChunks
            )
        )

        // Seed previous .ipa, stale .part (>5m old), and unrelated keep.txt.
        let oldIPAURL = cacheDir.appendingPathComponent("old-release.ipa")
        let stalePartURL = cacheDir.appendingPathComponent("stale.ipa.part")
        let keepFileURL = cacheDir.appendingPathComponent("keep.txt")
        try Data("old".utf8).write(to: oldIPAURL)
        try Data("stale".utf8).write(to: stalePartURL)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-600)],
            ofItemAtPath: stalePartURL.path
        )
        try Data("keep".utf8).write(to: keepFileURL)

        let validRelease = JMAppRelease(
            tagName: "v1.5.0",
            title: "v1.5.0",
            releaseNotes: "",
            htmlURL: URL(string: "https://github.com/Cart042/JMReader/releases/tag/v1.5.0")!,
            ipaDownloadURL: URL(string: "https://\(validHost)/releases/download/v1.5.0/JMReader-unsigned.ipa")!,
            ipaFileName: JMConstants.preferredIPAAssetName,
            ipaSizeBytes: Int64(validIPAData.count)
        )
        let progressRecorder = Stage5AtomicDoubleArray()
        let downloadedURL = try await checker.downloadIPA(for: validRelease) { progress in
            progressRecorder.append(progress)
        }

        XCTAssertEqual(downloadedURL.lastPathComponent, JMConstants.preferredIPAAssetName)
        XCTAssertEqual(downloadedURL.deletingLastPathComponent().standardizedFileURL, cacheDir.standardizedFileURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: downloadedURL.path))
        XCTAssertEqual(try Data(contentsOf: downloadedURL), validIPAData)
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldIPAURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: stalePartURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: keepFileURL.path))

        let postValidFiles = try FileManager.default.contentsOfDirectory(atPath: cacheDir.path)
        XCTAssertFalse(postValidFiles.contains { $0.hasSuffix(".part") })

        let progressValues = progressRecorder.snapshot()
        XCTAssertEqual(progressValues.first, 0.0)
        XCTAssertEqual(progressValues.last, 1.0)
        XCTAssertGreaterThanOrEqual(progressValues.count, 4)
        XCTAssertTrue(progressValues.contains { $0 > 0.0 && $0 < 1.0 })
        for idx in 1..<progressValues.count {
            XCTAssertGreaterThanOrEqual(progressValues[idx], progressValues[idx - 1])
        }

        let recordedDownloadReqs = Stage5MockDownloadProtocolRegistry.shared.recordedRequests(forHost: validHost)
        XCTAssertEqual(recordedDownloadReqs.count, 1)
        XCTAssertEqual(recordedDownloadReqs.first?.header("User-Agent"), "JMReader/1.2.0")

        // cleanupDownloadedIPAs removes both .ipa and fresh .part files while preserving unrelated files.
        let freshPartURL = cacheDir.appendingPathComponent("in-progress.ipa.part")
        try Data("partial".utf8).write(to: freshPartURL)
        await checker.cleanupDownloadedIPAs()
        XCTAssertFalse(FileManager.default.fileExists(atPath: downloadedURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: freshPartURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: keepFileURL.path))

        // 3. Invalid magic (HTML error body) throws .invalidIPAArchive and removes partial .part file.
        let invalidHost = "ipa-invalid-\(UUID().uuidString.lowercased()).test"
        let htmlPayload = Data("<!DOCTYPE html><html><body>Not a ZIP archive</body></html>".utf8)
        registerMockDownloadRoute(
            host: invalidHost,
            behavior: .complete(
                statusCode: 200,
                headers: ["Content-Length": "\(htmlPayload.count)"],
                chunks: [htmlPayload]
            )
        )
        let invalidRelease = JMAppRelease(
            tagName: "v1.5.1",
            title: "Corrupt",
            releaseNotes: "",
            htmlURL: URL(string: "https://github.com/Cart042/JMReader/releases/tag/v1.5.1")!,
            ipaDownloadURL: URL(string: "https://\(invalidHost)/JMReader-unsigned.ipa")!,
            ipaFileName: JMConstants.preferredIPAAssetName,
            ipaSizeBytes: Int64(htmlPayload.count)
        )
        do {
            _ = try await checker.downloadIPA(for: invalidRelease)
            XCTFail("Expected JMAppUpdateError.invalidIPAArchive for non-ZIP magic")
        } catch let error as JMAppUpdateError {
            XCTAssertEqual(error, .invalidIPAArchive)
        }
        let afterInvalidFiles = try FileManager.default.contentsOfDirectory(atPath: cacheDir.path)
        XCTAssertFalse(afterInvalidFiles.contains { $0.hasSuffix(".part") || $0.hasSuffix(".ipa") })

        // Truncated < 4 byte payload also throws .invalidIPAArchive and cleans up .part.
        let shortHost = "ipa-short-\(UUID().uuidString.lowercased()).test"
        let shortPayload = Data([0x50, 0x4B])
        registerMockDownloadRoute(
            host: shortHost,
            behavior: .complete(
                statusCode: 200,
                headers: ["Content-Length": "\(shortPayload.count)"],
                chunks: [shortPayload]
            )
        )
        let shortRelease = JMAppRelease(
            tagName: "v1.5.2",
            title: "Truncated",
            releaseNotes: "",
            htmlURL: URL(string: "https://github.com/Cart042/JMReader/releases/tag/v1.5.2")!,
            ipaDownloadURL: URL(string: "https://\(shortHost)/JMReader-unsigned.ipa")!,
            ipaFileName: JMConstants.preferredIPAAssetName
        )
        do {
            _ = try await checker.downloadIPA(for: shortRelease)
            XCTFail("Expected JMAppUpdateError.invalidIPAArchive for truncated payload")
        } catch let error as JMAppUpdateError {
            XCTAssertEqual(error, .invalidIPAArchive)
        }
        let afterShortFiles = try FileManager.default.contentsOfDirectory(atPath: cacheDir.path)
        XCTAssertFalse(afterShortFiles.contains { $0.hasSuffix(".part") || $0.hasSuffix(".ipa") })

        // 4. HTTP 429 and 404 on IPA download map to .rateLimited and .httpStatus(404).
        let rateLimitHost = "ipa-429-\(UUID().uuidString.lowercased()).test"
        registerMockDownloadRoute(
            host: rateLimitHost,
            behavior: .complete(statusCode: 429, headers: [:], chunks: [])
        )
        let rateLimitedRelease = JMAppRelease(
            tagName: "v1.5.3",
            title: "429",
            releaseNotes: "",
            htmlURL: URL(string: "https://github.com/Cart042/JMReader/releases/tag/v1.5.3")!,
            ipaDownloadURL: URL(string: "https://\(rateLimitHost)/JMReader-unsigned.ipa")!
        )
        do {
            _ = try await checker.downloadIPA(for: rateLimitedRelease)
            XCTFail("Expected JMAppUpdateError.rateLimited")
        } catch let error as JMAppUpdateError {
            XCTAssertEqual(error, .rateLimited)
        }

        let notFoundHost = "ipa-404-\(UUID().uuidString.lowercased()).test"
        registerMockDownloadRoute(
            host: notFoundHost,
            behavior: .complete(statusCode: 404, headers: [:], chunks: [])
        )
        let notFoundRelease = JMAppRelease(
            tagName: "v1.5.4",
            title: "404",
            releaseNotes: "",
            htmlURL: URL(string: "https://github.com/Cart042/JMReader/releases/tag/v1.5.4")!,
            ipaDownloadURL: URL(string: "https://\(notFoundHost)/JMReader-unsigned.ipa")!
        )
        do {
            _ = try await checker.downloadIPA(for: notFoundRelease)
            XCTFail("Expected JMAppUpdateError.httpStatus(404)")
        } catch let error as JMAppUpdateError {
            XCTAssertEqual(error, .httpStatus(404))
        }

        // 5. Non-task-cancelled URLError(.cancelled) must surface .downloadFailed (not CancellationError).
        let sessionCancelledHost = "ipa-cancelled-\(UUID().uuidString.lowercased()).test"
        registerMockDownloadRoute(
            host: sessionCancelledHost,
            behavior: .fail(URLError(.cancelled))
        )
        let sessionCancelledRelease = JMAppRelease(
            tagName: "v1.5.5",
            title: "Session Cancelled",
            releaseNotes: "",
            htmlURL: URL(string: "https://github.com/Cart042/JMReader/releases/tag/v1.5.5")!,
            ipaDownloadURL: URL(string: "https://\(sessionCancelledHost)/JMReader-unsigned.ipa")!
        )
        do {
            _ = try await checker.downloadIPA(for: sessionCancelledRelease)
            XCTFail("Expected JMAppUpdateError.downloadFailed for non-task-cancelled URLError(.cancelled)")
        } catch let error as JMAppUpdateError {
            if case .downloadFailed = error {
                // Expected: session-level cancel without task cancellation surfaces an error.
            } else {
                XCTFail("Expected .downloadFailed, got \(error)")
            }
        }

        // 6. sanitizedIPAFileName caps stem length <= 160 chars & strips path traversal; long-name download & overwrite succeed.
        let longStem = String(repeating: "a", count: 220)
        let sanitizedLongName = JMAppUpdateChecker.sanitizedIPAFileName(
            preferredName: "../../nested/dir/\(longStem).ipa",
            fallbackURL: URL(string: "https://example.com/fallback.ipa")!,
            version: "1.5.6"
        )
        XCTAssertEqual(sanitizedLongName, "\(String(repeating: "a", count: 160)).ipa")
        XCTAssertEqual(sanitizedLongName.count, 164)
        XCTAssertFalse(sanitizedLongName.contains("/"))
        XCTAssertFalse(sanitizedLongName.contains(".."))

        let traversalSanitized = JMAppUpdateChecker.sanitizedIPAFileName(
            preferredName: "..\\..\\evil/My App (1).ipa",
            fallbackURL: URL(string: "https://example.com/fallback.ipa")!,
            version: "1.5.6"
        )
        XCTAssertTrue(traversalSanitized.hasSuffix(".ipa"))
        XCTAssertFalse(traversalSanitized.contains("/"))
        XCTAssertFalse(traversalSanitized.contains("\\"))
        XCTAssertFalse(traversalSanitized.contains(".."))

        let longNameHost1 = "ipa-long1-\(UUID().uuidString.lowercased()).test"
        let longNameHost2 = "ipa-long2-\(UUID().uuidString.lowercased()).test"
        let payloadV1 = Self.makeValidMockIPAData(byteCount: 16 * 1024)
        var payloadV2Bytes = Array(Self.makeValidMockIPAData(byteCount: 20 * 1024))
        payloadV2Bytes[4] = 0xEE
        let payloadV2 = Data(payloadV2Bytes)
        registerMockDownloadRoute(
            host: longNameHost1,
            behavior: .complete(
                statusCode: 200,
                headers: ["Content-Length": "\(payloadV1.count)"],
                chunks: [payloadV1]
            )
        )
        registerMockDownloadRoute(
            host: longNameHost2,
            behavior: .complete(
                statusCode: 200,
                headers: ["Content-Length": "\(payloadV2.count)"],
                chunks: [payloadV2]
            )
        )

        let longNameRelease1 = JMAppRelease(
            tagName: "v1.5.6",
            title: "Long Name 1",
            releaseNotes: "",
            htmlURL: URL(string: "https://github.com/Cart042/JMReader/releases/tag/v1.5.6")!,
            ipaDownloadURL: URL(string: "https://\(longNameHost1)/asset.ipa")!,
            ipaFileName: "\(longStem).ipa",
            ipaSizeBytes: Int64(payloadV1.count)
        )
        let longURL1 = try await checker.downloadIPA(for: longNameRelease1)
        XCTAssertEqual(longURL1.lastPathComponent, sanitizedLongName)
        XCTAssertEqual(try Data(contentsOf: longURL1), payloadV1)

        // Second download to the same capped destination path overwrites atomically.
        let longNameRelease2 = JMAppRelease(
            tagName: "v1.5.7",
            title: "Long Name 2",
            releaseNotes: "",
            htmlURL: URL(string: "https://github.com/Cart042/JMReader/releases/tag/v1.5.7")!,
            ipaDownloadURL: URL(string: "https://\(longNameHost2)/asset.ipa")!,
            ipaFileName: "\(longStem).ipa",
            ipaSizeBytes: Int64(payloadV2.count)
        )
        let longURL2 = try await checker.downloadIPA(for: longNameRelease2)
        XCTAssertEqual(longURL2, longURL1)
        XCTAssertEqual(try Data(contentsOf: longURL2), payloadV2)
        await checker.cleanupDownloadedIPAs()
    }

    @MainActor
    func testAppStateAutomaticUpdateCheckRespectsToggleCooldownAndFailsSilently() async throws {
        let suiteName = makeIsolatedUpdateSuiteName("appstate-auto")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let t0 = Date(timeIntervalSince1970: 1_770_100_000)
        let clock = Stage5AtomicDate(t0)

        let newerReleaseData = try Self.encodeJSONData(
            Self.makeGitHubReleasePayload(
                tagName: "v1.4.0",
                name: "JMReader v1.4.0",
                body: "Auto check update notes",
                assets: [
                    Self.makeGitHubAssetPayload(
                        name: JMConstants.preferredIPAAssetName,
                        downloadURL: "https://github.com/Cart042/JMReader/releases/download/v1.4.0/JMReader-unsigned.ipa"
                    )
                ]
            )
        )

        let transport = Stage5MockTransport { _, _ in
            throw URLError(.notConnectedToInternet)
        }
        let checker = JMAppUpdateChecker(
            transport: transport,
            currentVersionProvider: { "1.0.0" },
            userDefaultsSuiteName: suiteName,
            now: { clock.get() }
        )
        let appState = AppState(userDefaults: defaults)

        // 1. isAutoUpdateCheckEnabled defaults to true and stays synchronized with JMAppUpdateChecker.isAutoCheckEnabled().
        XCTAssertTrue(appState.isAutoUpdateCheckEnabled)
        let checkerInitialEnabled = await checker.isAutoCheckEnabled()
        let checkerInitialShouldCheck = await checker.shouldPerformAutomaticCheck()
        XCTAssertTrue(checkerInitialEnabled)
        XCTAssertTrue(checkerInitialShouldCheck)

        appState.isAutoUpdateCheckEnabled = false
        XCTAssertFalse(defaults.bool(forKey: JMAppUpdateChecker.autoCheckEnabledDefaultsKey))
        XCTAssertFalse(AppState(userDefaults: defaults).isAutoUpdateCheckEnabled)
        let checkerSyncedDisabled = await checker.isAutoCheckEnabled()
        let checkerSyncedShouldCheckDisabled = await checker.shouldPerformAutomaticCheck()
        XCTAssertFalse(checkerSyncedDisabled)
        XCTAssertFalse(checkerSyncedShouldCheckDisabled)

        // Reverse direction: mutating via JMAppUpdateChecker persists for AppState(userDefaults:).
        await checker.setAutoCheckEnabled(true)
        XCTAssertTrue(AppState(userDefaults: defaults).isAutoUpdateCheckEnabled)
        await checker.setAutoCheckEnabled(false)
        XCTAssertFalse(AppState(userDefaults: defaults).isAutoUpdateCheckEnabled)

        // Disabled toggle prevents any network request on automatic check.
        await appState.checkForUpdates(manual: false, checker: checker)
        let requestsWhileDisabled = await transport.requests()
        XCTAssertEqual(requestsWhileDisabled.count, 0)
        XCTAssertNil(appState.availableUpdate)
        XCTAssertNil(appState.updateErrorMessage)
        XCTAssertFalse(appState.isUpdateSheetPresented)
        XCTAssertFalse(appState.isCheckingForUpdate)

        // 2. Re-enabled toggle syncs back to checker and fails silently on network errors (URLError & rate limit).
        appState.isAutoUpdateCheckEnabled = true
        let checkerSyncedReenabled = await checker.isAutoCheckEnabled()
        XCTAssertTrue(checkerSyncedReenabled)
        await appState.checkForUpdates(manual: false, checker: checker)
        let requestsAfterOffline = await transport.requests()
        XCTAssertEqual(requestsAfterOffline.count, 1)
        XCTAssertNil(appState.availableUpdate)
        XCTAssertNil(appState.updateErrorMessage)
        XCTAssertFalse(appState.isUpdateSheetPresented)
        XCTAssertFalse(appState.isCheckingForUpdate)

        await transport.setHandler { _, _ in
            Stage5MockResponse(statusCode: 429, data: Data())
        }
        await appState.checkForUpdates(manual: false, checker: checker)
        let requestsAfterRateLimit = await transport.requests()
        XCTAssertEqual(requestsAfterRateLimit.count, 2)
        XCTAssertNil(appState.updateErrorMessage)
        XCTAssertFalse(appState.isUpdateSheetPresented)
        XCTAssertFalse(appState.isCheckingForUpdate)

        // 3. Successful automatic check populates availableUpdate without opening sheet, then enforces cooldown.
        await transport.setHandler { _, _ in
            Stage5MockResponse(statusCode: 200, data: newerReleaseData)
        }
        await appState.checkForUpdates(manual: false, checker: checker)
        let requestsAfterSuccess = await transport.requests()
        XCTAssertEqual(requestsAfterSuccess.count, 3)
        XCTAssertEqual(appState.availableUpdate?.version, "1.4.0")
        XCTAssertEqual(appState.latestCheckedRelease?.version, "1.4.0")
        XCTAssertEqual(appState.updateStatusMessage, "发现新版本 v1.4.0")
        XCTAssertNil(appState.updateErrorMessage)
        XCTAssertFalse(appState.isUpdateSheetPresented)
        XCTAssertFalse(appState.isCheckingForUpdate)

        // Second automatic check within cooldown makes zero additional network calls.
        clock.set(t0.addingTimeInterval(60 * 60))
        await appState.checkForUpdates(manual: false, checker: checker)
        let requestsWithinCooldown = await transport.requests()
        XCTAssertEqual(requestsWithinCooldown.count, 3)
    }

    @MainActor
    func testAppStateManualUpdateCheckLifecycleErrorOverrideAndCoalescing() async throws {
        let suiteName = makeIsolatedUpdateSuiteName("appstate-manual")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let fixedDate = Date(timeIntervalSince1970: 1_770_200_000)

        let release200Data = try Self.encodeJSONData(
            Self.makeGitHubReleasePayload(
                tagName: "v2.0.0",
                name: "JMReader v2.0.0",
                body: "Major update",
                assets: [
                    Self.makeGitHubAssetPayload(
                        name: JMConstants.preferredIPAAssetName,
                        downloadURL: "https://github.com/Cart042/JMReader/releases/download/v2.0.0/JMReader-unsigned.ipa"
                    )
                ]
            )
        )
        let release100Data = try Self.encodeJSONData(
            Self.makeGitHubReleasePayload(tagName: "v1.0.0", name: "Current")
        )
        let release220Data = try Self.encodeJSONData(
            Self.makeGitHubReleasePayload(
                tagName: "v2.2.0",
                name: "JMReader v2.2.0",
                assets: [
                    Self.makeGitHubAssetPayload(
                        name: JMConstants.preferredIPAAssetName,
                        downloadURL: "https://github.com/Cart042/JMReader/releases/download/v2.2.0/JMReader-unsigned.ipa"
                    )
                ]
            )
        )
        let release230Data = try Self.encodeJSONData(
            Self.makeGitHubReleasePayload(
                tagName: "v2.3.0",
                name: "JMReader v2.3.0",
                assets: [
                    Self.makeGitHubAssetPayload(
                        name: JMConstants.preferredIPAAssetName,
                        downloadURL: "https://github.com/Cart042/JMReader/releases/download/v2.3.0/JMReader-unsigned.ipa"
                    )
                ]
            )
        )

        let transport = Stage5MockTransport { _, _ in
            Stage5MockResponse(statusCode: 200, data: release200Data)
        }
        let checker = JMAppUpdateChecker(
            transport: transport,
            currentVersionProvider: { "1.0.0" },
            userDefaultsSuiteName: suiteName,
            now: { fixedDate }
        )
        let appState = AppState(userDefaults: defaults)

        // 1. Manual check succeeds -> sets availableUpdate, status message, and opens sheet (even if auto-check disabled).
        appState.isAutoUpdateCheckEnabled = false
        await appState.checkForUpdates(manual: true, checker: checker)
        XCTAssertEqual(appState.availableUpdate?.version, "2.0.0")
        XCTAssertEqual(appState.latestCheckedRelease?.version, "2.0.0")
        XCTAssertEqual(appState.updateStatusMessage, "发现新版本 v2.0.0")
        XCTAssertNil(appState.updateErrorMessage)
        XCTAssertTrue(appState.isUpdateSheetPresented)
        XCTAssertFalse(appState.isCheckingForUpdate)

        // 2. Manual check surfaces clear error on failure and does not open sheet.
        appState.isUpdateSheetPresented = false
        await transport.setHandler { _, _ in
            Stage5MockResponse(statusCode: 429, data: Data())
        }
        await appState.checkForUpdates(manual: true, checker: checker)
        XCTAssertEqual(appState.updateErrorMessage, JMAppUpdateError.rateLimited.localizedDescription)
        XCTAssertFalse(appState.isUpdateSheetPresented)
        XCTAssertFalse(appState.isCheckingForUpdate)

        // 3. Manual check up-to-date clears error & availableUpdate and reports up-to-date status.
        await transport.setHandler { _, _ in
            Stage5MockResponse(statusCode: 200, data: release100Data)
        }
        await appState.checkForUpdates(manual: true, checker: checker)
        XCTAssertNil(appState.availableUpdate)
        XCTAssertEqual(appState.latestCheckedRelease?.version, "1.0.0")
        XCTAssertEqual(appState.updateStatusMessage, "当前已是最新版本 (v1.0.0)")
        XCTAssertNil(appState.updateErrorMessage)
        XCTAssertFalse(appState.isUpdateSheetPresented)

        // 4. Manual check with no releases sets no-releases status.
        await transport.setHandler { request, _ in
            if request.url.absoluteString == JMConstants.githubLatestReleaseURL {
                return Stage5MockResponse(statusCode: 404, data: Data())
            }
            return Stage5MockResponse(statusCode: 200, data: Data("[]".utf8))
        }
        await appState.checkForUpdates(manual: true, checker: checker)
        XCTAssertNil(appState.availableUpdate)
        XCTAssertNil(appState.latestCheckedRelease)
        XCTAssertEqual(appState.updateStatusMessage, "GitHub 仓库暂无可下载的 Release（当前 v1.0.0）")
        XCTAssertNil(appState.updateErrorMessage)
        XCTAssertFalse(appState.isUpdateSheetPresented)

        // 5. Manual check overrides an in-flight automatic check cleanly (drops stale error & opens sheet).
        let overrideSuite = makeIsolatedUpdateSuiteName("appstate-override")
        let overrideDefaults = try XCTUnwrap(UserDefaults(suiteName: overrideSuite))
        let overrideAppState = AppState(userDefaults: overrideDefaults)
        let autoStartedGate = Stage5AsyncGate()
        let autoReleaseGate = Stage5AsyncGate()
        let overrideCounter = Stage5AtomicCounter()
        addTeardownBlock {
            Task {
                await autoStartedGate.open()
                await autoReleaseGate.open()
            }
        }
        let overrideTransport = Stage5MockTransport { _, _ in
            let idx = overrideCounter.next()
            if idx == 0 {
                await autoStartedGate.open()
                await autoReleaseGate.wait()
                return Stage5MockResponse(statusCode: 500, data: Data())
            }
            return Stage5MockResponse(statusCode: 200, data: release220Data)
        }
        let overrideChecker = JMAppUpdateChecker(
            transport: overrideTransport,
            currentVersionProvider: { "1.0.0" },
            userDefaultsSuiteName: overrideSuite,
            now: { fixedDate }
        )

        let autoTask = Task {
            await overrideAppState.checkForUpdates(manual: false, checker: overrideChecker)
        }
        await autoStartedGate.wait()
        XCTAssertTrue(overrideAppState.isCheckingForUpdate)

        await overrideAppState.checkForUpdates(manual: true, checker: overrideChecker)
        await autoReleaseGate.open()
        await autoTask.value

        XCTAssertEqual(overrideAppState.availableUpdate?.version, "2.2.0")
        XCTAssertEqual(overrideAppState.updateStatusMessage, "发现新版本 v2.2.0")
        XCTAssertNil(overrideAppState.updateErrorMessage)
        XCTAssertTrue(overrideAppState.isUpdateSheetPresented)
        XCTAssertFalse(overrideAppState.isCheckingForUpdate)
        XCTAssertEqual(overrideCounter.current(), 2)

        // 6. Concurrent manual checks (and concurrent auto check) coalesce onto a single in-flight manual check.
        let coalesceSuite = makeIsolatedUpdateSuiteName("appstate-coalesce")
        let coalesceDefaults = try XCTUnwrap(UserDefaults(suiteName: coalesceSuite))
        let coalesceAppState = AppState(userDefaults: coalesceDefaults)
        let coalesceStartedGate = Stage5AsyncGate()
        let coalesceReleaseGate = Stage5AsyncGate()
        addTeardownBlock {
            Task {
                await coalesceStartedGate.open()
                await coalesceReleaseGate.open()
            }
        }
        let coalesceTransport = Stage5MockTransport { _, _ in
            await coalesceStartedGate.open()
            await coalesceReleaseGate.wait()
            return Stage5MockResponse(statusCode: 200, data: release230Data)
        }
        let coalesceChecker = JMAppUpdateChecker(
            transport: coalesceTransport,
            currentVersionProvider: { "1.0.0" },
            userDefaultsSuiteName: coalesceSuite,
            now: { fixedDate }
        )

        let manual1 = Task {
            await coalesceAppState.checkForUpdates(manual: true, checker: coalesceChecker)
        }
        await coalesceStartedGate.wait()
        XCTAssertTrue(coalesceAppState.isCheckingForUpdate)

        let secondaryEnteredCounter = Stage5AtomicCounter()
        let secondaryEnteredGate = Stage5AsyncGate()
        addTeardownBlock {
            Task {
                await secondaryEnteredGate.open()
            }
        }
        let manual2 = Task { @MainActor in
            if secondaryEnteredCounter.next() + 1 == 2 {
                Task { await secondaryEnteredGate.open() }
            }
            await coalesceAppState.checkForUpdates(manual: true, checker: coalesceChecker)
        }
        let auto3 = Task { @MainActor in
            if secondaryEnteredCounter.next() + 1 == 2 {
                Task { await secondaryEnteredGate.open() }
            }
            await coalesceAppState.checkForUpdates(manual: false, checker: coalesceChecker)
        }
        // Because manual2, auto3, and this test all run on @MainActor, waking after secondaryEnteredGate
        // proves both secondary callers ran synchronously up to `await existingTask.value`.
        await secondaryEnteredGate.wait()
        await coalesceReleaseGate.open()
        await manual1.value
        await manual2.value
        await auto3.value

        let coalescedRequests = await coalesceTransport.requests()
        XCTAssertEqual(coalescedRequests.count, 1, "Concurrent manual/auto update checks must coalesce")
        XCTAssertEqual(coalesceAppState.availableUpdate?.version, "2.3.0")
        XCTAssertEqual(coalesceAppState.updateStatusMessage, "发现新版本 v2.3.0")
        XCTAssertTrue(coalesceAppState.isUpdateSheetPresented)
        XCTAssertFalse(coalesceAppState.isCheckingForUpdate)
        XCTAssertNil(coalesceAppState.updateErrorMessage)
    }

    @MainActor
    func testAppStateIgnoreAvailableUpdateDownloadIPAAndCancelSuppressesCancellationError() async throws {
        let suiteName = makeIsolatedUpdateSuiteName("appstate-download-ignore")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let cacheDir = try makeIsolatedTempDirectory()
        let downloadSession = makeMockDownloadSession()
        let t0 = Date(timeIntervalSince1970: 1_770_300_000)
        let clock = Stage5AtomicDate(t0)

        let validHost = "appstate-ipa-valid-\(UUID().uuidString.lowercased()).test"
        let invalidHost = "appstate-ipa-invalid-\(UUID().uuidString.lowercased()).test"
        let holdHost = "appstate-ipa-hold-\(UUID().uuidString.lowercased()).test"
        let holdStartedGate = Stage5AsyncGate()
        let holdStoppedGate = Stage5AsyncGate()
        addTeardownBlock {
            Task {
                await holdStartedGate.open()
                await holdStoppedGate.open()
            }
        }

        let validIPAData = Self.makeValidMockIPAData(byteCount: 192 * 1024)
        let chunkSize = 64 * 1024
        let validChunks: [Data] = [
            validIPAData.subdata(in: 0..<chunkSize),
            validIPAData.subdata(in: chunkSize..<(chunkSize * 2)),
            validIPAData.subdata(in: (chunkSize * 2)..<validIPAData.count)
        ]

        registerMockDownloadRoute(
            host: validHost,
            behavior: .complete(
                statusCode: 200,
                headers: ["Content-Length": "\(validIPAData.count)"],
                chunks: validChunks
            )
        )
        let corruptBytes = Data("NOT_A_ZIP_FILE_HEADER".utf8)
        registerMockDownloadRoute(
            host: invalidHost,
            behavior: .complete(
                statusCode: 200,
                headers: ["Content-Length": "\(corruptBytes.count)"],
                chunks: [corruptBytes]
            )
        )
        registerMockDownloadRoute(
            host: holdHost,
            behavior: .streamAndHold(
                statusCode: 200,
                headers: ["Content-Length": "\(validIPAData.count)"],
                initialChunks: [validChunks[0]]
            ),
            onStarted: {
                Task { await holdStartedGate.open() }
            },
            onStopped: {
                Task { await holdStoppedGate.open() }
            }
        )

        let release300Data = try Self.encodeJSONData(
            Self.makeGitHubReleasePayload(
                tagName: "v3.0.0",
                name: "JMReader v3.0.0",
                body: "Downloadable IPA release",
                assets: [
                    Self.makeGitHubAssetPayload(
                        name: JMConstants.preferredIPAAssetName,
                        downloadURL: "https://\(validHost)/JMReader-unsigned.ipa",
                        size: Int64(validIPAData.count)
                    )
                ]
            )
        )

        let transport = Stage5MockTransport { _, _ in
            Stage5MockResponse(statusCode: 200, data: release300Data)
        }
        let checker = JMAppUpdateChecker(
            transport: transport,
            downloadSession: downloadSession,
            currentVersionProvider: { "1.0.0" },
            userDefaultsSuiteName: suiteName,
            cacheDirectoryURL: cacheDir,
            now: { clock.get() }
        )
        let appState = AppState(userDefaults: defaults)

        // 1. Calling downloadAvailableUpdateIPA before any release is known reports missingIPAAsset.
        let noReleaseResult = await appState.downloadAvailableUpdateIPA(checker: checker)
        XCTAssertNil(noReleaseResult)
        XCTAssertEqual(appState.updateErrorMessage, JMAppUpdateError.missingIPAAsset.localizedDescription)
        XCTAssertFalse(appState.isDownloadingIPA)
        XCTAssertEqual(appState.ipaDownloadCompletionCount, 0)

        // 2. Manual check finds v3.0.0 and valid download updates progress, release ID, completion count & file URL.
        await appState.checkForUpdates(manual: true, checker: checker)
        XCTAssertEqual(appState.availableUpdate?.version, "3.0.0")
        XCTAssertTrue(appState.isUpdateSheetPresented)

        let downloadedURL = await appState.downloadAvailableUpdateIPA(checker: checker)
        let unwrappedDownloadedURL = try XCTUnwrap(downloadedURL)
        XCTAssertEqual(appState.downloadedIPAFileURL, unwrappedDownloadedURL)
        XCTAssertEqual(appState.downloadedIPAReleaseId, "v3.0.0")
        XCTAssertEqual(appState.validDownloadedIPAURL(for: "v3.0.0"), unwrappedDownloadedURL)
        XCTAssertEqual(appState.ipaDownloadProgress, 1.0)
        XCTAssertEqual(appState.ipaDownloadCompletionCount, 1)
        XCTAssertFalse(appState.isDownloadingIPA)
        XCTAssertNil(appState.updateErrorMessage)
        XCTAssertEqual(try Data(contentsOf: unwrappedDownloadedURL), validIPAData)

        // 3. Invalid IPA archive failure surfaces error and clears download progress/URL without incrementing completion count.
        let originalRelease = try XCTUnwrap(appState.availableUpdate)
        appState.availableUpdate = JMAppRelease(
            tagName: "v3.0.0-invalid",
            title: "Corrupt IPA",
            releaseNotes: "",
            htmlURL: originalRelease.htmlURL,
            ipaDownloadURL: URL(string: "https://\(invalidHost)/JMReader-unsigned.ipa")!,
            ipaFileName: JMConstants.preferredIPAAssetName,
            ipaSizeBytes: Int64(corruptBytes.count)
        )
        let invalidResult = await appState.downloadAvailableUpdateIPA(checker: checker)
        XCTAssertNil(invalidResult)
        XCTAssertFalse(appState.isDownloadingIPA)
        XCTAssertNil(appState.ipaDownloadProgress)
        XCTAssertNil(appState.downloadedIPAFileURL)
        XCTAssertNil(appState.downloadedIPAReleaseId)
        XCTAssertEqual(appState.ipaDownloadCompletionCount, 1)
        XCTAssertEqual(appState.updateErrorMessage, JMAppUpdateError.invalidIPAArchive.localizedDescription)

        // 4. Download survives caller task cancellation (sheet dismiss), while explicit cancelIPADownload cancels & suppresses CancellationError.
        appState.availableUpdate = JMAppRelease(
            tagName: "v3.0.0-stream",
            title: "Streaming IPA",
            releaseNotes: "",
            htmlURL: originalRelease.htmlURL,
            ipaDownloadURL: URL(string: "https://\(holdHost)/JMReader-unsigned.ipa")!,
            ipaFileName: JMConstants.preferredIPAAssetName,
            ipaSizeBytes: Int64(validIPAData.count)
        )
        let downloadTask = Task { @MainActor in
            await appState.downloadAvailableUpdateIPA(checker: checker)
        }
        await holdStartedGate.wait()
        for _ in 0..<200 {
            if appState.isDownloadingIPA,
               let progress = appState.ipaDownloadProgress,
               progress >= 0.3 {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(appState.isDownloadingIPA)
        let midProgress = try XCTUnwrap(appState.ipaDownloadProgress)
        XCTAssertGreaterThan(midProgress, 0.25)
        XCTAssertLessThan(midProgress, 0.5)
        XCTAssertNil(appState.downloadedIPAFileURL)
        let midStreamFiles = try FileManager.default.contentsOfDirectory(atPath: cacheDir.path)
        XCTAssertTrue(midStreamFiles.contains { $0.hasSuffix(".part") })

        // Cancelling the caller task (simulating sheet dismissal) must NOT abort AppState's ipaDownloadTask.
        downloadTask.cancel()
        for _ in 0..<5 {
            await Task.yield()
        }
        XCTAssertTrue(appState.isDownloadingIPA, "In-flight download must survive caller task cancellation")
        XCTAssertEqual(appState.ipaDownloadProgress, midProgress)
        XCTAssertNil(appState.updateErrorMessage)
        let stillStreamingFiles = try FileManager.default.contentsOfDirectory(atPath: cacheDir.path)
        XCTAssertTrue(stillStreamingFiles.contains { $0.hasSuffix(".part") })

        // Explicit cancelIPADownload() cancels the stream, deletes .part, and suppresses CancellationError.
        appState.cancelIPADownload()
        XCTAssertFalse(appState.isDownloadingIPA)
        XCTAssertNil(appState.ipaDownloadProgress)

        let cancelledURL = await downloadTask.value
        await holdStoppedGate.wait()
        await Task.yield()
        XCTAssertNil(cancelledURL)
        XCTAssertFalse(appState.isDownloadingIPA)
        XCTAssertNil(appState.ipaDownloadProgress)
        XCTAssertNil(appState.downloadedIPAFileURL)
        XCTAssertNil(appState.downloadedIPAReleaseId)
        XCTAssertEqual(appState.ipaDownloadCompletionCount, 1)
        XCTAssertNil(appState.updateErrorMessage, "CancellationError must be suppressed from updateErrorMessage")

        let postCancelFiles = try FileManager.default.contentsOfDirectory(atPath: cacheDir.path)
        XCTAssertFalse(postCancelFiles.contains { $0.hasSuffix(".part") || $0.hasSuffix(".ipa") })

        // 5. ignoreAvailableUpdate clears state, dismisses sheet, removes cached IPA on disk, and persists ignored version.
        appState.availableUpdate = originalRelease
        appState.isUpdateSheetPresented = true
        let redownloadedResult = await appState.downloadAvailableUpdateIPA(checker: checker)
        let redownloadedURL = try XCTUnwrap(redownloadedResult)
        XCTAssertEqual(appState.downloadedIPAFileURL, redownloadedURL)
        XCTAssertEqual(appState.downloadedIPAReleaseId, "v3.0.0")
        XCTAssertEqual(appState.ipaDownloadCompletionCount, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: redownloadedURL.path))

        await appState.ignoreAvailableUpdate(checker: checker)
        XCTAssertNil(appState.availableUpdate)
        XCTAssertNil(appState.downloadedIPAFileURL)
        XCTAssertNil(appState.downloadedIPAReleaseId)
        XCTAssertNil(appState.validDownloadedIPAURL(for: "v3.0.0"))
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: redownloadedURL.path),
            "ignoreAvailableUpdate must trigger cleanupDownloadedIPAs() to delete cached IPA on disk"
        )
        XCTAssertFalse(appState.isUpdateSheetPresented)
        XCTAssertFalse(appState.isDownloadingIPA)
        XCTAssertNil(appState.ipaDownloadProgress)
        XCTAssertNil(appState.updateErrorMessage)
        XCTAssertEqual(appState.updateStatusMessage, "已忽略版本 v3.0.0")
        let persistedIgnoredVersion = await checker.ignoredVersion()
        XCTAssertEqual(persistedIgnoredVersion, "3.0.0")

        // Automatic check after cooldown still suppresses ignored version, while manual check resurfaces it.
        clock.set(t0.addingTimeInterval(JMConstants.updateCheckCooldown + 60))
        await appState.checkForUpdates(manual: false, checker: checker)
        XCTAssertNil(appState.availableUpdate)
        XCTAssertFalse(appState.isUpdateSheetPresented)

        await appState.checkForUpdates(manual: true, checker: checker)
        XCTAssertEqual(appState.availableUpdate?.version, "3.0.0")
        XCTAssertTrue(appState.isUpdateSheetPresented)
    }

    @MainActor
    func testAppStateDownloadProgressUnknownSizeReleaseInvalidationAndNonTaskCancelledError() async throws {
        let suiteName = makeIsolatedUpdateSuiteName("appstate-round1-fixes")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let cacheDir = try makeIsolatedTempDirectory()
        let downloadSession = makeMockDownloadSession()
        let fixedDate = Date(timeIntervalSince1970: 1_770_400_000)

        let unknownHoldHost = "appstate-unknown-hold-\(UUID().uuidString.lowercased()).test"
        let unknownCompleteHost = "appstate-unknown-done-\(UUID().uuidString.lowercased()).test"
        let release320Host = "appstate-v320-\(UUID().uuidString.lowercased()).test"
        let sessionCancelHost = "appstate-session-cancel-\(UUID().uuidString.lowercased()).test"

        let unknownStartedGate = Stage5AsyncGate()
        let unknownStoppedGate = Stage5AsyncGate()
        addTeardownBlock {
            Task {
                await unknownStartedGate.open()
                await unknownStoppedGate.open()
            }
        }

        let validIPAData = Self.makeValidMockIPAData(byteCount: 192 * 1024)
        let chunkSize = 64 * 1024
        let validChunks: [Data] = [
            validIPAData.subdata(in: 0..<chunkSize),
            validIPAData.subdata(in: chunkSize..<(chunkSize * 2)),
            validIPAData.subdata(in: (chunkSize * 2)..<validIPAData.count)
        ]

        // Unknown-size stream (no Content-Length header, nil ipaSizeBytes) leaves ipaDownloadProgress == nil mid-flight.
        registerMockDownloadRoute(
            host: unknownHoldHost,
            behavior: .streamAndHold(statusCode: 200, headers: [:], initialChunks: [validChunks[0]]),
            onStarted: {
                Task { await unknownStartedGate.open() }
            },
            onStopped: {
                Task { await unknownStoppedGate.open() }
            }
        )
        registerMockDownloadRoute(
            host: unknownCompleteHost,
            behavior: .complete(statusCode: 200, headers: [:], chunks: validChunks)
        )
        registerMockDownloadRoute(
            host: release320Host,
            behavior: .complete(
                statusCode: 200,
                headers: ["Content-Length": "\(validIPAData.count)"],
                chunks: validChunks
            )
        )
        registerMockDownloadRoute(
            host: sessionCancelHost,
            behavior: .fail(URLError(.cancelled))
        )

        let release310Data = try Self.encodeJSONData(
            Self.makeGitHubReleasePayload(
                tagName: "v3.1.0",
                name: "JMReader v3.1.0",
                body: "Newer release",
                assets: [
                    [
                        "name": JMConstants.preferredIPAAssetName,
                        "browser_download_url": "https://\(unknownCompleteHost)/JMReader-unsigned.ipa",
                        "state": "uploaded"
                    ]
                ]
            )
        )
        let releaseUpToDateData = try Self.encodeJSONData(
            Self.makeGitHubReleasePayload(tagName: "v1.0.0", name: "Current")
        )

        let transport = Stage5MockTransport { _, _ in
            Stage5MockResponse(statusCode: 200, data: release310Data)
        }
        let checker = JMAppUpdateChecker(
            transport: transport,
            downloadSession: downloadSession,
            currentVersionProvider: { "1.0.0" },
            userDefaultsSuiteName: suiteName,
            cacheDirectoryURL: cacheDir,
            now: { fixedDate }
        )
        let appState = AppState(userDefaults: defaults)

        // 1. Unknown-size download keeps ipaDownloadProgress == nil (indeterminate spinner reachable),
        //    and checkForUpdates resolving a newer release cancels the stale in-flight download.
        let release300Unknown = JMAppRelease(
            tagName: "v3.0.0",
            title: "JMReader v3.0.0",
            releaseNotes: "",
            htmlURL: URL(string: "https://github.com/Cart042/JMReader/releases/tag/v3.0.0")!,
            ipaDownloadURL: URL(string: "https://\(unknownHoldHost)/JMReader-unsigned.ipa")!,
            ipaFileName: JMConstants.preferredIPAAssetName,
            ipaSizeBytes: nil
        )
        appState.availableUpdate = release300Unknown

        let staleDownloadTask = Task { @MainActor in
            await appState.downloadAvailableUpdateIPA(checker: checker)
        }
        await unknownStartedGate.wait()
        await Task.yield()
        XCTAssertTrue(appState.isDownloadingIPA)
        XCTAssertNil(appState.ipaDownloadProgress, "Unknown-size download must keep ipaDownloadProgress nil until completion")

        await appState.checkForUpdates(manual: true, checker: checker)
        let staleDownloadResult = await staleDownloadTask.value
        await unknownStoppedGate.wait()
        XCTAssertNil(staleDownloadResult)
        XCTAssertFalse(appState.isDownloadingIPA)
        XCTAssertNil(appState.downloadedIPAFileURL)
        XCTAssertNil(appState.downloadedIPAReleaseId)
        XCTAssertEqual(appState.availableUpdate?.id, "v3.1.0")
        XCTAssertEqual(appState.ipaDownloadCompletionCount, 0)

        // 2. Completing an unknown-size download for v3.1.0 sets progress to 1.0, commits downloadedIPAReleaseId, and validates release match.
        let result310 = await appState.downloadAvailableUpdateIPA(checker: checker)
        let url310 = try XCTUnwrap(result310)
        XCTAssertEqual(appState.ipaDownloadProgress, 1.0)
        XCTAssertEqual(appState.downloadedIPAFileURL, url310)
        XCTAssertEqual(appState.downloadedIPAReleaseId, "v3.1.0")
        XCTAssertEqual(appState.ipaDownloadCompletionCount, 1)
        XCTAssertEqual(appState.validDownloadedIPAURL(for: "v3.1.0"), url310)
        XCTAssertNil(appState.validDownloadedIPAURL(for: "v3.0.0"))

        // 3. Disk eviction invalidates validDownloadedIPAURL(for:), and invalidateDownloadedIPA() clears state.
        try FileManager.default.removeItem(at: url310)
        XCTAssertNil(appState.validDownloadedIPAURL(for: "v3.1.0"))
        appState.invalidateDownloadedIPA()
        XCTAssertNil(appState.downloadedIPAFileURL)
        XCTAssertNil(appState.downloadedIPAReleaseId)

        // 4. Reassigning availableUpdate to a different release ID invalidates cached IPA via didSet.
        let redownloadResult310 = await appState.downloadAvailableUpdateIPA(checker: checker)
        let redownloaded310 = try XCTUnwrap(redownloadResult310)
        XCTAssertEqual(appState.validDownloadedIPAURL(for: "v3.1.0"), redownloaded310)
        XCTAssertEqual(appState.ipaDownloadCompletionCount, 2)

        let release320 = JMAppRelease(
            tagName: "v3.2.0",
            title: "JMReader v3.2.0",
            releaseNotes: "",
            htmlURL: URL(string: "https://github.com/Cart042/JMReader/releases/tag/v3.2.0")!,
            ipaDownloadURL: URL(string: "https://\(release320Host)/JMReader-unsigned.ipa")!,
            ipaFileName: JMConstants.preferredIPAAssetName,
            ipaSizeBytes: Int64(validIPAData.count)
        )
        appState.availableUpdate = release320
        XCTAssertNil(appState.downloadedIPAFileURL)
        XCTAssertNil(appState.downloadedIPAReleaseId)
        XCTAssertNil(appState.validDownloadedIPAURL(for: "v3.1.0"))

        // 5. checkForUpdates resolving .upToDate invalidates cached IPA for v3.2.0.
        let result320 = await appState.downloadAvailableUpdateIPA(checker: checker)
        let url320 = try XCTUnwrap(result320)
        XCTAssertEqual(appState.validDownloadedIPAURL(for: "v3.2.0"), url320)
        XCTAssertEqual(appState.ipaDownloadCompletionCount, 3)

        await transport.setHandler { _, _ in
            Stage5MockResponse(statusCode: 200, data: releaseUpToDateData)
        }
        await appState.checkForUpdates(manual: true, checker: checker)
        XCTAssertNil(appState.availableUpdate)
        XCTAssertNil(appState.downloadedIPAFileURL)
        XCTAssertNil(appState.downloadedIPAReleaseId)
        XCTAssertNil(appState.validDownloadedIPAURL(for: "v3.2.0"))

        // 6. Non-task-cancelled URLError(.cancelled) surfaces updateErrorMessage rather than being swallowed.
        appState.availableUpdate = JMAppRelease(
            tagName: "v3.2.1",
            title: "Session Cancelled IPA",
            releaseNotes: "",
            htmlURL: URL(string: "https://github.com/Cart042/JMReader/releases/tag/v3.2.1")!,
            ipaDownloadURL: URL(string: "https://\(sessionCancelHost)/JMReader-unsigned.ipa")!,
            ipaFileName: JMConstants.preferredIPAAssetName
        )
        let sessionCancelResult = await appState.downloadAvailableUpdateIPA(checker: checker)
        XCTAssertNil(sessionCancelResult)
        XCTAssertFalse(appState.isDownloadingIPA)
        XCTAssertNil(appState.ipaDownloadProgress)
        XCTAssertNotNil(appState.updateErrorMessage, "Non-task-cancelled URLError(.cancelled) must surface error")
        XCTAssertEqual(appState.ipaDownloadCompletionCount, 3)
        await checker.cleanupDownloadedIPAs()
    }
}

// MARK: - Thread-Safe Counter Helper

private final class Stage5AtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int = 0

    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        let current = value
        value += 1
        return current
    }

    func current() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private final class Stage5AtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool

    init(_ initial: Bool) {
        self.value = initial
    }

    func get() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: Bool) {
        lock.lock()
        defer { lock.unlock() }
        value = newValue
    }
}

private final class Stage5AtomicString: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String

    init(_ initial: String) {
        self.value = initial
    }

    func get() -> String {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: String) {
        lock.lock()
        defer { lock.unlock() }
        value = newValue
    }
}

private actor Stage5AsyncGate {
    private var isOpen = false
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var cancelledIds: Set<UUID> = []

    func wait() async {
        if isOpen || Task.isCancelled { return }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if isOpen || cancelledIds.remove(id) != nil {
                    continuation.resume()
                } else {
                    waiters[id] = continuation
                }
            }
        } onCancel: {
            Task {
                await self.cancelWaiter(id: id)
            }
        }
    }

    private func cancelWaiter(id: UUID) {
        if let continuation = waiters.removeValue(forKey: id) {
            continuation.resume()
        } else if !isOpen {
            cancelledIds.insert(id)
        }
    }

    func open() {
        isOpen = true
        cancelledIds.removeAll()
        let pending = waiters.values
        waiters.removeAll()
        for continuation in pending {
            continuation.resume()
        }
    }
}

private final class Stage5AtomicDate: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date

    init(_ initial: Date) {
        self.value = initial
    }

    func get() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: Date) {
        lock.lock()
        defer { lock.unlock() }
        value = newValue
    }
}

private final class Stage5AtomicDoubleArray: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Double] = []

    func append(_ value: Double) {
        lock.lock()
        defer { lock.unlock() }
        values.append(value)
    }

    func snapshot() -> [Double] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }
}

// MARK: - Swift 6 Concurrency-Safe Mock Download URLProtocol

private enum Stage5MockDownloadBehavior: Sendable {
    case complete(statusCode: Int, headers: [String: String], chunks: [Data])
    case streamAndHold(statusCode: Int, headers: [String: String], initialChunks: [Data])
    case fail(URLError)
}

private struct Stage5MockDownloadRoute: Sendable {
    let behavior: Stage5MockDownloadBehavior
    let onStarted: (@Sendable () -> Void)?
    let onStopped: (@Sendable () -> Void)?
}

private final class Stage5MockDownloadProtocolRegistry: @unchecked Sendable {
    static let shared = Stage5MockDownloadProtocolRegistry()

    private let lock = NSLock()
    private var routesByHost: [String: Stage5MockDownloadRoute] = [:]
    private var requestsByHost: [String: [Stage5RecordedRequest]] = [:]

    func register(
        host: String,
        behavior: Stage5MockDownloadBehavior,
        onStarted: (@Sendable () -> Void)? = nil,
        onStopped: (@Sendable () -> Void)? = nil
    ) {
        lock.lock()
        defer { lock.unlock() }
        routesByHost[host] = Stage5MockDownloadRoute(
            behavior: behavior,
            onStarted: onStarted,
            onStopped: onStopped
        )
    }

    func unregister(host: String) {
        lock.lock()
        defer { lock.unlock() }
        routesByHost.removeValue(forKey: host)
        requestsByHost.removeValue(forKey: host)
    }

    func hasRoute(forHost host: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return routesByHost[host] != nil
    }

    func route(forHost host: String) -> Stage5MockDownloadRoute? {
        lock.lock()
        defer { lock.unlock() }
        return routesByHost[host]
    }

    func recordRequest(_ request: URLRequest, forHost host: String) {
        guard let url = request.url else { return }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var queryMap: [String: String] = [:]
        for item in components?.queryItems ?? [] {
            queryMap[item.name] = item.value ?? ""
        }
        let bodyString = request.httpBody.map { String(decoding: $0, as: UTF8.self) } ?? ""
        let snapshot = Stage5RecordedRequest(
            url: url,
            path: url.path,
            method: request.httpMethod ?? "GET",
            headers: request.allHTTPHeaderFields ?? [:],
            queryItems: queryMap,
            bodyString: bodyString
        )
        lock.lock()
        defer { lock.unlock() }
        requestsByHost[host, default: []].append(snapshot)
    }

    func recordedRequests(forHost host: String) -> [Stage5RecordedRequest] {
        lock.lock()
        defer { lock.unlock() }
        return requestsByHost[host] ?? []
    }

    func notifyStopped(forHost host: String) {
        let callback: (@Sendable () -> Void)?
        lock.lock()
        callback = routesByHost[host]?.onStopped
        lock.unlock()
        callback?()
    }
}

private final class Stage5MockDownloadURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host else { return false }
        return Stage5MockDownloadProtocolRegistry.shared.hasRoute(forHost: host)
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url,
              let host = url.host,
              let route = Stage5MockDownloadProtocolRegistry.shared.route(forHost: host) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }

        Stage5MockDownloadProtocolRegistry.shared.recordRequest(request, forHost: host)

        switch route.behavior {
        case let .complete(statusCode, headers, chunks):
            guard let response = HTTPURLResponse(
                url: url,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: headers.isEmpty ? nil : headers
            ) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            for chunk in chunks where !chunk.isEmpty {
                client?.urlProtocol(self, didLoad: chunk)
            }
            client?.urlProtocolDidFinishLoading(self)
            route.onStarted?()

        case let .streamAndHold(statusCode, headers, initialChunks):
            guard let response = HTTPURLResponse(
                url: url,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: headers.isEmpty ? nil : headers
            ) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            for chunk in initialChunks where !chunk.isEmpty {
                client?.urlProtocol(self, didLoad: chunk)
            }
            route.onStarted?()

        case let .fail(error):
            client?.urlProtocol(self, didFailWithError: error)
            route.onStarted?()
        }
    }

    override func stopLoading() {
        if let host = request.url?.host {
            Stage5MockDownloadProtocolRegistry.shared.notifyStopped(forHost: host)
        }
    }
}
