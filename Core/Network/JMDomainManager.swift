import Foundation

public struct JMDomainLatency: Sendable, Equatable, Identifiable {
    public var id: String { domain }
    public let domain: String
    public let latencyMs: Double?
    public let isReachable: Bool
    public let statusCode: Int?
    public let connectMs: Double?
    public let ttfbMs: Double?
    public let throughputKBps: Double?
    public let networkProtocol: String?
    public let isReusedConnection: Bool

    public init(
        domain: String,
        latencyMs: Double?,
        isReachable: Bool,
        statusCode: Int?,
        connectMs: Double? = nil,
        ttfbMs: Double? = nil,
        throughputKBps: Double? = nil,
        networkProtocol: String? = nil,
        isReusedConnection: Bool = false
    ) {
        self.domain = domain
        self.latencyMs = latencyMs
        self.isReachable = isReachable
        self.statusCode = statusCode
        self.connectMs = connectMs
        self.ttfbMs = ttfbMs
        self.throughputKBps = throughputKBps
        self.networkProtocol = networkProtocol
        self.isReusedConnection = isReusedConnection
    }
}

public actor JMDomainManager {
    public static let shared = JMDomainManager()

    private enum CacheKey {
        static let apiDomains = "jmreader.domain_manager.api_domains"
        static let apiDomainsUpdatedAt = "jmreader.domain_manager.api_domains_updated_at"
        static let apiDomainsSchemaVersion = "jmreader.domain_manager.api_domains_schema_version"
        static let activeApiDomain = "jmreader.domain_manager.active_api_domain"
        static let customApiDomains = "jmreader.domain_manager.custom_api_domains"
        static let imageDomains = "jmreader.domain_manager.image_domains"
        static let activeImageDomain = "jmreader.domain_manager.active_image_domain"
        static let customImageDomains = "jmreader.domain_manager.custom_image_domains"
        static let hasExplicitImageSelection = "jmreader.domain_manager.has_explicit_image_selection"
        static let explicitImageSelectionEpoch = "jmreader.domain_manager.explicit_image_selection_epoch"
    }

    private struct DomainHealthState: Sendable {
        var consecutiveFailures: Int = 0
        var backoffUntil: Date? = nil
    }

    private static let currentApiDomainsSchemaVersion = 2
    private static let recoveryRefreshCooldown: TimeInterval = 60.0
    private static let latencyProbeAlbumId = "1203553"
    internal static let latencyProbeChapterId = "422866"
    private static let domainServerTimeout: TimeInterval = 10.0
    private static let domainServerHedgeDelay: Duration = .milliseconds(400)
    private static let maxConcurrentProbes = 4
    private static let baseBackoffInterval: TimeInterval = 30.0
    private static let maxBackoffInterval: TimeInterval = 300.0

    private let transport: any JMHTTPTransport
    private let userDefaultsSuiteName: String?
    private let domainServerURLs: [String]
    private let now: @Sendable () -> Date

    private var apiPool: [String]
    private var activeApiDomain: String
    private var apiCustomDomains: [String]
    private var apiHealth: [String: DomainHealthState] = [:]
    private var explicitApiSelectionEpoch: UInt64 = 0
    private var lastRecoveryRefreshAt: Date? = nil
    private var inFlightRecoveryRefreshTask: Task<[String], Never>? = nil
    private var inFlightRecoveryRefreshTaskId: UUID? = nil

    private var imagePool: [String]
    private var activeImageDomain: String
    private var imageCustomDomains: [String]
    private var imageHealth: [String: DomainHealthState] = [:]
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

        let storedCustomApi = Self.loadCustomDomains(suiteName: userDefaultsSuiteName, key: CacheKey.customApiDomains)
        self.apiCustomDomains = storedCustomApi

        let cachedApi = Self.loadCachedApiDomains(suiteName: userDefaultsSuiteName)
        let mergedApi = Self.mergeDomains(primary: cachedApi, fallbacks: storedCustomApi + JMConstants.builtinApiDomains)
        self.apiPool = mergedApi
        if let cachedActive = Self.loadCachedActiveApiDomain(suiteName: userDefaultsSuiteName),
           mergedApi.contains(cachedActive) {
            self.activeApiDomain = cachedActive
        } else {
            self.activeApiDomain = mergedApi.first ?? JMConstants.builtinApiDomains[0]
        }

        let storedCustomImages = Self.loadCustomDomains(suiteName: userDefaultsSuiteName, key: CacheKey.customImageDomains)
        self.imageCustomDomains = storedCustomImages

        let cachedImages = Self.loadCachedImageDomains(suiteName: userDefaultsSuiteName)
        let mergedImages = Self.mergeDomains(primary: cachedImages, fallbacks: storedCustomImages + JMConstants.builtinImageDomains)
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

    public func customApiDomains() -> [String] {
        apiCustomDomains
    }

    public func customImageDomains() -> [String] {
        imageCustomDomains
    }

    public func currentApiDomain() -> String {
        activeApiDomain
    }

    public func currentImageDomain() -> String {
        activeImageDomain
    }

    public func candidateApiDomains() -> [String] {
        orderedCandidates(active: activeApiDomain, pool: apiPool, health: apiHealth)
    }

    public func candidateApiDomainsWithEpoch() -> (domains: [String], epoch: UInt64) {
        (orderedCandidates(active: activeApiDomain, pool: apiPool, health: apiHealth), explicitApiSelectionEpoch)
    }

    public func candidateImageDomains() -> [String] {
        orderedCandidates(active: activeImageDomain, pool: imagePool, health: imageHealth)
    }

    public func candidateImageDomainsWithEpoch() -> (domains: [String], epoch: UInt64) {
        (orderedCandidates(active: activeImageDomain, pool: imagePool, health: imageHealth), explicitImageSelectionEpoch)
    }

    public func isImageDomainExplicitlySelected() -> Bool {
        hasExplicitImageSelection
    }

    public func apiDomainBackoffUntil(_ domain: String) -> Date? {
        let normalized = JMIdentifier.normalizeDomain(domain)
        guard !normalized.isEmpty,
              let until = apiHealth[normalized]?.backoffUntil,
              until > now() else {
            return nil
        }
        return until
    }

    public func imageDomainBackoffUntil(_ domain: String) -> Date? {
        let normalized = JMIdentifier.normalizeDomain(domain)
        guard !normalized.isEmpty,
              let until = imageHealth[normalized]?.backoffUntil,
              until > now() else {
            return nil
        }
        return until
    }

    @discardableResult
    public func addCustomApiDomain(_ raw: String) -> String? {
        let normalized = JMIdentifier.normalizeDomain(raw)
        guard Self.isValidCustomDomain(normalized) else { return nil }

        if !apiCustomDomains.contains(normalized) {
            apiCustomDomains.append(normalized)
        }
        if !apiPool.contains(normalized) {
            apiPool.insert(normalized, at: 0)
        }
        clearHealthPenalty(for: normalized, in: &apiHealth)
        persistCustomApiDomains()
        persistApiPoolOrderAndActive()
        return normalized
    }

    public func removeCustomApiDomain(_ domain: String) {
        let normalized = JMIdentifier.normalizeDomain(domain)
        guard !normalized.isEmpty else { return }

        apiCustomDomains.removeAll { $0 == normalized }
        clearHealthPenalty(for: normalized, in: &apiHealth)

        if !JMConstants.builtinApiDomains.contains(normalized) {
            apiPool.removeAll { $0 == normalized }
        }
        if apiPool.isEmpty {
            apiPool = Self.mergeDomains(primary: apiCustomDomains, fallbacks: JMConstants.builtinApiDomains)
        }
        if !apiPool.contains(activeApiDomain) {
            activeApiDomain = apiPool.first ?? JMConstants.builtinApiDomains[0]
            explicitApiSelectionEpoch &+= 1
        }

        persistCustomApiDomains()
        persistApiPoolOrderAndActive()
    }

    @discardableResult
    public func addCustomImageDomain(_ raw: String) -> String? {
        let normalized = JMIdentifier.normalizeDomain(raw)
        guard Self.isValidCustomDomain(normalized) else { return nil }

        if !imageCustomDomains.contains(normalized) {
            imageCustomDomains.append(normalized)
        }
        if !imagePool.contains(normalized) {
            imagePool.insert(normalized, at: 0)
        }
        clearHealthPenalty(for: normalized, in: &imageHealth)
        persistCustomImageDomains()
        persistImagePoolAndActive()
        return normalized
    }

    public func removeCustomImageDomain(_ domain: String) {
        let normalized = JMIdentifier.normalizeDomain(domain)
        guard !normalized.isEmpty else { return }

        imageCustomDomains.removeAll { $0 == normalized }
        clearHealthPenalty(for: normalized, in: &imageHealth)

        if !JMConstants.builtinImageDomains.contains(normalized) {
            imagePool.removeAll { $0 == normalized }
        }
        if imagePool.isEmpty {
            imagePool = Self.mergeDomains(primary: imageCustomDomains, fallbacks: JMConstants.builtinImageDomains)
        }
        if !imagePool.contains(activeImageDomain) {
            activeImageDomain = imagePool.first ?? JMConstants.builtinImageDomains[0]
            hasExplicitImageSelection = false
            explicitImageSelectionEpoch &+= 1
        }

        persistCustomImageDomains()
        persistImagePoolAndActive()
    }

    public func selectApiDomain(_ domain: String) {
        let normalized = JMIdentifier.normalizeDomain(domain)
        guard !normalized.isEmpty else { return }
        activeApiDomain = normalized
        clearHealthPenalty(for: normalized, in: &apiHealth)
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
        clearHealthPenalty(for: normalized, in: &apiHealth)
        apiPool = [normalized] + apiPool.filter { $0 != normalized }
        persistApiPoolOrderAndActive()
    }

    public func selectImageDomain(_ domain: String) {
        let normalized = JMIdentifier.normalizeDomain(domain)
        guard !normalized.isEmpty else { return }
        activeImageDomain = normalized
        clearHealthPenalty(for: normalized, in: &imageHealth)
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
        clearHealthPenalty(for: normalized, in: &imageHealth)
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

    @discardableResult
    public func registerDiscoveredImageHosts(_ rawHosts: [String]) -> [String] {
        let normalized = Self.deduplicatedDomains(rawHosts)
        guard !normalized.isEmpty else { return [] }

        let shouldPreserveActive = !activeImageDomain.isEmpty && imagePool.contains(activeImageDomain)
        if shouldPreserveActive {
            var insertionIndex = (imagePool.firstIndex(of: activeImageDomain) ?? (imagePool.count - 1)) + 1
            var changed = false
            for host in normalized where !imagePool.contains(host) {
                imagePool.insert(host, at: min(insertionIndex, imagePool.count))
                insertionIndex += 1
                changed = true
            }
            if changed {
                imagePool = Self.deduplicatedDomains(imagePool)
                persistImagePoolAndActive()
            }
            return normalized
        }

        let merged = Self.deduplicatedDomains(normalized + imagePool)
        if merged != imagePool || activeImageDomain != merged.first {
            imagePool = merged
            if let first = merged.first {
                activeImageDomain = first
            }
            persistImagePoolAndActive()
        }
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

    public func reportApiSuccess(_ domain: String) {
        clearHealthPenalty(for: domain, in: &apiHealth)
    }

    public func reportImageSuccess(_ domain: String) {
        clearHealthPenalty(for: domain, in: &imageHealth)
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
        let isFailoverEligible = statusCode.map { Self.shouldFailoverApi(statusCode: $0) } ?? true
        if isFailoverEligible {
            recordFailure(for: failedDomain, in: &apiHealth)
        }
        let previousActive = activeApiDomain
        let previousPool = apiPool
        let next = rotatePool(
            pool: &apiPool,
            active: &activeApiDomain,
            failedDomain: failedDomain,
            statusCode: statusCode,
            health: apiHealth,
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
        let isFailoverEligible = statusCode.map { Self.shouldFailover(statusCode: $0) } ?? true
        if isFailoverEligible {
            recordFailure(for: failedDomain, in: &imageHealth)
        }
        let previousActive = activeImageDomain
        let previousPool = imagePool
        let next = rotatePool(
            pool: &imagePool,
            active: &activeImageDomain,
            failedDomain: failedDomain,
            statusCode: statusCode,
            health: imageHealth,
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
        if let last = lastRecoveryRefreshAt {
            let elapsed = currentTime.timeIntervalSince(last)
            if elapsed >= 0 && elapsed < Self.recoveryRefreshCooldown {
                return candidateApiDomainsWithEpoch()
            }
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
        let urls = domainServerURLs.compactMap { URL(string: $0) }
        let transport = self.transport

        if let remoteDomains = await Self.fetchRemoteApiDomainsWithHedging(urls: urls, transport: transport),
           !remoteDomains.isEmpty {
            if explicitApiSelectionEpoch == startEpoch {
                let merged = Self.mergeDomains(
                    primary: remoteDomains + apiCustomDomains,
                    fallbacks: JMConstants.builtinApiDomains
                )
                apiPool = merged
                if !remoteDomains.contains(activeApiDomain) && !apiCustomDomains.contains(activeApiDomain),
                   let first = merged.first {
                    activeApiDomain = first
                    explicitApiSelectionEpoch &+= 1
                }
            } else {
                apiPool = Self.mergeDomains(
                    primary: [activeApiDomain] + remoteDomains + apiCustomDomains,
                    fallbacks: JMConstants.builtinApiDomains
                )
            }

            persistApiDomains(apiPool, updatedAt: now())
            return apiPool
        }

        let restored = Self.mergeDomains(
            primary: apiPool + apiCustomDomains,
            fallbacks: JMConstants.builtinApiDomains
        )
        apiPool = restored.isEmpty ? JMConstants.builtinApiDomains : restored
        if !apiPool.contains(activeApiDomain), let first = apiPool.first {
            activeApiDomain = first
        }
        return apiPool
    }

    private enum DomainServerRaceEvent: Sendable {
        case fetched([String]?)
        case hedgeTimer
    }

    private struct DomainProbeTarget: Sendable {
        let index: Int
        let domain: String
        let url: URL?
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
        let connectMs: Double?
        let ttfbMs: Double?
        let networkProtocol: String?
        let isReusedConnection: Bool
        let health: ApiProbeHealth
    }

    public func measureApiDomains(
        timeout: TimeInterval = 5.0,
        autoSelectFastest: Bool = true
    ) async -> [JMDomainLatency] {
        let domains = apiPool
        guard !domains.isEmpty else { return [] }
        let startEpoch = explicitApiSelectionEpoch

        let ts = Int(now().timeIntervalSince1970)
        let token = JMCrypto.token(timestamp: ts)
        let tokenParam = JMCrypto.tokenParam(timestamp: ts)
        let transport = self.transport
        let probeQuery = [URLQueryItem(name: "id", value: Self.latencyProbeChapterId)]

        let probes: [DomainProbeTarget] = domains.enumerated().map { idx, domain in
            DomainProbeTarget(
                index: idx,
                domain: domain,
                url: try? apiURL(path: "/chapter", queryItems: probeQuery, domain: domain)
            )
        }

        let rawMeasured: [RawApiProbeMeasurement] = await withTaskGroup(of: RawApiProbeMeasurement.self) { group in
            let maxConcurrency = min(Self.maxConcurrentProbes, probes.count)
            var nextIndex = 0

            while nextIndex < maxConcurrency && !Task.isCancelled {
                let probe = probes[nextIndex]
                nextIndex += 1
                group.addTask {
                    await Self.probeApiDomain(
                        probe,
                        timeout: timeout,
                        token: token,
                        tokenParam: tokenParam,
                        timestamp: ts,
                        transport: transport
                    )
                }
            }

            var collected: [RawApiProbeMeasurement] = []
            collected.reserveCapacity(probes.count)
            for await result in group {
                collected.append(result)
                if Task.isCancelled {
                    group.cancelAll()
                    break
                }
                if nextIndex < probes.count {
                    let probe = probes[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        await Self.probeApiDomain(
                            probe,
                            timeout: timeout,
                            token: token,
                            tokenParam: tokenParam,
                            timestamp: ts,
                            transport: transport
                        )
                    }
                }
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
                    statusCode: item.statusCode,
                    connectMs: reachable ? item.connectMs : nil,
                    ttfbMs: reachable ? item.ttfbMs : nil,
                    throughputKBps: nil,
                    networkProtocol: reachable ? item.networkProtocol : nil,
                    isReusedConnection: reachable ? item.isReusedConnection : false
                )
            )
        }

        let sorted = Self.sortLatencyResults(measured)
        guard !Task.isCancelled else {
            return sorted
        }
        for entry in sorted where entry.isReachable {
            clearHealthPenalty(for: entry.domain, in: &apiHealth)
        }
        if autoSelectFastest,
           explicitApiSelectionEpoch == startEpoch,
           let fastest = sorted.first(where: { $0.isReachable && apiPool.contains($0.domain) })?.domain {
            apiPool = Self.reorderedPool(currentPool: apiPool, sortedResults: sorted, ensuringActive: fastest)
            activeApiDomain = fastest
            explicitApiSelectionEpoch &+= 1
            persistApiPoolOrderAndActive()
        }
        return sorted
    }

    public func measureImageDomains(
        timeout: TimeInterval = 5.0,
        autoSelectFastest: Bool = true
    ) async -> [JMDomainLatency] {
        let domains = imagePool
        guard !domains.isEmpty else { return [] }
        let startEpoch = explicitImageSelectionEpoch

        let headers = imageHeaders()
        let transport = self.transport
        let supportsWarmReprobe = transport is URLSessionHTTPTransport

        let probes: [DomainProbeTarget] = domains.enumerated().map { idx, domain in
            DomainProbeTarget(
                index: idx,
                domain: domain,
                url: coverURL(albumId: Self.latencyProbeAlbumId, domain: domain)
            )
        }

        let measured: [(Int, JMDomainLatency)] = await withTaskGroup(of: (Int, JMDomainLatency).self) { group in
            let maxConcurrency = min(Self.maxConcurrentProbes, probes.count)
            var nextIndex = 0

            while nextIndex < maxConcurrency && !Task.isCancelled {
                let probe = probes[nextIndex]
                nextIndex += 1
                group.addTask {
                    await Self.probeImageDomain(
                        probe,
                        timeout: timeout,
                        headers: headers,
                        supportsWarmReprobe: supportsWarmReprobe,
                        transport: transport
                    )
                }
            }

            var collected: [(Int, JMDomainLatency)] = []
            collected.reserveCapacity(probes.count)
            for await result in group {
                collected.append(result)
                if Task.isCancelled {
                    group.cancelAll()
                    break
                }
                if nextIndex < probes.count {
                    let probe = probes[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        await Self.probeImageDomain(
                            probe,
                            timeout: timeout,
                            headers: headers,
                            supportsWarmReprobe: supportsWarmReprobe,
                            transport: transport
                        )
                    }
                }
            }
            return collected
        }

        let sorted = Self.sortImageLatencyResults(measured)
        guard !Task.isCancelled else {
            return sorted
        }
        for entry in sorted where entry.isReachable {
            clearHealthPenalty(for: entry.domain, in: &imageHealth)
        }
        if autoSelectFastest,
           explicitImageSelectionEpoch == startEpoch,
           let fastest = sorted.first(where: { $0.isReachable && imagePool.contains($0.domain) })?.domain {
            imagePool = Self.reorderedPool(currentPool: imagePool, sortedResults: sorted, ensuringActive: fastest)
            activeImageDomain = fastest
            hasExplicitImageSelection = true
            explicitImageSelectionEpoch &+= 1
            persistImagePoolAndActive()
        }
        return sorted
    }

    public func warmUpActiveConnections(timeout: TimeInterval = 4.0) async {
        let apiTarget = try? apiURL(path: "/setting")
        let imageTarget = coverURL(albumId: Self.latencyProbeAlbumId)
        let imgHeaders = imageHeaders()
        let transport = self.transport
        let ts = Int(now().timeIntervalSince1970)
        let token = JMCrypto.token(timestamp: ts)
        let tokenParam = JMCrypto.tokenParam(timestamp: ts)

        var pendingRequests: [URLRequest] = []
        if let apiTarget {
            var request = URLRequest(url: apiTarget)
            request.httpMethod = "HEAD"
            request.timeoutInterval = timeout
            request.httpShouldHandleCookies = false
            request.setValue(token, forHTTPHeaderField: "token")
            request.setValue(tokenParam, forHTTPHeaderField: "tokenparam")
            request.setValue(JMConstants.userAgent, forHTTPHeaderField: "User-Agent")
            request.setValue("*/*", forHTTPHeaderField: "Accept")
            request.setValue(JMConstants.apiAcceptEncoding, forHTTPHeaderField: "Accept-Encoding")
            pendingRequests.append(request)
        }
        if let imageTarget {
            var request = URLRequest(url: imageTarget)
            request.httpMethod = "HEAD"
            request.timeoutInterval = timeout
            request.httpShouldHandleCookies = false
            for (header, value) in imgHeaders {
                request.setValue(value, forHTTPHeaderField: header)
            }
            request.setValue(JMConstants.imageAcceptEncoding, forHTTPHeaderField: "Accept-Encoding")
            pendingRequests.append(request)
        }

        let requests = pendingRequests
        guard !requests.isEmpty else { return }

        await withTaskGroup(of: Void.self) { group in
            for request in requests {
                group.addTask {
                    _ = try? await transport.data(for: request)
                }
            }
        }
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
            "Accept-Encoding": JMConstants.imageAcceptEncoding,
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

    private func recordFailure(for domain: String, in table: inout [String: DomainHealthState]) {
        let normalized = JMIdentifier.normalizeDomain(domain)
        guard !normalized.isEmpty else { return }
        var state = table[normalized] ?? DomainHealthState()
        state.consecutiveFailures += 1
        let exponent = min(state.consecutiveFailures - 1, 10)
        let delay = min(Self.baseBackoffInterval * Double(1 << exponent), Self.maxBackoffInterval)
        state.backoffUntil = now().addingTimeInterval(delay)
        table[normalized] = state
    }

    private func clearHealthPenalty(for domain: String, in table: inout [String: DomainHealthState]) {
        let normalized = JMIdentifier.normalizeDomain(domain)
        guard !normalized.isEmpty else { return }
        table.removeValue(forKey: normalized)
    }

    private func isBackedOff(_ domain: String, in table: [String: DomainHealthState], at referenceDate: Date) -> Bool {
        guard let backoffUntil = table[domain]?.backoffUntil else { return false }
        return backoffUntil > referenceDate
    }

    private func orderedCandidates(
        active: String,
        pool: [String],
        health: [String: DomainHealthState]
    ) -> [String] {
        var ordered: [String] = []
        ordered.reserveCapacity(pool.count + 1)
        if !active.isEmpty {
            ordered.append(active)
        }
        for domain in pool where domain != active {
            ordered.append(domain)
        }
        let referenceDate = now()
        var healthy: [String] = []
        var backedOff: [String] = []
        healthy.reserveCapacity(ordered.count)
        for domain in ordered {
            if isBackedOff(domain, in: health, at: referenceDate) {
                backedOff.append(domain)
            } else {
                healthy.append(domain)
            }
        }
        return healthy + backedOff
    }

    private func rotatePool(
        pool: inout [String],
        active: inout String,
        failedDomain: String,
        statusCode: Int?,
        health: [String: DomainHealthState],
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
            let referenceDate = now()
            active = pool.first(where: { !isBackedOff($0, in: health, at: referenceDate) }) ?? pool[0]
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
        if !Set(cachedList).isSubset(of: currentSet) || !Set(apiCustomDomains).isSubset(of: currentSet) {
            if explicitApiSelectionEpoch > 0, !activeApiDomain.isEmpty {
                apiPool = Self.mergeDomains(
                    primary: [activeApiDomain] + cachedList + apiCustomDomains,
                    fallbacks: JMConstants.builtinApiDomains
                )
            } else {
                let merged = Self.mergeDomains(
                    primary: cachedList + apiCustomDomains,
                    fallbacks: JMConstants.builtinApiDomains
                )
                apiPool = merged
                if !cachedList.contains(activeApiDomain) && !apiCustomDomains.contains(activeApiDomain),
                   let first = merged.first {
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

    private func persistCustomApiDomains() {
        let defaults = userDefaults()
        defaults.set(apiCustomDomains, forKey: CacheKey.customApiDomains)
    }

    private func persistCustomImageDomains() {
        let defaults = userDefaults()
        defaults.set(imageCustomDomains, forKey: CacheKey.customImageDomains)
    }

    private func persistImagePoolAndActive() {
        let defaults = userDefaults()
        defaults.set(imagePool, forKey: CacheKey.imageDomains)
        defaults.set(activeImageDomain, forKey: CacheKey.activeImageDomain)
        defaults.set(hasExplicitImageSelection, forKey: CacheKey.hasExplicitImageSelection)
        defaults.set(NSNumber(value: explicitImageSelectionEpoch), forKey: CacheKey.explicitImageSelectionEpoch)
    }

    private nonisolated static func probeApiDomain(
        _ probe: DomainProbeTarget,
        timeout: TimeInterval,
        token: String,
        tokenParam: String,
        timestamp: Int,
        transport: any JMHTTPTransport
    ) async -> RawApiProbeMeasurement {
        guard !Task.isCancelled, let url = probe.url else {
            return RawApiProbeMeasurement(
                index: probe.index,
                domain: probe.domain,
                latencyMs: nil,
                statusCode: nil,
                connectMs: nil,
                ttfbMs: nil,
                networkProtocol: nil,
                isReusedConnection: false,
                health: .unreachable
            )
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = timeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        request.setValue(token, forHTTPHeaderField: "token")
        request.setValue(tokenParam, forHTTPHeaderField: "tokenparam")
        request.setValue(JMConstants.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        request.setValue(JMConstants.apiAcceptEncoding, forHTTPHeaderField: "Accept-Encoding")

        let clock = ContinuousClock()
        let start = clock.now
        do {
            let (data, response, metrics) = try await transport.dataWithMetrics(for: request)
            let wallClockMs = Self.milliseconds(from: start.duration(to: clock.now))
            let code = response.statusCode
            let health = Self.classifyApiChapterProbeResponse(
                data: data,
                statusCode: code,
                timestamp: timestamp
            )
            let ttfbMs = metrics?.ttfbMs
            let primaryLatencyMs = ttfbMs ?? wallClockMs
            return RawApiProbeMeasurement(
                index: probe.index,
                domain: probe.domain,
                latencyMs: primaryLatencyMs,
                statusCode: code,
                connectMs: metrics?.connectMs,
                ttfbMs: ttfbMs,
                networkProtocol: metrics?.networkProtocol,
                isReusedConnection: metrics?.isReusedConnection ?? false,
                health: health
            )
        } catch {
            return RawApiProbeMeasurement(
                index: probe.index,
                domain: probe.domain,
                latencyMs: nil,
                statusCode: nil,
                connectMs: nil,
                ttfbMs: nil,
                networkProtocol: nil,
                isReusedConnection: false,
                health: .unreachable
            )
        }
    }

    private nonisolated static func probeImageDomain(
        _ probe: DomainProbeTarget,
        timeout: TimeInterval,
        headers: [String: String],
        supportsWarmReprobe: Bool,
        transport: any JMHTTPTransport
    ) async -> (Int, JMDomainLatency) {
        guard !Task.isCancelled, let url = probe.url else {
            return (
                probe.index,
                JMDomainLatency(domain: probe.domain, latencyMs: nil, isReachable: false, statusCode: nil)
            )
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = timeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        for (header, value) in headers {
            request.setValue(value, forHTTPHeaderField: header)
        }
        request.setValue(JMConstants.imageAcceptEncoding, forHTTPHeaderField: "Accept-Encoding")

        let clock = ContinuousClock()
        let start = clock.now
        do {
            let (firstData, firstResponse, firstMetrics) = try await transport.dataWithMetrics(for: request)
            let firstWallClockMs = Self.milliseconds(from: start.duration(to: clock.now))
            let code = firstResponse.statusCode
            let reachable = (code == 200) && Self.isValidImageMagic(firstData)
            guard reachable else {
                return (
                    probe.index,
                    JMDomainLatency(
                        domain: probe.domain,
                        latencyMs: nil,
                        isReachable: false,
                        statusCode: code
                    )
                )
            }

            var finalData = firstData
            var finalMetrics = firstMetrics
            var finalWallClockMs = firstWallClockMs
            let initialConnectMs = firstMetrics?.connectMs

            // On real URLSession cold connections, run a lightweight warm 2nd GET on the
            // reused socket so TTFB and throughput reflect steady-state image delivery.
            if !Task.isCancelled,
               supportsWarmReprobe,
               let coldMetrics = firstMetrics,
               !coldMetrics.isReusedConnection {
                var warmRequest = request
                warmRequest.timeoutInterval = min(timeout, 3.0)
                let warmStart = clock.now
                if let (warmData, warmResponse, warmMetrics) = try? await transport.dataWithMetrics(for: warmRequest),
                   warmResponse.statusCode == 200,
                   Self.isValidImageMagic(warmData) {
                    finalData = warmData
                    finalMetrics = warmMetrics ?? coldMetrics
                    finalWallClockMs = Self.milliseconds(from: warmStart.duration(to: clock.now))
                }
            }

            let ttfbMs = finalMetrics?.ttfbMs
            let latencyMs = ttfbMs ?? finalWallClockMs
            let throughputKBps = Self.computeThroughputKBps(
                byteCount: finalData.count,
                metrics: finalMetrics,
                wallClockMs: finalWallClockMs
            )
            let entry = JMDomainLatency(
                domain: probe.domain,
                latencyMs: latencyMs,
                isReachable: true,
                statusCode: code,
                connectMs: initialConnectMs ?? finalMetrics?.connectMs,
                ttfbMs: ttfbMs,
                throughputKBps: throughputKBps,
                networkProtocol: finalMetrics?.networkProtocol ?? firstMetrics?.networkProtocol,
                isReusedConnection: finalMetrics?.isReusedConnection ?? firstMetrics?.isReusedConnection ?? false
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

    private nonisolated static func fetchSingleDomainServer(
        url: URL,
        transport: any JMHTTPTransport
    ) async -> [String]? {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = domainServerTimeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        request.setValue(JMConstants.userAgent, forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await transport.data(for: request)
            guard !Task.isCancelled else { return nil }
            guard response.statusCode == 200, !data.isEmpty else {
                return nil
            }
            let rawText = String(decoding: data, as: UTF8.self)
            let parsed = try JMCrypto.parseDomainServerPayload(rawText)
            let remoteDomains = Self.deduplicatedDomains(parsed)
            return remoteDomains.isEmpty ? nil : remoteDomains
        } catch {
            return nil
        }
    }

    private nonisolated static func fetchRemoteApiDomainsWithHedging(
        urls: [URL],
        transport: any JMHTTPTransport
    ) async -> [String]? {
        guard !urls.isEmpty else { return nil }
        if urls.count == 1 {
            return await Self.fetchSingleDomainServer(url: urls[0], transport: transport)
        }

        return await withTaskGroup(of: DomainServerRaceEvent.self) { group in
            var nextIndex = 1
            var inFlightFetches = 1
            var timerActive = true

            let firstURL = urls[0]
            group.addTask {
                .fetched(await Self.fetchSingleDomainServer(url: firstURL, transport: transport))
            }
            group.addTask {
                try? await Task.sleep(for: Self.domainServerHedgeDelay)
                return .hedgeTimer
            }

            while let event = await group.next() {
                switch event {
                case let .fetched(domains):
                    inFlightFetches -= 1
                    if let domains, !domains.isEmpty {
                        group.cancelAll()
                        return domains
                    }
                    if !Task.isCancelled, nextIndex < urls.count {
                        let nextURL = urls[nextIndex]
                        nextIndex += 1
                        inFlightFetches += 1
                        group.addTask {
                            .fetched(await Self.fetchSingleDomainServer(url: nextURL, transport: transport))
                        }
                    } else if inFlightFetches == 0 {
                        if timerActive {
                            group.cancelAll()
                        }
                        return nil
                    }

                case .hedgeTimer:
                    timerActive = false
                    if Task.isCancelled {
                        if inFlightFetches == 0 {
                            return nil
                        }
                        continue
                    }
                    while nextIndex < urls.count {
                        let remainingURL = urls[nextIndex]
                        nextIndex += 1
                        inFlightFetches += 1
                        group.addTask {
                            .fetched(await Self.fetchSingleDomainServer(url: remainingURL, transport: transport))
                        }
                    }
                    if inFlightFetches == 0 {
                        return nil
                    }
                }
            }
            return nil
        }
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

    private nonisolated static func loadCustomDomains(suiteName: String?, key: String) -> [String] {
        let defaults = makeUserDefaults(suiteName: suiteName)
        let stored = defaults.stringArray(forKey: key) ?? []
        return deduplicatedDomains(stored).filter { isValidCustomDomain($0) }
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

    private nonisolated static func isValidCustomDomain(_ normalized: String) -> Bool {
        guard !normalized.isEmpty else { return false }
        guard normalized.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { return false }
        guard !normalized.contains("@"),
              !normalized.contains("/"),
              !normalized.contains("?"),
              !normalized.contains("#"),
              !normalized.contains("["),
              !normalized.contains("]"),
              !normalized.contains("\\") else {
            return false
        }

        let colonParts = normalized.split(separator: ":", omittingEmptySubsequences: false)
        guard colonParts.count == 1 || colonParts.count == 2 else { return false }

        let hostPart = String(colonParts[0])
        if colonParts.count == 2 {
            let portPart = colonParts[1]
            guard !portPart.isEmpty,
                  portPart.first != "0",
                  portPart.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let port = Int(portPart),
                  (1...65535).contains(port) else {
                return false
            }
        }

        guard !hostPart.isEmpty,
              hostPart.count <= 253,
              !hostPart.hasPrefix("."),
              !hostPart.hasSuffix("."),
              !hostPart.contains("..") else {
            return false
        }

        let labels = hostPart.split(separator: ".", omittingEmptySubsequences: false)
        guard hostPart == "localhost" || labels.count >= 2 else { return false }
        for label in labels {
            guard (1...63).contains(label.count),
                  let first = label.first,
                  let last = label.last,
                  first != "-",
                  last != "-",
                  label.allSatisfy({ ($0.isASCII && ($0.isLetter || $0.isNumber)) || $0 == "-" }) else {
                return false
            }
        }

        // Reject all-numeric hosts unless they are valid 4-octet IPv4 addresses.
        if labels.allSatisfy({ $0.allSatisfy({ $0.isASCII && $0.isNumber }) }) {
            guard labels.count == 4,
                  labels.allSatisfy({ label in
                      guard let octet = Int(label) else { return false }
                      return (0...255).contains(octet)
                  }) else {
                return false
            }
        }

        return buildHTTPSURL(host: normalized, path: "/", queryItems: []) != nil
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
        guard !host.isEmpty else { return nil }
        var components = URLComponents()
        components.scheme = "https"

        if host.contains(":") {
            guard !host.contains("["), !host.contains("]") else { return nil }
            let parts = host.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2 else { return nil }
            let hostPart = String(parts[0])
            let portPart = parts[1]
            guard !hostPart.isEmpty,
                  !portPart.isEmpty,
                  portPart.first != "0",
                  portPart.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let port = Int(portPart),
                  (1...65535).contains(port) else {
                return nil
            }
            components.host = hostPart
            components.port = port
        } else {
            guard !host.contains("["), !host.contains("]") else { return nil }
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

    private nonisolated static func computeThroughputKBps(
        byteCount: Int,
        metrics: JMHTTPMetrics?,
        wallClockMs: Double
    ) -> Double? {
        guard byteCount > 0 else { return nil }
        let durationMs: Double
        if let metrics {
            if let total = metrics.totalMs, total.isFinite {
                let handshake = metrics.isReusedConnection ? 0.0 : (metrics.connectMs ?? 0.0)
                let postConnect = max(0.0, total - (handshake.isFinite ? handshake : 0.0))
                if postConnect >= 1.0 {
                    durationMs = postConnect
                } else if let ttfb = metrics.ttfbMs, ttfb.isFinite, ttfb >= 1.0 {
                    durationMs = ttfb
                } else {
                    durationMs = max(total, wallClockMs)
                }
            } else if let ttfb = metrics.ttfbMs, ttfb.isFinite, ttfb >= 1.0 {
                durationMs = ttfb
            } else {
                durationMs = wallClockMs
            }
        } else {
            // Ignore tiny synthetic magic-byte payloads in unit tests when metrics are unavailable.
            guard byteCount >= 1024 else { return nil }
            durationMs = wallClockMs
        }
        guard durationMs.isFinite, durationMs > 0 else { return nil }
        let kilobytes = Double(byteCount) / 1024.0
        let seconds = max(durationMs / 1000.0, 0.001)
        let kbps = kilobytes / seconds
        return (kbps.isFinite && kbps > 0) ? kbps : nil
    }

    private nonisolated static func finiteLatencyOrInfinity(_ value: Double?) -> Double {
        guard let value, value.isFinite else { return .infinity }
        return value
    }

    private nonisolated static func finitePositiveThroughput(_ value: Double?) -> Double? {
        guard let value, value.isFinite, value > 0 else { return nil }
        return value
    }

    private nonisolated static func sortLatencyResults(_ measured: [(Int, JMDomainLatency)]) -> [JMDomainLatency] {
        measured.sorted { lhs, rhs in
            if lhs.1.isReachable != rhs.1.isReachable {
                return lhs.1.isReachable && !rhs.1.isReachable
            }
            if lhs.1.isReachable {
                let leftLatency = finiteLatencyOrInfinity(lhs.1.latencyMs)
                let rightLatency = finiteLatencyOrInfinity(rhs.1.latencyMs)
                if leftLatency != rightLatency {
                    return leftLatency < rightLatency
                }
            }
            return lhs.0 < rhs.0
        }.map(\.1)
    }

    private nonisolated static func sortImageLatencyResults(_ measured: [(Int, JMDomainLatency)]) -> [JMDomainLatency] {
        measured.sorted { lhs, rhs in
            if lhs.1.isReachable != rhs.1.isReachable {
                return lhs.1.isReachable && !rhs.1.isReachable
            }
            if lhs.1.isReachable {
                let leftThroughput = finitePositiveThroughput(lhs.1.throughputKBps)
                let rightThroughput = finitePositiveThroughput(rhs.1.throughputKBps)
                switch (leftThroughput, rightThroughput) {
                case let (.some(left), .some(right)):
                    if left != right {
                        return left > right
                    }
                case (.some, .none):
                    return true
                case (.none, .some):
                    return false
                case (.none, .none):
                    break
                }
                let leftLatency = finiteLatencyOrInfinity(lhs.1.latencyMs)
                let rightLatency = finiteLatencyOrInfinity(rhs.1.latencyMs)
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
