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

    public var onStatusSummaryChanged: (() -> Void)?
    /// Fired when a single provider finishes refreshing (nil error = success), enabling per-provider wake retries (R4-11).
    public var onProviderRefreshCompleted: ((ProviderID, ProviderError?) -> Void)?

    private static let logger = Logger(subsystem: AppIdentity.defaultBundleIdentifier, category: "Refresh")

    private let providers: [ProviderID: any UsageProvider]
    private let cacheStore: any UsageCacheStoring
    private let clock: @Sendable () -> Date
    private let isProviderInstalled: @Sendable (ProviderID) -> Bool
    private var providerTasks: [ProviderID: Task<Void, Never>] = [:]
    private var providerGenerations: [ProviderID: UInt64] = [:]
    @ObservationIgnored nonisolated(unsafe) private var refreshTimer: Timer?
    @ObservationIgnored nonisolated(unsafe) private var clockTimer: Timer?
    @ObservationIgnored nonisolated(unsafe) private var resetRefreshTimer: Timer?
    /// The reset date the pending `resetRefreshTimer` follows, so unrelated reconciles keep the timer as is.
    @ObservationIgnored private var resetRefreshTarget: Date?
    /// Reset dates already followed by their one extra refresh, per provider (F-08).
    @ObservationIgnored private var handledResetDates: [ProviderID: Set<Date>] = [:]
    /// When the request behind each provider's current snapshot started: a reset that passed while that request was
    /// in flight may not be reflected in it, so it still counts as due (F-08).
    @ObservationIgnored private var snapshotRequestedAt: [ProviderID: Date] = [:]
    private var desiredClockActive = false
    private var desiredRefreshActive = false
    private var clockTimerActive = false
    private var currentClockInterval: TimeInterval?
    private var refreshTimerActive = false
    private var refreshIntervalObserverID: UInt64?
    private var hasDirtyCache = false
    private var isShutDown = false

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

        if autoStartTimers {
            updateTimerLifecycle(clockActive: true, refreshActive: true, refreshIfStale: false)
        }
    }

    deinit {
        let ct = clockTimer
        let rt = refreshTimer
        let rrt = resetRefreshTimer
        if Thread.isMainThread {
            ct?.invalidate()
            rt?.invalidate()
            rrt?.invalidate()
        } else {
            DispatchQueue.main.async {
                ct?.invalidate()
                rt?.invalidate()
                rrt?.invalidate()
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

    public var hasPartialFailure: Bool {
        let enabled = enabledProviderOrder
        let errorCount = failedProviderIDs.count
        return errorCount > 0 && errorCount < enabled.count
    }

    public var hasMissingSnapshot: Bool {
        enabledProviderOrder.contains { states[$0]?.snapshot == nil }
    }

    public var oldestUpdatedAt: Date? {
        let dates = enabledProviderOrder.compactMap { states[$0]?.snapshot?.fetchedAt }
        return dates.min()
    }

    /// Status line shared by the menu header and the widget footer (BL-016): relative "updated X ago" time, led by
    /// which service failed when only some did.
    public var headerStatusText: String {
        let enabled = enabledProviderOrder
        if enabled.isEmpty {
            return "未选择服务"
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

    public var menuBarSummaryText: String {
        let enabled = enabledProviderOrder
        if enabled.isEmpty {
            return "已暂停"
        }
        var parts: [String] = []
        for id in enabled {
            let st = state(for: id)
            if let fiveHour = st.snapshot?.fiveHourRemainingPercent {
                let warn = st.status.error != nil ? "!" : ""
                parts.append("\(id.menuBarPrefix) \(fiveHour)%\(warn)")
            } else if st.status.error != nil {
                parts.append("\(id.menuBarPrefix) !")
            } else if st.isRefreshing {
                parts.append("\(id.menuBarPrefix) …")
            } else if st.snapshot != nil {
                parts.append("\(id.menuBarPrefix) --")
            }
        }
        if !parts.isEmpty {
            return parts.joined(separator: " · ")
        }
        return isAnyRefreshing ? "…" : "用量"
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

    /// Re-enables all registered providers and triggers fetches for newly enabled ones.
    public func enableAllProviders(refreshNewlyEnabled: Bool = true) {
        setAllProvidersEnabled(true, refreshNewlyEnabled: refreshNewlyEnabled)
    }

    private func reconcileEnabledProviders(newlyEnabledIDs: [ProviderID], refreshNewlyEnabled: Bool) {
        for id in providerOrder where !preferences.isProviderEnabled(id) {
            if let task = providerTasks[id] {
                task.cancel()
                providerTasks[id] = nil
                providerGenerations[id] = (providerGenerations[id] ?? 0) &+ 1
            }
            var st = state(for: id)
            st.isRefreshing = false
            if st.status == .loading || st.status.error != nil {
                st.status = st.snapshot != nil ? .ready : .idle
            }
            states[id] = st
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

    // MARK: - Refresh Orchestration (Generation-Guarded Per-Provider Tasks, R2-23)

    public func refreshAll(force: Bool = false, isManual: Bool = false) {
        guard !isShutDown else { return }
        refreshInstalledProviders()
        for id in enabledProviderOrder {
            refreshProvider(id, force: force, isManual: isManual)
        }
    }

    public func refreshProvider(_ id: ProviderID, force: Bool = true, isManual: Bool = false) {
        guard !isShutDown, preferences.isProviderEnabled(id), let provider = providers[id] else { return }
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
        }
        providerTasks[id] = task
    }

    private func handleProviderSuccess(id: ProviderID, generation: UInt64, snapshot: ProviderSnapshot, requestedAt: Date) {
        guard !isShutDown, preferences.isProviderEnabled(id), providerGenerations[id] == generation else { return }
        snapshotRequestedAt[id] = min(requestedAt, snapshot.fetchedAt)
        var st = state(for: id)
        st.snapshot = snapshot
        st.status = .ready
        st.isRefreshing = false
        states[id] = st
        providerTasks[id] = nil
        hasDirtyCache = true
        now = clock()
        onStatusSummaryChanged?()
        onProviderRefreshCompleted?(id, nil)
        reconcileClockTimerCadence()
        reconcileResetRefreshTimer()

        if !isAnyRefreshing {
            persistCacheIfDirty()
        }
    }

    private func handleProviderFailure(id: ProviderID, generation: UInt64, error: ProviderError) {
        guard !isShutDown, preferences.isProviderEnabled(id), providerGenerations[id] == generation else { return }
        let detail = error.diagnosticDetail ?? "(no detail)"
        Self.logger.warning(
            "Provider \(id.rawValue, privacy: .public) refresh failed [\(error.kind.rawValue, privacy: .public)]: \(detail, privacy: .private)"
        )
        var st = state(for: id)
        st.status = .error(error)
        st.isRefreshing = false
        states[id] = st
        providerTasks[id] = nil
        now = clock()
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
        onStatusSummaryChanged?()
        if !isAnyRefreshing {
            persistCacheIfDirty()
        }
    }

    /// Cancels all in-flight refreshes while preserving existing cached snapshots (used on sleep/lock, R3-07, R4-14).
    public func cancelInFlightRefreshes() {
        var cancelledAny = false
        for id in providerOrder {
            if let task = providerTasks[id] {
                cancelledAny = true
                task.cancel()
                providerTasks[id] = nil
                providerGenerations[id] = (providerGenerations[id] ?? 0) &+ 1
                var st = state(for: id)
                st.isRefreshing = false
                if st.status == .loading {
                    st.status = .idle
                }
                states[id] = st
            }
        }
        if cancelledAny {
            onStatusSummaryChanged?()
        }
        if !isAnyRefreshing {
            persistCacheIfDirty()
        }
    }

    // MARK: - Unified Timer Lifecycle & Shutdown (R2-13, R2-23)

    /// Independently reconciles `clockTimer` (widget visible only) and `refreshTimer` (widget or menu bar active).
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
    }

    public func pauseTimers() {
        updateTimerLifecycle(clockActive: false, refreshActive: false, refreshIfStale: false)
    }

    public func resumeTimers(refreshIfStale: Bool = true) {
        updateTimerLifecycle(clockActive: true, refreshActive: true, refreshIfStale: refreshIfStale)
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
        clockTimer?.invalidate()
        clockTimer = nil
        refreshTimer?.invalidate()
        refreshTimer = nil
        resetRefreshTimer?.invalidate()
        resetRefreshTimer = nil
        resetRefreshTarget = nil
        for task in providerTasks.values {
            task.cancel()
        }
        providerTasks.removeAll()
        persistCacheSynchronouslyIfDirty()
    }

    // MARK: - Adaptive Timers (Minimal Idle Wakeups)

    /// Computes the widget clock interval from what is on screen:
    /// - `nil`: nothing time-based shown (no snapshot, no active `.scheduled` window) -> 0 wakeups.
    /// - `60s`: a reset < 24h away (1-minute tile precision), or data updated < 1h ago ("X分钟前" footer, BL-016).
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
        if let oldest = oldestUpdatedAt {
            let relativeStep: TimeInterval = currentNow.timeIntervalSince(oldest) < 3600 ? 60 : 600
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
            }
        }
        timer.tolerance = targetInterval >= 600 ? 60.0 : 10.0
        RunLoop.main.add(timer, forMode: .common)
        clockTimer = timer
    }

    private func restartAutoRefreshTimer() {
        refreshTimer?.invalidate()
        let interval = TimeInterval(preferences.refreshIntervalMinutes * 60)
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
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

    /// Reset dates of provider `id`'s snapshot that passed at least `settle` seconds before `instant` and were still
    /// ahead when the request behind that snapshot started.
    private func passedResetDates(for id: ProviderID, at instant: Date, settle: TimeInterval = 0) -> Set<Date> {
        guard let snapshot = states[id]?.snapshot else { return [] }
        let basis = snapshotRequestedAt[id] ?? snapshot.fetchedAt
        var dates: Set<Date> = []
        for window in snapshot.groups.lazy.flatMap(\.windows) {
            guard case let .scheduled(date) = window.resetState,
                  Sanitizer.isValidEpoch(date.timeIntervalSince1970),
                  date.addingTimeInterval(settle) <= instant, date > basis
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
            handledResetDates[id] = passedResetDates(for: id, at: instant, settle: Self.resetRefreshDelayRange.lowerBound)
            refreshProvider(id, force: false)
        }
        reconcileResetRefreshTimer()
    }

    // MARK: - Cache

    private func loadCache() {
        guard let cached = cacheStore.load() else { return }
        for id in providerOrder {
            guard let snap = cached.snapshots[id], let provider = providers[id] else { continue }
            if let migrated = provider.migrateCachedSnapshot(snap) {
                states[id] = ProviderRuntimeState(snapshot: migrated, status: .ready, isRefreshing: false)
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

    private func persistCacheIfDirty() {
        guard hasDirtyCache else { return }
        let payload = currentCachePayload()
        guard !payload.snapshots.isEmpty else { return }
        hasDirtyCache = false
        cacheStore.saveAsync(payload)
    }

    private func persistCacheSynchronouslyIfDirty() {
        guard hasDirtyCache else { return }
        let payload = currentCachePayload()
        guard !payload.snapshots.isEmpty else { return }
        hasDirtyCache = false
        cacheStore.saveSynchronously(payload)
    }
}
