import Observation
import SwiftUI
import UIKit

// MARK: - Comments ViewModel

@MainActor
@Observable
public final class AlbumCommentsViewModel {
    public let albumId: String

    public private(set) var comments: [JMCommentItem] = []
    public private(set) var totalCount: Int
    public private(set) var currentPage: Int = 0
    public private(set) var hasMore: Bool = false
    public private(set) var isLoading: Bool = false
    public private(set) var isLoadingMore: Bool = false
    public private(set) var errorMessage: String?
    public private(set) var paginationErrorMessage: String?
    public private(set) var isSubmitting: Bool = false
    public private(set) var deletingCommentIds: Set<String> = []
    public private(set) var deletedCommentIds: Set<String> = []

    public var composerText: String = ""
    public var replyTarget: JMCommentItem?
    public var composerErrorMessage: String?
    public var toastMessage: String?

    private let apiClient: JMApiClient
    private let normalizedAlbumId: String
    private var hasLoadedOnce: Bool = false
    private var loadGeneration: UInt64 = 0
    private var toastTask: Task<Void, Never>?
    private let onCommentsChanged: (@MainActor (Int, [JMCommentItem]) -> Void)?

    public init(
        albumId: String,
        initialTotalCount: Int = 0,
        apiClient: JMApiClient = .shared,
        onCommentsChanged: (@MainActor (Int, [JMCommentItem]) -> Void)? = nil
    ) {
        self.albumId = albumId
        self.totalCount = max(0, initialTotalCount)
        self.apiClient = apiClient
        self.onCommentsChanged = onCommentsChanged
        let trimmed = albumId.trimmingCharacters(in: .whitespacesAndNewlines)
        self.normalizedAlbumId = (try? JMIdentifier.parse(trimmed)) ?? trimmed
    }

    public var visibleComments: [JMCommentItem] {
        comments.filter { !deletedCommentIds.contains($0.id) }
    }

    public func visibleReplies(for comment: JMCommentItem) -> [JMCommentItem] {
        comment.replies.filter { !deletedCommentIds.contains($0.id) }
    }

