import Foundation

/// Client for the JMComic mobile JSON API and chapter scramble template endpoint.
public actor JMApiClient {
    public static let shared = JMApiClient()

    private let domainManager: JMDomainManager
    private let transport: any JMHTTPTransport
    private var appVersion: String
    private let timestampProvider: @Sendable () -> Int
    private var scrambleCache: [String: Int] = [:]

    private var authToken: String = ""
    private var avsCookie: String = ""
    private var sessionCookies: [String: String] = [:]
    private var authGeneration: UInt64 = 0
    private var authExpiredHandler: (@Sendable () async -> Void)?

    private struct ResponseCookieChanges: Sendable {
        let setCookies: [String: String]
        let deletedNames: Set<String>

        static let empty = ResponseCookieChanges(setCookies: [:], deletedNames: [])
    }

    public init(
        domainManager: JMDomainManager = .shared,
        transport: any JMHTTPTransport = URLSessionHTTPTransport(),
        appVersion: String = JMConstants.appVersion,
        timestampProvider: @escaping @Sendable () -> Int = { Int(Date().timeIntervalSince1970) }
    ) {
        self.domainManager = domainManager
        self.transport = transport
        self.appVersion = appVersion
        self.timestampProvider = timestampProvider
    }

    public func currentAppVersion() -> String {
        appVersion
    }

    // MARK: - Auth Session Management

    public func setAuthExpiredHandler(_ handler: (@Sendable () async -> Void)?) {
        authExpiredHandler = handler
    }

    public func updateAuthSession(jwtToken: String, avs: String, cookies: [String: String] = [:]) {
        authGeneration &+= 1
        authToken = jwtToken.trimmingCharacters(in: .whitespacesAndNewlines)
        var resolvedAVS = avs.trimmingCharacters(in: .whitespacesAndNewlines)
        if resolvedAVS.caseInsensitiveCompare("deleted") == .orderedSame {
            resolvedAVS = ""
        }

        var nextCookies: [String: String] = [:]
        for (key, value) in cookies {
            let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedKey.isEmpty else { continue }
            if trimmedKey.caseInsensitiveCompare("AVS") == .orderedSame {
                let trimmedValue = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if resolvedAVS.isEmpty,
                   !trimmedValue.isEmpty,
                   trimmedValue.caseInsensitiveCompare("deleted") != .orderedSame {
                    resolvedAVS = trimmedValue
                }
                continue
            }
            nextCookies[trimmedKey] = value
        }

        avsCookie = resolvedAVS
        if !resolvedAVS.isEmpty {
            nextCookies["AVS"] = resolvedAVS
        }
        sessionCookies = nextCookies
    }

    public func clearAuthSession() {
        authGeneration &+= 1
        authToken = ""
        avsCookie = ""
        sessionCookies.removeAll()
    }

    public func isAuthenticated() -> Bool {
        !authToken.isEmpty || !avsCookie.isEmpty
    }

    public func authSnapshot() -> (jwtToken: String, avs: String, cookies: [String: String]) {
        (authToken, avsCookie, sessionCookies)
    }

    /// Fetches remote app settings, registers the preferred image CDN host, and updates `appVersion` if newer.
    public func fetchSetting(imageShunt: Int? = nil, bypassCache: Bool = false) async throws -> JMSetting {
        try await fetchSettingCore(
            imageShunt: imageShunt,
            bypassCache: bypassCache,
            registerImageHost: true
        )
    }

    private func fetchSettingCore(
        imageShunt: Int?,
        bypassCache: Bool,
        registerImageHost: Bool
    ) async throws -> JMSetting {
        var queryItems: [URLQueryItem] = []
        if let imageShunt {
            queryItems.append(URLQueryItem(name: "app_img_shunt", value: String(imageShunt)))
            queryItems.append(URLQueryItem(name: "express", value: ""))
        }
        if bypassCache {
            queryItems.append(URLQueryItem(name: "t", value: String(timestampProvider())))
        }

        let setting: JMSetting = try await requestJSON(path: "/setting", queryItems: queryItems)

        if registerImageHost,
           let imgHost = setting.imgHost?.trimmingCharacters(in: .whitespacesAndNewlines),
           !imgHost.isEmpty {
            await domainManager.registerImageHost(imgHost)
        }

        if let remoteVersion = setting.jm3Version?.trimmingCharacters(in: .whitespacesAndNewlines),
           !remoteVersion.isEmpty,
           JMIdentifier.compareVersions(remoteVersion, appVersion) > 0 {
            appVersion = remoteVersion
        }

        return setting
    }

    /// Concurrently discovers image CDN hosts announced across `app_shunts` (or optional `fallbackShuntIds`)
    /// and registers all deduplicated hosts into `JMDomainManager`.
    @discardableResult
    public func discoverImageShuntHosts(
        from initialSetting: JMSetting? = nil,
        fallbackShuntIds: [Int] = []
    ) async -> [String] {
        let setting: JMSetting?
        if let initialSetting {
            setting = initialSetting
        } else {
            setting = try? await fetchSettingCore(
                imageShunt: nil,
                bypassCache: true,
                registerImageHost: false
            )
        }
        guard let setting else {
            return []
        }

        var rawHosts: [String] = []
        if let primaryHost = setting.imgHost?.trimmingCharacters(in: .whitespacesAndNewlines),
           !primaryHost.isEmpty {
            rawHosts.append(primaryHost)
        }

        let sourceKeys = setting.appShunts.isEmpty ? fallbackShuntIds : setting.appShunts.map(\.key)
        var seenKeys = Set<Int>()
        var shuntKeys: [Int] = []
        shuntKeys.reserveCapacity(sourceKeys.count)
        for key in sourceKeys where seenKeys.insert(key).inserted {
            shuntKeys.append(key)
        }

        if !shuntKeys.isEmpty {
            let maxConcurrency = min(4, shuntKeys.count)
            let probedHosts: [(offset: Int, host: String?)] = await withTaskGroup(
                of: (offset: Int, host: String?).self
            ) { group in
                var nextIndex = 0
                while nextIndex < maxConcurrency {
                    let offset = nextIndex
                    let key = shuntKeys[offset]
                    nextIndex += 1
                    group.addTask {
                        guard !Task.isCancelled else { return (offset, nil) }
                        let shuntSetting = try? await self.fetchSettingCore(
                            imageShunt: key,
                            bypassCache: true,
                            registerImageHost: false
                        )
                        let trimmed = shuntSetting?.imgHost?.trimmingCharacters(in: .whitespacesAndNewlines)
                        return (offset, trimmed?.isEmpty == false ? trimmed : nil)
                    }
                }

                var collected: [(offset: Int, host: String?)] = []
                collected.reserveCapacity(shuntKeys.count)
                while let result = await group.next() {
                    collected.append(result)
                    if Task.isCancelled {
                        group.cancelAll()
                        break
                    }
                    if nextIndex < shuntKeys.count {
                        let offset = nextIndex
                        let key = shuntKeys[offset]
                        nextIndex += 1
                        group.addTask {
                            guard !Task.isCancelled else { return (offset, nil) }
                            let shuntSetting = try? await self.fetchSettingCore(
                                imageShunt: key,
                                bypassCache: true,
                                registerImageHost: false
                            )
                            let trimmed = shuntSetting?.imgHost?.trimmingCharacters(in: .whitespacesAndNewlines)
                            return (offset, trimmed?.isEmpty == false ? trimmed : nil)
                        }
                    }
                }
                return collected
            }

            for item in probedHosts.sorted(by: { $0.offset < $1.offset }) {
                if let host = item.host {
                    rawHosts.append(host)
                }
            }
        }

        var seenNormalized = Set<String>()
        var deduplicatedHosts: [String] = []
        deduplicatedHosts.reserveCapacity(rawHosts.count)
        for host in rawHosts {
            let normalized = JMIdentifier.normalizeDomain(host)
            guard !normalized.isEmpty, seenNormalized.insert(normalized).inserted else {
                continue
            }
            deduplicatedHosts.append(normalized)
        }

        guard !deduplicatedHosts.isEmpty else {
            return []
        }
        return await domainManager.registerDiscoveredImageHosts(deduplicatedHosts)
    }

    /// Fetches the latest comic releases page (0-indexed).
    public func fetchLatest(page: Int = 0) async throws -> [JMAlbumSummary] {
        let queryItems = [URLQueryItem(name: "page", value: String(page))]
        let decryptedData = try await requestEncryptedData(path: "/latest", queryItems: queryItems)
        return try Self.decodeAlbumSummaryList(from: decryptedData, endpoint: "/latest")
    }

    // MARK: - Discovery Endpoints

    /// Fetches category definitions and theme tag blocks (`GET /categories`).
    public func fetchCategories() async throws -> JMCategoriesResponse {
        try await requestJSON(path: "/categories", queryItems: [])
    }

    /// Fetches filtered/ranked albums for a category slug and sort order (`GET /categories/filter`).
    public func fetchCategoryFilter(
        categorySlug: String = "0",
        orderBy: JMSortOrder = .dailyRanking,
        page: Int = 1
    ) async throws -> JMCategoryFilterPage {
        let safePage = max(1, page)
        let cleanSlug = categorySlug.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedSlug = cleanSlug.isEmpty ? "0" : cleanSlug
        let queryItems = [
            URLQueryItem(name: "c", value: resolvedSlug),
            URLQueryItem(name: "o", value: orderBy.rawValue),
            URLQueryItem(name: "page", value: String(safePage)),
        ]
        let decoded: JMCategoryFilterPage = try await requestJSON(
            path: "/categories/filter",
            queryItems: queryItems
        )
        if decoded.page != safePage {
            return JMCategoryFilterPage(
                total: decoded.total,
                page: safePage,
                items: decoded.items,
                tags: decoded.tags
            )
        }
        return decoded
    }

    /// Fetches random comic recommendations (`GET /random_recommend`).
    public func fetchRandomRecommend() async throws -> [JMAlbumSummary] {
        let decryptedData = try await requestEncryptedData(path: "/random_recommend", queryItems: [])
        return try Self.decodeAlbumSummaryList(from: decryptedData, endpoint: "/random_recommend")
    }

    /// Searches comics and resolves direct `redirect_aid` hits into a single-album search page.
    public func search(
        query: String,
        page: Int = 1,
        orderBy: JMSortOrder = .latest,
        timeRange: JMTimeRange = .all,
        mainTag: Int = 0
    ) async throws -> JMSearchPage {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let queryItems = [
            URLQueryItem(name: "main_tag", value: String(mainTag)),
            URLQueryItem(name: "search_query", value: trimmedQuery),
            URLQueryItem(name: "page", value: String(page)),
            URLQueryItem(name: "o", value: orderBy.rawValue),
            URLQueryItem(name: "t", value: timeRange.rawValue),
        ]

        let decoded: JMSearchPage = try await requestJSON(path: "/search", queryItems: queryItems)

        if let redirectAid = decoded.redirectAid?.trimmingCharacters(in: .whitespacesAndNewlines),
           !redirectAid.isEmpty,
           decoded.items.isEmpty {
            let album = try await fetchAlbum(id: redirectAid)
            let summary = JMAlbumSummary(
                id: album.id,
                name: album.name,
                author: album.primaryAuthor,
                description: album.description,
                image: "",
                category: nil,
                categorySub: nil,
                tags: album.tags
            )
            return JMSearchPage(
                searchQuery: decoded.searchQuery.isEmpty ? trimmedQuery : decoded.searchQuery,
                total: 1,
                page: page,
                redirectAid: redirectAid,
                items: [summary],
                redirectedAlbum: album
            )
        }

        if decoded.page != page, decoded.page == 1 {
            return JMSearchPage(
                searchQuery: decoded.searchQuery,
                total: decoded.total,
                page: page,
                redirectAid: decoded.redirectAid,
                items: decoded.items,
                redirectedAlbum: decoded.redirectedAlbum
            )
        }

        return decoded
    }

    /// Fetches album details and optionally follows `series_id` redirects when given a chapter ID.
    public func fetchAlbum(id: String, allowRedirect: Bool = true) async throws -> JMAlbumDetail {
        let aid = try JMIdentifier.parse(id)
        let queryItems = [URLQueryItem(name: "id", value: aid)]
        let detail: JMAlbumDetail = try await requestJSON(path: "/album", queryItems: queryItems)

        let seriesId = detail.seriesId.trimmingCharacters(in: .whitespacesAndNewlines)
        if allowRedirect, !seriesId.isEmpty, seriesId != "0", seriesId != detail.id {
            return try await fetchAlbum(id: seriesId, allowRedirect: false)
        }

        return detail
    }

    /// Fetches chapter metadata and page image filenames.
    /// Automatically fails over to backup API domains when a degraded mirror returns an empty `images` list.
    public func fetchChapter(id: String) async throws -> JMChapterDetail {
        let pid = try JMIdentifier.parse(id)
        let queryItems = [URLQueryItem(name: "id", value: pid)]
        return try await performWithFailover(
            path: "/chapter",
            queryItems: { _ in queryItems },
            tokenForTimestamp: { ts in
                JMCrypto.token(timestamp: ts)
            },
            shouldFailoverResult: { chapter in
                chapter.images.isEmpty
            },
            parseResponse: { data, domain, ts in
                let decrypted = try Self.decryptEnvelopeData(from: data, domain: domain, timestamp: ts)
                let cleanData = Self.stripUTF8BOM(decrypted)
                do {
                    return try JSONDecoder().decode(JMChapterDetail.self, from: cleanData)
                } catch {
                    throw JMApiError.decodingFailed(Self.describeError(error))
                }
            }
        )
    }

    /// Fetches and caches `scramble_id` from `/chapter_view_template` using `APP_TOKEN_SECRET_2`.
    public func fetchScrambleId(photoId: String) async throws -> Int {
        let pid = try JMIdentifier.parse(photoId)
        if let cached = scrambleCache[pid] {
            return cached
        }

        let scrambleId = try await performWithFailover(
            path: "/chapter_view_template",
            queryItems: { ts in
                [
                    URLQueryItem(name: "id", value: pid),
                    URLQueryItem(name: "mode", value: "vertical"),
                    URLQueryItem(name: "page", value: "0"),
                    URLQueryItem(name: "app_img_shunt", value: "1"),
                    URLQueryItem(name: "express", value: "off"),
                    URLQueryItem(name: "v", value: String(ts)),
                ]
            },
            tokenForTimestamp: { ts in
                JMCrypto.templateToken(timestamp: ts)
            },
            parseResponse: { data, _, _ in
                let html = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
                return Self.extractScrambleId(from: html) ?? JMConstants.defaultScrambleId
            }
        )

        scrambleCache[pid] = scrambleId
        return scrambleId
    }

    // MARK: - Account, Favorites & Watch History

    /// Authenticates against `POST /login` without stale auth headers and stores the resulting session.
    public func login(username: String, password: String) async throws -> JMUserProfile {
        let cleanUsername = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let formItems = [
            URLQueryItem(name: "username", value: cleanUsername),
            URLQueryItem(name: "password", value: password),
        ]

        let (decryptedData, capturedCookies) = try await requestEncryptedDataWithCookies(
            path: "/login",
            method: "POST",
            formItems: formItems,
            includeAuth: false,
            failoverOn401: false,
            commitCookies: false,
            notifyOn401: false
        )

        let cleanData = Self.stripUTF8BOM(decryptedData)
        if let dict = try? JSONSerialization.jsonObject(with: cleanData) as? [String: Any] {
            let status = (dict["status"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let rawUid = dict["uid"] ?? dict["id"]
            let hasUid: Bool
            if let uidStr = rawUid as? String {
                hasUid = !uidStr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            } else if rawUid is Int || rawUid is Double {
                hasUid = true
            } else {
                hasUid = false
            }

            let errorMessage = ["msg", "errorMsg", "message", "info"]
                .compactMap { dict[$0] as? String }
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }

            if status == "fail" || (!hasUid && errorMessage != nil) {
                throw JMApiError.apiError(code: 401, message: errorMessage ?? "帳號或密碼錯誤")
            }
        }

        let profile: JMUserProfile
        do {
            profile = try JSONDecoder().decode(JMUserProfile.self, from: cleanData)
        } catch {
            throw JMApiError.decodingFailed(Self.describeError(error))
        }

        var nextCookies: [String: String] = [:]
        for (name, value) in capturedCookies.setCookies where name.caseInsensitiveCompare("AVS") != .orderedSame {
            nextCookies[name] = value
        }

        let capturedAVS = capturedCookies.setCookies
            .first(where: { $0.key.caseInsensitiveCompare("AVS") == .orderedSame })?
            .value
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let profileAVS = profile.sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidateAVS = !capturedAVS.isEmpty ? capturedAVS : profileAVS
        let resolvedAVS = candidateAVS.caseInsensitiveCompare("deleted") == .orderedSame ? "" : candidateAVS
        let resolvedJWT = profile.jwtToken.trimmingCharacters(in: .whitespacesAndNewlines)

        authGeneration &+= 1
        authToken = resolvedJWT
        avsCookie = resolvedAVS
        if !resolvedAVS.isEmpty {
            nextCookies["AVS"] = resolvedAVS
        }
        sessionCookies = nextCookies

        return profile.updatingSession(jwtToken: authToken, sessionId: avsCookie)
    }

    /// Performs best-effort `POST /logout` and clears in-memory auth credentials.
    public func logout() async {
        _ = try? await performWithFailoverCore(
            path: "/logout",
            method: "POST",
            queryItems: { _ in [] },
            formItems: nil,
            includeAuth: true,
            failoverOn401: false,
            commitCookies: false,
            notifyOn401: false,
            tokenForTimestamp: { ts in
                JMCrypto.token(timestamp: ts)
            },
            parseResponse: { data, _, _ in
                data
            }
        )
        clearAuthSession()
    }

    /// Fetches the current authenticated user's profile via `GET /user_profile`.
    public func fetchUserProfile() async throws -> JMUserProfile {
        let startAuthGeneration = authGeneration
        let fetched: JMUserProfile = try await requestJSON(
            path: "/user_profile",
            queryItems: [],
            includeAuth: true
        )

        if authGeneration == startAuthGeneration {
            if !fetched.jwtToken.isEmpty {
                authToken = fetched.jwtToken
            }
            if !fetched.sessionId.isEmpty && avsCookie.isEmpty && fetched.sessionId.caseInsensitiveCompare("deleted") != .orderedSame {
                avsCookie = fetched.sessionId
                sessionCookies["AVS"] = fetched.sessionId
            }
        }

        let resolvedJWT = fetched.jwtToken.isEmpty ? (authGeneration == startAuthGeneration ? authToken : "") : fetched.jwtToken
        let resolvedAVS = fetched.sessionId.isEmpty ? (authGeneration == startAuthGeneration ? avsCookie : "") : fetched.sessionId
        return fetched.updatingSession(jwtToken: resolvedJWT, sessionId: resolvedAVS)
    }

    /// Fetches cloud favorites for a folder and sort order (`GET /favorite`).
    public func fetchFavorites(
        page: Int = 1,
        folderId: String = "0",
        orderBy: JMFavoriteSortOrder = .favoriteTime
    ) async throws -> JMFavoritePage {
        let safePage = max(1, page)
        let cleanFolder = folderId.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedFolder = cleanFolder.isEmpty ? "0" : cleanFolder

        let queryItems = [
            URLQueryItem(name: "page", value: String(safePage)),
            URLQueryItem(name: "folder_id", value: resolvedFolder),
            URLQueryItem(name: "o", value: orderBy.rawValue),
        ]

        let decoded: JMFavoritePage = try await requestJSON(
            path: "/favorite",
            queryItems: queryItems,
            includeAuth: true
        )

        let resolvedHasMore = JMFavoritePage.computeHasMore(
            itemCount: decoded.items.count,
            total: decoded.total,
            count: decoded.count,
            page: safePage
        )
        if decoded.page != safePage || decoded.hasMore != resolvedHasMore {
            return JMFavoritePage(
                items: decoded.items,
                folders: decoded.folders,
                total: decoded.total,
                count: decoded.count,
                page: safePage,
                hasMore: resolvedHasMore
            )
        }
        return decoded
    }

    /// Toggles cloud favorite status for an album (`POST /favorite`).
    public func toggleCloudFavorite(albumId: String) async throws -> JMFavoriteToggleResult {
        let aid = try JMIdentifier.parse(albumId)
        return try await requestJSON(
            path: "/favorite",
            method: "POST",
            queryItems: [],
            formItems: [URLQueryItem(name: "aid", value: aid)],
            includeAuth: true
        )
    }

    /// Moves a cloud-favorited album into another favorite folder (`POST /favorite_folder`).
    public func moveCloudFavorite(albumId: String, folderId: String) async throws {
        let aid = try JMIdentifier.parse(albumId)
        let cleanFolder = folderId.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedFolder = cleanFolder.isEmpty ? "0" : cleanFolder

        let decryptedData = try await requestEncryptedData(
            path: "/favorite_folder",
            method: "POST",
            queryItems: [],
            formItems: [
                URLQueryItem(name: "type", value: "move"),
                URLQueryItem(name: "folder_id", value: resolvedFolder),
                URLQueryItem(name: "aid", value: aid),
            ],
            includeAuth: true
        )

        let cleanData = Self.stripUTF8BOM(decryptedData)
        if let result = try? JSONDecoder().decode(JMFavoriteToggleResult.self, from: cleanData),
           !result.status.isEmpty,
           !result.isSuccess {
            let msg = result.message.isEmpty ? "移動收藏夾失敗" : result.message
            throw JMApiError.apiError(code: 400, message: msg)
        }
    }

    /// Fetches cloud watch history (`GET /watch_list`).
    public func fetchWatchHistory(page: Int = 1) async throws -> JMWatchHistoryPage {
        let safePage = max(1, page)
        let decoded: JMWatchHistoryPage = try await requestJSON(
            path: "/watch_list",
            queryItems: [URLQueryItem(name: "page", value: String(safePage))],
            includeAuth: true
        )
        if decoded.page != safePage {
            return JMWatchHistoryPage(
                items: decoded.items,
                total: decoded.total,
                page: safePage
            )
        }
        return decoded
    }

    /// Fetches monthly daily check-in activity info and calendar records (`GET /daily?user_id=<uid>`).
    public func fetchDailyCheckInInfo(userId: String) async throws -> JMDailyCheckInInfo {
        let cleanUid = userId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanUid.isEmpty else {
            throw JMApiError.apiError(code: 401, message: "請先登入會員")
        }
        return try await requestJSON(
            path: "/daily",
            queryItems: [URLQueryItem(name: "user_id", value: cleanUid)],
            includeAuth: true
        )
    }

    /// Executes daily account check-in (`POST /daily_chk` with `user_id` and `daily_id`).
    /// Automatically fetches `daily_id` from `/daily` when not provided.
    public func performDailyCheckIn(userId: String, dailyId: String? = nil) async throws -> JMDailyCheckInResult {
        let cleanUid = userId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanUid.isEmpty else {
            throw JMApiError.apiError(code: 401, message: "請先登入會員")
        }

        let resolvedDailyId: String
        if let provided = dailyId?.trimmingCharacters(in: .whitespacesAndNewlines), !provided.isEmpty {
            resolvedDailyId = provided
        } else {
            let info = try await fetchDailyCheckInInfo(userId: cleanUid)
            let fetchedId = info.dailyId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !fetchedId.isEmpty else {
                throw JMApiError.apiError(code: 400, message: "无法获取当前签到活动标识")
            }
            resolvedDailyId = fetchedId
        }

        return try await performWithFailover(
            path: "/daily_chk",
            method: "POST",
            queryItems: { _ in [] },
            formItems: [
                URLQueryItem(name: "user_id", value: cleanUid),
                URLQueryItem(name: "daily_id", value: resolvedDailyId),
            ],
            includeAuth: true,
            failoverOn401: false,
            tokenForTimestamp: { ts in
                JMCrypto.token(timestamp: ts)
            },
            parseResponse: { data, domain, ts in
                let envelope = try Self.decodeEnvelope(from: data, domain: domain)
                guard envelope.code == 200 else {
                    let message = envelope.errorMsg?.trimmingCharacters(in: .whitespacesAndNewlines)
                    throw JMApiError.apiError(
                        code: envelope.code,
                        message: (message?.isEmpty == false ? message! : nil) ?? "API error (code \(envelope.code))"
                    )
                }

                if let encryptedBase64 = envelope.data?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !encryptedBase64.isEmpty {
                    let decryptedData = try JMCrypto.decryptAPIResponseData(encryptedBase64, timestamp: ts)
                    return try Self.decodeDailyCheckInPayload(from: decryptedData)
                }

                // Some JMComic server versions return an unencrypted array (`{"code":200,"data":[]}`)
                // or object directly on `/daily_chk` success (aligned with venera-jm v1.9.4).
                return try Self.decodeUnencryptedDailyCheckInEnvelope(from: data, envelopeErrorMsg: envelope.errorMsg)
            }
        )
    }

    // MARK: - Community & Comments Endpoints

    /// Fetches album comments (`GET /forum?mode=all&aid=<aid>&page=<page>`) and groups flat `parent_CID` replies.
    public func fetchComments(albumId: String, page: Int = 1) async throws -> JMCommentPage {
        let aid = try JMIdentifier.parse(albumId)
        let safePage = max(1, page)
        let queryItems = [
            URLQueryItem(name: "mode", value: "all"),
            URLQueryItem(name: "aid", value: aid),
            URLQueryItem(name: "page", value: String(safePage)),
        ]

        return try await performWithFailover(
            path: "/forum",
            method: "GET",
            queryItems: { _ in queryItems },
            includeAuth: true,
            failoverOn401: false,
            tokenForTimestamp: { ts in
                JMCrypto.token(timestamp: ts)
            },
            parseResponse: { data, domain, ts in
                let envelope = try Self.decodeEnvelope(from: data, domain: domain)
                guard envelope.code == 200 else {
                    let message = envelope.errorMsg?.trimmingCharacters(in: .whitespacesAndNewlines)
                    throw JMApiError.apiError(
                        code: envelope.code,
                        message: (message?.isEmpty == false ? message! : nil) ?? "API error (code \(envelope.code))"
                    )
                }

                if let encryptedBase64 = envelope.data?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !encryptedBase64.isEmpty {
                    let decryptedData = try JMCrypto.decryptAPIResponseData(encryptedBase64, timestamp: ts)
                    return try Self.decodeCommentPage(from: decryptedData, requestedPage: safePage)
                }

                // Gracefully handle unencrypted `{"code":200,"data":[...]}` and `{"code":200,"data":{...}}` responses.
                let cleanData = Self.stripUTF8BOM(data)
                if let root = try? JSONSerialization.jsonObject(with: cleanData) as? [String: Any],
                   let rawField = root["data"] {
                    if let arr = rawField as? [Any] {
                        if arr.isEmpty {
                            return JMCommentPage(total: 0, page: safePage, items: [], hasMore: false)
                        }
                        if let encoded = try? JSONSerialization.data(withJSONObject: arr) {
                            return try Self.decodeCommentPage(from: encoded, requestedPage: safePage)
                        }
                    }
                    if let dict = rawField as? [String: Any],
                       let encoded = try? JSONSerialization.data(withJSONObject: dict) {
                        return try Self.decodeCommentPage(from: encoded, requestedPage: safePage)
                    }
                }
                return JMCommentPage(total: 0, page: safePage, items: [], hasMore: false)
            }
        )
    }

    /// Posts a new comment or replies to an existing comment (`POST /comment`).
    /// Surfaces server-side failures (`status == "fail"` / non-200 non-401 envelope codes) cleanly in `JMCommentPostResult`.
    public func postComment(
        albumId: String,
        comment: String,
        replyToCommentId: String? = nil
    ) async throws -> JMCommentPostResult {
        let aid = try JMIdentifier.parse(albumId)
        let cleanComment = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanComment.isEmpty else {
            return JMCommentPostResult(status: "fail", message: "评论内容不能为空", commentId: nil, isSuccess: false)
        }

        var formItems = [
            URLQueryItem(name: "aid", value: aid),
            URLQueryItem(name: "comment", value: cleanComment),
        ]
        if let replyId = replyToCommentId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !replyId.isEmpty {
            formItems.append(URLQueryItem(name: "comment_id", value: replyId))
        }

        return try await performWithFailover(
            path: "/comment",
            method: "POST",
            queryItems: { _ in [] },
            formItems: formItems,
            includeAuth: true,
            failoverOn401: false,
            tokenForTimestamp: { ts in
                JMCrypto.token(timestamp: ts)
            },
            parseResponse: { data, domain, ts in
                try Self.decodeCommentPostEnvelope(
                    from: data,
                    domain: domain,
                    timestamp: ts,
                    fallbackFailureMessage: "评论发表失败",
                    emptySuccessMessage: "评论已发表",
                    fallbackCommentId: nil
                )
            }
        )
    }

    /// Deletes a comment posted by the authenticated user (`POST /comment_delete`).
    public func deleteComment(albumId: String, commentId: String) async throws -> JMCommentPostResult {
        let aid = try JMIdentifier.parse(albumId)
        let cleanCommentId = commentId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanCommentId.isEmpty else {
            throw JMApiError.invalidIdentifier(commentId)
        }

        let formItems = [
            URLQueryItem(name: "comment_id", value: cleanCommentId),
            URLQueryItem(name: "aid", value: aid),
        ]

        return try await performWithFailover(
            path: "/comment_delete",
            method: "POST",
            queryItems: { _ in [] },
            formItems: formItems,
            includeAuth: true,
            failoverOn401: false,
            tokenForTimestamp: { ts in
                JMCrypto.token(timestamp: ts)
            },
            parseResponse: { data, domain, ts in
                try Self.decodeCommentPostEnvelope(
                    from: data,
                    domain: domain,
                    timestamp: ts,
                    fallbackFailureMessage: "删除评论失败",
                    emptySuccessMessage: "评论已删除",
                    fallbackCommentId: cleanCommentId
                )
            }
        )
    }

    /// Likes an album (`POST /like` with form `id=<aid>`).
    public func likeAlbum(albumId: String) async throws -> JMLikeResult {
        let aid = try JMIdentifier.parse(albumId)
        let formItems = [URLQueryItem(name: "id", value: aid)]

        return try await performWithFailover(
            path: "/like",
            method: "POST",
            queryItems: { _ in [] },
            formItems: formItems,
            includeAuth: true,
            failoverOn401: false,
            tokenForTimestamp: { ts in
                JMCrypto.token(timestamp: ts)
            },
            parseResponse: { data, domain, ts in
                try Self.decodeLikeEnvelope(from: data, domain: domain, timestamp: ts)
            }
        )
    }

    // MARK: - Private Request & Failover Helpers

    private func requestJSON<T: Decodable & Sendable>(
        path: String,
        method: String = "GET",
        queryItems: [URLQueryItem] = [],
        formItems: [URLQueryItem]? = nil,
        includeAuth: Bool = true,
        failoverOn401: Bool = false
    ) async throws -> T {
        let decryptedData = try await requestEncryptedData(
            path: path,
            method: method,
            queryItems: queryItems,
            formItems: formItems,
            includeAuth: includeAuth,
            failoverOn401: failoverOn401
        )
        let cleanData = Self.stripUTF8BOM(decryptedData)
        do {
            return try JSONDecoder().decode(T.self, from: cleanData)
        } catch {
            throw JMApiError.decodingFailed(Self.describeError(error))
        }
    }

    private func requestEncryptedData(
        path: String,
        method: String = "GET",
        queryItems: [URLQueryItem] = [],
        formItems: [URLQueryItem]? = nil,
        includeAuth: Bool = true,
        failoverOn401: Bool = false
    ) async throws -> Data {
        let (data, _) = try await requestEncryptedDataWithCookies(
            path: path,
            method: method,
            queryItems: queryItems,
            formItems: formItems,
            includeAuth: includeAuth,
            failoverOn401: failoverOn401,
            commitCookies: true,
            notifyOn401: true
        )
        return data
    }

    private func requestEncryptedDataWithCookies(
        path: String,
        method: String = "GET",
        queryItems: [URLQueryItem] = [],
        formItems: [URLQueryItem]? = nil,
        includeAuth: Bool = true,
        failoverOn401: Bool = false,
        commitCookies: Bool = true,
        notifyOn401: Bool = true
    ) async throws -> (Data, ResponseCookieChanges) {
        try await performWithFailoverCore(
            path: path,
            method: method,
            queryItems: { _ in queryItems },
            formItems: formItems,
            includeAuth: includeAuth,
            failoverOn401: failoverOn401,
            commitCookies: commitCookies,
            notifyOn401: notifyOn401,
            tokenForTimestamp: { ts in
                JMCrypto.token(timestamp: ts)
            },
            parseResponse: { data, domain, ts in
                try Self.decryptEnvelopeData(from: data, domain: domain, timestamp: ts)
            }
        )
    }

    private func performWithFailover<Result: Sendable>(
        path: String,
        method: String = "GET",
        queryItems: @Sendable (_ timestamp: Int) -> [URLQueryItem] = { _ in [] },
        formItems: [URLQueryItem]? = nil,
        includeAuth: Bool = true,
        failoverOn401: Bool = false,
        tokenForTimestamp: @Sendable (_ timestamp: Int) -> String,
        shouldFailoverResult: (@Sendable (Result) -> Bool)? = nil,
        parseResponse: @Sendable (_ data: Data, _ domain: String, _ timestamp: Int) throws -> Result
    ) async throws -> Result {
        let (result, _) = try await performWithFailoverCore(
            path: path,
            method: method,
            queryItems: queryItems,
            formItems: formItems,
            includeAuth: includeAuth,
            failoverOn401: failoverOn401,
            commitCookies: true,
            notifyOn401: true,
            tokenForTimestamp: tokenForTimestamp,
            shouldFailoverResult: shouldFailoverResult,
            parseResponse: parseResponse
        )
        return result
    }

    private enum AttemptPassOutcome<Result: Sendable>: Sendable {
        case succeeded(Result, ResponseCookieChanges)
        case exhausted(
            lastError: (any Error)?,
            sawDomainLevelFailure: Bool,
            degradedFallback: (result: Result, cookies: ResponseCookieChanges, authGeneration: UInt64)?,
            degradedDomains: [String]
        )
    }

    private func performWithFailoverCore<Result: Sendable>(
        path: String,
        method: String = "GET",
        queryItems: @Sendable (_ timestamp: Int) -> [URLQueryItem],
        formItems: [URLQueryItem]? = nil,
        includeAuth: Bool = true,
        failoverOn401: Bool = false,
        commitCookies: Bool = true,
        notifyOn401: Bool = true,
        tokenForTimestamp: @Sendable (_ timestamp: Int) -> String,
        shouldFailoverResult: (@Sendable (Result) -> Bool)? = nil,
        parseResponse: @Sendable (_ data: Data, _ domain: String, _ timestamp: Int) throws -> Result
    ) async throws -> (Result, ResponseCookieChanges) {
        let initialSnapshot = await domainManager.candidateApiDomainsWithEpoch()
        guard !initialSnapshot.domains.isEmpty else {
            throw JMApiError.allDomainsFailed(lastError: "No candidate API domains available")
        }

        var triedDomains = Set<String>()
        let firstPass = try await runFailoverAttemptPass(
            candidates: initialSnapshot.domains,
            startEpoch: initialSnapshot.epoch,
            promoteOnFirstCandidate: false,
            triedDomains: &triedDomains,
            path: path,
            method: method,
            queryItems: queryItems,
            formItems: formItems,
            includeAuth: includeAuth,
            failoverOn401: failoverOn401,
            commitCookies: commitCookies,
            notifyOn401: notifyOn401,
            tokenForTimestamp: tokenForTimestamp,
            shouldFailoverResult: shouldFailoverResult,
            parseResponse: parseResponse
        )

        var lastError: (any Error)?
        var fallbackCandidate: (result: Result, cookies: ResponseCookieChanges, authGeneration: UInt64)?
        switch firstPass {
        case let .succeeded(result, capturedCookies):
            return (result, capturedCookies)
        case let .exhausted(passError, sawDomainLevelFailure, passFallback, passDegradedDomains):
            lastError = passError
            fallbackCandidate = passFallback
            if sawDomainLevelFailure {
                let refreshedSnapshot = await domainManager.refreshApiDomainsForRecovery()
                let freshCandidates = refreshedSnapshot.domains.filter { !triedDomains.contains($0) }
                if !freshCandidates.isEmpty {
                    let recoveryPass = try await runFailoverAttemptPass(
                        candidates: freshCandidates,
                        startEpoch: refreshedSnapshot.epoch,
                        promoteOnFirstCandidate: true,
                        triedDomains: &triedDomains,
                        path: path,
                        method: method,
                        queryItems: queryItems,
                        formItems: formItems,
                        includeAuth: includeAuth,
                        failoverOn401: failoverOn401,
                        commitCookies: commitCookies,
                        notifyOn401: notifyOn401,
                        tokenForTimestamp: tokenForTimestamp,
                        shouldFailoverResult: shouldFailoverResult,
                        parseResponse: parseResponse
                    )
                    switch recoveryPass {
                    case let .succeeded(result, capturedCookies):
                        for badDomain in passDegradedDomains {
                            await domainManager.reportApiFailure(
                                failedDomain: badDomain,
                                statusCode: nil,
                                persist: true,
                                expectedEpoch: refreshedSnapshot.epoch
                            )
                        }
                        return (result, capturedCookies)
                    case let .exhausted(recoveryError, _, recoveryFallback, _):
                        if let recoveryError {
                            lastError = recoveryError
                        }
                        if fallbackCandidate == nil {
                            fallbackCandidate = recoveryFallback
                        }
                    }
                }
            }
        }

        if let fallbackCandidate {
            if commitCookies {
                commitResponseCookies(
                    fallbackCandidate.cookies,
                    expectedAuthGeneration: fallbackCandidate.authGeneration
                )
            }
            return (fallbackCandidate.result, fallbackCandidate.cookies)
        }

        throw JMApiError.allDomainsFailed(lastError: lastError?.localizedDescription ?? "All domains failed")
    }

    private func runFailoverAttemptPass<Result: Sendable>(
        candidates: [String],
        startEpoch: UInt64,
        promoteOnFirstCandidate: Bool,
        triedDomains: inout Set<String>,
        path: String,
        method: String,
        queryItems: @Sendable (_ timestamp: Int) -> [URLQueryItem],
        formItems: [URLQueryItem]?,
        includeAuth: Bool,
        failoverOn401: Bool,
        commitCookies: Bool,
        notifyOn401: Bool,
        tokenForTimestamp: @Sendable (_ timestamp: Int) -> String,
        shouldFailoverResult: (@Sendable (Result) -> Bool)?,
        parseResponse: @Sendable (_ data: Data, _ domain: String, _ timestamp: Int) throws -> Result
    ) async throws -> AttemptPassOutcome<Result> {
        var lastError: (any Error)?
        var sawDomainLevelFailure = false
        var degradedFallback: (result: Result, cookies: ResponseCookieChanges, authGeneration: UInt64)?
        var degradedDomains: [String] = []

        for (index, domain) in candidates.enumerated() {
            guard triedDomains.insert(domain).inserted else { continue }
            try Task.checkCancellation()

            let ts = timestampProvider()
            let url = try await domainManager.apiURL(
                path: path,
                queryItems: queryItems(ts),
                domain: domain
            )

            var request = URLRequest(url: url)
            request.httpMethod = method
            request.httpShouldHandleCookies = false
            request.setValue(tokenForTimestamp(ts), forHTTPHeaderField: "token")
            request.setValue(JMCrypto.tokenParam(timestamp: ts, version: appVersion), forHTTPHeaderField: "tokenparam")
            request.setValue("*/*", forHTTPHeaderField: "Accept")
            request.setValue(JMConstants.apiAcceptEncoding, forHTTPHeaderField: "Accept-Encoding")
            request.setValue(JMConstants.userAgent, forHTTPHeaderField: "User-Agent")

            if formItems != nil || method.uppercased() == "POST" {
                request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
                if let formItems, !formItems.isEmpty {
                    var formComponents = URLComponents()
                    formComponents.queryItems = formItems
                    // Encode literal '+' as '%2B' so x-www-form-urlencoded servers do not convert '+' to space.
                    let encodedBody = (formComponents.percentEncodedQuery ?? "")
                        .replacingOccurrences(of: "+", with: "%2B")
                    request.httpBody = Data(encodedBody.utf8)
                }
            }

            let sentAuthGeneration = authGeneration
            var didSendCredentials = false
            if includeAuth {
                if !authToken.isEmpty {
                    request.setValue("Bearer \(authToken)", forHTTPHeaderField: "Authorization")
                    didSendCredentials = true
                }
                var cookiesToSend = sessionCookies
                if !avsCookie.isEmpty {
                    for key in Array(cookiesToSend.keys) where key.caseInsensitiveCompare("AVS") == .orderedSame {
                        cookiesToSend.removeValue(forKey: key)
                    }
                    cookiesToSend["AVS"] = avsCookie
                    didSendCredentials = true
                } else if cookiesToSend.keys.contains(where: { $0.caseInsensitiveCompare("AVS") == .orderedSame }) {
                    didSendCredentials = true
                }
                if !cookiesToSend.isEmpty {
                    let cookieHeader = cookiesToSend.keys
                        .sorted()
                        .map { "\($0)=\(cookiesToSend[$0] ?? "")" }
                        .joined(separator: "; ")
                    request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
                }
            } else {
                // Only preserve transport/WAF challenge cookies (e.g., Cloudflare clearance) on unauthenticated
                // requests like POST /login so stale account-scoped cookies never leak across accounts.
                let challengeCookies = sessionCookies.filter {
                    Self.isTransportChallengeCookie($0.key)
                }
                if !challengeCookies.isEmpty {
                    let cookieHeader = challengeCookies.keys
                        .sorted()
                        .map { "\($0)=\(challengeCookies[$0] ?? "")" }
                        .joined(separator: "; ")
                    request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
                }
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
                    sawDomainLevelFailure = true
                    await domainManager.reportApiFailure(
                        failedDomain: domain,
                        statusCode: nil,
                        persist: false,
                        expectedEpoch: startEpoch
                    )
                }
                continue
            }

            if response.statusCode == 401 {
                if JMDomainManager.isLikelyHTMLPayload(data) {
                    let preview = Self.previewText(from: data)
                    lastError = JMApiError.httpStatus(
                        response.statusCode,
                        domain: domain,
                        message: preview.isEmpty ? nil : preview
                    )
                    sawDomainLevelFailure = true
                    await domainManager.reportApiFailure(
                        failedDomain: domain,
                        statusCode: nil,
                        persist: true,
                        expectedEpoch: startEpoch
                    )
                    continue
                }
                let message = Self.extract401Message(from: data, domain: domain)
                if failoverOn401 {
                    lastError = JMApiError.apiError(code: 401, message: message)
                    sawDomainLevelFailure = true
                    await domainManager.reportApiFailure(
                        failedDomain: domain,
                        statusCode: nil,
                        persist: true,
                        expectedEpoch: startEpoch
                    )
                    continue
                }
                if includeAuth {
                    await handleAuthExpired(
                        expectedGeneration: sentAuthGeneration,
                        didSendCredentials: didSendCredentials,
                        notify: notifyOn401
                    )
                }
                throw JMApiError.apiError(code: 401, message: message)
            }

            if JMDomainManager.shouldFailoverApi(statusCode: response.statusCode, data: data) {
                let preview = Self.previewText(from: data)
                lastError = JMApiError.httpStatus(
                    response.statusCode,
                    domain: domain,
                    message: preview.isEmpty ? nil : preview
                )
                sawDomainLevelFailure = true
                await domainManager.reportApiFailure(
                    failedDomain: domain,
                    statusCode: nil,
                    persist: true,
                    expectedEpoch: startEpoch
                )
                continue
            }

            if response.statusCode != 200 {
                let preview = Self.previewText(from: data)
                throw JMApiError.httpStatus(
                    response.statusCode,
                    domain: domain,
                    message: preview.isEmpty ? nil : preview
                )
            }

            do {
                let result = try parseResponse(data, domain, ts)
                let capturedCookies = Self.extractResponseCookies(from: response, url: url)
                if let shouldFailoverResult, shouldFailoverResult(result) {
                    if degradedFallback == nil {
                        degradedFallback = (result, capturedCookies, sentAuthGeneration)
                    }
                    degradedDomains.append(domain)
                    sawDomainLevelFailure = true
                    continue
                }
                if !degradedDomains.isEmpty {
                    for badDomain in degradedDomains {
                        await domainManager.reportApiFailure(
                            failedDomain: badDomain,
                            statusCode: nil,
                            persist: true,
                            expectedEpoch: startEpoch
                        )
                    }
                }
                if commitCookies {
                    commitResponseCookies(capturedCookies, expectedAuthGeneration: sentAuthGeneration)
                }
                await domainManager.reportApiSuccess(domain)
                if promoteOnFirstCandidate || index > 0 || !degradedDomains.isEmpty {
                    await domainManager.promoteApiDomainAfterFailover(domain, expectedEpoch: startEpoch)
                }
                return .succeeded(result, capturedCookies)
            } catch let error as JMApiError {
                if case .nonJSONResponse = error {
                    lastError = error
                    sawDomainLevelFailure = true
                    // Pass `nil` because statusCode is 200; HTML challenge / non-JSON responses must still rotate the pool.
                    await domainManager.reportApiFailure(
                        failedDomain: domain,
                        statusCode: nil,
                        persist: true,
                        expectedEpoch: startEpoch
                    )
                    continue
                }
                if case .apiError(let code, _) = error, code == 401, includeAuth {
                    await handleAuthExpired(
                        expectedGeneration: sentAuthGeneration,
                        didSendCredentials: didSendCredentials,
                        notify: notifyOn401
                    )
                }
                throw error
            }
        }

        return .exhausted(
            lastError: lastError,
            sawDomainLevelFailure: sawDomainLevelFailure,
            degradedFallback: degradedFallback,
            degradedDomains: degradedDomains
        )
    }

    private func handleAuthExpired(
        expectedGeneration: UInt64,
        didSendCredentials: Bool,
        notify: Bool
    ) async {
        guard didSendCredentials && authGeneration == expectedGeneration else {
            return
        }
        authGeneration &+= 1
        authToken = ""
        avsCookie = ""
        removeAVSFromSessionCookies()
        if notify, let handler = authExpiredHandler {
            await handler()
        }
    }

    private func commitResponseCookies(
        _ cookies: ResponseCookieChanges,
        expectedAuthGeneration: UInt64
    ) {
        guard authGeneration == expectedAuthGeneration else { return }

        for deletedName in cookies.deletedNames {
            if deletedName.caseInsensitiveCompare("AVS") == .orderedSame {
                avsCookie = ""
                removeAVSFromSessionCookies()
            } else {
                for key in Array(sessionCookies.keys) where key.caseInsensitiveCompare(deletedName) == .orderedSame {
                    sessionCookies.removeValue(forKey: key)
                }
            }
        }

        for (name, value) in cookies.setCookies {
            if name.caseInsensitiveCompare("AVS") == .orderedSame {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty && trimmed.caseInsensitiveCompare("deleted") != .orderedSame {
                    avsCookie = trimmed
                    sessionCookies["AVS"] = trimmed
                }
            } else {
                sessionCookies[name] = value
            }
        }
    }

    private func removeAVSFromSessionCookies() {
        for key in Array(sessionCookies.keys) where key.caseInsensitiveCompare("AVS") == .orderedSame {
            sessionCookies.removeValue(forKey: key)
        }
    }

    private static func isDomainLevelTransportError(_ error: any Error) -> Bool {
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

    private static func isTransportChallengeCookie(_ name: String) -> Bool {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower == "cf_clearance"
            || lower == "__cf_bm"
            || lower.hasPrefix("cf_")
            || lower.hasPrefix("__cf")
    }

    // MARK: - Parsing Helpers

    private static func decryptEnvelopeData(
        from data: Data,
        domain: String,
        timestamp: Int
    ) throws -> Data {
        let envelope = try decodeEnvelope(from: data, domain: domain)
        guard envelope.code == 200 else {
            let message = envelope.errorMsg?.trimmingCharacters(in: .whitespacesAndNewlines)
            throw JMApiError.apiError(
                code: envelope.code,
                message: (message?.isEmpty == false ? message! : nil) ?? "API error (code \(envelope.code))"
            )
        }

        guard let encryptedBase64 = envelope.data?.trimmingCharacters(in: .whitespacesAndNewlines),
              !encryptedBase64.isEmpty else {
            throw JMApiError.emptyResponseData
        }

        // Decryption must use the exact same timestamp `ts` that signed this request attempt.
        return try JMCrypto.decryptAPIResponseData(encryptedBase64, timestamp: timestamp)
    }

    private static func normalizedHeaderFields(from response: HTTPURLResponse) -> [String: String] {
        var result: [String: String] = [:]
        for (rawKey, rawValue) in response.allHeaderFields {
            let key = String(describing: rawKey)
            let value = String(describing: rawValue)
            if key.caseInsensitiveCompare("Set-Cookie") == .orderedSame {
                if let existing = result["Set-Cookie"], !existing.isEmpty {
                    result["Set-Cookie"] = "\(existing), \(value)"
                } else {
                    result["Set-Cookie"] = value
                }
            } else {
                result[key] = value
            }
        }
        return result
    }

    private static func extractResponseCookies(
        from response: HTTPURLResponse,
        url: URL,
        referenceDate: Date = Date()
    ) -> ResponseCookieChanges {
        let headerFields = normalizedHeaderFields(from: response)
        let parsed = HTTPCookie.cookies(withResponseHeaderFields: headerFields, for: url)
        var setCookies: [String: String] = [:]
        var deletedNames = Set<String>()

        for cookie in parsed {
            let name = cookie.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            let trimmedValue = cookie.value.trimmingCharacters(in: .whitespacesAndNewlines)
            let isExpired = cookie.expiresDate.map { $0 <= referenceDate } ?? false
            let isAVSDeleted = name.caseInsensitiveCompare("AVS") == .orderedSame
                && (trimmedValue.isEmpty || trimmedValue.caseInsensitiveCompare("deleted") == .orderedSame)

            if isExpired || isAVSDeleted {
                for existingKey in Array(setCookies.keys) where existingKey.caseInsensitiveCompare(name) == .orderedSame {
                    setCookies.removeValue(forKey: existingKey)
                }
                deletedNames.insert(name)
            } else {
                for existingDeleted in Array(deletedNames) where existingDeleted.caseInsensitiveCompare(name) == .orderedSame {
                    deletedNames.remove(existingDeleted)
                }
                setCookies[name] = cookie.value
            }
        }
        return ResponseCookieChanges(setCookies: setCookies, deletedNames: deletedNames)
    }

    private static func extract401Message(from data: Data, domain: String) -> String {
        if let envelope = try? decodeEnvelope(from: data, domain: domain),
           let msg = envelope.errorMsg?.trimmingCharacters(in: .whitespacesAndNewlines),
           !msg.isEmpty {
            return msg
        }

        let cleanData = stripUTF8BOM(data)
        if let dict = try? JSONSerialization.jsonObject(with: cleanData) as? [String: Any] {
            let candidates = ["errorMsg", "msg", "message", "info"]
                .compactMap { dict[$0] as? String }
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }
            if let candidates {
                return candidates
            }
        }

        return "請先登入會員"
    }

    private static func decodeEnvelope(from data: Data, domain: String) throws -> JMApiEnvelope {
        guard let rawText = String(data: data, encoding: .utf8) else {
            throw JMApiError.nonJSONResponse(domain: domain, preview: "<non-utf8 \(data.count) bytes>")
        }

        let trimCharacters = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}"))
        let trimmed = rawText.trimmingCharacters(in: trimCharacters)
        guard !trimmed.isEmpty else {
            throw JMApiError.nonJSONResponse(domain: domain, preview: "")
        }

        let decoder = JSONDecoder()

        if trimmed.hasPrefix("{") && trimmed.hasSuffix("}"),
           let envelope = try? decoder.decode(JMApiEnvelope.self, from: Data(trimmed.utf8)) {
            return envelope
        }

        // Fallback for responses where server debug/PHP warnings wrap the JSON object.
        if let envelope = extractEnvelopeFromEmbeddedJSON(in: trimmed, decoder: decoder) {
            return envelope
        }

        throw JMApiError.nonJSONResponse(domain: domain, preview: String(trimmed.prefix(200)))
    }

    private static func extractEnvelopeFromEmbeddedJSON(
        in text: String,
        decoder: JSONDecoder
    ) -> JMApiEnvelope? {
        var index = text.startIndex
        while index < text.endIndex {
            if text[index] == "{" {
                if let endIndex = findMatchingBrace(in: text, from: index) {
                    let candidate = String(text[index...endIndex])
                    if let envelope = try? decoder.decode(JMApiEnvelope.self, from: Data(candidate.utf8)) {
                        return envelope
                    }
                }
            }
            index = text.index(after: index)
        }
        return nil
    }

    private static func findMatchingBrace(in text: String, from start: String.Index) -> String.Index? {
        var depth = 0
        var inString = false
        var escaped = false
        var cursor = start

        while cursor < text.endIndex {
            let ch = text[cursor]
            if inString {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
            } else {
                if ch == "\"" {
                    inString = true
                } else if ch == "{" {
                    depth += 1
                } else if ch == "}" {
                    depth -= 1
                    if depth == 0 {
                        return cursor
                    }
                }
            }
            cursor = text.index(after: cursor)
        }

        return nil
    }

    private static func decodeDailyCheckInPayload(from data: Data) throws -> JMDailyCheckInResult {
        let cleanData = stripUTF8BOM(data)
        let jsonObject: Any
        do {
            jsonObject = try JSONSerialization.jsonObject(with: cleanData, options: [.fragmentsAllowed])
        } catch {
            let text = String(data: cleanData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !text.isEmpty {
                return try interpretDailyCheckInMessage(text, status: nil, errorField: nil)
            }
            throw JMApiError.decodingFailed(describeError(error))
        }

        if let dict = jsonObject as? [String: Any] {
            return try parseDailyCheckInDictionary(dict)
        }
        if jsonObject is [Any] {
            return JMDailyCheckInResult(
                outcome: .checkedIn,
                message: "签到成功",
                confirmedByServerMessage: false
            )
        }
        if let str = jsonObject as? String, !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return try interpretDailyCheckInMessage(str, status: nil, errorField: nil)
        }
        throw JMApiError.emptyResponseData
    }

    private static func decodeUnencryptedDailyCheckInEnvelope(
        from rawData: Data,
        envelopeErrorMsg: String?
    ) throws -> JMDailyCheckInResult {
        let trimmedErr = envelopeErrorMsg?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanData = stripUTF8BOM(rawData)
        let root = try? JSONSerialization.jsonObject(with: cleanData) as? [String: Any]

        if let rawField = root?["data"] {
            if let dict = rawField as? [String: Any], !dict.isEmpty {
                return try parseDailyCheckInDictionary(dict)
            }
            if let str = rawField as? String {
                let trimmedStr = str.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedStr.isEmpty {
                    return try interpretDailyCheckInMessage(trimmedStr, status: nil, errorField: nil)
                }
            }
        }

        if !trimmedErr.isEmpty {
            if JMDailyCheckInResult.matchesAlreadyCheckedIn(trimmedErr) {
                return JMDailyCheckInResult(
                    outcome: .alreadyCheckedIn,
                    message: trimmedErr,
                    confirmedByServerMessage: true
                )
            }
            if looksLikePositiveDailyCheckInMessage(trimmedErr) {
                return JMDailyCheckInResult(
                    outcome: .checkedIn,
                    message: trimmedErr,
                    confirmedByServerMessage: true
                )
            }
            throw JMApiError.apiError(code: 200, message: trimmedErr)
        }

        if root?["data"] is [Any] {
            return JMDailyCheckInResult(
                outcome: .checkedIn,
                message: "签到成功",
                confirmedByServerMessage: false
            )
        }
        throw JMApiError.emptyResponseData
    }

    private static func looksLikePositiveDailyCheckInMessage(_ message: String) -> Bool {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let lower = trimmed.lowercased()
        let negativeSignals = [
            "失敗", "失败", "錯誤", "错误", "無效", "无效", "登入", "登录",
            "未開始", "未开始", "已結束", "已结束", "不可", "權限", "权限",
            "異常", "异常", "error", "fail", "invalid"
        ]
        if negativeSignals.contains(where: { lower.contains($0) || trimmed.contains($0) }) {
            return false
        }
        return lower.contains("jcoin")
            || lower.contains("exp")
            || trimmed.contains("成功")
            || trimmed.contains("獲得")
            || trimmed.contains("获得")
            || trimmed.contains("獎勵")
            || trimmed.contains("奖励")
            || lower == "ok"
            || lower == "success"
    }

    private static func parseDailyCheckInDictionary(_ dict: [String: Any]) throws -> JMDailyCheckInResult {
        let message = ["msg", "message", "errorMsg", "info"]
            .compactMap { dict[$0] as? String }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? ""

        let statusString: String? = {
            if let s = dict["status"] as? String {
                return s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            }
            if let n = dict["status"] as? Int {
                return String(n)
            }
            if let b = dict["status"] as? Bool {
                return b ? "true" : "false"
            }
            return nil
        }()

        let errorField = (dict["error"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        return try interpretDailyCheckInMessage(message, status: statusString, errorField: errorField)
    }

    private static func interpretDailyCheckInMessage(
        _ rawMessage: String,
        status: String?,
        errorField: String?
    ) throws -> JMDailyCheckInResult {
        let message = rawMessage.trimmingCharacters(in: .whitespacesAndNewlines)

        if errorField == "finished" || JMDailyCheckInResult.matchesAlreadyCheckedIn(message) {
            return JMDailyCheckInResult(
                outcome: .alreadyCheckedIn,
                message: message.isEmpty ? "今日已签到" : message,
                confirmedByServerMessage: true
            )
        }

        let isExplicitFailureStatus = status == "fail" || status == "error" || status == "0" || status == "false"
        if isExplicitFailureStatus || (errorField != nil && !errorField!.isEmpty) {
            let reason = !message.isEmpty ? message : (errorField ?? "签到失败")
            throw JMApiError.apiError(code: 400, message: reason)
        }

        let lower = message.lowercased()
        let hasPositiveSignal = lower.contains("jcoin")
            || lower.contains("exp")
            || message.contains("成功")
            || message.contains("獲得")
            || message.contains("获得")
            || message.contains("簽到")
            || message.contains("签到")
            || status == "ok"
            || status == "1"
            || status == "true"

        if hasPositiveSignal || !message.isEmpty {
            return JMDailyCheckInResult(
                outcome: .checkedIn,
                message: message.isEmpty ? "签到成功" : message,
                confirmedByServerMessage: true
            )
        }

        throw JMApiError.apiError(code: 400, message: "签到响应异常")
    }

    private static func decodeAlbumSummaryList(from data: Data, endpoint: String) throws -> [JMAlbumSummary] {
        struct AlbumListWrapper: Decodable {
            private enum CodingKeys: String, CodingKey {
                case list
                case content
                case items
            }

            let items: [JMAlbumSummary]?

            init(from decoder: any Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                self.items = JMJSONDecode.lossyArray(JMAlbumSummary.self, in: container, forKey: .list)
                    ?? JMJSONDecode.lossyArray(JMAlbumSummary.self, in: container, forKey: .content)
                    ?? JMJSONDecode.lossyArray(JMAlbumSummary.self, in: container, forKey: .items)
            }
        }

        let cleanData = stripUTF8BOM(data)
        let decoder = JSONDecoder()
        let leadingByte = cleanData.first(where: { !($0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09) })

        do {
            if leadingByte == UInt8(ascii: "[") {
                return try decoder.decode(JMLossyArray<JMAlbumSummary>.self, from: cleanData).elements
            }
            let wrapper = try decoder.decode(AlbumListWrapper.self, from: cleanData)
            if let items = wrapper.items {
                return items
            }
            throw JMApiError.decodingFailed("Missing list/content array in \(endpoint) response")
        } catch let error as JMApiError {
            throw error
        } catch {
            throw JMApiError.decodingFailed(describeError(error))
        }
    }

    private static func decodeCommentPage(from data: Data, requestedPage: Int) throws -> JMCommentPage {
        let cleanData = stripUTF8BOM(data)
        let decoded: JMCommentPage
        do {
            decoded = try JSONDecoder().decode(JMCommentPage.self, from: cleanData)
        } catch {
            throw JMApiError.decodingFailed(describeError(error))
        }

        var hasExplicitHasMore = false
        if let dict = try? JSONSerialization.jsonObject(with: cleanData) as? [String: Any] {
            hasExplicitHasMore = (dict["hasMore"] != nil && !(dict["hasMore"] is NSNull))
                || (dict["has_more"] != nil && !(dict["has_more"] is NSNull))
        }

        let resolvedHasMore = hasExplicitHasMore
            ? decoded.hasMore
            : JMCommentPage.computeHasMore(
                rawItemCount: decoded.totalLoadedCommentCount,
                total: decoded.total,
                page: requestedPage
            )

        if decoded.page != requestedPage || decoded.hasMore != resolvedHasMore {
            return JMCommentPage(
                total: decoded.total,
                page: requestedPage,
                items: decoded.items,
                hasMore: resolvedHasMore
            )
        }
        return decoded
    }

    private static func decodeCommentPostEnvelope(
        from data: Data,
        domain: String,
        timestamp: Int,
        fallbackFailureMessage: String,
        emptySuccessMessage: String,
        fallbackCommentId: String?
    ) throws -> JMCommentPostResult {
        let envelope = try decodeEnvelope(from: data, domain: domain)
        let envelopeMsg = envelope.errorMsg?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if envelope.code == 401 {
            throw JMApiError.apiError(
                code: 401,
                message: envelopeMsg.isEmpty ? "請先登入會員" : envelopeMsg
            )
        }

        if envelope.code != 200 {
            let failureMessage = !envelopeMsg.isEmpty
                ? envelopeMsg
                : "\(fallbackFailureMessage)（错误码 \(envelope.code)）"
            return JMCommentPostResult(
                status: "fail",
                message: failureMessage,
                commentId: nil,
                isSuccess: false
            )
        }

        if let encryptedBase64 = envelope.data?.trimmingCharacters(in: .whitespacesAndNewlines),
           !encryptedBase64.isEmpty {
            let decryptedData = try JMCrypto.decryptAPIResponseData(encryptedBase64, timestamp: timestamp)
            return decodeCommentPostPayload(
                from: decryptedData,
                envelopeErrorMsg: envelopeMsg,
                fallbackFailureMessage: fallbackFailureMessage,
                emptySuccessMessage: emptySuccessMessage,
                fallbackCommentId: fallbackCommentId
            )
        }

        let cleanRaw = stripUTF8BOM(data)
        if let root = try? JSONSerialization.jsonObject(with: cleanRaw) as? [String: Any],
           let rawField = root["data"] {
            if let dict = rawField as? [String: Any],
               !dict.isEmpty,
               let encoded = try? JSONSerialization.data(withJSONObject: dict) {
                return decodeCommentPostPayload(
                    from: encoded,
                    envelopeErrorMsg: envelopeMsg,
                    fallbackFailureMessage: fallbackFailureMessage,
                    emptySuccessMessage: emptySuccessMessage,
                    fallbackCommentId: fallbackCommentId
                )
            }
            if let str = rawField as? String {
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    let looksSuccess = JMCommentPostResult.looksLikeSuccessMessage(trimmed)
                    return JMCommentPostResult(
                        status: looksSuccess ? "ok" : "fail",
                        message: trimmed,
                        commentId: looksSuccess ? fallbackCommentId : nil,
                        isSuccess: looksSuccess
                    )
                }
            }
        }

        if !envelopeMsg.isEmpty {
            let looksSuccess = JMCommentPostResult.looksLikeSuccessMessage(envelopeMsg)
            return JMCommentPostResult(
                status: looksSuccess ? "ok" : "fail",
                message: envelopeMsg,
                commentId: looksSuccess ? fallbackCommentId : nil,
                isSuccess: looksSuccess
            )
        }

        return JMCommentPostResult(
            status: "ok",
            message: emptySuccessMessage,
            commentId: fallbackCommentId,
            isSuccess: true
        )
    }

    private static func decodeCommentPostPayload(
        from data: Data,
        envelopeErrorMsg: String,
        fallbackFailureMessage: String,
        emptySuccessMessage: String,
        fallbackCommentId: String?
    ) -> JMCommentPostResult {
        let cleanData = stripUTF8BOM(data)
        if let decoded = try? JSONDecoder().decode(JMCommentPostResult.self, from: cleanData) {
            var effectiveSuccess = decoded.isSuccess
            if !effectiveSuccess && decoded.status.isEmpty && decoded.message.isEmpty && decoded.commentId == nil && !envelopeErrorMsg.isEmpty {
                effectiveSuccess = JMCommentPostResult.looksLikeSuccessMessage(envelopeErrorMsg)
            }
            let resolvedMessage: String
            if !decoded.message.isEmpty {
                resolvedMessage = decoded.message
            } else if !envelopeErrorMsg.isEmpty {
                resolvedMessage = envelopeErrorMsg
            } else {
                resolvedMessage = effectiveSuccess ? emptySuccessMessage : fallbackFailureMessage
            }
            return JMCommentPostResult(
                status: decoded.status.isEmpty ? (effectiveSuccess ? "ok" : "fail") : decoded.status,
                message: resolvedMessage,
                commentId: decoded.commentId ?? (effectiveSuccess ? fallbackCommentId : nil),
                isSuccess: effectiveSuccess
            )
        }

        if let jsonObject = try? JSONSerialization.jsonObject(with: cleanData, options: [.fragmentsAllowed]) {
            if let str = jsonObject as? String {
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                let looksSuccess = trimmed.isEmpty || JMCommentPostResult.looksLikeSuccessMessage(trimmed)
                return JMCommentPostResult(
                    status: looksSuccess ? "ok" : "fail",
                    message: trimmed.isEmpty ? emptySuccessMessage : trimmed,
                    commentId: looksSuccess ? fallbackCommentId : nil,
                    isSuccess: looksSuccess
                )
            }
            if jsonObject is [Any] {
                let isSuccess = envelopeErrorMsg.isEmpty || JMCommentPostResult.looksLikeSuccessMessage(envelopeErrorMsg)
                return JMCommentPostResult(
                    status: isSuccess ? "ok" : "fail",
                    message: envelopeErrorMsg.isEmpty ? emptySuccessMessage : envelopeErrorMsg,
                    commentId: isSuccess ? fallbackCommentId : nil,
                    isSuccess: isSuccess
                )
            }
        }

        let rawText = String(data: cleanData, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedMsg = !rawText.isEmpty ? rawText : (!envelopeErrorMsg.isEmpty ? envelopeErrorMsg : fallbackFailureMessage)
        return JMCommentPostResult(status: "fail", message: resolvedMsg, commentId: nil, isSuccess: false)
    }

    private static func decodeLikeEnvelope(
        from data: Data,
        domain: String,
        timestamp: Int
    ) throws -> JMLikeResult {
        let envelope = try decodeEnvelope(from: data, domain: domain)
        let envelopeMsg = envelope.errorMsg?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if envelope.code == 401 {
            throw JMApiError.apiError(
                code: 401,
                message: envelopeMsg.isEmpty ? "請先登入會員" : envelopeMsg
            )
        }

        if envelope.code != 200 {
            let failureMessage = !envelopeMsg.isEmpty
                ? envelopeMsg
                : "点赞操作失败（错误码 \(envelope.code)）"
            return JMLikeResult(
                status: "fail",
                message: failureMessage,
                isLiked: JMLikeResult.inferLiked(from: failureMessage, isSuccess: false),
                isSuccess: false
            )
        }

        if let encryptedBase64 = envelope.data?.trimmingCharacters(in: .whitespacesAndNewlines),
           !encryptedBase64.isEmpty {
            let decryptedData = try JMCrypto.decryptAPIResponseData(encryptedBase64, timestamp: timestamp)
            return decodeLikePayload(from: decryptedData, envelopeErrorMsg: envelopeMsg)
        }

        let cleanRaw = stripUTF8BOM(data)
        if let root = try? JSONSerialization.jsonObject(with: cleanRaw) as? [String: Any],
           let rawField = root["data"] {
            if let dict = rawField as? [String: Any],
               !dict.isEmpty,
               let encoded = try? JSONSerialization.data(withJSONObject: dict) {
                return decodeLikePayload(from: encoded, envelopeErrorMsg: envelopeMsg)
            }
            if let str = rawField as? String {
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    let isSuccess = JMLikeResult.looksLikeSuccessMessage(trimmed)
                    let inferredLiked = JMLikeResult.inferLiked(from: trimmed, isSuccess: isSuccess)
                        ?? (isSuccess ? true : nil)
                    return JMLikeResult(
                        status: isSuccess ? "ok" : "fail",
                        message: trimmed,
                        isLiked: inferredLiked,
                        isSuccess: isSuccess
                    )
                }
            }
        }

        if !envelopeMsg.isEmpty {
            let isSuccess = JMLikeResult.looksLikeSuccessMessage(envelopeMsg)
            let inferredLiked = JMLikeResult.inferLiked(from: envelopeMsg, isSuccess: isSuccess)
                ?? (isSuccess ? true : nil)
            return JMLikeResult(
                status: isSuccess ? "ok" : "fail",
                message: envelopeMsg,
                isLiked: inferredLiked,
                isSuccess: isSuccess
            )
        }

        return JMLikeResult(status: "ok", message: "点赞成功", isLiked: true, isSuccess: true)
    }

    private static func decodeLikePayload(from data: Data, envelopeErrorMsg: String) -> JMLikeResult {
        let cleanData = stripUTF8BOM(data)
        if let decoded = try? JSONDecoder().decode(JMLikeResult.self, from: cleanData) {
            var effectiveSuccess = decoded.isSuccess
            if !effectiveSuccess && decoded.status.isEmpty && decoded.message.isEmpty && !envelopeErrorMsg.isEmpty {
                effectiveSuccess = JMLikeResult.looksLikeSuccessMessage(envelopeErrorMsg)
            }
            let resolvedMessage = !decoded.message.isEmpty
                ? decoded.message
                : (!envelopeErrorMsg.isEmpty ? envelopeErrorMsg : (effectiveSuccess ? "操作成功" : "点赞操作失败"))
            let resolvedLiked = decoded.isLiked
                ?? JMLikeResult.inferLiked(from: resolvedMessage, isSuccess: effectiveSuccess)
            return JMLikeResult(
                status: decoded.status.isEmpty ? (effectiveSuccess ? "ok" : "fail") : decoded.status,
                message: resolvedMessage,
                isLiked: resolvedLiked,
                isSuccess: effectiveSuccess
            )
        }

        if let jsonObject = try? JSONSerialization.jsonObject(with: cleanData, options: [.fragmentsAllowed]) {
            if let str = jsonObject as? String {
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                let looksSuccess = trimmed.isEmpty || JMLikeResult.looksLikeSuccessMessage(trimmed)
                let inferredLiked = JMLikeResult.inferLiked(from: trimmed, isSuccess: looksSuccess)
                    ?? (looksSuccess ? true : nil)
                return JMLikeResult(
                    status: looksSuccess ? "ok" : "fail",
                    message: trimmed.isEmpty ? "操作成功" : trimmed,
                    isLiked: inferredLiked,
                    isSuccess: looksSuccess
                )
            }
            if jsonObject is [Any] {
                let isSuccess = envelopeErrorMsg.isEmpty || JMLikeResult.looksLikeSuccessMessage(envelopeErrorMsg)
                let resolvedMessage = envelopeErrorMsg.isEmpty ? "点赞成功" : envelopeErrorMsg
                let inferredLiked = JMLikeResult.inferLiked(from: resolvedMessage, isSuccess: isSuccess)
                    ?? (isSuccess ? true : nil)
                return JMLikeResult(
                    status: isSuccess ? "ok" : "fail",
                    message: resolvedMessage,
                    isLiked: inferredLiked,
                    isSuccess: isSuccess
                )
            }
        }

        let rawText = String(data: cleanData, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedMsg = !rawText.isEmpty ? rawText : (!envelopeErrorMsg.isEmpty ? envelopeErrorMsg : "点赞操作失败")
        return JMLikeResult(
            status: "fail",
            message: resolvedMsg,
            isLiked: JMLikeResult.inferLiked(from: resolvedMsg, isSuccess: false),
            isSuccess: false
        )
    }

    private static func extractScrambleId(from html: String) -> Int? {
        guard let regex = try? NSRegularExpression(pattern: #"var\s+scramble_id\s*=\s*(\d+);"#) else {
            return nil
        }
        let range = NSRange(html.startIndex..<html.endIndex, in: html)
        guard let match = regex.firstMatch(in: html, range: range),
              match.numberOfRanges >= 2,
              let captureRange = Range(match.range(at: 1), in: html) else {
            return nil
        }
        return Int(html[captureRange])
    }

    private static func stripUTF8BOM(_ data: Data) -> Data {
        if data.starts(with: [0xEF, 0xBB, 0xBF]) {
            return Data(data.dropFirst(3))
        }
        return data
    }

    private static func previewText(from data: Data) -> String {
        guard let text = String(data: data, encoding: .utf8) else {
            return data.isEmpty ? "" : "<non-utf8 \(data.count) bytes>"
        }
        return String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
    }

    private static func describeError(_ error: Error) -> String {
        if let decodingError = error as? DecodingError {
            return String(describing: decodingError)
        }
        return error.localizedDescription
    }
}
