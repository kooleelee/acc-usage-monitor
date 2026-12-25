import Foundation

// MARK: - One-Click Sign-In & Why a Login Ended (BL-033)

/// Why a login that used to work no longer does. Inferred only from the end date the CLI itself reported.
public enum LoginEndReason: Equatable, Sendable {
    /// The login reached its fixed end date. Using or renewing it never extends that date.
    case timeLimit
    /// The login stopped working well before the end date the CLI had reported.
    case endedEarly(expectedEnd: Date)

    /// The CLI reports the latest possible end; a login may really end up to 3 days before it.
    static let endDateUncertainty: TimeInterval = 3 * 24 * 3600

    /// nil when no end date is known: the reason is then left open instead of guessed.
    static func infer(expectedEnd: Date?, now: Date) -> LoginEndReason? {
        guard let expectedEnd, Sanitizer.isValidEpoch(expectedEnd.timeIntervalSince1970) else { return nil }
        return now >= expectedEnd.addingTimeInterval(-endDateUncertainty) ? .timeLimit : .endedEarly(expectedEnd: expectedEnd)
    }

    /// Fixed word for the system log.
    var logLabel: String {
        switch self {
        case .timeLimit: return "time-limit"
        case .endedEarly: return "ended-early"
        }
    }
}

/// Progress of a sign-in started from the app. No entry means none is running and the last one did not fail.
public enum SignInPhase: Equatable, Sendable {
    /// The browser page is open and the CLI is waiting for the user to finish there.
    case waiting
    case failed(ProviderError)

    public var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }
}

public extension ProviderError {
    /// What happened to the login, without telling the user to open a terminal.
    var loginStateTitle: String {
        switch loginEndReason {
        case .timeLimit: return "\(provider.displayName) 登录期限已到"
        case .endedEarly: return "\(provider.displayName) 登录提前失效"
        case nil: return "\(provider.displayName) 未登录或登录已失效"
        }
    }

    func loginEndExplanation(timeZone: TimeZone = .current) -> String? {
        switch loginEndReason {
        case .timeLimit:
            return "原因：每次登录都有固定期限，到期后需要重新登录"
        case let .endedEarly(expectedEnd):
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            let parts = calendar.dateComponents([.month, .day], from: expectedEnd)
            return "原因：本应到 \(parts.month ?? 0)月\(parts.day ?? 0)日 前后才到期。可能是多个 \(provider.menuBarPrefix) 程序同时续期互相顶掉，或在别处退出了登录"
        case nil:
            return nil
        }
    }

    /// Tooltip of everything that signs in when clicked: what happened, why, and what a click does now.
    func signInHelp(phase: SignInPhase?, timeZone: TimeZone = .current) -> String {
        var lines = [loginStateTitle]
        if let explanation = loginEndExplanation(timeZone: timeZone) { lines.append(explanation) }
        switch phase {
        case nil:
            lines.append("点击打开浏览器登录")
        case .waiting:
            lines.append("正在等待你在浏览器里完成登录；点击可重新打开登录页")
        case let .failed(error):
            lines.append("\(error.userMessage)；可再点一次登录，或在终端运行 \(provider.loginHint)")
        }
        return lines.joined(separator: "\n")
    }

    /// Adds why the login ended, unless this is not a login problem or the reason is already known.
    internal func addingLoginEndReason(_ reason: LoginEndReason?) -> ProviderError {
        guard kind == .authRequired, loginEndReason == nil, let reason else { return self }
        let what = reason == .timeLimit ? "登录期限已到" : "登录提前失效"
        return ProviderError(
            provider: provider,
            kind: kind,
            userMessage: "\(provider.displayName) \(what)，请在终端运行 \(provider.loginHint) 重新登录",
            redactedDetail: diagnosticDetail,
            loginEndReason: reason
        )
    }
}
