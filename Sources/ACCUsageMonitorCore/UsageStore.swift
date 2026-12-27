import Foundation
import Observation
import os

public struct ProviderRuntimeState: Equatable, Sendable {
    public var snapshot: ProviderSnapshot?
    public var status: ProviderStatus
    public var isRefreshing: Bool

    public init(
        snapshot: ProviderSnapshot? = nil,
        status: ProviderStatus = .idle,
        isRefreshing: Bool = false
    ) {
        self.snapshot = snapshot
        self.status = status
        self.isRefreshing = isRefreshing
    }
}

@MainActor
@Observable
public final class UsageStore {
    public let providerOrder: [ProviderID]
    public let preferences: AppPreferences
    public private(set) var states: [ProviderID: ProviderRuntimeState] = [:]
    public private(set) var now: Date
    /// Services whose CLI was found on this Mac at the last check; menus mark the others as not installed (BL-007).
    public private(set) var installedProviders: Set<ProviderID> = []

    /// Sign-ins started from the app: waiting for the browser, or failed (BL-033).
    public private(set) var signInPhases: [ProviderID: SignInPhase] = [:]
    /// Short-message countdown triggers started automatically or manually (BL-034).
    public private(set) var triggerPhases: [ProviderID: CountdownTriggerPhase] = [:]

    /// Minimum spacing between automatic countdown triggers per provider so a stuck/unrecognized reset never loops.
    public static let autoTriggerCooldownSeconds: TimeInterval = 30 * 60
    /// Wait past `QuotaWindow.rollingResetTolerance` (5 min) before confirming that a tiny trigger message started
    /// the countdown when the immediate refresh still rounds usage down to 100% (BL-032, BL-034).
    public static let triggerConfirmDelaySeconds: TimeInterval = QuotaWindow.rollingResetTolerance + 15

    public var onStatusSummaryChanged: (() -> Void)?
    /// Fired when a sign-in ended without success, so the UI can show the fallback (copy the command).
    public var onSignInFailed: ((ProviderID) -> Void)?
    /// Fired when a single provider finishes refreshing (nil error = success), enabling per-provider wake retries (R4-11).
    public var onProviderRefreshCompleted: ((ProviderID, ProviderError?) -> Void)?
    /// Fired after each clock tick moves `now`, so views outside SwiftUI (the menu bar strip, its tooltip) follow the
    /// same minute-by-minute countdown as the widget instead of waiting for the next refresh (BL-024, B19-CLOCK).
    public var onClockTick: (() -> Void)?

    private static let logger = Logger(subsystem: AppIdentity.defaultBundleIdentifier, category: "Refresh")

    private let providers: [ProviderID: any UsageProvider]
    private let cacheStore: any UsageCacheStoring
    private let clock: @Sendable () -> Date
    private let isProviderInstalled: @Sendable (ProviderID) -> Bool
    private var providerTasks: [ProviderID: Task<Void, Never>] = [:]
    private var providerGenerations: [ProviderID: UInt64] = [:]
    @ObservationIgnored private var signInTasks: [ProviderID: Task<Void, Never>] = [:]
    @ObservationIgnored private var signInGenerations: [ProviderID: UInt64] = [:]
    @ObservationIgnored private var triggerTasks: [ProviderID: Task<Void, Never>] = [:]
    @ObservationIgnored private var triggerGenerations: [ProviderID: UInt64] = [:]
    @ObservationIgnored private var triggerIsManual: [ProviderID: Bool] = [:]
    /// Cooldown timestamp saved before a trigger attempt starts so explicit cancellation restores it (`SA-02`).
    @ObservationIgnored private var triggerPreviousCooldownDate: [ProviderID: Date?] = [:]
    /// `.triggered(at:)` dates that already had their one confirm refresh dispatched (`SA-01`, mirroring `handledResetDates`).
    @ObservationIgnored private var handledTriggerConfirmAt: [ProviderID: Date] = [:]
    /// Providers that have completed at least one live fetch in this session (prevents auto-triggering on stale cache).
    @ObservationIgnored private var liveFetchedProviders: Set<ProviderID> = []
    @ObservationIgnored nonisolated(unsafe) private var refreshTimer: Timer?
    @ObservationIgnored nonisolated(unsafe) private var clockTimer: Timer?
    @ObservationIgnored nonisolated(unsafe) private var resetRefreshTimer: Timer?
    @ObservationIgnored nonisolated(unsafe) private var triggerConfirmTimer: Timer?
    /// The reset date the pending `resetRefreshTimer` follows, so unrelated reconciles keep the timer as is.
    @ObservationIgnored private var resetRefreshTarget: Date?
    /// The confirm fire date the pending `triggerConfirmTimer` follows.
    @ObservationIgnored private var triggerConfirmTarget: Date?
    /// Reset dates already followed by their one extra refresh, per provider (F-08).
    @ObservationIgnored private var handledResetDates: [ProviderID: Set<Date>] = [:]
    /// When the request behind each provider's current snapshot started: a reset that passed while that request was
    /// in flight may not be reflected in it, so it still counts as due (F-08).
    @ObservationIgnored private var snapshotRequestedAt: [ProviderID: Date] = [:]
    /// Latest refresh error per provider, kept across disable/re-enable until a fresh snapshot succeeds so a stale
    /// cached tile never reverts to normal color without a new reading (BL-031 P1-02).
    @ObservationIgnored private var lastRefreshErrors: [ProviderID: ProviderError] = [:]
    private var desiredClockActive = false
    private var desiredRefreshActive = false
    private var clockTimerActive = false
    private var currentClockInterval: TimeInterval?
    private var refreshTimerActive = false
    private var refreshIntervalObserverID: UInt64?
    private var autoTriggerObserverID: UInt64?
    private var hasDirtyCache = false
    private var isShutDown = false
    /// Fetch tasks created and finished so far. Lets the state-machine property tests wait until every fetch has
    /// landed before checking invariants (BL-020); never read by the app.
    @ObservationIgnored private(set) var fetchTasksStarted = 0
    @ObservationIgnored private(set) var fetchTasksSettled = 0
    @ObservationIgnored private(set) var triggerTasksStarted = 0
    @ObservationIgnored private(set) var triggerTasksSettled = 0

