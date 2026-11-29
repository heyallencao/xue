import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Draw the Xue icon from geometry so the source of the bundled asset is reproducible.
let side = 1024
let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                        bytesPerRow: 0, space: colorSpace,
                        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!

func color(_ red: Double, _ green: Double, _ blue: Double) -> CGColor {
    CGColor(srgbRed: red, green: green, blue: blue, alpha: 1)
}

func fillRounded(_ bounds: CGRect, radius: CGFloat, with fill: CGColor) {
    context.setFillColor(fill)
    context.addPath(CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil))
    context.fillPath()
}

let gradient = CGGradient(colorsSpace: colorSpace,
                          colors: [color(0.12, 0.36, 0.80), color(0.04, 0.12, 0.36)] as CFArray,
                          locations: [0, 1])!
context.drawLinearGradient(gradient, start: CGPoint(x: 100, y: 1024),
                           end: CGPoint(x: 924, y: 0),
                           options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
fillRounded(CGRect(x: 441, y: 179, width: 142, height: 223), radius: 65,
            with: color(0.95, 0.63, 0.40))
fillRounded(CGRect(x: 294, y: 338, width: 436, height: 505), radius: 148,
            with: color(0.82, 0.91, 1))
fillRounded(CGRect(x: 344, y: 409, width: 55, height: 252), radius: 27,
            with: color(0.97, 0.99, 1))

let output = URL(fileURLWithPath: "iOSApp/XueApp/Assets.xcassets/AppIcon.appiconset/AppIcon1024.png")
let destination = CGImageDestinationCreateWithURL(output as CFURL, UTType.png.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(destination, context.makeImage()!, nil)
guard CGImageDestinationFinalize(destination) else {
    throw CocoaError(.fileWriteUnknown)
}
