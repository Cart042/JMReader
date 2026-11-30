import SwiftData
import SwiftUI
import UIKit

@MainActor
public struct BookshelfView: View {
    private let appState: AppState

    @Query(sort: \DownloadedAlbum.updatedAt, order: .reverse)
    private var allAlbums: [DownloadedAlbum]

    @State private var viewModel: BookshelfViewModel
    @State private var isBatchDeleteConfirmPresented: Bool = false

    public init(appState: AppState) {
        self.appState = appState
        _viewModel = State(initialValue: BookshelfViewModel(appState: appState))
    }

    private var filteredAlbums: [DownloadedAlbum] {
        viewModel.filteredAndSortedAlbums(from: allAlbums)
    }

    private var hasOfflineAlbums: Bool {
        allAlbums.contains { !$0.chapters.isEmpty }
    }

    private var hasAnyPausedOrFailed: Bool {
        allAlbums.contains { album in
            album.chapters.contains { $0.status == .paused || $0.status == .partialFailure }
        }
    }

    private var hasAnyActiveOrQueued: Bool {
        allAlbums.contains { album in
            album.chapters.contains { $0.status.isActiveOrPending }
        }
    }

    public var body: some View {
        VStack(spacing: 0) {
            filterHeaderBar
            queueToolbarStrip

            if viewModel.isPausedForCellular {
                cellularPausedNoticeBar
            }

            if filteredAlbums.isEmpty {
                emptyStateView
            } else {
                ScrollView {
                    LazyVStack(spacing: 14) {
                        ForEach(filteredAlbums, id: \.albumId) { album in
                            albumCard(album)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, viewModel.isSelectionMode ? 96 : 88)
                }
            }
        }
        .background(JMDesignTokens.surface)
        .navigationTitle("离线书架")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if viewModel.isSelectionMode {
                    Button {
                        if viewModel.isAllSelected(in: filteredAlbums) {
                            viewModel.clearSelection()
                        } else {
                            viewModel.selectAll(in: filteredAlbums)
                        }
                    } label: {
                        Text(viewModel.isAllSelected(in: filteredAlbums) ? "取消全选" : "全选")
                            .font(.subheadline.weight(.medium))
                    }
                    .disabled(filteredAlbums.isEmpty)

                    Button("完成") {
                        viewModel.isSelectionMode = false
                    }
                    .font(.subheadline.weight(.semibold))
                } else {
                    Button {
                        Task {
                            await viewModel.checkUpdates(for: allAlbums)
                        }
                    } label: {
                        if viewModel.isCheckingUpdates {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                        }
                    }
                    .disabled(viewModel.isCheckingUpdates || !hasOfflineAlbums)
                    .accessibilityLabel("检查更新")

                    Menu {
                        ForEach(BookshelfSortOption.allCases) { option in
                            Button {
                                viewModel.sortOption = option
                            } label: {
                                if viewModel.sortOption == option {
                                    Label(option.displayTitle, systemImage: "checkmark")
                                } else {
                                    Label(option.displayTitle, systemImage: option.symbolName)
                                }
                            }
                        }
                    } label: {
                        Image(systemName: "arrow.up.arrow.down")
                    }
                    .accessibilityLabel("排序方式")

                    Button("选择") {
                        viewModel.isSelectionMode = true
                    }
                    .font(.subheadline.weight(.medium))
                    .disabled(filteredAlbums.isEmpty)
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if viewModel.isSelectionMode {
                selectionActionBar
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .onAppear {
            viewModel.syncDefaultExpansion(for: allAlbums)
        }
        .task {
            await viewModel.refreshCellularPauseState()
        }
        .onChange(of: allAlbums.count) { _, _ in
            viewModel.syncDefaultExpansion(for: allAlbums)
        }
        .onChange(of: appState.activeDownloadCount) { _, _ in
            Task {
                await viewModel.refreshCellularPauseState()
            }
        }
        .onChange(of: appState.chapterStatuses) { _, _ in
            Task {
                await viewModel.refreshCellularPauseState()
            }
        }
        .overlay {
            if let exportingDescription = viewModel.exportingDescription {
                exportProgressOverlay(message: exportingDescription)
            }
        }
        .overlay(alignment: .bottom) {
            if let bannerMessage = viewModel.bannerMessage {
                bannerOverlay(message: bannerMessage, isError: viewModel.bannerIsError)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: viewModel.bannerMessage)
        .animation(.easeInOut(duration: 0.2), value: viewModel.isSelectionMode)
        .alert("确认批量删除", isPresented: $isBatchDeleteConfirmPresented) {
            Button("取消", role: .cancel) {}
            Button("确认删除", role: .destructive) {
                Task {
                    await viewModel.deleteSelectedAlbums(from: filteredAlbums)
                }
            }
        } message: {
            let count = viewModel.selectedCount(in: filteredAlbums)
            let bytes = viewModel.selectedByteSize(in: filteredAlbums)
            let formatted = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
            Text("确定删除已选择的 \(count) 部离线作品及本地文件吗？将释放约 \(formatted) 存储空间，此操作不可撤销。")
        }
        .sheet(item: $viewModel.exportedArchive) { archive in
            ExportShareSheet(archive: archive)
                .presentationDetents([.medium])
                .presentationDragIndicator(.visible)
        }
    }

    // MARK: - Search, Filter Pills & Queue Actions

    private var filterHeaderBar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                TextField("搜索标题、作者、JM 车牌号或标签", text: $viewModel.searchQuery)
                    .font(.subheadline)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)

                if !viewModel.searchQuery.isEmpty {
                    Button {
                        viewModel.searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清除搜索")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(
                JMDesignTokens.secondarySurface,
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
            )
            .padding(.horizontal, 16)
            .padding(.top, 10)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(BookshelfFilter.allCases) { filter in
                        let isSelected = viewModel.selectedFilter == filter
                        let itemCount = viewModel.count(for: filter, in: allAlbums)
                        Button {
                            viewModel.selectedFilter = filter
                        } label: {
                            HStack(spacing: 5) {
                                Text(filter.displayTitle)
                                Text("\(itemCount)")
                                    .font(.caption2.weight(.semibold))
                                    .monospacedDigit()
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(
                                        isSelected
                                            ? Color.white.opacity(0.22)
                                            : Color.primary.opacity(0.08),
                                        in: Capsule()
                                    )
                            }
                            .font(.subheadline.weight(isSelected ? .semibold : .medium))
                            .foregroundStyle(isSelected ? .white : .primary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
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
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }

            Rectangle()
                .fill(JMDesignTokens.hairlineColor)
                .frame(height: JMDesignTokens.hairlineWidth)
        }
        .background(JMDesignTokens.surface)
    }

    private var queueToolbarStrip: some View {
        let currentAlbums = filteredAlbums
        let currentOfflineBytes = currentAlbums.reduce(Int64(0)) { sum, album in
            sum + album.chapters.reduce(Int64(0)) { $0 + max(0, $1.byteSize) }
        }

        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("共 \(currentAlbums.count) 部作品 · \(ByteCountFormatter.string(fromByteCount: currentOfflineBytes, countStyle: .file)) · \(viewModel.sortOption.displayTitle)")
                    .font(.caption.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            if !viewModel.isSelectionMode {
                if viewModel.selectedFilter == .downloading {
                    Button {
                        Task {
                            await viewModel.resumeAll()
                        }
                    } label: {
                        Label("全部继续", systemImage: "play.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(hasAnyPausedOrFailed ? JMDesignTokens.accent : .secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(JMDesignTokens.surface, in: RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                                    .strokeBorder(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(!hasAnyPausedOrFailed)

                    Button {
                        Task {
                            await viewModel.pauseAll()
                        }
                    } label: {
                        Label("全部暂停", systemImage: "pause.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(hasAnyActiveOrQueued ? .primary : .secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(JMDesignTokens.surface, in: RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                                    .strokeBorder(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(!hasAnyActiveOrQueued)
                } else if hasOfflineAlbums {
                    Button {
                        Task {
                            await viewModel.checkUpdates(for: allAlbums)
                        }
                    } label: {
                        HStack(spacing: 4) {
                            if viewModel.isCheckingUpdates {
                                ProgressView()
                                    .controlSize(.mini)
                            } else {
                                Image(systemName: "arrow.triangle.2.circlepath")
                            }
                            Text(viewModel.isCheckingUpdates ? "检查中..." : "检查更新")
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(viewModel.isCheckingUpdates ? .secondary : JMDesignTokens.accent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(JMDesignTokens.surface, in: RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                                .strokeBorder(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(viewModel.isCheckingUpdates)
                }
            }
        }
        .frame(minHeight: 28)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(JMDesignTokens.secondarySurface)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(JMDesignTokens.hairlineColor)
                .frame(height: JMDesignTokens.hairlineWidth)
        }
    }

    private var cellularPausedNoticeBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "wifi.exclamationmark")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.orange)

            Text("已开启「仅 Wi-Fi 下载」，当前移动网络下任务已暂停，接入 Wi-Fi 后将自动恢复")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)

            Spacer(minLength: 4)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.10))
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.orange.opacity(0.24))
                .frame(height: JMDesignTokens.hairlineWidth)
        }
    }

    private var selectionActionBar: some View {
        let count = viewModel.selectedCount(in: filteredAlbums)
        let bytes = viewModel.selectedByteSize(in: filteredAlbums)
        let formattedBytes = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)

        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("已选择 \(count) 部作品")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Text("预计释放 \(formattedBytes)")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            Button(role: .destructive) {
                isBatchDeleteConfirmPresented = true
            } label: {
                Label("删除所选", systemImage: "trash.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(
                        count > 0 ? Color.red : Color.secondary.opacity(0.4),
                        in: Capsule(style: .continuous)
                    )
            }
            .buttonStyle(.plain)
            .disabled(count == 0 || viewModel.isPerformingAction)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.regularMaterial)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(JMDesignTokens.hairlineColor)
                .frame(height: JMDesignTokens.hairlineWidth)
        }
    }

    // MARK: - Album Card

    private func albumCard(_ album: DownloadedAlbum) -> some View {
        let chapters = viewModel.sortedChapters(for: album)
        let progress = viewModel.albumProgress(for: album)
        let aggregate = viewModel.aggregateStatus(for: album)
        let isExpanded = !viewModel.isSelectionMode && viewModel.isExpanded(album.albumId)
        let isSelected = viewModel.isSelectionMode && viewModel.isSelected(album.albumId)
        let updateResult = viewModel.updateResult(for: album.albumId)

        return VStack(spacing: 0) {
            albumHeader(
                album: album,
                chapters: chapters,
                progress: progress,
                aggregateStatus: aggregate,
                isExpanded: isExpanded,
                isSelected: isSelected,
                updateResult: updateResult
            )
            .contentShape(Rectangle())
            .onTapGesture {
                if viewModel.isSelectionMode {
                    viewModel.toggleSelection(album.albumId)
                }
            }
            .contextMenu {
                if !viewModel.isSelectionMode {
                    albumContextMenuItems(album: album, chapters: chapters)
                }
            }

            if isExpanded && !chapters.isEmpty {
                Rectangle()
                    .fill(JMDesignTokens.hairlineColor)
                    .frame(height: JMDesignTokens.hairlineWidth)

                VStack(spacing: 0) {
                    ForEach(Array(chapters.enumerated()), id: \.element.chapterKey) { index, chapter in
                        if index > 0 {
                            Rectangle()
                                .fill(JMDesignTokens.hairlineColor)
                                .frame(height: JMDesignTokens.hairlineWidth)
                                .padding(.leading, 14)
                        }
                        chapterRow(album: album, chapter: chapter)
                    }
                }
            }
        }
        .background(isSelected ? JMDesignTokens.accent.opacity(0.06) : JMDesignTokens.cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                .strokeBorder(
                    isSelected ? JMDesignTokens.accent : JMDesignTokens.hairlineColor,
                    lineWidth: isSelected ? 1.5 : JMDesignTokens.hairlineWidth
                )
        )
    }

    private func albumHeader(
        album: DownloadedAlbum,
        chapters: [DownloadedChapter],
        progress: (completedPages: Int, totalPages: Int, byteSize: Int64),
        aggregateStatus: JMDownloadStatus?,
        isExpanded: Bool,
        isSelected: Bool,
        updateResult: JMAlbumUpdateCheckResult?
    ) -> some View {
        HStack(alignment: .top, spacing: 12) {
            if viewModel.isSelectionMode {
                Button {
                    viewModel.toggleSelection(album.albumId)
                } label: {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(isSelected ? JMDesignTokens.accent : .secondary)
                        .frame(width: 26, height: 88)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isSelected ? "取消选中" : "选中作品")
            }

            Button {
                if viewModel.isSelectionMode {
                    viewModel.toggleSelection(album.albumId)
                } else {
                    appState.navigate(to: .album(id: album.albumId, summary: viewModel.summary(for: album)))
                }
            } label: {
                BookshelfCoverView(album: album, chapters: chapters)
                    .frame(width: 66, height: 88)
                    .clipShape(RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                            .strokeBorder(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
                    )
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top, spacing: 6) {
                    Button {
                        if viewModel.isSelectionMode {
                            viewModel.toggleSelection(album.albumId)
                        } else {
                            appState.navigate(to: .album(id: album.albumId, summary: viewModel.summary(for: album)))
                        }
                    } label: {
                        Text(album.title.isEmpty ? "JM\(album.albumId)" : album.title)
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                    .buttonStyle(.plain)

                    Spacer(minLength: 4)

                    if !viewModel.isSelectionMode {
                        Button {
                            Task {
                                await viewModel.toggleFavorite(album)
                            }
                        } label: {
                            Image(systemName: album.isFavorite ? "heart.fill" : "heart")
                                .font(.subheadline)
                                .foregroundStyle(album.isFavorite ? JMDesignTokens.accent : .secondary)
                                .frame(width: 28, height: 28)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(album.isFavorite ? "取消收藏" : "收藏")
                    }
                }

                HStack(spacing: 6) {
                    Text("JM\(album.albumId)")
                        .font(.caption2.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)

                    if !album.author.isEmpty && album.author != JMConstants.defaultAuthor {
                        Text("· \(album.author)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                HStack(spacing: 6) {
                    if let aggregateStatus {
                        statusBadge(status: aggregateStatus)
                    } else if album.isFavorite {
                        badgePill(title: "已收藏", symbol: "heart.fill", color: JMDesignTokens.accent)
                    }

                    if let updateResult {
                        badgePill(
                            title: "有 \(updateResult.newChapters.count) 话新章节",
                            symbol: "sparkles",
                            color: .orange
                        )
                    }

                    if !chapters.isEmpty {
                        Text("\(chapters.count) 话 · \(progress.completedPages)/\(progress.totalPages) 页")
                            .font(.caption2)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }

                    if progress.byteSize > 0 {
                        Text(ByteCountFormatter.string(fromByteCount: progress.byteSize, countStyle: .file))
                            .font(.caption2)
                            .monospacedDigit()
                            .foregroundStyle(.tertiary)
                    }

                    Spacer(minLength: 0)
                }

                if !chapters.isEmpty && !viewModel.isSelectionMode {
                    HStack(spacing: 8) {
                        Button {
                            if let target = chapters.first(where: { $0.completedPages > 0 }) ?? chapters.first {
                                appState.navigate(to: .reader(viewModel.readerContext(for: album, chapter: target)))
                            }
                        } label: {
                            Label("离线阅读", systemImage: "book.fill")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(JMDesignTokens.accent, in: Capsule())
                        }
                        .buttonStyle(.plain)

                        if updateResult != nil {
                            Button {
                                Task {
                                    await viewModel.downloadNewChapters(for: album.albumId)
                                }
                            } label: {
                                Label("一键补下", systemImage: "arrow.down.circle.fill")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 5)
                                    .background(Color.orange, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }

                        if chapters.contains(where: { $0.status != .completed }) {
                            let isActive = chapters.contains { $0.status.isActiveOrPending }
                            Button {
                                Task {
                                    await viewModel.togglePauseResumeAlbum(album)
                                }
                            } label: {
                                Label(isActive ? "暂停" : "继续", systemImage: isActive ? "pause.fill" : "play.fill")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 5)
                                    .background(Color(.tertiarySystemFill), in: Capsule())
                                    .overlay(
                                        Capsule().strokeBorder(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
                                    )
                            }
                            .buttonStyle(.plain)
                        }

                        Spacer(minLength: 4)

                        Button {
                            withAnimation(.snappy(duration: 0.2)) {
                                viewModel.toggleExpanded(album.albumId)
                            }
                        } label: {
                            HStack(spacing: 3) {
                                Text(isExpanded ? "收起章节" : "展开章节")
                                Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            }
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(12)
    }

    // MARK: - Chapter Row

    private func chapterRow(album: DownloadedAlbum, chapter: DownloadedChapter) -> some View {
        let total = max(chapter.totalPages, chapter.completedPages)
        let titleText = chapter.chapterTitle.trimmingCharacters(in: .whitespacesAndNewlines)

        return HStack(spacing: 10) {
            Button {
                appState.navigate(to: .reader(viewModel.readerContext(for: album, chapter: chapter)))
            } label: {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text("第 \(chapter.chapterOrder) 话")
                            .font(.subheadline.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(.primary)

                        if !titleText.isEmpty {
                            Text(titleText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }

                        Spacer(minLength: 4)

                        statusBadge(status: chapter.status)
                    }

                    if chapter.status != .completed || total > 0 {
                        HStack(spacing: 8) {
                            ProgressView(value: chapter.progressFraction)
                                .tint(progressTint(for: chapter.status))
                                .frame(maxWidth: .infinity)

                            Text("\(chapter.completedPages)/\(total) 页")
                                .font(.caption2)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)

                            if chapter.byteSize > 0 {
                                Text(ByteCountFormatter.string(fromByteCount: chapter.byteSize, countStyle: .file))
                                    .font(.caption2)
                                    .monospacedDigit()
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    }

                    if let lastError = chapter.lastError, !lastError.isEmpty, chapter.status == .partialFailure {
                        Text(lastError)
                            .font(.caption2)
                            .foregroundStyle(JMDesignTokens.accent)
                            .lineLimit(1)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            chapterActionButton(chapter)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color(.tertiarySystemFill).opacity(0.45))
        .contextMenu {
            chapterContextMenuItems(album: album, chapter: chapter)
        }
    }

    @ViewBuilder
    private func chapterActionButton(_ chapter: DownloadedChapter) -> some View {
        switch chapter.status {
        case .queued, .downloading:
            Button {
                Task { await viewModel.togglePauseResumeChapter(chapter) }
            } label: {
                Image(systemName: "pause.circle.fill")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("暂停章节下载")
        case .paused:
            Button {
                Task { await viewModel.togglePauseResumeChapter(chapter) }
            } label: {
                Image(systemName: "play.circle.fill")
                    .font(.title3)
                    .foregroundStyle(JMDesignTokens.accent)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("继续章节下载")
        case .partialFailure:
            Button {
                Task { await viewModel.retryChapter(chapter) }
            } label: {
                Image(systemName: "arrow.clockwise.circle.fill")
                    .font(.title3)
                    .foregroundStyle(.orange)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("重试失败页")
        case .completed:
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
    }

    // MARK: - Context Menus

    @ViewBuilder
    private func albumContextMenuItems(album: DownloadedAlbum, chapters: [DownloadedChapter]) -> some View {
        Button {
            Task { await viewModel.verifyAlbumIntegrity(album) }
        } label: {
            Label("校验缺失或损坏页并单独补下", systemImage: "checkmark.shield")
        }

        if chapters.contains(where: { $0.status != .completed }) {
            let isActive = chapters.contains { $0.status.isActiveOrPending }
            Button {
                Task { await viewModel.togglePauseResumeAlbum(album) }
            } label: {
                Label(isActive ? "暂停下载" : "继续下载", systemImage: isActive ? "pause.fill" : "play.fill")
            }
        }

        if !chapters.isEmpty {
            Button {
                Task { await viewModel.exportAlbum(album, format: .cbz) }
            } label: {
                Label("打包导出 .cbz", systemImage: "doc.zipper")
            }

            Button {
                Task { await viewModel.exportAlbum(album, format: .pdf) }
            } label: {
                Label("合成导出 .pdf", systemImage: "doc.richtext")
            }
        }

        Button {
            Task { await viewModel.toggleFavorite(album) }
        } label: {
            Label(album.isFavorite ? "取消收藏" : "加入收藏", systemImage: album.isFavorite ? "heart.slash" : "heart")
        }

        Divider()

        Button(role: .destructive) {
            Task { await viewModel.deleteAlbum(album) }
        } label: {
            Label("删除本地文件", systemImage: "trash")
        }
    }

    @ViewBuilder
    private func chapterContextMenuItems(album: DownloadedAlbum, chapter: DownloadedChapter) -> some View {
        Button {
            Task { await viewModel.verifyChapterIntegrity(chapter) }
        } label: {
            Label("校验缺失或损坏页并单独补下", systemImage: "checkmark.shield")
        }

        if chapter.status != .completed {
            let isActive = chapter.status.isActiveOrPending
            Button {
                Task { await viewModel.togglePauseResumeChapter(chapter) }
            } label: {
                Label(
                    chapter.status == .partialFailure ? "重试失败页" : (isActive ? "暂停下载" : "继续下载"),
                    systemImage: chapter.status == .partialFailure ? "arrow.clockwise" : (isActive ? "pause.fill" : "play.fill")
                )
            }
        }

        Button {
            Task { await viewModel.exportChapter(album, chapter: chapter, format: .cbz) }
        } label: {
            Label("打包导出 .cbz", systemImage: "doc.zipper")
        }

        Button {
            Task { await viewModel.exportChapter(album, chapter: chapter, format: .pdf) }
        } label: {
            Label("合成导出 .pdf", systemImage: "doc.richtext")
        }

        Divider()

        Button(role: .destructive) {
            Task { await viewModel.deleteChapter(chapter) }
        } label: {
            Label("删除本地文件", systemImage: "trash")
        }
    }

    // MARK: - Badges & Overlays

    private func statusBadge(status: JMDownloadStatus) -> some View {
        let spec: (symbol: String, color: Color) = switch status {
        case .queued:
            ("clock", .secondary)
        case .downloading:
            ("arrow.down.circle.fill", JMDesignTokens.accent)
        case .paused:
            ("pause.circle", .orange)
        case .completed:
            ("checkmark.circle.fill", .green)
        case .partialFailure:
            ("exclamationmark.triangle.fill", .orange)
        }
        return badgePill(title: status.displayTitle, symbol: spec.symbol, color: spec.color)
    }

    private func badgePill(title: String, symbol: String, color: Color) -> some View {
        Label(title, systemImage: symbol)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                    .strokeBorder(color.opacity(0.32), lineWidth: JMDesignTokens.hairlineWidth)
            )
    }

    private func progressTint(for status: JMDownloadStatus) -> Color {
        switch status {
        case .completed:
            return .green
        case .partialFailure, .paused:
            return .orange
        case .queued, .downloading:
            return JMDesignTokens.accent
        }
    }

    @ViewBuilder
    private var emptyStateView: some View {
        let trimmedQuery = viewModel.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedQuery.isEmpty {
            ContentUnavailableView {
                Label("未找到匹配的离线作品", systemImage: "magnifyingglass")
            } description: {
                Text("当前筛选下没有匹配「\(trimmedQuery)」的标题、作者、JM 车牌号或标签")
            } actions: {
                Button("清除搜索") {
                    viewModel.searchQuery = ""
                }
                .buttonStyle(.borderedProminent)
                .tint(JMDesignTokens.accent)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let (title, symbol, message): (String, String, String) = switch viewModel.selectedFilter {
            case .all:
                ("暂无离线作品", "books.vertical", "下载完整个章节后将显示在此处，支持离线秒开与导出 .cbz / .pdf")
            case .downloading:
                ("暂无进行中的下载", "arrow.down.circle", "当前没有等待中、下载中或暂停的任务")
            case .favorite:
                ("暂无本地收藏", "heart", "可在作品详情页或书架卡片将喜欢的漫画加入本地收藏")
            }

            ContentUnavailableView {
                Label(title, systemImage: symbol)
            } description: {
                Text(message)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func exportProgressOverlay(message: String) -> some View {
        ZStack {
            Color.black.opacity(0.25)
                .ignoresSafeArea()

            VStack(spacing: 12) {
                ProgressView()
                    .tint(JMDesignTokens.accent)
                Text(message)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 20)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
            )
        }
    }

    private func bannerOverlay(message: String, isError: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(isError ? .orange : JMDesignTokens.accent)

            Text(message)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(2)

            Spacer(minLength: 4)

            Button {
                viewModel.dismissBanner()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
        )
        .padding(.horizontal, 16)
        .padding(.bottom, 76)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}

// MARK: - Offline-Capable Cover View

private struct BookshelfChapterRef: Sendable {
    let order: Int
    let id: String
}

private final class BookshelfThumbnailCache: @unchecked Sendable {
    static let shared = BookshelfThumbnailCache()

    private let cache: NSCache<NSString, UIImage>
    private let lock = NSLock()
    private var keysByAlbumId: [String: Set<String>] = [:]

    private init() {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 180
        cache.totalCostLimit = 24 * 1024 * 1024
        self.cache = cache
        Task { @MainActor [weak self] in
            JMOfflineCoverCacheTracker.shared.registerInvalidationHandler { albumId in
                self?.evict(albumId: albumId)
            }
        }
    }

    func object(forKey key: String) -> UIImage? {
        cache.object(forKey: key as NSString)
    }

    func setObject(_ image: UIImage, forKey key: String, albumId: String) {
        let cost: Int
        if let cgImage = image.cgImage {
            cost = max(1, cgImage.bytesPerRow * cgImage.height)
        } else {
            let scale = max(1.0, image.scale)
            cost = max(1, Int(image.size.width * scale) * Int(image.size.height * scale) * 4)
        }
        cache.setObject(image, forKey: key as NSString, cost: cost)
        lock.lock()
        keysByAlbumId[albumId, default: []].insert(key)
        lock.unlock()
    }

    func evict(albumId: String, keepingKey: String? = nil) {
        lock.lock()
        var existingKeys = keysByAlbumId[albumId] ?? []
        var keysToRemove: [String] = []
        for key in existingKeys where key != keepingKey {
            keysToRemove.append(key)
        }
        if let keepingKey, existingKeys.contains(keepingKey) {
            existingKeys = [keepingKey]
            keysByAlbumId[albumId] = existingKeys
        } else {
            keysByAlbumId.removeValue(forKey: albumId)
        }
        lock.unlock()

        for key in keysToRemove {
            cache.removeObject(forKey: key as NSString)
        }
    }
}

@MainActor
private struct BookshelfCoverView: View {
    private static let thumbnailMaxPixelSize = 240

    let album: DownloadedAlbum
    let chapters: [DownloadedChapter]

    private let coverTracker = JMOfflineCoverCacheTracker.shared

    @State private var localThumbnail: UIImage?
    @State private var didCheckLocal = false

    init(album: DownloadedAlbum, chapters: [DownloadedChapter]) {
        self.album = album
        self.chapters = chapters
        let revision = JMOfflineCoverCacheTracker.shared.revision(for: album.albumId)
        let key = Self.cacheKey(albumId: album.albumId, chapters: chapters, coverRevision: revision)
        if let cached = BookshelfThumbnailCache.shared.object(forKey: key) {
            _localThumbnail = State(initialValue: cached)
            _didCheckLocal = State(initialValue: true)
        }
    }

    private var currentCoverRevision: UInt64 {
        coverTracker.revision(for: album.albumId)
    }

    private var currentCacheKey: String {
        Self.cacheKey(albumId: album.albumId, chapters: chapters, coverRevision: currentCoverRevision)
    }

    var body: some View {
        Group {
            if let localThumbnail {
                Image(uiImage: localThumbnail)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else if didCheckLocal {
                JMCoverImageView(albumId: album.albumId, contentMode: .fill)
            } else {
                JMDesignTokens.secondarySurface
            }
        }
        .task(id: currentCacheKey) {
            await loadLocalFallbackIfAvailable(coverRevision: currentCoverRevision)
        }
    }

    private func loadLocalFallbackIfAvailable(coverRevision: UInt64) async {
        let albumId = album.albumId
        let albumTitle = album.title
        let cacheKey = Self.cacheKey(albumId: albumId, chapters: chapters, coverRevision: coverRevision)

        BookshelfThumbnailCache.shared.evict(albumId: albumId, keepingKey: cacheKey)

        if let cached = BookshelfThumbnailCache.shared.object(forKey: cacheKey) {
            localThumbnail = cached
            didCheckLocal = true
            return
        }

        let chapterRefs = chapters.map {
            BookshelfChapterRef(order: $0.chapterOrder, id: $0.chapterId)
        }

        let maxPixelSize = Self.thumbnailMaxPixelSize
        let worker = Task.detached(priority: .userInitiated) { () -> UIImage? in
            if Task.isCancelled { return nil }
            if let coverURL = JMOfflineLocator.existingCoverFileURL(
                albumId: albumId,
                albumTitle: albumTitle
            ),
            let data = try? Data(contentsOf: coverURL, options: .mappedIfSafe),
            let thumbnail = try? JMImageDescrambler.decodeThumbnailImage(data, maxPixelSize: maxPixelSize) {
                return thumbnail
            }

            for chapter in chapterRefs {
                if Task.isCancelled { return nil }
                let pages = JMOfflineLocator.localPageFileURLs(
                    albumId: albumId,
                    albumTitle: albumTitle,
                    chapterSort: chapter.order,
                    photoId: chapter.id
                )
                if Task.isCancelled { return nil }
                if let firstURL = pages.first,
                   let data = try? Data(contentsOf: firstURL, options: .mappedIfSafe),
                   let thumbnail = try? JMImageDescrambler.decodeThumbnailImage(data, maxPixelSize: maxPixelSize) {
                    return thumbnail
                }
            }
            return nil
        }

        let resolvedThumbnail = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }

        guard !Task.isCancelled else { return }
        if let resolvedThumbnail {
            BookshelfThumbnailCache.shared.setObject(resolvedThumbnail, forKey: cacheKey, albumId: albumId)
        }
        localThumbnail = resolvedThumbnail
        didCheckLocal = true
    }

    private static func cacheKey(
        albumId: String,
        chapters: [DownloadedChapter],
        coverRevision: UInt64
    ) -> String {
        let firstReadyChapterId = chapters.first(where: { $0.completedPages > 0 })?.chapterId ?? ""
        return "\(albumId)-\(chapters.count)-\(firstReadyChapterId)-r\(coverRevision)"
    }
}

// MARK: - Export Share Sheet

private struct ExportShareSheet: View {
    @Environment(\.dismiss) private var dismiss
    let archive: JMExportedArchive

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                VStack(spacing: 14) {
                    Image(systemName: archive.format == .cbz ? "doc.zipper" : "doc.richtext")
                        .font(.system(size: 36, weight: .semibold))
                        .foregroundStyle(JMDesignTokens.accent)
                        .frame(width: 68, height: 68)
                        .background(JMDesignTokens.accent.opacity(0.14), in: Circle())

                    VStack(spacing: 6) {
                        Text(archive.fileURL.lastPathComponent)
                            .font(.headline)
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.center)
                            .lineLimit(2)

                        Text("\(archive.format.displayTitle) · 共 \(archive.pageCount) 页 · \(ByteCountFormatter.string(fromByteCount: archive.byteSize, countStyle: .file))")
                            .font(.subheadline)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 16)
                .padding(.vertical, 20)
                .background(
                    JMDesignTokens.cardBackground,
                    in: RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                        .strokeBorder(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
                )

                ShareLink(item: archive.fileURL) {
                    Label("分享或存储到「文件」", systemImage: "square.and.arrow.up")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13)
                        .background(
                            JMDesignTokens.accent,
                            in: RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                        )
                }

                Spacer()
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(JMDesignTokens.surface)
            .navigationTitle("导出完成")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") {
                        dismiss()
                    }
                }
            }
        }
        .tint(JMDesignTokens.accent)
    }
}
