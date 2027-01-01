import SwiftData
import SwiftUI
import UIKit

public enum JMTabBarDragMath {
    public static func slotWidth(totalWidth: CGFloat, tabCount: Int) -> CGFloat {
        guard tabCount > 0, totalWidth > 0 else { return 0 }
        return totalWidth / CGFloat(tabCount)
    }

    public static func clampedPillOffset(
        rawX: CGFloat,
        maxX: CGFloat,
        overscroll: CGFloat = 12
    ) -> CGFloat {
        let upperBound = max(0, maxX)
        let cap = max(0, overscroll)
        if rawX < 0 {
            return -min(cap, (-rawX) * 0.2)
        }
        if rawX > upperBound {
            return upperBound + min(cap, (rawX - upperBound) * 0.2)
        }
        return rawX
    }

    public static func tabIndex(
        forPillX x: CGFloat,
        slotWidth: CGFloat,
        tabCount: Int
    ) -> Int {
        guard tabCount > 0, slotWidth > 0 else { return 0 }
        let centerX = x + slotWidth * 0.5
        let index = Int(floor(centerX / slotWidth))
        return min(max(index, 0), tabCount - 1)
    }
}

@MainActor
struct JMRootTabContainerView: View {
    let appState: AppState
    let appLockManager: AppLockManager
    let onDownloadConcurrencyChanged: @MainActor (Int) -> Void

    private var activeRootTabTitle: String {
        switch appState.selectedRootTab {
        case .home:
            return ""
        case .account:
            return JMRootTab.account.title
        case .settings:
            return JMRootTab.settings.title
        }
    }

