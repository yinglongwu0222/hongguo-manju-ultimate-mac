#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: generate-icon.swift <output.iconset> [optional_source_png]\n", stderr)
    exit(1)
}

let iconsetPath = CommandLine.arguments[1]
let sourceImagePath: String? = CommandLine.arguments.count >= 3 ? CommandLine.arguments[2] : nil
let fm = FileManager.default
try? fm.removeItem(atPath: iconsetPath)
try fm.createDirectory(atPath: iconsetPath, withIntermediateDirectories: true)

var loadedSourceCGImage: CGImage?
if let path = sourceImagePath, fm.fileExists(atPath: path),
   let nsImg = NSImage(contentsOfFile: path),
   let cgImg = nsImg.cgImage(forProposedRect: nil, context: nil, hints: nil) {
    loadedSourceCGImage = cgImg
    print("Using official source icon: \(path)")
}

func renderIcon(size: Int) -> Data? {
    let s = CGFloat(size)
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: nil,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }

    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high

    // Standard macOS Big Sur / Sequoia icon inset & continuous squircle corner radius
    let inset = s * 0.088
    let rect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let radius = rect.width * 0.225
    let bgPath = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

    // Soft macOS dock drop shadow
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.018), blur: s * 0.036, color: CGColor(gray: 0, alpha: 0.30))
    ctx.addPath(bgPath)
    ctx.setFillColor(CGColor(red: 0.0, green: 0.96, blue: 0.80, alpha: 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    // Clip to macOS squircle and draw official mobile icon (or crisp pop-art fallback)
    ctx.saveGState()
    ctx.addPath(bgPath)
    ctx.clip()

    if let src = loadedSourceCGImage {
        ctx.draw(src, in: rect)
    } else {
        // Fallback mint + comic play icon matching mobile style
        let colors = [
            CGColor(red: 0.08, green: 0.98, blue: 0.80, alpha: 1.0),
            CGColor(red: 0.02, green: 0.88, blue: 0.72, alpha: 1.0)
        ] as CFArray
        if let grad = CGGradient(colorsSpace: colorSpace, colors: colors, locations: [0, 1]) {
            ctx.drawLinearGradient(grad, start: CGPoint(x: rect.minX, y: rect.maxY), end: CGPoint(x: rect.maxX, y: rect.minY), options: [])
        }
        let cx = s * 0.52
        let cy = s * 0.50
        let r = rect.width * 0.26
        let play = CGMutablePath()
        play.move(to: CGPoint(x: cx - r * 0.7, y: cy + r))
        play.addLine(to: CGPoint(x: cx + r * 1.0, y: cy))
        play.addLine(to: CGPoint(x: cx - r * 0.7, y: cy - r))
        play.closeSubpath()
        ctx.setFillColor(CGColor(gray: 0.06, alpha: 1))
        ctx.addPath(play)
        ctx.fillPath()
    }

    // Subtle glass rim highlight
    ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.16))
    ctx.setLineWidth(max(1.0, s * 0.008))
    ctx.addPath(bgPath)
    ctx.strokePath()
    ctx.restoreGState()

    guard let cgImage = ctx.makeImage() else { return nil }
    let rep = NSBitmapImageRep(cgImage: cgImage)
    return rep.representation(using: .png, properties: [:])
}

let entries: [(String, Int)] = [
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

for (name, px) in entries {
    guard let data = renderIcon(size: px) else {
        fputs("Failed to render \(name)\n", stderr)
        exit(1)
    }
    try data.write(to: URL(fileURLWithPath: "\(iconsetPath)/\(name)"))
}
print("Generated iconset at \(iconsetPath)")
