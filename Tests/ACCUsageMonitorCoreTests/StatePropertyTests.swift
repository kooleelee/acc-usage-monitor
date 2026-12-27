import Foundation
import CoreGraphics
import Testing
@testable import ACCUsageMonitorCore

// BL-020: state machines and settings — model-based random operation sequences checked against a small reference
// model after every step, plus finite-domain proofs for the shared menu and preferences.

// MARK: - Test doubles

/// A provider whose every fetch waits until the test resolves it, or the store cancels it. With
/// `ignoresCancellation` a cancelled fetch keeps running and may still reply later, like the Claude CLI run that is
/// never interrupted (BL-015) — the case the generation guard exists for.
private final class ControllableProvider: UsageProvider, @unchecked Sendable {
    let id: ProviderID
    let ignoresCancellation: Bool
    private let lock = NSLock()
    private var nextSerial = 0
    private var pending: [(serial: Int, continuation: CheckedContinuation<ProviderSnapshot, Error>)] = []
    private var cancelledEarly: Set<Int> = []
    private(set) var started = 0
    private(set) var registered = 0
    private(set) var resumed = 0
    private(set) var finished = 0

    init(id: ProviderID, ignoresCancellation: Bool = false) {
        self.id = id
        self.ignoresCancellation = ignoresCancellation
    }

    /// Ends every fetch still waiting (end of a sequence), so no continuation leaks.
    func drainAll() {
        for serial in pendingSerials { resolve(serial: serial, with: .failure(CancellationError())) }
    }

    var counts: (started: Int, registered: Int, resumed: Int, finished: Int) {
        lock.withLock { (started, registered, resumed, finished) }
    }

    var pendingSerials: [Int] {
        lock.withLock { pending.map(\.serial) }
    }

    func fetch() async throws -> ProviderSnapshot {
        let serial: Int = lock.withLock {
            started += 1
            nextSerial += 1
            return nextSerial
        }
        defer { lock.withLock { finished += 1 } }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<ProviderSnapshot, Error>) in
                let resumeNow: Bool = lock.withLock {
                    registered += 1
                    if cancelledEarly.remove(serial) != nil {
                        resumed += 1
                        return true
                    }
                    pending.append((serial, c))
                    return false
                }
                if resumeNow { c.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            if !self.ignoresCancellation {
                self.resolve(serial: serial, with: .failure(CancellationError()), markIfMissing: true)
            }
        }
    }

    /// Resolves the pending fetch `serial`; returns false when it is not pending.
    @discardableResult
    func resolve(serial: Int, with result: Result<ProviderSnapshot, Error>, markIfMissing: Bool = false) -> Bool {
        let continuation: CheckedContinuation<ProviderSnapshot, Error>? = lock.withLock {
            guard let index = pending.firstIndex(where: { $0.serial == serial }) else {
                if markIfMissing && serial > 0 { cancelledEarly.insert(serial) }
                return nil
            }
            resumed += 1
            return pending.remove(at: index).continuation
        }
        guard let continuation else { return false }
        continuation.resume(with: result)
        return true
    }

    /// Serial of the most recently started fetch.
    var lastSerial: Int { lock.withLock { nextSerial } }
}

private final class MemoryCache: UsageCacheStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var saved: CachedUsageData?
    var last: CachedUsageData? { lock.withLock { saved } }
    func load() -> CachedUsageData? { nil }
    func saveAsync(_ payload: CachedUsageData) { lock.withLock { saved = payload } }
    func saveSynchronously(_ payload: CachedUsageData) { lock.withLock { saved = payload } }
}

private func snapshot(_ id: ProviderID, serial: Int) -> ProviderSnapshot {
    ProviderSnapshot(
        providerID: id,
        groups: [QuotaGroup(id: "g", title: "G", windows: [
            QuotaWindow(id: "w", label: "5小时额度", shortLabel: "5小时", remainingFraction: 0.5, resetState: .unknown, windowMinutes: 300),
        ])],
        fetchedAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(serial))
    )
}

private func serial(of snap: ProviderSnapshot?) -> Int? {
    snap.map { Int($0.fetchedAt.timeIntervalSince1970 - 1_700_000_000) }
}

// MARK: - Reference model of the refresh state machine (what the UI promises, not how the store does it)

private enum ModelStatus: Equatable { case idle, loading, ready, error }

private struct ModelProvider {
    var enabled = true
    var refreshing = false
    /// The fetch whose result still counts; nil when none is outstanding.
    var current: Int?
    var snapshot: Int?
    var status: ModelStatus = .idle
    /// Latest refresh error retained across disable/re-enable until a fresh fetch succeeds (BL-031 P1-02).
    var hasRetainedError = false
    var expectedStarts = 0
}

private enum Op: CustomStringConvertible {
    case refresh(ProviderID, force: Bool)
    case refreshAll(force: Bool)
    case setEnabled(ProviderID, Bool, refresh: Bool)
    case setAll(Bool, refresh: Bool)
    case cancelInFlight
    case resolve(ProviderID, newest: Bool, outcome: Int) // 0 success, 1 failure, 2 CancellationError, 3 ProviderError.cancelled
    case shutdown

    var description: String {
        switch self {
        case let .refresh(id, force): return "refresh(\(id.rawValue), force: \(force))"
        case let .refreshAll(force): return "refreshAll(force: \(force))"
        case let .setEnabled(id, on, refresh): return "setEnabled(\(id.rawValue), \(on), refresh: \(refresh))"
        case let .setAll(on, refresh): return "setAll(\(on), refresh: \(refresh))"
        case .cancelInFlight: return "cancelInFlight"
        case let .resolve(id, newest, outcome): return "resolve(\(id.rawValue), newest: \(newest), outcome: \(outcome))"
        case .shutdown: return "shutdown"
        }
    }
}

@Suite("BL-020 Properties: state machines and settings", .serialized)
struct StatePropertyTests {