    var body: some View {
        ZStack {
            // Declared first so SwiftUI's first-writer NavigationTitle preference resolves to the active tab
            // rather than allowing AccountView's internal .navigationTitle("我的") to bleed into Settings.
            Color.clear
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .navigationTitle(activeRootTabTitle)
                .navigationBarTitleDisplayMode(.inline)

            rootTabLayer(for: .home) {
                HomeView(appState: appState)
            }

            rootTabLayer(for: .account) {
                AccountView(appState: appState)
            }

            rootTabLayer(for: .settings) {
                SettingsView(
                    appState: appState,
                    appLockManager: appLockManager,
                    downloadConcurrency: appState.downloadConcurrency,
                    offlineStorageBytes: appState.offlineStorageBytes,
                    showsNavigationTitle: false,
                    onDownloadConcurrencyChanged: onDownloadConcurrencyChanged
                )
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(appState.selectedRootTab == .home ? .hidden : .visible, for: .navigationBar)
    }

    private func rootTabLayer<Content: View>(
        for tab: JMRootTab,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let isSelected = appState.selectedRootTab == tab
        return content()
            .opacity(isSelected ? 1 : 0)
            .allowsHitTesting(isSelected)
            .accessibilityHidden(!isSelected)
            .zIndex(isSelected ? 1 : 0)
    }
}

@main
struct JMReaderApp: App {
    @Environment(\.scenePhase) private var scenePhase

    private let modelContainer: ModelContainer
    private let downloadManager: DownloadManager

    @State private var appState: AppState
    @State private var appLockManager: AppLockManager
    @State private var privacyWindowHost = JMPrivacyWindowHost()
    @State private var dragStartPillX: CGFloat? = nil
    @State private var dragPillX: CGFloat? = nil
    @State private var isDraggingTab = false

    init() {
        let container: ModelContainer
        do {
            container = try ModelContainer(
                for: DownloadedAlbum.self,
                DownloadedChapter.self,
                ReadingHistoryEntry.self
            )
        } catch {
            fatalError("Failed to initialize SwiftData ModelContainer: \(error)")
        }
        self.modelContainer = container

        let state = AppState()
        state.attachModelContext(container.mainContext)
        let storedConcurrency = UserDefaults.standard.object(forKey: DownloadManager.concurrencyDefaultsKey) as? Int
            ?? DownloadManager.defaultMaxConcurrentImages
        state.downloadConcurrency = min(
            max(storedConcurrency, DownloadManager.minConcurrentImages),
            DownloadManager.maxConcurrentImagesLimit
        )

        let lockManager = AppLockManager()
        state.isAppLocked = lockManager.isLocked

        let manager = DownloadManager(
            modelContainer: container,
            maxConcurrentImages: state.downloadConcurrency,
            onStateChange: {
                await state.refreshDownloadState()
            }
        )
        state.attachDownloadManager(manager)

        self.downloadManager = manager
        _appState = State(initialValue: state)
        _appLockManager = State(initialValue: lockManager)
    }

    private var isReaderOnTop: Bool {
        appState.isReaderOnTop
    }

    private var effectiveColorScheme: ColorScheme? {
        isReaderOnTop ? .dark : appState.appearanceMode.preferredColorScheme
    }

    private var effectiveUserInterfaceStyle: UIUserInterfaceStyle {
        isReaderOnTop ? .dark : appState.appearanceMode.userInterfaceStyle
    }

    private var shouldShowPrivacyOverlay: Bool {
        appLockManager.shouldShowBlurOverlay(for: scenePhase)
    }

    private func syncPrivacyOverlayWindow() {
        privacyWindowHost.update(
            isPresented: shouldShowPrivacyOverlay,
            appLockManager: appLockManager,
            colorScheme: effectiveColorScheme,
            userInterfaceStyle: effectiveUserInterfaceStyle
        )
    }

    private func resetTabBarDragState() {
        guard dragStartPillX != nil || dragPillX != nil || isDraggingTab else { return }
        dragStartPillX = nil
        dragPillX = nil
        isDraggingTab = false
    }

    var body: some Scene {
        WindowGroup {
            ZStack {
                mainAppContent
                    .blur(radius: shouldShowPrivacyOverlay ? 20 : 0)
                    .allowsHitTesting(!shouldShowPrivacyOverlay)
                    .accessibilityHidden(shouldShowPrivacyOverlay)

                if shouldShowPrivacyOverlay && !privacyWindowHost.isWindowHosted {
                    PrivacyBlurOverlayView(appLockManager: appLockManager)
                        .transition(.opacity)
                        .zIndex(100)
                }
            }
            .preferredColorScheme(effectiveColorScheme)
            .animation(.easeInOut(duration: 0.2), value: shouldShowPrivacyOverlay)
            .modelContainer(modelContainer)
            .sheet(isPresented: $appState.isLoginSheetPresented) {
                LoginSheetView(appState: appState)
                    .preferredColorScheme(appState.appearanceMode.preferredColorScheme)
            }
            .onAppear {
                appState.applyAppearanceToWindows(forceDarkReader: isReaderOnTop)
                syncPrivacyOverlayWindow()
            }
            .onChange(of: appState.appearanceMode) { _, _ in
                appState.applyAppearanceToWindows(forceDarkReader: isReaderOnTop)
                syncPrivacyOverlayWindow()
            }
            .onChange(of: isReaderOnTop) { _, newValue in
                appState.applyAppearanceToWindows(forceDarkReader: newValue)
                syncPrivacyOverlayWindow()
            }
            .onChange(of: shouldShowPrivacyOverlay, initial: true) { _, isShown in
                if isShown {
                    resetTabBarDragState()
                }
                syncPrivacyOverlayWindow()
            }
            .onChange(of: appState.shouldShowRootTabBar) { _, shouldShow in
                if !shouldShow {
                    resetTabBarDragState()
                }
            }
            .onChange(of: scenePhase, initial: true) { _, newPhase in
                appLockManager.handleScenePhaseChange(to: newPhase)
                appState.isAppLocked = appLockManager.isLocked
                if newPhase != .active {
                    resetTabBarDragState()
                    appState.flushPendingHistorySave()
                }
                syncPrivacyOverlayWindow()
                if newPhase == .active {
                    let manager = downloadManager
                    Task {
                        await manager.handleReturnToForeground()
                    }
                    if !appLockManager.isLocked {
                        appState.inspectClipboardIfChanged()
                        Task {
                            await appState.performAutoDailyCheckInIfNeeded()
                        }
                    }
                }
            }
            .onChange(of: appLockManager.isLocked) { _, newLocked in
                appState.isAppLocked = newLocked
                syncPrivacyOverlayWindow()
                if !newLocked, scenePhase == .active {
                    appState.inspectClipboardIfChanged()
                    Task {
                        await appState.performAutoDailyCheckInIfNeeded()
                    }
                }
            }
            .task {
                JMOfflineLocator.ensureComicsRootExists()
                Task.detached(priority: .utility) {
                    ArchiveExporter.cleanupTemporaryExports()
                }
                if !appLockManager.isLocked {
                    appState.inspectClipboardIfChanged()
                }
                let manager = downloadManager
                let state = appState
                Task(priority: .utility) {
                    await state.checkForUpdates(manual: false)
                }
                async let downloadRecovery: Void = {
                    await manager.recoverInterruptedTasks()
                    await state.refreshDownloadState()
                }()
                async let accountRestore: Void = state.restoreAccountSessionIfAvailable()
                async let networkSync: Void = state.syncNetworkState()
                _ = await (accountRestore, networkSync)
                if !state.isAppLocked {
                    await state.performAutoDailyCheckInIfNeeded()
                }
                await downloadRecovery
            }
        }
    }

    // MARK: - Main Navigation Content

    private var mainAppContent: some View {
        NavigationStack(path: $appState.navigationPath) {
            rootTabContent
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if appState.shouldShowRootTabBar {
                        rootBottomTabBar
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
                .animation(.snappy(duration: 0.22), value: appState.shouldShowRootTabBar)
                .navigationDestination(for: JMRoute.self) { route in
                    switch route {
                    case let .album(id, summary):
                        AlbumDetailView(appState: appState, albumId: id, initialSummary: summary)
                    case let .reader(context):
                        ComicReaderView(appState: appState, context: context)
                    case let .discovery(mode):
                        DiscoveryView(appState: appState, mode: mode)
                    case .bookshelf:
                        BookshelfView(appState: appState)
                    case .settings:
                        settingsDestinationView
                    case .favorites:
                        FavoritesView(appState: appState)
                    case .history:
                        HistoryView(appState: appState)
                    case .dailyCheckIn:
                        DailyCheckInView(appState: appState)
                    }
                }
        }
        .tint(JMDesignTokens.accent)
        .overlay(alignment: .top) {
            if let toastMessage = appState.autoCheckInToastMessage,
               !isReaderOnTop,
               !shouldShowPrivacyOverlay {
                autoCheckInToastView(message: toastMessage)
                    .padding(.horizontal, 20)
                    .padding(.top, 10)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .overlay(alignment: .bottom) {
            if let albumId = appState.detectedClipboardAlbumId, !isReaderOnTop, !shouldShowPrivacyOverlay {
                JMClipboardBannerView(
                    albumId: albumId,
                    onSearch: {
                        appState.searchDetectedClipboardAlbum()
                    },
                    onOpen: {
                        appState.openDetectedClipboardAlbum()
                    },
                    onDismiss: {
                        appState.dismissClipboardBanner()
                    }
                )
                .padding(.horizontal, 16)
                .padding(.bottom, appState.shouldShowRootTabBar ? 78 : 10)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.snappy(duration: 0.25), value: appState.autoCheckInToastMessage)
        .animation(.snappy(duration: 0.25), value: appState.detectedClipboardAlbumId)
        .animation(.snappy(duration: 0.25), value: isReaderOnTop)
    }

    private var rootTabContent: some View {
        JMRootTabContainerView(
            appState: appState,
            appLockManager: appLockManager,
            onDownloadConcurrencyChanged: { newValue in
                Task {
                    await appState.updateDownloadConcurrency(newValue)
                }
            }
        )
    }

    private func autoCheckInToastView(message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.green)

            Text(message)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(2)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: Capsule(style: .continuous))
        .overlay {
            Capsule(style: .continuous)
                .strokeBorder(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
        }
        .shadow(color: .black.opacity(0.12), radius: 10, x: 0, y: 4)
        .onTapGesture {
            appState.dismissAutoCheckInToast()
        }
    }

    private var settingsDestinationView: some View {
        settingsView(showsNavigationTitle: true)
    }

    private func settingsView(showsNavigationTitle: Bool) -> some View {
        SettingsView(
            appState: appState,
            appLockManager: appLockManager,
            downloadConcurrency: appState.downloadConcurrency,
            offlineStorageBytes: appState.offlineStorageBytes,
            showsNavigationTitle: showsNavigationTitle,
            onDownloadConcurrencyChanged: { newValue in
                Task {
                    await appState.updateDownloadConcurrency(newValue)
                }
            }
        )
    }

    private var rootBottomTabBar: some View {
        liquidGlassTabContainer(for: rootTabRow)
            .padding(.horizontal, 28)
            .padding(.top, 4)
            .padding(.bottom, 6)
            .onDisappear {
                resetTabBarDragState()
            }
    }

    private var rootTabRow: some View {
        let tabs = JMRootTab.allCases
        let selectedIndex = tabs.firstIndex(of: appState.selectedRootTab) ?? 0

        return GeometryReader { proxy in
            let slotWidth = JMTabBarDragMath.slotWidth(totalWidth: proxy.size.width, tabCount: tabs.count)
            let maxX = max(0, proxy.size.width - slotWidth)
            let restX = CGFloat(selectedIndex) * slotWidth
            let currentPillX = dragPillX ?? restX

            ZStack(alignment: .leading) {
                if slotWidth > 0 {
                    slidingTabPill
                        .frame(width: slotWidth, height: 46)
                        .scaleEffect(isDraggingTab ? 1.05 : 1.0)
                        .offset(x: currentPillX)
                        .allowsHitTesting(false)
                        .zIndex(0)
                }

                HStack(spacing: 0) {
                    ForEach(tabs) { tab in
                        tabSlotButton(for: tab)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .zIndex(1)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Capsule(style: .continuous))
            .highPriorityGesture(
                DragGesture(minimumDistance: 5, coordinateSpace: .local)
                    .onChanged { value in
                        guard slotWidth > 0, !tabs.isEmpty else { return }
                        let startX: CGFloat
                        if let existingStart = dragStartPillX {
                            startX = existingStart
                        } else {
                            let restCenter = restX + slotWidth * 0.5
                            if abs(value.startLocation.x - restCenter) <= slotWidth * 0.7 {
                                startX = restX
                            } else {
                                startX = min(max(value.startLocation.x - slotWidth * 0.5, 0), maxX)
                            }
                            dragStartPillX = startX
                        }

                        let nextX = JMTabBarDragMath.clampedPillOffset(
                            rawX: startX + value.translation.width,
                            maxX: maxX
                        )
                        if !isDraggingTab {
                            withAnimation(.spring(response: 0.22, dampingFraction: 0.8)) {
                                isDraggingTab = true
                            }
                        }
                        dragPillX = nextX

                        let targetIdx = JMTabBarDragMath.tabIndex(
                            forPillX: nextX,
                            slotWidth: slotWidth,
                            tabCount: tabs.count
                        )
                        if tabs[targetIdx] != appState.selectedRootTab {
                            UISelectionFeedbackGenerator().selectionChanged()
                            appState.selectedRootTab = tabs[targetIdx]
                        }
                    }
                    .onEnded { _ in
                        withAnimation(.spring(response: 0.30, dampingFraction: 0.78)) {
                            dragStartPillX = nil
                            dragPillX = nil
                            isDraggingTab = false
                        }
                    }
            )
        }
        .frame(height: 58)
        .padding(.horizontal, 8)
    }

    private func tabSlotButton(for tab: JMRootTab) -> some View {
        let isSelected = appState.selectedRootTab == tab
        return Button {
            withAnimation(.spring(response: 0.30, dampingFraction: 0.78)) {
                appState.selectedRootTab = tab
            }
        } label: {
            VStack(spacing: 3) {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: isSelected ? selectedSymbol(for: tab) : tab.symbolName)
                        .font(.system(size: 19, weight: isSelected ? .semibold : .regular))
                        .frame(height: 22)

                    if tab == .account, appState.activeDownloadCount > 0 {
                        Text("\(min(appState.activeDownloadCount, 99))")
                            .font(.system(size: 10, weight: .bold))
                            .monospacedDigit()
                            .foregroundStyle(.white)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(JMDesignTokens.accent, in: Capsule())
                            .offset(x: 11, y: -4)
                    } else if tab == .settings, appState.availableUpdate != nil {
                        Circle()
                            .fill(JMDesignTokens.accent)
                            .frame(width: 8, height: 8)
                            .overlay {
                                Circle()
                                    .stroke(Color(.systemBackground), lineWidth: 1.5)
                            }
                            .offset(x: 4, y: -2)
                            .accessibilityLabel("发现新版本")
                    }
                }

                Text(tab.title)
                    .font(.caption2.weight(isSelected ? .semibold : .medium))
            }
            .foregroundStyle(isSelected ? JMDesignTokens.accent : Color.primary.opacity(0.86))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private var slidingTabPill: some View {
        let capsule = Capsule(style: .continuous)
        let fillOpacity = isDraggingTab ? 0.28 : 0.18

        let styledPill = capsule
            .fill(
                LinearGradient(
                    colors: [
                        JMDesignTokens.accent.opacity(fillOpacity + 0.04),
                        JMDesignTokens.accent.opacity(fillOpacity)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            .overlay {
                capsule
                    .strokeBorder(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(isDraggingTab ? 0.72 : 0.52),
                                JMDesignTokens.accent.opacity(isDraggingTab ? 0.45 : 0.30),
                                Color.white.opacity(0.18)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: isDraggingTab ? 1.1 : 0.85
                    )
            }
            .shadow(
                color: JMDesignTokens.accent.opacity(isDraggingTab ? 0.26 : 0.14),
                radius: isDraggingTab ? 10 : 5,
                x: 0,
                y: isDraggingTab ? 3 : 1
            )

        return styledPill
    }

    @ViewBuilder
    private func liquidGlassTabContainer<Content: View>(for tabRow: Content) -> some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: 8) {
                tabRow
                    .glassEffect(.regular.interactive(), in: Capsule(style: .continuous))
            }
            .shadow(color: .black.opacity(0.16), radius: 18, x: 0, y: 8)
        } else {
            tabRow
                .background {
                    ZStack {
                        Capsule(style: .continuous)
                            .fill(.ultraThinMaterial)
                        Capsule(style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [Color.white.opacity(0.22), Color.white.opacity(0.04), .clear],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                    }
                }
                .overlay {
                    Capsule(style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: [Color.white.opacity(0.55), Color.white.opacity(0.14), Color.white.opacity(0.30)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 0.9
                        )
                }
                .shadow(color: .black.opacity(0.16), radius: 18, x: 0, y: 8)
        }
    }

    private func selectedSymbol(for tab: JMRootTab) -> String {
        switch tab {
        case .home:
            return "books.vertical.fill"
        case .account:
            return "person.crop.circle.fill"
        case .settings:
            return "gearshape.fill"
        }
    }
}
