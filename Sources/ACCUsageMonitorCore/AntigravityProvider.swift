import Foundation
import os

public struct AntigravityProvider: UsageProvider, Sendable {
    public let id: ProviderID = .antigravity
    public let timeoutSeconds: TimeInterval
    public let triggerTimeoutSeconds: TimeInterval
    public let customExecutablePath: String?
    let allowTempExecutableForTesting: Bool
    private let modelCache: GeminiModelCache
    /// Background runs never self-update, like Claude's `quietEnvironment`. Without it every `agy usage` spawns a
    /// background update process (verified on a non-Homebrew copy); Homebrew's own `agy` wrapper sets the same value.
    static let quietEnvironment = ["AGY_CLI_DISABLE_AUTO_UPDATE": "true"]
    private static let modelCacheSeconds: TimeInterval = 3600
    private static let maxTriggerStdoutBytes = 262_144

    public init(
        timeoutSeconds: TimeInterval = 40,
        triggerTimeoutSeconds: TimeInterval = 45,
        customExecutablePath: String? = nil
    ) {
        self.timeoutSeconds = timeoutSeconds
        self.triggerTimeoutSeconds = triggerTimeoutSeconds
        self.customExecutablePath = customExecutablePath
        self.allowTempExecutableForTesting = false
        self.modelCache = GeminiModelCache()
    }

    init(
        timeoutSeconds: TimeInterval = 40,
        triggerTimeoutSeconds: TimeInterval = 45,
        testExecutablePath: String
    ) {
        self.timeoutSeconds = timeoutSeconds
        self.triggerTimeoutSeconds = triggerTimeoutSeconds
        self.customExecutablePath = testExecutablePath
        self.allowTempExecutableForTesting = true
        self.modelCache = GeminiModelCache()
    }

    public var supportsCountdownTrigger: Bool { true }

    static func triggerArguments(model: String) -> [String] {
        [
            "-p", "Reply with ok.",
            "--model", model,
            "--effort", "low",
            "--disable-slash-commands",
            "--sandbox",
            "--output-format", "json",
            "--print-timeout", "30s"
        ]
    }

