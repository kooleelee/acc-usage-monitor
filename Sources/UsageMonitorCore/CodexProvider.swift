import Foundation
import Darwin

public struct CodexProvider: UsageProvider, Sendable {
    public let id: ProviderID = .codex
    public let timeoutSeconds: TimeInterval
    public let customExecutablePath: String?
    public let clientVersion: String
    let allowTempExecutableForTesting: Bool

    private static let maxLineBytes = 262_144          // 256 KB per JSON-RPC line
    private static let maxTotalStdoutBytes = 1_048_576 // 1 MB total stdout
    private static let maxLines = 500

    public init(
        timeoutSeconds: TimeInterval = 20,
        customExecutablePath: String? = nil,
        clientVersion: String? = nil
    ) {
        self.timeoutSeconds = timeoutSeconds
        self.customExecutablePath = customExecutablePath
        self.clientVersion = clientVersion
            ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
            ?? "1.0.0"
        self.allowTempExecutableForTesting = false
    }

    init(
        timeoutSeconds: TimeInterval = 20,
        testExecutablePath: String,
        clientVersion: String = "1.0.0-test"
    ) {
        self.timeoutSeconds = timeoutSeconds
        self.customExecutablePath = testExecutablePath
        self.clientVersion = clientVersion
        self.allowTempExecutableForTesting = true
    }

    public func fetch() async throws -> ProviderSnapshot {
        let resolved: ResolvedExecutable?
        if allowTempExecutableForTesting, let custom = customExecutablePath {
            if let valid = CLIEnvironment.validateExecutablePath(custom, allowTempForTesting: true) {
                let parent = URL(fileURLWithPath: valid).deletingLastPathComponent().path
                resolved = ResolvedExecutable(executablePath: valid, extraSafePathDirs: [parent])
            } else {
                resolved = nil
            }
        } else {
            resolved = CLIEnvironment.findExecutableResolved(
                named: "codex",
                customPath: customExecutablePath
            )
        }

        guard let resolved else {
            throw ProviderError(
                provider: .codex,
                kind: .cliNotFound,
                userMessage: "未找到 codex CLI，请确认已安装（应用从访达打开时读不到终端里的 PATH，只在常用目录查找）"
            )
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: resolved.executablePath)
        process.arguments = ["app-server", "--stdio"]
        process.environment = CLIEnvironment.whitelistedEnvironment(extraSafePathDirs: resolved.extraSafePathDirs)
        process.currentDirectoryURL = URL(fileURLWithPath: ProcessRunner.neutralWorkingDirectory, isDirectory: true)

        let terminationGuard = ProcessTerminationGuard(process: process)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    do {
                        let snapshot = try self.fetchSynchronously(
                            process: process,
                            terminationGuard: terminationGuard
                        )
                        continuation.resume(returning: snapshot)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            terminationGuard.abort(reason: .cancelled)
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
                userMessage: "无法启动 codex CLI",
                diagnosticDetail: error.localizedDescription
            )
        }

        if terminationGuard.stopReason == .cancelled {
            throw ProviderError(provider: .codex, kind: .cancelled, userMessage: "已取消 Codex 刷新")
        }