    public func extractedCarPlates(from content: String) -> [String] {
        let currentInt = Int(normalizedAlbumId)
        return JMCommentCarPlateParser.extractAlbumIds(from: content).filter { candidate in
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return false }
            if trimmed == normalizedAlbumId {
                return false
            }
            if let currentInt, let candidateInt = Int(trimmed), candidateInt == currentInt {
                return false
            }
            return true
        }
    }

    public func loadInitialIfNeeded() async {
        guard !hasLoadedOnce, !isLoading else { return }
        await reload()
    }

    public func reload() async {
        loadGeneration &+= 1
        let generation = loadGeneration

        isLoading = true
        isLoadingMore = false
        errorMessage = nil
        paginationErrorMessage = nil

        defer {
            if generation == loadGeneration {
                isLoading = false
            }
        }

        do {
            let page = try await apiClient.fetchComments(albumId: normalizedAlbumId, page: 1)
            guard !Task.isCancelled, generation == loadGeneration else { return }

            deletedCommentIds.removeAll()
            comments = Self.deduplicate(page.items)
            let cumulativeLoaded = comments.reduce(0) { $0 + $1.totalCommentCount }
            totalCount = max(page.total, cumulativeLoaded)
            currentPage = max(1, page.page)
            if page.total > 0 {
                hasMore = !comments.isEmpty && cumulativeLoaded < totalCount
            } else {
                hasMore = page.hasMore && !comments.isEmpty
            }
            hasLoadedOnce = true
            onCommentsChanged?(totalCount, visibleComments)
        } catch {
            guard generation == loadGeneration, !Self.isCancellationError(error) else { return }
            errorMessage = error.localizedDescription
        }
    }

    public func loadNextPageIfNeeded(currentItem: JMCommentItem) {
        let items = visibleComments
        guard hasMore,
              !isLoading,
              !isLoadingMore,
              paginationErrorMessage == nil,
              let index = items.firstIndex(where: { $0.id == currentItem.id }) else {
            return
        }
        let threshold = max(0, items.count - 3)
        guard index >= threshold else { return }
        Task {
            await loadNextPage()
        }
    }

    public func loadNextPage() async {
        guard hasMore, !isLoading, !isLoadingMore else { return }
        let generation = loadGeneration
        let targetPage = max(1, currentPage) + 1

        isLoadingMore = true
        paginationErrorMessage = nil

        defer {
            if generation == loadGeneration {
                isLoadingMore = false
            }
        }

        do {
            let page = try await apiClient.fetchComments(albumId: normalizedAlbumId, page: targetPage)
            guard !Task.isCancelled, generation == loadGeneration else { return }

            let existingIds = Set(comments.map(\.id))
            let newItems = page.items.filter { !existingIds.contains($0.id) }
            comments.append(contentsOf: newItems)
            let cumulativeLoaded = comments.reduce(0) { $0 + $1.totalCommentCount }
            totalCount = max(totalCount, page.total, cumulativeLoaded)
            currentPage = max(targetPage, page.page)
            if newItems.isEmpty {
                hasMore = false
            } else if totalCount > 0 {
                hasMore = cumulativeLoaded < totalCount
            } else {
                hasMore = page.hasMore
            }
            onCommentsChanged?(totalCount, visibleComments)
        } catch {
            guard generation == loadGeneration, !Self.isCancellationError(error) else { return }
            paginationErrorMessage = error.localizedDescription
        }
    }

    @discardableResult
    public func submitComment(
        appState: AppState,
        onRequireLogin: (@MainActor () -> Void)? = nil
    ) async -> Bool {
        guard !isSubmitting else { return false }

        guard appState.isLoggedIn else {
            if let onRequireLogin {
                onRequireLogin()
            } else {
                appState.isLoginSheetPresented = true
            }
            showToast("请先登录账号后发表评论")
            return false
        }

        let trimmed = composerText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        isSubmitting = true
        composerErrorMessage = nil
        defer { isSubmitting = false }

        let targetId = normalizedAlbumId
        let replyId = replyTarget?.id
        let client = apiClient

        do {
            let result = try await appState.performAuthenticated(apiClient: client) {
                try await client.postComment(
                    albumId: targetId,
                    comment: trimmed,
                    replyToCommentId: replyId
                )
            }

            let serverMessage = result.message.trimmingCharacters(in: .whitespacesAndNewlines)
            if result.isSuccess {
                composerText = ""
                replyTarget = nil
                composerErrorMessage = nil
                if !serverMessage.isEmpty {
                    showToast(serverMessage)
                } else {
                    showToast(replyId == nil ? "评论已发表" : "回复已发表")
                }
                await reload()
                return true
            } else {
                let failureMessage = serverMessage.isEmpty ? "评论发送失败，请检查内容是否符合站方要求" : serverMessage
                composerErrorMessage = failureMessage
                return false
            }
        } catch {
            composerErrorMessage = error.localizedDescription
            return false
        }
    }

    public func deleteComment(
        _ comment: JMCommentItem,
        appState: AppState,
        onRequireLogin: (@MainActor () -> Void)? = nil
    ) async {
        guard !deletingCommentIds.contains(comment.id) else { return }

        guard appState.isLoggedIn else {
            if let onRequireLogin {
                onRequireLogin()
            } else {
                appState.isLoginSheetPresented = true
            }
            showToast("请先登录账号")
            return
        }

        deletingCommentIds.insert(comment.id)
        defer { deletingCommentIds.remove(comment.id) }

        let targetAlbumId = normalizedAlbumId
        let targetCommentId = comment.id
        let client = apiClient

        do {
            let result = try await appState.performAuthenticated(apiClient: client) {
                try await client.deleteComment(albumId: targetAlbumId, commentId: targetCommentId)
            }
            let serverMessage = result.message.trimmingCharacters(in: .whitespacesAndNewlines)

            if result.isSuccess {
                deletedCommentIds.insert(targetCommentId)
                comments.removeAll { $0.id == targetCommentId }
                if replyTarget?.id == targetCommentId {
                    replyTarget = nil
                }
                totalCount = max(0, totalCount - 1)
                onCommentsChanged?(totalCount, visibleComments)
                showToast(serverMessage.isEmpty ? "评论已删除" : serverMessage)
            } else {
                composerErrorMessage = serverMessage.isEmpty ? "删除评论失败" : serverMessage
            }
        } catch {
            composerErrorMessage = "删除评论失败：\(error.localizedDescription)"
        }
    }

    public func showToast(_ message: String) {
        toastMessage = message
        toastTask?.cancel()
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.4))
            guard !Task.isCancelled else { return }
            self?.toastMessage = nil
        }
    }

    public static func displayName(for comment: JMCommentItem) -> String {
        let nick = comment.nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        if !nick.isEmpty { return nick }
        let user = comment.username.trimmingCharacters(in: .whitespacesAndNewlines)
        if !user.isEmpty { return user }
        return "匿名漫友"
    }

    private static func deduplicate(_ items: [JMCommentItem]) -> [JMCommentItem] {
        var seen = Set<String>()
        var result: [JMCommentItem] = []
        result.reserveCapacity(items.count)
        for item in items where seen.insert(item.id).inserted {
            result.append(item)
        }
        return result
    }

    private static func isCancellationError(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
    }
}

