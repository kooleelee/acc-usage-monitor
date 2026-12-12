import Foundation

// MARK: - Provider Identity & Protocol

public enum ProviderID: String, Codable, CaseIterable, Hashable, Sendable {
    case codex
    case claudeCode
    case antigravity

    public var displayName: String {
        switch self {
        case .codex: return "Codex"
        case .claudeCode: return "Claude Code"
        case .antigravity: return "Antigravity"
        }
    }

    public var cliName: String {
        switch self {
        case .codex: return "codex"
        case .claudeCode: return "claude"
        case .antigravity: return "agy"
        }
    }

    public var loginHint: String {
        switch self {
        case .codex: return "codex login"
        case .claudeCode: return "claude auth login"
        case .antigravity: return "agy"
        }
    }

    public var menuBarPrefix: String {
        switch self {
        case .codex: return "Codex"
        case .claudeCode: return "Claude"
        case .antigravity: return "Agy"
        }
    }
}

public protocol UsageProvider: Sendable {
    var id: ProviderID { get }
    func fetch() async throws -> ProviderSnapshot
    func prepareForManualRetry()
    /// Upgrades a snapshot restored from the on-disk cache to the current format: returns it (possibly rewritten),
    /// or nil to drop it. Each provider owns its own legacy-format cleanup (F-12).
    func migrateCachedSnapshot(_ snapshot: ProviderSnapshot) -> ProviderSnapshot?
}

public extension UsageProvider {
    func prepareForManualRetry() {}
    func migrateCachedSnapshot(_ snapshot: ProviderSnapshot) -> ProviderSnapshot? { snapshot }
}

// MARK: - Unified Quota Models (Custom Decodable enforces Sanitizer & Caps on cache load, R2-06)

public enum QuotaResetState: Codable, Equatable, Sendable {
    case untouched
    case scheduled(Date)
    case unknown

    public var date: Date? {
        if case let .scheduled(date) = self { return date }
        return nil
    }
}

/// Plan / reset-credit facts about a provider, shown only in the service name's tooltip (BL-019). Caches written by
/// v1.5.4 and earlier also carry a `tintHex` colour, which is ignored: badges are no longer drawn (REV-DEAD).
public struct ProviderBadge: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public let text: String
    public let helpText: String?

    public init(id: String, text: String, helpText: String? = nil) {
        self.id = Sanitizer.sanitizeText(id, maxLength: 64)
        self.text = Sanitizer.sanitizeText(text, maxLength: 24)
        self.helpText = helpText.map { Sanitizer.sanitizeText($0, maxLength: 120) }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let id = try c.decode(String.self, forKey: .id)
        let text = try c.decode(String.self, forKey: .text)
        let helpText = try c.decodeIfPresent(String.self, forKey: .helpText)
        self.init(id: id, text: text, helpText: helpText)
    }

    private enum CodingKeys: String, CodingKey {
        case id, text, helpText
    }
}

public struct QuotaWindow: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public let label: String
    public let shortLabel: String
    /// Remaining quota fraction in 0.0 ... 1.0 (sanitized to finite values)
    public let remainingFraction: Double
    public let resetState: QuotaResetState
    public let windowMinutes: Int?

    public init(
        id: String,
        label: String,
        shortLabel: String,
        remainingFraction: Double,
        resetState: QuotaResetState,
        windowMinutes: Int? = nil
    ) {
        self.id = Sanitizer.sanitizeText(id, maxLength: 64)
        self.label = Sanitizer.sanitizeText(label, maxLength: 48)
        self.shortLabel = Sanitizer.sanitizeText(shortLabel, maxLength: 16)
        let clamped = Self.clampFraction(remainingFraction)
        self.remainingFraction = clamped
        self.resetState = Self.normalizedResetState(resetState, remainingFraction: clamped)
        self.windowMinutes = windowMinutes
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let id = try c.decode(String.self, forKey: .id)
        let label = try c.decode(String.self, forKey: .label)
        let shortLabel = try c.decode(String.self, forKey: .shortLabel)
        let remainingFraction = try c.decode(Double.self, forKey: .remainingFraction)
        let resetState = try c.decode(QuotaResetState.self, forKey: .resetState)
        let windowMinutes = try c.decodeIfPresent(Int.self, forKey: .windowMinutes)
        self.init(
            id: id,
            label: label,
            shortLabel: shortLabel,
            remainingFraction: remainingFraction,
            resetState: resetState,
            windowMinutes: windowMinutes
        )
    }

    private enum CodingKeys: String, CodingKey {
        case id, label, shortLabel, remainingFraction, resetState, windowMinutes
    }

    /// BL-010: When the quota is (effectively) 100%, nothing has been consumed in the current window.
    /// Upstream APIs (Codex / Claude / Antigravity) then report a rolling `now + window` reset time,
    /// which shows up as a misleading `4h 59m` countdown that snaps back after every refresh.
    /// Normalize any full window to `.untouched` ("Full") — also applied to cached snapshots on decode.
    public static let fullQuotaThreshold = 0.999

    /// The reset rule all three providers share (V-08, R2-22): no reset time, or the 1970 placeholder, means
    /// untouched only when the window is actually full; a plausible date is scheduled; anything else is unknown.
    static func resetState(epoch: Double?, remainingFraction: Double) -> QuotaResetState {
        guard let epoch, epoch.isFinite, epoch > Sanitizer.minValidEpochSeconds else {
            return remainingFraction >= fullQuotaThreshold ? .untouched : .unknown
        }
        return Sanitizer.isValidEpoch(epoch) ? .scheduled(Date(timeIntervalSince1970: epoch)) : .unknown
    }

    private static let isoWithFraction = Date.ISO8601FormatStyle().year().month().day()
        .time(includingFractionalSeconds: true).timeZone(separator: .colon)

    /// RFC 3339 / ISO 8601 timestamps with or without fractional seconds, as the CLIs print them.
    static func parseISO8601(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return (try? Date(trimmed, strategy: isoWithFraction)) ?? (try? Date(trimmed, strategy: Date.ISO8601FormatStyle()))
    }

    static func normalizedResetState(_ state: QuotaResetState, remainingFraction: Double) -> QuotaResetState {
        guard case .scheduled = state else { return state }
        // Same 0.999 threshold as the three provider parsers (F-05): 0.1%–0.5% real usage keeps its real countdown.
        return clampFraction(remainingFraction) >= fullQuotaThreshold ? .untouched : state
    }

    public static func clampFraction(_ raw: Double) -> Double {
        guard raw.isFinite else { return 0.0 }
        return min(max(raw, 0.0), 1.0)
    }

    public var clampedFraction: Double {
        Self.clampFraction(remainingFraction)
    }

    public var remainingPercent: Int {
        Int((clampedFraction * 100.0).rounded())
    }

    public var usedPercent: Int {
        100 - remainingPercent
    }

    /// Identifies a 5-hour quota window (used for simplified menu bar display, BL-001).
    public var isFiveHourWindow: Bool {
        if let mins = windowMinutes {
            return (290...310).contains(mins)
        }
        return shortLabel == "5小时" || shortLabel.lowercased() == "5h" || Self.labelMeansFiveHours(label)
    }

    /// `5h` / `5小时` as a whole number: `15h`, `2.5h` and `25小时` are other windows (BL-020, INV-5H).
    static func labelMeansFiveHours(_ label: String) -> Bool {
        let lower = label.lowercased()
        for marker in ["5h", "5小时"] {
            var start = lower.startIndex
            while let found = lower.range(of: marker, range: start..<lower.endIndex) {
                guard found.lowerBound > lower.startIndex else { return true }
                let previous = lower[lower.index(before: found.lowerBound)]
                if !previous.isNumber && previous != "." { return true }
                start = lower.index(after: found.lowerBound)
            }
        }
        return false
    }
}

