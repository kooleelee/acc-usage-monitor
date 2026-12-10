import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

// BL-021「ACC 用量监测」应用图标：深夜蓝圆角方形 + 三道同心弧形仪表 + 中心星光。
// 外圈陶土橙 / 中圈珍珠白 / 内圈蓝紫渐变，分别呼应 Claude、Codex、Gemini 的配色（只用颜色，不放任何商标）；
// 弧长不一表示「剩余额度」。按苹果标准图标网格绘制（1024 画布中 824 的连续圆角方形 + 投影），
// 新版 macOS 不会把它装进灰色底框。

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: swift make_icon.swift <output_icns_path> [--png <output_png_path> <pixels>]\n", stderr)
    exit(1)
}

let outputICNS = URL(fileURLWithPath: CommandLine.arguments[1])
let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(
        srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
        green: CGFloat((hex >> 8) & 0xFF) / 255,
        blue: CGFloat(hex & 0xFF) / 255,
        alpha: alpha
    )
}

func gradient(_ colors: [CGColor], _ locations: [CGFloat]? = nil) -> CGGradient {
    CGGradient(colorsSpace: colorSpace, colors: colors as CFArray, locations: locations)!
}

/// 连续曲率圆角方形（超椭圆 n = 5），接近苹果图标模板的外形。
func squircle(in rect: CGRect, exponent n: CGFloat = 5) -> CGPath {
    let path = CGMutablePath()
    let a = rect.width / 2, b = rect.height / 2
    let steps = 720
    for i in 0...steps {
        let t = CGFloat(i) / CGFloat(steps) * 2 * .pi
        let ct = cos(t), st = sin(t)
        let point = CGPoint(
            x: rect.midX + a * (ct < 0 ? -1 : 1) * pow(abs(ct), 2 / n),
            y: rect.midY + b * (st < 0 ? -1 : 1) * pow(abs(st), 2 / n)
        )
        if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
    }
    path.closeSubpath()
    return path
}

/// 内凹四角星光。
func sparkle(center c: CGPoint, radius r: CGFloat) -> CGPath {
    let path = CGMutablePath()
    let k = r * 0.10
    path.move(to: CGPoint(x: c.x, y: c.y + r))
    path.addQuadCurve(to: CGPoint(x: c.x + r, y: c.y), control: CGPoint(x: c.x + k, y: c.y + k))
    path.addQuadCurve(to: CGPoint(x: c.x, y: c.y - r), control: CGPoint(x: c.x + k, y: c.y - k))
    path.addQuadCurve(to: CGPoint(x: c.x - r, y: c.y), control: CGPoint(x: c.x - k, y: c.y - k))
    path.addQuadCurve(to: CGPoint(x: c.x, y: c.y + r), control: CGPoint(x: c.x - k, y: c.y + k))
    path.closeSubpath()
    return path
}

