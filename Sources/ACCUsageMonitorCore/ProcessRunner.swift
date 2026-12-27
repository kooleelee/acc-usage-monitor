import Foundation
import Darwin
import os

public enum ProcessRunnerError: Error, Sendable {
    case launchFailed(String)
    case timeout
    case cancelled
    case outputLimitExceeded(String)
}

/// Seconds on the system uptime clock, which stops while the Mac sleeps (C-06). Run deadlines measured with it match
/// the `DispatchTime`-based timeout timers, so a run spanning a long sleep is not killed as "timed out" right after wake
/// (wall-clock `Date` would count the sleep).
enum UptimeClock {
    static func now() -> TimeInterval {
        TimeInterval(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
    }
}

public struct ProcessResult: Sendable {
    public let exitCode: Int32
    public let stdout: Data
    public let stderr: Data
    public let stderrTruncated: Bool

    public init(exitCode: Int32, stdout: Data, stderr: Data, stderrTruncated: Bool = false) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.stderrTruncated = stderrTruncated
    }

    /// Decodes `stderr`, dropping any cut-off trailing token when the 16 KB stderr cap truncated the stream
    /// so a split secret fragment can never survive below redaction's minimum length (B20-STDERRCUT).
    public var safeStderrText: String {
        BoundedDataBuffer.safeUTF8Text(from: stderr, truncated: stderrTruncated)
    }
}

/// Thread-safe bounded byte accumulator backed by OSAllocatedUnfairLock (macOS 13+).
public final class BoundedDataBuffer: Sendable {
    private struct State {
        var data = Data()
        var exceeded = false
    }

    private let maxBytes: Int
    private let state = OSAllocatedUnfairLock(initialState: State())

    public init(maxBytes: Int) {
        self.maxBytes = maxBytes
    }

    /// Appends up to `maxBytes`. Returns `true` if limit was exceeded.
    @discardableResult
    public func append(_ chunk: Data) -> Bool {
        // An empty chunk drops nothing, so it never reports the limit as exceeded (BL-020, INV-BUF).
        guard !chunk.isEmpty else { return false }
        return state.withLock { s in
            let remaining = maxBytes - s.data.count
            if remaining <= 0 {
                s.exceeded = true
                return true
            }
            if chunk.count > remaining {
                s.data.append(chunk.prefix(remaining))
                s.exceeded = true
                return true
            }
            s.data.append(chunk)
            return false
        }
    }

    /// Appends up to `maxBytes` directly from a byte slice without intermediate `Data` allocation.
    @discardableResult
    func append(_ slice: ArraySlice<UInt8>) -> Bool {
        guard !slice.isEmpty else { return false }
        return state.withLock { s in
            let remaining = maxBytes - s.data.count
            if remaining <= 0 {
                s.exceeded = true
                return true
            }
            if slice.count > remaining {
                s.data.append(contentsOf: slice.prefix(remaining))
                s.exceeded = true
                return true
            }
            s.data.append(contentsOf: slice)
            return false
        }
    }

    public func snapshot() -> (data: Data, exceeded: Bool) {
        state.withLock { ($0.data, $0.exceeded) }
    }

    /// Decodes captured bytes safely; if truncated at the cap, drops the incomplete trailing token (B20-STDERRCUT).
    func safeUTF8Text() -> String {
        let snap = snapshot()
        return Self.safeUTF8Text(from: snap.data, truncated: snap.exceeded)
    }

