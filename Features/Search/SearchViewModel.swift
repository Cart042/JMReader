import Foundation
import Observation

@MainActor
@Observable
public final class SearchViewModel {
    public static let recentQueriesDefaultsKey = "jmreader.search.recent_queries"
    public static let maxRecentQueries = 10

    public var query: String
    public var selectedSort: JMSortOrder
    public var selectedTimeRange: JMTimeRange = .all
    public var selectedScope: JMSearchScope = .all
    public var excludedTags: [String] = []

    public private(set) var items: [JMAlbumSummary] = []
    public private(set) var total: Int = 0
    public private(set) var currentPage: Int = 1
    public private(set) var isLoading: Bool = false
    public private(set) var isLoadingMore: Bool = false
    public private(set) var errorMessage: String?
    public private(set) var paginationErrorMessage: String?
    public private(set) var hasSearched: Bool = false
    public private(set) var recentQueries: [String] = []
    public private(set) var redirectedAlbum: JMAlbumDetail?
    public private(set) var redirectAid: String?
    public private(set) var pendingDirectRoute: JMRoute?

    private let apiClient: JMApiClient
    private let userDefaults: UserDefaults

    private var searchTask: Task<Void, Never>?
    private var loadMoreTask: Task<Void, Never>?
    private var activeSearchGeneration: UInt64 = 0
    private var hasReachedEnd: Bool = false
    private var lastExecutedQuery: String = ""
    private var lastExecutedSort: JMSortOrder = .latest
    private var lastExecutedTimeRange: JMTimeRange = .all
    private var lastExecutedScope: JMSearchScope = .all
    private var lastExecutedExcludedTags: [String] = []

    public init(
        initialQuery: String = "",
        initialSort: JMSortOrder = .latest,
        apiClient: JMApiClient = .shared,
        userDefaults: UserDefaults = .standard
    ) {
        self.query = initialQuery
        self.selectedSort = initialSort
        self.apiClient = apiClient
        self.userDefaults = userDefaults
        self.lastExecutedSort = initialSort
        self.recentQueries = Self.loadRecentQueries(from: userDefaults)
    }

    // MARK: - Computed State

    public var detectedDirectAlbumId: String? {
        JMClipboardParser.extractAlbumId(from: query)
    }

    public var normalizedQuery: String {
        Self.normalizeQuery(query)
    }

    public var hasMorePages: Bool {
        hasSearched && !hasReachedEnd && !items.isEmpty && items.count < total
    }

    // MARK: - User Actions

    public func submitSearch(allowDirectRedirect: Bool = true) {
        let cleaned = normalizedQuery
        guard !cleaned.isEmpty else {
            cancelInFlightTasks()
            isLoading = false
            isLoadingMore = false
            errorMessage = nil
            paginationErrorMessage = nil
            return
        }

        if query != cleaned {
            query = cleaned
        }

        recordRecentQuery(cleaned)

        if allowDirectRedirect,
           selectedTimeRange == .all,
           selectedScope == .all,
           excludedTags.isEmpty,
           let directAid = Self.extractPureCarPlateId(from: cleaned) {
            cancelInFlightTasks()
            activeSearchGeneration &+= 1
            isLoading = false
            isLoadingMore = false
            errorMessage = nil
            paginationErrorMessage = nil
            pendingDirectRoute = .album(id: directAid, summary: nil)
            return
        }

        executeSearch(query: cleaned, sort: selectedSort, allowDirectRedirect: allowDirectRedirect)
    }

    public func applyExternalSearch(
        query rawQuery: String,
        sort: JMSortOrder = .latest,
        allowDirectRedirect: Bool = false
    ) {
        let cleaned = Self.normalizeQuery(rawQuery)
        guard !cleaned.isEmpty else {
            clearSearch()
            return
        }
        selectedTimeRange = .all
        selectedScope = .all
        excludedTags = []
        selectedSort = sort
        query = cleaned
        submitSearch(allowDirectRedirect: allowDirectRedirect)
    }

    public func changeSort(_ sort: JMSortOrder) {
        let sortChanged = selectedSort != sort
        selectedSort = sort

        let targetQuery = !normalizedQuery.isEmpty ? normalizedQuery : lastExecutedQuery
        guard !targetQuery.isEmpty else { return }

        if sortChanged || hasSearched || errorMessage != nil {
            if !normalizedQuery.isEmpty, query != normalizedQuery {
                query = normalizedQuery
            }
            executeSearch(query: targetQuery, sort: sort, allowDirectRedirect: false)
        }
    }

    public func changeTimeRange(_ range: JMTimeRange) {
        let rangeChanged = selectedTimeRange != range
        selectedTimeRange = range

        let targetQuery = !normalizedQuery.isEmpty ? normalizedQuery : lastExecutedQuery
        guard !targetQuery.isEmpty else { return }

        if rangeChanged || hasSearched || errorMessage != nil {
            if !normalizedQuery.isEmpty, query != normalizedQuery {
                query = normalizedQuery
            }
            executeSearch(query: targetQuery, sort: selectedSort, allowDirectRedirect: false)
        }
    }

