import Foundation
import Testing
@testable import ACCUsageMonitorCore

// BL-020: historical text / model / formatting bugs rewritten as properties over generated inputs, plus finite-domain
// proofs by exhaustion. Each test title names the bug IDs (see docs/PROPERTY_TESTS.md) or the invariant (INV-*).

private func isForbiddenScalar(_ v: UInt32) -> Bool {
    v < 0x20 || v == 0x7F || (0x80...0x9F).contains(v)
        || (0x202A...0x202E).contains(v) || (0x2066...0x2069).contains(v)
        || v == 0x200E || v == 0x200F || v == 0x061C
}

private func isWhitespaceScalar(_ v: UInt32) -> Bool {
    v == 0x20 || v == 0x09 || v == 0x0A || v == 0x0D || v == 0x2028 || v == 0x2029
}

/// Seconds represented by a countdown such as `3d 6h`, `4h 34m`, `45m`, `2h`, `4d`.
private func countdownSeconds(_ text: String) -> Int? {
    var total = 0
    for token in text.split(separator: " ") {
        guard let unit = token.last, let value = Int(token.dropLast()) else { return nil }
        switch unit {
        case "d": total += value * 86_400
        case "h": total += value * 3_600
        case "m": total += value * 60
        default: return nil
        }
    }
    return total
}

private let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)

@Suite("BL-020 Properties: text, models and formatting", .serialized)
struct TextAndFormattingPropertyTests {

    // MARK: Sanitizer.sanitizeText

    @Test("R2-05 / INV-TEXT-1…4: sanitized text fits maxLength, has no controls, BiDi or ANSI, single plain spaces only, and is a fixed point")
    func sanitizeTextInvariants() {
        forAll(
            PropertyConfig.scaled(1_500),
            generate: { (rng: inout PRNG) -> (String, Int) in (Gen.adversarialText(&rng, maxPieces: 40), rng.int(0...30)) },
            shrink: { (pair: (String, Int)) -> [(String, Int)] in Shrink.string(pair.0).map { ($0, pair.1) } }
        ) { (pair: (String, Int)) -> Bool in
            let (input, maxLength) = pair
            let out = Sanitizer.sanitizeText(input, maxLength: maxLength)
            guard out.count <= maxLength else { return false }
            guard !out.hasPrefix(" "), !out.hasSuffix(" "), !out.contains("  "), !out.contains("\u{1B}") else { return false }
            for ch in out {
                let scalars = ch.unicodeScalars.map(\.value)
                if scalars.contains(where: isForbiddenScalar) { return false }
                // A cluster holding any whitespace scalar must be exactly one plain space.
                if scalars.contains(where: isWhitespaceScalar) && ch != " " { return false }
            }
            return Sanitizer.sanitizeText(out, maxLength: maxLength) == out
        }
    }

    // MARK: QuotaWindow arithmetic & normalization

    @Test("NaN/Inf clamp, BL-010, BL-032, F-05: percent stays 0…100, used + remaining = 100, full windows count down only once started, 0.1–0.5% usage keeps its countdown")
    func quotaWindowArithmetic() {
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        forAll(
            PropertyConfig.scaled(2_000),
            generate: { (rng: inout PRNG) -> (Double, Double) in (Gen.edgeDouble(&rng), rng.double(1...19_000)) }
        ) { (c: (Double, Double)) -> Bool in
            let (f, left) = c
            // Built from the epoch, as the parsers do, so equality is exact.
            let reset = Date(timeIntervalSince1970: now.timeIntervalSince1970 + left)
            let w = QuotaWindow(id: "w", label: "L", shortLabel: "S", remainingFraction: f, resetState: .unknown)
            guard w.remainingFraction.isFinite, (0...1).contains(w.remainingFraction) else { return false }
            guard (0...100).contains(w.remainingPercent), w.usedPercent + w.remainingPercent == 100 else { return false }
            let full = w.remainingFraction >= QuotaWindow.fullQuotaThreshold
            let started = reset.timeIntervalSince(now) < 300 * 60 - QuotaWindow.rollingResetTolerance
            let state = QuotaWindow.resetState(
                epoch: reset.timeIntervalSince1970, remainingFraction: w.remainingFraction, windowMinutes: 300, now: now
            )
            return state == (full && !started ? .untouched : .scheduled(reset))
        }
    }

    @Test("BL-019 / INV-TIER-MONO: less quota left never gives a calmer tier")
    func tierIsMonotoneInFraction() {
        forAll(
            PropertyConfig.scaled(2_000),
            generate: { (rng: inout PRNG) -> (Double, Double) in (Gen.edgeDouble(&rng), Gen.edgeDouble(&rng)) }
        ) { (pair: (Double, Double)) -> Bool in
            let a = QuotaWindow(id: "a", label: "a", shortLabel: "a", remainingFraction: pair.0, resetState: .unknown)
            let b = QuotaWindow(id: "b", label: "b", shortLabel: "b", remainingFraction: pair.1, resetState: .unknown)
            guard a.remainingFraction <= b.remainingFraction else { return a.tier <= b.tier }
            return a.tier >= b.tier
        }
    }

