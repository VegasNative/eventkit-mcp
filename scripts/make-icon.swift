// Draws the extension icon (mcpb/icon.png, 512x512): an original calendar
// glyph, deliberately unlike Apple's Calendar icon so it can't be mistaken
// for Apple's app. Rerun after changing the design:
//
//   swift scripts/make-icon.swift mcpb/icon.png

import AppKit

let size: CGFloat = 512
let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "mcpb/icon.png"

func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size),
                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

// Background: a deep teal tile.
let tile = NSBezierPath(roundedRect: NSRect(x: 16, y: 16, width: size - 32, height: size - 32), xRadius: 104, yRadius: 104)
NSGradient(starting: rgb(0x14746F), ending: rgb(0x0B3D4F))!.draw(in: tile, angle: -90)

// The calendar page.
let page = NSRect(x: 104, y: 92, width: 304, height: 300)
let pagePath = NSBezierPath(roundedRect: page, xRadius: 36, yRadius: 36)
rgb(0xF4F1EA).setFill()
pagePath.fill()

// Header band across the top of the page, in amber.
NSGraphicsContext.saveGraphicsState()
pagePath.addClip()
rgb(0xF2A93B).setFill()
NSRect(x: page.minX, y: page.maxY - 78, width: page.width, height: 78).fill()
NSGraphicsContext.restoreGraphicsState()

// Two binding rings above the header.
for x in [page.minX + 82, page.maxX - 82] {
    let ring = NSBezierPath(roundedRect: NSRect(x: x - 14, y: page.maxY - 40, width: 28, height: 70), xRadius: 14, yRadius: 14)
    rgb(0x0B3D4F).setFill()
    ring.fill()
}

// A 4 x 3 grid of day dots; one is marked, as an event.
let cols = 4, rows = 3
let gridLeft = page.minX + 52, gridTop = page.maxY - 122
let stepX = (page.width - 104) / CGFloat(cols - 1), stepY: CGFloat = 70
for r in 0..<rows {
    for c in 0..<cols {
        let center = NSPoint(x: gridLeft + CGFloat(c) * stepX, y: gridTop - CGFloat(r) * stepY)
        let marked = (r == 1 && c == 2)
        let radius: CGFloat = marked ? 26 : 15
        let dot = NSBezierPath(ovalIn: NSRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
        (marked ? rgb(0x14746F) : rgb(0x9FB3B8)).setFill()
        dot.fill()
    }
}

NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
print("wrote \(out)")
