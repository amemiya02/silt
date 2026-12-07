#!/usr/bin/env swift
// Renders the Silt app icon (1024×1024 master) with CoreGraphics.
// Usage: swift scripts/render-icon.swift <output.png>   (or: just icon)
// Concept: a sonar ping sweeping down through layered sediment — "silt" settling on your disk.
import AppKit
import CoreGraphics

let size: CGFloat = 1024
let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon-1024.png"

func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(
        srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
        green: CGFloat((hex >> 8) & 0xFF) / 255,
        blue: CGFloat(hex & 0xFF) / 255,
        alpha: a
    )
}

let space = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(
    data: nil, width: Int(size), height: Int(size), bitsPerComponent: 8, bytesPerRow: 0,
    space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
)!
// Work in top-left coordinates.
ctx.translateBy(x: 0, y: size)
ctx.scaleBy(x: 1, y: -1)

// macOS icon grid: 824pt body centred in the 1024 canvas.
let body = CGRect(x: 100, y: 100, width: 824, height: 824)
let squircle = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)

// Drop shadow.
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: 14), blur: 28, color: rgb(0x000000, 0.35))
ctx.addPath(squircle)
ctx.setFillColor(rgb(0x0B1B33))
ctx.fillPath()
ctx.restoreGState()

ctx.saveGState()
ctx.addPath(squircle)
ctx.clip()

// Deep-water background.
let bg = CGGradient(colorsSpace: space, colors: [rgb(0x0A1730), rgb(0x0E3550), rgb(0x115E6B)] as CFArray, locations: [0, 0.55, 1])!
ctx.drawLinearGradient(bg, start: CGPoint(x: 512, y: 100), end: CGPoint(x: 512, y: 924), options: [])

// Sediment strata: wavy bands, lightest on top, settling darker toward the bottom.
struct Band { let top: CGFloat; let amp: CGFloat; let phase: CGFloat; let a: UInt32; let b: UInt32 }
let bands = [
    Band(top: 560, amp: 22, phase: 0.0, a: 0xF4D9A6, b: 0xE6BF7E),
    Band(top: 640, amp: 18, phase: 1.3, a: 0xE2A75C, b: 0xD08D45),
    Band(top: 716, amp: 15, phase: 2.4, a: 0xC2703F, b: 0xA95A33),
    Band(top: 790, amp: 12, phase: 3.3, a: 0x8A4630, b: 0x6E3627),
    Band(top: 858, amp: 9, phase: 4.1, a: 0x4E2A24, b: 0x3A201D),
]
func wave(_ band: Band, _ x: CGFloat) -> CGFloat {
    band.top + band.amp * sin((x / 824) * 2 * .pi * 1.15 + band.phase)
}
func crestPath(_ band: Band) -> CGMutablePath {
    let p = CGMutablePath()
    p.move(to: CGPoint(x: 0, y: wave(band, 0)))
    var x: CGFloat = 4
    while x <= size { p.addLine(to: CGPoint(x: x, y: wave(band, x))); x += 4 }
    return p
}
for band in bands {
    let fill = crestPath(band)
    fill.addLine(to: CGPoint(x: size, y: size))
    fill.addLine(to: CGPoint(x: 0, y: size))
    fill.closeSubpath()
    ctx.saveGState()
    ctx.addPath(fill)
    ctx.clip()
    let g = CGGradient(colorsSpace: space, colors: [rgb(band.a), rgb(band.b)] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: band.top - band.amp), end: CGPoint(x: 0, y: band.top + 90), options: [.drawsAfterEndLocation])
    ctx.restoreGState()
    // Thin highlight along each layer's crest.
    ctx.addPath(crestPath(band))
    ctx.setStrokeColor(rgb(0xFFFFFF, 0.18))
    ctx.setLineWidth(3)
    ctx.strokePath()
}

// Sonar ping: concentric arcs radiating downward from an emitter near the top.
let origin = CGPoint(x: 512, y: 250)
ctx.setLineCap(.round)
for (i, r) in [CGFloat(105), 190, 275].enumerated() {
    ctx.addArc(center: origin, radius: r, startAngle: .pi * 0.24, endAngle: .pi * 0.76, clockwise: false)
    ctx.setStrokeColor(rgb(0x6FF2DD, 0.95 - CGFloat(i) * 0.25))
    ctx.setLineWidth(28 - CGFloat(i) * 5)
    ctx.strokePath()
}

// Sweep wedge.
ctx.saveGState()
let wedge = CGMutablePath()
wedge.move(to: origin)
wedge.addArc(center: origin, radius: 470, startAngle: .pi * 0.42, endAngle: .pi * 0.58, clockwise: false)
wedge.closeSubpath()
ctx.addPath(wedge)
ctx.clip()
let sweep = CGGradient(colorsSpace: space, colors: [rgb(0x6FF2DD, 0.42), rgb(0x6FF2DD, 0)] as CFArray, locations: [0, 1])!
ctx.drawRadialGradient(sweep, startCenter: origin, startRadius: 0, endCenter: origin, endRadius: 470, options: [])
ctx.restoreGState()

// Emitter glow + core.
let glow = CGGradient(colorsSpace: space, colors: [rgb(0xB8FFF3, 0.9), rgb(0x6FF2DD, 0)] as CFArray, locations: [0, 1])!
ctx.drawRadialGradient(glow, startCenter: origin, startRadius: 0, endCenter: origin, endRadius: 90, options: [])
ctx.addEllipse(in: CGRect(x: origin.x - 24, y: origin.y - 24, width: 48, height: 48))
ctx.setFillColor(rgb(0xEFFFFB))
ctx.fillPath()

// Echo blip where the beam meets a buried layer: the reclaimable find.
let blip = CGPoint(x: 512, y: wave(bands[1], 512) + 34)
let blipGlow = CGGradient(colorsSpace: space, colors: [rgb(0xEFFFFB, 0.95), rgb(0x6FF2DD, 0)] as CFArray, locations: [0, 1])!
ctx.drawRadialGradient(blipGlow, startCenter: blip, startRadius: 0, endCenter: blip, endRadius: 46, options: [])
ctx.addEllipse(in: CGRect(x: blip.x - 13, y: blip.y - 13, width: 26, height: 26))
ctx.setFillColor(rgb(0xEFFFFB))
ctx.fillPath()

// Top sheen for a subtle glassy edge.
let sheen = CGGradient(colorsSpace: space, colors: [rgb(0xFFFFFF, 0.14), rgb(0xFFFFFF, 0)] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(sheen, start: CGPoint(x: 512, y: 100), end: CGPoint(x: 512, y: 420), options: [])
ctx.restoreGState()

// Hairline border.
ctx.addPath(squircle)
ctx.setStrokeColor(rgb(0xFFFFFF, 0.10))
ctx.setLineWidth(2)
ctx.strokePath()

let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
print("wrote \(out)")
