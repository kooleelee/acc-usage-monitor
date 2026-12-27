import Foundation

// MARK: - Shared Menu Model (F-11)
//
// 菜单栏下拉菜单（NSMenu）与桌面小组件菜单（右键 / 悬停时「每周」右侧的「···」，SwiftUI）共用同一份条目清单，
// 两端只负责「怎么画」和「点了以后调用哪个处理函数」，条目、顺序、文案、勾选与可用状态都只在这里定义一次。
// 菜单栏顶部的状态行与各服务额度明细属于菜单栏专属信息区，不在共享清单内。

/// 共享菜单里可以被点击的动作。
public enum AppMenuAction: Hashable, Sendable {
    case refreshAll
    case toggleWidgetVisibility
    case toggleMenuBarPercent
    case toggleProvider(ProviderID)
    case toggleAllProviders
    case selectPinMode(WidgetPinMode)
    case selectCardStyle(WidgetCardStyle)
    case selectRefreshInterval(Int)
    case selectAutoTriggerCountdown(Bool)
    case quit
}

/// 共享菜单的一个条目。
public indirect enum AppMenuEntry: Equatable, Sendable {
    /// 可点击的条目。`isChecked == nil` 表示普通按钮，非 nil 表示带勾选标记的条目。
    case item(title: String, action: AppMenuAction, isEnabled: Bool, isChecked: Bool?)
    case submenu(title: String, entries: [AppMenuEntry])
    case separator

    public var title: String? {
        switch self {
        case let .item(title, _, _, _): return title
        case let .submenu(title, _): return title
        case .separator: return nil
        }
    }
}

public enum AppMenuModel {
    /// 生成两端共用的菜单条目。
    /// - Parameter isWidgetVisible: 桌面小组件当前是否可见（菜单栏端以窗口真实状态为准）。
    @MainActor
    public static func entries(store: UsageStore, isWidgetVisible: Bool) -> [AppMenuEntry] {
        let prefs = store.preferences

        let providerEntries: [AppMenuEntry] = store.providerOrder.map { id in
            .item(
                title: store.providerMenuTitle(id),
                action: .toggleProvider(id),
                isEnabled: true,
                isChecked: store.isProviderEnabled(id)
            )
        } + [
            .separator,
            .item(title: "全部开启", action: .toggleAllProviders, isEnabled: true, isChecked: store.areAllProvidersEnabled),
        ]

        let pinEntries: [AppMenuEntry] = WidgetPinMode.allCases.map { mode in
            .item(title: mode.title, action: .selectPinMode(mode), isEnabled: true, isChecked: prefs.pinMode == mode)
        }

        let cardStyleEntries: [AppMenuEntry] = WidgetCardStyle.allCases.map { style in
            .item(title: style.title, action: .selectCardStyle(style), isEnabled: true, isChecked: prefs.cardStyle == style)
        }

        let intervalEntries: [AppMenuEntry] = AppPreferences.refreshIntervalPresets.map { mins in
            .item(
                title: "每 \(mins) 分钟",
                action: .selectRefreshInterval(mins),
                isEnabled: true,
                isChecked: prefs.refreshIntervalMinutes == mins
            )
        }

        let triggerEntries: [AppMenuEntry] = [
            .item(
                title: "仅手动触发",
                action: .selectAutoTriggerCountdown(false),
                isEnabled: true,
                isChecked: !prefs.autoTriggerCountdown
            ),
            .item(
                title: "自动触发",
                action: .selectAutoTriggerCountdown(true),
                isEnabled: true,
                isChecked: prefs.autoTriggerCountdown
            ),
        ]

        return [
            refreshEntry(store: store),
            .separator,
            .item(
                title: isWidgetVisible ? "隐藏桌面小组件" : "显示桌面小组件",
                action: .toggleWidgetVisibility,
                isEnabled: true,
                isChecked: nil
            ),
            .item(
                title: prefs.showPercentInMenuBar ? "隐藏菜单栏额度" : "显示菜单栏额度",
                action: .toggleMenuBarPercent,
                isEnabled: true,
                isChecked: nil
            ),
            .separator,
            .submenu(title: "监控服务", entries: providerEntries),
            .submenu(title: "卡片样式", entries: cardStyleEntries),
            .submenu(title: "窗口层级", entries: pinEntries),
            .submenu(title: "自动刷新频率", entries: intervalEntries),
            .submenu(title: "满额触发计时", entries: triggerEntries),
            .separator,
            .item(title: "退出", action: .quit, isEnabled: true, isChecked: nil),
        ]
    }

    /// 「立即刷新」条目单独导出，菜单打开期间刷新状态变化时菜单栏端据此原地更新文案与可用状态。
    @MainActor
    public static func refreshEntry(store: UsageStore) -> AppMenuEntry {
        .item(
            title: store.isAnyRefreshing ? "正在刷新…" : "立即刷新",
            action: .refreshAll,
            isEnabled: !store.isAnyRefreshing && !store.enabledProviderOrder.isEmpty,
            isChecked: nil
        )
    }
}
