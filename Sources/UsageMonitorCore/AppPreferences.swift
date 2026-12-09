import Foundation
import Observation

/// Centralized user preferences persisted in UserDefaults with strict value clamping.
@MainActor
@Observable
public final class AppPreferences {
    public static let minRefreshIntervalMinutes = 1
    public static let maxRefreshIntervalMinutes = 120
    public static let defaultRefreshIntervalMinutes = 5
    public static let refreshIntervalPresets = [1, 3, 5, 10, 15, 30]

    public enum Keys {
        public static let pinMode = "usageMonitor.pinMode"
        public static let refreshInterval = "usageMonitor.refreshIntervalMinutes"
        public static let menuBarPercent = "usageMonitor.menuBarPercent"
        public static let widgetVisible = "usageMonitor.widgetVisible"
        public static let enabledProviders = "usageMonitor.enabledProviders"
        public static let anchorX = "usageMonitor.windowAnchorX"
        public static let anchorTopY = "usageMonitor.windowAnchorTopY"
        public static let hasAnchor = "usageMonitor.hasWindowAnchor"
        /// BL-019. A new key on purpose: the legacy `usageMonitor.displayMode` may still hold the removed "compact".
        public static let cardStyle = "usageMonitor.cardStyle"
    }

    private let defaults: UserDefaults

    public var pinMode: WidgetPinMode {
        didSet {
            // 重复选当前层级（两端菜单都可能）不再重跑层级切换。
            guard pinMode != oldValue else { return }
            defaults.set(pinMode.rawValue, forKey: Keys.pinMode)
            onPinModeChanged?(pinMode)
        }
    }

    public var refreshIntervalMinutes: Int {
        didSet {
            let clamped = Self.clampRefreshInterval(refreshIntervalMinutes)
            if refreshIntervalMinutes != clamped {
                refreshIntervalMinutes = clamped
                return
            }
            // 重复选当前频率时不通知观察者，避免重建自动刷新定时器、把下一次刷新推迟一整个周期（QUAL-1）。
            // 与「最后一次生效值」比较，夹紧后的二次赋值也不会多通知一次。
            guard clamped != committedRefreshInterval else { return }
            committedRefreshInterval = clamped
            defaults.set(clamped, forKey: Keys.refreshInterval)
            for observer in refreshIntervalObservers.values {
                observer(clamped)
            }
        }
    }

    public var showPercentInMenuBar: Bool {
        didSet {
            defaults.set(showPercentInMenuBar, forKey: Keys.menuBarPercent)
            onMenuBarDisplayChanged?()
        }
    }

    /// BL-019：桌面卡片样式（标准 / 极简）。界面直接观察此值，窗口尺寸随内容自动收放。
    public var cardStyle: WidgetCardStyle {
        didSet {
            guard cardStyle != oldValue else { return }
            defaults.set(cardStyle.rawValue, forKey: Keys.cardStyle)
        }
    }

    public var isWidgetVisible: Bool {
        didSet { defaults.set(isWidgetVisible, forKey: Keys.widgetVisible) }
    }

    public var enabledProviders: Set<ProviderID> {
        didSet {
            let ordered = ProviderID.allCases
                .filter { enabledProviders.contains($0) }
                .map(\.rawValue)
            defaults.set(ordered, forKey: Keys.enabledProviders)
        }
    }

    public func isProviderEnabled(_ id: ProviderID) -> Bool {
        enabledProviders.contains(id)
    }

    public func setProvider(_ id: ProviderID, enabled: Bool) {
        if enabled {
            enabledProviders.insert(id)
        } else {
            enabledProviders.remove(id)
        }
    }

    /// 应用的偏好域（与 `Resources/Info.plist` 的 `CFBundleIdentifier` 一致）。
    public nonisolated static let appDefaultsDomain = AppIdentity.defaultBundleIdentifier

    /// V-08：`--probe` 读取偏好的位置。从 `.app` 内运行时就是应用自己的偏好；直接运行 `swift build` 产出的裸二进制
    /// （没有 bundle ID）时，显式读取应用的偏好域，否则会落到以可执行文件名命名的空偏好域、误按默认服务探测。
    public nonisolated static func probeDefaults(bundleIdentifier: String? = Bundle.main.bundleIdentifier) -> UserDefaults {
        guard bundleIdentifier == nil, let appDefaults = UserDefaults(suiteName: appDefaultsDomain) else {
            return .standard
        }
        return appDefaults
    }

