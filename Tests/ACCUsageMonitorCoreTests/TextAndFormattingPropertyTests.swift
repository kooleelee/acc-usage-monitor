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

    @Test("NaN/Inf clamp, BL-010, F-05: percent stays 0…100, used + remaining = 100, full windows never count down, 0.1–0.5% usage keeps its countdown")
    func quotaWindowArithmetic() {
        let reset = Date(timeIntervalSince1970: 1_900_000_000)
        forAll(PropertyConfig.scaled(2_000), generate: { (rng: inout PRNG) in Gen.edgeDouble(&rng) }) { (f: Double) -> Bool in
            let w = QuotaWindow(id: "w", label: "L", shortLabel: "S", remainingFraction: f, resetState: .scheduled(reset))
            guard w.remainingFraction.isFinite, (0...1).contains(w.remainingFraction) else { return false }
            guard (0...100).contains(w.remainingPercent), w.usedPercent + w.remainingPercent == 100 else { return false }
            let full = w.remainingFraction >= QuotaWindow.fullQuotaThreshold
            return full ? w.resetState == .untouched : w.resetState == .scheduled(reset)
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

    @Test("BL-001 / INV-5H: without a known duration only a label meaning exactly 5 hours is the 5-hour window (15h, 2.5h, 25小时 are not)")
    func fiveHourLabelMatching() {
        forAll(
            PropertyConfig.scaled(800),
            generate: { (rng: inout PRNG) -> (String, Bool) in
                let hours = rng.pick(["5", "15", "25", "2.5", "0.5", "50", "1.5", "45", "35"])
                let unit = rng.pick(["h", "H", "小时", "hr"])
                let prefix = rng.pick(["", "Gemini ", "额度 ", "每"])
                let suffix = rng.pick(["", "额度", " window", " 额度"])
                return (prefix + hours + unit + suffix, hours == "5")
            }
        ) { (pair: (String, Bool)) -> Bool in
            let w = QuotaWindow(id: "w", label: pair.0, shortLabel: "x", remainingFraction: 0.5, resetState: .unknown)
            return w.isFiveHourWindow == pair.1
        }
    }

    // MARK: Countdown & relative-time formatting

    @Test("BL-019 (proof): compact countdown never shows a sooner recovery and over-reports by under one unit — every second up to 8 days")
    func compactCountdownProof() {
        proveForAll(1...(8 * 86_400)) { (d: Int) -> Bool in
            guard let text = QuotaFormatter.formatCompactCountdown(for: .scheduled(fixedNow.addingTimeInterval(Double(d))), now: fixedNow),
                  let shown = countdownSeconds(text)
            else { return false }
            let unit = text.hasSuffix("d") ? 86_400 : text.hasSuffix("h") ? 3_600 : 60
            return shown >= d && shown - d < unit
        }
    }

    @Test("BL-019 / INV-CEIL: the compact countdown never under-reports for fractional seconds either")
    func compactCountdownRealSeconds() {
        forAll(
            PropertyConfig.scaled(2_000),
            generate: { (rng: inout PRNG) -> Double in
                // Land just past whole minutes / hours / days, where truncation used to lose the fraction.
                let base = Double(rng.pick([60, 120, 3_600, 7_200, 86_400, 172_800]) * rng.int(1...3))
                return rng.bool(0.7) ? base + rng.double(0.001...0.999) : rng.double(0.5...(8 * 86_400))
            }
        ) { (d: Double) -> Bool in
            guard let text = QuotaFormatter.formatCompactCountdown(for: .scheduled(fixedNow.addingTimeInterval(d)), now: fixedNow),
                  let shown = countdownSeconds(text)
            else { return false }
            return Double(shown) >= d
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

    @Test("BL-019 / QUAL-B19-04 (proof): stale greys every cell; only a 5-hour cell is dimmed, only by the main weekly window, only when it is not urgent itself — all 101×101 percent pairs × 3 group shapes")
    func cellStyleProof() {
        func window(_ id: String, _ pct: Int, fiveHour: Bool) -> QuotaWindow {
            QuotaWindow(
                id: id, label: fiveHour ? "5小时额度" : "每周额度", shortLabel: fiveHour ? "5小时" : "每周",
                remainingFraction: Double(pct) / 100, resetState: .unknown, windowMinutes: fiveHour ? 300 : 10_080
            )
        }
        let fiveHours = (0...100).map { window("5h", $0, fiveHour: true) }
        let weeklies = (0...100).map { window("7d", $0, fiveHour: false) }
        let sonnet = QuotaWindow(id: "s", label: "Sonnet 每周", shortLabel: "Sonnet", remainingFraction: 0, resetState: .unknown, windowMinutes: 10_080)

        func cases(_ shapes: [Int]) -> [(Int, Int, Int)] {
            var out: [(Int, Int, Int)] = []
            for a in 0...100 { for b in 0...100 { for shape in shapes { out.append((a, b, shape)) } } }
            return out
        }
        let holds = { (c: (Int, Int, Int)) -> Bool in
            let (a, b, shape) = c
            let fh = fiveHours[a]
            let wk = weeklies[b]
            // Shape 0: 5h + weekly. Shape 1: 5h + weekly + used-up Sonnet week. Shape 2: 5h + used-up Sonnet week only.
            let windows: [QuotaWindow] = shape == 0 ? [fh, wk] : shape == 1 ? [fh, wk, sonnet] : [fh, sonnet]
            let group = QuotaGroup(id: "g", title: "G", windows: windows)
            for w in windows where group.cellStyle(for: w, isStale: true) != .stale { return false }
            // Documented rule (BL-019): per-model weeks (Sonnet / Opus) never dim the 5-hour cell, even when the
            // all-models week is missing from the output.
            let main: QuotaWindow? = shape == 2 ? nil : wk
            let expectCapped = fh.tier < .critical && (main?.tier ?? .normal) >= .critical
            let fhStyle = group.cellStyle(for: fh, isStale: false)
            guard fhStyle == (expectCapped ? .capped : .tier(fh.tier)) else { return false }
            // Weekly-type windows are never dimmed by anything.
            for w in windows where !w.isFiveHourWindow && group.cellStyle(for: w, isStale: false) != .tier(w.tier) { return false }
            return true
        }
        proveForAll(cases([0, 1]), holds)
        // Known counterexample, deferred as B19-SLOT: when the all-models week is missing from the output, the
        // first other window (here Sonnet's week) is taken as the main week and dims the 5-hour cell. Fixing it
        // means choosing columns by meaning in one shared place (widget, mini card, menu bar) — a layout change.
        withKnownIssue("B19-SLOT：缺少「全部模型」每周额度时，Sonnet 每周额度被当成主每周额度") {
            proveForAll(cases([2]), holds)
        }
    }

    // MARK: Error classification (R2-22, network/timeout classes, C-07, SEC-B19-03, RR-SEC-01)

    private static let authKeywords = [
        "unauthenticated", "not authenticated", "Unauthorized", "not logged in", "login required", "invalid_grant",
        "sign in", "run /login", "token revoked", "reached its time limit", "HTTP/1.1 401", "status code: 401",
        "401 Unauthorized", "auth session expired", "login expired",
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
        .init(name: "Go bracketed header", minLength: 6) { "map[Authorization:[Bearer \($0)]]" },
        .init(name: "JSON Authorization", minLength: 6) { #""Authorization": "Bearer \#($0)""# },
        .init(name: "bare bearer", minLength: 8) { "bearer \($0)" },
        .init(name: "Cookie", minLength: 6) { "Cookie: session=\($0)" },
        .init(name: "JSON set-cookie", minLength: 6) { #""set-cookie": "sid=\#($0)""# },
        .init(name: "x-api-key header", minLength: 6) { "x-api-key: \($0)" },
        .init(name: "query parameter", minLength: 6) { "https://example.com/v1?key=\($0)&x=1" },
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
            "error", "失败", "timeout", "status: 503", "token: expired", "secret: short", "input_token: 123456789012",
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

    @Test("RR-SEC-01: login keywords hidden inside a secret value still classify as login, and the value never reaches the diagnostics")
    func classifyBeforeRedacting() {
        forAll(
            PropertyConfig.scaled(600),
            generate: { (rng: inout PRNG) -> (String, String, String) in
                let keyword = rng.pick(["invalid_grant", "token revoked", "unauthenticated"])
                let key = rng.pick(["refresh_token", "access_token", "token", "api_key"])
                return (keyword, key, Gen.secret(&rng, length: 12...30))
            }
        ) { (c: (String, String, String)) -> Bool in
            let raw = #"{"error":"\#(c.0)","\#(c.1)":"\#(c.0)_\#(c.2)"}"#
            let error = ProviderError.classifyFailure(provider: .claudeCode, rawDetail: raw)
            return error.kind == .authRequired && !leaksFragment(of: c.2, in: error.diagnosticDetail ?? "")
        }
    }
}