    public init(
        providers: [any UsageProvider]? = nil,
        preferences: AppPreferences = AppPreferences(),
        cacheStore: any UsageCacheStoring = UsageCacheStore(),
        clock: @escaping @Sendable () -> Date = { Date() },
        isProviderInstalled: @escaping @Sendable (ProviderID) -> Bool = { CLIEnvironment.findExecutable(named: $0.cliName) != nil },
        autoStartTimers: Bool = true
    ) {
        let resolvedProviders = providers ?? ProviderRegistry.makeDefaultProviders()
        // Deduplicate by ProviderID preserving first registration order (R2-23).
        var seen: Set<ProviderID> = []
        var orderedIDs: [ProviderID] = []
        var providerMap: [ProviderID: any UsageProvider] = [:]
        for p in resolvedProviders where seen.insert(p.id).inserted {
            orderedIDs.append(p.id)
            providerMap[p.id] = p
        }

        self.providerOrder = orderedIDs
        self.providers = providerMap
        self.preferences = preferences
        self.cacheStore = cacheStore
        self.clock = clock
        self.isProviderInstalled = isProviderInstalled
        self.now = clock()

        for id in providerOrder {
            self.states[id] = ProviderRuntimeState()
            self.providerGenerations[id] = 0
        }

        loadCache()
        refreshInstalledProviders()

        refreshIntervalObserverID = preferences.addRefreshIntervalObserver { [weak self] _ in
            guard let self, self.refreshTimerActive, !self.isShutDown else { return }
            self.restartAutoRefreshTimer()
        }
        autoTriggerObserverID = preferences.addAutoTriggerCountdownObserver { [weak self] enabled in
            self?.handleAutoTriggerPreferenceChanged(enabled)
        }

        if autoStartTimers {
            updateTimerLifecycle(clockActive: true, refreshActive: true, refreshIfStale: false)
        }
    }

    deinit {
        let ct = clockTimer
        let rt = refreshTimer
        let rrt = resetRefreshTimer
        let tct = triggerConfirmTimer
        if Thread.isMainThread {
            ct?.invalidate()
            rt?.invalidate()
            rrt?.invalidate()
            tct?.invalidate()
        } else {
            DispatchQueue.main.async {
                ct?.invalidate()
                rt?.invalidate()
                rrt?.invalidate()
                tct?.invalidate()
            }
        }
    }

    // MARK: - Derived Read Properties (Scoped Strictly to Enabled Providers)

    /// Registered providers that are currently enabled in user preferences, preserving canonical display order.
    public var enabledProviderOrder: [ProviderID] {
        providerOrder.filter { preferences.isProviderEnabled($0) }
    }

    public var areAllProvidersEnabled: Bool {
        !providerOrder.isEmpty && enabledProviderOrder.count == providerOrder.count
    }

    public func isProviderEnabled(_ id: ProviderID) -> Bool {
        preferences.isProviderEnabled(id)
    }

    /// Re-checks which CLIs are installed (cheap file checks): on menu open and with each automatic refresh round.
    public func refreshInstalledProviders() {
        let found = Set(providerOrder.filter(isProviderInstalled))
        if found != installedProviders {
            installedProviders = found
        }
    }

    /// Service name for the "监控服务" menus, marked when its CLI is not installed on this Mac.
    public func providerMenuTitle(_ id: ProviderID) -> String {
        installedProviders.contains(id) ? id.displayName : "\(id.displayName)（未安装）"
    }

    public func state(for id: ProviderID) -> ProviderRuntimeState {
        states[id] ?? ProviderRuntimeState()
    }

    public var isAnyRefreshing: Bool {
        enabledProviderOrder.contains { state(for: $0).isRefreshing }
    }

    public var failedProviderIDs: [ProviderID] {
        enabledProviderOrder.filter { state(for: $0).status.error != nil }
    }

    public var hasAnyError: Bool {
        !failedProviderIDs.isEmpty
    }

    public var hasMissingSnapshot: Bool {
        enabledProviderOrder.contains { states[$0]?.snapshot == nil }
    }

    public var oldestUpdatedAt: Date? {
        let dates = enabledProviderOrder.compactMap { states[$0]?.snapshot?.fetchedAt }
        return dates.min()
    }

    /// Status line shared by the menu header and the widget tooltips (BL-016): relative "updated X ago" time, led by
    /// which service failed when only some did.
    public var headerStatusText: String {
        let enabled = enabledProviderOrder
        if enabled.isEmpty {
            return Self.noServiceSelectedText
        }
        if isAnyRefreshing {
            return "刷新中…"
        }
        let failed = enabled.filter { state(for: $0).status.error != nil }
        if !failed.isEmpty {
            if failed.count == enabled.count {
                // Cached tiles may still be on screen: say how old they are.
                return oldestUpdatedAt == nil
                    ? "刷新失败"
                    : "刷新失败 · \(QuotaFormatter.formatRelativeUpdated(oldestUpdatedAt, now: now))"
            }
            let prefix = failed.count == 1 ? "\(failed[0].menuBarPrefix) 异常" : "部分异常"
            return "\(prefix) · \(QuotaFormatter.formatRelativeUpdated(oldestUpdatedAt, now: now))"
        }
        return QuotaFormatter.formatRelativeUpdated(oldestUpdatedAt, now: now)
    }

    public func refreshClockNow() {
        now = clock()
    }

    // MARK: - Provider Selection & Request Cancellation

    /// Enables or disables a single provider: disabling immediately cancels any in-flight request
    /// and prevents all future requests until re-enabled.
    public func setProviderEnabled(_ id: ProviderID, enabled: Bool, refreshIfEnabled: Bool = true) {
        guard !isShutDown else { return }
        let wasEnabled = preferences.isProviderEnabled(id)
        preferences.setProvider(id, enabled: enabled)
        let newlyEnabled: [ProviderID] = (!wasEnabled && enabled) ? [id] : []
        reconcileEnabledProviders(newlyEnabledIDs: newlyEnabled, refreshNewlyEnabled: refreshIfEnabled)
    }

    /// Enables or disables all registered providers and triggers fetches for newly enabled ones.
    public func setAllProvidersEnabled(_ enabled: Bool, refreshNewlyEnabled: Bool = true) {
        guard !isShutDown else { return }
        if enabled {
            let newlyEnabled = providerOrder.filter { !preferences.isProviderEnabled($0) }
            preferences.enabledProviders = Set(providerOrder)
            reconcileEnabledProviders(newlyEnabledIDs: newlyEnabled, refreshNewlyEnabled: refreshNewlyEnabled)
        } else {
            preferences.enabledProviders = []
            reconcileEnabledProviders(newlyEnabledIDs: [], refreshNewlyEnabled: false)
        }
    }

