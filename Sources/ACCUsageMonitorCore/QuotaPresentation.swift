import Foundation

// MARK: - BL-019: Urgency-First Presentation Rules
//
// 小组件、极简卡片与菜单栏横条共用的「这个数字要不要提醒、提醒多重」判断，全部是纯函数，便于单测。
// 只看剩余百分比，不预测何时用完（BL-017 已取消：用量不均匀，预测不准）。

/// 一个额度窗口的提醒档位，越往后越需要注意。
public enum QuotaTier: Int, Comparable, Sendable, CaseIterable {
    /// ≥ 50%：不上色。
    case normal
    /// < 50%：留意，只有数字与进度线变黄。
    case notice
    /// < 30%：偏低，整格变黄。
    case low
    /// < 10%：告急，整格变红。
    case critical
    /// 0%：用完，整格变红并显示多久后恢复。
    case exhausted

    public static let noticeBelowPercent = 50
    public static let lowBelowPercent = 30
    public static let criticalBelowPercent = 10

    public init(remainingPercent: Int) {
        if remainingPercent <= 0 {
            self = .exhausted
        } else if remainingPercent < Self.criticalBelowPercent {
            self = .critical
        } else if remainingPercent < Self.lowBelowPercent {
            self = .low
        } else if remainingPercent < Self.noticeBelowPercent {
            self = .notice
        } else {
            self = .normal
        }
    }

    public static func < (lhs: QuotaTier, rhs: QuotaTier) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// 一个额度格子最终怎么画：只看它自己的剩余百分比；刷新失败时显示的旧数据一律变灰。
public enum QuotaCellStyle: Equatable, Sendable {
    case tier(QuotaTier)
    /// 最近一次刷新失败，显示的是旧数据：变灰 + 虚线。
    case stale

    public var tier: QuotaTier? {
        if case let .tier(tier) = self { return tier }
        return nil
    }
}

public extension QuotaWindow {
    var tier: QuotaTier { QuotaTier(remainingPercent: remainingPercent) }

    func cellStyle(isStale: Bool) -> QuotaCellStyle {
        isStale ? .stale : .tier(tier)
    }
}

/// 桌面卡片样式（BL-019）。
public enum WidgetCardStyle: String, CaseIterable, Codable, Sendable {
    case standard
    case mini

    public var title: String {
        switch self {
        case .standard: return "标准"
        case .mini: return "极简"
        }
    }
}

// MARK: - Menu Bar Strip Model

/// 菜单栏横条里一个服务的内容（图标由界面层按 `provider` 绘制）。
public struct MenuBarStripItem: Equatable, Sendable {
    public enum Cell: Equatable, Sendable {
        /// 百分比数字（不带 %）。
        case percent(Int, QuotaCellStyle)
        /// 已用完：显示多久后恢复（与标准卡片同一写法、精确到分钟，如 `2h28m`，`BL-024`）。
        case recovering(String?)
    }

    public enum Content: Equatable, Sendable {
        /// 5 小时 / 每周两格（缺失的一格为 nil）。
        case quotas(fiveHour: Cell?, weekly: Cell?)
        /// 没有任何数据且最近一次刷新失败。
        case failed
        /// 首次读取中。
        case loading
        /// 有快照但没有可显示的额度窗口。
        case unavailable
    }

    public let provider: ProviderID
    public let content: Content

    public init(provider: ProviderID, content: Content) {
        self.provider = provider
        self.content = content
    }
}

@MainActor
public extension UsageStore {
    /// 一个服务都没选时的统一说法（B20-WORDING）：菜单栏横条为空时显示它，菜单、状态行、小组件与悬停提示也都用它。
    /// 只在此定义一处（ARCH-20-01）。
    nonisolated static let noServiceSelectedText = "未选择服务"

    /// BL-019：菜单栏横条内容，按已启用服务顺序。停用的服务不出现（与停用即零请求语义一致）。
    var menuBarStripItems: [MenuBarStripItem] {
        let now = self.now
        return enabledProviderOrder.map { id in
            let st = state(for: id)
            guard let snapshot = st.snapshot else {
                if st.status.error != nil { return MenuBarStripItem(provider: id, content: .failed) }
                return MenuBarStripItem(provider: id, content: .loading)
            }
            // Match WidgetView and statusItemTooltip: pick the first non-empty group; when no window is displayable
            // and the latest refresh failed, show `.failed` rather than `.unavailable` (INV-STRIP-CONSISTENCY, SU-02).
            guard let group = snapshot.groups.first(where: { !$0.windows.isEmpty }) else {
                return MenuBarStripItem(provider: id, content: st.status.error != nil ? .failed : .unavailable)
            }
            let isStale = st.status.error != nil
            let fiveHour = group.windows.first(where: \.isFiveHourWindow)
            let weekly = group.windows.first(where: { !$0.isFiveHourWindow })
            func cell(_ window: QuotaWindow?) -> MenuBarStripItem.Cell? {
                guard let window else { return nil }
                let style = window.cellStyle(isStale: isStale)
                if style == .tier(.exhausted) {
                    return .recovering(QuotaFormatter.formatCompactCountdown(for: window.resetState, now: now))
                }
                return .percent(window.remainingPercent, style)
            }
            return MenuBarStripItem(provider: id, content: .quotas(fiveHour: cell(fiveHour), weekly: cell(weekly)))
        }
    }
}
