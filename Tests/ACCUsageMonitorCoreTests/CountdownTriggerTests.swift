import Foundation
import Testing
@testable import ACCUsageMonitorCore

// MARK: - BL-034 Countdown trigger via short message

private final class TriggerTestCache: UsageCacheStoring, @unchecked Sendable {
    let data: CachedUsageData?
    init(_ data: CachedUsageData? = nil) { self.data = data }
    func load() -> CachedUsageData? { data }
    func saveAsync(_ payload: CachedUsageData) {}
    func saveSynchronously(_ payload: CachedUsageData) {}
}

private final class MutableClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    init(_ date: Date) { self.current = date }
    func now() -> Date { lock.withLock { current } }
    func advance(by seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
}

private final class TriggerMockProvider: UsageProvider, @unchecked Sendable {
    let id: ProviderID
    let supportsCountdownTrigger: Bool
    private let lock = NSLock()
    private var _fetches = 0
    private var _triggers = 0
    private var _cancelledTriggers = 0
    private var fetchResult: Result<ProviderSnapshot, ProviderError>
    private var triggerOutcomes: [Int: Result<Void, ProviderError>] = [:]
    private var autoFinishTriggers: Result<Void, ProviderError>?

    init(
        id: ProviderID = .claudeCode,
        supportsCountdownTrigger: Bool = true,
        fetch: Result<ProviderSnapshot, ProviderError>,
        autoFinishTriggers: Result<Void, ProviderError>? = nil
    ) {
        self.id = id
        self.supportsCountdownTrigger = supportsCountdownTrigger
        self.fetchResult = fetch
        self.autoFinishTriggers = autoFinishTriggers
    }

    var fetches: Int { lock.withLock { _fetches } }
    var triggers: Int { lock.withLock { _triggers } }
    var cancelledTriggers: Int { lock.withLock { _cancelledTriggers } }
    func setFetch(_ result: Result<ProviderSnapshot, ProviderError>) { lock.withLock { fetchResult = result } }
    func setAutoFinishTriggers(_ result: Result<Void, ProviderError>?) { lock.withLock { autoFinishTriggers = result } }
    func finishTrigger(_ n: Int, _ result: Result<Void, ProviderError>) { lock.withLock { triggerOutcomes[n] = result } }

    func fetch() async throws -> ProviderSnapshot {
        try lock.withLock {
            _fetches += 1
            return fetchResult
        }.get()
    }

