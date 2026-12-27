import AppKit

// GitHub 社交预览图（BL-029）：1280×640，应用图标 + 名称 + 一句话 + 说明书浅色截图。
// 由 scripts/render_screenshots.sh 在重出截图后编译运行；用法：render_social_preview <docs/images 目录>
// 背景取截图左上角像素，与截图无缝衔接。生成后要在 GitHub 网页上重新上传一次：
// 仓库 Settings → General → Social preview → Edit → Upload an image…（没有命令行接口）。

let canvas = NSSize(width: 1280, height: 640)

func roundedFont(_ size: CGFloat, _ weight: NSFont.Weight) -> NSFont {
    let base = NSFont.systemFont(ofSize: size, weight: weight)
    guard let descriptor = base.fontDescriptor.withDesign(.rounded) else { return base }
    return NSFont(descriptor: descriptor, size: size) ?? base
}

func text(_ string: String, _ font: NSFont, _ hex: Int) -> NSAttributedString {
    let color = NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                        blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    return NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: color])
}

let args = CommandLine.arguments
guard args.count == 2 else {
    print("用法：render_social_preview <docs/images 目录>")
    exit(1)
}
let dir = URL(fileURLWithPath: args[1], isDirectory: true)
let shotURL = dir.appendingPathComponent("widget-snapshot-light.png")
guard let shotData = try? Data(contentsOf: shotURL), let shotRep = NSBitmapImageRep(data: shotData),
      let shot = NSImage(contentsOf: shotURL), let icon = NSImage(contentsOf: dir.appendingPathComponent("app-icon.png"))
else {
    print("读取 widget-snapshot-light.png 或 app-icon.png 失败")
    exit(1)
}
var px = [Int](repeating: 0, count: 4)
shotRep.getPixel(&px, atX: 6, y: 6)
let background = NSColor(srgbRed: CGFloat(px[0]) / 255, green: CGFloat(px[1]) / 255, blue: CGFloat(px[2]) / 255, alpha: 1)

let lines = [
    text("ACC 用量监测", roundedFont(54, .bold), 0x1C2230),
    text("Codex · Claude Code · Antigravity 额度一眼看清，满额触发 5 小时计时", roundedFont(23, .medium), 0x3D4656),
    text("ACC Usage Monitor · AI quota at a glance, with optional 5-hour countdown trigger", roundedFont(18, .regular), 0x6A7385),
]
let lineGaps: [CGFloat] = [4, 6]
let sizes = lines.map { $0.boundingRect(with: NSSize(width: 2000, height: 200), options: [.usesLineFragmentOrigin]).size }
let textWidth = sizes.map(\.width).max()!.rounded(.up)
let textHeight = (sizes.map(\.height).reduce(0, +) + lineGaps.reduce(0, +)).rounded(.up)
let iconSide: CGFloat = 116
let iconGap: CGFloat = 26
let headerHeight = max(iconSide, textHeight)

// Screenshot at the bottom (its own 24pt margin is part of the image), header centered in the space above.
let shotWidth: CGFloat = 1172
let shotHeight = (shotWidth * CGFloat(shotRep.pixelsHigh) / CGFloat(shotRep.pixelsWide)).rounded()
let shotRect = NSRect(x: ((canvas.width - shotWidth) / 2).rounded(), y: 10, width: shotWidth, height: shotHeight)
let headerSpaceBottom = shotRect.maxY - 34 // the screenshot's top margin already reads as whitespace
let headerBottom = (headerSpaceBottom + (canvas.height - headerSpaceBottom - headerHeight) / 2).rounded()
let groupWidth = iconSide + iconGap + textWidth
let groupX = ((canvas.width - groupWidth) / 2).rounded()

guard let raw = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(canvas.width), pixelsHigh: Int(canvas.height),
                                 bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                 colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
      let rep = raw.retagging(with: .sRGB), let context = NSGraphicsContext(bitmapImageRep: rep)
else {
    print("创建画布失败")
    exit(1)
}
rep.size = canvas
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = context
context.imageInterpolation = .high

background.setFill()
NSRect(origin: .zero, size: canvas).fill()
shot.draw(in: shotRect, from: .zero, operation: .sourceOver, fraction: 1)
icon.draw(in: NSRect(x: groupX, y: headerBottom + (headerHeight - iconSide) / 2, width: iconSide, height: iconSide),
          from: .zero, operation: .sourceOver, fraction: 1)
var lineTop = headerBottom + (headerHeight + textHeight) / 2
for (index, line) in lines.enumerated() {
    let size = sizes[index]
    lineTop -= size.height
    line.draw(with: NSRect(x: groupX + iconSide + iconGap, y: lineTop, width: size.width + 2, height: size.height),
              options: [.usesLineFragmentOrigin])
    if index < lineGaps.count { lineTop -= lineGaps[index] }
}
NSGraphicsContext.restoreGraphicsState()

let out = dir.appendingPathComponent("social-preview.png")
guard let png = rep.representation(using: .png, properties: [:]) else {
    print("编码 PNG 失败")
    exit(1)
}
do {
    try png.write(to: out)
} catch {
    print("写入失败：\(error.localizedDescription)")
    exit(1)
}
print("wrote \(out.path) \(Int(canvas.width))×\(Int(canvas.height)) shot=\(Int(shotWidth))×\(Int(shotHeight)) header=\(Int(groupWidth))×\(Int(headerHeight))")
