import Foundation
import Darwin

public struct CodexProvider: UsageProvider, Sendable {
    public let id: ProviderID = .codex
    public let timeoutSeconds: TimeInterval
    public let triggerTimeoutSeconds: TimeInterval
    public let customExecutablePath: String?
    public let clientVersion: String
    let allowTempExecutableForTesting: Bool

    private static let maxLineBytes = 262_144          // 256 KB per JSON-RPC line
    private static let maxTotalStdoutBytes = 1_048_576 // 1 MB total stdout
    private static let maxLines = 500
    private static let maxTriggerStdoutBytes = 262_144 // 256 KB

    public init(
        timeoutSeconds: TimeInterval = 20,
        triggerTimeoutSeconds: TimeInterval = 45,
        customExecutablePath: String? = nil,
        clientVersion: String? = nil
    ) {
        self.timeoutSeconds = timeoutSeconds
        self.triggerTimeoutSeconds = triggerTimeoutSeconds
        self.customExecutablePath = customExecutablePath
        self.clientVersion = clientVersion
            ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
            ?? "1.0.0"
        self.allowTempExecutableForTesting = false
    }

    init(
        timeoutSeconds: TimeInterval = 20,
        triggerTimeoutSeconds: TimeInterval = 45,
        testExecutablePath: String,
        clientVersion: String = "1.0.0-test"
    ) {
        self.timeoutSeconds = timeoutSeconds
        self.triggerTimeoutSeconds = triggerTimeoutSeconds
        self.customExecutablePath = testExecutablePath
        self.clientVersion = clientVersion
        self.allowTempExecutableForTesting = true
    }

    public var supportsCountdownTrigger: Bool { true }

    static func triggerArguments(workingDirectory: String) -> [String] {
        [
            "exec",
            "--ephemeral",
            "--ignore-user-config",
            "--ignore-rules",
            "--skip-git-repo-check",
            "--sandbox", "read-only",
            "--web-search", "disabled",
            "--no-read-memories",
            "--no-subagents",
            "--reasoning-summary", "none",
            "--effort", "low",
            "--verbosity", "low",
            "--color", "never",
            "--json",
            "-C", workingDirectory,
            "Reply with ok."
        ]
    }

    /// Minimal fallback flag set for older Codex CLI releases that lack newer isolation flags.
    static func fallbackTriggerArguments(workingDirectory: String) -> [String] {
        [
            "exec",
            "--ephemeral",
            "--skip-git-repo-check",
            "--sandbox", "read-only",
            "--color", "never",
            "--json",
            "-C", workingDirectory,
            "Reply with ok."
        ]
    }

    /// Sends a minimal ephemeral message via `codex exec` to start an untouched 5-hour quota window (BL-034).
    public func triggerCountdown() async throws {
        guard let resolved = CLIEnvironment.resolveProviderExecutable(
            named: "codex",
            customPath: customExecutablePath,
            allowTempForTesting: allowTempExecutableForTesting
        ) else {
            throw ProviderError(
                provider: .codex,
                kind: .cliNotFound,
                userMessage: "未找到 codex 命令行，请确认已安装 Codex（应用从访达打开时读不到终端里的 PATH，只在常用目录查找）"
            )
        }

        let workingDirectory = ProcessRunner.preparedIsolatedWorkingDirectory(suffix: "codex-trigger")
            ?? ProcessRunner.neutralWorkingDirectory
        let environment = CLIEnvironment.whitelistedEnvironment(extraSafePathDirs: resolved.extraSafePathDirs)

        func runExec(arguments: [String]) async throws -> ProcessResult {
            do {
                return try await ProcessRunner.runOneShot(
                    executablePath: resolved.executablePath,
                    arguments: arguments,
                    environment: environment,
                    timeoutSeconds: triggerTimeoutSeconds,
                    maxStdoutBytes: Self.maxTriggerStdoutBytes,
                    currentDirectoryPath: workingDirectory
                )
            } catch ProcessRunnerError.timeout {
                throw ProviderError(provider: .codex, kind: .timeout, userMessage: "触发 Codex 计时超时")
            } catch let err as ProcessRunnerError {
                throw ProviderError.from(err, provider: .codex)
            }
        }

        var result = try await runExec(arguments: Self.triggerArguments(workingDirectory: workingDirectory))
        if Self.isUnsupportedFlagError(
            exitCode: result.exitCode,
            stdout: result.stdout,
            stderr: result.stderr,
            stderrTruncated: result.stderrTruncated
        ) {
            result = try await runExec(arguments: Self.fallbackTriggerArguments(workingDirectory: workingDirectory))
        }

        try Self.parseTriggerOutput(
            stdout: result.stdout,
            stderr: result.stderr,
            exitCode: result.exitCode,
            stderrTruncated: result.stderrTruncated
        )
    }

