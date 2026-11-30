import SwiftData
import SwiftUI

@MainActor
public struct HistoryView: View {
    private enum HistorySource: String, CaseIterable, Identifiable {
        case local = "本地历史"
        case cloud = "云端历史"

        var id: String { rawValue }
    }

    private let appState: AppState

    @Query(sort: \ReadingHistoryEntry.visitedAt, order: .reverse)
    private var localEntries: [ReadingHistoryEntry]

    @State private var selectedSource: HistorySource = .local
    @State private var isClearConfirmationPresented: Bool = false

    @State private var cloudItems: [JMAlbumSummary] = []
    @State private var totalCount: Int = 0
    @State private var currentPage: Int = 0
    @State private var hasMore: Bool = false
    @State private var hasLoadedOnce: Bool = false

    @State private var isLoading: Bool = false
    @State private var isLoadingMore: Bool = false
    @State private var errorMessage: String? = nil
    @State private var paginationErrorMessage: String? = nil

    @State private var requestGeneration: Int = 0
    @State private var activeLoadTask: Task<Void, Never>?
    @State private var paginationTask: Task<Void, Never>?

    private let gridColumns: [GridItem] = [
        GridItem(.flexible(), spacing: 12, alignment: .top),
        GridItem(.flexible(), spacing: 12, alignment: .top)
    ]

    public init(appState: AppState) {
        self.appState = appState
    }