    func triggerCountdown() async throws {
        let (n, immediate): (Int, Result<Void, ProviderError>?) = lock.withLock {
            _triggers += 1
            return (_triggers, autoFinishTriggers)
        }
        if let immediate { return try immediate.get() }
        while true {
            if let done = lock.withLock({ triggerOutcomes[n] }) { return try done.get() }
            if Task.isCancelled {
                lock.withLock { _cancelledTriggers += 1 }
                throw ProviderError(provider: id, kind: .cancelled, userMessage: "cancelled")
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}

@Suite("BL-034 countdown trigger")
struct CountdownTriggerTests {
    private static let baseNow = Date(timeIntervalSince1970: 1_798_200_000)

    private static func makeSnapshot(
        id: ProviderID = .claudeCode,
        fiveHourFraction: Double = 1.0,
        fiveHourReset: QuotaResetState = .untouched,
        weeklyFraction: Double? = 0.65,
        weeklyReset: QuotaResetState = .scheduled(baseNow.addingTimeInterval(3 * 86_400)),
        extraWindows: [QuotaWindow] = [],
        fetchedAt: Date = baseNow
    ) -> ProviderSnapshot {
        var windows: [QuotaWindow] = [
            QuotaWindow(
                id: "\(id.rawValue)-5h",
                label: "5小时额度",
                shortLabel: "5小时",
                remainingFraction: fiveHourFraction,
                resetState: fiveHourReset,
                windowMinutes: 300
            )
        ]
        if let weeklyFraction {
            windows.append(
                QuotaWindow(
                    id: "\(id.rawValue)-7d",
                    label: "每周额度",
                    shortLabel: "每周",
                    remainingFraction: weeklyFraction,
                    resetState: weeklyReset,
                    windowMinutes: 10_080
                )
            )
        }
        windows.append(contentsOf: extraWindows)
        return ProviderSnapshot(
            providerID: id,
            groups: [QuotaGroup(id: "\(id.rawValue)-g", title: id.displayName, windows: windows)],
            fetchedAt: fetchedAt
        )
    }

    @MainActor
    private static func until(_ condition: @MainActor () -> Bool) async -> Bool {
        for _ in 0..<1_000 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return false
    }

    @Test("Eligibility rules: only full untouched 5h with non-exhausted weekly and no error is eligible")
    func eligibilityRules() {
        let activeReset = QuotaResetState.scheduled(Self.baseNow.addingTimeInterval(4 * 3600))
        let err = ProviderError(provider: .claudeCode, kind: .networkFailure, userMessage: "net")

        // 5h 100% untouched + weekly active -> eligible
        #expect(QuotaTriggerPolicy.eligibility(for: Self.makeSnapshot(), error: nil) == .eligible)
        // 5h 100% untouched + weekly also untouched -> eligible (starts both)
        #expect(QuotaTriggerPolicy.eligibility(for: Self.makeSnapshot(weeklyFraction: 1.0, weeklyReset: .untouched), error: nil) == .eligible)
        // 5h 100% untouched + no weekly window -> eligible
        #expect(QuotaTriggerPolicy.eligibility(for: Self.makeSnapshot(weeklyFraction: nil), error: nil) == .eligible)
        // 5h 100% untouched + weekly 0% exhausted -> blocked
        #expect(QuotaTriggerPolicy.eligibility(for: Self.makeSnapshot(weeklyFraction: 0.0), error: nil) == .blockedByExhaustedWindow)
        // 5h 100% untouched + weekly 50% + Sonnet extra weekly 0% -> still eligible (primary weekly is not exhausted)
        let extraExhausted = QuotaWindow(id: "sonnet", label: "Sonnet 每周", shortLabel: "Sonnet", remainingFraction: 0.0, resetState: activeReset, windowMinutes: 10_080)
        #expect(QuotaTriggerPolicy.eligibility(for: Self.makeSnapshot(weeklyFraction: 0.5, extraWindows: [extraExhausted]), error: nil) == .eligible)
        // 5h 100% but already started (BL-032) -> not needed
        #expect(QuotaTriggerPolicy.eligibility(for: Self.makeSnapshot(fiveHourFraction: 1.0, fiveHourReset: activeReset), error: nil) == .notNeeded)
        // 5h < 100% -> not needed
        #expect(QuotaTriggerPolicy.eligibility(for: Self.makeSnapshot(fiveHourFraction: 0.99, fiveHourReset: .untouched), error: nil) == .notNeeded)
        // 5h unknown reset -> fail closed (.notNeeded)
        #expect(QuotaTriggerPolicy.eligibility(for: Self.makeSnapshot(fiveHourFraction: 1.0, fiveHourReset: .unknown), error: nil) == .notNeeded)
        // Stale snapshot (error != nil) -> not needed
        #expect(QuotaTriggerPolicy.eligibility(for: Self.makeSnapshot(), error: err) == .notNeeded)
        // Nil snapshot -> not needed
        #expect(QuotaTriggerPolicy.eligibility(for: nil, error: nil) == .notNeeded)
    }

    @Test("Tile and menu presentation stay clean at rest, hint on hover, and reflect every trigger phase")
    func presentationHelpers() {
        let failErr = ProviderError(provider: .codex, kind: .networkFailure, userMessage: "网络连接失败", diagnosticDetail: "dns")
        // Idle at rest: no label on standard card
        #expect(QuotaTriggerPolicy.standardTileRightLabel(eligibility: .eligible, phase: nil, supportsTrigger: true, isHovered: false) == nil)
        // Idle on hover: shows trigger prompt
        #expect(QuotaTriggerPolicy.standardTileRightLabel(eligibility: .eligible, phase: nil, supportsTrigger: true, isHovered: true) == "触发计时")
        // Triggering / triggered / failed
        #expect(QuotaTriggerPolicy.standardTileRightLabel(eligibility: .eligible, phase: .triggering, supportsTrigger: true, isHovered: false) == "触发中…")
        #expect(QuotaTriggerPolicy.standardTileRightLabel(eligibility: .eligible, phase: .triggered(at: Self.baseNow), supportsTrigger: true, isHovered: false) == "已触发")
        #expect(QuotaTriggerPolicy.standardTileRightLabel(eligibility: .eligible, phase: .failed(failErr), supportsTrigger: true, isHovered: false) == "触发失败")
        // Stale / not needed hides triggered & failed badges
        #expect(QuotaTriggerPolicy.standardTileRightLabel(eligibility: .notNeeded, phase: .triggered(at: Self.baseNow), supportsTrigger: true, isHovered: false) == nil)
        #expect(QuotaTriggerPolicy.standardTileRightLabel(eligibility: .notNeeded, phase: .failed(failErr), supportsTrigger: true, isHovered: false) == nil)

        // Tooltips & menu row states
        #expect(QuotaTriggerPolicy.tileHelpSuffix(eligibility: .blockedByExhaustedWindow, phase: nil, supportsTrigger: true)?.contains("每周额度已用完") == true)
        #expect(QuotaTriggerPolicy.tileHelpSuffix(eligibility: .eligible, phase: nil, supportsTrigger: true)?.contains("点击发送极短消息") == true)
        let failHelp = QuotaTriggerPolicy.tileHelpSuffix(eligibility: .eligible, phase: .failed(failErr), supportsTrigger: true) ?? ""
        #expect(failHelp.contains("网络连接失败") && failHelp.contains("dns") && failHelp.contains("点击重试"))

        let idleMenu = QuotaTriggerPolicy.menuBarRowPresentation(eligibility: .eligible, phase: nil, supportsTrigger: true)
        #expect(idleMenu?.isClickable == true && idleMenu?.suffix == "（点此触发计时）")
        let runningMenu = QuotaTriggerPolicy.menuBarRowPresentation(eligibility: .eligible, phase: .triggering, supportsTrigger: true)
        #expect(runningMenu?.isClickable == false && runningMenu?.suffix == "（触发计时中…）")
        let triggeredMenu = QuotaTriggerPolicy.menuBarRowPresentation(eligibility: .eligible, phase: .triggered(at: Self.baseNow), supportsTrigger: true)
        #expect(triggeredMenu?.isClickable == false && triggeredMenu?.suffix == "（已触发，等待倒计时）")
        let failedMenu = QuotaTriggerPolicy.menuBarRowPresentation(eligibility: .eligible, phase: .failed(failErr), supportsTrigger: true)
        #expect(failedMenu?.isClickable == true && failedMenu?.suffix == "（触发失败，点此重试）")
    }

    @Test("Preferences: autoTriggerCountdown defaults to false, persists, notifies on change only, and persists trigger timestamps")
    @MainActor
    func preferencesPersistence() {
        let td = TestDefaults()
        defer { td.remove() }
        let prefs = AppPreferences(defaults: td.defaults)
        #expect(prefs.autoTriggerCountdown == false)
        var events: [Bool] = []
        let obsID = prefs.addAutoTriggerCountdownObserver { events.append($0) }
        prefs.autoTriggerCountdown = false
        #expect(events.isEmpty)
        prefs.autoTriggerCountdown = true
        prefs.autoTriggerCountdown = true
        #expect(events == [true])
        prefs.removeAutoTriggerCountdownObserver(obsID)
        prefs.autoTriggerCountdown = false
        #expect(events == [true])

        prefs.setLastCountdownTriggerDate(Self.baseNow, for: .claudeCode)
        prefs.setLastCountdownTriggerDate(Self.baseNow.addingTimeInterval(60), for: .codex)
        let reloaded = AppPreferences(defaults: td.defaults)
        #expect(reloaded.autoTriggerCountdown == false)
        #expect(reloaded.lastCountdownTriggerDate(for: .claudeCode) == Self.baseNow)
        #expect(reloaded.lastCountdownTriggerDate(for: .codex) == Self.baseNow.addingTimeInterval(60))
        #expect(reloaded.lastCountdownTriggerDate(for: .antigravity) == nil)
        reloaded.setLastCountdownTriggerDate(nil, for: .claudeCode)
        #expect(reloaded.lastCountdownTriggerDate(for: .claudeCode) == nil)
    }

    @Test("All three built-in providers advertise countdown trigger support")
    func builtInProviderSupport() {
        #expect(CodexProvider().supportsCountdownTrigger)
        #expect(ClaudeCodeProvider().supportsCountdownTrigger)
        #expect(AntigravityProvider().supportsCountdownTrigger)
    }

    @Test("UsageStore manual & automatic trigger flow, 5-min confirm wait, and 30-min anti-loop cooldown")
    @MainActor
    func storeTriggerLifecycle() async {
        let td = TestDefaults()
        defer { td.remove() }
        let clock = MutableClock(Self.baseNow)
        let prefs = AppPreferences(defaults: td.defaults, defaultEnabledProviders: { [.claudeCode] })
        prefs.enabledProviders = [.claudeCode]
        let untouched = Self.makeSnapshot(id: .claudeCode, fetchedAt: clock.now())
        let provider = TriggerMockProvider(id: .claudeCode, fetch: .success(untouched))
        let store = UsageStore(
            providers: [provider],
            preferences: prefs,
            cacheStore: TriggerTestCache(),
            clock: { clock.now() },
            isProviderInstalled: { _ in true },
            autoStartTimers: false
        )
        defer { store.shutdown() }
        store.updateTimerLifecycle(clockActive: true, refreshActive: true, refreshIfStale: false)

        // Default auto-trigger is OFF: fetching full untouched snapshot does NOT auto-trigger.
        store.refreshProvider(.claudeCode)
        #expect(await Self.until { provider.fetches == 1 && !store.state(for: .claudeCode).isRefreshing })
        #expect(provider.triggers == 0)
        #expect(store.canManuallyTriggerCountdown(.claudeCode))

        // Manual click triggers, pauses concurrent refresh while triggering, then refreshes once done.
        store.triggerCountdown(.claudeCode, isManual: true)
        #expect(store.triggerPhases[.claudeCode] == .triggering)
        #expect(!store.canManuallyTriggerCountdown(.claudeCode))
        #expect(await Self.until { provider.triggers == 1 })
        store.refreshProvider(.claudeCode, force: true)
        #expect(provider.fetches == 1)

        // Trigger finishes; immediate refresh still sees 100% untouched (within 5-min tolerance) -> stays .triggered & schedules confirm.
        provider.finishTrigger(1, .success(()))
        #expect(await Self.until { provider.fetches == 2 && !store.state(for: .claudeCode).isRefreshing })
        #expect(store.triggerPhases[.claudeCode] == .triggered(at: clock.now()))
        #expect(store.scheduledTriggerConfirmDate != nil)
        #expect(!store.canManuallyTriggerCountdown(.claudeCode))

        // Advance past 5m15s confirm delay; confirm refresh sees countdown started -> clears .triggered.
        clock.advance(by: UsageStore.triggerConfirmDelaySeconds + 5)
        let started = Self.makeSnapshot(
            id: .claudeCode,
            fiveHourFraction: 1.0,
            fiveHourReset: .scheduled(clock.now().addingTimeInterval(4 * 3600 + 50 * 60)),
            fetchedAt: clock.now()
        )
        provider.setFetch(.success(started))
        store.fireTriggerConfirmRefresh()
        #expect(await Self.until { provider.fetches == 3 && store.triggerPhases[.claudeCode] == nil })
        #expect(store.scheduledTriggerConfirmDate == nil)
        #expect(!store.canManuallyTriggerCountdown(.claudeCode))
    }

    @Test("UsageStore auto-trigger: fires once when enabled, marks failure if confirm still untouched, and obeys 30-min cooldown across restarts")
    @MainActor
    func storeAutoTriggerAndCooldown() async {
        let td = TestDefaults()
        defer { td.remove() }
        let clock = MutableClock(Self.baseNow)
        let prefs = AppPreferences(defaults: td.defaults, defaultEnabledProviders: { [.codex] })
        prefs.enabledProviders = [.codex]
        prefs.autoTriggerCountdown = true
        let provider = TriggerMockProvider(
            id: .codex,
            fetch: .success(Self.makeSnapshot(id: .codex, fetchedAt: clock.now())),
            autoFinishTriggers: .success(())
        )
        let store = UsageStore(
            providers: [provider],
            preferences: prefs,
            cacheStore: TriggerTestCache(),
            clock: { clock.now() },
            isProviderInstalled: { _ in true },
            autoStartTimers: false
        )
        store.updateTimerLifecycle(clockActive: true, refreshActive: true, refreshIfStale: false)

        // First live fetch sees untouched -> auto-triggers once and does immediate refresh (still untouched within 5 min).
        store.refreshProvider(.codex)
        #expect(await Self.until { provider.triggers == 1 && provider.fetches == 2 && !store.state(for: .codex).isRefreshing })
        #expect(store.triggerPhases[.codex]?.isTriggered == true)

        // Advance past confirm delay (+320s), still untouched -> transitions to .failed, does NOT auto-loop!
        clock.advance(by: UsageStore.triggerConfirmDelaySeconds + 5)
        provider.setFetch(.success(Self.makeSnapshot(id: .codex, fetchedAt: clock.now())))
        store.fireTriggerConfirmRefresh()
        #expect(await Self.until { provider.fetches == 3 && store.triggerPhases[.codex]?.failedError != nil })
        #expect(provider.triggers == 1)
        // Still within 30m cooldown: another refresh must NOT auto-trigger.
        store.refreshProvider(.codex, force: true)
        #expect(await Self.until { provider.fetches == 4 && !store.state(for: .codex).isRefreshing })
        #expect(provider.triggers == 1)
        store.shutdown()

        // Simulated restart 10 minutes after trigger: persisted cooldown still prevents auto-trigger.
        clock.advance(by: 5 * 60)
        let provider2 = TriggerMockProvider(
            id: .codex,
            fetch: .success(Self.makeSnapshot(id: .codex, fetchedAt: clock.now())),
            autoFinishTriggers: .success(())
        )
        let store2 = UsageStore(
            providers: [provider2],
            preferences: AppPreferences(defaults: td.defaults, defaultEnabledProviders: { [.codex] }),
            cacheStore: TriggerTestCache(),
            clock: { clock.now() },
            isProviderInstalled: { _ in true },
            autoStartTimers: false
        )
        defer { store2.shutdown() }
        store2.updateTimerLifecycle(clockActive: true, refreshActive: true, refreshIfStale: false)
        store2.refreshProvider(.codex)
        #expect(await Self.until { provider2.fetches == 1 && !store2.state(for: .codex).isRefreshing })
        #expect(provider2.triggers == 0)

        // Advance past 30-min cooldown -> auto-trigger fires again.
        clock.advance(by: UsageStore.autoTriggerCooldownSeconds)
        provider2.setFetch(.success(Self.makeSnapshot(id: .codex, fetchedAt: clock.now())))
        store2.refreshProvider(.codex, force: true)
        #expect(await Self.until { provider2.triggers == 1 && provider2.fetches == 3 && !store2.state(for: .codex).isRefreshing })
    }

    @Test("UsageStore toggle, weekly-exhausted block, sleep cancellation, and cache-restart restoration")
    @MainActor
    func storeEdgeCases() async {
        let td = TestDefaults()
        defer { td.remove() }
        let clock = MutableClock(Self.baseNow)
        let prefs = AppPreferences(defaults: td.defaults, defaultEnabledProviders: { [.antigravity] })
        prefs.enabledProviders = [.antigravity]

        // Weekly 0% blocks both auto and manual triggers.
        let blockedSnap = Self.makeSnapshot(id: .antigravity, weeklyFraction: 0.0, fetchedAt: clock.now())
        let provider = TriggerMockProvider(id: .antigravity, fetch: .success(blockedSnap))
        let store = UsageStore(
            providers: [provider],
            preferences: prefs,
            cacheStore: TriggerTestCache(),
            clock: { clock.now() },
            isProviderInstalled: { _ in true },
            autoStartTimers: false
        )
        store.updateTimerLifecycle(clockActive: true, refreshActive: true, refreshIfStale: false)
        prefs.autoTriggerCountdown = true
        store.refreshProvider(.antigravity)
        #expect(await Self.until { provider.fetches == 1 && !store.state(for: .antigravity).isRefreshing })
        #expect(store.triggerEligibility(for: .antigravity) == .blockedByExhaustedWindow)
        #expect(!store.canManuallyTriggerCountdown(.antigravity))
        store.triggerCountdown(.antigravity, isManual: true)
        #expect(provider.triggers == 0)

        // Turning switch OFF then ON with an already live-fetched eligible snapshot triggers immediately.
        prefs.autoTriggerCountdown = false
        let eligibleSnap = Self.makeSnapshot(id: .antigravity, weeklyFraction: 0.5, fetchedAt: clock.now())
        provider.setFetch(.success(eligibleSnap))
        store.refreshProvider(.antigravity, force: true)
        #expect(await Self.until { provider.fetches == 2 && !store.state(for: .antigravity).isRefreshing })
        #expect(provider.triggers == 0)

        prefs.autoTriggerCountdown = true
        #expect(await Self.until { provider.triggers == 1 && store.triggerPhases[.antigravity] == .triggering })
        // Turning switch OFF cancels in-flight auto-trigger.
        prefs.autoTriggerCountdown = false
        #expect(await Self.until { provider.cancelledTriggers == 1 && store.triggerPhases[.antigravity] == nil })

        // Manual trigger in flight is cancelled by sleep (`cancelInFlightRefreshes`).
        store.triggerCountdown(.antigravity, isManual: true)
        #expect(await Self.until { provider.triggers == 2 && store.triggerPhases[.antigravity] == .triggering })
        store.cancelInFlightRefreshes()
        #expect(await Self.until { provider.cancelledTriggers == 2 && store.triggerPhases[.antigravity] == nil })
        store.shutdown()

        // RC-01: a real succeeded trigger followed by clean `shutdown()` preserves `lastTriggerSuccessTimestamps`
        // so relaunching within 5 minutes restores `.triggered(at:)` without allowing duplicate triggers.
        let tdRestart = TestDefaults()
        defer { tdRestart.remove() }
        let restartPrefs = AppPreferences(defaults: tdRestart.defaults, defaultEnabledProviders: { [.antigravity] })
        restartPrefs.enabledProviders = [.antigravity]
        let restartProvider = TriggerMockProvider(
            id: .antigravity,
            fetch: .success(eligibleSnap),
            autoFinishTriggers: .success(())
        )
        let storeBeforeQuit = UsageStore(
            providers: [restartProvider],
            preferences: restartPrefs,
            cacheStore: TriggerTestCache(CachedUsageData(snapshots: [.antigravity: eligibleSnap], savedAt: clock.now())),
            clock: { clock.now() },
            isProviderInstalled: { _ in true },
            autoStartTimers: false
        )
        let triggeredAt = clock.now()
        storeBeforeQuit.triggerCountdown(.antigravity, isManual: true)
        #expect(await Self.until { restartProvider.triggers == 1 && restartProvider.fetches == 1 && storeBeforeQuit.triggerPhases[.antigravity] == .triggered(at: triggeredAt) })
        storeBeforeQuit.shutdown()

        clock.advance(by: 60)
        let storeAfterQuit = UsageStore(
            providers: [TriggerMockProvider(id: .antigravity, fetch: .success(eligibleSnap))],
            preferences: AppPreferences(defaults: tdRestart.defaults, defaultEnabledProviders: { [.antigravity] }),
            cacheStore: TriggerTestCache(CachedUsageData(snapshots: [.antigravity: eligibleSnap], savedAt: triggeredAt)),
            clock: { clock.now() },
            isProviderInstalled: { _ in true },
            autoStartTimers: false
        )
        defer { storeAfterQuit.shutdown() }
        #expect(storeAfterQuit.triggerPhases[.antigravity] == .triggered(at: triggeredAt))
        #expect(!storeAfterQuit.canManuallyTriggerCountdown(.antigravity))
    }

    @Test("BL-034 (proof): EnvironmentActivityPolicy keeps refresh active during display sleep/lock only when auto-trigger is enabled, while pausing UI clock and always pausing on system sleep/session resign — all 128 states")
    func environmentActivityPolicyProof() {
        var cases: [(Bool, Bool, Bool, Bool, Bool, Bool, Bool)] = []
        for sysSleep in [false, true] {
            for dispSleep in [false, true] {
                for locked in [false, true] {
                    for resigned in [false, true] {
                        for widget in [false, true] {
                            for bar in [false, true] {
                                for auto in [false, true] {
                                    cases.append((sysSleep, dispSleep, locked, resigned, widget, bar, auto))
                                }
                            }
                        }
                    }
                }
            }
        }
        #expect(cases.count == 128)
        for (sysSleep, dispSleep, locked, resigned, widget, bar, auto) in cases {
            let policy = EnvironmentActivityPolicy(
                isSystemAsleep: sysSleep,
                isDisplayAsleep: dispSleep,
                isScreenLocked: locked,
                isSessionResigned: resigned
            )
            let act = policy.timerActivity(widgetVisible: widget, showPercentInMenuBar: bar, autoTriggerCountdown: auto)
            let displayInactive = sysSleep || dispSleep || locked || resigned
            let expectedClock = !displayInactive && (widget || bar)
            let expectedRefresh: Bool = {
                if sysSleep || resigned { return false }
                if auto { return true }
                return !displayInactive && (widget || bar)
            }()
            #expect(act.clockActive == expectedClock)
            #expect(act.refreshActive == expectedRefresh)
        }
    }

    @Test("SA-01 / SA-02 / SA-03 / SA-04 / SA-05 / SA-06 regressions: no confirm storm on failure, no false .triggered after cancel/fail, overdue retry presentation, auth recovery, stale-snapshot refresh, and cache loginExpiresAt")
    @MainActor
    func auditConvergenceStoreRegressions() async {
        // SA-01: failing confirm refresh fires once and disarms timer; sleep-cancelled confirm retries on resume.
        do {
            let td = TestDefaults()
            defer { td.remove() }
            let clock = MutableClock(Self.baseNow)
            let prefs = AppPreferences(defaults: td.defaults, defaultEnabledProviders: { [.claudeCode] })
            prefs.enabledProviders = [.claudeCode]
            let provider = TriggerMockProvider(
                id: .claudeCode,
                fetch: .success(Self.makeSnapshot(id: .claudeCode, fetchedAt: clock.now())),
                autoFinishTriggers: .success(())
            )
            let store = UsageStore(
                providers: [provider],
                preferences: prefs,
                cacheStore: TriggerTestCache(),
                clock: { clock.now() },
                isProviderInstalled: { _ in true },
                autoStartTimers: false
            )
            defer { store.shutdown() }
            store.updateTimerLifecycle(clockActive: true, refreshActive: true, refreshIfStale: false)
            store.refreshProvider(.claudeCode)
            #expect(await Self.until { provider.fetches == 1 && !store.state(for: .claudeCode).isRefreshing })

            store.triggerCountdown(.claudeCode, isManual: true)
            #expect(await Self.until { provider.fetches == 2 && store.triggerPhases[.claudeCode]?.isTriggered == true })
            #expect(store.scheduledTriggerConfirmDate != nil)

            // Confirm refresh fails -> handled guard prevents infinite 1s re-arm.
            clock.advance(by: UsageStore.triggerConfirmDelaySeconds + 10)
            provider.setFetch(.failure(ProviderError(provider: .claudeCode, kind: .networkFailure, userMessage: "net")))
            store.fireTriggerConfirmRefresh()
            #expect(await Self.until { provider.fetches == 3 && !store.state(for: .claudeCode).isRefreshing })
            #expect(store.scheduledTriggerConfirmDate == nil)

            // Overdue retry presentation matches `canManuallyTriggerCountdown` when back to eligible (SA-03 / UA-02 / UA-05).
            let overdueMenu = QuotaTriggerPolicy.menuBarRowPresentation(
                eligibility: .eligible,
                phase: .triggered(at: Self.baseNow),
                supportsTrigger: true,
                canRetryTriggered: true
            )
            #expect(overdueMenu?.isClickable == true && overdueMenu?.suffix.contains("重试") == true)
            #expect(QuotaTriggerPolicy.standardTileRightLabel(
                eligibility: .eligible,
                phase: .triggered(at: Self.baseNow),
                supportsTrigger: true,
                isHovered: true,
                canRetryTriggered: true
            ) == "触发计时")
            #expect(QuotaTriggerPolicy.accessibilityTriggerStatus(
                eligibility: .eligible,
                phase: .triggered(at: Self.baseNow),
                canRetryTriggered: true
            )?.contains("未检测到倒计时") == true)
        }

