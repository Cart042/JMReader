import SwiftUI
import UIKit

public enum JMAppearanceMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case system
    case light
    case dark

    public var id: String { rawValue }

    public var displayTitle: String {
        switch self {
        case .system:
            return "跟随系统"
        case .light:
            return "浅色模式"
        case .dark:
            return "深色模式"
        }
    }

    public var symbolName: String {
        switch self {
        case .system:
            return "circle.lefthalf.filled"
        case .light:
            return "sun.max.fill"
        case .dark:
            return "moon.stars.fill"
        }
    }

    public var preferredColorScheme: ColorScheme? {
        switch self {
        case .system:
            return nil
        case .light:
            return .light
        case .dark:
            return .dark
        }
    }

    public var userInterfaceStyle: UIUserInterfaceStyle {
        switch self {
        case .system:
            return .unspecified
        case .light:
            return .light
        case .dark:
            return .dark
        }
    }
}

public enum JMDesignTokens {
    public static let accent = Color(
        UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 0.98, green: 0.65, blue: 0.42, alpha: 1.0)
                : UIColor(red: 0.95, green: 0.56, blue: 0.32, alpha: 1.0)
        }
    )
    public static let readerBackground = Color.black
    public static let hairlineWidth: CGFloat = 1
    public static let hairlineColor = Color.primary.opacity(0.14)
    public static let cardCornerRadius: CGFloat = 8
    public static let chipCornerRadius: CGFloat = 6
    public static let surface = Color(.systemBackground)
    public static let secondarySurface = Color(.secondarySystemBackground)
    public static let cardBackground = Color(UIColor { $0.userInterfaceStyle == .dark ? .secondarySystemBackground : .systemBackground })
}

public extension JMSortOrder {
    static let searchOptions: [JMSortOrder] = [.latest, .views, .likes, .pictures]

    var displayTitle: String {
        switch self {
        case .latest:
            return "最新"
        case .views:
            return "最多浏览"
        case .likes:
            return "最多爱心"
        case .pictures:
            return "最多页数"
        case .weeklyRanking:
            return "周榜"
        case .monthlyRanking:
            return "月榜"
        case .dailyRanking:
            return "日榜"
        }
    }
}

public struct JMFlowLayout: Layout {
    public let horizontalSpacing: CGFloat
    public let verticalSpacing: CGFloat

    public init(horizontalSpacing: CGFloat = 8, verticalSpacing: CGFloat = 8) {
        self.horizontalSpacing = horizontalSpacing
        self.verticalSpacing = verticalSpacing
    }

    public func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        computeLayout(maxWidth: proposal.width, subviews: subviews).size
    }

    public func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        let layout = computeLayout(maxWidth: bounds.width, subviews: subviews)
        for placement in layout.placements {
            let origin = CGPoint(
                x: bounds.minX + placement.origin.x,
                y: bounds.minY + placement.origin.y
            )
            subviews[placement.index].place(
                at: origin,
                anchor: .topLeading,
                proposal: ProposedViewSize(width: placement.size.width, height: placement.size.height)
            )
        }
    }

    private struct Placement {
        let index: Int
        let origin: CGPoint
        let size: CGSize
    }

    private struct LayoutResult {
        let size: CGSize
        let placements: [Placement]
    }

    private func computeLayout(maxWidth: CGFloat?, subviews: Subviews) -> LayoutResult {
        guard !subviews.isEmpty else {
            return LayoutResult(size: .zero, placements: [])
        }

        let finiteWidth: CGFloat? = {
            guard let maxWidth, maxWidth.isFinite else { return nil }
            return max(0, maxWidth)
        }()

        let itemProposal = ProposedViewSize(width: finiteWidth, height: nil)
        var placements: [Placement] = []
        placements.reserveCapacity(subviews.count)

        var cursorX: CGFloat = 0
        var cursorY: CGFloat = 0
        var rowHeight: CGFloat = 0
        var maxRowWidth: CGFloat = 0

        for index in subviews.indices {
            let rawSize = subviews[index].sizeThatFits(itemProposal)
            let clampedWidth = finiteWidth.map { min(rawSize.width, $0) } ?? rawSize.width
            let itemSize = CGSize(width: clampedWidth, height: rawSize.height)

            if let limit = finiteWidth, cursorX > 0, cursorX + itemSize.width > limit {
                maxRowWidth = max(maxRowWidth, max(0, cursorX - horizontalSpacing))
                cursorX = 0
                cursorY += rowHeight + verticalSpacing
                rowHeight = 0
            }

            placements.append(
                Placement(
                    index: index,
                    origin: CGPoint(x: cursorX, y: cursorY),
                    size: itemSize
                )
            )

            cursorX += itemSize.width + horizontalSpacing
            rowHeight = max(rowHeight, itemSize.height)
        }

        maxRowWidth = max(maxRowWidth, max(0, cursorX - horizontalSpacing))
        let totalHeight = cursorY + rowHeight
        let resolvedWidth = finiteWidth ?? maxRowWidth

        return LayoutResult(
            size: CGSize(width: resolvedWidth, height: totalHeight),
            placements: placements
        )
    }
}

