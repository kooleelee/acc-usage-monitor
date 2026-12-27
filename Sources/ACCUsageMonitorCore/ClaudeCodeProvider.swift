import Foundation
import Darwin
import os

/// Fetches Claude Code quota through the official CLI: `claude -p "/usage"` (BL-015).
///
/// Login and token renewal stay entirely with Claude Code: this app never reads credentials, never touches
/// the Keychain and sends no network request of its own. `/usage` is a local command (0 model turns, 0 tokens).
/// Every run is isolated: no user/project settings (hooks, plugins, permissions), no MCP servers, no tools,
/// no session persistence, a fixed private empty working directory and the whitelisted environment.
///
/// Never set `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC` or `DISABLE_TELEMETRY` here: with either one `/usage` skips the
/// live request and prints the CLI's locally cached snapshot (verified on 2.1.332: 21% vs live 65%; 73% vs live 74%).
public final class ClaudeCodeProvider: UsageProvider, Sendable {
    public let id: ProviderID = .claudeCode

    static let usageArguments = [
        "-p", "/usage",
        "--output-format", "json",
        "--no-session-persistence",
        "--setting-sources", "",
        "--strict-mcp-config",
        "--tools", ""
    ]
    static let authStatusArguments = ["auth", "status", "--json"]
    /// Opens the browser by itself and waits for its callback; works without a terminal (verified on 2.1.358, BL-033).
    static let signInArguments = ["auth", "login"]
    /// Minimal isolated message to start an untouched 5-hour quota window (BL-034). Replaces the default system prompt
    /// and disables tools/settings/MCP/slash commands/session persistence so token cost is minimal and history stays clean.
    static let triggerArguments = [
        "-p", "ok",
        "--system-prompt", "Reply with ok.",
        "--output-format", "json",
        "--no-session-persistence",
        "--setting-sources", "",
        "--strict-mcp-config",
        "--tools", "",
        "--disable-slash-commands",
        "--effort", "low"
    ]
    /// Background runs never send error reports or self-update; verified not to affect live `/usage` data.
    static let quietEnvironment = ["DISABLE_ERROR_REPORTING": "1", "DISABLE_AUTOUPDATER": "1"]
    static let maxUsageOutputBytes = 262_144 // 256 KB
    /// How far from now a reset date printed without a year may be before it is treated as unreadable (QUAL-20-02).
    static let maxUndatedResetDistance: TimeInterval = 35 * 86_400
    static let maxAuthOutputBytes = 65_536 // 64 KB

    /// Title has no colon and is bounded, so there are no overlapping quantifiers (RV1-01: no catastrophic backtracking).
    private static let usageLineRegex = try? NSRegularExpression(
        pattern: #"^([^:]{1,80}):\s*(\d{1,3}(?:\.\d{1,4})?)\s*%\s*used\b(.*)$"#,
        options: [.caseInsensitive]
    )
    private static let anyUsedPercentRegex = try? NSRegularExpression(
        pattern: #"\d\s*%\s*used\b"#,
        options: [.caseInsensitive]
    )
    static let maxUsageLineLength = 512
    /// The `resets <when>` segment anywhere after `% used`: 2.1.345+ inserts a progress segment first
    /// (`· 6m of 5h · resets …`, `· day 5 of 7 · resets …`, BL-027). The value stops at the next `·`/`•`/`|` segment;
    /// hyphens are allowed inside it (time zones such as `America/Port-au-Prince`).
    private static let resetsSuffixRegex = try? NSRegularExpression(
        pattern: #"(?:^|[·•\-–|])\s*resets\s+([^·•|]+?)\s*(?:[·•|].*)?$"#,
        options: [.caseInsensitive]
    )
    private static let trailingTimeZoneRegex = try? NSRegularExpression(
        pattern: #"\s*\(([^()]+)\)\s*$"#
    )
    private static let resetDateRegex = try? NSRegularExpression(
        pattern: #"^(?:([A-Za-z]{3,9})\.?\s+(\d{1,2})(?:,?\s+(\d{4}))?(?:\s*,\s*|\s+at\s+|\s+))?(\d{1,2})(?::(\d{2}))?\s*([ap])\.?\s*m\.?$"#,
        options: [.caseInsensitive]
    )
    private static let multiplierRegex = try? NSRegularExpression(pattern: #"(?i)(\d{1,3})\s*x\b"#)
    private static let monthPrefixes = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]

    /// Thrown by the pure parser when `/usage` was answered by the model instead of the local command.
    struct ModelCallDetected: Error, Equatable {}

    private struct RunState: Sendable {
        var inFlight: Task<ProviderSnapshot, Error>?
        var generation: UInt64 = 0
        var pausedAfterModelCall = false
        /// Callers still waiting for a result (C-04). Counted across generations, so a late release can only keep the
        /// plan lookup running, never skip it for a caller that still wants it.
        var liveWaiters = 0
        /// Last plan / login state read, reused when the lookup is skipped, so a caller that joins (or rejoins, e.g. a
        /// manual refresh replacing the automatic one) at the last moment still gets the plan badge.
        var lastAuth: ClaudeAuthStatus?
        /// When `lastAuth` was read; within `authReuseSeconds` a run may answer before claude exits (BL-028).
        var lastAuthAt: Date?
        /// The previous run's claude process (or an exclusive sign-in / trigger run), still finishing on its own
        /// (BL-028, BL-034). The next run waits for it, so two claude processes never overlap.
        var tail: (id: UInt64, task: Task<Void, Never>)?
        var nextTailID: UInt64 = 0
    }