/// A provider's quota windows. Caches from v1.5.4 and earlier may also carry a never-shown `subtitle` (model slug /
/// group description), which is ignored (REV-DEAD).
public struct QuotaGroup: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let shortTitle: String
    public let windows: [QuotaWindow]

    public init(
        id: String,
        title: String,
        shortTitle: String? = nil,
        windows: [QuotaWindow]
    ) {
        let cleanTitle = Sanitizer.sanitizeText(title, maxLength: 64)
        self.id = Sanitizer.sanitizeText(id, maxLength: 64)
        self.title = cleanTitle
        self.shortTitle = Sanitizer.sanitizeText(shortTitle ?? cleanTitle, maxLength: 24)
        self.windows = Array(windows.prefix(Sanitizer.maxWindowsPerGroup))
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let id = try c.decode(String.self, forKey: .id)
        let title = try c.decode(String.self, forKey: .title)
        let shortTitle = try c.decodeIfPresent(String.self, forKey: .shortTitle)
        let windows = try c.decode([QuotaWindow].self, forKey: .windows)
        self.init(id: id, title: title, shortTitle: shortTitle, windows: windows)
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, shortTitle, windows
    }
}

/// One successful reading of a provider. Caches from v1.5.4 and earlier may also carry Codex's never-shown
/// `ordinaryUsageAllowed`, which is ignored (REV-DEAD).
public struct ProviderSnapshot: Codable, Equatable, Sendable {
    public let providerID: ProviderID
    public let badges: [ProviderBadge]
    public let groups: [QuotaGroup]
    public let fetchedAt: Date

    public init(
        providerID: ProviderID,
        badges: [ProviderBadge] = [],
        groups: [QuotaGroup],
        fetchedAt: Date = Date()
    ) {
        self.providerID = providerID
        self.badges = Array(badges.prefix(6))
        self.groups = Array(groups.prefix(Sanitizer.maxGroupsPerProvider))
        self.fetchedAt = fetchedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let providerID = try c.decode(ProviderID.self, forKey: .providerID)
        let badges = try c.decodeIfPresent([ProviderBadge].self, forKey: .badges) ?? []
        let groups = try c.decode([QuotaGroup].self, forKey: .groups)
        let fetchedAt = try c.decode(Date.self, forKey: .fetchedAt)
        self.init(providerID: providerID, badges: badges, groups: groups, fetchedAt: fetchedAt)
    }

    private enum CodingKeys: String, CodingKey {
        case providerID, badges, groups, fetchedAt
    }
}

// MARK: - Unified Provider Errors (Sanitized & Actionable)

public enum ProviderErrorKind: String, Codable, Equatable, Sendable {
    case cliNotFound
    case authRequired
    case networkFailure
    case timeout
    case outputLimitExceeded
    case invalidResponse
    case processFailed
    case cancelled
    /// Automatic queries were stopped on purpose (e.g. the Claude model-call guard) until a manual retry (C-07).
    case paused
}

public struct ProviderError: Error, LocalizedError, Equatable, Sendable {
    public let provider: ProviderID
    public let kind: ProviderErrorKind
    public let userMessage: String
    public let diagnosticDetail: String?