    static func isUnsupportedFlagError(
        exitCode: Int32,
        stdout: Data,
        stderr: Data,
        stderrTruncated: Bool = false
    ) -> Bool {
        guard exitCode != 0 else { return false }
        let combined = (
            BoundedDataBuffer.safeUTF8Text(from: stderr, truncated: stderrTruncated)
            + "\n"
            + (String(data: stdout, encoding: .utf8) ?? "")
        ).lowercased()
        return combined.contains("unexpected argument")
            || combined.contains("unrecognized option")
            || combined.contains("unknown flag")
            || combined.contains("unknown option")
    }

    static func parseTriggerOutput(
        stdout: Data,
        stderr: Data,
        exitCode: Int32,
        stderrTruncated: Bool = false
    ) throws {
        let decoder = JSONDecoder()
        var eventError: String?
        var sawTurnCompleted = false
        var sawTurnFailed = false
        if let outText = String(data: stdout, encoding: .utf8) {
            for rawLine in outText.split(whereSeparator: \.isNewline) {
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                guard line.hasPrefix("{"), let data = line.data(using: .utf8),
                      let event = try? decoder.decode(CodexExecEventDTO.self, from: data)
                else { continue }
                let type = event.type?.lowercased()
                if type == "turn.completed" {
                    // PA-02: transient `{"type":"error","message":"Reconnecting..."}` events may precede recovery.
                    sawTurnCompleted = true
                    eventError = nil
                } else if type == "turn.failed" {
                    sawTurnFailed = true
                    let msg = (event.error?.message ?? event.message)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    eventError = (msg?.isEmpty == false) ? msg : "turn.failed"
                } else if type == "error" {
                    let msg = (event.error?.message ?? event.message)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let msg, !msg.isEmpty {
                        eventError = msg
                    }
                }
            }
        }

        if exitCode == 0, !sawTurnFailed, (sawTurnCompleted || eventError == nil) {
            return
        }

        let stderrText = BoundedDataBuffer.safeUTF8Text(from: stderr, truncated: stderrTruncated)
        var detail = eventError ?? stderrText
        if detail.isEmpty, let outText = String(data: stdout, encoding: .utf8) {
            detail = outText.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if detail.isEmpty {
            detail = "codex 退出码 \(exitCode)"
        }
        throw ProviderError.classifyFailure(provider: .codex, rawDetail: detail, exitCode: exitCode)
    }

    public func fetch() async throws -> ProviderSnapshot {
        guard let resolved = CLIEnvironment.resolveProviderExecutable(
            named: "codex",
            customPath: customExecutablePath,
            allowTempForTesting: allowTempExecutableForTesting
        ) else {
            throw ProviderError(
                provider: .codex,
                kind: .cliNotFound,
                userMessage: "未找到 codex 命令行，请确认已安装 Codex（应用从访达打开时读不到终端里的 PATH，只在常用目录查找）"
            )
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: resolved.executablePath)
        process.arguments = ["app-server", "--stdio"]
        process.environment = CLIEnvironment.whitelistedEnvironment(extraSafePathDirs: resolved.extraSafePathDirs)
        process.currentDirectoryURL = URL(fileURLWithPath: ProcessRunner.neutralWorkingDirectory, isDirectory: true)

        let terminationGuard = ProcessTerminationGuard(process: process)

        return try await ProcessRunner.runDetached(terminationGuard: terminationGuard) {
            try self.fetchSynchronously(process: process, terminationGuard: terminationGuard)
        }
    }

    private func fetchSynchronously(
        process: Process,
        terminationGuard: ProcessTerminationGuard
    ) throws -> ProviderSnapshot {
        // Check pre-start cancellation before spawning child (R2-03).
        if terminationGuard.stopReason == .cancelled {
            throw ProviderError(provider: .codex, kind: .cancelled, userMessage: "已取消 Codex 刷新")
        }

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        // Prevent SIGPIPE termination if codex exits before stdin writes complete.
        ProcessRunner.disableSIGPIPE(on: stdinPipe.fileHandleForWriting.fileDescriptor)

        // Synchronously drain stderr alongside stdout via poll() to eliminate async readabilityHandler races (R3-08).
        let stderrBuffer = BoundedDataBuffer(maxBytes: ProcessRunner.defaultMaxStderrBytes)
        let stdoutFD = stdoutPipe.fileHandleForReading.fileDescriptor
        var stderrFD: Int32 = stderrPipe.fileHandleForReading.fileDescriptor

        defer {
            try? stdinPipe.fileHandleForWriting.close()
            terminationGuard.ensureReaped(gracePeriodSeconds: 0.15)
            try? stdoutPipe.fileHandleForReading.close()
            try? stderrPipe.fileHandleForReading.close()
        }

        do {
            try process.run()
            terminationGuard.markStarted()
            try? stdinPipe.fileHandleForReading.close()
            try? stdoutPipe.fileHandleForWriting.close()
            try? stderrPipe.fileHandleForWriting.close()
        } catch {
            try? stdinPipe.fileHandleForReading.close()
            try? stdoutPipe.fileHandleForWriting.close()
            try? stderrPipe.fileHandleForWriting.close()
            throw ProviderError(
                provider: .codex,
                kind: .processFailed,
                userMessage: "无法启动 codex 命令行",
                diagnosticDetail: error.localizedDescription
            )
        }

        if terminationGuard.stopReason == .cancelled {
            throw ProviderError(provider: .codex, kind: .cancelled, userMessage: "已取消 Codex 刷新")
        }

        let deadline = UptimeClock.now() + timeoutSeconds
        let timeoutWork = ProcessRunner.armTimeout(timeoutSeconds, for: terminationGuard)
        defer { timeoutWork.cancel() }

        func throwIfAborted() throws {
            switch terminationGuard.stopReason {
            case .timeout:
                throw ProviderError(provider: .codex, kind: .timeout, userMessage: "读取 Codex 额度超时")
            case .cancelled:
                throw ProviderError(provider: .codex, kind: .cancelled, userMessage: "已取消 Codex 刷新")
            case .outputLimitExceeded:
                throw ProviderError(provider: .codex, kind: .outputLimitExceeded, userMessage: "Codex 输出超出安全上限")
            case .none, .completed:
                break
            }
        }

        func drainStderrBounded(maxSeconds: TimeInterval = 0.2) {
            guard stderrFD >= 0, !stderrBuffer.snapshot().exceeded else { return }
            let drainDeadline = min(deadline, UptimeClock.now() + maxSeconds)
            var buf = [UInt8](repeating: 0, count: 4096)
            while stderrFD >= 0 {
                // Loop-head invariants: enforce the uptime deadline and abort stopReason even under continuous stderr writes (R4-04).
                if UptimeClock.now() >= drainDeadline { break }
                let reason = terminationGuard.stopReason
                if reason != .none && reason != .completed { break }

                let remMs = Int32(max(1, min((drainDeadline - UptimeClock.now()) * 1000.0, 50)))
                var pfd = pollfd(fd: stderrFD, events: Int16(POLLIN), revents: 0)
                let r = Darwin.poll(&pfd, 1, remMs)
                if r < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if r == 0 {
                    continue
                }
                if (pfd.revents & Int16(POLLIN | POLLHUP)) != 0 {
                    let n = Darwin.read(stderrFD, &buf, buf.count)
                    if n > 0 {
                        if stderrBuffer.append(Data(buf[0..<n])) {
                            break
                        }
                    } else if n == 0 || (n < 0 && errno != EINTR) {
                        stderrFD = -1
                        break
                    }
                } else {
                    stderrFD = -1
                    break
                }
            }
        }

        let rpcEncoder = JSONEncoder()
        let rpcDecoder = JSONDecoder()

        func writeJSONLine<T: Encodable>(_ payload: T) throws {
            let encoded: Data
            do {
                encoded = try rpcEncoder.encode(payload)
            } catch {
                throw ProviderError(
                    provider: .codex,
                    kind: .processFailed,
                    userMessage: "Codex 请求编码失败",
                    diagnosticDetail: error.localizedDescription
                )
            }
            var framed = encoded
            framed.append(0x0A)
            do {
                try stdinPipe.fileHandleForWriting.write(contentsOf: framed)
            } catch {
                try? stdinPipe.fileHandleForWriting.close()
                // Surface timeout/cancel/limit aborts before classifying EPIPE as processFailed (R4-05).
                try throwIfAborted()
                drainStderrBounded()
                terminationGuard.ensureReaped(gracePeriodSeconds: 0.15)
                try throwIfAborted()
                let stderrText = stderrBuffer.safeUTF8Text()
                throw ProviderError.classifyFailure(
                    provider: .codex,
                    rawDetail: stderrText.isEmpty ? error.localizedDescription : stderrText,
                    exitCode: process.isRunning ? nil : process.terminationStatus
                )
            }
        }

        try writeJSONLine(
            JSONRPCInitializeRequest(
                id: 1,
                params: .init(
                    clientInfo: .init(name: "acc-usage-monitor", version: clientVersion),
                    capabilities: .init()
                )
            )
        )

        var lineBuffer = Data()
        var totalBytesRead = 0
        var linesProcessed = 0
        var sentRateLimitsRequest = false
        var readBuf = [UInt8](repeating: 0, count: 4096)

        func processLine(_ lineData: Data) throws -> ProviderSnapshot? {
            guard !lineData.isEmpty else { return nil }
            linesProcessed += 1
            if linesProcessed > Self.maxLines {
                terminationGuard.abort(reason: .outputLimitExceeded)
                throw ProviderError(
                    provider: .codex,
                    kind: .outputLimitExceeded,
                    userMessage: "Codex 返回行数超出安全上限"
                )
            }
            guard let outcome = try Self.parseJSONRPCLine(lineData, decoder: rpcDecoder) else {
                return nil
            }
            switch outcome {
            case .initializeOK:
                if !sentRateLimitsRequest {
                    sentRateLimitsRequest = true
                    try writeJSONLine(JSONRPCInitializedNotification())
                    try writeJSONLine(JSONRPCRateLimitsRequest(id: 2))
                }
                return nil
            case let .rateLimits(snapshot):
                _ = terminationGuard.markLogicalCompletion()
                return snapshot
            }
        }

        while true {
            try throwIfAborted()

            let remainingMs = Int32(min(max((deadline - UptimeClock.now()) * 1000.0, 0), 500))
            if remainingMs <= 0 {
                terminationGuard.abort(reason: .timeout)
                throw ProviderError(provider: .codex, kind: .timeout, userMessage: "读取 Codex 额度超时")
            }

            var pfds: [pollfd] = [
                pollfd(fd: stdoutFD, events: Int16(POLLIN), revents: 0),
                pollfd(fd: stderrFD, events: Int16(POLLIN), revents: 0)
            ]
            let pollCount: nfds_t = stderrFD >= 0 ? 2 : 1
            let pollRes = Darwin.poll(&pfds, pollCount, remainingMs)
            if pollRes == 0 {
                continue
            }
            if pollRes < 0 {
                if errno == EINTR { continue }
                break
            }

            // Drain stderr first when readable; set stderrFD = -1 on EOF/HUP so poll never busy-spins.
            if pollCount == 2 && pfds[1].revents != 0 {
                let n = Darwin.read(stderrFD, &readBuf, readBuf.count)
                if n > 0 {
                    _ = stderrBuffer.append(readBuf[0..<n])
                } else if n == 0 || (n < 0 && errno != EINTR) {
                    stderrFD = -1
                }
            }

            if pfds[0].revents != 0 {
                let bytesRead = Darwin.read(stdoutFD, &readBuf, readBuf.count)
                if bytesRead < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if bytesRead == 0 {
                    break
                }
                totalBytesRead += bytesRead
                if totalBytesRead > Self.maxTotalStdoutBytes {
                    terminationGuard.abort(reason: .outputLimitExceeded)
                    throw ProviderError(
                        provider: .codex,
                        kind: .outputLimitExceeded,
                        userMessage: "Codex 返回数据超过 1 MB 上限"
                    )
                }
                lineBuffer.append(contentsOf: readBuf[0..<bytesRead])

                // O(N) cursor scan over `lineBuffer`, compacting once per read instead of shifting per line.
                var scanStart = lineBuffer.startIndex
                while let newlineIdx = lineBuffer[scanStart...].firstIndex(of: 0x0A) {
                    let lineLen = newlineIdx - scanStart
                    if lineLen > Self.maxLineBytes {
                        terminationGuard.abort(reason: .outputLimitExceeded)
                        throw ProviderError(
                            provider: .codex,
                            kind: .outputLimitExceeded,
                            userMessage: "Codex 单行响应超过 256 KB 上限"
                        )
                    }
                    let lineData = Data(lineBuffer[scanStart..<newlineIdx])
                    scanStart = newlineIdx + 1
                    if let snapshot = try processLine(lineData) {
                        return snapshot
                    }
                }
                if scanStart > lineBuffer.startIndex {
                    lineBuffer.removeSubrange(lineBuffer.startIndex..<scanStart)
                }

                if lineBuffer.count > Self.maxLineBytes {
                    terminationGuard.abort(reason: .outputLimitExceeded)
                    throw ProviderError(
                        provider: .codex,
                        kind: .outputLimitExceeded,
                        userMessage: "Codex 单行响应超过 256 KB 上限"
                    )
                }
            }
        }

        if !lineBuffer.isEmpty, let snapshot = try processLine(lineBuffer) {
            return snapshot
        }

        try throwIfAborted()
        drainStderrBounded()
        terminationGuard.ensureReaped(gracePeriodSeconds: 0.15)
        // Re-check after the grace/reap window so a timeout/cancel arriving during exit isn't misclassified (PC-02).
        try throwIfAborted()
        let stderrText = stderrBuffer.safeUTF8Text()
        throw ProviderError.classifyFailure(
            provider: .codex,
            rawDetail: stderrText.isEmpty ? "未收到 Codex 额度响应" : stderrText,
            exitCode: process.isRunning ? nil : process.terminationStatus
        )
    }

    // MARK: - Pure Testable JSON-RPC Parsers (Typed Codable — Immune to CFBoolean Confusion)

    public enum RPCLineOutcome: Equatable, Sendable {
        case initializeOK
        case rateLimits(ProviderSnapshot)
    }

    public static func parseJSONRPCLine(
        _ lineData: Data,
        now: Date = Date(),
        decoder: JSONDecoder = JSONDecoder()
    ) throws -> RPCLineOutcome? {
        guard let envelope = try? decoder.decode(JSONRPCEnvelopeHeader.self, from: lineData),
              envelope.method == nil,
              let id = envelope.id
        else {
            return nil
        }

        if id == 1 {
            if let err = envelope.error {
                let rawMsg = err.message ?? "JSON-RPC error \(err.codeDescription)"
                throw ProviderError.classifyFailure(provider: .codex, rawDetail: rawMsg)
            }
            return .initializeOK
        }

        if id == 2 {
            if let err = envelope.error {
                let rawMsg = err.message ?? "JSON-RPC error \(err.codeDescription)"
                throw ProviderError.classifyFailure(provider: .codex, rawDetail: rawMsg)
            }
            let response: JSONRPCRateLimitsResponse
            do {
                response = try decoder.decode(JSONRPCRateLimitsResponse.self, from: lineData)
            } catch {
                throw ProviderError.unrecognizedOutput(
                    provider: .codex,
                    diagnosticDetail: "额度数据格式异常：\(error.localizedDescription)"
                )
            }
            guard let result = response.result else {
                throw ProviderError.unrecognizedOutput(provider: .codex, diagnosticDetail: "响应缺少 result 字段")
            }
            return .rateLimits(try parseRateLimitsResult(result, now: now))
        }

        return nil
    }

    static func parseRateLimitsResult(_ result: CodexRateLimitsResult, now: Date = Date()) throws -> ProviderSnapshot {
        var entries: [(String, CodexRateLimitSnapshotDTO)] = []
        if let byId = result.rateLimitsByLimitId, !byId.isEmpty {
            let sortedKeys = byId.keys.sorted { lhs, rhs in
                if lhs == "codex" { return true }
                if rhs == "codex" { return false }
                return lhs < rhs
            }
            for key in sortedKeys {
                if let snap = byId[key] {
                    entries.append((key, snap))
                }
            }
        } else if let primarySnap = result.rateLimits {
            entries.append((primarySnap.limitId ?? "codex", primarySnap))
        }

        guard !entries.isEmpty else {
            throw ProviderError(
                provider: .codex,
                kind: .invalidResponse,
                userMessage: "Codex 无可用的额度数据"
            )
        }

        var badges: [ProviderBadge] = []
        if let plan = QuotaFormatter.formatPlanBadge(entries.first?.1.planType) {
            badges.append(
                ProviderBadge(
                    id: "codex-plan",
                    text: plan,
                    helpText: "订阅计划：\(plan)"
                )
            )
        }
        let resetCredits = max(0, result.rateLimitResetCredits?.availableCount ?? 0)
        if resetCredits > 0 {
            badges.append(
                ProviderBadge(
                    id: "codex-reset-credits",
                    text: "↻×\(resetCredits)",
                    helpText: "可用免费额度重置次数：\(resetCredits)"
                )
            )
        }

        var groups: [QuotaGroup] = []
        for (key, snap) in entries.prefix(Sanitizer.maxGroupsPerProvider) {
            var windows: [QuotaWindow] = []
            if let primary = snap.primary {
                windows.append(
                    buildWindow(
                        primary,
                        id: "\(key)-primary",
                        defaultLabel: "5小时额度",
                        defaultShort: "5小时",
                        now: now
                    )
                )
            }
            if let secondary = snap.secondary {
                windows.append(
                    buildWindow(
                        secondary,
                        id: "\(key)-secondary",
                        defaultLabel: "每周额度",
                        defaultShort: "每周",
                        now: now
                    )
                )
            }
            guard !windows.isEmpty else { continue }

            let title: String
            let shortTitle: String
            if key == "codex" {
                title = "Codex 主额度"
                shortTitle = "Codex"
            } else if let name = snap.limitName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                title = name
                shortTitle = name
            } else {
                title = key
                shortTitle = key
            }

            groups.append(
                QuotaGroup(
                    id: "codex-\(key)",
                    title: title,
                    shortTitle: shortTitle,
                    windows: windows
                )
            )
        }

        guard !groups.isEmpty else {
            throw ProviderError(
                provider: .codex,
                kind: .invalidResponse,
                userMessage: "Codex 额度窗口为空"
            )
        }

        return ProviderSnapshot(
            providerID: .codex,
            badges: badges,
            groups: groups,
            fetchedAt: now
        )
    }

