#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: generate-icon.swift <output.iconset>\n", stderr)
    exit(1)
}

let iconsetPath = CommandLine.arguments[1]
let fm = FileManager.default
try? fm.removeItem(atPath: iconsetPath)
try fm.createDirectory(atPath: iconsetPath, withIntermediateDirectories: true)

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

    // macOS Big Sur+ standard inset squircle
    let inset = s * 0.085
    let rect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let radius = rect.width * 0.225
    let bgPath = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

    // Drop shadow
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.02), blur: s * 0.04, color: CGColor(gray: 0, alpha: 0.28))
    ctx.addPath(bgPath)
    ctx.setFillColor(CGColor(red: 0.94, green: 0.22, blue: 0.26, alpha: 1))
    ctx.fillPath()
    ctx.restoreGState()

    // Clip to squircle for rich gradient
    ctx.saveGState()
    ctx.addPath(bgPath)
    ctx.clip()

    let colors = [
        CGColor(red: 1.00, green: 0.36, blue: 0.28, alpha: 1.0),
        CGColor(red: 0.91, green: 0.16, blue: 0.27, alpha: 1.0),
        CGColor(red: 0.72, green: 0.09, blue: 0.23, alpha: 1.0)
    ] as CFArray
    if let grad = CGGradient(colorsSpace: colorSpace, colors: colors, locations: [0.0, 0.55, 1.0]) {
        ctx.drawLinearGradient(
            grad,
            start: CGPoint(x: rect.minX, y: rect.maxY),
            end: CGPoint(x: rect.maxX, y: rect.minY),
            options: []
        )
    }

    // Subtle top-right mint accent glow (signature Hongguo Manju green)
    let glowColors = [
        CGColor(red: 0.25, green: 0.95, blue: 0.72, alpha: 0.42),
        CGColor(red: 0.25, green: 0.95, blue: 0.72, alpha: 0.0)
    ] as CFArray
    if let glow = CGGradient(colorsSpace: colorSpace, colors: glowColors, locations: [0.0, 1.0]) {
        ctx.drawRadialGradient(
            glow,
            startCenter: CGPoint(x: rect.maxX - rect.width * 0.16, y: rect.maxY - rect.height * 0.16),
            startRadius: 0,
            endCenter: CGPoint(x: rect.maxX - rect.width * 0.16, y: rect.maxY - rect.height * 0.16),
            endRadius: rect.width * 0.55,
            options: []
        )
    }

    // Leaf accent at top of fruit/screen motif
    let leafPath = CGMutablePath()
    let lx = s * 0.54
    let ly = s * 0.75
    leafPath.move(to: CGPoint(x: lx - s * 0.04, y: ly))
    leafPath.addQuadCurve(to: CGPoint(x: lx + s * 0.14, y: ly + s * 0.07), control: CGPoint(x: lx + s * 0.05, y: ly + s * 0.11))
    leafPath.addQuadCurve(to: CGPoint(x: lx - s * 0.04, y: ly), control: CGPoint(x: lx + s * 0.06, y: ly - s * 0.04))
    leafPath.closeSubpath()
    ctx.setFillColor(CGColor(red: 0.28, green: 0.96, blue: 0.72, alpha: 0.95))
    ctx.addPath(leafPath)
    ctx.fillPath()

    // Crisp translucent inner rounded screen badge
    let badgeW = rect.width * 0.62
    let badgeH = rect.height * 0.52
    let badgeRect = CGRect(
        x: (s - badgeW) / 2,
        y: (s - badgeH) / 2 - s * 0.03,
        width: badgeW,
        height: badgeH
    )
    let badgePath = CGPath(roundedRect: badgeRect, cornerWidth: badgeW * 0.22, cornerHeight: badgeW * 0.22, transform: nil)
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.18))
    ctx.addPath(badgePath)
    ctx.fillPath()
    ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.45))
    ctx.setLineWidth(max(1.5, s * 0.012))
    ctx.addPath(badgePath)
    ctx.strokePath()

    // Center white play triangle
    let cx = badgeRect.midX + s * 0.02
    let cy = badgeRect.midY
    let triR = badgeH * 0.30
    let play = CGMutablePath()
    play.move(to: CGPoint(x: cx - triR * 0.72, y: cy + triR))
    play.addLine(to: CGPoint(x: cx + triR * 1.05, y: cy))
    play.addLine(to: CGPoint(x: cx - triR * 0.72, y: cy - triR))
    play.closeSubpath()

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.01), blur: s * 0.025, color: CGColor(gray: 0, alpha: 0.25))
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.98))
    ctx.addPath(play)
    ctx.fillPath()
    ctx.restoreGState()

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
