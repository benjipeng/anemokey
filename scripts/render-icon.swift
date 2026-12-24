#!/usr/bin/env swift
// Generates app/AppIcon.icns for Anemokey using pure CoreGraphics vector rendering.
import AppKit
import CoreGraphics
import Foundation

func makeSquirclePath(in rect: CGRect, radius: CGFloat) -> CGPath {
    NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).cgPath
}

func renderIcon(size: Int) -> CGImage {
    let s = CGFloat(size)
    let scale = s / 1024.0
    let cs = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(
        data: nil,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!

    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high
    ctx.scaleBy(x: scale, y: scale)

    // 1. macOS HIG icon canvas: 824x824 squircle centered in 1024x1024
    let iconRect = CGRect(x: 100, y: 100, width: 824, height: 824)
    let squircle = makeSquirclePath(in: iconRect, radius: 186)

    // Ambient drop shadow
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -14), blur: 28, color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.42))
    ctx.addPath(squircle)
    ctx.setFillColor(CGColor(red: 0.08, green: 0.09, blue: 0.12, alpha: 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    // Clip inside squircle
    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.clip()

    // Machined anodized titanium-obsidian base gradient
    let bgColors = [
        CGColor(red: 0.155, green: 0.175, blue: 0.220, alpha: 1.0),
        CGColor(red: 0.086, green: 0.098, blue: 0.130, alpha: 1.0),
        CGColor(red: 0.048, green: 0.055, blue: 0.076, alpha: 1.0),
    ] as CFArray
    let bgGrad = CGGradient(colorsSpace: cs, colors: bgColors, locations: [0.0, 0.50, 1.0])!
    ctx.drawLinearGradient(
        bgGrad,
        start: CGPoint(x: 512, y: 924),
        end: CGPoint(x: 512, y: 100),
        options: []
    )

    // Subtle cool overhead sheen
    let glowColors = [
        CGColor(red: 0.36, green: 0.68, blue: 0.96, alpha: 0.10),
        CGColor(red: 0.36, green: 0.68, blue: 0.96, alpha: 0.0),
    ] as CFArray
    let glowGrad = CGGradient(colorsSpace: cs, colors: glowColors, locations: [0.0, 1.0])!
    ctx.drawRadialGradient(
        glowGrad,
        startCenter: CGPoint(x: 512, y: 660),
        startRadius: 20,
        endCenter: CGPoint(x: 512, y: 520),
        endRadius: 440,
        options: []
    )

    // Optically centered vertically for a downward-opening 240-deg instrument dial
    let center = CGPoint(x: 512, y: 478)

    // 2. Calibrated 240-deg thermal plateau track (210 deg -> -30 deg, clockwise)
    let dialRadius: CGFloat = 294
    let trackWidth: CGFloat = 34
    let startAngle: CGFloat = 210.0 * .pi / 180.0
    let endAngle: CGFloat = -30.0 * .pi / 180.0
    let sweepRad: CGFloat = 240.0 * .pi / 180.0
    let plateauFrac: CGFloat = 0.54
    let plateauAngle: CGFloat = startAngle - plateauFrac * sweepRad

    // Recessed track channel (subtle machined graphite interior so un-used headroom stays legible)
    ctx.saveGState()
    ctx.setLineWidth(trackWidth + 4)
    ctx.setLineCap(.round)
    ctx.addArc(center: center, radius: dialRadius, startAngle: startAngle, endAngle: endAngle, clockwise: true)
    ctx.setStrokeColor(CGColor(red: 0.028, green: 0.032, blue: 0.046, alpha: 0.95))
    ctx.strokePath()

    ctx.setLineWidth(trackWidth - 6)
    ctx.setLineCap(.round)
    ctx.addArc(center: center, radius: dialRadius, startAngle: startAngle, endAngle: endAngle, clockwise: true)
    ctx.setStrokeColor(CGColor(red: 0.135, green: 0.155, blue: 0.200, alpha: 0.65))
    ctx.strokePath()
    ctx.restoreGState()

    // 9 crisp Braun-style radial calibration marks (every 30 deg, legible even at 64px)
    ctx.saveGState()
    for i in 0...8 {
        let t = CGFloat(i) / 8.0
        let ang = startAngle - t * sweepRad
        let isCardinal = (i == 0 || i == 4 || i == 8)
        let r0 = dialRadius + 29
        let r1 = r0 + (isCardinal ? 20 : 12)
        ctx.move(to: CGPoint(x: center.x + cos(ang) * r0, y: center.y + sin(ang) * r0))
        ctx.addLine(to: CGPoint(x: center.x + cos(ang) * r1, y: center.y + sin(ang) * r1))
        let alpha: CGFloat = isCardinal ? 0.42 : 0.20
        ctx.setStrokeColor(CGColor(red: 0.88, green: 0.92, blue: 0.98, alpha: alpha))
        ctx.setLineWidth(isCardinal ? 5.5 : 3.5)
        ctx.setLineCap(.round)
        ctx.strokePath()
    }
    ctx.restoreGState()

    // Active thermal gradient arc: single round-capped stroke clipped cleanly at plateauAngle (zero seams, zero overlap notches)
    ctx.saveGState()
    let activeW = trackWidth - 6
    let arcCore = CGMutablePath()
    arcCore.addArc(center: center, radius: dialRadius, startAngle: startAngle, endAngle: plateauAngle, clockwise: true)
    let strokedArc = arcCore.copy(
        strokingWithWidth: activeW,
        lineCap: .round,
        lineJoin: .round,
        miterLimit: 10
    )

    // Clip away the rounded overshoot past plateauAngle using a clean pie sector from startAngle+0.15 -> plateauAngle
    let wedge = CGMutablePath()
    wedge.move(to: center)
    wedge.addArc(center: center, radius: dialRadius + activeW, startAngle: startAngle + 0.15, endAngle: plateauAngle, clockwise: true)
    wedge.closeSubpath()

    ctx.addPath(wedge)
    ctx.clip()

    // Subtle cyan bloom under active arc
    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: 20, color: CGColor(red: 0.22, green: 0.80, blue: 0.96, alpha: 0.34))
    ctx.addPath(strokedArc)
    ctx.setFillColor(CGColor(red: 0.22, green: 0.78, blue: 0.96, alpha: 0.50))
    ctx.fillPath()
    ctx.restoreGState()

    // Clip to exact stroked arc and sweep one continuous multi-stop gradient
    ctx.addPath(strokedArc)
    ctx.clip()
    let arcColors = [
        CGColor(red: 0.20, green: 0.74, blue: 0.99, alpha: 1.0), // glacier cyan (start)
        CGColor(red: 0.16, green: 0.86, blue: 0.76, alpha: 1.0), // crisp teal (mid)
        CGColor(red: 0.98, green: 0.68, blue: 0.14, alpha: 1.0), // controlled amber (plateau)
    ] as CFArray
    let arcGrad = CGGradient(colorsSpace: cs, colors: arcColors, locations: [0.0, 0.52, 1.0])!
    ctx.drawLinearGradient(
        arcGrad,
        start: CGPoint(x: center.x - dialRadius * 0.88, y: center.y - dialRadius * 0.45),
        end: CGPoint(x: center.x + dialRadius * 0.15, y: center.y + dialRadius * 0.98),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )
    ctx.restoreGState()

    // Razor-sharp luminous white Plateau Detent bar (mechanically locking the ceiling)
    ctx.saveGState()
    let pInner = dialRadius - 30
    let pOuter = dialRadius + 30
    ctx.setShadow(offset: .zero, blur: 16, color: CGColor(red: 1.0, green: 0.94, blue: 0.82, alpha: 0.65))
    ctx.setStrokeColor(CGColor(red: 0.99, green: 0.995, blue: 1.0, alpha: 1.0))
    ctx.setLineWidth(13)
    ctx.setLineCap(.round)
    ctx.move(to: CGPoint(x: center.x + cos(plateauAngle) * pInner, y: center.y + sin(plateauAngle) * pInner))
    ctx.addLine(to: CGPoint(x: center.x + cos(plateauAngle) * pOuter, y: center.y + sin(plateauAngle) * pOuter))
    ctx.strokePath()
    ctx.restoreGState()

    // 3. Recessed central turbine housing
    let chamberR: CGFloat = 216
    ctx.saveGState()
    ctx.addEllipse(in: CGRect(x: center.x - chamberR, y: center.y - chamberR, width: chamberR * 2, height: chamberR * 2))
    let chColors = [
        CGColor(red: 0.035, green: 0.040, blue: 0.058, alpha: 1.0),
        CGColor(red: 0.088, green: 0.102, blue: 0.135, alpha: 1.0),
    ] as CFArray
    let chGrad = CGGradient(colorsSpace: cs, colors: chColors, locations: [0.0, 1.0])!
    ctx.clip()
    ctx.drawLinearGradient(
        chGrad,
        start: CGPoint(x: center.x, y: center.y + chamberR),
        end: CGPoint(x: center.x, y: center.y - chamberR),
        options: []
    )
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addEllipse(in: CGRect(x: center.x - chamberR, y: center.y - chamberR, width: chamberR * 2, height: chamberR * 2))
    ctx.setStrokeColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.10))
    ctx.setLineWidth(3.0)
    ctx.strokePath()
    ctx.restoreGState()

    // 4. Precision 3-vane architectural impeller (sleek swept turbine blades, tight balanced negative space)
    for i in 0..<3 {
        let baseAngle = (CGFloat(i) * 120.0 + 90.0) * .pi / 180.0
        ctx.saveGState()
        ctx.translateBy(x: center.x, y: center.y)
        ctx.rotate(by: baseAngle)

        // Sleek swept crescent-impeller vane hugging the circular chamber at r = 188
        let blade = CGMutablePath()
        // Start on hub perimeter
        blade.move(to: CGPoint(x: -16, y: 44))
        // Leading edge sweeps gracefully outward and clockwise toward outer rim
        blade.addCurve(
            to: CGPoint(x: 158, y: 100),
            control1: CGPoint(x: 18, y: 146),
            control2: CGPoint(x: 108, y: 162)
        )
        // Outer rim arc follows chamber curvature tightly
        blade.addCurve(
            to: CGPoint(x: 170, y: 26),
            control1: CGPoint(x: 180, y: 74),
            control2: CGPoint(x: 184, y: 46)
        )
        // Crisp trailing concave curve sweeps cleanly back into the hub
        blade.addCurve(
            to: CGPoint(x: 34, y: 22),
            control1: CGPoint(x: 124, y: 66),
            control2: CGPoint(x: 74, y: 58)
        )
        blade.closeSubpath()

        // Grounding drop shadow
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -8), blur: 16, color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.60))
        ctx.addPath(blade)
        ctx.setFillColor(CGColor(red: 0.72, green: 0.77, blue: 0.84, alpha: 1.0))
        ctx.fillPath()
        ctx.restoreGState()

        // Machined silver-platinum metallic gradient
        ctx.saveGState()
        ctx.addPath(blade)
        ctx.clip()
        let bladeColors = [
            CGColor(red: 0.97, green: 0.98, blue: 1.00, alpha: 1.0),
            CGColor(red: 0.78, green: 0.82, blue: 0.88, alpha: 1.0),
            CGColor(red: 0.44, green: 0.49, blue: 0.58, alpha: 1.0),
        ] as CFArray
        let bladeGrad = CGGradient(colorsSpace: cs, colors: bladeColors, locations: [0.0, 0.52, 1.0])!
        ctx.drawLinearGradient(
            bladeGrad,
            start: CGPoint(x: 10, y: 148),
            end: CGPoint(x: 168, y: 26),
            options: []
        )
        ctx.restoreGState()

        // Crisp hairline rim catch-light
        ctx.addPath(blade)
        ctx.setStrokeColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.34))
        ctx.setLineWidth(2.0)
        ctx.strokePath()
        ctx.restoreGState()
    }

    // 5. Machined center hub & precision axle cap
    let hubOuter: CGFloat = 56
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -6), blur: 14, color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.65))
    ctx.addEllipse(in: CGRect(x: center.x - hubOuter, y: center.y - hubOuter, width: hubOuter * 2, height: hubOuter * 2))
    ctx.setFillColor(CGColor(red: 0.095, green: 0.110, blue: 0.140, alpha: 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addEllipse(in: CGRect(x: center.x - hubOuter, y: center.y - hubOuter, width: hubOuter * 2, height: hubOuter * 2))
    ctx.setStrokeColor(CGColor(red: 0.88, green: 0.92, blue: 0.98, alpha: 0.48))
    ctx.setLineWidth(4.0)
    ctx.strokePath()
    ctx.restoreGState()

    let hubInner: CGFloat = 22
    ctx.saveGState()
    ctx.addEllipse(in: CGRect(x: center.x - hubInner, y: center.y - hubInner, width: hubInner * 2, height: hubInner * 2))
    let pinColors = [
        CGColor(red: 0.99, green: 0.995, blue: 1.0, alpha: 1.0),
        CGColor(red: 0.60, green: 0.70, blue: 0.80, alpha: 1.0),
    ] as CFArray
    let pinGrad = CGGradient(colorsSpace: cs, colors: pinColors, locations: [0.0, 1.0])!
    ctx.clip()
    ctx.drawLinearGradient(
        pinGrad,
        start: CGPoint(x: center.x, y: center.y + hubInner),
        end: CGPoint(x: center.x, y: center.y - hubInner),
        options: []
    )
    ctx.restoreGState()

    // 6. Machined inner hairline rim around the squircle
    ctx.saveGState()
    ctx.addPath(makeSquirclePath(in: iconRect.insetBy(dx: 1.5, dy: 1.5), radius: 184.5))
    ctx.setStrokeColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.14))
    ctx.setLineWidth(3.0)
    ctx.strokePath()
    ctx.restoreGState()

    ctx.restoreGState()
    return ctx.makeImage()!
}