    private static func buildWindow(
        _ dto: CodexRateLimitWindowDTO,
        id: String,
        defaultLabel: String,
        defaultShort: String,
        now: Date
    ) -> QuotaWindow {
        let clampedUsed = dto.usedPercent.isFinite ? min(max(dto.usedPercent, 0.0), 100.0) : 100.0
        let remainingFraction = QuotaWindow.clampFraction((100.0 - clampedUsed) / 100.0)
        // A zero or negative duration carries no information: treat it as missing (BL-020, INV-5H).
        let minutes = dto.windowDurationMins.flatMap { $0 > 0 ? $0 : nil }
        let (label, shortLabel) = labelsForDuration(
            minutes,
            defaultLabel: defaultLabel,
            defaultShort: defaultShort
        )

        return QuotaWindow(
            id: id,
            label: label,
            shortLabel: shortLabel,
            remainingFraction: remainingFraction,
            resetState: QuotaWindow.resetState(
                epoch: dto.resetsAt, remainingFraction: remainingFraction, windowMinutes: minutes, now: now
            ),
            windowMinutes: minutes
        )
    }

    private static func labelsForDuration(
        _ mins: Int?,
        defaultLabel: String,
        defaultShort: String
    ) -> (String, String) {
        guard let mins, mins > 0 else { return (defaultLabel, defaultShort) }
        switch mins {
        case 290...310:
            return ("5小时额度", "5小时")
        case 1400...1480:
            return ("每日额度", "每日")
        case 10000...10200:
            return ("每周额度", "每周")
        default:
            if mins >= 1440 && mins % 1440 == 0 {
                let d = mins / 1440
                return ("\(d)天额度", "\(d)天")
            } else if mins >= 60 && mins % 60 == 0 {
                let h = mins / 60
                return ("\(h)小时额度", "\(h)小时")
            }
            // A known but unusual length gets its own name: the 5-hour / weekly defaults would contradict
            // `windowMinutes` (a 45-minute window labelled 5 hours, BL-020 INV-5H).
            return ("\(mins)分钟额度", "\(mins)分钟")
        }
    }
}

