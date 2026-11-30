import Observation
import SwiftUI

public enum JMDiscoveryMode: String, Hashable, Sendable {
    case ranking
    case categories

    public var navigationTitle: String {
        switch self {
        case .ranking:
            return "排行榜"
        case .categories:
            return "分类浏览"
        }
    }
}

// MARK: - Discovery ViewModel

@MainActor
@Observable
final class DiscoveryViewModel {
    static let rankingSortOptions: [JMSortOrder] = [
        .dailyRanking,
        .weeklyRanking,
        .monthlyRanking,
        .likes,
        .latest
    ]

    static let categorySortOptions: [JMSortOrder] = [
        .latest,
        .views,
        .likes,
        .pictures,
        .dailyRanking,
        .weeklyRanking,
        .monthlyRanking
    ]

    let mode: JMDiscoveryMode

    var selectedSort: JMSortOrder
    var selectedCategorySlug: String = "0"
    var selectedBlockIndex: Int = 0
    var isTagBlocksExpanded: Bool = true

    private(set) var categories: [JMCategoryItem] = []
    private(set) var blocks: [JMCategoryBlock] = []
    private(set) var isLoadingCategories: Bool = false
    private(set) var categoriesErrorMessage: String?

    private(set) var items: [JMAlbumSummary] = []
    private(set) var total: Int = 0
    private(set) var currentPage: Int = 1
    private(set) var isLoading: Bool = false
    private(set) var isLoadingMore: Bool = false
    private(set) var errorMessage: String?
    private(set) var paginationErrorMessage: String?
    private(set) var hasLoadedOnce: Bool = false
    private(set) var hasReachedEnd: Bool = false

    private let apiClient: JMApiClient
    private var categoriesTask: Task<Void, Never>?
    private var listTask: Task<Void, Never>?
    private var loadMoreTask: Task<Void, Never>?
    private var categoriesGeneration: UInt64 = 0
    private var activeGeneration: UInt64 = 0
    private var lastExecutedSlug: String = "0"
    private var lastExecutedSort: JMSortOrder

    init(mode: JMDiscoveryMode, apiClient: JMApiClient = .shared) {
        self.mode = mode
        let defaultSort: JMSortOrder = (mode == .ranking) ? .dailyRanking : .latest
        self.selectedSort = defaultSort
        self.lastExecutedSort = defaultSort
        self.apiClient = apiClient
    }

    var allCategoryChips: [JMCategoryItem] {
        var chips: [JMCategoryItem] = [
            JMCategoryItem(id: "0", name: "全部", slug: "0", totalAlbums: 0)
        ]
        var seenSlugs: Set<String> = ["0"]
        for category in categories {
            let slug = category.slug.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !slug.isEmpty, seenSlugs.insert(slug).inserted else { continue }
            chips.append(category)
        }
        return chips
    }

    var activeBlock: JMCategoryBlock? {
        guard !blocks.isEmpty else { return nil }
        let safeIndex = min(max(0, selectedBlockIndex), blocks.count - 1)
        return blocks[safeIndex]
    }

    var hasMorePages: Bool {
        hasLoadedOnce && !hasReachedEnd && !items.isEmpty && (total <= 0 || items.count < total)
    }

    func loadInitialIfNeeded() {
        if mode == .categories && categories.isEmpty && !isLoadingCategories {
            loadCategories()
        }
        if !hasLoadedOnce && !isLoading {
            reloadList()
        }
    }

    func refreshAll() async {
        if mode == .categories && categories.isEmpty {
            await performCategoriesFetch()
        }
        await performInitialListFetch()
    }

    func loadCategories() {
        categoriesTask?.cancel()
        categoriesTask = Task { [weak self] in
            await self?.performCategoriesFetch()
        }
    }

    func selectSort(_ sort: JMSortOrder) {
        let sortChanged = selectedSort != sort
        guard sortChanged || errorMessage != nil else { return }
        selectedSort = sort
        reloadList(clearExisting: sortChanged)
    }