    static func safeUTF8Text(from data: Data, truncated: Bool) -> String {
        guard !data.isEmpty else { return "" }
        let text = String(decoding: data, as: UTF8.self)
        guard truncated else {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let lastBreak = text.lastIndex(where: { ch in
            ch.unicodeScalars.contains { s in
                s.value == 0x20 || s.value == 0x09 || s.value == 0x0A || s.value == 0x0D || s.value == 0x2028 || s.value == 0x2029
            }
        }) else {
            return Sanitizer.omittedUnbrokenOutput
        }
        return String(text[..<lastBreak]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Thread-safe lifecycle coordinator for a `Process`.
/// Separates logical completion (`reason == .completed`) from OS process termination (`signaled`/`reaped`)
/// so interactive servers (like `codex app-server`) are still actively terminated and reaped (R2-01, R2-03).
public final class ProcessTerminationGuard: Sendable {
    public enum StopReason: Equatable, Sendable {
        case none
        case completed
        case timeout
        case cancelled
        case outputLimitExceeded
    }

    private struct State: Sendable {
        var started = false
        var pid: pid_t = 0
        var reason: StopReason = .none
        var signaled = false
        var reaped = false
        var killToken: UInt64 = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let process: Process

    public init(process: Process) {
        self.process = process
    }

    public var stopReason: StopReason {
        state.withLock { $0.reason }
    }

    /// Records the started PID atomically. If `abort(reason:)` already fired before `process.run()` completed
    /// (pre-start cancellation/timeout race, R2-03), immediately triggers termination.
    public func markStarted() {
        let shouldTerminatePid: pid_t? = state.withLock { s in
            s.started = true
            s.pid = process.processIdentifier
            if s.reason != .none && s.reason != .completed && !s.signaled && !s.reaped {
                s.signaled = true
                return s.pid
            }
            return nil
        }
        if let pid = shouldTerminatePid, pid > 0 {
            sendTermThenScheduledKill(pid: pid)
        }
    }

    /// Marks logical completion without suppressing process termination in `ensureReaped()` (R2-01).
    @discardableResult
    public func markLogicalCompletion() -> Bool {
        state.withLock { s in
            if s.reason == .none {
                s.reason = .completed
                return true
            }
            return false
        }
    }

    /// Requests termination once for the given abort reason. Safe to call from any thread before or after start.
    public func abort(reason: StopReason) {
        let targetPid: pid_t? = state.withLock { s in
            if s.reason == .none {
                s.reason = reason
            }
            guard s.started, !s.signaled, !s.reaped else { return nil }
            s.signaled = true
            return s.pid
        }
        if let pid = targetPid, pid > 0 {
            sendTermThenScheduledKill(pid: pid)
        }
    }

    /// Marks the process as reaped in the kernel immediately after `waitUntilExit()` (R3-06).
    public func markReaped() {
        state.withLock { s in
            s.reaped = true
            s.killToken &+= 1
        }
    }

    private func sendTermThenScheduledKill(pid: pid_t) {
        guard process.isRunning else { return }
        _ = Darwin.kill(pid, SIGTERM)
        let token: UInt64 = state.withLock { s in
            s.killToken &+= 1
            return s.killToken
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self else { return }
            let killPid: pid_t? = self.state.withLock { s in
                guard s.started, !s.reaped, s.pid == pid, s.killToken == token else { return nil }
                return s.pid
            }
            if let killPid, killPid > 0, self.process.isRunning {
                _ = Darwin.kill(killPid, SIGKILL)
            }
        }
    }

    /// Ensures the child process exits cleanly (with optional brief grace window for stdin EOF),
    /// escalates to SIGTERM -> SIGKILL if needed, cancels any delayed kill, and reaps via `waitUntilExit()`.
    public func ensureReaped(gracePeriodSeconds: TimeInterval = 0.0) {
        let info: (started: Bool, pid: pid_t, alreadyReaped: Bool) = state.withLock {
            ($0.started, $0.pid, $0.reaped)
        }
        guard info.started, !info.alreadyReaped else { return }

        if gracePeriodSeconds > 0 && process.isRunning {
            let graceDeadline = UptimeClock.now() + gracePeriodSeconds
            while process.isRunning && UptimeClock.now() < graceDeadline {
                Thread.sleep(forTimeInterval: 0.02)
            }
        }

        if process.isRunning {
            let shouldSendTerm: pid_t? = state.withLock { s in
                guard !s.reaped else { return nil }
                if !s.signaled {
                    s.signaled = true
                    return s.pid
                }
                return nil
            }
            if let pid = shouldSendTerm, pid > 0 {
                _ = Darwin.kill(pid, SIGTERM)
            }

            let termDeadline = UptimeClock.now() + 0.35
            while process.isRunning && UptimeClock.now() < termDeadline {
                Thread.sleep(forTimeInterval: 0.02)
            }

            if process.isRunning && info.pid > 0 {
                _ = Darwin.kill(info.pid, SIGKILL)
            }
        }

        process.waitUntilExit()
        state.withLock { s in
            s.reaped = true
            s.killToken &+= 1
        }
    }
}

public enum ProcessRunner {
    public static let defaultMaxStdoutBytes = 1_048_576 // 1 MB
    public static let defaultMaxStderrBytes = 16_384    // 16 KB

    /// Disables SIGPIPE on a file descriptor (macOS F_SETNOSIGPIPE).
    public static func disableSIGPIPE(on fd: Int32) {
        _ = fcntl(fd, F_SETNOSIGPIPE, 1)
    }

    /// SEC-4：Codex 与 Antigravity 子进程固定的工作目录。从访达启动时本来就是「/」；从终端运行 `--probe` 时
    /// 也不再继承 shell 的当前目录，命令行工具不会读到那个目录里的项目级配置。（Claude 另用私有空目录。）
    public static let neutralWorkingDirectory = "/"

    /// Private empty working directory (`0700`, owned by current user, not a symlink) so no project files are in scope.
    static func preparedIsolatedWorkingDirectory(suffix: String) -> String? {
        let path = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("\(Sanitizer.validatedBundleIdentifier()).\(suffix)", isDirectory: true)
            .path
        if mkdir(path, 0o700) != 0 && errno != EEXIST { return nil }
        var st = stat()
        guard lstat(path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR,
              st.st_uid == getuid(),
              (st.st_mode & 0o077) == 0
        else {
            return nil
        }
        return path
    }

    /// Runs a blocking subprocess `body` on a utility thread. Cancelling the calling Task aborts the child through
    /// `terminationGuard`; the body sees the stop reason and unwinds. Shared by one-shot runs and the Codex session.
    static func runDetached<T: Sendable>(
        terminationGuard: ProcessTerminationGuard,
        _ body: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(with: Result { try body() })
                }
            }
        } onCancel: {
            terminationGuard.abort(reason: .cancelled)
        }
    }

    /// Aborts the child with `.timeout` after `seconds` unless the returned work item is cancelled first.
    static func armTimeout(_ seconds: TimeInterval, for terminationGuard: ProcessTerminationGuard) -> DispatchWorkItem {
        let work = DispatchWorkItem { terminationGuard.abort(reason: .timeout) }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds, execute: work)
        return work
    }

    /// Runs a one-shot CLI command with bounded stdout/stderr capture, timeout, and Swift Task cancellation.
    /// `stdoutObserver` sees everything read from stdout so far each time a chunk ending a line arrives, while the
    /// child keeps running: a caller can use a complete answer before the process exits on its own (BL-028).
    public static func runOneShot(
        executablePath: String,
        arguments: [String],
        environment: [String: String],
        timeoutSeconds: TimeInterval,
        maxStdoutBytes: Int = defaultMaxStdoutBytes,
        maxStderrBytes: Int = defaultMaxStderrBytes,
        currentDirectoryPath: String? = nil,
        stdoutObserver: (@Sendable (Data) -> Void)? = nil
    ) async throws -> ProcessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        process.environment = environment
        if let currentDirectoryPath {
            process.currentDirectoryURL = URL(fileURLWithPath: currentDirectoryPath, isDirectory: true)
        }

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = FileHandle.nullDevice

        let terminationGuard = ProcessTerminationGuard(process: process)

        return try await runDetached(terminationGuard: terminationGuard) {
            try runOneShotSync(
                process: process,
                stdoutPipe: stdoutPipe,
                stderrPipe: stderrPipe,
                terminationGuard: terminationGuard,
                timeoutSeconds: timeoutSeconds,
                maxStdoutBytes: maxStdoutBytes,
                maxStderrBytes: maxStderrBytes,
                stdoutObserver: stdoutObserver
            )
        }
    }

    private static func runOneShotSync(
        process: Process,
        stdoutPipe: Pipe,
        stderrPipe: Pipe,
        terminationGuard: ProcessTerminationGuard,
        timeoutSeconds: TimeInterval,
        maxStdoutBytes: Int,
        maxStderrBytes: Int,
        stdoutObserver: (@Sendable (Data) -> Void)?
    ) throws -> ProcessResult {
        // Check pre-start cancellation before launching child process (R2-03).
        if terminationGuard.stopReason == .cancelled {
            throw ProcessRunnerError.cancelled
        }

        let stdoutBuffer = BoundedDataBuffer(maxBytes: maxStdoutBytes)
        let stderrBuffer = BoundedDataBuffer(maxBytes: maxStderrBytes)
        var stdoutFD = stdoutPipe.fileHandleForReading.fileDescriptor
        var stderrFD = stderrPipe.fileHandleForReading.fileDescriptor

        defer {
            // Reap child BEFORE closing read handles; single-threaded poll loop has already exited (R4-06).
            terminationGuard.ensureReaped()
            try? stdoutPipe.fileHandleForReading.close()
            try? stderrPipe.fileHandleForReading.close()
        }

        do {
            try process.run()
            terminationGuard.markStarted()
            try? stdoutPipe.fileHandleForWriting.close()
            try? stderrPipe.fileHandleForWriting.close()
        } catch {
            try? stdoutPipe.fileHandleForWriting.close()
            try? stderrPipe.fileHandleForWriting.close()
            throw ProcessRunnerError.launchFailed(error.localizedDescription)
        }

        let deadline = UptimeClock.now() + timeoutSeconds
        let timeoutWork = armTimeout(timeoutSeconds, for: terminationGuard)
        defer { timeoutWork.cancel() }

        // Single-threaded Darwin.poll() loop over both pipes before waitUntilExit() (R4-06).
        // Eliminates async readabilityHandler vs close() fd races while bounding post-exit grandchild drain.
        var readBuf = [UInt8](repeating: 0, count: 16_384)
        var postExitDeadline: TimeInterval?

        while stdoutFD >= 0 || stderrFD >= 0 {
            let reason = terminationGuard.stopReason
            if reason == .timeout || reason == .cancelled || reason == .outputLimitExceeded {
                break
            }
            let now = UptimeClock.now()
            if now >= deadline {
                terminationGuard.abort(reason: .timeout)
                break
            }
            if !process.isRunning {
                let cap = postExitDeadline ?? min(deadline, now + 0.5)
                postExitDeadline = cap
                if now >= cap {
                    break
                }
            }

            let effectiveDeadline = min(deadline, postExitDeadline ?? deadline)
            let remMs = Int32(min(max((effectiveDeadline - UptimeClock.now()) * 1000.0, 1), 250))

            var pfds: [pollfd] = []
            pfds.reserveCapacity(2)
            let stdoutIndex: Int?
            if stdoutFD >= 0 {
                stdoutIndex = pfds.count
                pfds.append(pollfd(fd: stdoutFD, events: Int16(POLLIN), revents: 0))
            } else {
                stdoutIndex = nil
            }
            let stderrIndex: Int?
            if stderrFD >= 0 {
                stderrIndex = pfds.count
                pfds.append(pollfd(fd: stderrFD, events: Int16(POLLIN), revents: 0))
            } else {
                stderrIndex = nil
            }

            let r = Darwin.poll(&pfds, nfds_t(pfds.count), remMs)
            if r < 0 {
                if errno == EINTR { continue }
                break
            }
            if r == 0 {
                continue
            }

            if let sIdx = stdoutIndex, pfds[sIdx].revents != 0 {
                let n = Darwin.read(stdoutFD, &readBuf, readBuf.count)
                if n > 0 {
                    if stdoutBuffer.append(readBuf[0..<n]) {
                        terminationGuard.abort(reason: .outputLimitExceeded)
                        break
                    }
                    if let stdoutObserver, readBuf[n - 1] == UInt8(ascii: "\n") {
                        stdoutObserver(stdoutBuffer.snapshot().data)
                    }
                } else if n == 0 || (n < 0 && errno != EINTR) {
                    stdoutFD = -1
                }
            }

            if let eIdx = stderrIndex, pfds[eIdx].revents != 0 {
                let n = Darwin.read(stderrFD, &readBuf, readBuf.count)
                if n > 0 {
                    let exceeded = stderrBuffer.append(readBuf[0..<n])
                    if exceeded && !process.isRunning {
                        stderrFD = -1
                    }
                } else if n == 0 || (n < 0 && errno != EINTR) {
                    stderrFD = -1
                }
            }
        }

        if terminationGuard.stopReason == .none {
            process.waitUntilExit()
            // Cancel timeout and mark PID reaped immediately so no late abort can signal a reused PID (R3-06).
            timeoutWork.cancel()
            terminationGuard.markReaped()
            _ = terminationGuard.markLogicalCompletion()
        } else {
            timeoutWork.cancel()
            terminationGuard.ensureReaped()
        }

        switch terminationGuard.stopReason {
        case .timeout:
            throw ProcessRunnerError.timeout
        case .cancelled:
            throw ProcessRunnerError.cancelled
        case .outputLimitExceeded:
            throw ProcessRunnerError.outputLimitExceeded("输出超过 \(maxStdoutBytes) 字节上限")
        case .completed, .none:
            let out = stdoutBuffer.snapshot()
            if out.exceeded {
                throw ProcessRunnerError.outputLimitExceeded("输出超过 \(maxStdoutBytes) 字节上限")
            }
            let err = stderrBuffer.snapshot()
            return ProcessResult(
                exitCode: process.terminationStatus,
                stdout: out.data,
                stderr: err.data,
                stderrTruncated: err.exceeded
            )
        }
    }
}
