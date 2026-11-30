import SwiftData
import SwiftUI

// MARK: - Account Root View

@MainActor
public struct AccountView: View {
    private struct AccountRefreshKey: Equatable {
        let isVisible: Bool
        let uid: String?
    }

    private let appState: AppState

    @Query(sort: \ReadingHistoryEntry.visitedAt, order: .reverse)
    private var recentHistory: [ReadingHistoryEntry]

    @State private var isRefreshingProfile: Bool = false
    @State private var isLogoutConfirmationPresented: Bool = false
    @State private var toastMessage: String? = nil
    @State private var toastIsError: Bool = false
    @State private var toastDismissTask: Task<Void, Never>?

    public init(appState: AppState) {
        self.appState = appState
    }

    private var topRecentHistory: [ReadingHistoryEntry] {
        Array(recentHistory.prefix(5))
    }

    public var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                accountHeaderCard
                serviceMenuSection
                recentReadingSection
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 28)
        }
        .background(JMDesignTokens.surface)
        .navigationTitle("我的")
        .navigationBarTitleDisplayMode(.inline)
        .overlay(alignment: .bottom) {
            if let toastMessage {
                JMAccountToastOverlay(message: toastMessage, isError: toastIsError)
                    .padding(.bottom, 64)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: toastMessage)
        .refreshable {
            if appState.isLoggedIn {
                await refreshProfile()
            }
        }
        .task(id: AccountRefreshKey(
            isVisible: appState.selectedRootTab == .account,
            uid: appState.currentUser?.uid
        )) {
            guard appState.selectedRootTab == .account, appState.isLoggedIn else { return }
            await appState.waitForSessionRestoreIfNeeded()
            guard !Task.isCancelled, appState.selectedRootTab == .account, appState.isLoggedIn else { return }
            async let profileTask: Void = appState.refreshUserProfile()
            async let checkInTask: Void = {
                _ = try? await appState.refreshDailyCheckInStatus()
            }()
            _ = await (profileTask, checkInTask)
        }
        .onDisappear {
            toastDismissTask?.cancel()
            toastDismissTask = nil
            toastMessage = nil
        }
        .alert("确认退出登录？", isPresented: $isLogoutConfirmationPresented) {
            Button("取消", role: .cancel) {}
            Button("退出登录", role: .destructive) {
                Task {
                    await appState.logout()
                }
            }
        } message: {
            Text("退出后将清除已保存的账号凭据，本地离线漫画与阅读记录不会受到影响。")
        }
    }

    // MARK: - Account Card

    @ViewBuilder
    private var accountHeaderCard: some View {
        if let user = appState.currentUser {
            loggedInAccountCard(user: user)
        } else {
            loggedOutAccountCard
        }
    }

    private func loggedInAccountCard(user: JMUserProfile) -> some View {
        let trimmedLevelName = user.levelName.trimmingCharacters(in: .whitespacesAndNewlines)
        let levelDisplay = trimmedLevelName.isEmpty
            ? "Lv.\(user.level)"
            : "Lv.\(user.level) \(trimmedLevelName)"

        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 14) {
                JMUserAvatarView(
                    photo: user.photo,
                    imageDomain: appState.currentImageDomain,
                    size: 58
                )

                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text(user.username.isEmpty ? "JM 会员" : user.username)
                            .font(.headline.weight(.bold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        if user.isVip {
                            HStack(spacing: 3) {
                                Image(systemName: "crown.fill")
                                    .font(.system(size: 10, weight: .bold))
                                Text("VIP")
                                    .font(.caption2.weight(.bold))
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(
                                Color.orange,
                                in: Capsule()
                            )
                        }
                    }

                    HStack(spacing: 8) {
                        Text("UID: \(user.uid)")
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)

                        Text(levelDisplay)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(JMDesignTokens.accent)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(
                                JMDesignTokens.accent.opacity(0.12),
                                in: RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                            )
                    }
                }

                Spacer(minLength: 4)

                quickCheckInButton
            }

            HStack(spacing: 0) {
                statCell(title: "J币", value: "\(user.coin)")
                verticalHairline
                statCell(title: "云端收藏", value: "\(user.albumFavorites)/\(user.albumFavoritesMax)")
                verticalHairline
                statCell(title: "经验", value: "\(user.exp)")
            }
            .padding(.vertical, 10)
            .background(
                JMDesignTokens.secondarySurface,
                in: RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                    .strokeBorder(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
            )

            HStack(spacing: 10) {
                Button {
                    Task {
                        await refreshProfile()
                    }
                } label: {
                    HStack(spacing: 6) {
                        if isRefreshingProfile {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.caption.weight(.semibold))
                        }
                        Text("刷新资料")
                            .font(.subheadline.weight(.medium))
                    }
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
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
                .disabled(isRefreshingProfile || appState.isAuthenticatingAccount)

                Button {
                    isLogoutConfirmationPresented = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "rectangle.portrait.and.arrow.right")
                            .font(.caption.weight(.semibold))
                        Text("退出登录")
                            .font(.subheadline.weight(.medium))
                    }
                    .foregroundStyle(JMDesignTokens.accent)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                    .background(
                        JMDesignTokens.accent.opacity(0.08),
                        in: RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                            .strokeBorder(JMDesignTokens.accent.opacity(0.35), lineWidth: JMDesignTokens.hairlineWidth)
                    )
                }
                .buttonStyle(.plain)
                .disabled(appState.isAuthenticatingAccount)
            }
        }
        .padding(14)
        .background(JMDesignTokens.cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                .strokeBorder(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
        )
    }

    private var loggedOutAccountCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "person.crop.circle.badge.plus")
                    .font(.system(size: 36, weight: .medium))
                    .foregroundStyle(JMDesignTokens.accent)
                    .frame(width: 52, height: 52)
                    .background(
                        JMDesignTokens.accent.opacity(0.10),
                        in: RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                    )

                VStack(alignment: .leading, spacing: 4) {
                    Text("登录 JMComic 账号")
                        .font(.headline.weight(.bold))
                        .foregroundStyle(.primary)

                    Text("登录后可同步云端收藏夹、云端观看历史与会员资料，离线下载与本地进度无需登录即可使用。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Button {
                appState.isLoginSheetPresented = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "person.fill")
                        .font(.subheadline.weight(.semibold))
                    Text("立即登录")
                        .font(.subheadline.weight(.semibold))
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(
                    JMDesignTokens.accent,
                    in: RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                )
            }
            .buttonStyle(.plain)
        }
        .padding(14)
        .background(JMDesignTokens.cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                .strokeBorder(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
        )
    }

    private func statCell(title: String, value: String) -> some View {
        VStack(spacing: 3) {
            Text(value)
                .font(.subheadline.weight(.bold))
                .monospacedDigit()
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)

            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    private var verticalHairline: some View {
        Rectangle()
            .fill(JMDesignTokens.hairlineColor)
            .frame(width: JMDesignTokens.hairlineWidth, height: 26)
    }

    // MARK: - Service Menu

    private var serviceMenuSection: some View {
        let checkInBadge: String? = {
            guard appState.isLoggedIn else { return nil }
            return appState.isTodayCheckedIn ? "已签到" : "待签到"
        }()

        return VStack(spacing: 0) {
            serviceMenuRow(
                title: "每日签到",
                subtitle: "每日打卡领 J币与经验，查看本月日历",
                symbolName: "calendar.badge.checkmark",
                iconTint: appState.isTodayCheckedIn ? .green : JMDesignTokens.accent,
                badgeText: checkInBadge,
                badgeTint: appState.isTodayCheckedIn ? .green : JMDesignTokens.accent
            ) {
                appState.navigate(to: .dailyCheckIn)
            }

            rowDivider

            serviceMenuRow(
                title: "漫画收藏",
                subtitle: "云端收藏夹与本地收藏作品",
                symbolName: "heart.fill",
                iconTint: JMDesignTokens.accent
            ) {
                appState.navigate(to: .favorites)
            }

            rowDivider

            serviceMenuRow(
                title: "历史记录",
                subtitle: "本地阅读进度与云端观看历史",
                symbolName: "clock.arrow.circlepath",
                iconTint: .blue
            ) {
                appState.navigate(to: .history)
            }

            rowDivider

            serviceMenuRow(
                title: "离线书架",
                subtitle: "已下载作品、章节进度与导出",
                symbolName: "arrow.down.circle.fill",
                iconTint: JMDesignTokens.accent,
                badgeText: appState.activeDownloadCount > 0 ? "下载中 \(appState.activeDownloadCount)" : nil
            ) {
                appState.navigate(to: .bookshelf)
            }
        }
        .background(JMDesignTokens.cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                .strokeBorder(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
        )
    }

    private func serviceMenuRow(
        title: String,
        subtitle: String,
        symbolName: String,
        iconTint: Color,
        badgeText: String? = nil,
        badgeTint: Color = JMDesignTokens.accent,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: symbolName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(iconTint)
                    .frame(width: 32, height: 32)
                    .background(
                        iconTint.opacity(0.12),
                        in: RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                    )

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)

                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                if let badgeText, !badgeText.isEmpty {
                    Text(badgeText)
                        .font(.caption2.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(badgeTint)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(badgeTint.opacity(0.14), in: Capsule())
                        .overlay(
                            Capsule()
                                .strokeBorder(badgeTint.opacity(0.32), lineWidth: JMDesignTokens.hairlineWidth)
                        )
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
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
    }

    private var rowDivider: some View {
        Rectangle()
            .fill(JMDesignTokens.hairlineColor)
            .frame(height: JMDesignTokens.hairlineWidth)
            .padding(.leading, 58)
    }

    // MARK: - Recent Reading Section

    private var recentReadingSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Label("最近阅读", systemImage: "book.pages")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.primary)

                Spacer()

                if !recentHistory.isEmpty {
                    Button {
                        appState.navigate(to: .history)
                    } label: {
                        HStack(spacing: 3) {
                            Text("查看全部")
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                        }
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }

            if topRecentHistory.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "books.vertical")
                        .font(.title3)
                        .foregroundStyle(.tertiary)
                    Text("暂无阅读记录")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                    Text("浏览作品详情或开始阅读后，进度会自动保存在这里")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
                .padding(.horizontal, 16)
                .background(JMDesignTokens.cardBackground)
                .clipShape(RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                        .strokeBorder(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
                )
            } else {
                LazyVStack(spacing: 10) {
                    ForEach(topRecentHistory, id: \.albumId) { entry in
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
                    }
                }
            }
        }
    }

    private var quickCheckInButton: some View {
        let checkedIn = appState.isTodayCheckedIn
        return Button {
            if checkedIn {
                appState.navigate(to: .dailyCheckIn)
            } else {
                Task {
                    await performQuickCheckIn()
                }
            }
        } label: {
            HStack(spacing: 4) {
                if appState.isPerformingDailyCheckIn {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(checkedIn ? .green : .white)
                } else {
                    Image(systemName: checkedIn ? "checkmark.circle.fill" : "calendar.badge.plus")
                        .font(.caption.weight(.semibold))
                }
                Text(checkedIn ? "已签到" : "签到")
                    .font(.caption.weight(.semibold))
            }
            .foregroundStyle(checkedIn ? Color.green : Color.white)
            .padding(.horizontal, 11)
            .padding(.vertical, 7)
            .background(
                checkedIn ? Color.green.opacity(0.14) : JMDesignTokens.accent,
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(
                        checkedIn ? Color.green.opacity(0.35) : Color.clear,
                        lineWidth: JMDesignTokens.hairlineWidth
                    )
            )
        }
        .buttonStyle(.plain)
        .disabled(appState.isPerformingDailyCheckIn)
        .accessibilityLabel(checkedIn ? "今日已签到，查看签到日历" : "立即每日签到")
    }

    private func performQuickCheckIn() async {
        do {
            let result = try await appState.performDailyCheckIn()
            JMHaptics.success()
            if result.isAlreadyCheckedIn {
                showToast(result.message.isEmpty ? "今日已签到" : result.message, isError: false)
            } else {
                let detail = result.message.trimmingCharacters(in: .whitespacesAndNewlines)
                let text = (detail.isEmpty || detail == "签到成功") ? "签到成功" : "签到成功：\(detail)"
                showToast(text, isError: false)
            }
        } catch {
            JMHaptics.warning()
            showToast("签到失败：\(error.localizedDescription)", isError: true)
        }
    }

    private func showToast(_ message: String, isError: Bool) {
        toastDismissTask?.cancel()
        toastMessage = message
        toastIsError = isError
        toastDismissTask = Task {
            try? await Task.sleep(for: .seconds(2.8))
            guard !Task.isCancelled else { return }
            toastMessage = nil
            toastDismissTask = nil
        }
    }

    private func refreshProfile() async {
        guard !isRefreshingProfile else { return }
        isRefreshingProfile = true
        defer { isRefreshingProfile = false }
        async let profileTask: Void = appState.refreshUserProfile()
        async let checkInTask: Void = {
            _ = try? await appState.refreshDailyCheckInStatus()
        }()
        _ = await (profileTask, checkInTask)
    }
}

