import Foundation
import CFNetwork
import Darwin

public struct ResolvedExecutable: Equatable, Sendable {
    public let executablePath: String
    /// Validated parent directories (both original symlink bin dir and resolved target dir, R3-10).
    public let extraSafePathDirs: [String]

    public init(executablePath: String, extraSafePathDirs: [String]) {
        self.executablePath = executablePath
        self.extraSafePathDirs = extraSafePathDirs
    }
}

/// Safe CLI path discovery and whitelisted child-process environment construction.
public enum CLIEnvironment {
    public static let systemSafePaths = [
        "/usr/bin",
        "/bin",
        "/usr/sbin",
        "/sbin"
    ]

    public static let trustedToolPaths: [String] = {
        let home = NSHomeDirectory()
        return [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(home)/.local/bin",
            "\(home)/.cargo/bin",
            "\(home)/.npm-global/bin",
            "\(home)/.volta/bin",
            "\(home)/.asdf/shims",
            "\(home)/.local/share/mise/shims",
            "\(home)/Library/pnpm",
            "\(home)/.bun/bin",
            "/Applications/Antigravity.app/Contents/Resources/app/bin"
        ]
    }()

    private static let forbiddenTempPrefixes: [String] = {
        var prefixes = [
            "/tmp",
            "/private/tmp",
            "/var/tmp",
            "/private/var/tmp",
            "/var/folders",
            "/private/var/folders"
        ]
        let rawTmp = URL(fileURLWithPath: NSTemporaryDirectory()).standardized.path.lowercased()
        let resolvedTmp = URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath().path.lowercased()
        for p in [rawTmp, resolvedTmp] where !p.isEmpty && p != "/" {
            let trimmed = p.hasSuffix("/") ? String(p.dropLast()) : p
            if !prefixes.contains(trimmed) {
                prefixes.append(trimmed)
            }
        }
        return prefixes
    }()

    private static let allowedEnvironmentKeys: Set<String> = [
        "HOME",
        "USER",
        "LOGNAME",
        "TMPDIR",
        "LANG",
        "LC_ALL",
        "LC_CTYPE",
        "XDG_CONFIG_HOME",
        "XDG_DATA_HOME",
        "XDG_CACHE_HOME",
        "HTTP_PROXY",
        "HTTPS_PROXY",
        "NO_PROXY",
        "http_proxy",
        "https_proxy",
        "no_proxy"
    ]

    private static let proxyEnvironmentKeys = ["HTTP_PROXY", "HTTPS_PROXY", "http_proxy", "https_proxy"]

    /// `systemProxySettings`: the macOS network proxy settings to fall back on; nil reads the current ones.
    public static func whitelistedEnvironment(
        sourceEnv: [String: String] = ProcessInfo.processInfo.environment,
        extraSafePathDirs: [String] = [],
        systemProxySettings: [String: Any]? = nil
    ) -> [String: String] {
        var env: [String: String] = [:]
        for key in allowedEnvironmentKeys {
            if let value = sourceEnv[key], !value.isEmpty {
                env[key] = value
            }
        }
        // C-03: apps started from Finder/Dock get no proxy variables, while the CLIs only read those variables and
        // ignore the macOS proxy settings. Explicit variables always win; otherwise mirror the system HTTP(S) proxy.
        if !proxyEnvironmentKeys.contains(where: { env[$0] != nil }) {
            let settings = systemProxySettings ?? currentSystemProxySettings()
            env.merge(systemProxyEnvironment(from: settings)) { current, _ in current }
        }
        if env["HOME"] == nil {
            env["HOME"] = NSHomeDirectory()
        }
        if env["LANG"] == nil {
            env["LANG"] = "en_US.UTF-8"
        }

        // Put system directories first, then canonicalized extra dirs (e.g. nvm/fnm bin dir containing matching `node`, R3-10, R4-07),
        // then standard trusted tool directories. Never inject uncanonicalized symlink paths into PATH.
        var pathParts = systemSafePaths
        for dir in extraSafePathDirs + trustedToolPaths {
            // Use the very path that was checked; resolving the symlink again could pick up a swapped target (F-09).
            guard let canonical = safeCanonicalDirectory(dir) else { continue }
            if !pathParts.contains(canonical) {
                pathParts.append(canonical)
            }
        }
        env["PATH"] = pathParts.joined(separator: ":")
        return env
    }

    /// Searched only after every other location (C-03): Claude Code's older per-user install
    /// (~/.claude/local/claude, a wrapper that runs `node`). Last, so a leftover copy never shadows the claude in use.
    public static var legacyFallbackPaths: [String] {
        ["\(NSHomeDirectory())/.claude/local"]
    }

