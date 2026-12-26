import AppKit
import CoreGraphics
import Foundation

let args = CommandLine.arguments
let outPath = args.count > 1 ? args[1] : "/tmp/AppIcon.png"
let size = 1024

let colorSpace = CGColorSpaceCreateDeviceRGB()
guard let ctx = CGContext(
    data: nil,
    width: size,
    height: size,
    bitsPerComponent: 8,
    bytesPerRow: size * 4,
    space: colorSpace,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
) else {
    exit(1)
}

let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
NSGraphicsContext.current = nsCtx

// Apple White (#F5F5F7) squircle base with subtle top glass sheen
let fullRect = CGRect(x: 40, y: 40, width: size - 80, height: size - 80)
let bgPath = NSBezierPath(roundedRect: fullRect, xRadius: 215, yRadius: 215)
let bgGrad = NSGradient(
    starting: NSColor(calibratedRed: 0.961, green: 0.961, blue: 0.969, alpha: 1.0), // #F5F5F7
    ending: NSColor(calibratedRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
)!
bgGrad.draw(in: bgPath, angle: 90)

NSColor(calibratedWhite: 0.0, alpha: 0.08).setStroke()
bgPath.lineWidth = 8
bgPath.stroke()

// Subtle secondary glass bubble behind
let backBubble = NSBezierPath(roundedRect: CGRect(x: 345, y: 425, width: 410, height: 280), xRadius: 88, yRadius: 88)
NSColor(calibratedRed: 0.114, green: 0.114, blue: 0.122, alpha: 0.09).setFill()
backBubble.fill()

// Iconic Apple Black (#1D1D1F) main bubble silhouette
let frontRect = CGRect(x: 235, y: 290, width: 510, height: 350)
let frontBubble = NSBezierPath(roundedRect: frontRect, xRadius: 108, yRadius: 108)
let inkGrad = NSGradient(
    starting: NSColor(calibratedRed: 0.114, green: 0.114, blue: 0.122, alpha: 1.0), // #1D1D1F
    ending: NSColor(calibratedRed: 0.173, green: 0.173, blue: 0.180, alpha: 1.0)   // #2C2C2E
)!
inkGrad.draw(in: frontBubble, angle: 90)

let tail = NSBezierPath()
tail.move(to: CGPoint(x: 325, y: 310))
tail.line(to: CGPoint(x: 248, y: 225))
tail.line(to: CGPoint(x: 412, y: 295))
tail.close()
NSColor(calibratedRed: 0.114, green: 0.114, blue: 0.122, alpha: 1.0).setFill()
tail.fill()

// Three Apple White (#F5F5F7) dots inside bubble
let dotY: CGFloat = 450
let dotR: CGFloat = 27
NSColor(calibratedRed: 0.961, green: 0.961, blue: 0.969, alpha: 0.98).setFill()
for dx in [-108.0, 0.0, 108.0] {
    let cx = 490.0 + dx
    let dot = NSBezierPath(ovalIn: CGRect(x: cx - dotR, y: dotY - dotR, width: dotR * 2, height: dotR * 2))
    dot.fill()
}

let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
if let png = rep.representation(using: .png, properties: [:]) {
    try? png.write(to: URL(fileURLWithPath: outPath))
}
