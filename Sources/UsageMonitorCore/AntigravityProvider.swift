import Foundation

public struct AntigravityProvider: UsageProvider, Sendable {
    public let id: ProviderID = .antigravity
    public let timeoutSeconds: TimeInterval
    public let customExecutablePath: String?
    let allowTempExecutableForTesting: Bool

    public init(
        timeoutSeconds: TimeInterval = 40,
        customExecutablePath: String? = nil
    ) {
        self.timeoutSeconds = timeoutSeconds
        self.customExecutablePath = customExecutablePath
        self.allowTempExecutableForTesting = false
    }

    init(
        timeoutSeconds: TimeInterval = 40,
        testExecutablePath: String
    ) {
        self.timeoutSeconds = timeoutSeconds
        self.customExecutablePath = testExecutablePath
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
                named: "agy",
                customPath: customExecutablePath
            )
        }

        guard let resolved else {
            throw ProviderError(
                provider: .antigravity,
                kind: .cliNotFound,
                userMessage: "未找到 agy CLI，请确认已安装（应用从访达打开时读不到终端里的 PATH，只在常用目录查找）"
            )
        }

        let result: ProcessResult
        do {
            result = try await ProcessRunner.runOneShot(
                executablePath: resolved.executablePath,
                arguments: ["usage", "--json"],
                environment: CLIEnvironment.whitelistedEnvironment(extraSafePathDirs: resolved.extraSafePathDirs),
                timeoutSeconds: timeoutSeconds,
                currentDirectoryPath: ProcessRunner.neutralWorkingDirectory
            )
        } catch let err as ProcessRunnerError {
            switch err {
            case .timeout:
                throw ProviderError(provider: .antigravity, kind: .timeout, userMessage: "读取 Antigravity 额度超时")
            case .cancelled:
                throw ProviderError(provider: .antigravity, kind: .cancelled, userMessage: "已取消 Antigravity 刷新")
            case let .outputLimitExceeded(msg):
                throw ProviderError(
                    provider: .antigravity,
                    kind: .outputLimitExceeded,
                    userMessage: "Antigravity 输出超出安全上限",
                    diagnosticDetail: msg
                )
            case let .launchFailed(detail):
                throw ProviderError(
                    provider: .antigravity,
                    kind: .processFailed,
                    userMessage: "无法启动 agy CLI",
                    diagnosticDetail: detail
                )
            }
        }

        guard result.exitCode == 0 else {
            let errText = String(data: result.stderr, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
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
            throw ProviderError(
                provider: .antigravity,
                kind: .invalidResponse,
                userMessage: "Antigravity 返回内容非有效 UTF-8"
            )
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
                throw ProviderError(
                    provider: .antigravity,
                    kind: .invalidResponse,
                    userMessage: "Antigravity 额度 JSON 解析失败",
                    diagnosticDetail: error.localizedDescription
                )
            }
        } else {
            throw ProviderError(
                provider: .antigravity,
                kind: .invalidResponse,
                userMessage: "Antigravity 输出中未找到有效 JSON"
            )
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
                let resetState = parseResetTime(bucket.resetTime, remainingFraction: clamped)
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
                subtitle: cleanModelDescription(group.description),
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
                    helpText: "Antigravity 订阅计划：\(plan)",
                    tintHex: ProviderID.antigravity.accentHex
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
                    helpText: "可用免费额度重置次数：\(resetCredits)",
                    tintHex: 0x0EA5E9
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

        // 1. Fast path: try decoding from each line starting with `{` (from last line upward).
        let lines = text.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline)
        for line in lines.reversed() {
            let trimmedLine = line.trimmingCharacters(in: .whitespaces)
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

        // Validate candidates with JSONDecoder + hasPayload so non-JSON log braces never short-circuit Step 3 (R3-09).
        for candidate in candidates.reversed() {
            if let data = candidate.data(using: .utf8),
               let env = try? decoder.decode(AgyUsageEnvelope.self, from: data),
               env.hasPayload
            {
                return candidate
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
            fetchedAt: snapshot.fetchedAt,
            ordinaryUsageAllowed: snapshot.ordinaryUsageAllowed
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
        // scan backward for glog error/fatal lines (`E1206 ...` / `F1206 ...`) or actionable failure keywords (V-12).
        if let glogOrActionable = lines.last(where: { line in
            let lower = line.lowercased()
            if lower.hasPrefix("usage:") || lower.hasPrefix("run '") || lower.hasPrefix("try '") {
                return false
            }
            if isGlogErrorLine(line) {
                return true
            }
            return lower.contains("unauthenticated")
                || lower.contains("unauthorized")
                || lower.contains("not logged in")
                || lower.contains("timed out")
                || lower.contains("i/o timeout")
                || lower.contains("deadline exceeded")
                || lower.contains("dial tcp")
                || lower.contains("connection refused")
                || lower.contains("connection reset")
        }) {
            return glogOrActionable
        }

        if let tail = lines.last, !tail.isEmpty {
            return tail
        }
        return String(trimmed.suffix(280))
    }

    private static func isGlogErrorLine(_ line: String) -> Bool {
        let bytes = Array(line.utf8)
        guard bytes.count >= 6 else { return false }
        guard bytes[0] == 0x45 || bytes[0] == 0x46 else { return false } // 'E' or 'F'
        for idx in 1...4 where bytes[idx] < 0x30 || bytes[idx] > 0x39 {
            return false
        }
        return bytes[5] == 0x20 || bytes[5] == 0x09
    }

    private static func cleanModelDescription(_ desc: String?) -> String? {
        guard let desc, !desc.isEmpty else { return nil }
        return desc.replacingOccurrences(of: "Models within this group: ", with: "")
    }

    private static let isoFractionalStrategy = Date.ISO8601FormatStyle()
        .year().month().day()
        .time(includingFractionalSeconds: true)
        .timeZone(separator: .colon)
    private static let isoStandardStrategy = Date.ISO8601FormatStyle()

    static func parseResetTime(_ raw: String?, remainingFraction: Double) -> QuotaResetState {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return remainingFraction >= 0.999 ? .untouched : .unknown
        }

        let parsed: Date?
        if let withFrac = try? Date(raw, strategy: isoFractionalStrategy) {
            parsed = withFrac
        } else if let standard = try? Date(raw, strategy: isoStandardStrategy) {
            parsed = standard
        } else {
            parsed = nil
        }

        guard let date = parsed else {
            return .unknown
        }
        let epoch = date.timeIntervalSince1970
        if epoch <= Sanitizer.minValidEpochSeconds {
            return remainingFraction >= 0.999 ? .untouched : .unknown
        }
        if Sanitizer.isValidEpoch(epoch) {
            return .scheduled(date)
        }
        return .unknown
    }
}

// MARK: - Decoding DTOs

private struct AgyUsageEnvelope: Decodable {
    let status: String?
    let response: String?
    let error: String?
    let plan: String?
    let tier: String?
    let resetCredits: Int?
    let command: AgyCommand?

    enum CodingKeys: String, CodingKey {
        case status
        case response
        case error
        case plan
        case tier
        case resetCredits = "reset_credits"
        case command
    }

    var hasPayload: Bool {
        command?.data?.groups != nil || status != nil || error != nil
    }
}

private struct AgyCommand: Decodable {
    let name: String?
    let data: AgyUsageData?
}

private struct AgyUsageData: Decodable {
    let description: String?
    let plan: String?
    let tier: String?
    let subscriptionTier: String?
    let resetCredits: Int?
    let availableResetCount: Int?
    let groups: [AgyGroup]?

    enum CodingKeys: String, CodingKey {
        case description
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
    let description: String?
    let buckets: [AgyBucket]
}

private struct AgyBucket: Decodable {
    let id: String
    let name: String?
    let description: String?
    let window: String?
    let remainingFraction: Double
    let resetTime: String?

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case description
        case window
        case remainingFraction = "remaining_fraction"
        case resetTime = "reset_time"
    }
}
