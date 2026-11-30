import SwiftUI

public struct ChapterDownloadSheet: View {
    @Environment(\.dismiss) private var dismiss

    private let appState: AppState
    private let album: JMAlbumDetail
    private let chapters: [JMChapterSummary]

    @State private var selectedChapterIds: Set<String>
    @State private var scannedDownloadedChapterIds: Set<String> = []

    public init(appState: AppState, album: JMAlbumDetail) {
        self.appState = appState
        self.album = album

        let sorted = album.chapters.sorted { $0.sort < $1.sort }
        self.chapters = sorted

        if sorted.count == 1, let onlyChapter = sorted.first {
            let liveStatus = appState.chapterStatus(albumId: album.id, chapterId: onlyChapter.id)
            let queued = appState.isChapterQueued(albumId: album.id, chapterId: onlyChapter.id)
            let canSelect: Bool
            if let liveStatus {
                canSelect = (liveStatus == .paused || liveStatus == .partialFailure)
            } else {
                canSelect = !queued
            }
            if canSelect {
                self._selectedChapterIds = State(initialValue: [onlyChapter.id])
            } else {
                self._selectedChapterIds = State(initialValue: [])
            }
        } else {
            self._selectedChapterIds = State(initialValue: [])
        }
    }

    private var selectableChapterIds: [String] {
        chapters.compactMap { chapter in
            isSelectable(chapter) ? chapter.id : nil
        }
    }