// MARK: - Strict Codable JSON-RPC DTOs

private struct JSONRPCInitializeRequest: Encodable {
    let jsonrpc = "2.0"
    let id: Int
    let method = "initialize"
    let params: Params

    struct Params: Encodable {
        let clientInfo: ClientInfo
        let capabilities: Capabilities
    }
    struct ClientInfo: Encodable {
        let name: String
        let version: String
    }
    struct Capabilities: Encodable {}
}

private struct JSONRPCInitializedNotification: Encodable {
    let jsonrpc = "2.0"
    let method = "initialized"
    let params = EmptyParams()
    struct EmptyParams: Encodable {}
}

private struct JSONRPCRateLimitsRequest: Encodable {
    let jsonrpc = "2.0"
    let id: Int
    let method = "account/rateLimits/read"
    let params: String? = nil

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(jsonrpc, forKey: .jsonrpc)
        try container.encode(id, forKey: .id)
        try container.encode(method, forKey: .method)
        try container.encodeNil(forKey: .params)
    }

    enum CodingKeys: String, CodingKey {
        case jsonrpc, id, method, params
    }
}

private struct JSONRPCErrorDTO: Decodable {
    let codeDescription: String
    let message: String?

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.message = try c.decodeIfPresent(String.self, forKey: .message)
        if let intCode = try? c.decodeIfPresent(Int.self, forKey: .code) {
            self.codeDescription = "\(intCode)"
        } else if let strCode = try? c.decodeIfPresent(String.self, forKey: .code) {
            self.codeDescription = strCode
        } else {
            self.codeDescription = "unknown"
        }
    }

    enum CodingKeys: String, CodingKey { case code, message }
}