func writePNG(_ image: CGImage, to url: URL) throws {
    let rep = NSBitmapImageRep(cgImage: image)
    guard let data = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "render-icon", code: 1)
    }
    try data.write(to: url)
}

let args = CommandLine.arguments
guard args.count >= 2 else {
    fputs("usage: render-icon.swift <output.icns> [preview.png]\n", stderr)
    exit(1)
}
let outIcns = URL(fileURLWithPath: args[1])
let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory())
    .appendingPathComponent("Anemokey-\(ProcessInfo.processInfo.processIdentifier).iconset")

try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmpDir) }

let specs: [(String, Int)] = [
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

var cache: [Int: CGImage] = [:]
for (name, px) in specs {
    let img = cache[px] ?? renderIcon(size: px)
    cache[px] = img
    try writePNG(img, to: tmpDir.appendingPathComponent(name))
}

if args.count >= 3, let previewImg = cache[512] {
    try writePNG(previewImg, to: URL(fileURLWithPath: args[2]))
}

let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
proc.arguments = ["-c", "icns", "-o", outIcns.path, tmpDir.path]
try proc.run()
proc.waitUntilExit()
if proc.terminationStatus != 0 {
    fputs("iconutil failed with status \(proc.terminationStatus)\n", stderr)
    exit(proc.terminationStatus)
}