    private func reconcileEnabledProviders(newlyEnabledIDs: [ProviderID], refreshNewlyEnabled: Bool) {
        for id in providerOrder where !preferences.isProviderEnabled(id) {
            cancelSignIn(id)
            cancelTrigger(id)
            liveFetchedProviders.remove(id)
            handledTriggerConfirmAt[id] = nil
            if let task = providerTasks[id] {
                task.cancel()
                providerTasks[id] = nil
                providerGenerations[id] = (providerGenerations[id] ?? 0) &+ 1
                handledResetDates[id] = nil
            }
            var st = state(for: id)
            st.isRefreshing = false
            if st.status == .loading || st.status.error != nil {
                st.status = st.snapshot != nil ? .ready : .idle
            }
            states[id] = st
        }

        for id in newlyEnabledIDs where preferences.isProviderEnabled(id) {
            if let retainedError = lastRefreshErrors[id] {
                var st = state(for: id)
                st.status = .error(retainedError)
                states[id] = st
            }
        }

        if refreshNewlyEnabled {
            for id in newlyEnabledIDs where preferences.isProviderEnabled(id) {
                refreshProvider(id, force: false)
            }
        }

        if !isAnyRefreshing {
            persistCacheIfDirty()
        }
        reconcileTimers()
        onStatusSummaryChanged?()
    }

    // MARK: - One-Click Sign-In (BL-033)

    /// Whether a click should sign in right here: a login problem of a service that supports it.
    public func canSignIn(_ id: ProviderID, for error: ProviderError) -> Bool {
        error.kind == .authRequired && providers[id]?.supportsSignIn == true
    }

    /// Starts the CLI's browser sign-in. Called again while one is waiting, it starts over (the page was closed).
    /// Refreshes of this service pause until it ends, then run once to show the result.
    public func signIn(_ id: ProviderID) {
        guard !isShutDown, preferences.isProviderEnabled(id), let provider = providers[id], provider.supportsSignIn else { return }
        cancelSignIn(id)
        cancelTrigger(id)
        cancelInFlightRefresh(id)
        let generation = signInGenerations[id] ?? 0
        signInPhases[id] = .waiting
        onStatusSummaryChanged?()
        signInTasks[id] = Task { [weak self] in
            var failure: ProviderError?
            do {
                try await provider.signIn()
            } catch let error as ProviderError {
                failure = error
            } catch {
                failure = ProviderError(provider: id, kind: .processFailed, userMessage: "登录没有完成", diagnosticDetail: error.localizedDescription)
            }
            self?.finishSignIn(id, generation: generation, failure: failure)
        }
    }

    private func finishSignIn(_ id: ProviderID, generation: UInt64, failure: ProviderError?) {
        guard !isShutDown, signInGenerations[id] ?? 0 == generation else { return }
        signInTasks[id] = nil
        signInPhases[id] = failure.map(SignInPhase.failed)
        // Also after a failure: the user may have signed in elsewhere meanwhile, and success clears the failed phase.
        refreshProvider(id, force: true, isManual: true)
        if failure != nil { onSignInFailed?(id) }
    }

    /// Stops a waiting sign-in and forgets a failed one. The superseded task's result is ignored.
    private func cancelSignIn(_ id: ProviderID) {
        signInGenerations[id] = (signInGenerations[id] ?? 0) &+ 1
        signInTasks[id]?.cancel()
        signInTasks[id] = nil
        signInPhases[id] = nil
    }

    // MARK: - Short-Message Countdown Trigger (BL-034)

    public func supportsCountdownTrigger(_ id: ProviderID) -> Bool {
        providers[id]?.supportsCountdownTrigger == true
    }

    public func triggerEligibility(for id: ProviderID) -> CountdownTriggerEligibility {
        let st = state(for: id)
        return QuotaTriggerPolicy.eligibility(for: st.snapshot, error: st.status.error)
    }

    /// Whether a `.triggered(at:)` phase has passed the 5-minute confirm window (`SA-03` / `UA-02`).
    /// Reads observable `now` so SwiftUI views re-evaluate on clock ticks, and `max(now, clock())` so mock-clock
    /// tests see elapsed time immediately.
    public func isTriggeredOverdue(_ id: ProviderID) -> Bool {
        guard case let .triggered(at) = triggerPhases[id] else { return false }
        let effectiveNow = max(now, clock())
        return effectiveNow.timeIntervalSince(at) >= Self.triggerConfirmDelaySeconds
    }

    /// Whether a manual click on the untouched 5-hour tile (or menu item) should send a short trigger message right now.
    public func canManuallyTriggerCountdown(_ id: ProviderID) -> Bool {
        guard !isShutDown,
              preferences.isProviderEnabled(id),
              providers[id]?.supportsCountdownTrigger == true,
              signInPhases[id] != .waiting,
              triggerEligibility(for: id) == .eligible
        else { return false }
        switch triggerPhases[id] {
        case .triggering:
            return false
        case .triggered:
            return isTriggeredOverdue(id)
        case nil, .failed:
            return true
        }
    }

    /// One-shot confirm refresh for providers whose `.triggered(at:)` passed the confirm window (e.g. menu opened
    /// while timers were inactive in menu-bar-icon-only mode, `SA-03` / `UA-02`).
    public func refreshOverdueTriggeredProviders() {
        guard !isShutDown else { return }
        let instant = clock()
        now = instant
        for id in enabledProviderOrder {
            guard case let .triggered(at) = triggerPhases[id],
                  at.addingTimeInterval(Self.triggerConfirmDelaySeconds) <= instant,
                  handledTriggerConfirmAt[id] != at,
                  !state(for: id).isRefreshing
            else { continue }
            handledTriggerConfirmAt[id] = at
            refreshProvider(id, force: false)
        }
    }