    @Test("BL-019 (proof): five tiers by remaining percent only — every percent from -1000 to 1000 plus Int.min / Int.max")
    func tierThresholdsProof() {
        let domain = Array(-1_000...1_000) + [Int.min, Int.max]
        proveForAll(domain) { (p: Int) -> Bool in
            let tier = QuotaTier(remainingPercent: p)
            let expected: QuotaTier = p <= 0 ? .exhausted : p < 10 ? .critical : p < 30 ? .low : p < 50 ? .notice : .normal
            guard tier == expected else { return false }
            // Monotone: one more percent never makes things look worse.
            return p == Int.max || QuotaTier(remainingPercent: p &+ 1) <= tier
        }
    }

    @Test("R2-06 / INV-CACHE-1: a quota window survives encode → decode unchanged, whatever text it was built from")
    func windowCodableRoundTrip() {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        forAll(
            PropertyConfig.scaled(1_500),
            generate: { (rng: inout PRNG) -> QuotaWindow in
                let reset: QuotaResetState = rng.pick([
                    .untouched, .unknown,
                    .scheduled(Date(timeIntervalSince1970: rng.double(-1e11...1e11))),
                ])
                return QuotaWindow(
                    id: Gen.adversarialText(&rng),
                    label: Gen.adversarialText(&rng),
                    shortLabel: Gen.adversarialText(&rng),
                    remainingFraction: Gen.edgeDouble(&rng),
                    resetState: reset,
                    windowMinutes: rng.bool() ? nil : rng.int(-10...20_000)
                )
            }
        ) { (w: QuotaWindow) -> Bool in
            let data = try encoder.encode(w)
            return try decoder.decode(QuotaWindow.self, from: data) == w
        }
    }

    @Test("BL-001 / BL-025 / INV-5H: without a known duration only a label meaning exactly 5 hours is the 5-hour window (15h, 2.5h, 25小时, 5h30m, 5小时30分, v5h, 5hz are not)")
    func fiveHourLabelMatching() {
        forAll(
            PropertyConfig.scaled(1_200),
            generate: { (rng: inout PRNG) -> (String, Bool) in
                let isFive = rng.bool(0.35)
                if isFive {
                    let prefix = rng.pick(["", "Gemini ", "额度 ", "每", "claude-"])
                    let token = rng.pick(["5h", "5H", "5小时", "5hr", "5hrs", "5hour", "5hours"])
                    let suffix = rng.pick(["", "额度", " window", " 额度", ")"])
                    return (prefix + token + suffix, true)
                }
                let bad = rng.pick([
                    "15h", "25h", "2.5h", "0.5h", "1,5h", "50h", "45小时额度", "25小时",
                    "5h30m", "5h00", "5小时30分", "5小时半", "v5h", "gpt5h", "5hz", "5hex", "5hello",
                ])
                let prefix = rng.pick(["", "Gemini ", "额度 "])
                let suffix = rng.pick(["", "额度", " window"])
                return (prefix + bad + suffix, false)
            }
        ) { (pair: (String, Bool)) -> Bool in
            let w = QuotaWindow(id: "w", label: pair.0, shortLabel: "x", remainingFraction: 0.5, resetState: .unknown)
            return w.isFiveHourWindow == pair.1
        }
    }

    // MARK: Countdown & relative-time formatting

    @Test("BL-024 (proof): the compact countdown is exactly the main-tile text without the space — every second up to 8 days")
    func compactCountdownProof() {
        proveForAll(1...(8 * 86_400)) { (d: Int) -> Bool in
            let state = QuotaResetState.scheduled(fixedNow.addingTimeInterval(Double(d)))
            guard let text = QuotaFormatter.formatCompactCountdown(for: state, now: fixedNow) else { return false }
            let main = QuotaFormatter.formatShortCountdown(for: state, now: fixedNow)
            return !text.contains(" ") && text == main.replacingOccurrences(of: " ", with: "")
        }
    }

