import AppKit
import SwiftUI
import ACCUsageMonitorCore

// 说明书截图（BL-028）：与应用同一份视图代码，演示数据 + 固定时钟，深浅两种外观各出一张。
// 由 scripts/render_screenshots.sh 编译运行；用法：render <out-light.png> <out-dark.png> <bg-light.png> <bg-dark.png>
// 后两张图只用来取背景色（左上角像素），通常就是上一版截图本身。
struct DemoProvider: UsageProvider { let id: ProviderID; func fetch() async throws -> ProviderSnapshot { throw CancellationError() } }
struct DemoCache: UsageCacheStoring {
    let data: CachedUsageData
    func load() -> CachedUsageData? { data }
    func saveAsync(_ payload: CachedUsageData) {}
    func saveSynchronously(_ payload: CachedUsageData) {}
}

let now = Date(timeIntervalSinceReferenceDate: 819_000_000)
func at(_ d: Int, _ h: Int, _ m: Int) -> QuotaResetState { .scheduled(now.addingTimeInterval(TimeInterval(d * 86400 + h * 3600 + m * 60 + 30))) }
func w(_ id: String, _ five: Bool, _ frac: Double, _ reset: QuotaResetState) -> QuotaWindow {
    QuotaWindow(id: id, label: five ? "5小时额度" : "每周额度", shortLabel: five ? "5小时" : "每周",
                remainingFraction: frac, resetState: reset, windowMinutes: five ? 300 : 10080)
}
let fetched = now.addingTimeInterval(-120)
let snaps: [ProviderID: ProviderSnapshot] = [
    .codex: ProviderSnapshot(providerID: .codex, badges: [ProviderBadge(id: "codex-plan", text: "Plus")],
        groups: [QuotaGroup(id: "codex-codex", title: "Codex 主额度", shortTitle: "Codex", windows: [w("codex-primary", true, 0.82, at(0, 3, 11)), w("codex-secondary", false, 0.24, at(2, 4, 0))])], fetchedAt: fetched),
    .claudeCode: ProviderSnapshot(providerID: .claudeCode, badges: [ProviderBadge(id: "claude-plan", text: "Max")],
        groups: [QuotaGroup(id: "claude-primary", title: "Claude Code 主额度", shortTitle: "Claude", windows: [w("claude-5h", true, 0, at(0, 1, 35)), w("claude-7d", false, 0.61, at(4, 0, 0))])], fetchedAt: fetched),
    .antigravity: ProviderSnapshot(providerID: .antigravity,
        groups: [QuotaGroup(id: "agy-gemini", title: "Gemini 模型", shortTitle: "Gemini", windows: [w("gemini-5h", true, 1.0, .untouched), w("gemini-weekly", false, 0.46, at(5, 9, 0))])], fetchedAt: fetched),
]

@MainActor func makeStore(style: WidgetCardStyle, dir: URL) -> UsageStore {
    let defaults = UserDefaults(suiteName: dir.appendingPathComponent("prefs-\(style.rawValue)").path)!
    let prefs = AppPreferences(defaults: defaults, defaultEnabledProviders: { Set(ProviderID.allCases) })
    prefs.enabledProviders = Set(ProviderID.allCases)
    prefs.cardStyle = style
    return UsageStore(providers: ProviderID.allCases.map { DemoProvider(id: $0) }, preferences: prefs,
                      cacheStore: DemoCache(data: CachedUsageData(snapshots: snaps, savedAt: now)),
                      clock: { now }, isProviderInstalled: { _ in true }, autoStartTimers: false)
}

@MainActor func hosting(_ store: UsageStore) -> NSHostingView<WidgetView> {
    let v = NSHostingView(rootView: WidgetView(store: store, uiState: WidgetUIState(), onRefreshAll: {}, onRefreshProvider: { _ in },
        onSetAllProvidersEnabled: { _ in }, onMenuAction: { _ in }, onCopyLoginCommand: { _, _ in }, onSignIn: { _ in }, onTriggerCountdown: { _ in }, onContentSizeChanged: { _ in }))
    v.setFrameSize(v.fittingSize)
    return v
}

final class Flipped: NSView { override var isFlipped: Bool { true } }
final class StripView: NSView {
    let text: NSAttributedString
    init(text: NSAttributedString, frame: NSRect) { self.text = text; super.init(frame: frame) }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        (dark ? NSColor(white: 0.10, alpha: 0.85) : NSColor(white: 1.0, alpha: 0.55)).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7).fill()
        let size = text.size()
        text.draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2))
    }
}

func pixel(_ path: String) -> CGColor {
    let rep = NSBitmapImageRep(data: try! Data(contentsOf: URL(fileURLWithPath: path)))!
    var px = [Int](repeating: 0, count: 4)
    rep.getPixel(&px, atX: 6, y: 6)
    return CGColor(srgbRed: CGFloat(px[0]) / 255, green: CGFloat(px[1]) / 255, blue: CGFloat(px[2]) / 255, alpha: 1)
}

@MainActor func render(dark: Bool, out: String, oldPath: String, dir: URL) {
    let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)!
    let miniStore = makeStore(style: .mini, dir: dir)
    var strip = NSAttributedString()
    appearance.performAsCurrentDrawingAppearance { strip = MenuBarStripRenderer.attributedString(for: miniStore.menuBarStripItems) }
    let stripWidth = (strip.size().width + 20).rounded(.up)
    // Standard card 24…392, then a 24pt gap, the right column as wide as the strip, and a 24pt margin.
    let canvasSize = NSSize(width: 416 + stripWidth + 24, height: 255)
    let rightCenter = 416 + stripWidth / 2
    let window = NSWindow(contentRect: NSRect(origin: .zero, size: canvasSize), styleMask: .borderless, backing: .buffered, defer: false)
    window.appearance = appearance
    let root = Flipped(frame: NSRect(origin: .zero, size: canvasSize))
    root.wantsLayer = true
    root.layer?.backgroundColor = pixel(oldPath)
    window.contentView = root

    let standard = hosting(makeStore(style: .standard, dir: dir))
    standard.setFrameOrigin(NSPoint(x: 24, y: 24))
    root.addSubview(standard)

    let mini = hosting(miniStore)
    mini.setFrameOrigin(NSPoint(x: (rightCenter - mini.frame.width / 2).rounded(), y: 56))
    root.addSubview(mini)

    let stripView = StripView(text: strip, frame: NSRect(x: 416, y: mini.frame.maxY + 14, width: stripWidth, height: 24))
    root.addSubview(stripView)

    root.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date().addingTimeInterval(0.5))
    let rep0 = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(canvasSize.width * 2), pixelsHigh: Int(canvasSize.height * 2),
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let rep = rep0.retagging(with: .sRGB)!
    rep.size = canvasSize
    root.cacheDisplay(in: root.bounds, to: rep)
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
    print("wrote \(out) canvas=\(canvasSize) mini=\(mini.frame.size) strip=\(stripWidth)")
}

let args = CommandLine.arguments
let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
let dir = FileManager.default.temporaryDirectory.appendingPathComponent("acc-render-\(UUID().uuidString)", isDirectory: true)
try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
MainActor.assumeIsolated {
    render(dark: false, out: args[1], oldPath: args[3], dir: dir)
    render(dark: true, out: args[2], oldPath: args[4], dir: dir)
}
try? FileManager.default.removeItem(at: dir)
