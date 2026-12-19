import AppKit

guard CommandLine.arguments.count == 4 else {
    fatalError("Usage: background.swift <image.png> <minimum macOS> <product name>")
}
let output = URL(fileURLWithPath: CommandLine.arguments[1])
let minimum = CommandLine.arguments[2]
let product = CommandLine.arguments[3]
let width = 680
let height = 410
guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                    isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0,
                                    bitsPerPixel: 0),
      let context = NSGraphicsContext(bitmapImageRep: bitmap) else {
    fatalError("无法创建安装背景")
}

func text(_ title: String, top: CGFloat, size: CGFloat, weight: NSFont.Weight, color: NSColor) {
    let style = NSMutableParagraphStyle()
    style.alignment = .center
    let line = NSAttributedString(string: title, attributes: [
        .font: NSFont.systemFont(ofSize: size, weight: weight),
        .foregroundColor: color,
        .paragraphStyle: style,
    ])
    let lineHeight = ceil(line.size().height)
    line.draw(in: NSRect(x: 26, y: CGFloat(height) - top - lineHeight,
                       width: CGFloat(width - 52), height: lineHeight))
}

let ink = NSColor(srgbRed: 0.07, green: 0.15, blue: 0.26, alpha: 1)
let secondary = NSColor(srgbRed: 0.25, green: 0.35, blue: 0.47, alpha: 1)
let accent = NSColor(srgbRed: 0.13, green: 0.39, blue: 0.73, alpha: 1)
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = context
NSGradient(starting: NSColor(srgbRed: 0.98, green: 0.99, blue: 1, alpha: 1),
           ending: NSColor(srgbRed: 0.88, green: 0.93, blue: 0.98, alpha: 1))?
    .draw(in: NSRect(x: 0, y: 0, width: width, height: height), angle: -90)

text(product, top: 42, size: 29, weight: .semibold, color: ink)
text("Apple Silicon · macOS \(minimum)+", top: 86, size: 13, weight: .medium, color: secondary)

// Align the arrow with the native icons' 191-point Finder positions.
let y = CGFloat(height - 191)
let arrow = NSBezierPath()
arrow.lineWidth = 3
arrow.lineCapStyle = .round
arrow.lineJoinStyle = .round
arrow.move(to: NSPoint(x: 305, y: y))
arrow.line(to: NSPoint(x: 375, y: y))
arrow.move(to: NSPoint(x: 362, y: y + 11))
arrow.line(to: NSPoint(x: 375, y: y))
arrow.line(to: NSPoint(x: 362, y: y - 11))
accent.setStroke()
arrow.stroke()

text("将应用拖到右侧的「应用程序」", top: 296, size: 17, weight: .semibold, color: ink)
text("首次使用需 Python 3.14。图文模型和推理库可按需安装。", top: 334, size: 13,
     weight: .regular, color: secondary)
NSGraphicsContext.restoreGraphicsState()

guard let png = bitmap.representation(using: .png, properties: [:]) else {
    fatalError("无法写入安装背景")
}
try png.write(to: output, options: .atomic)
