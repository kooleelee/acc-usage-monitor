import Foundation
import CoreGraphics
import Darwin
import Testing
@testable import ACCUsageMonitorCore

/// Throwaway preferences for tests (`NEW-1`). A suite with a plain name leaves an empty plist in
/// ~/Library/Preferences even after `removePersistentDomain` — cfprefsd writes it back after the test, so deleting
/// the file does not help either. Storing the domain as an absolute-path plist inside a temporary folder and
/// deleting the folder leaves nothing behind.
final class TestDefaults {
    let defaults: UserDefaults
    private let directory: URL
    private let suite: String

    init() {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("accusagemonitor-prefs-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        suite = directory.appendingPathComponent("prefs").path
        defaults = UserDefaults(suiteName: suite)!
    }

    func remove() {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }
}

// MARK: - Codex JSON-RPC Parsing & Live Subprocess Reaping Tests

@Suite("CodexProvider Parsing & Lifecycle")
struct CodexProviderTests {
    @Test("Parses multi-bucket rateLimits response and sorts codex first")
    func parseValidResponse() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let json = """
        {
          "jsonrpc": "2.0",
          "id": 2,
          "result": {
            "ordinaryUsageAllowed": true,
            "rateLimitResetCredits": { "availableCount": 2 },
            "rateLimitsByLimitId": {
              "spark": {
                "limitId": "spark",
                "limitName": "Spark Model",
                "planType": "plus",
                "primary": { "usedPercent": 10, "windowDurationMins": 300, "resetsAt": 1800003600 }
              },
              "codex": {
                "limitId": "codex",
                "planType": "plus",
                "primary": { "usedPercent": 31.4, "windowDurationMins": 300, "resetsAt": 1800010800 },
                "secondary": { "usedPercent": 13, "windowDurationMins": 10080, "resetsAt": 1800400000 }
              }
            }
          }
        }
        """
        let outcome = try CodexProvider.parseJSONRPCLine(Data(json.utf8), now: now)
        guard case let .rateLimits(snapshot) = outcome else {
            Issue.record("Expected .rateLimits outcome")
            return
        }
        #expect(snapshot.providerID == .codex)
        #expect(snapshot.groups.count == 2)
        #expect(snapshot.groups[0].id == "codex-codex")
        #expect(snapshot.groups[0].windows[0].remainingPercent == 69)
        #expect(snapshot.groups[0].windows[1].remainingPercent == 87)
        #expect(snapshot.groups[1].title == "Spark Model")
        #expect(snapshot.badges.contains(where: { $0.text == "Plus" }))
        #expect(snapshot.badges.contains(where: { $0.text == "↻×2" }))
    }

    @Test("Rejects CFBoolean confusion for JSON-RPC id and usedPercent")
    func rejectsBooleanTypeConfusion() throws {
        let boolIdLine = #"{"jsonrpc":"2.0","id":true,"result":{}}"#
        let outcome = try CodexProvider.parseJSONRPCLine(Data(boolIdLine.utf8))
        #expect(outcome == nil)

        let boolUsedLine = """
        {"jsonrpc":"2.0","id":2,"result":{"rateLimits":{"primary":{"usedPercent":true,"windowDurationMins":300}}}}
        """
        #expect(throws: ProviderError.self) {
            _ = try CodexProvider.parseJSONRPCLine(Data(boolUsedLine.utf8))
        }
    }

    @Test("Preserves fractional usedPercent, clamps extremes, and distinguishes full vs non-full epoch 0")
    func handlesFractionalAndExtremeValues() throws {
        let json = """
        {
          "jsonrpc": "2.0",
          "id": 2,
          "result": {
            "rateLimits": {
              "primary": { "usedPercent": 99.6, "windowDurationMins": 300, "resetsAt": 0 },
              "secondary": { "usedPercent": -9999999999999, "windowDurationMins": 10080, "resetsAt": 0 }
            }
          }
        }
        """
        let outcome = try CodexProvider.parseJSONRPCLine(Data(json.utf8))
        guard case let .rateLimits(snapshot) = outcome else {
            Issue.record("Expected .rateLimits")
            return
        }
        // R2-22: 0% remaining with resetsAt=0 must be .unknown, NOT .untouched ("满额")
        #expect(snapshot.groups[0].windows[0].remainingPercent == 0)
        #expect(snapshot.groups[0].windows[0].resetState == .unknown)
        // 100% remaining with resetsAt=0 is .untouched
        #expect(snapshot.groups[0].windows[1].remainingPercent == 100)
        #expect(snapshot.groups[0].windows[1].resetState == .untouched)
    }

    @Test("Surfaces JSON-RPC error even when message field is omitted")
    func errorWithoutMessageThrows() {
        let initErr = #"{"jsonrpc":"2.0","id":1,"error":{"code":-32000}}"#
        #expect(throws: ProviderError.self) {
            _ = try CodexProvider.parseJSONRPCLine(Data(initErr.utf8))
        }
    }

    @Test("BL-026 regression: Codex rate-limit auth errors (logged out / API key only) are login problems, proxy 407 is not")
    func codexRateLimitAuthErrorsSuggestLogin() {
        for message in [
            "codex account authentication required to read rate limits",
            "chatgpt authentication required to read rate limits",
        ] {
            let line = #"{"jsonrpc":"2.0","id":2,"error":{"code":-32600,"message":"\#(message)"}}"#
            do {
                _ = try CodexProvider.parseJSONRPCLine(Data(line.utf8))
                Issue.record("Expected a ProviderError for: \(message)")
            } catch let error as ProviderError {
                #expect(error.kind == .authRequired, "\(message) -> \(error.kind)")
                #expect(error.suggestsLoginCommand)
                #expect(error.userMessage.contains("codex login"))
            } catch {
                Issue.record("Unexpected error type: \(error)")
            }
        }
        let proxy = ProviderError.classifyFailure(provider: .codex, rawDetail: "proxy authentication required (HTTP 407)")
        #expect(proxy.kind != .authRequired)
    }

    @Test("R2-01 regression: CodexProvider actively terminates & reaps server that ignores stdin EOF")
    func codexReapsLingeringServerPromptly() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-mock-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let scriptURL = dir.appendingPathComponent("mock-codex.sh")
        let script = """
        #!/bin/sh
        read line1
        printf '{"jsonrpc":"2.0","id":1,"result":{}}\\n'
        read line2
        read line3
        printf '{"jsonrpc":"2.0","id":2,"result":{"rateLimits":{"planType":"plus","primary":{"usedPercent":25,"windowDurationMins":300,"resetsAt":1900000000}}}}\\n'
        # Simulate persistent app-server that ignores stdin EOF and lingers for 30s
        sleep 30
        """
        try Data(script.utf8).write(to: scriptURL)
        _ = chmod(scriptURL.path, 0o700)

        let start = Date()
        let provider = CodexProvider(timeoutSeconds: 10, testExecutablePath: scriptURL.path)
        let snap = try await provider.fetch()
        let elapsed = Date().timeIntervalSince(start)

        #expect(snap.groups.first?.windows.first?.remainingPercent == 75)
        // Must actively SIGTERM and reap well under 2.5 seconds (not hang 30s!)
        #expect(elapsed < 2.5)
    }

    @Test("R3-08 regression: CodexProvider captures fast-exit stderr reliably for auth classification")
    func codexCapturesFastExitStderr() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-err-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let scriptURL = dir.appendingPathComponent("mock-codex-auth-fail.sh")
        let script = """
        #!/bin/sh
        echo "Error: Unauthenticated - login required" >&2
        exit 1
        """
        try Data(script.utf8).write(to: scriptURL)
        _ = chmod(scriptURL.path, 0o700)

        let provider = CodexProvider(timeoutSeconds: 5, testExecutablePath: scriptURL.path)
        do {
            _ = try await provider.fetch()
            Issue.record("Expected authRequired error")
        } catch let err as ProviderError {
            #expect(err.kind == .authRequired)
        }
    }

    @Test("R3-18 regression: Ignores server-initiated JSON-RPC requests containing method with id 1 or 2")
    func ignoresServerInitiatedMethodRequests() throws {
        let serverReq = #"{"jsonrpc":"2.0","id":1,"method":"ping","params":{}}"#
        let outcome = try CodexProvider.parseJSONRPCLine(Data(serverReq.utf8))
        #expect(outcome == nil)
    }
}

// MARK: - Antigravity Parsing Tests

@Suite("AntigravityProvider Parsing")
struct AntigravityProviderTests {
    @Test("Extracts JSON even when noisy logs contain unmatched quotes and braces (R2-21)")
    func parseWithLogPrefixAndStrayQuotes() throws {
        let raw = """
        I1205 server.go:100 starting "unclosed quote and {unclosed brace
        I1205 server.go:101 status {pid: 123, mode: "cli"}
        {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
          {"name":"Gemini Models","description":"Models within this group: Gemini 4 Neon","buckets":[
            {"id":"g-w","window":"7d","remaining_fraction":0.94,"reset_time":"2026-12-13T00:59:00.500Z"},
            {"id":"g-5h","window":"5h","remaining_fraction":0.79,"reset_time":"2026-12-06T05:59:00Z"}
          ]},
          {"name":"Claude and GPT models","buckets":[
            {"id":"3p-24h","window":"24h","remaining_fraction":1.0,"reset_time":"1970-01-01T00:00:00Z"}
          ]}
        ]}}}
        """
        let snap = try AntigravityProvider.parseUsageOutput(raw)
        #expect(snap.groups.count == 1)
        #expect(snap.groups[0].title == "Gemini 模型")
        #expect(snap.groups[0].shortTitle == "Gemini")
        #expect(snap.groups[0].windows[0].shortLabel == "5小时")
        #expect(snap.groups[0].windows[0].remainingPercent == 79)
        #expect(snap.groups[0].windows[1].shortLabel == "每周")
        #expect(snap.groups[0].windows[1].remainingPercent == 94)
    }