    public func changeScope(_ scope: JMSearchScope) {
        let scopeChanged = selectedScope != scope
        selectedScope = scope

        let targetQuery = !normalizedQuery.isEmpty ? normalizedQuery : lastExecutedQuery
        guard !targetQuery.isEmpty else { return }

        if scopeChanged || hasSearched || errorMessage != nil {
            if !normalizedQuery.isEmpty, query != normalizedQuery {
                query = normalizedQuery
            }
            executeSearch(query: targetQuery, sort: selectedSort, allowDirectRedirect: false)
        }
    }

    public func addExcludedTag(_ rawTag: String) {
        let tokens = Self.tokenizeExcludedInput(rawTag)
        guard !tokens.isEmpty else { return }
        var didAdd = false
        for token in tokens {
            guard !excludedTags.contains(where: { $0.caseInsensitiveCompare(token) == .orderedSame }) else {
                continue
            }
            excludedTags.append(token)
            didAdd = true
        }
        guard didAdd else { return }
        retriggerSearchIfActive()
    }

    public func removeExcludedTag(_ tag: String) {
        let normalized = Self.normalizeExcludedTag(tag)
        let target = normalized.isEmpty ? tag.trimmingCharacters(in: .whitespacesAndNewlines) : normalized
        guard !target.isEmpty else { return }
        let beforeCount = excludedTags.count
        excludedTags.removeAll { $0.caseInsensitiveCompare(target) == .orderedSame }
        guard excludedTags.count != beforeCount else { return }
        retriggerSearchIfActive()
    }

    public func clearExcludedTags() {
        guard !excludedTags.isEmpty else { return }
        excludedTags.removeAll()
        retriggerSearchIfActive()
    }

    private func retriggerSearchIfActive() {
        let targetQuery = !normalizedQuery.isEmpty ? normalizedQuery : lastExecutedQuery
        guard !targetQuery.isEmpty else { return }
        if !normalizedQuery.isEmpty, query != normalizedQuery {
            query = normalizedQuery
        }
        executeSearch(query: targetQuery, sort: selectedSort, allowDirectRedirect: false)
    }

    public func searchTag(_ tag: String) {
        let cleaned = Self.normalizeQuery(tag)
        guard !cleaned.isEmpty else { return }
        query = cleaned
        submitSearch(allowDirectRedirect: false)
    }

    public func selectRecentQuery(_ recent: String) {
        let cleaned = Self.normalizeQuery(recent)
        guard !cleaned.isEmpty else { return }
        query = cleaned
        submitSearch(allowDirectRedirect: true)
    }