public struct JMClipboardBannerView: View {
    public let albumId: String
    public let onSearch: (() -> Void)?
    public let onOpen: () -> Void
    public let onDismiss: () -> Void

    public init(
        albumId: String,
        onSearch: (() -> Void)? = nil,
        onOpen: @escaping () -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.albumId = albumId
        self.onSearch = onSearch
        self.onOpen = onOpen
        self.onDismiss = onDismiss
    }

    public var body: some View {
        HStack(spacing: 8) {
            Capsule(style: .continuous)
                .fill(JMDesignTokens.accent)
                .frame(width: 3, height: 22)

            Image(systemName: "doc.on.clipboard")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(JMDesignTokens.accent)

            Text(onSearch == nil ? "检测到车牌号 JM\(albumId)" : "检测到 JM\(albumId)")
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)

            Spacer(minLength: 2)

            if let onSearch {
                Button(action: onSearch) {
                    Text("搜索")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(JMDesignTokens.accent)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .background(
                            JMDesignTokens.accent.opacity(0.12),
                            in: RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                                .strokeBorder(JMDesignTokens.accent.opacity(0.35), lineWidth: JMDesignTokens.hairlineWidth)
                        }
                }
                .buttonStyle(.plain)
                .fixedSize()
                .accessibilityLabel("搜索 JM\(albumId)")
            }

            Button(action: onOpen) {
                HStack(spacing: 3) {
                    Text("直达作品")
                    Image(systemName: "arrow.right")
                        .font(.caption2.weight(.bold))
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(
                    JMDesignTokens.accent,
                    in: RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                )
            }
            .buttonStyle(.plain)
            .fixedSize()

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭车牌号提示")
        }
        .padding(.leading, 10)
        .padding(.trailing, 8)
        .padding(.vertical, 8)
        .fixedSize(horizontal: false, vertical: true)
        .jmLiquidGlass(in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

// MARK: - Shared Liquid Glass Modifier

private struct JMLiquidGlassModifier<S: InsettableShape>: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    let shape: S
    let interactive: Bool
    let darkTint: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            let baseGlass: Glass = darkTint
                ? .regular.tint(Color.black.opacity(0.56))
                : .regular
            let resolvedGlass: Glass = interactive
                ? baseGlass.interactive()
                : baseGlass

            content
                .glassEffect(resolvedGlass, in: shape)
                .shadow(
                    color: .black.opacity(darkTint ? 0.28 : 0.14),
                    radius: darkTint ? 16 : 14,
                    x: 0,
                    y: darkTint ? 7 : 6
                )
        } else {
            let isDarkSurface = darkTint || colorScheme == .dark
            content
                .background {
                    ZStack {
                        shape.fill(.ultraThinMaterial)

                        if darkTint {
                            shape.fill(Color.black.opacity(0.58))
                        }

                        shape.fill(
                            LinearGradient(
                                colors: darkTint
                                    ? [Color.white.opacity(0.14), Color.white.opacity(0.03), .clear]
                                    : [
                                        Color.white.opacity(isDarkSurface ? 0.14 : 0.26),
                                        Color.white.opacity(0.04),
                                        .clear
                                    ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                    }
                }
                .overlay {
                    shape.strokeBorder(
                        LinearGradient(
                            colors: darkTint
                                ? [
                                    Color.white.opacity(0.30),
                                    Color.white.opacity(0.08),
                                    Color.white.opacity(0.16)
                                ]
                                : [
                                    Color.white.opacity(isDarkSurface ? 0.34 : 0.58),
                                    Color.white.opacity(isDarkSurface ? 0.10 : 0.16),
                                    Color.white.opacity(isDarkSurface ? 0.20 : 0.32)
                                ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.9
                    )
                    .allowsHitTesting(false)
                }
                .shadow(
                    color: .black.opacity(darkTint ? 0.30 : 0.16),
                    radius: darkTint ? 16 : 16,
                    x: 0,
                    y: darkTint ? 6 : 7
                )
        }
    }
}

public extension View {
    func jmLiquidGlass<S: InsettableShape>(
        in shape: S,
        interactive: Bool = false,
        darkTint: Bool = false
    ) -> some View {
        modifier(JMLiquidGlassModifier(shape: shape, interactive: interactive, darkTint: darkTint))
    }
}

// MARK: - Restrained Haptics

@MainActor
public enum JMHaptics {
    private static let selectionGenerator = UISelectionFeedbackGenerator()
    private static let lightImpactGenerator = UIImpactFeedbackGenerator(style: .light)
    private static let mediumImpactGenerator = UIImpactFeedbackGenerator(style: .medium)
    private static let notificationGenerator = UINotificationFeedbackGenerator()

    public static func selection() {
        selectionGenerator.prepare()
        selectionGenerator.selectionChanged()
    }

    public static func lightImpact() {
        lightImpactGenerator.prepare()
        lightImpactGenerator.impactOccurred()
    }

    public static func mediumImpact() {
        mediumImpactGenerator.prepare()
        mediumImpactGenerator.impactOccurred()
    }

    public static func success() {
        notificationGenerator.prepare()
        notificationGenerator.notificationOccurred(.success)
    }

    public static func warning() {
        notificationGenerator.prepare()
        notificationGenerator.notificationOccurred(.warning)
    }
}

// MARK: - Lightweight Adaptive Skeleton Loaders

public struct JMShimmerModifier: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isPulsing = false

    public init() {}

    public func body(content: Content) -> some View {
        content
            .opacity(reduceMotion ? 1.0 : (isPulsing ? 0.48 : 0.96))
            .animation(
                reduceMotion
                    ? nil
                    : (isPulsing ? .easeInOut(duration: 1.0).repeatForever(autoreverses: true) : nil),
                value: isPulsing
            )
            .task(id: reduceMotion) {
                if reduceMotion {
                    resetWithoutAnimation()
                    return
                }
                await Task.yield()
                guard !Task.isCancelled, !reduceMotion else { return }
                isPulsing = true
            }
            .onDisappear {
                resetWithoutAnimation()
            }
    }

    private func resetWithoutAnimation() {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            isPulsing = false
        }
    }
}

public extension View {
    func jmShimmer() -> some View {
        modifier(JMShimmerModifier())
    }
}

private enum JMSkeletonPalette {
    static func strongFill(for scheme: ColorScheme) -> Color {
        Color.primary.opacity(scheme == .dark ? 0.14 : 0.10)
    }

    static func softFill(for scheme: ColorScheme) -> Color {
        Color.primary.opacity(scheme == .dark ? 0.09 : 0.065)
    }
}

private struct JMSkeletonBar: View {
    @Environment(\.colorScheme) private var colorScheme

    let height: CGFloat
    var cornerRadius: CGFloat = 4
    var isSubtle: Bool = false

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(isSubtle ? JMSkeletonPalette.softFill(for: colorScheme) : JMSkeletonPalette.strongFill(for: colorScheme))
            .frame(height: height)
    }
}

public struct JMAlbumCardSkeletonView: View {
    @Environment(\.colorScheme) private var colorScheme

    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .topLeading) {
                JMSkeletonPalette.softFill(for: colorScheme)
                    .aspectRatio(3.0 / 4.0, contentMode: .fit)

                RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                    .fill(JMSkeletonPalette.strongFill(for: colorScheme))
                    .frame(width: 54, height: 17)
                    .padding(6)
            }

            VStack(alignment: .leading, spacing: 6) {
                JMSkeletonBar(height: 14, cornerRadius: 4)
                    .frame(maxWidth: .infinity)

                JMSkeletonBar(height: 14, cornerRadius: 4)
                    .frame(width: 108)

                JMSkeletonBar(height: 11, cornerRadius: 4, isSubtle: true)
                    .frame(width: 72)
                    .padding(.top, 1)

                HStack(spacing: 4) {
                    JMSkeletonBar(height: 16, cornerRadius: JMDesignTokens.chipCornerRadius, isSubtle: true)
                        .frame(width: 44)
                    JMSkeletonBar(height: 16, cornerRadius: JMDesignTokens.chipCornerRadius, isSubtle: true)
                        .frame(width: 38)
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 10)
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(JMDesignTokens.cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                .strokeBorder(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
        )
        .jmShimmer()
        .accessibilityHidden(true)
    }
}

public struct JMAlbumGridSkeletonView: View {
    public let count: Int

    private let gridColumns: [GridItem] = [
        GridItem(.flexible(), spacing: 12, alignment: .top),
        GridItem(.flexible(), spacing: 12, alignment: .top)
    ]

    public init(count: Int = 6) {
        self.count = max(1, count)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                JMSkeletonBar(height: 13, cornerRadius: 4, isSubtle: true)
                    .frame(width: 68)
                Spacer()
                JMSkeletonBar(height: 12, cornerRadius: 4, isSubtle: true)
                    .frame(width: 56)
            }
            .padding(.horizontal, 16)
            .jmShimmer()

            LazyVGrid(columns: gridColumns, spacing: 14) {
                ForEach(0..<count, id: \.self) { _ in
                    JMAlbumCardSkeletonView()
                }
            }
            .padding(.horizontal, 16)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("正在加载作品列表")
    }
}

public struct JMAlbumDetailSkeletonView: View {
    @Environment(\.colorScheme) private var colorScheme