    /// Sends a short isolated message via `id`'s CLI to start its untouched 5-hour quota countdown.
    /// Automatic triggers respect the menu toggle, active session/timers, and a 30-minute per-provider cooldown.
    public func triggerCountdown(_ id: ProviderID, isManual: Bool = true) {
        guard !isShutDown,
              preferences.isProviderEnabled(id),
              let provider = providers[id],
              provider.supportsCountdownTrigger,
              signInPhases[id] != .waiting,
              triggerEligibility(for: id) == .eligible,
              triggerPhases[id]?.isTriggering != true
        else { return }

        let currentNow = clock()
        if case let .triggered(at) = triggerPhases[id],
           currentNow.timeIntervalSince(at) < Self.triggerConfirmDelaySeconds
        {
            return
        }

        if !isManual {
            guard preferences.autoTriggerCountdown, refreshTimerActive else { return }
            if let last = preferences.lastCountdownTriggerDate(for: id) {
                let elapsed = currentNow.timeIntervalSince(last)
                guard elapsed >= Self.autoTriggerCooldownSeconds || elapsed < -Self.autoTriggerCooldownSeconds else {
                    return
                }
            }
        }

        cancelInFlightRefresh(id)
        handledTriggerConfirmAt[id] = nil
        triggerPreviousCooldownDate[id] = preferences.lastCountdownTriggerDate(for: id)
        preferences.setLastCountdownTriggerDate(currentNow, for: id)
        preferences.setLastCountdownTriggerSuccessDate(nil, for: id)

        let nextGen = (triggerGenerations[id] ?? 0) &+ 1
        triggerGenerations[id] = nextGen
        triggerIsManual[id] = isManual
        triggerPhases[id] = .triggering
        reconcileTriggerConfirmTimer()
        onStatusSummaryChanged?()

        triggerTasksStarted += 1
        triggerTasks[id] = Task { [weak self] in
            var failure: ProviderError?
            do {
                try await provider.triggerCountdown()
            } catch let error as ProviderError {
                failure = error
            } catch is CancellationError {
                failure = ProviderError(provider: id, kind: .cancelled, userMessage: "已取消 \(id.displayName) 触发计时")
            } catch {
                failure = ProviderError.classifyFailure(provider: id, rawDetail: error.localizedDescription)
            }
            self?.finishTrigger(id, generation: nextGen, isManual: isManual, failure: failure)
            self?.triggerTasksSettled += 1
        }
    }

    private func finishTrigger(_ id: ProviderID, generation: UInt64, isManual: Bool, failure: ProviderError?) {
        guard !isShutDown, preferences.isProviderEnabled(id), triggerGenerations[id] == generation else { return }
        triggerTasks[id] = nil
        triggerIsManual[id] = nil
        let priorCooldown = triggerPreviousCooldownDate.removeValue(forKey: id) ?? nil

        if let failure {
            if failure.kind == .cancelled {
                // SA-02: explicit cancellation restores prior cooldown so sleep/toggle-off never burns 30m cooldown.
                preferences.setLastCountdownTriggerDate(priorCooldown, for: id)
                triggerPhases[id] = nil
                reconcileTriggerConfirmTimer()
                onStatusSummaryChanged?()
                return
            }
            let detail = failure.diagnosticDetail ?? "(no detail)"
            Self.logger.warning(
                "Provider \(id.rawValue, privacy: .public) countdown trigger failed [\(failure.kind.rawValue, privacy: .public)]: \(detail, privacy: .private)"
            )
            triggerPhases[id] = .failed(failure)
            reconcileTriggerConfirmTimer()
            onStatusSummaryChanged?()
            if failure.kind == .authRequired {
                refreshProvider(id, force: true, isManual: isManual)
            }
            return
        }

        let instant = clock()
        now = instant
        handledTriggerConfirmAt[id] = nil
        preferences.setLastCountdownTriggerDate(instant, for: id)
        preferences.setLastCountdownTriggerSuccessDate(instant, for: id)
        triggerPhases[id] = .triggered(at: instant)
        reconcileTriggerConfirmTimer()
        onStatusSummaryChanged?()
        refreshProvider(id, force: true, isManual: isManual)
    }

    private func cancelTrigger(_ id: ProviderID, keepTriggeredState: Bool = false) {
        let hadRunningTask = triggerTasks[id] != nil
        if hadRunningTask {
            if let prior = triggerPreviousCooldownDate.removeValue(forKey: id) {
                preferences.setLastCountdownTriggerDate(prior, for: id)
            }
        }
        if keepTriggeredState {
            guard hadRunningTask else { return }
            triggerGenerations[id] = (triggerGenerations[id] ?? 0) &+ 1
            triggerTasks[id]?.cancel()
            triggerTasks[id] = nil
            triggerIsManual[id] = nil
            if triggerPhases[id]?.isTriggering == true {
                triggerPhases[id] = nil
            }
            reconcileTriggerConfirmTimer()
            return
        }
        triggerPreviousCooldownDate.removeValue(forKey: id)
        handledTriggerConfirmAt[id] = nil
        preferences.setLastCountdownTriggerSuccessDate(nil, for: id)
        triggerGenerations[id] = (triggerGenerations[id] ?? 0) &+ 1
        triggerTasks[id]?.cancel()
        triggerTasks[id] = nil
        triggerIsManual[id] = nil
        triggerPhases[id] = nil
        reconcileTriggerConfirmTimer()
    }

    /// Maximum age of an already-fetched snapshot to auto-trigger immediately when toggling「自动触发」ON (`SA-05`).
    static let immediateAutoTriggerMaxSnapshotAge: TimeInterval = 60

    /// Evaluates auto-trigger for currently eligible providers (called when the toggle turns on, or right after
    /// `refreshTimerActive` becomes true on that toggle in menu-bar-icon-only mode, `RU-01`).
    public func evaluateAutoTriggerNow() {
        guard !isShutDown, preferences.autoTriggerCountdown, refreshTimerActive else { return }
        let currentNow = clock()
        for id in enabledProviderOrder {
            guard triggerEligibility(for: id) == .eligible else { continue }
            if liveFetchedProviders.contains(id),
               let snap = state(for: id).snapshot,
               currentNow.timeIntervalSince(snap.fetchedAt) < Self.immediateAutoTriggerMaxSnapshotAge
            {
                triggerCountdown(id, isManual: false)
            } else if !state(for: id).isRefreshing,
                      signInPhases[id] != .waiting,
                      triggerPhases[id] == nil
            {
                refreshProvider(id, force: false)
            }
        }
    }