    private let timeoutSeconds: TimeInterval
    private let authTimeoutSeconds: TimeInterval
    private let signInTimeoutSeconds: TimeInterval
    private let triggerTimeoutSeconds: TimeInterval
    private let customExecutablePath: String?
    private let allowTempExecutableForTesting: Bool
    private let testSourceEnv: [String: String]?
    /// How long a plan / login lookup is reused. Within it a run returns as soon as claude prints its complete answer:
    /// claude keeps going about 2 seconds after that before exiting on its own (BL-028, measured 2.4–5.5 s → ~0.6 s).
    private let authReuseSeconds: TimeInterval
    private let runState = OSAllocatedUnfairLock(initialState: RunState())

    public init(timeoutSeconds: TimeInterval = 30, triggerTimeoutSeconds: TimeInterval = 35, customExecutablePath: String? = nil) {
        self.timeoutSeconds = timeoutSeconds
        self.authTimeoutSeconds = 10
        self.signInTimeoutSeconds = 300
        self.triggerTimeoutSeconds = triggerTimeoutSeconds
        self.customExecutablePath = customExecutablePath
        self.allowTempExecutableForTesting = false
        self.testSourceEnv = nil
        self.authReuseSeconds = 3600
    }

    init(
        timeoutSeconds: TimeInterval = 30,
        authTimeoutSeconds: TimeInterval = 10,
        signInTimeoutSeconds: TimeInterval = 300,
        triggerTimeoutSeconds: TimeInterval = 35,
        testExecutablePath: String,
        testSourceEnv: [String: String]? = nil,
        authReuseSeconds: TimeInterval = 3600
    ) {
        self.timeoutSeconds = timeoutSeconds
        self.authTimeoutSeconds = authTimeoutSeconds
        self.signInTimeoutSeconds = signInTimeoutSeconds
        self.triggerTimeoutSeconds = triggerTimeoutSeconds
        self.authReuseSeconds = authReuseSeconds
        self.customExecutablePath = testExecutablePath
        self.allowTempExecutableForTesting = true
        self.testSourceEnv = testSourceEnv
    }

    public func prepareForManualRetry() {
        runState.withLock { $0.pausedAfterModelCall = false }
    }

