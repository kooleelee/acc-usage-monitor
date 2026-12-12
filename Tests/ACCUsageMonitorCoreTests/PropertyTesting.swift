import Foundation
import Testing
@testable import ACCUsageMonitorCore

// MARK: - BL-020: Minimal property-testing toolkit (no third-party packages)
//
// `forAll` runs a property on many generated inputs from a fixed seed, so every run is reproducible. On the first
// failing input it shrinks the input greedily and records ONE issue with the smallest counterexample it found and the
// seed that produced it. `proveForAll` checks every element of a finite domain: when the property only depends on
// that domain, passing it is a proof by exhaustion, not a sample.
//
// Environment knobs for deeper local runs (defaults keep the whole suite fast):
//   PROPERTY_ITERATIONS=20000   more generated cases per property
//   PROPERTY_SEED=12345         a different deterministic stream

/// SplitMix64: tiny, fast, and fully deterministic for a given seed.
struct PRNG: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func int(_ range: ClosedRange<Int>) -> Int {
        Int.random(in: range, using: &self)
    }

    mutating func double(_ range: ClosedRange<Double>) -> Double {
        Double.random(in: range, using: &self)
    }

    mutating func bool(_ probability: Double = 0.5) -> Bool {
        double(0...1) < probability
    }

    mutating func pick<T>(_ items: [T]) -> T {
        items[int(0...(items.count - 1))]
    }

    /// Concatenates `count` random pieces; pieces may be multi-character tokens (escape sequences, emoji, keywords).
    mutating func string(from pieces: [String], count: ClosedRange<Int>) -> String {
        let n = int(count)
        var out = ""
        for _ in 0..<n {
            out += pick(pieces)
        }
        return out
    }

    mutating func subset<T>(_ items: [T], probability: Double = 0.5) -> [T] {
        items.filter { _ in bool(probability) }
    }
}

enum PropertyConfig {
    static let iterations: Int = {
        if let raw = ProcessInfo.processInfo.environment["PROPERTY_ITERATIONS"], let n = Int(raw), n > 0 { return n }
        return 400
    }()

    static let seed: UInt64 = {
        if let raw = ProcessInfo.processInfo.environment["PROPERTY_SEED"], let n = UInt64(raw) { return n }
        return 0xB1_020
    }()

    /// Scales a per-property default by the environment knob, keeping cheap properties proportionally deeper.
    static func scaled(_ base: Int) -> Int {
        max(1, base * iterations / 400)
    }
}

/// Runs `holds` on generated inputs. Fails with the smallest counterexample found by `shrink`.
func forAll<Input>(
    _ iterations: Int = PropertyConfig.iterations,
    seed: UInt64 = PropertyConfig.seed,
    generate: (inout PRNG) -> Input,
    shrink: (Input) -> [Input] = { _ in [] },
    sourceLocation: SourceLocation = #_sourceLocation,
    _ holds: (Input) throws -> Bool
) {
    func passes(_ input: Input) -> Bool {
        (try? holds(input)) ?? false
    }
    for index in 0..<iterations {
        var rng = PRNG(seed: seed &+ UInt64(index) &* 0x2545_F491_4F6C_DD1D)
        let input = generate(&rng)
        guard !passes(input) else { continue }

        var smallest = input
        var steps = 0
        var improved = true
        while improved && steps < 2_000 {
            improved = false
            for candidate in shrink(smallest) {
                steps += 1
                if !passes(candidate) {
                    smallest = candidate
                    improved = true
                    break
                }
                if steps >= 2_000 { break }
            }
        }
        var detail = ""
        do {
            _ = try holds(smallest)
        } catch {
            detail = "（抛出错误：\(error)）"
        }
        Issue.record(
            "反例（第 \(index) 个随机输入，种子 \(seed)，已缩小 \(steps) 步）：\(String(reflecting: smallest))\(detail)",
            sourceLocation: sourceLocation
        )
        return
    }
}

/// Checks the property on EVERY element of a finite domain and reports how many cases were proved.
@discardableResult
func proveForAll<Domain: Sequence>(
    _ domain: Domain,
    sourceLocation: SourceLocation = #_sourceLocation,
    _ holds: (Domain.Element) throws -> Bool
) -> Int {
    var checked = 0
    for element in domain {
        checked += 1
        if !((try? holds(element)) ?? false) {
            Issue.record("反例（穷举第 \(checked) 个）：\(String(reflecting: element))", sourceLocation: sourceLocation)
            return checked
        }
    }
    return checked
}

// MARK: - Shrinkers

enum Shrink {
    /// Removes chunks (halves, quarters, … single characters) so failing strings collapse to the essential part.
    static func string(_ s: String) -> [String] {
        let chars = Array(s)
        guard !chars.isEmpty else { return [] }
        var out: [String] = []
        var chunk = chars.count / 2
        while chunk >= 1 {
            var start = 0
            while start < chars.count {
                var copy = chars
                copy.removeSubrange(start..<min(start + chunk, chars.count))
                out.append(String(copy))
                start += chunk
            }
            chunk /= 2
        }
        return out
    }

