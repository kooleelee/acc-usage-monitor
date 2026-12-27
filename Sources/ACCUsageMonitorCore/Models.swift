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

    /// The command the user runs to sign in; shown in "未登录" messages and copied by the copy button. Always a
    /// subcommand: a bare `agy` opens an interactive session instead of signing in (BL-029).
    public var loginHint: String {
        switch self {
        case .codex: return "codex login"
        case .claudeCode: return "claude auth login"
        case .antigravity: return "agy login"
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
    /// Whether `signIn()` works without a terminal; the UI then signs in on click instead of copying the command.
    var supportsSignIn: Bool { get }
    /// Runs the CLI's own browser sign-in and returns once it finished. Never sees any credential (BL-033).
    func signIn() async throws
    /// Whether `triggerCountdown()` can send a minimal message to start an untouched 5-hour quota window (BL-034).
    var supportsCountdownTrigger: Bool { get }
    /// Sends the shortest isolated message via the official CLI to start the provider's 5-hour countdown (BL-034).
    func triggerCountdown() async throws
}

public extension UsageProvider {
    var supportsSignIn: Bool { false }
    func signIn() async throws {
        throw ProviderError(provider: id, kind: .processFailed, userMessage: "请在终端运行 \(id.loginHint) 登录")
    }
    var supportsCountdownTrigger: Bool { false }
    func triggerCountdown() async throws {
        throw ProviderError(provider: id, kind: .processFailed, userMessage: "\(id.displayName) 暂不支持触发计时")
    }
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
        self.resetState = resetState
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

    /// At or above this the CLIs may be reporting an unused window, or usage too small to show (Claude Code rounds
    /// anything under 1% down to 0%). The reset time tells the two apart, see `resetState`.
    public static let fullQuotaThreshold = 0.999

    /// An unused window's reset time is `now + window` and rolls forward with every query; a started window's is fixed.
    /// Differences up to this long count as rolling (clock skew, slow answers, CLIs that print whole minutes).
    static let rollingResetTolerance: TimeInterval = 5 * 60

    /// The reset rule all three providers share (V-08, R2-22): no reset time, or the 1970 placeholder, means
    /// untouched only when the window is actually full; a plausible date is scheduled; anything else is unknown.
    ///
    /// A full window keeps its date only if it has demonstrably started (BL-032). Otherwise the date is the rolling
    /// `now + window`, whose `4h 59m` countdown would snap back after every refresh (BL-010), so it is untouched.
    /// Must be decided here, at fetch time: later (e.g. on loading a cache) every date looks closer than a full window.
    static func resetState(epoch: Double?, remainingFraction: Double, windowMinutes: Int?, now: Date) -> QuotaResetState {
        let isFull = remainingFraction >= fullQuotaThreshold
        guard let epoch, epoch.isFinite, epoch > Sanitizer.minValidEpochSeconds else {
            return isFull ? .untouched : .unknown
        }
        guard Sanitizer.isValidEpoch(epoch) else { return .unknown }
        let date = Date(timeIntervalSince1970: epoch)
        guard isFull else { return .scheduled(date) }
        return hasStarted(resetDate: date, windowMinutes: windowMinutes, now: now) ? .scheduled(date) : .untouched
    }

    private static func hasStarted(resetDate: Date, windowMinutes: Int?, now: Date) -> Bool {
        guard let windowMinutes, windowMinutes > 0 else { return false }
        let left = resetDate.timeIntervalSince(now)
        return left > 0 && left < Double(windowMinutes) * 60 - rollingResetTolerance
    }

    private static let isoWithFraction = Date.ISO8601FormatStyle().year().month().day()
        .time(includingFractionalSeconds: true).timeZone(separator: .colon)

    /// RFC 3339 / ISO 8601 timestamps with or without fractional seconds, as the CLIs print them.
    static func parseISO8601(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return (try? Date(trimmed, strategy: isoWithFraction)) ?? (try? Date(trimmed, strategy: Date.ISO8601FormatStyle()))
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

    /// `5h` / `5小时` as a whole duration: `15h`, `2.5h`, `25小时`, `5h30m`, `5小时30分`, `v5h`, and `5hz` are not
    /// 5-hour windows (BL-020 / BL-025, INV-5H).
    static func labelMeansFiveHours(_ label: String) -> Bool {
        let lower = label.lowercased()
        for marker in ["5h", "5小时"] {
            var start = lower.startIndex
            while let found = lower.range(of: marker, range: start..<lower.endIndex) {
                let leftOK: Bool
                if found.lowerBound == lower.startIndex {
                    leftOK = true
                } else {
                    let prev = lower[lower.index(before: found.lowerBound)]
                    let isASCIILetter = prev.isASCII && prev.isLetter
                    leftOK = !prev.isNumber && prev != "." && prev != "," && !isASCIILetter
                }
                let rightOK: Bool
                if found.upperBound == lower.endIndex {
                    rightOK = true
                } else {
                    let after = lower[found.upperBound...]
                    let next = after.first!
                    if marker == "5h" {
                        if next.isNumber {
                            rightOK = false
                        } else if next.isASCII && next.isLetter {
                            // Allow `5hr`, `5hrs`, `5hour`, `5hours` followed by a non-alphanumeric boundary.
                            let allowedSuffixes = ["ours", "our", "rs", "r"]
                            rightOK = allowedSuffixes.contains { suffix in
                                guard after.hasPrefix(suffix) else { return false }
                                let tailIdx = after.index(after.startIndex, offsetBy: suffix.count)
                                guard tailIdx < after.endIndex else { return true }
                                let tail = after[tailIdx]
                                return !tail.isNumber && !(tail.isASCII && tail.isLetter)
                            }
                        } else {
                            rightOK = true
                        }
                    } else {
                        // `5小时`: reject `5小时30分` / `5小时半` while keeping `5小时额度` / `5小时 窗口`.
                        rightOK = !next.isNumber && next != "半"
                    }
                }
                if leftOK && rightOK { return true }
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
        var arr = try c.nestedUnkeyedContainer(forKey: .windows)
        var windows: [QuotaWindow] = []
        windows.reserveCapacity(min(arr.count ?? Sanitizer.maxWindowsPerGroup, Sanitizer.maxWindowsPerGroup))
        while !arr.isAtEnd && windows.count < Sanitizer.maxWindowsPerGroup {
            windows.append(try arr.decode(QuotaWindow.self))
        }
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
    /// When the CLI said this login ends. Kept (also in the cache) only to explain a later login failure (BL-033).
    public let loginExpiresAt: Date?

    public init(
        providerID: ProviderID,
        badges: [ProviderBadge] = [],
        groups: [QuotaGroup],
        fetchedAt: Date = Date(),
        loginExpiresAt: Date? = nil
    ) {
        self.providerID = providerID
        self.badges = Array(badges.prefix(6))
        self.groups = Array(groups.prefix(Sanitizer.maxGroupsPerProvider))
        self.fetchedAt = fetchedAt
        self.loginExpiresAt = loginExpiresAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let providerID = try c.decode(ProviderID.self, forKey: .providerID)
        var badges: [ProviderBadge] = []
        if var bArr = try? c.nestedUnkeyedContainer(forKey: .badges) {
            badges.reserveCapacity(min(bArr.count ?? 6, 6))
            while !bArr.isAtEnd && badges.count < 6 {
                badges.append(try bArr.decode(ProviderBadge.self))
            }
        }
        var gArr = try c.nestedUnkeyedContainer(forKey: .groups)
        var groups: [QuotaGroup] = []
        groups.reserveCapacity(min(gArr.count ?? Sanitizer.maxGroupsPerProvider, Sanitizer.maxGroupsPerProvider))
        while !gArr.isAtEnd && groups.count < Sanitizer.maxGroupsPerProvider {
            groups.append(try gArr.decode(QuotaGroup.self))
        }
        let fetchedAt = try c.decode(Date.self, forKey: .fetchedAt)
        // Optional extra: a missing or unreadable value never costs the cached quota.
        let loginExpiresAt = (try? c.decodeIfPresent(Date.self, forKey: .loginExpiresAt)) ?? nil
        self.init(providerID: providerID, badges: badges, groups: groups, fetchedAt: fetchedAt, loginExpiresAt: loginExpiresAt)
    }

    private enum CodingKeys: String, CodingKey {
        case providerID, badges, groups, fetchedAt, loginExpiresAt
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
    /// Why the login ended, when it can be told (only with `.authRequired`, BL-033).
    public let loginEndReason: LoginEndReason?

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
        self.loginEndReason = nil
    }

    /// Rebuilds an existing error with a login end reason. `redactedDetail` comes from that error, so it is already
    /// redacted and must not be redacted again (redaction is not idempotent, RR-SEC-02).
    init(
        provider: ProviderID,
        kind: ProviderErrorKind,
        userMessage: String,
        redactedDetail: String?,
        loginEndReason: LoginEndReason?
    ) {
        self.provider = provider
        self.kind = kind
        self.userMessage = Sanitizer.redactSensitiveInfo(userMessage, maxLength: 200)
        self.diagnosticDetail = redactedDetail
        self.loginEndReason = loginEndReason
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

    /// Output the app cannot read (wrong format, broken JSON, not UTF-8): one plain-language message for every
    /// provider, the technical reason only in `diagnosticDetail` (BL-029). Not for "no quota data" answers, which can
    /// be an account state rather than a CLI update.
    static func unrecognizedOutput(provider: ProviderID, diagnosticDetail: String? = nil) -> ProviderError {
        ProviderError(
            provider: provider,
            kind: .invalidResponse,
            userMessage: "未能识别 \(provider.displayName) 额度输出（\(provider.displayName) 版本可能已更新）",
            diagnosticDetail: diagnosticDetail
        )
    }

    /// Maps a low-level `ProcessRunnerError` to a provider-specific `ProviderError` (shared by CLI providers).
    static func from(_ err: ProcessRunnerError, provider: ProviderID) -> ProviderError {
        switch err {
        case .timeout:
            return ProviderError(provider: provider, kind: .timeout, userMessage: "读取 \(provider.displayName) 额度超时")
        case .cancelled:
            return ProviderError(provider: provider, kind: .cancelled, userMessage: "已取消 \(provider.displayName) 刷新")
        case let .outputLimitExceeded(msg):
            return ProviderError(
                provider: provider,
                kind: .outputLimitExceeded,
                userMessage: "\(provider.displayName) 输出超出安全上限",
                diagnosticDetail: msg
            )
        case let .launchFailed(detail):
            return ProviderError(
                provider: provider,
                kind: .processFailed,
                userMessage: "无法启动 \(provider.cliName) 命令行",
                diagnosticDetail: detail
            )
        }
    }

    /// Single source of truth for classifying raw CLI errors, shared with multi-line log extractors such as
    /// `AntigravityProvider.extractMeaningfulErrorDetail` so extraction and classification stay in sync (BL-031 P2-03).
    static func failureKind(for rawDetail: String) -> ProviderErrorKind {
        let lower = rawDetail.lowercased()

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
            // Codex `account/rateLimits/read` when logged out / signed in with an API key only (BL-026). Kept exact:
            // a bare "authentication required" also appears in `proxy authentication required (HTTP 407)`.
            || lower.contains("account authentication required")
            || lower.contains("chatgpt authentication required")
        {
            return .authRequired
        }

        if lower.contains("timed out")
            || lower.contains("i/o timeout")
            || lower.contains("context deadline exceeded")
            || lower.contains("deadline exceeded")
            || lower.contains("request timeout")
        {
            return .timeout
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
            return .networkFailure
        }

        return .processFailed
    }

    public static func classifyFailure(
        provider: ProviderID,
        rawDetail: String,
        exitCode: Int32? = nil
    ) -> ProviderError {
        let loginHint = provider.loginHint
        switch failureKind(for: rawDetail) {
        case .authRequired:
            return ProviderError(
                provider: provider,
                kind: .authRequired,
                userMessage: "\(provider.displayName) 未登录或会话已过期，请在终端运行 \(loginHint) 重新登录",
                diagnosticDetail: rawDetail
            )
        case .timeout:
            return ProviderError(
                provider: provider,
                kind: .timeout,
                userMessage: "\(provider.displayName) 请求超时，请检查网络后重试",
                diagnosticDetail: rawDetail
            )
        case .networkFailure:
            return ProviderError(
                provider: provider,
                kind: .networkFailure,
                userMessage: "\(provider.displayName) 网络连接失败，请检查网络或代理后重试",
                diagnosticDetail: rawDetail
            )
        default:
            // No service name (the menu adds "Codex：" itself; a lowercase "codex" here showed it twice) and no
            // "请点击重试": the menu row is not clickable, and the widget adds its own retry hint (BL-029).
            let codeSuffix = exitCode.map { "（退出码 \($0)）" } ?? ""
            return ProviderError(
                provider: provider,
                kind: .processFailed,
                userMessage: "命令行执行失败\(codeSuffix)",
                diagnosticDetail: rawDetail
            )
        }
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

    /// Compact bitmask of ASCII characters present in a string (computed in one UTF-8 byte pass).
    private struct ScanBits: OptionSet {
        let rawValue: UInt16
        static let colon       = ScanBits(rawValue: 1 << 0)
        static let equals      = ScanBits(rawValue: 1 << 1)
        static let doubleQuote = ScanBits(rawValue: 1 << 2)
        static let singleQuote = ScanBits(rawValue: 1 << 3)
        static let backslash   = ScanBits(rawValue: 1 << 4)
        static let openBracket = ScanBits(rawValue: 1 << 5)
        static let question    = ScanBits(rawValue: 1 << 6)
        static let amp         = ScanBits(rawValue: 1 << 7)
        static let at          = ScanBits(rawValue: 1 << 8)
        static let dot         = ScanBits(rawValue: 1 << 9)
        static let slash       = ScanBits(rawValue: 1 << 10)
        static let dash        = ScanBits(rawValue: 1 << 11)
        static let keySep: ScanBits = [.colon, .equals]

        static func scan(_ utf8: String.UTF8View) -> (bits: ScanBits, isPureASCII: Bool) {
            var bits: ScanBits = []
            var ascii = true
            for b in utf8 {
                if b >= 0x80 { ascii = false; continue }
                switch b {
                case 0x3A: bits.insert(.colon)
                case 0x3D: bits.insert(.equals)
                case 0x22: bits.insert(.doubleQuote)
                case 0x27: bits.insert(.singleQuote)
                case 0x5C: bits.insert(.backslash)
                case 0x5B: bits.insert(.openBracket)
                case 0x3F: bits.insert(.question)
                case 0x26: bits.insert(.amp)
                case 0x40: bits.insert(.at)
                case 0x2E: bits.insert(.dot)
                case 0x2F: bits.insert(.slash)
                case 0x2D: bits.insert(.dash)
                default: break
                }
            }
            return (bits, ascii)
        }
    }

    /// Exact necessary-condition group for a redaction regex (BL-025).
    private enum RedactionGate {
        case auth(ScanBits), responseDigest, bearer, basic
        case cookie(ScanBits), apiKeyHeader(ScanBits)
        case literal(String, caseInsensitive: Bool, ScanBits)
        case secretKey(ScanBits, anyOf: ScanBits = []), genericKey
        case proxyURL, email
    }

    private static let redactionRules: [(NSRegularExpression, String, RedactionGate)] = {
        let allKeys = "(?:" + keyPrefix + ")(?:" + namedSecretKeys + "|" + genericSecretKeys + ")"
        let bareAll = bareKeyStart + "(?:" + namedSecretKeys + "|" + genericSecretKeys + ")"
        let bareNamed = bareKeyStart + "(?:" + namedSecretKeys + ")"
        let bareGeneric = bareKeyStart + "(?:" + genericSecretKeys + ")"
        let specs: [(String, String, RedactionGate)] = [
            // Go http.Header bracketed format: map[Authorization:[Bearer <tok>]] / Proxy-Authorization:[Basic <b64>] (V-02)
            (#"(?i)((?:authorization|proxy-authorization)\s*[:=]\s*\[(?:[A-Za-z0-9._\-]+\s+)?)[^\]\s,;\"']{6,}"#, "$1[REDACTED]", .auth(.openBracket)),
            // Double-quoted Authorization / Proxy-Authorization (key quotes optional to align with Cookie/x-api-key, PC-01)
            (#"(?i)((?<!\\)\"?(?:authorization|proxy-authorization)\"?\s*[:=]\s*(?<!\\)\")(?:\\.|[^\"\\])+(\"?)"#, "$1[REDACTED]$2", .auth(.doubleQuote)),
            // Nested escaped double-quoted \"Authorization\":\"...\" (whole closing \" optional to prevent tail leak, V-02).
            // All 4 nested clusters tokenize \\\\ (escaped backslash) and \\\" (escaped quote inside the value) first,
            // so an inner quote never acts as the closing \" and leaks the tail (F-02).
            (#"(?i)(\\\"(?:authorization|proxy-authorization)\\\"\s*[:=]\s*\\\")(?:\\\\\\\\|\\\\\\\"|\\\\|\\(?!\")|[^\"\\])+(\\\")?"#, "$1[REDACTED]$2", .auth([.backslash, .doubleQuote])),
            // Single-quoted Authorization / Proxy-Authorization (key quotes optional, V-02, PC-01)
            (#"(?i)('?(?:authorization|proxy-authorization)'?\s*[:=]\s*')(?:\\.|[^'\\])+('?)"#, "$1[REDACTED]$2", .auth(.singleQuote)),
            // Unquoted Authorization / Proxy-Authorization headers (exclude [ ] so Go bracketed headers aren't corrupted, R3-04, V-02)
            (#"(?i)((?:authorization|proxy-authorization)\s*[:=]\s*(?:[A-Za-z0-9._\-]+\s+)?)[^\s,;\"'\[\]]{6,}"#, "$1[REDACTED]", .auth([])),
            // HTTP Digest response hex digest (R4-08)
            (#"(?i)(\bresponse\s*=\s*\\?\"?)[0-9a-fA-F]{16,}(\\?\"?)"#, "$1[REDACTED]$2", .responseDigest),
            (#"(?i)(bearer\s+)[A-Za-z0-9._\-+/=]{8,}"#, "$1[REDACTED]", .bearer),
            (#"(?i)(basic\s+)[A-Za-z0-9+/=]{8,}"#, "$1[REDACTED]", .basic),
            // Double-quoted Cookie / Set-Cookie (allows \u0026 and \/ escapes, V-02)
            (#"(?i)((?<!\\)\"?(?:set-)?cookie\"?\s*[:=]\s*(?<!\\)\")(?:\\.|[^\"\\])+(\"?)"#, "$1[REDACTED]$2", .cookie(.doubleQuote)),
            // Nested escaped Cookie / Set-Cookie (R4-08, V-02)
            (#"(?i)(\\\"(?:set-)?cookie\\\"\s*[:=]\s*\\\")(?:\\\\\\\\|\\\\\\\"|\\\\|\\(?!\")|[^\"\\])+(\\\")?"#, "$1[REDACTED]$2", .cookie([.backslash, .doubleQuote])),
            // Single-quoted Cookie / Set-Cookie (key quotes optional, V-02, PC-01)
            (#"(?i)('?(?:set-)?cookie'?\s*[:=]\s*')(?:\\.|[^'\\])+('?)"#, "$1[REDACTED]$2", .cookie(.singleQuote)),
            // Bounded unquoted Cookie / Set-Cookie rule that does NOT swallow trailing diagnostic tokens (R3-04)
            (#"(?i)((?:set-)?cookie\s*[:=]\s*)[^\s,;\"']+(?:\s*;\s*[A-Za-z0-9._\-]+=[^\s,;\"']*)*"#, "$1[REDACTED]", .cookie([])),
            // Double-quoted API key headers (allows JSON escapes like \/ and \u0026, RSEC-01)
            (#"(?i)((?<!\\)\"?(?:x-api-key|x-goog-api-key|api-key)\"?\s*[:=]\s*(?<!\\)\")(?:\\.|[^\"\\])+(\"?)"#, "$1[REDACTED]$2", .apiKeyHeader(.doubleQuote)),
            // Nested escaped double-quoted \"x-api-key\":\"...\" (whole closing \" optional, RSEC-01)
            (#"(?i)(\\\"(?:x-api-key|x-goog-api-key|api-key)\\\"\s*[:=]\s*\\\")(?:\\\\\\\\|\\\\\\\"|\\\\|\\(?!\")|[^\"\\])+(\\\")?"#, "$1[REDACTED]$2", .apiKeyHeader([.backslash, .doubleQuote])),
            // Single-quoted API key headers (V-02)
            (#"(?i)('?(?:x-api-key|x-goog-api-key|api-key)'?\s*[:=]\s*')(?:\\.|[^'\\])+('?)"#, "$1[REDACTED]$2", .apiKeyHeader(.singleQuote)),
            // Unquoted API key headers (R3-04, R4-08)
            (#"(?i)(\\?\"?(?:x-api-key|x-goog-api-key|api-key)\\?\"?\s*[:=]\s*\\?\"?)[^\s,;\"'\\]{6,}"#, "$1[REDACTED]", .apiKeyHeader([])),
            // Google OAuth2 access & refresh tokens
            (#"ya29\.[A-Za-z0-9._\-]{12,}"#, "[REDACTED_OAUTH]", .literal("ya29.", caseInsensitive: false, .dot)),
            (#"1//[0-9A-Za-z_\-]{16,}"#, "[REDACTED_REFRESH]", .literal("1//", caseInsensitive: false, .slash)),
            // OpenAI / Google API keys / full & truncated 2-segment JWTs (R3-04)
            (#"(?i)sk-[A-Za-z0-9_\-]{12,}"#, "[REDACTED_KEY]", .literal("sk-", caseInsensitive: true, .dash)),
            (#"AIza[0-9A-Za-z_\-]{20,}"#, "[REDACTED_KEY]", .literal("AIza", caseInsensitive: false, [])),
            (#"eyJ[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}(?:\.[A-Za-z0-9_\-]{6,})?"#, "[REDACTED_JWT]", .literal("eyJ", caseInsensitive: false, .dot)),
            // Double-quoted JSON/logfmt sensitive keys (allows \/ and \u0026 escapes, `:` or `=`, V-02, PC-01)
            (#"(?i)((?<!\\)\""# + allKeys + #"\"\s*[:=]\s*\")(?:\\.|[^\"\\])+(\"?)"#, "$1[REDACTED]$2", .secretKey(.doubleQuote)),
            // Nested escaped JSON sensitive keys (whole closing \" optional, `:` or `=`, R3-04, R4-08, V-02, PC-01)
            (#"(?i)(\\\""# + allKeys + #"\\\"\s*[:=]\s*\\\")(?:\\\\\\\\|\\\\\\\"|\\\\|\\(?!\")|[^\"\\])+(\\\")?"#, "$1[REDACTED]$2", .secretKey([.backslash, .doubleQuote])),
            // Single-quoted JSON/dict sensitive keys (`:` or `=`, V-02, PC-01)
            (#"(?i)('"# + allKeys + #"'\s*[:=]\s*')(?:\\.|[^'\\])+('?)"#, "$1[REDACTED]$2", .secretKey(.singleQuote)),
            // Query parameters (expanded token/secret names, R4-08; also matches Go JSON-escaped `\u0026`, BL-025).
            (#"(?i)((?:[?&]|\\u0026)(?:key|"# + allKeys + #")=)(?:\\(?!u0026|\")|[^&\s\"'\\])+"#, "$1[REDACTED]", .secretKey(.equals, anyOf: [.question, .amp, .backslash])),
            // Rust Debug of an `Option<String>`: `refresh_token: Some("…")` (named keys only, BL-026).
            (#"(?i)("# + bareNamed + #"\s*[:=]\s*Some\(\s*\")(?:\\.|[^\"\\])+(\"?)"#, "$1[REDACTED]$2", .secretKey(.doubleQuote)),
            // Double-quoted bare named key="value" pairs (slog/logfmt/Rust Debug with spaces or punctuation, PC-01).
            // Scoped to `bareNamed` only so generic `token="expired"` diagnostics stay untouched.
            (#"(?i)("# + bareNamed + #"\s*[:=]\s*(?<!\\)\")(?:\\.|[^\"\\])+(\"?)"#, "$1[REDACTED]$2", .secretKey(.doubleQuote)),
            // Double-quoted bare generic token="..." / secret="..." requiring >=12 non-numeric content chars so values
            // with spaces/commas/escapes are redacted while `token="expired"` and `""` stay intact (PA-06).
            (#"(?i)("# + bareGeneric + #"\s*[:=]\s*(?<!\\)\")(?![0-9]+\")(?:\\.|[^\"\\]){12,}(\"?)"#, "$1[REDACTED]$2", .secretKey(.doubleQuote)),
            // Single-quoted bare key='value' pairs (V-02)
            (#"(?i)("# + bareAll + #"\s*[:=]\s*')(?:\\.|[^'\\])+('?)"#, "$1[REDACTED]$2", .secretKey(.singleQuote)),
            // Bare sensitive key=value / key: value pairs in CLI/HTTP logs (R4-08). Explicit names mask values >= 6 chars;
            // the generic `token` / `secret` need >= 12 chars and skip pure numbers (`input_token: 123456789012`).
            (#"(?i)("# + bareNamed + #"\s*[:=]\s*\\?\"?)[^\s,&;\"'\\]{6,}"#, "$1[REDACTED]", .secretKey([])),
            (#"(?i)("# + bareGeneric + #"\s*[:=]\s*\\?\"?)(?![0-9]+(?:[\s,&;\"'\\]|$))[^\s,&;\"'\\]{12,}"#, "$1[REDACTED]", .genericKey),
            // HTTP(S) & SOCKS (4/4a/5/5h) proxy URLs with credentials (R3-04, R4-08)
            (#"(?i)((?:https?|socks(?:4a?|5h?))://)[^\s/]+@"#, "$1[REDACTED]@", .proxyURL),
            // Emails. Bounded parts (RFC 5321: local <= 64, domain <= 253) keep the scan linear on long runs of
            // letters/digits (S-EMAIL); no lookbehind, so an over-long local part is still masked up to its last 64 chars.
            (#"[A-Za-z0-9._%+\-]{1,64}@[A-Za-z0-9.\-]{1,253}\.[A-Za-z]{2,63}"#, "[REDACTED_EMAIL]", .email)
        ]
        return specs.compactMap { pattern, template, gate in
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
            return (regex, template, gate)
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
        // Fast path: pure ASCII without ESC avoids ANSI regexes and Unicode grapheme iteration completely (BL-025).
        // By UAX #29, printable ASCII (0x20...0x7E) never merges into adjacent clusters, so one UTF-8 pass is exact
        // and already a fixed point.
        let utf8 = input.utf8
        var allASCII = true
        var isAlreadyClean = utf8.count <= maxLength
        var prevSpace = true
        var lastByte: UInt8 = 0
        for b in utf8 {
            if b >= 0x80 || b == 0x1B {
                allASCII = false
                break
            }
            if isAlreadyClean {
                if b < 0x20 || b == 0x7F {
                    isAlreadyClean = false
                } else if b == 0x20 {
                    if prevSpace { isAlreadyClean = false }
                    prevSpace = true
                } else {
                    prevSpace = false
                }
                lastByte = b
            }
        }
        if allASCII {
            if isAlreadyClean && lastByte != 0x20 { return input }
            var out: [UInt8] = []
            out.reserveCapacity(min(utf8.count, maxLength))
            var lastWasSpace = true
            for b in utf8 {
                if out.count >= maxLength { break }
                if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                    if !lastWasSpace {
                        out.append(0x20)
                        lastWasSpace = true
                    }
                } else if b >= 0x21 && b <= 0x7E {
                    out.append(b)
                    lastWasSpace = false
                }
            }
            if out.last == 0x20 { out.removeLast() }
            return String(decoding: out, as: UTF8.self)
        }

        // General Unicode path: one pass can glue a combining mark, ZWJ or Prepend mark (e.g. U+0600) onto an
        // adjacent space (`a \u{7F}\u{301}` or `%\u{0600}\n`), so repeat until fixed point whenever any non-ASCII
        // character co-occurs with a space or deleted control.
        var (current, isFixedPoint) = sanitizePass(stripANSI(input), maxLength: maxLength)
        while !isFixedPoint {
            let (next, nextFixed) = sanitizePass(current, maxLength: maxLength)
            if next == current { return current }
            current = next
            isFixedPoint = nextFixed
        }
        return current
    }

    private static func sanitizePass(_ withoutANSI: String, maxLength: Int) -> (String, Bool) {
        var cleaned = ""
        cleaned.reserveCapacity(min(withoutANSI.utf8.count, maxLength))
        var count = 0
        var lastWasSpace = true // skips leading whitespace so maxLength isn't wasted (R2-05)
        var sawNonASCII = false
        var sawSpaceOrControl = false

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
                } else if v > 0x7E {
                    sawNonASCII = true
                }
            }

            if isForbiddenControl {
                sawSpaceOrControl = true
                continue
            }
            if isWhitespaceCluster {
                sawSpaceOrControl = true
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
        return (cleaned, !(sawNonASCII && sawSpaceOrControl))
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
        // Fast path: pure printable ASCII + tab/LF/CR has zero controls, BiDi, or default-ignorable scalars (BL-025).
        var allSafeASCII = true
        for b in text.utf8 {
            if !((b >= 0x20 && b <= 0x7E) || b == 0x09 || b == 0x0A || b == 0x0D) {
                allSafeASCII = false
                break
            }
        }
        if allSafeASCII { return text }

        let scalars = text.unicodeScalars
        var out = String.UnicodeScalarView()
        out.reserveCapacity(scalars.count)
        var previousIsASCII = true
        var idx = scalars.startIndex
        while idx < scalars.endIndex {
            let scalar = scalars[idx]
            let nextIdx = scalars.index(after: idx)
            let v = scalar.value
            // Keycap emoji (`1️⃣`): digit/#/* + VS16 + U+20E3. The selector follows ASCII but builds an emoji here.
            if v == 0xFE0F, nextIdx < scalars.endIndex, scalars[nextIdx].value == 0x20E3 {
                out.append(scalar)
                idx = nextIdx
                continue
            }
            let isControl = (v < 0x20 && v != 0x09 && v != 0x0A && v != 0x0D) || v == 0x7F || (0x80...0x9F).contains(v)
            let isBiDi = (0x202A...0x202E).contains(v) || (0x2066...0x2069).contains(v) || v == 0x200E || v == 0x200F || v == 0x061C
            let buildsEmoji = v == 0x200D || (0xFE00...0xFE0F).contains(v) || (0xE0020...0xE007F).contains(v)
            if isControl || isBiDi {
                idx = nextIdx
                continue
            }
            if scalar.properties.isDefaultIgnorableCodePoint && (!buildsEmoji || previousIsASCII) {
                idx = nextIdx
                continue
            }
            out.append(scalar)
            previousIsASCII = scalar.isASCII
            idx = nextIdx
        }
        return String(out)
    }

    public static func redactSensitiveInfo(_ input: String, maxLength: Int = 280) -> String {
        var text = removingInvisibleScalars(stripANSI(input))
        // `text.count <= text.utf8.count` always holds, so check O(1) UTF-8 byte length before walking graphemes.
        if text.utf8.count > maxRedactionInputLength {
            let isPureASCII = text.utf8.allSatisfy { $0 < 0x80 }
            if isPureASCII {
                // Pure ASCII: 1 UTF-8 byte == 1 Character, so slicing at `maxRedactionInputLength` is O(1).
                let utf8 = text.utf8
                let cutIdx = utf8.index(utf8.startIndex, offsetBy: maxRedactionInputLength)
                var breakIdx = cutIdx
                var foundBreak = false
                while breakIdx > utf8.startIndex {
                    let prev = utf8.index(before: breakIdx)
                    let b = utf8[prev]
                    if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                        breakIdx = prev
                        foundBreak = true
                        break
                    }
                    breakIdx = prev
                }
                guard foundBreak else { return omittedUnbrokenOutput }
                text = String(text[..<breakIdx])
            } else if let cutIdx = text.index(text.startIndex, offsetBy: maxRedactionInputLength, limitedBy: text.endIndex),
                      cutIdx < text.endIndex
            {
                text = String(text[..<cutIdx])
                guard let lastBreak = text.lastIndex(where: isRedactionBreak) else { return omittedUnbrokenOutput }
                text = String(text[..<lastBreak])
            }
        }
        // Trim leading/trailing ASCII whitespace before regexes: none of the rules depend on outer whitespace,
        // and whitespace-padded 64KB inputs collapse immediately here (BL-025).
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        text = trimmed

        // Case-insensitive home path redaction for APFS (R2-07).
        let home = NSHomeDirectory()
        if !home.isEmpty && text.range(of: home, options: .caseInsensitive) != nil {
            text = text.replacingOccurrences(of: home, with: "~", options: .caseInsensitive)
        }

        // Single UTF-8 punctuation scan + single NSMutableString bridge (BL-025).
        let (bits, _) = ScanBits.scan(text.utf8)
        let mutable = NSMutableString(string: text)
        let hasKeySep = !bits.isDisjoint(with: .keySep)

        @inline(__always) func hasCI(_ needle: String) -> Bool {
            mutable.range(of: needle, options: .caseInsensitive).location != NSNotFound
        }
        @inline(__always) func hasCS(_ needle: String) -> Bool {
            mutable.range(of: needle).location != NSNotFound
        }

        if bits.contains(.slash), let userDirRegex, hasCI("/users/") {
            userDirRegex.replaceMatches(in: mutable, range: NSRange(location: 0, length: mutable.length), withTemplate: "/Users/[USER]")
        }

        var checkedAuth: Bool?, checkedCookie: Bool?, checkedApiKeyDash: Bool?
        var checkedSecretKey: Bool?, checkedGenericKey: Bool?

        func hasAuth() -> Bool {
            if let v = checkedAuth { return v }
            let v = hasKeySep && hasCI("authorization"); checkedAuth = v; return v
        }
        func hasCookie() -> Bool {
            if let v = checkedCookie { return v }
            let v = hasKeySep && hasCI("cookie"); checkedCookie = v; return v
        }
        func hasApiKeyDash() -> Bool {
            if let v = checkedApiKeyDash { return v }
            let v = hasKeySep && bits.contains(.dash) && hasCI("api-key"); checkedApiKeyDash = v; return v
        }
        func hasGenericKey() -> Bool {
            if let v = checkedGenericKey { return v }
            let v = hasKeySep && (hasCI("token") || hasCI("secret")); checkedGenericKey = v; return v
        }
        func hasSecretKey() -> Bool {
            if let v = checkedSecretKey { return v }
            let v = hasKeySep && (hasGenericKey() || hasCI("key") || hasCI("password")); checkedSecretKey = v; return v
        }

        for (regex, template, gate) in redactionRules {
            let shouldRun: Bool
            switch gate {
            case let .auth(req): shouldRun = bits.isSuperset(of: req) && hasAuth()
            case .responseDigest: shouldRun = bits.contains(.equals) && hasCI("response")
            case .bearer: shouldRun = hasCI("bearer")
            case .basic: shouldRun = hasCI("basic")
            case let .cookie(req): shouldRun = bits.isSuperset(of: req) && hasCookie()
            case let .apiKeyHeader(req): shouldRun = bits.isSuperset(of: req) && hasApiKeyDash()
            case let .literal(lit, ci, req): shouldRun = bits.isSuperset(of: req) && (ci ? hasCI(lit) : hasCS(lit))
            case let .secretKey(req, anyOf):
                shouldRun = bits.isSuperset(of: req) && (anyOf.isEmpty || !bits.isDisjoint(with: anyOf)) && hasSecretKey()
            case .genericKey: shouldRun = hasGenericKey()
            case .proxyURL: shouldRun = bits.isSuperset(of: [.at, .colon, .slash]) && hasCS("://")
            case .email: shouldRun = bits.isSuperset(of: [.at, .dot])
            }
            if shouldRun {
                regex.replaceMatches(in: mutable, range: NSRange(location: 0, length: mutable.length), withTemplate: template)
            }
        }
        return sanitizeText(mutable as String, maxLength: maxLength)
    }
}

// MARK: - Formatting Helpers (Overflow & NaN Safe)

public enum QuotaFormatter {
    private static let maxSafeIntervalSeconds: Double = 365.0 * 100.0 * 86_400.0

    /// Whole seconds of `raw`, truncated by default; `.up` for countdowns that must never show a sooner time.
    private static func safeDeltaSeconds(_ raw: TimeInterval) -> Int? {
        guard raw.isFinite else { return nil }
        let clamped = min(max(raw, -maxSafeIntervalSeconds), maxSafeIntervalSeconds)
        return Int(clamped.rounded(.towardZero))
    }

    public static func formatCountdown(for state: QuotaResetState, now: Date = Date()) -> String {
        switch state {
        case .untouched:
            return "满额"
        case .unknown:
            return "重置时间未知"
        case let .scheduled(date):
            let rawDelta = date.timeIntervalSince(now)
            guard Sanitizer.isValidEpoch(date.timeIntervalSince1970),
                  let delta = safeDeltaSeconds(rawDelta)
            else {
                return "重置时间未知"
            }
            if rawDelta <= 0 {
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
            let rawDelta = date.timeIntervalSince(now)
            guard Sanitizer.isValidEpoch(date.timeIntervalSince1970),
                  let delta = safeDeltaSeconds(rawDelta)
            else {
                return "--"
            }
            if rawDelta <= 0 {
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

    /// BL-024: countdown for the tightest spots (menu bar strip, mini card): exactly the main tile's text with the
    /// space dropped (`45m`, `2h28m`, `3d15h`), so both always show the same number. It replaced BL-019's one-unit,
    /// rounded-up form (`2h28m` showed as `3h`, up to an hour off). Returns nil when there is no countdown to show.
    public static func formatCompactCountdown(for state: QuotaResetState, now: Date = Date()) -> String? {
        guard case let .scheduled(date) = state,
              Sanitizer.isValidEpoch(date.timeIntervalSince1970),
              safeDeltaSeconds(date.timeIntervalSince(now)) != nil
        else {
            return nil
        }
        return formatShortCountdown(for: state, now: now).replacingOccurrences(of: " ", with: "")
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