    /// Single-flight: callers share one in-flight `claude` run (`/usage`, then one local `auth status`). The run is never
    /// killed early (only by its timeouts), so Claude Code is never interrupted mid token renewal; a cancelled caller
    /// still returns only after the shared run ends, and then throws `.cancelled` so its result is discarded.
    public func fetch() async throws -> ProviderSnapshot {
        if Task.isCancelled {
            throw ProviderError(provider: .claudeCode, kind: .cancelled, userMessage: "已取消 Claude Code 刷新")
        }
        let task: Task<ProviderSnapshot, Error> = try runState.withLock { s in
            if let running = s.inFlight {
                s.liveWaiters += 1
                return running
            }
            if s.pausedAfterModelCall { throw Self.modelCallPausedError() }
            s.generation &+= 1
            let generation = s.generation
            let newTask = Task.detached(priority: .utility) { [self] in
                defer { finishRun(generation: generation) }
                return try await runOnce(generation: generation)
            }
            s.inFlight = newTask
            s.liveWaiters += 1
            return newTask
        }
        // Released exactly once: on cancellation (so the shared run can skip the plan lookup) or when the run ends.
        let released = OSAllocatedUnfairLock(initialState: false)
        let releaseWaiter: @Sendable () -> Void = { [runState] in
            let first = released.withLock { done -> Bool in
                defer { done = true }
                return !done
            }
            if first { runState.withLock { $0.liveWaiters -= 1 } }
        }
        defer { releaseWaiter() }
        let snapshot: ProviderSnapshot
        do {
            snapshot = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                releaseWaiter()
            }
        } catch {
            // PC-03: a cancelled waiter always surfaces `.cancelled` even if the shared run later failed.
            if Task.isCancelled {
                throw ProviderError(provider: .claudeCode, kind: .cancelled, userMessage: "已取消 Claude Code 刷新")
            }
            throw error
        }
        if Task.isCancelled {
            throw ProviderError(provider: .claudeCode, kind: .cancelled, userMessage: "已取消 Claude Code 刷新")
        }
        return snapshot
    }

    public var supportsSignIn: Bool { true }
    public var supportsCountdownTrigger: Bool { true }

    /// Serializes exclusive CLI operations (`signIn`, `triggerCountdown`) against `/usage` and each other so two
    /// `claude` processes never overlap or race on token renewal (BL-015, BL-033, BL-034).
    private func runSerializedExclusive<T: Sendable>(_ operation: () async throws -> T) async throws -> T {
        while true {
            if let running = runState.withLock({ $0.inFlight }) { _ = await running.result }
            if let previous = runState.withLock({ $0.tail?.task }) { await previous.value }
            if Task.isCancelled { throw ProviderError.from(.cancelled, provider: .claudeCode) }

            let latch = CompletionLatch()
            let claimedID: UInt64? = runState.withLock { s in
                guard s.inFlight == nil, s.tail == nil else { return nil }
                s.nextTailID &+= 1
                let id = s.nextTailID
                s.tail = (id, Task { await latch.wait() })
                return id
            }
            if let tid = claimedID {
                defer {
                    runState.withLock { s in
                        if s.tail?.id == tid { s.tail = nil }
                    }
                    latch.signal()
                }
                return try await operation()
            }
        }
    }

    /// Runs `claude auth login`: Claude Code opens the browser page, receives the answer and stores the login itself.
    /// This app only waits for it to exit. The caller holds back `fetch()` meanwhile; a `/usage` run that is still
    /// finishing is waited for, so two claude processes never write the login at the same time. Cancelling (or the
    /// timeout, e.g. the page was closed) stops the waiting process and leaves the previous login as it was.
    public func signIn() async throws {
        try await runSerializedExclusive {
            let resolved = try resolveExecutable()
            let result: ProcessResult
            do {
                result = try await ProcessRunner.runOneShot(
                    executablePath: resolved.executablePath,
                    arguments: Self.signInArguments,
                    environment: childEnvironment(for: resolved),
                    timeoutSeconds: signInTimeoutSeconds,
                    maxStdoutBytes: Self.maxAuthOutputBytes,
                    currentDirectoryPath: Self.preparedWorkingDirectory() ?? "/"
                )
            } catch ProcessRunnerError.timeout {
                throw ProviderError(provider: .claudeCode, kind: .timeout, userMessage: "等了太久没有完成登录")
            } catch let err as ProcessRunnerError {
                throw ProviderError.from(err, provider: .claudeCode)
            }
            guard result.exitCode == 0 else {
                // stdout holds the sign-in link, so only stderr is kept as the detail.
                let detail = result.safeStderrText
                throw ProviderError(
                    provider: .claudeCode,
                    kind: .processFailed,
                    userMessage: "登录没有完成",
                    diagnosticDetail: detail.isEmpty ? nil : detail
                )
            }
            // The new login may be another account: read its plan again.
            runState.withLock { s in
                s.lastAuth = nil
                s.lastAuthAt = nil
            }
        }
    }

    /// Sends a minimal isolated prompt via `claude -p` to start an untouched 5-hour quota window (BL-034).
    /// Detached like `/usage` (`PA-04`): if the caller cancels (sleep / toggle off / disable), it surfaces `.cancelled`
    /// while letting the running `claude` process exit on its own (bounded by `triggerTimeoutSeconds`), keeping `tail`
    /// held until exit so two `claude` processes never overlap or interrupt OAuth token renewal.
    public func triggerCountdown() async throws {
        let resolved = try resolveExecutable()
        let environment = childEnvironment(for: resolved)
        let workingDirectory = Self.preparedWorkingDirectory() ?? "/"

        let triggerTask: Task<ProcessResult, Error> = try await {
            while true {
                if let running = runState.withLock({ $0.inFlight }) { _ = await running.result }
                if let previous = runState.withLock({ $0.tail?.task }) { await previous.value }
                if Task.isCancelled { throw ProviderError.from(.cancelled, provider: .claudeCode) }

                let claimed: Task<ProcessResult, Error>? = runState.withLock { s in
                    guard s.inFlight == nil, s.tail == nil else { return nil }
                    s.nextTailID &+= 1
                    let tid = s.nextTailID
                    let childTask = Task.detached(priority: .utility) { [triggerTimeoutSeconds] in
                        try await ProcessRunner.runOneShot(
                            executablePath: resolved.executablePath,
                            arguments: Self.triggerArguments,
                            environment: environment,
                            timeoutSeconds: triggerTimeoutSeconds,
                            maxStdoutBytes: Self.maxUsageOutputBytes,
                            currentDirectoryPath: workingDirectory
                        )
                    }
                    let tailTask = Task.detached(priority: .utility) { [weak self] in
                        _ = try? await childTask.value
                        self?.runState.withLock { st in
                            if st.tail?.id == tid { st.tail = nil }
                        }
                    }
                    s.tail = (tid, tailTask)
                    return childTask
                }
                if let claimed { return claimed }
            }
        }()

        let result: ProcessResult
        do {
            result = try await triggerTask.value
        } catch ProcessRunnerError.timeout {
            throw ProviderError(provider: .claudeCode, kind: .timeout, userMessage: "触发 Claude Code 计时超时")
        } catch let err as ProcessRunnerError {
            if Task.isCancelled {
                throw ProviderError.from(.cancelled, provider: .claudeCode)
            }
            throw ProviderError.from(err, provider: .claudeCode)
        } catch {
            if Task.isCancelled {
                throw ProviderError.from(.cancelled, provider: .claudeCode)
            }
            throw error
        }
        if Task.isCancelled {
            throw ProviderError.from(.cancelled, provider: .claudeCode)
        }
        try Self.parseTriggerOutput(
            stdout: result.stdout,
            stderr: result.stderr,
            exitCode: result.exitCode,
            stderrTruncated: result.stderrTruncated
        )
    }

    private func childEnvironment(for resolved: ResolvedExecutable) -> [String: String] {
        CLIEnvironment.whitelistedEnvironment(
            sourceEnv: testSourceEnv ?? ProcessInfo.processInfo.environment,
            extraSafePathDirs: resolved.extraSafePathDirs
        ).merging(Self.quietEnvironment) { _, quiet in quiet }
    }

    /// Resolves `gate` with the snapshot when `stdout` already holds a clean quota answer (BL-028).
    private static func offerEarlyAnswer(_ stdout: Data, authStatus: ClaudeAuthStatus, to gate: EarlyAnswerGate) {
        guard !gate.isResolved,
              let snapshot = try? parseUsageCommandOutput(stdout: stdout, stderr: Data(), exitCode: 0, authStatus: authStatus)
        else { return }
        gate.resolve(.answered(snapshot))
    }

    private func finishRun(generation: UInt64) {
        runState.withLock { s in
            if s.generation == generation { s.inFlight = nil }
        }
    }

    /// Aborts before launching a new child process when every caller has already left (disabled / sleep / lock).
    /// Clears `inFlight` atomically under the lock so a new caller arriving at that instant starts a fresh run
    /// rather than joining this cancelled one, while never terminating any already-running `tail` process (BL-031 P1-01).
    private func abortIfNoWaiters(generation: UInt64) throws {
        let shouldContinue = runState.withLock { s -> Bool in
            guard s.liveWaiters > 0 else {
                if s.generation == generation { s.inFlight = nil }
                return false
            }
            return true
        }
        if !shouldContinue {
            throw ProviderError(provider: .claudeCode, kind: .cancelled, userMessage: "已取消 Claude Code 刷新")
        }
    }

    private func runOnce(generation: UInt64) async throws -> ProviderSnapshot {
        try abortIfNoWaiters(generation: generation)
        // Never start while the previous claude process (or an exclusive sign-in / trigger) is still running.
        while let previous = runState.withLock({ $0.tail?.task }) {
            await previous.value
            try abortIfNoWaiters(generation: generation)
        }
        let resolved = try resolveExecutable()
        let environment = childEnvironment(for: resolved)
        // Fail closed to `/` rather than inheriting the caller's cwd (e.g. a project dir when `--probe` runs in a shell).
        let workingDirectory = Self.preparedWorkingDirectory() ?? "/"

        // BL-028: with a recent plan lookup, use claude's complete answer as soon as it is printed. The process is not
        // stopped: it exits on its own (or by its timeout) in the background, and the next run waits for it. Anything
        // that is not a clean quota answer (errors, login, model call) still waits for the exit and takes the full path.
        let reuseSeconds = authReuseSeconds
        let recentAuth = runState.withLock { s -> ClaudeAuthStatus? in
            guard let auth = s.lastAuth, let at = s.lastAuthAt,
                  Date().timeIntervalSince(at) < reuseSeconds
            else { return nil }
            return auth
        }
        let gate = EarlyAnswerGate()
        let observer: (@Sendable (Data) -> Void)?
        if let recentAuth {
            observer = { stdout in
                Self.offerEarlyAnswer(stdout, authStatus: recentAuth, to: gate)
            }
        } else {
            observer = nil
        }
        try abortIfNoWaiters(generation: generation)
        let usageRun = Task.detached(priority: .utility) { [timeoutSeconds] () throws -> ProcessResult in
            defer { gate.resolve(.processEnded) }
            return try await ProcessRunner.runOneShot(
                executablePath: resolved.executablePath,
                arguments: Self.usageArguments,
                environment: environment,
                timeoutSeconds: timeoutSeconds,
                maxStdoutBytes: Self.maxUsageOutputBytes,
                currentDirectoryPath: workingDirectory,
                stdoutObserver: observer
            )
        }
        if case let .answered(snapshot) = await gate.wait() {
            // PA-01: allocate tid, spawn tail, and publish `s.tail` inside one lock so a fast-exiting `usageRun`
            // can never clear `s.tail` before it is published and leave a permanently completed `s.tail` behind.
            runState.withLock { s in
                s.nextTailID &+= 1
                let tid = s.nextTailID
                let tail = Task.detached(priority: .utility) { [weak self] in
                    _ = try? await usageRun.value
                    self?.runState.withLock { st in
                        if st.tail?.id == tid { st.tail = nil }
                    }
                }
                s.tail = (tid, tail)
            }
            return snapshot
        }

        let usage: ProcessResult
        do {
            usage = try await usageRun.value
        } catch let err as ProcessRunnerError {
            throw ProviderError.from(err, provider: .claudeCode)
        }

        // Sequential (never concurrent with /usage) so two claude processes never race on token renewal.
        // Skipped when every caller has already gone (disabled / sleep / lock): nobody will read the plan badge (C-04).
        let anyoneWaiting = runState.withLock { $0.liveWaiters > 0 }
        let auth: ClaudeAuthStatus?
        if anyoneWaiting {
            auth = await readAuthStatus(
                executablePath: resolved.executablePath,
                environment: environment,
                workingDirectory: workingDirectory
            )
            if let auth {
                runState.withLock { s in
                    s.lastAuth = auth
                    s.lastAuthAt = Date()
                }
            }
        } else {
            auth = runState.withLock { $0.lastAuth }
        }

        do {
            return try Self.parseUsageCommandOutput(
                stdout: usage.stdout,
                stderr: usage.stderr,
                exitCode: usage.exitCode,
                authStatus: auth,
                stderrTruncated: usage.stderrTruncated
            )
        } catch is ModelCallDetected {
            runState.withLock { $0.pausedAfterModelCall = true }
            throw Self.modelCallPausedError()
        }
    }

    /// The older ~/.claude/local install is a wrapper that runs `node`; give it the (validated) directory of node too,
    /// e.g. an nvm install, which the isolated PATH would otherwise miss (C-03).
    static func addingNodeForLegacyInstall(_ resolved: ResolvedExecutable) -> ResolvedExecutable {
        let isLegacy = CLIEnvironment.legacyFallbackPaths.contains { dir in
            let canonical = URL(fileURLWithPath: dir).resolvingSymlinksInPath().path
            return resolved.executablePath.hasPrefix(canonical + "/")
        }
        guard isLegacy, let node = CLIEnvironment.findExecutableResolved(named: "node") else { return resolved }
        let dirs = resolved.extraSafePathDirs + node.extraSafePathDirs.filter { !resolved.extraSafePathDirs.contains($0) }
        return ResolvedExecutable(executablePath: resolved.executablePath, extraSafePathDirs: dirs)
    }

    private func resolveExecutable() throws -> ResolvedExecutable {
        let base = CLIEnvironment.resolveProviderExecutable(
            named: "claude",
            customPath: customExecutablePath,
            allowTempForTesting: allowTempExecutableForTesting
        )
        let resolved = allowTempExecutableForTesting ? base : base.map(Self.addingNodeForLegacyInstall)
        guard let resolved else {
            throw ProviderError(
                provider: .claudeCode,
                kind: .cliNotFound,
                userMessage: "未找到 claude 命令行，请确认已安装 Claude Code（应用从访达打开时读不到终端里的 PATH，只在常用目录查找）"
            )
        }
        return resolved
    }

    /// Plan badge and login state only; any failure is non-fatal. Output (which includes the account email) is
    /// decoded into a few fields and never logged or surfaced.
    private func readAuthStatus(
        executablePath: String,
        environment: [String: String],
        workingDirectory: String?
    ) async -> ClaudeAuthStatus? {
        guard let result = try? await ProcessRunner.runOneShot(
            executablePath: executablePath,
            arguments: Self.authStatusArguments,
            environment: environment,
            timeoutSeconds: authTimeoutSeconds,
            maxStdoutBytes: Self.maxAuthOutputBytes,
            currentDirectoryPath: workingDirectory
        ) else {
            return nil
        }
        return Self.parseAuthStatus(result.stdout)
    }

    static func modelCallPausedError() -> ProviderError {
        ProviderError(
            provider: .claudeCode,
            kind: .paused,
            userMessage: "claude /usage 未在本地执行（Claude Code 版本可能有变化），为避免消耗额度已暂停自动查询；可先将 Claude Code 更新到最新版，再点击重试"
        )
    }

    /// Private empty working directory (`0700`, owned by us, not a symlink) so no project files are in scope.
    static func preparedWorkingDirectory() -> String? {
        ProcessRunner.preparedIsolatedWorkingDirectory(suffix: "claude-cli")
    }

    // MARK: - Pure Testable Parsers

    static func parseTriggerOutput(
        stdout: Data,
        stderr: Data,
        exitCode: Int32,
        stderrTruncated: Bool = false
    ) throws {
        let candidates = decodeJSONObjects(ClaudeCLIResultDTO.self, from: stdout, where: \.hasPayload)
        let dto = candidates.last(where: \.isCommandResult) ?? candidates.last
        if exitCode == 0, dto?.isError != true {
            return
        }
        let snippet = (dto?.result ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let stderrText = BoundedDataBuffer.safeUTF8Text(from: stderr, truncated: stderrTruncated)
        var detail = snippet.isEmpty ? stderrText : snippet
        if detail.isEmpty, dto == nil {
            detail = (String(data: stdout, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if detail.isEmpty {
            detail = "claude 退出码 \(exitCode)"
        }
        throw ProviderError.classifyFailure(provider: .claudeCode, rawDetail: detail, exitCode: exitCode)
    }

    static func parseAuthStatus(_ data: Data) -> ClaudeAuthStatus? {
        guard let dto = decodeJSONObjects(ClaudeAuthStatusDTO.self, from: data, where: \.hasPayload).last else {
            return nil
        }
        return ClaudeAuthStatus(
            loggedIn: dto.loggedIn,
            subscriptionType: dto.subscriptionType,
            planTier: dto.planTier
        )
    }

    static func parseUsageCommandOutput(
        stdout: Data,
        stderr: Data,
        exitCode: Int32,
        authStatus: ClaudeAuthStatus?,
        now: Date = Date(),
        stderrTruncated: Bool = false
    ) throws -> ProviderSnapshot {
        let candidates = decodeJSONObjects(ClaudeCLIResultDTO.self, from: stdout, where: \.hasPayload)
        if candidates.contains(where: \.indicatesModelCall) {
            throw ModelCallDetected()
        }
        let dto = candidates.last(where: \.isCommandResult) ?? candidates.last

        let text = dto?.result ?? ""
        let loginExpiresAt = dto?.credentialExpiresAt.flatMap(QuotaWindow.parseISO8601)
        let loginEnded = loginExpiresAt.map { now >= $0 } ?? false
        if exitCode == 0, let dto, dto.isError != true, !loginEnded {
            let parsed = parseUsageText(text, now: now)
            if !parsed.windows.isEmpty {
                return buildSnapshot(parsed, authStatus: authStatus, now: now, loginExpiresAt: loginExpiresAt)
            }
        }

        let endReason = text.lowercased().contains("reached its time limit")
            ? LoginEndReason.timeLimit
            : LoginEndReason.infer(expectedEnd: loginExpiresAt, now: now)

        if authStatus?.loggedIn == false {
            throw ProviderError(
                provider: .claudeCode,
                kind: .authRequired,
                userMessage: "Claude Code 未登录，请在终端运行 \(ProviderID.claudeCode.loginHint) 登录"
            ).addingLoginEndReason(endReason)
        }

        let stderrText = BoundedDataBuffer.safeUTF8Text(from: stderr, truncated: stderrTruncated)
        // Keep the raw text (capped at the redaction input limit) for classification: redacting first would mask
        // keywords such as `invalid_grant` / `expired` sitting in a `token: …` value and turn a login problem into a
        // generic failure (RR-SEC-01). ProviderError.init redacts the whole text once before shortening it to 280,
        // so a key cut at the display limit still never leaks (SEC-B19-02). Not cut here: the redaction cuts after it
        // removes ANSI and invisible marks, so a cut never lands inside a key it cannot see (SEC-20-01, RR-21-01).
        // The text is already bounded by `maxUsageOutputBytes`.
        let snippet = text.trimmingCharacters(in: .whitespacesAndNewlines)

        // The CLI answered normally but printed no quota line: it could not fetch usage and had no recent snapshot.
        let noUsageData = exitCode == 0 && dto != nil && dto?.isError != true && !hasUsedPercent(text)
        let lowerText = text.lowercased()
        let mentionsLogin = lowerText.contains("/login") || lowerText.contains("auth login")
        let inExpiryWindow = loginExpiresAt.map { now >= $0.addingTimeInterval(-LoginEndReason.endDateUncertainty) } ?? false
        if loginEnded || (noUsageData && (mentionsLogin || inExpiryWindow)) {
            throw ProviderError(
                provider: .claudeCode,
                kind: .authRequired,
                userMessage: "Claude Code 登录已到期，请在终端运行 \(ProviderID.claudeCode.loginHint) 重新登录"
            ).addingLoginEndReason(endReason)
        }

        if exitCode == 0, let dto, dto.isError != true {
            // Network, rate limit or service trouble: classify as network so wake-up retry applies.
            // A real output format change still contains "% used" and falls through to invalidResponse.
            if noUsageData {
                throw ProviderError(
                    provider: .claudeCode,
                    kind: .networkFailure,
                    userMessage: "暂时未取到 Claude Code 额度（网络或服务暂不可用），稍后会自动重试",
                    diagnosticDetail: snippet.isEmpty ? nil : snippet
                )
            }
            throw ProviderError.unrecognizedOutput(provider: .claudeCode, diagnosticDetail: snippet.isEmpty ? nil : snippet)
        }

        var detail = snippet.isEmpty ? stderrText : snippet
        if detail.isEmpty, dto == nil {
            // Not cut here either; see `snippet` (RR-21-01).
            detail = (String(data: stdout, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if detail.isEmpty {
            detail = "claude 退出码 \(exitCode)"
        }
        throw ProviderError.classifyFailure(provider: .claudeCode, rawDetail: detail, exitCode: exitCode)
            .addingLoginEndReason(endReason)
    }

    struct ParsedUsageText: Equatable {
        var windows: [QuotaWindow]
        var usingOverage: Bool
    }

    /// Parses the `/usage` text lines `<title>: <N>% used[ · resets <when>]`.
    static func parseUsageText(_ raw: String, now: Date = Date()) -> ParsedUsageText {
        let text = normalizeSpaces(raw)
        var windows: [QuotaWindow] = []
        var seenIDs = Set<String>()
        guard let lineRegex = usageLineRegex else { return ParsedUsageText(windows: [], usingOverage: false) }

        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            // Quota lines come first; the "What's contributing" section holds user-named skills/agents, never quota.
            if line.lowercased().contains("contributing to your usage") { break }
            guard !line.isEmpty, line.utf16.count <= maxUsageLineLength else { continue }
            let range = NSRange(line.startIndex..., in: line)
            guard let match = lineRegex.firstMatch(in: line, range: range),
                  let titleRange = Range(match.range(at: 1), in: line),
                  let pctRange = Range(match.range(at: 2), in: line),
                  let restRange = Range(match.range(at: 3), in: line),
                  let usedPct = Double(line[pctRange]), usedPct.isFinite,
                  let kind = windowKind(forTitle: String(line[titleRange])),
                  !seenIDs.contains(kind.id)
            else {
                continue
            }
            seenIDs.insert(kind.id)

            let clampedUsed = min(max(usedPct, 0), 100)
            let remaining = QuotaWindow.clampFraction((100 - clampedUsed) / 100)
            let resetState: QuotaResetState
            if let resetText = resetsText(in: String(line[restRange])) {
                // An unreadable time is unknown, never "untouched".
                resetState = parseResetText(resetText, now: now).map {
                    QuotaWindow.resetState(
                        epoch: $0.timeIntervalSince1970, remainingFraction: remaining, windowMinutes: kind.minutes, now: now
                    )
                } ?? .unknown
            } else {
                resetState = QuotaWindow.resetState(
                    epoch: nil, remainingFraction: remaining, windowMinutes: kind.minutes, now: now
                )
            }
            windows.append(
                QuotaWindow(
                    id: kind.id,
                    label: kind.label,
                    shortLabel: kind.shortLabel,
                    remainingFraction: remaining,
                    resetState: resetState,
                    windowMinutes: kind.minutes
                )
            )
        }

        let usingOverage = text.lowercased().contains("using your overages")
        return ParsedUsageText(windows: windows, usingOverage: usingOverage)
    }

    private struct WindowKind {
        let id: String
        let label: String
        let shortLabel: String
        let minutes: Int
    }

    private static func windowKind(forTitle rawTitle: String) -> WindowKind? {
        let title = rawTitle.trimmingCharacters(in: .whitespaces)
        let lower = title.lowercased()
        if lower.contains("session") {
            return WindowKind(id: "claude-5h", label: "5小时额度", shortLabel: "5小时", minutes: 300)
        }
        guard lower.contains("week") else { return nil }

        var scope = ""
        if let open = title.firstIndex(of: "("), let close = title.lastIndex(of: ")"), open < close {
            scope = String(title[title.index(after: open)..<close]).trimmingCharacters(in: .whitespaces)
        }
        let scopeLower = scope.lowercased()
        if scope.isEmpty || scopeLower.contains("all models") {
            return WindowKind(id: "claude-7d", label: "每周额度", shortLabel: "每周", minutes: 10_080)
        }
        if scopeLower.contains("sonnet") {
            return WindowKind(id: "claude-7d-sonnet", label: "Sonnet 每周", shortLabel: "Sonnet", minutes: 10_080)
        }
        if scopeLower.contains("opus") {
            return WindowKind(id: "claude-7d-opus", label: "Opus 每周", shortLabel: "Opus", minutes: 10_080)
        }
        let name = Sanitizer.sanitizeText(scope, maxLength: 24)
        let slug = String(name.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) && $0.isASCII })
        guard !name.isEmpty, !slug.isEmpty else { return nil }
        return WindowKind(id: "claude-7d-\(slug)", label: "\(name) 每周", shortLabel: name, minutes: 10_080)
    }

    private static func resetsText(in rest: String) -> String? {
        guard let regex = resetsSuffixRegex,
              let match = regex.firstMatch(in: rest, range: NSRange(rest.startIndex..., in: rest)),
              let range = Range(match.range(at: 1), in: rest)
        else {
            return nil
        }
        let value = String(rest[range]).trimmingCharacters(in: .whitespaces)
        return value.isEmpty ? nil : value
    }

    /// Parses Claude Code's reset text, always rendered as en-US: `Dec 7 at 10:30pm (America/Los_Angeles)`,
    /// `Dec 9 at 8pm (…)`, `Jan 2, 2027 at 8pm (…)` (year only when it differs from now), or time only `10:30pm (…)`.
    static func parseResetText(_ raw: String, now: Date = Date()) -> Date? {
        var text = normalizeSpaces(raw).trimmingCharacters(in: .whitespaces)
        var timeZone = TimeZone.current
        if let tzRegex = trailingTimeZoneRegex,
           let match = tzRegex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let nameRange = Range(match.range(at: 1), in: text),
           let fullRange = Range(match.range, in: text)
        {
            let name = String(text[nameRange]).trimmingCharacters(in: .whitespaces)
            timeZone = TimeZone(identifier: name) ?? TimeZone(abbreviation: name) ?? TimeZone.current
            text = String(text[..<fullRange.lowerBound]).trimmingCharacters(in: .whitespaces)
        }

        guard let regex = resetDateRegex,
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
        else {
            return nil
        }
        func group(_ index: Int) -> String? {
            guard let range = Range(match.range(at: index), in: text) else { return nil }
            return String(text[range])
        }

        guard let hour12 = group(4).flatMap(Int.init), (1...12).contains(hour12) else { return nil }
        let minute = group(5).flatMap(Int.init) ?? 0
        guard (0...59).contains(minute) else { return nil }
        let isPM = group(6)?.lowercased() == "p"
        let hour24 = (hour12 % 12) + (isPM ? 12 : 0)

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let today = calendar.dateComponents([.year, .month, .day], from: now)

        /// The wall-clock time on the given day, or nil for overflowed dates (e.g. Feb 31) and nonexistent DST-gap
        /// times instead of silently shifting them.
        func wallClock(year: Int, month: Int, day: Int) -> Date? {
            let components = DateComponents(year: year, month: month, day: day, hour: hour24, minute: minute, second: 0)
            guard let date = calendar.date(from: components) else { return nil }
            let check = calendar.dateComponents([.month, .day, .hour, .minute], from: date)
            guard check.month == month, check.day == day, check.hour == hour24, check.minute == minute else { return nil }
            return date
        }

        guard let thisYear = today.year, let thisMonth = today.month, let thisDay = today.day else { return nil }
        if let monthName = group(1) {
            let prefix = String(monthName.lowercased().prefix(3))
            guard let monthIndex = monthPrefixes.firstIndex(of: prefix),
                  let day = group(2).flatMap(Int.init), (1...31).contains(day)
            else {
                return nil
            }
            if let year = group(3).flatMap(Int.init) {
                return wallClock(year: year, month: monthIndex + 1, day: day)
            }
            // No year: the occurrence nearest to now. Around New Year `Jan 2` is next year's (and a stale `Dec 30`
            // last year's), whichever zone decided that the year was not worth printing (BL-020, INV-RESET-ROUNDTRIP).
            // Quota windows reset within a week, so a nearest date more than 35 days away means this year's date does
            // not exist (Feb 29, a DST gap): unknown, never a date in another year (QUAL-20-02).
            guard let nearest = [thisYear - 1, thisYear, thisYear + 1]
                .compactMap({ wallClock(year: $0, month: monthIndex + 1, day: day) })
                .min(by: { abs($0.timeIntervalSince(now)) < abs($1.timeIntervalSince(now)) }),
                abs(nearest.timeIntervalSince(now)) <= Self.maxUndatedResetDistance
            else { return nil }
            return nearest
        }

        // Time only (an older output form; current CLIs print a date): today while still ahead, otherwise tomorrow.
        // Validate tomorrow through `wallClock` too so DST spring-forward neither drops valid tomorrow times when
        // today's wall-clock time fell in the gap nor silently shifts tomorrow's gap time forward an hour (BL-025).
        if let todayDate = wallClock(year: thisYear, month: thisMonth, day: thisDay), todayDate >= now {
            return todayDate
        }
        guard let tomorrowStart = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)) else {
            return nil
        }
        let tom = calendar.dateComponents([.year, .month, .day], from: tomorrowStart)
        guard let ty = tom.year, let tm = tom.month, let td = tom.day else { return nil }
        return wallClock(year: ty, month: tm, day: td)
    }

    private static func buildSnapshot(_ parsed: ParsedUsageText, authStatus: ClaudeAuthStatus?, now: Date, loginExpiresAt: Date?) -> ProviderSnapshot {
        var badges: [ProviderBadge] = []
        if let plan = QuotaFormatter.formatPlanBadge(authStatus?.subscriptionType) {
            badges.append(
                ProviderBadge(
                    id: "claude-plan",
                    text: plan,
                    helpText: "订阅计划：\(plan)"
                )
            )
        }
        if let tierBadge = formatRateLimitTierBadge(authStatus?.planTier) {
            badges.append(tierBadge)
        }
        if parsed.usingOverage {
            badges.append(
                ProviderBadge(
                    id: "claude-extra-usage",
                    text: "超额中",
                    helpText: "正在使用超额按量计费"
                )
            )
        }
        let group = QuotaGroup(
            id: "claude-primary",
            title: "Claude Code 主额度",
            shortTitle: "Claude",
            windows: parsed.windows
        )
        return ProviderSnapshot(providerID: .claudeCode, badges: badges, groups: [group], fetchedAt: now, loginExpiresAt: loginExpiresAt)
    }

    static func formatRateLimitTierBadge(_ rawTier: String?) -> ProviderBadge? {
        guard let raw = rawTier?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        if let regex = multiplierRegex,
           let match = regex.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)),
           let range = Range(match.range(at: 1), in: raw)
        {
            let factor = String(raw[range])
            return ProviderBadge(
                id: "claude-tier-multiplier",
                text: "\(factor)×",
                helpText: "额度倍率：\(factor)×"
            )
        }
        return nil
    }

    private static func hasUsedPercent(_ text: String) -> Bool {
        guard let regex = anyUsedPercentRegex else { return false }
        return regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static func normalizeSpaces(_ text: String) -> String {
        var out = text
        for space in ["\u{202F}", "\u{00A0}", "\u{2009}", "\u{2007}"] {
            out = out.replacingOccurrences(of: space, with: " ")
        }
        return out
    }

    /// Decodes the whole output when it is a single matching JSON object, or else every line that decodes to one
    /// (tolerates leading/trailing warnings and skips unrelated JSON log objects whose fields are all optional,
    /// BL-031 P2-02).
    private static func decodeJSONObjects<T: Decodable>(
        _ type: T.Type,
        from data: Data,
        where predicate: (T) -> Bool
    ) -> [T] {
        let decoder = JSONDecoder()
        if let whole = try? decoder.decode(T.self, from: data) {
            return predicate(whole) ? [whole] : []
        }
        guard let text = String(data: data, encoding: .utf8) else { return [] }
        var objects: [T] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("{"), let lineData = trimmed.data(using: .utf8) else { continue }
            if let decoded = try? decoder.decode(T.self, from: lineData), predicate(decoded) {
                objects.append(decoded)
            }
        }
        return objects
    }
}

