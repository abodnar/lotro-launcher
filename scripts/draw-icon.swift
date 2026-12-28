// Sets LOTRO's ring on a Mac icon tile. Usage: swift draw-icon.swift <the game's icon.ico> <folder.iconset>
// With --plain in place of the icon, it draws a simple play sign instead.
import AppKit

let source = CommandLine.arguments[1], folder = URL(filePath: CommandLine.arguments[2])
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
let space = CGColorSpace(name: CGColorSpace.sRGB)!

func canvas(_ width: Int, _ height: Int) -> CGContext {
    CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
}

func color(_ hex: Int, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: alpha)
}

/// The ring without its halo, which was made for a light desktop and looks dirty on a dark tile.
func withoutHalo(_ image: CGImage) -> CGImage {
    let c = canvas(image.width, image.height), count = image.width * image.height
    c.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    let pixels = c.data!.bindMemory(to: UInt8.self, capacity: count * 4)
    for i in 0..<count {
        let alpha = Double(pixels[i * 4 + 3]) / 255
        let scale = min(max((alpha - 0.8) / 0.2, 0), 1) / max(alpha, 0.001)
        for channel in 0..<4 { pixels[i * 4 + channel] = UInt8(min(Double(pixels[i * 4 + channel]) * scale, 255)) }
    }
    return c.makeImage()!
}

func readRing() -> CGImage {
    guard let file = CGImageSourceCreateWithURL(URL(filePath: source) as CFURL, nil),
          let original = (0..<CGImageSourceGetCount(file)).compactMap({ CGImageSourceCreateImageAtIndex(file, $0, nil) }).max(by: { $0.width < $1.width })
    else {
        print("No picture could be read from \(source)")
        exit(1)
    }
    return withoutHalo(original)
}

func playSign() -> CGImage {
    let c = canvas(660, 660)
    c.addLines(between: [CGPoint(x: 220, y: 150), CGPoint(x: 220, y: 510), CGPoint(x: 520, y: 330)])
    c.setFillColor(color(0xFFD27A))
    c.fillPath()
    return c.makeImage()!
}

let sign = source == "--plain" ? playSign() : readRing()

func glow(_ c: CGContext, _ colors: [CGColor], radius: CGFloat) {
    let gradient = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: nil)!, center = CGPoint(x: 512, y: 512)
    c.drawRadialGradient(gradient, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: .drawsAfterEndLocation)
}

/// Drawn on a 1024-point canvas, with the margins macOS icons use.
/// Shadows ignore the canvas's scale, so they need `scale` themselves.
func draw(_ c: CGContext, scale: CGFloat) {
    let tile = CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824), cornerWidth: 185, cornerHeight: 185, transform: nil)
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -10 * scale), blur: 24 * scale, color: color(0, 0.35))
    c.addPath(tile)
    c.setFillColor(color(0x0B1018))
    c.fillPath()
    c.restoreGState()
    c.addPath(tile)
    c.clip()
    glow(c, [color(0x34465E), color(0x0B1018)], radius: 600)
    glow(c, [color(0xFFB020, 0.42), color(0xFFB020, 0)], radius: 400)
    c.interpolationQuality = .high
    c.setShadow(offset: CGSize(width: 0, height: -14 * scale), blur: 30 * scale, color: color(0, 0.6))
    c.draw(sign, in: CGRect(x: 182, y: 182, width: 660, height: 660))
}

for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let c = canvas(size * scale, size * scale)
        let ratio = CGFloat(size * scale) / 1024
        c.scaleBy(x: ratio, y: ratio)
        draw(c, scale: ratio)
        let png = NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])!
        try png.write(to: folder.appending(path: "icon_\(size)x\(size)\(scale == 2 ? "@2x" : "").png"))
    }
}