    /// The current macOS proxy settings (System Settings → Network → Proxies); empty when unavailable.
    static func currentSystemProxySettings() -> [String: Any] {
        guard let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] else {
            return [:]
        }
        return settings
    }

    /// Proxy variables matching the enabled HTTP / HTTPS proxies in `settings` (C-03). Hosts and ports are validated;
    /// credentials, SOCKS and automatic proxy configuration (PAC) are not carried over.
    static func systemProxyEnvironment(from settings: [String: Any]) -> [String: String] {
        func proxyURL(_ prefix: String) -> String? {
            guard (settings["\(prefix)Enable"] as? NSNumber)?.boolValue == true,
                  let rawHost = (settings["\(prefix)Proxy"] as? String)?.trimmingCharacters(in: .whitespaces),
                  let port = (settings["\(prefix)Port"] as? NSNumber)?.intValue,
                  (1...65_535).contains(port)
            else { return nil }
            let host: String
            if rawHost.range(of: #"^[A-Za-z0-9.\-]{1,253}$"#, options: .regularExpression) != nil {
                host = rawHost
            } else if rawHost.range(of: #"^[0-9A-Fa-f:]{2,39}$"#, options: .regularExpression) != nil {
                host = "[\(rawHost)]"
            } else {
                return nil
            }
            return "http://\(host):\(port)"
        }

        var env: [String: String] = [:]
        if let https = proxyURL("HTTPS") {
            env["HTTPS_PROXY"] = https
            env["https_proxy"] = https
        }
        if let http = proxyURL("HTTP") {
            env["HTTP_PROXY"] = http
            env["http_proxy"] = http
        }
        guard !env.isEmpty else { return [:] }

        var noProxy = ["localhost", "127.0.0.1", "::1"]
        for raw in ((settings["ExceptionsList"] as? [String]) ?? []).prefix(64) {
            var entry = raw.trimmingCharacters(in: .whitespaces)
            if entry.hasPrefix("*.") { entry = String(entry.dropFirst()) }
            guard entry.range(of: #"^[A-Za-z0-9.\-:/]{1,253}$"#, options: .regularExpression) != nil,
                  !noProxy.contains(entry)
            else { continue }
            noProxy.append(entry)
        }
        let joined = noProxy.joined(separator: ",")
        env["NO_PROXY"] = joined
        env["no_proxy"] = joined
        return env
    }

    public static func findExecutable(
        named name: String,
        customPath: String? = nil,
        searchPaths: [String]? = nil,
        inheritedPath: String? = ProcessInfo.processInfo.environment["PATH"]
    ) -> String? {
        findExecutableResolved(
            named: name,
            customPath: customPath,
            searchPaths: searchPaths,
            inheritedPath: inheritedPath
        )?.executablePath
    }

    /// Locates an executable and returns both its resolved path AND validated parent directories
    /// (preserving the original symlink's `bin/` dir for Node shims like nvm/fnm/npm-global, R3-10, R3-11).
    public static func findExecutableResolved(
        named name: String,
        customPath: String? = nil,
        searchPaths: [String]? = nil,
        inheritedPath: String? = ProcessInfo.processInfo.environment["PATH"]
    ) -> ResolvedExecutable? {
        if let custom = customPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !custom.isEmpty,
           custom.hasPrefix("/")
        {
            return resolveWithSafeDirs(candidate: custom)
        }

        // Staged lazy search: check `trustedToolPaths` first so standard Homebrew/local installs hit on
        // the very first entry without scanning ~/.nvm or ~/.local/share/fnm on every refresh.
        let stages: [[String]]
        if let searchPaths {
            stages = [searchPaths]
        } else {
            stages = [trustedToolPaths, systemSafePaths]
        }

        func probeDirectory(_ dir: String) -> ResolvedExecutable? {
            guard dir.hasPrefix("/") else { return nil }
            let candidate = (dir as NSString).appendingPathComponent(name)
            // Fast check via lstat (never follows symlinks): skips walking ancestors of directories where the CLI
            // does not even exist, without changing security checks for any path that exists (BL-025).
            var probeStat = stat()
            guard lstat(candidate, &probeStat) == 0 else { return nil }
            guard isSafeDirectory(dir) else { return nil }
            return resolveWithSafeDirs(candidate: candidate)
        }

        for stage in stages {
            for dir in stage {
                if let resolved = probeDirectory(dir) { return resolved }
            }
        }

        if searchPaths == nil {
            for dir in dynamicVersionManagerPaths() {
                if let resolved = probeDirectory(dir) { return resolved }
            }
        }

        if let inheritedPath {
            for rawDir in inheritedPath.split(separator: ":").map(String.init) {
                if let resolved = probeDirectory(rawDir) { return resolved }
            }
        }
        if searchPaths == nil {
            for dir in legacyFallbackPaths {
                if let resolved = probeDirectory(dir) { return resolved }
            }
        }
        return nil
    }

    /// Shared provider executable lookup supporting both production search and temp-dir test executables.
    static func resolveProviderExecutable(
        named name: String,
        customPath: String?,
        allowTempForTesting: Bool
    ) -> ResolvedExecutable? {
        if allowTempForTesting, let custom = customPath {
            guard let valid = validateExecutablePath(custom, allowTempForTesting: true) else { return nil }
            let parent = URL(fileURLWithPath: valid).deletingLastPathComponent().path
            return ResolvedExecutable(executablePath: valid, extraSafePathDirs: [parent])
        }
        return findExecutableResolved(named: name, customPath: customPath)
    }

    static func resolveWithSafeDirs(
        candidate: String,
        allowTempForTesting: Bool = false
    ) -> ResolvedExecutable? {
        guard let (validPath, canonicalResolvedParent) = validateExecutableWithParent(
            candidate,
            allowTempForTesting: allowTempForTesting
        ) else {
            return nil
        }
        let originalParent = URL(fileURLWithPath: candidate).deletingLastPathComponent().path
        var extraDirs: [String] = []
        // Always emit canonicalized paths so symlink TOCTOU cannot enter PATH, while keeping
        // canonicalOriginalParent so nvm/npm-global shims still locate sibling `bin/node` (R3-10, R4-07).
        if originalParent == canonicalResolvedParent {
            extraDirs.append(canonicalResolvedParent)
        } else {
            if let canonicalOriginalParent = safeCanonicalDirectory(originalParent, allowTempForTesting: allowTempForTesting) {
                extraDirs.append(canonicalOriginalParent)
            }
            if !extraDirs.contains(canonicalResolvedParent) {
                extraDirs.append(canonicalResolvedParent)
            }
        }
        return ResolvedExecutable(executablePath: validPath, extraSafePathDirs: extraDirs)
    }

    /// Bounded safe discovery of common nvm & fnm Node installation bin directories (R3-11).
    private static func dynamicVersionManagerPaths(maxEntries: Int = 64) -> [String] {
        let fm = FileManager.default
        let home = NSHomeDirectory()
        var results: [String] = []

        // ~/.nvm/versions/node/<ver>/bin (newest version first)
        let nvmRoot = "\(home)/.nvm/versions/node"
        if isSafeDirectory(nvmRoot),
           let entries = try? fm.contentsOfDirectory(atPath: nvmRoot)
        {
            let sorted = entries.sorted { $0.localizedStandardCompare($1) == .orderedDescending }
            for entry in sorted.prefix(maxEntries) {
                let binDir = "\(nvmRoot)/\(entry)/bin"
                if isSafeDirectory(binDir) {
                    results.append(binDir)
                }
            }
        }

        // ~/.local/share/fnm/node-versions/<ver>/installation/bin
        let fnmRoot = "\(home)/.local/share/fnm/node-versions"
        if isSafeDirectory(fnmRoot),
           let entries = try? fm.contentsOfDirectory(atPath: fnmRoot)
        {
            let sorted = entries.sorted { $0.localizedStandardCompare($1) == .orderedDescending }
            for entry in sorted.prefix(maxEntries) {
                let binDir = "\(fnmRoot)/\(entry)/installation/bin"
                if isSafeDirectory(binDir) {
                    results.append(binDir)
                }
            }
        }

        return results
    }

    /// Public safety check for a directory and its entire ancestor chain up to `/` (R3-03).
    public static func isSafeDirectory(_ path: String) -> Bool {
        isSafeDirectory(path, allowTempForTesting: false)
    }

    /// Shared ownership & writability check: owned by current user or root; not world-writable; group-writable only
    /// for wheel (0) or admin (80, Homebrew `/opt/homebrew/bin` compatibility).
    private static func isSafeOwnerAndMode(
        _ st: stat,
        uid: uid_t,
        allowSystemTempRoot: Bool = false
    ) -> Bool {
        guard st.st_uid == uid || st.st_uid == 0 else { return false }
        if !allowSystemTempRoot {
            if (st.st_mode & S_IWOTH) != 0 { return false }
            if (st.st_mode & S_IWGRP) != 0, st.st_gid != 0 && st.st_gid != 80 { return false }
        }
        return true
    }

    private static func isSystemTempRoot(_ path: String) -> Bool {
        path == "/tmp" || path == "/private/tmp" || path == "/var/tmp" || path == "/private/var/tmp"
    }

    /// Validates every lexical prefix component BEFORE symlink resolution using `lstat` (R4-07).
    /// Prevents symlinks placed inside untrusted/temp directories (e.g. `/tmp/link -> /opt/homebrew/bin`)
    /// from bypassing `forbiddenTempPrefixes` and ancestor ownership/permission checks.
    private static func validateLexicalPrefixChain(
        _ rawPath: String,
        allowLeafRegularFile: Bool,
        allowTempForTesting: Bool
    ) -> Bool {
        guard rawPath.hasPrefix("/") else { return false }
        // Reject raw `..` traversal components BEFORE `URL.standardized` folds them lexically (V-11).
        if rawPath.split(separator: "/").contains("..") {
            return false
        }
        let standardized = URL(fileURLWithPath: rawPath).standardized.path
        if !allowTempForTesting && isInsideForbiddenTemp(standardized) {
            return false
        }

        let uid = getuid()
        var current = URL(fileURLWithPath: standardized)
        var isLeaf = true

        while true {
            let p = current.path
            var st = stat()
            guard lstat(p, &st) == 0 else { return false }

            let fileType = st.st_mode & S_IFMT
            if fileType == S_IFLNK {
                guard st.st_uid == uid || st.st_uid == 0 else { return false }
            } else if fileType == S_IFDIR {
                guard isSafeOwnerAndMode(st, uid: uid, allowSystemTempRoot: allowTempForTesting && isSystemTempRoot(p)) else {
                    return false
                }
            } else if isLeaf && allowLeafRegularFile && fileType == S_IFREG {
                guard isSafeOwnerAndMode(st, uid: uid) else { return false }
            } else {
                return false
            }

            isLeaf = false
            if p == "/" { break }
            let parent = current.deletingLastPathComponent()
            if parent.path == p { break }
            current = parent
        }
        return true
    }

    /// Rejects relative paths, temp directories, non-directories, non-user/root owners on ANY ancestor,
    /// world-writable directories, and non-admin/wheel group-writable directories (R3-03, R4-07).
    static func isSafeDirectory(_ path: String, allowTempForTesting: Bool) -> Bool {
        safeCanonicalDirectory(path, allowTempForTesting: allowTempForTesting) != nil
    }

    /// Same checks as `isSafeDirectory`, returning the canonical (symlink-resolved) path that passed them, or nil.
    /// Callers use this path directly instead of resolving symlinks a second time (F-09: no same-user swap window).
    static func safeCanonicalDirectory(_ path: String, allowTempForTesting: Bool = false) -> String? {
        guard validateLexicalPrefixChain(path, allowLeafRegularFile: false, allowTempForTesting: allowTempForTesting) else {
            return nil
        }
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path

        if !allowTempForTesting && isInsideForbiddenTemp(resolved) {
            return nil
        }

        let uid = getuid()
        var current = URL(fileURLWithPath: resolved)

        while true {
            let p = current.path
            var st = stat()
            guard stat(p, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFDIR,
                  isSafeOwnerAndMode(st, uid: uid, allowSystemTempRoot: allowTempForTesting && isSystemTempRoot(p))
            else { return nil }
            if p == "/" { break }
            let parent = current.deletingLastPathComponent()
            if parent.path == p { break }
            current = parent
        }
        return resolved
    }

    public static func validateExecutablePath(_ path: String) -> String? {
        validateExecutablePath(path, allowTempForTesting: false)
    }

    static func validateExecutablePath(_ path: String, allowTempForTesting: Bool) -> String? {
        validateExecutableWithParent(path, allowTempForTesting: allowTempForTesting)?.executablePath
    }

    private static func validateExecutableWithParent(
        _ path: String,
        allowTempForTesting: Bool
    ) -> (executablePath: String, canonicalParent: String)? {
        guard validateLexicalPrefixChain(path, allowLeafRegularFile: true, allowTempForTesting: allowTempForTesting) else {
            return nil
        }
        let resolvedURL = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let resolved = resolvedURL.path

        let parentDir = resolvedURL.deletingLastPathComponent().path
        guard let canonicalParent = safeCanonicalDirectory(parentDir, allowTempForTesting: allowTempForTesting) else {
            return nil
        }

        var st = stat()
        guard stat(resolved, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              isSafeOwnerAndMode(st, uid: getuid()),
              access(resolved, X_OK) == 0
        else { return nil }
        return (resolved, canonicalParent)
    }

    public static func isInsideForbiddenTemp(_ resolvedPath: String) -> Bool {
        let lower = resolvedPath.lowercased()
        for prefix in forbiddenTempPrefixes {
            if lower == prefix || lower.hasPrefix(prefix + "/") {
                return true
            }
        }
        return false
    }
}
