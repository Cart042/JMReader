import SwiftUI

@MainActor
public struct DailyCheckInView: View {
    private let appState: AppState

    @State private var errorMessage: String? = nil
    @State private var toastMessage: String? = nil
    @State private var toastIsError: Bool = false
    @State private var toastDismissTask: Task<Void, Never>?

    private let calendarColumns: [GridItem] = Array(
        repeating: GridItem(.flexible(), spacing: 8, alignment: .center),
        count: 7
    )

    public init(appState: AppState) {
        self.appState = appState
    }

    private var todayNumber: Int {
        JMDailyCheckInInfo.todayDayNumber()
    }

    public var body: some View {
        Group {
            if !appState.isLoggedIn {
                loggedOutView
            } else if appState.isLoadingDailyCheckIn && appState.dailyCheckInInfo == nil {
                loadingView
            } else if let errorMessage, appState.dailyCheckInInfo == nil {
                ScrollView {
                    JMCloudErrorStateView(
                        title: "签到信息加载失败",
                        message: errorMessage,
                        onRetry: {
                            Task { await loadDailyInfo() }
                        }
                    )
                }
                .refreshable {
                    await loadDailyInfo()
                }
            } else {
                signedInContentView
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(JMDesignTokens.surface)
        .navigationTitle("每日签到")
        .navigationBarTitleDisplayMode(.inline)
        .overlay(alignment: .bottom) {
            if let toastMessage {
                JMAccountToastOverlay(message: toastMessage, isError: toastIsError)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: toastMessage)
        .task(id: appState.currentUser?.uid) {
            if appState.isLoggedIn {
                await loadDailyInfo()
            }
        }
        .onDisappear {
            toastDismissTask?.cancel()
            toastDismissTask = nil
            toastMessage = nil
        }
    }

    // MARK: - States

    private var loggedOutView: some View {
        ScrollView {
            VStack {
                Spacer(minLength: 36)
                JMAccountLoginPromptCard(
                    title: "请先登录 JMComic 账号进行每日签到",
                    message: "登录后可查看当月打卡日历、领取每日 J币与经验奖励，以及连续 3 天 / 7 天额外奖励。",
                    onLogin: {
                        appState.isLoginSheetPresented = true
                    }
                )
                Spacer(minLength: 36)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
        }
    }

    private var loadingView: some View {
        VStack(spacing: 12) {
            ProgressView()
                .tint(JMDesignTokens.accent)
            Text("正在加载本月签到日历...")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Main Content

    private var signedInContentView: some View {
        let info = appState.dailyCheckInInfo

        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                heroCheckInCard(info: info)

                if let info, hasMilestones(info) {
                    milestoneRewardsSection(info: info)
                }

                if let info, !info.allDays.isEmpty {
                    calendarSection(info: info)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 28)
        }
        .refreshable {
            await loadDailyInfo()
        }
    }

    private func heroCheckInCard(info: JMDailyCheckInInfo?) -> some View {
        let checkedIn = appState.isTodayCheckedIn
        let eventTitle = (info?.eventName.isEmpty == false) ? info!.eventName : "本月每日签到"
        let signedCount = info?.signedDaysCount ?? (checkedIn ? 1 : 0)
        let progressText = (info?.currentProgress.isEmpty == false) ? info!.currentProgress : "0%"
        let progressFraction = info?.progressFraction ?? 0

        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Image(systemName: "calendar.badge.checkmark")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(JMDesignTokens.accent)
                        Text(eventTitle)
                            .font(.headline.weight(.bold))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                    }

                    Text("本月已累计签到 \(signedCount) 天 · 连续进度 \(progressText)")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 8)

                statusPill(checkedIn: checkedIn)
            }

            if let user = appState.currentUser {
                HStack(spacing: 10) {
                    accountMetricChip(title: "J币", value: "\(user.coin)", symbol: "bitcoinsign.circle.fill")
                    accountMetricChip(title: "经验", value: "\(user.exp)", symbol: "sparkles")
                    accountMetricChip(title: "等级", value: "Lv.\(user.level)", symbol: "star.fill")
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(JMDesignTokens.secondarySurface)
                        Capsule()
                            .fill(JMDesignTokens.accent)
                            .frame(width: max(progressFraction > 0 ? 8 : 0, proxy.size.width * progressFraction))
                    }
                }
                .frame(height: 8)
                .animation(.easeInOut(duration: 0.25), value: progressFraction)
            }

            Button {
                Task {
                    await triggerCheckIn()
                }
            } label: {
                HStack(spacing: 8) {
                    if appState.isPerformingDailyCheckIn {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                    } else {
                        Image(systemName: checkedIn ? "checkmark.circle.fill" : "hand.tap.fill")
                            .font(.subheadline.weight(.semibold))
                    }

                    Text(checkInButtonTitle(checkedIn: checkedIn))
                        .font(.subheadline.weight(.semibold))
                }
                .foregroundStyle(checkedIn ? Color.green : Color.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(
                    checkedIn ? Color.green.opacity(0.14) : JMDesignTokens.accent,
                    in: RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                        .strokeBorder(
                            checkedIn ? Color.green.opacity(0.35) : Color.clear,
                            lineWidth: JMDesignTokens.hairlineWidth
                        )
                )
            }
            .buttonStyle(.plain)
            .disabled(checkedIn || appState.isPerformingDailyCheckIn)

            if let feedback = appState.lastDailyCheckInMessage, !feedback.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "gift.fill")
                        .font(.caption)
                        .foregroundStyle(JMDesignTokens.accent)
                    Text("最近签到反馈：\(feedback)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(16)
        .background(JMDesignTokens.cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                .strokeBorder(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
        )
    }

    private func statusPill(checkedIn: Bool) -> some View {
        let tint: Color = checkedIn ? .green : JMDesignTokens.accent
        return Text(checkedIn ? "今日已签" : "待签到")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(tint.opacity(0.14), in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(tint.opacity(0.32), lineWidth: JMDesignTokens.hairlineWidth)
            )
    }

    private func accountMetricChip(title: String, value: String, symbol: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: symbol)
                .font(.caption2)
                .foregroundStyle(JMDesignTokens.accent)
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 7)
        .padding(.horizontal, 6)
        .background(
            JMDesignTokens.secondarySurface,
            in: RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
        )
    }

    // MARK: - Milestone Rewards

    private func hasMilestones(_ info: JMDailyCheckInInfo) -> Bool {
        info.threeDaysCoin > 0 || info.threeDaysExp > 0 || info.sevenDaysCoin > 0 || info.sevenDaysExp > 0
    }

    private func milestoneRewardsSection(info: JMDailyCheckInInfo) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("连续签到额外奖励", systemImage: "gift")
                .font(.subheadline.weight(.bold))
                .foregroundStyle(.primary)

            HStack(spacing: 12) {
                milestoneCard(
                    title: "连续 3 天",
                    coin: info.threeDaysCoin,
                    exp: info.threeDaysExp
                )
                milestoneCard(
                    title: "连续 7 天",
                    coin: info.sevenDaysCoin,
                    exp: info.sevenDaysExp
                )
            }
        }
    }

    private func milestoneCard(title: String, coin: Int, exp: Int) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "flame.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(JMDesignTokens.accent)
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
            }

            HStack(spacing: 10) {
                if coin > 0 {
                    Text("+\(coin) J币")
                        .font(.caption.weight(.medium))
                        .monospacedDigit()
                        .foregroundStyle(JMDesignTokens.accent)
                }
                if exp > 0 {
                    Text("+\(exp) EXP")
                        .font(.caption.weight(.medium))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(JMDesignTokens.cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                .strokeBorder(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
        )
    }

    // MARK: - Calendar Grid

    private func calendarSection(info: JMDailyCheckInInfo) -> some View {
        let days = info.allDays
        let currentDay = todayNumber

        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Label("本月打卡日历", systemImage: "calendar")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.primary)

                Spacer()

                Text("已签 \(info.signedDaysCount) / 共 \(days.count) 天")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

            VStack(spacing: 12) {
                LazyVGrid(columns: calendarColumns, spacing: 10) {
                    ForEach(Array(days.enumerated()), id: \.offset) { _, day in
                        dayCell(day: day, isToday: day.dayNumber == currentDay)
                    }
                }

                Rectangle()
                    .fill(JMDesignTokens.hairlineColor)
                    .frame(height: JMDesignTokens.hairlineWidth)

                calendarLegend
            }
            .padding(14)
            .background(JMDesignTokens.cardBackground)
            .clipShape(RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                    .strokeBorder(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
            )
        }
    }

    private func dayCell(day: JMDailyRecordDay, isToday: Bool) -> some View {
        let displayLabel = day.dayNumber.map(String.init) ?? day.date
        let isSigned = day.signed == true
        let isMissed = day.signed == false

        return ZStack(alignment: .topTrailing) {
            VStack(spacing: 2) {
                Text(displayLabel)
                    .font(.caption.weight(isSigned || isToday ? .bold : .medium))
                    .monospacedDigit()
                    .foregroundStyle(
                        isSigned ? Color.white
                            : (isToday ? JMDesignTokens.accent : (isMissed ? Color.secondary.opacity(0.65) : Color.primary))
                    )

                if isSigned {
                    Image(systemName: "checkmark")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.white.opacity(0.95))
                } else if isToday {
                    Text("今")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(JMDesignTokens.accent)
                } else if isMissed {
                    Text("漏")
                        .font(.system(size: 8, weight: .medium))
                        .foregroundStyle(.secondary.opacity(0.6))
                } else {
                    Text(" ")
                        .font(.system(size: 8))
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 44)
            .background(
                RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                    .fill(
                        isSigned ? JMDesignTokens.accent
                            : (isToday ? JMDesignTokens.accent.opacity(0.12) : JMDesignTokens.secondarySurface)
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                    .strokeBorder(
                        isToday && !isSigned ? JMDesignTokens.accent : JMDesignTokens.hairlineColor,
                        lineWidth: isToday && !isSigned ? 1.2 : JMDesignTokens.hairlineWidth
                    )
            )

            if day.bonus {
                Image(systemName: "gift.fill")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(isSigned ? Color.yellow : JMDesignTokens.accent)
                    .padding(3)
            }
        }
    }

    private var calendarLegend: some View {
        HStack(spacing: 14) {
            legendItem(color: JMDesignTokens.accent, label: "已签到")
            legendItem(color: JMDesignTokens.accent.opacity(0.25), borderColor: JMDesignTokens.accent, label: "今日")
            legendItem(color: JMDesignTokens.secondarySurface, label: "漏签/未到")
            HStack(spacing: 4) {
                Image(systemName: "gift.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(JMDesignTokens.accent)
                Text("奖励日")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
    }

    private func legendItem(color: Color, borderColor: Color? = nil, label: String) -> some View {
        HStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .fill(color)
                .frame(width: 10, height: 10)
                .overlay(
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .strokeBorder(borderColor ?? JMDesignTokens.hairlineColor, lineWidth: 0.8)
                )
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Actions

    private func checkInButtonTitle(checkedIn: Bool) -> String {
        if appState.isPerformingDailyCheckIn {
            return "正在签到..."
        }
        return checkedIn ? "今日已完成签到" : "立即签到"
    }

    private func loadDailyInfo() async {
        guard appState.isLoggedIn else { return }
        errorMessage = nil
        do {
            _ = try await appState.refreshDailyCheckInStatus()
        } catch {
            if appState.dailyCheckInInfo == nil {
                errorMessage = error.localizedDescription
            } else {
                showToast("刷新签到信息失败：\(error.localizedDescription)", isError: true)
            }
        }
    }

    private func triggerCheckIn() async {
        guard appState.isLoggedIn else {
            appState.isLoginSheetPresented = true
            return
        }
        do {
            let result = try await appState.performDailyCheckIn()
            if result.isAlreadyCheckedIn {
                showToast(result.message.isEmpty ? "今日已签到" : result.message, isError: false)
            } else {
                let detail = result.message.trimmingCharacters(in: .whitespacesAndNewlines)
                let text = (detail.isEmpty || detail == "签到成功") ? "签到成功" : "签到成功：\(detail)"
                showToast(text, isError: false)
            }
        } catch {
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
}