// MARK: - Login Sheet View

@MainActor
public struct LoginSheetView: View {
    private let appState: AppState

    @Environment(\.dismiss) private var dismiss

    @State private var username: String = ""
    @State private var password: String = ""
    @State private var isPasswordVisible: Bool = false
    @State private var rememberPassword: Bool = true
    @State private var errorMessage: String? = nil

    @FocusState private var focusedField: Field?

    private enum Field {
        case username
        case password
    }

    public init(appState: AppState) {
        self.appState = appState
    }

    private var canSubmit: Bool {
        !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !password.isEmpty
            && !appState.isAuthenticatingAccount
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    headerBanner

                    VStack(alignment: .leading, spacing: 14) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("账号")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)

                            HStack(spacing: 8) {
                                Image(systemName: "person")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .frame(width: 20)

                                TextField("请输入用户名或邮箱", text: $username)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled(true)
                                    .textContentType(.username)
                                    .submitLabel(.next)
                                    .focused($focusedField, equals: .username)
                                    .onSubmit {
                                        focusedField = .password
                                    }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 11)
                            .background(
                                JMDesignTokens.secondarySurface,
                                in: RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                                    .strokeBorder(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
                            )
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            Text("密码")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)

                            HStack(spacing: 8) {
                                Image(systemName: "lock")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .frame(width: 20)

                                Group {
                                    if isPasswordVisible {
                                        TextField("请输入密码", text: $password)
                                    } else {
                                        SecureField("请输入密码", text: $password)
                                    }
                                }
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled(true)
                                .textContentType(.password)
                                .submitLabel(.go)
                                .focused($focusedField, equals: .password)
                                .onSubmit {
                                    submitLogin()
                                }

                                Button {
                                    isPasswordVisible.toggle()
                                } label: {
                                    Image(systemName: isPasswordVisible ? "eye.slash" : "eye")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                        .frame(width: 28, height: 28)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(isPasswordVisible ? "隐藏密码" : "显示密码")
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 11)
                            .background(
                                JMDesignTokens.secondarySurface,
                                in: RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                                    .strokeBorder(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
                            )
                        }

                        Toggle("记住密码以便自动续期", isOn: $rememberPassword)
                            .font(.subheadline)
                            .tint(JMDesignTokens.accent)
                            .padding(.top, 2)
                    }
                    .padding(14)
                    .background(JMDesignTokens.cardBackground)
                    .clipShape(RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                            .strokeBorder(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
                    )

                    if let errorMessage, !errorMessage.isEmpty {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.subheadline)
                                .foregroundStyle(JMDesignTokens.accent)
                                .padding(.top, 1)

                            Text(errorMessage)
                                .font(.footnote)
                                .foregroundStyle(JMDesignTokens.accent)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .background(
                            JMDesignTokens.accent.opacity(0.10),
                            in: RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                                .strokeBorder(JMDesignTokens.accent.opacity(0.35), lineWidth: JMDesignTokens.hairlineWidth)
                        )
                    }