    /// Thread-safe read helper for headless `--probe` CLI execution. Until the user picks services themselves,
    /// `fallback` decides the default (all services when nil).
    public nonisolated static func loadPersistedEnabledProviders(
        defaults: UserDefaults = .standard,
        fallback: (() -> Set<ProviderID>)? = nil
    ) -> Set<ProviderID> {
        guard defaults.object(forKey: Keys.enabledProviders) != nil,
              let rawList = defaults.stringArray(forKey: Keys.enabledProviders)
        else {
            return fallback?() ?? Set(ProviderID.allCases)
        }
        return Set(rawList.compactMap(ProviderID.init(rawValue:)))
    }

    /// BL-007 default for a user who never picked services: only those whose CLI is installed on this Mac, so a new
    /// user sees no "not installed" errors. With none installed, all are on so the install hints show. Not persisted:
    /// a CLI installed later is picked up on the next launch, until the user chooses in the menu.
    public nonisolated static func installedProvidersDefault(
        isInstalled: (ProviderID) -> Bool = { CLIEnvironment.findExecutable(named: $0.cliName) != nil }
    ) -> Set<ProviderID> {
        let installed = Set(ProviderID.allCases.filter(isInstalled))
        return installed.isEmpty ? Set(ProviderID.allCases) : installed
    }

    public var onPinModeChanged: ((WidgetPinMode) -> Void)?
    public var onMenuBarDisplayChanged: (() -> Void)?

    @ObservationIgnored private var committedRefreshInterval = 0
    private var nextObserverID: UInt64 = 1
    private var refreshIntervalObservers: [UInt64: (Int) -> Void] = [:]

    @discardableResult
    public func addRefreshIntervalObserver(_ handler: @escaping (Int) -> Void) -> UInt64 {
        let id = nextObserverID
        nextObserverID &+= 1
        refreshIntervalObservers[id] = handler
        return id
    }

    public func removeRefreshIntervalObserver(_ id: UInt64) {
        refreshIntervalObservers.removeValue(forKey: id)
    }

    public init(defaults: UserDefaults = .standard, defaultEnabledProviders: (() -> Set<ProviderID>)? = nil) {
        self.defaults = defaults
        self.pinMode = WidgetPinMode(rawValue: defaults.string(forKey: Keys.pinMode) ?? "") ?? .desktop
        self.cardStyle = WidgetCardStyle(rawValue: defaults.string(forKey: Keys.cardStyle) ?? "") ?? .standard

        if defaults.object(forKey: Keys.refreshInterval) != nil {
            self.refreshIntervalMinutes = Self.clampRefreshInterval(defaults.integer(forKey: Keys.refreshInterval))
        } else {
            self.refreshIntervalMinutes = Self.defaultRefreshIntervalMinutes
        }

        if defaults.object(forKey: Keys.menuBarPercent) != nil {
            self.showPercentInMenuBar = defaults.bool(forKey: Keys.menuBarPercent)
        } else {
            self.showPercentInMenuBar = true
        }

        if defaults.object(forKey: Keys.widgetVisible) != nil {
            self.isWidgetVisible = defaults.bool(forKey: Keys.widgetVisible)
        } else {
            self.isWidgetVisible = true
        }

        self.enabledProviders = Self.loadPersistedEnabledProviders(defaults: defaults, fallback: defaultEnabledProviders)
        self.committedRefreshInterval = refreshIntervalMinutes
    }

    public static func clampRefreshInterval(_ minutes: Int) -> Int {
        min(max(minutes, minRefreshIntervalMinutes), maxRefreshIntervalMinutes)
    }

    // MARK: - Top-Anchor Window Coordinates

    public var savedTopAnchor: CGPoint? {
        guard defaults.bool(forKey: Keys.hasAnchor) else { return nil }
        let x = defaults.double(forKey: Keys.anchorX)
        let topY = defaults.double(forKey: Keys.anchorTopY)
        guard x.isFinite, topY.isFinite else { return nil }
        return CGPoint(x: x, y: topY)
    }

    public func saveTopAnchor(x: CGFloat, maxY: CGFloat) {
        guard x.isFinite, maxY.isFinite else { return }
        defaults.set(true, forKey: Keys.hasAnchor)
        defaults.set(Double(x), forKey: Keys.anchorX)
        defaults.set(Double(maxY), forKey: Keys.anchorTopY)
    }
}