    private static let http401Regex = try? NSRegularExpression(
        pattern: #"(?i)(\bhttp[^\s]{0,12}\s+401\b|\bstatus(?:\s*code)?\s*[:=]?\s*401\b|\b401\s+unauthorized\b)"#
    )

    public init(
        provider: ProviderID,
        kind: ProviderErrorKind,
        userMessage: String,
        diagnosticDetail: String? = nil
    ) {
        self.provider = provider
        self.kind = kind
        // userMessage is shown in tooltips, the menu-bar tooltip and VoiceOver labels; today it is only built from
        // constants, but sanitize it like diagnosticDetail so external text can never slip in later (SEC-B19-03).
        self.userMessage = Sanitizer.redactSensitiveInfo(userMessage, maxLength: 200)
        self.diagnosticDetail = diagnosticDetail.map { Sanitizer.redactSensitiveInfo($0, maxLength: 280) }
    }

    /// Whether the UI should offer copying the provider's login command.
    public var suggestsLoginCommand: Bool {
        kind == .authRequired
    }

    public var errorDescription: String? { userMessage }

    /// `userMessage` led by the service name, unless the message already names it anywhere (C-07):
    /// avoids "Claude Code：…Claude Code…" in the menu bar and the widget tooltips alike.
    public var messageWithProviderName: String {
        userMessage.contains(provider.displayName) ? userMessage : "\(provider.displayName)：\(userMessage)"
    }

    /// One-line form for the menu bar menu, where an item is as wide as its longest title. Long messages get a short
    /// title; the menu shows the full `messageWithProviderName` as the item's tooltip (RU-1).
    public var menuSummary: String {
        switch kind {
        case .paused:
            return "\(provider.displayName)：已暂停自动查询，更新后点「立即刷新」重试"
        default:
            return messageWithProviderName
        }
    }

    public static func classifyFailure(
        provider: ProviderID,
        rawDetail: String,
        exitCode: Int32? = nil
    ) -> ProviderError {
        let lower = rawDetail.lowercased()
        let cliName = provider.cliName
        let loginHint = provider.loginHint

        let hasHTTP401: Bool = {
            guard let regex = http401Regex else { return false }
            let range = NSRange(rawDetail.startIndex..., in: rawDetail)
            return regex.firstMatch(in: rawDetail, range: range) != nil
        }()

        if lower.contains("unauthenticated")
            || lower.contains("not authenticated")
            || lower.contains("unauthorized")
            || lower.contains("not logged in")
            || lower.contains("login required")
            || lower.contains("invalid_grant")
            || hasHTTP401
            || lower.contains("sign in")
            || (lower.contains("auth") && lower.contains("expired"))
            || (lower.contains("login") && lower.contains("expired"))
            || lower.contains("run /login")
            || lower.contains("token revoked")
            || lower.contains("reached its time limit")
        {
            return ProviderError(
                provider: provider,
                kind: .authRequired,
                userMessage: "\(provider.displayName) 未登录或会话已过期，请在终端运行 \(loginHint) 重新登录",
                diagnosticDetail: rawDetail
            )
        }

        if lower.contains("timed out")
            || lower.contains("i/o timeout")
            || lower.contains("context deadline exceeded")
            || lower.contains("deadline exceeded")
            || lower.contains("request timeout")
        {
            return ProviderError(
                provider: provider,
                kind: .timeout,
                userMessage: "\(provider.displayName) 请求超时，请检查网络后重试",
                diagnosticDetail: rawDetail
            )
        }

        if lower.contains("could not resolve host")
            || lower.contains("no such host")
            || lower.contains("failed to lookup address")
            || lower.contains("network is unreachable")
            || lower.contains("no route to host")
            || lower.contains("connection refused")
            || lower.contains("connection reset")
            || lower.contains("connection closed")
            || lower.contains("error sending request for url")
            || lower.contains("proxyconnect")
            || lower.contains("dial tcp")
            || lower.contains("unexpected eof")
            || lower.contains("tls")
            || lower.contains("dns")
            || lower.contains("offline")
            || lower.contains("status = unavailable")
            || lower.contains("502 bad gateway")
            || lower.contains("503 service unavailable")
            || lower.contains("504 gateway timeout")
        {
            return ProviderError(
                provider: provider,
                kind: .networkFailure,
                userMessage: "\(provider.displayName) 网络连接失败，请检查网络或代理后重试",
                diagnosticDetail: rawDetail
            )
        }

        let codeSuffix = exitCode.map { "（退出码 \($0)）" } ?? ""
        return ProviderError(
            provider: provider,
            kind: .processFailed,
            userMessage: "\(cliName) 执行失败\(codeSuffix)，请点击重试",
            diagnosticDetail: rawDetail
        )
    }
}

public enum ProviderStatus: Equatable, Sendable {
    case idle
    case loading
    case ready
    case error(ProviderError)

    public var error: ProviderError? {
        if case let .error(err) = self { return err }
        return nil
    }
}

// MARK: - Cache Schema

public struct CachedUsageData: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 2

    public let schemaVersion: Int
    public var snapshots: [ProviderID: ProviderSnapshot]
    public var savedAt: Date

    public init(
        schemaVersion: Int = Self.currentSchemaVersion,
        snapshots: [ProviderID: ProviderSnapshot],
        savedAt: Date = Date()
    ) {
        self.schemaVersion = schemaVersion
        self.snapshots = snapshots
        self.savedAt = savedAt
    }
}

// MARK: - App Identity

