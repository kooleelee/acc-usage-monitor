import Foundation
import Darwin
import os

public protocol UsageCacheStoring: Sendable {
    func load() -> CachedUsageData?
    func saveAsync(_ payload: CachedUsageData)
    func saveSynchronously(_ payload: CachedUsageData)
}

/// Secure, serialized, schema-versioned local cache store (R3-05, R3-19).
/// - Uses pinned directory fd (`O_DIRECTORY | O_NOFOLLOW`) + `openat`/`unlinkat`/`renameat` on BOTH load & save.
/// - Verifies directory ownership, 0o700 dir / 0o600 file permissions, <= 512 KB size on read & write,
///   and non-future timestamps.
public final class UsageCacheStore: UsageCacheStoring, Sendable {
    public static let maxCacheBytes: Int64 = 524_288 // 512 KB
    private static let cacheFileName = "cache.json"
    private static let maxFutureSkewSeconds: TimeInterval = 300
    private static let logger = Logger(subsystem: AppIdentity.defaultBundleIdentifier, category: "Cache")

    private let cacheDirectory: URL?
    private let ioQueue = DispatchQueue(label: AppIdentity.defaultBundleIdentifier + ".cache", qos: .utility)
    // Exclusively accessed on `ioQueue`; reusing avoids re-allocating encoder/decoder on every cache read/write.
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(directory: URL? = nil) {
        if let directory {
            self.cacheDirectory = directory
        } else if let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            let bundleDir = Sanitizer.validatedBundleIdentifier()
            self.cacheDirectory = appSupport.appendingPathComponent(bundleDir, isDirectory: true)
        } else {
            self.cacheDirectory = nil
        }
    }

    public var cacheFileURL: URL? {
        cacheDirectory?.appendingPathComponent(Self.cacheFileName, isDirectory: false)
    }

    public func load() -> CachedUsageData? {
        ioQueue.sync {
            self.loadLocked()
        }
    }

    public func saveAsync(_ payload: CachedUsageData) {
        ioQueue.async { [self] in
            self.saveLocked(payload)
        }
    }

    public func saveSynchronously(_ payload: CachedUsageData) {
        ioQueue.sync {
            self.saveLocked(payload)
        }
    }

    // MARK: - Directory-Pinned Serialized Implementations (R3-05)

    private func openSafeDirectoryFD(createIfMissing: Bool) -> Int32? {
        guard let dir = cacheDirectory else { return nil }

        var dirFD = Darwin.open(dir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if dirFD < 0 && createIfMissing && errno == ENOENT {
            do {
                try FileManager.default.createDirectory(
                    at: dir,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            } catch {
                Self.logger.error("Failed to create cache dir (code \((error as NSError).code))")
                return nil
            }
            dirFD = Darwin.open(dir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard dirFD >= 0 else { return nil }

        var st = stat()
        guard fstat(dirFD, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR,
              st.st_uid == getuid(),
              (st.st_mode & S_IWOTH) == 0
        else {
            Darwin.close(dirFD)
            Self.logger.warning("Refusing unsafe or symlinked cache directory")
            return nil
        }

        // Enforce 0o700 on both read and write paths; never ignore fchmod failure (R4-09).
        if (st.st_mode & 0o077) != 0 {
            if createIfMissing {
                guard fchmod(dirFD, 0o700) == 0 else {
                    let failure = errno // read before close() can overwrite it (os.Logger also reads lazily)
                    Darwin.close(dirFD)
                    Self.logger.warning("Failed tightening cache directory permissions to 0700 (errno \(failure))")
                    return nil
                }
            } else {
                Darwin.close(dirFD)
                Self.logger.warning("Refusing to load from cache directory with group/other permissions")
                return nil
            }
        }
        return dirFD
    }

    private func loadLocked() -> CachedUsageData? {
        guard let dirFD = openSafeDirectoryFD(createIfMissing: false) else { return nil }
        defer { Darwin.close(dirFD) }

        let fd = Darwin.openat(dirFD, Self.cacheFileName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else { return nil }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            Self.logger.warning("Refusing to load non-regular cache file")
            return nil
        }
        guard st.st_uid == getuid() else {
            Self.logger.warning("Refusing to load cache owned by another user")
            return nil
        }
        guard (st.st_mode & 0o077) == 0 else {
            Self.logger.warning("Cache file permissions too permissive; removing")
            _ = Darwin.unlinkat(dirFD, Self.cacheFileName, 0)
            return nil
        }
        guard st.st_size > 0 && st.st_size <= Self.maxCacheBytes else {
            Self.logger.warning("Cache file size out of bounds (\(st.st_size)); removing")
            _ = Darwin.unlinkat(dirFD, Self.cacheFileName, 0)
            return nil
        }

        var data = Data(capacity: Int(st.st_size))
        var buf = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { break }
            if Int64(data.count + n) > Self.maxCacheBytes {
                _ = Darwin.unlinkat(dirFD, Self.cacheFileName, 0)
                return nil
            }
            data.append(contentsOf: buf[0..<n])
        }

        do {
            var decoded = try decoder.decode(CachedUsageData.self, from: data)
            guard decoded.schemaVersion == CachedUsageData.currentSchemaVersion else {
                Self.logger.info("Cache schema version \(decoded.schemaVersion) mismatch; resetting")
                _ = Darwin.unlinkat(dirFD, Self.cacheFileName, 0)
                return nil
            }

            let maxAllowedDate = Date().addingTimeInterval(Self.maxFutureSkewSeconds)
            if decoded.savedAt > maxAllowedDate {
                decoded.savedAt = Date()
            }
            var sanitizedSnapshots: [ProviderID: ProviderSnapshot] = [:]
            for (id, snap) in decoded.snapshots where snap.providerID == id {
                if snap.fetchedAt <= maxAllowedDate {
                    sanitizedSnapshots[id] = snap
                } else {
                    sanitizedSnapshots[id] = ProviderSnapshot(
                        providerID: snap.providerID,
                        badges: snap.badges,
                        groups: snap.groups,
                        fetchedAt: Date.distantPast,
                        loginExpiresAt: snap.loginExpiresAt
                    )
                }
            }
            decoded.snapshots = sanitizedSnapshots
            return decoded
        } catch {
            Self.logger.warning("Corrupt cache removed (code \((error as NSError).code))")
            _ = Darwin.unlinkat(dirFD, Self.cacheFileName, 0)
            return nil
        }
    }

    private func saveLocked(_ payload: CachedUsageData) {
        guard let dirFD = openSafeDirectoryFD(createIfMissing: true) else { return }
        defer { Darwin.close(dirFD) }

        var existingSt = stat()
        if fstatat(dirFD, Self.cacheFileName, &existingSt, AT_SYMLINK_NOFOLLOW) == 0
            && (existingSt.st_mode & S_IFMT) == S_IFLNK
        {
            Self.logger.error("Refusing to overwrite symlink at cache path")
            return
        }

        let data: Data
        do {
            data = try encoder.encode(payload)
        } catch {
            Self.logger.error("Failed to encode cache payload (code \((error as NSError).code))")
            return
        }

        // Enforce maxCacheBytes before writing (R3-05).
        guard Int64(data.count) <= Self.maxCacheBytes else {
            Self.logger.error("Refusing to write oversized cache payload (\(data.count) bytes)")
            return
        }

        let tempName = ".cache-\(UUID().uuidString).tmp"
        let fd = Darwin.openat(dirFD, tempName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            let failure = errno // os.Logger evaluates its arguments lazily
            Self.logger.error("Failed to open temp cache file (errno \(failure))")
            return
        }

        var wroteOK = true
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var offset = 0
            while offset < rawBuf.count {
                let n = Darwin.write(fd, base.advanced(by: offset), rawBuf.count - offset)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    wroteOK = false
                    break
                }
                offset += n
            }
        }
        Darwin.close(fd)

        guard wroteOK else {
            _ = Darwin.unlinkat(dirFD, tempName, 0)
            Self.logger.error("Failed writing temp cache file")
            return
        }

        if Darwin.renameat(dirFD, tempName, dirFD, Self.cacheFileName) != 0 {
            let failure = errno // read before unlinkat() can overwrite it
            _ = Darwin.unlinkat(dirFD, tempName, 0)
            Self.logger.error("Failed renaming temp cache file (errno \(failure))")
        }
    }
}
