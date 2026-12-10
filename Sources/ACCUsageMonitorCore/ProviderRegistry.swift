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