    static func array<T>(_ items: [T]) -> [[T]] {
        guard !items.isEmpty else { return [] }
        var out: [[T]] = []
        var chunk = items.count / 2
        while chunk >= 1 {
            var start = 0
            while start < items.count {
                var copy = items
                copy.removeSubrange(start..<min(start + chunk, items.count))
                out.append(copy)
                start += chunk
            }
            chunk /= 2
        }
        return out
    }

    static func int(_ n: Int) -> [Int] {
        guard n != 0 else { return [] }
        var out = [0, n / 2]
        if n > 0 { out.append(n - 1) } else { out.append(n + 1) }
        return out.filter { $0 != n }
    }
}

// MARK: - Shared generators

enum Gen {
    /// Pieces that historically broke text handling: controls, C1, ANSI/OSC sequences, BiDi overrides, line/paragraph
    /// separators, combining marks, ZWJ, prepend marks, emoji and flags, CJK, CRLF.
    static let adversarialTextPieces: [String] = [
        "a", "Z", "7", " ", "  ", "\t", "\n", "\r\n", "\r", "\u{2028}", "\u{2029}", "\u{0}", "\u{7}", "\u{1F}", "\u{7F}",
        "\u{85}", "\u{9B}", "\u{1B}", "\u{1B}[31m", "\u{1B}[0m", "\u{1B}]0;title\u{7}", "\u{202E}", "\u{2066}", "\u{200E}",
        "\u{061C}", "\u{301}", "\u{200D}", "\u{FE0F}", "\u{0600}", "👨‍👩‍👧", "🇨", "🇳", "额", "度", "é", "e\u{301}",
        "\u{1100}", "\u{1161}", "%", ":", "\"", "'", "\\", "{", "}",
    ]

    static func adversarialText(_ rng: inout PRNG, maxPieces: Int = 24) -> String {
        rng.string(from: adversarialTextPieces, count: 0...maxPieces)
    }

    /// Doubles that tend to break arithmetic: specials, boundaries, ulps around thresholds, huge and tiny values.
    static func edgeDouble(_ rng: inout PRNG) -> Double {
        let specials: [Double] = [
            .nan, .infinity, -.infinity, 0, -0.0, 1, -1, 0.999, 0.9989999999, 0.999.nextUp, 0.999.nextDown,
            0.995, 0.005, 0.0049999, 0.5, 0.5.nextDown, 0.3, 0.3.nextDown, 0.1, 0.1.nextDown, 0.095, 0.105,
            .leastNonzeroMagnitude, .greatestFiniteMagnitude, -.greatestFiniteMagnitude, 1e-300, 1e300,
        ]
        switch rng.int(0...3) {
        case 0: return rng.pick(specials)
        case 1: return rng.double(-2...3)
        case 2: return Double(rng.int(0...10_000)) / 10_000
        default: return rng.double(0...1)
        }
    }

    /// Lowercase letters and digits only, so a secret's fragments can never appear in `[REDACTED…]` markers.
    static func secret(_ rng: inout PRNG, length: ClosedRange<Int>) -> String {
        let alphabet = Array("abcdefghijkmnpqrstuvwxyz23456789")
        let n = rng.int(length)
        var s = ""
        for _ in 0..<n {
            s.append(rng.pick(alphabet))
        }
        // Start with a letter so number-only exclusions (e.g. `input_token: 123…`) never apply.
        return "q" + s
    }

    /// Harmless filler that contains no key names, no `@`, no slashes and no ASCII letters.
    static func noise(_ rng: inout PRNG, maxPieces: Int = 12) -> String {
        rng.string(from: ["额", "度", "刷新", "失败", "，", "。", "（", "）", " ", "  ", "：", "1", "42", "\n"], count: 0...maxPieces)
    }
}

/// True when any `length`-character run of `secret` appears in `text`.
func leaksFragment(of secret: String, in text: String, length: Int = 6) -> Bool {
    let chars = Array(secret)
    guard chars.count >= length else { return text.contains(secret) }
    for start in 0...(chars.count - length) where text.contains(String(chars[start..<(start + length)])) {
        return true
    }
    return false
}

// MARK: - Test-only views of the store (BL-020: the app itself reads the strip cells)

extension ProviderSnapshot {
    /// The first 5-hour window's remaining percent, in group order.
    var fiveHourRemainingPercent: Int? {
        groups.lazy.flatMap(\.windows).first(where: \.isFiveHourWindow)?.remainingPercent
    }
}

extension UsageStore {
    /// The menu bar strip's 5-hour cells as one line, e.g. `Codex 45% · Claude ! · Agy 90%!` (`!` after a number:
    /// stale data; alone: failed with no data; `--`: no 5-hour window; `…`: loading), or `未选择服务` with nothing selected.
    @MainActor var stripFiveHourText: String {
        let items = menuBarStripItems
        guard !items.isEmpty else { return UsageStore.noServiceSelectedText }
        return items.map { item -> String in
            let prefix = item.provider.menuBarPrefix
            switch item.content {
            case .failed: return "\(prefix) !"
            case .loading: return "\(prefix) …"
            case .unavailable, .quotas(fiveHour: nil, _): return "\(prefix) --"
            case let .quotas(fiveHour: .percent(value, style)?, _): return "\(prefix) \(value)%" + (style == .stale ? "!" : "")
            case .quotas(fiveHour: .recovering?, _): return "\(prefix) 0%"
            }
        }.joined(separator: " · ")
    }
}
