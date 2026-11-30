import SwiftUI

public struct AlbumDetailView: View {
    private struct PreviewCommentsTaskKey: Equatable {
        let albumId: String?
        let isOffline: Bool
    }

    private let appState: AppState
    @State private var viewModel: AlbumDetailViewModel
    @State private var isDownloadSheetPresented: Bool = false
    @State private var isCommentsSheetPresented: Bool = false
    @State private var pendingCommentAlbumId: String? = nil

    public init(appState: AppState, albumId: String, initialSummary: JMAlbumSummary? = nil) {
        self.appState = appState
        self._viewModel = State(
            initialValue: AlbumDetailViewModel(
                albumId: albumId,
                initialSummary: initialSummary,
                appState: appState,
                downloadManager: appState.downloadManager
            )
        )
    }

    public var body: some View {
        Group {
            if let detail = viewModel.detail {
                detailScrollView(detail: detail)
            } else if viewModel.isLoading {
                loadingStateView
            } else if let errorMessage = viewModel.errorMessage {
                errorStateView(message: errorMessage)
            } else {
                loadingStateView
            }
        }
        .navigationTitle("JM\(viewModel.resolvedAlbumId)")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    JMHaptics.lightImpact()
                    Task {
                        await viewModel.toggleLike()
                    }
                } label: {
                    Image(systemName: viewModel.isLiked ? "hand.thumbsup.fill" : "hand.thumbsup")
                        .foregroundStyle(viewModel.isLiked ? JMDesignTokens.accent : .primary)
                }
                .disabled(viewModel.isTogglingLike)
                .accessibilityLabel(viewModel.isLiked ? "已点赞" : "点赞作品")

