import Foundation

public struct JMDomainLatency: Sendable, Equatable, Identifiable {
    public var id: String { domain }
    public let domain: String
    public let latencyMs: Double?
    public let isReachable: Bool
    public let statusCode: Int?

    public init(domain: String, latencyMs: Double?, isReachable: Bool, statusCode: Int?) {
        self.domain = domain
        self.latencyMs = latencyMs
        self.isReachable = isReachable
        self.statusCode = statusCode
    }
}

public actor JMDomainManager {
    public static let shared = JMDomainManager()

    private enum CacheKey {
        static let apiDomains = "jmreader.domain_manager.api_domains"
        static let apiDomainsUpdatedAt = "jmreader.domain_manager.api_domains_updated_at"
        static let apiDomainsSchemaVersion = "jmreader.domain_manager.api_domains_schema_version"
        static let activeApiDomain = "jmreader.domain_manager.active_api_domain"
        static let imageDomains = "jmreader.domain_manager.image_domains"
        static let activeImageDomain = "jmreader.domain_manager.active_image_domain"
        static let hasExplicitImageSelection = "jmreader.domain_manager.has_explicit_image_selection"
        static let explicitImageSelectionEpoch = "jmreader.domain_manager.explicit_image_selection_epoch"
    }

    private static let currentApiDomainsSchemaVersion = 2
    private static let recoveryRefreshCooldown: TimeInterval = 60.0
    private static let latencyProbeAlbumId = "1203553"
    internal static let latencyProbeChapterId = "422866"
    private static let domainServerTimeout: TimeInterval = 10.0

    private let transport: any JMHTTPTransport
    private let userDefaultsSuiteName: String?
    private let domainServerURLs: [String]
    private let now: @Sendable () -> Date

    private var apiPool: [String]
    private var activeApiDomain: String
    private var explicitApiSelectionEpoch: UInt64 = 0
    private var lastRecoveryRefreshAt: Date? = nil
    private var inFlightRecoveryRefreshTask: Task<[String], Never>? = nil
    private var inFlightRecoveryRefreshTaskId: UUID? = nil

    private var imagePool: [String]
    private var activeImageDomain: String
    private var hasExplicitImageSelection: Bool
    private var explicitImageSelectionEpoch: UInt64

    public init(
        transport: any JMHTTPTransport = URLSessionHTTPTransport(),
        userDefaultsSuiteName: String? = nil,
        domainServerURLs: [String] = JMConstants.domainServerURLs,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.transport = transport
        self.userDefaultsSuiteName = userDefaultsSuiteName
        self.domainServerURLs = domainServerURLs
        self.now = now

        Self.migrateLegacyApiDomainCacheIfNeeded(suiteName: userDefaultsSuiteName)

        let cachedApi = Self.loadCachedApiDomains(suiteName: userDefaultsSuiteName)
        let mergedApi = Self.mergeDomains(primary: cachedApi, fallbacks: JMConstants.builtinApiDomains)
        self.apiPool = mergedApi
        if let cachedActive = Self.loadCachedActiveApiDomain(suiteName: userDefaultsSuiteName),
           mergedApi.contains(cachedActive) {
            self.activeApiDomain = cachedActive
        } else {
            self.activeApiDomain = mergedApi.first ?? JMConstants.builtinApiDomains[0]
        }

        let cachedImages = Self.loadCachedImageDomains(suiteName: userDefaultsSuiteName)
        let mergedImages = Self.mergeDomains(primary: cachedImages, fallbacks: JMConstants.builtinImageDomains)
        self.imagePool = mergedImages
        self.explicitImageSelectionEpoch = Self.loadExplicitImageSelectionEpoch(suiteName: userDefaultsSuiteName)
        if let cachedActiveImage = Self.loadCachedActiveImageDomain(suiteName: userDefaultsSuiteName),
           mergedImages.contains(cachedActiveImage) {
            self.activeImageDomain = cachedActiveImage
            self.hasExplicitImageSelection = Self.loadHasExplicitImageSelection(suiteName: userDefaultsSuiteName)
        } else {
            self.activeImageDomain = mergedImages.first ?? JMConstants.builtinImageDomains[0]
            self.hasExplicitImageSelection = false
        }
    }

    public func apiDomains() -> [String] {
        apiPool
    }

    public func imageDomains() -> [String] {
        imagePool
    }

    public func currentApiDomain() -> String {
        activeApiDomain
    }

    public func currentImageDomain() -> String {
        activeImageDomain
    }

    public func candidateApiDomains() -> [String] {
        orderedCandidates(active: activeApiDomain, pool: apiPool)
    }

    public func candidateApiDomainsWithEpoch() -> (domains: [String], epoch: UInt64) {
        (orderedCandidates(active: activeApiDomain, pool: apiPool), explicitApiSelectionEpoch)
    }

    public func candidateImageDomains() -> [String] {
        orderedCandidates(active: activeImageDomain, pool: imagePool)
    }

    public func candidateImageDomainsWithEpoch() -> (domains: [String], epoch: UInt64) {
        (orderedCandidates(active: activeImageDomain, pool: imagePool), explicitImageSelectionEpoch)
    }

    public func isImageDomainExplicitlySelected() -> Bool {
        hasExplicitImageSelection
    }

    public func selectApiDomain(_ domain: String) {
        let normalized = JMIdentifier.normalizeDomain(domain)
        guard !normalized.isEmpty else { return }
        activeApiDomain = normalized
        let insertedIntoPool: Bool
        if !apiPool.contains(normalized) {
            apiPool.insert(normalized, at: 0)
            insertedIntoPool = true
        } else {
            insertedIntoPool = false
        }
        explicitApiSelectionEpoch &+= 1
        if insertedIntoPool {
            persistApiPoolOrderAndActive()
        } else {
            persistActiveApiDomainPreference()
        }
    }

    public func promoteApiDomainAfterFailover(_ domain: String, expectedEpoch: UInt64) {
        guard explicitApiSelectionEpoch == expectedEpoch else { return }
        let normalized = JMIdentifier.normalizeDomain(domain)
        guard !normalized.isEmpty else { return }
        activeApiDomain = normalized
        apiPool = [normalized] + apiPool.filter { $0 != normalized }
        persistApiPoolOrderAndActive()
    }

    public func selectImageDomain(_ domain: String) {
        let normalized = JMIdentifier.normalizeDomain(domain)
        guard !normalized.isEmpty else { return }
        activeImageDomain = normalized
        if !imagePool.contains(normalized) {
            imagePool.insert(normalized, at: 0)
        }
        hasExplicitImageSelection = true
        explicitImageSelectionEpoch &+= 1
        persistImagePoolAndActive()
    }

    public func promoteImageDomainAfterFailover(_ domain: String, expectedEpoch: UInt64) {
        guard explicitImageSelectionEpoch == expectedEpoch else { return }
        let normalized = JMIdentifier.normalizeDomain(domain)
        guard !normalized.isEmpty else { return }
        activeImageDomain = normalized
        imagePool = Self.deduplicatedDomains([normalized] + imagePool)
        persistImagePoolAndActive()
    }

    @discardableResult
    public func registerImageHost(_ rawHost: String?) -> String? {
        guard let rawHost else { return nil }
        let normalized = JMIdentifier.normalizeDomain(rawHost)
        guard !normalized.isEmpty else { return nil }

        let shouldPreserveActive = hasExplicitImageSelection
            && !activeImageDomain.isEmpty
            && imagePool.contains(activeImageDomain)

        if shouldPreserveActive {
            if !imagePool.contains(normalized) {
                if let activeIndex = imagePool.firstIndex(of: activeImageDomain) {
                    imagePool.insert(normalized, at: activeIndex + 1)
                } else {
                    imagePool.append(normalized)
                }
                imagePool = Self.deduplicatedDomains(imagePool)
                persistImagePoolAndActive()
            }
            return normalized
        }

        imagePool = Self.deduplicatedDomains([normalized] + imagePool)
        activeImageDomain = normalized
        persistImagePoolAndActive()
        return normalized
    }

    public nonisolated static func shouldFailover(statusCode: Int) -> Bool {
        JMConstants.failoverStatusCodes.contains(statusCode) || (500...599).contains(statusCode)
    }

    /// Healthy JMComic API endpoints return HTTP 200 JSON even for missing IDs or unknown routes.
    /// An HTTP 404 or HTML error response on an API host indicates a retired, misrouted, or blocked node.
    public nonisolated static func shouldFailoverApi(statusCode: Int, data: Data = Data()) -> Bool {
        if shouldFailover(statusCode: statusCode) || statusCode == 404 {
            return true
        }
        if statusCode != 200, isLikelyHTMLPayload(data) {
            return true
        }
        return false
    }

    public nonisolated static func isLikelyHTMLPayload(_ data: Data) -> Bool {
        guard !data.isEmpty else { return false }
        var slice = data.prefix(512)
        if slice.starts(with: [0xEF, 0xBB, 0xBF]) {
            slice = slice.dropFirst(3)
        }
        guard let text = String(data: slice, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
            !text.isEmpty else {
            return false
        }
        guard !text.hasPrefix("{"), !text.hasPrefix("[") else {
            return false
        }
        return text.hasPrefix("<!doctype html")
            || text.hasPrefix("<html")
            || text.hasPrefix("<head")
            || text.hasPrefix("<body")
            || text.hasPrefix("<center>")
            || text.contains("<html")
            || text.contains("<title>")
    }

    @discardableResult
    public func reportApiFailure(
        failedDomain: String,
        statusCode: Int?,
        persist: Bool = false,
        expectedEpoch: UInt64? = nil
    ) -> String {
        if let expectedEpoch, explicitApiSelectionEpoch != expectedEpoch {
            return activeApiDomain
        }
        let previousActive = activeApiDomain
        let previousPool = apiPool
        let next = rotatePool(
            pool: &apiPool,
            active: &activeApiDomain,
            failedDomain: failedDomain,
            statusCode: statusCode,
            shouldRotateForCode: { Self.shouldFailoverApi(statusCode: $0) }
        )
        if persist && (activeApiDomain != previousActive || apiPool != previousPool) {
            persistApiPoolOrderAndActive()
        }
        return next
    }

    @discardableResult
    public func reportImageFailure(
        failedDomain: String,
        statusCode: Int?,
        persist: Bool = false,
        expectedEpoch: UInt64? = nil
    ) -> String {
        if let expectedEpoch, explicitImageSelectionEpoch != expectedEpoch {
            return activeImageDomain
        }
        let previousActive = activeImageDomain
        let previousPool = imagePool
        let next = rotatePool(
            pool: &imagePool,
            active: &activeImageDomain,
            failedDomain: failedDomain,
            statusCode: statusCode,
            shouldRotateForCode: { Self.shouldFailover(statusCode: $0) }
        )
        if persist && (activeImageDomain != previousActive || imagePool != previousPool) {
            persistImagePoolAndActive()
        }
        return next
    }

    public func refreshApiDomainsForRecovery() async -> (domains: [String], epoch: UInt64) {
        if let activeTask = inFlightRecoveryRefreshTask {
            _ = await activeTask.value
            return candidateApiDomainsWithEpoch()
        }

        let currentTime = now()
        if let last = lastRecoveryRefreshAt,
           currentTime.timeIntervalSince(last) < Self.recoveryRefreshCooldown {
            return candidateApiDomainsWithEpoch()
        }

        lastRecoveryRefreshAt = currentTime
        let taskId = UUID()
        let task = Task<[String], Never> {
            let refreshed = await self.refreshApiDomains(force: true)
            self.clearRecoveryRefreshTaskIfMatching(taskId)
            return refreshed
        }
        inFlightRecoveryRefreshTask = task
        inFlightRecoveryRefreshTaskId = taskId
        _ = await task.value
        return candidateApiDomainsWithEpoch()
    }

    private func clearRecoveryRefreshTaskIfMatching(_ taskId: UUID) {
        if inFlightRecoveryRefreshTaskId == taskId {
            inFlightRecoveryRefreshTask = nil
            inFlightRecoveryRefreshTaskId = nil
        }
    }

    @discardableResult
    public func refreshApiDomains(force: Bool = false) async -> [String] {
        if !force, let cachedHit = cachedApiDomainsIfValid() {
            return cachedHit
        }

        let startEpoch = explicitApiSelectionEpoch

        for serverURLString in domainServerURLs {
            guard let url = URL(string: serverURLString) else { continue }

            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.timeoutInterval = Self.domainServerTimeout
            request.setValue(JMConstants.userAgent, forHTTPHeaderField: "User-Agent")

            do {
                let (data, response) = try await transport.data(for: request)
                guard response.statusCode == 200, !data.isEmpty else {
                    continue
                }
                let rawText = String(decoding: data, as: UTF8.self)

                let parsed = try JMCrypto.parseDomainServerPayload(rawText)
                let remoteDomains = Self.deduplicatedDomains(parsed)
                guard !remoteDomains.isEmpty else { continue }

                if explicitApiSelectionEpoch == startEpoch {
                    let merged = Self.mergeDomains(primary: remoteDomains, fallbacks: JMConstants.builtinApiDomains)
                    apiPool = merged
                    if !remoteDomains.contains(activeApiDomain), let first = merged.first {
                        activeApiDomain = first
                        explicitApiSelectionEpoch &+= 1
                    }
                } else {
                    apiPool = Self.mergeDomains(
                        primary: [activeApiDomain] + remoteDomains,
                        fallbacks: JMConstants.builtinApiDomains
                    )
                }

                persistApiDomains(apiPool, updatedAt: now())
                return apiPool
            } catch {
                continue
            }
        }

        let restored = Self.mergeDomains(primary: apiPool, fallbacks: JMConstants.builtinApiDomains)
        apiPool = restored.isEmpty ? JMConstants.builtinApiDomains : restored
        if !apiPool.contains(activeApiDomain), let first = apiPool.first {
            activeApiDomain = first
        }
        return apiPool
    }

    private enum ApiProbeHealth: Sendable {
        case healthy
        case degradedEmptyChapter
        case unreachable
    }

    private struct RawApiProbeMeasurement: Sendable {
        let index: Int
        let domain: String
        let latencyMs: Double?
        let statusCode: Int?
        let health: ApiProbeHealth
    }

    public func measureApiDomains(timeout: TimeInterval = 8.0) async -> [JMDomainLatency] {
        let domains = apiPool
        guard !domains.isEmpty else { return [] }
        let startEpoch = explicitApiSelectionEpoch

        let ts = Int(now().timeIntervalSince1970)
        let token = JMCrypto.token(timestamp: ts)
        let tokenParam = JMCrypto.tokenParam(timestamp: ts)
        let transport = self.transport
        let probeQuery = [URLQueryItem(name: "id", value: Self.latencyProbeChapterId)]

        let probes: [(index: Int, domain: String, url: URL?)] = domains.enumerated().map { idx, domain in
            (idx, domain, try? apiURL(path: "/chapter", queryItems: probeQuery, domain: domain))
        }

        let rawMeasured: [RawApiProbeMeasurement] = await withTaskGroup(of: RawApiProbeMeasurement.self) { group in
            for probe in probes {
                group.addTask {
                    guard let url = probe.url else {
                        return RawApiProbeMeasurement(
                            index: probe.index,
                            domain: probe.domain,
                            latencyMs: nil,
                            statusCode: nil,
                            health: .unreachable
                        )
                    }

                    var request = URLRequest(url: url)
                    request.httpMethod = "GET"
                    request.timeoutInterval = timeout
                    request.httpShouldHandleCookies = false
                    request.setValue(token, forHTTPHeaderField: "token")
                    request.setValue(tokenParam, forHTTPHeaderField: "tokenparam")
                    request.setValue(JMConstants.userAgent, forHTTPHeaderField: "User-Agent")
                    request.setValue("*/*", forHTTPHeaderField: "Accept")
                    request.setValue("gzip, deflate", forHTTPHeaderField: "Accept-Encoding")

                    let clock = ContinuousClock()
                    let start = clock.now
                    do {
                        let (data, response) = try await transport.data(for: request)
                        let latencyMs = Self.milliseconds(from: start.duration(to: clock.now))
                        let code = response.statusCode
                        let health = Self.classifyApiChapterProbeResponse(
                            data: data,
                            statusCode: code,
                            timestamp: ts
                        )
                        return RawApiProbeMeasurement(
                            index: probe.index,
                            domain: probe.domain,
                            latencyMs: latencyMs,
                            statusCode: code,
                            health: health
                        )
                    } catch {
                        return RawApiProbeMeasurement(
                            index: probe.index,
                            domain: probe.domain,
                            latencyMs: nil,
                            statusCode: nil,
                            health: .unreachable
                        )
                    }
                }
            }

            var collected: [RawApiProbeMeasurement] = []
            collected.reserveCapacity(probes.count)
            for await result in group {
                collected.append(result)
            }
            return collected
        }

        // Prefer nodes that actually serve non-empty chapter image lists.
        // Only fall back to empty-chapter nodes if zero healthy nodes exist (e.g. probe ID retired globally).
        let anyHealthy = rawMeasured.contains { $0.health == .healthy }
        let measured: [(Int, JMDomainLatency)] = rawMeasured.map { item in
            let reachable: Bool
            switch item.health {
            case .healthy:
                reachable = true
            case .degradedEmptyChapter:
                reachable = !anyHealthy
            case .unreachable:
                reachable = false
            }
            return (
                item.index,
                JMDomainLatency(
                    domain: item.domain,
                    latencyMs: reachable ? item.latencyMs : nil,
                    isReachable: reachable,
                    statusCode: item.statusCode
                )
            )
        }

        let sorted = Self.sortLatencyResults(measured)
        if explicitApiSelectionEpoch == startEpoch,
           let fastest = sorted.first(where: { $0.isReachable })?.domain {
            apiPool = Self.reorderedPool(currentPool: apiPool, sortedResults: sorted, ensuringActive: fastest)
            activeApiDomain = fastest
            explicitApiSelectionEpoch &+= 1
            persistApiPoolOrderAndActive()
        }
        return sorted
    }

    public func measureImageDomains(timeout: TimeInterval = 8.0) async -> [JMDomainLatency] {
        let domains = imagePool
        guard !domains.isEmpty else { return [] }
        let startEpoch = explicitImageSelectionEpoch

        let headers = imageHeaders()
        let transport = self.transport

        let probes: [(index: Int, domain: String, url: URL?)] = domains.enumerated().map { idx, domain in
            (idx, domain, coverURL(albumId: Self.latencyProbeAlbumId, domain: domain))
        }

        let measured: [(Int, JMDomainLatency)] = await withTaskGroup(of: (Int, JMDomainLatency).self) { group in
            for probe in probes {
                group.addTask {
                    guard let url = probe.url else {
                        return (
                            probe.index,
                            JMDomainLatency(domain: probe.domain, latencyMs: nil, isReachable: false, statusCode: nil)
                        )
                    }

                    var request = URLRequest(url: url)
                    request.httpMethod = "GET"
                    request.timeoutInterval = timeout
                    for (header, value) in headers {
                        request.setValue(value, forHTTPHeaderField: header)
                    }

                    let clock = ContinuousClock()
                    let start = clock.now
                    do {
                        let (data, response) = try await transport.data(for: request)
                        let latencyMs = Self.milliseconds(from: start.duration(to: clock.now))
                        let code = response.statusCode
                        let reachable = (code == 200) && Self.isValidImageMagic(data)
                        let entry = JMDomainLatency(
                            domain: probe.domain,
                            latencyMs: reachable ? latencyMs : nil,
                            isReachable: reachable,
                            statusCode: code
                        )
                        return (probe.index, entry)
                    } catch {
                        let entry = JMDomainLatency(
                            domain: probe.domain,
                            latencyMs: nil,
                            isReachable: false,
                            statusCode: nil
                        )
                        return (probe.index, entry)
                    }
                }
            }

            var collected: [(Int, JMDomainLatency)] = []
            collected.reserveCapacity(probes.count)
            for await result in group {
                collected.append(result)
            }
            return collected
        }

        let sorted = Self.sortLatencyResults(measured)
        if explicitImageSelectionEpoch == startEpoch,
           let fastest = sorted.first(where: { $0.isReachable })?.domain {
            imagePool = Self.reorderedPool(currentPool: imagePool, sortedResults: sorted, ensuringActive: fastest)
            activeImageDomain = fastest
            hasExplicitImageSelection = true
            explicitImageSelectionEpoch &+= 1
            persistImagePoolAndActive()
        }
        return sorted
    }

    public func apiURL(path: String, queryItems: [URLQueryItem] = [], domain: String? = nil) throws -> URL {
        let targetHost: String
        if let domain {
            let normalized = JMIdentifier.normalizeDomain(domain)
            guard !normalized.isEmpty else {
                throw JMApiError.invalidURL(domain)
            }
            targetHost = normalized
        } else {
            targetHost = activeApiDomain
        }

        let trimmedPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedPath: String
        if trimmedPath.isEmpty {
            normalizedPath = "/"
        } else if trimmedPath.hasPrefix("/") {
            normalizedPath = trimmedPath
        } else {
            normalizedPath = "/\(trimmedPath)"
        }

        guard let url = Self.buildHTTPSURL(host: targetHost, path: normalizedPath, queryItems: queryItems) else {
            throw JMApiError.invalidURL("https://\(targetHost)\(normalizedPath)")
        }
        return url
    }

    public func imageURL(photoId: String, pageIndex: Int, suffix: String = ".webp", domain: String? = nil) -> URL? {
        guard pageIndex >= 1 else { return nil }
        let trimmedSuffix = suffix.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedSuffix: String
        if trimmedSuffix.isEmpty {
            normalizedSuffix = ".webp"
        } else if trimmedSuffix.hasPrefix(".") {
            normalizedSuffix = trimmedSuffix
        } else {
            normalizedSuffix = ".\(trimmedSuffix)"
        }

        let fileName = String(format: "%05d%@", pageIndex, normalizedSuffix)
        return imageURL(photoId: photoId, fileName: fileName, domain: domain)
    }

    public func imageURL(photoId: String, fileName: String, domain: String? = nil) -> URL? {
        guard let cleanId = Self.normalizedResourceID(photoId) else { return nil }
        let cleanFile = fileName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !cleanFile.isEmpty else { return nil }
        guard let targetHost = resolvedImageHost(domain) else { return nil }

        return Self.buildHTTPSURL(
            host: targetHost,
            path: "/media/photos/\(cleanId)/\(cleanFile)",
            queryItems: []
        )
    }

    public func coverURL(albumId: String, domain: String? = nil) -> URL? {
        guard let cleanId = Self.normalizedResourceID(albumId) else { return nil }
        guard let targetHost = resolvedImageHost(domain) else { return nil }

        return Self.buildHTTPSURL(
            host: targetHost,
            path: "/media/albums/\(cleanId)_3x4.jpg",
            queryItems: []
        )
    }

    public func imageHeaders(refererDomain: String? = nil) -> [String: String] {
        let normalizedReferer: String
        if let refererDomain {
            let candidate = JMIdentifier.normalizeDomain(refererDomain)
            normalizedReferer = candidate.isEmpty ? activeApiDomain : candidate
        } else {
            normalizedReferer = activeApiDomain
        }

        return [
            "X-Requested-With": JMConstants.imageRequestedWith,
            "Referer": "https://\(normalizedReferer)",
            "Accept": JMConstants.imageAccept,
            "User-Agent": JMConstants.userAgent
        ]
    }

    // MARK: - Helpers

    private func resolvedImageHost(_ domain: String?) -> String? {
        if let domain {
            let normalized = JMIdentifier.normalizeDomain(domain)
            return normalized.isEmpty ? nil : normalized
        }
        return activeImageDomain.isEmpty ? nil : activeImageDomain
    }

    private func orderedCandidates(active: String, pool: [String]) -> [String] {
        var result: [String] = []
        if !active.isEmpty {
            result.append(active)
        }
        for domain in pool where domain != active {
            result.append(domain)
        }
        return result
    }

    private func rotatePool(
        pool: inout [String],
        active: inout String,
        failedDomain: String,
        statusCode: Int?,
        shouldRotateForCode: (Int) -> Bool
    ) -> String {
        if let code = statusCode, !shouldRotateForCode(code) {
            return active
        }
        guard pool.count > 1 else {
            return active
        }

        let normalizedFailed = JMIdentifier.normalizeDomain(failedDomain)
        guard !normalizedFailed.isEmpty else {
            return active
        }

        if let failedIndex = pool.firstIndex(of: normalizedFailed) {
            let demoted = pool.remove(at: failedIndex)
            pool.append(demoted)
        }

        if active == normalizedFailed || !pool.contains(active) {
            active = pool[0]
        }
        return active
    }

    private func userDefaults() -> UserDefaults {
        Self.makeUserDefaults(suiteName: userDefaultsSuiteName)
    }

    private func cachedApiDomainsIfValid() -> [String]? {
        let defaults = userDefaults()
        guard defaults.integer(forKey: CacheKey.apiDomainsSchemaVersion) >= Self.currentApiDomainsSchemaVersion else {
            return nil
        }
        let cachedList = Self.deduplicatedDomains(defaults.stringArray(forKey: CacheKey.apiDomains) ?? [])
        guard !cachedList.isEmpty,
              let updatedAt = defaults.object(forKey: CacheKey.apiDomainsUpdatedAt) as? Double else {
            return nil
        }

        let age = now().timeIntervalSince1970 - updatedAt
        guard age >= 0 && age < JMConstants.domainCacheTTL else {
            return nil
        }

        let currentSet = Set(apiPool)
        if !Set(cachedList).isSubset(of: currentSet) {
            if explicitApiSelectionEpoch > 0, !activeApiDomain.isEmpty {
                apiPool = Self.mergeDomains(
                    primary: [activeApiDomain] + cachedList,
                    fallbacks: JMConstants.builtinApiDomains
                )
            } else {
                let merged = Self.mergeDomains(primary: cachedList, fallbacks: JMConstants.builtinApiDomains)
                apiPool = merged
                if !cachedList.contains(activeApiDomain), let first = merged.first {
                    activeApiDomain = first
                }
            }
        }
        return apiPool
    }

    private func persistApiDomains(_ domains: [String], updatedAt: Date) {
        let defaults = userDefaults()
        defaults.set(domains, forKey: CacheKey.apiDomains)
        defaults.set(updatedAt.timeIntervalSince1970, forKey: CacheKey.apiDomainsUpdatedAt)
        defaults.set(activeApiDomain, forKey: CacheKey.activeApiDomain)
        defaults.set(Self.currentApiDomainsSchemaVersion, forKey: CacheKey.apiDomainsSchemaVersion)
    }

    private func persistApiPoolOrderAndActive() {
        let defaults = userDefaults()
        if defaults.integer(forKey: CacheKey.apiDomainsSchemaVersion) < Self.currentApiDomainsSchemaVersion {
            defaults.removeObject(forKey: CacheKey.apiDomainsUpdatedAt)
        }
        defaults.set(apiPool, forKey: CacheKey.apiDomains)
        defaults.set(activeApiDomain, forKey: CacheKey.activeApiDomain)
        defaults.set(Self.currentApiDomainsSchemaVersion, forKey: CacheKey.apiDomainsSchemaVersion)
    }

    private func persistActiveApiDomainPreference() {
        let defaults = userDefaults()
        if defaults.integer(forKey: CacheKey.apiDomainsSchemaVersion) < Self.currentApiDomainsSchemaVersion {
            defaults.removeObject(forKey: CacheKey.apiDomains)
            defaults.removeObject(forKey: CacheKey.apiDomainsUpdatedAt)
        }
        defaults.set(activeApiDomain, forKey: CacheKey.activeApiDomain)
        defaults.set(Self.currentApiDomainsSchemaVersion, forKey: CacheKey.apiDomainsSchemaVersion)
    }

    private func persistImagePoolAndActive() {
        let defaults = userDefaults()
        defaults.set(imagePool, forKey: CacheKey.imageDomains)
        defaults.set(activeImageDomain, forKey: CacheKey.activeImageDomain)
        defaults.set(hasExplicitImageSelection, forKey: CacheKey.hasExplicitImageSelection)
        defaults.set(NSNumber(value: explicitImageSelectionEpoch), forKey: CacheKey.explicitImageSelectionEpoch)
    }

    private nonisolated static func migrateLegacyApiDomainCacheIfNeeded(suiteName: String?) {
        let defaults = makeUserDefaults(suiteName: suiteName)
        guard defaults.integer(forKey: CacheKey.apiDomainsSchemaVersion) < currentApiDomainsSchemaVersion else {
            return
        }
        let hasLegacyState = defaults.object(forKey: CacheKey.apiDomains) != nil
            || defaults.object(forKey: CacheKey.apiDomainsUpdatedAt) != nil
            || defaults.object(forKey: CacheKey.activeApiDomain) != nil
            || defaults.object(forKey: CacheKey.apiDomainsSchemaVersion) != nil
        if hasLegacyState {
            defaults.removeObject(forKey: CacheKey.apiDomains)
            defaults.removeObject(forKey: CacheKey.apiDomainsUpdatedAt)
            defaults.removeObject(forKey: CacheKey.activeApiDomain)
        }
        defaults.set(currentApiDomainsSchemaVersion, forKey: CacheKey.apiDomainsSchemaVersion)
    }

    private nonisolated static func makeUserDefaults(suiteName: String?) -> UserDefaults {
        if let suiteName, let suite = UserDefaults(suiteName: suiteName) {
            return suite
        }
        return .standard
    }

    private nonisolated static func loadCachedApiDomains(suiteName: String?) -> [String] {
        let defaults = makeUserDefaults(suiteName: suiteName)
        guard defaults.integer(forKey: CacheKey.apiDomainsSchemaVersion) >= currentApiDomainsSchemaVersion else {
            return []
        }
        let stored = defaults.stringArray(forKey: CacheKey.apiDomains) ?? []
        return deduplicatedDomains(stored)
    }

    private nonisolated static func loadCachedActiveApiDomain(suiteName: String?) -> String? {
        let defaults = makeUserDefaults(suiteName: suiteName)
        guard defaults.integer(forKey: CacheKey.apiDomainsSchemaVersion) >= currentApiDomainsSchemaVersion,
              let raw = defaults.string(forKey: CacheKey.activeApiDomain) else {
            return nil
        }
        let normalized = JMIdentifier.normalizeDomain(raw)
        return normalized.isEmpty ? nil : normalized
    }

    private nonisolated static func loadCachedImageDomains(suiteName: String?) -> [String] {
        let defaults = makeUserDefaults(suiteName: suiteName)
        let stored = defaults.stringArray(forKey: CacheKey.imageDomains) ?? []
        return deduplicatedDomains(stored)
    }

    private nonisolated static func loadCachedActiveImageDomain(suiteName: String?) -> String? {
        let defaults = makeUserDefaults(suiteName: suiteName)
        guard let raw = defaults.string(forKey: CacheKey.activeImageDomain) else {
            return nil
        }
        let normalized = JMIdentifier.normalizeDomain(raw)
        return normalized.isEmpty ? nil : normalized
    }

    private nonisolated static func loadHasExplicitImageSelection(suiteName: String?) -> Bool {
        let defaults = makeUserDefaults(suiteName: suiteName)
        return defaults.bool(forKey: CacheKey.hasExplicitImageSelection)
    }

    private nonisolated static func loadExplicitImageSelectionEpoch(suiteName: String?) -> UInt64 {
        let defaults = makeUserDefaults(suiteName: suiteName)
        if let number = defaults.object(forKey: CacheKey.explicitImageSelectionEpoch) as? NSNumber {
            return number.uint64Value
        }
        return 0
    }

    private nonisolated static func deduplicatedDomains(_ rawList: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in rawList {
            let normalized = JMIdentifier.normalizeDomain(raw)
            guard !normalized.isEmpty, seen.insert(normalized).inserted else { continue }
            result.append(normalized)
        }
        return result
    }

    private nonisolated static func mergeDomains(primary: [String], fallbacks: [String]) -> [String] {
        deduplicatedDomains(primary + fallbacks)
    }

    private nonisolated static func normalizedResourceID(_ raw: String) -> String? {
        if let parsed = try? JMIdentifier.parse(raw), !parsed.isEmpty {
            return parsed
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private nonisolated static func buildHTTPSURL(
        host: String,
        path: String,
        queryItems: [URLQueryItem]
    ) -> URL? {
        var components = URLComponents()
        components.scheme = "https"

        if let colonIndex = host.lastIndex(of: ":"),
           !host.contains("["),
           let port = Int(host[host.index(after: colonIndex)...]) {
            components.host = String(host[..<colonIndex])
            components.port = port
        } else {
            components.host = host
        }

        components.path = path
        if !queryItems.isEmpty {
            components.queryItems = queryItems
        }
        return components.url
    }

    private nonisolated static func milliseconds(from duration: Duration) -> Double {
        let (seconds, attoseconds) = duration.components
        let ms = Double(seconds) * 1000.0 + Double(attoseconds) / 1_000_000_000_000_000.0
        return max(0.0, ms)
    }

    private nonisolated static func sortLatencyResults(_ measured: [(Int, JMDomainLatency)]) -> [JMDomainLatency] {
        measured.sorted { lhs, rhs in
            if lhs.1.isReachable != rhs.1.isReachable {
                return lhs.1.isReachable && !rhs.1.isReachable
            }
            if lhs.1.isReachable {
                let leftLatency = lhs.1.latencyMs ?? .infinity
                let rightLatency = rhs.1.latencyMs ?? .infinity
                if leftLatency != rightLatency {
                    return leftLatency < rightLatency
                }
            }
            return lhs.0 < rhs.0
        }.map(\.1)
    }

    private nonisolated static func reorderedPool(
        currentPool: [String],
        sortedResults: [JMDomainLatency],
        ensuringActive active: String? = nil
    ) -> [String] {
        let sortedDomains = sortedResults.map(\.domain)
        let currentSet = Set(currentPool)
        let sortedSet = Set(sortedDomains)
        let kept = sortedDomains.filter { currentSet.contains($0) }
        let addedConcurrently = currentPool.filter { !sortedSet.contains($0) }
        var result = kept + addedConcurrently
        if let active, !active.isEmpty, !result.contains(active) {
            result.insert(active, at: 0)
        }
        return result
    }

    private nonisolated static func classifyApiChapterProbeResponse(
        data: Data,
        statusCode: Int,
        timestamp: Int
    ) -> ApiProbeHealth {
        guard statusCode == 200, !data.isEmpty else {
            return .unreachable
        }

        var slice = data
        if slice.starts(with: [0xEF, 0xBB, 0xBF]) {
            slice = slice.dropFirst(3)
        }
        guard let rawText = String(data: slice, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !rawText.isEmpty,
            let envelopeData = rawText.data(using: .utf8),
            let envelope = try? JSONDecoder().decode(JMApiEnvelope.self, from: envelopeData),
            envelope.code == 200 else {
            return .unreachable
        }

        guard let encryptedBase64 = envelope.data?.trimmingCharacters(in: .whitespacesAndNewlines),
              !encryptedBase64.isEmpty else {
            return .degradedEmptyChapter
        }

        guard let decrypted = try? JMCrypto.decryptAPIResponseData(encryptedBase64, timestamp: timestamp) else {
            return .unreachable
        }

        var cleanDecrypted = decrypted
        if cleanDecrypted.starts(with: [0xEF, 0xBB, 0xBF]) {
            cleanDecrypted = cleanDecrypted.dropFirst(3)
        }

        guard let chapter = try? JSONDecoder().decode(JMChapterDetail.self, from: cleanDecrypted) else {
            return .unreachable
        }

        return chapter.images.isEmpty ? .degradedEmptyChapter : .healthy
    }

    internal nonisolated static func isValidImageMagic(_ data: Data) -> Bool {
        let bytes = Array(data.prefix(12))
        // JPEG: FF D8 FF
        if bytes.count >= 3, bytes[0] == 0xFF, bytes[1] == 0xD8, bytes[2] == 0xFF {
            return true
        }
        // PNG: 89 50 4E 47
        if bytes.count >= 4, bytes[0] == 0x89, bytes[1] == 0x50, bytes[2] == 0x4E, bytes[3] == 0x47 {
            return true
        }
        // GIF: 47 49 46 38
        if bytes.count >= 4, bytes[0] == 0x47, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x38 {
            return true
        }
        // WebP: RIFF....WEBP
        if bytes.count >= 12,
           bytes[0] == 0x52, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x46,
           bytes[8] == 0x57, bytes[9] == 0x45, bytes[10] == 0x42, bytes[11] == 0x50 {
            return true
        }
        return false
    }
}