        let deadline = UptimeClock.now() + timeoutSeconds
        let timeoutWork = DispatchWorkItem {
            terminationGuard.abort(reason: .timeout)
        }
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + timeoutSeconds,
            execute: timeoutWork
        )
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
                let stderrText = String(data: stderrBuffer.snapshot().data, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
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
                    clientInfo: .init(name: "usage-monitor-widget", version: clientVersion),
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
                    _ = stderrBuffer.append(Data(readBuf[0..<n]))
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

                while let newlineIdx = lineBuffer.firstIndex(of: 0x0A) {
                    let lineData = lineBuffer.subdata(in: 0..<newlineIdx)
                    lineBuffer.removeSubrange(0...newlineIdx)
                    if lineData.count > Self.maxLineBytes {
                        terminationGuard.abort(reason: .outputLimitExceeded)
                        throw ProviderError(
                            provider: .codex,
                            kind: .outputLimitExceeded,
                            userMessage: "Codex 单行响应超过 256 KB 上限"
                        )
                    }
                    if let snapshot = try processLine(lineData) {
                        return snapshot
                    }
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

        switch terminationGuard.stopReason {
        case .timeout:
            throw ProviderError(provider: .codex, kind: .timeout, userMessage: "读取 Codex 额度超时")
        case .cancelled:
            throw ProviderError(provider: .codex, kind: .cancelled, userMessage: "已取消 Codex 刷新")
        case .outputLimitExceeded:
            throw ProviderError(provider: .codex, kind: .outputLimitExceeded, userMessage: "Codex 输出超出安全上限")
        case .none, .completed:
            drainStderrBounded()
            terminationGuard.ensureReaped(gracePeriodSeconds: 0.15)
            let stderrText = String(data: stderrBuffer.snapshot().data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw ProviderError.classifyFailure(
                provider: .codex,
                rawDetail: stderrText.isEmpty ? "未收到 Codex 额度响应" : stderrText,
                exitCode: process.isRunning ? nil : process.terminationStatus
            )
        }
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
                throw ProviderError(
                    provider: .codex,
                    kind: .invalidResponse,
                    userMessage: "Codex 额度数据格式异常",
                    diagnosticDetail: error.localizedDescription
                )
            }
            guard let result = response.result else {
                throw ProviderError(
                    provider: .codex,
                    kind: .invalidResponse,
                    userMessage: "Codex 响应缺少 result 字段"
                )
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
                    helpText: "Codex 订阅计划：\(plan)",
                    tintHex: ProviderID.codex.accentHex
                )
            )
        }
        let resetCredits = max(0, result.rateLimitResetCredits?.availableCount ?? 0)
        if resetCredits > 0 {
            badges.append(
                ProviderBadge(
                    id: "codex-reset-credits",
                    text: "↻×\(resetCredits)",
                    helpText: "可用免费额度重置次数：\(resetCredits)",
                    tintHex: 0x0EA5E9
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
                        defaultShort: "5小时"
                    )
                )
            }
            if let secondary = snap.secondary {
                windows.append(
                    buildWindow(
                        secondary,
                        id: "\(key)-secondary",
                        defaultLabel: "每周额度",
                        defaultShort: "每周"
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
                    subtitle: snap.normalModelSlug,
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
            fetchedAt: now,
            ordinaryUsageAllowed: result.ordinaryUsageAllowed
        )
    }

    private static func buildWindow(
        _ dto: CodexRateLimitWindowDTO,
        id: String,
        defaultLabel: String,
        defaultShort: String
    ) -> QuotaWindow {
        let clampedUsed = dto.usedPercent.isFinite ? min(max(dto.usedPercent, 0.0), 100.0) : 100.0
        let remainingFraction = QuotaWindow.clampFraction((100.0 - clampedUsed) / 100.0)
        let (label, shortLabel) = labelsForDuration(
            dto.windowDurationMins,
            defaultLabel: defaultLabel,
            defaultShort: defaultShort
        )

        let resetState: QuotaResetState
        if let epoch = dto.resetsAt, epoch.isFinite {
            if epoch <= Sanitizer.minValidEpochSeconds {
                // Only report `.untouched` when quota is actually full (R2-22).
                resetState = remainingFraction >= 0.999 ? .untouched : .unknown
            } else if Sanitizer.isValidEpoch(epoch) {
                resetState = .scheduled(Date(timeIntervalSince1970: epoch))
            } else {
                resetState = .unknown
            }
        } else {
            resetState = remainingFraction >= 0.999 ? .untouched : .unknown
        }

        return QuotaWindow(
            id: id,
            label: label,
            shortLabel: shortLabel,
            remainingFraction: remainingFraction,
            resetState: resetState,
            windowMinutes: dto.windowDurationMins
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
            return (defaultLabel, defaultShort)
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
    let ordinaryUsageAllowed: Bool?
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
    let normalModelSlug: String?
    let planType: String?
    let primary: CodexRateLimitWindowDTO?
    let secondary: CodexRateLimitWindowDTO?
}

struct CodexRateLimitWindowDTO: Decodable {
    let usedPercent: Double
    let windowDurationMins: Int?
    let resetsAt: Double?
}