    private func handleAutoTriggerPreferenceChanged(_ enabled: Bool) {
        guard !isShutDown else { return }
        if enabled {
            evaluateAutoTriggerNow()
        } else {
            for id in providerOrder where triggerIsManual[id] == false && triggerPhases[id]?.isTriggering == true {
                cancelTrigger(id, keepTriggeredState: true)
            }
        }
        onStatusSummaryChanged?()
    }

    // MARK: - Refresh Orchestration (Generation-Guarded Per-Provider Tasks, R2-23)

    public func refreshAll(force: Bool = false, isManual: Bool = false) {
        guard !isShutDown else { return }
        refreshInstalledProviders()
        for id in enabledProviderOrder {
            refreshProvider(id, force: force, isManual: isManual)
        }
        // A full round just started (launch, manual, wake-time stale check or the timer itself): the next automatic
        // round is a full interval away, not aligned to the age of the data it is replacing (BL-026 RR-01).
        if refreshTimerActive {
            restartAutoRefreshTimer()
        }
    }

    public func refreshProvider(_ id: ProviderID, force: Bool = true, isManual: Bool = false) {
        guard !isShutDown, preferences.isProviderEnabled(id), let provider = providers[id] else { return }
        // Hold off while login or countdown trigger is running its CLI process (BL-033, BL-034).
        guard signInPhases[id] != .waiting, triggerPhases[id]?.isTriggering != true else { return }
        if isManual {
            provider.prepareForManualRetry()
        }
        var current = state(for: id)
        if current.isRefreshing && !force {
            return
        }

        providerTasks[id]?.cancel()
        let nextGen = (providerGenerations[id] ?? 0) &+ 1
        providerGenerations[id] = nextGen

        current.isRefreshing = true
        if current.snapshot == nil {
            current.status = .loading
        }
        states[id] = current
        onStatusSummaryChanged?()
        let requestedAt = clock()

        let task = Task { [weak self] in
            do {
                let snapshot = try await provider.fetch()
                self?.handleProviderSuccess(id: id, generation: nextGen, snapshot: snapshot, requestedAt: requestedAt)
            } catch let error as ProviderError {
                if error.kind == .cancelled {
                    self?.handleProviderCancelled(id: id, generation: nextGen)
                } else {
                    self?.handleProviderFailure(id: id, generation: nextGen, error: error)
                }
            } catch is CancellationError {
                self?.handleProviderCancelled(id: id, generation: nextGen)
            } catch {
                let wrapped = ProviderError.classifyFailure(
                    provider: id,
                    rawDetail: error.localizedDescription
                )
                self?.handleProviderFailure(id: id, generation: nextGen, error: wrapped)
            }
            self?.fetchTasksSettled += 1
        }
        fetchTasksStarted += 1
        providerTasks[id] = task
    }

    private func handleProviderSuccess(id: ProviderID, generation: UInt64, snapshot: ProviderSnapshot, requestedAt: Date) {
        guard !isShutDown, preferences.isProviderEnabled(id), providerGenerations[id] == generation else { return }
        let hadRefreshError = lastRefreshErrors[id] != nil
        snapshotRequestedAt[id] = min(requestedAt, snapshot.fetchedAt)
        liveFetchedProviders.insert(id)
        lastRefreshErrors[id] = nil
        signInPhases[id] = nil
        handledTriggerConfirmAt[id] = nil
        let eligibility = QuotaTriggerPolicy.eligibility(for: snapshot, error: nil)
        let currentNow = clock()
        var shouldAutoTrigger = false
        switch eligibility {
        case .notNeeded, .blockedByExhaustedWindow:
            triggerPhases[id] = nil
            preferences.setLastCountdownTriggerSuccessDate(nil, for: id)
        case .eligible:
            // SA-04: clear a stale auth-failure trigger phase once authentication/refresh succeeds.
            if triggerPhases[id]?.failedError?.kind == .authRequired
                || (hadRefreshError && triggerPhases[id]?.failedError != nil)
            {
                triggerPhases[id] = nil
            }
            if case let .triggered(at) = triggerPhases[id] {
                if requestedAt >= at.addingTimeInterval(Self.triggerConfirmDelaySeconds) {
                    preferences.setLastCountdownTriggerSuccessDate(nil, for: id)
                    triggerPhases[id] = .failed(
                        ProviderError(
                            provider: id,
                            kind: .processFailed,
                            userMessage: "已发送触发消息，但倒计时尚未开始"
                        )
                    )
                }
            } else if triggerPhases[id] == nil,
                      let lastSuccess = preferences.lastCountdownTriggerSuccessDate(for: id),
                      lastSuccess <= currentNow,
                      currentNow.timeIntervalSince(lastSuccess) < Self.triggerConfirmDelaySeconds
            {
                // SA-02: restore `.triggered` only from a confirmed succeeded trigger, never a cancelled/failed attempt.
                triggerPhases[id] = .triggered(at: lastSuccess)
            } else if preferences.autoTriggerCountdown && refreshTimerActive {
                shouldAutoTrigger = true
            }
        }
        if var handled = handledResetDates[id] {
            let activeResetDates = Set(snapshot.groups.lazy.flatMap(\.windows).compactMap(\.resetState.date))
            handled.formIntersection(activeResetDates)
            handledResetDates[id] = handled.isEmpty ? nil : handled
        }
        var st = state(for: id)
        st.snapshot = snapshot
        st.status = .ready
        st.isRefreshing = false
        states[id] = st
        providerTasks[id] = nil
        hasDirtyCache = true
        now = currentNow
        onStatusSummaryChanged?()
        onProviderRefreshCompleted?(id, nil)
        reconcileClockTimerCadence()
        reconcileResetRefreshTimer()
        reconcileTriggerConfirmTimer()

        if !isAnyRefreshing {
            persistCacheIfDirty()
        }
        if shouldAutoTrigger {
            triggerCountdown(id, isManual: false)
        }
    }

    private func handleProviderFailure(id: ProviderID, generation: UInt64, error: ProviderError) {
        guard !isShutDown, preferences.isProviderEnabled(id), providerGenerations[id] == generation else { return }
        // The CLI usually forgets the end date together with the login; the last good reading still has it (BL-033).
        let error = error.addingLoginEndReason(
            LoginEndReason.infer(expectedEnd: states[id]?.snapshot?.loginExpiresAt, now: clock())
        )
        let detail = error.diagnosticDetail ?? "(no detail)"
        let reason = error.loginEndReason?.logLabel ?? "-"
        Self.logger.warning(
            "Provider \(id.rawValue, privacy: .public) refresh failed [\(error.kind.rawValue, privacy: .public), login end: \(reason, privacy: .public)]: \(detail, privacy: .private)"
        )
        lastRefreshErrors[id] = error
        var st = state(for: id)
        st.status = .error(error)
        st.isRefreshing = false
        states[id] = st
        providerTasks[id] = nil
        now = clock()
        reconcileTriggerConfirmTimer()
        onStatusSummaryChanged?()
        onProviderRefreshCompleted?(id, error)

        if !isAnyRefreshing {
            persistCacheIfDirty()
        }
    }

