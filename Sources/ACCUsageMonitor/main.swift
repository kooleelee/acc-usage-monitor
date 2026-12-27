import AppKit
import SwiftUI
import CoreGraphics
import Darwin
import ACCUsageMonitorCore

private let appBundleID = Sanitizer.validatedBundleIdentifier()
private let revealNotificationName = Notification.Name("\(appBundleID).revealWidget")

// MARK: - Single-Instance Guard (Atomic Kernel flock with O_CLOEXEC, R4-12)

@MainActor
private enum SingleInstanceGuard {
    private static var lockFD: Int32 = -1

    static func acquireOrNotifyExisting() -> Bool {
        if let acquired = tryAcquireFlock() {
            if !acquired {
                notifyExistingInstance()
            }
            return acquired
        }
        // Fallback when Application Support is unavailable: deterministic lowest-PID arbitration avoids mutual termination.
        let myPID = ProcessInfo.processInfo.processIdentifier
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: appBundleID)
        let hasOlderPeer = running.contains { $0.processIdentifier != myPID && $0.processIdentifier < myPID }
        if hasOlderPeer {
            notifyExistingInstance()
            return false
        }
        return true
    }

    private static func tryAcquireFlock() -> Bool? {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let dir = appSupport.appendingPathComponent(appBundleID, isDirectory: true)
        var dirFD = Darwin.open(dir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if dirFD < 0 && errno == ENOENT {
            try? FileManager.default.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            dirFD = Darwin.open(dir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard dirFD >= 0 else { return nil }
        defer { Darwin.close(dirFD) }

        var st = stat()
        guard fstat(dirFD, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR,
              st.st_uid == getuid(),
              (st.st_mode & (S_IWGRP | S_IWOTH)) == 0
        else {
            return nil
        }

        // Atomic BSD flock via O_EXLOCK|O_NONBLOCK + O_CLOEXEC so child CLI processes never inherit the lock fd (R4-12).
        let fd = Darwin.openat(
            dirFD,
            ".instance.lock",
            O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_EXLOCK | O_NONBLOCK,
            0o600
        )
        if fd >= 0 {
            lockFD = fd
            return true
        }
        if errno == EWOULDBLOCK || errno == EAGAIN {
            return false
        }
        return nil
    }

    private static func notifyExistingInstance() {
        DistributedNotificationCenter.default().postNotificationName(
            revealNotificationName,
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
    }
}

// MARK: - AppDelegate

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var preferences: AppPreferences!
    private var store: UsageStore!
    private var uiState: WidgetUIState!
    private var widgetWindow: DesktopWidgetWindow?
    private var statusItem: NSStatusItem?
    private var statusMenu: NSMenu?
    private var isStatusMenuOpen = false
    private var statusMenuHeaderItem: NSMenuItem?
    private var statusMenuRefreshItem: NSMenuItem?
    private var statusMenuInfoItems: [NSMenuItem] = []
    /// BL-021: the app's own mark (same three arcs + spark as the app icon) instead of a generic system gauge.
    private let statusBarIcon: NSImage? = AppMark.menuBarImage
    private let statusBarFont = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
    private var lastStatusBarState: (Bool, [MenuBarStripItem])?
    private var systemObservers: [NSObjectProtocol] = []

    // Orthogonal environment activity state (R3-07, BL-034): display sleep/lock pauses UI clock & backdrop while
    // keeping background refresh + auto-trigger alive when `autoTriggerCountdown` is enabled.
    private var activityPolicy = EnvironmentActivityPolicy()
    private var wasDisplayInactive = false
    private var wasRefreshInactive = false

    private static let refreshSpinPeriodSeconds: TimeInterval = RefreshSpinTiming.periodSeconds

    private var lastRevealTimestamp: Date = .distantPast
    private var wakeRefreshTask: Task<Void, Never>?
    private var pendingWakeRetryProviders: Set<ProviderID> = []
    private var perProviderWakeRetryTasks: [ProviderID: Task<Void, Never>] = [:]
    private var manualRefreshProviders: Set<ProviderID> = []
    private var refreshSpinStopTask: Task<Void, Never>?
    private var copiedLoginTask: Task<Void, Never>?

    private var isDisplayInactive: Bool {
        activityPolicy.isDisplayInactive
    }

    private var isRefreshInactive: Bool {
        activityPolicy.isRefreshInactive(autoTriggerCountdown: preferences?.autoTriggerCountdown ?? false)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard SingleInstanceGuard.acquireOrNotifyExisting() else {
            NSApp.terminate(nil)
            return
        }

        NSApp.setActivationPolicy(.accessory)
        // BL-021: bring settings over from the pre-rename app ID before anything reads them.
        AppPreferences.migrateLegacyPreferences(
            legacyValues: UserDefaults.standard.persistentDomain(forName: AppIdentity.legacyBundleIdentifier)
        )
        LegacyLaunchAtLoginCleanup.runOnce()

        preferences = AppPreferences(defaultEnabledProviders: { AppPreferences.installedProvidersDefault() })
        // Sample first-launch state BEFORE constructing DesktopWidgetWindow (init writes default anchor, R3-23).
        let isFirstLaunch = (preferences.savedTopAnchor == nil)

        store = UsageStore(preferences: preferences, autoStartTimers: false)
        uiState = WidgetUIState()

        let rootView = WidgetView(
            store: store,
            uiState: uiState,
            onRefreshAll: { [weak self] in
                self?.handleRefresh()
            },
            onRefreshProvider: { [weak self] id in
                self?.handleRefreshProvider(id)
            },
            onSetAllProvidersEnabled: { [weak self] enabled in
                self?.setAllProvidersEnabled(enabled)
            },
            onMenuAction: { [weak self] action in
                self?.performMenuAction(action)
            },
            onCopyLoginCommand: { [weak self] id, command in
                self?.copyLoginCommandToPasteboard(for: id, command: command)
            },
            onSignIn: { [weak self] id in
                self?.handleSignIn(id)
            },
            onTriggerCountdown: { [weak self] id in
                self?.handleTriggerCountdown(id)
            },
            onContentSizeChanged: { [weak self] size in
                DispatchQueue.main.async {
                    self?.widgetWindow?.updateContentSize(size)
                }
            }
        )

        widgetWindow = DesktopWidgetWindow(
            rootView: rootView,
            preferences: preferences,
            uiState: uiState
        )

        // BL-007: the widget's own "监控服务" menus re-check installed CLIs as they open, like the menu bar's.
        widgetWindow?.onPointerDown = { [weak self] in
            self?.store.refreshInstalledProviders()
        }

        preferences.onPinModeChanged = { [weak self] mode in
            self?.widgetWindow?.applyPinMode(mode)
        }
        preferences.onMenuBarDisplayChanged = { [weak self] in
            self?.updateStatusItemAppearance(force: true)
            self?.reconcileTimerLifecycle(refreshIfStale: true)
        }
        store.onStatusSummaryChanged = { [weak self] in
            guard let self else { return }
            self.syncRefreshSpinState()
            self.updateStatusItemAppearance()
            self.updateOpenStatusMenuIfNeeded()
        }
        // BL-024 / B19-CLOCK: redraw the strip (only when its text changed) and the tooltip on every clock tick, so the
        // menu bar countdown and「X分钟前」match the widget instead of lagging up to one refresh interval.
        store.onClockTick = { [weak self] in
            self?.updateStatusItemAppearance()
        }
        store.onSignInFailed = { [weak self] id in
            // 展开原因条：里面有「登录」和「复制登录命令」两个后备（没有旧数据时本来就显示）。
            self?.uiState.expandedErrorProviderID = id
        }
        store.onProviderRefreshCompleted = { [weak self] id, error in
            self?.handleProviderRefreshCompleted(id: id, error: error)
        }

        setupStatusItem()
        setupLifecycleObservers()

        widgetWindow?.applyVisibility(
            preferences.isWidgetVisible,
            revealTemporarily: preferences.isWidgetVisible && isFirstLaunch
        )
        reconcileTimerLifecycle(refreshIfStale: false)

        if preferences.isWidgetVisible || preferences.showPercentInMenuBar || preferences.autoTriggerCountdown {
            store.refreshAll(force: true)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        setWidgetVisible(true, revealTemporarily: true)
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        wakeRefreshTask?.cancel()
        cancelAllWakeRetries()
        refreshSpinStopTask?.cancel()
        copiedLoginTask?.cancel()
        for obs in systemObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            DistributedNotificationCenter.default().removeObserver(obs)
        }
        systemObservers.removeAll()
        store?.shutdown()
    }

    // MARK: - Unified Timer & Environment Lifecycle (R3-07, R4-10, R4-11)

    private func cancelAllWakeRetries() {
        pendingWakeRetryProviders.removeAll()
        for task in perProviderWakeRetryTasks.values {
            task.cancel()
        }
        perProviderWakeRetryTasks.removeAll()
    }

    /// Reconciles edge-triggered sleep/lock flags against live macOS CoreGraphics truth (R4-10).
    /// ONLY invoked on positive wake/unlock notifications and explicit user actions—never inside enter-sleep callbacks.
    private func reconcileEnvironmentFromSystemTruth() {
        if let dict = CGSessionCopyCurrentDictionary() as? [String: Any] {
            let locked = (dict["CGSSessionScreenIsLocked"] as? Bool)
                ?? ((dict["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue ?? false)
            activityPolicy.isScreenLocked = locked

            if let onConsole = (dict[kCGSessionOnConsoleKey as String] as? Bool)
                ?? (dict[kCGSessionOnConsoleKey as String] as? NSNumber)?.boolValue
            {
                activityPolicy.isSessionResigned = !onConsole
            }
        }

        var activeDisplays = [CGDirectDisplayID](repeating: 0, count: 16)
        var displayCount: UInt32 = 0
        if CGGetActiveDisplayList(UInt32(activeDisplays.count), &activeDisplays, &displayCount) == .success,
           displayCount > 0
        {
            let anyDisplayAwake = activeDisplays.prefix(Int(displayCount)).contains { CGDisplayIsAsleep($0) == 0 }
            if anyDisplayAwake {
                activityPolicy.isDisplayAsleep = false
            }
        } else if CGDisplayIsAsleep(CGMainDisplayID()) == 0 {
            activityPolicy.isDisplayAsleep = false
        }

        if !activityPolicy.isScreenLocked && !activityPolicy.isSessionResigned && !activityPolicy.isDisplayAsleep {
            activityPolicy.isSystemAsleep = false
        }
        handleEnvironmentStateChanged()
    }

    private func reconcileTimerLifecycle(refreshIfStale: Bool) {
        let activity = activityPolicy.timerActivity(
            widgetVisible: preferences.isWidgetVisible,
            showPercentInMenuBar: preferences.showPercentInMenuBar,
            autoTriggerCountdown: preferences.autoTriggerCountdown
        )
        store.updateTimerLifecycle(
            clockActive: activity.clockActive,
            refreshActive: activity.refreshActive,
            refreshIfStale: refreshIfStale
        )
    }

    private func handleEnvironmentStateChanged() {
        let nowDisplayInactive = isDisplayInactive
        let nowRefreshInactive = isRefreshInactive

        if nowDisplayInactive && !wasDisplayInactive {
            wasDisplayInactive = true
            uiState.isHovering = false
            uiState.hoveredTriggerProviderID = nil
            widgetWindow?.setBackdropActive(false)
        } else if !nowDisplayInactive && wasDisplayInactive {
            wasDisplayInactive = false
            widgetWindow?.setBackdropActive(true)
            store.refreshClockNow()
            updateStatusItemAppearance(force: true)
        }

        if nowRefreshInactive && !wasRefreshInactive {
            wasRefreshInactive = true
            wakeRefreshTask?.cancel()
            cancelAllWakeRetries()
            manualRefreshProviders.removeAll()
            refreshSpinStopTask?.cancel()
            refreshSpinStopTask = nil
            uiState.isRefreshIconSpinning = false
            uiState.refreshSpinStartedAt = nil
            uiState.refreshSpinEndDate = nil
            store.cancelInFlightRefreshes()
            reconcileTimerLifecycle(refreshIfStale: false)
        } else if !nowRefreshInactive && wasRefreshInactive {
            wasRefreshInactive = false
            scheduleDebouncedWakeResume()
        } else {
            reconcileTimerLifecycle(refreshIfStale: false)
        }
    }

    private func setWidgetVisible(_ visible: Bool, revealTemporarily: Bool = false) {
        if visible {
            reconcileEnvironmentFromSystemTruth()
        }
        preferences.isWidgetVisible = visible
        widgetWindow?.applyVisibility(visible, revealTemporarily: revealTemporarily)
        reconcileTimerLifecycle(refreshIfStale: visible)
    }

    // MARK: - Power, Lock, Session & Single-Instance Reveal Observers (R3-07)

    private func setupLifecycleObservers() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        let distCenter = DistributedNotificationCenter.default()

        systemObservers.append(
            wsCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.activityPolicy.isSystemAsleep = true
                    self?.handleEnvironmentStateChanged()
                }
            }
        )
        systemObservers.append(
            wsCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.activityPolicy.isSystemAsleep = false
                    self?.reconcileEnvironmentFromSystemTruth()
                }
            }
        )
        systemObservers.append(
            wsCenter.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.activityPolicy.isDisplayAsleep = true
                    self?.handleEnvironmentStateChanged()
                }
            }
        )
        systemObservers.append(
            wsCenter.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.activityPolicy.isDisplayAsleep = false
                    self?.reconcileEnvironmentFromSystemTruth()
                }
            }
        )
        systemObservers.append(
            wsCenter.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.activityPolicy.isSessionResigned = true
                    self?.handleEnvironmentStateChanged()
                }
            }
        )
        systemObservers.append(
            wsCenter.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.activityPolicy.isSessionResigned = false
                    self?.reconcileEnvironmentFromSystemTruth()
                }
            }
        )
        systemObservers.append(
            distCenter.addObserver(forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.activityPolicy.isScreenLocked = true
                    self?.handleEnvironmentStateChanged()
                }
            }
        )
        systemObservers.append(
            distCenter.addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.activityPolicy.isScreenLocked = false
                    self?.reconcileEnvironmentFromSystemTruth()
                }
            }
        )

        systemObservers.append(
            distCenter.addObserver(forName: revealNotificationName, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    let now = Date()
                    guard now.timeIntervalSince(self.lastRevealTimestamp) >= 2.0 else { return }
                    self.lastRevealTimestamp = now
                    self.reconcileEnvironmentFromSystemTruth()
                    self.setWidgetVisible(true, revealTemporarily: true)
                }
            }
        )
    }

    private func scheduleDebouncedWakeResume() {
        widgetWindow?.setBackdropActive(!isDisplayInactive)
        store.refreshClockNow()
        updateStatusItemAppearance(force: true)
        reconcileTimerLifecycle(refreshIfStale: false)
        wakeRefreshTask?.cancel()
        cancelAllWakeRetries()
        wakeRefreshTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            guard let self, !Task.isCancelled, !self.isRefreshInactive else { return }
            // Trigger stale refresh first, then arm one-shot retry only for enabled providers actually refreshing (R4-11).
            self.reconcileTimerLifecycle(refreshIfStale: true)
            self.pendingWakeRetryProviders = Set(
                self.store.enabledProviderOrder.filter { self.store.state(for: $0).isRefreshing }
            )
        }
    }

    private func handleProviderRefreshCompleted(id: ProviderID, error: ProviderError?) {
        let wasManualRefresh = manualRefreshProviders.remove(id) != nil

        // Clear expanded error state once provider recovers (REG-UX-3).
        if error == nil {
            if uiState.expandedErrorProviderID == id {
                uiState.expandedErrorProviderID = nil
            }
        } else if wasManualRefresh,
                  store.isProviderEnabled(id),
                  store.state(for: id).snapshot != nil,
                  uiState.expandedErrorProviderID == nil
        {
            // Surface cached-provider failure immediately after an explicit manual refresh so the user sees what failed.
            uiState.expandedErrorProviderID = id
        }

        guard store.isProviderEnabled(id), pendingWakeRetryProviders.remove(id) != nil else { return }
        guard let error,
              (error.kind == .networkFailure || error.kind == .timeout),
              !isRefreshInactive
        else {
            return
        }
        perProviderWakeRetryTasks[id]?.cancel()
        perProviderWakeRetryTasks[id] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(5.5))
            guard let self,
                  !Task.isCancelled,
                  !self.isRefreshInactive,
                  (self.preferences.isWidgetVisible || self.preferences.showPercentInMenuBar || self.preferences.autoTriggerCountdown)
            else { return }
            self.perProviderWakeRetryTasks[id] = nil
            self.store.refreshProvider(id, force: false)
        }
    }

    // MARK: - Status Bar

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        updateStatusItemAppearance(force: true)

        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        statusMenu = menu
        statusItem?.menu = menu
    }

    private func updateStatusItemAppearance(force: Bool = false) {
        guard let button = statusItem?.button else { return }
        let showPercent = preferences.showPercentInMenuBar
        let items = store.menuBarStripItems

        // The tooltip / VoiceOver label also carry the refresh status and error text, which the strip key does not
        // cover: update them on every call (cheap string compare) so they never stick at「刷新中…」(ARCH-B19-01).
        let tooltip = statusItemTooltip
        if force || button.toolTip != tooltip {
            button.toolTip = tooltip
            button.setAccessibilityLabel(tooltip)
        }

        if !force, let last = lastStatusBarState, last.0 == showPercent, last.1 == items {
            return
        }
        lastStatusBarState = (showPercent, items)

        if showPercent && !items.isEmpty {
            // BL-019: provider marks + 5小时/每周 numbers coloured by tier replace the text summary.
            button.image = nil
            button.imagePosition = .noImage
            button.attributedTitle = MenuBarStripRenderer.attributedString(for: items)
        } else if showPercent {
            // No service selected: the strip is empty, so say so in the shared wording (B20-WORDING).
            button.image = statusBarIcon
            button.imagePosition = statusBarIcon != nil ? .imageLeading : .noImage
            button.attributedTitle = NSAttributedString(
                string: (statusBarIcon != nil ? " " : "") + UsageStore.noServiceSelectedText,
                attributes: [.font: statusBarFont]
            )
        } else if statusBarIcon != nil {
            button.image = statusBarIcon
            button.imagePosition = .imageOnly
            button.attributedTitle = NSAttributedString()
            button.title = ""
        } else {
            button.image = nil
            button.imagePosition = .noImage
            button.attributedTitle = NSAttributedString()
            button.title = "用量"
        }
        button.sizeToFit()
        button.needsLayout = true
        button.needsDisplay = true
    }

    /// 菜单栏悬停说明：每个服务一行，写全服务名与两个额度（横条里只有图标和数字）。
    private var statusItemTooltip: String {
        let enabled = store.enabledProviderOrder
        guard !enabled.isEmpty else { return "ACC 用量监测：\(UsageStore.noServiceSelectedText)" }
        let lines = enabled.map { id -> String in
            let st = store.state(for: id)
            guard let group = st.snapshot?.groups.first(where: { !$0.windows.isEmpty }) else {
                // `err.menuSummary` already includes the provider name (C-07, SU-01).
                if let err = st.status.error { return err.menuSummary }
                return "\(id.displayName)：读取中…"
            }
            let parts = group.windows.prefix(2).map { "\($0.shortLabel) \($0.remainingPercent)%" }.joined(separator: " · ")
            let suffix: String
            if st.status.error != nil {
                suffix = "（刷新失败，旧数据）"
            } else if let triggerPhase = store.triggerPhases[id] {
                switch triggerPhase {
                case .triggering: suffix = "（触发计时中…）"
                case .triggered:
                    suffix = store.isTriggeredOverdue(id) ? "（未检测到倒计时）" : "（已触发，等待倒计时）"
                case .failed: suffix = "（触发计时失败）"
                }
            } else {
                suffix = ""
            }
            return "\(id.displayName)  \(parts)\(suffix)"
        }
        return (["ACC 用量监测 · \(store.headerStatusText)"] + lines).joined(separator: "\n")
    }

    private func syncRefreshSpinState() {
        if store.isAnyRefreshing {
            refreshSpinStopTask?.cancel()
            refreshSpinStopTask = nil
            uiState.refreshSpinEndDate = nil
            if !uiState.isRefreshIconSpinning || uiState.refreshSpinStartedAt == nil {
                uiState.refreshSpinStartedAt = Date()
                uiState.isRefreshIconSpinning = true
            }
        } else if uiState.isRefreshIconSpinning {
            guard uiState.refreshSpinEndDate == nil else { return }
            let start = uiState.refreshSpinStartedAt ?? Date()
            let elapsed = max(0, Date().timeIntervalSince(start))
            let completedRevs = max(1.0, ceil(elapsed / Self.refreshSpinPeriodSeconds))
            let endDate = start.addingTimeInterval(completedRevs * Self.refreshSpinPeriodSeconds)
            uiState.refreshSpinEndDate = endDate

            refreshSpinStopTask?.cancel()
            refreshSpinStopTask = Task { @MainActor [weak self] in
                let wait = max(0, endDate.timeIntervalSinceNow)
                if wait > 0 {
                    try? await Task.sleep(for: .seconds(wait))
                }
                guard let self, !Task.isCancelled, !self.store.isAnyRefreshing else { return }
                self.uiState.isRefreshIconSpinning = false
                self.uiState.refreshSpinStartedAt = nil
                self.uiState.refreshSpinEndDate = nil
                self.refreshSpinStopTask = nil
            }
        }
    }

    // MARK: - Dynamic Menu Bar Menu

    func menuWillOpen(_ menu: NSMenu) {
        if menu === statusMenu {
            isStatusMenuOpen = true
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        if menu === statusMenu {
            isStatusMenuOpen = false
            statusMenuHeaderItem = nil
            statusMenuRefreshItem = nil
            statusMenuInfoItems.removeAll()
        }
    }

    private func buildStatusMenuInfoItems() -> [NSMenuItem] {
        var items: [NSMenuItem] = []
        if store.enabledProviderOrder.isEmpty {
            let emptyItem = NSMenuItem(title: "  \(UsageStore.noServiceSelectedText)（可在下方「监控服务」勾选）", action: nil, keyEquivalent: "")
            emptyItem.isEnabled = false
            items.append(emptyItem)
        } else {
            for id in store.enabledProviderOrder {
                let st = store.state(for: id)
                if let snap = st.snapshot {
                    let nonEmptyGroups = snap.groups.filter { !$0.windows.isEmpty }
                    let primaryGroupID = nonEmptyGroups.first?.id
                    let triggerPresentation = QuotaTriggerPolicy.menuBarRowPresentation(
                        eligibility: store.triggerEligibility(for: id),
                        phase: store.triggerPhases[id],
                        supportsTrigger: store.supportsCountdownTrigger(id),
                        canRetryTriggered: store.isTriggeredOverdue(id)
                    )
                    for group in nonEmptyGroups {
                        let parts = group.windows.map { "\($0.shortLabel) \($0.remainingPercent)%" }.joined(separator: " · ")
                        let label = nonEmptyGroups.count > 1 ? group.title : id.displayName
                        if group.id == primaryGroupID, let presentation = triggerPresentation {
                            let item = NSMenuItem(
                                title: "  \(label)：\(parts)\(presentation.suffix)",
                                action: presentation.isClickable ? #selector(triggerCountdownFromMenu(_:)) : nil,
                                keyEquivalent: ""
                            )
                            item.toolTip = presentation.toolTip
                            if presentation.isClickable {
                                item.target = self
                                item.representedObject = id.rawValue
                                item.isEnabled = true
                            } else {
                                item.isEnabled = false
                            }
                            items.append(item)
                        } else {
                            let item = NSMenuItem(title: "  \(label)：\(parts)", action: nil, keyEquivalent: "")
                            item.isEnabled = false
                            items.append(item)
                        }
                    }
                }
                if let err = st.status.error {
                    if store.canSignIn(id, for: err) {
                        // BL-033：登录失效时这一行可以点，直接打开浏览器登录。
                        let waiting = store.signInPhases[id] == .waiting
                        let title = "  ⚠ \(err.loginStateTitle)，\(waiting ? "正在等待浏览器登录…" : "点此登录")"
                        let signInItem = NSMenuItem(title: title, action: #selector(signInFromMenu(_:)), keyEquivalent: "")
                        signInItem.target = self
                        signInItem.representedObject = id.rawValue
                        signInItem.toolTip = err.signInHelp(phase: store.signInPhases[id])
                        items.append(signInItem)
                        continue
                    }
                    let errItem = NSMenuItem(title: "  ⚠ \(err.menuSummary)", action: nil, keyEquivalent: "")
                    if err.menuSummary != err.messageWithProviderName {
                        errItem.toolTip = err.messageWithProviderName
                    }
                    errItem.isEnabled = false
                    items.append(errItem)
                }
            }
        }
        return items
    }

    private func updateOpenStatusMenuIfNeeded() {
        guard isStatusMenuOpen, let menu = statusMenu else { return }
        store.refreshClockNow()
        statusMenuHeaderItem?.title = "ACC 用量监测 · \(store.headerStatusText)"
        if let refreshItem = statusMenuRefreshItem,
           case let .item(title, _, isEnabled, _) = AppMenuModel.refreshEntry(store: store) {
            refreshItem.title = title
            refreshItem.isEnabled = isEnabled
        }

        for old in statusMenuInfoItems {
            if menu.index(of: old) != -1 {
                menu.removeItem(old)
            }
        }
        let newInfo = buildStatusMenuInfoItems()
        let insertBase: Int
        if let headerItem = statusMenuHeaderItem {
            let idx = menu.index(of: headerItem)
            insertBase = idx >= 0 ? idx + 1 : 0
        } else {
            insertBase = 0
        }
        for (offset, item) in newInfo.enumerated() {
            menu.insertItem(item, at: insertBase + offset)
        }
        statusMenuInfoItems = newInfo
        menu.update()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === statusMenu else { return }
        reconcileEnvironmentFromSystemTruth()
        store.refreshClockNow()
        store.refreshInstalledProviders()
        store.refreshOverdueTriggeredProviders()
        updateStatusItemAppearance(force: true)

        menu.removeAllItems()

        let header = NSMenuItem(title: "ACC 用量监测 · \(store.headerStatusText)", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        statusMenuHeaderItem = header

        let infoItems = buildStatusMenuInfoItems()
        for item in infoItems {
            menu.addItem(item)
        }
        statusMenuInfoItems = infoItems

        menu.addItem(.separator())

        let entries = AppMenuModel.entries(store: store, isWidgetVisible: widgetWindow?.isVisible == true)
        statusMenuRefreshItem = nil
        addSharedMenuEntries(entries, to: menu)
    }

    /// 把共享菜单清单（F-11，与小组件菜单同源）画成 NSMenu 条目。
    private func addSharedMenuEntries(_ entries: [AppMenuEntry], to menu: NSMenu) {
        for entry in entries {
            switch entry {
            case .separator:
                menu.addItem(.separator())
            case let .submenu(title, children):
                let submenu = NSMenu()
                submenu.autoenablesItems = false
                addSharedMenuEntries(children, to: submenu)
                let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                parent.submenu = submenu
                menu.addItem(parent)
            case let .item(title, action, isEnabled, isChecked):
                let item = NSMenuItem(title: title, action: #selector(handleSharedMenuItem(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = SharedMenuActionBox(action)
                item.isEnabled = isEnabled
                if let isChecked {
                    item.state = isChecked ? .on : .off
                }
                menu.addItem(item)
                if action == .refreshAll {
                    statusMenuRefreshItem = item
                }
            }
        }
    }

    @objc private func handleSharedMenuItem(_ sender: NSMenuItem) {
        guard let box = sender.representedObject as? SharedMenuActionBox else { return }
        performMenuAction(box.action)
    }

    /// 两端菜单的统一动作入口。
    private func performMenuAction(_ action: AppMenuAction) {
        switch action {
        case .refreshAll:
            handleRefresh()
        case .toggleWidgetVisibility:
            handleToggleVisibility()
        case .toggleMenuBarPercent:
            preferences.showPercentInMenuBar.toggle()
        case let .toggleProvider(id):
            setProviderEnabled(id, enabled: !store.isProviderEnabled(id))
        case .toggleAllProviders:
            setAllProvidersEnabled(!store.areAllProvidersEnabled)
        case let .selectPinMode(mode):
            preferences.pinMode = mode
        case let .selectCardStyle(style):
            uiState.expandedErrorProviderID = nil
            uiState.hoveredTriggerProviderID = nil
            preferences.cardStyle = style
        case let .selectRefreshInterval(mins):
            guard AppPreferences.refreshIntervalPresets.contains(mins) else { return }
            preferences.refreshIntervalMinutes = mins
        case let .selectAutoTriggerCountdown(enabled):
            if enabled {
                reconcileEnvironmentFromSystemTruth()
            }
            preferences.autoTriggerCountdown = enabled
            handleEnvironmentStateChanged()
            reconcileTimerLifecycle(refreshIfStale: enabled)
            if enabled {
                store.evaluateAutoTriggerNow()
            }
        case .quit:
            NSApp.terminate(nil)
        }
    }

    // MARK: - Actions

    private func handleRefresh() {
        reconcileEnvironmentFromSystemTruth()
        wakeRefreshTask?.cancel()
        cancelAllWakeRetries()
        uiState.expandedErrorProviderID = nil
        store.refreshAll(force: false, isManual: true)
        syncRefreshSpinState()
        manualRefreshProviders.formUnion(
            store.enabledProviderOrder.filter { store.state(for: $0).isRefreshing }
        )
    }

    private func handleRefreshProvider(_ id: ProviderID) {
        reconcileEnvironmentFromSystemTruth()
        pendingWakeRetryProviders.remove(id)
        perProviderWakeRetryTasks.removeValue(forKey: id)?.cancel()
        store.refreshProvider(id, force: false, isManual: true)
        syncRefreshSpinState()
        if store.state(for: id).isRefreshing {
            manualRefreshProviders.insert(id)
        }
    }

    private func handleSignIn(_ id: ProviderID) {
        reconcileEnvironmentFromSystemTruth()
        pendingWakeRetryProviders.remove(id)
        perProviderWakeRetryTasks.removeValue(forKey: id)?.cancel()
        if uiState.expandedErrorProviderID == id {
            uiState.expandedErrorProviderID = nil
        }
        store.signIn(id)
    }

    @objc private func signInFromMenu(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let id = ProviderID(rawValue: raw) else { return }
        handleSignIn(id)
    }

    private func handleTriggerCountdown(_ id: ProviderID) {
        reconcileEnvironmentFromSystemTruth()
        pendingWakeRetryProviders.remove(id)
        perProviderWakeRetryTasks.removeValue(forKey: id)?.cancel()
        store.triggerCountdown(id, isManual: true)
    }

    @objc private func triggerCountdownFromMenu(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let id = ProviderID(rawValue: raw) else { return }
        handleTriggerCountdown(id)
    }

    private func copyLoginCommandToPasteboard(for id: ProviderID, command: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)
        uiState.copiedLoginProviderID = id
        copiedLoginTask?.cancel()
        copiedLoginTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.0))
            guard !Task.isCancelled else { return }
            if self?.uiState.copiedLoginProviderID == id {
                self?.uiState.copiedLoginProviderID = nil
            }
        }
    }

    private func handleToggleVisibility() {
        setWidgetVisible(!(widgetWindow?.isVisible ?? false), revealTemporarily: true)
    }

    private func setProviderEnabled(_ id: ProviderID, enabled: Bool) {
        if enabled {
            reconcileEnvironmentFromSystemTruth()
        } else {
            manualRefreshProviders.remove(id)
            pendingWakeRetryProviders.remove(id)
            perProviderWakeRetryTasks.removeValue(forKey: id)?.cancel()
            if uiState.expandedErrorProviderID == id {
                uiState.expandedErrorProviderID = nil
            }
            if uiState.copiedLoginProviderID == id {
                uiState.copiedLoginProviderID = nil
            }
            if uiState.hoveredTriggerProviderID == id {
                uiState.hoveredTriggerProviderID = nil
            }
        }
        let shouldRefreshNow = activityPolicy.timerActivity(
            widgetVisible: preferences.isWidgetVisible,
            showPercentInMenuBar: preferences.showPercentInMenuBar,
            autoTriggerCountdown: preferences.autoTriggerCountdown
        ).refreshActive
        store.setProviderEnabled(id, enabled: enabled, refreshIfEnabled: shouldRefreshNow)
        reconcileTimerLifecycle(refreshIfStale: false)
        syncRefreshSpinState()
        updateStatusItemAppearance(force: true)
    }

    private func setAllProvidersEnabled(_ enabled: Bool) {
        if enabled {
            reconcileEnvironmentFromSystemTruth()
        } else {
            manualRefreshProviders.removeAll()
            pendingWakeRetryProviders.removeAll()
            cancelAllWakeRetries()
            uiState.expandedErrorProviderID = nil
            uiState.copiedLoginProviderID = nil
            uiState.hoveredTriggerProviderID = nil
        }
        let shouldRefreshNow = enabled && activityPolicy.timerActivity(
            widgetVisible: preferences.isWidgetVisible,
            showPercentInMenuBar: preferences.showPercentInMenuBar,
            autoTriggerCountdown: preferences.autoTriggerCountdown
        ).refreshActive
        store.setAllProvidersEnabled(enabled, refreshNewlyEnabled: shouldRefreshNow)
        reconcileTimerLifecycle(refreshIfStale: false)
        syncRefreshSpinState()
        updateStatusItemAppearance(force: true)
    }

}

/// NSMenuItem.representedObject 需要对象类型，用来携带共享菜单动作。
private final class SharedMenuActionBox: NSObject {
    let action: AppMenuAction
    init(_ action: AppMenuAction) { self.action = action }
}

// MARK: - Entry Point

signal(SIGPIPE, SIG_IGN)

if CommandLine.arguments.contains("--probe") {
    ProbeCommand.runAndExit()
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
