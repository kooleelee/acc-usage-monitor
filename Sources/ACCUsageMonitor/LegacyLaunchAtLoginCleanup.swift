import Foundation
import Darwin
import os
import ACCUsageMonitorCore

/// F-03: v1.1.0 offered "开机自启" (SMAppService for team-signed builds, a `~/Library/LaunchAgents/<bundleID>.plist`
/// with `RunAtLoad` for ad-hoc builds). The option was removed in v1.2.0, so users who enabled it could no longer
/// turn it off from the app. This one-time, idempotent migration removes that leftover LaunchAgent.
///
/// An SMAppService registration belongs to the old app ID (BL-021), which `SMAppService.mainApp` of this renamed app
/// cannot see, so only the LaunchAgent plist is handled here.
///
/// Guardrails: never calls `launchctl bootout/remove/disable` (would kill this process or leave a persistent
/// override); only unlinks via a pinned `O_DIRECTORY | O_NOFOLLOW` dir fd after verifying owner, type, size
/// and that the plist is the one v1.1.0 wrote (`AppIdentity.isLegacyLaunchAgent`); keeps compatibility with the
/// standard 0755 LaunchAgents dir.
enum LegacyLaunchAtLoginCleanup {
    private static let doneKey = AppPreferences.Keys.legacyLaunchAtLoginCleaned
    private static let maxPlistBytes: Int64 = 16_384
    private static let logger = Logger(subsystem: Sanitizer.validatedBundleIdentifier(), category: "LaunchAtLoginCleanup")

    static func runOnce() {
        guard !UserDefaults.standard.bool(forKey: doneKey) else { return }
        DispatchQueue.global(qos: .utility).async {
            // v1.1.0 registered the LaunchAgent under the pre-rename app ID (BL-021).
            removeLegacyLaunchAgent(label: AppIdentity.legacyBundleIdentifier)
            UserDefaults.standard.set(true, forKey: doneKey)
        }
    }

    private static func removeLegacyLaunchAgent(label: String) {
        let dirPath = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true).path
        let dirFD = Darwin.open(dirPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dirFD >= 0 else { return }
        defer { Darwin.close(dirFD) }

        var dirStat = stat()
        guard fstat(dirFD, &dirStat) == 0,
              (dirStat.st_mode & S_IFMT) == S_IFDIR,
              dirStat.st_uid == getuid(),
              (dirStat.st_mode & (S_IWGRP | S_IWOTH)) == 0
        else { return }

        let fileName = "\(label).plist"
        let fd = Darwin.openat(dirFD, fileName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return }
        var data = Data()
        var isOurs = false
        do {
            defer { Darwin.close(fd) }
            var st = stat()
            guard fstat(fd, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFREG,
                  st.st_uid == getuid(),
                  st.st_size > 0, st.st_size <= maxPlistBytes
            else { return }
            var buf = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = Darwin.read(fd, &buf, buf.count)
                if n < 0 {
                    if errno == EINTR { continue }
                    return
                }
                if n == 0 { break }
                if Int64(data.count + n) > maxPlistBytes { return }
                data.append(contentsOf: buf[0..<n])
            }
            if let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
               AppIdentity.isLegacyLaunchAgent(plist) {
                isOurs = true
            }
        }
        guard isOurs else { return }
        let removed = Darwin.unlinkat(dirFD, fileName, 0) == 0
        let failure = errno // read now: os.Logger evaluates its arguments lazily
        if !removed && failure != ENOENT {
            logger.error("Failed to remove legacy LaunchAgent plist (errno \(failure))")
        } else {
            logger.info("Removed legacy launch-at-login LaunchAgent")
        }
    }
}
