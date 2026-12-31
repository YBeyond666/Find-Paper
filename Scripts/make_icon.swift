import AppKit
import CoreGraphics
import Foundation

let destination = URL(fileURLWithPath: CommandLine.arguments[1])
let mark = URL(fileURLWithPath: CommandLine.arguments[2])
let space = CGColorSpace(name: CGColorSpace.sRGB)!

func color(_ rgb: UInt32, opacity: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255,
            green: CGFloat((rgb >> 8) & 255) / 255, blue: CGFloat(rgb & 255) / 255, alpha: opacity)
}

func rounded(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ radius: CGFloat) -> CGPath {
    CGPath(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerWidth: radius, cornerHeight: radius, transform: nil)
}

func fill(_ context: CGContext, _ shape: CGPath, _ ink: CGColor) {
    context.setFillColor(ink)
    context.addPath(shape)
    context.fillPath()
}

func gradient(_ context: CGContext, _ shape: CGPath, _ start: CGColor, _ end: CGColor,
              from: CGPoint, to: CGPoint) {
    context.saveGState()
    context.addPath(shape)
    context.clip()
    let paint = CGGradient(colorsSpace: space, colors: [start, end] as CFArray, locations: [0, 1])!
    context.drawLinearGradient(paint, start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    context.restoreGState()
}

func icon(side: Int) -> Data {
    let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.scaleBy(x: CGFloat(side) / 1024, y: CGFloat(side) / 1024)
    let tile = rounded(82, 82, 860, 860, 201)
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -21), blur: 35, color: color(0x081425, opacity: 0.46))
    fill(context, tile, color(0x12274A))
    context.restoreGState()
    gradient(context, tile, color(0x315FA8), color(0x102748),
             from: CGPoint(x: 250, y: 927), to: CGPoint(x: 790, y: 130))
    context.setStrokeColor(color(0xC4DCFF, opacity: 0.26))
    context.setLineWidth(4)
    context.addPath(rounded(85, 85, 854, 854, 199))
    context.strokePath()

    let back = rounded(347, 294, 397, 500, 46)
    gradient(context, back, color(0xB9DBFC), color(0x5C92D1),
             from: CGPoint(x: 413, y: 790), to: CGPoint(x: 729, y: 315))

    let front = CGMutablePath()
    front.move(to: CGPoint(x: 262, y: 340))
    front.addQuadCurve(to: CGPoint(x: 309, y: 293), control: CGPoint(x: 262, y: 293))
    front.addLine(to: CGPoint(x: 604, y: 293))
    front.addQuadCurve(to: CGPoint(x: 651, y: 340), control: CGPoint(x: 651, y: 293))
    front.addLine(to: CGPoint(x: 651, y: 714))
    front.addLine(to: CGPoint(x: 541, y: 824))
    front.addLine(to: CGPoint(x: 309, y: 824))
    front.addQuadCurve(to: CGPoint(x: 262, y: 777), control: CGPoint(x: 262, y: 824))
    front.closeSubpath()
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -12), blur: 18, color: color(0x0C2440, opacity: 0.42))
    fill(context, front, color(0xF6FAFF))
    context.restoreGState()
    gradient(context, front, color(0xFFFFFF), color(0xDEEEFE),
             from: CGPoint(x: 350, y: 809), to: CGPoint(x: 621, y: 324))
    let fold = CGMutablePath()
    fold.move(to: CGPoint(x: 541, y: 824))
    fold.addLine(to: CGPoint(x: 651, y: 714))
    fold.addLine(to: CGPoint(x: 563, y: 714))
    fold.addQuadCurve(to: CGPoint(x: 541, y: 738), control: CGPoint(x: 541, y: 714))
    fold.closeSubpath()
    fill(context, fold, color(0xA7C9EE))
    let rules: [(CGFloat, CGFloat)] = [(654, 178), (582, 220), (510, 159)]
    for (y, length) in rules {
        fill(context, rounded(327, y, length, 24, 12), color(0x6C95C7, opacity: 0.76))
    }

    let tray = CGMutablePath()
    tray.move(to: CGPoint(x: 236, y: 377))
    tray.addLine(to: CGPoint(x: 318, y: 377))
    tray.addQuadCurve(to: CGPoint(x: 351, y: 359), control: CGPoint(x: 339, y: 377))
    tray.addLine(to: CGPoint(x: 376, y: 327))
    tray.addLine(to: CGPoint(x: 538, y: 327))
    tray.addLine(to: CGPoint(x: 559, y: 358))
    tray.addQuadCurve(to: CGPoint(x: 597, y: 377), control: CGPoint(x: 575, y: 377))
    tray.addLine(to: CGPoint(x: 702, y: 377))
    tray.addQuadCurve(to: CGPoint(x: 748, y: 329), control: CGPoint(x: 748, y: 377))
    tray.addLine(to: CGPoint(x: 727, y: 235))
    tray.addQuadCurve(to: CGPoint(x: 684, y: 201), control: CGPoint(x: 718, y: 201))
    tray.addLine(to: CGPoint(x: 262, y: 201))
    tray.addQuadCurve(to: CGPoint(x: 219, y: 235), control: CGPoint(x: 229, y: 201))
    tray.addLine(to: CGPoint(x: 193, y: 329))
    tray.addQuadCurve(to: CGPoint(x: 236, y: 377), control: CGPoint(x: 186, y: 377))
    tray.closeSubpath()
    gradient(context, tray, color(0x548DEC), color(0x2B579D),
             from: CGPoint(x: 290, y: 402), to: CGPoint(x: 599, y: 201))
    context.addPath(tray)
    context.setStrokeColor(color(0xC5DFFF, opacity: 0.55))
    context.setLineWidth(5)
    context.strokePath()

    let stamp = CGPath(ellipseIn: CGRect(x: 590, y: 275, width: 231, height: 231), transform: nil)
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -15), blur: 23, color: color(0x0C2548, opacity: 0.45))
    fill(context, stamp, color(0x79E7CE))
    context.restoreGState()
    gradient(context, stamp, color(0xACF7DF), color(0x58CDBA),
             from: CGPoint(x: 650, y: 507), to: CGPoint(x: 778, y: 270))
    context.setStrokeColor(color(0x143852))
    context.setLineWidth(24)
    context.setLineCap(.round)
    context.setLineJoin(.round)
    context.move(to: CGPoint(x: 706, y: 446))
    context.addLine(to: CGPoint(x: 706, y: 346))
    context.move(to: CGPoint(x: 660, y: 387))
    context.addLine(to: CGPoint(x: 706, y: 341))
    context.addLine(to: CGPoint(x: 751, y: 387))
    context.strokePath()
    return NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
}

func lengthField(_ length: Int) -> Data {
    var networkOrder = UInt32(length).bigEndian
    return withUnsafeBytes(of: &networkOrder) { Data($0) }
}

let representations = [("icp4", 16), ("icp5", 32), ("icp6", 64), ("ic07", 128),
                       ("ic08", 256), ("ic09", 512), ("ic10", 1024)]
var contents = Data()
for (type, size) in representations {
    let bitmap = icon(side: size)
    contents.append(Data(type.utf8))
    contents.append(lengthField(bitmap.count + 8))
    contents.append(bitmap)
}
var file = Data("icns".utf8)
file.append(lengthField(contents.count + 8))
file.append(contents)
try file.write(to: destination)
try icon(side: 192).write(to: mark)