    /// Sends a minimal message to the lightest available Gemini model so Antigravity's Gemini 5-hour countdown starts
    /// (without accidentally hitting Claude/GPT quota), then cleans up the ephemeral conversation (BL-034).
    public func triggerCountdown() async throws {
        guard let resolved = CLIEnvironment.resolveProviderExecutable(
            named: "agy",
            customPath: customExecutablePath,
            allowTempForTesting: allowTempExecutableForTesting
        ) else {
            throw ProviderError(
                provider: .antigravity,
                kind: .cliNotFound,
                userMessage: "未找到 agy 命令行，请确认已安装 Antigravity（应用从访达打开时读不到终端里的 PATH，只在常用目录查找）"
            )
        }

        let environment = CLIEnvironment.whitelistedEnvironment(extraSafePathDirs: resolved.extraSafePathDirs)
            .merging(Self.quietEnvironment) { _, quiet in quiet }
        let workingDirectory = ProcessRunner.preparedIsolatedWorkingDirectory(suffix: "agy-trigger")
            ?? ProcessRunner.neutralWorkingDirectory

        func discoverGeminiModel() async throws -> String {
            let modelsResult: ProcessResult
            do {
                modelsResult = try await ProcessRunner.runOneShot(
                    executablePath: resolved.executablePath,
                    arguments: ["models"],
                    environment: environment,
                    timeoutSeconds: min(timeoutSeconds, 20),
                    maxStdoutBytes: Self.maxTriggerStdoutBytes,
                    currentDirectoryPath: ProcessRunner.neutralWorkingDirectory
                )
            } catch ProcessRunnerError.timeout {
                throw ProviderError(provider: .antigravity, kind: .timeout, userMessage: "读取 Antigravity 模型列表超时")
            } catch let err as ProcessRunnerError {
                throw ProviderError.from(err, provider: .antigravity)
            }
            guard modelsResult.exitCode == 0 else {
                let raw = modelsResult.safeStderrText.isEmpty
                    ? (String(data: modelsResult.stdout, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    : modelsResult.safeStderrText
                let detail = raw.isEmpty ? "agy models 退出码 \(modelsResult.exitCode)" : Self.extractMeaningfulErrorDetail(from: raw)
                throw ProviderError.classifyFailure(provider: .antigravity, rawDetail: detail, exitCode: modelsResult.exitCode)
            }
            let outText = String(data: modelsResult.stdout, encoding: .utf8) ?? ""
            guard let model = Self.selectCheapestGeminiModel(from: outText) else {
                throw ProviderError(
                    provider: .antigravity,
                    kind: .invalidResponse,
                    userMessage: "未找到可用的 Gemini 模型，无法触发计时"
                )
            }
            modelCache.store(model, at: Date())
            return model
        }

        func runPrompt(model: String) async throws -> ProcessResult {
            do {
                return try await ProcessRunner.runOneShot(
                    executablePath: resolved.executablePath,
                    arguments: Self.triggerArguments(model: model),
                    environment: environment,
                    timeoutSeconds: triggerTimeoutSeconds,
                    maxStdoutBytes: Self.maxTriggerStdoutBytes,
                    currentDirectoryPath: workingDirectory
                )
            } catch ProcessRunnerError.timeout {
                throw ProviderError(provider: .antigravity, kind: .timeout, userMessage: "触发 Antigravity 计时超时")
            } catch let err as ProcessRunnerError {
                throw ProviderError.from(err, provider: .antigravity)
            }
        }

        let usedCache: Bool
        let model: String
        if let cached = modelCache.validModel(now: Date(), maxAge: Self.modelCacheSeconds) {
            model = cached
            usedCache = true
        } else {
            model = try await discoverGeminiModel()
            usedCache = false
        }

        var result = try await runPrompt(model: model)
        if usedCache, Self.isUnknownModelError(result: result) {
            modelCache.invalidate()
            let freshModel = try await discoverGeminiModel()
            if freshModel != model {
                result = try await runPrompt(model: freshModel)
            }
        }

        let conversationID = try Self.parseTriggerOutput(
            stdout: result.stdout,
            stderr: result.stderr,
            exitCode: result.exitCode,
            stderrTruncated: result.stderrTruncated
        )

        if let conversationID, !Task.isCancelled {
            // Best-effort cleanup: delete the ephemeral trigger conversation so history stays clean.
            // Note: `-y` must precede positional IDs in Go's flag parser.
            _ = try? await ProcessRunner.runOneShot(
                executablePath: resolved.executablePath,
                arguments: ["conversations", "clean", "-y", conversationID],
                environment: environment,
                timeoutSeconds: 10,
                maxStdoutBytes: 65_536,
                currentDirectoryPath: ProcessRunner.neutralWorkingDirectory
            )
        }
    }

    /// Picks the lightest Gemini model from `agy models` output so triggering uses minimal quota and never targets
    /// the separate Claude/GPT pool.
    static func selectCheapestGeminiModel(from output: String) -> String? {
        let cleaned = Sanitizer.stripANSI(output)
        var candidates: [(id: String, score: Int, order: Int)] = []
        var order = 0
        for rawChunk in cleaned.components(separatedBy: CharacterSet.newlines.union(CharacterSet(charactersIn: "\r"))) {
            let trimmed = rawChunk.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            guard let firstToken = trimmed.split(whereSeparator: \.isWhitespace).first else { continue }
            let token = String(firstToken)
            guard isSafeModelIdentifier(token) else { continue }
            let lower = token.lowercased()
            guard lower.contains("gemini"), !lower.contains("claude"), !lower.contains("gpt") else { continue }
            candidates.append((token, geminiModelCostScore(lower), order))
            order += 1
        }
        return candidates.min { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score < rhs.score }
            return lhs.order < rhs.order
        }?.id
    }

    private static func isSafeModelIdentifier(_ raw: String) -> Bool {
        guard (2...128).contains(raw.count), !raw.hasPrefix("-") else { return false }
        // PA-05: reject prose/header tokens such as `Gemini:` or bare `Gemini`; real model slugs use a separator.
        let punctuation = CharacterSet(charactersIn: "-_.:/")
        guard let last = raw.unicodeScalars.last, !punctuation.contains(last) else { return false }
        let hasSeparator = raw.unicodeScalars.contains { s in
            s.value == 0x2D || s.value == 0x5F || s.value == 0x2E || s.value == 0x2F
        }
        guard hasSeparator else { return false }
        return raw.unicodeScalars.allSatisfy { s in
            (s.value >= 0x30 && s.value <= 0x39)
            || (s.value >= 0x41 && s.value <= 0x5A)
            || (s.value >= 0x61 && s.value <= 0x7A)
            || s.value == 0x2D || s.value == 0x5F || s.value == 0x2E || s.value == 0x3A || s.value == 0x2F
        }
    }

    private static func geminiModelCostScore(_ lower: String) -> Int {
        // Match whole separator-delimited segments: substring `contains("mini")` would match `"gemini"` itself.
        let segments = Set(
            lower.split(whereSeparator: { $0 == "-" || $0 == "_" || $0 == "." || $0 == "/" }).map(String.init)
        )
        var score = 0
        if segments.contains("orchestrator") { score += 1000 }
        if segments.contains("lite") || segments.contains("nano") || segments.contains("mini") {
            score += 0
        } else if segments.contains("flash") || segments.contains("hydrogen") {
            score += 10
        } else if segments.contains("helium") {
            score += 20
        } else if segments.contains("carbon") {
            score += 40
        } else if segments.contains("pro") || segments.contains("neon") {
            score += 60
        } else if segments.contains("ultra") {
            score += 80
        } else {
            score += 30
        }

        if lower.hasSuffix("-none") || lower.hasSuffix("-minimal") {
            score += 0
        } else if lower.hasSuffix("-low") {
            score += 1
        } else if lower.hasSuffix("-medium") {
            score += 3
        } else if lower.hasSuffix("-xhigh") || lower.hasSuffix("-max") {
            score += 5
        } else if lower.hasSuffix("-high") {
            score += 4
        } else {
            score += 2
        }
        return score
    }

    static func validatedConversationID(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              (8...128).contains(trimmed.count),
              !trimmed.hasPrefix("-")
        else { return nil }
        let valid = trimmed.unicodeScalars.allSatisfy { s in
            (s.value >= 0x30 && s.value <= 0x39)
            || (s.value >= 0x41 && s.value <= 0x5A)
            || (s.value >= 0x61 && s.value <= 0x7A)
            || s.value == 0x2D || s.value == 0x5F
        }
        return valid ? trimmed : nil
    }

    private static func isUnknownModelError(result: ProcessResult) -> Bool {
        let outText = String(data: result.stdout, encoding: .utf8) ?? ""
        let combined = (result.safeStderrText + "\n" + outText).lowercased()
        // PA-03: inspect JSON error envelopes even when exitCode == 0.
        if result.exitCode == 0 {
            let trimmed = outText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let extracted = extractLastJSONObject(from: trimmed) ?? (trimmed.hasPrefix("{") ? trimmed : nil),
                  let data = extracted.data(using: .utf8),
                  let env = try? JSONDecoder().decode(AgyUsageEnvelope.self, from: data)
            else { return false }
            let hasError = !(env.error?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                || (env.status.map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.uppercased() != "SUCCESS" } ?? false)
            guard hasError else { return false }
        }
        return combined.contains("unknown model")
            || combined.contains("invalid model")
            || combined.contains("model not found")
            || combined.contains("not a valid model")
    }

    static func parseTriggerOutput(
        stdout: Data,
        stderr: Data,
        exitCode: Int32,
        stderrTruncated: Bool = false
    ) throws -> String? {
        let outText = String(data: stdout, encoding: .utf8) ?? ""
        let envelope: AgyUsageEnvelope? = {
            let trimmed = outText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let decoder = JSONDecoder()
            if let data = trimmed.data(using: .utf8),
               let direct = try? decoder.decode(AgyUsageEnvelope.self, from: data)
            {
                return direct
            }
            if let extracted = extractLastJSONObject(from: trimmed),
               let data = extracted.data(using: .utf8)
            {
                return try? decoder.decode(AgyUsageEnvelope.self, from: data)
            }
            return nil
        }()

        let statusUpper = envelope?.status?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let envelopeError = envelope?.error?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // PA-03: require `envelope.error` to be empty even when `status` is omitted with exit 0.
        if exitCode == 0, envelopeError.isEmpty, (statusUpper == nil || statusUpper == "SUCCESS") {
            return validatedConversationID(envelope?.conversationId)
        }

        let errText = BoundedDataBuffer.safeUTF8Text(from: stderr, truncated: stderrTruncated)
        var detail = envelopeError
        if detail.isEmpty { detail = errText }
        if detail.isEmpty { detail = envelope?.response ?? "" }
        if detail.isEmpty { detail = outText.trimmingCharacters(in: .whitespacesAndNewlines) }
        if detail.isEmpty {
            detail = statusUpper.map { "status=\($0)" } ?? "agy 退出码 \(exitCode)"
        } else {
            detail = extractMeaningfulErrorDetail(from: detail)
        }
        throw ProviderError.classifyFailure(provider: .antigravity, rawDetail: detail, exitCode: exitCode)
    }

    public func fetch() async throws -> ProviderSnapshot {
        guard let resolved = CLIEnvironment.resolveProviderExecutable(
            named: "agy",
            customPath: customExecutablePath,
            allowTempForTesting: allowTempExecutableForTesting
        ) else {
            throw ProviderError(
                provider: .antigravity,
                kind: .cliNotFound,
                userMessage: "未找到 agy 命令行，请确认已安装 Antigravity（应用从访达打开时读不到终端里的 PATH，只在常用目录查找）"
            )
        }

        let result: ProcessResult
        do {
            result = try await ProcessRunner.runOneShot(
                executablePath: resolved.executablePath,
                arguments: ["usage", "--json"],
                environment: CLIEnvironment.whitelistedEnvironment(extraSafePathDirs: resolved.extraSafePathDirs)
                    .merging(Self.quietEnvironment) { _, quiet in quiet },
                timeoutSeconds: timeoutSeconds,
                currentDirectoryPath: ProcessRunner.neutralWorkingDirectory
            )
        } catch let err as ProcessRunnerError {
            throw ProviderError.from(err, provider: .antigravity)
        }

        guard result.exitCode == 0 else {
            let errText = result.safeStderrText
            // If stderr is empty, try extracting structured JSON error field from stdout for accurate classification (R2-22).
            var detail = errText
            if detail.isEmpty, let outText = String(data: result.stdout, encoding: .utf8) {
                if let extracted = Self.extractLastJSONObject(from: outText),
                   let jsonData = extracted.data(using: .utf8),
                   let env = try? JSONDecoder().decode(AgyUsageEnvelope.self, from: jsonData)
                {
                    detail = env.error ?? env.response ?? ""
                }
                // Fall back to plain-text stdout when stderr is empty and stdout has no JSON (R4-15).
                if detail.isEmpty {
                    detail = outText.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            if detail.isEmpty {
                detail = "agy 退出码 \(result.exitCode)"
            } else {
                detail = Self.extractMeaningfulErrorDetail(from: detail)
            }
            throw ProviderError.classifyFailure(
                provider: .antigravity,
                rawDetail: detail,
                exitCode: result.exitCode
            )
        }

        guard let rawText = String(data: result.stdout, encoding: .utf8) else {
            throw ProviderError.unrecognizedOutput(provider: .antigravity, diagnosticDetail: "返回内容不是有效的 UTF-8")
        }

        return try Self.parseUsageOutput(rawText)
    }

    // MARK: - Pure Testable Parser

    public static func parseUsageOutput(_ rawText: String, now: Date = Date()) throws -> ProviderSnapshot {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ProviderError(
                provider: .antigravity,
                kind: .invalidResponse,
                userMessage: "Antigravity 返回为空"
            )
        }

        let decoder = JSONDecoder()
        let decoded: AgyUsageEnvelope

        if let directData = trimmed.data(using: .utf8),
           let direct = try? decoder.decode(AgyUsageEnvelope.self, from: directData)
        {
            decoded = direct
        } else if let extracted = extractLastJSONObject(from: trimmed),
                  let extractedData = extracted.data(using: .utf8)
        {
            do {
                decoded = try decoder.decode(AgyUsageEnvelope.self, from: extractedData)
            } catch {
                throw ProviderError.unrecognizedOutput(
                    provider: .antigravity,
                    diagnosticDetail: "额度 JSON 解析失败：\(error.localizedDescription)"
                )
            }
        } else {
            throw ProviderError.unrecognizedOutput(provider: .antigravity, diagnosticDetail: "输出中未找到有效 JSON")
        }

        if let status = decoded.status?.trimmingCharacters(in: .whitespacesAndNewlines),
           !status.isEmpty,
           status.uppercased() != "SUCCESS"
        {
            let detail = decoded.error ?? decoded.response ?? "status=\(status)"
            throw ProviderError.classifyFailure(provider: .antigravity, rawDetail: detail)
        }

        guard let rawGroups = decoded.command?.data?.groups, !rawGroups.isEmpty else {
            throw ProviderError(
                provider: .antigravity,
                kind: .invalidResponse,
                userMessage: "Antigravity 响应未包含额度分组"
            )
        }

        let geminiGroups = rawGroups.filter { Self.isGeminiGroupName($0.name) }
        let groups: [QuotaGroup] = Array(geminiGroups.enumerated().compactMap { index, group in
            let sortedBuckets = group.buckets.sorted { lhs, rhs in
                bucketSortOrder(lhs.window) < bucketSortOrder(rhs.window)
            }
            let windows: [QuotaWindow] = sortedBuckets.prefix(Sanitizer.maxWindowsPerGroup).enumerated().map { wIdx, bucket in
                let (label, shortLabel, minutes) = windowMeta(for: bucket)
                let clamped = QuotaWindow.clampFraction(bucket.remainingFraction)
                let resetState = parseResetTime(bucket.resetTime, remainingFraction: clamped, windowMinutes: minutes, now: now)
                return QuotaWindow(
                    id: "\(bucket.id)-\(wIdx)",
                    label: label,
                    shortLabel: shortLabel,
                    remainingFraction: clamped,
                    resetState: resetState,
                    windowMinutes: minutes
                )
            }
            guard !windows.isEmpty else { return nil }
            let (displayName, shortName) = localizedGroupNames(group.name)
            return QuotaGroup(
                id: "agy-group-\(index)-\(Sanitizer.sanitizeText(group.name, maxLength: 32))",
                title: displayName,
                shortTitle: shortName,
                windows: windows
            )
        }.prefix(1))

        guard !groups.isEmpty else {
            throw ProviderError(
                provider: .antigravity,
                kind: .invalidResponse,
                userMessage: "Antigravity 响应未包含 Gemini 额度数据"
            )
        }

        var badges: [ProviderBadge] = []
        let rawPlan = decoded.command?.data?.plan
            ?? decoded.command?.data?.tier
            ?? decoded.command?.data?.subscriptionTier
            ?? decoded.plan
            ?? decoded.tier
        if let plan = QuotaFormatter.formatPlanBadge(rawPlan) {
            badges.append(
                ProviderBadge(
                    id: "agy-plan",
                    text: plan,
                    helpText: "订阅计划：\(plan)"
                )
            )
        }
        let resetCredits = max(
            0,
            decoded.command?.data?.resetCredits
                ?? decoded.command?.data?.availableResetCount
                ?? decoded.resetCredits
                ?? 0
        )
        if resetCredits > 0 {
            badges.append(
                ProviderBadge(
                    id: "agy-reset-credits",
                    text: "↻×\(resetCredits)",
                    helpText: "可用免费额度重置次数：\(resetCredits)"
                )
            )
        }

        return ProviderSnapshot(
            providerID: .antigravity,
            badges: badges,
            groups: groups,
            fetchedAt: now
        )
    }

    /// Resilient JSON extractor immune to stray quotes or unmatched `{` in preceding log lines (R2-21).
    static func extractLastJSONObject(from text: String) -> String? {
        let decoder = JSONDecoder()

        // 1. Fast path: if the final non-empty line is itself a single-line JSON envelope, return it directly.
        // Never return an earlier single-line log object (e.g. `{"status":"starting"}`) over a later pretty-printed
        // multi-line JSON payload (BL-025, INV-PARSE-AGY): let Step 2 find all objects in order and pick the last.
        let lines = text.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline)
        if let lastLine = lines.last {
            let trimmedLine = lastLine.trimmingCharacters(in: .whitespaces)
            if trimmedLine.hasPrefix("{"), trimmedLine.hasSuffix("}"),
               let data = trimmedLine.data(using: .utf8),
               let env = try? decoder.decode(AgyUsageEnvelope.self, from: data),
               env.hasPayload
            {
                return trimmedLine
            }
        }

        // 2. Balanced brace scan that ONLY enters string mode when depth > 0 (so stray `"` in log prefix never poisons state).
        var candidates: [String] = []
        var depth = 0
        var inString = false
        var escaped = false
        var objectStart: String.Index?

        var idx = text.startIndex
        while idx < text.endIndex {
            let ch = text[idx]
            if depth > 0 && inString {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
            } else {
                if depth > 0 && ch == "\"" {
                    inString = true
                } else if ch == "{" {
                    if depth == 0 {
                        objectStart = idx
                    }
                    depth += 1
                } else if ch == "}" {
                    if depth > 0 {
                        depth -= 1
                        if depth == 0, let start = objectStart {
                            candidates.append(String(text[start...idx]))
                            objectStart = nil
                        }
                    }
                }
            }
            idx = text.index(after: idx)
        }

        // Validate candidates with JSONDecoder + hasPayload. When `depth > 0` at EOF an unclosed `{` in a log line
        // poisoned the remainder of the scan, so an earlier candidate (e.g. `{"status":"starting"}`) must NOT preempt
        // Step 3 from finding the real JSON object at the end of `text` (BL-025, INV-PARSE-AGY).
        if depth == 0 {
            for candidate in candidates.reversed() {
                if let data = candidate.data(using: .utf8),
                   let env = try? decoder.decode(AgyUsageEnvelope.self, from: data),
                   env.hasPayload
                {
                    return candidate
                }
            }
        }

        // 3. Last-resort zero-copy UTF-8 reverse scan with 4 MB decode budget to prevent CPU/memory amplification (R3-09, R4-17).
        let utf8 = Data(text.utf8)
        let kwCommand = Data("\"command\"".utf8)
        let kwStatus = Data("\"status\"".utf8)
        let kwError = Data("\"error\"".utf8)
        let maxDecodeBudgetBytes = 4 * 1024 * 1024
        if let endIdx = utf8.lastIndex(of: 0x7D) { // '}'
            var searchEnd = endIdx
            var attempts = 0
            var decodedBytes = 0
            while attempts < 512, let openIdx = utf8[..<searchEnd].lastIndex(of: 0x7B) { // '{'
                attempts += 1
                let slice = utf8[openIdx...endIdx]
                if slice.range(of: kwCommand) != nil || slice.range(of: kwStatus) != nil || slice.range(of: kwError) != nil {
                    decodedBytes += slice.count
                    if decodedBytes > maxDecodeBudgetBytes { break }
                    if let env = try? decoder.decode(AgyUsageEnvelope.self, from: slice),
                       env.hasPayload,
                       let matched = String(data: slice, encoding: .utf8)
                    {
                        return matched
                    }
                }
                if openIdx == utf8.startIndex { break }
                searchEnd = openIdx
            }
        }
        if depth > 0 {
            for candidate in candidates.reversed() {
                if let data = candidate.data(using: .utf8),
                   let env = try? decoder.decode(AgyUsageEnvelope.self, from: data),
                   env.hasPayload
                {
                    return candidate
                }
            }
        }
        return nil
    }

    private static func bucketSortOrder(_ window: String?) -> Int {
        switch window?.lowercased() {
        case "5h": return 0
        case "daily", "24h": return 1
        case "weekly", "7d": return 2
        default: return 3
        }
    }

    private static func windowMeta(for bucket: AgyBucket) -> (String, String, Int?) {
        switch bucket.window?.lowercased() {
        case "5h":
            return ("5小时额度", "5小时", 300)
        case "daily", "24h":
            return ("每日额度", "每日", 1_440)
        case "weekly", "7d":
            return ("每周额度", "每周", 10_080)
        default:
            let fallback = bucket.name ?? bucket.window ?? bucket.id
            return (fallback, bucket.window ?? fallback, nil)
        }
    }

    static func isGeminiGroupName(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.contains("gemini") && !lower.contains("claude") && !lower.contains("gpt")
    }

    public func migrateCachedSnapshot(_ snapshot: ProviderSnapshot) -> ProviderSnapshot? {
        Self.sanitizeCachedSnapshot(snapshot)
    }

    /// Strips legacy non-Gemini (e.g. Claude/GPT) groups from cached v1.1.0 snapshots on load (BL-003).
    static func sanitizeCachedSnapshot(_ snapshot: ProviderSnapshot) -> ProviderSnapshot? {
        let geminiOnly = snapshot.groups.filter { group in
            isGeminiGroupName(group.title) || isGeminiGroupName(group.shortTitle) || isGeminiGroupName(group.id)
        }
        guard let primary = geminiOnly.first, !primary.windows.isEmpty else {
            return nil
        }
        return ProviderSnapshot(
            providerID: snapshot.providerID,
            badges: snapshot.badges,
            groups: [primary],
            fetchedAt: snapshot.fetchedAt
        )
    }

    private static func localizedGroupNames(_ name: String) -> (String, String) {
        if isGeminiGroupName(name) {
            return ("Gemini 模型", "Gemini")
        }
        return (name, name)
    }

    /// Extracts the most actionable error line from verbose multi-line Go/glog CLI stderr so leading startup logs
    /// never truncate the real root cause when clamped to 280 characters.
    static func extractMeaningfulErrorDetail(from raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 240 else { return trimmed }

        let lines = trimmed
            .split(omittingEmptySubsequences: true, whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        if let explicit = lines.last(where: { line in
            let lower = line.lowercased()
            return lower.hasPrefix("error:") || lower.hasPrefix("failed to ") || lower.hasPrefix("fatal:")
        }) {
            return explicit
        }

        // Before falling back to `lines.last` (which may be CLI help text like `Run 'agy usage --help'`),
        // scan backward for glog error/fatal lines (`E1206 ...` / `F1206 ...`) or any line classified by
        // `ProviderError.failureKind` (V-12, BL-031 P2-03). Skip glog info lines (`I1206 ...`) in this pass
        // so a trailing info line mentioning `tls`/`dns` cannot shadow an earlier `E`/`F` or error line.
        if let glogOrActionable = lines.last(where: { line in
            guard !isHelpFooterLine(line) else { return false }
            if isGlogErrorLine(line) { return true }
            if isGlogInfoLine(line) { return false }
            return ProviderError.failureKind(for: line) != .processFailed
        }) {
            return glogOrActionable
        }

        if let classifiedInfo = lines.last(where: { line in
            !isHelpFooterLine(line) && ProviderError.failureKind(for: line) != .processFailed
        }) {
            return classifiedInfo
        }

        if let tail = lines.last, !tail.isEmpty {
            return tail
        }
        return String(trimmed.suffix(280))
    }

    private static func isHelpFooterLine(_ line: String) -> Bool {
        let lower = line.lowercased()
        return lower.hasPrefix("usage:") || lower.hasPrefix("run '") || lower.hasPrefix("try '")
    }

    private static func isGlogLine(_ line: String, prefixes: (UInt8, UInt8)) -> Bool {
        let bytes = Array(line.utf8)
        guard bytes.count >= 6 else { return false }
        guard bytes[0] == prefixes.0 || bytes[0] == prefixes.1 else { return false }
        for idx in 1...4 where bytes[idx] < 0x30 || bytes[idx] > 0x39 {
            return false
        }
        return bytes[5] == 0x20 || bytes[5] == 0x09
    }

    private static func isGlogErrorLine(_ line: String) -> Bool {
        isGlogLine(line, prefixes: (0x45, 0x46)) // 'E' or 'F'
    }

    private static func isGlogInfoLine(_ line: String) -> Bool {
        isGlogLine(line, prefixes: (0x49, 0x49)) // 'I'
    }

    static func parseResetTime(
        _ raw: String?, remainingFraction: Double, windowMinutes: Int?, now: Date
    ) -> QuotaResetState {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return QuotaWindow.resetState(
                epoch: nil, remainingFraction: remainingFraction, windowMinutes: windowMinutes, now: now
            )
        }
        // An unreadable time is unknown, never "untouched".
        guard let date = QuotaWindow.parseISO8601(raw) else { return .unknown }
        return QuotaWindow.resetState(
            epoch: date.timeIntervalSince1970, remainingFraction: remainingFraction, windowMinutes: windowMinutes, now: now
        )
    }
}

// MARK: - Decoding DTOs

private final class GeminiModelCache: Sendable {
    private struct Entry: Sendable {
        var model: String
        var fetchedAt: Date
    }