    private func handleProviderCancelled(id: ProviderID, generation: UInt64) {
        // Only clear `isRefreshing` if this task was NOT superseded by a newer generation.
        guard !isShutDown, preferences.isProviderEnabled(id), providerGenerations[id] == generation else { return }
        var st = state(for: id)
        st.isRefreshing = false
        if st.status == .loading {
            st.status = .idle
        }
        states[id] = st
        providerTasks[id] = nil
        reconcileTriggerConfirmTimer()
        onStatusSummaryChanged?()
        if !isAnyRefreshing {
            persistCacheIfDirty()
        }
    }

    /// Cancels all in-flight refreshes and in-flight triggers while preserving cached snapshots (sleep/lock, R3-07, BL-034).
    public func cancelInFlightRefreshes() {
        liveFetchedProviders.removeAll()
        var cancelledAny = false
        for id in providerOrder {
            if cancelInFlightRefresh(id) {
                cancelledAny = true
            }
            if triggerTasks[id] != nil {
                cancelTrigger(id, keepTriggeredState: true)
                cancelledAny = true
            }
        }
        if cancelledAny {
            onStatusSummaryChanged?()
        }
        if !isAnyRefreshing {
            persistCacheIfDirty()
        }
    }

    /// Cancels one service's refresh, if any, keeping its cached snapshot. Returns whether there was one.
    @discardableResult
    private func cancelInFlightRefresh(_ id: ProviderID) -> Bool {
        guard let task = providerTasks[id] else { return false }
        task.cancel()
        providerTasks[id] = nil
        providerGenerations[id] = (providerGenerations[id] ?? 0) &+ 1
        // The cancelled request may have been a reset or trigger-confirm refresh: let it run again on resume (BL-026, SA-01).
        handledResetDates[id] = nil
        handledTriggerConfirmAt[id] = nil
        var st = state(for: id)
        st.isRefreshing = false
        if st.status == .loading {
            st.status = .idle
        }
        states[id] = st
        return true
    }

    // MARK: - Unified Timer Lifecycle & Shutdown (R2-13, R2-23)

    /// Independently reconciles `clockTimer` (anything with a countdown on screen: the widget, or the menu bar strip
    /// since BL-024) and `refreshTimer` (widget or menu bar active).
    public func updateTimerLifecycle(
        clockActive: Bool,
        refreshActive: Bool,
        refreshIfStale: Bool
    ) {
        guard !isShutDown else { return }
        now = clock()

        desiredClockActive = clockActive
        desiredRefreshActive = refreshActive
        reconcileTimers()

        if refreshTimerActive && refreshIfStale {
            let intervalSeconds = TimeInterval(preferences.refreshIntervalMinutes * 60)
            let isStale: Bool
            if let oldest = oldestUpdatedAt {
                isStale = now.timeIntervalSince(oldest) >= intervalSeconds
            } else {
                isStale = true
            }
            if isStale || hasAnyError || hasMissingSnapshot {
                refreshAll(force: false)
            }
        }
    }

    private func reconcileTimers() {
        let hasEnabled = !enabledProviderOrder.isEmpty
        let effectiveClockActive = !isShutDown && desiredClockActive && hasEnabled
        let effectiveRefreshActive = !isShutDown && desiredRefreshActive && hasEnabled

        clockTimerActive = effectiveClockActive
        reconcileClockTimerCadence()

        if effectiveRefreshActive && !refreshTimerActive {
            refreshTimerActive = true
            restartAutoRefreshTimer()
        } else if !effectiveRefreshActive && refreshTimerActive {
            refreshTimerActive = false
            refreshTimer?.invalidate()
            refreshTimer = nil
        }
        reconcileResetRefreshTimer()
        reconcileTriggerConfirmTimer()
    }

    public func shutdown() {
        isShutDown = true
        desiredClockActive = false
        desiredRefreshActive = false
        clockTimerActive = false
        currentClockInterval = nil
        refreshTimerActive = false
        if let obsID = refreshIntervalObserverID {
            preferences.removeRefreshIntervalObserver(obsID)
            refreshIntervalObserverID = nil
        }
        if let obsID = autoTriggerObserverID {
            preferences.removeAutoTriggerCountdownObserver(obsID)
            autoTriggerObserverID = nil
        }
        clockTimer?.invalidate()
        clockTimer = nil
        refreshTimer?.invalidate()
        refreshTimer = nil
        resetRefreshTimer?.invalidate()
        resetRefreshTimer = nil
        resetRefreshTarget = nil
        triggerConfirmTimer?.invalidate()
        triggerConfirmTimer = nil
        triggerConfirmTarget = nil
        for task in providerTasks.values {
            task.cancel()
        }
        providerTasks.removeAll()
        for id in providerOrder {
            cancelSignIn(id)
            // RC-01: keep persisted `lastTriggerSuccessTimestamps` across clean quit/restart so `.triggered(at:)`
            // restores on relaunch within 5 minutes, while still cancelling any in-flight trigger & restoring cooldown.
            cancelTrigger(id, keepTriggeredState: true)
        }
        persistCacheIfDirty(synchronously: true)
    }

    // MARK: - Adaptive Timers (Minimal Idle Wakeups)

