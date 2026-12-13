import AppKit
import SwiftUI
import ACCUsageMonitorCore

// MARK: - BL-019: High-Recognition Provider Marks
//
// 菜单栏横条与极简卡片没有文字，只能靠图标认服务，所以三家图标按「轮廓一眼可分」设计：
// Codex 是 OpenAI 式的旋转花结（圆环交织）、Claude 是放射星芒（尖刺）、Antigravity 是 Gemini 四角星（四个尖角）。
// 全部是本地矢量路径，不含任何外部图片资源；小于 20pt 时自动加粗线条、减少光线，保证菜单栏尺寸下不糊。

/// Codex：六个圆角环绕中心旋转交织的花结。
struct CodexKnotShape: Shape {
    func path(in rect: CGRect) -> Path {
        let r = min(rect.width, rect.height) / 2
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let isSmall = r * 2 < 20
        let line = (isSmall ? 0.135 : 0.12) * r
        let loop = CGRect(x: -0.23 * r, y: -0.44 * r, width: 0.46 * r, height: 0.88 * r)
        let base = Path(roundedRect: loop, cornerRadius: 0.23 * r, style: .continuous)
            .applying(CGAffineTransform(translationX: 0.20 * r, y: -0.38 * r))
            .strokedPath(StrokeStyle(lineWidth: line, lineCap: .round, lineJoin: .round))
        var path = Path()
        for k in 0..<6 {
            let turn = CGAffineTransform(rotationAngle: CGFloat(k) * .pi / 3)
                .concatenating(CGAffineTransform(translationX: center.x, y: center.y))
            path.addPath(base, transform: turn)
        }
        return path
    }
}

/// Claude：长短不一的放射光线汇于中心。
struct ClaudeSparkShape: Shape {
    private static let lengths: [CGFloat] = [1.0, 0.78, 0.95, 0.72, 0.99, 0.84, 0.90, 0.74, 1.0, 0.80, 0.93, 0.76]
    private static let jitterDegrees: [Double] = [0, 4, -3, 5, -2, 3, -4, 2, 0, -3, 4, -2]

    func path(in rect: CGRect) -> Path {
        let r = min(rect.width, rect.height) / 2
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let isSmall = r * 2 < 20
        let rays = isSmall ? 10 : 12
        let width = (isSmall ? 0.23 : 0.21) * r
        var path = Path()
        for i in 0..<rays {
            let degrees = Double(i) * 360.0 / Double(rays) + Self.jitterDegrees[i % 12] - 90
            let a = degrees * .pi / 180
            let dir = CGPoint(x: cos(a), y: sin(a))
            let normal = CGPoint(x: -sin(a), y: cos(a))
            let length = Self.lengths[i % 12] * r
            let tip = CGPoint(x: center.x + dir.x * (length - width / 2), y: center.y + dir.y * (length - width / 2))
            let root = width * 0.34
            var ray = Path()
            ray.move(to: CGPoint(x: center.x + normal.x * root, y: center.y + normal.y * root))
            ray.addLine(to: CGPoint(x: tip.x + normal.x * width / 2, y: tip.y + normal.y * width / 2))
            ray.addArc(
                center: tip,
                radius: width / 2,
                startAngle: .radians(a + .pi / 2),
                endAngle: .radians(a - .pi / 2),
                clockwise: true
            )
            ray.addLine(to: CGPoint(x: center.x - normal.x * root, y: center.y - normal.y * root))
            ray.closeSubpath()
            path.addPath(ray)
        }
        return path
    }
}

/// Antigravity（Gemini 额度）：内凹四角星。
struct GeminiStarShape: Shape {
    func path(in rect: CGRect) -> Path {
        let r = min(rect.width, rect.height) / 2
        let c = CGPoint(x: rect.midX, y: rect.midY)
        let k = 0.04 * r
        var path = Path()
        path.move(to: CGPoint(x: c.x, y: c.y - r))
        path.addQuadCurve(to: CGPoint(x: c.x + r, y: c.y), control: CGPoint(x: c.x + k, y: c.y - k))
        path.addQuadCurve(to: CGPoint(x: c.x, y: c.y + r), control: CGPoint(x: c.x + k, y: c.y + k))
        path.addQuadCurve(to: CGPoint(x: c.x - r, y: c.y), control: CGPoint(x: c.x - k, y: c.y + k))
        path.addQuadCurve(to: CGPoint(x: c.x, y: c.y - r), control: CGPoint(x: c.x - k, y: c.y - k))
        path.closeSubpath()
        return path
    }
}

