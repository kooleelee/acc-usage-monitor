import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: swift make_icon.swift <output_icns_path>\n", stderr)
    exit(1)
}

let outputICNS = URL(fileURLWithPath: CommandLine.arguments[1])

func renderPNGData(px: Int) throws -> Data {
    let size = CGFloat(px)
    let colorSpace = CGColorSpaceCreateDeviceRGB()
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

    let rect = CGRect(x: 0, y: 0, width: size, height: size)
    let inset = size * 0.08
    let cardRect = rect.insetBy(dx: inset, dy: inset)
    let radius = cardRect.width * 0.225

    let path = CGPath(roundedRect: cardRect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    ctx.saveGState()
    ctx.addPath(path)
    ctx.clip()

    let bgColors = [
        CGColor(srgbRed: 0.09, green: 0.11, blue: 0.19, alpha: 1.0),
        CGColor(srgbRed: 0.05, green: 0.07, blue: 0.12, alpha: 1.0)
    ] as CFArray
    if let bgGrad = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: [0, 1]) {
        ctx.drawLinearGradient(
            bgGrad,
            start: CGPoint(x: 0, y: size),
            end: CGPoint(x: size, y: 0),
            options: []
        )
    }

    let center = CGPoint(x: size * 0.5, y: size * 0.5)
    let outerR = size * 0.30
    let strokeW = max(1.5, size * 0.068)
    ctx.setLineCap(.round)
    ctx.setLineWidth(strokeW)

    // Outer ring (Codex emerald)
    ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.10))
    ctx.addArc(center: center, radius: outerR, startAngle: 0, endAngle: .pi * 2, clockwise: false)
    ctx.strokePath()

    ctx.setStrokeColor(CGColor(srgbRed: 0.06, green: 0.73, blue: 0.51, alpha: 1.0))
    ctx.addArc(center: center, radius: outerR, startAngle: .pi * 0.5, endAngle: .pi * 0.5 - .pi * 1.45, clockwise: true)
    ctx.strokePath()

    // Inner ring (Antigravity indigo)
    let innerR = size * 0.19
    ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.10))
    ctx.addArc(center: center, radius: innerR, startAngle: 0, endAngle: .pi * 2, clockwise: false)
    ctx.strokePath()

    ctx.setStrokeColor(CGColor(srgbRed: 0.39, green: 0.40, blue: 0.95, alpha: 1.0))
    ctx.addArc(center: center, radius: innerR, startAngle: .pi * 0.5, endAngle: .pi * 0.5 - .pi * 1.80, clockwise: true)
    ctx.strokePath()

    // Center sky accent dot
    ctx.setFillColor(CGColor(srgbRed: 0.22, green: 0.74, blue: 0.97, alpha: 0.95))
    let dotR = size * 0.055
    ctx.fillEllipse(in: CGRect(x: center.x - dotR, y: center.y - dotR, width: dotR * 2, height: dotR * 2))
    ctx.restoreGState()

    // Subtle border highlight
    ctx.addPath(path)
    ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.20))
    ctx.setLineWidth(max(1.0, size * 0.012))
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

// Standard PNG-backed Apple ICNS chunks
let chunks: [(String, Int)] = [
    ("icp4", 16),
    ("icp5", 32),
    ("icp6", 64),
    ("ic07", 128),
    ("ic08", 256),
    ("ic09", 512),
    ("ic10", 1024),
    ("ic11", 32),
    ("ic12", 64),
    ("ic13", 256),
    ("ic14", 512)
]

var pngCache: [Int: Data] = [:]
var body = Data()

for (tag, px) in chunks {
    let png: Data
    if let cached = pngCache[px] {
        png = cached
    } else {
        png = try renderPNGData(px: px)
        pngCache[px] = png
    }
    body.append(contentsOf: tag.utf8)
    var chunkLen = UInt32(png.count + 8).bigEndian
    withUnsafeBytes(of: &chunkLen) { body.append(contentsOf: $0) }
    body.append(png)
}

var icns = Data()
icns.append(contentsOf: "icns".utf8)
var totalLen = UInt32(body.count + 8).bigEndian
withUnsafeBytes(of: &totalLen) { icns.append(contentsOf: $0) }
icns.append(body)

try FileManager.default.createDirectory(at: outputICNS.deletingLastPathComponent(), withIntermediateDirectories: true)
try icns.write(to: outputICNS, options: .atomic)
