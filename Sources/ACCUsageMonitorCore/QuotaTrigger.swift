import Foundation

// MARK: - Countdown Trigger Policy & UI Copy (BL-034)

/// Whether a provider's 5-hour quota window can be started by sending a short message.
public enum CountdownTriggerEligibility: Equatable, Sendable {
    /// 5-hour quota is 100% full and untouched, and no blocking companion window is exhausted.
    case eligible
    /// Already counting down, not full, stale/errored, or missing a 5-hour window.
    case notNeeded
    /// 5-hour quota is 100% untouched, but the primary weekly quota is 0% (exhausted), so sending would fail.
    case blockedByExhaustedWindow
}

/// Progress of a short-message countdown trigger for a provider.
public enum CountdownTriggerPhase: Equatable, Sendable {
    /// Sending the short message through the official CLI.
    case triggering
    /// Message succeeded; waiting for the CLI/backend countdown to appear (up to the 5-minute rolling-reset window).
    case triggered(at: Date)
    /// Trigger failed or did not start a countdown after the settle window.
    case failed(ProviderError)

    public var isTriggering: Bool {
        if case .triggering = self { return true }
        return false
    }

    public var isTriggered: Bool {
        if case .triggered = self { return true }
        return false
    }

    public var failedError: ProviderError? {
        if case let .failed(error) = self { return error }
        return nil
    }
}

public enum QuotaTriggerPolicy {
    /// Primary display group (same rule as `MenuBarStripItem` and `WidgetView`).
    public static func primaryGroup(in snapshot: ProviderSnapshot?) -> QuotaGroup? {
        snapshot?.groups.first(where: { !$0.windows.isEmpty })
    }

    /// Primary 5-hour window in the provider's first non-empty group.
    public static func primaryFiveHourWindow(in snapshot: ProviderSnapshot?) -> QuotaWindow? {
        primaryGroup(in: snapshot)?.windows.first(where: \.isFiveHourWindow)
    }

    /// Evaluates whether a provider snapshot is eligible for a countdown trigger.
    /// Never eligible on stale snapshots (`error != nil`) or when the main weekly window is exhausted (`0%`).
    public static func eligibility(
        for snapshot: ProviderSnapshot?,
        error: ProviderError?
    ) -> CountdownTriggerEligibility {
        guard error == nil, let group = primaryGroup(in: snapshot) else { return .notNeeded }
        guard let fiveHour = group.windows.first(where: \.isFiveHourWindow),
              fiveHour.clampedFraction >= QuotaWindow.fullQuotaThreshold,
              fiveHour.resetState == .untouched
        else {
            return .notNeeded
        }
        if let weekly = group.windows.first(where: { !$0.isFiveHourWindow }),
           weekly.tier == .exhausted
        {
            return .blockedByExhaustedWindow
        }
        return .eligible
    }

    /// Right-side compact status label inside a full, untouched 5-hour tile (Standard Card).
    /// Nil at rest so the card appearance stays completely unchanged unless hovered or active.
    public static func standardTileRightLabel(
        eligibility: CountdownTriggerEligibility,
        phase: CountdownTriggerPhase?,
        supportsTrigger: Bool,
        isHovered: Bool,
        canRetryTriggered: Bool = false
    ) -> String? {
        switch phase {
        case .triggering:
            return "触发中…"
        case .triggered:
            guard eligibility == .eligible else { return nil }
            if canRetryTriggered && supportsTrigger && isHovered {
                return "触发计时"
            }
            return "已触发"
        case .failed:
            return eligibility == .eligible ? "触发失败" : nil
        case nil:
            guard eligibility == .eligible, supportsTrigger, isHovered else { return nil }
            return "触发计时"
        }
    }

    /// Extra tooltip line(s) appended to a 5-hour tile's help text.
    public static func tileHelpSuffix(
        eligibility: CountdownTriggerEligibility,
        phase: CountdownTriggerPhase?,
        supportsTrigger: Bool,
        canRetryTriggered: Bool = false
    ) -> String? {
        switch phase {
        case .triggering:
            return "正在发送极短消息以开启 5 小时倒计时…"
        case .triggered:
            guard eligibility == .eligible else { return nil }
            if canRetryTriggered && supportsTrigger {
                return "已发送触发消息，但仍未检测到倒计时；点击可重试触发计时"
            }
            return "已发送触发消息，倒计时将在几分钟内显示"
        case let .failed(error):
            guard eligibility == .eligible else { return nil }
            var lines = ["触发计时失败：\(error.userMessage)"]
            if let detail = error.diagnosticDetail, !detail.isEmpty {
                lines.append("详情：\(detail)")
            }
            if supportsTrigger {
                lines.append("点击重试触发计时")
            }
            return lines.joined(separator: "\n")
        case nil:
            switch eligibility {
            case .eligible:
                return supportsTrigger ? "点击发送极短消息，立即开启 5 小时倒计时" : nil
            case .blockedByExhaustedWindow:
                return "每周额度已用完，无法触发倒计时"
            case .notNeeded:
                return nil
            }
        }
    }