private struct JSONRPCEnvelopeHeader: Decodable {
    let id: Int?
    let method: String?
    let error: JSONRPCErrorDTO?
}

private struct JSONRPCRateLimitsResponse: Decodable {
    let id: Int?
    let result: CodexRateLimitsResult?
    let error: JSONRPCErrorDTO?
}

struct CodexRateLimitsResult: Decodable {
    let rateLimits: CodexRateLimitSnapshotDTO?
    let rateLimitsByLimitId: [String: CodexRateLimitSnapshotDTO]?
    let rateLimitResetCredits: CodexResetCreditsSummaryDTO?
}

struct CodexResetCreditsSummaryDTO: Decodable {
    let availableCount: Int?
}

struct CodexRateLimitSnapshotDTO: Decodable {
    let limitId: String?
    let limitName: String?
    let planType: String?
    let primary: CodexRateLimitWindowDTO?
    let secondary: CodexRateLimitWindowDTO?
}

struct CodexRateLimitWindowDTO: Decodable {
    let usedPercent: Double
    let windowDurationMins: Int?
    let resetsAt: Double?
}

private struct CodexExecEventDTO: Decodable {
    struct FailureError: Decodable {
        let message: String?

        init(from decoder: Decoder) throws {
            if let single = try? decoder.singleValueContainer(),
               let raw = try? single.decode(String.self)
            {
                self.message = raw
                return
            }
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.message = try c.decodeIfPresent(String.self, forKey: .message)
        }

        private enum CodingKeys: String, CodingKey { case message }
    }
    let type: String?
    let message: String?
    let error: FailureError?
}
