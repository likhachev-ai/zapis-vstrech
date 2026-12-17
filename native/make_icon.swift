// Рисует иконку: красная точка записи между двумя дугами - «я» слева, «собеседники» справа.
// Запуск: swiftc native/make_icon.swift -o build/make_icon && build/make_icon build/AppIcon.iconset
import AppKit

let out = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "native/AppIcon.iconset")
try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255, blue: CGFloat(hex & 0xff) / 255, alpha: a)
}

func render(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px)

    // Плитка в сетке иконок macOS: поле 10%, скругление ~22%.
    let tile = NSRect(x: s * 0.1, y: s * 0.1, width: s * 0.8, height: s * 0.8)
    let path = NSBezierPath(roundedRect: tile, xRadius: s * 0.18, yRadius: s * 0.18)
    NSGradient(starting: rgb(0x1f2640), ending: rgb(0x10131f))!.draw(in: path, angle: -90)

    let c = NSPoint(x: s * 0.5, y: s * 0.5)
    // Мягкое свечение под точкой.
    NSGradient(colors: [rgb(0xff4d4d, 0.35), rgb(0xff4d4d, 0)])!
        .draw(in: NSBezierPath(ovalIn: NSRect(x: c.x - s * 0.2, y: c.y - s * 0.2, width: s * 0.4, height: s * 0.4)), relativeCenterPosition: .zero)
    rgb(0xff453a).setFill()
    let r = s * 0.1
    NSBezierPath(ovalIn: NSRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)).fill()

    // Дуги звука: две слева (тёплые - мой голос), две справа (холодные - собеседники).
    let lw = max(1, s * 0.022)
    for (i, radius) in [s * 0.17, s * 0.245].enumerated() {
        for (start, color) in [(CGFloat(135), rgb(0xf2a93b, i == 0 ? 0.95 : 0.6)), (CGFloat(-45), rgb(0x6fb6ff, i == 0 ? 0.95 : 0.6))] {
            let arc = NSBezierPath()
            arc.appendArc(withCenter: c, radius: radius, startAngle: start, endAngle: start + 90)
            arc.lineWidth = lw
            arc.lineCapStyle = .round
            color.setStroke()
            arc.stroke()
        }
    }

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for (name, px) in [("16x16", 16), ("16x16@2x", 32), ("32x32", 32), ("32x32@2x", 64), ("128x128", 128),
                   ("128x128@2x", 256), ("256x256", 256), ("256x256@2x", 512), ("512x512", 512), ("512x512@2x", 1024)] {
    try! render(px).write(to: out.appendingPathComponent("icon_\(name).png"))
}
print("ok", out.path)