    @MainActor
    private func waitForQuiescence(_ store: UsageStore, _ providers: [ProviderID: ControllableProvider]) async -> Bool {
        for _ in 0..<2_000 {
            let counts = providers.values.map(\.counts)
            let started = counts.map(\.started).reduce(0, +)
            let finished = counts.map(\.finished).reduce(0, +)
            let settled = counts.allSatisfy { $0.registered == $0.started && $0.finished == $0.resumed }
            if settled && started == store.fetchTasksStarted && finished == store.fetchTasksSettled {
                return true
            }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return false
    }

    @Test("R2-23, R4-13/14, R3-07, BL-004, zero-requests rule: random refresh / toggle / cancel / reply sequences keep the store equal to the reference model — stale replies never land, disabled services never fetch")
    @MainActor
    func refreshStateMachine() async {
        let ids = ProviderID.allCases
        let sequences = max(1, PropertyConfig.scaled(30))
        // Coverage: the run must actually exercise replies that land and stale replies that must be dropped.
        var landed = 0
        var dropped = 0
        defer {
            #expect(landed > 0, "没有任何结果落地，属性测试是空转")
            #expect(dropped > 0, "没有出现过期结果，未覆盖乱序场景")
        }
        for seq in 0..<sequences {
            var rng = PRNG(seed: PropertyConfig.seed &+ 0x5EED &+ UInt64(seq))
            let testDefaults = TestDefaults()
            defer { testDefaults.remove() }
            let prefs = AppPreferences(defaults: testDefaults.defaults)
            prefs.enabledProviders = Set(ids)
            var providers: [ProviderID: ControllableProvider] = [:]
            let ignoresCancellation = rng.bool()
            for id in ids { providers[id] = ControllableProvider(id: id, ignoresCancellation: ignoresCancellation) }
            let cache = MemoryCache()
            let store = UsageStore(
                providers: ids.map { providers[$0]! }, preferences: prefs, cacheStore: cache,
                isProviderInstalled: { _ in true }, autoStartTimers: false
            )
            var model: [ProviderID: ModelProvider] = [:]
            for id in ids { model[id] = ModelProvider() }
            var shutDown = false
            var history: [String] = []

            func modelRefresh(_ id: ProviderID, force: Bool) {
                guard !shutDown, var m = model[id], m.enabled else { return }
                if m.refreshing && !force { return }
                m.expectedStarts += 1
                // At most one fetch per service starts within one operation, and every earlier one has started.
                m.current = providers[id]!.lastSerial + 1
                m.refreshing = true
                if m.snapshot == nil { m.status = .loading }
                model[id] = m
            }
            func modelDisable(_ id: ProviderID) {
                guard var m = model[id] else { return }
                m.enabled = false
                m.current = nil
                m.refreshing = false
                if m.status == .loading || m.status == .error { m.status = m.snapshot != nil ? .ready : .idle }
                model[id] = m
            }
            func modelRestoreRetainedError(_ id: ProviderID) {
                guard var m = model[id], m.enabled, m.hasRetainedError else { return }
                m.status = .error
                model[id] = m
            }

            let steps = rng.int(15...40)
            for _ in 0..<steps {
                let roll = rng.int(0...99)
                let id = rng.pick(ids)
                let op: Op
                switch roll {
                case 0..<18: op = .refresh(id, force: rng.bool())
                case 18..<26: op = .refreshAll(force: rng.bool())
                case 26..<40: op = .setEnabled(id, rng.bool(), refresh: rng.bool(0.7))
                case 40..<46: op = .setAll(rng.bool(), refresh: rng.bool(0.7))
                case 46..<52: op = .cancelInFlight
                case 52..<99: op = .resolve(id, newest: rng.bool(0.3), outcome: rng.pick([0, 0, 0, 1, 1, 2, 3]))
                default: op = .shutdown
                }
                history.append(op.description)

                let before = ids.map { (store.state(for: $0), providers[$0]!.counts.started) }
                switch op {
                case let .refresh(id, force):
                    modelRefresh(id, force: force)
                    store.refreshProvider(id, force: force)
                case let .refreshAll(force):
                    for i in ids { modelRefresh(i, force: force) }
                    store.refreshAll(force: force)
                case let .setEnabled(id, on, refresh):
                    if !shutDown {
                        if on {
                            let wasEnabled = model[id]!.enabled
                            model[id]!.enabled = true
                            if !wasEnabled {
                                modelRestoreRetainedError(id)
                                if refresh { modelRefresh(id, force: false) }
                            }
                        } else {
                            modelDisable(id)
                        }
                    }
                    store.setProviderEnabled(id, enabled: on, refreshIfEnabled: refresh)
                case let .setAll(on, refresh):
                    if !shutDown {
                        if on {
                            let newly = ids.filter { !model[$0]!.enabled }
                            for i in ids { model[i]!.enabled = true }
                            for i in newly { modelRestoreRetainedError(i) }
                            if refresh {
                                for i in newly { modelRefresh(i, force: false) }
                            }
                        } else {
                            for i in ids { modelDisable(i) }
                        }
                    }
                    store.setAllProvidersEnabled(on, refreshNewlyEnabled: refresh)
                case .cancelInFlight:
                    for i in ids where model[i]!.current != nil {
                        model[i]!.current = nil
                        model[i]!.refreshing = false
                        if model[i]!.status == .loading { model[i]!.status = .idle }
                    }
                    store.cancelInFlightRefreshes()
                case let .resolve(id, newest, outcome):
                    let p = providers[id]!
                    let serials = p.pendingSerials
                    guard let target = newest ? serials.last : serials.first else { break }
                    if !shutDown, var m = model[id], m.enabled, m.current == target {
                        landed += 1
                        switch outcome {
                        case 0: m.snapshot = target; m.status = .ready; m.hasRetainedError = false
                        case 1: m.status = .error; m.hasRetainedError = true
                        default: if m.status == .loading { m.status = .idle }
                        }
                        m.refreshing = false
                        m.current = nil
                        model[id] = m
                    } else {
                        dropped += 1
                    }
                    let result: Result<ProviderSnapshot, Error>
                    switch outcome {
                    case 0: result = .success(snapshot(id, serial: target))
                    case 1: result = .failure(ProviderError(provider: id, kind: .networkFailure, userMessage: "网络连接失败"))
                    case 2: result = .failure(CancellationError())
                    default: result = .failure(ProviderError(provider: id, kind: .cancelled, userMessage: "已取消"))
                    }
                    p.resolve(serial: target, with: result)
                case .shutdown:
                    shutDown = true
                    for i in ids { model[i]!.current = nil }
                    store.shutdown()
                }

                guard await waitForQuiescence(store, providers) else {
                    Issue.record("序列 \(seq) 未能静止：\(history)")
                    return
                }

                for (index, i) in ids.enumerated() {
                    let st = store.state(for: i)
                    let m = model[i]!
                    let p = providers[i]!.counts
                    let status: ModelStatus = {
                        switch st.status {
                        case .idle: return .idle
                        case .loading: return .loading
                        case .ready: return .ready
                        case .error: return .error
                        }
                    }()
                    var problems: [String] = []
                    if shutDown {
                        // INV-STORE-FROZEN: after shutdown nothing changes and nothing new is fetched.
                        if st != before[index].0 && op.description != "shutdown" { problems.append("关闭后状态仍变化") }
                        if p.started != before[index].1 { problems.append("关闭后仍发起请求") }
                    } else {
                        if prefs.isProviderEnabled(i) != m.enabled { problems.append("开关不一致") }
                        if st.isRefreshing != m.refreshing { problems.append("isRefreshing=\(st.isRefreshing) 期望 \(m.refreshing)") }
                        if status != m.status { problems.append("status=\(status) 期望 \(m.status)") }
                        if serial(of: st.snapshot) != m.snapshot { problems.append("快照=\(String(describing: serial(of: st.snapshot))) 期望 \(String(describing: m.snapshot))") }
                        if p.started != m.expectedStarts { problems.append("请求次数=\(p.started) 期望 \(m.expectedStarts)") }
                        // INV-STORE-1: a disabled service is never refreshing, loading or showing an error.
                        if !m.enabled && (st.isRefreshing || st.status == .loading || st.status.error != nil) { problems.append("停用服务仍有刷新态") }
                        // INV-STORE-2: loading only before the first data, and only while refreshing.
                        if st.status == .loading && (st.snapshot != nil || !st.isRefreshing) { problems.append("loading 与快照/刷新不一致") }
                    }
                    if !problems.isEmpty {
                        Issue.record("序列 \(seq)，\(i.rawValue)：\(problems.joined(separator: "；"))\n操作：\(history.joined(separator: " → "))")
                        return
                    }
                }
                if !shutDown {
                    // BL-004: the "all on" check mark mirrors the three switches.
                    if store.areAllProvidersEnabled != ids.allSatisfy({ model[$0]!.enabled }) {
                        Issue.record("序列 \(seq)：全部开启勾选不一致\n操作：\(history.joined(separator: " → "))")
                        return
                    }
                    // INV-CACHE-2: once nothing enabled is refreshing, the cache holds exactly what is on screen.
                    if !store.isAnyRefreshing {
                        let onScreen = ids.compactMap { i in store.state(for: i).snapshot.map { (i, $0) } }
                        let cached = cache.last?.snapshots ?? [:]
                        if Dictionary(uniqueKeysWithValues: onScreen) != cached {
                            Issue.record("序列 \(seq)：缓存与界面不一致\n操作：\(history.joined(separator: " → "))")
                            return
                        }
                    }
                }
            }
            if !shutDown { store.shutdown() }
            // Let cancelled fetches unwind before the next sequence.
            for p in providers.values { p.drainAll() }
            _ = await waitForQuiescence(store, providers)
        }
    }

    // MARK: Preferences (QUAL-1, V-06, BL-007 persistence)

    @Test("QUAL-1 / V-06: any sequence of interval choices stays within 1…120, persists the last value and notifies every observer once per real change")
    @MainActor
    func refreshIntervalObservers() {
        forAll(
            PropertyConfig.scaled(300),
            generate: { (rng: inout PRNG) -> [Int] in
                (0..<rng.int(0...20)).map { _ in rng.pick([Int.min, -5, 0, 1, 3, 5, 5, 10, 30, 120, 121, 500, Int.max, rng.int(-10...200)]) }
            },
            shrink: { Shrink.array($0) }
        ) { (values: [Int]) -> Bool in
            let testDefaults = TestDefaults()
            defer { testDefaults.remove() }
            let prefs = AppPreferences(defaults: testDefaults.defaults)
            var heardA: [Int] = []
            var heardB: [Int] = []
            prefs.addRefreshIntervalObserver { heardA.append($0) }
            prefs.addRefreshIntervalObserver { heardB.append($0) }
            var expected: [Int] = []
            var committed = prefs.refreshIntervalMinutes
            for v in values {
                prefs.refreshIntervalMinutes = v
                let clamped = AppPreferences.clampRefreshInterval(v)
                if clamped != committed {
                    expected.append(clamped)
                    committed = clamped
                }
                guard (1...120).contains(prefs.refreshIntervalMinutes) else { return false }
            }
            let reloaded = AppPreferences(defaults: testDefaults.defaults)
            return heardA == expected && heardB == expected && reloaded.refreshIntervalMinutes == committed
        }
    }

    @Test("BL-007 (proof): every set of services — and unknown leftovers in the stored list — survives a restart exactly")
    @MainActor
    func enabledProvidersPersistenceProof() {
        let all = ProviderID.allCases
        let subsets: [Set<ProviderID>] = (0..<(1 << all.count)).map { mask in
            Set(all.enumerated().filter { mask & (1 << $0.offset) != 0 }.map(\.element))
        }
        var cases: [(Set<ProviderID>, Bool)] = []
        for s in subsets { cases.append((s, false)); cases.append((s, true)) }
        proveForAll(cases) { (c: (Set<ProviderID>, Bool)) -> Bool in
            let testDefaults = TestDefaults()
            defer { testDefaults.remove() }
            let prefs = AppPreferences(defaults: testDefaults.defaults)
            prefs.enabledProviders = c.0
            if c.1 {
                let raw = (testDefaults.defaults.stringArray(forKey: AppPreferences.Keys.enabledProviders) ?? []) + ["gemini-legacy", ""]
                testDefaults.defaults.set(raw, forKey: AppPreferences.Keys.enabledProviders)
            }
            return AppPreferences(defaults: testDefaults.defaults, defaultEnabledProviders: { [] }).enabledProviders == c.0
        }
    }

    // MARK: Shared menu (F-11, BL-004, BL-019)

    @Test("F-11 / BL-004 / BL-034 (proof): for every combination of services, window level, card style, interval and toggles, each radio submenu has exactly one check, “全部开启” is checked only when all three are on, auto-trigger check mirrors preference, and refresh is offered only with a service on")
    @MainActor
    func sharedMenuProof() {
        let all = ProviderID.allCases
        var cases: [(Int, WidgetPinMode, WidgetCardStyle, Int, Bool, Bool, Bool)] = []
        for mask in 0..<(1 << all.count) {
            for pin in WidgetPinMode.allCases {
                for style in WidgetCardStyle.allCases {
                    for interval in AppPreferences.refreshIntervalPresets {
                        for visible in [false, true] {
                            for percent in [false, true] {
                                for autoTrigger in [false, true] {
                                    cases.append((mask, pin, style, interval, visible, percent, autoTrigger))
                                }
                            }
                        }
                    }
                }
            }
        }
        let testDefaults = TestDefaults()
        defer { testDefaults.remove() }
        let prefs = AppPreferences(defaults: testDefaults.defaults)
        let store = UsageStore(
            providers: all.map { ControllableProvider(id: $0) }, preferences: prefs, cacheStore: MemoryCache(),
            isProviderInstalled: { _ in true }, autoStartTimers: false
        )
        defer { store.shutdown() }
        proveForAll(cases) { (c: (Int, WidgetPinMode, WidgetCardStyle, Int, Bool, Bool, Bool)) -> Bool in
            let enabled = Set(all.enumerated().filter { c.0 & (1 << $0.offset) != 0 }.map(\.element))
            prefs.enabledProviders = enabled
            prefs.pinMode = c.1
            prefs.cardStyle = c.2
            prefs.refreshIntervalMinutes = c.3
            prefs.showPercentInMenuBar = c.5
            prefs.autoTriggerCountdown = c.6
            let entries = AppMenuModel.entries(store: store, isWidgetVisible: c.4)

            func submenu(_ title: String) -> [AppMenuEntry] {
                for e in entries { if case let .submenu(t, items) = e, t == title { return items } }
                return []
            }
            func checks(_ items: [AppMenuEntry]) -> [String] {
                items.compactMap { e in if case let .item(t, _, _, checked) = e, checked == true { return t }; return nil }
            }
            guard checks(submenu("窗口层级")) == [c.1.title],
                  checks(submenu("卡片样式")) == [c.2.title],
                  checks(submenu("自动刷新频率")) == ["每 \(c.3) 分钟"],
                  checks(submenu("满额触发计时")) == [c.6 ? "自动触发" : "仅手动触发"]
            else { return false }
            let services = checks(submenu("监控服务"))
            let expectedServices = all.filter(enabled.contains).map(\.displayName) + (enabled.count == all.count ? ["全部开启"] : [])
            guard services == expectedServices else { return false }
            guard case let .item(refreshTitle, _, refreshEnabled, _) = entries[0] else { return false }
            guard refreshTitle == "立即刷新", refreshEnabled == !enabled.isEmpty else { return false }
            // Top-level entries stay checkmark-free so the main menu width never expands.
            for e in entries {
                if case let .item(_, _, _, checked) = e, checked != nil { return false }
            }
            let titles = entries.compactMap(\.title)
            return titles.contains(c.4 ? "隐藏桌面小组件" : "显示桌面小组件") && titles.contains(c.5 ? "隐藏菜单栏额度" : "显示菜单栏额度")
        }
    }

    // MARK: Window geometry (F-12, F-15, V-14)

    @Test("F-15 / V-14: a widget that fits ends up fully inside one screen (with margin), is left alone when already there, and clamping twice changes nothing")
    func windowClamping() {
        forAll(
            PropertyConfig.scaled(2_000),
            generate: { (rng: inout PRNG) -> ([CGRect], CGRect) in
                // 1–3 screens side by side (possibly offset vertically or to the left of the main one).
                var screens: [CGRect] = []
                var x: CGFloat = CGFloat(rng.pick([0, -1_920, -2_560]))
                for _ in 0..<rng.int(1...3) {
                    let w = CGFloat(rng.pick([1_280, 1_440, 1_512, 1_920, 2_560]))
                    let h = CGFloat(rng.pick([800, 900, 982, 1_080, 1_440]))
                    screens.append(CGRect(x: x, y: CGFloat(rng.int(-400...400)), width: w, height: h))
                    x += w
                }
                let size = CGSize(width: CGFloat(rng.int(120...420)), height: CGFloat(rng.int(60...560)))
                let origin = CGPoint(x: CGFloat(rng.int(-6_000...8_000)), y: CGFloat(rng.int(-3_000...3_000)))
                return (screens, CGRect(origin: origin, size: size))
            }
        ) { (c: ([CGRect], CGRect)) -> Bool in
            let (screens, candidate) = c
            let margin = WidgetLayoutMetrics.clampMargin
            let once = WindowGeometry.clampedFrame(candidate, screens: screens)
            let twice = WindowGeometry.clampedFrame(once, screens: screens)
            guard once.size == candidate.size, once == twice else { return false }
            let insideSome = screens.contains { $0.insetBy(dx: margin, dy: margin).contains(once) }
            guard insideSome else { return false }
            if screens.contains(where: { $0.insetBy(dx: margin, dy: margin).contains(candidate) }) {
                return once == candidate
            }
            return true
        }
    }

    // MARK: Subprocess plumbing (R4-04 caps, R2-01 / R2-03 / QUAL-3 lifecycle)

    @Test("INV-BUF: the output cap keeps exactly the first N bytes, and reports “exceeded” exactly when bytes were dropped")
    func boundedBuffer() {
        forAll(
            PropertyConfig.scaled(1_500),
            generate: { (rng: inout PRNG) -> (Int, [Int]) in
                (rng.int(0...64), (0..<rng.int(0...10)).map { _ in rng.pick([0, 1, 3, 7, 16, 40]) })
            },
            shrink: { (c: (Int, [Int])) in Shrink.array(c.1).map { (c.0, $0) } }
        ) { (c: (Int, [Int])) -> Bool in
            let (cap, sizes) = c
            let buffer = BoundedDataBuffer(maxBytes: cap)
            var all = Data()
            var byte: UInt8 = 0
            var stored = 0
            for size in sizes {
                var chunk = Data()
                for _ in 0..<size { chunk.append(byte); byte &+= 1 }
                all.append(chunk)
                let dropped = buffer.append(chunk)
                // A chunk reports "exceeded" exactly when part of it could not be stored.
                guard dropped == (stored + size > cap) else { return false }
                stored = min(cap, stored + size)
            }
            let snap = buffer.snapshot()
            return snap.data == all.prefix(cap) && snap.exceeded == (all.count > cap)
        }
    }

    @Test("R2-01 / R2-03 / QUAL-3 (proof): the first stop reason always wins, whatever order start / completion / timeout / cancel / overflow / reap arrive in — every sequence of up to 5 calls")
    func terminationGuardProof() {
        enum Call: CaseIterable { case start, complete, timeout, cancel, overflow, reaped }
        var sequences: [[Call]] = [[]]
        var frontier: [[Call]] = [[]]
        for _ in 0..<5 {
            frontier = frontier.flatMap { s in Call.allCases.map { s + [$0] } }
            sequences += frontier
        }
        proveForAll(sequences) { (calls: [Call]) -> Bool in
            let guardian = ProcessTerminationGuard(process: Process())
            var expected: ProcessTerminationGuard.StopReason = .none
            for call in calls {
                let reason: ProcessTerminationGuard.StopReason?
                switch call {
                case .start: guardian.markStarted(); reason = nil
                case .complete: _ = guardian.markLogicalCompletion(); reason = .completed
                case .timeout: guardian.abort(reason: .timeout); reason = .timeout
                case .cancel: guardian.abort(reason: .cancelled); reason = .cancelled
                case .overflow: guardian.abort(reason: .outputLimitExceeded); reason = .outputLimitExceeded
                case .reaped: guardian.markReaped(); reason = nil
                }
                if expected == .none, let reason { expected = reason }
            }
            return guardian.stopReason == expected
        }
    }

    // MARK: Paths and cache (V-11, R2-08, R4-07, R2-06, R2-11)

    @Test("V-11: any path with a `..` component is refused before it is ever resolved, wherever the component sits")
    func traversalIsRefused() {
        forAll(
            PropertyConfig.scaled(800),
            generate: { (rng: inout PRNG) -> [String] in
                var parts = (0..<rng.int(1...6)).map { _ in rng.pick(["opt", "homebrew", "bin", "usr", ".", "codex", "Users", "x y", "..."]) }
                parts.insert("..", at: rng.int(0...parts.count))
                return parts
            },
            shrink: { (parts: [String]) in Shrink.array(parts).filter { $0.contains("..") } }
        ) { (parts: [String]) -> Bool in
            let path = "/" + parts.joined(separator: "/")
            return CLIEnvironment.validateExecutablePath(path) == nil && CLIEnvironment.safeCanonicalDirectory(path) == nil
        }
    }

    @Test("R2-08 / R4-07: everything under a temporary folder counts as temporary whatever its letter case, and look-alike names do not")
    func temporaryFolders() {
        let temps = ["/tmp", "/private/tmp", "/var/tmp", "/private/var/tmp", "/var/folders", "/private/var/folders"]
        forAll(
            PropertyConfig.scaled(800),
            generate: { (rng: inout PRNG) -> (String, String, Bool) in
                let base = String(rng.pick(temps).map { ch in rng.bool() ? Character(ch.uppercased()) : ch })
                let rest = (0..<rng.int(0...4)).map { _ in rng.pick(["a", "codex", "bin", "T", "x.y"]) }.joined(separator: "/")
                return (base, rest, rng.bool(0.3))
            }
        ) { (c: (String, String, Bool)) -> Bool in
            let (base, rest, lookAlike) = c
            if lookAlike {
                // `/tmpfoo`, `/var/tmpx`: same prefix, different folder.
                return !CLIEnvironment.isInsideForbiddenTemp(base + "x" + (rest.isEmpty ? "" : "/" + rest))
            }
            return CLIEnvironment.isInsideForbiddenTemp(rest.isEmpty ? base : base + "/" + rest)
        }
    }

    @Test("R2-06: cached JSON, however large, decodes to at most 16 groups × 8 windows and 6 badges with every text capped")
    func decodedCachesAreCapped() {
        forAll(
            PropertyConfig.scaled(200),
            generate: { (rng: inout PRNG) -> (Int, Int, Int, Int) in (rng.int(0...40), rng.int(0...20), rng.int(0...12), rng.int(0...400)) }
        ) { (c: (Int, Int, Int, Int)) -> Bool in
            let (groups, windows, badges, textLength) = c
            let text = String(repeating: "额", count: textLength)
            let window: [String: Any] = ["id": text, "label": text, "shortLabel": text, "remainingFraction": 0.5, "resetState": ["unknown": [:]]]
            let group: [String: Any] = ["id": text, "title": text, "shortTitle": text, "subtitle": text, "windows": Array(repeating: window, count: windows)]
            let badge: [String: Any] = ["id": text, "text": text, "helpText": text, "tintHex": 1]
            let snap: [String: Any] = [
                "providerID": "codex", "fetchedAt": 0, "badges": Array(repeating: badge, count: badges),
                "groups": Array(repeating: group, count: groups),
            ]
            guard let data = try? JSONSerialization.data(withJSONObject: snap),
                  let decoded = try? JSONDecoder().decode(ProviderSnapshot.self, from: data)
            else { return false }
            guard decoded.groups.count == min(groups, 16), decoded.badges.count == min(badges, 6) else { return false }
            for g in decoded.groups {
                guard g.windows.count == min(windows, 8), g.title.count <= 64 else { return false }
                for w in g.windows where w.label.count > 48 || w.shortLabel.count > 16 || w.id.count > 64 { return false }
            }
            return decoded.badges.allSatisfy { $0.text.count <= 24 && ($0.helpText?.count ?? 0) <= 120 }
        }
    }

    @Test("R2-11 / INV-CACHE-3: whatever is saved to the on-disk cache loads back identical, through the 0700 folder and 0600 file")
    func diskCacheRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("accusagemonitor-prop-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = UsageCacheStore(directory: dir)
        forAll(
            PropertyConfig.scaled(60),
            generate: { (rng: inout PRNG) -> CachedUsageData in
                var snapshots: [ProviderID: ProviderSnapshot] = [:]
                for id in rng.subset(ProviderID.allCases, probability: 0.7) {
                    let windows = (0..<rng.int(1...4)).map { i in
                        QuotaWindow(
                            id: "w\(i)", label: Gen.adversarialText(&rng, maxPieces: 8), shortLabel: Gen.adversarialText(&rng, maxPieces: 4),
                            remainingFraction: Gen.edgeDouble(&rng),
                            resetState: rng.pick([.untouched, .unknown, .scheduled(Date(timeIntervalSince1970: rng.double(1e9...4e9)))]),
                            windowMinutes: rng.bool() ? 300 : nil
                        )
                    }
                    snapshots[id] = ProviderSnapshot(
                        providerID: id,
                        badges: [ProviderBadge(id: "b", text: Gen.adversarialText(&rng, maxPieces: 4))],
                        groups: [QuotaGroup(id: "g", title: Gen.adversarialText(&rng, maxPieces: 6), windows: windows)],
                        fetchedAt: Date(timeIntervalSince1970: rng.double(1e9...1.7e9))
                    )
                }
                return CachedUsageData(snapshots: snapshots, savedAt: Date(timeIntervalSince1970: 1.7e9))
            }
        ) { (payload: CachedUsageData) -> Bool in
            store.saveSynchronously(payload)
            guard !payload.snapshots.isEmpty else { return true }
            return store.load() == payload
        }
    }

    // MARK: Environment isolation (R2-09, BL-007 proxies)

    @Test("R2-09: the CLI environment only ever carries whitelisted variables, and PATH is built from trusted folders only")
    func environmentWhitelist() {
        let allowed: Set<String> = [
            "HOME", "USER", "LOGNAME", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE", "XDG_CONFIG_HOME", "XDG_DATA_HOME",
            "XDG_CACHE_HOME", "HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY", "http_proxy", "https_proxy", "no_proxy", "PATH",
        ]
        let candidates = Array(allowed) + [
            "OPENAI_API_KEY", "ANTHROPIC_API_KEY", "AWS_SECRET_ACCESS_KEY", "DYLD_INSERT_LIBRARIES", "NODE_OPTIONS",
            "CLAUDE_CODE_USE_BEDROCK", "SSH_AUTH_SOCK", "GITHUB_TOKEN", "LD_PRELOAD", "PYTHONPATH",
        ]
        forAll(
            PropertyConfig.scaled(400),
            generate: { (rng: inout PRNG) -> [String: String] in
                var env: [String: String] = [:]
                for key in rng.subset(candidates, probability: 0.4) {
                    env[key] = rng.pick(["", "/tmp/evil:/opt/homebrew/bin", "value", Gen.secret(&rng, length: 8...20)])
                }
                return env
            }
        ) { (source: [String: String]) -> Bool in
            let out = CLIEnvironment.whitelistedEnvironment(sourceEnv: source, systemProxySettings: [:])
            guard Set(out.keys).isSubset(of: allowed) else { return false }
            for (key, value) in out where key != "PATH" && key != "HOME" && key != "LANG" {
                guard source[key] == value else { return false }
            }
            let trusted = Set(CLIEnvironment.systemSafePaths + CLIEnvironment.trustedToolPaths.compactMap { CLIEnvironment.safeCanonicalDirectory($0) })
            return (out["PATH"] ?? "").split(separator: ":").allSatisfy { trusted.contains(String($0)) }
        }
    }

    @Test("BL-007: mirrored system proxies are always plain http://host:port with a valid port, never carry credentials or list separators")
    func systemProxySanitizing() {
        let hosts = [
            "proxy.local", "127.0.0.1", "::1", "fe80::1", "user:pw@proxy", "proxy/evil", "pro xy", "proxy,other", "代理.cn",
            "proxy.local\nX: 1", "proxy.local\n", "", "a" + String(repeating: "b", count: 300), "[::1]", "proxy;rm",
        ]
        forAll(
            PropertyConfig.scaled(600),
            generate: { (rng: inout PRNG) -> [String: Any] in
                var s: [String: Any] = [:]
                for prefix in ["HTTP", "HTTPS"] where rng.bool(0.8) {
                    s["\(prefix)Enable"] = NSNumber(value: rng.bool(0.8))
                    s["\(prefix)Proxy"] = rng.pick(hosts)
                    s["\(prefix)Port"] = NSNumber(value: rng.pick([0, 1, 80, 8080, 65_535, 65_536, -1, 3128]))
                }
                if rng.bool() {
                    s["ExceptionsList"] = (0..<rng.int(0...6)).map { _ in rng.pick(["*.local", "10.0.0.0/8", "a,b", "x y", "host;", "intranet", "intranet\n"]) }
                }
                return s
            }
        ) { (settings: [String: Any]) -> Bool in
            let env = CLIEnvironment.systemProxyEnvironment(from: settings)
            for key in ["HTTP_PROXY", "HTTPS_PROXY", "http_proxy", "https_proxy"] {
                guard let url = env[key] else { continue }
                guard url.range(of: #"^http://([A-Za-z0-9.\-]{1,253}|\[[0-9A-Fa-f:]{2,39}\]):([0-9]{1,5})$"#, options: .regularExpression) != nil,
                      let port = Int(url.split(separator: ":").last ?? ""), (1...65_535).contains(port)
                else { return false }
            }
            if let noProxy = env["NO_PROXY"] {
                guard noProxy == env["no_proxy"] else { return false }
                for entry in noProxy.split(separator: ",", omittingEmptySubsequences: false) {
                    guard entry.range(of: #"^[A-Za-z0-9.\-:/]{1,253}$"#, options: .regularExpression) != nil else { return false }
                }
            }
            return !env.values.contains { $0.contains("@") || $0.contains(" ") || $0.contains("\n") || $0.contains(";") }
        }
    }

    // MARK: BL-021 Migration, F-03 Legacy LaunchAgent, BL-025 Consistency & Cadence Proofs

    @Test("BL-021 / INV-MIGRATE-PREFS: legacy preference migration copies only whitelisted valid-typed keys, never overwrites existing values, is strictly idempotent, and always loads valid preferences")
    @MainActor
    func legacyPreferenceMigrationProperty() {
        let migratableSuffixes = [
            "pinMode", "refreshIntervalMinutes", "menuBarPercent", "widgetVisible",
            "enabledProviders", "windowAnchorX", "windowAnchorTopY", "hasWindowAnchor", "cardStyle",
        ]
        let nonMigratableSuffixes = ["displayMode", "legacyLaunchAtLoginCleaned", "unknownExtra"]
        forAll(
            PropertyConfig.scaled(300),
            generate: { (rng: inout PRNG) -> ([String: Any], [String: Any]) in
                var legacy: [String: Any] = [:]
                var existing: [String: Any] = [:]
                for s in migratableSuffixes + nonMigratableSuffixes where rng.bool(0.5) {
                    let val: Any = rng.pick([
                        "floating", "mini", "garbage", NSNumber(value: rng.int(-50...500)),
                        NSNumber(value: rng.bool()), ["codex", "claudeCode"],
                        Data([1, 2, 3]), ["bad": 1] as [String: Int], [1, 2, 3] as [Int],
                    ] as [Any])
                    legacy["usageMonitor." + s] = val
                }
                for s in migratableSuffixes where rng.bool(0.25) {
                    existing["accUsageMonitor." + s] = rng.pick(["desktop", NSNumber(value: 15), NSNumber(value: false)] as [Any])
                }
                return (legacy, existing)
            }
        ) { (pair: ([String: Any], [String: Any])) -> Bool in
            let (legacy, existing) = pair
            let testDefaults = TestDefaults()
            defer { testDefaults.remove() }
            for (k, v) in existing { testDefaults.defaults.set(v, forKey: k) }

            let copied = AppPreferences.migrateLegacyPreferences(legacyValues: legacy, into: testDefaults.defaults)
            var expectedCopies = 0
            for suffix in migratableSuffixes {
                let newKey = "accUsageMonitor." + suffix
                let oldKey = "usageMonitor." + suffix
                if let original = existing[newKey] {
                    // Existing value must retain its exact value and never be overwritten (TS-02).
                    guard let current = testDefaults.defaults.object(forKey: newKey) else { return false }
                    if let s = original as? String, (current as? String) != s { return false }
                    if let n = original as? NSNumber, (current as? NSNumber) != n { return false }
                } else if let v = legacy[oldKey], (v is String || v is NSNumber || v is [String]) {
                    expectedCopies += 1
                    guard testDefaults.defaults.object(forKey: newKey) != nil else { return false }
                } else {
                    guard testDefaults.defaults.object(forKey: newKey) == nil else { return false }
                }
            }
            for suffix in nonMigratableSuffixes {
                guard testDefaults.defaults.object(forKey: "accUsageMonitor." + suffix) == nil else { return false }
            }
            guard copied == expectedCopies else { return false }
            // Strict idempotence: a second run copies 0 keys even with new legacy data.
            guard AppPreferences.migrateLegacyPreferences(
                legacyValues: ["usageMonitor.pinMode": "floating"],
                into: testDefaults.defaults
            ) == 0 else { return false }
            // Loaded preferences always satisfy bounds.
            let prefs = AppPreferences(defaults: testDefaults.defaults)
            return (1...120).contains(prefs.refreshIntervalMinutes)
        }
    }

    @Test("F-03 / v1.5.5 (proof): isLegacyLaunchAgent matches if and only if Label is the pre-rename ID and ProgramArguments is a 1-element array ending in /Contents/MacOS/UsageMonitor")
    func legacyLaunchAgentProof() {
        let labels: [Any?] = [nil, AppIdentity.legacyBundleIdentifier, AppIdentity.defaultBundleIdentifier, "com.example.other", 42]
        let progArgs: [Any?] = [
            nil,
            [],
            ["/Applications/AI用量监测.app/Contents/MacOS/UsageMonitor"],
            ["/Applications/ACC用量监测.app/Contents/MacOS/ACCUsageMonitor"],
            ["/Applications/AI用量监测.app/Contents/MacOS/UsageMonitor", "--probe"],
            ["/usr/bin/UsageMonitor"],
            ["/Applications/AI用量监测.app/Contents/MacOS/UsageMonitor2"],
            "/Applications/AI用量监测.app/Contents/MacOS/UsageMonitor",
            [123],
        ]
        var cases: [(Int, Int)] = []
        for li in labels.indices { for pi in progArgs.indices { cases.append((li, pi)) } }
        proveForAll(cases) { (c: (Int, Int)) -> Bool in
            var plist: [String: Any] = [:]
            if let l = labels[c.0] { plist["Label"] = l }
            if let p = progArgs[c.1] { plist["ProgramArguments"] = p }
            let expected = (c.0 == 1 && c.1 == 2)
            return AppIdentity.isLegacyLaunchAgent(plist) == expected
        }
    }

    @Test("BL-025 / SU-02 / INV-STRIP-CONSISTENCY: menuBarStripItems picks the exact values of the first non-empty group (and shows .failed on all-empty + error)")
    @MainActor
    func menuBarStripNonEmptyGroupProperty() async {
        let testDefaults = TestDefaults()
        defer { testDefaults.remove() }
        let prefs = AppPreferences(defaults: testDefaults.defaults)
        prefs.enabledProviders = [.codex]
        forAll(
            PropertyConfig.scaled(200),
            generate: { (rng: inout PRNG) -> [Int] in
                (0..<rng.int(0...4)).map { _ in rng.pick([0, 0, 1, 2]) }
            }
        ) { (windowCounts: [Int]) -> Bool in
            // Distinct remaining fractions per group index so picking the wrong group always fails (TS-02).
            let groups = windowCounts.enumerated().map { idx, n in
                let basePct = (idx + 1) * 15 // 15, 30, 45, 60
                let wins = (0..<n).map { wIdx in
                    QuotaWindow(
                        id: "w\(idx)-\(wIdx)",
                        label: wIdx == 0 ? "5小时额度" : "每周额度",
                        shortLabel: wIdx == 0 ? "5小时" : "每周",
                        remainingFraction: Double(basePct + wIdx * 5) / 100.0,
                        resetState: .unknown,
                        windowMinutes: wIdx == 0 ? 300 : 10_080
                    )
                }
                return QuotaGroup(id: "g\(idx)", title: "G\(idx)", windows: wins)
            }
            let snap = ProviderSnapshot(providerID: .codex, groups: groups, fetchedAt: Date(timeIntervalSince1970: 1_750_000_000))
            let cache = StaticCache(snapshots: [.codex: snap])
            let store = UsageStore(
                providers: [ControllableProvider(id: .codex)],
                preferences: prefs,
                cacheStore: cache,
                isProviderInstalled: { _ in true },
                autoStartTimers: false
            )
            defer { store.shutdown() }
            let item = store.menuBarStripItems.first
            guard let firstNonEmptyIdx = windowCounts.firstIndex(where: { $0 > 0 }) else {
                return item?.content == .unavailable
            }
            let expected5h = (firstNonEmptyIdx + 1) * 15
            let expectedWeekly: MenuBarStripItem.Cell? = windowCounts[firstNonEmptyIdx] > 1
                ? .percent(expected5h + 5, .tier(QuotaTier(remainingPercent: expected5h + 5)))
                : nil
            let expected5hCell: MenuBarStripItem.Cell = .percent(expected5h, .tier(QuotaTier(remainingPercent: expected5h)))
            return item?.content == .quotas(fiveHour: expected5hCell, weekly: expectedWeekly)
        }

        // SU-02: cached snapshot whose groups all have empty windows + refresh failure -> `.failed` (not `.unavailable`).
        let emptySnap = ProviderSnapshot(providerID: .codex, groups: [QuotaGroup(id: "empty", title: "Empty", windows: [])], fetchedAt: Date(timeIntervalSince1970: 1_750_000_000))
        let errProvider = FailingProvider(id: .codex, error: ProviderError(provider: .codex, kind: .networkFailure, userMessage: "网络异常"))
        let errStore = UsageStore(
            providers: [errProvider],
            preferences: prefs,
            cacheStore: StaticCache(snapshots: [.codex: emptySnap]),
            isProviderInstalled: { _ in true },
            autoStartTimers: false
        )
        defer { errStore.shutdown() }
        errStore.refreshProvider(.codex, force: true)
        for _ in 0..<100 where errStore.isAnyRefreshing {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(errStore.menuBarStripItems.first?.content == .failed)
    }

    @Test("BL-025 / INV-CLOCK-CADENCE (proof): clock cadence is 60s whenever ANY enabled provider was updated < 1h ago or resets < 24h, even if another provider is stale > 1h — all 81 combinations")
    @MainActor
    func clockCadenceMixedFreshnessProof() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        // Age in seconds (nil = no snapshot), reset offset in seconds (nil = untouched)
        let ages: [TimeInterval?] = [nil, 300, 7_200]
        let resets: [TimeInterval?] = [nil, 1_800, 172_800]
        var cases: [(TimeInterval?, TimeInterval?, TimeInterval?, TimeInterval?)] = []
        for a1 in ages { for r1 in resets { for a2 in ages { for r2 in resets {
            cases.append((a1, r1, a2, r2))
        } } } }
        let testDefaults = TestDefaults()
        defer { testDefaults.remove() }
        let prefs = AppPreferences(defaults: testDefaults.defaults)
        prefs.enabledProviders = [.codex, .claudeCode]

        proveForAll(cases) { (c: (TimeInterval?, TimeInterval?, TimeInterval?, TimeInterval?)) -> Bool in
            var snaps: [ProviderID: ProviderSnapshot] = [:]
            if let a1 = c.0 {
                let rs: QuotaResetState = c.1.map { .scheduled(now.addingTimeInterval($0)) } ?? .untouched
                snaps[.codex] = ProviderSnapshot(
                    providerID: .codex,
                    groups: [QuotaGroup(id: "g", title: "G", windows: [
                        QuotaWindow(id: "w", label: "5小时额度", shortLabel: "5小时", remainingFraction: rs == .untouched ? 1.0 : 0.5, resetState: rs, windowMinutes: 300)
                    ])],
                    fetchedAt: now.addingTimeInterval(-a1)
                )
            }
            if let a2 = c.2 {
                let rs: QuotaResetState = c.3.map { .scheduled(now.addingTimeInterval($0)) } ?? .untouched
                snaps[.claudeCode] = ProviderSnapshot(
                    providerID: .claudeCode,
                    groups: [QuotaGroup(id: "g", title: "G", windows: [
                        QuotaWindow(id: "w", label: "5小时额度", shortLabel: "5小时", remainingFraction: rs == .untouched ? 1.0 : 0.5, resetState: rs, windowMinutes: 300)
                    ])],
                    fetchedAt: now.addingTimeInterval(-a2)
                )
            }
            let store = UsageStore(
                providers: [ControllableProvider(id: .codex), ControllableProvider(id: .claudeCode)],
                preferences: prefs,
                cacheStore: StaticCache(snapshots: snaps),
                clock: { now },
                isProviderInstalled: { _ in true },
                autoStartTimers: false
            )
            defer { store.shutdown() }
            let actual = store.desiredClockIntervalSeconds
            if snaps.isEmpty { return actual == nil }
            let anyFresh = [c.0, c.2].compactMap { $0 }.contains { $0 < 3600 }
            let anyShortReset = [(c.0, c.1), (c.2, c.3)].contains { $0.0 != nil && ($0.1 ?? .infinity) < 86_400 }
            let expected: TimeInterval = (anyFresh || anyShortReset) ? 60 : 600
            return actual == expected
        }
    }

    @Test("BL-025 / INV-CACHE-OWNER: tampered cache entries whose dictionary key disagrees with snapshot.providerID are dropped on load while valid entries survive")
    func cacheOwnerMismatchProperty() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("accusagemonitor-owner-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = UsageCacheStore(directory: dir)
        let validWindow: [String: Any] = ["id": "w", "label": "5小时额度", "shortLabel": "5小时", "remainingFraction": 0.5, "resetState": ["unknown": [:]]]
        let validGroup: [String: Any] = ["id": "g", "title": "G", "shortTitle": "G", "windows": [validWindow]]

        let all = ProviderID.allCases
        var cases: [(ProviderID, ProviderID)] = []
        for k in all { for v in all { cases.append((k, v)) } }
        proveForAll(cases) { (pair: (ProviderID, ProviderID)) -> Bool in
            let (keyID, bodyID) = pair
            // Ensure the directory exists with 0700 by writing a valid seed first.
            store.saveSynchronously(CachedUsageData(snapshots: [:], savedAt: Date(timeIntervalSince1970: 1_750_000_000)))
            let payload: [String: Any] = [
                "schemaVersion": CachedUsageData.currentSchemaVersion,
                "savedAt": 0,
                // Swift Codable encodes `[ProviderID: ProviderSnapshot]` as a flat alternating array [key, value, ...].
                "snapshots": [
                    keyID.rawValue,
                    [
                        "providerID": bodyID.rawValue,
                        "badges": [] as [[String: Any]],
                        "groups": [validGroup],
                        "fetchedAt": 0,
                    ] as [String: Any],
                ] as [Any],
            ]
            guard let url = store.cacheFileURL,
                  let data = try? JSONSerialization.data(withJSONObject: payload),
                  (try? data.write(to: url)) != nil
            else { return false }
            _ = chmod(url.path, 0o600)
            guard let loaded = store.load() else { return false }
            if keyID == bodyID {
                return loaded.snapshots[keyID]?.providerID == keyID
            }
            return loaded.snapshots[keyID] == nil
        }
    }
}

private final class StaticCache: UsageCacheStoring, @unchecked Sendable {
    let payload: CachedUsageData
    init(snapshots: [ProviderID: ProviderSnapshot]) {
        self.payload = CachedUsageData(snapshots: snapshots, savedAt: Date(timeIntervalSince1970: 1_750_000_000))
    }
    func load() -> CachedUsageData? { payload }
    func saveAsync(_ payload: CachedUsageData) {}
    func saveSynchronously(_ payload: CachedUsageData) {}
}

private struct FailingProvider: UsageProvider, Sendable {
    let id: ProviderID
    let error: ProviderError
    func fetch() async throws -> ProviderSnapshot { throw error }
}