    func selectCategory(slug: String) {
        let normalized = slug.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = normalized.isEmpty ? "0" : normalized
        let categoryChanged = selectedCategorySlug != target
        guard categoryChanged || errorMessage != nil else { return }
        selectedCategorySlug = target
        reloadList(clearExisting: categoryChanged)
    }

    func reloadList(clearExisting: Bool = false) {
        listTask?.cancel()
        loadMoreTask?.cancel()
        loadMoreTask = nil
        isLoadingMore = false
        if clearExisting {
            resetListStateForFilterSwitch()
        }
        listTask = Task { [weak self] in
            await self?.performInitialListFetch(clearExisting: clearExisting)
        }
    }

    func dismissError() {
        errorMessage = nil
    }

    func loadNextPageIfNeeded(currentItem: JMAlbumSummary) {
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

    func retryLoadMore() {
        guard hasMorePages, !isLoading, !isLoadingMore else { return }
        paginationErrorMessage = nil
        loadNextPage()
    }

    func cancelTasks() {
        categoriesGeneration &+= 1
        activeGeneration &+= 1
        categoriesTask?.cancel()
        categoriesTask = nil
        listTask?.cancel()
        listTask = nil
        loadMoreTask?.cancel()
        loadMoreTask = nil
        isLoadingCategories = false
        isLoading = false
        isLoadingMore = false
    }

    // MARK: - Private Networking

    private func resetListStateForFilterSwitch() {
        items = []
        total = 0
        currentPage = 1
        hasLoadedOnce = false
        hasReachedEnd = false
        errorMessage = nil
        paginationErrorMessage = nil
    }

    private func performCategoriesFetch() async {
        categoriesGeneration &+= 1
        let generation = categoriesGeneration
        isLoadingCategories = true
        categoriesErrorMessage = nil
        defer {
            if generation == categoriesGeneration {
                isLoadingCategories = false
            }
        }
        do {
            let response = try await apiClient.fetchCategories()
            guard !Task.isCancelled, generation == categoriesGeneration else { return }
            categories = response.categories
            blocks = response.blocks.filter { !$0.tags.isEmpty }
            if selectedBlockIndex >= blocks.count {
                selectedBlockIndex = 0
            }
        } catch {
            guard !Self.isCancellationError(error), generation == categoriesGeneration else { return }
            categoriesErrorMessage = error.localizedDescription
        }
    }

    private func performInitialListFetch(clearExisting: Bool = false) async {
        activeGeneration &+= 1
        let generation = activeGeneration
        let targetSlug = (mode == .ranking) ? "0" : selectedCategorySlug
        let targetSort = selectedSort

        if clearExisting {
            resetListStateForFilterSwitch()
        }
        lastExecutedSlug = targetSlug
        lastExecutedSort = targetSort
        isLoading = true
        isLoadingMore = false
        errorMessage = nil
        paginationErrorMessage = nil
        hasReachedEnd = false

        defer {
            if generation == activeGeneration {
                isLoading = false
            }
        }

        do {
            let page = try await apiClient.fetchCategoryFilter(
                categorySlug: targetSlug,
                orderBy: targetSort,
                page: 1
            )
            guard !Task.isCancelled, generation == activeGeneration else { return }

            let deduped = Self.deduplicate(page.items)
            items = deduped
            total = page.total > 0 ? max(page.total, deduped.count) : 0
            currentPage = max(1, page.page)
            hasLoadedOnce = true
            hasReachedEnd = deduped.isEmpty || (total > 0 && deduped.count >= total)
        } catch {
            guard !Self.isCancellationError(error), generation == activeGeneration else { return }
            if !hasLoadedOnce || items.isEmpty {
                items = []
                total = 0
            }
            hasLoadedOnce = true
            errorMessage = error.localizedDescription
        }
    }

    private func loadNextPage() {
        let generation = activeGeneration
        let nextPage = currentPage + 1
        let targetSlug = lastExecutedSlug
        let targetSort = lastExecutedSort

        isLoadingMore = true
        paginationErrorMessage = nil

        loadMoreTask?.cancel()
        loadMoreTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if generation == self.activeGeneration {
                    self.isLoadingMore = false
                }
            }
            do {
                let page = try await apiClient.fetchCategoryFilter(
                    categorySlug: targetSlug,
                    orderBy: targetSort,
                    page: nextPage
                )
                guard !Task.isCancelled, generation == activeGeneration else { return }

                let existingIds = Set(items.map(\.id))
                let uniqueNewItems = Self.deduplicate(page.items).filter { !existingIds.contains($0.id) }
                items.append(contentsOf: uniqueNewItems)
                if page.total > 0 {
                    total = max(total, page.total, items.count)
                }
                currentPage = max(nextPage, page.page)

                if uniqueNewItems.isEmpty || (total > 0 && items.count >= total) {
                    hasReachedEnd = true
                }
            } catch {
                guard !Self.isCancellationError(error), generation == activeGeneration else { return }
                paginationErrorMessage = error.localizedDescription
            }
        }
    }

    private static func deduplicate(_ list: [JMAlbumSummary]) -> [JMAlbumSummary] {
        var seen = Set<String>()
        var result: [JMAlbumSummary] = []
        result.reserveCapacity(list.count)
        for item in list where seen.insert(item.id).inserted {
            result.append(item)
        }
        return result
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

// MARK: - DiscoveryView

@MainActor
public struct DiscoveryView: View {
    public let appState: AppState
    public let mode: JMDiscoveryMode

    @State private var viewModel: DiscoveryViewModel

    private let gridColumns: [GridItem] = [
        GridItem(.flexible(), spacing: 12, alignment: .top),
        GridItem(.flexible(), spacing: 12, alignment: .top)
    ]

    public init(appState: AppState, mode: JMDiscoveryMode) {
        self.appState = appState
        self.mode = mode
        _viewModel = State(initialValue: DiscoveryViewModel(mode: mode))
    }

    public var body: some View {
        VStack(spacing: 0) {
            if mode == .ranking {
                rankingSortBar
            } else {
                categoryChipsBar
                categorySortBar
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if mode == .categories {
                        themeTagBlocksSection
                    }
                    contentBody
                }
                .padding(.top, 10)
                .padding(.bottom, 28)
            }
            .refreshable {
                await viewModel.refreshAll()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(JMDesignTokens.surface)
        .navigationTitle(mode.navigationTitle)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            viewModel.loadInitialIfNeeded()
        }
        .onDisappear {
            viewModel.cancelTasks()
        }
    }

    // MARK: - Ranking Bar

    private var rankingSortBar: some View {
        VStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(DiscoveryViewModel.rankingSortOptions, id: \.self) { sort in
                        let isSelected = viewModel.selectedSort == sort
                        Button {
                            if viewModel.selectedSort != sort {
                                JMHaptics.selection()
                            }
                            viewModel.selectSort(sort)
                        } label: {
                            Text(sort.displayTitle)
                                .font(.subheadline.weight(isSelected ? .semibold : .regular))
                                .foregroundStyle(isSelected ? Color.white : Color.primary)
                                .padding(.horizontal, 13)
                                .padding(.vertical, 7)
                                .background(
                                    isSelected ? JMDesignTokens.accent : JMDesignTokens.secondarySurface,
                                    in: Capsule(style: .continuous)
                                )
                                .overlay(
                                    Capsule(style: .continuous)
                                        .strokeBorder(
                                            isSelected ? JMDesignTokens.accent : JMDesignTokens.hairlineColor,
                                            lineWidth: JMDesignTokens.hairlineWidth
                                        )
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }

            Rectangle()
                .fill(JMDesignTokens.hairlineColor)
                .frame(height: JMDesignTokens.hairlineWidth)
        }
        .background(JMDesignTokens.surface)
    }

    // MARK: - Category Chips & Sort Bar

    private var categoryChipsBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(viewModel.allCategoryChips) { category in
                    let isSelected = viewModel.selectedCategorySlug == category.slug
                    Button {
                        if viewModel.selectedCategorySlug != category.slug {
                            JMHaptics.selection()
                        }
                        viewModel.selectCategory(slug: category.slug)
                    } label: {
                        HStack(spacing: 4) {
                            Text(category.name)
                                .font(.subheadline.weight(isSelected ? .semibold : .regular))
                            if category.totalAlbums > 0 {
                                Text("\(category.totalAlbums)")
                                    .font(.caption2)
                                    .monospacedDigit()
                                    .foregroundStyle(isSelected ? Color.white.opacity(0.85) : Color.secondary)
                            }
                        }
                        .foregroundStyle(isSelected ? Color.white : Color.primary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(
                            isSelected ? JMDesignTokens.accent : JMDesignTokens.secondarySurface,
                            in: Capsule(style: .continuous)
                        )
                        .overlay(
                            Capsule(style: .continuous)
                                .strokeBorder(
                                    isSelected ? JMDesignTokens.accent : JMDesignTokens.hairlineColor,
                                    lineWidth: JMDesignTokens.hairlineWidth
                                )
                        )
                    }
                    .buttonStyle(.plain)
                }

                if viewModel.isLoadingCategories {
                    ProgressView()
                        .controlSize(.small)
                        .padding(.leading, 4)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 4)
        }
        .background(JMDesignTokens.surface)
    }

    private var categorySortBar: some View {
        VStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(DiscoveryViewModel.categorySortOptions, id: \.self) { sort in
                        let isSelected = viewModel.selectedSort == sort
                        Button {
                            if viewModel.selectedSort != sort {
                                JMHaptics.selection()
                            }
                            viewModel.selectSort(sort)
                        } label: {
                            Text(sort.displayTitle)
                                .font(.caption.weight(isSelected ? .semibold : .medium))
                                .foregroundStyle(isSelected ? JMDesignTokens.accent : Color.secondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(
                                    isSelected
                                    ? JMDesignTokens.accent.opacity(0.14)
                                    : Color.clear,
                                    in: Capsule(style: .continuous)
                                )
                                .overlay(
                                    Capsule(style: .continuous)
                                        .strokeBorder(
                                            isSelected ? JMDesignTokens.accent.opacity(0.45) : JMDesignTokens.hairlineColor,
                                            lineWidth: JMDesignTokens.hairlineWidth
                                        )
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
            }

            Rectangle()
                .fill(JMDesignTokens.hairlineColor)
                .frame(height: JMDesignTokens.hairlineWidth)
        }
        .background(JMDesignTokens.surface)
    }

    // MARK: - Theme Tag Blocks

    @ViewBuilder
    private var themeTagBlocksSection: some View {
        if let categoriesError = viewModel.categoriesErrorMessage, viewModel.blocks.isEmpty {
            HStack(spacing: 10) {
                Image(systemName: "tag.slash")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Text("主题标签加载失败：\(categoriesError)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Spacer(minLength: 4)
                Button("重试") {
                    viewModel.loadCategories()
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(JMDesignTokens.accent)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(
                JMDesignTokens.secondarySurface,
                in: RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                    .strokeBorder(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
            )
            .padding(.horizontal, 16)
        } else if !viewModel.blocks.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Label("主题标签", systemImage: "tag.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)

                    Spacer()

                    Button {
                        withAnimation(.snappy(duration: 0.2)) {
                            viewModel.isTagBlocksExpanded.toggle()
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Text(viewModel.isTagBlocksExpanded ? "收起" : "展开")
                            Image(systemName: viewModel.isTagBlocksExpanded ? "chevron.up" : "chevron.down")
                                .font(.caption2.weight(.semibold))
                        }
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }

                if viewModel.isTagBlocksExpanded {
                    if viewModel.blocks.count > 1 {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(Array(viewModel.blocks.enumerated()), id: \.element.id) { index, block in
                                    let isSelected = viewModel.selectedBlockIndex == index
                                    Button {
                                        if viewModel.selectedBlockIndex != index {
                                            JMHaptics.selection()
                                        }
                                        viewModel.selectedBlockIndex = index
                                    } label: {
                                        Text(block.title.isEmpty ? "标签 \(index + 1)" : block.title)
                                            .font(.caption.weight(isSelected ? .semibold : .regular))
                                            .foregroundStyle(isSelected ? JMDesignTokens.accent : .secondary)
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 5)
                                            .background(
                                                isSelected ? JMDesignTokens.accent.opacity(0.14) : JMDesignTokens.surface,
                                                in: Capsule(style: .continuous)
                                            )
                                            .overlay(
                                                Capsule(style: .continuous)
                                                    .strokeBorder(
                                                        isSelected ? JMDesignTokens.accent.opacity(0.45) : JMDesignTokens.hairlineColor,
                                                        lineWidth: JMDesignTokens.hairlineWidth
                                                    )
                                            )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    } else if let title = viewModel.activeBlock?.title, !title.isEmpty {
                        Text(title)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                    }

                    if let activeBlock = viewModel.activeBlock {
                        JMFlowLayout(horizontalSpacing: 8, verticalSpacing: 8) {
                            ForEach(activeBlock.tags, id: \.self) { tag in
                                Button {
                                    appState.openHomeSearch(query: tag, sort: .latest)
                                } label: {
                                    Text("#\(tag)")
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .background(
                                            JMDesignTokens.surface,
                                            in: RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                                        )
                                        .overlay(
                                            RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                                                .strokeBorder(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .padding(12)
            .background(
                JMDesignTokens.secondarySurface,
                in: RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                    .strokeBorder(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
            )
            .padding(.horizontal, 16)
        }
    }

    // MARK: - Grid & States

    @ViewBuilder
    private var contentBody: some View {
        if viewModel.isLoading && viewModel.items.isEmpty {
            JMAlbumGridSkeletonView()
        } else if let errorMessage = viewModel.errorMessage, viewModel.items.isEmpty {
            VStack(spacing: 14) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 32, weight: .medium))
                    .foregroundStyle(JMDesignTokens.accent)

                Text("加载失败")
                    .font(.headline)

                Text(errorMessage)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)

                Button {
                    viewModel.reloadList()
                } label: {
                    Label("重试", systemImage: "arrow.clockwise")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 9)
                        .background(JMDesignTokens.accent, in: Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 52)
            .padding(.horizontal, 16)
        } else if viewModel.items.isEmpty {
            ContentUnavailableView {
                Label("暂无作品", systemImage: "books.vertical")
            } description: {
                Text("尝试切换其他分类或排序方式")
            }
            .padding(.vertical, 40)
        } else {
            VStack(alignment: .leading, spacing: 12) {
                if let errorMessage = viewModel.errorMessage {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.circle")
                            .foregroundStyle(JMDesignTokens.accent)
                        Text("刷新失败：\(errorMessage)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                        Spacer(minLength: 4)
                        Button("重试") {
                            viewModel.reloadList()
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(JMDesignTokens.accent)
                        Button {
                            viewModel.dismissError()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(10)
                    .background(
                        JMDesignTokens.accent.opacity(0.06),
                        in: RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                            .strokeBorder(JMDesignTokens.accent.opacity(0.3), lineWidth: JMDesignTokens.hairlineWidth)
                    )
                    .padding(.horizontal, 16)
                }

                HStack(alignment: .firstTextBaseline) {
                    Text(mode == .ranking ? "\(viewModel.selectedSort.displayTitle)推荐" : "作品列表")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)

                    Spacer()

                    if viewModel.total > 0 {
                        Text("共 \(viewModel.total) 部作品")
                            .font(.caption.weight(.medium))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    } else {
                        Text("已加载 \(viewModel.items.count) 部")
                            .font(.caption.weight(.medium))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 16)

                LazyVGrid(columns: gridColumns, spacing: 14) {
                    ForEach(viewModel.items) { album in
                        Button {
                            appState.navigate(to: .album(id: album.id, summary: album))
                        } label: {
                            JMAlbumCardView(album: album)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .onAppear {
                            viewModel.loadNextPageIfNeeded(currentItem: album)
                        }
                    }
                }
                .padding(.horizontal, 16)

                paginationFooter
            }
        }
    }

    @ViewBuilder
    private var paginationFooter: some View {
        if viewModel.isLoadingMore {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                    .tint(JMDesignTokens.accent)
                Text("正在加载第 \(viewModel.currentPage + 1) 页...")
                    .font(.footnote)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
        } else if let paginationError = viewModel.paginationErrorMessage {
            VStack(spacing: 8) {
                Text("加载下一页失败：\(paginationError)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                Button {
                    viewModel.retryLoadMore()
                } label: {
                    Label("重试加载", systemImage: "arrow.clockwise")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(JMDesignTokens.accent)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .overlay(
                            Capsule(style: .continuous)
                                .strokeBorder(JMDesignTokens.accent.opacity(0.6), lineWidth: JMDesignTokens.hairlineWidth)
                        )
                }
                .buttonStyle(.plain)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .padding(.horizontal, 16)
        } else if !viewModel.hasMorePages {
            Text("已显示全部 \(viewModel.items.count) 部作品")
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
        }
    }
}

// MARK: - RandomRecommendSheetView

@MainActor
public struct RandomRecommendSheetView: View {
    public let appState: AppState
    public let onSelectAlbum: (@MainActor (JMAlbumSummary) -> Void)?

    @Environment(\.dismiss) private var dismiss

    @State private var batch: [JMAlbumSummary] = []
    @State private var currentIndex: Int = 0
    @State private var isLoading: Bool = false
    @State private var errorMessage: String?

    public init(
        appState: AppState,
        onSelectAlbum: (@MainActor (JMAlbumSummary) -> Void)? = nil
    ) {
        self.appState = appState
        self.onSelectAlbum = onSelectAlbum
    }

    private var currentItem: JMAlbumSummary? {
        guard currentIndex >= 0, currentIndex < batch.count else { return nil }
        return batch[currentIndex]
    }

    public var body: some View {
        NavigationStack {
            Group {
                if isLoading && currentItem == nil {
                    VStack(spacing: 14) {
                        ProgressView()
                            .tint(JMDesignTokens.accent)
                        Text("正在为你抽取随机作品...")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let errorMessage, currentItem == nil {
                    VStack(spacing: 14) {
                        Image(systemName: "dice")
                            .font(.system(size: 36, weight: .medium))
                            .foregroundStyle(JMDesignTokens.accent)

                        Text("随机推荐获取失败")
                            .font(.headline)

                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)

                        Button {
                            Task {
                                await fetchFreshBatch(avoidId: nil)
                            }
                        } label: {
                            Label("重试", systemImage: "arrow.clockwise")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 18)
                                .padding(.vertical, 9)
                                .background(JMDesignTokens.accent, in: Capsule(style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let item = currentItem {
                    ScrollView {
                        VStack(spacing: 12) {
                            if let errorMessage {
                                HStack(spacing: 8) {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .font(.caption)
                                        .foregroundStyle(JMDesignTokens.accent)
                                    Text("刷新失败：\(errorMessage)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                    Spacer(minLength: 4)
                                    Button("重试") {
                                        Task {
                                            await fetchFreshBatch(avoidId: item.id)
                                        }
                                    }
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(JMDesignTokens.accent)
                                    .disabled(isLoading)
                                    Button {
                                        self.errorMessage = nil
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                }
                                .padding(10)
                                .background(
                                    JMDesignTokens.accent.opacity(0.08),
                                    in: RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                                        .strokeBorder(JMDesignTokens.accent.opacity(0.32), lineWidth: JMDesignTokens.hairlineWidth)
                                )
                            }

                            pickCard(for: item)
                        }
                        .padding(.horizontal, 20)
                        .padding(.top, 12)
                        .padding(.bottom, 16)
                    }
                    .scrollIndicators(.hidden)
                } else {
                    ContentUnavailableView {
                        Label("暂无随机推荐", systemImage: "dice")
                    } description: {
                        Text("点击下方按钮重新抽取")
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(JMDesignTokens.surface)
            .navigationTitle("随机一本")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") {
                        dismiss()
                    }
                    .foregroundStyle(.secondary)
                }
            }
            .safeAreaInset(edge: .bottom) {
                actionBar
            }
            .task {
                if batch.isEmpty {
                    await fetchFreshBatch(avoidId: nil)
                }
            }
        }
    }

    private func pickCard(for item: JMAlbumSummary) -> some View {
        VStack(spacing: 14) {
            ZStack(alignment: .topLeading) {
                JMCoverImageView(albumId: item.id, contentMode: .fill)
                    .frame(maxWidth: 210)
                    .clipShape(RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius + 4, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius + 4, style: .continuous)
                            .strokeBorder(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
                    )
                    .shadow(color: .black.opacity(0.12), radius: 12, x: 0, y: 6)

                Text("JM\(item.id)")
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        Color.black.opacity(0.76),
                        in: RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                    )
                    .padding(8)
            }

            VStack(spacing: 8) {
                Text(item.name.isEmpty ? "JM\(item.id)" : item.name)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.center)
                    .lineLimit(3)

                HStack(spacing: 8) {
                    let cleanAuthor = item.author.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleanAuthor.isEmpty && cleanAuthor != JMConstants.defaultAuthor {
                        Label(cleanAuthor, systemImage: "person.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    let categoryLabel = [item.category?.title, item.categorySub?.title]
                        .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                        .joined(separator: " · ")

                    if !categoryLabel.isEmpty {
                        Text(categoryLabel)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(JMDesignTokens.accent)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                JMDesignTokens.accent.opacity(0.12),
                                in: Capsule(style: .continuous)
                            )
                    }
                }

                let previewTags = Array(item.tags.filter { !$0.isEmpty }.prefix(4))
                if !previewTags.isEmpty {
                    JMFlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                        ForEach(previewTags, id: \.self) { tag in
                            Text(tag)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(
                                    JMDesignTokens.secondarySurface,
                                    in: RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                                        .strokeBorder(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
                                )
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity)
        }
        .padding(16)
        .frame(maxWidth: .infinity)
        .background(
            JMDesignTokens.cardBackground,
            in: RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius + 4, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius + 4, style: .continuous)
                .strokeBorder(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
        )
    }

    private var actionBar: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(JMDesignTokens.hairlineColor)
                .frame(height: JMDesignTokens.hairlineWidth)

            HStack(spacing: 12) {
                Button {
                    JMHaptics.lightImpact()
                    showNextOrRefill()
                } label: {
                    HStack(spacing: 6) {
                        if isLoading {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "dice")
                                .font(.subheadline.weight(.semibold))
                        }
                        Text("换一本")
                            .font(.subheadline.weight(.semibold))
                    }
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(
                        JMDesignTokens.secondarySurface,
                        in: Capsule(style: .continuous)
                    )
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
                    )
                }
                .buttonStyle(.plain)
                .disabled(isLoading)

                Button {
                    guard let item = currentItem else { return }
                    if let onSelectAlbum {
                        onSelectAlbum(item)
                    } else {
                        dismiss()
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(180))
                            appState.navigate(to: .album(id: item.id, summary: item))
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text("查看详情")
                            .font(.subheadline.weight(.semibold))
                        Image(systemName: "arrow.right")
                            .font(.caption.weight(.bold))
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(
                        currentItem == nil ? JMDesignTokens.accent.opacity(0.45) : JMDesignTokens.accent,
                        in: Capsule(style: .continuous)
                    )
                }
                .buttonStyle(.plain)
                .disabled(currentItem == nil)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background(JMDesignTokens.surface)
        }
    }

    private func showNextOrRefill() {
        let previousId = currentItem?.id
        if currentIndex + 1 < batch.count {
            errorMessage = nil
            withAnimation(.snappy(duration: 0.2)) {
                currentIndex += 1
            }
            return
        }
        Task {
            await fetchFreshBatch(avoidId: previousId)
        }
    }

    private func fetchFreshBatch(avoidId: String?) async {
        guard !isLoading else { return }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            let fetched = try await JMApiClient.shared.fetchRandomRecommend()
            guard !Task.isCancelled else { return }
            var seen = Set<String>()
            var unique = fetched.filter { seen.insert($0.id).inserted }
            if let avoidId, unique.count > 1, unique.first?.id == avoidId {
                let first = unique.removeFirst()
                unique.append(first)
            }
            if unique.isEmpty {
                errorMessage = "未获取到随机推荐作品"
            } else {
                batch = unique
                currentIndex = 0
            }
        } catch {
            guard !(error is CancellationError) else { return }
            errorMessage = error.localizedDescription
        }
    }
}
