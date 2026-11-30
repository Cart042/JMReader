import SwiftUI

@MainActor
public struct HomeView: View {
    public let appState: AppState

    @State private var viewModel = SearchViewModel()
    @FocusState private var isSearchFocused: Bool
    @State private var isRandomRecommendPresented: Bool = false
    @State private var pendingRandomAlbum: JMAlbumSummary? = nil
    @State private var isExcludeTagAlertPresented: Bool = false
    @State private var excludeTagInput: String = ""

    private let gridColumns: [GridItem] = [
        GridItem(.flexible(), spacing: 12, alignment: .top),
        GridItem(.flexible(), spacing: 12, alignment: .top)
    ]

    public init(appState: AppState) {
        self.appState = appState
    }

    private var isShowingActiveSearchState: Bool {
        viewModel.hasSearched || viewModel.isLoading || viewModel.errorMessage != nil
    }

    public var body: some View {
        Group {
            if isShowingActiveSearchState {
                activeSearchContent
            } else {
                idleSearchContent
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(JMDesignTokens.surface)
        .onAppear {
            if appState.pendingHomeSearchRequest == nil {
                appState.isHomeShowingSearchResults = isShowingActiveSearchState
            }
        }
        .onChange(of: appState.selectedRootTab) { _, newTab in
            if newTab != .home {
                isSearchFocused = false
            } else if appState.pendingHomeSearchRequest == nil {
                appState.isHomeShowingSearchResults = isShowingActiveSearchState
            }
        }
        .onChange(of: isShowingActiveSearchState, initial: true) { _, isActive in
            if isActive || appState.pendingHomeSearchRequest == nil {
                appState.isHomeShowingSearchResults = isActive
            }
        }
        .onChange(of: viewModel.pendingDirectRoute) { _, route in
            guard route != nil, let resolvedRoute = viewModel.consumePendingDirectRoute() else {
                return
            }
            isSearchFocused = false
            appState.navigate(to: resolvedRoute)
        }
        .onChange(of: appState.pendingHomeSearchRequest, initial: true) { _, request in
            guard request != nil, let resolvedRequest = appState.consumePendingHomeSearchRequest() else {
                return
            }
            isSearchFocused = false
            viewModel.applyExternalSearch(
                query: resolvedRequest.query,
                sort: resolvedRequest.sort,
                allowDirectRedirect: resolvedRequest.allowDirectRedirect
            )
            appState.isHomeShowingSearchResults = isShowingActiveSearchState
        }
        .sheet(isPresented: $isRandomRecommendPresented, onDismiss: {
            if let album = pendingRandomAlbum {
                pendingRandomAlbum = nil
                appState.navigate(to: .album(id: album.id, summary: album))
            }
        }) {
            RandomRecommendSheetView(appState: appState) { selectedAlbum in
                pendingRandomAlbum = selectedAlbum
                isRandomRecommendPresented = false
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .alert("排除标签 / 关键词", isPresented: $isExcludeTagAlertPresented) {
            TextField("输入要排除的标签（如 NTR）", text: $excludeTagInput)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            Button("取消", role: .cancel) {
                excludeTagInput = ""
            }
            Button("添加排除") {
                let trimmed = excludeTagInput.trimmingCharacters(in: .whitespacesAndNewlines)
                excludeTagInput = ""
                if !trimmed.isEmpty {
                    viewModel.addExcludedTag(trimmed)
                }
            }
        } message: {
            Text("搜索结果将自动排除包含该标签或关键词的作品")
        }
    }

    // MARK: - Idle Centered Search Experience

    private var idleSearchContent: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    Spacer(minLength: 16)

                    VStack(spacing: 20) {
                        brandHeaderSection
                        centeredSearchBox
                        discoveryQuickPillsRow

                        if let albumId = viewModel.detectedDirectAlbumId {
                            directJumpQuickButton(albumId: albumId)
                        }

                        recentQueriesSection
                    }
                    .frame(maxWidth: 560)
                    .padding(.horizontal, 20)

                    Spacer(minLength: 16)
                }
                .padding(.bottom, 92)
                .frame(maxWidth: .infinity, minHeight: proxy.size.height)
            }
            .scrollDismissesKeyboard(.interactively)
            .scrollIndicators(.hidden)
        }
    }

