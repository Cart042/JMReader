import SwiftUI
import UIKit

/// Application settings covering privacy lock, download concurrency, API/CDN routing, online cache cleanup, and LiveContainer updates.
public struct SettingsView: View {
    @Environment(\.openURL) private var openURL

    private let appState: AppState
    private let appLockManager: AppLockManager
    private let downloadConcurrency: Int
    private let offlineStorageBytes: Int64
    private let showsNavigationTitle: Bool
    private let onDownloadConcurrencyChanged: (@MainActor (Int) -> Void)?

    @State private var concurrency: Int
    @State private var isWifiOnlyDownloadEnabled: Bool = UserDefaults.standard.bool(forKey: DownloadManager.wifiOnlyDefaultsKey)
    @State private var isCompletionNotificationEnabled: Bool = UserDefaults.standard.bool(forKey: DownloadManager.completionNotificationDefaultsKey)
    @State private var isUpdatingNotificationSetting: Bool = false
    @State private var notificationFeedbackMessage: String? = nil
    @State private var isUpdatingAppLock: Bool = false
    private enum DomainRouteKind: String, CaseIterable, Identifiable {
        case api
        case image

        var id: String { rawValue }

        var title: String {
            switch self {
            case .api:
                return "API 节点"
            case .image:
                return "图床 CDN"
            }
        }

        var placeholder: String {
            switch self {
            case .api:
                return "例如 api.example.com 或 https://..."
            case .image:
                return "例如 cdn.example.com 或 https://..."
            }
        }
    }

    @State private var apiDomains: [String] = JMConstants.builtinApiDomains
    @State private var imageDomains: [String] = JMConstants.builtinImageDomains
    @State private var customApiDomains: [String] = []
    @State private var customImageDomains: [String] = []
    @State private var isCustomDomainSheetPresented: Bool = false
    @State private var customDomainKind: DomainRouteKind = .api
    @State private var customDomainInput: String = ""
    @State private var isUpdatingCustomDomain: Bool = false
    @State private var customDomainFeedbackMessage: String? = nil
    @State private var isCustomDomainFeedbackError: Bool = false
    @FocusState private var isCustomDomainFieldFocused: Bool
    @State private var isMeasuringAll: Bool = false
    @State private var isRefreshingDomains: Bool = false
    @State private var domainFeedbackMessage: String? = nil
    @State private var onlineCacheBytes: Int64 = 0
    @State private var diskCacheLimitMB: Int = SettingsView.initialDiskCacheLimitMB()
    @State private var measuredOfflineBytes: Int64 = 0
    @State private var isClearingCache: Bool = false
    @State private var cacheFeedbackMessage: String? = nil
    @State private var metadataRefreshTask: Task<Void, Never>? = nil
    @State private var wifiOnlyMutationGeneration: UInt64 = 0
    @State private var notificationMutationGeneration: UInt64 = 0
    @State private var diskCacheLimitMutationGeneration: UInt64 = 0
    @State private var wifiOnlyUpdateTask: Task<Void, Never>? = nil
    @State private var diskCacheLimitUpdateTask: Task<Void, Never>? = nil
    @State private var sourceFeedbackMessage: String? = nil
    @State private var sourceFeedbackTask: Task<Void, Never>? = nil

    public init(
        appState: AppState,
        appLockManager: AppLockManager,
        downloadConcurrency: Int = 4,
        offlineStorageBytes: Int64 = 0,
        showsNavigationTitle: Bool = true,
        onDownloadConcurrencyChanged: (@MainActor (Int) -> Void)? = nil
    ) {
        self.appState = appState
        self.appLockManager = appLockManager
        self.downloadConcurrency = downloadConcurrency
        self.offlineStorageBytes = offlineStorageBytes
        self.showsNavigationTitle = showsNavigationTitle
        self.onDownloadConcurrencyChanged = onDownloadConcurrencyChanged
        self._concurrency = State(initialValue: Self.clampedConcurrency(downloadConcurrency))
    }

    private var effectiveOfflineBytes: Int64 {
        offlineStorageBytes > 0 ? offlineStorageBytes : measuredOfflineBytes
    }

    private var isFileSharingEnabled: Bool {
        (Bundle.main.object(forInfoDictionaryKey: "UIFileSharingEnabled") as? Bool) ?? false
    }

    private var isOpenInPlaceEnabled: Bool {
        (Bundle.main.object(forInfoDictionaryKey: "LSSupportsOpeningDocumentsInPlace") as? Bool) ?? false
    }

    private var appLockToggleBinding: Binding<Bool> {
        Binding(
            get: { appLockManager.isAppLockEnabled },
            set: { newValue in
                guard !isUpdatingAppLock else { return }
                isUpdatingAppLock = true
                Task {
                    _ = await appLockManager.setAppLockEnabled(newValue)
                    isUpdatingAppLock = false
                }
            }
        )
    }

    private var backgroundBlurToggleBinding: Binding<Bool> {
        Binding(
            get: { appLockManager.isBackgroundBlurEnabled },
            set: { newValue in
                appLockManager.isBackgroundBlurEnabled = newValue
            }
        )
    }

    private var concurrencyBinding: Binding<Int> {
        Binding(
            get: { concurrency },
            set: { newValue in
                let clamped = Self.clampedConcurrency(newValue)
                concurrency = clamped
                onDownloadConcurrencyChanged?(clamped)
            }
        )
    }

    private var isVisibleInHierarchy: Bool {
        showsNavigationTitle || appState.selectedRootTab == .settings
    }

    private var wifiOnlyToggleBinding: Binding<Bool> {
        Binding(
            get: { isWifiOnlyDownloadEnabled },
            set: { newValue in
                wifiOnlyMutationGeneration &+= 1
                isWifiOnlyDownloadEnabled = newValue
                let targetValue = newValue
                let previousTask = wifiOnlyUpdateTask
                wifiOnlyUpdateTask = Task {
                    await previousTask?.value
                    if let manager = appState.downloadManager {
                        await manager.setWifiOnlyEnabled(targetValue)
                        await appState.refreshDownloadState()
                    } else {
                        UserDefaults.standard.set(targetValue, forKey: DownloadManager.wifiOnlyDefaultsKey)
                    }
                }
            }
        )
    }

    private var completionNotificationToggleBinding: Binding<Bool> {
        Binding(
            get: { isCompletionNotificationEnabled },
            set: { newValue in
                guard !isUpdatingNotificationSetting else { return }
                notificationMutationGeneration &+= 1
                isUpdatingNotificationSetting = true
                notificationFeedbackMessage = nil
                Task {
                    if let manager = appState.downloadManager {
                        let resolved = await manager.setCompletionNotificationEnabled(newValue)
                        isCompletionNotificationEnabled = resolved
                        if newValue && !resolved {
                            notificationFeedbackMessage = "未获得系统通知权限，请在系统「设置」中开启 JMReader 通知。"
                        }
                    } else {
                        UserDefaults.standard.set(newValue, forKey: DownloadManager.completionNotificationDefaultsKey)
                        isCompletionNotificationEnabled = newValue
                    }
                    isUpdatingNotificationSetting = false
                }
            }
        )
    }

    private var currentShortVersion: String {
        JMAppUpdateChecker.bundleShortVersion()
    }

    private var currentBuildVersion: String {
        JMAppUpdateChecker.bundleBuildVersion()
    }

    private var isUpdateCheckedUpToDate: Bool {
        guard appState.availableUpdate == nil else { return false }
        if let latest = appState.latestCheckedRelease {
            return JMAppVersionComparator.compare(latest.version, currentShortVersion) <= 0
        }
        return appState.updateStatusMessage?.contains("最新") == true
    }

    private var updateSheetPresentedBinding: Binding<Bool> {
        Binding(
            get: {
                guard appState.isUpdateSheetPresented else { return false }
                return showsNavigationTitle || (appState.selectedRootTab == .settings && appState.navigationPath.isEmpty)
            },
            set: { newValue in
                appState.isUpdateSheetPresented = newValue
            }
        )
    }