                    Button {
                        submitLogin()
                    } label: {
                        HStack(spacing: 8) {
                            if appState.isAuthenticatingAccount {
                                ProgressView()
                                    .controlSize(.small)
                                    .tint(.white)
                            }
                            Text(appState.isAuthenticatingAccount ? "正在登录..." : "登录")
                                .font(.subheadline.weight(.semibold))
                        }
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(
                            canSubmit ? JMDesignTokens.accent : JMDesignTokens.accent.opacity(0.45),
                            in: RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSubmit)
                }
                .padding(16)
            }
            .background(JMDesignTokens.surface)
            .navigationTitle("登录 JMComic")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") {
                        appState.isLoginSheetPresented = false
                        dismiss()
                    }
                    .disabled(appState.isAuthenticatingAccount)
                }
            }
            .onAppear {
                focusedField = .username
            }
        }
    }

    private var headerBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "person.badge.key.fill")
                .font(.title2)
                .foregroundStyle(JMDesignTokens.accent)
                .frame(width: 44, height: 44)
                .background(
                    JMDesignTokens.accent.opacity(0.12),
                    in: RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                )

            VStack(alignment: .leading, spacing: 3) {
                Text("同步云端收藏与观看历史")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.primary)

                Text("凭据仅加密保存在本地设备，用于在会话过期时自动续期。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(JMDesignTokens.cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                .strokeBorder(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
        )
    }

    private func submitLogin() {
        let trimmedUsername = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedUsername.isEmpty, !password.isEmpty else {
            errorMessage = "请输入用户名和密码"
            return
        }
        guard !appState.isAuthenticatingAccount else { return }

        errorMessage = nil
        focusedField = nil

        Task {
            do {
                _ = try await appState.login(
                    username: trimmedUsername,
                    password: password,
                    rememberPassword: rememberPassword
                )
                appState.isLoginSheetPresented = false
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

// MARK: - Shared Internal Helpers for Features/Account

extension ReadingHistoryEntry {
    var canResumeReading: Bool {
        !lastChapterId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var progressSummaryText: String {
        guard canResumeReading else {
            return "已浏览详情"
        }
        let pageNumber = max(0, lastPageIndex) + 1
        return "第 \(lastChapterSort) 话 · 第 \(pageNumber) 页"
    }

    func toAlbumSummary() -> JMAlbumSummary {
        JMAlbumSummary(
            id: albumId,
            name: title.isEmpty ? "JM\(albumId)" : title,
            author: author,
            tags: tags
        )
    }

    func toReaderContext() -> JMReaderContext {
        JMReaderContext(
            albumId: albumId,
            albumTitle: title.isEmpty ? "JM\(albumId)" : title,
            chapterId: lastChapterId,
            chapterTitle: lastChapterTitle,
            chapterSort: lastChapterSort,
            chapters: decodedChapters,
            initialPageIndex: max(0, lastPageIndex)
        )
    }
}

@MainActor
enum JMReadingHistoryFormatter {
    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.unitsStyle = .short
        return formatter
    }()

    static func relativeString(from date: Date, relativeTo reference: Date = Date()) -> String {
        let interval = reference.timeIntervalSince(date)
        if abs(interval) < 45 {
            return "刚刚"
        }
        return relativeFormatter.localizedString(for: date, relativeTo: reference)
    }
}

@MainActor
struct JMReadingHistoryRowCard: View {
    let entry: ReadingHistoryEntry
    let onOpenDetail: () -> Void
    let onContinueReading: (() -> Void)?

    private var cleanedAuthor: String {
        entry.author.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var hasDisplayAuthor: Bool {
        !cleanedAuthor.isEmpty && cleanedAuthor != JMConstants.defaultAuthor
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Button(action: onOpenDetail) {
                HStack(alignment: .top, spacing: 12) {
                    JMCoverImageView(albumId: entry.albumId, contentMode: .fill)
                        .frame(width: 56, height: 75)
                        .clipShape(RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                                .strokeBorder(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
                        )

                    VStack(alignment: .leading, spacing: 5) {
                        Text(entry.title.isEmpty ? "JM\(entry.albumId)" : entry.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)

                        HStack(spacing: 6) {
                            Text("JM\(entry.albumId)")
                                .font(.caption2.weight(.semibold))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)

                            if hasDisplayAuthor {
                                Text("· \(cleanedAuthor)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }

                        HStack(spacing: 8) {
                            Text(entry.progressSummaryText)
                                .font(.caption.weight(.medium))
                                .monospacedDigit()
                                .foregroundStyle(entry.canResumeReading ? JMDesignTokens.accent : .secondary)
                                .lineLimit(1)

                            Text(JMReadingHistoryFormatter.relativeString(from: entry.visitedAt))
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if let onContinueReading {
                Button(action: onContinueReading) {
                    Text("继续阅读")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(
                            JMDesignTokens.accent,
                            in: RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                        )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(12)
        .background(JMDesignTokens.cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                .strokeBorder(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
        )
    }
}

@MainActor
struct JMAccountLoginPromptCard: View {
    let title: String
    let message: String
    let fallbackActionTitle: String?
    let onLogin: () -> Void
    let onFallbackAction: (() -> Void)?

    init(
        title: String,
        message: String,
        fallbackActionTitle: String? = nil,
        onLogin: @escaping () -> Void,
        onFallbackAction: (() -> Void)? = nil
    ) {
        self.title = title
        self.message = message
        self.fallbackActionTitle = fallbackActionTitle
        self.onLogin = onLogin
        self.onFallbackAction = onFallbackAction
    }

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "person.crop.circle.badge.exclamationmark")
                .font(.system(size: 40, weight: .medium))
                .foregroundStyle(JMDesignTokens.accent)

            Text(title)
                .font(.headline.weight(.bold))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.center)

            Text(message)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            VStack(spacing: 10) {
                Button(action: onLogin) {
                    Label("立即登录", systemImage: "person.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(
                            JMDesignTokens.accent,
                            in: RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                        )
                }
                .buttonStyle(.plain)

                if let fallbackActionTitle, let onFallbackAction {
                    Button(action: onFallbackAction) {
                        Text(fallbackActionTitle)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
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
            }
            .padding(.top, 4)
        }
        .padding(20)
        .frame(maxWidth: 380)
        .background(JMDesignTokens.cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                .strokeBorder(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
        )
        .padding(.horizontal, 20)
    }
}

@MainActor
struct JMCloudGridPaginationFooter: View {
    let isLoadingMore: Bool
    let hasMore: Bool
    let loadedCount: Int
    let nextPage: Int
    let errorMessage: String?
    let onRetry: () -> Void

    var body: some View {
        if isLoadingMore {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                    .tint(JMDesignTokens.accent)
                Text("正在加载第 \(nextPage) 页...")
                    .font(.footnote)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
        } else if let errorMessage, !errorMessage.isEmpty {
            VStack(spacing: 8) {
                Text("加载下一页失败：\(errorMessage)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                Button(action: onRetry) {
                    Label("重试加载", systemImage: "arrow.clockwise")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(JMDesignTokens.accent)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .overlay(
                            RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                                .strokeBorder(JMDesignTokens.accent.opacity(0.6), lineWidth: JMDesignTokens.hairlineWidth)
                        )
                }
                .buttonStyle(.plain)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .padding(.horizontal, 16)
        } else if !hasMore && loadedCount > 0 {
            Text("已显示全部 \(loadedCount) 部作品")
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
        }
    }
}

@MainActor
struct JMCloudErrorStateView: View {
    let title: String
    let message: String
    let onRetry: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 32, weight: .medium))
                .foregroundStyle(JMDesignTokens.accent)

            Text(title)
                .font(.headline)

            Text(message)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)

            Button(action: onRetry) {
                Label("重试", systemImage: "arrow.clockwise")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 9)
                    .background(
                        JMDesignTokens.accent,
                        in: RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                    )
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 64)
        .padding(.horizontal, 16)
    }
}

enum JMAlbumDeduplicator {
    static func appendUnique(
        existing: [JMAlbumSummary],
        incoming: [JMAlbumSummary]
    ) -> [JMAlbumSummary] {
        var seen = Set(existing.map(\.id))
        var result = existing
        result.reserveCapacity(existing.count + incoming.count)
        for item in incoming where seen.insert(item.id).inserted {
            result.append(item)
        }
        return result
    }
}

@MainActor
struct JMAccountToastOverlay: View {
    let message: String
    let isError: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(isError ? JMDesignTokens.accent : .green)

            Text(message)
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(2)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .jmLiquidGlass(in: Capsule(style: .continuous))
        .padding(.horizontal, 20)
        .padding(.bottom, 16)
    }
}
