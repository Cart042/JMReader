import CoreGraphics
import Foundation
import Observation

public enum JMReaderReadingMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case vertical
    case horizontal
    case horizontalRTL

    /// Alias for horizontal left-to-right paged reading mode.
    public static let horizontalLTR: JMReaderReadingMode = .horizontal

    public var id: String { rawValue }

    public var displayTitle: String {
        switch self {
        case .vertical:
            return "纵向条漫"
        case .horizontal:
            return "横向左→右"
        case .horizontalRTL:
            return "日漫右→左"
        }
    }

    public var shortTitle: String {
        switch self {
        case .vertical:
            return "条漫"
        case .horizontal:
            return "左→右"
        case .horizontalRTL:
            return "右→左"
        }
    }

    public var symbolName: String {
        switch self {
        case .vertical:
            return "rectangle.split.1x2"
        case .horizontal:
            return "rectangle.split.2x1"
        case .horizontalRTL:
            return "arrow.left.square"
        }
    }

    public var modeDescription: String {
        switch self {
        case .vertical:
            return "上下连续滚动，支持双指无损缩放与自动滚屏"
        case .horizontal:
            return "向左滑动或点击右侧热区进入下一页"
        case .horizontalRTL:
            return "传统日漫方向：向右滑动或点击左侧热区进入下一页"
        }
    }

    public var isHorizontal: Bool {
        self == .horizontal || self == .horizontalRTL
    }

    public var isRTL: Bool {
        self == .horizontalRTL
    }

    public var toggled: JMReaderReadingMode {
        switch self {
        case .vertical:
            return .horizontal
        case .horizontal:
            return .horizontalRTL
        case .horizontalRTL:
            return .vertical
        }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        if let exact = JMReaderReadingMode(rawValue: raw) {
            self = exact
        } else if raw == "horizontalLTR" {
            self = .horizontal
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unknown JMReaderReadingMode: \(raw)"
            )
        }
    }

    public static func fromStoredValue(_ rawValue: String?) -> JMReaderReadingMode {
        guard let rawValue else { return .vertical }
        if let exact = JMReaderReadingMode(rawValue: rawValue) {
            return exact
        }
        if rawValue == "horizontalLTR" {
            return .horizontal
        }
        return .vertical
    }
}

public enum JMTapZoneAction: Equatable, Sendable {
    case previousPage
    case toggleHUD
    case nextPage
}

public struct JMVerticalSpacingOption: Equatable, Sendable, Identifiable {
    public let spacing: CGFloat
    public let title: String

    public var id: CGFloat { spacing }

    public init(spacing: CGFloat, title: String) {
        self.spacing = spacing
        self.title = title
    }
}

@MainActor
@Observable
public final class JMReaderPreferences {
    public static let shared = JMReaderPreferences()

    public nonisolated static let readingModeDefaultsKey = "jmreader.reader.reading_mode"
    public nonisolated static let tapZoneEnabledDefaultsKey = "jmreader.reader.tap_zone_enabled"
    public nonisolated static let keepScreenAwakeDefaultsKey = "jmreader.reader.keep_screen_awake"
    public nonisolated static let cornerStatusBarEnabledDefaultsKey = "jmreader.reader.corner_status_bar_enabled"
    public nonisolated static let brightnessDimLevelDefaultsKey = "jmreader.reader.brightness_dim_level"
    public nonisolated static let verticalPageSpacingDefaultsKey = "jmreader.reader.vertical_page_spacing"
    public nonisolated static let autoScrollSpeedDefaultsKey = "jmreader.reader.auto_scroll_speed"
    public nonisolated static let lastActiveAutoScrollSpeedDefaultsKey = "jmreader.reader.last_active_auto_scroll_speed"

    public nonisolated static let minBrightnessDimLevel: Double = 0.0
    public nonisolated static let maxBrightnessDimLevel: Double = 0.75
    public nonisolated static let minAutoScrollSpeed: Double = 30.0
    public nonisolated static let maxAutoScrollSpeed: Double = 180.0
    public nonisolated static let defaultActiveAutoScrollSpeed: Double = 60.0
    public nonisolated static let verticalSpacingOptions: [JMVerticalSpacingOption] = [
        JMVerticalSpacingOption(spacing: 0, title: "无缝"),
        JMVerticalSpacingOption(spacing: 4, title: "紧凑"),
        JMVerticalSpacingOption(spacing: 10, title: "宽松"),
    ]