    public func recordDirectJumpQuery(albumId: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            recordRecentQuery(trimmed)
        } else if !albumId.isEmpty {
            recordRecentQuery("JM\(albumId)")
        }
    }

    public func retrySearch() {
        let targetQuery = !normalizedQuery.isEmpty ? normalizedQuery : lastExecutedQuery
        guard !targetQuery.isEmpty else { return }
        executeSearch(query: targetQuery, sort: selectedSort, allowDirectRedirect: false)
    }

    public func retrySearchAsync() async {
        let targetQuery = !normalizedQuery.isEmpty ? normalizedQuery : lastExecutedQuery
        guard !targetQuery.isEmpty else { return }
        executeSearch(query: targetQuery, sort: selectedSort, allowDirectRedirect: false)
        guard let activeTask = searchTask else { return }
        await withTaskCancellationHandler {
            await activeTask.value
        } onCancel: {
            activeTask.cancel()
        }
    }

    public func loadNextPageIfNeeded(currentItem: JMAlbumSummary) {
        guard hasMorePages,
              !isLoading,
              !isLoadingMore,
              paginationErrorMessage == nil,
              let index = items.firstIndex(where: { $0.id == currentItem.id }) else {
            return
        }

        let triggerThreshold = max(0, items.count - 4)
        guard index >= triggerThreshold else { return }
        loadNextPage()
    }

    public func retryLoadMore() {
        guard hasMorePages, !isLoading, !isLoadingMore else { return }
        paginationErrorMessage = nil
        loadNextPage()
    }

    public func consumePendingDirectRoute() -> JMRoute? {
        let route = pendingDirectRoute
        pendingDirectRoute = nil
        return route
    }

    public func removeRecentQuery(_ queryToRemove: String) {
        recentQueries.removeAll { $0 == queryToRemove }
        persistRecentQueries()
    }

    public func clearRecentQueries() {
        recentQueries.removeAll()
        userDefaults.removeObject(forKey: Self.recentQueriesDefaultsKey)
    }

    public func clearSearch() {
        cancelInFlightTasks()
        activeSearchGeneration &+= 1
        query = ""
        selectedTimeRange = .all
        selectedScope = .all
        excludedTags = []
        items = []
        total = 0
        currentPage = 1
        isLoading = false
        isLoadingMore = false
        errorMessage = nil
        paginationErrorMessage = nil
        hasSearched = false
        hasReachedEnd = false
        redirectedAlbum = nil
        redirectAid = nil
        pendingDirectRoute = nil
        lastExecutedQuery = ""
        lastExecutedTimeRange = .all
        lastExecutedScope = .all
        lastExecutedExcludedTags = []
    }

    // MARK: - Networking

    private func executeSearch(query searchQuery: String, sort: JMSortOrder, allowDirectRedirect: Bool) {
        cancelInFlightTasks()
        activeSearchGeneration &+= 1
        let generation = activeSearchGeneration

        let targetTimeRange = selectedTimeRange
        let targetScope = selectedScope
        let targetExcludedTags = excludedTags
        let effectiveQuery = Self.composeEffectiveQuery(baseQuery: searchQuery, excludedTags: targetExcludedTags)
        let targetMainTag = targetScope.rawValue

        lastExecutedQuery = searchQuery
        lastExecutedSort = sort
        lastExecutedTimeRange = targetTimeRange
        lastExecutedScope = targetScope
        lastExecutedExcludedTags = targetExcludedTags
        items = []
        total = 0
        currentPage = 1
        isLoading = true
        isLoadingMore = false
        errorMessage = nil
        paginationErrorMessage = nil
        hasReachedEnd = false
        redirectedAlbum = nil
        redirectAid = nil

        searchTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if generation == self.activeSearchGeneration {
                    self.isLoading = false
                }
            }
            do {
                let page = try await apiClient.search(
                    query: effectiveQuery,
                    page: 1,
                    orderBy: sort,
                    timeRange: targetTimeRange,
                    mainTag: targetMainTag
                )
                guard !Task.isCancelled, generation == activeSearchGeneration else { return }

                let resolvedItems = Self.resolveItems(from: page)
                self.items = resolvedItems
                self.total = max(page.total, resolvedItems.count)
                self.currentPage = max(1, page.page)
                self.redirectAid = page.redirectAid
                self.redirectedAlbum = page.redirectedAlbum
                self.hasSearched = true
                self.hasReachedEnd = resolvedItems.isEmpty || resolvedItems.count >= self.total

                if allowDirectRedirect,
                   targetTimeRange == .all,
                   targetScope == .all,
                   targetExcludedTags.isEmpty,
                   let redirectId = Self.resolvedRedirectAlbumId(from: page),
                   !redirectId.isEmpty {
                    self.pendingDirectRoute = .album(id: redirectId, summary: resolvedItems.first)
                }
            } catch {
                guard !Self.isCancellationError(error), generation == activeSearchGeneration else { return }
                self.items = []
                self.total = 0
                self.hasSearched = true
                self.errorMessage = error.localizedDescription
            }
        }
    }

    private func loadNextPage() {
        let baseQuery = lastExecutedQuery.isEmpty ? normalizedQuery : lastExecutedQuery
        guard !baseQuery.isEmpty else { return }

        let effectiveQuery = Self.composeEffectiveQuery(
            baseQuery: baseQuery,
            excludedTags: lastExecutedExcludedTags
        )
        let targetSort = lastExecutedSort
        let targetTimeRange = lastExecutedTimeRange
        let targetMainTag = lastExecutedScope.rawValue
        let nextPage = currentPage + 1
        let generation = activeSearchGeneration

        isLoadingMore = true
        paginationErrorMessage = nil

        loadMoreTask?.cancel()
        loadMoreTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if generation == self.activeSearchGeneration {
                    self.isLoadingMore = false
                }
            }
            do {
                let page = try await apiClient.search(
                    query: effectiveQuery,
                    page: nextPage,
                    orderBy: targetSort,
                    timeRange: targetTimeRange,
                    mainTag: targetMainTag
                )
                guard !Task.isCancelled, generation == activeSearchGeneration else { return }

                let existingIds = Set(self.items.map(\.id))
                let uniqueNewItems = Self.resolveItems(from: page).filter { !existingIds.contains($0.id) }

                self.items.append(contentsOf: uniqueNewItems)
                self.total = max(self.total, page.total, self.items.count)
                self.currentPage = max(nextPage, page.page)

                if uniqueNewItems.isEmpty || self.items.count >= self.total {
                    self.hasReachedEnd = true
                }
            } catch {
                guard !Self.isCancellationError(error), generation == activeSearchGeneration else { return }
                self.paginationErrorMessage = error.localizedDescription
            }
        }
    }

    private func cancelInFlightTasks() {
        searchTask?.cancel()
        searchTask = nil
        loadMoreTask?.cancel()
        loadMoreTask = nil
    }

    // MARK: - Recent Queries Persistence

    private func recordRecentQuery(_ term: String) {
        let cleaned = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }

        var updated = recentQueries.filter { $0.caseInsensitiveCompare(cleaned) != .orderedSame }
        updated.insert(cleaned, at: 0)
        if updated.count > Self.maxRecentQueries {
            updated = Array(updated.prefix(Self.maxRecentQueries))
        }
        recentQueries = updated
        persistRecentQueries()
    }

    private func persistRecentQueries() {
        userDefaults.set(recentQueries, forKey: Self.recentQueriesDefaultsKey)
    }

    private static func loadRecentQueries(from userDefaults: UserDefaults) -> [String] {
        let stored = userDefaults.stringArray(forKey: recentQueriesDefaultsKey) ?? []
        var seen = Set<String>()
        var result: [String] = []
        result.reserveCapacity(min(stored.count, maxRecentQueries))

        for raw in stored {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                result.append(trimmed)
                if result.count >= maxRecentQueries {
                    break
                }
            }
        }
        return result
    }

    // MARK: - Parsing & Helpers

    public static func normalizeQuery(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasPrefix("#") {
            text.removeFirst()
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text
    }

    public static func composeEffectiveQuery(baseQuery: String, excludedTags: [String]) -> String {
        let trimmedBase = normalizeQuery(baseQuery)
        let existingExcludedTokens = Set(
            trimmedBase
                .split(whereSeparator: { $0.isWhitespace })
                .compactMap { token -> String? in
                    guard token.hasPrefix("-"), token.count > 1 else { return nil }
                    let cleaned = normalizeExcludedTag(String(token))
                    return cleaned.isEmpty ? nil : cleaned.lowercased()
                }
        )

        var seenExcluded = existingExcludedTokens
        var suffixes: [String] = []
        for rawTag in excludedTags {
            for clean in tokenizeExcludedInput(rawTag) {
                let key = clean.lowercased()
                guard seenExcluded.insert(key).inserted else { continue }
                suffixes.append("-\(clean)")
            }
        }

        guard !suffixes.isEmpty else { return trimmedBase }
        if trimmedBase.isEmpty {
            return suffixes.joined(separator: " ")
        }
        return ([trimmedBase] + suffixes).joined(separator: " ")
    }

    private static func tokenizeExcludedInput(_ raw: String) -> [String] {
        let pieces = raw.split { char in
            char.isWhitespace || char == "," || char == "，" || char == "、"
        }
        var seen = Set<String>()
        var result: [String] = []
        for piece in pieces {
            let clean = normalizeExcludedTag(String(piece))
            guard !clean.isEmpty else { continue }
            let key = clean.lowercased()
            if seen.insert(key).inserted {
                result.append(clean)
            }
        }
        return result
    }

    private static func normalizeExcludedTag(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasPrefix("-") || text.hasPrefix("#") {
            text.removeFirst()
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text
    }

    public static func extractPureCarPlateId(from raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let digits: String
        if trimmed.lowercased().hasPrefix("jm") {
            digits = String(trimmed.dropFirst(2))
        } else {
            digits = trimmed
        }

        guard (1...9).contains(digits.count),
              digits.allSatisfy({ $0.isASCII && $0.isNumber }),
              let numericValue = Int(digits),
              numericValue > 0 else {
            return nil
        }
        return digits
    }

    private static func resolveItems(from page: JMSearchPage) -> [JMAlbumSummary] {
        var seenIds = Set<String>()
        var result: [JMAlbumSummary] = []
        result.reserveCapacity(page.items.count)

        for item in page.items where seenIds.insert(item.id).inserted {
            result.append(item)
        }

        if result.isEmpty, let redirected = page.redirectedAlbum {
            result.append(
                JMAlbumSummary(
                    id: redirected.id,
                    name: redirected.name,
                    author: redirected.primaryAuthor,
                    description: redirected.description,
                    image: "",
                    category: nil,
                    categorySub: nil,
                    tags: redirected.tags
                )
            )
        }

        return result
    }

    private static func resolvedRedirectAlbumId(from page: JMSearchPage) -> String? {
        if let detailId = page.redirectedAlbum?.id.trimmingCharacters(in: .whitespacesAndNewlines),
           !detailId.isEmpty {
            return detailId
        }
        if let aid = page.redirectAid?.trimmingCharacters(in: .whitespacesAndNewlines),
           !aid.isEmpty {
            return aid
        }
        return nil
    }

    private static func isCancellationError(_ error: Error) -> Bool {
        if error is CancellationError {
            return true
        }
        if let urlError = error as? URLError, urlError.code == .cancelled {
            return true
        }
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
    }
}