    private let state = OSAllocatedUnfairLock<Entry?>(initialState: nil)

    func validModel(now: Date, maxAge: TimeInterval) -> String? {
        state.withLock { entry in
            guard let entry, now.timeIntervalSince(entry.fetchedAt) < maxAge else { return nil }
            return entry.model
        }
    }

    func store(_ model: String, at date: Date) {
        state.withLock { $0 = Entry(model: model, fetchedAt: date) }
    }

    func invalidate() {
        state.withLock { $0 = nil }
    }
}

private struct AgyUsageEnvelope: Decodable {
    let conversationId: String?
    let status: String?
    let response: String?
    let error: String?
    let plan: String?
    let tier: String?
    let resetCredits: Int?
    let command: AgyCommand?

    enum CodingKeys: String, CodingKey {
        case conversationId = "conversation_id"
        case status
        case response
        case error
        case plan
        case tier
        case resetCredits = "reset_credits"
        case command
    }

    var hasPayload: Bool {
        command?.data?.groups != nil || status != nil || error != nil || conversationId != nil
    }
}

private struct AgyCommand: Decodable {
    let name: String?
    let data: AgyUsageData?
}

private struct AgyUsageData: Decodable {
    let plan: String?
    let tier: String?
    let subscriptionTier: String?
    let resetCredits: Int?
    let availableResetCount: Int?
    let groups: [AgyGroup]?

    enum CodingKeys: String, CodingKey {
        case plan
        case tier
        case subscriptionTier = "subscription_tier"
        case resetCredits = "reset_credits"
        case availableResetCount = "available_reset_count"
        case groups
    }
}

private struct AgyGroup: Decodable {
    let name: String
    let buckets: [AgyBucket]
}

private struct AgyBucket: Decodable {
    let id: String
    let name: String?
    let window: String?
    let remainingFraction: Double
    let resetTime: String?

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case window
        case remainingFraction = "remaining_fraction"
        case resetTime = "reset_time"
    }
}