    @Test("BL-024 / BL-025: the compact countdown matches the main tile for all fractional seconds (including 0 < d < 1), and is never more than a minute off")
    func compactCountdownRealSeconds() {
        forAll(
            PropertyConfig.scaled(2_000),
            generate: { (rng: inout PRNG) -> Double in
                // Explicitly stress 0 < d < 1 (sub-second before reset) plus boundaries just past minutes / hours / days.
                let roll = rng.int(0...9)
                if roll < 2 {
                    return rng.double(0.0001...0.9999)
                }
                let base = Double(rng.pick([60, 120, 3_600, 7_200, 86_400, 172_800]) * rng.int(1...3))
                return roll < 7 ? base + rng.double(0.001...0.999) : rng.double(1.0...(8 * 86_400))
            }
        ) { (d: Double) -> Bool in
            let state = QuotaResetState.scheduled(fixedNow.addingTimeInterval(d))
            guard let text = QuotaFormatter.formatCompactCountdown(for: state, now: fixedNow) else { return false }
            let main = QuotaFormatter.formatShortCountdown(for: state, now: fixedNow)
            let long = QuotaFormatter.formatCountdown(for: state, now: fixedNow)
            guard text == main.replacingOccurrences(of: " ", with: "") else { return false }
            // Below a day the error is under a minute (the reported `3h` for 2h28m was 32 minutes off).
            guard d < 86_400 else { return true }
            if d < 60 { return text == "1m" && main == "1m" && long == "1分钟后重置" }
            guard let shown = countdownSeconds(main) else { return false }
            return Double(shown) <= d && d < Double(shown + 60)
        }
    }

    @Test("Main-tile countdown (proof): shown ≤ remaining < shown + unit (minute below a day, hour above), under a minute shows 1m — every second up to 8 days")
    func shortCountdownProof() {
        proveForAll(1...(8 * 86_400)) { (d: Int) -> Bool in
            let text = QuotaFormatter.formatShortCountdown(for: .scheduled(fixedNow.addingTimeInterval(Double(d))), now: fixedNow)
            guard let shown = countdownSeconds(text) else { return false }
            if d < 60 { return text == "1m" }
            let unit = d >= 86_400 ? 3_600 : 60
            return shown <= d && d < shown + unit
        }
    }

    @Test("UX-B19-01 (proof): labelled tiles round 10–24 h up to whole hours (never 1d, never sooner) and otherwise match the main tiles")
    func labeledCountdownProof() {
        proveForAll(1...(3 * 86_400)) { (d: Int) -> Bool in
            let state = QuotaResetState.scheduled(fixedNow.addingTimeInterval(Double(d)))
            guard let text = QuotaFormatter.formatLabeledCountdown(for: state, now: fixedNow) else { return false }
            if d >= 36_000 && d < 86_400 {
                guard text.hasSuffix("h"), !text.contains(" "), let shown = countdownSeconds(text) else { return false }
                return shown >= d && shown - d < 3_600 && shown <= 86_400
            }
            return text == QuotaFormatter.formatShortCountdown(for: state, now: fixedNow)
        }
    }

    @Test("BL-016 (proof): relative update time never claims fresher or older data than it is — every second below 2 h, every minute to 400 days")
    func relativeUpdatedProof() {
        let domain = Array(0..<7_200) + Array(stride(from: 7_200, through: 400 * 86_400, by: 60))
        var previous = -1
        proveForAll(domain) { (age: Int) -> Bool in
            let text = QuotaFormatter.formatRelativeUpdated(fixedNow.addingTimeInterval(Double(-age)), now: fixedNow)
            let shown: Int
            let unit: Int
            if text == "刚刚更新" {
                shown = 0; unit = 60
            } else if text.hasSuffix("分钟前"), let n = Int(text.dropLast(3)) {
                shown = n * 60; unit = 60
            } else if text.hasSuffix("小时前"), let n = Int(text.dropLast(3)) {
                shown = n * 3_600; unit = 3_600
            } else if text.hasSuffix("天前"), let n = Int(text.dropLast(2)) {
                shown = n * 86_400; unit = 86_400
            } else {
                return false
            }
            defer { previous = shown }
            return shown <= age && age < shown + unit && shown >= previous
        }
    }

    @Test("R2-xx tampered dates: formatters never crash and show “unknown” for dates outside 1970-01-02…2100")
    func tamperedDatesNeverCrash() {
        forAll(
            PropertyConfig.scaled(2_000),
            generate: { (rng: inout PRNG) -> (Double, Double) in
                let pick: (inout PRNG) -> Double = { r in
                    r.pick([.nan, .infinity, -.infinity, 0, 86_400, 4_102_444_800, 1e300, -1e300, .greatestFiniteMagnitude])
                }
                let reset = rng.bool(0.5) ? pick(&rng) : rng.double(-1e15...1e15)
                let now = rng.bool(0.3) ? pick(&rng) : rng.double(1e9...3e9)
                return (reset, now)
            }
        ) { (pair: (Double, Double)) -> Bool in
            let reset = Date(timeIntervalSince1970: pair.0)
            let now = Date(timeIntervalSince1970: pair.1)
            let state = QuotaResetState.scheduled(reset)
            let long = QuotaFormatter.formatCountdown(for: state, now: now)
            let short = QuotaFormatter.formatShortCountdown(for: state, now: now)
            let labeled = QuotaFormatter.formatLabeledCountdown(for: state, now: now)
            let compact = QuotaFormatter.formatCompactCountdown(for: state, now: now)
            _ = QuotaFormatter.formatRelativeUpdated(reset, now: now)
            if !Sanitizer.isValidEpoch(pair.0) {
                return long == "重置时间未知" && short == "--" && labeled == nil && compact == nil
            }
            return !long.isEmpty && !short.isEmpty
        }
    }