        // SA-02 & SA-04 & SA-05: cancel restores cooldown & never resurrects .triggered; fail never resurrects .triggered on restart;
        // auth failure clears on successful refresh; toggling auto-trigger ON with >60s old snapshot refreshes first.
        do {
            let td = TestDefaults()
            defer { td.remove() }
            let clock = MutableClock(Self.baseNow)
            let prefs = AppPreferences(defaults: td.defaults, defaultEnabledProviders: { [.codex] })
            prefs.enabledProviders = [.codex]
            let provider = TriggerMockProvider(id: .codex, fetch: .success(Self.makeSnapshot(id: .codex, fetchedAt: clock.now())))
            let store = UsageStore(
                providers: [provider],
                preferences: prefs,
                cacheStore: TriggerTestCache(),
                clock: { clock.now() },
                isProviderInstalled: { _ in true },
                autoStartTimers: false
            )
            store.updateTimerLifecycle(clockActive: true, refreshActive: true, refreshIfStale: false)
            store.refreshProvider(.codex)
            #expect(await Self.until { provider.fetches == 1 && !store.state(for: .codex).isRefreshing })

            // Start trigger then cancel via sleep: cooldown must be restored (nil) and next refresh must NOT resurrect `.triggered`.
            store.triggerCountdown(.codex, isManual: true)
            #expect(await Self.until { provider.triggers == 1 && store.triggerPhases[.codex] == .triggering })
            store.cancelInFlightRefreshes()
            #expect(await Self.until { provider.cancelledTriggers == 1 && store.triggerPhases[.codex] == nil })
            #expect(prefs.lastCountdownTriggerDate(for: .codex) == nil)
            #expect(prefs.lastCountdownTriggerSuccessDate(for: .codex) == nil)
            store.refreshProvider(.codex, force: true)
            #expect(await Self.until { provider.fetches == 2 && !store.state(for: .codex).isRefreshing })
            #expect(store.triggerPhases[.codex] == nil)

            // Trigger fails with authRequired -> successful refresh clears stale auth failure (SA-04).
            let authErr = ProviderError(provider: .codex, kind: .authRequired, userMessage: "未登录")
            provider.setAutoFinishTriggers(.failure(authErr))
            store.triggerCountdown(.codex, isManual: true)
            #expect(await Self.until { provider.triggers == 2 && provider.fetches == 3 && !store.state(for: .codex).isRefreshing })
            // Immediate refresh after authRequired succeeded -> cleared stale `.failed(authRequired)`.
            #expect(store.triggerPhases[.codex] == nil)
            #expect(prefs.lastCountdownTriggerSuccessDate(for: .codex) == nil)
            store.shutdown()

            // Restart right after failed trigger -> must NOT restore `.triggered`.
            let storeAfterFail = UsageStore(
                providers: [TriggerMockProvider(id: .codex, fetch: .success(Self.makeSnapshot(id: .codex, fetchedAt: clock.now())))],
                preferences: AppPreferences(defaults: td.defaults, defaultEnabledProviders: { [.codex] }),
                cacheStore: TriggerTestCache(CachedUsageData(snapshots: [.codex: Self.makeSnapshot(id: .codex, fetchedAt: clock.now())], savedAt: clock.now())),
                clock: { clock.now() },
                isProviderInstalled: { _ in true },
                autoStartTimers: false
            )
            #expect(storeAfterFail.triggerPhases[.codex] == nil)
            storeAfterFail.shutdown()

            // SA-05: snapshot >60s old refreshes first when toggling auto-trigger ON instead of blindly triggering.
            let td2 = TestDefaults()
            defer { td2.remove() }
            let prefs2 = AppPreferences(defaults: td2.defaults, defaultEnabledProviders: { [.codex] })
            prefs2.enabledProviders = [.codex]
            let oldProvider = TriggerMockProvider(
                id: .codex,
                fetch: .success(Self.makeSnapshot(id: .codex, fetchedAt: clock.now())),
                autoFinishTriggers: .success(())
            )
            let store3 = UsageStore(
                providers: [oldProvider],
                preferences: prefs2,
                cacheStore: TriggerTestCache(),
                clock: { clock.now() },
                isProviderInstalled: { _ in true },
                autoStartTimers: false
            )
            defer { store3.shutdown() }
            store3.updateTimerLifecycle(clockActive: true, refreshActive: true, refreshIfStale: false)
            store3.refreshProvider(.codex)
            #expect(await Self.until { oldProvider.fetches == 1 && !store3.state(for: .codex).isRefreshing })
            clock.advance(by: 120) // >60s stale; meanwhile user started using Codex in terminal
            oldProvider.setFetch(.success(Self.makeSnapshot(
                id: .codex,
                fiveHourFraction: 0.9,
                fiveHourReset: .scheduled(clock.now().addingTimeInterval(4 * 3600)),
                fetchedAt: clock.now()
            )))
            prefs2.autoTriggerCountdown = true
            #expect(await Self.until { oldProvider.fetches == 2 && !store3.state(for: .codex).isRefreshing })
            #expect(oldProvider.triggers == 0)
        }

