import Foundation
import Testing
@testable import ACCUsageMonitorCore

// MARK: - BL-033 One-click sign-in & why a login ended

private final class NoCache: UsageCacheStoring, @unchecked Sendable {
    let data: CachedUsageData?
    init(_ data: CachedUsageData? = nil) { self.data = data }
    func load() -> CachedUsageData? { data }
    func saveAsync(_ payload: CachedUsageData) {}
    func saveSynchronously(_ payload: CachedUsageData) {}
}

/// Sign-ins hang until the test finishes them (or they are cancelled); fetches answer at once.
private final class SignInProvider: UsageProvider, @unchecked Sendable {
    let id: ProviderID
    let supportsSignIn: Bool
    private let lock = NSLock()
    private var _fetches = 0
    private var _signIns = 0
    private var _cancelled = 0
    private var outcomes: [Int: Result<Void, ProviderError>] = [:]
    private var fetchResult: Result<ProviderSnapshot, ProviderError>

    init(id: ProviderID = .claudeCode, supportsSignIn: Bool = true, fetch: Result<ProviderSnapshot, ProviderError>) {
        self.id = id
        self.supportsSignIn = supportsSignIn
        fetchResult = fetch
    }

    var fetches: Int { lock.withLock { _fetches } }
    var signIns: Int { lock.withLock { _signIns } }
    var cancelled: Int { lock.withLock { _cancelled } }
    func setFetch(_ result: Result<ProviderSnapshot, ProviderError>) { lock.withLock { fetchResult = result } }
    func finishSignIn(_ n: Int, _ result: Result<Void, ProviderError>) { lock.withLock { outcomes[n] = result } }

    func fetch() async throws -> ProviderSnapshot {
        try lock.withLock {
            _fetches += 1
            return fetchResult
        }.get()
    }

