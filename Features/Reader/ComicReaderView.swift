import SwiftUI
import UIKit

@MainActor
public final class JMReaderSystemStateCoordinator {
    public static let shared = JMReaderSystemStateCoordinator()

    private let readIdleTimerDisabled: () -> Bool
    private let writeIdleTimerDisabled: (Bool) -> Void
    private let readBatteryMonitoringEnabled: () -> Bool
    private let writeBatteryMonitoringEnabled: (Bool) -> Void

    private var idleTimerOwners: Set<UUID> = []
    private var previousIdleTimerDisabled: Bool?

    private var batteryMonitoringOwners: Set<UUID> = []
    private var previousBatteryMonitoringEnabled: Bool?

    public init(
        readIdleTimerDisabled: @escaping () -> Bool = { UIApplication.shared.isIdleTimerDisabled },
        writeIdleTimerDisabled: @escaping (Bool) -> Void = { UIApplication.shared.isIdleTimerDisabled = $0 },
        readBatteryMonitoringEnabled: @escaping () -> Bool = { UIDevice.current.isBatteryMonitoringEnabled },
        writeBatteryMonitoringEnabled: @escaping (Bool) -> Void = { UIDevice.current.isBatteryMonitoringEnabled = $0 }
    ) {
        self.readIdleTimerDisabled = readIdleTimerDisabled
        self.writeIdleTimerDisabled = writeIdleTimerDisabled
        self.readBatteryMonitoringEnabled = readBatteryMonitoringEnabled
        self.writeBatteryMonitoringEnabled = writeBatteryMonitoringEnabled
    }

    public var idleTimerActiveCount: Int { idleTimerOwners.count }
    public var batteryMonitoringActiveCount: Int { batteryMonitoringOwners.count }

    public func setIdleTimerDisabled(_ disabled: Bool, for ownerId: UUID) {
        if disabled {
            let wasEmpty = idleTimerOwners.isEmpty
            let inserted = idleTimerOwners.insert(ownerId).inserted
            if wasEmpty && inserted {
                previousIdleTimerDisabled = readIdleTimerDisabled()
                writeIdleTimerDisabled(true)
            }
        } else {
            guard idleTimerOwners.remove(ownerId) != nil else { return }
            if idleTimerOwners.isEmpty {
                let restore = previousIdleTimerDisabled ?? false
                previousIdleTimerDisabled = nil
                writeIdleTimerDisabled(restore)
            }
        }
    }

    public func setBatteryMonitoringEnabled(_ enabled: Bool, for ownerId: UUID) {
        if enabled {
            let wasEmpty = batteryMonitoringOwners.isEmpty
            let inserted = batteryMonitoringOwners.insert(ownerId).inserted
            if wasEmpty && inserted {
                previousBatteryMonitoringEnabled = readBatteryMonitoringEnabled()
                writeBatteryMonitoringEnabled(true)
            }
        } else {
            guard batteryMonitoringOwners.remove(ownerId) != nil else { return }
            if batteryMonitoringOwners.isEmpty {
                let restore = previousBatteryMonitoringEnabled ?? false
                previousBatteryMonitoringEnabled = nil
                writeBatteryMonitoringEnabled(restore)
            }
        }
    }

    public func releaseAll(for ownerId: UUID) {
        setIdleTimerDisabled(false, for: ownerId)
        setBatteryMonitoringEnabled(false, for: ownerId)
    }
}