        // SA-06: UsageCacheStore future-timestamp clamping preserves `loginExpiresAt`.
        do {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("um-sa06-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let cache = UsageCacheStore(directory: dir)
            let farFuture = Date().addingTimeInterval(3600)
            let loginEnd = Date().addingTimeInterval(20 * 86_400)
            let snap = ProviderSnapshot(
                providerID: .claudeCode,
                groups: Self.makeSnapshot(id: .claudeCode).groups,
                fetchedAt: farFuture,
                loginExpiresAt: loginEnd
            )
            cache.saveSynchronously(CachedUsageData(snapshots: [.claudeCode: snap], savedAt: farFuture))
            let loaded = cache.load()?.snapshots[.claudeCode]
            #expect(loaded?.fetchedAt == Date.distantPast)
            #expect(loaded?.loginExpiresAt != nil)
            if let loadedEnd = loaded?.loginExpiresAt {
                #expect(abs(loadedEnd.timeIntervalSince(loginEnd)) < 1)
            }
        }
    }

    @Test("PA-01 / PA-02 / PA-03 / PA-05 / PA-06 regressions: fast early-answer Claude tail never hangs, Codex reconnect succeeds, Antigravity prose/error guards, and double-quoted generic secret redaction")
    func auditConvergenceProviderAndSanitizerRegressions() async throws {
        // PA-02: Codex transient reconnect error followed by turn.completed succeeds; turn.failed with string or empty error fails.
        let recovered = Data("""
        {"type":"thread.started","thread_id":"t1"}
        {"type":"error","message":"Reconnecting... 1/5 (stream disconnected)"}
        {"type":"turn.completed","usage":{"output_tokens":2}}
        """.utf8)
        try CodexProvider.parseTriggerOutput(stdout: recovered, stderr: Data(), exitCode: 0)

        let stringError = Data(#"{"type":"turn.failed","error":"rate_limit_exceeded"}"#.utf8)
        #expect(throws: ProviderError.self) {
            try CodexProvider.parseTriggerOutput(stdout: stringError, stderr: Data(), exitCode: 0)
        }
        let emptyFailed = Data(#"{"type":"turn.failed"}"#.utf8)
        #expect(throws: ProviderError.self) {
            try CodexProvider.parseTriggerOutput(stdout: emptyFailed, stderr: Data(), exitCode: 0)
        }

        // PA-03: Antigravity exit 0 without status but with non-empty `error` fails.
        let agySilentErr = Data(#"{"error":"unknown model gemini-old"}"#.utf8)
        #expect(throws: ProviderError.self) {
            _ = try AntigravityProvider.parseTriggerOutput(stdout: agySilentErr, stderr: Data(), exitCode: 0)
        }

        // PA-05: Antigravity model selector rejects bare prose tokens like `Gemini:` or `Gemini`.
        let noisyModels = "Gemini:\nGemini models\ngemini-4-carbon-low\tGemini Carbon (Low)\n"
        #expect(AntigravityProvider.selectCheapestGeminiModel(from: noisyModels) == "gemini-4-carbon-low")

        // PA-06: double-quoted bare generic `token="..."` / `secret="..."` with spaces/escapes are redacted; short/numeric/empty stay intact.
        let r1 = Sanitizer.redactSensitiveInfo(#"level=error token="ApiKey mysecret123456" ok=1"#)
        #expect(r1.contains(#"token="[REDACTED]""#) && !r1.contains("mysecret123456") && r1.contains("ok=1"))
        let r2 = Sanitizer.redactSensitiveInfo(#"secret="my secret passphrase""#)
        #expect(r2 == #"secret="[REDACTED]""#)
        let r3 = Sanitizer.redactSensitiveInfo(#"token="abc\/def123456789""#)
        #expect(r3 == #"token="[REDACTED]""#)
        #expect(Sanitizer.redactSensitiveInfo(#"token="expired" next=ok"#) == #"token="expired" next=ok"#)
        #expect(Sanitizer.redactSensitiveInfo(#"token="" next=ok"#) == #"token="" next=ok"#)
        #expect(Sanitizer.redactSensitiveInfo(#"token="12345678901234""#) == #"token="12345678901234""#)

        // PA-01: fast-exiting early-answer Claude fetches interleaved with triggerCountdown never poison `tail` or hang.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("um-pa01-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = dir.appendingPathComponent("claude")
        try """
        #!/bin/sh
        if [ "$1" = "auth" ]; then echo '{"loggedIn":true,"subscriptionType":"pro"}'; exit 0; fi
        if [ "$2" = "/usage" ]; then echo '{"type":"result","is_error":false,"num_turns":0,"result":"Current session: 0% used"}'; exit 0; fi
        echo '{"type":"result","is_error":false,"num_turns":1,"result":"ok"}'
        exit 0
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let claude = ClaudeCodeProvider(
            timeoutSeconds: 10,
            authTimeoutSeconds: 5,
            triggerTimeoutSeconds: 10,
            testExecutablePath: script.path
        )
        // First fetch warms `lastAuth`, subsequent fetches take the fast early-answer `tail` path.
        _ = try await claude.fetch()
        for _ in 0..<8 {
            _ = try await claude.fetch()
            try await claude.triggerCountdown()
        }
    }

    @Test("ClaudeCodeProvider trigger runs isolated minimal command, serializes with /usage, and redacts errors")
    func claudeTriggerProcess() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("um-bl034-claude-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = dir.appendingPathComponent("log")
        let mode = dir.appendingPathComponent("mode")
        let script = dir.appendingPathComponent("claude")
        try """
        #!/bin/sh
        LOG='\(log.path)'
        if [ "$1" = "auth" ]; then echo '{"loggedIn":true}'; exit 0; fi
        if [ "$2" = "/usage" ]; then
          echo "usage-start" >> "$LOG"
          sleep 0.35
          echo "usage-done" >> "$LOG"
          echo '{"type":"result","is_error":false,"num_turns":0,"result":"Current session: 0% used"}'
          exit 0
        fi
        echo "trigger-start args=$* secret=${ANTHROPIC_API_KEY:-none}" >> "$LOG"
        case "$(cat '\(mode.path)')" in
          ok) echo "trigger-done" >> "$LOG"; echo '{"type":"result","is_error":false,"num_turns":1,"result":"ok"}'; exit 0 ;;
          auth) echo '{"type":"result","is_error":true,"result":"Login expired token=sk-ant-secret1234567890"}'; exit 1 ;;
          hang) exec sleep 30 ;;
        esac
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        func lines() -> [String] {
            ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }
        try "ok".write(to: mode, atomically: true, encoding: .utf8)
        let provider = ClaudeCodeProvider(
            timeoutSeconds: 10,
            authTimeoutSeconds: 5,
            triggerTimeoutSeconds: 10,
            testExecutablePath: script.path,
            testSourceEnv: ["HOME": NSHomeDirectory(), "ANTHROPIC_API_KEY": "sentinel-secret"]
        )

        let usage = Task { try await provider.fetch() }
        for _ in 0..<400 where !lines().contains("usage-start") { try await Task.sleep(for: .milliseconds(10)) }
        try await provider.triggerCountdown()
        _ = try await usage.value
        let logged = lines()
        #expect(logged.count == 4)
        #expect(logged[0] == "usage-start")
        #expect(logged[1] == "usage-done")
        #expect(logged[2].contains("--system-prompt Reply with ok."))
        #expect(logged[2].contains("--no-session-persistence"))
        #expect(logged[2].contains("--disable-slash-commands"))
        #expect(logged[2].contains("secret=none"))
        #expect(logged[3] == "trigger-done")

        try "auth".write(to: mode, atomically: true, encoding: .utf8)
        do {
            try await provider.triggerCountdown()
            Issue.record("Expected auth failure")
        } catch let err as ProviderError {
            #expect(err.kind == .authRequired)
            #expect(err.diagnosticDetail?.contains("sk-ant-secret") == false)
        }

        try "hang".write(to: mode, atomically: true, encoding: .utf8)
        let impatient = ClaudeCodeProvider(triggerTimeoutSeconds: 0.4, testExecutablePath: script.path)
        do {
            try await impatient.triggerCountdown()
            Issue.record("Expected timeout")
        } catch let err as ProviderError {
            #expect(err.kind == .timeout)
        }
    }

