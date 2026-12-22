import Foundation
import Testing
@testable import ACCUsageMonitorCore

// BL-020: historical parser bugs of the three providers rewritten as properties over generated CLI output.

private let parseNow = Date(timeIntervalSince1970: 1_800_000_000)

private func jsonData(_ object: Any) -> Data {
    (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
}

// MARK: - Codex

private struct CodexWindowSpec: CustomStringConvertible {
    var used: Double
    var minutes: Int?
    var resetsAt: Double?
    var json: [String: Any] {
        var w: [String: Any] = ["usedPercent": used]
        if let minutes { w["windowDurationMins"] = minutes }
        if let resetsAt { w["resetsAt"] = resetsAt }
        return w
    }
    var description: String { "used=\(used) mins=\(String(describing: minutes)) resetsAt=\(String(describing: resetsAt))" }
}

private struct CodexLimitSpec: CustomStringConvertible {
    var key: String
    var primary: CodexWindowSpec?
    var secondary: CodexWindowSpec?
    var description: String { "\(key){p: \(String(describing: primary)), s: \(String(describing: secondary))}" }
}

private func genCodexWindow(_ rng: inout PRNG) -> CodexWindowSpec? {
    guard rng.bool(0.8) else { return nil }
    let used: Double = rng.pick([-5, 0, 0.05, 0.1, 0.5, 31.4, 99.95, 100, 150, rng.double(0...100)])
    let minutes: Int? = rng.pick([nil, 300, 10_080, 1_440, 60, 45, 0, -5, 900, 43_200, rng.int(1...20_000)])
    let resetsAt: Double? = rng.pick([nil, 0, -5, 86_400, 86_401, rng.double(1.7e9...4.0e9), 5e9, 1e300, 1_800_000_000 + rng.double(0...700_000)])
    return CodexWindowSpec(used: used, minutes: minutes, resetsAt: resetsAt)
}

// MARK: - Antigravity

private struct AgyBucketSpec: CustomStringConvertible {
    var window: String?
    var fraction: Double
    var reset: String?
    var description: String { "\(String(describing: window)) \(fraction) \(String(describing: reset))" }
}

private struct AgyGroupSpec: CustomStringConvertible {
    var name: String
    var buckets: [AgyBucketSpec]
    var description: String { "\(name)\(buckets)" }
}

private func agyEnvelope(_ groups: [AgyGroupSpec], prettyPrinted: Bool = false) -> String {
    let rawGroups: [[String: Any]] = groups.map { g in
        [
            "name": g.name,
            "buckets": g.buckets.enumerated().map { (i, b) -> [String: Any] in
                var o: [String: Any] = ["id": "b\(i)", "remaining_fraction": b.fraction]
                if let w = b.window { o["window"] = w }
                if let r = b.reset { o["reset_time"] = r }
                return o
            },
        ]
    }
    let obj: [String: Any] = ["status": "SUCCESS", "command": ["name": "usage", "data": ["groups": rawGroups]]]
    let options: JSONSerialization.WritingOptions = prettyPrinted ? [.prettyPrinted] : []
    let data = (try? JSONSerialization.data(withJSONObject: obj, options: options)) ?? Data()
    return String(data: data, encoding: .utf8) ?? ""
}

private let agyNoiseLines = [
    #"I1205 server.go:100 starting "unclosed quote and {unclosed brace"#,
    "I1205 server.go:101 status {pid: 123, mode: \"cli\"}",
    "{}", #"{"x":1}"#, "}{", "\"", "W1206 retry {", "{{{{", "}}}}", "log: done }", #"{"nested":{"a":[1,2,{"b":"}"}]}}"#,
    #"{"status":"starting"}"#, #"{"error":"transient retry"}"#,
]

// MARK: - Claude

private let claudeTimeZones = [
    "America/Los_Angeles", "Asia/Shanghai", "UTC", "Europe/London", "Australia/Sydney", "America/New_York", "Asia/Kolkata",
]

private struct ClaudeLine: CustomStringConvertible {
    var title: String
    var kindID: String
    var used: String
    var description: String { "\(title): \(used)% used" }
}

private let claudeKinds: [(String, String)] = [
    ("Current session", "claude-5h"),
    ("Current week (all models)", "claude-7d"),
    ("Current week", "claude-7d"),
    ("Current week (Sonnet only)", "claude-7d-sonnet"),
    ("Current week (Opus)", "claude-7d-opus"),
    ("Current week (Haiku 5)", "claude-7d-haiku5"),
]

@Suite("BL-020 Properties: provider parsers", .serialized)
struct ParserPropertyTests {

    // MARK: Codex

    @Test("R2-22, F-05, BL-010, ordering: Codex windows stay 0…100, epoch 0 means Full only when full, full never counts down, codex group comes first")
    func codexRateLimits() {
        forAll(
            PropertyConfig.scaled(1_500),
            generate: { (rng: inout PRNG) -> [CodexLimitSpec] in
                var keys = rng.subset(["codex", "spark", "alpha", "zeta", "mini"], probability: 0.5)
                if keys.isEmpty { keys = [rng.pick(["codex", "spark"])] }
                return keys.map { CodexLimitSpec(key: $0, primary: genCodexWindow(&rng), secondary: genCodexWindow(&rng)) }
            },
            shrink: { Shrink.array($0) }
        ) { (limits: [CodexLimitSpec]) -> Bool in
            var byID: [String: Any] = [:]
            for l in limits {
                var o: [String: Any] = ["limitId": l.key, "planType": "plus"]
                if let p = l.primary { o["primary"] = p.json }
                if let s = l.secondary { o["secondary"] = s.json }
                byID[l.key] = o
            }
            let line = jsonData(["jsonrpc": "2.0", "id": 2, "result": ["rateLimitsByLimitId": byID]])
            let withWindows = limits.filter { $0.primary != nil || $0.secondary != nil }
            let outcome: CodexProvider.RPCLineOutcome?
            do {
                outcome = try CodexProvider.parseJSONRPCLine(line, now: parseNow)
            } catch let error as ProviderError {
                return withWindows.isEmpty && error.kind == .invalidResponse
            }
            guard case let .rateLimits(snap)? = outcome, !withWindows.isEmpty else { return false }

            let expectedOrder = withWindows.map(\.key).sorted { a, b in a == "codex" || (b != "codex" && a < b) }
            guard snap.groups.map(\.id) == expectedOrder.map({ "codex-\($0)" }) else { return false }
            for (group, spec) in zip(snap.groups, expectedOrder.compactMap { k in withWindows.first { $0.key == k } }) {
                let specs = [spec.primary, spec.secondary].compactMap { $0 }
                guard group.windows.count == specs.count else { return false }
                for (w, s) in zip(group.windows, specs) {
                    guard (0...100).contains(w.remainingPercent) else { return false }
                    let full = w.remainingFraction >= QuotaWindow.fullQuotaThreshold
                    switch w.resetState {
                    case .untouched:
                        guard full else { return false }
                    case let .scheduled(date):
                        guard Sanitizer.isValidEpoch(date.timeIntervalSince1970) else { return false }
                        // BL-010 / BL-032: a full window counts down only when it has started.
                        if full {
                            guard let minutes = w.windowMinutes, date > parseNow,
                                  date.timeIntervalSince(parseNow) < Double(minutes) * 60 - QuotaWindow.rollingResetTolerance
                            else { return false }
                        }
                    case .unknown:
                        // Unknown only when the reset is missing/0 on a used window, or out of range (R2-22).
                        if let r = s.resetsAt, Sanitizer.isValidEpoch(r) { return false }
                        if (s.resetsAt ?? 0) <= Sanitizer.minValidEpochSeconds && full { return false }
                    }
                    // INV-5H: the label says “5 hours” exactly when the window is treated as the 5-hour window.
                    guard (w.label == "5小时额度") == w.isFiveHourWindow else { return false }
                }
            }
            return true
        }
    }

    @Test("R3-18 / CFBoolean: server-initiated messages (with a method) and non-integer ids are never taken as our replies")
    func codexIgnoresForeignMessages() {
        forAll(
            PropertyConfig.scaled(600),
            generate: { (rng: inout PRNG) -> [String: Any] in
                var o: [String: Any] = ["jsonrpc": "2.0"]
                let id: Any = rng.pick([1, 2, true, false, "1", "2", 1.5] as [Any])
                o["id"] = id
                if rng.bool(0.7) { o["method"] = rng.pick(["account/rateLimits/updated", "initialize", "x"]) }
                o["result"] = ["rateLimitsByLimitId": ["codex": ["primary": ["usedPercent": 10]]]]
                return o
            }
        ) { (o: [String: Any]) -> Bool in
            let hasMethod = o["method"] != nil
            let intID = (o["id"] as? NSNumber).map { CFGetTypeID($0) != CFBooleanGetTypeID() && $0.doubleValue == $0.doubleValue.rounded() } ?? false
            let outcome = try? CodexProvider.parseJSONRPCLine(jsonData(o), now: parseNow)
            if hasMethod || !intID { return outcome == nil }
            return true
        }
    }

    // MARK: Antigravity

    @Test("R2-21, R3-09, BL-003, BL-025: noisy log lines (including JSON status/error logs) before compact or pretty-printed JSON change nothing; only the first Gemini group is shown; windows stay 0…100")
    func antigravityParsing() {
        forAll(
            PropertyConfig.scaled(1_000),
            generate: { (rng: inout PRNG) -> ([AgyGroupSpec], [String], Bool) in
                let names = ["Gemini Models", "gemini-3-pro", "Claude and GPT models", "GPT-OSS", "Other Models", "Gemini & Claude"]
                let groups = (0..<rng.int(1...4)).map { _ -> AgyGroupSpec in
                    AgyGroupSpec(
                        name: rng.pick(names),
                        buckets: (0..<rng.int(0...4)).map { _ in
                            AgyBucketSpec(
                                window: rng.pick([nil, "5h", "7d", "weekly", "daily", "24h", "15h", "monthly", "2.5h", "5H"]),
                                fraction: { let d = Gen.edgeDouble(&rng); return d.isFinite ? d : 0.5 }(),
                                reset: rng.pick([nil, "", "2026-12-13T00:59:00.500Z", "2026-12-06T05:59:00Z", "garbage", "1970-01-01T00:00:00Z", "2200-01-01T00:00:00Z"])
                            )
                        }
                    )
                }
                let noise = (0..<rng.int(0...5)).map { _ in rng.pick(agyNoiseLines) }
                return (groups, noise, rng.bool())
            },
            shrink: { (c: ([AgyGroupSpec], [String], Bool)) in
                Shrink.array(c.0).map { ($0, c.1, c.2) } + Shrink.array(c.1).map { (c.0, $0, c.2) }
            }
        ) { (c: ([AgyGroupSpec], [String], Bool)) -> Bool in
            let (groups, noise, pretty) = c
            let json = agyEnvelope(groups, prettyPrinted: pretty)
            let clean = try? AntigravityProvider.parseUsageOutput(json, now: parseNow)
            let noisy = try? AntigravityProvider.parseUsageOutput((noise + [json]).joined(separator: "\n"), now: parseNow)
            guard clean == noisy else { return false }

            let firstGemini = groups.first { AntigravityProvider.isGeminiGroupName($0.name) && !$0.buckets.isEmpty }
            guard let spec = firstGemini else { return clean == nil }
            guard let snap = clean, snap.groups.count == 1, snap.groups[0].title == "Gemini 模型" else { return false }
            let windows = snap.groups[0].windows
            guard windows.count == min(spec.buckets.count, Sanitizer.maxWindowsPerGroup) else { return false }
            for w in windows {
                guard (0...100).contains(w.remainingPercent) else { return false }
                if w.resetState == .untouched && w.remainingFraction < QuotaWindow.fullQuotaThreshold { return false }
            }
            // INV-5H: only a bucket whose window is "5h" counts as the 5-hour window ("15h", "2.5h" do not).
            let fiveHourBuckets = spec.buckets.prefix(Sanitizer.maxWindowsPerGroup).filter { $0.window?.lowercased() == "5h" }.count
            return windows.filter(\.isFiveHourWindow).count == fiveHourBuckets
        }
    }

    @Test("V-12: when stderr holds an error line, the diagnostic is never CLI help text")
    func antigravityErrorDetail() {
        let errorLines = [
            "E1206 12:00:00.000 x.go:1] failed: connection refused", "Error: unauthenticated", "fatal: boom",
            "failed to fetch usage: i/o timeout", "rpc error: dial tcp 1.2.3.4:443: connection reset",
        ]
        let otherLines = [
            "I1206 12:00:00.000 x.go:1] starting", "Usage: agy usage [flags]", "Run 'agy usage --help' for usage.",
            "Try 'agy --help'", "W1206 12:00:00.000 retrying", String(repeating: "x", count: 120),
        ]
        forAll(
            PropertyConfig.scaled(800),
            generate: { (rng: inout PRNG) -> [String] in
                var lines = (0..<rng.int(2...8)).map { _ in rng.pick(otherLines) }
                if rng.bool(0.8) { lines.insert(rng.pick(errorLines), at: rng.int(0...lines.count)) }
                return lines
            },
            shrink: { Shrink.array($0) }
        ) { (lines: [String]) -> Bool in
            let raw = lines.joined(separator: "\n")
            let detail = AntigravityProvider.extractMeaningfulErrorDetail(from: raw)
            guard raw.trimmingCharacters(in: .whitespacesAndNewlines).count > 240,
                  lines.contains(where: { l in errorLines.contains(l) })
            else { return true }
            return errorLines.contains(detail)
        }
    }

    // MARK: Claude

    @Test("RV1-01 + dedup: only lines above “What's contributing” become quota windows; the first line of each kind wins; used % maps to remaining")
    func claudeUsageText() {
        forAll(
            PropertyConfig.scaled(1_000),
            generate: { (rng: inout PRNG) -> ([ClaudeLine], [ClaudeLine]) in
                func line() -> ClaudeLine {
                    let kind = rng.pick(claudeKinds)
                    let used = rng.bool(0.3) ? "\(rng.int(0...150)).\(rng.int(0...9))" : "\(rng.int(0...100))"
                    return ClaudeLine(title: kind.0, kindID: kind.1, used: used)
                }
                return ((0..<rng.int(0...6)).map { _ in line() }, (0..<rng.int(0...4)).map { _ in line() })
            },
            shrink: { (c: ([ClaudeLine], [ClaudeLine])) in
                Shrink.array(c.0).map { ($0, c.1) } + Shrink.array(c.1).map { (c.0, $0) }
            }
        ) { (c: ([ClaudeLine], [ClaudeLine])) -> Bool in
            let (before, after) = c
            var text = "You are currently using your subscription\n\n"
            text += before.map { "\($0.title): \($0.used)% used · resets Dec 9 at 8pm (America/Los_Angeles)" }.joined(separator: "\n")
            text += "\n\nWhat's contributing to your usage?\n"
            text += after.map { "  \($0.title): \($0.used)% used" }.joined(separator: "\n")
            let parsed = ClaudeCodeProvider.parseUsageText(text, now: parseNow)

            var expected: [(String, Double)] = []
            for l in before where !expected.contains(where: { $0.0 == l.kindID }) {
                expected.append((l.kindID, Double(l.used)!))
            }
            guard parsed.windows.map(\.id) == expected.map(\.0) else { return false }
            for (w, e) in zip(parsed.windows, expected) {
                let remaining = (100 - min(max(e.1, 0), 100)) / 100
                guard abs(w.remainingFraction - remaining) < 1e-9 else { return false }
            }
            return true
        }
    }

    @Test("BL-015 model-call guard: any /usage answered with turns, cost or another local command is rejected, whatever the text says")
    func claudeModelCallGuard() {
        forAll(
            PropertyConfig.scaled(600),
            generate: { (rng: inout PRNG) -> (Int, Double, String?) in
                (rng.pick([0, 0, 1, 5]), rng.pick([0, 0, 0.01, 2.5]), rng.pick(["usage", "usage", nil, "cost", "status"]))
            }
        ) { (c: (Int, Double, String?)) -> Bool in
            var obj: [String: Any] = [
                "type": "result", "is_error": false, "num_turns": c.0, "total_cost_usd": c.1,
                "result": "Current session: 21% used · resets Dec 7 at 10:30pm (America/Los_Angeles)",
            ]
            if let cmd = c.2 { obj["local_command"] = cmd }
            let wentToModel = c.0 > 0 || c.1 > 0 || (c.2.map { $0 != "usage" } ?? false)
            do {
                _ = try ClaudeCodeProvider.parseUsageCommandOutput(stdout: jsonData(obj), stderr: Data(), exitCode: 0, authStatus: nil, now: parseNow)
                return !wentToModel
            } catch is ClaudeCodeProvider.ModelCallDetected {
                return wentToModel
            } catch {
                return false
            }
        }
    }

    @Test("SEC-20-01 / INV-REDACT-CUT on the Claude path: a key split by the 64 KB scan limit never leaks from a failed /usage, whether the text came as the JSON result or as raw stdout")
    func claudeDiagnosticsCutAtScanLimitNeverLeak() {
        forAll(
            PropertyConfig.scaled(40),
            generate: { (rng: inout PRNG) -> (String, Int, Bool, String) in
                let secret = Gen.secret(&rng, length: 20...40)
                // Invisible text before the cut (colour codes, DEL, zero-width, SOH) is removed before the redaction
                // measures its limit, so it must not move the cut into the key (RR-21-01).
                return (secret, rng.int(1...(secret.count - 1)), rng.bool(), rng.pick(["", "\u{1B}[0m", "\u{7F}", "\u{200B}", "\u{1}"]))
            }
        ) { (c: (String, Int, Bool, String)) -> Bool in
            let (secret, keep, asJSON, invisible) = c
            let head = "Error " + invisible
            let key = "sk-" + secret
            // The first `keep` characters of the secret end exactly at the scan limit.
            let padding = Sanitizer.maxRedactionInputLength - 6 - 3 - keep
            let text = head + String(repeating: " ", count: padding) + key
            let stdout: Data
            if asJSON {
                let object: [String: Any] = ["type": "result", "is_error": false, "result": text]
                guard let json = try? JSONSerialization.data(withJSONObject: object) else { return false }
                stdout = json
            } else {
                stdout = Data(text.utf8)
            }
            do {
                _ = try ClaudeCodeProvider.parseUsageCommandOutput(
                    stdout: stdout, stderr: Data(), exitCode: asJSON ? 0 : 1, authStatus: nil
                )
                return false
            } catch let error as ProviderError {
                let shown = (error.diagnosticDetail ?? "") + " " + error.userMessage
                return !leaksFragment(of: secret, in: shown, length: 4) && !shown.contains("sk-")
            } catch {
                return false
            }
        }
    }

    @Test("QUAL-20-02: a reset date printed without a year that does not exist near now (Feb 29, a DST gap) is unknown, never a date in another year")
    func claudeYearlessResetEdges() {
        let now = ISO8601DateFormatter().date(from: "2027-03-10T12:00:00Z")!
        #expect(ClaudeCodeProvider.parseResetText("Feb 29 at 3pm (UTC)", now: now) == nil)
        #expect(ClaudeCodeProvider.parseResetText("Mar 14 at 2:30am (America/Los_Angeles)", now: now) == nil)
        #expect(ClaudeCodeProvider.parseResetText("Mar 14 at 3:30am (America/Los_Angeles)", now: now) != nil)
        #expect(ClaudeCodeProvider.parseResetText("Aug 1 at 3pm (UTC)", now: now) == nil)
    }

    @Test("QUAL-20-02 / BL-025 (proof): DST spring-forward time-only resets resolve valid tomorrow times and never shift nonexistent gap times")
    func claudeDSTTimeOnlyProof() {
        // Spring-forward transitions (zone, year, month, day, gapHour): wall-clock `gapHour:30` does not exist on that day.
        let transitions: [(String, Int, Int, Int, Int)] = [
            ("America/Los_Angeles", 2027, 3, 14, 2),
            ("America/New_York", 2027, 3, 14, 2),
            ("Europe/London", 2027, 3, 28, 1),
            ("Australia/Sydney", 2027, 10, 3, 2),
        ]
        proveForAll(transitions) { (t: (String, Int, Int, Int, Int)) -> Bool in
            let (zoneName, year, month, day, gapHour) = t
            guard let zone = TimeZone(identifier: zoneName) else { return false }
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = zone
            let timeText = "\(gapHour):30am (\(zoneName))"

            // 1. On spring-forward day after the gap, tomorrow's `gapHour:30am` IS valid and < 24h away.
            guard let onSpringDay = cal.date(from: DateComponents(year: year, month: month, day: day, hour: gapHour + 1, minute: 30)),
                  let expectedTomorrow = cal.date(from: DateComponents(year: year, month: month, day: day + 1, hour: gapHour, minute: 30))
            else { return false }
            guard ClaudeCodeProvider.parseResetText(timeText, now: onSpringDay) == expectedTomorrow else { return false }

            // 2. On the evening before spring-forward, tomorrow's `gapHour:30am` does not exist -> must return nil, never shift.
            guard let eve = cal.date(from: DateComponents(year: year, month: month, day: day - 1, hour: 20, minute: 0)) else {
                return false
            }
            return ClaudeCodeProvider.parseResetText(timeText, now: eve) == nil
        }
    }

    @Test("BL-015 / INV-RESET-ROUNDTRIP: every reset time Claude can print (any zone, with or without year, minutes, comma form, narrow spaces) parses back to the exact minute")
    func claudeResetTextRoundTrip() {
        forAll(
            PropertyConfig.scaled(2_000),
            generate: { (rng: inout PRNG) -> (Date, Date, String, Int, Bool, Bool) in
                // Bias `now` toward the end of December so resets cross New Year.
                let year = rng.int(2026...2030)
                var cal = Calendar(identifier: .gregorian)
                cal.timeZone = TimeZone(identifier: "UTC")!
                let month = rng.bool(0.5) ? 12 : rng.int(1...12)
                let day = month == 12 && rng.bool(0.6) ? rng.int(20...31) : rng.int(1...28)
                let now = cal.date(from: DateComponents(year: year, month: month, day: day, hour: rng.int(0...23), minute: rng.int(0...59)))!
                let ahead = rng.bool(0.3) ? rng.double(60...86_000) : rng.double(60...(34 * 86_400))
                let reset = Date(timeIntervalSince1970: (now.addingTimeInterval(ahead).timeIntervalSince1970 / 60).rounded(.down) * 60)
                return (now, reset, rng.pick(claudeTimeZones), rng.int(0...3), rng.bool(), rng.bool())
            }
        ) { (c: (Date, Date, String, Int, Bool, Bool)) -> Bool in
            let (now, reset, zoneName, style, narrow, upper) = c
            guard reset > now, let zone = TimeZone(identifier: zoneName) else { return true }
            // Wall-clock times next to a DST change are ambiguous or missing in this format; they are out of scope.
            if let change = zone.nextDaylightSavingTimeTransition(after: reset.addingTimeInterval(-7_200)),
               change < reset.addingTimeInterval(7_200) { return true }
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = zone
            let p = cal.dateComponents([.year, .month, .day, .hour, .minute], from: reset)
            let nowYear = cal.component(.year, from: now)
            let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
            let hour12 = (p.hour! % 12 == 0) ? 12 : p.hour! % 12
            var ampm = p.hour! < 12 ? "am" : "pm"
            if upper { ampm = ampm.uppercased() }
            let time = (p.minute! == 0 ? "\(hour12)" : String(format: "%d:%02d", hour12, p.minute!)) + (narrow ? "\u{202F}" : "") + ampm
            let date = "\(months[p.month! - 1]) \(p.day!)"
            let text: String
            switch style {
            case 0: // The CLI's own rule: the year only when it differs from this year.
                text = (p.year! == nowYear ? date : "\(date), \(p.year!)") + " at \(time) (\(zoneName))"
            case 1: // Year left out even across New Year (a CLI that judges “this year” in another zone).
                text = "\(date) at \(time) (\(zoneName))"
            case 2: // Legacy comma form.
                text = "\(date), \(p.year!), \(time) (\(zoneName))"
            default: // Time only: valid when the reset is less than a day away.
                guard reset.timeIntervalSince(now) < 86_000 else { return true }
                text = "\(time) (\(zoneName))"
            }
            return ClaudeCodeProvider.parseResetText(text, now: now) == reset
        }
    }
}