enum ProviderMarkGeometry {
    static func path(for provider: ProviderID, in rect: CGRect) -> Path {
        switch provider {
        case .codex: return CodexKnotShape().path(in: rect)
        case .claudeCode: return ClaudeSparkShape().path(in: rect)
        case .antigravity: return GeminiStarShape().path(in: rect)
        }
    }
}

/// 卡片里的彩色服务图标：Codex 跟随文字主色（OpenAI 黑白），Claude 陶土橙，Gemini 蓝紫渐变。
struct ProviderMark: View {
    let provider: ProviderID
    let size: CGFloat

    var body: some View {
        Group {
            switch provider {
            case .codex:
                CodexKnotShape().fill(Color.primary.opacity(0.92))
            case .claudeCode:
                ClaudeSparkShape().fill(Color(hex: 0xD97757))
            case .antigravity:
                GeminiStarShape().fill(
                    LinearGradient(
                        colors: [Color(hex: 0x4F8DF7), Color(hex: 0x9B6CF0)],
                        startPoint: .bottomLeading,
                        endPoint: .topTrailing
                    )
                )
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

// MARK: - BL-021 App Mark

/// 应用标志的菜单栏单色模板版：与应用图标同款的三道同心弧（底部开口、弧长依次变短）+ 中心星光。
/// 菜单栏在「隐藏菜单栏额度」或未选服务时显示它；模板图会随菜单栏深浅自动变色。
enum AppMark {
    static let menuBarImage: NSImage = {
        let side: CGFloat = 16
        // `@Sendable`: AppKit may draw the image off the main thread (see `MenuBarStripRenderer.icon`).
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { @Sendable rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            draw(in: rect, context: ctx)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "ACC 用量监测"
        return image
    }()

    /// 以 16pt 画布为基准的几何（坐标原点在左下）。
    static func draw(in rect: CGRect, context ctx: CGContext) {
        let k = rect.width / 16
        let center = CGPoint(x: rect.midX, y: rect.minY + 6.1 * k)
        let start: CGFloat = 210 * .pi / 180
        let sweep: CGFloat = 240 * .pi / 180
        ctx.setStrokeColor(NSColor.black.cgColor)
        ctx.setFillColor(NSColor.black.cgColor)
        ctx.setLineWidth(1.4 * k)
        ctx.setLineCap(.round)
        for (radius, fraction) in [(7.0, 0.86), (4.8, 0.68), (2.6, 0.50)] as [(CGFloat, CGFloat)] {
            ctx.addArc(center: center, radius: radius * k, startAngle: start, endAngle: start - sweep * fraction, clockwise: true)
            ctx.strokePath()
        }
        let r = 1.25 * k, q = r * 0.12
        ctx.move(to: CGPoint(x: center.x, y: center.y + r))
        ctx.addQuadCurve(to: CGPoint(x: center.x + r, y: center.y), control: CGPoint(x: center.x + q, y: center.y + q))
        ctx.addQuadCurve(to: CGPoint(x: center.x, y: center.y - r), control: CGPoint(x: center.x + q, y: center.y - q))
        ctx.addQuadCurve(to: CGPoint(x: center.x - r, y: center.y), control: CGPoint(x: center.x - q, y: center.y - q))
        ctx.addQuadCurve(to: CGPoint(x: center.x, y: center.y + r), control: CGPoint(x: center.x - q, y: center.y + q))
        ctx.fillPath()
    }
}

// MARK: - Menu Bar Strip Rendering

/// 菜单栏横条：`图标 5小时/每周`，数字按五档变色。颜色全部是动态色，菜单栏深浅变化时绘制时自动取对应值。
@MainActor
enum MenuBarStripRenderer {
    static let font = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .medium)
    static let boldFont = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .bold)
    private static let iconSide: CGFloat = 13

    static let amber = NSColor(name: "ACCUsageMonitor.menuBarAmber") { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0.99, green: 0.83, blue: 0.30, alpha: 1)
            : NSColor(srgbRed: 0.71, green: 0.33, blue: 0.04, alpha: 1)
    }

    static let red = NSColor(name: "ACCUsageMonitor.menuBarRed") { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 1.0, green: 0.50, blue: 0.48, alpha: 1)
            : NSColor(srgbRed: 0.86, green: 0.15, blue: 0.15, alpha: 1)
    }

    private static var iconCache: [ProviderID: NSImage] = [:]
    private static let hourglassGlyph: NSImage? = NSImage(systemSymbolName: "hourglass", accessibilityDescription: "已用完")?
        .withSymbolConfiguration(.init(pointSize: 9.5, weight: .bold).applying(.init(paletteColors: [red])))

    /// 单色服务图标。绘制时才取 `labelColor`（不缓存位图），菜单栏深浅切换后自动跟随。
    static func icon(for provider: ProviderID) -> NSImage {
        if let cached = iconCache[provider] { return cached }
        let side = iconSide
        // `@Sendable` keeps the handler out of this enum's MainActor isolation: AppKit may call it on whatever thread
        // the image is drawn on (NSImage.h), and an inferred-MainActor closure would trap there (ARCH-B19-03).
        // It only touches value types, the nonisolated geometry and `NSColor.labelColor`.
        let image = NSImage(size: NSSize(width: side, height: side), flipped: true) { @Sendable rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.addPath(ProviderMarkGeometry.path(for: provider, in: rect.insetBy(dx: 0.25, dy: 0.25)).cgPath)
            ctx.setFillColor(NSColor.labelColor.cgColor)
            ctx.fillPath()
            return true
        }
        image.cacheMode = .never
        image.accessibilityDescription = provider.displayName
        iconCache[provider] = image
        return image
    }

    static func attributedString(for items: [MenuBarStripItem]) -> NSAttributedString {
        let out = NSMutableAttributedString()
        for (index, item) in items.enumerated() {
            if index > 0 { out.append(gap(9)) }
            out.append(iconAttachment(for: item.provider))
            out.append(gap(3.5))
            switch item.content {
            case let .quotas(fiveHour, weekly):
                out.append(text(for: fiveHour))
                out.append(NSAttributedString(string: "/", attributes: [
                    .font: font,
                    .foregroundColor: NSColor.tertiaryLabelColor,
                    .kern: 0.5,
                ]))
                out.append(text(for: weekly))
            case .failed:
                out.append(NSAttributedString(string: "!", attributes: [.font: boldFont, .foregroundColor: amber]))
            case .loading:
                out.append(NSAttributedString(string: "…", attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor]))
            case .unavailable:
                out.append(NSAttributedString(string: "--", attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor]))
            }
        }
        return out
    }

    private static func text(for cell: MenuBarStripItem.Cell?) -> NSAttributedString {
        guard let cell else {
            return NSAttributedString(string: "–", attributes: [.font: font, .foregroundColor: NSColor.tertiaryLabelColor])
        }
        switch cell {
        case let .percent(value, style):
            let (color, isBold): (NSColor, Bool) = {
                switch style {
                case .stale: return (.tertiaryLabelColor, false)
                case let .tier(tier):
                    switch tier {
                    case .normal: return (.labelColor, false)
                    case .notice: return (amber, false)
                    case .low: return (amber, true)
                    case .critical, .exhausted: return (red, true)
                    }
                }
            }()
            return NSAttributedString(string: "\(value)", attributes: [.font: isBold ? boldFont : font, .foregroundColor: color])
        case let .recovering(countdown):
            let result = NSMutableAttributedString()
            if let glyph = hourglassGlyph {
                let attachment = NSTextAttachment()
                attachment.image = glyph
                attachment.bounds = CGRect(x: 0, y: -1, width: glyph.size.width, height: glyph.size.height)
                result.append(NSAttributedString(attachment: attachment))
            }
            result.append(NSAttributedString(string: countdown ?? "0", attributes: [.font: boldFont, .foregroundColor: red]))
            return result
        }
    }

    private static func iconAttachment(for provider: ProviderID) -> NSAttributedString {
        let attachment = NSTextAttachment()
        attachment.image = icon(for: provider)
        attachment.bounds = CGRect(x: 0, y: (font.capHeight - iconSide) / 2, width: iconSide, height: iconSide)
        return NSAttributedString(attachment: attachment)
    }

    private static func gap(_ width: CGFloat) -> NSAttributedString {
        NSAttributedString(string: " ", attributes: [.font: font, .kern: max(0, width - 3.5)])
    }
}