                Button {
                    JMHaptics.lightImpact()
                    Task {
                        await viewModel.toggleFavorite()
                    }
                } label: {
                    Image(systemName: viewModel.isFavorite ? "heart.fill" : "heart")
                        .foregroundStyle(viewModel.isFavorite ? JMDesignTokens.accent : .primary)
                }
                .disabled(viewModel.isTogglingFavorite || (!appState.isLoggedIn && appState.downloadManager == nil))
                .accessibilityLabel(viewModel.isFavorite ? "取消收藏" : "收藏作品")
            }
        }
        .task(id: viewModel.albumId) {
            await viewModel.load()
        }
        .task(id: PreviewCommentsTaskKey(
            albumId: viewModel.detail?.id,
            isOffline: viewModel.isOfflineDetail
        )) {
            if viewModel.detail != nil, !viewModel.isOfflineDetail {
                await viewModel.loadPreviewComments()
            }
        }
        .task(id: appState.chapterStatuses) {
            if viewModel.detail != nil {
                await viewModel.refreshDownloadedChaptersCache()
            }
        }
        .onChange(of: appState.currentUser?.uid) { _, _ in
            Task {
                await viewModel.handleAuthStateChanged()
            }
        }
        .sheet(isPresented: $isDownloadSheetPresented) {
            if let detail = viewModel.detail {
                ChapterDownloadSheet(appState: appState, album: detail)
            }
        }
        .sheet(isPresented: $isCommentsSheetPresented, onDismiss: {
            if let targetId = pendingCommentAlbumId {
                pendingCommentAlbumId = nil
                appState.navigate(to: .album(id: targetId, summary: nil))
            }
        }) {
            AlbumCommentsView(
                appState: appState,
                albumId: viewModel.resolvedAlbumId,
                albumTitle: viewModel.resolvedTitle,
                initialTotalCount: viewModel.resolvedCommentTotal,
                isPresentedInSheet: true,
                onSelectAlbum: { targetId in
                    pendingCommentAlbumId = targetId
                    isCommentsSheetPresented = false
                },
                onCommentsChanged: { total, items in
                    viewModel.applyCommentsSnapshot(total: total, items: items)
                }
            )
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        }
        .overlay(alignment: .bottom) {
            if let toastMessage = viewModel.toastMessage {
                toastOverlay(message: toastMessage)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: viewModel.toastMessage)
    }

    // MARK: - Main Detail Content

    private func detailScrollView(detail: JMAlbumDetail) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 20) {
                if let errorMessage = viewModel.errorMessage {
                    refreshErrorBanner(message: errorMessage)
                } else if viewModel.isOfflineDetail {
                    offlineDetailBanner
                }

                heroHeaderSection
                statsGridSection(detail: detail)
                primaryActionBar(detail: detail)

                if !viewModel.trimmedDescription.isEmpty {
                    descriptionSection(text: viewModel.trimmedDescription)
                }

                if hasMetadataChips(detail: detail) {
                    metadataChipsSection(detail: detail)
                }

                chaptersSection(chapters: viewModel.sortedChapters)

                commentsPreviewSection

                if !detail.relatedList.isEmpty {
                    relatedListSection(items: detail.relatedList)
                }
            }
            .padding(16)
        }
        .refreshable {
            await viewModel.load(force: true)
            await viewModel.loadPreviewComments(force: true)
        }
    }

    // MARK: - Hero Header

    private var heroHeaderSection: some View {
        HStack(alignment: .top, spacing: 14) {
            JMCoverImageView(albumId: viewModel.resolvedAlbumId, contentMode: .fill)
                .frame(width: 120)
                .aspectRatio(3.0 / 4.0, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                        .stroke(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
                )

            VStack(alignment: .leading, spacing: 10) {
                copyableIdPill

                Text(viewModel.resolvedTitle)
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)

                if !viewModel.displayAuthors.isEmpty {
                    JMFlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                        ForEach(viewModel.displayAuthors, id: \.self) { author in
                            if viewModel.isSearchableAuthor(author) {
                                Button {
                                    appState.openHomeSearch(query: author, sort: .latest)
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: "person")
                                            .font(.caption2)
                                        Text(author)
                                            .font(.caption.weight(.medium))
                                    }
                                    .foregroundStyle(.primary)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 5)
                                    .background(
                                        RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                                            .fill(Color(.secondarySystemBackground))
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                                            .stroke(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var copyableIdPill: some View {
        Button {
            JMHaptics.lightImpact()
            viewModel.copyAlbumId()
        } label: {
            HStack(spacing: 5) {
                Text("JM\(viewModel.resolvedAlbumId)")
                    .font(.caption.weight(.bold))
                    .monospacedDigit()
                Image(systemName: viewModel.copiedIdFeedback ? "checkmark" : "doc.on.doc")
                    .font(.caption2.weight(.semibold))
            }
            .foregroundStyle(viewModel.copiedIdFeedback ? JMDesignTokens.accent : .primary)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                    .fill(viewModel.copiedIdFeedback ? JMDesignTokens.accent.opacity(0.08) : Color(.secondarySystemBackground))
            )
            .overlay(
                RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                    .stroke(
                        viewModel.copiedIdFeedback ? JMDesignTokens.accent : JMDesignTokens.hairlineColor,
                        lineWidth: JMDesignTokens.hairlineWidth
                    )
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Stats Grid

    private func statsGridSection(detail: JMAlbumDetail) -> some View {
        let viewsText = detail.totalViews.trimmingCharacters(in: .whitespacesAndNewlines)

        return HStack(spacing: 0) {
            statCell(
                label: "浏览",
                value: viewsText.isEmpty ? "0" : viewsText,
                systemImage: "eye"
            )
            hairlineVerticalDivider
            Button {
                JMHaptics.lightImpact()
                Task {
                    await viewModel.toggleLike()
                }
            } label: {
                VStack(spacing: 4) {
                    HStack(spacing: 4) {
                        Image(systemName: viewModel.isLiked ? "hand.thumbsup.fill" : "hand.thumbsup")
                            .font(.caption2)
                            .foregroundStyle(viewModel.isLiked ? JMDesignTokens.accent : .secondary)
                        Text(viewModel.isLiked ? "已赞" : "爱心")
                            .font(.caption2)
                            .foregroundStyle(viewModel.isLiked ? JMDesignTokens.accent : .secondary)
                    }
                    Text(viewModel.displayLikesText)
                        .font(.subheadline.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(viewModel.isLiked ? JMDesignTokens.accent : .primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(viewModel.isTogglingLike)
            hairlineVerticalDivider
            statCell(
                label: "页数",
                value: "\(detail.pageCount)",
                systemImage: "doc.plaintext"
            )
            hairlineVerticalDivider
            statCell(
                label: "章节",
                value: "\(viewModel.sortedChapters.count)",
                systemImage: "books.vertical"
            )
        }
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                .fill(Color(.secondarySystemBackground).opacity(0.6))
        )
        .overlay(
            RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                .stroke(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
        )
    }

    private func statCell(label: String, value: String, systemImage: String) -> some View {
        VStack(spacing: 4) {
            HStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(label)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Text(value)
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity)
    }

    private var hairlineVerticalDivider: some View {
        Rectangle()
            .fill(JMDesignTokens.hairlineColor)
            .frame(width: JMDesignTokens.hairlineWidth, height: 28)
    }

    // MARK: - Primary Actions

    private func primaryActionBar(detail: JMAlbumDetail) -> some View {
        let historyEntry = appState.historyEntry(forAlbumId: viewModel.resolvedAlbumId)
        let resumeTarget: (chapter: JMChapterSummary, pageIndex: Int, sort: Int)? = {
            guard let historyEntry, !historyEntry.lastChapterId.isEmpty else { return nil }
            let matchedChapter = viewModel.sortedChapters.first(where: {
                $0.id == historyEntry.lastChapterId
                    || (Int($0.id) != nil && Int($0.id) == Int(historyEntry.lastChapterId))
            }) ?? viewModel.sortedChapters.first(where: { $0.sort == historyEntry.lastChapterSort })
                ?? JMChapterSummary(
                    id: historyEntry.lastChapterId,
                    sort: historyEntry.lastChapterSort,
                    name: historyEntry.lastChapterTitle
                )
            return (matchedChapter, historyEntry.lastPageIndex, historyEntry.lastChapterSort)
        }()

        let targetChapter = resumeTarget?.chapter ?? viewModel.primaryChapter
        let targetPageIndex = resumeTarget?.pageIndex ?? 0
        let readButtonTitle: String = {
            if let resumeTarget {
                return "继续阅读 (第 \(resumeTarget.sort) 话)"
            }
            return "开始阅读"
        }()

        return HStack(spacing: 10) {
            Button {
                if let targetChapter {
                    appState.navigate(
                        to: .reader(
                            viewModel.readerContext(for: targetChapter, initialPageIndex: targetPageIndex)
                        )
                    )
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "book.fill")
                    Text(readButtonTitle)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(
                    RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                        .fill(targetChapter == nil ? Color.secondary.opacity(0.35) : JMDesignTokens.accent)
                )
            }
            .buttonStyle(.plain)
            .disabled(targetChapter == nil)

            Button {
                isDownloadSheetPresented = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.down.circle")
                    Text("选章离线下载")
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(
                    RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                        .fill(JMDesignTokens.cardBackground)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                        .stroke(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
                )
            }
            .buttonStyle(.plain)
            .disabled(detail.chapters.isEmpty)
        }
    }

    // MARK: - Description

    private func descriptionSection(text: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                sectionHeaderTitle("简介")
                Spacer()
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        viewModel.isDescriptionExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(viewModel.isDescriptionExpanded ? "收起" : "展开")
                        Image(systemName: viewModel.isDescriptionExpanded ? "chevron.up" : "chevron.down")
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(JMDesignTokens.accent)
                }
                .buttonStyle(.plain)
            }

            Text(text)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(viewModel.isDescriptionExpanded ? nil : 4)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(
            RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                .stroke(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
        )
    }

    // MARK: - Tags, Works & Actors

    private func hasMetadataChips(detail: JMAlbumDetail) -> Bool {
        !cleanTokens(detail.works).isEmpty
            || !cleanTokens(detail.actors).isEmpty
            || !cleanTokens(detail.tags).isEmpty
    }

    private func metadataChipsSection(detail: JMAlbumDetail) -> some View {
        let works = cleanTokens(detail.works)
        let actors = cleanTokens(detail.actors)
        let tags = cleanTokens(detail.tags)

        return VStack(alignment: .leading, spacing: 12) {
            if !works.isEmpty {
                chipGroup(title: "原作", systemImage: "sparkles.rectangle.stack", items: works)
            }
            if !actors.isEmpty {
                chipGroup(title: "角色", systemImage: "person.2", items: actors)
            }
            if !tags.isEmpty {
                chipGroup(title: "标签", systemImage: "tag", items: tags)
            }
        }
    }

    private func chipGroup(title: String, systemImage: String, items: [String]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(JMDesignTokens.accent)
                sectionHeaderTitle(title)
            }

            JMFlowLayout(horizontalSpacing: 8, verticalSpacing: 8) {
                ForEach(items, id: \.self) { item in
                    Button {
                        appState.openHomeSearch(query: item, sort: .latest)
                    } label: {
                        Text(item)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(
                                RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                                    .fill(Color(.secondarySystemBackground).opacity(0.85))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                                    .stroke(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: - Chapters

    private func chaptersSection(chapters: [JMChapterSummary]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                sectionHeaderTitle("章节目录")
                Spacer()
                Text("共 \(chapters.count) 话")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

            VStack(spacing: 0) {
                if chapters.isEmpty {
                    Text("暂无章节信息")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 14)
                } else {
                    ForEach(Array(chapters.enumerated()), id: \.element.id) { index, chapter in
                        if index > 0 {
                            Rectangle()
                                .fill(JMDesignTokens.hairlineColor)
                                .frame(height: JMDesignTokens.hairlineWidth)
                        }
                        chapterRow(chapter)
                    }
                }
            }
            .background(
                RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                    .fill(JMDesignTokens.cardBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                    .stroke(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
            )
        }
    }

    private func chapterRow(_ chapter: JMChapterSummary) -> some View {
        let liveStatus = appState.chapterStatus(albumId: viewModel.resolvedAlbumId, chapterId: chapter.id)
        let snapshot = appState.chapterSnapshot(albumId: viewModel.resolvedAlbumId, chapterId: chapter.id)
        let isDownloaded = liveStatus == nil && viewModel.isChapterDownloaded(chapter)
        let isQueued = appState.isChapterQueued(albumId: viewModel.resolvedAlbumId, chapterId: chapter.id)
        let resumePage = appState.resumePageIndex(forAlbumId: viewModel.resolvedAlbumId, chapterId: chapter.id)

        return Button {
            appState.navigate(
                to: .reader(
                    viewModel.readerContext(for: chapter, initialPageIndex: resumePage)
                )
            )
        } label: {
            HStack(spacing: 10) {
                Text("第 \(chapter.sort) 话")
                    .font(.subheadline.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(.primary)

                if let subtitle = meaningfulChapterTitle(chapter) {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                if resumePage > 0 {
                    Text("读至 P.\(resumePage + 1)")
                        .font(.caption2.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(JMDesignTokens.accent)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                                .fill(JMDesignTokens.accent.opacity(0.12))
                        )
                }

                if let liveStatus {
                    liveChapterStatusBadge(status: liveStatus, snapshot: snapshot)
                } else if isDownloaded {
                    chapterStatusBadge(title: "已离线", systemImage: "checkmark.circle.fill", color: .green)
                } else if isQueued {
                    chapterStatusBadge(title: "队列中", systemImage: "clock.arrow.circlepath", color: JMDesignTokens.accent)
                }

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                Task {
                    await viewModel.verifyChapterIntegrity(chapter: chapter, appState: appState)
                }
            } label: {
                Label("校验缺失或损坏页并单独补下", systemImage: "checkmark.shield")
            }

            if let detail = viewModel.detail {
                if liveStatus == nil || liveStatus == .paused || liveStatus == .partialFailure {
                    Button {
                        _ = appState.enqueueDownloads(album: detail, chapters: [chapter])
                        viewModel.showToast("已加入第 \(chapter.sort) 话下载队列")
                    } label: {
                        Label(liveStatus == nil ? "离线下载本话" : "继续下载本话", systemImage: "arrow.down.circle")
                    }
                } else if liveStatus?.isActiveOrPending == true, let manager = appState.downloadManager {
                    Button {
                        let albumId = viewModel.resolvedAlbumId
                        Task {
                            await manager.pauseChapter(albumId: albumId, chapterId: chapter.id)
                            await appState.refreshDownloadState()
                        }
                    } label: {
                        Label("暂停本话下载", systemImage: "pause.fill")
                    }
                }
            }

            Button {
                appState.navigate(to: .bookshelf)
            } label: {
                Label("前往离线书架", systemImage: "books.vertical")
            }
        }
    }

    @ViewBuilder
    private func liveChapterStatusBadge(
        status: JMDownloadStatus,
        snapshot: JMChapterDownloadSnapshot?
    ) -> some View {
        switch status {
        case .completed:
            chapterStatusBadge(title: "已离线", systemImage: "checkmark.circle.fill", color: .green)
        case .downloading:
            let progressText: String = {
                if let snapshot, snapshot.totalPages > 0 {
                    return "下载中 \(snapshot.completedPages)/\(snapshot.totalPages)"
                }
                return status.displayTitle
            }()
            chapterStatusBadge(title: progressText, systemImage: "arrow.down.circle.fill", color: JMDesignTokens.accent)
        case .queued:
            chapterStatusBadge(title: status.displayTitle, systemImage: "clock", color: JMDesignTokens.accent)
        case .paused:
            chapterStatusBadge(title: status.displayTitle, systemImage: "pause.circle", color: .orange)
        case .partialFailure:
            chapterStatusBadge(title: status.displayTitle, systemImage: "exclamationmark.triangle.fill", color: .orange)
        }
    }

    private var offlineDetailBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "internaldrive")
                .foregroundStyle(JMDesignTokens.accent)
            Text("离线模式 · 来自本地已保存的章节目录")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            Spacer()
            Button("书架") {
                appState.navigate(to: .bookshelf)
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(JMDesignTokens.accent)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                .fill(Color(.secondarySystemBackground))
        )
        .overlay(
            RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                .stroke(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
        )
    }

    private func chapterStatusBadge(title: String, systemImage: String, color: Color) -> some View {
        Label(title, systemImage: systemImage)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                    .fill(color.opacity(0.10))
            )
            .overlay(
                RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                    .stroke(color.opacity(0.35), lineWidth: JMDesignTokens.hairlineWidth)
            )
    }

    // MARK: - Comments Preview

    private var commentsPreviewSection: some View {
        let total = viewModel.resolvedCommentTotal
        let previews = Array(viewModel.previewComments.prefix(3))

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                HStack(spacing: 6) {
                    sectionHeaderTitle("评论区")
                    if total > 0 {
                        Text("\(total)")
                            .font(.caption.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button {
                    isCommentsSheetPresented = true
                } label: {
                    HStack(spacing: 3) {
                        Text("查看全部")
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(JMDesignTokens.accent)
                }
                .buttonStyle(.plain)
            }

            VStack(alignment: .leading, spacing: 0) {
                if viewModel.isLoadingPreviewComments && previews.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                            .tint(JMDesignTokens.accent)
                        Text("正在加载精选评论...")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                } else if previews.isEmpty {
                    Button {
                        isCommentsSheetPresented = true
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "bubble.left.and.bubble.right")
                                .font(.subheadline)
                                .foregroundStyle(JMDesignTokens.accent)
                            Text(viewModel.isOfflineDetail ? "离线模式下可点此查看或发表评论" : "暂无评论，去发表第一条评论吧")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                        .padding(14)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                } else {
                    ForEach(Array(previews.enumerated()), id: \.element.id) { index, item in
                        if index > 0 {
                            Rectangle()
                                .fill(JMDesignTokens.hairlineColor)
                                .frame(height: JMDesignTokens.hairlineWidth)
                        }
                        previewCommentRow(item)
                    }
                }

                Rectangle()
                    .fill(JMDesignTokens.hairlineColor)
                    .frame(height: JMDesignTokens.hairlineWidth)

                Button {
                    isCommentsSheetPresented = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "square.and.pencil")
                            .font(.caption.weight(.semibold))
                        Text(total > 0 ? "查看全部 \(total) 条评论 / 发表评论" : "查看全部评论 / 发表评论")
                            .font(.caption.weight(.semibold))
                            .monospacedDigit()
                    }
                    .foregroundStyle(JMDesignTokens.accent)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 11)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .background(
                RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                    .fill(JMDesignTokens.cardBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                    .stroke(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
            )
        }
    }

    private func previewCommentRow(_ comment: JMCommentItem) -> some View {
        let author = AlbumCommentsViewModel.displayName(for: comment)
        let currentAlbumId = viewModel.resolvedAlbumId
        let plates = JMCommentCarPlateParser.extractAlbumIds(from: comment.content).filter { candidate in
            candidate != currentAlbumId && !(Int(candidate) != nil && Int(candidate) == Int(currentAlbumId))
        }

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(author)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if !comment.createdAtText.isEmpty {
                    Text(comment.createdAtText)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }

            if !comment.content.isEmpty {
                Text(comment.content)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !plates.isEmpty {
                JMFlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                    ForEach(plates.prefix(3), id: \.self) { targetId in
                        Button {
                            appState.navigate(to: .album(id: targetId, summary: nil))
                        } label: {
                            Text("JM\(targetId) →")
                                .font(.caption2.weight(.semibold))
                                .monospacedDigit()
                                .foregroundStyle(JMDesignTokens.accent)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(
                                    JMDesignTokens.accent.opacity(0.12),
                                    in: Capsule(style: .continuous)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture {
            isCommentsSheetPresented = true
        }
    }

    // MARK: - Related List

    private func relatedListSection(items: [JMAlbumSummary]) -> some View {
        let columns = [
            GridItem(.flexible(), spacing: 12),
            GridItem(.flexible(), spacing: 12)
        ]

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                sectionHeaderTitle("相关推荐")
                Spacer()
                Text("\(items.count)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

            LazyVGrid(columns: columns, spacing: 14) {
                ForEach(items) { item in
                    Button {
                        appState.navigate(to: .album(id: item.id, summary: item))
                    } label: {
                        JMAlbumCardView(album: item)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: - Loading / Error / Toast States

    private var loadingStateView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if viewModel.initialSummary != nil {
                    heroHeaderSection
                    JMAlbumDetailSkeletonView(showsHero: false)
                } else {
                    JMAlbumDetailSkeletonView()
                }
            }
            .padding(16)
        }
    }

    private func errorStateView(message: String) -> some View {
        ScrollView {
            VStack(spacing: 20) {
                if viewModel.initialSummary != nil {
                    heroHeaderSection
                }

                VStack(spacing: 14) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.largeTitle)
                        .foregroundStyle(JMDesignTokens.accent)

                    Text("作品详情加载失败")
                        .font(.headline)

                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 12)

                    Button {
                        Task {
                            await viewModel.load(force: true)
                        }
                    } label: {
                        Label("重试", systemImage: "arrow.clockwise")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 10)
                            .background(
                                RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                                    .fill(JMDesignTokens.accent)
                            )
                    }
                    .buttonStyle(.plain)
                }
                .frame(maxWidth: .infinity)
                .padding(24)
                .overlay(
                    RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                        .stroke(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
                )
            }
            .padding(16)
        }
    }

    private func refreshErrorBanner(message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.circle")
                .foregroundStyle(JMDesignTokens.accent)
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Spacer()
            Button("重试") {
                Task {
                    await viewModel.load(force: true)
                }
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
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                .fill(JMDesignTokens.accent.opacity(0.06))
        )
        .overlay(
            RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                .stroke(JMDesignTokens.accent.opacity(0.3), lineWidth: JMDesignTokens.hairlineWidth)
        )
    }

    private func toastOverlay(message: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(JMDesignTokens.accent)
            Text(message)
                .font(.caption.weight(.semibold))
                .monospacedDigit()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .jmLiquidGlass(in: Capsule(style: .continuous))
        .padding(.bottom, 16)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    // MARK: - Helpers

    private func sectionHeaderTitle(_ title: String) -> some View {
        Text(title)
            .font(.subheadline.weight(.bold))
            .foregroundStyle(.primary)
    }

    private func cleanTokens(_ raw: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for item in raw {
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }

    private func meaningfulChapterTitle(_ chapter: JMChapterSummary) -> String? {
        let trimmed = chapter.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let redundant = Set([
            "第\(chapter.sort)话",
            "第\(chapter.sort)話",
            "第 \(chapter.sort) 话",
            "第 \(chapter.sort) 話"
        ])
        return redundant.contains(trimmed) ? nil : trimmed
    }
}