    // MARK: Cell styles (BL-019, B19, QUAL-B19-04)

    @Test("BL-019 / BL-023 (proof): every cell shows its own tier, or grey when stale — all 101 percents")
    func cellStyleProof() {
        let windows = (0...100).flatMap { pct in
            [true, false].map { fiveHour in
                QuotaWindow(
                    id: fiveHour ? "5h" : "7d", label: fiveHour ? "5小时额度" : "每周额度", shortLabel: fiveHour ? "5小时" : "每周",
                    remainingFraction: Double(pct) / 100, resetState: .unknown, windowMinutes: fiveHour ? 300 : 10_080
                )
            }
        }
        proveForAll(windows) { w in
            w.cellStyle(isStale: false) == .tier(w.tier) && w.cellStyle(isStale: true) == .stale
        }
    }

    // MARK: Error classification (R2-22, network/timeout classes, C-07, SEC-B19-03, RR-SEC-01)

    private static let authKeywords = [
        "unauthenticated", "not authenticated", "Unauthorized", "not logged in", "login required", "invalid_grant",
        "sign in", "run /login", "token revoked", "reached its time limit", "HTTP/1.1 401", "status code: 401",
        "401 Unauthorized", "auth session expired", "login expired",
        "codex account authentication required to read rate limits", "chatgpt authentication required to read rate limits",
    ]
    private static let timeoutKeywords = ["timed out", "i/o timeout", "context deadline exceeded", "deadline exceeded", "request timeout"]
    private static let networkKeywords = [
        "could not resolve host", "no such host", "failed to lookup address", "network is unreachable", "no route to host",
        "connection refused", "connection reset", "connection closed", "error sending request for url", "proxyconnect",
        "dial tcp", "unexpected EOF", "TLS handshake", "DNS", "offline", "status = Unavailable", "502 Bad Gateway",
        "503 Service Unavailable", "504 Gateway Timeout",
    ]
    /// `401` in places that are not an HTTP status (R2-22): line numbers, counts, ids.
    private static let harmless401 = ["main.go:401", "line 401", "第 401 行", "id=401", "401 次", "port 4010"]

    @Test("R2-22, Rust/Go network classes, priority: login beats timeout beats network beats generic, whatever the casing and surrounding text")
    func classificationPriority() {
        forAll(
            PropertyConfig.scaled(1_500),
            generate: { (rng: inout PRNG) -> [String] in
                var pieces: [String] = []
                if rng.bool(0.3) { pieces.append(rng.pick(Self.authKeywords)) }
                if rng.bool(0.4) { pieces.append(rng.pick(Self.timeoutKeywords)) }
                if rng.bool(0.5) { pieces.append(rng.pick(Self.networkKeywords)) }
                if rng.bool(0.5) { pieces.append(rng.pick(Self.harmless401)) }
                for _ in 0..<rng.int(0...3) { pieces.append(Gen.noise(&rng, maxPieces: 4)) }
                pieces.shuffle(using: &rng)
                return pieces.map { piece in rng.bool(0.3) ? piece.uppercased() : piece }
            },
            shrink: { Shrink.array($0) }
        ) { (pieces: [String]) -> Bool in
            let text = pieces.joined(separator: " ")
            let lower = text.lowercased()
            let has: ([String]) -> Bool = { list in list.contains { lower.contains($0.lowercased()) } }
            let expected: ProviderErrorKind = has(Self.authKeywords) ? .authRequired
                : has(Self.timeoutKeywords) ? .timeout
                : has(Self.networkKeywords) ? .networkFailure
                : .processFailed
            let error = ProviderError.classifyFailure(provider: .codex, rawDetail: text, exitCode: 1)
            return error.kind == expected
        }
    }

    @Test("C-07 / SEC-B19-03 (proof): every classified error names its service exactly once and keeps both texts within their caps — all services × kinds")
    func classifiedMessagesProof() {
        let samples = ["Unauthorized", "timed out", "connection refused", "boom", String(repeating: "x", count: 5_000)]
        var cases: [(ProviderID, String, Int32?)] = []
        for p in ProviderID.allCases { for s in samples { for code in [nil, Int32(1)] as [Int32?] { cases.append((p, s, code)) } } }
        proveForAll(cases) { (c: (ProviderID, String, Int32?)) -> Bool in
            let error = ProviderError.classifyFailure(provider: c.0, rawDetail: c.1, exitCode: c.2)
            let named = error.messageWithProviderName
            let occurrences = named.components(separatedBy: c.0.displayName).count - 1
            return occurrences == 1 && error.userMessage.count <= 200 && (error.diagnosticDetail?.count ?? 0) <= 280
        }
    }