// MARK: - Internal DTOs

struct ClaudeAuthStatus: Equatable, Sendable {
    let loggedIn: Bool?
    let subscriptionType: String?
    let planTier: String?
}

/// Only the fields we need; everything else (including the account email) is never decoded.
private struct ClaudeAuthStatusDTO: Decodable {
    let loggedIn: Bool?
    let subscriptionType: String?
    let planTier: String?

    var hasPayload: Bool {
        loggedIn != nil || subscriptionType != nil || planTier != nil
    }
}

private struct ClaudeCLIResultDTO: Decodable {
    let type: String?
    let isError: Bool?
    let result: String?
    let numTurns: Int?
    let totalCostUsd: Double?
    let localCommand: String?
    let credentialExpiresAt: String?

    var isCommandResult: Bool {
        type?.lowercased() == "result"
    }

    var hasPayload: Bool {
        isCommandResult
            || isError != nil
            || result != nil
            || numTurns != nil
            || totalCostUsd != nil
            || localCommand != nil
            || credentialExpiresAt != nil
    }

    var indicatesModelCall: Bool {
        (numTurns ?? 0) > 0
            || (totalCostUsd ?? 0) > 0
            || (localCommand.map { $0 != "usage" } ?? false)
    }

    enum CodingKeys: String, CodingKey {
        case type
        case isError = "is_error"
        case result
        case numTurns = "num_turns"
        case totalCostUsd = "total_cost_usd"
        case localCommand = "local_command"
        case credentialExpiresAt = "credential_expires_at"
    }
}