    public var body: some View {
        VStack(spacing: 0) {
            sourcePickerBar

            switch selectedSource {
            case .local:
                localHistoryContent
            case .cloud:
                cloudHistoryContent
            }
        }
        .background(JMDesignTokens.surface)
        .navigationTitle("历史记录")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if selectedSource == .local {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("清空") {
                        isClearConfirmationPresented = true
                    }
                    .disabled(localEntries.isEmpty)
                }
            }
        }
        .alert("确认清空本地阅读历史？", isPresented: $isClearConfirmationPresented) {
            Button("取消", role: .cancel) {}
            Button("清空", role: .destructive) {
                appState.clearAllReadingHistory()
            }
        } message: {
            Text("将清除所有本地浏览与阅读进度记录，不会删除已下载的离线漫画文件。")
        }
        .onAppear {
            if selectedSource == .cloud, appState.isLoggedIn, !hasLoadedOnce, !isLoading {
                scheduleInitialLoad(showSpinner: true)
            }
        }
        .onChange(of: selectedSource) { _, newSource in
            if newSource == .cloud, appState.isLoggedIn, !hasLoadedOnce, !isLoading {
                scheduleInitialLoad(showSpinner: true)
            }
        }
        .onChange(of: appState.isLoggedIn) { _, isLoggedIn in
            if isLoggedIn {
                if selectedSource == .cloud {
                    scheduleInitialLoad(showSpinner: true)
                }
            } else {
                resetCloudState()
            }
        }
        .onDisappear {
            activeLoadTask?.cancel()
            activeLoadTask = nil
            paginationTask?.cancel()
            paginationTask = nil
            isLoading = false
            isLoadingMore = false
        }
    }

    // MARK: - Segmented Picker

    private var sourcePickerBar: some View {
        VStack(spacing: 0) {
            Picker("历史来源", selection: $selectedSource) {
                ForEach(HistorySource.allCases) { source in
                    Text(source.rawValue).tag(source)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            Rectangle()
                .fill(JMDesignTokens.hairlineColor)
                .frame(height: JMDesignTokens.hairlineWidth)
        }
        .background(JMDesignTokens.surface)
    }

    // MARK: - Local History

    @ViewBuilder
    private var localHistoryContent: some View {
        if localEntries.isEmpty {
            ContentUnavailableView {
                Label("暂无本地历史", systemImage: "clock.arrow.circlepath")
            } description: {
                Text("查看作品详情或开始阅读后，会自动记录上次阅读章节与页码")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List {
                Text("共 \(localEntries.count) 条本地记录")
                    .font(.footnote.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .listRowInsets(EdgeInsets(top: 12, leading: 16, bottom: 4, trailing: 16))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)

                ForEach(localEntries, id: \.albumId) { entry in
                    JMReadingHistoryRowCard(
                        entry: entry,
                        onOpenDetail: {
                            appState.navigate(
                                to: .album(id: entry.albumId, summary: entry.toAlbumSummary())
                            )
                        },
                        onContinueReading: entry.canResumeReading ? {
                            appState.navigate(to: .reader(entry.toReaderContext()))
                        } : nil
                    )
                    .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        Button(role: .destructive) {
                            appState.deleteHistoryEntry(albumId: entry.albumId)
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                    .contextMenu {
                        if entry.canResumeReading {
                            Button {
                                appState.navigate(to: .reader(entry.toReaderContext()))
                            } label: {
                                Label("继续阅读", systemImage: "book.fill")
                            }
                        }

                        Button {
                            appState.navigate(
                                to: .album(id: entry.albumId, summary: entry.toAlbumSummary())
                            )
                        } label: {
                            Label("查看作品详情", systemImage: "info.circle")
                        }

                        Divider()

                        Button(role: .destructive) {
                            appState.deleteHistoryEntry(albumId: entry.albumId)
                        } label: {
                            Label("删除此记录", systemImage: "trash")
                        }
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(JMDesignTokens.surface)
        }
    }

    // MARK: - Cloud History

    @ViewBuilder
    private var cloudHistoryContent: some View {
        if !appState.isLoggedIn {
            ScrollView {
                VStack {
                    Spacer(minLength: 36)
                    JMAccountLoginPromptCard(
                        title: "请先登录 JMComic 账号查看云端历史",
                        message: "登录后可查看账号在云端同步的观看历史；本地阅读进度随时可在「本地历史」查看。",
                        fallbackActionTitle: "查看本地历史",
                        onLogin: {
                            appState.isLoginSheetPresented = true
                        },
                        onFallbackAction: {
                            selectedSource = .local
                        }
                    )
                    Spacer(minLength: 36)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
            }
        } else if isLoading && cloudItems.isEmpty {
            VStack(spacing: 12) {
                ProgressView()
                    .tint(JMDesignTokens.accent)
                Text("正在加载云端历史...")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let errorMessage, cloudItems.isEmpty {
            ScrollView {
                JMCloudErrorStateView(
                    title: "云端历史加载失败",
                    message: errorMessage,
                    onRetry: {
                        scheduleInitialLoad(showSpinner: true)
                    }
                )
            }
            .refreshable {
                await refreshCloudHistory()
            }
        } else if cloudItems.isEmpty {
            ScrollView {
                ContentUnavailableView {
                    Label("暂无云端历史", systemImage: "clock")
                } description: {
                    Text("在账号下阅读作品后，云端观看历史会同步显示在这里")
                } actions: {
                    Button {
                        scheduleInitialLoad(showSpinner: true)
                    } label: {
                        Label("刷新", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                }
                .padding(.top, 48)
            }
            .refreshable {
                await refreshCloudHistory()
            }
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if let errorMessage {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.circle")
                                .foregroundStyle(JMDesignTokens.accent)
                            Text("刷新失败：\(errorMessage)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                            Spacer(minLength: 4)
                            Button("重试") {
                                scheduleInitialLoad(showSpinner: true)
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(JMDesignTokens.accent)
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
                        Text("云端观看历史")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.secondary)

                        Spacer()

                        Text(totalCount > 0 ? "已加载 \(cloudItems.count) / 共 \(totalCount) 部" : "已加载 \(cloudItems.count) 部")
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 16)

                    LazyVGrid(columns: gridColumns, spacing: 14) {
                        ForEach(cloudItems) { album in
                            Button {
                                appState.navigate(to: .album(id: album.id, summary: album))
                            } label: {
                                JMAlbumCardView(album: album)
                                    .contentShape(
                                        RoundedRectangle(
                                            cornerRadius: JMDesignTokens.cardCornerRadius,
                                            style: .continuous
                                        )
                                    )
                            }
                            .buttonStyle(.plain)
                            .onAppear {
                                if album.id == cloudItems.last?.id {
                                    loadNextPageIfNeeded()
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 16)

                    JMCloudGridPaginationFooter(
                        isLoadingMore: isLoadingMore,
                        hasMore: hasMore,
                        loadedCount: cloudItems.count,
                        nextPage: max(2, currentPage + 1),
                        errorMessage: paginationErrorMessage,
                        onRetry: {
                            loadNextPageIfNeeded(forceRetry: true)
                        }
                    )
                }
                .padding(.top, 12)
                .padding(.bottom, 28)
            }
            .refreshable {
                await refreshCloudHistory()
            }
        }
    }

    // MARK: - Networking & Pagination

    private func resetCloudState() {
        activeLoadTask?.cancel()
        paginationTask?.cancel()
        requestGeneration += 1
        cloudItems = []
        totalCount = 0
        currentPage = 0
        hasMore = false
        hasLoadedOnce = false
        isLoading = false
        isLoadingMore = false
        errorMessage = nil
        paginationErrorMessage = nil
    }

    private func scheduleInitialLoad(showSpinner: Bool) {
        activeLoadTask?.cancel()
        paginationTask?.cancel()
        isLoadingMore = false
        paginationErrorMessage = nil

        let generation = requestGeneration + 1
        requestGeneration = generation

        activeLoadTask = Task {
            await performInitialLoad(generation: generation, showSpinner: showSpinner)
        }
    }

    private func refreshCloudHistory() async {
        activeLoadTask?.cancel()
        paginationTask?.cancel()
        isLoadingMore = false
        paginationErrorMessage = nil

        let generation = requestGeneration + 1
        requestGeneration = generation

        await performInitialLoad(generation: generation, showSpinner: false)
    }

    private func performInitialLoad(generation: Int, showSpinner: Bool) async {
        guard appState.isLoggedIn else { return }

        if showSpinner {
            isLoading = true
        }
        errorMessage = nil

        defer {
            if requestGeneration == generation {
                isLoading = false
            }
        }

        do {
            let pageNumber = 1
            let pageResult = try await appState.performAuthenticated {
                try await JMApiClient.shared.fetchWatchHistory(page: pageNumber)
            }

            guard !Task.isCancelled, requestGeneration == generation else { return }

            let deduped = JMAlbumDeduplicator.appendUnique(existing: [], incoming: pageResult.items)
            cloudItems = deduped
            currentPage = max(1, pageResult.page)
            totalCount = pageResult.total
            if pageResult.total > 0 {
                hasMore = deduped.count < pageResult.total && !deduped.isEmpty
            } else {
                hasMore = !deduped.isEmpty
            }
            hasLoadedOnce = true
            errorMessage = nil
        } catch {
            guard !Task.isCancelled, requestGeneration == generation else { return }
            errorMessage = error.localizedDescription
        }
    }

    private func loadNextPageIfNeeded(forceRetry: Bool = false) {
        guard appState.isLoggedIn,
              hasLoadedOnce,
              hasMore,
              !isLoading,
              !isLoadingMore else {
            return
        }
        if paginationErrorMessage != nil && !forceRetry {
            return
        }

        let generation = requestGeneration
        let nextPage = max(2, currentPage + 1)

        isLoadingMore = true
        paginationErrorMessage = nil
        paginationTask?.cancel()

        paginationTask = Task {
            defer {
                if requestGeneration == generation {
                    isLoadingMore = false
                }
            }

            do {
                let pageResult = try await appState.performAuthenticated {
                    try await JMApiClient.shared.fetchWatchHistory(page: nextPage)
                }

                guard !Task.isCancelled, requestGeneration == generation else { return }

                let merged = JMAlbumDeduplicator.appendUnique(existing: cloudItems, incoming: pageResult.items)
                let addedCount = merged.count - cloudItems.count
                cloudItems = merged
                currentPage = max(nextPage, pageResult.page)
                if pageResult.total > 0 {
                    totalCount = pageResult.total
                    hasMore = merged.count < pageResult.total && addedCount > 0
                } else {
                    hasMore = !pageResult.items.isEmpty && addedCount > 0
                }
            } catch {
                guard !Task.isCancelled, requestGeneration == generation else { return }
                paginationErrorMessage = error.localizedDescription
            }
        }
    }
}
