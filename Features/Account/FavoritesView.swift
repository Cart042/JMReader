import SwiftData
import SwiftUI

@MainActor
public struct FavoritesView: View {
    private enum FavoritesSource: String, CaseIterable, Identifiable {
        case cloud = "云端收藏"
        case local = "本地收藏"

        var id: String { rawValue }
    }

    private let appState: AppState

    @Query(
        filter: #Predicate<DownloadedAlbum> { $0.isFavorite },
        sort: \DownloadedAlbum.updatedAt,
        order: .reverse
    )
    private var localFavorites: [DownloadedAlbum]

    @State private var selectedSource: FavoritesSource = .cloud
    @State private var selectedFolderId: String = "0"
    @State private var selectedSort: JMFavoriteSortOrder = .favoriteTime
    @State private var loadedFolderId: String = "0"
    @State private var loadedSort: JMFavoriteSortOrder = .favoriteTime

    @State private var folders: [JMFavoriteFolder] = []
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

    @State private var mutatingAlbumIds: Set<String> = []
    @State private var toastMessage: String? = nil
    @State private var toastIsError: Bool = false
    @State private var toastDismissTask: Task<Void, Never>?

    private let gridColumns: [GridItem] = [
        GridItem(.flexible(), spacing: 12, alignment: .top),
        GridItem(.flexible(), spacing: 12, alignment: .top)
    ]

    public init(appState: AppState) {
        self.appState = appState
    }

    private var customFolders: [JMFavoriteFolder] {
        var seen = Set<String>()
        var result: [JMFavoriteFolder] = []
        for folder in folders {
            let cleanId = folder.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanId.isEmpty, cleanId != "0", seen.insert(cleanId).inserted else { continue }
            let cleanName = folder.name.trimmingCharacters(in: .whitespacesAndNewlines)
            result.append(JMFavoriteFolder(id: cleanId, name: cleanName.isEmpty ? "收藏夹 \(cleanId)" : cleanName))
        }
        return result
    }

    private var allFilterFolders: [JMFavoriteFolder] {
        [JMFavoriteFolder(id: "0", name: "全部")] + customFolders
    }