    @Test("BL-003: Throws invalidResponse when Antigravity payload contains only Claude/GPT without Gemini")
    func rejectsNonGeminiOnlyResponse() {
        let raw = """
        {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
          {"name":"Claude and GPT models","buckets":[
            {"id":"3p-5h","window":"5h","remaining_fraction":0.8,"reset_time":"2030-01-01T00:00:00Z"}
          ]}
        ]}}}
        """
        do {
            _ = try AntigravityProvider.parseUsageOutput(raw)
            Issue.record("Expected invalidResponse when Gemini group is absent")
        } catch let err as ProviderError {
            #expect(err.kind == .invalidResponse)
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }

    @Test("Rejects non-SUCCESS status and classifies auth failures")
    func rejectsFailureStatus() {
        let raw = #"{"status":"ERROR","error":"Unauthenticated: please sign in"}"#
        do {
            _ = try AntigravityProvider.parseUsageOutput(raw)
            Issue.record("Expected ProviderError")
        } catch let err as ProviderError {
            #expect(err.kind == .authRequired)
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }

    @Test("Marks malformed reset_time as unknown instead of untouched")
    func malformedResetTimeIsUnknown() throws {
        let raw = """
        {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
          {"name":"Gemini Models","buckets":[
            {"id":"g-5h","window":"5h","remaining_fraction":0.5,"reset_time":"not-a-date"}
          ]}
        ]}}}
        """
        let snap = try AntigravityProvider.parseUsageOutput(raw)
        #expect(snap.groups[0].windows[0].resetState == .unknown)
    }

    @Test("R3-09 regression: Resists paired log braces + unclosed brace and >45 nested objects")
    func extractHandlesFalseLogBracesAndDeepNesting() throws {
        // Case A: paired non-JSON log object + unclosed `{` + multi-line JSON
        let caseA = """
        I1205 server.go:10 config {env: "prod"}
        I1205 server.go:11 open {broken
        {
          "status": "SUCCESS",
          "command": {
            "name": "usage",
            "data": {
              "groups": [
                {
                  "name": "Gemini Models",
                  "buckets": [
                    {"id": "g-5h", "window": "5h", "remaining_fraction": 0.88, "reset_time": "2026-12-06T05:59:00Z"}
                  ]
                }
              ]
            }
          }
        }
        """
        let snapA = try AntigravityProvider.parseUsageOutput(caseA)
        #expect(snapA.groups[0].windows[0].remainingPercent == 88)

        // Case B: 12 groups * 4 buckets = >55 `{` braces in multi-line JSON preceded by unclosed `{`
        let manyGroups = (0..<12).map { g in
            let buckets = (0..<4).map { b in
                "{\"id\":\"b-\(g)-\(b)\",\"window\":\"5h\",\"remaining_fraction\":0.5,\"reset_time\":\"1970-01-01T00:00:00Z\"}"
            }.joined(separator: ",\n")
            let name = g == 0 ? "Gemini Models" : "Group \(g)"
            return "{\n\"name\":\"\(name)\",\n\"buckets\":[\n\(buckets)\n]\n}"
        }.joined(separator: ",\n")
        let caseB = "LOG {unclosed\n{\n\"status\":\"SUCCESS\",\n\"command\":{\"name\":\"usage\",\"data\":{\"groups\":[\n\(manyGroups)\n]}}\n}"
        let snapB = try AntigravityProvider.parseUsageOutput(caseB)
        #expect(snapB.groups.count == 1)
        #expect(snapB.groups[0].shortTitle == "Gemini")
    }
}

// MARK: - Models, Sanitizer & Formatter Safety Tests

@Suite("Models, Sanitizer & QuotaFormatter")
struct SafetyAndFormattingTests {
    @Test("NaN and Infinity remainingFraction clamp safely to 0%")
    func nanClampsSafely() {
        let nanWin = QuotaWindow(id: "w1", label: "5小时", shortLabel: "5小时", remainingFraction: .nan, resetState: .untouched)
        let infWin = QuotaWindow(id: "w2", label: "5小时", shortLabel: "5小时", remainingFraction: .infinity, resetState: .untouched)
        #expect(nanWin.clampedFraction == 0.0)
        #expect(nanWin.remainingPercent == 0)
        #expect(infWin.clampedFraction == 0.0)
    }

    @Test("Extreme tampered Date does not crash QuotaFormatter")
    func extremeDateDoesNotCrash() {
        let hugeDate = Date(timeIntervalSince1970: 1e30)
        let text = QuotaFormatter.formatCountdown(for: .scheduled(hugeDate))
        #expect(text == "重置时间未知")
        let rel = QuotaFormatter.formatRelativeUpdated(hugeDate)
        #expect(rel == "尚未更新")
    }

    @Test("R2-05 regression: Sanitizer.sanitizeText enforces maxLength across newlines, leading spaces, and Emoji")
    func sanitizerMaxLengthAndGraphemes() {
        let flood = "A" + String(repeating: "\n", count: 50_000) + "B"
        let out = Sanitizer.sanitizeText(flood, maxLength: 10)
        #expect(out.count <= 10)
        #expect(out == "A B")

        let leadingSpaces = String(repeating: " ", count: 100) + "Codex"
        #expect(Sanitizer.sanitizeText(leadingSpaces, maxLength: 10) == "Codex")

        // Multi-scalar flag Emoji must not be split in half
        let flags = "🇺🇸🇯🇵🇨🇳"
        let truncated = Sanitizer.sanitizeText(flags, maxLength: 2)
        #expect(truncated == "🇺🇸🇯🇵")
    }

    @Test("R3-04 regression: Each redaction rule works independently without Cookie masking & covers 7 bypass classes")
    func sanitizerStripsAndRedactsAllSecretsIndependently() {
        let dirty = "\u{1B}[31mHello\u{1B}[0m \u{202E}World\u{0007}"
        #expect(Sanitizer.sanitizeText(dirty, maxLength: 64) == "Hello World")

        // Cookie rule must redact cookie pairs WITHOUT eating unrelated trailing diagnostic text
        let cookieLine = Sanitizer.redactSensitiveInfo("Cookie: sid=secret123; theme=dark trailing_error_code=503")
        #expect(!cookieLine.contains("secret123"))
        #expect(cookieLine.contains("trailing_error_code=503"))

        // Each credential class tested independently (zero masking blind spot, R3-04)
        let samples: [(String, String)] = [
            ("Authorization: Basic dXNlcjpwYXNz", "dXNlcjpwYXNz"),
            ("Authorization: Token tok_secret_987654", "tok_secret_987654"),
            (#""x-goog-api-key": "key_abcdef123456""#, "key_abcdef123456"),
            ("token ya29.a0AfH6SMBxSecretTokenValue", "a0AfH6SMBxSecretTokenValue"),
            ("refresh 1//0gSecretRefreshTokenValue12345", "0gSecretRefreshTokenValue12345"),
            ("socks5://alice@corp.com:superpass@proxy.local:1080", "superpass"),
            ("https://my_secret_token_val@proxy.local:8443", "my_secret_token_val"),
            (#"{"accessToken":"camel_secret_888"}"#, "camel_secret_888"),
            (#"rpc err: \"access_token\":\"escaped_secret_777\""#, "escaped_secret_777"),
            ("truncated eyJhbGciOiJIUzI1NiJ9.eyJlbWFpbCI6InRlc3RAZXhhbXBsZS5jb20ifQ", "eyJlbWFpbCI6"),
            ("failed at /users/koolee/private/key", "/users/koolee")
        ]
        for (input, forbidden) in samples {
            let out = Sanitizer.redactSensitiveInfo(input, maxLength: 280)
            #expect(!out.lowercased().contains(forbidden.lowercased()), "Leaked \(forbidden) in: \(out)")
        }
    }

    @Test("R2-22 regression: classifyFailure does not false-trigger authRequired on line number 401")
    func classifyFailureIgnoresLineNumber401() {
        let err = ProviderError.classifyFailure(provider: .antigravity, rawDetail: "E1205 server.go:401 pid 14012 exited")
        #expect(err.kind == .processFailed)

        let authErr = ProviderError.classifyFailure(provider: .antigravity, rawDetail: "HTTP/1.1 401 Unauthorized")
        #expect(authErr.kind == .authRequired)
    }

    @Test("R2-06 regression: Decodable enforces Sanitizer and group caps on untrusted cache JSON")
    func decodableEnforcesSanitizerAndCaps() throws {
        let rawGroups = (0..<25).map { idx in
            """
            {"id":"g-\(idx)\u{202E}","title":"Group \u{202E}\(idx)","shortTitle":"G\(idx)","windows":[
              {"id":"w-\(idx)","label":"5小时","shortLabel":"5小时","remainingFraction":0.5,"resetState":{"untouched":{}}}
            ]}
            """
        }.joined(separator: ",")
        let rawJSON = """
        {
          "providerID":"codex",
          "badges":[{"id":"b1","text":"Plus\\u202E","helpText":"tip\\u0007","tintHex":1096065}],
          "groups":[\(rawGroups)],
          "fetchedAt":1800000000
        }
        """
        let decoded = try JSONDecoder().decode(ProviderSnapshot.self, from: Data(rawJSON.utf8))
        #expect(decoded.groups.count == Sanitizer.maxGroupsPerProvider)
        #expect(!decoded.groups[0].title.contains("\u{202E}"))
        #expect(!decoded.badges[0].text.contains("\u{202E}"))
    }

    @Test("REV-DEAD: a v1.5.4 cache still carrying tintHex / subtitle / ordinaryUsageAllowed loads as before, and saving writes none of them back")
    func legacyDeadFieldsLoadAndAreDropped() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("accusagemonitor-deadfields-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = UsageCacheStore(directory: dir)
        store.saveSynchronously(CachedUsageData(snapshots: [:])) // creates the 0700 folder and 0600 file
        let url = try #require(store.cacheFileURL)
        let legacy = """
        {"schemaVersion":2,"savedAt":790000000,"snapshots":["codex",{
          "providerID":"codex","fetchedAt":790000000,"ordinaryUsageAllowed":true,
          "badges":[{"id":"codex-plan","text":"Plus","helpText":"Codex 订阅计划：Plus","tintHex":1096065}],
          "groups":[{"id":"codex-codex","title":"Codex 主额度","shortTitle":"Codex","subtitle":"gpt-5-codex","windows":[
            {"id":"codex-primary","label":"5小时额度","shortLabel":"5小时","remainingFraction":0.4,"resetState":{"untouched":{}}}
          ]}]
        }]}
        """
        try Data(legacy.utf8).write(to: url)
        #expect(chmod(url.path, 0o600) == 0)

        let loaded = try #require(store.load())
        let snap = try #require(loaded.snapshots[.codex])
        #expect(snap.badges.map(\.text) == ["Plus"])
        #expect(snap.groups.map(\.shortTitle) == ["Codex"])
        #expect(snap.groups.first?.windows.first?.remainingFraction == 0.4)

        store.saveSynchronously(loaded)
        let rewritten = try String(contentsOf: url, encoding: .utf8)
        for key in ["tintHex", "subtitle", "ordinaryUsageAllowed"] {
            #expect(!rewritten.contains(key), "\(key) is still written to the cache")
        }
        #expect(store.load() == loaded)
    }
}

// MARK: - CLIEnvironment & ProcessRunner Tests

@Suite("CLIEnvironment & ProcessRunner")
struct EnvironmentAndProcessTests {
    @Test("R2-08 regression: Rejects /tmp executables and symlinks pointing into /tmp")
    func rejectsUnsafePathsAndTempSymlinks() throws {
        #expect(CLIEnvironment.isSafeDirectory(".") == false)
        #expect(CLIEnvironment.isSafeDirectory("/tmp") == false)
        #expect(CLIEnvironment.validateExecutablePath("/tmp") == nil)
        #expect(CLIEnvironment.validateExecutablePath("/usr/bin/env") != nil)

        // Regular 0700 executable inside /tmp must still be rejected
        let tmpBin = URL(fileURLWithPath: "/tmp/accusagemonitor-evil-\(UUID().uuidString)")
        try Data("#!/bin/sh\necho hi\n".utf8).write(to: tmpBin)
        _ = chmod(tmpBin.path, 0o700)
        defer { try? FileManager.default.removeItem(at: tmpBin) }

        #expect(CLIEnvironment.validateExecutablePath(tmpBin.path) == nil)
    }

    @Test("R2-09 regression: Whitelisted environment strips secrets and supports extraSafePathDirs")
    func whitelistedEnvStripsSecretsAndKeepsExtraSafeDirs() {
        let source = [
            "HOME": "/Users/test",
            "OPENAI_API_KEY": "sk-secret",
            "DYLD_INSERT_LIBRARIES": "/tmp/evil.dylib",
            "NODE_OPTIONS": "--require /tmp/evil.js",
            "HTTPS_PROXY": "http://127.0.0.1:7890"
        ]
        let env = CLIEnvironment.whitelistedEnvironment(
            sourceEnv: source,
            extraSafePathDirs: ["/tmp", "/usr/bin"]
        )
        #expect(env["HOME"] == "/Users/test")
        #expect(env["HTTPS_PROXY"] == "http://127.0.0.1:7890")
        #expect(env["OPENAI_API_KEY"] == nil)
        #expect(env["DYLD_INSERT_LIBRARIES"] == nil)
        #expect(env["NODE_OPTIONS"] == nil)
        #expect(env["PATH"]?.hasPrefix("/usr/bin:/bin") == true)
        #expect(env["PATH"]?.contains("/tmp") == false)
    }

    @Test("BoundedDataBuffer enforces byte cap")
    func boundedBufferCapsBytes() {
        let buf = BoundedDataBuffer(maxBytes: 10)
        #expect(buf.append(Data("123456".utf8)) == false)
        #expect(buf.append(Data("78901234".utf8)) == true)
        let snap = buf.snapshot()
        #expect(snap.exceeded == true)
        #expect(snap.data.count == 10)
        #expect(String(data: snap.data, encoding: .utf8) == "1234567890")
    }

    @Test("ProcessRunner enforces stdout byte limit")
    func processRunnerEnforcesLimit() async {
        do {
            _ = try await ProcessRunner.runOneShot(
                executablePath: "/usr/bin/yes",
                arguments: ["A"],
                environment: CLIEnvironment.whitelistedEnvironment(),
                timeoutSeconds: 5,
                maxStdoutBytes: 2048
            )
            Issue.record("Expected outputLimitExceeded error")
        } catch let err as ProcessRunnerError {
            if case .outputLimitExceeded = err {
                // expected
            } else {
                Issue.record("Expected outputLimitExceeded, got \(err)")
            }
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test("R2-03 regression: ProcessRunner aborts promptly when the Task is cancelled before the child starts")
    func processRunnerCancelsPromptly() async {
        let start = Date()
        let task = Task {
            try await ProcessRunner.runOneShot(
                executablePath: "/bin/sleep",
                arguments: ["30"],
                environment: CLIEnvironment.whitelistedEnvironment(),
                timeoutSeconds: 30
            )
        }
        // Cancelled right away: covers the pre-start window (mid-run cancel and timeout are tested below).
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("Expected cancellation")
        } catch let err as ProcessRunnerError {
            if case .cancelled = err {
                // expected
            } else {
                Issue.record("Expected .cancelled, got \(err)")
            }
        } catch is CancellationError {
            // also acceptable
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        #expect(Date().timeIntervalSince(start) < 2.0)
    }

    /// Starts `/bin/sh` that records its PID, ignores SIGTERM, then `exec`s `sleep 30` (the ignored SIGTERM survives
    /// `exec`, so only SIGKILL ends it and no orphan is left behind).
    private static func stubbornSleeperArguments(pidFile: URL) -> [String] {
        ["-c", "echo $$ > '\(pidFile.path)'; trap '' TERM; exec /bin/sleep 30"]
    }

    private static func waitForPID(in file: URL, deadline: TimeInterval = 5) async -> pid_t? {
        let end = Date().addingTimeInterval(deadline)
        while Date() < end {
            if let text = try? String(contentsOf: file, encoding: .utf8),
               let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                return pid
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return nil
    }

    @Test("QUAL-3: cancelling while the child runs returns .cancelled promptly, escalating to SIGKILL and reaping the child")
    func processRunnerCancelsMidRunAndReaps() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("um-pr-cancel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let pidFile = dir.appendingPathComponent("pid")

        let task = Task {
            try await ProcessRunner.runOneShot(
                executablePath: "/bin/sh",
                arguments: Self.stubbornSleeperArguments(pidFile: pidFile),
                environment: CLIEnvironment.whitelistedEnvironment(),
                timeoutSeconds: 30
            )
        }
        let pid = try #require(await Self.waitForPID(in: pidFile))
        #expect(kill(pid, 0) == 0) // really running before we cancel

        let cancelledAt = Date()
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("Expected cancellation")
        } catch let err as ProcessRunnerError {
            guard case .cancelled = err else {
                Issue.record("Expected .cancelled, got \(err)")
                return
            }
        }
        #expect(Date().timeIntervalSince(cancelledAt) < 3.0)
        #expect(kill(pid, 0) == -1 && errno == ESRCH) // killed and reaped, not a zombie
    }

    @Test("QUAL-3: a child that outlives the timeout and ignores SIGTERM ends with .timeout and is killed and reaped")
    func processRunnerTimesOutAndReaps() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("um-pr-timeout-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let pidFile = dir.appendingPathComponent("pid")

        let start = Date()
        do {
            _ = try await ProcessRunner.runOneShot(
                executablePath: "/bin/sh",
                arguments: Self.stubbornSleeperArguments(pidFile: pidFile),
                environment: CLIEnvironment.whitelistedEnvironment(),
                timeoutSeconds: 0.5
            )
            Issue.record("Expected timeout")
        } catch let err as ProcessRunnerError {
            guard case .timeout = err else {
                Issue.record("Expected .timeout, got \(err)")
                return
            }
        }
        #expect(Date().timeIntervalSince(start) < 3.0)
        let pid = try #require(await Self.waitForPID(in: pidFile, deadline: 0.5))
        #expect(kill(pid, 0) == -1 && errno == ESRCH)
    }
}

// MARK: - Cache Store & Window Geometry Tests

@Suite("UsageCacheStore & WindowGeometry")
struct CacheAndGeometryTests {
    @Test("R2-11 & R2-06 regression: Cache enforces 0700/0600, recovers after dir deletion, and clamps future timestamps")
    func cachePermissionsRecoveryAndFutureTimestamp() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("accusagemonitor-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = UsageCacheStore(directory: dir)
        let futureSnap = ProviderSnapshot(
            providerID: .codex,
            groups: [
                QuotaGroup(
                    id: "g1",
                    title: "Codex",
                    windows: [QuotaWindow(id: "w1", label: "5小时", shortLabel: "5小时", remainingFraction: 0.75, resetState: .untouched)]
                )
            ],
            fetchedAt: Date().addingTimeInterval(86_400 * 365) // tampered 1 year in future
        )
        store.saveAsync(CachedUsageData(snapshots: [.codex: futureSnap]))
        store.saveSynchronously(CachedUsageData(snapshots: [.codex: futureSnap]))

        var dirSt = stat()
        #expect(stat(dir.path, &dirSt) == 0)
        #expect((dirSt.st_mode & 0o777) == 0o700)

        let fileURL = try #require(store.cacheFileURL)
        var fileSt = stat()
        #expect(stat(fileURL.path, &fileSt) == 0)
        #expect((fileSt.st_mode & 0o777) == 0o600)

        let loaded = try #require(store.load())
        let loadedSnap = try #require(loaded.snapshots[.codex])
        #expect(loadedSnap.groups.first?.windows.first?.remainingPercent == 75)
        // Future fetchedAt must be sanitized to distantPast so staleness check triggers refresh
        #expect(loadedSnap.fetchedAt < Date())

        // Delete cache directory at runtime and verify subsequent save recovers cleanly (R2-11)
        try FileManager.default.removeItem(at: dir)
        store.saveSynchronously(CachedUsageData(snapshots: [.codex: futureSnap]))
        #expect(FileManager.default.fileExists(atPath: fileURL.path))

        // Corrupt file should be auto-removed
        try Data("{corrupt".utf8).write(to: fileURL)
        #expect(store.load() == nil)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
    }

    @Test("R3-05 regression: UsageCacheStore rejects symlinked cacheDirectory without deleting target files")
    func cacheRejectsSymlinkedDirectory() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("accusagemonitor-symlink-dir-\(UUID().uuidString)", isDirectory: true)
        let realDir = base.appendingPathComponent("real", isDirectory: true)
        let linkDir = base.appendingPathComponent("link", isDirectory: true)
        try FileManager.default.createDirectory(at: realDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        // Place an innocent file named cache.json inside realDir
        let innocentFile = realDir.appendingPathComponent("cache.json")
        try Data("do-not-delete".utf8).write(to: innocentFile)
        _ = chmod(innocentFile.path, 0o600)

        try FileManager.default.createSymbolicLink(at: linkDir, withDestinationURL: realDir)

        let store = UsageCacheStore(directory: linkDir)
        #expect(store.load() == nil)
        // Must NOT have unlinked innocentFile through the symlinked directory!
        #expect(FileManager.default.fileExists(atPath: innocentFile.path))
    }

    @Test("WindowGeometry picks screen by largest intersection and handles oversized frame safely")
    func windowGeometryMultiScreen() {
        let left = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let right = CGRect(x: 1440, y: 0, width: 1920, height: 1080)

        let mostlyRight = CGRect(x: 1420, y: 500, width: 360, height: 300)
        let clampedRight = WindowGeometry.clampedFrame(mostlyRight, screens: [left, right], fallbackScreen: left)
        #expect(clampedRight.minX >= right.minX)

        let tiny = CGRect(x: 0, y: 0, width: 300, height: 250)
        let big = CGRect(x: 50, y: 50, width: 360, height: 400)
        let clampedBig = WindowGeometry.clampedFrame(big, screens: [tiny], fallbackScreen: tiny)
        #expect(clampedBig.origin.x == -30)
        #expect(clampedBig.maxY <= tiny.maxY)
    }
}

// MARK: - UsageStore Concurrency, Partial Failure & Preferences Tests

private struct MockProvider: UsageProvider {
    let id: ProviderID
    let result: Result<ProviderSnapshot, ProviderError>

    func fetch() async throws -> ProviderSnapshot {
        switch result {
        case let .success(snap): return snap
        case let .failure(err): throw err
        }
    }
}

@Suite("UsageStore & AppPreferences")
struct UsageStoreTests {
    @MainActor
    @Test("BL-001: Tracks partial failure accurately and shows only 5-hour percent in menu bar")
    func partialFailureAndMenuBarSummary() async {
        let testDefaults = TestDefaults()
        let defaults = testDefaults.defaults
        defer { testDefaults.remove() }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("accusagemonitor-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let prefs = AppPreferences(defaults: defaults)
        prefs.refreshIntervalMinutes = -5
        #expect(prefs.refreshIntervalMinutes == 1)

        let agySnap = ProviderSnapshot(
            providerID: .antigravity,
            groups: [
                QuotaGroup(
                    id: "g-gem",
                    title: "Gemini",
                    windows: [
                        QuotaWindow(id: "w-5h", label: "5小时额度", shortLabel: "5小时", remainingFraction: 0.90, resetState: .untouched, windowMinutes: 300),
                        QuotaWindow(id: "w-7d", label: "每周额度", shortLabel: "每周", remainingFraction: 0.12, resetState: .untouched, windowMinutes: 10_080)
                    ]
                ),
                QuotaGroup(
                    id: "g-extra",
                    title: "Extra",
                    windows: [QuotaWindow(id: "w2", label: "5小时额度", shortLabel: "5小时", remainingFraction: 0.05, resetState: .untouched, windowMinutes: 300)]
                )
            ]
        )

        let codexErr = ProviderError(provider: .codex, kind: .timeout, userMessage: "读取 Codex 额度超时")

        let store = UsageStore(
            providers: [
                MockProvider(id: .codex, result: .failure(codexErr)),
                MockProvider(id: .antigravity, result: .success(agySnap))
            ],
            preferences: prefs,
            cacheStore: UsageCacheStore(directory: tempDir),
            autoStartTimers: false
        )

        store.refreshAll(force: true)
        for _ in 0..<50 where store.isAnyRefreshing {
            try? await Task.sleep(for: .milliseconds(20))
        }

        #expect(store.failedProviderIDs == [.codex])
        #expect(store.state(for: .codex).status.error?.kind == .timeout)
        #expect(store.state(for: .antigravity).snapshot?.fiveHourRemainingPercent == 90)
        #expect(store.stripFiveHourText == "Codex ! · Agy 90%")
        // BL-016: a single failing service is named in the shared status line.
        #expect(store.headerStatusText.hasPrefix("Codex 异常 · "))

        store.shutdown()
    }

    @Test("R3-03: isSafeDirectory rejects non-admin group-writable ancestor directory")
    func safeDirectoryRejectsGroupWritableStaffAncestor() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("um-r303-\(UUID().uuidString)", isDirectory: true)
        let groupWritableParent = base.appendingPathComponent("parent", isDirectory: true)
        let safeChild = groupWritableParent.appendingPathComponent("child", isDirectory: true)
        try FileManager.default.createDirectory(at: safeChild, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        // Ensure parent has 0755 first -> valid with allowTempForTesting.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: groupWritableParent.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: safeChild.path)
        #expect(CLIEnvironment.isSafeDirectory(safeChild.path, allowTempForTesting: true) == true)

        // Making ancestor 0775 under current user's default group (typically staff gid=20, not 0/80) must reject child.
        try FileManager.default.setAttributes([.posixPermissions: 0o775], ofItemAtPath: groupWritableParent.path)
        var st = stat()
        if stat(groupWritableParent.path, &st) == 0 && st.st_gid != 0 && st.st_gid != 80 {
            #expect(CLIEnvironment.isSafeDirectory(safeChild.path, allowTempForTesting: true) == false)
        }
    }

    @Test("R3-10: resolveWithSafeDirs preserves both symlink parent dir and resolved target dir")
    func resolveWithSafeDirsPreservesSymlinkParent() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("um-r310-\(UUID().uuidString)", isDirectory: true)
        let binDir = base.appendingPathComponent("bin", isDirectory: true)
        let targetDir = base.appendingPathComponent("lib/pkg/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let targetExe = targetDir.appendingPathComponent("tool.js")
        try "#!/bin/sh\necho ok\n".write(to: targetExe, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: targetExe.path)

        let symlinkExe = binDir.appendingPathComponent("tool")
        try FileManager.default.createSymbolicLink(at: symlinkExe, withDestinationURL: targetExe)

        let resolved = CLIEnvironment.resolveWithSafeDirs(candidate: symlinkExe.path, allowTempForTesting: true)
        #expect(resolved != nil)
        #expect(resolved?.executablePath == targetExe.resolvingSymlinksInPath().path)
        let expectedBin = binDir.resolvingSymlinksInPath().path
        let expectedTarget = targetDir.resolvingSymlinksInPath().path
        // Both the symlink's parent dir (with sibling node) and the target's dir must be present.
        let dirs = resolved?.extraSafePathDirs.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path } ?? []
        #expect(dirs.contains(expectedBin))
        #expect(dirs.contains(expectedTarget))
    }

    @Test("R3-07: cancelInFlightRefreshes cancels slow provider and clears refreshing without error")
    @MainActor
    func cancelInFlightRefreshesClearsState() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("um-r307-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let testDefaults = TestDefaults()
        let defaults = testDefaults.defaults
        defer { testDefaults.remove() }
        let prefs = AppPreferences(defaults: defaults)

        struct SlowMockProvider: UsageProvider {
            let id: ProviderID = .codex
            func fetch() async throws -> ProviderSnapshot {
                try await Task.sleep(for: .seconds(10))
                return ProviderSnapshot(providerID: .codex, groups: [], fetchedAt: Date())
            }
        }

        let store = UsageStore(
            providers: [SlowMockProvider()],
            preferences: prefs,
            cacheStore: UsageCacheStore(directory: tempDir),
            autoStartTimers: false
        )

        store.refreshAll(force: true)
        try? await Task.sleep(for: .milliseconds(30))
        #expect(store.state(for: .codex).isRefreshing == true)

        store.cancelInFlightRefreshes()
        #expect(store.state(for: .codex).isRefreshing == false)
        #expect(store.state(for: .codex).status.error == nil)

        store.shutdown()
    }
}

// MARK: - Round-4 Comprehensive Regression Suite

@Suite("Round-4 Regression Suite")
struct Round4RegressionTests {
    @Test("R4-04: CodexProvider drainStderrBounded terminates promptly under continuous stderr spam")
    func codexContinuousStderrSpamBounded() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("um-r404-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let script = dir.appendingPathComponent("spam-codex.sh")
        // Close stdout immediately (EOF) while continuously spamming stderr beyond 16 KB.
        let body = """
        #!/bin/sh
        exec 1>&-
        i=0
        while [ $i -lt 5000 ]; do
          echo "continuous stderr spam line $i with extra padding text 0123456789abcdef" >&2
          i=$((i + 1))
        done
        exit 1
        """
        try body.write(to: script, atomically: true, encoding: .utf8)
        _ = chmod(script.path, 0o755)

        let start = Date()
        let provider = CodexProvider(timeoutSeconds: 5.0, testExecutablePath: script.path)
        do {
            _ = try await provider.fetch()
            Issue.record("Expected failure from spam script")
        } catch {
            // Expected failure
        }
        #expect(Date().timeIntervalSince(start) < 2.0)
    }

    @Test("R4-05 & R4-13: CodexProvider handles live Task cancellation and timeout accurately")
    func codexCancelAndTimeout() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("um-r405-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let script = dir.appendingPathComponent("hang-codex.sh")
        try "#!/bin/sh\nsleep 30\n".write(to: script, atomically: true, encoding: .utf8)
        _ = chmod(script.path, 0o755)

        // 1. Mid-run Task.cancel() must map to .cancelled promptly.
        let cancelStart = Date()
        let task = Task {
            let p = CodexProvider(timeoutSeconds: 10.0, testExecutablePath: script.path)
            return try await p.fetch()
        }
        try? await Task.sleep(for: .milliseconds(60))
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("Expected cancellation")
        } catch let err as ProviderError {
            #expect(err.kind == .cancelled)
        } catch is CancellationError {
            // acceptable
        }
        #expect(Date().timeIntervalSince(cancelStart) < 2.0)

        // 2. Short timeout must map to .timeout promptly.
        let timeoutStart = Date()
        let timeoutProvider = CodexProvider(timeoutSeconds: 0.35, testExecutablePath: script.path)
        do {
            _ = try await timeoutProvider.fetch()
            Issue.record("Expected timeout")
        } catch let err as ProviderError {
            #expect(err.kind == .timeout)
        }
        #expect(Date().timeIntervalSince(timeoutStart) < 2.0)
    }

    @Test("R4-06: ProcessRunner single-threaded poll bounds post-exit grandchild pipe drain")
    func processRunnerGrandchildPipeDrainBounded() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("um-r406-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let script = dir.appendingPathComponent("grandchild.sh")
        let body = """
        #!/bin/sh
        echo "parent-output"
        /bin/sleep 4 &
        exit 0
        """
        try body.write(to: script, atomically: true, encoding: .utf8)
        _ = chmod(script.path, 0o755)

        let start = Date()
        let res = try await ProcessRunner.runOneShot(
            executablePath: script.path,
            arguments: [],
            environment: CLIEnvironment.whitelistedEnvironment(),
            timeoutSeconds: 5.0
        )
        let elapsed = Date().timeIntervalSince(start)
        #expect(res.exitCode == 0)
        #expect(String(data: res.stdout, encoding: .utf8)?.contains("parent-output") == true)
        #expect(elapsed < 2.0)
    }

    @Test("R4-07: CLIEnvironment rejects /tmp symlink to safe dir and rejects NSTemporaryDirectory executables")
    func cliEnvironmentRejectsTempSymlinkAndVarFolders() throws {
        let tmpLink = URL(fileURLWithPath: "/tmp/um-r407-link-\(UUID().uuidString)")
        try FileManager.default.createSymbolicLink(at: tmpLink, withDestinationURL: URL(fileURLWithPath: "/usr/bin"))
        defer { try? FileManager.default.removeItem(at: tmpLink) }

        #expect(CLIEnvironment.isSafeDirectory(tmpLink.path) == false)
        let env = CLIEnvironment.whitelistedEnvironment(extraSafePathDirs: [tmpLink.path])
        #expect(env["PATH"]?.contains(tmpLink.path) == false)

        // Executable inside NSTemporaryDirectory() (/var/folders/.../T/) must be rejected when allowTempForTesting == false.
        let varFolderExe = FileManager.default.temporaryDirectory
            .appendingPathComponent("um-r407-exe-\(UUID().uuidString)")
        try "#!/bin/sh\necho hi\n".write(to: varFolderExe, atomically: true, encoding: .utf8)
        _ = chmod(varFolderExe.path, 0o700)
        defer { try? FileManager.default.removeItem(at: varFolderExe) }

        #expect(CLIEnvironment.validateExecutablePath(varFolderExe.path) == nil)
    }

    @Test("R4-08 & R4-18: Sanitizer redacts all 12 bypass classes and validates bundle identifiers")
    func sanitizerRedactsR4BypassClassesAndValidatesBundleID() {
        let samples: [(String, String)] = [
            (#"{"Authorization": "Bearer secret_json_bearer_999"}"#, "secret_json_bearer_999"),
            (#"{"Authorization": "Token secret_json_token_999"}"#, "secret_json_token_999"),
            (#"{"Proxy-Authorization": "Basic dXNlcjpwYXNzMTIzNA=="}"#, "dXNlcjpwYXNzMTIzNA=="),
            (#"Authorization: Digest username="u", response="0123456789abcdef0123456789abcdef""#, "0123456789abcdef0123456789abcdef"),
            (#"{"Cookie": "sid=cookie_json_secret_123; theme=dark"}"#, "cookie_json_secret_123"),
            (#"Cookie: "sid=cookie_quoted_secret_456""#, "cookie_quoted_secret_456"),
            (#"{\"x-goog-api-key\":\"escaped_goog_key_789\"}"#, "escaped_goog_key_789"),
            (#"{\"x-api-key\":\"escaped_x_api_key_789\"}"#, "escaped_x_api_key_789"),
            (#"{"access_token":"truncated_unclosed_tok_987654"#, "truncated_unclosed_tok_987654"),
            ("https://api.example.com/v1?client_secret=qs_secret_111&id_token=qs_id_222", "qs_secret_111"),
            ("failed auth_token=bare_auth_333 client_secret=bare_secret_444", "bare_secret_444"),
            ("proxy=socks4a://user:socks_pass_555@127.0.0.1:1080", "socks_pass_555")
        ]
        for (raw, leaked) in samples {
            let out = Sanitizer.redactSensitiveInfo(raw, maxLength: 400)
            #expect(!out.contains(leaked), "Leaked secret '\(leaked)' in: \(out)")
        }

        // Verify unquoted Cookie still does NOT swallow trailing diagnostic context.
        let cookieDiag = Sanitizer.redactSensitiveInfo("Cookie: sid=abc123; pref=1 trailing_error_code=503", maxLength: 300)
        #expect(!cookieDiag.contains("abc123"))
        #expect(cookieDiag.contains("trailing_error_code=503"))

        // Bundle identifier validation (R4-18)
        #expect(Sanitizer.validatedBundleIdentifier("com.koolee.Usage-Monitor.2") == "com.koolee.Usage-Monitor.2")
        #expect(Sanitizer.validatedBundleIdentifier("../evil/path") == "com.koolee.accusagemonitor")
        #expect(Sanitizer.validatedBundleIdentifier("com..bad") == "com.koolee.accusagemonitor")
        #expect(Sanitizer.validatedBundleIdentifier("com.bad space") == "com.koolee.accusagemonitor")
    }

    @Test("R4-09 & R4-13: UsageCacheStore rejects group-accessible dir, 0644 file, symlink target, and >512KB payloads")
    func cacheStoreHardenedBoundaries() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("um-r409-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let dir = base.appendingPathComponent("cache", isDirectory: true)
        let store = UsageCacheStore(directory: dir)
        let snap = ProviderSnapshot(
            providerID: .codex,
            groups: [QuotaGroup(id: "g", title: "C", windows: [QuotaWindow(id: "w", label: "5h", shortLabel: "5h", remainingFraction: 0.5, resetState: .untouched)])],
            fetchedAt: Date()
        )
        store.saveSynchronously(CachedUsageData(snapshots: [.codex: snap]))
        let fileURL = try #require(store.cacheFileURL)

        // 1. Permissive directory (0755/0770) must be rejected by load().
        _ = chmod(dir.path, 0o770)
        #expect(store.load() == nil)
        _ = chmod(dir.path, 0o700)
        #expect(store.load() != nil)

        // 2. Permissive file (0644) must be rejected & removed by load().
        _ = chmod(fileURL.path, 0o644)
        #expect(store.load() == nil)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))

        // 3. Oversized (>512KB) file on disk must be rejected & removed by load().
        let oversized = Data(repeating: 0x20, count: Int(UsageCacheStore.maxCacheBytes) + 128)
        try oversized.write(to: fileURL)
        _ = chmod(fileURL.path, 0o600)
        #expect(store.load() == nil)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))

        // 4. Symlink at cache.json path must not be overwritten by saveSynchronously().
        let victim = base.appendingPathComponent("victim.txt")
        try "keep-me".write(to: victim, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: fileURL, withDestinationURL: victim)
        store.saveSynchronously(CachedUsageData(snapshots: [.codex: snap]))
        #expect(try String(contentsOf: victim, encoding: .utf8) == "keep-me")
    }

    @Test("R4-13, R4-15 & R4-17: AntigravityProvider live fetch, ISO8601 reset_time, plain-text stdout error, and 500KB pathological cap")
    func antigravityLiveFetchAndPathologicalPerformance() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("um-r413-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Valid mock CLI output with ISO8601 reset_time -> .scheduled(Date)
        let okScript = dir.appendingPathComponent("agy-ok.sh")
        let okBody = """
        #!/bin/sh
        cat <<'EOF'
        {"status":"SUCCESS","command":{"data":{"groups":[{"name":"Gemini","description":"Gemini 2.5","buckets":[{"id":"b1","window":"5h","remaining_fraction":0.62,"reset_time":"2030-01-15T12:30:00Z"}]}]}}}
        EOF
        """
        try okBody.write(to: okScript, atomically: true, encoding: .utf8)
        _ = chmod(okScript.path, 0o755)

        let okProvider = AntigravityProvider(timeoutSeconds: 5.0, testExecutablePath: okScript.path)
        let snap = try await okProvider.fetch()
        let firstWin = try #require(snap.groups.first?.windows.first)
        #expect(firstWin.remainingPercent == 62)
        if case .scheduled = firstWin.resetState {
            // expected ISO8601 scheduled Date
        } else {
            Issue.record("Expected .scheduled resetState for ISO8601 timestamp, got \(firstWin.resetState)")
        }

        // 2. Non-zero exit with empty stderr and plain-text stdout auth error (R4-15)
        let errScript = dir.appendingPathComponent("agy-plain-err.sh")
        try "#!/bin/sh\necho \"Not authenticated: please run agy login\"\nexit 1\n".write(to: errScript, atomically: true, encoding: .utf8)
        _ = chmod(errScript.path, 0o755)

        let errProvider = AntigravityProvider(timeoutSeconds: 5.0, testExecutablePath: errScript.path)
        do {
            _ = try await errProvider.fetch()
            Issue.record("Expected authRequired error")
        } catch let err as ProviderError {
            #expect(err.kind == .authRequired)
        }

        // 3. 500 KB pathological payload with 512 `{` and broken tail must complete well under 1.0s (R4-17)
        let pathological = String(repeating: "{", count: 512)
            + String(repeating: "a", count: 500_000)
            + "\"status\": broken}"
        let t0 = Date()
        let extracted = AntigravityProvider.extractLastJSONObject(from: pathological)
        #expect(extracted == nil)
        #expect(Date().timeIntervalSince(t0) < 1.0)
    }

    @Test("R4-13 & R4-14: UsageStore generation guards out-of-order responses and cancelInFlightRefreshes persists dirty cache")
    @MainActor
    func usageStoreGenerationGuardAndDirtyCacheFlush() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("um-r414-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let testDefaults = TestDefaults()
        let defaults = testDefaults.defaults
        defer { testDefaults.remove() }
        let prefs = AppPreferences(defaults: defaults)
        let cacheStore = UsageCacheStore(directory: dir)

        let fastSnap = ProviderSnapshot(
            providerID: .codex,
            groups: [QuotaGroup(id: "g", title: "C", windows: [QuotaWindow(id: "w", label: "5h", shortLabel: "5h", remainingFraction: 0.88, resetState: .untouched)])],
            fetchedAt: Date()
        )
        struct FastCodex: UsageProvider {
            let id: ProviderID = .codex
            let snap: ProviderSnapshot
            func fetch() async throws -> ProviderSnapshot { snap }
        }
        struct SlowAgy: UsageProvider {
            let id: ProviderID = .antigravity
            func fetch() async throws -> ProviderSnapshot {
                try await Task.sleep(for: .seconds(10))
                return ProviderSnapshot(providerID: .antigravity, groups: [], fetchedAt: Date())
            }
        }

        let store = UsageStore(
            providers: [FastCodex(snap: fastSnap), SlowAgy()],
            preferences: prefs,
            cacheStore: cacheStore,
            autoStartTimers: false
        )

        var completedIDs: [ProviderID] = []
        store.onProviderRefreshCompleted = { id, _ in completedIDs.append(id) }

        store.refreshAll(force: true)
        for _ in 0..<40 where store.state(for: .codex).isRefreshing {
            try? await Task.sleep(for: .milliseconds(15))
        }
        #expect(completedIDs == [.codex])
        #expect(store.state(for: .antigravity).isRefreshing == true)

        // Canceling slow Agy while Codex already succeeded must persist Codex's dirty cache to disk (R4-14).
        store.cancelInFlightRefreshes()
        let diskLoaded = cacheStore.load()
        #expect(diskLoaded?.snapshots[.codex]?.fiveHourRemainingPercent == 88)

        // Generation guard: stale slow fetch must NOT overwrite a newer forced refresh result.
        final class CounterProvider: UsageProvider, @unchecked Sendable {
            let id: ProviderID = .codex
            private let lock = NSLock()
            private var callCount = 0
            func fetch() async throws -> ProviderSnapshot {
                let n: Int = lock.withLock {
                    callCount += 1
                    return callCount
                }
                if n == 1 {
                    try? await Task.sleep(for: .milliseconds(120))
                    return ProviderSnapshot(
                        providerID: .codex,
                        groups: [QuotaGroup(id: "g", title: "C", windows: [QuotaWindow(id: "w", label: "5h", shortLabel: "5h", remainingFraction: 0.11, resetState: .untouched)])],
                        fetchedAt: Date()
                    )
                }
                return ProviderSnapshot(
                    providerID: .codex,
                    groups: [QuotaGroup(id: "g", title: "C", windows: [QuotaWindow(id: "w", label: "5h", shortLabel: "5h", remainingFraction: 0.99, resetState: .untouched)])],
                    fetchedAt: Date()
                )
            }
        }

        let genStore = UsageStore(
            providers: [CounterProvider()],
            preferences: prefs,
            cacheStore: UsageCacheStore(directory: dir),
            autoStartTimers: false
        )
        genStore.refreshProvider(.codex, force: true)
        try? await Task.sleep(for: .milliseconds(20))
        genStore.refreshProvider(.codex, force: true)
        try? await Task.sleep(for: .milliseconds(200))
        #expect(genStore.state(for: .codex).snapshot?.fiveHourRemainingPercent == 99)

        store.shutdown()
        genStore.shutdown()
    }
}

// MARK: - Multi-Provider Menu Bar Suite

@Suite("Multi-Provider Menu Bar, Preferences & Classification")
struct MultiProviderMenuBarTests {
    @Test("AntigravityProvider parses optional subscription tier and reset credits when present")
    func antigravityOptionalBadges() throws {
        let json = """
        {"status":"SUCCESS","command":{"data":{"tier":"ultra","reset_credits":3,"groups":[{"name":"Gemini Models","buckets":[{"id":"b1","window":"5h","remaining_fraction":0.8,"reset_time":"2030-01-01T00:00:00Z"}]}]}}}
        """
        let snap = try AntigravityProvider.parseUsageOutput(json)
        #expect(snap.badges.map(\.text) == ["Ultra", "↻×3"])
    }

    @Test("Three-provider menu bar strip lists Codex / Claude / Agy in order")
    @MainActor
    func threeProviderMenuBarSummary() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("um-3prov-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let testDefaults = TestDefaults()
        let defaults = testDefaults.defaults
        defer { testDefaults.remove() }
        let prefs = AppPreferences(defaults: defaults)

        struct StaticMock: UsageProvider {
            let id: ProviderID
            let fraction: Double
            func fetch() async throws -> ProviderSnapshot {
                ProviderSnapshot(
                    providerID: id,
                    groups: [QuotaGroup(id: "g-\(id.rawValue)", title: id.displayName, windows: [
                        QuotaWindow(id: "w1", label: "5小时额度", shortLabel: "5小时", remainingFraction: fraction, resetState: .untouched)
                    ])],
                    fetchedAt: Date()
                )
            }
        }

        let store = UsageStore(
            providers: [
                StaticMock(id: .codex, fraction: 0.45),
                StaticMock(id: .claudeCode, fraction: 0.82),
                StaticMock(id: .antigravity, fraction: 0.90)
            ],
            preferences: prefs,
            cacheStore: UsageCacheStore(directory: dir),
            autoStartTimers: false
        )

        store.refreshAll(force: true)
        for _ in 0..<50 where store.isAnyRefreshing {
            try? await Task.sleep(for: .milliseconds(20))
        }

        #expect(store.stripFiveHourText == "Codex 45% · Claude 82% · Agy 90%")
        store.shutdown()
    }

    @Test("AppPreferences persists enabledProviders across default, subset, empty set, and unknown raw values")
    @MainActor
    func enabledProvidersPersistenceEdgeCases() {
        let testDefaults = TestDefaults()
        let defaults = testDefaults.defaults
        defer { testDefaults.remove() }

        // 1. Fresh defaults -> all 3 providers enabled
        let p1 = AppPreferences(defaults: defaults)
        #expect(p1.enabledProviders == Set(ProviderID.allCases))

        // 2. Subset persisted and reloaded
        p1.setProvider(.claudeCode, enabled: false)
        let p2 = AppPreferences(defaults: defaults)
        #expect(p2.enabledProviders == [.codex, .antigravity])
        #expect(AppPreferences.loadPersistedEnabledProviders(defaults: defaults) == [.codex, .antigravity])

        // 3. Explicit empty set persisted and reloaded (must NOT snap back to all)
        p2.enabledProviders = []
        let p3 = AppPreferences(defaults: defaults)
        #expect(p3.enabledProviders.isEmpty)
        #expect(AppPreferences.loadPersistedEnabledProviders(defaults: defaults).isEmpty)

        // 4. Corrupted / unknown raw strings safely filtered
        defaults.set(["unknown_service", "codex"], forKey: AppPreferences.Keys.enabledProviders)
        let p4 = AppPreferences(defaults: defaults)
        #expect(p4.enabledProviders == [.codex])
    }

    @Test("Disabled providers receive ZERO requests, cancel in-flight fetches, and suppress stale errors across 0/1/2/3 combinations")
    @MainActor
    func disabledProvidersStopRequestsAndHandleAllCombinations() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("um-toggle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let testDefaults = TestDefaults()
        let defaults = testDefaults.defaults
        defer { testDefaults.remove() }
        let prefs = AppPreferences(defaults: defaults)

        final class SpyProvider: UsageProvider, @unchecked Sendable {
            let id: ProviderID
            let fraction: Double
            let failWithAuth: Bool
            let delayMs: Int
            private let lock = NSLock()
            private var _calls = 0

            init(id: ProviderID, fraction: Double = 0.5, failWithAuth: Bool = false, delayMs: Int = 0) {
                self.id = id
                self.fraction = fraction
                self.failWithAuth = failWithAuth
                self.delayMs = delayMs
            }

            var calls: Int { lock.withLock { _calls } }

            func fetch() async throws -> ProviderSnapshot {
                lock.withLock { _calls += 1 }
                if delayMs > 0 {
                    try await Task.sleep(for: .milliseconds(delayMs))
                }
                if failWithAuth {
                    throw ProviderError(provider: id, kind: .authRequired, userMessage: "\(id.displayName) 未登录")
                }
                return ProviderSnapshot(
                    providerID: id,
                    groups: [QuotaGroup(id: "g-\(id.rawValue)", title: id.displayName, windows: [
                        QuotaWindow(id: "w1", label: "5小时额度", shortLabel: "5小时", remainingFraction: fraction, resetState: .untouched)
                    ])],
                    fetchedAt: Date()
                )
            }
        }

        let codexSpy = SpyProvider(id: .codex, fraction: 0.70)
        let claudeSpy = SpyProvider(id: .claudeCode, failWithAuth: true)
        let agySpy = SpyProvider(id: .antigravity, fraction: 0.90)

        // Start with Claude Code disabled BEFORE first refresh -> must NEVER call claudeSpy.fetch()
        prefs.setProvider(.claudeCode, enabled: false)

        let store = UsageStore(
            providers: [codexSpy, claudeSpy, agySpy],
            preferences: prefs,
            cacheStore: UsageCacheStore(directory: dir),
            autoStartTimers: false
        )

        store.refreshAll(force: true)
        store.refreshProvider(.claudeCode, force: true) // direct call on disabled provider must also no-op
        for _ in 0..<40 where store.isAnyRefreshing {
            try? await Task.sleep(for: .milliseconds(15))
        }

        #expect(codexSpy.calls == 1)
        #expect(agySpy.calls == 1)
        #expect(claudeSpy.calls == 0)
        #expect(store.enabledProviderOrder == [.codex, .antigravity])
        #expect(store.hasAnyError == false)
        #expect(store.stripFiveHourText == "Codex 70% · Agy 90%")

        // Re-enable Claude Code -> triggers fetch ONLY for Claude Code, surfaces its auth error
        store.setProviderEnabled(.claudeCode, enabled: true, refreshIfEnabled: true)
        for _ in 0..<40 where store.isAnyRefreshing {
            try? await Task.sleep(for: .milliseconds(15))
        }
        #expect(claudeSpy.calls == 1)
        #expect(codexSpy.calls == 1)
        #expect(store.hasAnyError == true)
        #expect(store.failedProviderIDs == [.claudeCode])
        #expect(store.stripFiveHourText == "Codex 70% · Claude ! · Agy 90%")

        // Disable Claude Code again -> immediately clears hasAnyError & drops from menu bar
        store.setProviderEnabled(.claudeCode, enabled: false)
        #expect(store.hasAnyError == false)
        #expect(store.failedProviderIDs.isEmpty)
        #expect(store.stripFiveHourText == "Codex 70% · Agy 90%")

        // Disable Codex -> 1 provider left (Antigravity only)
        store.setProviderEnabled(.codex, enabled: false)
        #expect(store.enabledProviderOrder == [.antigravity])
        #expect(store.stripFiveHourText == "Agy 90%")

        // Disable Antigravity -> 0 providers left (empty state, zero requests on refreshAll/stale check)
        store.setProviderEnabled(.antigravity, enabled: false)
        #expect(store.enabledProviderOrder.isEmpty)
        #expect(store.stripFiveHourText == "未选择服务")
        #expect(store.headerStatusText == "未选择服务")
        #expect(store.hasAnyError == false)

        let callsBeforeZeroRefresh = (codexSpy.calls, claudeSpy.calls, agySpy.calls)
        store.refreshAll(force: true)
        store.updateTimerLifecycle(clockActive: true, refreshActive: true, refreshIfStale: true)
        try? await Task.sleep(for: .milliseconds(30))
        #expect(codexSpy.calls == callsBeforeZeroRefresh.0)
        #expect(claudeSpy.calls == callsBeforeZeroRefresh.1)
        #expect(agySpy.calls == callsBeforeZeroRefresh.2)

        // Mid-flight cancellation when disabling a slow provider
        let slowClaude = SpyProvider(id: .claudeCode, fraction: 0.5, delayMs: 5000)
        let cancelStore = UsageStore(
            providers: [slowClaude],
            preferences: prefs,
            cacheStore: UsageCacheStore(directory: dir),
            autoStartTimers: false
        )
        cancelStore.setProviderEnabled(.claudeCode, enabled: true, refreshIfEnabled: true)
        try? await Task.sleep(for: .milliseconds(30))
        #expect(cancelStore.state(for: .claudeCode).isRefreshing == true)
        cancelStore.setProviderEnabled(.claudeCode, enabled: false)
        #expect(cancelStore.state(for: .claudeCode).isRefreshing == false)
        #expect(cancelStore.isAnyRefreshing == false)

        store.shutdown()
        cancelStore.shutdown()
    }

    @Test("Adaptive clock timer cadence: nil with nothing timed on screen, 60s for <24h resets or <1h-old data (BL-016), else 600s")
    @MainActor
    func adaptiveClockTimerCadence() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("um-clock-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let testDefaults = TestDefaults()
        let defaults = testDefaults.defaults
        defer { testDefaults.remove() }
        let prefs = AppPreferences(defaults: defaults)
        let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)

        struct FixedWindowProvider: UsageProvider {
            let id: ProviderID
            let resetState: QuotaResetState
            let fixedNow: Date
            var fetchedAgo: TimeInterval = 0
            func fetch() async throws -> ProviderSnapshot {
                ProviderSnapshot(
                    providerID: id,
                    groups: [QuotaGroup(id: "g", title: "G", windows: [
                        QuotaWindow(id: "w", label: "5h", shortLabel: "5h", remainingFraction: 0.8, resetState: resetState)
                    ])],
                    fetchedAt: fixedNow.addingTimeInterval(-fetchedAgo)
                )
            }
        }

        // 1. Untouched windows: nil before any data (0 wakeups); 60s while "X分钟前" is shown; 600s once it reads hours.
        let untouchedStore = UsageStore(
            providers: [FixedWindowProvider(id: .codex, resetState: .untouched, fixedNow: fixedNow)],
            preferences: prefs,
            cacheStore: UsageCacheStore(directory: dir),
            clock: { fixedNow },
            autoStartTimers: false
        )
        #expect(untouchedStore.desiredClockIntervalSeconds == nil)
        untouchedStore.refreshAll(force: true)
        for _ in 0..<30 where untouchedStore.isAnyRefreshing { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(untouchedStore.desiredClockIntervalSeconds == 60)
        untouchedStore.shutdown()

        let oldUntouchedStore = UsageStore(
            providers: [FixedWindowProvider(id: .codex, resetState: .untouched, fixedNow: fixedNow, fetchedAgo: 2 * 3600)],
            preferences: prefs,
            cacheStore: UsageCacheStore(directory: dir.appendingPathComponent("old", isDirectory: true)),
            clock: { fixedNow },
            autoStartTimers: false
        )
        oldUntouchedStore.refreshAll(force: true)
        for _ in 0..<30 where oldUntouchedStore.isAnyRefreshing { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(oldUntouchedStore.desiredClockIntervalSeconds == 600)
        oldUntouchedStore.shutdown()

        // 2. Soonest reset 3 days away and data hours old -> 600s
        let multiDayStore = UsageStore(
            providers: [FixedWindowProvider(id: .codex, resetState: .scheduled(fixedNow.addingTimeInterval(3 * 86_400)), fixedNow: fixedNow, fetchedAgo: 2 * 3600)],
            preferences: prefs,
            cacheStore: UsageCacheStore(directory: dir),
            clock: { fixedNow },
            autoStartTimers: false
        )
        multiDayStore.refreshAll(force: true)
        for _ in 0..<30 where multiDayStore.isAnyRefreshing { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(multiDayStore.desiredClockIntervalSeconds == 600)
        multiDayStore.shutdown()

        // 3. Soonest reset 4 hours away -> 60s
        let shortStore = UsageStore(
            providers: [FixedWindowProvider(id: .codex, resetState: .scheduled(fixedNow.addingTimeInterval(4 * 3600)), fixedNow: fixedNow)],
            preferences: prefs,
            cacheStore: UsageCacheStore(directory: dir),
            clock: { fixedNow },
            autoStartTimers: false
        )
        shortStore.refreshAll(force: true)
        for _ in 0..<30 where shortStore.isAnyRefreshing { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(shortStore.desiredClockIntervalSeconds == 60)

        // Disabling last provider drops desiredClockIntervalSeconds to nil
        shortStore.setProviderEnabled(.codex, enabled: false)
        #expect(shortStore.desiredClockIntervalSeconds == nil)
        shortStore.shutdown()
    }

    @Test("Classifies Rust reqwest and Go net/http network/timeout failures accurately and extracts trailing agy Error line")
    func classifiesRustAndGoNetworkErrorsAndExtractsAgyDetail() {
        let codexNet = ProviderError.classifyFailure(
            provider: .codex,
            rawDetail: "failed to fetch codex rate limits: error sending request for url (https://chatgpt.com/backend-api/wham/usage)"
        )
        #expect(codexNet.kind == .networkFailure)

        let agyProxy = ProviderError.classifyFailure(
            provider: .antigravity,
            rawDetail: #"Error: retrieving quota summary: Post "https://daily-cloudcode-pa.googleapis.com/v1internal:loadCodeAssist": proxyconnect tcp: dial tcp 127.0.0.1:7890: connect: connection refused"#,
            exitCode: 1
        )
        #expect(agyProxy.kind == .networkFailure)

        let agyTimeout = ProviderError.classifyFailure(
            provider: .antigravity,
            rawDetail: "Error: context deadline exceeded (Client.Timeout exceeded while awaiting headers)",
            exitCode: 1
        )
        #expect(agyTimeout.kind == .timeout)

        let noisyStderr = """
        I1206 21:00:00.000001 1 server.go:100 \(String(repeating: "startup log noise ", count: 25))
        W1206 21:00:00.100002 2 plugin.go:200 some warning message
        Error: retrieving quota summary: dial tcp 142.250.1.1:443: i/o timeout
        """
        let extracted = AntigravityProvider.extractMeaningfulErrorDetail(from: noisyStderr)
        #expect(extracted == "Error: retrieving quota summary: dial tcp 142.250.1.1:443: i/o timeout")
        let classifiedFromExtracted = ProviderError.classifyFailure(provider: .antigravity, rawDetail: extracted, exitCode: 1)
        #expect(classifiedFromExtracted.kind == .timeout)

        // V-12: glog E-line followed by Cobra help footer must extract the glog error, not `Run 'agy ...'`
        let glogWithHelpTail = """
        I1206 21:00:00.000001 1 server.go:100 \(String(repeating: "startup log noise ", count: 25))
        E1206 21:00:01.000002 1 auth.go:88 Unauthenticated: token invalid
        Usage: agy usage [flags]
        Run 'agy usage --help' for usage.
        """
        let extractedGlog = AntigravityProvider.extractMeaningfulErrorDetail(from: glogWithHelpTail)
        #expect(extractedGlog.contains("Unauthenticated"))
        #expect(ProviderError.classifyFailure(provider: .antigravity, rawDetail: extractedGlog, exitCode: 1).kind == .authRequired)
    }

    @Test("V-02 regression: Sanitizer blocks Go bracketed headers, JSON escapes, nested escaped quotes, and single-quoted secrets")
    func sanitizerBlocksRound6BypassClasses() {
        let samples: [(String, String, String?)] = [
            (
                "map[Authorization:[Bearer opaque_session_token_9876543210]]",
                "opaque_session_token_9876543210",
                nil
            ),
            (
                "Proxy-Authorization:[Basic dXNlcjpzdXBlcnNlY3JldA==]",
                "dXNlcjpzdXBlcnNlY3JldA==",
                nil
            ),
            (
                #"{"Set-Cookie":"lang=zh\u0026session_id=SUPER_SECRET_COOKIE_9999"}"#,
                "SUPER_SECRET_COOKIE_9999",
                nil
            ),
            (
                #"{"refresh_token":"1\/\/0gSECRET_GOOGLE_REFRESH_TOKEN_123456"}"#,
                "SECRET_GOOGLE_REFRESH_TOKEN",
                nil
            ),
            (
                #"{"Authorization":"Basic YWRtaW4\/c2VjcmV0cGFzc3dvcmQ="}"#,
                "c2VjcmV0cGFzc3dvcmQ",
                nil
            ),
            (
                #"rpc: {\"refresh_token\":\"1\\/\\/0gNESTED_SECRET_777\",\"other\":\"safe_value\"}"#,
                "NESTED_SECRET_777",
                "safe_value"
            ),
            (
                #"rpc: {\"refresh_token\":\"1\\/\\/0gTRUNC_SECRET_888"#,
                "TRUNC_SECRET_888",
                nil
            ),
            (
                "headers={'x-api-key': 'live_secret_token_abcdef123456', 'Cookie': 'sid=secret_cookie_value_999'}",
                "live_secret_token_abcdef123456",
                nil
            ),
            (
                "headers={'Cookie': 'sid=secret_cookie_value_999'}",
                "secret_cookie_value_999",
                nil
            ),
            (
                "access_token='opaque_secret_value_123456'",
                "opaque_secret_value_123456",
                nil
            ),
            (
                #"{"x-api-key":"abc\/SECRET_999999","ok":"keep_me"}"#,
                "SECRET_999999",
                "keep_me"
            ),
            (
                #"{"x-api-key":"prefix123\u0026SECRET_999"}"#,
                "SECRET_999",
                nil
            ),
            (
                #"{"x-goog-api-key":"ab\/SECRET_XYZ"}"#,
                "SECRET_XYZ",
                nil
            ),
            (
                #"rpc: {\"x-api-key\":\"abc\\\/NESTED_APIKEY_999\",\"other\":\"safe_tail\"}"#,
                "NESTED_APIKEY_999",
                "safe_tail"
            )
        ]

        for (input, forbidden, mustPreserve) in samples {
            let out = Sanitizer.redactSensitiveInfo(input, maxLength: 280)
            #expect(!out.lowercased().contains(forbidden.lowercased()), "Leaked \(forbidden) in: \(out)")
            if let mustPreserve {
                #expect(out.contains(mustPreserve), "Over-redacted \(mustPreserve) in: \(out)")
            }
        }
        // Empty x-api-key quotes must not swallow subsequent benign fields.
        let emptyApiKey = Sanitizer.redactSensitiveInfo(#"{"x-api-key":"","status":"ok"}"#, maxLength: 280)
        #expect(emptyApiKey.contains(#""status":"ok""#))
    }

    @Test("BL-026 regression: Rust Debug `Some(\"…\")` around a named token is masked; neighbours and `None` stay")
    func sanitizerMasksRustOptionDebug() {
        let samples: [(String, String, String?)] = [
            (#"refresh_token: Some("abcdefSECRETSECRET")"#, "SECRETSECRET", nil),
            (
                #"TokenData { access_token: Some("opaqueACCESS123"), refresh_token: Some("rt_OPAQUE_REFRESH"), account_id: Some("acct-keep") }"#,
                "OPAQUE",
                "acct-keep"
            ),
            (#"TokenData { access_token: Some("opaqueACCESS123"), x: 1 }"#, "opaqueACCESS123", "x: 1"),
            (#"id_token: Some( "esc\"aped_SECRET_tail" ), next: ok"#, "aped_SECRET_tail", "next: ok"),
        ]
        for (input, forbidden, mustPreserve) in samples {
            let out = Sanitizer.redactSensitiveInfo(input, maxLength: 280)
            #expect(!out.contains(forbidden), "Leaked \(forbidden) in: \(out)")
            if let mustPreserve {
                #expect(out.contains(mustPreserve), "Over-redacted \(mustPreserve) in: \(out)")
            }
        }
        #expect(Sanitizer.redactSensitiveInfo("refresh_token: None, status: ok", maxLength: 280) == "refresh_token: None, status: ok")
    }

    @Test("V-11 regression: CLIEnvironment rejects raw .. traversal components before lexical standardization")
    func cliEnvironmentRejectsDotDotTraversal() {
        #expect(CLIEnvironment.validateExecutablePath("/tmp/nonexistent/../../usr/bin/env") == nil)
        #expect(CLIEnvironment.isSafeDirectory("/tmp/nonexistent/../../usr/bin") == false)
    }

    @Test("V-06 regression: AppPreferences multicast observers do not clobber each other and UsageStore.shutdown unregisters cleanly")
    @MainActor
    func multicastRefreshIntervalObservers() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("um-obs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let testDefaults = TestDefaults()
        let defaults = testDefaults.defaults
        defer { testDefaults.remove() }
        let prefs = AppPreferences(defaults: defaults)

        var hitsA = 0
        var hitsB = 0
        let idA = prefs.addRefreshIntervalObserver { _ in hitsA += 1 }
        let idB = prefs.addRefreshIntervalObserver { _ in hitsB += 1 }

        let store = UsageStore(
            providers: [],
            preferences: prefs,
            cacheStore: UsageCacheStore(directory: dir),
            autoStartTimers: true
        )

        prefs.refreshIntervalMinutes = 10
        #expect(hitsA == 1)
        #expect(hitsB == 1)

        store.shutdown()
        prefs.removeRefreshIntervalObserver(idA)
        prefs.refreshIntervalMinutes = 15
        #expect(hitsA == 1)
        #expect(hitsB == 2)

        prefs.removeRefreshIntervalObserver(idB)
    }

    @Test("BL-001 regression: the menu bar 5-hour cell ignores non-5h windows")
    @MainActor
    func menuBarSummaryOnlyDisplaysFiveHourQuota() async {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("um-bl001-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let testDefaults = TestDefaults()
        let defaults = testDefaults.defaults
        defer { testDefaults.remove() }
        let prefs = AppPreferences(defaults: defaults)

        let weeklyOnlySnap = ProviderSnapshot(
            providerID: .codex,
            groups: [
                QuotaGroup(
                    id: "g-weekly",
                    title: "Codex",
                    windows: [
                        QuotaWindow(id: "w-7d", label: "每周额度", shortLabel: "每周", remainingFraction: 0.25, resetState: .untouched, windowMinutes: 10_080)
                    ]
                )
            ]
        )
        #expect(weeklyOnlySnap.fiveHourRemainingPercent == nil)

        let claudeWeeklyFirstThenFiveHour = ProviderSnapshot(
            providerID: .claudeCode,
            groups: [
                QuotaGroup(
                    id: "g-claude",
                    title: "Claude Code",
                    windows: [
                        QuotaWindow(id: "w-7d", label: "每周额度", shortLabel: "每周", remainingFraction: 0.10, resetState: .untouched, windowMinutes: 10_080),
                        QuotaWindow(id: "w-5h", label: "5小时额度", shortLabel: "5小时", remainingFraction: 0.64, resetState: .untouched, windowMinutes: 300)
                    ]
                )
            ]
        )
        #expect(claudeWeeklyFirstThenFiveHour.fiveHourRemainingPercent == 64)

        let store = UsageStore(
            providers: [
                MockProvider(id: .codex, result: .success(weeklyOnlySnap)),
                MockProvider(id: .claudeCode, result: .success(claudeWeeklyFirstThenFiveHour))
            ],
            preferences: prefs,
            cacheStore: UsageCacheStore(directory: dir),
            autoStartTimers: false
        )

        store.refreshAll(force: true)
        for _ in 0..<40 where store.isAnyRefreshing {
            try? await Task.sleep(for: .milliseconds(15))
        }

        #expect(store.stripFiveHourText == "Codex -- · Claude 64%")
        store.shutdown()
    }

    @Test("BL-003 regression: UsageStore strips legacy Claude/GPT Antigravity group from cached snapshots on load")
    @MainActor
    func antigravityCacheSanitizationStripsLegacyClaudeGPT() {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("um-bl003-cache-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let testDefaults = TestDefaults()
        let defaults = testDefaults.defaults
        defer { testDefaults.remove() }
        let prefs = AppPreferences(defaults: defaults)
        let cacheStore = UsageCacheStore(directory: dir)

        let legacySnap = ProviderSnapshot(
            providerID: .antigravity,
            groups: [
                QuotaGroup(
                    id: "agy-group-0-Gemini Models",
                    title: "Gemini 模型",
                    shortTitle: "Gemini",
                    windows: [QuotaWindow(id: "w-5h", label: "5小时额度", shortLabel: "5小时", remainingFraction: 0.85, resetState: .untouched, windowMinutes: 300)]
                ),
                QuotaGroup(
                    id: "agy-group-1-Claude and GPT models",
                    title: "Claude & GPT",
                    shortTitle: "Claude/GPT",
                    windows: [QuotaWindow(id: "w-24h", label: "每日额度", shortLabel: "每日", remainingFraction: 0.10, resetState: .untouched, windowMinutes: 1_440)]
                )
            ]
        )
        cacheStore.saveSynchronously(CachedUsageData(snapshots: [.antigravity: legacySnap]))

        // F-12: the cleanup lives in AntigravityProvider's migration hook, so the real provider is registered here.
        let store = UsageStore(
            providers: [AntigravityProvider()],
            preferences: prefs,
            cacheStore: cacheStore,
            autoStartTimers: false
        )
        let loaded = store.state(for: .antigravity).snapshot
        #expect(loaded?.groups.count == 1)
        #expect(loaded?.groups.first?.shortTitle == "Gemini")
        #expect(loaded?.fiveHourRemainingPercent == 85)
        store.shutdown()
    }

    @Test("BL-004 regression: areAllProvidersEnabled tracks 0/1/2/3 selection states accurately")
    @MainActor
    func areAllProvidersEnabledTracksSelection() {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("um-bl004-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let testDefaults = TestDefaults()
        let defaults = testDefaults.defaults
        defer { testDefaults.remove() }
        let prefs = AppPreferences(defaults: defaults)

        func makeSnap(_ id: ProviderID) -> ProviderSnapshot {
            ProviderSnapshot(
                providerID: id,
                groups: [QuotaGroup(id: "g", title: id.displayName, windows: [
                    QuotaWindow(id: "w", label: "5小时额度", shortLabel: "5小时", remainingFraction: 0.8, resetState: .untouched, windowMinutes: 300)
                ])]
            )
        }

        let store = UsageStore(
            providers: [
                MockProvider(id: .codex, result: .success(makeSnap(.codex))),
                MockProvider(id: .claudeCode, result: .success(makeSnap(.claudeCode))),
                MockProvider(id: .antigravity, result: .success(makeSnap(.antigravity)))
            ],
            preferences: prefs,
            cacheStore: UsageCacheStore(directory: dir),
            autoStartTimers: false
        )

        #expect(store.areAllProvidersEnabled == true)

        store.setProviderEnabled(.claudeCode, enabled: false, refreshIfEnabled: false)
        #expect(store.areAllProvidersEnabled == false)

        store.setProviderEnabled(.codex, enabled: false, refreshIfEnabled: false)
        #expect(store.areAllProvidersEnabled == false)

        store.setProviderEnabled(.antigravity, enabled: false, refreshIfEnabled: false)
        #expect(store.areAllProvidersEnabled == false)

        // Individually turning all 3 back on sets areAllProvidersEnabled == true
        store.setProviderEnabled(.codex, enabled: true, refreshIfEnabled: false)
        store.setProviderEnabled(.claudeCode, enabled: true, refreshIfEnabled: false)
        store.setProviderEnabled(.antigravity, enabled: true, refreshIfEnabled: false)
        #expect(store.areAllProvidersEnabled == true)

        // And setAllProvidersEnabled(false/true) toggles all 3 off and back on cleanly
        store.setAllProvidersEnabled(false, refreshNewlyEnabled: false)
        #expect(store.enabledProviderOrder.isEmpty)
        #expect(store.areAllProvidersEnabled == false)
        store.setAllProvidersEnabled(true, refreshNewlyEnabled: false)
        #expect(store.areAllProvidersEnabled == true)
        #expect(store.enabledProviderOrder.count == 3)

        // And enabling all restores from partial selection
        store.setProviderEnabled(.antigravity, enabled: false, refreshIfEnabled: false)
        #expect(store.areAllProvidersEnabled == false)
        store.setAllProvidersEnabled(true, refreshNewlyEnabled: false)
        #expect(store.areAllProvidersEnabled == true)

        store.shutdown()
    }

    @Test("Consecutive equal-width 5h percentage updates trigger onStatusSummaryChanged and update the menu bar strip immediately")
    @MainActor
    func menuBarSummaryUpdatesImmediatelyAcrossConsecutiveRefreshes() async {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("um-menubar-refresh-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let testDefaults = TestDefaults()
        let defaults = testDefaults.defaults
        defer { testDefaults.remove() }
        let prefs = AppPreferences(defaults: defaults)

        final class SequenceAgyProvider: UsageProvider, @unchecked Sendable {
            let id: ProviderID = .antigravity
            private let lock = NSLock()
            private var callIndex = 0
            private let fractions = [0.18, 0.11]

            func fetch() async throws -> ProviderSnapshot {
                let frac: Double = lock.withLock {
                    let idx = min(callIndex, fractions.count - 1)
                    callIndex += 1
                    return fractions[idx]
                }
                return ProviderSnapshot(
                    providerID: .antigravity,
                    groups: [
                        QuotaGroup(
                            id: "agy-group-0-Gemini",
                            title: "Gemini 模型",
                            shortTitle: "Gemini",
                            windows: [
                                QuotaWindow(id: "w-5h", label: "5小时额度", shortLabel: "5小时", remainingFraction: frac, resetState: .untouched, windowMinutes: 300),
                                QuotaWindow(id: "w-7d", label: "每周额度", shortLabel: "每周", remainingFraction: 0.90, resetState: .untouched, windowMinutes: 10_080)
                            ]
                        )
                    ],
                    fetchedAt: Date()
                )
            }
        }

        let store = UsageStore(
            providers: [SequenceAgyProvider()],
            preferences: prefs,
            cacheStore: UsageCacheStore(directory: dir),
            autoStartTimers: false
        )

        var summariesObserved: [String] = []
        store.onStatusSummaryChanged = { [weak store] in
            if let text = store?.stripFiveHourText {
                summariesObserved.append(text)
            }
        }

        store.refreshAll(force: true)
        for _ in 0..<40 where store.isAnyRefreshing {
            try? await Task.sleep(for: .milliseconds(15))
        }
        #expect(store.state(for: .antigravity).snapshot?.fiveHourRemainingPercent == 18)
        #expect(store.stripFiveHourText == "Agy 18%")

        store.refreshAll(force: true)
        for _ in 0..<40 where store.isAnyRefreshing {
            try? await Task.sleep(for: .milliseconds(15))
        }
        #expect(store.state(for: .antigravity).snapshot?.fiveHourRemainingPercent == 11)
        #expect(store.stripFiveHourText == "Agy 11%")
        #expect(summariesObserved.contains("Agy 18%"))
        #expect(summariesObserved.last == "Agy 11%")

        store.shutdown()
    }
}

// MARK: - BL-010 / BL-032: A full window counts down only once it has started

@Suite("BL-010 / BL-032 Full Quota Reset Time")
struct FullQuotaResetTests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private static func state(_ fraction: Double, resetIn: TimeInterval?, minutes: Int?) -> QuotaResetState {
        QuotaWindow.resetState(
            epoch: resetIn.map { now.timeIntervalSince1970 + $0 }, remainingFraction: fraction, windowMinutes: minutes, now: now
        )
    }

    @Test("Full window: rolling reset is untouched, a fixed reset inside the window keeps its countdown")
    func startedVersusRolling() {
        let h = 3600.0
        // BL-010: rolling `now + window`, with skew and minute rounding either way.
        for skew in [-240.0, -60, 0, 60, 240] {
            #expect(Self.state(1, resetIn: 5 * h + skew, minutes: 300) == .untouched)
            #expect(Self.state(1, resetIn: 168 * h + skew, minutes: 10_080) == .untouched)
        }
        // BL-032: started, usage too small to show.
        #expect(Self.state(1, resetIn: 3.5 * h, minutes: 300) == .scheduled(Self.now.addingTimeInterval(3.5 * h)))
        #expect(Self.state(0.9995, resetIn: 60, minutes: 300) == .scheduled(Self.now.addingTimeInterval(60)))
        #expect(Self.state(1, resetIn: 50 * h, minutes: 10_080) == .scheduled(Self.now.addingTimeInterval(50 * h)))
        // Cannot tell, already over, or no time at all.
        #expect(Self.state(1, resetIn: 3.5 * h, minutes: nil) == .untouched)
        #expect(Self.state(1, resetIn: -60, minutes: 300) == .untouched)
        #expect(Self.state(1, resetIn: nil, minutes: 300) == .untouched)
        // F-05: visible usage always keeps its date, even right after the window started.
        #expect(Self.state(0.996, resetIn: 5 * h, minutes: 300) == .scheduled(Self.now.addingTimeInterval(5 * h)))
        #expect(Self.state(0.5, resetIn: nil, minutes: 300) == .unknown)
    }

    @Test("All three providers keep the reset time of a started window reported as 0% used")
    func providersKeepStartedReset() throws {
        let reset = Date(timeIntervalSince1970: 1_800_000_000 + 3 * 3600)
        let iso = reset.formatted(.iso8601)

        let line = Data("""
        {"jsonrpc":"2.0","id":2,"result":{"rateLimits":{"primary":{"usedPercent":0,"windowDurationMins":300,"resetsAt":\(Int(reset.timeIntervalSince1970))},"secondary":{"usedPercent":0,"windowDurationMins":10080,"resetsAt":\(1_800_000_000 + 604_800)}}}}
        """.utf8)
        guard case let .rateLimits(codex)? = try CodexProvider.parseJSONRPCLine(line, now: Self.now) else {
            Issue.record("no codex snapshot")
            return
        }
        #expect(codex.groups[0].windows.map(\.resetState) == [.scheduled(reset), .untouched])

        let agy = try AntigravityProvider.parseUsageOutput("""
        {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[
          {"id":"g-5h","window":"5h","remaining_fraction":0.9996,"reset_time":"\(iso)"},
          {"id":"g-w","window":"weekly","remaining_fraction":1}]}]}}}
        """, now: Self.now)
        #expect(agy.groups[0].windows.map(\.resetState) == [.scheduled(reset), .untouched])

        // 2027-01-15 08:00 UTC is `now`.
        let claude = ClaudeCodeProvider.parseUsageText("""
        Current session: 0% used · resets Jan 15 at 11am (UTC)
        Current week (all models): 0% used · resets Jan 22 at 8am (UTC)
        Current week (Sonnet only): 0% used · resets garbage
        """, now: Self.now).windows
        #expect(claude.map(\.resetState) == [.scheduled(reset), .untouched, .unknown])
        #expect(claude[0].remainingPercent == 100)
    }

    @Test("A started full window survives the cache unchanged")
    func cacheKeepsStartedReset() throws {
        let window = QuotaWindow(
            id: "w", label: "5h", shortLabel: "5h", remainingFraction: 1,
            resetState: .scheduled(Self.now.addingTimeInterval(3600)), windowMinutes: 300
        )
        let decoded = try JSONDecoder().decode(QuotaWindow.self, from: JSONEncoder().encode(window))
        #expect(decoded == window)
        #expect(QuotaFormatter.formatShortCountdown(for: decoded.resetState, now: Self.now) == "1h")
    }
}

@Suite("BL-012 Window Level Naming")
struct PinModeNamingTests {
    @Test("Pin mode titles state where the widget sits relative to other windows; raw values stay stable")
    func titlesAndRawValues() {
        #expect(WidgetPinMode.desktop.title == "贴在桌面（窗口下方）")
        #expect(WidgetPinMode.floating.title == "始终置顶（窗口上方）")
        #expect(WidgetPinMode.desktop.rawValue == "desktop")
        #expect(WidgetPinMode.floating.rawValue == "floating")
    }
}

// MARK: - F-02: nested escaped-quote values must not leak their tail

@Suite("F-02 Nested Escaped Redaction")
struct NestedEscapedRedactionTests {
    @Test("All 4 nested clusters redact values containing escaped quotes, complete and truncated, without swallowing next fields")
    func nestedEscapedQuotes() {
        let keys = [#"\"accessToken\""#, #"\"Authorization\""#, #"\"Cookie\""#, #"\"x-api-key\""#]
        for key in keys {
            let full = #"{"# + key + #":\"abc\\\"defghijklmn\",\"x\":1}"#
            let out = Sanitizer.redactSensitiveInfo(full, maxLength: 500)
            #expect(!out.contains("defghij"), "leak for \(key): \(out)")
            #expect(out.contains(#"\"x\":1"#), "swallowed next field for \(key): \(out)")

            let truncated = #"{"# + key + #":\"abc\\\"defghijklmn"#
            #expect(!Sanitizer.redactSensitiveInfo(truncated, maxLength: 500).contains("defghij"))

            // Value ending with an escaped backslash must keep the closing quote and the next field
            let trailingBackslash = #"{"# + key + #":\"abcdefgh\\\\\",\"next\":\"keep\"}"#
            let out2 = Sanitizer.redactSensitiveInfo(trailingBackslash, maxLength: 500)
            #expect(!out2.contains("abcdefgh"))
            #expect(out2.contains(#",\"next\":\"keep\""#), "structure broken for \(key): \(out2)")

            // Empty value must not swallow the following field
            let empty = #"{"# + key + #":\"\",\"next\":\"keep\"}"#
            #expect(Sanitizer.redactSensitiveInfo(empty, maxLength: 500).contains(#"\"next\":\"keep\""#))
        }
    }

    @Test("32KB adversarial nested input redacts quickly (no ReDoS)")
    func noReDoS() {
        let payload = #"{\"token\":\""# + String(repeating: #"a\\\"\\"#, count: 6_000)
        let t0 = Date()
        _ = Sanitizer.redactSensitiveInfo(payload, maxLength: 280)
        #expect(Date().timeIntervalSince(t0) < 1.0)
    }
}

// MARK: - BL-015: Claude usage through the official CLI (`claude -p "/usage"`)

@Suite("BL-015 Claude usage via official CLI")
struct ClaudeCLIUsageTests {
    private static let la = TimeZone(identifier: "America/Los_Angeles")!

    private static func date(_ y: Int, _ mo: Int, _ d: Int, _ h: Int, _ mi: Int = 0, tz: TimeZone = la) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = tz
        return cal.date(from: DateComponents(year: y, month: mo, day: d, hour: h, minute: mi))!
    }

    private static func resultJSON(
        _ text: String,
        numTurns: Int = 0,
        cost: Double = 0,
        localCommand: String? = "usage",
        isError: Bool = false,
        credentialExpiresAt: String? = nil
    ) -> Data {
        var obj: [String: Any] = [
            "type": "result", "subtype": isError ? "error" : "success", "is_error": isError,
            "num_turns": numTurns, "total_cost_usd": cost, "result": text
        ]
        if let localCommand { obj["local_command"] = localCommand }
        if let credentialExpiresAt { obj["credential_expires_at"] = credentialExpiresAt }
        return try! JSONSerialization.data(withJSONObject: obj)
    }

    private static let realSample = """
    You are currently using your subscription to power your Claude Code usage

    Current session: 21% used · resets Dec 7 at 10:30pm (America/Los_Angeles)
    Current week (all models): 14% used · resets Dec 9 at 8pm (America/Los_Angeles)

    What's contributing to your usage?
    Approximate · sessions on this machine only · shares overlap

    Last 24h · 458 requests · 2 sessions
      54%  Start fresh when you switch tasks · run /clear
      Top subagents: general-purpose 53%
    """

    @Test("Parses the real /usage output: 5h + weekly windows, exact resets in the printed timezone, plan badge from auth status")
    func parsesRealSample() throws {
        let now = Self.date(2026, 12, 7, 18, 30)
        let authJSON = #"{"loggedIn":true,"authMethod":"claude.ai","email":"someone@example.com","subscriptionType":"pro","planTier":"pro"}"#
        let auth = ClaudeCodeProvider.parseAuthStatus(Data(authJSON.utf8))
        #expect(auth == ClaudeAuthStatus(loggedIn: true, subscriptionType: "pro", planTier: "pro"))

        let snap = try ClaudeCodeProvider.parseUsageCommandOutput(
            stdout: Self.resultJSON(Self.realSample), stderr: Data(), exitCode: 0, authStatus: auth, now: now
        )
        let windows = try #require(snap.groups.first?.windows)
        #expect(snap.groups.first?.id == "claude-primary")
        #expect(windows.map(\.id) == ["claude-5h", "claude-7d"])
        #expect(windows[0].isFiveHourWindow)
        #expect(windows[0].remainingPercent == 79)
        #expect(windows[0].resetState == .scheduled(Self.date(2026, 12, 7, 22, 30)))
        #expect(windows[1].remainingPercent == 86)
        #expect(windows[1].resetState == .scheduled(Self.date(2026, 12, 9, 20)))
        #expect(snap.badges.map(\.text) == ["Pro"])
        #expect(snap.fiveHourRemainingPercent == 79)

        // Leading warning lines before the JSON object are tolerated.
        var noisy = Data("warning: something\n".utf8)
        noisy.append(Self.resultJSON(Self.realSample))
        let noisySnap = try ClaudeCodeProvider.parseUsageCommandOutput(stdout: noisy, stderr: Data(), exitCode: 0, authStatus: nil, now: now)
        #expect(noisySnap.groups.first?.windows.count == 2)
        #expect(noisySnap.badges.isEmpty)
    }

    @Test("Reset text: minutes omitted, explicit year, legacy comma form, time only, narrow spaces, other zones, invalid dates")
    func resetFormats() {
        let now = Self.date(2026, 12, 30, 10)
        let parse = { (text: String) in ClaudeCodeProvider.parseResetText(text, now: now) }
        let utc = TimeZone(identifier: "UTC")!
        #expect(parse("Dec 31 at 8pm (America/Los_Angeles)") == Self.date(2026, 12, 31, 20))
        #expect(parse("Jan 2, 2027 at 12am (America/Los_Angeles)") == Self.date(2027, 1, 2, 0))
        #expect(parse("Jan 2, 2027, 12:15pm (America/Los_Angeles)") == Self.date(2027, 1, 2, 12, 15))
        #expect(parse("Dec 31, 9:05pm (Asia/Shanghai)") == Self.date(2026, 12, 31, 21, 5, tz: TimeZone(identifier: "Asia/Shanghai")!))
        #expect(parse("Dec 31 at 8\u{202F}PM (UTC)") == Self.date(2026, 12, 31, 20, tz: utc))
        #expect(parse("Dec 31 at 8pm (Mars/Olympus)") == Self.date(2026, 12, 31, 20, tz: .current))
        // Time only: today while still ahead, otherwise tomorrow.
        #expect(parse("11am (America/Los_Angeles)") == Self.date(2026, 12, 30, 11))
        #expect(parse("9:30am (America/Los_Angeles)") == Self.date(2026, 12, 31, 9, 30))
        // Invalid -> nil (shown as unknown, never a wrong countdown).
        #expect(parse("Feb 31 at 8pm (America/Los_Angeles)") == nil)
        #expect(parse("Foo 3 at 8pm (America/Los_Angeles)") == nil)
        #expect(parse("Dec 31 at 13pm (America/Los_Angeles)") == nil)
        #expect(parse("Dec 31 at 8:75pm (America/Los_Angeles)") == nil)
        #expect(parse("soon") == nil)
    }

    @Test("BL-027 usage lines: a progress segment before `resets` (CLI 2.1.345+) still yields the reset date")
    func progressSegmentBeforeReset() {
        let now = Self.date(2026, 12, 14, 0, 30)
        let live = """
        You are currently using your subscription to power your Claude Code usage

        Current session: 2% used · 6m of 5h · resets Dec 15 at 12am (America/Los_Angeles)
        Current week (all models): 17% used · day 5 of 7 · resets Dec 16 at 8pm (America/Los_Angeles)
        Current week (Sonnet only): 4% used • day 5 of 7 | resets Dec 16 at 8pm (America/Los_Angeles)
        """
        let windows = ClaudeCodeProvider.parseUsageText(live, now: now).windows
        #expect(windows.map(\.id) == ["claude-5h", "claude-7d", "claude-7d-sonnet"])
        #expect(windows.map(\.remainingPercent) == [98, 83, 96])
        #expect(windows[0].resetState == .scheduled(Self.date(2026, 12, 15, 0)))
        #expect(windows[1].resetState == .scheduled(Self.date(2026, 12, 16, 20)))
        #expect(windows[2].resetState == .scheduled(Self.date(2026, 12, 16, 20)))

        let parse = { (line: String) in ClaudeCodeProvider.parseUsageText(line, now: now).windows.first?.resetState }
        // The old form (no progress segment) is unchanged.
        #expect(parse("Current week (all models): 17% used · resets Dec 16 at 8pm (America/Los_Angeles)")
            == .scheduled(Self.date(2026, 12, 16, 20)))
        // A segment after the reset text does not leak into it.
        #expect(parse("Current week (all models): 17% used · resets Dec 16 at 8pm (America/Los_Angeles) · extra")
            == .scheduled(Self.date(2026, 12, 16, 20)))
        // Hyphenated zones keep working; `presets` is not a reset segment.
        #expect(parse("Current week (all models): 17% used · day 5 of 7 · resets Dec 16 at 8pm (America/Port-au-Prince)")
            == .scheduled(Self.date(2026, 12, 16, 20, tz: TimeZone(identifier: "America/Port-au-Prince")!)))
        #expect(parse("Current week (all models): 17% used · presets Dec 16 at 8pm (UTC)") == .unknown)
        #expect(parse("Current week (all models): 17% used · day 5 of 7 · resets garbage") == .unknown)
    }

    @Test("Usage lines: Sonnet / Opus / other model weeks, lines without reset, duplicates, overage and Max tier badges")
    func usageLinesAndBadges() throws {
        let now = Self.date(2026, 12, 7, 18, 30)
        let text = """
        You are currently using your overages to power your Claude Code usage. We will automatically switch you back

        Current session: 0% used
        Current week (all models): 40% used
        Current week (Sonnet only): 55% used · resets Dec 9 at 8pm (America/Los_Angeles)
        Current week (Opus): 100% used · resets Dec 9 at 8pm (America/Los_Angeles)
        Current week (Claude Haiku 5): 3% used · resets Dec 9 at 8pm (America/Los_Angeles)
        Current session: 99% used · resets Dec 7 at 9pm (America/Los_Angeles)
        Current week (all models): 12% used · resets garbage
        """
        let auth = ClaudeAuthStatus(loggedIn: true, subscriptionType: "max", planTier: "default_claude_max_20x")
        let snap = try ClaudeCodeProvider.parseUsageCommandOutput(
            stdout: Self.resultJSON(text), stderr: Data(), exitCode: 0, authStatus: auth, now: now
        )
        let windows = try #require(snap.groups.first?.windows)
        #expect(windows.map(\.id) == ["claude-5h", "claude-7d", "claude-7d-sonnet", "claude-7d-opus", "claude-7d-claudehaiku5"])
        #expect(windows[0].remainingPercent == 100)
        #expect(windows[0].resetState == .untouched)
        #expect(windows[1].remainingPercent == 60)
        #expect(windows[1].resetState == .unknown)
        #expect(windows[2].remainingPercent == 45)
        #expect(windows[2].label == "Sonnet 每周")
        #expect(windows[3].remainingPercent == 0)
        #expect(windows[3].resetState == .scheduled(Self.date(2026, 12, 9, 20)))
        #expect(windows[4].label == "Claude Haiku 5 每周")
        #expect(snap.badges.map(\.text) == ["Max", "20×", "超额中"])

        // Unparsable reset text on its own line -> unknown, not a wrong countdown.
        let odd = ClaudeCodeProvider.parseUsageText("Current week (all models): 12% used · resets garbage", now: now)
        #expect(odd.windows.first?.resetState == .unknown)
    }

    @Test("Model-call guard: a /usage answered by the model (turns, cost or other local command) is rejected")
    func modelCallGuard() throws {
        let line = "Current session: 5% used · resets Dec 7 at 10:30pm (America/Los_Angeles)"
        #expect(throws: ClaudeCodeProvider.ModelCallDetected.self) {
            try ClaudeCodeProvider.parseUsageCommandOutput(
                stdout: Self.resultJSON(line, numTurns: 1, localCommand: nil), stderr: Data(), exitCode: 0, authStatus: nil
            )
        }
        #expect(throws: ClaudeCodeProvider.ModelCallDetected.self) {
            try ClaudeCodeProvider.parseUsageCommandOutput(
                stdout: Self.resultJSON(line, cost: 0.01, localCommand: nil), stderr: Data(), exitCode: 0, authStatus: nil
            )
        }
        #expect(throws: ClaudeCodeProvider.ModelCallDetected.self) {
            try ClaudeCodeProvider.parseUsageCommandOutput(
                stdout: Self.resultJSON(line, localCommand: "context"), stderr: Data(), exitCode: 0, authStatus: nil
            )
        }
        // Older CLIs without `local_command` but with 0 turns are accepted.
        let snap = try ClaudeCodeProvider.parseUsageCommandOutput(
            stdout: Self.resultJSON(line, localCommand: nil), stderr: Data(), exitCode: 0, authStatus: nil
        )
        #expect(snap.groups.first?.windows.first?.remainingPercent == 95)
    }

    @Test("Failures: logged out, error result, unrecognized output, non-JSON network error; no auth output in diagnostics")
    func failureClassification() {
        func failure(_ stdout: Data, _ stderr: String = "", exit: Int32, auth: ClaudeAuthStatus?) -> ProviderError? {
            do {
                _ = try ClaudeCodeProvider.parseUsageCommandOutput(stdout: stdout, stderr: Data(stderr.utf8), exitCode: exit, authStatus: auth)
                return nil
            } catch let err as ProviderError {
                return err
            } catch {
                return nil
            }
        }
        let loggedOut = ClaudeAuthStatus(loggedIn: false, subscriptionType: nil, planTier: nil)
        let notLoggedIn = Self.resultJSON("Not logged in · Please run /login", isError: true)

        let e1 = failure(notLoggedIn, exit: 1, auth: loggedOut)
        #expect(e1?.kind == .authRequired)
        #expect(e1?.suggestsLoginCommand == true)
        #expect(e1?.userMessage.contains("claude auth login") == true)
        #expect(e1?.diagnosticDetail == nil)

        let e2 = failure(notLoggedIn, exit: 1, auth: nil)
        #expect(e2?.kind == .authRequired)

        // Quota lines present but titles no longer recognized -> real format change.
        let e3 = failure(Self.resultJSON("Daily limit: 21% used · resets Dec 7 at 10:30pm (UTC)"), exit: 0, auth: ClaudeAuthStatus(loggedIn: true, subscriptionType: "pro", planTier: nil))
        #expect(e3?.kind == .invalidResponse)
        #expect(e3?.userMessage.contains("未能识别") == true)

        let e4 = failure(Data(), "Error: dns lookup failed for api.anthropic.com", exit: 1, auth: nil)
        #expect(e4?.kind == .networkFailure)

        let e5 = failure(Data("not json".utf8), exit: 2, auth: nil)
        #expect(e5?.kind == .processFailed)

        // CLI's standard login-ended errors -> authRequired with the login command (RV2-04).
        for message in ["Login reached its time limit · Please run /login", "OAuth token revoked · Please run /login", "Login expired"] {
            let err = failure(Self.resultJSON(message, isError: true), exit: 1, auth: nil)
            #expect(err?.kind == .authRequired)
            #expect(err?.suggestsLoginCommand == true)
        }
    }

    @Test("P1-A: no quota line -> network (wake retry) or login ended; ended login never shows the CLI's cached snapshot")
    func noUsageDataClassification() {
        func failure(_ stdout: Data, now: Date) -> ProviderError? {
            do {
                _ = try ClaudeCodeProvider.parseUsageCommandOutput(stdout: stdout, stderr: Data(), exitCode: 0, authStatus: ClaudeAuthStatus(loggedIn: true, subscriptionType: "pro", planTier: "pro"), now: now)
                return nil
            } catch let err as ProviderError {
                return err
            } catch {
                return nil
            }
        }
        let now = Self.date(2026, 12, 7, 18, 30)
        let subscriptionOnly = """
        You are currently using your subscription to power your Claude Code usage

        What's contributing to your usage?
        Approximate · sessions on this machine only · shares overlap
        """
        // Offline / rate limited / service down, login far from its end date -> networkFailure.
        let net = failure(Self.resultJSON(subscriptionOnly, credentialExpiresAt: "2027-01-05T06:29:56.547Z"), now: now)
        #expect(net?.kind == .networkFailure)
        #expect(net?.userMessage.contains("暂时未取到") == true)
        let netNoField = failure(Self.resultJSON("Usage data is temporarily unavailable"), now: now)
        #expect(netNoField?.kind == .networkFailure)

        // Inside the CLI's 3-day end window, or the text asks for /login -> authRequired.
        let nearEnd = failure(Self.resultJSON(subscriptionOnly, credentialExpiresAt: "2026-12-09T00:00:00Z"), now: now)
        #expect(nearEnd?.kind == .authRequired)
        #expect(nearEnd?.suggestsLoginCommand == true)
        #expect(nearEnd?.userMessage.contains("claude auth login") == true)
        let asksLogin = failure(Self.resultJSON(subscriptionOnly + "\nPlease run /login"), now: now)
        #expect(asksLogin?.kind == .authRequired)

        // Login already ended: the CLI may still print its cached snapshot -> never shown as fresh data.
        let ended = failure(Self.resultJSON(Self.realSample, credentialExpiresAt: "2026-12-07T00:00:00Z"), now: now)
        #expect(ended?.kind == .authRequired)

        // Near (but not past) the end date with real quota lines -> data is still shown.
        let ok = try? ClaudeCodeProvider.parseUsageCommandOutput(
            stdout: Self.resultJSON(Self.realSample, credentialExpiresAt: "2026-12-09T00:00:00Z"),
            stderr: Data(), exitCode: 0, authStatus: nil, now: now
        )
        #expect(ok?.groups.first?.windows.count == 2)
    }

    @Test("RV1-01: adversarial whitespace / long lines parse fast; contributing section can never inject quota lines")
    func parserHardening() {
        let start = Date()
        let leading = String(repeating: " ", count: 100_000) + "Current session: 5% used"
        let middle = "Current session" + String(repeating: " ", count: 20_000) + "x: 5% used"
        let longLine = "Current week (all models): 9% used" + String(repeating: " a", count: 5_000)
        _ = ClaudeCodeProvider.parseUsageText(leading + "\n" + middle + "\n" + longLine)
        #expect(Date().timeIntervalSince(start) < 1.0)

        let injected = """
        Current session: 21% used · resets Dec 7 at 10:30pm (America/Los_Angeles)

        What's contributing to your usage?
          Top skills: Current week (all models): 1% used
        Current week (all models): 2% used
        """
        let parsed = ClaudeCodeProvider.parseUsageText(injected)
        #expect(parsed.windows.map(\.id) == ["claude-5h"])
        #expect(parsed.windows.first?.remainingPercent == 79)
    }

    @Test("Live fetch: isolation flags and env (no cache-only switches, quiet error-report/auto-update, secrets stripped), private working dir, single-flight, cancelled caller gets .cancelled without killing the run, model-call pause until manual retry")
    func liveFetch() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("um-bl015-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = dir.appendingPathComponent("calls.log")
        let mode = dir.appendingPathComponent("mode")
        try "ok".write(to: mode, atomically: true, encoding: .utf8)

        let script = dir.appendingPathComponent("claude")
        let body = """
        #!/bin/sh
        LOG='\(log.path)'
        if [ "$1" = "auth" ]; then
          echo "auth" >> "$LOG"
          echo '{"loggedIn":true,"subscriptionType":"pro","planTier":"pro","email":"x@example.com"}'
          exit 0
        fi
        printf 'usage cwd=%s traffic=%s telemetry=%s quiet=%s/%s secret=%s args=' "$(pwd -P)" "$CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC" "$DISABLE_TELEMETRY" "$DISABLE_ERROR_REPORTING" "$DISABLE_AUTOUPDATER" "$ANTHROPIC_API_KEY" >> "$LOG"
        for a in "$@"; do printf '[%s]' "$a" >> "$LOG"; done
        echo >> "$LOG"
        sleep 0.4
        if [ "$(cat '\(mode.path)')" = "model" ]; then
          echo '{"type":"result","is_error":false,"num_turns":1,"total_cost_usd":0.01,"result":"Current session: 5% used"}'
        else
          echo '{"type":"result","is_error":false,"num_turns":0,"total_cost_usd":0,"local_command":"usage","result":"Current session: 21% used · resets Dec 7 at 10:30pm (America/Los_Angeles)"}'
        fi
        echo "done" >> "$LOG"
        """
        try body.write(to: script, atomically: true, encoding: .utf8)
        _ = chmod(script.path, 0o755)
        func lines(_ prefix: String) -> [String] {
            ((try? String(contentsOf: log, encoding: .utf8)) ?? "")
                .split(separator: "\n").map(String.init).filter { $0.hasPrefix(prefix) }
        }

        // TS-03: inject sentinel env vars per-provider instead of mutating process-global environ via setenv/unsetenv.
        var injectedEnv = ProcessInfo.processInfo.environment
        injectedEnv["ANTHROPIC_API_KEY"] = "sentinel-bl015"
        injectedEnv["CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"] = "1"
        injectedEnv["DISABLE_TELEMETRY"] = "1"
        let provider = ClaudeCodeProvider(
            timeoutSeconds: 5,
            authTimeoutSeconds: 5,
            testExecutablePath: script.path,
            testSourceEnv: injectedEnv,
            // Every run takes the full path here (wait for exit, then the plan lookup); the early answer has its own test.
            authReuseSeconds: 0
        )

        // 1. Two concurrent callers share one run; flags, env and working directory are isolated.
        async let first = provider.fetch()
        async let second = provider.fetch()
        let (a, b) = try await (first, second)
        #expect(a.groups.first?.windows.first?.remainingPercent == 79)
        #expect(b.badges.map(\.text) == ["Pro"])
        let usageLines = lines("usage")
        #expect(usageLines.count == 1)
        let usageLine = try #require(usageLines.first)
        // The cache-only switch must never reach claude (it makes /usage print a stale snapshot), and secrets are stripped.
        #expect(usageLine.contains("traffic= telemetry= "))
        #expect(usageLine.contains("quiet=1/1 "))
        #expect(usageLine.contains("secret= "))
        #expect(usageLine.contains(".claude-cli "))
        #expect(usageLine.hasSuffix("args=[-p][/usage][--output-format][json][--no-session-persistence][--setting-sources][][--strict-mcp-config][--tools][]"))
        #expect(lines("auth").count == 1)
        let workDir = try #require(ClaudeCodeProvider.preparedWorkingDirectory())
        var st = stat()
        #expect(lstat(workDir, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o700)

        // 2. A cancelled caller stops waiting, but the claude run itself is never killed early.
        let cancelled = Task { try await provider.fetch() }
        try await Task.sleep(for: .milliseconds(100))
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            Issue.record("Expected cancellation")
        } catch let err as ProviderError {
            #expect(err.kind == .cancelled)
        }
        #expect(lines("done").count == 2)
        // C-04: with every caller gone, the run skips the local `auth status` (nobody reads the plan badge).
        #expect(lines("auth").count == 1)

        // C-04: one caller cancelled while another still waits -> auth status runs as usual.
        let leaving = Task { try await provider.fetch() }
        let staying = Task { try await provider.fetch() }
        try await Task.sleep(for: .milliseconds(100))
        leaving.cancel()
        _ = try? await leaving.value
        let stayed = try await staying.value
        #expect(stayed.badges.map(\.text) == ["Pro"])
        #expect(lines("auth").count == 2)
        #expect(lines("done").count == 3)

        // 3. Model-call detection pauses automatic runs (no process spawned) until a manual retry.
        try "model".write(to: mode, atomically: true, encoding: .utf8)
        await #expect(throws: ClaudeCodeProvider.modelCallPausedError()) { try await provider.fetch() }
        try "ok".write(to: mode, atomically: true, encoding: .utf8)
        await #expect(throws: ClaudeCodeProvider.modelCallPausedError()) { try await provider.fetch() }
        #expect(lines("usage").count == 4)
        provider.prepareForManualRetry()
        let resumed = try await provider.fetch()
        #expect(resumed.groups.first?.windows.first?.remainingPercent == 79)
        #expect(lines("usage").count == 5)

        // 4. Missing CLI is reported as not installed.
        let missing = ClaudeCodeProvider(timeoutSeconds: 5, testExecutablePath: dir.appendingPathComponent("nope").path)
        do {
            _ = try await missing.fetch()
            Issue.record("Expected cliNotFound")
        } catch let err as ProviderError {
            #expect(err.kind == .cliNotFound)
        }
    }

    @Test("BL-028: with a recent plan lookup, a run returns as soon as claude prints a clean answer; the process is never stopped early, the next run waits for it, and anything else still waits for the exit")
    func earlyAnswer() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("um-bl028-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = dir.appendingPathComponent("calls.log")
        let mode = dir.appendingPathComponent("mode")
        try "ok".write(to: mode, atomically: true, encoding: .utf8)
        let script = dir.appendingPathComponent("claude")
        // Like the real CLI: the full answer first, then about 1.5 s more before exiting.
        try """
        #!/bin/sh
        LOG='\(log.path)'
        if [ "$1" = "auth" ]; then
          echo "auth" >> "$LOG"
          echo '{"loggedIn":true,"subscriptionType":"max","planTier":"max"}'
          exit 0
        fi
        echo "start" >> "$LOG"
        if [ "$(cat '\(mode.path)')" = "empty" ]; then
          echo '{"type":"result","is_error":false,"num_turns":0,"total_cost_usd":0,"local_command":"usage","result":"Unable to fetch usage right now"}'
        else
          echo '{"type":"result","is_error":false,"num_turns":0,"total_cost_usd":0,"local_command":"usage","result":"Current session: 30% used · resets Dec 7 at 10:30pm (America/Los_Angeles)"}'
        fi
        sleep 1.5
        echo "end" >> "$LOG"
        """.write(to: script, atomically: true, encoding: .utf8)
        _ = chmod(script.path, 0o755)
        func events() -> [String] {
            ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }
        let provider = ClaudeCodeProvider(timeoutSeconds: 10, authTimeoutSeconds: 5, testExecutablePath: script.path)
        let clock = ContinuousClock()

        // 1. No plan lookup yet: the first run waits for the exit, then reads the plan.
        var start = clock.now
        let first = try await provider.fetch()
        #expect(clock.now - start >= .milliseconds(1400))
        #expect(first.badges.map(\.text).isEmpty == false)
        #expect(events() == ["start", "end", "auth"])

        // 2. Recent plan lookup: the answer comes back before claude exits, with the plan badge reused.
        start = clock.now
        let second = try await provider.fetch()
        #expect(clock.now - start < .milliseconds(1000))
        #expect(second.groups.first?.windows.first?.remainingPercent == 70)
        #expect(second.badges.map(\.text) == first.badges.map(\.text))
        #expect(events() == ["start", "end", "auth", "start"])

        // 3. The next run starts only after that claude process has exited on its own (never stopped early).
        _ = try await provider.fetch()
        #expect(events() == ["start", "end", "auth", "start", "end", "start"])

        // 4. An answer without quota lines is not taken early: the run waits for the exit and classifies it as before.
        try "empty".write(to: mode, atomically: true, encoding: .utf8)
        start = clock.now
        do {
            _ = try await provider.fetch()
            Issue.record("Expected a network failure")
        } catch let err as ProviderError {
            #expect(err.kind == .networkFailure)
        }
        #expect(clock.now - start >= .milliseconds(1400))
        #expect(events() == ["start", "end", "auth", "start", "end", "start", "end", "start", "end", "auth"])
    }
}

// MARK: - Deferred batch 1 (C-04 … C-07, F-08, F-09, F-12, S-EMAIL, BL-016)

private final class MutableClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date
    init(_ value: Date) { self.value = value }
    var date: Date {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

private final class CountingResetProvider: UsageProvider, @unchecked Sendable {
    let id: ProviderID
    private let lock = NSLock()
    private var calls = 0
    private let clock: MutableClock
    private let resetAfter: TimeInterval
    init(id: ProviderID, clock: MutableClock, resetAfter: TimeInterval) {
        self.id = id
        self.clock = clock
        self.resetAfter = resetAfter
    }
    private var hangFrom = Int.max
    var fetchCount: Int { lock.withLock { calls } }
    /// From the `call`-th fetch on (1-based), fetches hang until cancelled (BL-026).
    func hangFromCall(_ call: Int) { lock.withLock { hangFrom = call } }
    func fetch() async throws -> ProviderSnapshot {
        let hangs = lock.withLock { () -> Bool in
            calls += 1
            return calls >= hangFrom
        }
        if hangs {
            try await Task.sleep(for: .seconds(30))
        }
        let at = clock.date
        return ProviderSnapshot(
            providerID: id,
            groups: [QuotaGroup(id: "g", title: "G", windows: [
                QuotaWindow(id: "w", label: "5小时额度", shortLabel: "5小时", remainingFraction: 0.4,
                            resetState: .scheduled(at.addingTimeInterval(resetAfter)), windowMinutes: 300)
            ])],
            fetchedAt: at
        )
    }
}

@Suite("Deferred batch 1")
struct DeferredBatchOneTests {
    @Test("C-07: error text names the service exactly once; the model-call pause has its own kind")
    func messageWithProviderName() {
        let named = ProviderError(provider: .claudeCode, kind: .cancelled, userMessage: "已取消 Claude Code 刷新")
        #expect(named.messageWithProviderName == "已取消 Claude Code 刷新")
        let unnamed = ProviderError(provider: .claudeCode, kind: .processFailed, userMessage: "无法启动 claude 命令行")
        #expect(unnamed.messageWithProviderName == "Claude Code：无法启动 claude 命令行")
        let agy = ProviderError(provider: .antigravity, kind: .cliNotFound, userMessage: "未找到 agy 命令行")
        #expect(agy.messageWithProviderName == "Antigravity：未找到 agy 命令行")
        #expect(ClaudeCodeProvider.modelCallPausedError().kind == .paused)
    }

    @Test("S-EMAIL: emails still redacted; long letter/digit runs and huge inputs redact in linear time")
    func boundedEmailRedaction() {
        let plain = Sanitizer.redactSensitiveInfo("contact someone.name+tag@example.co.uk now", maxLength: 280)
        #expect(plain == "contact [REDACTED_EMAIL] now")

        let longLocal = String(repeating: "a", count: 100) + "@example.com"
        let out = Sanitizer.redactSensitiveInfo(longLocal, maxLength: 280)
        #expect(!out.contains("@example.com"))
        #expect(out.hasSuffix("[REDACTED_EMAIL]"))

        let run = String(repeating: "ab12", count: 4_096) // 16KB with no '@': was ~3.6s (O(n^2))
        var t0 = Date()
        _ = Sanitizer.redactSensitiveInfo(run, maxLength: 280)
        #expect(Date().timeIntervalSince(t0) < 0.5)

        // A space just inside the scan limit, so the whole 64 KB is scanned rather than replaced by the
        // no-break note (QUAL-20-01): this is the worst case the linear-time claim is about.
        let huge = String(repeating: "x", count: Sanitizer.maxRedactionInputLength - 10) + " "
            + String(repeating: "x", count: 300_000) + "@example.com"
        t0 = Date()
        let hugeOut = Sanitizer.redactSensitiveInfo(huge, maxLength: 280)
        #expect(Date().timeIntervalSince(t0) < 2.5) // ~0.6s measured; generous for parallel test runs
        #expect(hugeOut.count <= 280)
        #expect(hugeOut.hasPrefix("xxx") && hugeOut != Sanitizer.omittedUnbrokenOutput)
        // No whitespace at all within the limit: a fixed note, never an empty detail or a cut-off fragment.
        let unbroken = String(repeating: "y", count: 70_000)
        #expect(Sanitizer.redactSensitiveInfo(unbroken) == Sanitizer.omittedUnbrokenOutput)
    }

    @Test("C-06: subprocess deadlines use the uptime clock (stops in sleep), which moves forward like DispatchTime")
    func uptimeClock() async throws {
        let first = UptimeClock.now()
        try await Task.sleep(for: .milliseconds(60))
        let second = UptimeClock.now()
        #expect(second - first >= 0.05)
        #expect(second - first < 5)
        #expect(abs(UptimeClock.now() - TimeInterval(DispatchTime.now().uptimeNanoseconds) / 1e9) < 0.5)
    }

    @Test("F-09: the safety check hands back the canonical path it verified; unsafe dirs give nil")
    func safeCanonicalDirectory() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("um-f09-\(UUID().uuidString)", isDirectory: true)
        let real = base.appendingPathComponent("real", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        _ = chmod(base.path, 0o700)
        _ = chmod(real.path, 0o700)
        let link = base.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)

        let canonical = try #require(CLIEnvironment.safeCanonicalDirectory(link.path, allowTempForTesting: true))
        #expect(canonical == real.resolvingSymlinksInPath().path)
        #expect(!canonical.hasSuffix("/link"))
        // Without the testing exemption a temp dir is refused, and both entry points agree.
        #expect(CLIEnvironment.safeCanonicalDirectory(link.path) == nil)
        #expect(CLIEnvironment.isSafeDirectory(link.path) == false)
        #expect(CLIEnvironment.safeCanonicalDirectory("relative/dir") == nil)
    }

    @Test("F-12: providers keep cached snapshots by default; Antigravity's own hook strips legacy groups")
    func cacheMigrationHook() {
        let snap = ProviderSnapshot(providerID: .codex, groups: [QuotaGroup(id: "g", title: "G", windows: [
            QuotaWindow(id: "w", label: "5h", shortLabel: "5h", remainingFraction: 0.5, resetState: .untouched)
        ])])
        #expect(MockProvider(id: .codex, result: .success(snap)).migrateCachedSnapshot(snap) == snap)
        let legacy = ProviderSnapshot(providerID: .antigravity, groups: [
            QuotaGroup(id: "agy-group-1-Claude and GPT models", title: "Claude & GPT", shortTitle: "Claude/GPT", windows: [
                QuotaWindow(id: "w", label: "每日额度", shortLabel: "每日", remainingFraction: 0.1, resetState: .untouched)
            ])
        ])
        #expect(AntigravityProvider().migrateCachedSnapshot(legacy) == nil)
    }

    @Test("F-08: one extra refresh just after a reset passes; never twice, never for disabled services or while paused")
    @MainActor
    func resetRefresh() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("um-f08-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let testDefaults = TestDefaults()
        let defaults = testDefaults.defaults
        defer { testDefaults.remove() }
        let prefs = AppPreferences(defaults: defaults)
        prefs.enabledProviders = [.codex, .antigravity]

        let clock = MutableClock(Date(timeIntervalSince1970: 1_800_000_000))
        let codex = CountingResetProvider(id: .codex, clock: clock, resetAfter: 100)
        let agy = CountingResetProvider(id: .antigravity, clock: clock, resetAfter: 4 * 3600)
        let store = UsageStore(
            providers: [codex, agy],
            preferences: prefs,
            cacheStore: UsageCacheStore(directory: dir),
            clock: { clock.date },
            autoStartTimers: false
        )
        defer { store.shutdown() }
        store.refreshAll(force: true)
        for _ in 0..<50 where store.isAnyRefreshing { try await Task.sleep(for: .milliseconds(10)) }
        #expect(codex.fetchCount == 1 && agy.fetchCount == 1)

        // Automatic refresh off (asleep / locked / hidden everywhere): nothing is scheduled.
        #expect(store.scheduledResetRefreshDate == nil)
        store.updateTimerLifecycle(clockActive: true, refreshActive: true, refreshIfStale: false)
        let resetAt = clock.date.addingTimeInterval(100)
        let fire = try #require(store.scheduledResetRefreshDate)
        #expect(fire >= resetAt.addingTimeInterval(UsageStore.resetRefreshDelayRange.lowerBound - 0.01))
        #expect(fire <= resetAt.addingTimeInterval(UsageStore.resetRefreshDelayRange.upperBound + 0.01))

        // Past the Codex reset: only Codex is due, and it is refreshed exactly once.
        clock.date = resetAt.addingTimeInterval(30)
        #expect(store.providersDueForResetRefresh(at: clock.date) == [.codex])
        store.fireResetRefresh()
        for _ in 0..<50 where store.isAnyRefreshing { try await Task.sleep(for: .milliseconds(10)) }
        #expect(codex.fetchCount == 2 && agy.fetchCount == 1)
        #expect(store.providersDueForResetRefresh(at: clock.date).isEmpty)
        store.fireResetRefresh()
        for _ in 0..<50 where store.isAnyRefreshing { try await Task.sleep(for: .milliseconds(10)) }
        #expect(codex.fetchCount == 2)

        // A disabled service is never due.
        clock.date = clock.date.addingTimeInterval(200)
        store.setProviderEnabled(.codex, enabled: false)
        #expect(store.providersDueForResetRefresh(at: clock.date).isEmpty)

        // A reset only seconds old waits for the minimum delay (the service may not have rolled over yet).
        let agyReset = Date(timeIntervalSince1970: 1_800_000_000).addingTimeInterval(4 * 3600)
        clock.date = agyReset.addingTimeInterval(5)
        #expect(store.providersDueForResetRefresh(at: clock.date) == [.antigravity])
        store.fireResetRefresh()
        #expect(agy.fetchCount == 1)

        // Paused (asleep / locked): an enabled, due service still gets no request, and no timer is left.
        clock.date = agyReset.addingTimeInterval(40)
        store.updateTimerLifecycle(clockActive: false, refreshActive: false, refreshIfStale: false)
        #expect(store.scheduledResetRefreshDate == nil)
        #expect(store.providersDueForResetRefresh(at: clock.date, settle: UsageStore.resetRefreshDelayRange.lowerBound) == [.antigravity])
        store.fireResetRefresh()
        for _ in 0..<20 where store.isAnyRefreshing { try await Task.sleep(for: .milliseconds(10)) }
        #expect(codex.fetchCount == 2 && agy.fetchCount == 1)

        // Resumed: now it is refreshed once.
        store.updateTimerLifecycle(clockActive: true, refreshActive: true, refreshIfStale: false)
        store.fireResetRefresh()
        for _ in 0..<50 where store.isAnyRefreshing { try await Task.sleep(for: .milliseconds(10)) }
        #expect(agy.fetchCount == 2)
    }

    @Test("BL-026: a reset's extra refresh cancelled by sleep / lock runs again on resume, still only once")
    @MainActor
    func resetRefreshSurvivesCancellation() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("um-bl026r-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let testDefaults = TestDefaults()
        defer { testDefaults.remove() }
        let prefs = AppPreferences(defaults: testDefaults.defaults)
        prefs.enabledProviders = [.codex]

        let clock = MutableClock(Date(timeIntervalSince1970: 1_800_000_000))
        let codex = CountingResetProvider(id: .codex, clock: clock, resetAfter: 100)
        let store = UsageStore(
            providers: [codex],
            preferences: prefs,
            cacheStore: UsageCacheStore(directory: dir),
            clock: { clock.date },
            autoStartTimers: false
        )
        defer { store.shutdown() }
        store.refreshAll(force: true)
        for _ in 0..<50 where store.isAnyRefreshing { try await Task.sleep(for: .milliseconds(10)) }
        store.updateTimerLifecycle(clockActive: true, refreshActive: true, refreshIfStale: false)

        // The reset passes; its extra refresh starts but hangs, then the Mac sleeps / locks.
        clock.date = clock.date.addingTimeInterval(130)
        codex.hangFromCall(2)
        store.fireResetRefresh()
        for _ in 0..<50 where codex.fetchCount < 2 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(codex.fetchCount == 2)
        #expect(store.state(for: .codex).isRefreshing)
        store.cancelInFlightRefreshes()
        store.updateTimerLifecycle(clockActive: false, refreshActive: false, refreshIfStale: false)
        #expect(!store.state(for: .codex).isRefreshing)

        // Resumed: the reset is still due and gets its refresh, which lands this time.
        codex.hangFromCall(Int.max)
        store.updateTimerLifecycle(clockActive: true, refreshActive: true, refreshIfStale: false)
        #expect(store.providersDueForResetRefresh(at: clock.date) == [.codex])
        store.fireResetRefresh()
        for _ in 0..<50 where store.isAnyRefreshing { try await Task.sleep(for: .milliseconds(10)) }
        #expect(codex.fetchCount == 3)
        #expect(store.providersDueForResetRefresh(at: clock.date).isEmpty)
        store.fireResetRefresh()
        for _ in 0..<20 where store.isAnyRefreshing { try await Task.sleep(for: .milliseconds(10)) }
        #expect(codex.fetchCount == 3)
    }

    @Test("BL-026: after wake / unlock the first automatic refresh follows the data's age; a round that just started pushes it a full interval out")
    @MainActor
    func autoRefreshTimerFollowsDataAge() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("um-bl026t-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let testDefaults = TestDefaults()
        defer { testDefaults.remove() }
        let prefs = AppPreferences(defaults: testDefaults.defaults)
        prefs.enabledProviders = [.codex]
        prefs.refreshIntervalMinutes = 30
        let interval: TimeInterval = 30 * 60

        let clock = MutableClock(Date(timeIntervalSince1970: 1_800_000_000))
        let store = UsageStore(
            providers: [CountingResetProvider(id: .codex, clock: clock, resetAfter: 4 * 3600)],
            preferences: prefs,
            cacheStore: UsageCacheStore(directory: dir),
            clock: { clock.date },
            autoStartTimers: false
        )
        defer { store.shutdown() }
        // No data yet: a full interval (the stale-data refresh covers "now").
        #expect(store.firstAutoRefreshDelay(interval: interval, at: clock.date) == interval)

        store.refreshAll(force: true)
        for _ in 0..<50 where store.isAnyRefreshing { try await Task.sleep(for: .milliseconds(10)) }
        let fetched = clock.date

        // Data 29 minutes old: refresh when it turns 30 (floored to the minimum delay), not 30 minutes from now.
        #expect(store.firstAutoRefreshDelay(interval: interval, at: fetched.addingTimeInterval(29 * 60)) == UsageStore.minimumFirstAutoRefreshDelay)
        #expect(store.firstAutoRefreshDelay(interval: interval, at: fetched.addingTimeInterval(10 * 60)) == 20 * 60)
        // Already stale: a full interval, since the wake path refreshes stale data right away.
        #expect(store.firstAutoRefreshDelay(interval: interval, at: fetched.addingTimeInterval(31 * 60)) == interval)

        // The real timer uses it on resume.
        clock.date = fetched.addingTimeInterval(10 * 60)
        store.updateTimerLifecycle(clockActive: true, refreshActive: true, refreshIfStale: false)
        let fire = try #require(store.scheduledAutoRefreshDate)
        #expect(abs(fire.timeIntervalSinceNow - 20 * 60) < 5)

        // RR-01: a full round started right after (launch order: timers, then refreshAll) pushes the next automatic
        // round a full interval out, instead of firing again once the replaced data would have turned stale.
        store.refreshAll(force: true)
        #expect(store.isAnyRefreshing)
        #expect(store.firstAutoRefreshDelay(interval: interval, at: clock.date) == interval)
        let afterRound = try #require(store.scheduledAutoRefreshDate)
        #expect(abs(afterRound.timeIntervalSinceNow - interval) < 5)
        for _ in 0..<50 where store.isAnyRefreshing { try await Task.sleep(for: .milliseconds(10)) }

        // Wake with almost-stale data that also had an error-free stale check: no second round within a minute.
        clock.date = clock.date.addingTimeInterval(interval - 1)
        store.updateTimerLifecycle(clockActive: false, refreshActive: false, refreshIfStale: false)
        store.updateTimerLifecycle(clockActive: true, refreshActive: true, refreshIfStale: false)
        clock.date = clock.date.addingTimeInterval(2.5)
        store.updateTimerLifecycle(clockActive: true, refreshActive: true, refreshIfStale: true)
        #expect(store.isAnyRefreshing)
        let afterWake = try #require(store.scheduledAutoRefreshDate)
        #expect(abs(afterWake.timeIntervalSinceNow - interval) < 5)
        for _ in 0..<50 where store.isAnyRefreshing { try await Task.sleep(for: .milliseconds(10)) }
    }

    @Test("BL-016: menu header and widget footer share one relative-time status line")
    @MainActor
    func sharedRelativeStatusLine() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("um-bl016-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let testDefaults = TestDefaults()
        let defaults = testDefaults.defaults
        defer { testDefaults.remove() }
        let prefs = AppPreferences(defaults: defaults)
        prefs.enabledProviders = [.codex]

        let clock = MutableClock(Date(timeIntervalSince1970: 1_800_000_000))
        let store = UsageStore(
            providers: [CountingResetProvider(id: .codex, clock: clock, resetAfter: 3600)],
            preferences: prefs,
            cacheStore: UsageCacheStore(directory: dir),
            clock: { clock.date },
            autoStartTimers: false
        )
        defer { store.shutdown() }
        #expect(store.headerStatusText == "尚未更新")
        store.refreshAll(force: true)
        for _ in 0..<50 where store.isAnyRefreshing { try await Task.sleep(for: .milliseconds(10)) }
        #expect(store.headerStatusText == "刚刚更新")
        clock.date = clock.date.addingTimeInterval(3 * 60 + 5)
        store.refreshClockNow()
        #expect(store.headerStatusText == "3分钟前")
    }
}

// MARK: - BL-007: other users' Macs (installed-service defaults, system proxy, legacy Claude path)

@Suite("BL-007 General macOS compatibility")
struct GeneralCompatibilityTests {
    @Test("Default services follow installed CLIs; none installed -> all on; an explicit choice always wins")
    @MainActor
    func installedServicesDefault() {
        #expect(AppPreferences.installedProvidersDefault(isInstalled: { $0 == .claudeCode }) == [.claudeCode])
        #expect(AppPreferences.installedProvidersDefault(isInstalled: { _ in false }) == Set(ProviderID.allCases))
        #expect(AppPreferences.installedProvidersDefault(isInstalled: { _ in true }) == Set(ProviderID.allCases))

        let testDefaults = TestDefaults()
        let defaults = testDefaults.defaults
        defer { testDefaults.remove() }
        let fresh = AppPreferences(defaults: defaults, defaultEnabledProviders: { [.codex] })
        #expect(fresh.enabledProviders == [.codex])
        // Not persisted: a CLI installed later is picked up on the next launch.
        #expect(defaults.object(forKey: AppPreferences.Keys.enabledProviders) == nil)
        #expect(AppPreferences(defaults: defaults, defaultEnabledProviders: { [.codex, .antigravity] }).enabledProviders == [.codex, .antigravity])

        fresh.setProvider(.antigravity, enabled: true)
        #expect(AppPreferences(defaults: defaults, defaultEnabledProviders: { [.claudeCode] }).enabledProviders == [.codex, .antigravity])
        #expect(AppPreferences.loadPersistedEnabledProviders(defaults: defaults, fallback: { [] }) == [.codex, .antigravity])
        // Without a fallback the historical default (all services) stays.
        let untouched = TestDefaults()
        defer { untouched.remove() }
        #expect(AppPreferences(defaults: untouched.defaults).enabledProviders == Set(ProviderID.allCases))
    }

    @Test("Menus mark services whose CLI is missing, and pick up an install on the next check")
    @MainActor
    func notInstalledMenuTitles() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("um-bl007-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let testDefaults = TestDefaults()
        let defaults = testDefaults.defaults
        defer { testDefaults.remove() }

        final class Installed: @unchecked Sendable {
            private let lock = NSLock()
            private var ids: Set<ProviderID> = [.codex]
            func contains(_ id: ProviderID) -> Bool { lock.withLock { ids.contains(id) } }
            func add(_ id: ProviderID) { _ = lock.withLock { ids.insert(id) } }
        }
        let installed = Installed()
        let store = UsageStore(
            providers: [MockProvider(id: .codex, result: .failure(ProviderError(provider: .codex, kind: .timeout, userMessage: "x"))),
                        MockProvider(id: .claudeCode, result: .failure(ProviderError(provider: .claudeCode, kind: .timeout, userMessage: "x")))],
            preferences: AppPreferences(defaults: defaults),
            cacheStore: UsageCacheStore(directory: dir),
            isProviderInstalled: { installed.contains($0) },
            autoStartTimers: false
        )
        defer { store.shutdown() }
        #expect(store.providerMenuTitle(.codex) == "Codex")
        #expect(store.providerMenuTitle(.claudeCode) == "Claude Code（未安装）")
        installed.add(.claudeCode)
        store.refreshInstalledProviders()
        #expect(store.providerMenuTitle(.claudeCode) == "Claude Code")
    }

    @Test("System HTTP(S) proxy reaches the CLIs; explicit variables win; bad hosts, ports and exceptions are dropped")
    func systemProxy() {
        let settings: [String: Any] = [
            "HTTPSEnable": NSNumber(value: 1), "HTTPSProxy": "127.0.0.1", "HTTPSPort": NSNumber(value: 7890),
            "HTTPEnable": NSNumber(value: 1), "HTTPProxy": "proxy.example.com", "HTTPPort": NSNumber(value: 8080),
            "ExceptionsList": ["*.local", "169.254/16", "bad host;rm -rf", "localhost"]
        ]
        let env = CLIEnvironment.systemProxyEnvironment(from: settings)
        #expect(env["HTTPS_PROXY"] == "http://127.0.0.1:7890")
        #expect(env["https_proxy"] == "http://127.0.0.1:7890")
        #expect(env["HTTP_PROXY"] == "http://proxy.example.com:8080")
        #expect(env["NO_PROXY"] == "localhost,127.0.0.1,::1,.local,169.254/16")

        #expect(CLIEnvironment.systemProxyEnvironment(from: [:]).isEmpty)
        #expect(CLIEnvironment.systemProxyEnvironment(from: ["HTTPSEnable": NSNumber(value: 0), "HTTPSProxy": "127.0.0.1", "HTTPSPort": NSNumber(value: 7890)]).isEmpty)
        #expect(CLIEnvironment.systemProxyEnvironment(from: ["HTTPSEnable": NSNumber(value: 1), "HTTPSProxy": "evil host\nX", "HTTPSPort": NSNumber(value: 7890)]).isEmpty)
        // A bare trailing newline (no space) is refused too, in hosts and in exceptions.
        #expect(CLIEnvironment.systemProxyEnvironment(from: ["HTTPSEnable": NSNumber(value: 1), "HTTPSProxy": "evil.com\n", "HTTPSPort": NSNumber(value: 7890)]).isEmpty)
        let newlineException = CLIEnvironment.systemProxyEnvironment(from: [
            "HTTPSEnable": NSNumber(value: 1), "HTTPSProxy": "127.0.0.1", "HTTPSPort": NSNumber(value: 7890),
            "ExceptionsList": ["foo.com\n", "ok.example"]
        ])
        #expect(newlineException["NO_PROXY"] == "localhost,127.0.0.1,::1,ok.example")
        #expect(CLIEnvironment.systemProxyEnvironment(from: ["HTTPSEnable": NSNumber(value: 1), "HTTPSProxy": "127.0.0.1", "HTTPSPort": NSNumber(value: 70_000)]).isEmpty)
        #expect(CLIEnvironment.systemProxyEnvironment(from: ["HTTPSEnable": NSNumber(value: 1), "HTTPSProxy": "::1", "HTTPSPort": NSNumber(value: 1080)])["HTTPS_PROXY"] == "http://[::1]:1080")

        // Applied when the app has no proxy variables (started from Finder) ...
        let fromFinder = CLIEnvironment.whitelistedEnvironment(sourceEnv: ["HOME": "/Users/test"], systemProxySettings: settings)
        #expect(fromFinder["HTTPS_PROXY"] == "http://127.0.0.1:7890")
        // ... but never over variables the user set explicitly.
        let explicit = CLIEnvironment.whitelistedEnvironment(
            sourceEnv: ["HOME": "/Users/test", "https_proxy": "http://10.0.0.1:3128"],
            systemProxySettings: settings
        )
        #expect(explicit["https_proxy"] == "http://10.0.0.1:3128")
        #expect(explicit["HTTPS_PROXY"] == nil && explicit["HTTP_PROXY"] == nil)
    }

    @Test("Claude Code's older per-user install is only a last-resort location and gets node on its PATH")
    func legacyClaudeLocalPath() {
        let legacy = "\(NSHomeDirectory())/.claude/local"
        #expect(CLIEnvironment.legacyFallbackPaths == [legacy])
        // Never ahead of the usual install locations, so a leftover old copy can't shadow the claude in use.
        #expect(!CLIEnvironment.trustedToolPaths.contains(legacy))

        let modern = ResolvedExecutable(executablePath: "/opt/homebrew/bin/claude", extraSafePathDirs: ["/opt/homebrew/bin"])
        #expect(ClaudeCodeProvider.addingNodeForLegacyInstall(modern) == modern)
        let canonicalLegacy = URL(fileURLWithPath: legacy).resolvingSymlinksInPath().path
        let old = ResolvedExecutable(executablePath: canonicalLegacy + "/claude", extraSafePathDirs: [canonicalLegacy])
        let withNode = ClaudeCodeProvider.addingNodeForLegacyInstall(old)
        #expect(withNode.executablePath == old.executablePath)
        #expect(withNode.extraSafePathDirs.first == canonicalLegacy)
        if let node = CLIEnvironment.findExecutableResolved(named: "node") {
            #expect(Set(node.extraSafePathDirs).isSubset(of: Set(withNode.extraSafePathDirs)))
        }
    }
}

@Suite("F-11 Shared menu model")
struct SharedMenuModelTests {
    @Test("Menu bar and widget menus come from one list: fixed order, titles, checks and enabled states")
    @MainActor
    func sharedMenuEntries() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("um-f11-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let testDefaults = TestDefaults()
        let defaults = testDefaults.defaults
        defer { testDefaults.remove() }

        let prefs = AppPreferences(defaults: defaults)
        let store = UsageStore(
            providers: ProviderID.allCases.map { MockProvider(id: $0, result: .failure(ProviderError(provider: $0, kind: .timeout, userMessage: "x"))) },
            preferences: prefs,
            cacheStore: UsageCacheStore(directory: dir),
            isProviderInstalled: { $0 != .antigravity },
            autoStartTimers: false
        )
        defer { store.shutdown() }

        let entries = AppMenuModel.entries(store: store, isWidgetVisible: true)
        #expect(entries.map { $0.title ?? "—" } == [
            "立即刷新", "—", "隐藏桌面小组件", prefs.showPercentInMenuBar ? "隐藏菜单栏额度" : "显示菜单栏额度",
            "—", "监控服务", "卡片样式", "窗口层级", "自动刷新频率", "满额触发计时", "—", "退出",
        ])
        #expect(entries[0] == .item(title: "立即刷新", action: .refreshAll, isEnabled: true, isChecked: nil))
        // Top-level items never carry a checkmark gutter; radio options live in submenus.
        for entry in entries {
            if case let .item(_, _, _, isChecked) = entry {
                #expect(isChecked == nil)
            }
        }
        #expect(AppMenuModel.entries(store: store, isWidgetVisible: false)[2].title == "显示桌面小组件")

        guard case let .submenu(_, services) = entries[5],
              case let .submenu(_, styles) = entries[6],
              case let .submenu(_, pins) = entries[7],
              case let .submenu(_, intervals) = entries[8],
              case let .submenu(_, triggers) = entries[9]
        else {
            Issue.record("expected five submenus")
            return
        }
        #expect(triggers == [
            .item(title: "仅手动触发", action: .selectAutoTriggerCountdown(false), isEnabled: true, isChecked: true),
            .item(title: "自动触发", action: .selectAutoTriggerCountdown(true), isEnabled: true, isChecked: false),
        ])
        prefs.autoTriggerCountdown = true
        if case let .submenu(_, triggersOn) = AppMenuModel.entries(store: store, isWidgetVisible: true)[9] {
            #expect(triggersOn == [
                .item(title: "仅手动触发", action: .selectAutoTriggerCountdown(false), isEnabled: true, isChecked: false),
                .item(title: "自动触发", action: .selectAutoTriggerCountdown(true), isEnabled: true, isChecked: true),
            ])
        } else {
            Issue.record("expected trigger submenu")
        }
        prefs.autoTriggerCountdown = false
        // BL-019: 卡片样式 standard / mini, exactly one checked.
        #expect(styles == [
            .item(title: "标准", action: .selectCardStyle(.standard), isEnabled: true, isChecked: true),
            .item(title: "极简", action: .selectCardStyle(.mini), isEnabled: true, isChecked: false),
        ])
        #expect(services.count == store.providerOrder.count + 2)
        #expect(services.last == .item(title: "全部开启", action: .toggleAllProviders, isEnabled: true, isChecked: true))
        #expect(services.contains(.item(title: store.providerMenuTitle(.antigravity), action: .toggleProvider(.antigravity), isEnabled: true, isChecked: true)))
        #expect(store.providerMenuTitle(.antigravity).hasSuffix("（未安装）"))
        #expect(pins.count == WidgetPinMode.allCases.count)
        #expect(pins.filter { if case .item(_, _, _, true) = $0 { return true } else { return false } }.count == 1)
        #expect(intervals.map(\.title) == AppPreferences.refreshIntervalPresets.map { "每 \($0) 分钟" })
        #expect(intervals.contains(.item(title: "每 \(prefs.refreshIntervalMinutes) 分钟", action: .selectRefreshInterval(prefs.refreshIntervalMinutes), isEnabled: true, isChecked: true)))

        // One service off -> "全部开启" unchecked; all off -> refresh disabled.
        store.setProviderEnabled(.codex, enabled: false, refreshIfEnabled: false)
        guard case let .submenu(_, partial) = AppMenuModel.entries(store: store, isWidgetVisible: true)[5] else { return }
        #expect(partial.last == .item(title: "全部开启", action: .toggleAllProviders, isEnabled: true, isChecked: false))
        #expect(partial.first == .item(title: store.providerMenuTitle(store.providerOrder[0]), action: .toggleProvider(store.providerOrder[0]), isEnabled: true, isChecked: store.isProviderEnabled(store.providerOrder[0])))
        store.setAllProvidersEnabled(false, refreshNewlyEnabled: false)
        #expect(AppMenuModel.refreshEntry(store: store) == .item(title: "立即刷新", action: .refreshAll, isEnabled: false, isChecked: nil))
    }
}

@Suite("V-08 Provider registry and probe preferences")
struct ProviderRegistryTests {
    @Test("One registry lists every built-in service once, in menu order; probe reads the app's own preferences")
    func registryAndProbeDomain() throws {
        #expect(ProviderRegistry.makeDefaultProviders().map(\.id) == ProviderID.allCases)

        #expect(AppPreferences.probeDefaults(bundleIdentifier: "com.example.app") === UserDefaults.standard)
        #expect(AppPreferences.probeDefaults(bundleIdentifier: nil) !== UserDefaults.standard)

        let plistURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/Info.plist")
        let plist = try #require(NSDictionary(contentsOf: plistURL))
        #expect(plist["CFBundleIdentifier"] as? String == AppIdentity.defaultBundleIdentifier)
        #expect(AppPreferences.appDefaultsDomain == AppIdentity.defaultBundleIdentifier)
        #expect(Sanitizer.validatedBundleIdentifier(nil) == AppIdentity.defaultBundleIdentifier)
    }
}

@Suite("Full-audit fixes (BL-009)")
struct FullAuditFixTests {
    @Test("RU-1: the paused error gets a short menu-bar title; other errors keep their full message")
    func pausedErrorHasShortMenuSummary() {
        let paused = ClaudeCodeProvider.modelCallPausedError()
        #expect(paused.menuSummary.hasPrefix("Claude Code："))
        #expect(paused.menuSummary.count <= 40)
        #expect(paused.menuSummary.count < paused.messageWithProviderName.count)

        let timeout = ProviderError(provider: .codex, kind: .timeout, userMessage: "Codex 请求超时，请检查网络后重试")
        #expect(timeout.menuSummary == timeout.messageWithProviderName)
    }

    @Test("V2-1: the CLI-not-found hint no longer claims the terminal PATH is never read")
    func cliNotFoundHintIsAccurate() {
        for source in ["CodexProvider", "AntigravityProvider", "ClaudeCodeProvider"] {
            let url = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Sources/ACCUsageMonitorCore/\(source).swift")
            let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            #expect(!text.isEmpty)
            #expect(!text.contains("不读终端 PATH"))
            #expect(text.contains("只在常用目录查找"))
        }
    }

    @Test("QUAL-1: picking the interval or window level that is already selected notifies nobody; clamped values notify once")
    @MainActor
    func reselectingCurrentValueIsANoOp() {
        let testDefaults = TestDefaults()
        let defaults = testDefaults.defaults
        defer { testDefaults.remove() }
        let prefs = AppPreferences(defaults: defaults)

        var intervalHits = 0
        prefs.addRefreshIntervalObserver { _ in intervalHits += 1 }
        var pinHits = 0
        prefs.onPinModeChanged = { _ in pinHits += 1 }

        prefs.refreshIntervalMinutes = prefs.refreshIntervalMinutes
        #expect(intervalHits == 0)
        prefs.refreshIntervalMinutes = 10
        #expect(intervalHits == 1)
        prefs.refreshIntervalMinutes = 10
        #expect(intervalHits == 1)
        prefs.refreshIntervalMinutes = 500 // clamped to the max: one notification
        #expect(prefs.refreshIntervalMinutes == AppPreferences.maxRefreshIntervalMinutes)
        #expect(intervalHits == 2)
        prefs.refreshIntervalMinutes = 999 // clamps to the same max: nothing changes
        #expect(intervalHits == 2)
        #expect(defaults.integer(forKey: AppPreferences.Keys.refreshInterval) == AppPreferences.maxRefreshIntervalMinutes)

        let current = prefs.pinMode
        prefs.pinMode = current
        #expect(pinHits == 0)
        prefs.pinMode = current == .desktop ? .floating : .desktop
        #expect(pinHits == 1)
    }

    @Test("SEC-4: Codex and Antigravity CLIs run in / instead of inheriting the caller's working directory; agy never self-updates in the background (BL-028)")
    func cliWorkingDirectoryIsNeutral() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("um-cwd-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let agyCwd = dir.appendingPathComponent("agy-cwd")
        let agyUpdate = dir.appendingPathComponent("agy-update")
        let agy = dir.appendingPathComponent("agy.sh")
        try """
        #!/bin/sh
        pwd -P > '\(agyCwd.path)'
        printf '%s' "$AGY_CLI_DISABLE_AUTO_UPDATE" > '\(agyUpdate.path)'
        echo '{"status":"SUCCESS","command":{"data":{"groups":[{"name":"Gemini","buckets":[{"id":"b1","window":"5h","remaining_fraction":0.5}]}]}}}'
        """.write(to: agy, atomically: true, encoding: .utf8)
        _ = chmod(agy.path, 0o755)
        _ = try await AntigravityProvider(timeoutSeconds: 5, testExecutablePath: agy.path).fetch()
        #expect(try String(contentsOf: agyCwd, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) == "/")
        #expect(try String(contentsOf: agyUpdate, encoding: .utf8) == "true")

        let codexCwd = dir.appendingPathComponent("codex-cwd")
        let codex = dir.appendingPathComponent("codex.sh")
        try """
        #!/bin/sh
        pwd -P > '\(codexCwd.path)'
        read line1
        printf '{"jsonrpc":"2.0","id":1,"result":{}}\\n'
        read line2
        read line3
        printf '{"jsonrpc":"2.0","id":2,"result":{"rateLimits":{"planType":"plus","primary":{"usedPercent":25,"windowDurationMins":300,"resetsAt":1900000000}}}}\\n'
        """.write(to: codex, atomically: true, encoding: .utf8)
        _ = chmod(codex.path, 0o755)
        _ = try await CodexProvider(timeoutSeconds: 5, testExecutablePath: codex.path).fetch()
        #expect(try String(contentsOf: codexCwd, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) == "/")
    }
}

// MARK: - BL-019 Urgency-First Presentation

@Suite("BL-019 Urgency-first presentation")
struct UrgencyFirstPresentationTests {
    private func window(_ id: String, _ fraction: Double, minutes: Int, reset: QuotaResetState = .unknown) -> QuotaWindow {
        let isFive = minutes == 300
        return QuotaWindow(
            id: id,
            label: isFive ? "5小时额度" : "每周额度",
            shortLabel: isFive ? "5小时" : "每周",
            remainingFraction: fraction,
            resetState: reset,
            windowMinutes: minutes
        )
    }

    @Test("Five tiers by remaining percent only: ≥50 normal, <50 notice, <30 low, <10 critical, 0 exhausted")
    func tierThresholds() {
        let cases: [(Int, QuotaTier)] = [
            (100, .normal), (50, .normal), (49, .notice), (30, .notice), (29, .low),
            (10, .low), (9, .critical), (1, .critical), (0, .exhausted), (-5, .exhausted),
        ]
        for (pct, expected) in cases {
            #expect(QuotaTier(remainingPercent: pct) == expected, "\(pct)%")
        }
        // Rounding follows the displayed percent: 0.4% shows as 0% and counts as used up.
        #expect(window("w", 0.004, minutes: 300).tier == .exhausted)
        #expect(window("w", 0.28, minutes: 10_080).tier == .low)
        #expect(QuotaTier.allCases.sorted() == [.normal, .notice, .low, .critical, .exhausted])
    }

    @Test("Each cell follows only its own percent: a used-up weekly window no longer dims a full 5-hour one")
    func cellStyleIsPerWindow() {
        let five = window("5h", 1.0, minutes: 300)
        let weekly = window("7d", 0.02, minutes: 10_080)
        #expect(five.cellStyle(isStale: false) == .tier(.normal))
        #expect(weekly.cellStyle(isStale: false) == .tier(.critical))
        #expect(five.cellStyle(isStale: true) == .stale)
        #expect(weekly.cellStyle(isStale: true) == .stale)
    }

    @Test("BL-024: compact countdown shows minutes like the main tile (2h28m, not 3h)")
    func compactCountdown() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func at(_ seconds: TimeInterval) -> String? {
            QuotaFormatter.formatCompactCountdown(for: .scheduled(now.addingTimeInterval(seconds)), now: now)
        }
        // The reported case: 2 h 28 min 40 s left showed as `3h` in the menu bar while the main tile said `2h 28m`.
        #expect(at(2 * 3_600 + 28 * 60 + 40) == "2h28m")
        #expect(at(30) == "1m")
        #expect(at(45 * 60) == "45m")
        #expect(at(59 * 60 + 1) == "59m")
        #expect(at(72 * 60) == "1h12m")
        #expect(at(3_600) == "1h")
        #expect(at(23 * 3_600 + 59 * 60 + 59) == "23h59m")
        #expect(at(3 * 86_400 + 15 * 3_600) == "3d15h")
        #expect(at(3 * 86_400 + 59 * 60) == "3d")
        #expect(at(-10) == "Now")
        #expect(QuotaFormatter.formatCompactCountdown(for: .untouched, now: now) == nil)
        #expect(QuotaFormatter.formatCompactCountdown(for: .unknown, now: now) == nil)
        #expect(QuotaFormatter.formatCompactCountdown(for: .scheduled(Date(timeIntervalSince1970: 1)), now: now) == nil)
    }

    @Test("Card style persists under its own key and ignores the legacy displayMode value")
    @MainActor
    func cardStylePersistence() {
        let testDefaults = TestDefaults()
        let defaults = testDefaults.defaults
        defer { testDefaults.remove() }
        defaults.set("compact", forKey: "accUsageMonitor.displayMode")

        let p1 = AppPreferences(defaults: defaults)
        #expect(p1.cardStyle == .standard)
        p1.cardStyle = .mini
        #expect(AppPreferences(defaults: defaults).cardStyle == .mini)
        defaults.set("bogus", forKey: AppPreferences.Keys.cardStyle)
        #expect(AppPreferences(defaults: defaults).cardStyle == .standard)
    }

    @Test("Menu bar strip: both windows per service, styles, recovery countdown, failures, loading and stale data")
    @MainActor
    func menuBarStrip() async {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("um-bl019-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let testDefaults = TestDefaults()
        let defaults = testDefaults.defaults
        defer { testDefaults.remove() }
        let prefs = AppPreferences(defaults: defaults)

        // 30 s of slack so the few seconds the test takes never tick the minute over (BL-024 shows minutes).
        let reset = Date().addingTimeInterval(72 * 60 + 30)
        let codex = ProviderSnapshot(providerID: .codex, groups: [QuotaGroup(id: "c", title: "Codex", windows: [
            window("5h", 0.0, minutes: 300, reset: .scheduled(reset)), window("7d", 0.44, minutes: 10_080),
        ])])
        let agy = ProviderSnapshot(providerID: .antigravity, groups: [QuotaGroup(id: "a", title: "Gemini", windows: [
            window("5h", 1.0, minutes: 300, reset: .untouched), window("7d", 0.02, minutes: 10_080),
        ])])
        let store = UsageStore(
            providers: [
                MockProvider(id: .codex, result: .success(codex)),
                MockProvider(id: .claudeCode, result: .failure(ProviderError(provider: .claudeCode, kind: .authRequired, userMessage: "x"))),
                MockProvider(id: .antigravity, result: .success(agy)),
            ],
            preferences: prefs,
            cacheStore: UsageCacheStore(directory: dir),
            autoStartTimers: false
        )
        defer { store.shutdown() }

        #expect(store.menuBarStripItems.map(\.content) == [.loading, .loading, .loading])

        store.refreshAll(force: true)
        for _ in 0..<100 where store.isAnyRefreshing {
            try? await Task.sleep(for: .milliseconds(20))
        }

        let items = store.menuBarStripItems
        #expect(items.map(\.provider) == [.codex, .claudeCode, .antigravity])
        #expect(items[0].content == .quotas(fiveHour: .recovering("1h12m"), weekly: .percent(44, .tier(.notice))))
        #expect(items[1].content == .failed)
        #expect(items[2].content == .quotas(fiveHour: .percent(100, .tier(.normal)), weekly: .percent(2, .tier(.critical))))

        // Disabled services disappear from the strip entirely.
        store.setProviderEnabled(.claudeCode, enabled: false, refreshIfEnabled: false)
        #expect(store.menuBarStripItems.map(\.provider) == [.codex, .antigravity])
    }
}

// MARK: - Full-audit fixes (BL-019 round)

/// Returns its results in order, then repeats the last one (success → failure for the stale-data path).
private final class SequenceProvider: UsageProvider, @unchecked Sendable {
    let id: ProviderID
    private let lock = NSLock()
    private var results: [Result<ProviderSnapshot, ProviderError>]
    init(id: ProviderID, _ results: [Result<ProviderSnapshot, ProviderError>]) {
        self.id = id
        self.results = results
    }
    func fetch() async throws -> ProviderSnapshot {
        let next: Result<ProviderSnapshot, ProviderError> = lock.withLock {
            results.count > 1 ? results.removeFirst() : results[0]
        }
        switch next {
        case let .success(snap): return snap
        case let .failure(err): throw err
        }
    }
}

@Suite("Full-audit fixes (BL-019)")
struct BL019AuditFixTests {
    @Test("SEC-B19-01: bare, single-quoted, hyphenated, prefixed and x-*-token secrets are masked; plain words are not")
    func sanitizerSiblingSweep() {
        let leaks: [(String, String)] = [
            ("token=abcdef1234567890", "abcdef1234567890"),
            (#"token="opaque123456""#, "opaque123456"),
            ("token='opaque123456'", "opaque123456"),
            ("secret: s3cr3tValue999", "s3cr3tValue999"),
            ("secret='abcdefgh'", "abcdefgh"),
            ("refresh-token=opaque123456", "opaque123456"),
            (#"{"refresh-token": "opaque123456"}"#, "opaque123456"),
            ("x-access-token: opaqueTok123", "opaqueTok123"),
            ("X-Auth-Token: opaqueTok123", "opaqueTok123"),
            ("client-secret=opaque123456", "opaque123456"),
            ("OPENAI_API_KEY=customrelaykey12345", "customrelaykey12345"),
            ("ANTHROPIC_AUTH_TOKEN=relay_tok_abcdef", "relay_tok_abcdef"),
            ("my_access_token=abcdef123456", "abcdef123456"),
            (#"{"OPENAI_API_KEY":"customrelaykey"}"#, "customrelaykey"),
            (#"{\"ANTHROPIC_AUTH_TOKEN\":\"relaytok\"}"#, "relaytok"),
            ("'my-refresh-token': 'abcdef'", "abcdef"),
            ("https://x.test/cb?OPENAI_API_KEY=abcdef&ok=1", "abcdef"),
        ]
        for (input, secret) in leaks {
            let out = Sanitizer.redactSensitiveInfo(input, maxLength: 280)
            #expect(!out.contains(secret), "leaked: \(input) -> \(out)")
            #expect(out.contains("[REDACTED]"), "not masked: \(input) -> \(out)")
        }
        #expect(Sanitizer.redactSensitiveInfo("https://x.test/cb?OPENAI_API_KEY=abcdef&ok=1", maxLength: 280).hasSuffix("&ok=1"))

        // Diagnostics that only mention the words must stay readable.
        for plain in ["token expired", "tokens: 5", "no secret found", "token: expired", "secret: none", "max_tokens=4096",
                      "input_tokens: 1234567890123", "input_token: 123456789012", "refresh failed: token invalid",
                      "Secret Service unavailable"] {
            #expect(Sanitizer.redactSensitiveInfo(plain, maxLength: 280) == plain)
        }

        // The five adversarial classes keep working with the shared key list.
        #expect(Sanitizer.redactSensitiveInfo("map[Authorization:[Bearer abcdefghijklmnop]]", maxLength: 280) == "map[Authorization:[Bearer [REDACTED]]]")
        #expect(Sanitizer.redactSensitiveInfo(#"{"token":"a\/b&cdefgh","next":"keepme"}"#, maxLength: 280) == #"{"token":"[REDACTED]","next":"keepme"}"#)
        #expect(Sanitizer.redactSensitiveInfo(#"{\"token\":\"ab\\\"cdefgh\",\"next\":\"keepme\"}"#, maxLength: 280) == #"{\"token\":\"[REDACTED]\",\"next\":\"keepme\"}"#)
        #expect(!Sanitizer.redactSensitiveInfo(#"{\"token\":\"ab\\\"cdef"#, maxLength: 280).contains("cdef"))
        #expect(Sanitizer.redactSensitiveInfo("{'token': 'abcdefgh', 'next': 'keepme'}", maxLength: 280) == "{'token': '[REDACTED]', 'next': 'keepme'}")
        for empty in [#"{"token":"","next":"keepme"}"#, #"{\"token\":\"\",\"next\":\"keepme\"}"#, "{'token': '', 'next': 'keepme'}"] {
            #expect(Sanitizer.redactSensitiveInfo(empty, maxLength: 280) == empty)
        }

        // 32KB adversarial inputs for the new prefix / lookbehind patterns stay linear.
        for unit in ["a_b-", "\"a_b_", "token=", "&a_b_", "'x-y_"] {
            let big = String(repeating: unit, count: 32_768 / unit.count)
            let t0 = Date()
            _ = Sanitizer.redactSensitiveInfo(big, maxLength: 280)
            #expect(Date().timeIntervalSince(t0) < 2.0, "slow on \(unit)") // ~0.3s measured; generous for parallel runs
        }
    }

    @Test("SEC-B19-02: Claude diagnostics are redacted before shortening, so a key cut at the limit never leaks")
    func claudeRedactsBeforeTruncating() throws {
        let jwt = "eyJ" + String(repeating: "a", count: 150) + "." + String(repeating: "b", count: 140)
        let filler = " " + String(repeating: "z ", count: 37)
        let text = "usage unavailable " + jwt + filler + "sk-abcdefghijklmnopqrstu tail"
        let obj: [String: Any] = ["type": "result", "result": text, "is_error": false, "num_turns": 0,
                                  "total_cost_usd": 0, "local_command": "usage"]
        let stdout = try JSONSerialization.data(withJSONObject: obj)
        do {
            _ = try ClaudeCodeProvider.parseUsageCommandOutput(stdout: stdout, stderr: Data(), exitCode: 0, authStatus: nil)
            Issue.record("expected a no-usage error")
        } catch let error as ProviderError {
            let detail = try #require(error.diagnosticDetail)
            #expect(!detail.contains("abcdefghij"), "key stub leaked: \(detail)")
            #expect(detail.contains("[REDACTED_JWT]"))
        }
    }

    @Test("NEW-1: tests create preferences only through TestDefaults, which keeps them out of ~/Library/Preferences")
    func testPreferencesStayInTemporaryFolder() throws {
        let source = try String(contentsOfFile: #filePath, encoding: .utf8)
        // The helper itself is the only place allowed to open a suite (the literal below is split so it doesn't count).
        #expect(source.components(separatedBy: "UserDefaults(" + "suiteName:").count - 1 == 1)
        #expect(!source.contains("removePersistentDomain(forName: " + "suiteName)"))

        let t = TestDefaults()
        t.defaults.set(7, forKey: "probe")
        #expect(t.defaults.integer(forKey: "probe") == 7)
        let prefsDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Preferences")
        let leaked = try FileManager.default.contentsOfDirectory(atPath: prefsDir.path).filter { $0.hasPrefix("accusagemonitor-prefs-") }
        #expect(leaked.isEmpty)
        t.remove()
    }

    @Test("RR-SEC-01/02: Claude failures are classified from the raw text (login keywords inside token values still mean login) and redacted exactly once")
    func claudeClassifiesRawTextThenRedactsOnce() throws {
        func fail(_ text: String) throws -> ProviderError {
            let obj: [String: Any] = ["type": "result", "result": text, "is_error": true, "num_turns": 0,
                                      "total_cost_usd": 0, "local_command": "usage"]
            let stdout = try JSONSerialization.data(withJSONObject: obj)
            do {
                _ = try ClaudeCodeProvider.parseUsageCommandOutput(stdout: stdout, stderr: Data(), exitCode: 1, authStatus: nil)
            } catch let error as ProviderError {
                return error
            }
            Issue.record("expected a ProviderError for: \(text)")
            return ProviderError(provider: .claudeCode, kind: .processFailed, userMessage: "")
        }
        for text in ["refresh_token: invalid_grant", "auth_token=expired", "OAuth token: expired_or_revoked_by_admin"] {
            let err = try fail(text)
            #expect(err.kind == .authRequired, "\(text) -> \(err.kind)")
            #expect(err.suggestsLoginCommand)
        }
        // The value is still masked in what the user sees.
        let masked = try fail("request failed refresh_token=opaque_refresh_value_123")
        #expect(!(masked.diagnosticDetail ?? "").contains("opaque_refresh_value_123"))
        // Redacted once: the auth scheme survives (a second pass would turn it into "[REDACTED] [REDACTED]").
        let bearer = try fail("upstream said Authorization: Bearer abcdefghijklmnopqrstuvwxyz and gave up")
        let detail = try #require(bearer.diagnosticDetail)
        #expect(detail.contains("Bearer [REDACTED]"))
        #expect(!detail.contains("abcdefghijklmnop"))
    }

    @Test("SEC-B19-03: ProviderError.userMessage is sanitized and length-capped like diagnosticDetail")
    func userMessageSanitized() {
        let err = ProviderError(
            provider: .codex, kind: .processFailed,
            userMessage: "第一行\n第二行 token=abcdef1234567890 " + String(repeating: "长", count: 400)
        )
        #expect(!err.userMessage.contains("\n"))
        #expect(!err.userMessage.contains("abcdef1234567890"))
        #expect(err.userMessage.count <= 200)
        let plain = ProviderError(provider: .claudeCode, kind: .authRequired, userMessage: "Claude Code 未登录，请在终端运行 claude auth login 登录")
        #expect(plain.userMessage == "Claude Code 未登录，请在终端运行 claude auth login 登录")
    }

    @Test("UX-B19-01: labelled-tile countdown keeps 9h 59m, rounds 10–24 h up to whole hours, then matches the main tiles")
    func labeledCountdown() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func at(_ seconds: TimeInterval) -> String? {
            QuotaFormatter.formatLabeledCountdown(for: .scheduled(now.addingTimeInterval(seconds)), now: now)
        }
        func short(_ seconds: TimeInterval) -> String? {
            QuotaFormatter.formatShortCountdown(for: .scheduled(now.addingTimeInterval(seconds)), now: now)
        }
        #expect(at(45 * 60) == short(45 * 60))
        #expect(at(9 * 3_600 + 59 * 60) == "9h 59m")
        #expect(at(10 * 3_600) == "10h")
        #expect(at(10 * 3_600 + 1) == "11h")
        #expect(at(23 * 3_600 + 59 * 60) == "24h")
        #expect(at(86_400) == short(86_400))
        #expect(at(6 * 86_400 + 23 * 3_600) == short(6 * 86_400 + 23 * 3_600))
        #expect(at(-5) == "Now")
        #expect(QuotaFormatter.formatLabeledCountdown(for: .untouched, now: now) == nil)
        #expect(QuotaFormatter.formatLabeledCountdown(for: .unknown, now: now) == nil)
    }

    @Test("QUAL-B19-04: menu bar strip greys every cell of stale data (no recovery countdown) and marks window-less data unavailable")
    @MainActor
    func menuBarStripStaleAndUnavailable() async {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("um-b19fix-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let testDefaults = TestDefaults()
        let defaults = testDefaults.defaults
        defer { testDefaults.remove() }
        let prefs = AppPreferences(defaults: defaults)

        func window(_ id: String, _ fraction: Double, minutes: Int, reset: QuotaResetState) -> QuotaWindow {
            QuotaWindow(id: id, label: minutes == 300 ? "5小时额度" : "每周额度", shortLabel: minutes == 300 ? "5小时" : "每周",
                        remainingFraction: fraction, resetState: reset, windowMinutes: minutes)
        }
        let codex = ProviderSnapshot(providerID: .codex, groups: [QuotaGroup(id: "c", title: "Codex", windows: [
            window("5h", 0.0, minutes: 300, reset: .scheduled(Date().addingTimeInterval(72 * 60))),
            window("7d", 0.44, minutes: 10_080, reset: .unknown),
        ])])
        let netErr = ProviderError(provider: .codex, kind: .networkFailure, userMessage: "网络异常")
        let empty = ProviderSnapshot(providerID: .antigravity, groups: [])
        let store = UsageStore(
            providers: [
                SequenceProvider(id: .codex, [.success(codex), .failure(netErr)]),
                MockProvider(id: .antigravity, result: .success(empty)),
            ],
            preferences: prefs,
            cacheStore: UsageCacheStore(directory: dir),
            isProviderInstalled: { _ in true },
            autoStartTimers: false
        )
        defer { store.shutdown() }
        prefs.enabledProviders = [.codex, .antigravity]

        for _ in 0..<2 {
            store.refreshAll(force: true)
            for _ in 0..<100 where store.isAnyRefreshing {
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        let items = store.menuBarStripItems
        #expect(items.map(\.provider) == [.codex, .antigravity])
        #expect(items[0].content == .quotas(fiveHour: .percent(0, .stale), weekly: .percent(44, .stale)))
        #expect(items[1].content == .unavailable)
    }
}

// MARK: - BL-021 Rename: one-time migration from the pre-rename app ID

@Suite("BL-021 Legacy preference migration")
struct LegacyPreferenceMigrationTests {
    @Test("Copies every whitelisted setting from the old app ID, under the new key names")
    func copiesWhitelistedKeys() {
        let test = TestDefaults()
        defer { test.remove() }
        let legacy: [String: Any] = [
            "usageMonitor.pinMode": "floating",
            "usageMonitor.refreshIntervalMinutes": 15,
            "usageMonitor.menuBarPercent": false,
            "usageMonitor.widgetVisible": false,
            "usageMonitor.enabledProviders": ["codex", "claudeCode"],
            "usageMonitor.windowAnchorX": 120.5,
            "usageMonitor.windowAnchorTopY": 800.0,
            "usageMonitor.hasWindowAnchor": true,
            "usageMonitor.cardStyle": "mini",
            "usageMonitor.legacyLaunchAtLoginCleaned": true,
        ]
        let copied = AppPreferences.migrateLegacyPreferences(legacyValues: legacy, into: test.defaults)
        #expect(copied == 9)
        #expect(test.defaults.string(forKey: AppPreferences.Keys.pinMode) == "floating")
        #expect(test.defaults.integer(forKey: AppPreferences.Keys.refreshInterval) == 15)
        #expect(test.defaults.object(forKey: AppPreferences.Keys.menuBarPercent) as? Bool == false)
        #expect(test.defaults.stringArray(forKey: AppPreferences.Keys.enabledProviders) == ["codex", "claudeCode"])
        #expect(test.defaults.double(forKey: AppPreferences.Keys.anchorX) == 120.5)
        #expect(test.defaults.bool(forKey: AppPreferences.Keys.hasAnchor))
        #expect(test.defaults.string(forKey: AppPreferences.Keys.cardStyle) == "mini")
        // The old "cleanup done" marker is not carried over: old versions set it after a check that could miss the
        // leftover launch-at-login entry, so the fixed cleanup runs once more (F-03).
        #expect(!test.defaults.bool(forKey: AppPreferences.Keys.legacyLaunchAtLoginCleaned))
        #expect(test.defaults.object(forKey: "accUsageMonitor.legacyLaunchAtLoginCleaned") == nil)
    }

    @Test("Never overwrites a new setting, skips unknown keys and odd value types, and runs only once")
    func conservativeAndOnce() {
        let test = TestDefaults()
        defer { test.remove() }
        test.defaults.set("desktop", forKey: AppPreferences.Keys.pinMode)
        let legacy: [String: Any] = [
            "usageMonitor.pinMode": "floating",
            "usageMonitor.displayMode": "compact",
            "usageMonitor.cardStyle": ["not": "a string"],
            "other.app.key": "x",
        ]
        #expect(AppPreferences.migrateLegacyPreferences(legacyValues: legacy, into: test.defaults) == 0)
        #expect(test.defaults.string(forKey: AppPreferences.Keys.pinMode) == "desktop")
        #expect(test.defaults.object(forKey: AppPreferences.Keys.cardStyle) == nil)
        #expect(test.defaults.object(forKey: "accUsageMonitor.displayMode") == nil)
        #expect(test.defaults.bool(forKey: AppPreferences.Keys.legacyPreferencesMigrated))

        // A second run (e.g. the old app wrote again later) changes nothing.
        let again = AppPreferences.migrateLegacyPreferences(
            legacyValues: ["usageMonitor.refreshIntervalMinutes": 30],
            into: test.defaults
        )
        #expect(again == 0)
        #expect(test.defaults.object(forKey: AppPreferences.Keys.refreshInterval) == nil)
    }

    @Test("A fresh install with no old settings is marked done and keeps defaults")
    func freshInstall() {
        let test = TestDefaults()
        defer { test.remove() }
        #expect(AppPreferences.migrateLegacyPreferences(legacyValues: nil, into: test.defaults) == 0)
        #expect(test.defaults.bool(forKey: AppPreferences.Keys.legacyPreferencesMigrated))
        #expect(AppIdentity.legacyBundleIdentifier != AppIdentity.defaultBundleIdentifier)
    }

    @Test("F-03: the leftover v1.1.0 launch-at-login entry is recognised by its pre-rename program name, nothing else is")
    func legacyLaunchAgentMatch() {
        // Exactly what v1.1.0 wrote: label = old app ID, one argument = its executable `…/Contents/MacOS/UsageMonitor`.
        let v110: [String: Any] = [
            "Label": "com.koolee.usagemonitor",
            "ProgramArguments": ["/Applications/AI用量监测.app/Contents/MacOS/UsageMonitor"],
            "RunAtLoad": true,
        ]
        #expect(AppIdentity.isLegacyLaunchAgent(v110))

        // BL-021 regression: the renamed program never had a launch-at-login entry, so its name must not be what
        // the cleanup looks for (it was, and the real leftover then never matched).
        var renamed = v110
        renamed["ProgramArguments"] = ["/Applications/ACC用量监测.app/Contents/MacOS/ACCUsageMonitor"]
        #expect(!AppIdentity.isLegacyLaunchAgent(renamed))

        var otherLabel = v110
        otherLabel["Label"] = AppIdentity.defaultBundleIdentifier
        #expect(!AppIdentity.isLegacyLaunchAgent(otherLabel))

        var extraArgument = v110
        extraArgument["ProgramArguments"] = ["/Applications/AI用量监测.app/Contents/MacOS/UsageMonitor", "--probe"]
        #expect(!AppIdentity.isLegacyLaunchAgent(extraArgument))

        var otherProgram = v110
        otherProgram["ProgramArguments"] = ["/usr/local/bin/somethingUsageMonitor"]
        #expect(!AppIdentity.isLegacyLaunchAgent(otherProgram))
        #expect(!AppIdentity.isLegacyLaunchAgent([:]))
    }

    @Test("PC-01: quoted Authorization/Cookie/named-key log formats are redacted without swallowing empty values or plain diagnostics")
    func quotedLogRedactionCluster() {
        let leaks: [(String, String)] = [
            (#"Authorization: "ApiKey mysecret123456""#, "mysecret123456"),
            (#"Authorization="Token mysecret123456""#, "mysecret123456"),
            ("Authorization='mysecret123456'", "mysecret123456"),
            (#"Proxy-Authorization: "CustomScheme mysecret123456""#, "mysecret123456"),
            ("Cookie='session=mysecret123456; sid=abc98765'", "mysecret123456"),
            ("Set-Cookie='__Host-sid=mysecret123456'", "mysecret123456"),
            (#"password="my secret passphrase""#, "passphrase"),
            (#""access_token"="mysecret123" next=ok"#, "mysecret123"),
            (#"access_token="a,b;c&d123456" next=ok"#, "d123456"),
            (#"\"password\"=\"mysecret123\" next=ok"#, "mysecret123"),
            ("'access_token'='mysecret123' next=ok", "mysecret123"),
        ]
        for (raw, secret) in leaks {
            let out = Sanitizer.redactSensitiveInfo(raw, maxLength: 280)
            #expect(!out.contains(secret), "Leaked in \(raw) -> \(out)")
            #expect(out.contains("[REDACTED]"))
        }
        // Empty values must not swallow trailing fields, and plain diagnostics stay untouched.
        #expect(Sanitizer.redactSensitiveInfo(#"Authorization: "" next="ok""#) == #"Authorization: "" next="ok""#)
        #expect(Sanitizer.redactSensitiveInfo("Cookie: '' next='ok'") == "Cookie: '' next='ok'")
        #expect(Sanitizer.redactSensitiveInfo(#"password="" next="ok""#) == #"password="" next="ok""#)
        #expect(Sanitizer.redactSensitiveInfo(#"token="expired" max_tokens=4096"#) == #"token="expired" max_tokens=4096"#)
    }

    @Test("PC-03: pre-cancelled ClaudeCodeProvider.fetch() throws ProviderError(.cancelled) consistently")
    func claudePreCancelledThrowsProviderError() async {
        let provider = ClaudeCodeProvider(timeoutSeconds: 5, customExecutablePath: "/nonexistent/claude")
        let task = Task { () -> ProviderError? in
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try await provider.fetch()
                return nil
            } catch let err as ProviderError {
                return err
            } catch {
                return nil
            }
        }
        let err = await task.value
        #expect(err?.kind == .cancelled)
        #expect(err?.provider == .claudeCode)
    }
}

// MARK: - BL-029 Wording: sign-in commands, error messages and tooltips

@Suite("BL-029 wording")
struct WordingPolishTests {
    @Test("BL-029: every sign-in hint is a subcommand of its CLI; Antigravity's is agy login")
    func loginHintsAreSubcommands() {
        #expect(ProviderID.antigravity.loginHint == "agy login")
        for id in ProviderID.allCases {
            // A bare CLI name (the old `agy`) opens an interactive session instead of signing in.
            #expect(id.loginHint.hasPrefix(id.cliName + " "), "\(id): \(id.loginHint)")
        }
        let err = ProviderError.classifyFailure(provider: .antigravity, rawDetail: "Not authenticated: please run agy login")
        #expect(err.kind == .authRequired)
        #expect(err.suggestsLoginCommand)
        #expect(err.userMessage == "Antigravity 未登录或会话已过期，请在终端运行 agy login 重新登录")
    }

    @Test("BL-029: the generic failure names the service once and asks for no click")
    func genericFailureWording() {
        for id in ProviderID.allCases {
            let withCode = ProviderError.classifyFailure(provider: id, rawDetail: "something broke", exitCode: 1)
            #expect(withCode.kind == .processFailed)
            #expect(withCode.userMessage == "命令行执行失败（退出码 1）")
            // The menu adds the service name itself; the old lowercase "codex 执行失败" made it appear twice.
            #expect(withCode.menuSummary == "\(id.displayName)：命令行执行失败（退出码 1）")
            // The menu row is not clickable, and the widget appends its own retry hint.
            #expect(!withCode.userMessage.contains("点击"))
            #expect(withCode.diagnosticDetail == "something broke")
            #expect(ProviderError.classifyFailure(provider: id, rawDetail: "something broke").userMessage == "命令行执行失败")
        }
    }

    @Test("BL-029: launch and not-installed errors say 命令行 (never CLI) and name what to install")
    func commandLineWordingIsUniform() async throws {
        for id in ProviderID.allCases {
            #expect(ProviderError.from(.launchFailed("boom"), provider: id).userMessage == "无法启动 \(id.cliName) 命令行")
        }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("um-bl029-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let missing = dir.appendingPathComponent("nope").path
        let providers: [any UsageProvider] = [
            CodexProvider(timeoutSeconds: 5, testExecutablePath: missing),
            ClaudeCodeProvider(timeoutSeconds: 5, testExecutablePath: missing),
            AntigravityProvider(timeoutSeconds: 5, testExecutablePath: missing),
        ]
        for provider in providers {
            do {
                _ = try await provider.fetch()
                Issue.record("Expected cliNotFound for \(provider.id)")
            } catch let err as ProviderError {
                #expect(err.kind == .cliNotFound)
                let id = provider.id
                #expect(err.userMessage.hasPrefix("未找到 \(id.cliName) 命令行，请确认已安装 \(id.displayName)（"), "\(err.userMessage)")
                #expect(!err.userMessage.contains("CLI"))
            }
        }
    }

    @Test("BL-029: unreadable output gets one plain message; the technical reason stays in the details")
    func unrecognizedOutputWording() throws {
        // Codex: an answer without `result`, and one whose quota field has the wrong type.
        for line in [
            #"{"jsonrpc":"2.0","id":2}"#,
            #"{"jsonrpc":"2.0","id":2,"result":{"rateLimits":{"primary":{"usedPercent":true,"windowDurationMins":300}}}}"#,
        ] {
            do {
                _ = try CodexProvider.parseJSONRPCLine(Data(line.utf8))
                Issue.record("Expected invalidResponse for \(line)")
            } catch let err as ProviderError {
                #expect(err.kind == .invalidResponse)
                #expect(err.userMessage == "未能识别 Codex 额度输出（Codex 版本可能已更新）")
                #expect(err.diagnosticDetail?.isEmpty == false)
            }
        }

        // Antigravity: no JSON at all, and JSON of the wrong shape.
        for raw in ["agy: unexpected banner text", #"{"status": 5}"#] {
            do {
                _ = try AntigravityProvider.parseUsageOutput(raw)
                Issue.record("Expected invalidResponse for \(raw)")
            } catch let err as ProviderError {
                #expect(err.kind == .invalidResponse)
                #expect(err.userMessage == "未能识别 Antigravity 额度输出（Antigravity 版本可能已更新）")
                #expect(err.diagnosticDetail?.isEmpty == false)
            }
        }

        // Claude keeps the wording the other two now share.
        #expect(ProviderError.unrecognizedOutput(provider: .claudeCode).userMessage
            == "未能识别 Claude Code 额度输出（Claude Code 版本可能已更新）")

        // An answer that parsed but holds no quota can be an account state, not a CLI update: keep its own wording.
        do {
            _ = try AntigravityProvider.parseUsageOutput(#"{"status":"SUCCESS","command":{"data":{"groups":[]}}}"#)
            Issue.record("Expected invalidResponse for empty groups")
        } catch let err as ProviderError {
            #expect(err.kind == .invalidResponse)
            #expect(!err.userMessage.contains("版本可能已更新"))
        }
    }

    @Test("BL-029: plan and quota badges do not repeat the service name that leads the tooltip")
    func badgeTooltipsSkipServiceName() throws {
        let codexLine = """
        {"jsonrpc":"2.0","id":2,"result":{"rateLimitResetCredits":{"availableCount":2},"rateLimits":{"limitId":"codex","planType":"plus","primary":{"usedPercent":10,"windowDurationMins":300,"resetsAt":1800003600}}}}
        """
        guard case let .rateLimits(codex) = try CodexProvider.parseJSONRPCLine(
            Data(codexLine.utf8), now: Date(timeIntervalSince1970: 1_800_000_000)
        ) else {
            Issue.record("Expected .rateLimits")
            return
        }
        #expect(codex.badges.map(\.helpText) == ["订阅计划：Plus", "可用免费额度重置次数：2"])

        let agy = try AntigravityProvider.parseUsageOutput("""
        {"status":"SUCCESS","command":{"data":{"tier":"ultra","reset_credits":3,"groups":[{"name":"Gemini Models","buckets":[{"id":"b1","window":"5h","remaining_fraction":0.8,"reset_time":"2030-01-01T00:00:00Z"}]}]}}}
        """)
        #expect(agy.badges.map(\.helpText) == ["订阅计划：Ultra", "可用免费额度重置次数：3"])

        let claudeText = """
        You are currently using your overages to power your Claude Code usage.

        Current session: 21% used · resets Dec 7 at 10:30pm (America/Los_Angeles)
        Current week (all models): 14% used · resets Dec 9 at 8pm (America/Los_Angeles)
        """
        let claudeResult = try JSONSerialization.data(withJSONObject: [
            "type": "result", "subtype": "success", "is_error": false,
            "num_turns": 0, "total_cost_usd": 0, "result": claudeText, "local_command": "usage",
        ] as [String: Any])
        let claude = try ClaudeCodeProvider.parseUsageCommandOutput(
            stdout: claudeResult, stderr: Data(), exitCode: 0,
            authStatus: ClaudeAuthStatus(loggedIn: true, subscriptionType: "max", planTier: "default_claude_max_5x"),
            now: Date(timeIntervalSince1970: 1_800_000_000)
        )
        #expect(claude.badges.map(\.helpText) == ["订阅计划：Max", "额度倍率：5×", "正在使用超额按量计费"])

        let serviceNames = ProviderID.allCases.flatMap { [$0.displayName, $0.menuBarPrefix] }
        for badge in codex.badges + agy.badges + claude.badges {
            let help = badge.helpText ?? ""
            #expect(!serviceNames.contains(where: { help.contains($0) }), "\(help)")
        }
    }
}

// MARK: - BL-031 External Review Regressions (P1-01 … P2-03)

private final class ScriptedProvider: UsageProvider, @unchecked Sendable {
    let id: ProviderID
    private let lock = NSLock()
    private var responses: [Result<ProviderSnapshot, Error>]
    private var calls = 0

    init(id: ProviderID, responses: [Result<ProviderSnapshot, Error>]) {
        self.id = id
        self.responses = responses
    }

    var fetchCount: Int { lock.withLock { calls } }

    func enqueue(_ response: Result<ProviderSnapshot, Error>) {
        lock.withLock { responses.append(response) }
    }

    func fetch() async throws -> ProviderSnapshot {
        let next: Result<ProviderSnapshot, Error> = lock.withLock {
            calls += 1
            if responses.count > 1 {
                return responses.removeFirst()
            }
            return responses.first ?? .failure(
                ProviderError(provider: id, kind: .networkFailure, userMessage: "网络连接失败")
            )
        }
        return try next.get()
    }
}

@Suite("BL-031 external review regressions")
struct ExternalReviewRegressionTests {
    private static func makeSnapshot(
        id: ProviderID,
        remainingFraction: Double,
        resetState: QuotaResetState,
        fetchedAt: Date
    ) -> ProviderSnapshot {
        ProviderSnapshot(
            providerID: id,
            groups: [QuotaGroup(id: "g", title: "主额度", windows: [
                QuotaWindow(
                    id: "w-5h",
                    label: "5小时额度",
                    shortLabel: "5小时",
                    remainingFraction: remainingFraction,
                    resetState: resetState,
                    windowMinutes: 300
                )
            ])],
            fetchedAt: fetchedAt
        )
    }

    @Test("BL-031 P1-01: cancelling a queued Claude fetch while the previous process finishes never spawns a new process and preserves token renewal")
    func claudeDisabledWhileWaitingForTailDoesNotSpawnNewProcess() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("um-bl031-p101-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = dir.appendingPathComponent("calls.log")
        let script = dir.appendingPathComponent("claude")
        try """
        #!/bin/sh
        LOG='\(log.path)'
        if [ "$1" = "auth" ]; then
          echo "auth" >> "$LOG"
          echo '{"loggedIn":true,"subscriptionType":"max","planTier":"max"}'
          exit 0
        fi
        echo "start" >> "$LOG"
        echo '{"type":"result","is_error":false,"num_turns":0,"total_cost_usd":0,"local_command":"usage","result":"Current session: 30% used · resets Dec 7 at 10:30pm (America/Los_Angeles)"}'
        sleep 1.2
        echo "end" >> "$LOG"
        """.write(to: script, atomically: true, encoding: .utf8)
        _ = chmod(script.path, 0o755)
        func events() -> [String] {
            ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }

        let provider = ClaudeCodeProvider(timeoutSeconds: 10, authTimeoutSeconds: 5, testExecutablePath: script.path)

        // 1. Prime recent auth cache so subsequent runs use early answer and leave a finishing tail process.
        _ = try await provider.fetch()
        #expect(events() == ["start", "end", "auth"])

        // 2. Second fetch returns early while its claude process is still running for ~1.2 s.
        let second = try await provider.fetch()
        #expect(second.groups.first?.windows.first?.remainingPercent == 70)
        #expect(events() == ["start", "end", "auth", "start"])

        // 3. Queue a third fetch (waits on tail), then cancel it (simulating disabling Claude).
        let queued = Task { () -> ProviderError? in
            do {
                _ = try await provider.fetch()
                return nil
            } catch let err as ProviderError {
                return err
            } catch {
                return nil
            }
        }
        try await Task.sleep(for: .milliseconds(150))
        queued.cancel()

        let cancelledErr = await queued.value
        #expect(cancelledErr?.kind == .cancelled)

        // Wait past the previous process's natural exit: it finishes cleanly, and NO third process was spawned.
        for _ in 0..<40 where events().count < 5 {
            try await Task.sleep(for: .milliseconds(100))
        }
        try await Task.sleep(for: .milliseconds(200))
        #expect(events() == ["start", "end", "auth", "start", "end"])

        // 4. Re-enabling later still works cleanly (inFlight was not left poisoned).
        let fourth = try await provider.fetch()
        #expect(fourth.groups.first?.windows.first?.remainingPercent == 70)
        #expect(events() == ["start", "end", "auth", "start", "end", "start"])
    }

    @Test("BL-031 P1-02: disabling and re-enabling a failed provider preserves stale-error state until a fresh fetch succeeds")
    @MainActor
    func reenabledFailedProviderRetainsErrorUntilSuccess() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("um-bl031-p102-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let testDefaults = TestDefaults()
        defer { testDefaults.remove() }
        let prefs = AppPreferences(defaults: testDefaults.defaults)
        prefs.enabledProviders = [.codex]
        prefs.refreshIntervalMinutes = 30

        let clock = MutableClock(Date(timeIntervalSince1970: 1_800_000_000))
        let snap1 = Self.makeSnapshot(id: .codex, remainingFraction: 0.6, resetState: .scheduled(clock.date.addingTimeInterval(3600)), fetchedAt: clock.date)
        let netErr = ProviderError(provider: .codex, kind: .networkFailure, userMessage: "Codex 网络连接失败")
        let snap2 = Self.makeSnapshot(id: .codex, remainingFraction: 0.55, resetState: .scheduled(clock.date.addingTimeInterval(3600)), fetchedAt: clock.date.addingTimeInterval(60))

        let codex = ScriptedProvider(id: .codex, responses: [.success(snap1), .failure(netErr), .success(snap2)])
        let store = UsageStore(
            providers: [codex],
            preferences: prefs,
            cacheStore: UsageCacheStore(directory: dir),
            clock: { clock.date },
            autoStartTimers: false
        )
        defer { store.shutdown() }

        // 1. Initial fetch succeeds, then a second refresh fails -> stale error state.
        store.refreshAll(force: true)
        for _ in 0..<50 where store.isAnyRefreshing { try await Task.sleep(for: .milliseconds(10)) }
        #expect(store.state(for: .codex).status == .ready)
        #expect(store.hasAnyError == false)

        store.refreshAll(force: true)
        for _ in 0..<50 where store.isAnyRefreshing { try await Task.sleep(for: .milliseconds(10)) }
        #expect(store.state(for: .codex).snapshot != nil)
        #expect(store.state(for: .codex).status.error?.kind == .networkFailure)
        #expect(store.hasAnyError == true)

        // 2. Hide UI, disable provider, then re-enable with refreshIfEnabled: false (UI hidden).
        store.updateTimerLifecycle(clockActive: false, refreshActive: false, refreshIfStale: false)
        store.setProviderEnabled(.codex, enabled: false)
        #expect(store.state(for: .codex).status.error == nil)
        #expect(store.hasAnyError == false)

        store.setProviderEnabled(.codex, enabled: true, refreshIfEnabled: false)
        #expect(store.state(for: .codex).status.error?.kind == .networkFailure)
        #expect(store.hasAnyError == true)
        #expect(codex.fetchCount == 2)

        // Same via setAllProvidersEnabled(false) -> setAllProvidersEnabled(true, refreshNewlyEnabled: false).
        store.setAllProvidersEnabled(false)
        #expect(store.state(for: .codex).status.error == nil)
        store.setAllProvidersEnabled(true, refreshNewlyEnabled: false)
        #expect(store.state(for: .codex).status.error?.kind == .networkFailure)
        #expect(store.hasAnyError == true)

        // 3. Re-show UI well inside the 30-minute refresh interval: hasAnyError triggers immediate refresh.
        clock.date = clock.date.addingTimeInterval(60)
        store.updateTimerLifecycle(clockActive: true, refreshActive: true, refreshIfStale: true)
        for _ in 0..<50 where store.isAnyRefreshing { try await Task.sleep(for: .milliseconds(10)) }
        #expect(codex.fetchCount == 3)
        #expect(store.state(for: .codex).status == .ready)
        #expect(store.hasAnyError == false)

        // 4. After a fresh success, disable/re-enable stays clean (.ready).
        store.setProviderEnabled(.codex, enabled: false)
        store.setProviderEnabled(.codex, enabled: true, refreshIfEnabled: false)
        #expect(store.state(for: .codex).status == .ready)
        #expect(store.hasAnyError == false)
    }

    @Test("BL-031 P1-03: a normal refresh during the post-reset settle window that still returns the expired window preserves the reset refresh, while rolled-over or post-settle refreshes cancel it")
    @MainActor
    func resetRefreshPreservedDuringSettleWindowAndCancelledOnRollover() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("um-bl031-p103-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let testDefaults = TestDefaults()
        defer { testDefaults.remove() }
        let prefs = AppPreferences(defaults: testDefaults.defaults)
        prefs.enabledProviders = [.codex]
        prefs.refreshIntervalMinutes = 30

        let resetAt = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = MutableClock(resetAt.addingTimeInterval(-10)) // 11:59:50
        let staleZero = { (at: Date) in
            Self.makeSnapshot(id: .codex, remainingFraction: 0.0, resetState: .scheduled(resetAt), fetchedAt: at)
        }
        let freshFull = { (at: Date) in
            Self.makeSnapshot(id: .codex, remainingFraction: 1.0, resetState: .untouched, fetchedAt: at)
        }

        // Case 1 & 2: refresh at reset - 2s and reset + 5s both return stale 0% -> reset refresh stays scheduled, then recovers.
        let codex = ScriptedProvider(id: .codex, responses: [
            .success(staleZero(resetAt.addingTimeInterval(-10))), // 11:59:50 initial
            .success(staleZero(resetAt.addingTimeInterval(-2))),  // 11:59:58 pre-reset refresh
            .success(staleZero(resetAt.addingTimeInterval(5))),   // 12:00:05 settle-window refresh returning old window
            .success(freshFull(resetAt.addingTimeInterval(35))),  // 12:00:35 reset refresh returning rolled-over quota
        ])
        let store = UsageStore(
            providers: [codex],
            preferences: prefs,
            cacheStore: UsageCacheStore(directory: dir),
            clock: { clock.date },
            autoStartTimers: false
        )
        defer { store.shutdown() }

        store.refreshAll(force: true)
        for _ in 0..<50 where store.isAnyRefreshing { try await Task.sleep(for: .milliseconds(10)) }
        store.updateTimerLifecycle(clockActive: true, refreshActive: true, refreshIfStale: false)
        let originalFireDate = try #require(store.scheduledResetRefreshDate)

        // Reset - 2s: stale response keeps timer.
        clock.date = resetAt.addingTimeInterval(-2)
        store.refreshAll(force: true)
        for _ in 0..<50 where store.isAnyRefreshing { try await Task.sleep(for: .milliseconds(10)) }
        #expect(store.scheduledResetRefreshDate == originalFireDate)

        // Reset + 5s: stale response STILL keeps the scheduled reset refresh timer intact (the P1-03 bug).
        clock.date = resetAt.addingTimeInterval(5)
        store.refreshAll(force: true)
        for _ in 0..<50 where store.isAnyRefreshing { try await Task.sleep(for: .milliseconds(10)) }
        #expect(store.providersDueForResetRefresh(at: clock.date) == [.codex])
        #expect(store.scheduledResetRefreshDate == originalFireDate)

        // Reset + 35s: reset refresh fires once and picks up the rolled-over 100% quota.
        clock.date = resetAt.addingTimeInterval(35)
        store.fireResetRefresh()
        for _ in 0..<50 where store.isAnyRefreshing { try await Task.sleep(for: .milliseconds(10)) }
        #expect(codex.fetchCount == 4)
        #expect(store.state(for: .codex).snapshot?.groups.first?.windows.first?.remainingPercent == 100)
        #expect(store.providersDueForResetRefresh(at: clock.date).isEmpty)
        #expect(store.scheduledResetRefreshDate == nil)

        // Extra fire does not duplicate requests.
        store.fireResetRefresh()
        for _ in 0..<20 where store.isAnyRefreshing { try await Task.sleep(for: .milliseconds(10)) }
        #expect(codex.fetchCount == 4)

        // Case 3: refresh at reset + 5s that already returns rolled-over 100% cancels the pending reset timer.
        let clock2 = MutableClock(resetAt.addingTimeInterval(-10))
        let codex2 = ScriptedProvider(id: .codex, responses: [
            .success(staleZero(resetAt.addingTimeInterval(-10))),
            .success(freshFull(resetAt.addingTimeInterval(5))),
        ])
        let store2 = UsageStore(
            providers: [codex2],
            preferences: prefs,
            cacheStore: UsageCacheStore(directory: dir.appendingPathComponent("c3", isDirectory: true)),
            clock: { clock2.date },
            autoStartTimers: false
        )
        defer { store2.shutdown() }
        store2.refreshAll(force: true)
        for _ in 0..<50 where store2.isAnyRefreshing { try await Task.sleep(for: .milliseconds(10)) }
        store2.updateTimerLifecycle(clockActive: true, refreshActive: true, refreshIfStale: false)
        #expect(store2.scheduledResetRefreshDate != nil)

        clock2.date = resetAt.addingTimeInterval(5)
        store2.refreshAll(force: true)
        for _ in 0..<50 where store2.isAnyRefreshing { try await Task.sleep(for: .milliseconds(10)) }
        #expect(store2.providersDueForResetRefresh(at: clock2.date).isEmpty)
        #expect(store2.scheduledResetRefreshDate == nil)

        // Case 4: a normal refresh AFTER the 20 s settle window consumes the reset refresh (no duplicate query).
        let clock3 = MutableClock(resetAt.addingTimeInterval(-10))
        let codex3 = ScriptedProvider(id: .codex, responses: [
            .success(staleZero(resetAt.addingTimeInterval(-10))),
            .success(staleZero(resetAt.addingTimeInterval(25))),
        ])
        let store3 = UsageStore(
            providers: [codex3],
            preferences: prefs,
            cacheStore: UsageCacheStore(directory: dir.appendingPathComponent("c4", isDirectory: true)),
            clock: { clock3.date },
            autoStartTimers: false
        )
        defer { store3.shutdown() }
        store3.refreshAll(force: true)
        for _ in 0..<50 where store3.isAnyRefreshing { try await Task.sleep(for: .milliseconds(10)) }
        store3.updateTimerLifecycle(clockActive: true, refreshActive: true, refreshIfStale: false)
        #expect(store3.scheduledResetRefreshDate != nil)

        clock3.date = resetAt.addingTimeInterval(25)
        store3.refreshAll(force: true)
        for _ in 0..<50 where store3.isAnyRefreshing { try await Task.sleep(for: .milliseconds(10)) }
        #expect(store3.providersDueForResetRefresh(at: clock3.date).isEmpty)
        #expect(store3.scheduledResetRefreshDate == nil)
    }

    @Test("BL-031 P1-04: before first-launch migration completes, probe reads legacy enabledProviders read-only without mutating defaults")
    func probeReadsLegacyEnabledProvidersReadOnlyBeforeMigration() {
        let allFallback: () -> Set<ProviderID> = { Set(ProviderID.allCases) }

        // 1. Legacy all-disabled -> 0 providers, defaults remain untouched and unmigrated.
        let testAllOff = TestDefaults()
        defer { testAllOff.remove() }
        let allOff = AppPreferences.loadPersistedEnabledProviders(
            defaults: testAllOff.defaults,
            legacyValues: ["usageMonitor.enabledProviders": [String]()],
            fallback: allFallback
        )
        #expect(allOff.isEmpty)
        #expect(testAllOff.defaults.object(forKey: AppPreferences.Keys.enabledProviders) == nil)
        #expect(!testAllOff.defaults.bool(forKey: AppPreferences.Keys.legacyPreferencesMigrated))

        // 2. Legacy Codex-only -> [.codex], defaults remain untouched.
        let testCodexOnly = TestDefaults()
        defer { testCodexOnly.remove() }
        let codexOnly = AppPreferences.loadPersistedEnabledProviders(
            defaults: testCodexOnly.defaults,
            legacyValues: ["usageMonitor.enabledProviders": ["codex"]],
            fallback: allFallback
        )
        #expect(codexOnly == [.codex])
        #expect(testCodexOnly.defaults.object(forKey: AppPreferences.Keys.enabledProviders) == nil)
        #expect(!testCodexOnly.defaults.bool(forKey: AppPreferences.Keys.legacyPreferencesMigrated))

        // 3. Once migration is marked done, legacy values are ignored and fallback applies when new key is absent.
        let testMigrated = TestDefaults()
        defer { testMigrated.remove() }
        testMigrated.defaults.set(true, forKey: AppPreferences.Keys.legacyPreferencesMigrated)
        let afterMigration = AppPreferences.loadPersistedEnabledProviders(
            defaults: testMigrated.defaults,
            legacyValues: ["usageMonitor.enabledProviders": ["codex"]],
            fallback: allFallback
        )
        #expect(afterMigration == Set(ProviderID.allCases))

        // 4. Explicit new key always wins over legacy values even if migration flag is false.
        let testNewKey = TestDefaults()
        defer { testNewKey.remove() }
        testNewKey.defaults.set(["claudeCode"], forKey: AppPreferences.Keys.enabledProviders)
        let withNewKey = AppPreferences.loadPersistedEnabledProviders(
            defaults: testNewKey.defaults,
            legacyValues: ["usageMonitor.enabledProviders": ["codex"]],
            fallback: allFallback
        )
        #expect(withNewKey == [.claudeCode])

        // 5. Malformed legacy value falls back safely.
        let testMalformed = TestDefaults()
        defer { testMalformed.remove() }
        let malformed = AppPreferences.loadPersistedEnabledProviders(
            defaults: testMalformed.defaults,
            legacyValues: ["usageMonitor.enabledProviders": "codex"],
            fallback: allFallback
        )
        #expect(malformed == Set(ProviderID.allCases))
    }

    @Test("BL-031 P2-01: ordinary --probe allows zero enabled services, while --require-provider rejects unverified acceptance runs")
    func probeOptionsExitCodePolicy() {
        let ordinary = ProbeOptions(arguments: ["ACCUsageMonitor", "--probe"])
        #expect(!ordinary.requireAtLeastOneProvider)
        #expect(ordinary.exitCode(activeCount: 0, succeededCount: 0, failedCount: 0) == 0)
        #expect(ordinary.exitCode(activeCount: 1, succeededCount: 1, failedCount: 0) == 0)
        #expect(ordinary.exitCode(activeCount: 1, succeededCount: 0, failedCount: 1) == 1)

        let strict = ProbeOptions(arguments: ["ACCUsageMonitor", "--probe", "--require-provider"])
        #expect(strict.requireAtLeastOneProvider)
        #expect(strict.exitCode(activeCount: 0, succeededCount: 0, failedCount: 0) == ProbeOptions.noVerifiedProviderExitCode)
        #expect(strict.exitCode(activeCount: 1, succeededCount: 0, failedCount: 0) == ProbeOptions.noVerifiedProviderExitCode)
        #expect(strict.exitCode(activeCount: 1, succeededCount: 1, failedCount: 0) == 0)
        #expect(strict.exitCode(activeCount: 2, succeededCount: 1, failedCount: 1) == 1)
    }

    @Test("BL-031 P2-02: trailing unrelated JSON logs never mask Claude model calls, valid /usage results, or auth status")
    func claudeJSONParsingIgnoresUnrelatedTrailingJSONLogs() throws {
        let modelCall = #"{"type":"result","is_error":false,"num_turns":1,"total_cost_usd":0.012,"result":"Hello from model"}"#
        let validUsage = #"{"type":"result","is_error":false,"num_turns":0,"total_cost_usd":0,"local_command":"usage","result":"Current session: 25% used · resets Dec 7 at 10:30pm (America/Los_Angeles)"}"#
        let unrelatedLog = #"{"level":"info","msg":"telemetry flushed"}"#
        let nonResultEvent = #"{"type":"system","is_error":false}"#

        // Model call alone, with plain text, with unrelated JSON, or with a trailing non-result JSON event -> ModelCallDetected.
        for output in [
            modelCall,
            modelCall + "\nplain trailing log line",
            modelCall + "\n" + unrelatedLog,
            modelCall + "\n" + nonResultEvent,
        ] {
            #expect(throws: ClaudeCodeProvider.ModelCallDetected.self) {
                try ClaudeCodeProvider.parseUsageCommandOutput(
                    stdout: Data(output.utf8), stderr: Data(), exitCode: 0, authStatus: nil
                )
            }
        }

        // Valid /usage followed by unrelated JSON or a non-result event still parses the real command result.
        for output in [validUsage + "\n" + unrelatedLog, validUsage + "\n" + nonResultEvent] {
            let snap = try ClaudeCodeProvider.parseUsageCommandOutput(
                stdout: Data(output.utf8), stderr: Data(), exitCode: 0, authStatus: nil
            )
            #expect(snap.groups.first?.windows.first?.remainingPercent == 75)
        }

        // Unrelated JSON alone must not be misclassified as a valid no-usage-data network error.
        do {
            _ = try ClaudeCodeProvider.parseUsageCommandOutput(
                stdout: Data(unrelatedLog.utf8), stderr: Data(), exitCode: 0, authStatus: nil
            )
            Issue.record("Expected failure for unrelated JSON only")
        } catch let err as ProviderError {
            #expect(err.kind == .processFailed)
        }

        // Auth status followed by unrelated JSON still decodes the real auth object.
        let authWithTail = #"{"loggedIn":true,"subscriptionType":"max","planTier":"default_claude_max_5x"}"# + "\n" + unrelatedLog
        let auth = ClaudeCodeProvider.parseAuthStatus(Data(authWithTail.utf8))
        #expect(auth == ClaudeAuthStatus(loggedIn: true, subscriptionType: "max", planTier: "default_claude_max_5x"))
    }

    @Test("BL-031 P2-03: Antigravity long stderr with trailing help text classifies network, timeout and auth errors via shared rules")
    func antigravityLongStderrSharesClassificationRules() {
        let noise = "I1206 21:00:00.000001 1 server.go:100 " + String(repeating: "startup log noise ", count: 20)
        let helpTail = """
        Usage: agy usage [flags]
        Run 'agy usage --help' for usage.
        """
        let cases: [(String, ProviderErrorKind)] = [
            ("connect: network is unreachable", .networkFailure),
            ("lookup api.example.com: no such host", .networkFailure),
            ("server returned 503 Service Unavailable", .networkFailure),
            ("upstream request timeout", .timeout),
            ("session rejected: login required", .authRequired),
            ("connect: connection refused", .networkFailure),
        ]
        for (line, expectedKind) in cases {
            let raw = "\(noise)\n\(line)\n\(helpTail)"
            let extracted = AntigravityProvider.extractMeaningfulErrorDetail(from: raw)
            #expect(extracted == line, "Extracted '\(extracted)' instead of '\(line)'")
            let classified = ProviderError.classifyFailure(provider: .antigravity, rawDetail: extracted, exitCode: 1)
            #expect(classified.kind == expectedKind, "For '\(line)', got \(classified.kind) instead of \(expectedKind)")
        }

        // A trailing glog info line mentioning TLS must not shadow an earlier glog error line.
        let glogWithTrailingInfo = """
        \(noise)
        E1206 21:00:01.000002 1 auth.go:88 session rejected: login required
        I1206 21:00:02.000003 1 net.go:40 closing TLS connection pool
        \(helpTail)
        """
        let extracted = AntigravityProvider.extractMeaningfulErrorDetail(from: glogWithTrailingInfo)
        #expect(extracted.contains("login required"))
        #expect(ProviderError.classifyFailure(provider: .antigravity, rawDetail: extracted, exitCode: 1).kind == .authRequired)
    }
}
