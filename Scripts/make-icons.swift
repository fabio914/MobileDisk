// Draws MobileDisk's app icons: a hard drive floating in front of a soft gradient.
//
//   swift Scripts/make-icons.swift
//
// Writes the iOS icon, the visionOS layers (gradient at the back, drive in front) and the
// macOS icon sizes into the asset catalogs. Change the drawing here and run it again.
import AppKit
import CoreGraphics
import Foundation

let size = 1024
let space = CGColorSpace(name: CGColorSpace.displayP3)!

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: space, components: [
        CGFloat((hex >> 16) & 0xFF) / 255, CGFloat((hex >> 8) & 0xFF) / 255, CGFloat(hex & 0xFF) / 255, alpha,
    ])!
}

func gradient(_ stops: [(UInt32, CGFloat, CGFloat)]) -> CGGradient {
    CGGradient(colorsSpace: space, colors: stops.map { color($0.0, $0.1) } as CFArray, locations: stops.map(\.2))!
}

func canvas(_ width: Int = size, _ height: Int = size) -> CGContext {
    CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
}

func save(_ image: CGImage, _ path: String) {
    let url = URL(fileURLWithPath: path)
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, image, nil)
    CGImageDestinationFinalize(destination)
}

// MARK: - Layers (CG coordinates: origin at the bottom left)

/// The soft gradient and a gentle glow behind the drive.
func drawBackground(_ c: CGContext) {
    let full = CGRect(x: 0, y: 0, width: size, height: size)
    c.saveGState()
    c.clip(to: full)
    // Periwinkle at the top left, through lavender, to light blue at the bottom right.
    c.drawLinearGradient(gradient([(0x8FB4FF, 1, 0), (0xB9B6F7, 1, 0.5), (0xBEE6FF, 1, 1)]),
                         start: CGPoint(x: 0, y: CGFloat(size)), end: CGPoint(x: CGFloat(size), y: 0), options: [])
    // A light glow behind the drive.
    c.drawRadialGradient(gradient([(0xFFFFFF, 0.55, 0), (0xFFFFFF, 0, 1)]),
                         startCenter: CGPoint(x: 512, y: 512), startRadius: 0,
                         endCenter: CGPoint(x: 512, y: 512), endRadius: 470, options: [])
    c.restoreGState()
}

