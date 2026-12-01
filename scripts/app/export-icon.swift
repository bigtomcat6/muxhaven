import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Export the approved opaque artwork with a consistent macOS tile mask.
// Run through scripts/app/export-icon.sh to also regenerate the packaged ICNS.
guard CommandLine.arguments.count == 3 else {
    fatalError("Usage: export-icon.swift <master.png> <output.iconset>")
}
let sourceURL = URL(fileURLWithPath: CommandLine.arguments[1])
let outputURL = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
      let artwork = CGImageSourceCreateImageAtIndex(source, 0, nil),
      artwork.width == artwork.height else {
    fatalError("Expected a readable square master image")
}
try FileManager.default.createDirectory(at: outputURL, withIntermediateDirectories: true)
let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = points * scale
        guard let context = CGContext(
            data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
            bytesPerRow: pixels * 4, space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { fatalError("Cannot create icon bitmap") }
        context.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
        let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
        let mask = CGPath(roundedRect: tile, cornerWidth: 181, cornerHeight: 181, transform: nil)
        context.addPath(mask)
        context.clip()
        context.interpolationQuality = .high
        context.draw(artwork, in: tile)
        guard let image = context.makeImage() else { fatalError("Cannot render icon") }
        let suffix = scale == 2 ? "@2x" : ""
        let destinationURL = outputURL.appendingPathComponent("icon_\(points)x\(points)\(suffix).png")
        guard let destination = CGImageDestinationCreateWithURL(
            destinationURL as CFURL, UTType.png.identifier as CFString, 1, nil
        ) else { fatalError("Cannot create PNG destination") }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { fatalError("Cannot save PNG") }
    }
}