    @Test("CodexProvider trigger parses JSONL, falls back when older CLI rejects newer flags, and classifies errors")
    func codexTriggerProcess() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("um-bl034-codex-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = dir.appendingPathComponent("log")
        let mode = dir.appendingPathComponent("mode")
        let script = dir.appendingPathComponent("codex")
        try """
        #!/bin/sh
        echo "call: $*" >> '\(log.path)'
        case "$(cat '\(mode.path)')" in
          ok)
            echo '{"type":"thread.started","thread_id":"t1"}'
            echo '{"type":"turn.completed","usage":{"output_tokens":1}}'
            exit 0
            ;;
          legacy)
            case "$*" in
              *--no-read-memories*) echo "error: unexpected argument '--no-read-memories' found" >&2; exit 2 ;;
              *) echo '{"type":"turn.completed"}'; exit 0 ;;
            esac
            ;;
          err)
            echo '{"type":"turn.failed","error":{"message":"account authentication required"}}'
            exit 1
            ;;
        esac
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let provider = CodexProvider(triggerTimeoutSeconds: 10, testExecutablePath: script.path)

        try "ok".write(to: mode, atomically: true, encoding: .utf8)
        try await provider.triggerCountdown()

        try "legacy".write(to: mode, atomically: true, encoding: .utf8)
        try await provider.triggerCountdown()
        let logText = try String(contentsOf: log, encoding: .utf8)
        let calls = logText.split(separator: "\n").map(String.init)
        #expect(calls.count == 3)
        #expect(calls[1].contains("--no-read-memories"))
        #expect(!calls[2].contains("--no-read-memories") && calls[2].contains("--ephemeral"))

        try "err".write(to: mode, atomically: true, encoding: .utf8)
        do {
            try await provider.triggerCountdown()
            Issue.record("Expected auth error")
        } catch let err as ProviderError {
            #expect(err.kind == .authRequired)
        }
    }

    @Test("AntigravityProvider selects cheapest Gemini model, validates conversation IDs, caches model, and cleans up conversation")
    func antigravityTriggerProcess() async throws {
        // Pure model selection checks
        let sampleModels = """
        \u{001B}[2K\rFetching available models...
        claude-opus-5-5-low\tClaude Opus 5.5 (Low)
        gemini-4-neon-high\tGemini Neon (High)
        gemini-4-carbon-low\tGemini Carbon (Low)
        gemini-helium-low\tGemini Helium (Low)
        gemini-4-hydrogen-high\tGemini Hydrogen (High)
        gemini-4-hydrogen-low\tGemini Hydrogen (Low)
        gemini-pro-orchestrator\tOrchestrator
        """
        #expect(AntigravityProvider.selectCheapestGeminiModel(from: sampleModels) == "gemini-4-hydrogen-low")
        #expect(AntigravityProvider.selectCheapestGeminiModel(from: "gemini-2.5-pro\ngemini-2.5-flash-lite\n") == "gemini-2.5-flash-lite")
        #expect(AntigravityProvider.selectCheapestGeminiModel(from: "claude-opus-5-5-low\ngpt-5\n-gemini-bad\n") == nil)

        // Conversation ID validation
        #expect(AntigravityProvider.validatedConversationID("e4bd1e51-08d1-429b-a2f6-51a4d255fc58") == "e4bd1e51-08d1-429b-a2f6-51a4d255fc58")
        #expect(AntigravityProvider.validatedConversationID("-evil-flag") == nil)
        #expect(AntigravityProvider.validatedConversationID("short") == nil)
        #expect(AntigravityProvider.validatedConversationID("id with space") == nil)

        // End-to-end subprocess check: models -> prompt -> clean (-y before ID), plus cache reuse & unknown-model retry
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("um-bl034-agy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = dir.appendingPathComponent("log")
        let mode = dir.appendingPathComponent("mode")
        let script = dir.appendingPathComponent("agy")
        try """
        #!/bin/sh
        echo "agy: $*" >> '\(log.path)'
        if [ "$1" = "models" ]; then
          if [ "$(cat '\(mode.path)')" = "rotated" ]; then
            echo "gemini-4-helium-low\tGemini Helium (Low)"
          else
            echo "claude-sonnet-5-5-low\tClaude Sonnet"
            echo "gemini-4-neon-high\tGemini Neon (High)"
            echo "gemini-4-hydrogen-low\tGemini Hydrogen (Low)"
          fi
          exit 0
        fi
        if [ "$1" = "conversations" ]; then
          exit 0
        fi
        if [ "$(cat '\(mode.path)')" = "rotated" ]; then
          case "$*" in
            *gemini-4-hydrogen-low*) echo "error: unknown model gemini-4-hydrogen-low" >&2; exit 1 ;;
          esac
        fi
        echo '{"conversation_id":"conv-12345678-abcd","status":"SUCCESS","response":"ok"}'
        exit 0
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let provider = AntigravityProvider(triggerTimeoutSeconds: 10, testExecutablePath: script.path)
        try "normal".write(to: mode, atomically: true, encoding: .utf8)
        try await provider.triggerCountdown()
        // Second trigger reuses cached model (no extra `agy models` call)
        try await provider.triggerCountdown()
        // Third trigger hits unknown model -> refreshes `agy models` and retries with fresh model
        try "rotated".write(to: mode, atomically: true, encoding: .utf8)
        try await provider.triggerCountdown()

        let calls = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
        #expect(calls.filter { $0 == "agy: models" }.count == 2)
        #expect(calls.contains { $0.contains("--model gemini-4-hydrogen-low") })
        #expect(calls.contains { $0.contains("--model gemini-4-helium-low") })
        #expect(calls.contains { $0 == "agy: conversations clean -y conv-12345678-abcd" })
    }
}