    // MARK: Redaction (R2-07, R3-04, R4-08, V-02, F-02, RSEC-01, SEC-B19-01/02, RR-SEC-01/02, S-EMAIL)

    private struct SecretFormat: CustomStringConvertible {
        let name: String
        let minLength: Int
        let make: @Sendable (String) -> String
        var description: String { name }
    }

    private static let secretFormats: [SecretFormat] = [
        .init(name: "JSON password", minLength: 6) { #"{"password":"\#($0)","ok":1}"# },
        .init(name: "JSON access_token", minLength: 6) { #"{"access_token": "\#($0)"}"# },
        .init(name: "JSON prefixed key", minLength: 6) { #"{"OPENAI_API_KEY":"\#($0)"}"# },
        .init(name: "nested escaped JSON", minLength: 6) { #"{\"refresh_token\":\"\#($0)\",\"a\":1}"# },
        .init(name: "nested escaped authorization", minLength: 6) { #"\"Authorization\":\"Bearer \#($0)\""# },
        .init(name: "single-quoted dict", minLength: 6) { "{'client_secret': '\($0)'}" },
        .init(name: "bare api_key", minLength: 6) { "api_key=\($0)" },
        .init(name: "bare refresh-token", minLength: 6) { "refresh-token: \($0)" },
        .init(name: "bare generic token", minLength: 12) { "token=\($0)" },
        .init(name: "bare generic secret", minLength: 12) { "secret: \($0)" },
        .init(name: "prefixed env var", minLength: 6) { "ANTHROPIC_API_KEY=\($0)" },
        .init(name: "x-auth-token header", minLength: 6) { "x-auth-token: \($0)" },
        .init(name: "Authorization Bearer", minLength: 8) { "Authorization: Bearer \($0)" },
        .init(name: "Authorization double-quoted scheme", minLength: 6) { #"Authorization: "ApiKey \#($0)""# },
        .init(name: "Authorization equals double-quoted", minLength: 6) { #"Authorization="Token \#($0)""# },
        .init(name: "Authorization single-quoted", minLength: 6) { "Authorization='\($0)'" },
        .init(name: "Go bracketed header", minLength: 6) { "map[Authorization:[Bearer \($0)]]" },
        .init(name: "JSON Authorization", minLength: 6) { #""Authorization": "Bearer \#($0)""# },
        .init(name: "bare bearer", minLength: 8) { "bearer \($0)" },
        .init(name: "Cookie", minLength: 6) { "Cookie: session=\($0)" },
        .init(name: "Cookie single-quoted", minLength: 6) { "Cookie='session=\($0); sid=abc98765'" },
        .init(name: "JSON set-cookie", minLength: 6) { #""set-cookie": "sid=\#($0)""# },
        .init(name: "bare named double-quoted with spaces", minLength: 6) { #"password="my \#($0) pass""# },
        .init(name: "double-quoted key equals value", minLength: 6) { #""access_token"="\#($0)" next=ok"# },
        .init(name: "nested escaped key equals value", minLength: 6) { #"\"password\"=\"\#($0)\" next=ok"# },
        .init(name: "single-quoted key equals value", minLength: 6) { "'access_token'='\($0)' next=ok" },
        .init(name: "x-api-key header", minLength: 6) { "x-api-key: \($0)" },
        .init(name: "query parameter", minLength: 6) { "https://example.com/v1?key=\($0)&x=1" },
        .init(name: "JSON-escaped query parameter (\\u0026key=)", minLength: 6) { #"{"url":"https://example.com/v1?alt=json\u0026key=\#($0)\u0026x=1"}"# },
        .init(name: "JSON-escaped slash in query parameter", minLength: 8) { #"https://example.com/v1?key=pre\/\#($0)&x=1"# },
        .init(name: "proxy URL credentials", minLength: 6) { "https://user:\($0)@proxy.example:8080" },
        .init(name: "OpenAI key", minLength: 12) { "sk-\($0)" },
        .init(name: "Google OAuth token", minLength: 12) { "ya29.\($0)" },
        .init(name: "JWT", minLength: 10) { "eyJ\($0).\($0)x.sig\($0)" },
        .init(name: "email", minLength: 6) { "\($0)@example.com" },
    ]

    @Test("R3-04, R4-08, V-02, F-02, RSEC-01, SEC-B19-01/02, S-EMAIL: no 6-character fragment of a secret survives, in any known format, anywhere in the text — including across the 280-character cut")
    func secretsNeverLeak() {
        forAll(
            PropertyConfig.scaled(2_500),
            generate: { (rng: inout PRNG) -> (Int, String, Int, String) in
                let format = rng.int(0...(Self.secretFormats.count - 1))
                let secret = Gen.secret(&rng, length: max(8, Self.secretFormats[format].minLength)...40)
                // Often push the secret right across the 280-character display limit (SEC-B19-02).
                let prefixLength = rng.bool(0.4) ? rng.int(240...300) : rng.int(0...20)
                return (format, secret, prefixLength, Gen.noise(&rng))
            }
        ) { (c: (Int, String, Int, String)) -> Bool in
            let (formatIndex, secret, prefixLength, suffix) = c
            let text = String(repeating: "额", count: prefixLength) + " " + Self.secretFormats[formatIndex].make(secret) + " " + suffix
            let out = Sanitizer.redactSensitiveInfo(text)
            return out.count <= 280 && !leaksFragment(of: secret, in: out)
        }
    }

    @Test("INV-REDACT-CUT: a secret cut by the 64 KB scan limit never leaks a fragment, even when everything before it collapses away")
    func secretCutByScanLimitNeverLeaks() {
        forAll(
            PropertyConfig.scaled(200),
            generate: { (rng: inout PRNG) -> (Int, String, Int, String) in
                let format = rng.int(0...(Self.secretFormats.count - 1))
                let secret = Gen.secret(&rng, length: max(8, Self.secretFormats[format].minLength)...40)
                let keep = rng.int(1...(secret.count - 1))
                // Whitespace only: invisible controls are removed before the length is measured (SEC-20-02).
                let filler = rng.pick([" ", "\n", "\t"])
                return (format, secret, keep, filler)
            }
        ) { (c: (Int, String, Int, String)) -> Bool in
            let (formatIndex, secret, keep, filler) = c
            let sample = Self.secretFormats[formatIndex].make(secret)
            guard let range = sample.range(of: secret) else { return false }
            // Characters of the sample up to and including `keep` characters of the secret land inside the scan limit.
            let visible = sample.distance(from: sample.startIndex, to: range.lowerBound) + keep
            let padding = Sanitizer.maxRedactionInputLength - visible
            let text = String(repeating: filler, count: padding) + sample
            let out = Sanitizer.redactSensitiveInfo(text)
            return !leaksFragment(of: secret, in: out)
        }
    }

    @Test("SEC-20-02: an invisible mark (control, BiDi, zero-width, tag) anywhere inside or before a secret never hides it from redaction")
    func invisibleMarksNeverHideASecret() {
        let marks = ["\u{7F}", "\u{1}", "\u{9B}", "\u{202E}", "\u{2066}", "\u{200B}", "\u{200C}", "\u{200D}", "\u{2060}",
                     "\u{2061}", "\u{FEFF}", "\u{AD}", "\u{34F}", "\u{FE0F}", "\u{E0041}", "\u{180E}", "\u{3164}"]
        forAll(
            PropertyConfig.scaled(1_500),
            generate: { (rng: inout PRNG) -> (Int, String, Int, String) in
                let format = rng.int(0...(Self.secretFormats.count - 1))
                let secret = Gen.secret(&rng, length: max(12, Self.secretFormats[format].minLength)...40)
                return (format, secret, rng.int(0...secret.count), rng.pick(marks))
            }
        ) { (c: (Int, String, Int, String)) -> Bool in
            let (formatIndex, secret, position, mark) = c
            var hidden = secret
            hidden.insert(contentsOf: mark, at: hidden.index(hidden.startIndex, offsetBy: position))
            let out = Sanitizer.redactSensitiveInfo("noise " + Self.secretFormats[formatIndex].make(hidden) + " tail")
            return !leaksFragment(of: secret, in: out)
        }
        // RR-21-02: an invisible mark between a letter/digit and a bare key name glues them together once removed;
        // the value must still be masked (`bin<NUL>PASSWORD=…` used to show in full).
        let gluedKeys = ["PASSWORD=", "api_key=", "secret: ", "refresh_token=", "client_secret=", "token=", "access_token: "]
        forAll(
            PropertyConfig.scaled(600),
            generate: { (rng: inout PRNG) -> (String, String, String, String) in
                (rng.pick(["bin", "id42", "ok", "user1", "abc", "9"]), rng.pick(marks), rng.pick(gluedKeys),
                 Gen.secret(&rng, length: 12...40))
            }
        ) { (c: (String, String, String, String)) -> Bool in
            let (before, mark, key, secret) = c
            let out = Sanitizer.redactSensitiveInfo("PATH=/usr/\(before)\(mark)\(key)\(secret) done")
            return !leaksFragment(of: secret, in: out)
        }
        // Emoji keep their joiners and variation selectors (keycaps too); plain words are untouched.
        let emoji = "家庭 👨‍👩‍👧 ❤️ 🏴󠁧󠁢󠁳󠁣󠁴󠁿 1️⃣ #️⃣ ok"
        #expect(Sanitizer.redactSensitiveInfo(emoji) == emoji)
    }

    @Test("SEC-B19-01 / INV-REDACT-PLAIN: text without secrets passes through unchanged (plain words, short `token: expired`, numeric counters)")
    func plainTextIsUntouched() {
        let words = [
            "error", "失败", "timeout", "status: 503", "token: expired", #"token="expired""#, "secret: short",
            "input_token: 123456789012", #"Authorization: "" next="ok""#, "Cookie: '' next='ok'", #"password="" next="ok""#,
            "额度", "Codex", "line 401", "port=8080", "Gemini 5h", "刷新", "，", "。",
        ]
        forAll(
            PropertyConfig.scaled(800),
            generate: { (rng: inout PRNG) -> [String] in (0..<rng.int(0...12)).map { _ in rng.pick(words) } },
            shrink: { Shrink.array($0) }
        ) { (pieces: [String]) -> Bool in
            let text = pieces.joined(separator: " ")
            return Sanitizer.redactSensitiveInfo(text) == Sanitizer.sanitizeText(text, maxLength: 280)
        }
    }

    @Test("R2-07: home folders are masked whatever their letter case; other users’ folders lose their names")
    func homePathsAreMasked() {
        let home = NSHomeDirectory()
        let user = (home as NSString).lastPathComponent
        forAll(
            PropertyConfig.scaled(600),
            generate: { (rng: inout PRNG) -> (String, String) in
                let flipped = String(home.map { ch in rng.bool() ? Character(ch.uppercased()) : Character(ch.lowercased()) })
                let other = Gen.secret(&rng, length: 3...12)
                return (flipped, other)
            }
        ) { (pair: (String, String)) -> Bool in
            let out = Sanitizer.redactSensitiveInfo("open \(pair.0)/Library/x failed; also /Users/\(pair.1)/.config")
            return !out.lowercased().contains("/" + user.lowercased() + "/") && !out.contains(pair.1)
        }
    }

    @Test("RR-SEC-01: login keywords hidden ONLY inside a secret value still classify as login, and the value never reaches the diagnostics")
    func classifyBeforeRedacting() {
        forAll(
            PropertyConfig.scaled(600),
            generate: { (rng: inout PRNG) -> (String, String, String) in
                let keyword = rng.pick(["invalid_grant", "token revoked", "unauthenticated"])
                let key = rng.pick(["refresh_token", "access_token", "token", "api_key"])
                return (keyword, key, Gen.secret(&rng, length: 12...30))
            }
        ) { (c: (String, String, String)) -> Bool in
            // TS-01: keep the login keyword strictly inside the secret value so redacting-before-classifying fails.
            let raw = #"{"error":"failed","\#(c.1)":"\#(c.0)_\#(c.2)"}"#
            let error = ProviderError.classifyFailure(provider: .claudeCode, rawDetail: raw)
            return error.kind == .authRequired && !leaksFragment(of: c.2, in: error.diagnosticDetail ?? "")
        }
    }

    @Test("B20-STDERRCUT / INV-STDERR-CUT: a secret split at the 16 KB stderr cap never leaks a fragment, even across UTF-8 multibyte cuts or unbroken runs")
    func stderrTruncationNeverLeaksSecretFragment() {
        forAll(
            PropertyConfig.scaled(300),
            generate: { (rng: inout PRNG) -> (Int, String, Int, Int) in
                let format = rng.int(0...(Self.secretFormats.count - 1))
                let secret = Gen.secret(&rng, length: max(12, Self.secretFormats[format].minLength)...36)
                let keep = rng.int(1...(secret.count - 1))
                // mode: 0 = ASCII space pad, 1 = unbroken ASCII pad, 2 = multibyte UTF-8 prefix + readable error line
                return (format, secret, keep, rng.pick([0, 1, 2, 2]))
            }
        ) { (c: (Int, String, Int, Int)) -> Bool in
            let (formatIndex, secret, keep, mode) = c
            let cap = ProcessRunner.defaultMaxStderrBytes
            let buf = BoundedDataBuffer(maxBytes: cap)
            let sample = Self.secretFormats[formatIndex].make(secret)
            guard let range = sample.range(of: secret) else { return false }
            let prefixLen = sample.distance(from: sample.startIndex, to: range.lowerBound) + keep
            let sampleBytes = Data(sample.utf8)
            let padCount = max(0, cap - prefixLen)
            if mode == 2 {
                // Multibyte UTF-8 ("报错 额🔥 ") before the secret AND crossing a byte cut at the end of a non-secret run.
                let lead = Data("报错 额度异常 ".utf8)
                let filler = Data("额".utf8) // 3-byte UTF-8
                buf.append(lead)
                var remaining = max(0, padCount - lead.count)
                while remaining >= filler.count + 1 {
                    buf.append(filler)
                    buf.append(Data([0x20]))
                    remaining -= (filler.count + 1)
                }
                if remaining > 0 { buf.append(Data(repeating: 0x20, count: remaining)) }
                buf.append(sampleBytes)
                let safe = buf.safeUTF8Text()
                let out = Sanitizer.redactSensitiveInfo(safe)
                return out.contains("报错 额度异常") && !leaksFragment(of: secret, in: out)
            }
            let padByte: UInt8 = (mode == 1) ? 0x78 : 0x20 // 'x' vs ' '
            buf.append(Data(repeating: padByte, count: padCount))
            buf.append(sampleBytes)
            let safe = buf.safeUTF8Text()
            if mode == 1 && !sample.contains(" ") {
                return safe == Sanitizer.omittedUnbrokenOutput
            }
            let out = Sanitizer.redactSensitiveInfo(safe)
            return !leaksFragment(of: secret, in: out)
        }
        // Explicitly split a 3-byte UTF-8 character (`额`) and a 4-byte emoji (`🔥`) right across the 16 KB byte cap.
        for splitChar in ["额", "🔥"] {
            let cap = ProcessRunner.defaultMaxStderrBytes
            let buf = BoundedDataBuffer(maxBytes: cap)
            let lead = Data("报错 额度异常 ".utf8)
            buf.append(lead)
            buf.append(Data(repeating: 0x20, count: cap - lead.count - 1))
            buf.append(Data(splitChar.utf8)) // only byte 0 fits before cap; remaining bytes are dropped
            let safe = buf.safeUTF8Text()
            #expect(safe == "报错 额度异常")
            #expect(!safe.contains("\u{FFFD}"))
        }
    }

    @Test("R4-18 / INV-BUNDLE-ID: validatedBundleIdentifier always returns a safe reverse-DNS identifier (ASCII alnum/dot/dash, <=128, no .. or edge dots) and preserves valid ones")
    func validatedBundleIdentifierProperty() {
        let validPieces = ["com", "koolee", "acc-monitor", "v2", "App9"]
        let badPieces = ["..", "/", "\\", " ", "\n", "\u{0}", "中文", "@", ":"]
        forAll(
            PropertyConfig.scaled(1_000),
            generate: { (rng: inout PRNG) -> String? in
                switch rng.int(0...3) {
                case 0: return nil
                case 1: return (0..<rng.int(1...5)).map { _ in rng.pick(validPieces) }.joined(separator: ".")
                case 2: return rng.string(from: validPieces + badPieces + ["."], count: 0...12)
                default: return String(repeating: "a", count: rng.int(120...160))
                }
            }
        ) { (raw: String?) -> Bool in
            let out = Sanitizer.validatedBundleIdentifier(raw)
            guard !out.isEmpty, out.count <= 128, !out.contains(".."), !out.hasPrefix("."), !out.hasSuffix(".") else {
                return false
            }
            let asciiSafe = out.unicodeScalars.allSatisfy { s in
                (0x30...0x39).contains(s.value) || (0x41...0x5A).contains(s.value)
                    || (0x61...0x7A).contains(s.value) || s.value == 0x2E || s.value == 0x2D
            }
            guard asciiSafe else { return false }
            if let raw, !raw.isEmpty, raw.count <= 128, !raw.contains(".."), !raw.hasPrefix("."), !raw.hasSuffix("."),
               raw.unicodeScalars.allSatisfy({
                   (0x30...0x39).contains($0.value) || (0x41...0x5A).contains($0.value)
                       || (0x61...0x7A).contains($0.value) || $0.value == 0x2E || $0.value == 0x2D
               })
            {
                return out == raw
            }
            return true
        }
    }

    @Test("INV-PLAN-BADGE: formatPlanBadge canonicalizes known plans regardless of case/spaces and always returns sanitized <= 24-char text")
    func formatPlanBadgeProperty() {
        let known: [(String, String)] = [
            ("plus", "Plus"), ("pro", "Pro"), ("pro_lite", "Pro Lite"), ("pro_max", "Pro Max"),
            ("max_5x", "Max"), ("max_20x", "Max"), ("ultra", "Ultra"), ("team", "Team"),
            ("business", "Business"), ("enterprise", "Enterprise"), ("free", "Free"), ("go", "Go"), ("edu_pro", "Edu"),
        ]
        forAll(
            PropertyConfig.scaled(800),
            generate: { (rng: inout PRNG) -> (String?, String?) in
                if rng.bool(0.5) {
                    let pair = rng.pick(known)
                    let cased = String(pair.0.map { rng.bool() ? Character($0.uppercased()) : $0 })
                    return ("  \(cased)\n", pair.1)
                }
                return (rng.bool(0.1) ? nil : Gen.adversarialText(&rng, maxPieces: 20), nil)
            }
        ) { (c: (String?, String?)) -> Bool in
            let out = QuotaFormatter.formatPlanBadge(c.0)
            if let expected = c.1 { return out == expected }
            guard let out else { return true }
            return !out.isEmpty && out.count <= 24 && Sanitizer.sanitizeText(out, maxLength: 24) == out
        }
    }
}
