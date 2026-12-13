#!/usr/bin/env swift
// Renders Silt's macOS App Icon (1024×1024) and Menu Bar template icons with CoreGraphics.
// Usage:
//   swift scripts/render-icon.swift <output.png>                     (1024×1024 App Icon)
//   swift scripts/render-icon.swift --menubar <output.png> <px>      (Menu Bar template icon)
//   swift scripts/render-icon.swift --menubar-alert <output.png> <px> (Low-space alert template icon)
// Concept: "Strata S" — geometric S split at 45° into clear reclaimed headroom and settled silt.
import AppKit
import CoreGraphics

func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(
        srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
        green: CGFloat((hex >> 8) & 0xFF) / 255,
        blue: CGFloat(hex & 0xFF) / 255,
        alpha: a
    )
}

let space = CGColorSpace(name: CGColorSpace.sRGB)!

func makeContext(width: Int, height: Int) -> CGContext {
    let ctx = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    // Work in top-left coordinates.
    ctx.translateBy(x: 0, y: CGFloat(height))
    ctx.scaleBy(x: 1, y: -1)
    return ctx
}

/// Constructs the two exact 180°-symmetric "Strata S" paths mapped from the 256×256 SVG master grid.
func strataSPaths(
    bar: CGFloat, rOut: CGFloat, cx1: CGFloat, prowR: CGFloat,
    scale: CGFloat, centerX: CGFloat, centerY: CGFloat
) -> (CGPath, CGPath) {
    let originX = centerX - 128 * scale
    let originY = centerY - 128 * scale
    func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
        CGPoint(x: originX + x * scale, y: originY + y * scale)
    }

    let rIn = rOut - bar
    let yMidTop = 128.0 - bar / 2.0
    let yMidBot = 128.0 + bar / 2.0
    let cy1 = yMidBot - rOut
    let yTopOut = cy1 - rOut
    let yTopIn = cy1 - rIn
    let prowRIn = prowR - bar

    let cx2 = 256.0 - cx1
    let cy2 = 256.0 - cy1
    let yBotIn = cy2 + rIn
    let yBotOut = cy2 + rOut
    let prowL = 256.0 - prowR
    let prowLIn = 256.0 - prowRIn

    let upper = CGMutablePath()
    upper.move(to: pt(prowR, yTopOut))
    upper.addLine(to: pt(cx1, yTopOut))
    upper.addArc(center: pt(cx1, cy1), radius: rOut * scale, startAngle: -.pi / 2, endAngle: .pi / 2, clockwise: true)
    upper.addLine(to: pt(cx1 + bar, yMidTop))
    upper.addLine(to: pt(cx1, yMidTop))
    upper.addArc(center: pt(cx1, cy1), radius: rIn * scale, startAngle: .pi / 2, endAngle: -.pi / 2, clockwise: false)
    upper.addLine(to: pt(prowRIn, yTopIn))
    upper.closeSubpath()

    let lower = CGMutablePath()
    lower.move(to: pt(prowL, yBotOut))
    lower.addLine(to: pt(cx2, yBotOut))
    lower.addArc(center: pt(cx2, cy2), radius: rOut * scale, startAngle: .pi / 2, endAngle: -.pi / 2, clockwise: true)
    lower.addLine(to: pt(cx2 - bar, yMidBot))
    lower.addLine(to: pt(cx2, yMidBot))
    lower.addArc(center: pt(cx2, cy2), radius: rIn * scale, startAngle: -.pi / 2, endAngle: .pi / 2, clockwise: false)
    lower.addLine(to: pt(prowLIn, yBotIn))
    lower.closeSubpath()

    return (upper, lower)
}

func savePNG(_ ctx: CGContext, to path: String) {
    let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
    print("wrote \(path)")
}