    public var readingMode: JMReaderReadingMode {
        didSet {
            userDefaults.set(readingMode.rawValue, forKey: Self.readingModeDefaultsKey)
        }
    }

    public var isTapZoneEnabled: Bool {
        didSet {
            userDefaults.set(isTapZoneEnabled, forKey: Self.tapZoneEnabledDefaultsKey)
        }
    }

    public var isKeepScreenAwakeEnabled: Bool {
        didSet {
            userDefaults.set(isKeepScreenAwakeEnabled, forKey: Self.keepScreenAwakeDefaultsKey)
        }
    }

    public var isCornerStatusBarEnabled: Bool {
        didSet {
            userDefaults.set(isCornerStatusBarEnabled, forKey: Self.cornerStatusBarEnabledDefaultsKey)
        }
    }

    public var brightnessDimLevel: Double {
        didSet {
            let clamped = Self.clampBrightnessDimLevel(brightnessDimLevel)
            if abs(clamped - brightnessDimLevel) > 0.000_001 {
                brightnessDimLevel = clamped
                return
            }
            userDefaults.set(clamped, forKey: Self.brightnessDimLevelDefaultsKey)
        }
    }

    public var verticalPageSpacing: CGFloat {
        didSet {
            let clamped = Self.clampVerticalPageSpacing(verticalPageSpacing)
            if abs(clamped - verticalPageSpacing) > 0.000_001 {
                verticalPageSpacing = clamped
                return
            }
            userDefaults.set(Double(clamped), forKey: Self.verticalPageSpacingDefaultsKey)
        }
    }

    public var autoScrollSpeed: Double {
        didSet {
            let clamped = Self.clampAutoScrollSpeed(autoScrollSpeed)
            if abs(clamped - autoScrollSpeed) > 0.000_001 {
                autoScrollSpeed = clamped
                return
            }
            if clamped > 0 {
                lastActiveAutoScrollSpeed = clamped
                userDefaults.set(clamped, forKey: Self.lastActiveAutoScrollSpeedDefaultsKey)
            }
            userDefaults.set(clamped, forKey: Self.autoScrollSpeedDefaultsKey)
        }
    }

    /// Convenience binding helper that preserves the last non-zero speed (defaulting to 60 pt/s).
    public var isAutoScrollEnabled: Bool {
        get { autoScrollSpeed > 0 }
        set {
            if newValue {
                if autoScrollSpeed <= 0 {
                    autoScrollSpeed = Self.clampActiveAutoScrollSpeed(lastActiveAutoScrollSpeed)
                }
            } else {
                if autoScrollSpeed > 0 {
                    lastActiveAutoScrollSpeed = autoScrollSpeed
                    userDefaults.set(lastActiveAutoScrollSpeed, forKey: Self.lastActiveAutoScrollSpeedDefaultsKey)
                }
                autoScrollSpeed = 0
            }
        }
    }

    public var preferredActiveAutoScrollSpeed: Double {
        get {
            autoScrollSpeed > 0 ? autoScrollSpeed : lastActiveAutoScrollSpeed
        }
        set {
            let clamped = Self.clampActiveAutoScrollSpeed(newValue)
            lastActiveAutoScrollSpeed = clamped
            userDefaults.set(clamped, forKey: Self.lastActiveAutoScrollSpeedDefaultsKey)
            if autoScrollSpeed > 0 {
                autoScrollSpeed = clamped
            }
        }
    }

    private let userDefaults: UserDefaults
    private var lastActiveAutoScrollSpeed: Double

    public init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults

        self.readingMode = JMReaderReadingMode.fromStoredValue(
            userDefaults.string(forKey: Self.readingModeDefaultsKey)
        )
        self.isTapZoneEnabled = (userDefaults.object(forKey: Self.tapZoneEnabledDefaultsKey) as? Bool) ?? true
        self.isKeepScreenAwakeEnabled = (userDefaults.object(forKey: Self.keepScreenAwakeDefaultsKey) as? Bool) ?? true
        self.isCornerStatusBarEnabled = (userDefaults.object(forKey: Self.cornerStatusBarEnabledDefaultsKey) as? Bool) ?? true

