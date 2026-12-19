import Foundation
import ACCUsageMonitorCore

/// Headless CLI verification entry (`--probe`) with sanitized terminal output
/// and accurate non-zero exit code when any provider fails (F-20).
enum ProbeCommand {
    static func runAndExit(arguments: [String] = CommandLine.arguments) -> Never {
        let options = ProbeOptions(arguments: arguments)
        let exitCodeBox = ExitCodeBox()
        let semaphore = DispatchSemaphore(value: 0)

        Task.detached {
            let allProviders = ProviderRegistry.makeDefaultProviders()
            let probeDefaults = AppPreferences.probeDefaults()
            let legacyValues = probeDefaults.bool(forKey: AppPreferences.Keys.legacyPreferencesMigrated)
                ? nil
                : UserDefaults.standard.persistentDomain(forName: AppIdentity.legacyBundleIdentifier)
            let enabledIDs = AppPreferences.loadPersistedEnabledProviders(
                defaults: probeDefaults,
                legacyValues: legacyValues,
                fallback: { AppPreferences.installedProvidersDefault() }
            )
            let activeProviders = allProviders.filter { enabledIDs.contains($0.id) }

            // Each provider's own wall time, so a slowdown shows up in acceptance runs (BL-028).
            var results: [(ProviderID, Result<ProviderSnapshot, Error>, Duration)] = []
            await withTaskGroup(of: (ProviderID, Result<ProviderSnapshot, Error>, Duration).self) { group in
                for provider in activeProviders {
                    group.addTask {
                        let clock = ContinuousClock()
                        let start = clock.now
                        do {
                            let snapshot = try await provider.fetch()
                            return (provider.id, .success(snapshot), clock.now - start)
                        } catch {
                            return (provider.id, .failure(error), clock.now - start)
                        }
                    }
                }
                for await pair in group {
                    results.append(pair)
                }
            }

            if activeProviders.isEmpty {
                if options.requireAtLeastOneProvider {
                    print("[WARN] \(UsageStore.noServiceSelectedText)，真实额度读取未验证（请先在应用菜单「监控服务」中至少勾选一项）")
                } else {
                    print("[INFO] \(UsageStore.noServiceSelectedText)（可在应用菜单「监控服务」中勾选）")
                }
                exitCodeBox.set(options.exitCode(activeCount: 0, succeededCount: 0, failedCount: 0))
                semaphore.signal()
                return
            }

            // Print in deterministic provider order.
            var succeededCount = 0
            var failedCount = 0
            for provider in allProviders {
                guard enabledIDs.contains(provider.id) else {
                    print("[\(provider.id.displayName) SKIPPED] 已在设置中停用（未发送请求）")
                    continue
                }
                guard let match = results.first(where: { $0.0 == provider.id }) else { continue }
                let elapsed = formatElapsed(match.2)
                switch match.1 {
                case let .success(snap):
                    succeededCount += 1
                    let badgeStr = snap.badges.map(\.text).joined(separator: " ")
                    let suffix = badgeStr.isEmpty ? "" : " (\(Sanitizer.sanitizeText(badgeStr, maxLength: 64)))"
                    print("[\(provider.id.displayName) OK]\(suffix) 耗时 \(elapsed)")
                    for group in snap.groups {
                        let cleanGroup = Sanitizer.sanitizeText(group.title, maxLength: 64)
                        for w in group.windows {
                            let cleanLabel = Sanitizer.sanitizeText(w.label, maxLength: 48)
                            let countdown = QuotaFormatter.formatCountdown(for: w.resetState)
                            print("  \(cleanGroup) | \(cleanLabel): 剩余 \(w.remainingPercent)% (\(countdown))")
                        }
                    }
                case let .failure(err):
                    failedCount += 1
                    let cleanErr = Sanitizer.redactSensitiveInfo(err.localizedDescription, maxLength: 240)
                    if let providerErr = err as? ProviderError,
                       let detail = providerErr.diagnosticDetail,
                       !detail.isEmpty
                    {
                        print("[\(provider.id.displayName) ERR] 耗时 \(elapsed) \(cleanErr) | \(detail)")
                    } else {
                        print("[\(provider.id.displayName) ERR] 耗时 \(elapsed) \(cleanErr)")
                    }
                }
            }

            exitCodeBox.set(
                options.exitCode(
                    activeCount: activeProviders.count,
                    succeededCount: succeededCount,
                    failedCount: failedCount
                )
            )
            semaphore.signal()
        }

        semaphore.wait()
        exit(exitCodeBox.get())
    }

    private static func formatElapsed(_ duration: Duration) -> String {
        let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        return String(format: "%.1f 秒", seconds)
    }
}

private final class ExitCodeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var code: Int32 = 1
    func set(_ value: Int32) {
        lock.lock()
        code = value
        lock.unlock()
    }
    func get() -> Int32 {
        lock.lock()
        let v = code
        lock.unlock()
        return v
    }
}