    func signIn() async throws {
        let n = lock.withLock { () -> Int in
            _signIns += 1
            return _signIns
        }
        while true {
            if let done = lock.withLock({ outcomes[n] }) { return try done.get() }
            if Task.isCancelled {
                lock.withLock { _cancelled += 1 }
                throw ProviderError(provider: id, kind: .cancelled, userMessage: "cancelled")
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}

@Suite("BL-033 sign-in")
struct SignInTests {
    private static let now = Date(timeIntervalSince1970: 1_798_000_000)
    private static let day: TimeInterval = 86_400
    private static let loggedOut = ProviderError(provider: .claudeCode, kind: .authRequired, userMessage: "Claude Code 未登录")

    private static func snapshot(expires: Date? = nil) -> ProviderSnapshot {
        ProviderSnapshot(
            providerID: .claudeCode,
            groups: [QuotaGroup(id: "g", title: "C", windows: [
                QuotaWindow(id: "w", label: "5h", shortLabel: "5h", remainingFraction: 0.5, resetState: .untouched)
            ])],
            fetchedAt: now,
            loginExpiresAt: expires
        )
    }

    @MainActor
    private static func makeStore(_ provider: SignInProvider, _ prefs: TestDefaults, cached: ProviderSnapshot? = nil) -> UsageStore {
        UsageStore(
            providers: [provider],
            preferences: AppPreferences(defaults: prefs.defaults, defaultEnabledProviders: { Set(ProviderID.allCases) }),
            cacheStore: NoCache(cached.map { CachedUsageData(snapshots: [provider.id: $0], savedAt: now) }),
            clock: { now },
            isProviderInstalled: { _ in true },
            autoStartTimers: false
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

    @Test("The reason follows the reported end date: within 3 days of it or past it = time limit, earlier = ended early, unknown = no reason")
    func reasonInference() {
        let now = Self.now
        #expect(LoginEndReason.infer(expectedEnd: nil, now: now) == nil)
        #expect(LoginEndReason.infer(expectedEnd: now.addingTimeInterval(-Self.day), now: now) == .timeLimit)
        #expect(LoginEndReason.infer(expectedEnd: now.addingTimeInterval(3 * Self.day), now: now) == .timeLimit)
        let later = now.addingTimeInterval(3 * Self.day + 1)
        #expect(LoginEndReason.infer(expectedEnd: later, now: now) == .endedEarly(expectedEnd: later))
    }

    @Test("Messages name the reason; only login errors get one; the detail is not redacted twice")
    func reasonWording() throws {
        let utc = try #require(TimeZone(identifier: "UTC"))
        let end = try #require(ISO8601DateFormatter().date(from: "2027-01-20T03:11:01Z"))
        let raw = ProviderError(provider: .claudeCode, kind: .authRequired, userMessage: "x", diagnosticDetail: "Authorization: Bearer abcdefghijklmnopqrstuvwxyz0123456789")
        let early = raw.addingLoginEndReason(.endedEarly(expectedEnd: end))
        #expect(early.userMessage == "Claude Code 登录提前失效，请在终端运行 claude auth login 重新登录")
        #expect(early.diagnosticDetail == raw.diagnosticDetail)
        #expect(early.suggestsLoginCommand)
        let help = early.signInHelp(phase: nil, timeZone: utc)
        #expect(help.contains("1月20日"))
        #expect(help.contains("点击打开浏览器登录"))
        #expect(!help.contains("终端运行"))
        #expect(early.signInHelp(phase: .waiting).contains("重新打开登录页"))

        let limit = raw.addingLoginEndReason(.timeLimit)
        #expect(limit.loginStateTitle == "Claude Code 登录期限已到")
        // The first known reason stays.
        #expect(limit.addingLoginEndReason(.endedEarly(expectedEnd: end)) == limit)
        #expect(raw.addingLoginEndReason(nil) == raw)

        // A failed sign-in falls back to the command.
        let failed = SignInPhase.failed(ProviderError(provider: .claudeCode, kind: .timeout, userMessage: "等了太久没有完成登录"))
        #expect(raw.signInHelp(phase: failed).contains("等了太久没有完成登录；可再点一次登录，或在终端运行 claude auth login"))

        let network = ProviderError(provider: .claudeCode, kind: .networkFailure, userMessage: "n")
        #expect(network.addingLoginEndReason(.timeLimit) == network)
    }

    @Test("The login end date survives the cache; caches without it, or with an unreadable one, still load")
    func cacheRoundTrip() throws {
        let end = Self.now.addingTimeInterval(20 * Self.day)
        let data = try JSONEncoder().encode(Self.snapshot(expires: end))
        #expect(try JSONDecoder().decode(ProviderSnapshot.self, from: data).loginExpiresAt == end)
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for value in [nil, "soon"] as [String?] {
            object["loginExpiresAt"] = value
            let old = try JSONDecoder().decode(ProviderSnapshot.self, from: JSONSerialization.data(withJSONObject: object))
            #expect(old == Self.snapshot())
        }
    }

    @Test("A login failure is explained with the end date of the last good reading")
    @MainActor
    func storeExplainsFailure() async {
        let prefs = TestDefaults()
        defer { prefs.remove() }
        let end = Self.now.addingTimeInterval(20 * Self.day)
        let provider = SignInProvider(fetch: .failure(Self.loggedOut))
        let store = Self.makeStore(provider, prefs, cached: Self.snapshot(expires: end))
        store.refreshProvider(.claudeCode)
        #expect(await Self.until { store.state(for: .claudeCode).status.error != nil })
        #expect(store.state(for: .claudeCode).status.error?.loginEndReason == .endedEarly(expectedEnd: end))
        store.shutdown()
    }

    @Test("Sign-in: refreshes pause while waiting, a second click starts over, success refreshes once and clears the error")
    @MainActor
    func signInFlow() async throws {
        let prefs = TestDefaults()
        defer { prefs.remove() }
        let provider = SignInProvider(fetch: .failure(Self.loggedOut))
        let store = Self.makeStore(provider, prefs)
        store.refreshProvider(.claudeCode)
        #expect(await Self.until { store.state(for: .claudeCode).status.error != nil })
        let error = try #require(store.state(for: .claudeCode).status.error)
        #expect(store.canSignIn(.claudeCode, for: error))
        #expect(!store.canSignIn(.claudeCode, for: ProviderError(provider: .claudeCode, kind: .timeout, userMessage: "t")))

        store.signIn(.claudeCode)
        #expect(store.signInPhases[.claudeCode] == .waiting)
        #expect(await Self.until { provider.signIns == 1 })
        store.refreshAll(force: true, isManual: true)
        #expect(!store.isAnyRefreshing)
        #expect(provider.fetches == 1)

        store.signIn(.claudeCode)
        #expect(await Self.until { provider.signIns == 2 && provider.cancelled == 1 })
        #expect(store.signInPhases[.claudeCode] == .waiting)

        provider.setFetch(.success(Self.snapshot()))
        provider.finishSignIn(2, .success(()))
        #expect(await Self.until { store.state(for: .claudeCode).status == .ready })
        #expect(store.signInPhases[.claudeCode] == nil)
        #expect(provider.fetches == 2)
        store.shutdown()
    }

    @Test("A failed sign-in is shown and reported; the next good reading clears it")
    @MainActor
    func signInFailure() async {
        let prefs = TestDefaults()
        defer { prefs.remove() }
        let provider = SignInProvider(fetch: .failure(Self.loggedOut))
        let store = Self.makeStore(provider, prefs)
        var reported: [ProviderID] = []
        store.onSignInFailed = { reported.append($0) }
        let failure = ProviderError(provider: .claudeCode, kind: .processFailed, userMessage: "登录没有完成")
        store.signIn(.claudeCode)
        provider.finishSignIn(1, .failure(failure))
        #expect(await Self.until { store.state(for: .claudeCode).status.error != nil })
        #expect(store.signInPhases[.claudeCode] == .failed(failure))
        #expect(reported == [.claudeCode])

        provider.setFetch(.success(Self.snapshot()))
        store.refreshProvider(.claudeCode)
        #expect(await Self.until { store.state(for: .claudeCode).status == .ready })
        #expect(store.signInPhases[.claudeCode] == nil)
        store.shutdown()
    }

    @Test("Turning the service off or quitting stops a waiting sign-in; services without support never start one")
    @MainActor
    func signInCancellation() async {
        for quit in [false, true] {
            let prefs = TestDefaults()
            defer { prefs.remove() }
            let provider = SignInProvider(fetch: .failure(Self.loggedOut))
            let store = Self.makeStore(provider, prefs)
            store.signIn(.claudeCode)
            #expect(await Self.until { provider.signIns == 1 })
            if quit { store.shutdown() } else { store.setProviderEnabled(.claudeCode, enabled: false) }
            #expect(store.signInPhases[.claudeCode] == nil)
            #expect(await Self.until { provider.cancelled == 1 })
            #expect(provider.fetches == 0)
            store.shutdown()
        }
        let prefs = TestDefaults()
        defer { prefs.remove() }
        let codex = SignInProvider(id: .codex, supportsSignIn: false, fetch: .failure(Self.loggedOut))
        let store = Self.makeStore(codex, prefs)
        store.signIn(.codex)
        #expect(store.signInPhases.isEmpty)
        #expect(codex.signIns == 0)
        store.shutdown()
        #expect(!CodexProvider().supportsSignIn)
        #expect(!AntigravityProvider().supportsSignIn)
        #expect(ClaudeCodeProvider().supportsSignIn)
    }

    @Test("Claude: signing in runs `claude auth login` with no stdin, waits for a running /usage, never leaks the link, and stops on timeout or cancel")
    func claudeSignInProcess() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("um-bl033-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = dir.appendingPathComponent("log")
        let mode = dir.appendingPathComponent("mode")
        let script = dir.appendingPathComponent("claude")
        try """
        #!/bin/sh
        LOG='\(log.path)'
        if [ "$1 $2" = "auth login" ]; then
          if read -r line; then echo "stdin-open" >> "$LOG"; fi
          echo "login-start $# secret=${ANTHROPIC_API_KEY:-none}" >> "$LOG"
          echo "visit: https://example.com/oauth?state=LINKSTATE"
          case "$(cat '\(mode.path)')" in
            ok) echo "login-done" >> "$LOG"; exit 0 ;;
            fail) echo "OAuth error: denied" >&2; exit 1 ;;
            hang) exec sleep 30 ;;
          esac
        fi
        if [ "$1" = "auth" ]; then echo '{"loggedIn":true}'; exit 0; fi
        echo "usage-start" >> "$LOG"
        sleep 0.4
        echo "usage-done" >> "$LOG"
        echo '{"type":"result","is_error":false,"num_turns":0,"result":"Current session: 21% used"}'
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        func lines() -> [String] {
            ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }
        func setMode(_ m: String) throws { try m.write(to: mode, atomically: true, encoding: .utf8) }
        let provider = ClaudeCodeProvider(
            timeoutSeconds: 10, authTimeoutSeconds: 5, signInTimeoutSeconds: 10,
            testExecutablePath: script.path, testSourceEnv: ["HOME": NSHomeDirectory(), "ANTHROPIC_API_KEY": "sentinel"]
        )

        try setMode("ok")
        let usage = Task { try await provider.fetch() }
        for _ in 0..<400 where !lines().contains("usage-start") { try await Task.sleep(for: .milliseconds(10)) }
        try await provider.signIn()
        _ = try await usage.value
        #expect(lines() == ["usage-start", "usage-done", "login-start 2 secret=none", "login-done"])

        try setMode("fail")
        do {
            try await provider.signIn()
            Issue.record("Expected failure")
        } catch let err as ProviderError {
            #expect(err.kind == .processFailed)
            #expect(err.userMessage == "登录没有完成")
            #expect(err.diagnosticDetail?.contains("denied") == true)
            #expect(err.diagnosticDetail?.contains("LINKSTATE") == false)
        }

        try setMode("hang")
        let impatient = ClaudeCodeProvider(signInTimeoutSeconds: 0.5, testExecutablePath: script.path)
        do {
            try await impatient.signIn()
            Issue.record("Expected timeout")
        } catch let err as ProviderError {
            #expect(err.kind == .timeout)
        }

        let before = lines().count
        let started = Date()
        let cancelled = Task { try await provider.signIn() }
        for _ in 0..<400 where lines().count == before { try await Task.sleep(for: .milliseconds(10)) }
        cancelled.cancel()
        do {
            try await cancelled.value
            Issue.record("Expected cancellation")
        } catch let err as ProviderError {
            #expect(err.kind == .cancelled)
        }
        #expect(Date().timeIntervalSince(started) < 8)
    }

    @Test("Claude: a good reading carries the login end date, and a dead login names its reason")
    func claudeParsing() throws {
        func output(_ text: String, error: Bool, end: String) -> Data {
            Data(#"{"type":"result","is_error":\#(error),"num_turns":0,"result":"\#(text)","credential_expires_at":"\#(end)"}"#.utf8)
        }
        let now = Self.now // 2026-12-23
        let good = try ClaudeCodeProvider.parseUsageCommandOutput(
            stdout: output("Current session: 21% used", error: false, end: "2027-01-20T03:11:01.257Z"),
            stderr: Data(), exitCode: 0, authStatus: nil, now: now
        )
        let end = try #require(good.loginExpiresAt)
        #expect(abs(end.timeIntervalSince1970 - 1_800_414_661) < 1)

        func reason(_ text: String, end: String, auth: ClaudeAuthStatus? = nil) -> LoginEndReason? {
            do {
                _ = try ClaudeCodeProvider.parseUsageCommandOutput(
                    stdout: output(text, error: true, end: end), stderr: Data(), exitCode: 1, authStatus: auth, now: now
                )
                Issue.record("Expected a login error")
                return nil
            } catch {
                return (error as? ProviderError)?.loginEndReason
            }
        }
        let far = "2027-01-20T03:11:01.257Z"
        let out = ClaudeAuthStatus(loggedIn: false, subscriptionType: nil, planTier: nil)
        #expect(reason("Login expired · Please run /login", end: far) == .endedEarly(expectedEnd: end))
        #expect(reason("Not logged in · Please run /login", end: far, auth: out) == .endedEarly(expectedEnd: end))
        #expect(reason("Login reached its time limit · Please run /login", end: far) == .timeLimit)
        #expect(reason("Login expired · Please run /login", end: "2026-12-24T00:00:00Z") == .timeLimit)
    }
}