/// ARCH-2：应用 ID 只在这里定义一次（须与 `Resources/Info.plist` 的 `CFBundleIdentifier` 一致，有测试守护）。
/// fork 后想改 ID 时改这里和 Info.plist 两处即可；注意改 ID 会让已有用户的设置与缓存失效
/// （BL-021 改名时用 `AppPreferences.migrateLegacyPreferences` 搬运了设置）。
public enum AppIdentity {
    public static let defaultBundleIdentifier = "com.koolee.accusagemonitor"
    /// BL-021：改名前（v1.5.1 及更早）的应用 ID，只用于一次性设置搬家与 v1.1.0 开机自启残留清理。
    public static let legacyBundleIdentifier = "com.koolee.usagemonitor"
    /// 改名前的可执行文件名：v1.1.0 登记的开机自启指向 `…/Contents/MacOS/UsageMonitor`，不是改名后的 `ACCUsageMonitor`。
    public static let legacyExecutableName = "UsageMonitor"

    /// F-03：`~/Library/LaunchAgents` 里的 plist 是否正是 v1.1.0「开机自启」登记的那一份（标签是旧应用 ID、
    /// 只运行旧可执行文件）。BL-021 改名时这里曾被误改成新程序名，导致残留永远匹配不上。
    public static func isLegacyLaunchAgent(_ plist: [String: Any]) -> Bool {
        guard (plist["Label"] as? String) == legacyBundleIdentifier,
              let args = plist["ProgramArguments"] as? [String],
              args.count == 1
        else { return false }
        return args[0].hasSuffix("/Contents/MacOS/\(legacyExecutableName)")
    }
}

// MARK: - Widget Preferences Types

public enum WidgetPinMode: String, CaseIterable, Codable, Sendable {
    case desktop
    case floating

    public var title: String {
        switch self {
        case .desktop: return "贴在桌面（窗口下方）"
        case .floating: return "始终置顶（窗口上方）"
        }
    }
}

public enum WidgetLayoutMetrics {
    public static let maxCardHeight: CGFloat = 560
    public static let screenMargin: CGFloat = 22
    public static let clampMargin: CGFloat = 8
}

// MARK: - Sanitizer & Validation Limits (Precompiled Regexes, Grapheme-Safe Truncation, Comprehensive Redaction)

public enum Sanitizer {
    public static let maxGroupsPerProvider = 16
    public static let maxWindowsPerGroup = 8
    /// Reasonable Unix timestamp bounds: 1970-01-02 .. 2100-01-01
    public static let minValidEpochSeconds: Double = 86_400
    public static let maxValidEpochSeconds: Double = 4_102_444_800