    /// Computes the widget clock interval from what is on screen:
    /// - `nil`: nothing time-based shown (no snapshot, no active `.scheduled` window) -> 0 wakeups.
    /// - `60s`: a reset < 24h away (1-minute tile precision), or data updated < 1h ago ("X分钟前" on hover, BL-016).
    /// - `600s`: otherwise (only hours change: resets >= 24h away, "X小时前").
    /// A 10s / 60s tolerance lets the system coalesce wakeups.
    public var desiredClockIntervalSeconds: TimeInterval? {
        guard !enabledProviderOrder.isEmpty else { return nil }
        let currentNow = now
        var minDelta: TimeInterval?
        for id in enabledProviderOrder {
            guard let groups = states[id]?.snapshot?.groups else { continue }
            for group in groups {
                for win in group.windows {
                    if case let .scheduled(date) = win.resetState,
                       Sanitizer.isValidEpoch(date.timeIntervalSince1970)
                    {
                        let delta = date.timeIntervalSince(currentNow)
                        if delta > 0 {
                            minDelta = min(minDelta ?? delta, delta)
                        }
                    }
                }
            }
        }
        var interval: TimeInterval? = minDelta.map { $0 >= 86_400 ? 600 : 60 }
        // Check the freshest enabled snapshot: Mini Card tooltips show each provider's own relative age (B20-MINIHELP),
        // so any provider < 1h old needs 60s cadence even when another provider is stale > 1h old (BL-025).
        if let newest = enabledProviderOrder.compactMap({ states[$0]?.snapshot?.fetchedAt }).max() {
            let relativeStep: TimeInterval = currentNow.timeIntervalSince(newest) < 3600 ? 60 : 600
            interval = min(interval ?? relativeStep, relativeStep)
        }
        return interval
    }