// MARK: - Album Comments View

@MainActor
public struct AlbumCommentsView: View {
    @Environment(\.dismiss) private var dismiss

    public let appState: AppState
    public let albumTitle: String
    public let isPresentedInSheet: Bool
    public let onSelectAlbum: (@MainActor (String) -> Void)?

    @State private var viewModel: AlbumCommentsViewModel
    @State private var expandedReplyCommentIds: Set<String> = []
    @State private var isLocalLoginSheetPresented: Bool = false
    @FocusState private var isComposerFocused: Bool

    public init(
        appState: AppState,
        albumId: String,
        albumTitle: String = "",
        initialTotalCount: Int = 0,
        isPresentedInSheet: Bool = true,
        onSelectAlbum: (@MainActor (String) -> Void)? = nil,
        onCommentsChanged: (@MainActor (Int, [JMCommentItem]) -> Void)? = nil
    ) {
        self.appState = appState
        self.albumTitle = albumTitle
        self.isPresentedInSheet = isPresentedInSheet
        self.onSelectAlbum = onSelectAlbum
        self._viewModel = State(
            initialValue: AlbumCommentsViewModel(
                albumId: albumId,
                initialTotalCount: initialTotalCount,
                onCommentsChanged: onCommentsChanged
            )
        )
    }

    public var body: some View {
        Group {
            if isPresentedInSheet {
                NavigationStack {
                    commentsContent
                        .toolbar {
                            ToolbarItem(placement: .topBarTrailing) {
                                Button("完成") {
                                    dismiss()
                                }
                                .font(.subheadline.weight(.semibold))
                            }
                        }
                }
                .tint(JMDesignTokens.accent)
            } else {
                commentsContent
            }
        }
        .task {
            await viewModel.loadInitialIfNeeded()
        }
        .sheet(isPresented: $isLocalLoginSheetPresented) {
            LoginSheetView(appState: appState)
                .preferredColorScheme(appState.appearanceMode.preferredColorScheme)
        }
    }

    // MARK: - Main Content