    private static let csiRegex = try? NSRegularExpression(pattern: #"\x1B\[[0-?]*[ -/]*[@-~]"#)
    private static let oscRegex = try? NSRegularExpression(pattern: #"\x1B\][^\x07\x1B]*(\x07|\x1B\\)"#)
    private static let userDirRegex = try? NSRegularExpression(pattern: #"(?i)/Users/[^/\s"'`]+"#)

    /// Validates a reverse-DNS bundle identifier for safe directory, plist, and launchd label use (R4-18).
    public static func validatedBundleIdentifier(
        _ raw: String? = Bundle.main.bundleIdentifier,
        fallback: String = AppIdentity.defaultBundleIdentifier
    ) -> String {
        guard let candidate = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !candidate.isEmpty,
              candidate.count <= 128,
              !candidate.contains(".."),
              !candidate.hasPrefix("."),
              !candidate.hasSuffix(".")
        else {
            return fallback
        }
        let valid = candidate.unicodeScalars.allSatisfy { s in
            (s.value >= 0x30 && s.value <= 0x39) // 0-9
            || (s.value >= 0x41 && s.value <= 0x5A) // A-Z
            || (s.value >= 0x61 && s.value <= 0x7A) // a-z
            || s.value == 0x2E // .
            || s.value == 0x2D // -
        }
        return valid ? candidate : fallback
    }

    /// Sensitive key names shared by every quoted / escaped / query / bare rule so the cluster can never drift apart
    /// again (SEC-B19-01). `_` or `-` separators (`refresh-token`, `client-secret`) and the `x-access-token` /
    /// `x-auth-token` headers are included.
    private static let namedSecretKeys = #"(?:access|refresh|id|auth|session)[_-]?token|api[_-]?key|client[_-]?secret|password|x-(?:access|auth)-token"#
    /// Generic names; unquoted values need >= 12 chars so diagnostics such as `token: expired` stay readable.
    private static let genericSecretKeys = #"secret|token"#
    /// Optional prefix segments inside a quoted key (`"OPENAI_API_KEY"`, `'my-refresh-token'`). Each segment must end
    /// in a separator, so matching stays linear.
    private static let keyPrefix = #"(?:[A-Za-z0-9]+[_-])*"#
    /// Unquoted keys match wherever the name appears, after `OPENAI_` / `ANTHROPIC_` (`\b` fails there: `_` is a word
    /// char) and also glued to a preceding letter or digit: invisible marks are removed before the rules run, so
    /// `bin<NUL>PASSWORD=…` arrives as `binPASSWORD=…` and must still be masked (RR-21-02). This masks a few more
    /// diagnostic words (`invalid_token: expired`), the safe direction (see B19-OVERMASK).
    private static let bareKeyStart = ""

    private static let redactionRules: [(NSRegularExpression, String)] = {
        let allKeys = "(?:" + keyPrefix + ")(?:" + namedSecretKeys + "|" + genericSecretKeys + ")"
        let bareAll = bareKeyStart + "(?:" + namedSecretKeys + "|" + genericSecretKeys + ")"
        let bareNamed = bareKeyStart + "(?:" + namedSecretKeys + ")"
        let bareGeneric = bareKeyStart + "(?:" + genericSecretKeys + ")"
        let specs: [(String, String)] = [
            // Go http.Header bracketed format: map[Authorization:[Bearer <tok>]] / Proxy-Authorization:[Basic <b64>] (V-02)
            (#"(?i)((?:authorization|proxy-authorization)\s*[:=]\s*\[(?:[A-Za-z0-9._\-]+\s+)?)[^\]\s,;\"']{6,}"#, "$1[REDACTED]"),
            // Double-quoted JSON Authorization / Proxy-Authorization (allows JSON escapes like \/ and \u0026, V-02)
            (#"(?i)((?<!\\)\"(?:authorization|proxy-authorization)\"\s*[:=]\s*\")(?:\\.|[^\"\\])+(\"?)"#, "$1[REDACTED]$2"),
            // Nested escaped double-quoted \"Authorization\":\"...\" (whole closing \" optional to prevent tail leak, V-02).
            // All 4 nested clusters tokenize \\\\ (escaped backslash) and \\\" (escaped quote inside the value) first,
            // so an inner quote never acts as the closing \" and leaks the tail (F-02).
            (#"(?i)(\\\"(?:authorization|proxy-authorization)\\\"\s*[:=]\s*\\\")(?:\\\\\\\\|\\\\\\\"|\\\\|\\(?!\")|[^\"\\])+(\\\")?"#, "$1[REDACTED]$2"),
            // Single-quoted 'Authorization': '...' (Python/JS dict logs, V-02)
            (#"(?i)('(?:authorization|proxy-authorization)'\s*[:=]\s*')(?:\\.|[^'\\])+('?)"#, "$1[REDACTED]$2"),
            // Unquoted Authorization / Proxy-Authorization headers (exclude [ ] so Go bracketed headers aren't corrupted, R3-04, V-02)
            (#"(?i)((?:authorization|proxy-authorization)\s*[:=]\s*(?:[A-Za-z0-9._\-]+\s+)?)[^\s,;\"'\[\]]{6,}"#, "$1[REDACTED]"),
            // HTTP Digest response hex digest (R4-08)
            (#"(?i)(\bresponse\s*=\s*\\?\"?)[0-9a-fA-F]{16,}(\\?\"?)"#, "$1[REDACTED]$2"),
            (#"(?i)(bearer\s+)[A-Za-z0-9._\-+/=]{8,}"#, "$1[REDACTED]"),
            (#"(?i)(basic\s+)[A-Za-z0-9+/=]{8,}"#, "$1[REDACTED]"),
            // Double-quoted Cookie / Set-Cookie (allows \u0026 and \/ escapes, V-02)
            (#"(?i)((?<!\\)\"?(?:set-)?cookie\"?\s*[:=]\s*(?<!\\)\")(?:\\.|[^\"\\])+(\"?)"#, "$1[REDACTED]$2"),
            // Nested escaped Cookie / Set-Cookie (R4-08, V-02)
            (#"(?i)(\\\"(?:set-)?cookie\\\"\s*[:=]\s*\\\")(?:\\\\\\\\|\\\\\\\"|\\\\|\\(?!\")|[^\"\\])+(\\\")?"#, "$1[REDACTED]$2"),
            // Single-quoted 'Cookie': '...' (V-02)
            (#"(?i)('(?:set-)?cookie'\s*[:=]\s*')(?:\\.|[^'\\])+('?)"#, "$1[REDACTED]$2"),
            // Bounded unquoted Cookie / Set-Cookie rule that does NOT swallow trailing diagnostic tokens (R3-04)
            (#"(?i)((?:set-)?cookie\s*[:=]\s*)[^\s,;\"']+(?:\s*;\s*[A-Za-z0-9._\-]+=[^\s,;\"']*)*"#, "$1[REDACTED]"),
            // Double-quoted API key headers (allows JSON escapes like \/ and \u0026, RSEC-01)
            (#"(?i)((?<!\\)\"?(?:x-api-key|x-goog-api-key|api-key)\"?\s*[:=]\s*(?<!\\)\")(?:\\.|[^\"\\])+(\"?)"#, "$1[REDACTED]$2"),
            // Nested escaped double-quoted \"x-api-key\":\"...\" (whole closing \" optional, RSEC-01)
            (#"(?i)(\\\"(?:x-api-key|x-goog-api-key|api-key)\\\"\s*[:=]\s*\\\")(?:\\\\\\\\|\\\\\\\"|\\\\|\\(?!\")|[^\"\\])+(\\\")?"#, "$1[REDACTED]$2"),
            // Single-quoted API key headers (V-02)
            (#"(?i)('?(?:x-api-key|x-goog-api-key|api-key)'?\s*[:=]\s*')(?:\\.|[^'\\])+('?)"#, "$1[REDACTED]$2"),
            // Unquoted API key headers (R3-04, R4-08)
            (#"(?i)(\\?\"?(?:x-api-key|x-goog-api-key|api-key)\\?\"?\s*[:=]\s*\\?\"?)[^\s,;\"'\\]{6,}"#, "$1[REDACTED]"),
            // Google OAuth2 access & refresh tokens
            (#"ya29\.[A-Za-z0-9._\-]{12,}"#, "[REDACTED_OAUTH]"),
            (#"1//[0-9A-Za-z_\-]{16,}"#, "[REDACTED_REFRESH]"),
            // OpenAI / Google API keys / full & truncated 2-segment JWTs (R3-04)
            (#"(?i)sk-[A-Za-z0-9_\-]{12,}"#, "[REDACTED_KEY]"),
            (#"AIza[0-9A-Za-z_\-]{20,}"#, "[REDACTED_KEY]"),
            (#"eyJ[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}(?:\.[A-Za-z0-9_\-]{6,})?"#, "[REDACTED_JWT]"),
            // Double-quoted JSON sensitive keys (allows \/ and \u0026 escapes, V-02)
            (#"(?i)((?<!\\)\""# + allKeys + #"\"\s*:\s*\")(?:\\.|[^\"\\])+(\"?)"#, "$1[REDACTED]$2"),
            // Nested escaped JSON sensitive keys (whole closing \" optional, R3-04, R4-08, V-02)
            (#"(?i)(\\\""# + allKeys + #"\\\"\s*:\s*\\\")(?:\\\\\\\\|\\\\\\\"|\\\\|\\(?!\")|[^\"\\])+(\\\")?"#, "$1[REDACTED]$2"),
            // Single-quoted JSON/dict sensitive keys (V-02)
            (#"(?i)('"# + allKeys + #"'\s*:\s*')(?:\\.|[^'\\])+('?)"#, "$1[REDACTED]$2"),
            // Query parameters (expanded token/secret names, R4-08)
            (#"(?i)([?&](?:key|"# + allKeys + #")=)[^&\s\"']+"#, "$1[REDACTED]"),
            // Single-quoted bare key='value' pairs (V-02)
            (#"(?i)("# + bareAll + #"\s*[:=]\s*')(?:\\.|[^'\\])+('?)"#, "$1[REDACTED]$2"),
            // Bare sensitive key=value / key: value pairs in CLI/HTTP logs (R4-08). Explicit names mask values >= 6 chars;
            // the generic `token` / `secret` need >= 12 chars and skip pure numbers (`input_token: 123456789012`).
            (#"(?i)("# + bareNamed + #"\s*[:=]\s*\\?\"?)[^\s,&;\"'\\]{6,}"#, "$1[REDACTED]"),
            (#"(?i)("# + bareGeneric + #"\s*[:=]\s*\\?\"?)(?![0-9]+(?:[\s,&;\"'\\]|$))[^\s,&;\"'\\]{12,}"#, "$1[REDACTED]"),
            // HTTP(S) & SOCKS (4/4a/5/5h) proxy URLs with credentials (R3-04, R4-08)
            (#"(?i)((?:https?|socks(?:4a?|5h?))://)[^\s/]+@"#, "$1[REDACTED]@"),
            // Emails. Bounded parts (RFC 5321: local <= 64, domain <= 253) keep the scan linear on long runs of
            // letters/digits (S-EMAIL); no lookbehind, so an over-long local part is still masked up to its last 64 chars.
            (#"[A-Za-z0-9._%+\-]{1,64}@[A-Za-z0-9.\-]{1,253}\.[A-Za-z]{2,63}"#, "[REDACTED_EMAIL]")
        ]
        return specs.compactMap { pattern, template in
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
            return (regex, template)
        }
    }()

    public static func isValidEpoch(_ seconds: Double) -> Bool {
        seconds.isFinite && seconds > minValidEpochSeconds && seconds < maxValidEpochSeconds
    }

    /// Strips ANSI, C0/C1 controls, line separators (U+2028/U+2029), and BiDi controls,
    /// collapses whitespace/newlines without bypassing `maxLength` (R2-05), and truncates by Character.
    /// The result is a fixed point: sanitizing it again changes nothing (BL-020, INV-TEXT-4).
    public static func sanitizeText(_ input: String, maxLength: Int) -> String {
        guard maxLength > 0, !input.isEmpty else { return "" }
        // One pass can glue a combining mark, ZWJ or prepend mark onto a space it just emitted (`a \u{7F}\u{301}`
        // becomes `a` + a space-with-accent cluster), so passes repeat until nothing changes. After the first pass
        // every pass only removes scalars, so this always ends — normally after one extra, unchanged pass.
        var current = sanitizePass(stripANSI(input), maxLength: maxLength)
        while true {
            let next = sanitizePass(current, maxLength: maxLength)
            if next == current { return current }
            current = next
        }
    }

    private static func sanitizePass(_ withoutANSI: String, maxLength: Int) -> String {
        var cleaned = ""
        cleaned.reserveCapacity(min(withoutANSI.count, maxLength))
        var count = 0
        var lastWasSpace = true // skips leading whitespace so maxLength isn't wasted (R2-05)

        for ch in withoutANSI {
            if count >= maxLength { break }

            // Check scalars inside the grapheme cluster
            var isWhitespaceCluster = false
            var isForbiddenControl = false
            for scalar in ch.unicodeScalars {
                let v = scalar.value
                if v == 0x20 || v == 0x09 || v == 0x0A || v == 0x0D || v == 0x2028 || v == 0x2029 {
                    isWhitespaceCluster = true
                } else if v < 0x20 || v == 0x7F || (v >= 0x80 && v <= 0x9F) {
                    isForbiddenControl = true
                } else if (v >= 0x202A && v <= 0x202E)
                    || (v >= 0x2066 && v <= 0x2069)
                    || v == 0x200E || v == 0x200F || v == 0x061C
                {
                    isForbiddenControl = true
                }
            }

            if isForbiddenControl {
                continue
            }
            if isWhitespaceCluster {
                if !lastWasSpace {
                    cleaned.append(" ")
                    count += 1
                    lastWasSpace = true
                }
                continue
            }

            cleaned.append(ch)
            count += 1
            lastWasSpace = false
        }

        if cleaned.last == " " {
            cleaned.removeLast()
        }
        return cleaned
    }

    public static func stripANSI(_ input: String) -> String {
        guard input.contains("\u{1B}") else { return input }
        var result = input
        if let csiRegex {
            let range = NSRange(result.startIndex..., in: result)
            result = csiRegex.stringByReplacingMatches(in: result, range: range, withTemplate: "")
        }
        if let oscRegex {
            let range = NSRange(result.startIndex..., in: result)
            result = oscRegex.stringByReplacingMatches(in: result, range: range, withTemplate: "")
        }
        return result.replacingOccurrences(of: "\u{1B}", with: "")
    }

    /// Upper bound on what the redaction rules scan (S-EMAIL): output is at most `maxLength` characters, so anything
    /// this far in can only matter after very large redactions, while scanning it would cost time on hostile output.
    static let maxRedactionInputLength = 64 * 1024

    /// Shown instead of a diagnostic whose scanned part is one unbroken run: there is no safe place to cut it.
    static let omittedUnbrokenOutput = "（输出过长且没有分隔，已省略）"

    /// Whitespace that no redaction rule's value spans (the rules' `\s` is wider), so it is a safe place to cut.
    private static func isRedactionBreak(_ ch: Character) -> Bool {
        ch.unicodeScalars.contains { s in
            s.value == 0x20 || s.value == 0x09 || s.value == 0x0A || s.value == 0x0D || s.value == 0x2028 || s.value == 0x2029
        }
    }

    /// Removes every invisible scalar `sanitizeText` would later delete, plus zero-width / default-ignorable marks, so
    /// the rules see the text exactly as it will be displayed: a DEL, BiDi or zero-width mark inside a key would
    /// otherwise hide it from the rules and then vanish from the display (SEC-20-02). Tabs and newlines stay, as the
    /// separators the rules rely on. ZWJ, variation selectors and tags survive after non-ASCII text, where they build
    /// emoji, but go after ASCII, where they could only split a key.
    static func removingInvisibleScalars(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        var previousIsASCII = true
        let scalars = Array(text.unicodeScalars)
        for (index, scalar) in scalars.enumerated() {
            let v = scalar.value
            // Keycap emoji (`1️⃣`): digit/#/* + VS16 + U+20E3. The selector follows ASCII but builds an emoji here.
            if v == 0xFE0F, index + 1 < scalars.count, scalars[index + 1].value == 0x20E3 {
                out.append(scalar)
                continue
            }
            let isControl = (v < 0x20 && v != 0x09 && v != 0x0A && v != 0x0D) || v == 0x7F || (0x80...0x9F).contains(v)
            let isBiDi = (0x202A...0x202E).contains(v) || (0x2066...0x2069).contains(v) || v == 0x200E || v == 0x200F || v == 0x061C
            let buildsEmoji = v == 0x200D || (0xFE00...0xFE0F).contains(v) || (0xE0020...0xE007F).contains(v)
            if isControl || isBiDi { continue }
            if scalar.properties.isDefaultIgnorableCodePoint && (!buildsEmoji || previousIsASCII) { continue }
            out.append(scalar)
            previousIsASCII = scalar.isASCII
        }
        return String(out)
    }

    public static func redactSensitiveInfo(_ input: String, maxLength: Int = 280) -> String {
        var text = removingInvisibleScalars(stripANSI(input))
        if text.count > maxRedactionInputLength {
            text = String(text.prefix(maxRedactionInputLength))
            // The cut can split a secret below a rule's minimum length (6–12 characters), which the rules then miss.
            // Drop the cut-off word so no fragment survives (BL-020, INV-REDACT-CUT). With no whitespace at all there
            // is no safe cut: any shorter prefix could end inside a key, so show a fixed note instead (QUAL-20-01).
            guard let lastBreak = text.lastIndex(where: isRedactionBreak) else { return omittedUnbrokenOutput }
            text = String(text[..<lastBreak])
        }
        // Case-insensitive home path redaction for APFS (R2-07).
        let home = NSHomeDirectory()
        if !home.isEmpty {
            text = text.replacingOccurrences(of: home, with: "~", options: .caseInsensitive)
        }
        if let userDirRegex {
            let range = NSRange(text.startIndex..., in: text)
            text = userDirRegex.stringByReplacingMatches(in: text, range: range, withTemplate: "/Users/[USER]")
        }
        for (regex, template) in redactionRules {
            let range = NSRange(text.startIndex..., in: text)
            text = regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
        }
        return sanitizeText(text, maxLength: maxLength)
    }
}

// MARK: - Formatting Helpers (Overflow & NaN Safe)

public enum QuotaFormatter {
    private static let maxSafeIntervalSeconds: Double = 365.0 * 100.0 * 86_400.0

    /// Whole seconds of `raw`, truncated by default; `.up` for countdowns that must never show a sooner time.
    private static func safeDeltaSeconds(_ raw: TimeInterval, rounding: FloatingPointRoundingRule = .towardZero) -> Int? {
        guard raw.isFinite else { return nil }
        let clamped = min(max(raw, -maxSafeIntervalSeconds), maxSafeIntervalSeconds)
        return Int(clamped.rounded(rounding))
    }

    public static func formatCountdown(for state: QuotaResetState, now: Date = Date()) -> String {
        switch state {
        case .untouched:
            return "满额"
        case .unknown:
            return "重置时间未知"
        case let .scheduled(date):
            guard Sanitizer.isValidEpoch(date.timeIntervalSince1970),
                  let delta = safeDeltaSeconds(date.timeIntervalSince(now))
            else {
                return "重置时间未知"
            }
            if delta <= 0 {
                return "即将重置"
            }
            let days = delta / 86_400
            let hours = (delta % 86_400) / 3_600
            let minutes = (delta % 3_600) / 60

            if days > 0 {
                return hours > 0 ? "\(days)天\(hours)小时后重置" : "\(days)天后重置"
            }
            if hours > 0 {
                return minutes > 0 ? "\(hours)小时\(minutes)分后重置" : "\(hours)小时后重置"
            }
            return "\(max(minutes, 1))分钟后重置"
        }
    }

    public static func formatShortCountdown(for state: QuotaResetState, now: Date = Date()) -> String {
        switch state {
        case .untouched:
            return "Full"
        case .unknown:
            return "--"
        case let .scheduled(date):
            guard Sanitizer.isValidEpoch(date.timeIntervalSince1970),
                  let delta = safeDeltaSeconds(date.timeIntervalSince(now))
            else {
                return "--"
            }
            if delta <= 0 {
                return "Now"
            }
            let days = delta / 86_400
            let hours = (delta % 86_400) / 3_600
            let minutes = (delta % 3_600) / 60

            if days > 0 {
                return hours > 0 ? "\(days)d \(hours)h" : "\(days)d"
            }
            if hours > 0 {
                return minutes > 0 ? "\(hours)h \(minutes)m" : "\(hours)h"
            }
            return "\(max(minutes, 1))m"
        }
    }

    /// Countdown for the narrow labelled tiles (Claude「Sonnet」「Opus」extra windows, UX-B19-01): the full short
    /// form below 10 hours (`9h 59m`), whole hours rounded up from 10 to 24 hours (`23h 59m` -> `24h`, never `1d` next
    /// to a main tile still showing `23h 59m`), then the short day form (`6d 23h`, same as the main tiles).
    public static func formatLabeledCountdown(for state: QuotaResetState, now: Date = Date()) -> String? {
        guard case let .scheduled(date) = state, Sanitizer.isValidEpoch(date.timeIntervalSince1970),
              let delta = safeDeltaSeconds(date.timeIntervalSince(now)) else { return nil }
        if delta >= 10 * 3_600 && delta < 86_400 {
            // Rounded up from the exact interval: a fraction of a second past the hour still counts (INV-CEIL).
            return "\(Int((date.timeIntervalSince(now) / 3_600).rounded(.up)))h"
        }
        return formatShortCountdown(for: state, now: now)
    }

    /// BL-019: one-unit countdown for the tightest spots (menu bar strip, mini card), rounded UP so a used-up quota
    /// never looks like it comes back sooner than it does (`1h 12m` → `2h`, `3d 15h` → `4d`, `45m` stays `45m`).
    /// The exact time is in the tooltip. Returns nil when there is no countdown to show.
    public static func formatCompactCountdown(for state: QuotaResetState, now: Date = Date()) -> String? {
        // Whole seconds rounded up, so a fraction of a second is never dropped from the wait (BL-020, INV-CEIL).
        guard case let .scheduled(date) = state,
              Sanitizer.isValidEpoch(date.timeIntervalSince1970),
              let delta = safeDeltaSeconds(date.timeIntervalSince(now), rounding: .up)
        else {
            return nil
        }
        if delta <= 0 { return "Now" }
        let minutes = (delta + 59) / 60
        if minutes < 60 { return "\(max(1, minutes))m" }
        let hours = (delta + 3_599) / 3_600
        if hours < 24 { return "\(hours)h" }
        return "\((delta + 86_399) / 86_400)d"
    }

    /// Minute precision only, matching the widget clock (60s while data is under an hour old, 600s after), so the text
    /// never shows a seconds count that freezes between ticks (R2-27).
    public static func formatRelativeUpdated(_ date: Date?, now: Date = Date()) -> String {
        guard let date,
              Sanitizer.isValidEpoch(date.timeIntervalSince1970),
              let delta = safeDeltaSeconds(now.timeIntervalSince(date))
        else {
            return "尚未更新"
        }
        if delta < 60 { return "刚刚更新" }
        let mins = delta / 60
        if mins < 60 { return "\(mins)分钟前" }
        let hours = mins / 60
        if hours < 24 { return "\(hours)小时前" }
        return "\(hours / 24)天前"
    }

    public static func formatPlanBadge(_ planType: String?) -> String? {
        guard let raw = planType?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let clean = Sanitizer.sanitizeText(raw, maxLength: 24)
        guard !clean.isEmpty else { return nil }
        switch clean.lowercased() {
        case "plus": return "Plus"
        case "pro": return "Pro"
        case "prolite", "pro_lite": return "Pro Lite"
        case "promax", "pro_max": return "Pro Max"
        case "max", "max_5x", "max_20x": return "Max"
        case "ultra": return "Ultra"
        case "team": return "Team"
        case "business": return "Business"
        case "enterprise": return "Enterprise"
        case "free": return "Free"
        case "go": return "Go"
        case "edu", "edu_plus", "edu_pro": return "Edu"
        default: return clean.capitalized
        }
    }
}
