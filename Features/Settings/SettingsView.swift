import SwiftUI

/// Application settings covering privacy lock, download concurrency, API/CDN routing, and online cache cleanup.
public struct SettingsView: View {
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
    @State private var apiDomains: [String] = JMConstants.builtinApiDomains
    @State private var imageDomains: [String] = JMConstants.builtinImageDomains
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

    public var body: some View {
        settingsFormWithNavigationTitle
            .tint(JMDesignTokens.accent)
            .onAppear {
                scheduleMetadataRefresh()
            }
            .onDisappear {
                metadataRefreshTask?.cancel()
                metadataRefreshTask = nil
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
                        Text("切回前台时识别 JM 车牌号，关闭后不再读取剪贴板")
                            .font(.caption)
                            .foregroundStyle(.secondary)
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

    private var networkRoutingSection: some View {
        Section {
            HStack(spacing: 10) {
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .foregroundStyle(JMDesignTokens.accent)
                    .frame(width: 22)

                VStack(alignment: .leading, spacing: 2) {
                    Text("当前 API 线路")
                    Text(appState.currentApiDomain)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 8)

                latencyBadge(for: appState.apiDomainLatencies[appState.currentApiDomain])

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
                            let label = domainMenuLabel(domain, latency: appState.apiDomainLatencies[domain])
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
                }
            }

            HStack(spacing: 10) {
                Image(systemName: "photo.stack")
                    .foregroundStyle(JMDesignTokens.accent)
                    .frame(width: 22)

                VStack(alignment: .leading, spacing: 2) {
                    Text("当前图床 CDN")
                    Text(appState.currentImageDomain)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 8)

                latencyBadge(for: appState.imageDomainLatencies[appState.currentImageDomain])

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
                            let label = domainMenuLabel(domain, latency: appState.imageDomainLatencies[domain])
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
                }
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

            if let domainFeedbackMessage, !domainFeedbackMessage.isEmpty {
                Text(domainFeedbackMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("API 与图床线路")
        } footer: {
            Text("自动从内置及加密远程节点池并发测速并切换至延迟最低的可用线路。")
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

    // MARK: - Actions & Helpers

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
        let latestApi = await JMDomainManager.shared.currentApiDomain()
        if appState.currentApiDomain != latestApi {
            appState.currentApiDomain = latestApi
        }
        let latestImage = await JMDomainManager.shared.currentImageDomain()
        if appState.currentImageDomain != latestImage {
            appState.currentImageDomain = latestImage
        }
    }

    private func measureAndSelectFastestRoutes() async {
        guard !isMeasuringAll else { return }
        isMeasuringAll = true
        domainFeedbackMessage = nil
        defer { isMeasuringAll = false }

        var apiResults = await appState.measureAndSelectFastestApiDomain()
        if apiResults.allSatisfy({ !$0.isReachable }) {
            _ = await appState.refreshApiDomains(force: true)
            apiResults = await appState.measureAndSelectFastestApiDomain()
        }
        let imageResults = await appState.measureAndSelectFastestImageDomain()
        await reloadDomainLists()

        let apiReachable = apiResults.filter(\.isReachable).count
        let imageReachable = imageResults.filter(\.isReachable).count
        domainFeedbackMessage = "测速完成：API 可达 \(apiReachable)/\(apiResults.count)，图床可达 \(imageReachable)/\(imageResults.count)"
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
    private func latencyBadge(for latency: JMDomainLatency?) -> some View {
        if let info = latencyPresentation(for: latency) {
            Text(info.text)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(info.tint)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(info.tint.opacity(0.14), in: Capsule())
        }
    }

    private func latencyPresentation(for latency: JMDomainLatency?) -> (text: String, tint: Color)? {
        guard let latency else { return nil }
        if latency.isReachable, let ms = latency.latencyMs {
            let tint: Color = ms < 350 ? .green : (ms < 900 ? .orange : JMDesignTokens.accent)
            return ("\(Int(ms.rounded())) ms", tint)
        }
        if latency.isReachable {
            return ("可用", .green)
        }
        return ("不可达", JMDesignTokens.accent)
    }

    private func domainMenuLabel(_ domain: String, latency: JMDomainLatency?) -> String {
        guard let latency else { return domain }
        if latency.isReachable, let ms = latency.latencyMs {
            return "\(domain) (\(Int(ms.rounded()))ms)"
        }
        return latency.isReachable ? "\(domain) (可用)" : "\(domain) (不可达)"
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
