import CoreGraphics
import Foundation
import ImageIO

// Draws the FreeSky app icon at every size an .iconset needs. scripts/build.sh runs it:
//   xcrun swift Packaging/Icon.swift build/FreeSky.iconset
//
// A cursor on an evening-to-day sky gradient: an agent pointing at things on screen.

let arguments = CommandLine.arguments
guard arguments.count == 2 else {
  FileHandle.standardError.write(Data("usage: Icon.swift <output .iconset directory>\n".utf8))
  exit(2)
}
let directory = URL(fileURLWithPath: arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

func color(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat, _ alpha: CGFloat = 1) -> CGColor {
  CGColor(colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, components: [red, green, blue, alpha])!
}

/// A rounded rectangle whose corners ease out of the straight edges, like the shape macOS draws its icons on.
/// Each corner is two cubic curves that meet on the diagonal, so no point has a sudden change in curvature.
func squircle(_ rect: CGRect, radius r: CGFloat) -> CGPath {
  let path = CGMutablePath()
  let reach = r * 0.25, pull = r * 0.316
  func corner(_ at: CGPoint, entering into: CGVector, leaving out: CGVector) {
    let start = CGPoint(x: at.x - into.dx * r, y: at.y - into.dy * r)
    let end = CGPoint(x: at.x + out.dx * r, y: at.y + out.dy * r)
    let middle = CGPoint(x: at.x + (-into.dx + out.dx) * reach, y: at.y + (-into.dy + out.dy) * reach)
    let tangent = CGVector(dx: (into.dx + out.dx) / 1.41421356, dy: (into.dy + out.dy) / 1.41421356)
    path.addCurve(
      to: middle,
      control1: CGPoint(x: start.x + into.dx * pull, y: start.y + into.dy * pull),
      control2: CGPoint(x: middle.x - tangent.dx * pull, y: middle.y - tangent.dy * pull)
    )
    path.addCurve(
      to: end,
      control1: CGPoint(x: middle.x + tangent.dx * pull, y: middle.y + tangent.dy * pull),
      control2: CGPoint(x: end.x - out.dx * pull, y: end.y - out.dy * pull)
    )
  }
  path.move(to: CGPoint(x: rect.minX + r, y: rect.minY))
  path.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
  corner(CGPoint(x: rect.maxX, y: rect.minY), entering: CGVector(dx: 1, dy: 0), leaving: CGVector(dx: 0, dy: 1))
  path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
  corner(CGPoint(x: rect.maxX, y: rect.maxY), entering: CGVector(dx: 0, dy: 1), leaving: CGVector(dx: -1, dy: 0))
  path.addLine(to: CGPoint(x: rect.minX + r, y: rect.maxY))
  corner(CGPoint(x: rect.minX, y: rect.maxY), entering: CGVector(dx: -1, dy: 0), leaving: CGVector(dx: 0, dy: -1))
  path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
  corner(CGPoint(x: rect.minX, y: rect.minY), entering: CGVector(dx: 0, dy: -1), leaving: CGVector(dx: 1, dy: 0))
  path.closeSubpath()
  return path
}

func icon(pixels: Int) -> CGImage? {
  let size = CGFloat(pixels)
  guard let space = CGColorSpace(name: CGColorSpace.sRGB),
        let context = CGContext(
          data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0, space: space,
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
  else { return nil }
  // The icon is described top-down.
  context.translateBy(x: 0, y: size)
  context.scaleBy(x: 1, y: -1)

  // Small icons keep more of the canvas, as macOS's own icons do.
  let margin = size * (pixels < 128 ? 0.06 : 0.10)
  let body = CGRect(x: margin, y: margin, width: size - 2 * margin, height: size - 2 * margin)
  let shape = squircle(body, radius: body.width * 0.225)

  // The plate and its shadow. Shadow offsets are in device space, where y points up.
  context.saveGState()
  context.setShadow(offset: CGSize(width: 0, height: -size * 0.012), blur: size * 0.022, color: color(0, 0, 0, 0.28))
  context.addPath(shape)
  context.setFillColor(color(0.18, 0.56, 0.94))
  context.fillPath()
  context.restoreGState()

  context.saveGState()
  context.addPath(shape)
  context.clip()

  let sky = CGGradient(
    colorsSpace: space, colors: [color(0.06, 0.31, 0.85), color(0.18, 0.56, 0.94), color(0.36, 0.80, 1.0)] as CFArray,
    locations: [0, 0.55, 1]
  )!
  context.drawLinearGradient(sky, start: CGPoint(x: body.midX, y: body.minY), end: CGPoint(x: body.midX, y: body.maxY), options: [])
  let glow = CGGradient(colorsSpace: space, colors: [color(1, 1, 1, 0.26), color(1, 1, 1, 0)] as CFArray, locations: [0, 1])!
  context.drawRadialGradient(
    glow, startCenter: CGPoint(x: body.maxX - body.width * 0.24, y: body.minY + body.height * 0.2), startRadius: 0,
    endCenter: CGPoint(x: body.maxX - body.width * 0.24, y: body.minY + body.height * 0.2), endRadius: body.width * 0.6, options: []
  )

  // The cursor, in a unit box with its tip at the origin.
  let cursor = [(0, 0), (0, 0.68), (0.165, 0.6195), (0.2724, 0.8995), (0.4124, 0.8458), (0.305, 0.5682), (0.505, 0.495)]
  let scale = body.width * 0.56
  let origin = CGPoint(x: body.midX - 0.505 * scale / 2 + body.width * 0.01, y: body.midY - 0.8995 * scale / 2 + body.width * 0.015)
  let arrow = CGMutablePath()
  for (index, point) in cursor.enumerated() {
    let vertex = CGPoint(x: origin.x + CGFloat(point.0) * scale, y: origin.y + CGFloat(point.1) * scale)
    if index == 0 { arrow.move(to: vertex) } else { arrow.addLine(to: vertex) }
  }
  arrow.closeSubpath()

  context.setShadow(offset: CGSize(width: 0, height: -size * 0.012), blur: size * 0.03, color: color(0, 0.09, 0.3, 0.38))
  context.addPath(arrow)
  context.setStrokeColor(color(1, 1, 1))
  context.setLineWidth(scale * 0.025)
  context.setLineJoin(.round)
  context.strokePath()
  context.setShadow(offset: .zero, blur: 0, color: nil)
  context.addPath(arrow)
  context.setFillColor(color(1, 1, 1))
  context.fillPath()
  context.restoreGState()

  return context.makeImage()
}

let variants: [(name: String, pixels: Int)] = [
  ("icon_16x16", 16), ("icon_16x16@2x", 32), ("icon_32x32", 32), ("icon_32x32@2x", 64),
  ("icon_128x128", 128), ("icon_128x128@2x", 256), ("icon_256x256", 256), ("icon_256x256@2x", 512),
  ("icon_512x512", 512), ("icon_512x512@2x", 1024),
]
for variant in variants {
  guard let image = icon(pixels: variant.pixels) else {
    FileHandle.standardError.write(Data("Icon.swift: could not draw \(variant.pixels) px\n".utf8))
    exit(1)
  }
  let url = directory.appendingPathComponent("\(variant.name).png")
  guard let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
    FileHandle.standardError.write(Data("Icon.swift: could not write \(url.path)\n".utf8))
    exit(1)
  }
  CGImageDestinationAddImage(destination, image, nil)
  guard CGImageDestinationFinalize(destination) else {
    FileHandle.standardError.write(Data("Icon.swift: could not finalize \(url.path)\n".utf8))
    exit(1)
  }
}