    public var body: some View {
        VStack(spacing: 0) {
            sourcePickerBar

            switch selectedSource {
            case .cloud:
                cloudFavoritesContent
            case .local:
                localFavoritesContent
            }
        }
        .background(JMDesignTokens.surface)
        .navigationTitle("漫画收藏")
        .navigationBarTitleDisplayMode(.inline)
        .overlay(alignment: .bottom) {
            if let toastMessage {
                JMAccountToastOverlay(message: toastMessage, isError: toastIsError)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: toastMessage)
        .onAppear {
            if selectedSource == .cloud, appState.isLoggedIn, !hasLoadedOnce, !isLoading {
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
        .onChange(of: selectedSource) { _, newSource in
            if newSource == .cloud, appState.isLoggedIn, !hasLoadedOnce, !isLoading {
                scheduleInitialLoad(showSpinner: true)
            }
        }
        .onDisappear {
            activeLoadTask?.cancel()
            activeLoadTask = nil
            paginationTask?.cancel()
            paginationTask = nil
            toastDismissTask?.cancel()
            toastDismissTask = nil
            toastMessage = nil
            isLoading = false
            isLoadingMore = false
        }
    }

    // MARK: - Segmented Picker

    private var sourcePickerBar: some View {
        VStack(spacing: 0) {
            Picker("收藏来源", selection: $selectedSource) {
                ForEach(FavoritesSource.allCases) { source in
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

    // MARK: - Cloud Favorites

    @ViewBuilder
    private var cloudFavoritesContent: some View {
        if !appState.isLoggedIn {
            ScrollView {
                VStack {
                    Spacer(minLength: 36)
                    JMAccountLoginPromptCard(
                        title: "请先登录 JMComic 账号查看云端收藏",
                        message: "登录后可浏览云端收藏夹、切换排序与移动分组；未登录时也可以切换到「本地收藏」查看本地已收藏作品。",
                        fallbackActionTitle: "切换到本地收藏",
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
        } else {
            VStack(spacing: 0) {
                cloudFilterAndSortBar

                if isLoading && cloudItems.isEmpty {
                    VStack(spacing: 12) {
                        ProgressView()
                            .tint(JMDesignTokens.accent)
                        Text("正在加载云端收藏...")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let errorMessage, cloudItems.isEmpty {
                    ScrollView {
                        JMCloudErrorStateView(
                            title: "云端收藏加载失败",
                            message: errorMessage,
                            onRetry: {
                                scheduleInitialLoad(showSpinner: true)
                            }
                        )
                    }
                    .refreshable {
                        await refreshCloudFavorites()
                    }
                } else if cloudItems.isEmpty {
                    ScrollView {
                        ContentUnavailableView {
                            Label("暂无云端收藏", systemImage: "heart.slash")
                        } description: {
                            Text(selectedFolderId == "0" ? "在作品详情页点击收藏后，会同步显示在这里" : "当前收藏夹暂无作品")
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
                        await refreshCloudFavorites()
                    }
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            if let errorMessage {
                                inlineErrorBanner(message: errorMessage)
                            }

                            HStack(alignment: .firstTextBaseline) {
                                Text(selectedFolderTitle)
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
                                    .contextMenu {
                                        cloudAlbumContextMenu(for: album)
                                    }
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
                        await refreshCloudFavorites()
                    }
                }
            }
        }
    }

    private var cloudFilterAndSortBar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(allFilterFolders) { folder in
                            let isSelected = selectedFolderId == folder.id
                            Button {
                                selectFolder(folder.id)
                            } label: {
                                Text(folder.name)
                                    .font(.subheadline.weight(isSelected ? .semibold : .medium))
                                    .foregroundStyle(isSelected ? .white : .primary)
                                    .lineLimit(1)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .background(
                                        isSelected ? JMDesignTokens.accent : JMDesignTokens.secondarySurface,
                                        in: RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                                            .strokeBorder(
                                                isSelected ? JMDesignTokens.accent : JMDesignTokens.hairlineColor,
                                                lineWidth: JMDesignTokens.hairlineWidth
                                            )
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 8)
                }

                Menu {
                    ForEach(JMFavoriteSortOrder.allCases) { sort in
                        Button {
                            selectSortOrder(sort)
                        } label: {
                            if sort == selectedSort {
                                Label(sortDisplayTitle(for: sort), systemImage: "checkmark")
                            } else {
                                Text(sortDisplayTitle(for: sort))
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.up.arrow.down")
                            .font(.caption2.weight(.semibold))
                        Text(sortDisplayTitle(for: selectedSort))
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(
                        JMDesignTokens.secondarySurface,
                        in: RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                            .strokeBorder(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
                    )
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)

            Rectangle()
                .fill(JMDesignTokens.hairlineColor)
                .frame(height: JMDesignTokens.hairlineWidth)
        }
        .background(JMDesignTokens.surface)
    }

    @ViewBuilder
    private func cloudAlbumContextMenu(for album: JMAlbumSummary) -> some View {
        let isMutating = mutatingAlbumIds.contains(album.id)

        Button(role: .destructive) {
            Task {
                await removeCloudFavorite(albumId: album.id)
            }
        } label: {
            Label("取消云端收藏", systemImage: "heart.slash")
        }
        .disabled(isMutating)

        if !customFolders.isEmpty {
            Menu {
                ForEach(customFolders) { folder in
                    Button {
                        Task {
                            await moveAlbum(albumId: album.id, toFolder: folder)
                        }
                    } label: {
                        if folder.id == selectedFolderId {
                            Label(folder.name, systemImage: "checkmark")
                        } else {
                            Text(folder.name)
                        }
                    }
                    .disabled(isMutating || folder.id == selectedFolderId)
                }
            } label: {
                Label("移动到收藏夹", systemImage: "folder")
            }
            .disabled(isMutating)
        }
    }

    // MARK: - Local Favorites

    @ViewBuilder
    private var localFavoritesContent: some View {
        if localFavorites.isEmpty {
            ContentUnavailableView {
                Label("暂无本地收藏", systemImage: "heart")
            } description: {
                Text("在作品详情页或离线书架标记收藏后，即使离线也能在这里快速打开")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    Text("共 \(localFavorites.count) 部本地收藏")
                        .font(.footnote.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 16)

                    LazyVGrid(columns: gridColumns, spacing: 14) {
                        ForEach(localFavorites, id: \.albumId) { album in
                            let summary = makeAlbumSummary(from: album)
                            Button {
                                appState.navigate(to: .album(id: album.albumId, summary: summary))
                            } label: {
                                JMAlbumCardView(album: summary)
                                    .contentShape(
                                        RoundedRectangle(
                                            cornerRadius: JMDesignTokens.cardCornerRadius,
                                            style: .continuous
                                        )
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 16)
                }
                .padding(.top, 12)
                .padding(.bottom, 28)
            }
        }
    }

    // MARK: - Actions & Networking

    private var selectedFolderTitle: String {
        allFilterFolders.first(where: { $0.id == selectedFolderId })?.name ?? "全部"
    }

    private func sortDisplayTitle(for order: JMFavoriteSortOrder) -> String {
        switch order {
        case .favoriteTime:
            return "最新收藏"
        case .updateTime:
            return "最近更新"
        }
    }

    private func makeAlbumSummary(from album: DownloadedAlbum) -> JMAlbumSummary {
        JMAlbumSummary(
            id: album.albumId,
            name: album.title.isEmpty ? "JM\(album.albumId)" : album.title,
            author: album.author,
            description: album.albumDescription,
            tags: album.tags
        )
    }

    private func inlineErrorBanner(message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.circle")
                .foregroundStyle(JMDesignTokens.accent)
            Text("刷新失败：\(message)")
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
                errorMessage = nil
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

    private func selectFolder(_ folderId: String) {
        guard selectedFolderId != folderId else { return }
        selectedFolderId = folderId
        resetPaginationForFilterSwitch()
        scheduleInitialLoad(showSpinner: true)
    }

    private func selectSortOrder(_ sort: JMFavoriteSortOrder) {
        guard selectedSort != sort else { return }
        selectedSort = sort
        resetPaginationForFilterSwitch()
        scheduleInitialLoad(showSpinner: true)
    }

    private func resetPaginationForFilterSwitch() {
        cloudItems = []
        totalCount = 0
        currentPage = 0
        hasMore = false
        hasLoadedOnce = false
        errorMessage = nil
        paginationErrorMessage = nil
    }

    private func resetCloudState() {
        activeLoadTask?.cancel()
        activeLoadTask = nil
        paginationTask?.cancel()
        paginationTask = nil
        requestGeneration += 1
        folders = []
        cloudItems = []
        totalCount = 0
        currentPage = 0
        hasMore = false
        hasLoadedOnce = false
        isLoading = false
        isLoadingMore = false
        errorMessage = nil
        paginationErrorMessage = nil
        selectedFolderId = "0"
        loadedFolderId = "0"
        loadedSort = selectedSort
    }

    private func scheduleInitialLoad(showSpinner: Bool) {
        activeLoadTask?.cancel()
        paginationTask?.cancel()
        isLoadingMore = false
        paginationErrorMessage = nil

        let generation = requestGeneration + 1
        requestGeneration = generation
        let targetFolder = selectedFolderId
        let targetSort = selectedSort

        activeLoadTask = Task {
            await performInitialLoad(
                generation: generation,
                folderId: targetFolder,
                orderBy: targetSort,
                showSpinner: showSpinner
            )
        }
    }

    private func refreshCloudFavorites() async {
        activeLoadTask?.cancel()
        paginationTask?.cancel()
        isLoadingMore = false
        paginationErrorMessage = nil

        let generation = requestGeneration + 1
        requestGeneration = generation
        let targetFolder = selectedFolderId
        let targetSort = selectedSort

        await performInitialLoad(
            generation: generation,
            folderId: targetFolder,
            orderBy: targetSort,
            showSpinner: false
        )
    }

    private func performInitialLoad(
        generation: Int,
        folderId: String,
        orderBy: JMFavoriteSortOrder,
        showSpinner: Bool
    ) async {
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
            let targetFolder = folderId
            let targetSort = orderBy
            let pageResult = try await appState.performAuthenticated {
                try await JMApiClient.shared.fetchFavorites(
                    page: pageNumber,
                    folderId: targetFolder,
                    orderBy: targetSort
                )
            }

            guard !Task.isCancelled, requestGeneration == generation else { return }

            let deduped = JMAlbumDeduplicator.appendUnique(existing: [], incoming: pageResult.items)
            cloudItems = deduped
            loadedFolderId = targetFolder
            loadedSort = targetSort
            currentPage = max(1, pageResult.page)
            totalCount = pageResult.total
            hasMore = pageResult.hasMore && !deduped.isEmpty
            hasLoadedOnce = true
            errorMessage = nil

            if !pageResult.folders.isEmpty || targetFolder == "0" {
                folders = pageResult.folders
            }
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
        let targetFolder = loadedFolderId
        let targetSort = loadedSort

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
                    try await JMApiClient.shared.fetchFavorites(
                        page: nextPage,
                        folderId: targetFolder,
                        orderBy: targetSort
                    )
                }

                guard !Task.isCancelled, requestGeneration == generation else { return }

                let merged = JMAlbumDeduplicator.appendUnique(existing: cloudItems, incoming: pageResult.items)
                let addedCount = merged.count - cloudItems.count
                cloudItems = merged
                currentPage = max(nextPage, pageResult.page)
                if pageResult.total > 0 {
                    totalCount = pageResult.total
                }
                hasMore = pageResult.hasMore && addedCount > 0
                if !pageResult.folders.isEmpty {
                    folders = pageResult.folders
                }
            } catch {
                guard !Task.isCancelled, requestGeneration == generation else { return }
                paginationErrorMessage = error.localizedDescription
            }
        }
    }

    private func removeCloudFavorite(albumId: String) async {
        guard !mutatingAlbumIds.contains(albumId) else { return }
        mutatingAlbumIds.insert(albumId)
        defer { mutatingAlbumIds.remove(albumId) }

        do {
            let targetAlbumId = albumId
            let result = try await appState.performAuthenticated {
                try await JMApiClient.shared.toggleCloudFavorite(albumId: targetAlbumId)
            }

            if result.action == .removed || (result.isSuccess && result.action != .added) {
                cloudItems.removeAll { $0.id == albumId }
                if totalCount > 0 {
                    totalCount = max(0, totalCount - 1)
                }
                let feedback = result.message.trimmingCharacters(in: .whitespacesAndNewlines)
                showToast(feedback.isEmpty ? "已取消云端收藏" : feedback, isError: false)
            } else if !result.isSuccess {
                let feedback = result.message.trimmingCharacters(in: .whitespacesAndNewlines)
                showToast(feedback.isEmpty ? "取消收藏失败" : feedback, isError: true)
            } else {
                showToast(result.message.isEmpty ? "已更新云端收藏状态" : result.message, isError: false)
            }
        } catch {
            showToast(error.localizedDescription, isError: true)
        }
    }

    private func moveAlbum(albumId: String, toFolder folder: JMFavoriteFolder) async {
        guard !mutatingAlbumIds.contains(albumId) else { return }
        mutatingAlbumIds.insert(albumId)
        defer { mutatingAlbumIds.remove(albumId) }

        do {
            let targetAlbumId = albumId
            let targetFolderId = folder.id
            try await appState.performAuthenticated {
                try await JMApiClient.shared.moveCloudFavorite(
                    albumId: targetAlbumId,
                    folderId: targetFolderId
                )
            }

            if selectedFolderId != "0", selectedFolderId != folder.id {
                cloudItems.removeAll { $0.id == albumId }
                if totalCount > 0 {
                    totalCount = max(0, totalCount - 1)
                }
            }
            showToast("已移动到「\(folder.name)」", isError: false)
        } catch {
            showToast(error.localizedDescription, isError: true)
        }
    }

    private func showToast(_ message: String, isError: Bool) {
        toastDismissTask?.cancel()
        toastMessage = message
        toastIsError = isError
        toastDismissTask = Task {
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled else { return }
            toastMessage = nil
            toastDismissTask = nil
        }
    }
}