    private func reconcileClockTimerCadence() {
        guard !isShutDown, clockTimerActive, let targetInterval = desiredClockIntervalSeconds else {
            if clockTimer != nil {
                clockTimer?.invalidate()
                clockTimer = nil
                currentClockInterval = nil
            }
            return
        }
        if currentClockInterval == targetInterval, clockTimer != nil {
            return
        }
        clockTimer?.invalidate()
        currentClockInterval = targetInterval
        let timer = Timer(timeInterval: targetInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.isShutDown, self.clockTimerActive else { return }
                self.now = self.clock()
                self.reconcileClockTimerCadence()
                self.onClockTick?()
            }
        }
        timer.tolerance = targetInterval >= 600 ? 60.0 : 10.0
        RunLoop.main.add(timer, forMode: .common)
        clockTimer = timer
    }

    /// Shortest wait before the first automatic refresh of a restarted timer (BL-026).
    static let minimumFirstAutoRefreshDelay: TimeInterval = 60

    /// Delay before the first tick of a (re)started automatic refresh timer. Data that is not stale yet is refreshed
    /// when it turns one interval old (not a full interval after a wake / unlock, which let it age to almost two);
    /// stale or missing data waits a full interval, because `updateTimerLifecycle(refreshIfStale:)` covers it now,
    /// and so does a refresh already in flight (its result is about to make the data new).
    func firstAutoRefreshDelay(interval: TimeInterval, at instant: Date) -> TimeInterval {
        guard !isAnyRefreshing, let oldest = oldestUpdatedAt else { return interval }
        let untilDue = oldest.addingTimeInterval(interval).timeIntervalSince(instant)
        guard untilDue > 0, untilDue < interval else { return interval }
        return max(untilDue, Self.minimumFirstAutoRefreshDelay)
    }

    /// When the automatic refresh timer next fires, if it runs (exposed for tests).
    var scheduledAutoRefreshDate: Date? {
        refreshTimer?.fireDate
    }

    private func restartAutoRefreshTimer() {
        refreshTimer?.invalidate()
        let interval = TimeInterval(preferences.refreshIntervalMinutes * 60)
        let firstDelay = firstAutoRefreshDelay(interval: interval, at: clock())
        let timer = Timer(fire: Date().addingTimeInterval(firstDelay), interval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.isShutDown, self.refreshTimerActive else { return }
                self.refreshAll(force: false)
            }
        }
        timer.tolerance = max(5.0, interval * 0.15)
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
    }

    // MARK: - One Extra Refresh After a Quota Reset (F-08)

    /// Delay after a reset before refreshing: lets the service roll the window over, and spreads out providers.
    static let resetRefreshDelayRange: ClosedRange<TimeInterval> = 20...50

    /// Reset dates of provider `id`'s snapshot that passed at least `settle` seconds before `instant` and had not
    /// yet finished their rollover settle period when the request behind that snapshot started (F-08, BL-031 P1-03).
    /// A normal refresh fired shortly after reset (before `reset + lowerBound`) may still see the expired window;
    /// keeping the date due preserves the scheduled post-settle refresh, while a post-settle refresh consumes it.
    private func passedResetDates(for id: ProviderID, at instant: Date, settle: TimeInterval = 0) -> Set<Date> {
        guard let snapshot = states[id]?.snapshot else { return [] }
        let basis = snapshotRequestedAt[id] ?? snapshot.fetchedAt
        let settleCutoff = Self.resetRefreshDelayRange.lowerBound
        var dates: Set<Date> = []
        for window in snapshot.groups.lazy.flatMap(\.windows) {
            guard case let .scheduled(date) = window.resetState,
                  Sanitizer.isValidEpoch(date.timeIntervalSince1970),
                  date.addingTimeInterval(settle) <= instant,
                  date.addingTimeInterval(settleCutoff) > basis
            else { continue }
            dates.insert(date)
        }
        return dates
    }

    /// Enabled providers showing a window whose reset has passed (`Now`) that has not had its extra refresh yet.
    /// `settle` requires the reset to be at least that old, giving the service time to roll the window over.
    func providersDueForResetRefresh(at instant: Date, settle: TimeInterval = 0) -> [ProviderID] {
        enabledProviderOrder.filter { id in
            let handled = handledResetDates[id] ?? []
            return !passedResetDates(for: id, at: instant, settle: settle).isSubset(of: handled)
        }
    }

    /// When the pending one-shot reset refresh fires, if any (exposed for tests).
    var scheduledResetRefreshDate: Date? {
        resetRefreshTimer?.fireDate
    }

    /// Keeps one timer aimed just past the soonest reset of the enabled providers. It runs only while automatic refresh
    /// does (so never while asleep, locked or with every service off), and each reset triggers at most one refresh.
    private func reconcileResetRefreshTimer() {
        let currentNow = clock()
        var target: Date?
        if refreshTimerActive && !isShutDown {
            if !providersDueForResetRefresh(at: currentNow).isEmpty {
                target = currentNow
            } else {
                for id in enabledProviderOrder {
                    guard let groups = states[id]?.snapshot?.groups else { continue }
                    for window in groups.lazy.flatMap(\.windows) {
                        guard case let .scheduled(date) = window.resetState,
                              Sanitizer.isValidEpoch(date.timeIntervalSince1970),
                              date > currentNow
                        else { continue }
                        target = min(target ?? date, date)
                    }
                }
            }
        }

        guard let target else {
            resetRefreshTimer?.invalidate()
            resetRefreshTimer = nil
            resetRefreshTarget = nil
            return
        }
        if resetRefreshTimer != nil, let pending = resetRefreshTarget,
           pending == target || (pending <= currentNow && target == currentNow)
        {
            return
        }
        resetRefreshTimer?.invalidate()
        resetRefreshTarget = target
        let fireDate = target.addingTimeInterval(Double.random(in: Self.resetRefreshDelayRange))
        let timer = Timer(fire: fireDate, interval: 0, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.fireResetRefresh()
            }
        }
        timer.tolerance = 10
        RunLoop.main.add(timer, forMode: .common)
        resetRefreshTimer = timer
    }

    /// Refreshes the providers whose window just reset. `force: false` merges with an automatic refresh in flight.
    func fireResetRefresh() {
        resetRefreshTimer?.invalidate()
        resetRefreshTimer = nil
        resetRefreshTarget = nil
        guard !isShutDown, refreshTimerActive else { return }
        let instant = clock()
        now = instant
        // Resets younger than the minimum delay (another provider's, just passed) wait for their own timer. A provider
        // already refreshing is left unmarked: its result is re-checked when it lands (it may predate the reset).
        for id in providersDueForResetRefresh(at: instant, settle: Self.resetRefreshDelayRange.lowerBound)
        where !state(for: id).isRefreshing {
            handledResetDates[id, default: []].formUnion(
                passedResetDates(for: id, at: instant, settle: Self.resetRefreshDelayRange.lowerBound)
            )
            refreshProvider(id, force: false)
        }
        reconcileResetRefreshTimer()
    }

    // MARK: - Follow-Up Confirm Refresh After Countdown Trigger (BL-034)

    /// Minimum delay before firing an already-overdue trigger confirm (stays past AppDelegate's 2.5s wake debounce, SA-01).
    static let minimumTriggerConfirmDelaySeconds: TimeInterval = 5.0

    /// When the pending post-trigger confirm refresh is due (in `clock()` timebase, exposed for tests).
    var scheduledTriggerConfirmDate: Date? {
        triggerConfirmTimer != nil ? triggerConfirmTarget : nil
    }

    private func reconcileTriggerConfirmTimer() {
        let currentNow = clock()
        var target: Date?
        if refreshTimerActive && !isShutDown {
            for id in enabledProviderOrder {
                guard case let .triggered(at) = triggerPhases[id],
                      handledTriggerConfirmAt[id] != at,
                      !state(for: id).isRefreshing
                else { continue }
                let due = at.addingTimeInterval(Self.triggerConfirmDelaySeconds)
                target = min(target ?? due, due)
            }
        }
        guard let target else {
            triggerConfirmTimer?.invalidate()
            triggerConfirmTimer = nil
            triggerConfirmTarget = nil
            return
        }
        if triggerConfirmTimer != nil, let pending = triggerConfirmTarget,
           pending == target || (pending <= currentNow && target <= currentNow)
        {
            return
        }
        triggerConfirmTimer?.invalidate()
        triggerConfirmTarget = target
        // SA-01: schedule relative to wall-clock `Date()` (like `restartAutoRefreshTimer`) so past mock clocks
        // never spin RunLoop.main, and overdue wake confirms wait safely past the 2.5s Wi-Fi reconnect debounce.
        let delay = max(Self.minimumTriggerConfirmDelaySeconds, target.timeIntervalSince(currentNow))
        let timer = Timer(fire: Date().addingTimeInterval(delay), interval: 0, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.fireTriggerConfirmRefresh()
            }
        }
        timer.tolerance = 5
        RunLoop.main.add(timer, forMode: .common)
        triggerConfirmTimer = timer
    }

    /// Refreshes providers still waiting past the 5-minute settle window to confirm whether their countdown started.
    func fireTriggerConfirmRefresh() {
        triggerConfirmTimer?.invalidate()
        triggerConfirmTimer = nil
        triggerConfirmTarget = nil
        guard !isShutDown, refreshTimerActive else { return }
        let instant = clock()
        now = instant
        for id in enabledProviderOrder {
            guard case let .triggered(at) = triggerPhases[id],
                  at.addingTimeInterval(Self.triggerConfirmDelaySeconds) <= instant,
                  handledTriggerConfirmAt[id] != at,
                  !state(for: id).isRefreshing
            else { continue }
            handledTriggerConfirmAt[id] = at
            refreshProvider(id, force: false)
        }
        reconcileTriggerConfirmTimer()
    }

    // MARK: - Cache

    private func loadCache() {
        guard let cached = cacheStore.load() else { return }
        let currentNow = clock()
        for id in providerOrder {
            guard let snap = cached.snapshots[id], let provider = providers[id] else { continue }
            if let migrated = provider.migrateCachedSnapshot(snap) {
                states[id] = ProviderRuntimeState(snapshot: migrated, status: .ready, isRefreshing: false)
                if QuotaTriggerPolicy.eligibility(for: migrated, error: nil) == .eligible,
                   let lastSuccess = preferences.lastCountdownTriggerSuccessDate(for: id),
                   lastSuccess <= currentNow,
                   currentNow.timeIntervalSince(lastSuccess) < Self.triggerConfirmDelaySeconds
                {
                    triggerPhases[id] = .triggered(at: lastSuccess)
                }
                if migrated != snap {
                    hasDirtyCache = true
                }
            } else {
                hasDirtyCache = true
            }
        }
    }

    private func currentCachePayload() -> CachedUsageData {
        var snapshots: [ProviderID: ProviderSnapshot] = [:]
        for id in providerOrder {
            if let snap = states[id]?.snapshot {
                snapshots[id] = snap
            }
        }
        return CachedUsageData(snapshots: snapshots, savedAt: clock())
    }

    private func persistCacheIfDirty(synchronously: Bool = false) {
        guard hasDirtyCache else { return }
        let payload = currentCachePayload()
        guard !payload.snapshots.isEmpty else { return }
        hasDirtyCache = false
        if synchronously {
            cacheStore.saveSynchronously(payload)
        } else {
            cacheStore.saveAsync(payload)
        }
    }
}