func renderPNGData(px: Int) throws -> Data {
    let size = CGFloat(px)
    guard let ctx = CGContext(
        data: nil,
        width: px,
        height: px,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        throw NSError(domain: "MakeIcon", code: 1)
    }

    let tile = CGRect(x: size * 100 / 1024, y: size * 100 / 1024, width: size * 824 / 1024, height: size * 824 / 1024)
    let shape = squircle(in: tile)

    // 苹果模板投影
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -size * 0.012), blur: size * 0.03, color: rgb(0x000000, 0.35))
    ctx.addPath(shape)
    ctx.setFillColor(rgb(0x000000))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(shape)
    ctx.clip()

    // 深夜蓝底 + 中心紫色辉光
    ctx.drawLinearGradient(
        gradient([rgb(0x1C2346), rgb(0x0B0E1D), rgb(0x04050A)], [0, 0.6, 1]),
        start: CGPoint(x: 0, y: tile.maxY),
        end: CGPoint(x: 0, y: tile.minY),
        options: []
    )
    let center = CGPoint(x: size * 0.5, y: size * 0.47)
    ctx.drawRadialGradient(
        gradient([rgb(0x7A5CF0, 0.38), rgb(0x7A5CF0, 0)]),
        startCenter: center, startRadius: 0,
        endCenter: center, endRadius: size * 0.40,
        options: []
    )

    // 三道 240° 弧形仪表（底部开口），从左下起顺时针填充
    let sweep: CGFloat = 240 * .pi / 180
    let start: CGFloat = 210 * .pi / 180
    let lineWidth = size * 0.050
    let rings: [(radius: CGFloat, fraction: CGFloat, colors: [CGColor])] = [
        (size * 0.290, 0.86, [rgb(0xF2A07B), rgb(0xD97757)]), // Claude 陶土橙
        (size * 0.212, 0.68, [rgb(0xFFFFFF), rgb(0xC9D2E3)]), // Codex 珍珠白
        (size * 0.134, 0.50, [rgb(0x4F8DF7), rgb(0x9B6CF0)]), // Gemini 蓝紫
    ]
    for ring in rings {
        let track = CGMutablePath()
        track.addArc(center: center, radius: ring.radius, startAngle: start, endAngle: start - sweep, clockwise: true)
        ctx.addPath(track.copy(strokingWithWidth: lineWidth, lineCap: .round, lineJoin: .round, miterLimit: 10))
        ctx.setFillColor(rgb(0xFFFFFF, 0.08))
        ctx.fillPath()

        let arc = CGMutablePath()
        arc.addArc(center: center, radius: ring.radius, startAngle: start, endAngle: start - sweep * ring.fraction, clockwise: true)
        let stroked = arc.copy(strokingWithWidth: lineWidth, lineCap: .round, lineJoin: .round, miterLimit: 10)

        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: size * 0.05, color: ring.colors[1].copy(alpha: 0.75))
        ctx.addPath(stroked)
        ctx.setFillColor(ring.colors[1])
        ctx.fillPath()
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(stroked)
        ctx.clip()
        let box = stroked.boundingBox
        ctx.drawLinearGradient(
            gradient(ring.colors),
            start: CGPoint(x: box.minX, y: box.minY),
            end: CGPoint(x: box.maxX, y: box.maxY),
            options: []
        )
        ctx.drawLinearGradient(
            gradient([rgb(0xFFFFFF, 0.28), rgb(0xFFFFFF, 0)]),
            start: CGPoint(x: 0, y: box.maxY),
            end: CGPoint(x: 0, y: box.midY),
            options: []
        )
        ctx.restoreGState()
    }

    // 中心星光
    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: size * 0.03, color: rgb(0xBFD0FF, 0.9))
    ctx.addPath(sparkle(center: center, radius: size * 0.062))
    ctx.setFillColor(rgb(0xFFFFFF))
    ctx.fillPath()
    ctx.restoreGState()

    // 玻璃顶部高光
    ctx.drawLinearGradient(
        gradient([rgb(0xFFFFFF, 0.10), rgb(0xFFFFFF, 0)]),
        start: CGPoint(x: 0, y: tile.maxY),
        end: CGPoint(x: 0, y: tile.midY),
        options: []
    )
    ctx.restoreGState()

    // 细边高光
    ctx.addPath(shape)
    ctx.setStrokeColor(rgb(0xFFFFFF, 0.18))
    ctx.setLineWidth(max(1.0, size * 0.004))
    ctx.strokePath()

    guard let cgImage = ctx.makeImage() else {
        throw NSError(domain: "MakeIcon", code: 2)
    }
    let mutableData = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(mutableData as CFMutableData, UTType.png.identifier as CFString, 1, nil) else {
        throw NSError(domain: "MakeIcon", code: 3)
    }
    CGImageDestinationAddImage(dest, cgImage, nil)
    guard CGImageDestinationFinalize(dest) else {
        throw NSError(domain: "MakeIcon", code: 4)
    }
    return mutableData as Data
}

// 先写出标准 .iconset 文件夹，再交给系统自带的 iconutil 封装成 .icns。
// 以前手工拼接 icns 时 32×32 那一档（icp5）会被系统当成旧格式读成花屏，交给 iconutil 可保证每一档都正确。
let iconsetEntries: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]

let fm = FileManager.default

// 可选：额外导出一张 PNG（说明书顶部的应用图标 docs/images/app-icon.png 用它生成）。
if CommandLine.arguments.count >= 5, CommandLine.arguments[2] == "--png", let px = Int(CommandLine.arguments[4]), px > 0 {
    try renderPNGData(px: px).write(to: URL(fileURLWithPath: CommandLine.arguments[3]))
}
let workDir = fm.temporaryDirectory.appendingPathComponent("make_icon-\(UUID().uuidString)", isDirectory: true)
let iconset = workDir.appendingPathComponent("AppIcon.iconset", isDirectory: true)
try fm.createDirectory(at: iconset, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: workDir) }

var pngCache: [Int: Data] = [:]
for (name, px) in iconsetEntries {
    let png: Data
    if let cached = pngCache[px] {
        png = cached
    } else {
        png = try renderPNGData(px: px)
        pngCache[px] = png
    }
    try png.write(to: iconset.appendingPathComponent(name))
}

try fm.createDirectory(at: outputICNS.deletingLastPathComponent(), withIntermediateDirectories: true)
let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconset.path, "-o", outputICNS.path]
try iconutil.run()
iconutil.waitUntilExit()
guard iconutil.terminationStatus == 0 else {
    fputs("iconutil failed with status \(iconutil.terminationStatus)\n", stderr)
    exit(1)
}