    private var commentsContent: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                if viewModel.isLoading && viewModel.visibleComments.isEmpty {
                    loadingStateView
                } else if let error = viewModel.errorMessage, viewModel.visibleComments.isEmpty {
                    errorStateView(message: error)
                } else if viewModel.visibleComments.isEmpty {
                    emptyStateView
                } else {
                    if let error = viewModel.errorMessage {
                        inlineWarningBanner(message: error, dismissAction: {
                            Task { await viewModel.reload() }
                        }, actionLabel: "重试")
                    }

                    ForEach(viewModel.visibleComments) { comment in
                        commentCard(comment)
                            .onAppear {
                                viewModel.loadNextPageIfNeeded(currentItem: comment)
                            }
                    }

                    paginationFooter
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(JMDesignTokens.surface)
        .navigationTitle(viewModel.totalCount > 0 ? "评论区 (\(viewModel.totalCount))" : "评论区")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable {
            await viewModel.reload()
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            composerBar
        }
        .overlay(alignment: .top) {
            if let toast = viewModel.toastMessage {
                toastBanner(message: toast)
                    .padding(.top, 10)
                    .padding(.horizontal, 16)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: viewModel.toastMessage)
        .animation(.easeInOut(duration: 0.2), value: viewModel.composerErrorMessage)
        .animation(.easeInOut(duration: 0.2), value: viewModel.replyTarget?.id)
    }

    // MARK: - Comment Row & Nested Replies

    private func commentCard(_ comment: JMCommentItem) -> some View {
        let displayName = AlbumCommentsViewModel.displayName(for: comment)
        let plates = viewModel.extractedCarPlates(from: comment.content)
        let replies = viewModel.visibleReplies(for: comment)
        let isOwn = isOwnComment(comment)

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                commentAvatar(photo: comment.photo, displayName: displayName, size: 36)

                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(displayName)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        if isOwn {
                            Text("我")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(JMDesignTokens.accent)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(
                                    JMDesignTokens.accent.opacity(0.14),
                                    in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                                )
                        }

                        Spacer(minLength: 4)

                        if !comment.createdAtText.isEmpty {
                            Text(comment.createdAtText)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }

                    if !comment.content.isEmpty {
                        Text(comment.content)
                            .font(.subheadline)
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }

                    if !plates.isEmpty {
                        carPlatePillsRow(plates: plates)
                    }

                    HStack(spacing: 14) {
                        if comment.likes > 0 {
                            HStack(spacing: 4) {
                                Image(systemName: "hand.thumbsup")
                                    .font(.caption2)
                                Text("\(comment.likes)")
                                    .font(.caption2.weight(.medium))
                                    .monospacedDigit()
                            }
                            .foregroundStyle(.secondary)
                        }

                        Button {
                            beginReply(to: comment)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "arrowshape.turn.up.left")
                                    .font(.caption2)
                                Text("回复")
                                    .font(.caption.weight(.medium))
                            }
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 2)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        Spacer()

                        if viewModel.deletingCommentIds.contains(comment.id) {
                            ProgressView()
                                .controlSize(.mini)
                        }
                    }
                    .padding(.top, 2)
                }
            }

            if !replies.isEmpty {
                nestedRepliesContainer(parentId: comment.id, replies: replies)
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                .fill(JMDesignTokens.cardBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                .stroke(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
        )
        .contextMenu {
            commentContextMenu(for: comment, isOwn: isOwn)
        }
    }

    private func nestedRepliesContainer(parentId: String, replies: [JMCommentItem]) -> some View {
        let isExpanded = expandedReplyCommentIds.contains(parentId)
        let visibleSlice = isExpanded ? replies : Array(replies.prefix(2))
        let hiddenCount = max(0, replies.count - visibleSlice.count)

        return VStack(alignment: .leading, spacing: 8) {
            ForEach(visibleSlice) { reply in
                nestedReplyRow(reply)
            }

            if replies.count > 2 {
                Button {
                    withAnimation(.snappy(duration: 0.2)) {
                        if isExpanded {
                            expandedReplyCommentIds.remove(parentId)
                        } else {
                            expandedReplyCommentIds.insert(parentId)
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(isExpanded ? "收起回复" : "展开其余 \(hiddenCount) 条回复")
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.caption2.weight(.semibold))
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(JMDesignTokens.accent)
                    .padding(.top, 2)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(10)
        .padding(.leading, 4)
        .background(
            RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                .fill(JMDesignTokens.secondarySurface.opacity(0.75))
        )
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(JMDesignTokens.accent.opacity(0.55))
                .frame(width: 2.5)
                .padding(.vertical, 6)
        }
        .padding(.leading, 42)
    }

    private func nestedReplyRow(_ reply: JMCommentItem) -> some View {
        let replyName = AlbumCommentsViewModel.displayName(for: reply)
        let replyPlates = viewModel.extractedCarPlates(from: reply.content)
        let isOwn = isOwnComment(reply)

        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                commentAvatar(photo: reply.photo, displayName: replyName, size: 22)

                Text(replyName)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                if !reply.createdAtText.isEmpty {
                    Text(reply.createdAtText)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }

            if !reply.content.isEmpty {
                Text(reply.content)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            if !replyPlates.isEmpty {
                carPlatePillsRow(plates: replyPlates)
            }
        }
        .contextMenu {
            commentContextMenu(for: reply, isOwn: isOwn)
        }
    }

    @ViewBuilder
    private func commentContextMenu(for comment: JMCommentItem, isOwn: Bool) -> some View {
        Button {
            beginReply(to: comment)
        } label: {
            Label("回复评论", systemImage: "arrowshape.turn.up.left")
        }

        if !comment.content.isEmpty {
            Button {
                UIPasteboard.general.string = comment.content
                appState.registerSelfCopiedPasteboard()
                viewModel.showToast("已复制评论内容")
            } label: {
                Label("复制内容", systemImage: "doc.on.doc")
            }
        }

        if isOwn {
            Button(role: .destructive) {
                Task {
                    await viewModel.deleteComment(
                        comment,
                        appState: appState,
                        onRequireLogin: {
                            presentLoginPrompt()
                        }
                    )
                }
            } label: {
                Label("删除评论", systemImage: "trash")
            }
        }
    }

    private func carPlatePillsRow(plates: [String]) -> some View {
        JMFlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
            ForEach(plates, id: \.self) { targetId in
                Button {
                    navigateToAlbum(id: targetId)
                } label: {
                    HStack(spacing: 4) {
                        Text("JM\(targetId)")
                            .font(.caption.weight(.semibold))
                            .monospacedDigit()
                        Text("→")
                            .font(.caption.weight(.bold))
                    }
                    .foregroundStyle(JMDesignTokens.accent)
                    .padding(.horizontal, 9)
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
                .buttonStyle(.plain)
            }
        }
    }

    @ViewBuilder
    private func commentAvatar(photo: String, displayName: String, size: CGFloat) -> some View {
        let trimmed = photo.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        let lastComponent = (lower as NSString).lastPathComponent
        let hasValidPhoto = !trimmed.isEmpty && !lower.hasPrefix("nopic-") && !lastComponent.hasPrefix("nopic-")

        if hasValidPhoto {
            JMUserAvatarView(photo: trimmed, imageDomain: appState.currentImageDomain, size: size)
        } else {
            let initial = displayName.first.map { String($0).uppercased() } ?? "漫"
            ZStack {
                Circle()
                    .fill(JMDesignTokens.accent.opacity(0.16))
                Text(initial)
                    .font(.system(size: max(11, size * 0.42), weight: .bold))
                    .foregroundStyle(JMDesignTokens.accent)
            }
            .frame(width: size, height: size)
            .overlay(
                Circle()
                    .strokeBorder(JMDesignTokens.accent.opacity(0.28), lineWidth: JMDesignTokens.hairlineWidth)
            )
        }
    }

    // MARK: - Persistent Bottom Composer Bar

    private var composerBar: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(JMDesignTokens.hairlineColor)
                .frame(height: JMDesignTokens.hairlineWidth)

            if let composerError = viewModel.composerErrorMessage {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(JMDesignTokens.accent)
                    Text(composerError)
                        .font(.caption)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button {
                        viewModel.composerErrorMessage = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .jmLiquidGlass(in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .padding(.horizontal, 12)
                .padding(.top, 8)
            }

            if let replyTarget = viewModel.replyTarget {
                HStack(spacing: 8) {
                    Image(systemName: "arrowshape.turn.up.left.fill")
                        .font(.caption2)
                        .foregroundStyle(JMDesignTokens.accent)
                    Text("回复 @\(AlbumCommentsViewModel.displayName(for: replyTarget))")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Button {
                        viewModel.replyTarget = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("取消回复")
                }
                .padding(.horizontal, 14)
                .padding(.top, 8)
                .padding(.bottom, 2)
            }

            HStack(alignment: .bottom, spacing: 10) {
                TextField(
                    composerPlaceholder,
                    text: $viewModel.composerText,
                    axis: .vertical
                )
                .font(.subheadline)
                .lineLimit(1...4)
                .focused($isComposerFocused)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    JMDesignTokens.secondarySurface,
                    in: RoundedRectangle(cornerRadius: 18, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(
                            isComposerFocused ? JMDesignTokens.accent.opacity(0.6) : JMDesignTokens.hairlineColor,
                            lineWidth: JMDesignTokens.hairlineWidth
                        )
                )

                Button {
                    handleSendTap()
                } label: {
                    Group {
                        if viewModel.isSubmitting {
                            ProgressView()
                                .controlSize(.small)
                                .tint(.white)
                        } else {
                            Image(systemName: "paperplane.fill")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                        }
                    }
                    .frame(width: 36, height: 36)
                    .background(
                        canTapSend ? JMDesignTokens.accent : JMDesignTokens.accent.opacity(0.45),
                        in: Circle()
                    )
                }
                .buttonStyle(.plain)
                .disabled(viewModel.isSubmitting || (appState.isLoggedIn && viewModel.composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                .accessibilityLabel("发送评论")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .background(.regularMaterial)
    }

    private var composerPlaceholder: String {
        if !appState.isLoggedIn {
            return "登录后发表评论..."
        }
        if let target = viewModel.replyTarget {
            return "回复 @\(AlbumCommentsViewModel.displayName(for: target))..."
        }
        return "写下你的评论..."
    }

    private var canTapSend: Bool {
        if !appState.isLoggedIn {
            return true
        }
        return !viewModel.composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !viewModel.isSubmitting
    }

    // MARK: - States & Footer

    private var loadingStateView: some View {
        JMCommentListSkeletonView()
    }

    private func errorStateView(message: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle")
                .font(.title)
                .foregroundStyle(JMDesignTokens.accent)

            Text("评论加载失败")
                .font(.headline)

            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16)

            Button {
                Task { await viewModel.reload() }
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
        .padding(.vertical, 48)
    }

    private var emptyStateView: some View {
        ContentUnavailableView {
            Label("暂无评论", systemImage: "bubble.left.and.bubble.right")
        } description: {
            Text("成为第一位发表看法的漫友吧")
        }
        .padding(.vertical, 48)
    }

    private func inlineWarningBanner(
        message: String,
        dismissAction: @escaping @MainActor () -> Void,
        actionLabel: String
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.circle")
                .foregroundStyle(JMDesignTokens.accent)
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Spacer()
            Button(actionLabel, action: dismissAction)
                .font(.caption.weight(.semibold))
                .foregroundStyle(JMDesignTokens.accent)
        }
        .padding(10)
        .jmLiquidGlass(in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    @ViewBuilder
    private var paginationFooter: some View {
        if viewModel.isLoadingMore {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                    .tint(JMDesignTokens.accent)
                Text("加载更多评论...")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
        } else if let paginationError = viewModel.paginationErrorMessage {
            VStack(spacing: 8) {
                Text("加载更多失败：\(paginationError)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button {
                    Task { await viewModel.loadNextPage() }
                } label: {
                    Label("重试加载", systemImage: "arrow.clockwise")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(JMDesignTokens.accent)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .overlay(
                            Capsule(style: .continuous)
                                .strokeBorder(JMDesignTokens.accent.opacity(0.5), lineWidth: JMDesignTokens.hairlineWidth)
                        )
                }
                .buttonStyle(.plain)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
        } else if !viewModel.hasMore {
            Text("已显示全部评论")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
        }
    }

    private func toastBanner(message: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(JMDesignTokens.accent)
            Text(message)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(2)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .jmLiquidGlass(in: Capsule(style: .continuous))
    }

    // MARK: - Actions

    private func isOwnComment(_ comment: JMCommentItem) -> Bool {
        guard let currentUid = appState.currentUser?.uid.trimmingCharacters(in: .whitespacesAndNewlines),
              !currentUid.isEmpty else {
            return false
        }
        let commentUid = comment.userId.trimmingCharacters(in: .whitespacesAndNewlines)
        return !commentUid.isEmpty && commentUid == currentUid
    }

    private func presentLoginPrompt() {
        isComposerFocused = false
        if isPresentedInSheet {
            isLocalLoginSheetPresented = true
        } else {
            appState.isLoginSheetPresented = true
        }
    }

    private func beginReply(to comment: JMCommentItem) {
        guard appState.isLoggedIn else {
            presentLoginPrompt()
            viewModel.showToast("请先登录账号后回复评论")
            return
        }
        viewModel.replyTarget = comment
        viewModel.composerErrorMessage = nil
        isComposerFocused = true
    }

    private func handleSendTap() {
        guard appState.isLoggedIn else {
            presentLoginPrompt()
            viewModel.showToast("请先登录账号后发表评论")
            return
        }
        Task {
            let sent = await viewModel.submitComment(
                appState: appState,
                onRequireLogin: {
                    presentLoginPrompt()
                }
            )
            if sent {
                JMHaptics.success()
                isComposerFocused = false
            }
        }
    }

    private func navigateToAlbum(id targetId: String) {
        isComposerFocused = false
        if let onSelectAlbum {
            onSelectAlbum(targetId)
        } else if isPresentedInSheet {
            dismiss()
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(180))
                appState.navigate(to: .album(id: targetId, summary: nil))
            }
        } else {
            appState.navigate(to: .album(id: targetId, summary: nil))
        }
    }
}