/// The drive: a rounded aluminium body, a darker front panel, a USB-C port and an activity light.
func drawDrive(_ c: CGContext) {
    let body = CGRect(x: 197, y: 362, width: 630, height: 300)
    let radius: CGFloat = 74
    let bodyPath = CGPath(roundedRect: body, cornerWidth: radius, cornerHeight: radius, transform: nil)

    // A soft shadow right under the body, for depth.
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -26), blur: 60, color: color(0x241C4A, 0.35))
    c.addPath(bodyPath)
    c.setFillColor(color(0xD9DEE8))
    c.fillPath()
    c.restoreGState()

    // Body: brushed silver, light at the top.
    c.saveGState()
    c.addPath(bodyPath)
    c.clip()
    c.drawLinearGradient(gradient([(0xFBFCFE, 1, 0), (0xE6EAF2, 1, 0.45), (0xCDD3DF, 1, 1)]),
                         start: CGPoint(x: 0, y: body.maxY), end: CGPoint(x: 0, y: body.minY), options: [])

    // Front panel: the lower part, a little darker, with a fine highlight along its top edge.
    let lip = body.minY + body.height * 0.40
    c.drawLinearGradient(gradient([(0xC3CAD7, 1, 0), (0xA9B1C1, 1, 1)]),
                         start: CGPoint(x: 0, y: lip), end: CGPoint(x: 0, y: body.minY), options: [])
    c.setFillColor(color(0xFFFFFF, 0.75))
    c.fill(CGRect(x: body.minX, y: lip - 1, width: body.width, height: 3))
    c.setFillColor(color(0x8E97A8, 0.55))
    c.fill(CGRect(x: body.minX, y: lip - 4, width: body.width, height: 3))

    // A sheen across the top.
    c.drawLinearGradient(gradient([(0xFFFFFF, 0.9, 0), (0xFFFFFF, 0, 1)]),
                         start: CGPoint(x: 0, y: body.maxY), end: CGPoint(x: 0, y: body.maxY - 70), options: [])
    c.restoreGState()

    // Outline.
    c.addPath(bodyPath)
    c.setStrokeColor(color(0x7D869A, 0.45))
    c.setLineWidth(3)
    c.strokePath()

    // USB-C port on the front panel.
    let port = CGRect(x: 268, y: 397, width: 92, height: 26)
    let portPath = CGPath(roundedRect: port, cornerWidth: 13, cornerHeight: 13, transform: nil)
    c.addPath(portPath)
    c.setFillColor(color(0x3A3F4C))
    c.fillPath()
    c.addPath(CGPath(roundedRect: port.insetBy(dx: 16, dy: 9), cornerWidth: 4, cornerHeight: 4, transform: nil))
    c.setFillColor(color(0x6B7385))
    c.fillPath()

    // Activity light: a glowing teal dot.
    let led = CGPoint(x: 752, y: 410)
    c.drawRadialGradient(gradient([(0x5CF2D6, 0.55, 0), (0x5CF2D6, 0, 1)]),
                         startCenter: led, startRadius: 0, endCenter: led, endRadius: 46, options: [])
    c.addEllipse(in: CGRect(x: led.x - 15, y: led.y - 15, width: 30, height: 30))
    c.setFillColor(color(0x2FD8B8))
    c.fillPath()
    c.addEllipse(in: CGRect(x: led.x - 7, y: led.y - 1, width: 12, height: 10))
    c.setFillColor(color(0xFFFFFF, 0.8))
    c.fillPath()
}

// MARK: - Output

let root = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : FileManager.default.currentDirectoryPath

let back = canvas()
drawBackground(back)
let backImage = back.makeImage()!

let front = canvas()
drawDrive(front)
let frontImage = front.makeImage()!

let flat = canvas()
flat.draw(backImage, in: CGRect(x: 0, y: 0, width: size, height: size))
flat.draw(frontImage, in: CGRect(x: 0, y: 0, width: size, height: size))
let flatImage = flat.makeImage()!

// iOS and iPadOS: one full-bleed 1024 image; the system rounds the corners.
let ios = root + "/App/Assets.xcassets/AppIcon.appiconset"
save(flatImage, ios + "/icon-1024.png")

// visionOS: the gradient at the back, the drive in front (it floats, with parallax).
let vision = root + "/App/Assets.xcassets/AppIcon-visionOS.solidimagestack"
save(backImage, vision + "/Back.solidimagestacklayer/Content.imageset/back.png")
save(frontImage, vision + "/Front.solidimagestacklayer/Content.imageset/front.png")

// macOS: the artwork inside the standard rounded square (824 of 1024, with margins and a
// shadow), at every size.
let mac = canvas()
let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
let tilePath = CGPath(roundedRect: tile, cornerWidth: 185, cornerHeight: 185, transform: nil)
mac.saveGState()
mac.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: color(0x000000, 0.3))
mac.addPath(tilePath)
mac.setFillColor(color(0xB9B6F7))
mac.fillPath()
mac.restoreGState()
mac.addPath(tilePath)
mac.clip()
mac.draw(flatImage, in: tile)
let macImage = mac.makeImage()!
let macFolder = root + "/MacApp/Assets.xcassets/AppIcon.appiconset"
for pixels in [16, 32, 64, 128, 256, 512, 1024] {
    let small = canvas(pixels, pixels)
    small.interpolationQuality = .high
    small.draw(macImage, in: CGRect(x: 0, y: 0, width: pixels, height: pixels))
    save(small.makeImage()!, macFolder + "/icon-\(pixels).png")
}
print("Icons written under \(root)")
