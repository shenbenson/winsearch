import AppKit

guard CommandLine.arguments.count >= 2 else {
    fputs("usage: icongen <output-iconset-dir>\n", stderr)
    exit(2)
}
let outDir = CommandLine.arguments[1]
try FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

func renderPNG(_ size: Int) throws -> Data {
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                     colorSpaceName: .calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0) else {
        throw NSError(domain: "icongen", code: 1)
    }
    rep.size = NSSize(width: size, height: size)
    guard let context = NSGraphicsContext(bitmapImageRep: rep) else {
        throw NSError(domain: "icongen", code: 2)
    }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    let cg = context.cgContext

    let tile = CGRect(x: 0, y: 0, width: size, height: size)
        .insetBy(dx: CGFloat(size) * 0.045, dy: CGFloat(size) * 0.045)
    let radius = tile.width * 0.225
    cg.addPath(CGPath(roundedRect: tile, cornerWidth: radius, cornerHeight: radius, transform: nil))
    cg.clip()

    let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: [
        CGColor(red: 0.165, green: 0.196, blue: 0.259, alpha: 1),
        CGColor(red: 0.063, green: 0.078, blue: 0.118, alpha: 1),
    ] as CFArray, locations: [0.0, 1.0])!
    cg.drawLinearGradient(gradient,
                          start: CGPoint(x: tile.midX, y: tile.maxY),
                          end: CGPoint(x: tile.midX, y: tile.minY),
                          options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])

    // glass sheen across the upper half
    cg.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.08))
    cg.fillEllipse(in: CGRect(x: tile.minX - tile.width * 0.25,
                              y: tile.minY + tile.height * 0.55,
                              width: tile.width * 1.5,
                              height: tile.height * 0.62))

    // magnifier: lens + handle
    let w = tile.width
    let lensCenter = CGPoint(x: tile.minX + w * 0.44, y: tile.minY + w * 0.56)
    let lensRadius = w * 0.24
    cg.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.14))
    cg.fillEllipse(in: CGRect(x: lensCenter.x - lensRadius, y: lensCenter.y - lensRadius,
                              width: lensRadius * 2, height: lensRadius * 2))
    cg.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.95))
    cg.setLineWidth(w * 0.075)
    cg.setLineCap(.round)
    cg.strokeEllipse(in: CGRect(x: lensCenter.x - lensRadius, y: lensCenter.y - lensRadius,
                                width: lensRadius * 2, height: lensRadius * 2))
    let direction = CGFloat(Double.pi / 4)
    let start = CGPoint(x: lensCenter.x + lensRadius * cos(direction),
                        y: lensCenter.y - lensRadius * sin(direction))
    let end = CGPoint(x: start.x + w * 0.20 * cos(direction),
                      y: start.y - w * 0.20 * sin(direction))
    cg.move(to: start)
    cg.addLine(to: end)
    cg.strokePath()

    NSGraphicsContext.restoreGraphicsState()
    guard let data = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "icongen", code: 3)
    }
    return data
}

let spec: [(size: Int, names: [String])] = [
    (16,   ["icon_16x16.png"]),
    (32,   ["icon_16x16@2x.png", "icon_32x32.png"]),
    (64,   ["icon_32x32@2x.png"]),
    (128,  ["icon_128x128.png"]),
    (256,  ["icon_128x128@2x.png", "icon_256x256.png"]),
    (512,  ["icon_256x256@2x.png", "icon_512x512.png"]),
    (1024, ["icon_512x512@2x.png"]),
]

for entry in spec {
    let data = try renderPNG(entry.size)
    for name in entry.names {
        try data.write(to: URL(fileURLWithPath: outDir).appendingPathComponent(name))
    }
}
print("iconset written to \(outDir)")