/// Hands a run the first clean `/usage` answer read while claude is still running, or tells it the process ended
/// without one (BL-028). Resolves once; later calls are ignored.
private final class EarlyAnswerGate: Sendable {
    enum Outcome: Sendable {
        case answered(ProviderSnapshot)
        case processEnded
    }

    private struct State: Sendable {
        var outcome: Outcome?
        var waiter: CheckedContinuation<Outcome, Never>?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var isResolved: Bool {
        state.withLock { $0.outcome != nil }
    }

    func resolve(_ outcome: Outcome) {
        let waiter = state.withLock { s -> CheckedContinuation<Outcome, Never>? in
            guard s.outcome == nil else { return nil }
            s.outcome = outcome
            defer { s.waiter = nil }
            return s.waiter
        }
        waiter?.resume(returning: outcome)
    }

    func wait() async -> Outcome {
        await withCheckedContinuation { continuation in
            let ready = state.withLock { s -> Outcome? in
                if let outcome = s.outcome { return outcome }
                s.waiter = continuation
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }
}

/// One-shot broadcast latch used to serialize exclusive `claude` CLI runs (sign-in / trigger) against `/usage`.
private final class CompletionLatch: Sendable {
    private struct State: Sendable {
        var done = false
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func signal() {
        let waiters = state.withLock { s -> [CheckedContinuation<Void, Never>] in
            guard !s.done else { return [] }
            s.done = true
            defer { s.waiters.removeAll() }
            return s.waiters
        }
        for waiter in waiters { waiter.resume() }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            let alreadyDone = state.withLock { s -> Bool in
                if s.done { return true }
                s.waiters.append(continuation)
                return false
            }
            if alreadyDone { continuation.resume() }
        }
    }
}