public struct ComicReaderView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    private let appState: AppState
    private let context: JMReaderContext

    @State private var viewModel: ComicReaderViewModel
    @State private var isChromeHidden: Bool = false

    @State private var sliderValue: Double = 1
    @State private var isDraggingSlider: Bool = false
    @State private var jumpTokenCounter: Int = 0
    @State private var jumpTargetPageIndex: Int = 0

    @State private var isCDNSwitcherPresented: Bool = false
    @State private var isChapterListPresented: Bool = false
    @State private var isReaderSettingsPresented: Bool = false

    @State private var pendingResumePageIndex: Int?
    @State private var isReaderActive: Bool = false
    @State private var isAutoScrollRunning: Bool = false
    @State private var systemStateOwnerId = UUID()
    @State private var toastMessage: String?
    @State private var toastDismissTask: Task<Void, Never>?

    private static let clockFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    @MainActor
    public init(appState: AppState, context: JMReaderContext) {
        self.appState = appState
        self.context = context
        let initialPage = max(0, context.initialPageIndex)
        _viewModel = State(initialValue: ComicReaderViewModel(appState: appState, context: context))
        _sliderValue = State(initialValue: Double(initialPage + 1))
        _pendingResumePageIndex = State(initialValue: initialPage > 0 ? initialPage : nil)
    }

    private var preferences: JMReaderPreferences {
        viewModel.preferences
    }

    private var displayedPageNumber: Int {
        if isDraggingSlider {
            return min(max(1, Int(sliderValue.rounded())), max(1, viewModel.totalPages))
        }
        return min(max(1, viewModel.currentPageIndex + 1), max(1, viewModel.totalPages))
    }

    private var isVerticalAutoScrollActive: Bool {
        viewModel.readingMode == .vertical
            && isAutoScrollRunning
            && preferences.autoScrollSpeed > 0
            && !isReaderSettingsPresented
            && !isChapterListPresented
            && !isCDNSwitcherPresented
            && !appState.isAppLocked
            && scenePhase == .active
    }

    private var shouldShowCornerStatusBar: Bool {
        isChromeHidden && preferences.isCornerStatusBarEnabled && viewModel.totalPages > 0
    }

    private var shouldShowHorizontalEndOfChapterBanner: Bool {
        viewModel.readingMode.isHorizontal
            && isChromeHidden
            && viewModel.totalPages > 0
            && viewModel.currentPageIndex == viewModel.totalPages - 1
            && viewModel.hasNextChapter
    }

    private var shouldShowAutoScrollStatusPill: Bool {
        isVerticalAutoScrollActive && isChromeHidden
    }

    public var body: some View {
        ZStack {
            JMDesignTokens.readerBackground
                .ignoresSafeArea()

            readerContent

            if preferences.brightnessDimLevel > 0.001 {
                Color.black
                    .opacity(JMReaderPreferences.clampBrightnessDimLevel(preferences.brightnessDimLevel))
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }

            if shouldShowHorizontalEndOfChapterBanner || shouldShowAutoScrollStatusPill || shouldShowCornerStatusBar {
                immersiveBottomOverlayBar
            }

            if let toastMessage {
                VStack {
                    Spacer()
                    Text(toastMessage)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .jmLiquidGlass(in: Capsule(style: .continuous), darkTint: true)
                        .padding(.bottom, isChromeHidden ? 48 : 134)
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }

            if !isChromeHidden {
                VStack(spacing: 0) {
                    topHUD
                    Spacer(minLength: 0)
                    bottomHUD
                }
                .transition(.opacity)
            }
        }
        .preferredColorScheme(.dark)
        .toolbar(.hidden, for: .navigationBar)
        .navigationBarBackButtonHidden(true)
        .statusBarHidden(isChromeHidden)
        .persistentSystemOverlays(isChromeHidden ? .hidden : .automatic)
        .task {
            await viewModel.loadChapter()
        }
        .onAppear {
            isReaderActive = true
            syncSystemState()
        }
        .onDisappear {
            isReaderActive = false
            isAutoScrollRunning = false
            toastDismissTask?.cancel()
            toastDismissTask = nil
            JMReaderSystemStateCoordinator.shared.releaseAll(for: systemStateOwnerId)
            appState.flushPendingHistorySave()
            viewModel.cancelAllTasks()
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase != .active {
                isAutoScrollRunning = false
            }
            syncSystemState()
        }
        .onChange(of: preferences.isKeepScreenAwakeEnabled) { _, _ in
            syncSystemState()
        }
        .onChange(of: preferences.isCornerStatusBarEnabled) { _, _ in
            syncSystemState()
        }
        .onChange(of: appState.isAppLocked) { _, isLocked in
            if isLocked {
                isAutoScrollRunning = false
            }
            syncSystemState()
        }
        .onChange(of: viewModel.totalPages) { _, newTotal in
            guard newTotal > 0 else { return }
            let target = min(max(0, viewModel.currentPageIndex), newTotal - 1)
            if target > 0 {
                pendingResumePageIndex = target
            }
            if !isDraggingSlider {
                sliderValue = Double(target + 1)
            }
            if viewModel.readingMode.isHorizontal {
                Task {
                    await viewModel.loadPageIfNeeded(index: target)
                    await viewModel.loadPageIfNeeded(index: target - 1)
                    await viewModel.loadPageIfNeeded(index: target + 1)
                }
            }
        }
        .onChange(of: viewModel.currentPageIndex) { _, newValue in
            if !isDraggingSlider {
                sliderValue = Double(newValue + 1)
            }
        }
        .onChange(of: viewModel.currentChapterId) { _, _ in
            pauseAutoScroll(clearPreference: false)
            pendingResumePageIndex = nil
            sliderValue = 1
        }
        .onChange(of: viewModel.readingMode) { _, newMode in
            if newMode != .vertical {
                pauseAutoScroll(clearPreference: false)
                viewModel.updateMountedPageRange(nil)
            }
            let target = min(max(0, viewModel.currentPageIndex), max(0, viewModel.totalPages - 1))
            sliderValue = Double(target + 1)
            if newMode == .vertical, viewModel.totalPages > 0 {
                pendingResumePageIndex = target > 0 ? target : nil
                jumpTargetPageIndex = target
                jumpTokenCounter += 1
            } else {
                pendingResumePageIndex = nil
                if newMode.isHorizontal, viewModel.totalPages > 0 {
                    Task {
                        await viewModel.loadPageIfNeeded(index: target)
                        await viewModel.loadPageIfNeeded(index: target - 1)
                        await viewModel.loadPageIfNeeded(index: target + 1)
                    }
                }
            }
        }
        .onChange(of: isReaderSettingsPresented) { _, isPresented in
            if !isPresented,
               isAutoScrollRunning,
               viewModel.readingMode == .vertical,
               preferences.autoScrollSpeed > 0 {
                withAnimation(.easeInOut(duration: 0.2)) {
                    isChromeHidden = true
                }
            }
        }
        .sheet(isPresented: $isCDNSwitcherPresented) {
            cdnSwitcherSheet
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $isChapterListPresented) {
            chapterDirectorySheet
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $isReaderSettingsPresented) {
            readerSettingsSheet
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
    }

    // MARK: - Main Reader Content

    @ViewBuilder
    private var readerContent: some View {
        if viewModel.isLoadingChapter {
            chapterLoadingView
        } else if let errorMessage = viewModel.chapterErrorMessage {
            chapterErrorView(message: errorMessage)
        } else if viewModel.totalPages == 0 {
            chapterEmptyView
        } else {
            switch viewModel.readingMode {
            case .vertical:
                verticalStripReader
            case .horizontal, .horizontalRTL:
                horizontalPagedReader
            }
        }
    }

    private var chapterLoadingView: some View {
        VStack(spacing: 14) {
            ProgressView()
                .tint(.white)
                .controlSize(.regular)
            Text("正在加载章节...")
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.75))
            Text(viewModel.currentChapterTitle)
                .font(.caption)
                .foregroundStyle(.white.opacity(0.5))
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .onTapGesture {
            toggleChrome()
        }
    }

    private func chapterErrorView(message: String) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 32, weight: .regular))
                .foregroundStyle(JMDesignTokens.accent)

            Text("章节加载失败")
                .font(.headline)
                .foregroundStyle(.white)

            Text(message)
                .font(.footnote)
                .foregroundStyle(.white.opacity(0.7))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)

            Button {
                Task {
                    await viewModel.loadChapter()
                }
            } label: {
                Label("重新加载", systemImage: "arrow.clockwise")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    .background(JMDesignTokens.accent, in: Capsule())
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .onTapGesture {
            toggleChrome()
        }
    }

    private var chapterEmptyView: some View {
        VStack(spacing: 14) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 30))
                .foregroundStyle(.white.opacity(0.6))
            Text("本话暂无可用页面")
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.75))
            Button {
                Task {
                    await viewModel.loadChapter()
                }
            } label: {
                Label("刷新重试", systemImage: "arrow.clockwise")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 9)
                    .background(Color.white.opacity(0.14), in: Capsule())
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .onTapGesture {
            toggleChrome()
        }
    }

    // MARK: - Vertical Continuous Strip Mode (Crisp UIKit Zoom)

    private var verticalStripReader: some View {
        JMVerticalStripContainer(
            viewModel: viewModel,
            chapterId: viewModel.currentChapterId,
            totalPages: viewModel.totalPages,
            layoutRevision: viewModel.layoutRevision,
            pageRenderRevision: viewModel.pageRenderRevision,
            isOfflineChapter: viewModel.isOfflineChapter,
            pageSpacing: preferences.verticalPageSpacing,
            isTapZoneEnabled: preferences.isTapZoneEnabled,
            hasNextChapter: viewModel.hasNextChapter,
            nextChapterTitle: viewModel.nextChapterDisplayTitle,
            autoScrollSpeed: preferences.autoScrollSpeed,
            isAutoScrollActive: isVerticalAutoScrollActive,
            initialResumePageIndex: pendingResumePageIndex,
            jumpRequestToken: jumpTokenCounter,
            jumpTargetPageIndex: jumpTargetPageIndex,
            onToggleHUD: {
                toggleChrome()
            },
            onCurrentPageChanged: { index in
                viewModel.onPageVisible(index)
            },
            onRequestLoadPage: { index in
                Task {
                    await viewModel.loadPageIfNeeded(index: index)
                }
            },
            onRetryPage: { index in
                Task {
                    await viewModel.retryPage(index: index)
                }
            },
            onCycleImageDomain: {
                Task {
                    await viewModel.cycleImageDomain()
                }
            },
            onTriggerNextChapter: {
                viewModel.switchToNextChapter()
            },
            onDismissReader: {
                dismiss()
            },
            onAutoScrollInterrupted: {
                pauseAutoScroll(clearPreference: true)
            },
            onInitialResumeApplied: {
                pendingResumePageIndex = nil
            }
        )
        .ignoresSafeArea()
    }

    // MARK: - Horizontal Paged Mode (LTR & RTL Manga Mode)

    private var horizontalDisplaySelectionBinding: Binding<Int> {
        Binding(
            get: {
                JMReaderPreferences.displayIndex(
                    forPageIndex: viewModel.currentPageIndex,
                    totalPages: viewModel.totalPages,
                    isRTL: viewModel.readingMode.isRTL
                )
            },
            set: { newDisplayIndex in
                guard viewModel.totalPages > 0 else { return }
                let logicalIndex = JMReaderPreferences.pageIndex(
                    forDisplayIndex: newDisplayIndex,
                    totalPages: viewModel.totalPages,
                    isRTL: viewModel.readingMode.isRTL
                )
                guard logicalIndex != viewModel.currentPageIndex else { return }
                viewModel.onPageVisible(logicalIndex)
                Task {
                    await viewModel.loadPageIfNeeded(index: logicalIndex - 1)
                    await viewModel.loadPageIfNeeded(index: logicalIndex + 1)
                }
            }
        )
    }

    private var horizontalPagedReader: some View {
        let isRTL = viewModel.readingMode.isRTL
        let totalPages = viewModel.totalPages

        return TabView(selection: horizontalDisplaySelectionBinding) {
            ForEach(0..<totalPages, id: \.self) { displayIdx in
                let logicalPageIndex = JMReaderPreferences.pageIndex(
                    forDisplayIndex: displayIdx,
                    totalPages: totalPages,
                    isRTL: isRTL
                )
                horizontalPageCell(index: logicalPageIndex)
                    .tag(displayIdx)
                    .onAppear {
                        Task {
                            await viewModel.loadPageIfNeeded(index: logicalPageIndex)
                        }
                    }
            }
        }
        .id("horizontal-\(viewModel.currentChapterId)-\(viewModel.readingMode.rawValue)")
        .tabViewStyle(.page(indexDisplayMode: .never))
        .ignoresSafeArea()
        .onAppear {
            guard viewModel.totalPages > 0 else { return }
            let target = min(max(0, viewModel.currentPageIndex), viewModel.totalPages - 1)
            pendingResumePageIndex = nil
            sliderValue = Double(target + 1)
            Task {
                await viewModel.loadPageIfNeeded(index: target)
                await viewModel.loadPageIfNeeded(index: target - 1)
                await viewModel.loadPageIfNeeded(index: target + 1)
            }
        }
    }

    @ViewBuilder
    private func horizontalPageCell(index: Int) -> some View {
        switch viewModel.pageState(for: index) {
        case let .loaded(image):
            ZoomableImageContainer(image: image) { normalizedX in
                handleHorizontalSingleTap(normalizedX: normalizedX)
            }
            .ignoresSafeArea()

        case .idle, .loading:
            GeometryReader { proxy in
                ZStack {
                    Color.black
                        .contentShape(Rectangle())
                        .gesture(
                            SpatialTapGesture(count: 1).onEnded { value in
                                let width = proxy.size.width
                                let normalizedX = width > 0 ? min(max(value.location.x / width, 0), 1) : 0.5
                                handleHorizontalSingleTap(normalizedX: normalizedX)
                            }
                        )

                    VStack(spacing: 10) {
                        ProgressView()
                            .tint(.white.opacity(0.75))
                        Text("P.\(index + 1)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.5))
                    }
                    .allowsHitTesting(false)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .ignoresSafeArea()

        case let .failed(errorMessage):
            GeometryReader { proxy in
                ZStack {
                    Color.black
                        .contentShape(Rectangle())
                        .gesture(
                            SpatialTapGesture(count: 1).onEnded { value in
                                let width = proxy.size.width
                                let normalizedX = width > 0 ? min(max(value.location.x / width, 0), 1) : 0.5
                                handleHorizontalSingleTap(normalizedX: normalizedX)
                            }
                        )

                    failedPageOverlay(index: index, message: errorMessage)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .ignoresSafeArea()
        }
    }

    private var immersiveBottomOverlayBar: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            HStack(alignment: .center, spacing: 0) {
                if shouldShowHorizontalEndOfChapterBanner {
                    horizontalEndOfChapterBanner
                        .layoutPriority(0)
                } else if shouldShowAutoScrollStatusPill {
                    autoScrollStatusPill
                        .layoutPriority(0)
                }

                Spacer(minLength: 8)

                if shouldShowCornerStatusBar {
                    cornerStatusBarOverlay
                        .fixedSize(horizontal: true, vertical: false)
                        .layoutPriority(1)
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 10)
        }
        .transition(.opacity)
    }

    private var horizontalEndOfChapterBanner: some View {
        Button {
            JMHaptics.lightImpact()
            viewModel.switchToNextChapter()
        } label: {
            HStack(spacing: 6) {
                Text("下一话：\(viewModel.nextChapterDisplayTitle ?? "下一话")")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(JMDesignTokens.accent)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .jmLiquidGlass(in: Capsule(style: .continuous), interactive: true, darkTint: true)
        }
        .buttonStyle(.plain)
    }

    private var autoScrollStatusPill: some View {
        Button {
            JMHaptics.selection()
            pauseAutoScroll(clearPreference: true)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "pause.fill")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(JMDesignTokens.accent)
                Text("自动滚屏 · \(Int(preferences.autoScrollSpeed.rounded())) pt/s")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .jmLiquidGlass(in: Capsule(style: .continuous), interactive: true, darkTint: true)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("暂停自动滚屏")
    }

    private func failedPageOverlay(index: Int, message: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .font(.title3)
                .foregroundStyle(JMDesignTokens.accent)

            Text("第 \(index + 1) 页加载失败")
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .foregroundStyle(.white)

            Text(message)
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.65))
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .padding(.horizontal, 20)

            HStack(spacing: 10) {
                Button {
                    Task {
                        await viewModel.retryPage(index: index)
                    }
                } label: {
                    Label("重试本页", systemImage: "arrow.clockwise")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(JMDesignTokens.accent, in: Capsule())
                }

                if !viewModel.isOfflineChapter {
                    Button {
                        Task {
                            await viewModel.cycleImageDomain()
                        }
                    } label: {
                        Label("切换图床", systemImage: "arrow.triangle.2.circlepath")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Color.white.opacity(0.16), in: Capsule())
                    }
                }
            }
        }
        .padding(16)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.white.opacity(0.14), lineWidth: JMDesignTokens.hairlineWidth)
        )
        .padding(.horizontal, 24)
    }

    // MARK: - Minimal Corner Status Bar (P1-A4)

    private var cornerStatusBarOverlay: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            Text(cornerStatusText(for: context.date))
                .font(.caption2.monospacedDigit().weight(.medium))
                .foregroundStyle(.white.opacity(0.86))
                .lineLimit(1)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .jmLiquidGlass(in: Capsule(style: .continuous), darkTint: true)
        }
        .allowsHitTesting(false)
    }

    private func cornerStatusText(for date: Date) -> String {
        var segments: [String] = [
            "P.\(displayedPageNumber)/\(max(1, viewModel.totalPages))",
            Self.clockFormatter.string(from: date),
        ]
        let batteryLevel = UIDevice.current.batteryLevel
        if batteryLevel >= 0 {
            let percent = min(max(Int((batteryLevel * 100).rounded()), 0), 100)
            segments.append("\(percent)%")
        }
        return segments.joined(separator: " · ")
    }

    // MARK: - Top & Bottom HUD

    private var topHUD: some View {
        HStack(spacing: 8) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "chevron.backward")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(Color.white.opacity(0.12), in: Circle())
            }
            .accessibilityLabel("返回")

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(viewModel.currentChapterTitle)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)

                    if viewModel.isOfflineChapter {
                        Text("离线")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(JMDesignTokens.accent, in: Capsule())
                    }
                }

                Text("JM\(viewModel.albumId) · 第 \(displayedPageNumber) / \(max(1, viewModel.totalPages)) 页")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.68))
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            Button {
                JMHaptics.selection()
                viewModel.readingMode = viewModel.readingMode.toggled
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: viewModel.readingMode.symbolName)
                        .font(.caption.weight(.semibold))
                    Text(viewModel.readingMode.shortTitle)
                        .font(.caption.weight(.semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(JMDesignTokens.accent.opacity(0.24), in: Capsule())
                .overlay(
                    Capsule()
                        .stroke(JMDesignTokens.accent.opacity(0.85), lineWidth: JMDesignTokens.hairlineWidth)
                )
            }
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityLabel("切换阅读模式")

            Button {
                isReaderSettingsPresented = true
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(Color.white.opacity(0.12), in: Circle())
            }
            .accessibilityLabel("阅读设置")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .jmLiquidGlass(in: RoundedRectangle(cornerRadius: 22, style: .continuous), darkTint: true)
        .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .onTapGesture {}
        .padding(.horizontal, 12)
        .padding(.top, 6)
    }

    private var bottomHUD: some View {
        VStack(spacing: 10) {
            if viewModel.totalPages > 0 {
                HStack(spacing: 12) {
                    if viewModel.totalPages > 1 {
                        Slider(
                            value: $sliderValue,
                            in: 1...Double(viewModel.totalPages),
                            step: 1
                        ) { editing in
                            isDraggingSlider = editing
                            if !editing {
                                JMHaptics.selection()
                                let targetIndex = min(
                                    max(0, Int(sliderValue.rounded()) - 1),
                                    viewModel.totalPages - 1
                                )
                                jumpToPage(targetIndex)
                            }
                        }
                        .tint(JMDesignTokens.accent)
                    } else {
                        Capsule()
                            .fill(JMDesignTokens.accent)
                            .frame(height: 4)
                            .frame(maxWidth: .infinity)
                    }

                    Text("\(displayedPageNumber) / \(max(1, viewModel.totalPages))")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.white)
                        .frame(minWidth: 54, alignment: .trailing)
                }
            }

            HStack(spacing: 6) {
                bottomLeftCDNPill

                Spacer(minLength: 4)

                if !viewModel.failedPageIndices.isEmpty {
                    Button {
                        Task {
                            await viewModel.retryAllFailedPages()
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.clockwise")
                            Text("重试(\(viewModel.failedPageIndices.count))")
                                .monospacedDigit()
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 7)
                        .background(JMDesignTokens.accent, in: Capsule())
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }

                if !viewModel.chapters.isEmpty {
                    Button {
                        isChapterListPresented = true
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "list.bullet")
                                .font(.caption2.weight(.semibold))
                            Text("目录")
                                .font(.caption.weight(.medium))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 7)
                        .background(Color.white.opacity(0.12), in: Capsule())
                        .overlay(
                            Capsule()
                                .stroke(Color.white.opacity(0.18), lineWidth: JMDesignTokens.hairlineWidth)
                        )
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .accessibilityLabel("章节目录")
                }

                if viewModel.chapters.count > 1 {
                    chapterNavButton(
                        title: "上一话",
                        systemImage: "chevron.left",
                        trailingIcon: false,
                        enabled: viewModel.hasPreviousChapter
                    ) {
                        JMHaptics.lightImpact()
                        viewModel.switchToPreviousChapter()
                    }

                    chapterNavButton(
                        title: "下一话",
                        systemImage: "chevron.right",
                        trailingIcon: true,
                        enabled: viewModel.hasNextChapter
                    ) {
                        JMHaptics.lightImpact()
                        viewModel.switchToNextChapter()
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .padding(.bottom, 12)
        .jmLiquidGlass(in: RoundedRectangle(cornerRadius: 24, style: .continuous), darkTint: true)
        .contentShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .onTapGesture {}
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }

    @ViewBuilder
    private var bottomLeftCDNPill: some View {
        if viewModel.isOfflineChapter {
            HStack(spacing: 5) {
                Image(systemName: "internaldrive")
                    .font(.caption2.weight(.semibold))
                Text("本地离线")
                    .font(.caption2.weight(.medium))
            }
            .foregroundStyle(.white.opacity(0.88))
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color.white.opacity(0.10), in: Capsule(style: .continuous))
            .overlay(
                Capsule(style: .continuous)
                    .stroke(Color.white.opacity(0.16), lineWidth: JMDesignTokens.hairlineWidth)
            )
            .fixedSize(horizontal: true, vertical: false)
        } else {
            Button {
                isCDNSwitcherPresented = true
            } label: {
                HStack(spacing: 5) {
                    if viewModel.isMeasuringCDN {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(.white)
                    } else {
                        Circle()
                            .fill(latencyColor(for: viewModel.latencies[viewModel.activeImageDomain]))
                            .frame(width: 6, height: 6)
                    }

                    Text(viewModel.activeCDNShortHost)
                        .font(.caption2.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)

                    if let latency = viewModel.latencies[viewModel.activeImageDomain] {
                        Text(compactLatencyBadgeText(latency))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.75))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }

                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.65))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(Color.white.opacity(0.12), in: Capsule(style: .continuous))
                .overlay(
                    Capsule(style: .continuous)
                        .stroke(Color.white.opacity(0.18), lineWidth: JMDesignTokens.hairlineWidth)
                )
            }
            .accessibilityLabel("切换图床线路")
        }
    }

    private func chapterNavButton(
        title: String,
        systemImage: String,
        trailingIcon: Bool,
        enabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 3) {
                if !trailingIcon {
                    Image(systemName: systemImage)
                        .font(.caption2.weight(.semibold))
                }
                Text(title)
                    .font(.caption.weight(.medium))
                if trailingIcon {
                    Image(systemName: systemImage)
                        .font(.caption2.weight(.semibold))
                }
            }
            .foregroundStyle(enabled ? .white : .white.opacity(0.35))
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .background(Color.white.opacity(enabled ? 0.12 : 0.05), in: Capsule())
            .overlay(
                Capsule()
                    .stroke(Color.white.opacity(enabled ? 0.18 : 0.08), lineWidth: JMDesignTokens.hairlineWidth)
            )
        }
        .disabled(!enabled)
        .fixedSize(horizontal: true, vertical: false)
    }

    // MARK: - In-Reader Chapter Directory Sheet (P1-A3)

    private var chapterDirectorySheet: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                List {
                    Section("共 \(viewModel.chapters.count) 话") {
                        ForEach(viewModel.chapters) { chapter in
                            let isCurrent = isSameChapter(chapter.id, viewModel.currentChapterId)
                            let isOffline = viewModel.isChapterOffline(chapter)
                            let status = viewModel.chapterDownloadStatus(chapter)
                            let displayTitle = chapter.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                ? "第 \(chapter.sort) 话"
                                : chapter.name

                            Button {
                                if !isCurrent {
                                    JMHaptics.lightImpact()
                                }
                                isChapterListPresented = false
                                viewModel.switchToChapter(chapter)
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: isCurrent ? "book.fill" : "doc.text")
                                        .font(.subheadline)
                                        .foregroundStyle(isCurrent ? JMDesignTokens.accent : .secondary)
                                        .frame(width: 20)

                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(displayTitle)
                                            .font(.subheadline.weight(isCurrent ? .semibold : .regular))
                                            .foregroundStyle(isCurrent ? JMDesignTokens.accent : .primary)
                                            .lineLimit(1)

                                        Text("第 \(chapter.sort) 话 · ID \(chapter.id)")
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }

                                    Spacer(minLength: 8)

                                    if isOffline {
                                        Label("已离线", systemImage: "internaldrive")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(.green)
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 3)
                                            .background(Color.green.opacity(0.15), in: Capsule())
                                    } else if let status {
                                        Text(status.displayTitle)
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(JMDesignTokens.accent)
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 3)
                                            .background(JMDesignTokens.accent.opacity(0.15), in: Capsule())
                                    }

                                    if isCurrent {
                                        Text("阅读中")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 3)
                                            .background(JMDesignTokens.accent, in: Capsule())
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .id(chapter.id)
                        }
                    }
                }
                .onAppear {
                    proxy.scrollTo(viewModel.currentChapterId, anchor: .center)
                }
            }
            .navigationTitle("章节目录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") {
                        isChapterListPresented = false
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - Reader Auxiliary Settings Sheet (P1-A4)

    private var readerSettingsSheet: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("阅读模式", selection: readingModeBinding) {
                        ForEach(JMReaderReadingMode.allCases) { mode in
                            Text(mode.displayTitle).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                } header: {
                    Text("阅读方向")
                } footer: {
                    Text(viewModel.readingMode.modeDescription)
                }

                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("纵向页面间距")
                            Spacer()
                            Text("\(Int(preferences.verticalPageSpacing.rounded())) pt")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }

                        Picker("纵向页面间距", selection: verticalSpacingBinding) {
                            ForEach(JMReaderPreferences.verticalSpacingOptions) { option in
                                Text("\(option.title) \(Int(option.spacing))pt").tag(option.spacing)
                            }
                        }
                        .pickerStyle(.segmented)
                    }

                    Toggle(isOn: autoScrollToggleBinding) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("自动滚屏")
                            Text(
                                viewModel.readingMode == .vertical
                                    ? "轻触、滑动屏幕或呼出菜单时立即暂停"
                                    : "仅纵向条漫模式可用"
                            )
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        }
                    }
                    .disabled(viewModel.readingMode != .vertical)
                    .tint(JMDesignTokens.accent)

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("滚屏速度")
                            Spacer()
                            Text("\(Int(preferences.preferredActiveAutoScrollSpeed.rounded())) pt/s")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }

                        Slider(
                            value: autoScrollSpeedBinding,
                            in: JMReaderPreferences.minAutoScrollSpeed...JMReaderPreferences.maxAutoScrollSpeed,
                            step: 5
                        )
                        .tint(JMDesignTokens.accent)
                    }
                    .opacity(viewModel.readingMode == .vertical ? 1.0 : 0.45)
                    .disabled(viewModel.readingMode != .vertical)
                } header: {
                    Text("条漫与自动滚屏")
                }

                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("夜间画面压暗")
                            Spacer()
                            Text(
                                preferences.brightnessDimLevel < 0.01
                                    ? "系统默认"
                                    : "压暗 \(Int((preferences.brightnessDimLevel * 100).rounded()))%"
                            )
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        }

                        Slider(
                            value: brightnessDimBinding,
                            in: JMReaderPreferences.minBrightnessDimLevel...JMReaderPreferences.maxBrightnessDimLevel,
                            step: 0.05
                        )
                        .tint(JMDesignTokens.accent)
                    }

                    Toggle(isOn: tapZoneEnabledBinding) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("点击翻页热区")
                            Text("左/右 25% 翻页或滚屏，中间 50% 呼出菜单")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .tint(JMDesignTokens.accent)

                    Toggle("阅读时屏幕常亮", isOn: keepScreenAwakeBinding)
                        .tint(JMDesignTokens.accent)

                    Toggle(isOn: cornerStatusBarBinding) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("沉浸底角状态栏")
                            Text("隐藏菜单时在右下角显示页码、时间与电量")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .tint(JMDesignTokens.accent)
                } header: {
                    Text("夜间护眼与辅助")
                }
            }
            .navigationTitle("阅读设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") {
                        isReaderSettingsPresented = false
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - Image CDN Quick Switcher Sheet

    private var cdnSwitcherSheet: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 10) {
                        Button {
                            Task {
                                await viewModel.cycleImageDomain()
                            }
                        } label: {
                            Label("切换下一线路", systemImage: "arrow.triangle.2.circlepath")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 9)
                                .foregroundStyle(.white)
                                .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
                        }
                        .buttonStyle(.plain)

                        Button {
                            Task {
                                await viewModel.measureAndSelectFastestCDN()
                            }
                        } label: {
                            HStack(spacing: 6) {
                                if viewModel.isMeasuringCDN {
                                    ProgressView()
                                        .controlSize(.small)
                                        .tint(.white)
                                } else {
                                    Image(systemName: "speedometer")
                                }
                                Text(viewModel.isMeasuringCDN ? "测速中..." : "实时测速并选最快")
                            }
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .foregroundStyle(.white)
                            .background(JMDesignTokens.accent, in: RoundedRectangle(cornerRadius: 8))
                        }
                        .buttonStyle(.plain)
                        .disabled(viewModel.isMeasuringCDN)
                    }
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                    .listRowBackground(Color.clear)
                }

                Section("可用图床节点（切换后自动重试失败页）") {
                    ForEach(viewModel.imageDomains, id: \.self) { domain in
                        let isActive = domain == viewModel.activeImageDomain
                        let latency = viewModel.latencies[domain]

                        Button {
                            Task {
                                await viewModel.selectImageDomain(domain)
                            }
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: isActive ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(isActive ? JMDesignTokens.accent : .secondary)

                                Text(domain)
                                    .font(.subheadline.monospaced())
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)

                                Spacer(minLength: 8)

                                latencyPill(for: latency)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .onAppear {
                Task {
                    await viewModel.refreshImageDomains()
                }
            }
            .navigationTitle("图床线路")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") {
                        isCDNSwitcherPresented = false
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func latencyPill(for latency: JMDomainLatency?) -> some View {
        let label = detailedLatencyBadgeText(latency)
        let tint = latencyColor(for: latency)

        return Text(label)
            .font(.caption.monospacedDigit())
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tint.opacity(0.14), in: Capsule())
            .fixedSize(horizontal: true, vertical: false)
    }

    private func compactLatencyBadgeText(_ latency: JMDomainLatency) -> String {
        guard latency.isReachable else { return "不可达" }
        if let kbps = latency.throughputKBps, kbps.isFinite, kbps > 0 {
            return Self.formattedThroughput(kbps)
        }
        if let ms = latency.ttfbMs ?? latency.latencyMs {
            return "\(Int(ms.rounded())) ms"
        }
        return "可用"
    }

    private func detailedLatencyBadgeText(_ latency: JMDomainLatency?) -> String {
        guard let latency else { return "未测速" }
        guard latency.isReachable else { return "不可达" }
        let primaryMs = latency.ttfbMs ?? latency.latencyMs
        if let kbps = latency.throughputKBps, kbps.isFinite, kbps > 0 {
            let speed = Self.formattedThroughput(kbps)
            if let ms = primaryMs {
                return "\(speed) · \(Int(ms.rounded()))ms"
            }
            return speed
        }
        if let ms = primaryMs {
            return "\(Int(ms.rounded())) ms"
        }
        return "可用"
    }

    private func latencyColor(for latency: JMDomainLatency?) -> Color {
        guard let latency else { return .white.opacity(0.55) }
        guard latency.isReachable else { return JMDesignTokens.accent }
        let primaryMs = latency.ttfbMs ?? latency.latencyMs
        if let kbps = latency.throughputKBps, kbps.isFinite, kbps > 0 {
            if kbps >= 1024 {
                if let ms = primaryMs, ms >= 1200 {
                    return .orange
                }
                return .green
            }
            if kbps >= 300 {
                return .orange
            }
            return JMDesignTokens.accent
        }
        guard let ms = primaryMs else { return .green }
        let fastThreshold: Double = latency.ttfbMs != nil ? 350 : 450
        let moderateThreshold: Double = latency.ttfbMs != nil ? 800 : 1000
        if ms < fastThreshold { return .green }
        if ms < moderateThreshold { return .orange }
        return JMDesignTokens.accent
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

    // MARK: - Preference Bindings

    private var readingModeBinding: Binding<JMReaderReadingMode> {
        Binding(
            get: { viewModel.readingMode },
            set: { newMode in
                if newMode != viewModel.readingMode {
                    JMHaptics.selection()
                }
                viewModel.readingMode = newMode
            }
        )
    }

    private var verticalSpacingBinding: Binding<CGFloat> {
        Binding(
            get: { preferences.verticalPageSpacing },
            set: { preferences.verticalPageSpacing = $0 }
        )
    }

    private var autoScrollToggleBinding: Binding<Bool> {
        Binding(
            get: { isAutoScrollRunning && preferences.autoScrollSpeed > 0 },
            set: { enabled in
                if enabled {
                    preferences.isAutoScrollEnabled = true
                    isAutoScrollRunning = true
                } else {
                    pauseAutoScroll(clearPreference: true)
                }
            }
        )
    }

    private var autoScrollSpeedBinding: Binding<Double> {
        Binding(
            get: { preferences.preferredActiveAutoScrollSpeed },
            set: { preferences.preferredActiveAutoScrollSpeed = $0 }
        )
    }

    private var brightnessDimBinding: Binding<Double> {
        Binding(
            get: { preferences.brightnessDimLevel },
            set: { preferences.brightnessDimLevel = $0 }
        )
    }

    private var tapZoneEnabledBinding: Binding<Bool> {
        Binding(
            get: { preferences.isTapZoneEnabled },
            set: { preferences.isTapZoneEnabled = $0 }
        )
    }

    private var keepScreenAwakeBinding: Binding<Bool> {
        Binding(
            get: { preferences.isKeepScreenAwakeEnabled },
            set: { preferences.isKeepScreenAwakeEnabled = $0 }
        )
    }

    private var cornerStatusBarBinding: Binding<Bool> {
        Binding(
            get: { preferences.isCornerStatusBarEnabled },
            set: { preferences.isCornerStatusBarEnabled = $0 }
        )
    }

    // MARK: - Actions & Helpers

    private func toggleChrome() {
        if isAutoScrollRunning {
            pauseAutoScroll(clearPreference: true)
        }
        withAnimation(.easeInOut(duration: 0.2)) {
            isChromeHidden.toggle()
        }
    }

    private func pauseAutoScroll(clearPreference: Bool) {
        isAutoScrollRunning = false
        if clearPreference, preferences.isAutoScrollEnabled {
            preferences.isAutoScrollEnabled = false
        }
    }

    private func syncSystemState() {
        let isForegroundUnlockedReader = isReaderActive
            && scenePhase == .active
            && !appState.isAppLocked
        let shouldKeepAwake = isForegroundUnlockedReader
            && preferences.isKeepScreenAwakeEnabled
        let shouldMonitorBattery = isForegroundUnlockedReader
            && preferences.isCornerStatusBarEnabled
        JMReaderSystemStateCoordinator.shared.setIdleTimerDisabled(
            shouldKeepAwake,
            for: systemStateOwnerId
        )
        JMReaderSystemStateCoordinator.shared.setBatteryMonitoringEnabled(
            shouldMonitorBattery,
            for: systemStateOwnerId
        )
    }

    private func handleHorizontalSingleTap(normalizedX: CGFloat) {
        let action = JMReaderPreferences.resolveTapZone(
            normalizedX: normalizedX,
            isRTL: viewModel.readingMode.isRTL,
            isTapZoneEnabled: preferences.isTapZoneEnabled
        )

        switch action {
        case .toggleHUD:
            toggleChrome()

        case .previousPage:
            if viewModel.currentPageIndex > 0 {
                withAnimation(.easeInOut(duration: 0.2)) {
                    jumpToPage(viewModel.currentPageIndex - 1)
                }
            }

        case .nextPage:
            if viewModel.currentPageIndex + 1 < viewModel.totalPages {
                withAnimation(.easeInOut(duration: 0.2)) {
                    jumpToPage(viewModel.currentPageIndex + 1)
                }
            } else if viewModel.hasNextChapter {
                JMHaptics.lightImpact()
                viewModel.switchToNextChapter()
            } else {
                showTransientToast("已是最后一话")
            }
        }
    }

    private func jumpToPage(_ targetIndex: Int) {
        guard viewModel.totalPages > 0 else { return }
        pendingResumePageIndex = nil
        let clamped = min(max(0, targetIndex), viewModel.totalPages - 1)
        viewModel.onPageVisible(clamped)
        sliderValue = Double(clamped + 1)
        if viewModel.readingMode == .vertical {
            jumpTargetPageIndex = clamped
            jumpTokenCounter += 1
        } else {
            Task {
                await viewModel.loadPageIfNeeded(index: clamped)
                await viewModel.loadPageIfNeeded(index: clamped - 1)
                await viewModel.loadPageIfNeeded(index: clamped + 1)
            }
        }
    }

    private func showTransientToast(_ message: String) {
        toastDismissTask?.cancel()
        withAnimation(.easeInOut(duration: 0.2)) {
            toastMessage = message
        }
        toastDismissTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.8))
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.2)) {
                toastMessage = nil
            }
        }
    }

    private func isSameChapter(_ lhs: String, _ rhs: String) -> Bool {
        if lhs == rhs {
            return true
        }
        if let lhsInt = Int(lhs), let rhsInt = Int(rhs) {
            return lhsInt == rhsInt
        }
        return false
    }
}
