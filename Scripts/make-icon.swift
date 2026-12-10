#!/usr/bin/env swift
// Draws the app icon and writes Resources/AppIcon.icns.
// Run from the repository root: swift Scripts/make-icon.swift
import AppKit

func drawIcon(size: CGFloat) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size),
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let scale = size / 1024
    let context = NSGraphicsContext.current!.cgContext
    context.scaleBy(x: scale, y: scale)

    // The standard macOS icon shape: an 824 pt rounded square centred on a 1024 pt canvas.
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let shape = CGPath(roundedRect: body, cornerWidth: 186, cornerHeight: 186, transform: nil)

    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: NSColor.black.withAlphaComponent(0.3).cgColor)
    context.addPath(shape)
    context.setFillColor(NSColor.black.cgColor)
    context.fillPath()
    context.restoreGState()

    context.saveGState()
    context.addPath(shape)
    context.clip()
    let background = CGGradient(
        colorsSpace: CGColorSpaceCreateDeviceRGB(),
        colors: [
            NSColor(red: 0.27, green: 0.29, blue: 0.33, alpha: 1).cgColor,
            NSColor(red: 0.09, green: 0.10, blue: 0.12, alpha: 1).cgColor,
        ] as CFArray,
        locations: [0, 1]
    )!
    context.drawLinearGradient(background, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])

    // Three faders at different heights.
    let levels: [CGFloat] = [0.72, 0.38, 0.58]
    let trackWidth: CGFloat = 44
    let trackBottom: CGFloat = 270
    let trackHeight: CGFloat = 484
    let accent = [
        NSColor(red: 0.25, green: 0.62, blue: 1.0, alpha: 1).cgColor,
        NSColor(red: 0.04, green: 0.42, blue: 0.96, alpha: 1).cgColor,
    ]
    for (index, level) in levels.enumerated() {
        let centerX = 512 + CGFloat(index - 1) * 196
        let track = CGRect(x: centerX - trackWidth / 2, y: trackBottom, width: trackWidth, height: trackHeight)
        context.addPath(CGPath(roundedRect: track, cornerWidth: trackWidth / 2, cornerHeight: trackWidth / 2, transform: nil))
        context.setFillColor(NSColor.white.withAlphaComponent(0.16).cgColor)
        context.fillPath()

        let knobY = trackBottom + trackHeight * level
        let fill = CGRect(x: track.minX, y: trackBottom, width: trackWidth, height: knobY - trackBottom)
        context.saveGState()
        context.addPath(CGPath(roundedRect: fill, cornerWidth: trackWidth / 2, cornerHeight: trackWidth / 2, transform: nil))
        context.clip()
        let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: accent as CFArray, locations: [0, 1])!
        context.drawLinearGradient(gradient, start: CGPoint(x: centerX, y: knobY), end: CGPoint(x: centerX, y: trackBottom), options: [])
        context.restoreGState()

        let knob = CGRect(x: centerX - 62, y: knobY - 62, width: 124, height: 124)
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: -8), blur: 20, color: NSColor.black.withAlphaComponent(0.45).cgColor)
        context.setFillColor(NSColor.white.cgColor)
        context.fillEllipse(in: knob)
        context.restoreGState()
    }
    context.restoreGState()
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

let iconset = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("AppIcon.iconset")
try? FileManager.default.removeItem(at: iconset)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for points in [16, 32, 128, 256, 512] {
    for factor in [1, 2] {
        let rep = drawIcon(size: CGFloat(points * factor))
        let name = factor == 1 ? "icon_\(points)x\(points).png" : "icon_\(points)x\(points)@2x.png"
        try rep.representation(using: .png, properties: [:])!.write(to: iconset.appendingPathComponent(name))
    }
}
let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconset.path, "-o", "Resources/AppIcon.icns"]
try iconutil.run()
iconutil.waitUntilExit()
try drawIcon(size: 256).representation(using: .png, properties: [:])!
    .write(to: URL(fileURLWithPath: "docs/icon.png"))
print("Wrote Resources/AppIcon.icns and docs/icon.png")