    private var brandHeaderSection: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "books.vertical.fill")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(JMDesignTokens.accent)

                Text("JMComic")
                    .font(.system(size: 32, weight: .bold, design: .rounded))
                    .foregroundStyle(.primary)
            }

            Text("搜索作品标题、作者、标签或 JM 车牌号")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.bottom, 4)
    }

    private var centeredSearchBox: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.body.weight(.semibold))
                .foregroundStyle(JMDesignTokens.accent)

            TextField("关键词、作者、标签或 JM123456", text: $viewModel.query)
                .font(.body)
                .submitLabel(.search)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .focused($isSearchFocused)
                .onSubmit {
                    submitFromHome()
                }

            if !viewModel.query.isEmpty {
                Button {
                    viewModel.query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.subheadline)
                        .foregroundStyle(.tertiary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清空输入")
            }

            Button {
                submitFromHome()
            } label: {
                Text("搜索")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(JMDesignTokens.accent, in: Capsule(style: .continuous))
            }
            .buttonStyle(.plain)
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .padding(.vertical, 6)
        .background(
            JMDesignTokens.secondarySurface,
            in: Capsule(style: .continuous)
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(
                    isSearchFocused ? JMDesignTokens.accent.opacity(0.65) : JMDesignTokens.hairlineColor,
                    lineWidth: JMDesignTokens.hairlineWidth
                )
        )
        .shadow(color: .black.opacity(0.05), radius: 10, x: 0, y: 4)
    }

    private var discoveryQuickPillsRow: some View {
        HStack(spacing: 10) {
            discoveryQuickPill(title: "排行", systemImage: "flame.fill") {
                isSearchFocused = false
                appState.navigate(to: .discovery(.ranking))
            }

            discoveryQuickPill(title: "分类", systemImage: "square.grid.2x2") {
                isSearchFocused = false
                appState.navigate(to: .discovery(.categories))
            }

            discoveryQuickPill(title: "随机一本", systemImage: "dice") {
                isSearchFocused = false
                isRandomRecommendPresented = true
            }
        }
    }

    private func discoveryQuickPill(
        title: String,
        systemImage: String,
        action: @escaping @MainActor () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(JMDesignTokens.accent)
                Text(title)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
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
    }

    private func directJumpQuickButton(albumId: String) -> some View {
        Button {
            isSearchFocused = false
            viewModel.recordDirectJumpQuery(albumId: albumId)
            appState.navigate(to: .album(id: albumId, summary: nil))
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "arrow.up.right.circle.fill")
                    .font(.subheadline)
                Text("直达作品 JM\(albumId)")
                    .font(.subheadline.weight(.semibold))
                    .monospacedDigit()
            }
            .foregroundStyle(JMDesignTokens.accent)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(
                JMDesignTokens.accent.opacity(0.12),
                in: Capsule(style: .continuous)
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(JMDesignTokens.accent.opacity(0.35), lineWidth: JMDesignTokens.hairlineWidth)
            )
        }
        .buttonStyle(.plain)
        .transition(.opacity.combined(with: .scale(scale: 0.96)))
    }

    private var recentQueriesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center) {
                Label("最近搜索", systemImage: "clock.arrow.circlepath")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)

                Spacer()

                if !viewModel.recentQueries.isEmpty {
                    Button {
                        withAnimation(.snappy(duration: 0.2)) {
                            viewModel.clearRecentQueries()
                        }
                    } label: {
                        Text("清空")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清空搜索记录")
                }
            }

            if viewModel.recentQueries.isEmpty {
                Text("暂无搜索记录")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 2)
            } else {
                JMFlowLayout(horizontalSpacing: 8, verticalSpacing: 8) {
                    ForEach(viewModel.recentQueries, id: \.self) { item in
                        recentQueryPill(item)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func recentQueryPill(_ item: String) -> some View {
        HStack(spacing: 2) {
            Button {
                isSearchFocused = false
                viewModel.selectRecentQuery(item)
            } label: {
                Text(item)
                    .font(.footnote)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .padding(.leading, 11)
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                withAnimation(.snappy(duration: 0.2)) {
                    viewModel.removeRecentQuery(item)
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("删除搜索记录 \(item)")
        }
        .padding(.trailing, 3)
        .background(
            JMDesignTokens.secondarySurface,
            in: Capsule(style: .continuous)
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
        )
    }

    // MARK: - Active Search & Results State

    private var activeSearchContent: some View {
        VStack(spacing: 0) {
            dockedSearchBar
            sortSelectorBar

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if let albumId = viewModel.detectedDirectAlbumId {
                        HStack {
                            directJumpQuickButton(albumId: albumId)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 4)
                    }

                    activeResultsBody
                }
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .scrollDismissesKeyboard(.interactively)
            .refreshable {
                await viewModel.retrySearchAsync()
            }
        }
    }

    private var dockedSearchBar: some View {
        HStack(spacing: 8) {
            Button {
                returnToSearchHome()
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "chevron.left")
                        .font(.subheadline.weight(.semibold))
                    Text("返回")
                        .font(.subheadline.weight(.medium))
                }
                .foregroundStyle(JMDesignTokens.accent)
                .padding(.vertical, 6)
                .padding(.trailing, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("返回搜索主页")

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(JMDesignTokens.accent)

                TextField("关键词、标签或 JM123456", text: $viewModel.query)
                    .font(.subheadline)
                    .submitLabel(.search)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .focused($isSearchFocused)
                    .onSubmit {
                        submitFromHome()
                    }

                if !viewModel.query.isEmpty {
                    Button {
                        viewModel.query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.subheadline)
                            .foregroundStyle(.tertiary)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清空输入")
                }

                Button {
                    submitFromHome()
                } label: {
                    Text("搜索")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(JMDesignTokens.accent, in: Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
            }
            .padding(.leading, 10)
            .padding(.trailing, 5)
            .padding(.vertical, 5)
            .background(
                JMDesignTokens.secondarySurface,
                in: Capsule(style: .continuous)
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
            )
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 8)
        .background(JMDesignTokens.surface)
    }

    private var sortSelectorBar: some View {
        let timeRangeOptions: [JMTimeRange] = [.all, .today, .week, .month]
        let isTimeFiltered = viewModel.selectedTimeRange != .all
        let isScopeFiltered = viewModel.selectedScope != .all

        return VStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(JMSortOrder.searchOptions, id: \.self) { sort in
                        let isSelected = viewModel.selectedSort == sort
                        Button {
                            if viewModel.selectedSort != sort {
                                JMHaptics.selection()
                            }
                            viewModel.changeSort(sort)
                        } label: {
                            Text(sort.displayTitle)
                                .font(.subheadline.weight(isSelected ? .semibold : .regular))
                                .foregroundStyle(isSelected ? Color.white : Color.primary)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(
                                    isSelected
                                    ? JMDesignTokens.accent
                                    : JMDesignTokens.secondarySurface,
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
                .padding(.top, 6)
                .padding(.bottom, 4)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    Menu {
                        ForEach(timeRangeOptions) { range in
                            Button {
                                if viewModel.selectedTimeRange != range {
                                    JMHaptics.selection()
                                }
                                viewModel.changeTimeRange(range)
                            } label: {
                                if viewModel.selectedTimeRange == range {
                                    Label(range.displayTitle, systemImage: "checkmark")
                                } else {
                                    Text(range.displayTitle)
                                }
                            }
                        }
                    } label: {
                        filterChipLabel(
                            title: isTimeFiltered ? viewModel.selectedTimeRange.displayTitle : "时间",
                            systemImage: "calendar",
                            isActive: isTimeFiltered,
                            showsChevron: true
                        )
                    }

                    Menu {
                        ForEach(JMSearchScope.allCases) { scope in
                            Button {
                                if viewModel.selectedScope != scope {
                                    JMHaptics.selection()
                                }
                                viewModel.changeScope(scope)
                            } label: {
                                if viewModel.selectedScope == scope {
                                    Label(scope.displayTitle, systemImage: "checkmark")
                                } else {
                                    Text(scope.displayTitle)
                                }
                            }
                        }
                    } label: {
                        filterChipLabel(
                            title: isScopeFiltered ? viewModel.selectedScope.displayTitle : "全文",
                            systemImage: "line.3.horizontal.decrease.circle",
                            isActive: isScopeFiltered,
                            showsChevron: true
                        )
                    }

                    Button {
                        isSearchFocused = false
                        excludeTagInput = ""
                        isExcludeTagAlertPresented = true
                    } label: {
                        filterChipLabel(
                            title: viewModel.excludedTags.isEmpty ? "-排除" : "-排除(\(viewModel.excludedTags.count))",
                            systemImage: "minus.circle",
                            isActive: !viewModel.excludedTags.isEmpty,
                            showsChevron: false
                        )
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 4)
            }

            if !viewModel.excludedTags.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(viewModel.excludedTags, id: \.self) { tag in
                            HStack(spacing: 4) {
                                Text("-\(tag)")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(JMDesignTokens.accent)
                                    .lineLimit(1)

                                Button {
                                    withAnimation(.snappy(duration: 0.2)) {
                                        viewModel.removeExcludedTag(tag)
                                    }
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundStyle(JMDesignTokens.accent)
                                        .frame(width: 18, height: 18)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("移除排除标签 \(tag)")
                            }
                            .padding(.leading, 9)
                            .padding(.trailing, 4)
                            .padding(.vertical, 4)
                            .background(
                                JMDesignTokens.accent.opacity(0.12),
                                in: Capsule(style: .continuous)
                            )
                            .overlay(
                                Capsule(style: .continuous)
                                    .strokeBorder(JMDesignTokens.accent.opacity(0.35), lineWidth: JMDesignTokens.hairlineWidth)
                            )
                        }

                        if viewModel.excludedTags.count > 1 {
                            Button {
                                withAnimation(.snappy(duration: 0.2)) {
                                    viewModel.clearExcludedTags()
                                }
                            } label: {
                                Text("清空")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 2)
                    .padding(.bottom, 6)
                }
            }

            Rectangle()
                .fill(JMDesignTokens.hairlineColor)
                .frame(height: JMDesignTokens.hairlineWidth)
                .padding(.top, 4)
        }
        .background(JMDesignTokens.surface)
    }

    private func filterChipLabel(
        title: String,
        systemImage: String,
        isActive: Bool,
        showsChevron: Bool
    ) -> some View {
        HStack(spacing: 4) {
            Image(systemName: systemImage)
                .font(.caption2.weight(.semibold))
            Text(title)
                .font(.caption.weight(isActive ? .semibold : .medium))
                .lineLimit(1)
            if showsChevron {
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
            }
        }
        .foregroundStyle(isActive ? JMDesignTokens.accent : .secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            isActive ? JMDesignTokens.accent.opacity(0.12) : JMDesignTokens.secondarySurface,
            in: Capsule(style: .continuous)
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(
                    isActive ? JMDesignTokens.accent.opacity(0.4) : JMDesignTokens.hairlineColor,
                    lineWidth: JMDesignTokens.hairlineWidth
                )
        )
    }

    @ViewBuilder
    private var activeResultsBody: some View {
        if viewModel.isLoading && viewModel.items.isEmpty {
            loadingView
        } else if let errorMessage = viewModel.errorMessage, viewModel.items.isEmpty {
            errorStateView(message: errorMessage)
        } else if viewModel.items.isEmpty {
            emptyResultsView
        } else {
            resultsGridSection
        }
    }

    private var loadingView: some View {
        JMAlbumGridSkeletonView()
    }

    private func errorStateView(message: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 32, weight: .medium))
                .foregroundStyle(JMDesignTokens.accent)

            Text("搜索失败")
                .font(.headline)

            Text(message)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)

            HStack(spacing: 12) {
                Button {
                    returnToSearchHome()
                } label: {
                    Text("返回搜索主页")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(JMDesignTokens.secondarySurface, in: Capsule(style: .continuous))
                        .overlay(
                            Capsule(style: .continuous)
                                .strokeBorder(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
                        )
                }
                .buttonStyle(.plain)

                Button {
                    viewModel.retrySearch()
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
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 48)
        .padding(.horizontal, 16)
    }

    private var emptyResultsView: some View {
        VStack(spacing: 16) {
            ContentUnavailableView {
                Label("未找到相关作品", systemImage: "doc.text.magnifyingglass")
            } description: {
                Text("尝试更换关键词、去掉前缀或切换排序方式")
            }

            HStack(spacing: 12) {
                Button {
                    returnToSearchHome()
                } label: {
                    Text("返回搜索主页")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        .background(JMDesignTokens.accent, in: Capsule(style: .continuous))
                }
                .buttonStyle(.plain)

                Button {
                    viewModel.retrySearch()
                } label: {
                    Label("重试", systemImage: "arrow.clockwise")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(JMDesignTokens.secondarySurface, in: Capsule(style: .continuous))
                        .overlay(
                            Capsule(style: .continuous)
                                .strokeBorder(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
                        )
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 32)
        .padding(.horizontal, 16)
    }

    private var resultsGridSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("搜索结果")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)

                Spacer()

                Text("共 \(viewModel.total) 条结果")
                    .font(.caption.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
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

    // MARK: - Actions

    private func submitFromHome() {
        let cleaned = viewModel.normalizedQuery
        guard !cleaned.isEmpty else {
            isSearchFocused = true
            return
        }
        isSearchFocused = false
        viewModel.submitSearch(allowDirectRedirect: true)
    }

    private func returnToSearchHome() {
        isSearchFocused = false
        appState.isHomeShowingSearchResults = false
        withAnimation(.snappy(duration: 0.22)) {
            viewModel.clearSearch()
        }
    }
}