    public let showsHero: Bool

    public init(showsHero: Bool = true) {
        self.showsHero = showsHero
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            if showsHero {
                heroSkeleton
            }

            statsBarSkeleton
            actionButtonsSkeleton
            chipsSkeleton
            chapterListSkeleton
        }
        .jmShimmer()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("正在加载作品详情")
    }

    private var heroSkeleton: some View {
        HStack(alignment: .top, spacing: 14) {
            RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                .fill(JMSkeletonPalette.softFill(for: colorScheme))
                .frame(width: 120)
                .aspectRatio(3.0 / 4.0, contentMode: .fit)
                .overlay(
                    RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                        .stroke(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
                )

            VStack(alignment: .leading, spacing: 10) {
                JMSkeletonBar(height: 22, cornerRadius: JMDesignTokens.chipCornerRadius)
                    .frame(width: 84)

                VStack(alignment: .leading, spacing: 7) {
                    JMSkeletonBar(height: 19, cornerRadius: 5)
                        .frame(maxWidth: .infinity)
                    JMSkeletonBar(height: 19, cornerRadius: 5)
                        .frame(width: 150)
                }

                HStack(spacing: 6) {
                    JMSkeletonBar(height: 24, cornerRadius: JMDesignTokens.chipCornerRadius, isSubtle: true)
                        .frame(width: 68)
                    JMSkeletonBar(height: 24, cornerRadius: JMDesignTokens.chipCornerRadius, isSubtle: true)
                        .frame(width: 56)
                }
                .padding(.top, 2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var statsBarSkeleton: some View {
        HStack(spacing: 0) {
            ForEach(0..<4, id: \.self) { index in
                if index > 0 {
                    Rectangle()
                        .fill(JMDesignTokens.hairlineColor)
                        .frame(width: JMDesignTokens.hairlineWidth, height: 28)
                }

                VStack(spacing: 6) {
                    JMSkeletonBar(height: 10, cornerRadius: 3, isSubtle: true)
                        .frame(width: 34)
                    JMSkeletonBar(height: 14, cornerRadius: 4)
                        .frame(width: 44)
                }
                .frame(maxWidth: .infinity)
            }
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

    private var actionButtonsSkeleton: some View {
        HStack(spacing: 10) {
            RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                .fill(JMSkeletonPalette.strongFill(for: colorScheme))
                .frame(maxWidth: .infinity)
                .frame(height: 44)

            RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                .fill(JMSkeletonPalette.softFill(for: colorScheme))
                .frame(maxWidth: .infinity)
                .frame(height: 44)
                .overlay(
                    RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                        .stroke(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
                )
        }
    }

    private var chipsSkeleton: some View {
        VStack(alignment: .leading, spacing: 8) {
            JMSkeletonBar(height: 14, cornerRadius: 4)
                .frame(width: 44)

            HStack(spacing: 8) {
                ForEach([58.0, 72.0, 52.0, 66.0], id: \.self) { width in
                    JMSkeletonBar(height: 24, cornerRadius: JMDesignTokens.chipCornerRadius, isSubtle: true)
                        .frame(width: width)
                }
            }
        }
    }

    private var chapterListSkeleton: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                JMSkeletonBar(height: 15, cornerRadius: 4)
                    .frame(width: 64)
                Spacer()
                JMSkeletonBar(height: 12, cornerRadius: 4, isSubtle: true)
                    .frame(width: 44)
            }

            VStack(spacing: 0) {
                ForEach(0..<5, id: \.self) { index in
                    if index > 0 {
                        Rectangle()
                            .fill(JMDesignTokens.hairlineColor)
                            .frame(height: JMDesignTokens.hairlineWidth)
                    }

                    HStack(spacing: 10) {
                        JMSkeletonBar(height: 14, cornerRadius: 4)
                            .frame(width: 62)

                        JMSkeletonBar(height: 12, cornerRadius: 4, isSubtle: true)
                            .frame(width: index.isMultiple(of: 2) ? 116 : 86)

                        Spacer()

                        JMSkeletonBar(height: 12, cornerRadius: 3, isSubtle: true)
                            .frame(width: 12)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 14)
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
}

public struct JMCommentListSkeletonView: View {
    @Environment(\.colorScheme) private var colorScheme

    public let count: Int

    public init(count: Int = 5) {
        self.count = max(1, count)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(0..<count, id: \.self) { index in
                HStack(alignment: .top, spacing: 10) {
                    Circle()
                        .fill(JMSkeletonPalette.strongFill(for: colorScheme))
                        .frame(width: 36, height: 36)

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            JMSkeletonBar(height: 13, cornerRadius: 4)
                                .frame(width: index.isMultiple(of: 2) ? 88 : 72)
                            Spacer()
                            JMSkeletonBar(height: 10, cornerRadius: 3, isSubtle: true)
                                .frame(width: 52)
                        }

                        JMSkeletonBar(height: 12, cornerRadius: 4, isSubtle: true)
                            .frame(maxWidth: .infinity)

                        JMSkeletonBar(height: 12, cornerRadius: 4, isSubtle: true)
                            .frame(maxWidth: .infinity)
                            .padding(.trailing, index.isMultiple(of: 2) ? 32 : 56)

                        if index.isMultiple(of: 2) {
                            JMSkeletonBar(height: 12, cornerRadius: 4, isSubtle: true)
                                .frame(width: 136)
                        }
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
            }
        }
        .jmShimmer()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("正在加载评论")
    }
}
