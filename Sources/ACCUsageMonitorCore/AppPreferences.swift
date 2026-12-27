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
        public static let pinMode = "accUsageMonitor.pinMode"
        public static let refreshInterval = "accUsageMonitor.refreshIntervalMinutes"
        public static let menuBarPercent = "accUsageMonitor.menuBarPercent"
        public static let widgetVisible = "accUsageMonitor.widgetVisible"
        public static let enabledProviders = "accUsageMonitor.enabledProviders"
        public static let anchorX = "accUsageMonitor.windowAnchorX"
        public static let anchorTopY = "accUsageMonitor.windowAnchorTopY"
        public static let hasAnchor = "accUsageMonitor.hasWindowAnchor"
        /// BL-019. A new key on purpose: the legacy `usageMonitor.displayMode` may still hold the removed "compact"
        /// (BL-021: that key is not migrated, so it no longer exists under the new app ID).
        public static let cardStyle = "accUsageMonitor.cardStyle"
        /// F-03 one-time cleanup marker (read by the executable's `LegacyLaunchAtLoginCleanup`). A new key on purpose:
        /// v1.5.2–v1.5.4 looked for the wrong program name yet still set the earlier `…legacyLaunchAtLoginCleaned`
        /// marker, so the fixed check runs once more under this key (a run that finds nothing is harmless). Not
        /// migrated from the old app ID for the same reason.
        public static let legacyLaunchAtLoginCleaned = "accUsageMonitor.legacyLaunchAtLoginCleanedV2"
        /// BL-021 marker: preferences were already migrated from the pre-rename app ID.
        public static let legacyPreferencesMigrated = "accUsageMonitor.legacyPreferencesMigrated"
        /// BL-034: whether to automatically send a minimal message when a 5-hour quota is 100% untouched.
        public static let autoTriggerCountdown = "accUsageMonitor.autoTriggerCountdown"
        /// BL-034: per-provider epoch timestamp of the latest countdown trigger attempt (30-min anti-loop cooldown).
        public static let lastTriggerTimestamps = "accUsageMonitor.lastTriggerTimestamps"
        /// BL-034 / SA-02: per-provider epoch timestamp of the latest *succeeded* countdown trigger (restores `.triggered`).
        public static let lastTriggerSuccessTimestamps = "accUsageMonitor.lastTriggerSuccessTimestamps"

        static let prefix = "accUsageMonitor."
        /// BL-021：改名前（v1.5.1 及更早）的偏好键前缀。
        static let legacyPrefix = "usageMonitor."
        /// BL-021：从旧应用 ID 搬运的键（白名单）。
        static let migratable = [
            pinMode, refreshInterval, menuBarPercent, widgetVisible, enabledProviders,
            anchorX, anchorTopY, hasAnchor, cardStyle,
        ]

        static func legacyKey(for key: String) -> String {
            legacyPrefix + key.dropFirst(prefix.count)
        }
    }

    /// BL-021：把改名前旧应用 ID（`AppIdentity.legacyBundleIdentifier`）偏好域里的设置搬到新偏好域。
    /// 只搬一次（以标记键为准，没有旧设置也记为已搬）；只搬白名单里的键、只在新键尚不存在时写入、只接受
    /// 字符串 / 数字 / 布尔 / 字符串数组；不删除旧数据。值的合法性仍由各属性读取时自行校验（枚举、刷新间隔夹取）。
    /// 返回搬运的键数。
    @discardableResult
    public nonisolated static func migrateLegacyPreferences(
        legacyValues: [String: Any]?,
        into defaults: UserDefaults = .standard
    ) -> Int {
        guard !defaults.bool(forKey: Keys.legacyPreferencesMigrated) else { return 0 }
        var copied = 0
        for key in Keys.migratable {
            let legacyKey = Keys.legacyKey(for: key)
            guard defaults.object(forKey: key) == nil, let value = legacyValues?[legacyKey] else { continue }
            guard value is String || value is NSNumber || value is [String] else { continue }
            defaults.set(value, forKey: key)
            copied += 1
        }
        defaults.set(true, forKey: Keys.legacyPreferencesMigrated)
        return copied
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

    /// BL-034: automatically trigger countdown via a short message when an enabled service's 5h quota is full & untouched.
    /// Off by default so the app stays zero-token unless the user opts in.
    public var autoTriggerCountdown: Bool {
        didSet {
            guard autoTriggerCountdown != oldValue else { return }
            defaults.set(autoTriggerCountdown, forKey: Keys.autoTriggerCountdown)
            for observer in autoTriggerObservers.values {
                observer(autoTriggerCountdown)
            }
        }
    }

    public func lastCountdownTriggerDate(for id: ProviderID) -> Date? {
        persistedProviderDate(forKey: Keys.lastTriggerTimestamps, id: id)
    }

    public func setLastCountdownTriggerDate(_ date: Date?, for id: ProviderID) {
        setPersistedProviderDate(date, forKey: Keys.lastTriggerTimestamps, id: id)
    }

    /// Timestamp of the latest *succeeded* countdown trigger, separate from attempt cooldown (`SA-02`).
    public func lastCountdownTriggerSuccessDate(for id: ProviderID) -> Date? {
        persistedProviderDate(forKey: Keys.lastTriggerSuccessTimestamps, id: id)
    }

    public func setLastCountdownTriggerSuccessDate(_ date: Date?, for id: ProviderID) {
        setPersistedProviderDate(date, forKey: Keys.lastTriggerSuccessTimestamps, id: id)
    }

    private func persistedProviderDate(forKey key: String, id: ProviderID) -> Date? {
        guard let dict = defaults.dictionary(forKey: key),
              let raw = dict[id.rawValue] as? NSNumber
        else { return nil }
        let epoch = raw.doubleValue
        guard Sanitizer.isValidEpoch(epoch) else { return nil }
        return Date(timeIntervalSince1970: epoch)
    }

    private func setPersistedProviderDate(_ date: Date?, forKey key: String, id: ProviderID) {
        var dict: [String: Double] = [:]
        if let existing = defaults.dictionary(forKey: key) {
            for (k, v) in existing {
                if let n = v as? NSNumber, Sanitizer.isValidEpoch(n.doubleValue) {
                    dict[k] = n.doubleValue
                }
            }
        }
        if let date, Sanitizer.isValidEpoch(date.timeIntervalSince1970) {
            dict[id.rawValue] = date.timeIntervalSince1970
        } else {
            dict.removeValue(forKey: id.rawValue)
        }
        if dict.isEmpty {
            defaults.removeObject(forKey: key)
        } else {
            defaults.set(dict, forKey: key)
        }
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
    /// `fallback` decides the default (all services when nil). Before first-launch preference migration completes
    /// (BL-021), pass `legacyValues` so `--probe` honors the user's pre-rename service selection read-only without
    /// writing preferences (BL-031 P1-04).
    public nonisolated static func loadPersistedEnabledProviders(
        defaults: UserDefaults = .standard,
        legacyValues: [String: Any]? = nil,
        fallback: (() -> Set<ProviderID>)? = nil
    ) -> Set<ProviderID> {
        if defaults.object(forKey: Keys.enabledProviders) != nil,
           let rawList = defaults.stringArray(forKey: Keys.enabledProviders)
        {
            return Set(rawList.compactMap(ProviderID.init(rawValue:)))
        }
        if !defaults.bool(forKey: Keys.legacyPreferencesMigrated),
           let rawList = legacyValues?[Keys.legacyKey(for: Keys.enabledProviders)] as? [String]
        {
            return Set(rawList.compactMap(ProviderID.init(rawValue:)))
        }
        return fallback?() ?? Set(ProviderID.allCases)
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
    private var autoTriggerObservers: [UInt64: (Bool) -> Void] = [:]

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

    @discardableResult
    public func addAutoTriggerCountdownObserver(_ handler: @escaping (Bool) -> Void) -> UInt64 {
        let id = nextObserverID
        nextObserverID &+= 1
        autoTriggerObservers[id] = handler
        return id
    }

    public func removeAutoTriggerCountdownObserver(_ id: UInt64) {
        autoTriggerObservers.removeValue(forKey: id)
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

        if defaults.object(forKey: Keys.autoTriggerCountdown) != nil {
            self.autoTriggerCountdown = defaults.bool(forKey: Keys.autoTriggerCountdown)
        } else {
            self.autoTriggerCountdown = false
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