        let storedDim = (userDefaults.object(forKey: Self.brightnessDimLevelDefaultsKey) as? NSNumber)?.doubleValue ?? 0.0
        self.brightnessDimLevel = Self.clampBrightnessDimLevel(storedDim)

        let storedSpacing = (userDefaults.object(forKey: Self.verticalPageSpacingDefaultsKey) as? NSNumber)?.doubleValue ?? 0.0
        self.verticalPageSpacing = Self.clampVerticalPageSpacing(CGFloat(storedSpacing))

        let storedSpeed = (userDefaults.object(forKey: Self.autoScrollSpeedDefaultsKey) as? NSNumber)?.doubleValue ?? 0.0
        let clampedSpeed = Self.clampAutoScrollSpeed(storedSpeed)
        self.autoScrollSpeed = clampedSpeed

        let storedLastSpeed = (userDefaults.object(forKey: Self.lastActiveAutoScrollSpeedDefaultsKey) as? NSNumber)?.doubleValue
        if let storedLastSpeed, storedLastSpeed > 0 {
            self.lastActiveAutoScrollSpeed = Self.clampActiveAutoScrollSpeed(storedLastSpeed)
        } else if clampedSpeed > 0 {
            self.lastActiveAutoScrollSpeed = clampedSpeed
        } else {
            self.lastActiveAutoScrollSpeed = Self.defaultActiveAutoScrollSpeed
        }
    }

    // MARK: - Pure Testable Helpers

    /// Maps a 0-based logical comic page index (`0..<totalPages`) into the horizontal display slot index.
    /// In RTL mode, page 0 is placed at the rightmost slot (`totalPages - 1`) so swiping right advances pages.
    public nonisolated static func displayIndex(
        forPageIndex pageIndex: Int,
        totalPages: Int,
        isRTL: Bool
    ) -> Int {
        guard totalPages > 0 else { return 0 }
        let clamped = min(max(0, pageIndex), totalPages - 1)
        return isRTL ? (totalPages - 1 - clamped) : clamped
    }

    /// Maps a 0-based horizontal display slot index (`0..<totalPages`) back to the logical comic page index.
    public nonisolated static func pageIndex(
        forDisplayIndex displayIndex: Int,
        totalPages: Int,
        isRTL: Bool
    ) -> Int {
        guard totalPages > 0 else { return 0 }
        let clamped = min(max(0, displayIndex), totalPages - 1)
        return isRTL ? (totalPages - 1 - clamped) : clamped
    }

    /// Resolves a normalized horizontal tap position (`0.0...1.0`) into a reader action.
    /// Left 25% -> previousPage (reversed to nextPage in RTL), middle 50% -> toggleHUD,
    /// right 25% -> nextPage (reversed to previousPage in RTL). When disabled, always `.toggleHUD`.
    public nonisolated static func resolveTapZone(
        normalizedX: CGFloat,
        isRTL: Bool,
        isTapZoneEnabled: Bool
    ) -> JMTapZoneAction {
        guard isTapZoneEnabled, normalizedX.isFinite else {
            return .toggleHUD
        }
        if normalizedX < 0.25 {
            return isRTL ? .nextPage : .previousPage
        }
        if normalizedX > 0.75 {
            return isRTL ? .previousPage : .nextPage
        }
        return .toggleHUD
    }

    public nonisolated static func clampBrightnessDimLevel(_ raw: Double) -> Double {
        guard raw.isFinite else { return 0.0 }
        return min(max(raw, minBrightnessDimLevel), maxBrightnessDimLevel)
    }

    public nonisolated static func clampVerticalPageSpacing(_ raw: CGFloat) -> CGFloat {
        guard raw.isFinite else { return 0 }
        return min(max(raw, 0), 32)
    }

    public nonisolated static func clampAutoScrollSpeed(_ raw: Double) -> Double {
        guard raw.isFinite, raw > 0 else { return 0 }
        return clampActiveAutoScrollSpeed(raw)
    }

    public nonisolated static func clampActiveAutoScrollSpeed(_ raw: Double) -> Double {
        guard raw.isFinite else { return defaultActiveAutoScrollSpeed }
        return min(max(raw, minAutoScrollSpeed), maxAutoScrollSpeed)
    }
}