    /// Concise trigger status phrase appended to VoiceOver `accessibilityValue` on 5-hour tiles (UA-05).
    public static func accessibilityTriggerStatus(
        eligibility: CountdownTriggerEligibility,
        phase: CountdownTriggerPhase?,
        canRetryTriggered: Bool = false
    ) -> String? {
        switch phase {
        case .triggering:
            return "触发计时中"
        case .triggered:
            guard eligibility == .eligible else { return nil }
            return canRetryTriggered ? "已触发，未检测到倒计时" : "已触发，等待倒计时"
        case .failed:
            return eligibility == .eligible ? "触发计时失败" : nil
        case nil:
            return nil
        }
    }

    /// Suffix and interactivity for the provider's info row in the menu bar dropdown.
    public struct MenuRowPresentation: Equatable, Sendable {
        public let suffix: String
        public let isClickable: Bool
        public let toolTip: String
    }

    public static func menuBarRowPresentation(
        eligibility: CountdownTriggerEligibility,
        phase: CountdownTriggerPhase?,
        supportsTrigger: Bool,
        canRetryTriggered: Bool = false
    ) -> MenuRowPresentation? {
        switch phase {
        case .triggering:
            return MenuRowPresentation(
                suffix: "（触发计时中…）",
                isClickable: false,
                toolTip: "正在发送极短消息以开启 5 小时倒计时…"
            )
        case .triggered:
            guard eligibility == .eligible else { return nil }
            if canRetryTriggered && supportsTrigger {
                return MenuRowPresentation(
                    suffix: "（未检测到倒计时，点此重试）",
                    isClickable: true,
                    toolTip: "已发送触发消息，但仍未检测到倒计时；点击重试触发计时"
                )
            }
            return MenuRowPresentation(
                suffix: "（已触发，等待倒计时）",
                isClickable: false,
                toolTip: "已发送触发消息，倒计时将在几分钟内显示"
            )
        case let .failed(error):
            guard eligibility == .eligible, supportsTrigger else { return nil }
            var lines = ["触发计时失败：\(error.userMessage)"]
            if let detail = error.diagnosticDetail, !detail.isEmpty {
                lines.append("详情：\(detail)")
            }
            lines.append("点击重试触发计时")
            return MenuRowPresentation(
                suffix: "（触发失败，点此重试）",
                isClickable: true,
                toolTip: lines.joined(separator: "\n")
            )
        case nil:
            guard eligibility == .eligible, supportsTrigger else { return nil }
            return MenuRowPresentation(
                suffix: "（点此触发计时）",
                isClickable: true,
                toolTip: "5 小时额度已满且未开始倒计时，点击发送一条极短消息以开启倒计时"
            )
        }
    }
}

// MARK: - Environment Sleep / Display / Lock Activity Policy (BL-034)

/// Separates visual display activity (`clockTimer`, glass backdrop, hover) from background refresh activity.
/// When `autoTriggerCountdown` is enabled, display sleep and screen lock keep background polling and auto-trigger
/// alive (so a 24/7 Mac with display sleep still refreshes and starts untouched 5-hour windows), while true system
/// sleep (`willSleep`) and fast-user-switch session resign always pause. When disabled, behavior is unchanged.
public struct EnvironmentActivityPolicy: Equatable, Sendable {
    public var isSystemAsleep: Bool
    public var isDisplayAsleep: Bool
    public var isScreenLocked: Bool
    public var isSessionResigned: Bool

    public init(
        isSystemAsleep: Bool = false,
        isDisplayAsleep: Bool = false,
        isScreenLocked: Bool = false,
        isSessionResigned: Bool = false
    ) {
        self.isSystemAsleep = isSystemAsleep
        self.isDisplayAsleep = isDisplayAsleep
        self.isScreenLocked = isScreenLocked
        self.isSessionResigned = isSessionResigned
    }

    public var isDisplayInactive: Bool {
        isSystemAsleep || isDisplayAsleep || isScreenLocked || isSessionResigned
    }

    public func isRefreshInactive(autoTriggerCountdown: Bool) -> Bool {
        if autoTriggerCountdown {
            return isSystemAsleep || isSessionResigned
        }
        return isDisplayInactive
    }

    public func timerActivity(
        widgetVisible: Bool,
        showPercentInMenuBar: Bool,
        autoTriggerCountdown: Bool
    ) -> (clockActive: Bool, refreshActive: Bool) {
        let hasVisibleUI = widgetVisible || showPercentInMenuBar
        let clockActive = !isDisplayInactive && hasVisibleUI
        let refreshActive = !isRefreshInactive(autoTriggerCountdown: autoTriggerCountdown)
            && (hasVisibleUI || autoTriggerCountdown)
        return (clockActive, refreshActive)
    }
}