    private var selectedChapters: [JMChapterSummary] {
        chapters.filter { selectedChapterIds.contains($0.id) && isSelectable($0) }
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                toolbarHeader
                Rectangle()
                    .fill(JMDesignTokens.hairlineColor)
                    .frame(height: JMDesignTokens.hairlineWidth)

                if chapters.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "tray")
                            .font(.title2)
                            .foregroundStyle(.secondary)
                        Text("暂无可下载章节")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 48)
                } else {
                    List {
                        ForEach(chapters) { chapter in
                            chapterRow(chapter)
                                .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16))
                                .listRowSeparatorTint(JMDesignTokens.hairlineColor)
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("选章离线下载")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        dismiss()
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                bottomActionBar
            }
            .task(id: album.id) {
                await scanDownloadedChaptersOffMainActor()
            }
        }
    }

    private var toolbarHeader: some View {
        HStack(spacing: 12) {
            Text("已选 \(selectedChapters.count) / \(chapters.count) 话")
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()

            Spacer()

            HStack(spacing: 8) {
                quickActionButton("全选", disabled: selectableChapterIds.isEmpty) {
                    selectedChapterIds = Set(selectableChapterIds)
                }
                quickActionButton("反选", disabled: selectableChapterIds.isEmpty) {
                    for id in selectableChapterIds {
                        if selectedChapterIds.contains(id) {
                            selectedChapterIds.remove(id)
                        } else {
                            selectedChapterIds.insert(id)
                        }
                    }
                }
                quickActionButton("清空", disabled: selectedChapterIds.isEmpty) {
                    selectedChapterIds.removeAll()
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(Color(.systemBackground))
    }

    private func quickActionButton(_ title: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .font(.caption.weight(.medium))
            .foregroundStyle(disabled ? Color.secondary.opacity(0.45) : Color.primary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .overlay(
                RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                    .stroke(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
            )
            .disabled(disabled)
    }

    private func chapterRow(_ chapter: JMChapterSummary) -> some View {
        let liveStatus = appState.chapterStatus(albumId: album.id, chapterId: chapter.id)
        let snapshot = appState.chapterSnapshot(albumId: album.id, chapterId: chapter.id)
        let downloaded = isDownloaded(chapter)
        let queued = isQueued(chapter)
        let selectable = isSelectable(chapter)
        let isSelected = selectedChapterIds.contains(chapter.id) && selectable

        return Button {
            guard selectable else { return }
            if selectedChapterIds.contains(chapter.id) {
                selectedChapterIds.remove(chapter.id)
            } else {
                selectedChapterIds.insert(chapter.id)
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: checkmarkSymbol(selectable: selectable, isSelected: isSelected))
                    .font(.title3)
                    .foregroundStyle(checkmarkColor(selectable: selectable, isSelected: isSelected))

                VStack(alignment: .leading, spacing: 2) {
                    Text("第 \(chapter.sort) 话")
                        .font(.subheadline.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(selectable ? .primary : .secondary)

                    if let subtitle = meaningfulChapterTitle(chapter) {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }

                Spacer()

                if let liveStatus {
                    liveStatusBadge(status: liveStatus, snapshot: snapshot)
                } else if downloaded {
                    statusBadge(title: "已离线", systemImage: "checkmark.circle.fill", color: .green)
                } else if queued {
                    statusBadge(title: "队列中", systemImage: "clock.arrow.circlepath", color: JMDesignTokens.accent)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!selectable)
    }

    @ViewBuilder
    private func liveStatusBadge(
        status: JMDownloadStatus,
        snapshot: JMChapterDownloadSnapshot?
    ) -> some View {
        switch status {
        case .completed:
            statusBadge(title: "已离线", systemImage: "checkmark.circle.fill", color: .green)
        case .downloading:
            let label = (snapshot?.totalPages ?? 0) > 0
                ? "下载中 \(snapshot?.completedPages ?? 0)/\(snapshot?.totalPages ?? 0)"
                : status.displayTitle
            statusBadge(title: label, systemImage: "arrow.down.circle.fill", color: JMDesignTokens.accent)
        case .queued:
            statusBadge(title: status.displayTitle, systemImage: "clock", color: JMDesignTokens.accent)
        case .paused:
            statusBadge(title: status.displayTitle, systemImage: "pause.circle", color: .orange)
        case .partialFailure:
            statusBadge(title: status.displayTitle, systemImage: "exclamationmark.triangle.fill", color: .orange)
        }
    }

    private var bottomActionBar: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(JMDesignTokens.hairlineColor)
                .frame(height: JMDesignTokens.hairlineWidth)

            Button {
                let ordered = selectedChapters
                guard !ordered.isEmpty else { return }
                _ = appState.enqueueDownloads(album: album, chapters: ordered)
                dismiss()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.down.to.line.compact")
                    Text("加入离线队列 (\(selectedChapters.count))")
                        .monospacedDigit()
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 13)
                .background(
                    RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                        .fill(selectedChapters.isEmpty ? Color.secondary.opacity(0.35) : JMDesignTokens.accent)
                )
            }
            .disabled(selectedChapters.isEmpty)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(.regularMaterial)
        }
    }

    private func statusBadge(title: String, systemImage: String, color: Color) -> some View {
        Label(title, systemImage: systemImage)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                    .fill(color.opacity(0.10))
            )
            .overlay(
                RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                    .stroke(color.opacity(0.35), lineWidth: JMDesignTokens.hairlineWidth)
            )
    }

    private func checkmarkSymbol(selectable: Bool, isSelected: Bool) -> String {
        if !selectable {
            return "checkmark.circle"
        }
        return isSelected ? "checkmark.circle.fill" : "circle"
    }

    private func checkmarkColor(selectable: Bool, isSelected: Bool) -> Color {
        if !selectable {
            return Color.secondary.opacity(0.45)
        }
        return isSelected ? JMDesignTokens.accent : .secondary
    }

    private func isDownloaded(_ chapter: JMChapterSummary) -> Bool {
        if let liveStatus = appState.chapterStatus(albumId: album.id, chapterId: chapter.id) {
            return liveStatus == .completed
        }
        return scannedDownloadedChapterIds.contains(chapter.id)
    }

    private func scanDownloadedChaptersOffMainActor() async {
        let albumId = album.id
        let albumTitle = album.name
        let chaptersToScan = chapters.filter { chapter in
            appState.chapterStatus(albumId: albumId, chapterId: chapter.id) == nil
        }
        guard !chaptersToScan.isEmpty else {
            scannedDownloadedChapterIds = []
            return
        }

        let foundIds = await Task.detached(priority: .utility) {
            var found = Set<String>()
            for chapter in chaptersToScan {
                if Task.isCancelled { break }
                if JMOfflineLocator.isChapterDownloaded(
                    albumId: albumId,
                    albumTitle: albumTitle,
                    chapterSort: chapter.sort,
                    photoId: chapter.id
                ) {
                    found.insert(chapter.id)
                }
            }
            return found
        }.value

        guard !Task.isCancelled else { return }
        scannedDownloadedChapterIds = foundIds
        if !foundIds.isEmpty {
            selectedChapterIds.subtract(foundIds)
        }
    }

    private func isQueued(_ chapter: JMChapterSummary) -> Bool {
        appState.isChapterQueued(albumId: album.id, chapterId: chapter.id)
    }

    private func isSelectable(_ chapter: JMChapterSummary) -> Bool {
        if let liveStatus = appState.chapterStatus(albumId: album.id, chapterId: chapter.id) {
            return liveStatus == .paused || liveStatus == .partialFailure
        }
        return !isDownloaded(chapter) && !isQueued(chapter)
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