    public var body: some View {
        settingsFormWithNavigationTitle
            .tint(JMDesignTokens.accent)
            .onAppear {
                scheduleMetadataRefresh()
            }
            .onDisappear {
                metadataRefreshTask?.cancel()
                metadataRefreshTask = nil
                sourceFeedbackTask?.cancel()
                sourceFeedbackTask = nil
            }
            .refreshable {
                metadataRefreshTask?.cancel()
                metadataRefreshTask = nil
                await refreshAllMetadata()
            }
            .onChange(of: appState.selectedRootTab) { _, newTab in
                if newTab == .settings {
                    scheduleMetadataRefresh()
                } else if !showsNavigationTitle {
                    metadataRefreshTask?.cancel()
                    metadataRefreshTask = nil
                    sourceFeedbackTask?.cancel()
                    sourceFeedbackTask = nil
                }
            }
            .onChange(of: downloadConcurrency) { _, newValue in
                let clamped = Self.clampedConcurrency(newValue)
                if concurrency != clamped {
                    concurrency = clamped
                }
            }
            .onChange(of: appState.currentApiDomain) { _, _ in
                guard isVisibleInHierarchy else { return }
                Task { await reloadDomainLists() }
            }
            .onChange(of: appState.currentImageDomain) { _, _ in
                guard isVisibleInHierarchy else { return }
                Task { await reloadDomainLists() }
            }
            .sheet(isPresented: $isCustomDomainSheetPresented) {
                customDomainManagementSheet
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
            .sheet(isPresented: updateSheetPresentedBinding) {
                JMAppUpdateSheet(
                    appState: appState,
                    currentShortVersion: currentShortVersion,
                    currentBuildVersion: currentBuildVersion
                )
                .preferredColorScheme(appState.appearanceMode.preferredColorScheme)
            }
    }

    @ViewBuilder
    private var settingsFormWithNavigationTitle: some View {
        let form = Form {
            appearanceSection
            accountAndRecordsSection
            privacySecuritySection
            offlineAndSharingSection
            networkRoutingSection
            onlineCacheSection
            appUpdateSection
        }

        if showsNavigationTitle {
            form
                .navigationTitle("设置")
                .navigationBarTitleDisplayMode(.inline)
        } else {
            form
        }
    }

    // MARK: - 0. 外观与显示

    private var appearanceSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Image(systemName: appState.appearanceMode.symbolName)
                        .foregroundStyle(JMDesignTokens.accent)
                        .frame(width: 22)

                    Text("外观主题")

                    Spacer(minLength: 8)

                    Text(appState.appearanceMode.displayTitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Picker("外观主题", selection: Bindable(appState).appearanceMode) {
                    ForEach(JMAppearanceMode.allCases) { mode in
                        Text(mode.displayTitle).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
            }
            .padding(.vertical, 2)
        } header: {
            Text("外观与显示")
        } footer: {
            Text("默认「跟随系统」，自动响应 iOS 系统浅色/深色模式切换。")
        }
    }

    // MARK: - 0.5 账号与记录

    private var accountAndRecordsSection: some View {
        Section {
            if let user = appState.currentUser {
                HStack(spacing: 10) {
                    Image(systemName: "person.crop.circle.fill")
                        .foregroundStyle(JMDesignTokens.accent)
                        .frame(width: 22)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(user.username)
                            .font(.subheadline.weight(.semibold))
                        Text("UID: \(user.uid) · Lv.\(user.level)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 8)

                    Button("切换账号") {
                        appState.isLoginSheetPresented = true
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(JMDesignTokens.accent)
                }
            } else {
                HStack(spacing: 10) {
                    Image(systemName: "person.crop.circle")
                        .foregroundStyle(.secondary)
                        .frame(width: 22)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("未登录")
                            .font(.subheadline.weight(.medium))
                        Text("登录后可同步云端收藏夹与云端观看历史")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 8)

                    Button("立即登录") {
                        appState.isLoginSheetPresented = true
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(JMDesignTokens.accent)
                }
            }

            Toggle(isOn: Bindable(appState).isAutoDailyCheckInEnabled) {
                HStack(spacing: 10) {
                    Image(systemName: "calendar.badge.checkmark")
                        .foregroundStyle(JMDesignTokens.accent)
                        .frame(width: 22)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("启动自动静默签到")
                        Text("已登录账号每日首次启动或切回前台时自动签到")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        } header: {
            Text("账号与签到")
        }
    }

    // MARK: - 1. 隐私与安全

    private var privacySecuritySection: some View {
        Section {
            Toggle(isOn: appLockToggleBinding) {
                HStack(spacing: 10) {
                    Image(systemName: appLockManager.biometricKind.symbolName)
                        .foregroundStyle(JMDesignTokens.accent)
                        .frame(width: 22)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("启动与后台应用锁")
                        Text("当前支持：\(appLockManager.biometricKind.displayName) / 设备密码")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if isUpdatingAppLock || appLockManager.isAuthenticating {
                        Spacer(minLength: 8)
                        ProgressView()
                            .controlSize(.small)
                    }
                }
            }
            .disabled(isUpdatingAppLock || appLockManager.isAuthenticating)

            Toggle(isOn: backgroundBlurToggleBinding) {
                HStack(spacing: 10) {
                    Image(systemName: "eye.slash")
                        .foregroundStyle(JMDesignTokens.accent)
                        .frame(width: 22)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("后台高斯模糊遮罩")
                        Text("切入多任务切换器或后台时自动模糊隐藏画面")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Toggle(isOn: Bindable(appState).isClipboardDetectionEnabled) {
                HStack(spacing: 10) {
                    Image(systemName: "doc.on.clipboard")
                        .foregroundStyle(JMDesignTokens.accent)
                        .frame(width: 22)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("剪贴板车牌号检测")
                        Text("切回前台时自动读取剪贴板中的连续或零散数字编号，关闭后不再读取剪贴板")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if appState.isClipboardDetectionEnabled {
                Toggle(isOn: Bindable(appState).isClipboardAutoSearchEnabled) {
                    HStack(spacing: 10) {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(JMDesignTokens.accent)
                            .frame(width: 22)

                        VStack(alignment: .leading, spacing: 2) {
                            Text("识别后自动搜索")
                            Text("识别到编号后自动跳转到搜索页并搜索；阅读漫画时或关闭后仅展示底部提示。可在系统设置中将「从其他 App 粘贴」设为「允许」以减少弹窗")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            Button {
                appLockManager.lockNow()
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "lock.fill")
                        .frame(width: 22)
                    Text("立即锁定")
                    Spacer()
                    if appLockManager.isLocked {
                        Text("已锁定")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .disabled(appLockManager.biometricKind == .unavailable || appLockManager.isAuthenticating)

            if let errorMessage = appLockManager.authErrorMessage ?? appLockManager.availabilityErrorMessage,
               !errorMessage.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(JMDesignTokens.accent)
                        .padding(.top, 2)
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(JMDesignTokens.accent)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } header: {
            Text("隐私与安全")
        } footer: {
            Text("启用应用锁后，每次进入后台都会锁定界面，返回前台时自动弹出 \(appLockManager.biometricKind.displayName) 或设备密码验证。")
        }
    }

    // MARK: - 2. 离线下载与文件共享

    private var offlineAndSharingSection: some View {
        Section {
            Stepper(value: concurrencyBinding, in: 2...6) {
                HStack(spacing: 10) {
                    Image(systemName: "arrow.down.circle")
                        .foregroundStyle(JMDesignTokens.accent)
                        .frame(width: 22)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("单章并发下载图片数")
                        Text("建议保持 4 并发以平衡速度与稳定性")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 8)

                    Text("\(concurrency)")
                        .font(.headline.monospacedDigit())
                        .foregroundStyle(JMDesignTokens.accent)
                }
            }

            Toggle(isOn: wifiOnlyToggleBinding) {
                HStack(spacing: 10) {
                    Image(systemName: "wifi")
                        .foregroundStyle(JMDesignTokens.accent)
                        .frame(width: 22)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("仅 Wi-Fi 下载")
                        Text("移动网络下自动暂停下载，切回 Wi-Fi 后自动恢复")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Toggle(isOn: completionNotificationToggleBinding) {
                HStack(spacing: 10) {
                    Image(systemName: "bell.badge")
                        .foregroundStyle(JMDesignTokens.accent)
                        .frame(width: 22)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("下载完成本地通知")
                        Text("应用处于后台时，在作品下载完成或结束时推送系统提醒")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if isUpdatingNotificationSetting {
                        Spacer(minLength: 8)
                        ProgressView()
                            .controlSize(.small)
                    }
                }
            }
            .disabled(isUpdatingNotificationSetting)

            if let notificationFeedbackMessage, !notificationFeedbackMessage.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(JMDesignTokens.accent)
                        .padding(.top, 2)
                    Text(notificationFeedbackMessage)
                        .font(.caption)
                        .foregroundStyle(JMDesignTokens.accent)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack(spacing: 10) {
                Image(systemName: "folder.badge.gearshape")
                    .foregroundStyle(JMDesignTokens.accent)
                    .frame(width: 22)

                VStack(alignment: .leading, spacing: 2) {
                    Text("iOS「文件」App 共享目录")
                    Text("Documents/Comics · UIFileSharingEnabled \(isFileSharingEnabled ? "已启用" : "未开启")\(isOpenInPlaceEnabled ? " · 原地打开" : "")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 8)

                Text(isFileSharingEnabled ? "已启用" : "未启用")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(isFileSharingEnabled ? .green : .secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        (isFileSharingEnabled ? Color.green : Color.secondary).opacity(0.14),
                        in: Capsule()
                    )
            }

            HStack(spacing: 10) {
                Image(systemName: "internaldrive")
                    .foregroundStyle(JMDesignTokens.accent)
                    .frame(width: 22)

                Text("离线漫画占用空间")

                Spacer(minLength: 8)

                Text(Self.formattedBytes(effectiveOfflineBytes))
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("离线下载与文件共享")
        } footer: {
            Text("单章并发数限制在 2–6 之间（默认 4），用于防止高频请求触发图床 403 / 520 限流或封禁。已下载章节位于「文件」App 的 Documents/Comics 目录，可直接备份或导入阅读。")
        }
    }

    // MARK: - 3. API 与图床线路

    private var totalCustomDomainCount: Int {
        customApiDomains.count + customImageDomains.count
    }

    private var customDomainSummarySubtitle: String {
        if totalCustomDomainCount == 0 {
            return "添加自建反代或自定义 API / 图床域名"
        }
        return "已保存 \(customApiDomains.count) 个 API · \(customImageDomains.count) 个图床"
    }

    private var networkRoutingSection: some View {
        Section {
            HStack(spacing: 10) {
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .foregroundStyle(JMDesignTokens.accent)
                    .frame(width: 22)

                VStack(alignment: .leading, spacing: 2) {
                    Text("当前 API 线路")
                        .lineLimit(1)
                    Text(appState.currentApiDomain)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 8)

                latencyBadge(for: appState.apiDomainLatencies[appState.currentApiDomain], kind: .api)

                Menu {
                    Button {
                        Task {
                            await appState.cycleNextApiDomain()
                            await reloadDomainLists()
                        }
                    } label: {
                        Label("切换下一节点", systemImage: "arrow.triangle.2.circlepath")
                    }

                    Divider()

                    ForEach(apiDomains, id: \.self) { domain in
                        Button {
                            Task {
                                await appState.selectApiDomain(domain)
                            }
                        } label: {
                            let label = domainMenuLabel(
                                domain,
                                latency: appState.apiDomainLatencies[domain],
                                kind: .api
                            )
                            if domain == appState.currentApiDomain {
                                Label(label, systemImage: "checkmark")
                            } else {
                                Text(label)
                            }
                        }
                    }
                } label: {
                    Text("切换")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .disabled(isMeasuringAll || appState.isMeasuringDomains)
            }

            HStack(spacing: 10) {
                Image(systemName: "photo.stack")
                    .foregroundStyle(JMDesignTokens.accent)
                    .frame(width: 22)

                VStack(alignment: .leading, spacing: 2) {
                    Text("当前图床 CDN")
                        .lineLimit(1)
                    Text(appState.currentImageDomain)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 8)

                latencyBadge(for: appState.imageDomainLatencies[appState.currentImageDomain], kind: .image)

                Menu {
                    Button {
                        Task {
                            await appState.cycleNextImageDomain()
                            await reloadDomainLists()
                        }
                    } label: {
                        Label("切换下一图床", systemImage: "arrow.triangle.2.circlepath")
                    }

                    Divider()

                    ForEach(imageDomains, id: \.self) { domain in
                        Button {
                            Task {
                                await appState.selectImageDomain(domain)
                            }
                        } label: {
                            let label = domainMenuLabel(
                                domain,
                                latency: appState.imageDomainLatencies[domain],
                                kind: .image
                            )
                            if domain == appState.currentImageDomain {
                                Label(label, systemImage: "checkmark")
                            } else {
                                Text(label)
                            }
                        }
                    }
                } label: {
                    Text("切换")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .disabled(isMeasuringAll || appState.isMeasuringDomains)
            }

            Button {
                Task {
                    await measureAndSelectFastestRoutes()
                }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "speedometer")
                        .frame(width: 22)
                    Text(isMeasuringAll || appState.isMeasuringDomains ? "正在并发测速..." : "一键并发测速优选")
                    Spacer()
                    if isMeasuringAll || appState.isMeasuringDomains {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
            }
            .disabled(isMeasuringAll || appState.isMeasuringDomains || isRefreshingDomains)

            Button {
                Task {
                    await refreshRemoteDomains()
                }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "arrow.clockwise")
                        .frame(width: 22)
                    Text(isRefreshingDomains ? "正在刷新远程域名池..." : "刷新远程域名池")
                    Spacer()
                    if isRefreshingDomains {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
            }
            .disabled(isRefreshingDomains || isMeasuringAll || appState.isMeasuringDomains)

            Button {
                customDomainFeedbackMessage = nil
                isCustomDomainFeedbackError = false
                isCustomDomainSheetPresented = true
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "plus.circle")
                        .foregroundStyle(JMDesignTokens.accent)
                        .frame(width: 22)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("自定义节点管理")
                            .foregroundStyle(.primary)
                        Text(customDomainSummarySubtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 8)

                    if totalCustomDomainCount > 0 {
                        Text("\(totalCustomDomainCount)")
                            .font(.caption2.monospacedDigit().weight(.semibold))
                            .foregroundStyle(JMDesignTokens.accent)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(JMDesignTokens.accent.opacity(0.14), in: Capsule())
                    }

                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }

            if let domainFeedbackMessage, !domainFeedbackMessage.isEmpty {
                Text(domainFeedbackMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("API 与图床线路")
        } footer: {
            Text("自动从内置、自定义及远程节点池并发测速，API 按首包延迟优选，图床结合下载速率与延迟优选。")
        }
    }

    private var customDomainManagementSheet: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("节点类型", selection: $customDomainKind) {
                        ForEach(DomainRouteKind.allCases) { kind in
                            Text(kind.title).tag(kind)
                        }
                    }
                    .pickerStyle(.segmented)
                    .disabled(isUpdatingCustomDomain)

                    TextField(customDomainKind.placeholder, text: $customDomainInput)
                        .focused($isCustomDomainFieldFocused)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .submitLabel(.done)
                        .onSubmit {
                            Task {
                                await submitCustomDomain()
                            }
                        }

                    Button {
                        Task {
                            await submitCustomDomain()
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "plus.circle.fill")
                            Text(isUpdatingCustomDomain ? "正在保存..." : "添加\(customDomainKind.title)")
                            Spacer()
                            if isUpdatingCustomDomain {
                                ProgressView()
                                    .controlSize(.small)
                            }
                        }
                    }
                    .disabled(
                        isUpdatingCustomDomain
                            || customDomainInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    )

                    if let customDomainFeedbackMessage, !customDomainFeedbackMessage.isEmpty {
                        HStack(alignment: .top, spacing: 6) {
                            if isCustomDomainFeedbackError {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.caption)
                                    .foregroundStyle(JMDesignTokens.accent)
                                    .padding(.top, 2)
                            }
                            Text(customDomainFeedbackMessage)
                                .font(.caption)
                                .foregroundStyle(
                                    isCustomDomainFeedbackError ? JMDesignTokens.accent : Color.secondary
                                )
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                } header: {
                    Text("添加自定义节点")
                } footer: {
                    Text("支持输入域名、带端口主机或完整 https:// 地址，保存后在远程域名刷新后仍自动保留。")
                }

                Section {
                    if customApiDomains.isEmpty {
                        Text("暂无自定义 API 节点")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(customApiDomains, id: \.self) { domain in
                            customDomainRow(domain, kind: .api)
                        }
                    }
                } header: {
                    Text("已保存的自定义 API 节点（\(customApiDomains.count)）")
                }

                Section {
                    if customImageDomains.isEmpty {
                        Text("暂无自定义图床节点")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(customImageDomains, id: \.self) { domain in
                            customDomainRow(domain, kind: .image)
                        }
                    }
                } header: {
                    Text("已保存的自定义图床 CDN（\(customImageDomains.count)）")
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .tint(JMDesignTokens.accent)
            .navigationTitle("自定义节点管理")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") {
                        isCustomDomainSheetPresented = false
                    }
                }
            }
            .onAppear {
                Task {
                    await reloadDomainLists()
                }
            }
        }
    }

    private func customDomainRow(_ domain: String, kind: DomainRouteKind) -> some View {
        let isActive: Bool = switch kind {
        case .api:
            domain == appState.currentApiDomain
        case .image:
            domain == appState.currentImageDomain
        }

        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(domain)
                    .font(.subheadline.monospaced())
                    .lineLimit(1)
                    .truncationMode(.middle)

                if isActive {
                    Text("当前使用中")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(JMDesignTokens.accent)
                }
            }

            Spacer(minLength: 8)

            if !isActive {
                Button("使用") {
                    Task {
                        switch kind {
                        case .api:
                            await appState.selectApiDomain(domain)
                        case .image:
                            await appState.selectImageDomain(domain)
                        }
                        await reloadDomainLists()
                    }
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(JMDesignTokens.accent)
                .buttonStyle(.borderless)
                .disabled(isUpdatingCustomDomain)
            }

            Button(role: .destructive) {
                Task {
                    await removeCustomDomain(domain, kind: kind)
                }
            } label: {
                Image(systemName: "trash")
                    .font(.subheadline)
            }
            .buttonStyle(.borderless)
            .disabled(isUpdatingCustomDomain)
            .accessibilityLabel("删除自定义节点 \(domain)")
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button(role: .destructive) {
                Task {
                    await removeCustomDomain(domain, kind: kind)
                }
            } label: {
                Label("删除", systemImage: "trash")
            }
            .disabled(isUpdatingCustomDomain)
        }
    }

    // MARK: - 4. 在线缓存清理

    private var onlineCacheSection: some View {
        Section {
            HStack(spacing: 10) {
                Image(systemName: "photo.on.rectangle.angled")
                    .foregroundStyle(JMDesignTokens.accent)
                    .frame(width: 22)

                Text("在线图片缓存大小")

                Spacer(minLength: 8)

                Text(Self.formattedBytes(onlineCacheBytes))
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 10) {
                Image(systemName: "externaldrive.badge.timemachine")
                    .foregroundStyle(JMDesignTokens.accent)
                    .frame(width: 22)

                VStack(alignment: .leading, spacing: 2) {
                    Text("在线缓存上限")
                    Text("超出上限时按最近最少使用自动清理旧图")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 8)

                Menu {
                    ForEach(JMImageLoader.diskCacheLimitOptionsMB, id: \.self) { optionMB in
                        Button {
                            enqueueDiskCacheLimitUpdate(optionMB)
                        } label: {
                            let label = Self.formattedCacheLimitMB(optionMB)
                            if optionMB == diskCacheLimitMB {
                                Label(label, systemImage: "checkmark")
                            } else {
                                Text(label)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(Self.formattedCacheLimitMB(diskCacheLimitMB))
                            .font(.subheadline.monospacedDigit().weight(.medium))
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption2.weight(.semibold))
                    }
                    .foregroundStyle(JMDesignTokens.accent)
                }
                .disabled(isClearingCache)
            }

            Button(role: .destructive) {
                Task {
                    await clearOnlineCaches()
                }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "trash")
                        .frame(width: 22)
                    Text(isClearingCache ? "正在清理在线缓存..." : "一键清理在线缓存")
                    Spacer()
                    if isClearingCache {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
            }
            .disabled(isClearingCache)

            if let cacheFeedbackMessage, !cacheFeedbackMessage.isEmpty {
                Text(cacheFeedbackMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("在线缓存清理")
        } footer: {
            Text("仅清理在线浏览产生的内存与临时磁盘缓存（不影响已下载的离线漫画及导出文件）。缓存超过上限后将自动按 LRU 回收旧页面。")
        }
    }

    // MARK: - 5. 应用更新（LiveContainer）

    private var appUpdateSection: some View {
        Section {
            HStack(spacing: 10) {
                Image(systemName: "arrow.triangle.2.circlepath.circle")
                    .foregroundStyle(JMDesignTokens.accent)
                    .frame(width: 22)

                VStack(alignment: .leading, spacing: 2) {
                    Text("当前版本")
                        .lineLimit(1)
                    Text("v\(currentShortVersion) (\(currentBuildVersion))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                if appState.availableUpdate != nil {
                    Text("发现新版本")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(JMDesignTokens.accent)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(JMDesignTokens.accent.opacity(0.14), in: Capsule())
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                } else if isUpdateCheckedUpToDate {
                    Text("最新")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.green)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.green.opacity(0.14), in: Capsule())
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }

            if let release = appState.availableUpdate {
                Button {
                    appState.isUpdateSheetPresented = true
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "sparkles")
                            .foregroundStyle(.white)
                            .frame(width: 22)

                        VStack(alignment: .leading, spacing: 2) {
                            Text("查看新版本 v\(release.version) 并更新")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                            if let sizeBytes = release.ipaSizeBytes, sizeBytes > 0 {
                                Text("IPA 安装包 · \(Self.formattedBytes(sizeBytes))")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.white.opacity(0.88))
                                    .lineLimit(1)
                            }
                        }

                        Spacer(minLength: 8)

                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white.opacity(0.9))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(
                        JMDesignTokens.accent,
                        in: RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
                .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
            }

            Toggle(isOn: Bindable(appState).isAutoUpdateCheckEnabled) {
                HStack(spacing: 10) {
                    Image(systemName: "clock.arrow.circlepath")
                        .foregroundStyle(JMDesignTokens.accent)
                        .frame(width: 22)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("启动自动检查 GitHub 更新")
                        Text("冷启动时按 12 小时冷却静默检查新版本")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Button {
                Task {
                    await appState.checkForUpdates(manual: true)
                }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "arrow.down.app")
                        .frame(width: 22)
                    Text(appState.isCheckingForUpdate ? "正在检查 GitHub 更新..." : "立即检查 GitHub 更新")
                    Spacer()
                    if appState.isCheckingForUpdate {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
            }
            .disabled(appState.isCheckingForUpdate)

            if let errorMessage = appState.updateErrorMessage, !errorMessage.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(JMDesignTokens.accent)
                        .padding(.top, 2)
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(JMDesignTokens.accent)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else if let statusMessage = appState.updateStatusMessage, !statusMessage.isEmpty {
                Text(statusMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Image(systemName: "shippingbox")
                        .foregroundStyle(JMDesignTokens.accent)
                        .frame(width: 22)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("LiveContainer 内置软件源")
                            .lineLimit(1)
                        Text(JMConstants.liveContainerSourceURL)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }

                JMFlowLayout(horizontalSpacing: 8, verticalSpacing: 8) {
                    Button {
                        openLiveContainerAddSource()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "plus.square.on.square")
                                .font(.caption.weight(.semibold))
                            Text("添加到 LiveContainer")
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            JMDesignTokens.accent,
                            in: RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                        )
                    }
                    .buttonStyle(.borderless)

                    Button {
                        copyLiveContainerSourceURL()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "doc.on.doc")
                                .font(.caption.weight(.semibold))
                            Text("复制源链接")
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                        }
                        .foregroundStyle(JMDesignTokens.accent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            JMDesignTokens.accent.opacity(0.12),
                            in: RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                        )
                    }
                    .buttonStyle(.borderless)
                }

                Text("单应用模式或 LiveContainer2 若未响应一键添加，请点「复制源链接」后在 LiveContainer 软件源中手动粘贴。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let sourceFeedbackMessage, !sourceFeedbackMessage.isEmpty {
                    Text(sourceFeedbackMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.vertical, 2)
        } header: {
            Text("应用更新（LiveContainer）")
        } footer: {
            Text("iOS 原生应用无法原地自替换二进制；通过 LiveContainer 软件源或应用内下载 IPA 分享到 LiveContainer 覆盖更新，不占用 SideStore 3 应用名额且保留全部本地数据。")
        }
    }

    // MARK: - Actions & Helpers

    private func openLiveContainerAddSource() {
        guard let url = JMLiveContainerLinks.addSourceURL() else {
            showTemporarySourceFeedback("软件源链接无效")
            return
        }
        openURL(url) { accepted in
            if !accepted {
                showTemporarySourceFeedback("未能唤起 LiveContainer，请点击「复制源链接」后在 LiveContainer 软件源中手动粘贴添加。")
            }
        }
    }

    private func copyLiveContainerSourceURL() {
        UIPasteboard.general.string = JMConstants.liveContainerSourceURL
        appState.registerSelfCopiedPasteboard()
        JMHaptics.success()
        showTemporarySourceFeedback("已复制 LiveContainer 软件源链接")
    }

    private func showTemporarySourceFeedback(_ message: String) {
        sourceFeedbackTask?.cancel()
        sourceFeedbackMessage = message
        sourceFeedbackTask = Task {
            try? await Task.sleep(for: .seconds(2.8))
            guard !Task.isCancelled else { return }
            sourceFeedbackMessage = nil
            sourceFeedbackTask = nil
        }
    }

    private func scheduleMetadataRefresh() {
        guard isVisibleInHierarchy else { return }
        metadataRefreshTask?.cancel()
        metadataRefreshTask = Task {
            await refreshAllMetadata()
        }
    }

    private func refreshAllMetadata() async {
        let wifiGen = wifiOnlyMutationGeneration
        let notifGen = notificationMutationGeneration
        let cacheLimitGen = diskCacheLimitMutationGeneration

        appLockManager.refreshBiometricStatus()
        if let manager = appState.downloadManager {
            let fetchedWifiOnly = await manager.isWifiOnlyEnabled()
            if !Task.isCancelled, wifiOnlyMutationGeneration == wifiGen {
                isWifiOnlyDownloadEnabled = fetchedWifiOnly
            }
            let fetchedNotifications = await manager.isCompletionNotificationEnabled()
            if !Task.isCancelled, !isUpdatingNotificationSetting, notificationMutationGeneration == notifGen {
                isCompletionNotificationEnabled = fetchedNotifications
            }
        }
        guard !Task.isCancelled else { return }
        await reloadDomainLists()
        guard !Task.isCancelled else { return }

        let fetchedDiskLimit = await JMImageLoader.shared.diskCacheLimitMB()
        if !Task.isCancelled, diskCacheLimitMutationGeneration == cacheLimitGen {
            diskCacheLimitMB = fetchedDiskLimit
        }
        let fetchedCacheBytes = await JMImageLoader.shared.diskCacheByteCount()
        guard !Task.isCancelled else { return }
        onlineCacheBytes = fetchedCacheBytes

        let offlineBytes = await Task.detached(priority: .utility) {
            Self.measureDocumentsComicsBytes()
        }.value
        guard !Task.isCancelled else { return }
        measuredOfflineBytes = offlineBytes
    }

    private func enqueueDiskCacheLimitUpdate(_ limitMB: Int) {
        diskCacheLimitMutationGeneration &+= 1
        let generation = diskCacheLimitMutationGeneration
        let previousTask = diskCacheLimitUpdateTask
        diskCacheLimitMB = limitMB
        cacheFeedbackMessage = nil
        diskCacheLimitUpdateTask = Task {
            await previousTask?.value
            await JMImageLoader.shared.setDiskCacheLimitMB(limitMB)
            let resolvedLimit = await JMImageLoader.shared.diskCacheLimitMB()
            let resolvedBytes = await JMImageLoader.shared.diskCacheByteCount()
            if diskCacheLimitMutationGeneration == generation {
                diskCacheLimitMB = resolvedLimit
            }
            onlineCacheBytes = resolvedBytes
        }
    }

    private func reloadDomainLists() async {
        apiDomains = await JMDomainManager.shared.apiDomains()
        imageDomains = await JMDomainManager.shared.imageDomains()
        customApiDomains = await JMDomainManager.shared.customApiDomains()
        customImageDomains = await JMDomainManager.shared.customImageDomains()
        let latestApi = await JMDomainManager.shared.currentApiDomain()
        if appState.currentApiDomain != latestApi {
            appState.currentApiDomain = latestApi
        }
        let latestImage = await JMDomainManager.shared.currentImageDomain()
        if appState.currentImageDomain != latestImage {
            appState.currentImageDomain = latestImage
        }
    }

    private func submitCustomDomain() async {
        guard !isUpdatingCustomDomain else { return }
        let raw = customDomainInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            customDomainFeedbackMessage = "请输入域名或主机地址"
            isCustomDomainFeedbackError = true
            return
        }

        let targetKind = customDomainKind
        isUpdatingCustomDomain = true
        customDomainFeedbackMessage = nil
        isCustomDomainFeedbackError = false
        defer { isUpdatingCustomDomain = false }

        let normalizedCandidate = JMIdentifier.normalizeDomain(raw)
        let alreadyExists: Bool
        switch targetKind {
        case .api:
            alreadyExists = customApiDomains.contains(normalizedCandidate)
        case .image:
            alreadyExists = customImageDomains.contains(normalizedCandidate)
        }

        let added: String?
        switch targetKind {
        case .api:
            added = await appState.addCustomApiDomain(raw)
        case .image:
            added = await appState.addCustomImageDomain(raw)
        }

        guard let added else {
            customDomainFeedbackMessage = "域名格式无效，请输入有效主机名（如 proxy.example.com）"
            isCustomDomainFeedbackError = true
            return
        }

        isCustomDomainFieldFocused = false
        await reloadDomainLists()
        customDomainInput = ""
        if alreadyExists {
            customDomainFeedbackMessage = "节点 \(added) 已在自定义列表中"
            isCustomDomainFeedbackError = false
        } else {
            let kindText = targetKind.title
            customDomainFeedbackMessage = "已添加自定义\(kindText)：\(added)"
            isCustomDomainFeedbackError = false
            domainFeedbackMessage = "已添加自定义\(kindText)：\(added)"
        }
    }

    private func removeCustomDomain(_ domain: String, kind: DomainRouteKind) async {
        guard !isUpdatingCustomDomain else { return }
        isUpdatingCustomDomain = true
        defer { isUpdatingCustomDomain = false }

        switch kind {
        case .api:
            await appState.removeCustomApiDomain(domain)
        case .image:
            await appState.removeCustomImageDomain(domain)
        }
        await reloadDomainLists()
        let kindText = kind.title
        customDomainFeedbackMessage = "已移除自定义\(kindText)：\(domain)"
        isCustomDomainFeedbackError = false
        domainFeedbackMessage = "已移除自定义\(kindText)：\(domain)"
    }

    private func measureAndSelectFastestRoutes() async {
        guard !isMeasuringAll else { return }
        isMeasuringAll = true
        domainFeedbackMessage = nil
        defer { isMeasuringAll = false }

        let (apiResults, imageResults) = await appState.measureAllDomainsConcurrently()
        await reloadDomainLists()

        let apiReachable = apiResults.filter(\.isReachable).count
        let imageReachable = imageResults.filter(\.isReachable).count
        var summaryParts: [String] = [
            "测速完成：API 可达 \(apiReachable)/\(apiResults.count)，图床可达 \(imageReachable)/\(imageResults.count)"
        ]
        if let bestApi = appState.apiDomainLatencies[appState.currentApiDomain],
           bestApi.isReachable,
           let brief = Self.briefApiSummary(for: bestApi) {
            summaryParts.append("API \(brief)")
        }
        if let bestImage = appState.imageDomainLatencies[appState.currentImageDomain],
           bestImage.isReachable,
           let brief = Self.briefImageSummary(for: bestImage) {
            summaryParts.append("图床 \(brief)")
        }
        domainFeedbackMessage = summaryParts.joined(separator: " · ")
    }

    private func refreshRemoteDomains() async {
        guard !isRefreshingDomains else { return }
        isRefreshingDomains = true
        domainFeedbackMessage = nil
        defer { isRefreshingDomains = false }

        let updated = await appState.refreshApiDomains(force: true)
        await reloadDomainLists()
        domainFeedbackMessage = "已刷新远程域名池，当前共 \(updated.count) 个 API 节点"
    }

    private func clearOnlineCaches() async {
        guard !isClearingCache else { return }
        isClearingCache = true
        cacheFeedbackMessage = nil
        defer { isClearingCache = false }

        do {
            try await JMImageLoader.shared.clearAllCaches()
            onlineCacheBytes = await JMImageLoader.shared.diskCacheByteCount()
            cacheFeedbackMessage = "在线图片与内存缓存已清空，离线漫画未受影响"
        } catch {
            cacheFeedbackMessage = "清理缓存失败：\(error.localizedDescription)"
        }
    }

    @ViewBuilder
    private func latencyBadge(for latency: JMDomainLatency?, kind: DomainRouteKind) -> some View {
        if let info = latencyPresentation(for: latency, kind: kind) {
            Text(info.text)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(info.tint)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(info.tint.opacity(0.14), in: Capsule())
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    private func latencyPresentation(
        for latency: JMDomainLatency?,
        kind: DomainRouteKind
    ) -> (text: String, tint: Color)? {
        guard let latency else { return nil }
        guard latency.isReachable else {
            return ("不可达", JMDesignTokens.accent)
        }

        let primaryMs = latency.ttfbMs ?? latency.latencyMs
        switch kind {
        case .api:
            if let ms = primaryMs {
                let fastThreshold: Double = latency.ttfbMs != nil ? 350 : 450
                let moderateThreshold: Double = latency.ttfbMs != nil ? 800 : 1000
                let tint: Color = ms < fastThreshold
                    ? .green
                    : (ms < moderateThreshold ? .orange : JMDesignTokens.accent)
                return ("\(Int(ms.rounded())) ms", tint)
            }
            return ("可用", .green)

        case .image:
            if let kbps = latency.throughputKBps, kbps.isFinite, kbps > 0 {
                let tint: Color
                if kbps >= 1024 {
                    if let ms = primaryMs, ms >= 1200 {
                        tint = .orange
                    } else {
                        tint = .green
                    }
                } else if kbps >= 300 {
                    tint = .orange
                } else {
                    tint = JMDesignTokens.accent
                }
                return (Self.formattedThroughput(kbps), tint)
            }
            if let ms = primaryMs {
                let fastThreshold: Double = latency.ttfbMs != nil ? 350 : 450
                let moderateThreshold: Double = latency.ttfbMs != nil ? 800 : 1000
                let tint: Color = ms < fastThreshold
                    ? .green
                    : (ms < moderateThreshold ? .orange : JMDesignTokens.accent)
                return ("\(Int(ms.rounded())) ms", tint)
            }
            return ("可用", .green)
        }
    }

    private func domainMenuLabel(
        _ domain: String,
        latency: JMDomainLatency?,
        kind: DomainRouteKind
    ) -> String {
        guard let latency else { return domain }
        guard latency.isReachable else { return "\(domain) (不可达)" }

        let primaryMs = latency.ttfbMs ?? latency.latencyMs
        var parts: [String] = []
        switch kind {
        case .api:
            if let ms = primaryMs {
                parts.append("\(Int(ms.rounded()))ms")
            }
            if let connectMs = latency.connectMs, connectMs >= 1, !latency.isReusedConnection {
                parts.append("握手\(Int(connectMs.rounded()))ms")
            }
            if let proto = Self.formattedProtocol(latency.networkProtocol) {
                parts.append(proto)
            }

        case .image:
            if let kbps = latency.throughputKBps, kbps.isFinite, kbps > 0 {
                parts.append(Self.formattedThroughput(kbps))
            }
            if let ms = primaryMs {
                parts.append("\(Int(ms.rounded()))ms")
            }
            if let proto = Self.formattedProtocol(latency.networkProtocol) {
                parts.append(proto)
            }
        }

        if parts.isEmpty {
            return "\(domain) (可用)"
        }
        return "\(domain) (\(parts.joined(separator: " · ")))"
    }

    private static func formattedThroughput(_ kbps: Double) -> String {
        if kbps >= 1024 {
            let mbps = kbps / 1024.0
            return mbps >= 10
                ? String(format: "%.0f MB/s", mbps)
                : String(format: "%.1f MB/s", mbps)
        }
        return "\(max(1, Int(kbps.rounded()))) KB/s"
    }

    private static func formattedProtocol(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let lower = raw.lowercased()
        if lower == "h2" || lower.hasPrefix("h2-") {
            return "h2"
        }
        if lower == "h3" || lower.hasPrefix("h3-") {
            return "h3"
        }
        if lower.hasPrefix("http/1") {
            return "h1"
        }
        return raw
    }

    private static func briefApiSummary(for latency: JMDomainLatency) -> String? {
        var parts: [String] = []
        if let ms = latency.ttfbMs ?? latency.latencyMs {
            parts.append("\(Int(ms.rounded()))ms")
        }
        if let proto = formattedProtocol(latency.networkProtocol) {
            parts.append(proto)
        }
        return parts.isEmpty ? nil : parts.joined(separator: "/")
    }

    private static func briefImageSummary(for latency: JMDomainLatency) -> String? {
        let primaryMs = latency.ttfbMs ?? latency.latencyMs
        if let kbps = latency.throughputKBps, kbps.isFinite, kbps > 0 {
            let speed = formattedThroughput(kbps)
            if let ms = primaryMs {
                return "\(speed) (\(Int(ms.rounded()))ms)"
            }
            return speed
        }
        if let ms = primaryMs {
            return "\(Int(ms.rounded()))ms"
        }
        return nil
    }

    private static func initialDiskCacheLimitMB() -> Int {
        let stored = UserDefaults.standard.integer(forKey: JMImageLoader.diskCacheLimitMBDefaultsKey)
        guard stored > 0 else {
            return JMImageLoader.defaultDiskCacheLimitMB
        }
        let lower = JMImageLoader.diskCacheLimitOptionsMB.first ?? 250
        let upper = JMImageLoader.diskCacheLimitOptionsMB.last ?? 2048
        return min(max(stored, lower), upper)
    }

    private static func clampedConcurrency(_ value: Int) -> Int {
        min(max(value, 2), 6)
    }

    private static func formattedBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }

    private static func formattedCacheLimitMB(_ limitMB: Int) -> String {
        if limitMB >= 1024, limitMB % 1024 == 0 {
            return "\(limitMB / 1024) GB"
        }
        return "\(limitMB) MB"
    }

    private nonisolated static func measureDocumentsComicsBytes() -> Int64 {
        let fm = FileManager.default
        guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return 0
        }
        let comicsURL = docs.appendingPathComponent("Comics", isDirectory: true)
        guard fm.fileExists(atPath: comicsURL.path),
              let enumerator = fm.enumerator(
                  at: comicsURL,
                  includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                  options: [.skipsHiddenFiles]
              ) else {
            return 0
        }

        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize else {
                continue
            }
            total += Int64(size)
        }
        return total
    }
}

// MARK: - LiveContainer App Update Sheet

private struct JMShareableIPAFile: Identifiable, Equatable, Sendable {
    let id = UUID()
    let url: URL
}

private struct JMAppUpdateSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    let appState: AppState
    let currentShortVersion: String
    let currentBuildVersion: String

    @State private var shareFileItem: JMShareableIPAFile? = nil
    @State private var directInstallFeedbackMessage: String? = nil
    @State private var directInstallFeedbackTask: Task<Void, Never>? = nil
    @State private var actionFeedbackMessage: String? = nil
    @State private var actionFeedbackTask: Task<Void, Never>? = nil
    @State private var isSheetVisible: Bool = false

    private var displayedRelease: JMAppRelease? {
        appState.availableUpdate ?? appState.latestCheckedRelease
    }

    var body: some View {
        NavigationStack {
            Group {
                if let release = displayedRelease {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            versionSummaryCard(for: release)
                            releaseNotesCard(for: release)
                            primaryDownloadActionCard(for: release)
                            directInstallActionCard(for: release)
                            additionalActionsCard(for: release)
                        }
                        .padding(16)
                    }
                    .background(JMDesignTokens.surface)
                } else {
                    VStack(spacing: 12) {
                        Image(systemName: "checkmark.circle")
                            .font(.system(size: 38, weight: .semibold))
                            .foregroundStyle(JMDesignTokens.accent)
                        Text("暂无可用更新信息")
                            .font(.headline)
                        Text("请返回设置页面重新检查 GitHub Release。")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(JMDesignTokens.surface)
                }
            }
            .navigationTitle(appState.availableUpdate != nil ? "发现新版本" : "版本详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") {
                        dismiss()
                    }
                }
            }
        }
        .tint(JMDesignTokens.accent)
        .onAppear {
            isSheetVisible = true
        }
        .onDisappear {
            isSheetVisible = false
            directInstallFeedbackTask?.cancel()
            directInstallFeedbackTask = nil
            actionFeedbackTask?.cancel()
            actionFeedbackTask = nil
        }
        .onChange(of: appState.ipaDownloadCompletionCount) { _, _ in
            guard isSheetVisible,
                  shareFileItem == nil,
                  let release = displayedRelease,
                  let verifiedURL = appState.validDownloadedIPAURL(for: release.id) else {
                return
            }
            shareFileItem = JMShareableIPAFile(url: verifiedURL)
        }
        .sheet(item: $shareFileItem) { item in
            JMIPAFileShareSheet(fileURL: item.url)
                .ignoresSafeArea()
        }
    }

    private func versionSummaryCard(for release: JMAppRelease) -> some View {
        let trimmedTitle = release.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let showsDistinctTitle = !trimmedTitle.isEmpty
            && trimmedTitle != release.tagName
            && trimmedTitle != "v\(release.version)"
            && trimmedTitle != release.version

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("v\(currentShortVersion)")
                    .font(.subheadline.monospacedDigit().weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Image(systemName: "arrow.right")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)

                Text("v\(release.version)")
                    .font(.title3.monospacedDigit().weight(.bold))
                    .foregroundStyle(JMDesignTokens.accent)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)

                if release.isPrerelease {
                    Text("预发布")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.14), in: Capsule())
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }

                Spacer(minLength: 4)
            }

            if showsDistinctTitle {
                Text(trimmedTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            JMFlowLayout(horizontalSpacing: 8, verticalSpacing: 6) {
                metadataChip(
                    icon: "tag",
                    text: "当前 Build \(currentBuildVersion)"
                )

                if let publishedAt = release.publishedAt {
                    metadataChip(
                        icon: "calendar",
                        text: "发布于 \(Self.formattedReleaseDate(publishedAt))"
                    )
                }

                if let sizeBytes = release.ipaSizeBytes, sizeBytes > 0 {
                    metadataChip(
                        icon: "doc.zipper",
                        text: "IPA · \(Self.formattedBytes(sizeBytes))"
                    )
                } else if let fileName = release.ipaFileName, !fileName.isEmpty {
                    metadataChip(
                        icon: "doc.zipper",
                        text: fileName
                    )
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            JMDesignTokens.cardBackground,
            in: RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                .strokeBorder(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
        }
    }

    private func metadataChip(icon: String, text: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(text)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            JMDesignTokens.secondarySurface,
            in: RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
        )
    }

    private func releaseNotesCard(for release: JMAppRelease) -> some View {
        let normalizedNotes = release.releaseNotes
            .replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "doc.plaintext")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(JMDesignTokens.accent)
                Text("更新说明")
                    .font(.subheadline.weight(.semibold))
            }

            if normalizedNotes.isEmpty {
                Text("暂无更新日志，可点击下方「在浏览器打开 Release」查看详情。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ScrollView {
                    Text(normalizedNotes)
                        .font(.footnote)
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(minHeight: 60, maxHeight: 200)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            JMDesignTokens.cardBackground,
            in: RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                .strokeBorder(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
        }
    }

    private func primaryDownloadActionCard(for release: JMAppRelease) -> some View {
        let hasValidDownloadedIPA = appState.validDownloadedIPAURL(for: release.id) != nil

        return VStack(alignment: .leading, spacing: 10) {
            if appState.isDownloadingIPA {
                VStack(alignment: .leading, spacing: 10) {
                    if let progress = appState.ipaDownloadProgress {
                        let clamped = min(max(progress, 0.0), 1.0)
                        HStack(spacing: 8) {
                            Text("正在下载 IPA 安装包...")
                                .font(.subheadline.weight(.medium))
                                .lineLimit(1)
                            Spacer(minLength: 8)
                            Text("\(Int((clamped * 100).rounded()))%")
                                .font(.subheadline.monospacedDigit().weight(.semibold))
                                .foregroundStyle(JMDesignTokens.accent)
                        }

                        ProgressView(value: clamped, total: 1.0)
                            .tint(JMDesignTokens.accent)
                    } else {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text("正在下载 IPA 安装包...")
                                .font(.subheadline.weight(.medium))
                        }
                    }

                    Button(role: .destructive) {
                        appState.cancelIPADownload()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "xmark.circle")
                            Text("取消下载")
                                .font(.subheadline.weight(.semibold))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(
                            Color.red.opacity(0.10),
                            in: RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                        )
                    }
                    .buttonStyle(.plain)
                }
            } else if hasValidDownloadedIPA {
                Button {
                    if let verifiedURL = appState.validDownloadedIPAURL(for: release.id) {
                        shareFileItem = JMShareableIPAFile(url: verifiedURL)
                    } else {
                        appState.invalidateDownloadedIPA()
                        startIPADownload()
                    }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.subheadline.weight(.semibold))
                        Text("分享已下载 IPA 到 LiveContainer（推荐）")
                            .font(.subheadline.weight(.semibold))
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                            .minimumScaleFactor(0.85)
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
                    .padding(.horizontal, 12)
                    .background(
                        JMDesignTokens.accent,
                        in: RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                    )
                }
                .buttonStyle(.plain)

                Button {
                    startIPADownload()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption.weight(.semibold))
                        Text("重新下载 IPA 安装包")
                            .font(.caption.weight(.medium))
                    }
                    .foregroundStyle(JMDesignTokens.accent)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
                }
                .buttonStyle(.plain)
                .disabled(release.ipaDownloadURL == nil)
            } else {
                Button {
                    startIPADownload()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.subheadline.weight(.semibold))
                        Text("应用内下载 IPA 并分享到 LiveContainer（推荐）")
                            .font(.subheadline.weight(.semibold))
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                            .minimumScaleFactor(0.85)
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
                    .padding(.horizontal, 12)
                    .background(
                        release.ipaDownloadURL == nil ? Color.secondary.opacity(0.45) : JMDesignTokens.accent,
                        in: RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
                .disabled(release.ipaDownloadURL == nil)
            }

            if let errorMessage = appState.updateErrorMessage, !errorMessage.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(JMDesignTokens.accent)
                        .padding(.top, 2)
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(JMDesignTokens.accent)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Text(
                release.ipaDownloadURL == nil
                    ? "该 Release 暂未附带 .ipa 安装包，可通过下方浏览器链接查看或等待构建完成。"
                    : "下载完成后会弹出系统分享面板，选择 LiveContainer 即可原地覆盖更新（单应用与多任务模式均适用），保留全部本地数据且不占用 SideStore 应用名额。"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            JMDesignTokens.cardBackground,
            in: RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                .strokeBorder(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
        }
    }

    private func directInstallActionCard(for release: JMAppRelease) -> some View {
        let installURL = release.ipaDownloadURL.flatMap { JMLiveContainerLinks.installURL(for: $0) }

        return VStack(alignment: .leading, spacing: 8) {
            Button {
                guard let installURL else { return }
                directInstallFeedbackTask?.cancel()
                directInstallFeedbackTask = nil
                directInstallFeedbackMessage = nil
                openURL(installURL) { accepted in
                    if !accepted, isSheetVisible {
                        showTemporaryDirectInstallFeedback("未能唤起 LiveContainer，请使用上方「应用内下载 IPA 并分享」导入。")
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.up.forward.app")
                        .font(.subheadline.weight(.semibold))
                    Text("一键唤起 LiveContainer 拉取更新")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
                .foregroundStyle(installURL == nil ? Color.secondary : JMDesignTokens.accent)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 11)
                .padding(.horizontal, 12)
                .background(
                    (installURL == nil ? Color.secondary : JMDesignTokens.accent).opacity(0.12),
                    in: RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                )
            }
            .buttonStyle(.plain)
            .disabled(installURL == nil || appState.isDownloadingIPA)

            if let directInstallFeedbackMessage, !directInstallFeedbackMessage.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(JMDesignTokens.accent)
                        .padding(.top, 2)
                    Text(directInstallFeedbackMessage)
                        .font(.caption)
                        .foregroundStyle(JMDesignTokens.accent)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Text("多任务模式下可直接唤起；单应用模式下请用上方分享导入")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            JMDesignTokens.cardBackground,
            in: RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                .strokeBorder(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
        }
    }

    private func additionalActionsCard(for release: JMAppRelease) -> some View {
        let canIgnore = appState.availableUpdate?.id == release.id

        return VStack(spacing: 0) {
            actionListRow(
                icon: "plus.square.on.square",
                title: "添加 LiveContainer 软件源",
                subtitle: "单应用模式或 LiveContainer2 请优先点下方「复制源链接」手动添加",
                tint: JMDesignTokens.accent
            ) {
                guard let url = JMLiveContainerLinks.addSourceURL() else {
                    showTemporaryActionFeedback("软件源链接无效")
                    return
                }
                openURL(url) { accepted in
                    if !accepted, isSheetVisible {
                        showTemporaryActionFeedback("未能唤起 LiveContainer，请点击「复制源链接」后在 LiveContainer 软件源中手动粘贴添加。")
                    }
                }
            }

            rowHairline

            actionListRow(
                icon: "doc.on.doc",
                title: "复制源链接",
                tint: JMDesignTokens.accent
            ) {
                UIPasteboard.general.string = JMConstants.liveContainerSourceURL
                appState.registerSelfCopiedPasteboard()
                JMHaptics.success()
                showTemporaryActionFeedback("已复制 LiveContainer 软件源链接")
            }

            rowHairline

            actionListRow(
                icon: "safari",
                title: "在浏览器打开 Release",
                tint: .primary
            ) {
                openURL(release.htmlURL)
            }

            if canIgnore {
                rowHairline

                actionListRow(
                    icon: "eye.slash",
                    title: "忽略此版本",
                    tint: .secondary,
                    titleColor: .secondary
                ) {
                    Task {
                        await appState.ignoreAvailableUpdate()
                    }
                }
            }

            if let actionFeedbackMessage, !actionFeedbackMessage.isEmpty {
                rowHairline

                Text(actionFeedbackMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .background(
            JMDesignTokens.cardBackground,
            in: RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                .strokeBorder(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
        }
    }

    private var rowHairline: some View {
        Rectangle()
            .fill(JMDesignTokens.hairlineColor)
            .frame(height: JMDesignTokens.hairlineWidth)
            .padding(.leading, 44)
    }

    private func actionListRow(
        icon: String,
        title: String,
        subtitle: String? = nil,
        tint: Color,
        titleColor: Color = .primary,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.subheadline)
                    .foregroundStyle(tint)
                    .frame(width: 22)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline)
                        .foregroundStyle(titleColor)
                        .lineLimit(1)

                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Spacer(minLength: 8)

                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func startIPADownload() {
        Task {
            await appState.downloadAvailableUpdateIPA()
        }
    }

    private func showTemporaryDirectInstallFeedback(_ message: String) {
        directInstallFeedbackTask?.cancel()
        directInstallFeedbackMessage = message
        directInstallFeedbackTask = Task {
            try? await Task.sleep(for: .seconds(4.0))
            guard !Task.isCancelled else { return }
            directInstallFeedbackMessage = nil
            directInstallFeedbackTask = nil
        }
    }

    private func showTemporaryActionFeedback(_ message: String) {
        actionFeedbackTask?.cancel()
        actionFeedbackMessage = message
        actionFeedbackTask = Task {
            try? await Task.sleep(for: .seconds(2.8))
            guard !Task.isCancelled else { return }
            actionFeedbackMessage = nil
            actionFeedbackTask = nil
        }
    }

    private static func formattedReleaseDate(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .omitted)
    }

    private static func formattedBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }
}

private struct JMIPAFileShareSheet: UIViewControllerRepresentable {
    let fileURL: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(
            activityItems: [fileURL],
            applicationActivities: nil
        )
        if let popover = controller.popoverPresentationController {
            let activeWindows = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap(\.windows)
            if let anchorView = (activeWindows.first(where: \.isKeyWindow) ?? activeWindows.first)?.rootViewController?.view {
                popover.sourceView = anchorView
                popover.sourceRect = CGRect(
                    x: anchorView.bounds.midX,
                    y: anchorView.bounds.midY,
                    width: 1,
                    height: 1
                )
            }
            popover.permittedArrowDirections = []
        }
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
