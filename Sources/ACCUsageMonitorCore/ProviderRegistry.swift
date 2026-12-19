import Foundation

/// V-08：内置数据源的唯一登记处。应用与 `--probe` 都从这里取同一份、同一顺序的服务列表；
/// 新增一个数据源时只需在 `ProviderID` 与这里各加一处。
public enum ProviderRegistry {
    public static func makeDefaultProviders() -> [any UsageProvider] {
        [
            CodexProvider(),
            ClaudeCodeProvider(),
            AntigravityProvider(),
        ]
    }
}

/// Pure CLI options and exit-code policy for `--probe`, shared with unit tests (BL-031 P2-01).
public struct ProbeOptions: Equatable, Sendable {
    public static let requireProviderFlag = "--require-provider"
    public static let noVerifiedProviderExitCode: Int32 = 2

    public let requireAtLeastOneProvider: Bool

    public init(arguments: [String]) {
        self.requireAtLeastOneProvider = arguments.contains(Self.requireProviderFlag)
    }

    public init(requireAtLeastOneProvider: Bool) {
        self.requireAtLeastOneProvider = requireAtLeastOneProvider
    }

    /// Exit codes:
    /// - `0`: all active providers succeeded (or 0 active providers in ordinary `--probe` mode).
    /// - `1`: at least one active provider failed.
    /// - `2`: `--require-provider` was set and no real provider quota was verified.
    public func exitCode(activeCount: Int, succeededCount: Int, failedCount: Int) -> Int32 {
        if failedCount > 0 { return 1 }
        if requireAtLeastOneProvider && (activeCount == 0 || succeededCount == 0) {
            return Self.noVerifiedProviderExitCode
        }
        return 0
    }
}