func renderAppIcon(to out: String) {
    let size: CGFloat = 1024
    let ctx = makeContext(width: Int(size), height: Int(size))

    // macOS icon grid: 824pt body centred in the 1024 canvas.
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let squircle = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)

    // Subtle macOS icon drop shadow.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: 14), blur: 28, color: rgb(0x000000, 0.34))
    ctx.addPath(squircle)
    ctx.setFillColor(rgb(0x0D1B2A))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.clip()

    // Deep Basin Slate vertical depth.
    let bg = CGGradient(
        colorsSpace: space,
        colors: [rgb(0x112538), rgb(0x0D1B2A), rgb(0x09131F)] as CFArray,
        locations: [0, 0.55, 1]
    )!
    ctx.drawLinearGradient(bg, start: CGPoint(x: 512, y: 100), end: CGPoint(x: 512, y: 924), options: [])

    // Irradiation-compensated dark-background Strata S master (matches docs/brand/masters/silt-symbol-on-dark.svg).
    let scale: CGFloat = 2.40
    let (upperPath, lowerPath) = strataSPaths(
        bar: 40.0, rOut: 63.5, cx1: 91.5, prowR: 217.0,
        scale: scale, centerX: 512, centerY: 512
    )

    let originY = 512 - 128 * scale
    func yPt(_ y: CGFloat) -> CGPoint { CGPoint(x: 512, y: originY + y * scale) }

    // Soft elevation shadow beneath Strata S.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: 10), blur: 22, color: rgb(0x000000, 0.32))
    ctx.addPath(upperPath)
    ctx.setFillColor(rgb(0x45C4E0))
    ctx.fillPath()
    ctx.addPath(lowerPath)
    ctx.setFillColor(rgb(0xE5A95C))
    ctx.fillPath()
    ctx.restoreGState()

    // Upper Stratum — Radar Cyan (#45C4E0) with subtle vertical falloff.
    ctx.saveGState()
    ctx.addPath(upperPath)
    ctx.clip()
    let upperGrad = CGGradient(
        colorsSpace: space,
        colors: [rgb(0x56D2EC), rgb(0x45C4E0), rgb(0x31B0CE)] as CFArray,
        locations: [0, 0.5, 1]
    )!
    ctx.drawLinearGradient(upperGrad, start: yPt(21), end: yPt(148), options: [])
    ctx.restoreGState()

    // Lower Stratum — Mineral Sand (#E5A95C) with subtle vertical falloff.
    ctx.saveGState()
    ctx.addPath(lowerPath)
    ctx.clip()
    let lowerGrad = CGGradient(
        colorsSpace: space,
        colors: [rgb(0xEEB76E), rgb(0xE5A95C), rgb(0xD29044)] as CFArray,
        locations: [0, 0.5, 1]
    )!
    ctx.drawLinearGradient(lowerGrad, start: yPt(108), end: yPt(235), options: [])
    ctx.restoreGState()

    // Subtle top ambient rim highlight inside squircle.
    let rim = CGGradient(
        colorsSpace: space,
        colors: [rgb(0xFFFFFF, 0.07), rgb(0xFFFFFF, 0)] as CFArray,
        locations: [0, 1]
    )!
    ctx.drawLinearGradient(rim, start: CGPoint(x: 512, y: 100), end: CGPoint(x: 512, y: 340), options: [])
    ctx.restoreGState()

    // Crisp macOS hairline outer border.
    ctx.addPath(squircle)
    ctx.setStrokeColor(rgb(0xFFFFFF, 0.11))
    ctx.setLineWidth(2)
    ctx.strokePath()

    savePNG(ctx, to: out)
}

func renderMenuBarIcon(to out: String, pixels: Int, alert: Bool) {
    let px = CGFloat(pixels)
    let ctx = makeContext(width: pixels, height: pixels)

    // Standard macOS 18×18 pt menu bar icon canvas: keep optical mark height at 14.4 pt (80% of canvas)
    // so it aligns harmoniously beside native Apple Wi-Fi, Battery, and Control Center icons.
    // Uses the small-size optical cut geometry (matches docs/brand/masters/silt-symbol-small.svg):
    // art height on 256 grid = 226 (y = 15..241), wider 45° channel (25.5 units) & open counters!
    let ptScale = px / 18.0
    let markHeightPt: CGFloat = alert ? 13.2 : 14.4
    let svgScale = (markHeightPt * ptScale) / 226.0
    let cx = (alert ? 7.8 : 9.0) * ptScale
    let cy = (alert ? 8.2 : 9.0) * ptScale

    let (upperPath, lowerPath) = strataSPaths(
        bar: 42.0, rOut: 67.0, cx1: 89.0, prowR: 224.0,
        scale: svgScale, centerX: cx, centerY: cy
    )

    ctx.setFillColor(rgb(0x000000, 1.0))
    ctx.addPath(upperPath)
    ctx.addPath(lowerPath)
    ctx.fillPath()

    if alert {
        // Low free-space alert badge tucked cleanly in bottom-right without fragmenting the S.
        let bx = 14.6 * ptScale
        let by = 14.5 * ptScale
        let haloR = 3.65 * ptScale
        let badgeR = 2.85 * ptScale

        ctx.saveGState()
        ctx.setBlendMode(.clear)
        ctx.addEllipse(in: CGRect(x: bx - haloR, y: by - haloR, width: haloR * 2, height: haloR * 2))
        ctx.fillPath()
        ctx.restoreGState()

        ctx.setFillColor(rgb(0x000000, 1.0))
        ctx.addEllipse(in: CGRect(x: bx - badgeR, y: by - badgeR, width: badgeR * 2, height: badgeR * 2))
        ctx.fillPath()

        // Crisp negative-space '!' punched cleanly through the badge.
        ctx.saveGState()
        ctx.setBlendMode(.clear)
        let stemW = 1.0 * ptScale
        let stemH = 2.15 * ptScale
        let stemRect = CGRect(x: bx - stemW / 2, y: by - 1.85 * ptScale, width: stemW, height: stemH)
        let stemPath = CGPath(roundedRect: stemRect, cornerWidth: stemW / 2, cornerHeight: stemW / 2, transform: nil)
        ctx.addPath(stemPath)
        let dotR = 0.56 * ptScale
        ctx.addEllipse(in: CGRect(x: bx - dotR, y: by + 0.85 * ptScale, width: dotR * 2, height: dotR * 2))
        ctx.fillPath()
        ctx.restoreGState()
    }

    savePNG(ctx, to: out)
}

let args = Array(CommandLine.arguments.dropFirst())
if args.first == "--menubar", args.count >= 3, let px = Int(args[2]) {
    renderMenuBarIcon(to: args[1], pixels: px, alert: false)
} else if args.first == "--menubar-alert", args.count >= 3, let px = Int(args[2]) {
    renderMenuBarIcon(to: args[1], pixels: px, alert: true)
} else {
    let out = args.first ?? "icon-1024.png"
    renderAppIcon(to: out)
}
