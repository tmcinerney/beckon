import AppKit

// Draw a local preview icon with the same numbered-key layout as the window.
let folder = URL(fileURLWithPath: CommandLine.arguments[1])
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let side = points * scale
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side,
                                      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                      colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let context = NSGraphicsContext(bitmapImageRep: bitmap)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        let factor = CGFloat(side) / 128
        context.cgContext.scaleBy(x: factor, y: factor)
        let shell = NSBezierPath(roundedRect: NSRect(x: 9, y: 9, width: 110, height: 110), xRadius: 24, yRadius: 24)
        NSGradient(starting: NSColor(white: 0.32, alpha: 1), ending: NSColor(white: 0.06, alpha: 1))!
            .draw(in: shell, angle: -90)
        for i in 0..<16 {
            let cell = NSRect(x: 20 + (i % 4) * 23, y: 89 - (i / 4) * 23, width: 19, height: 19)
            let key = [0, 3, 12].contains(i) ? NSBezierPath(ovalIn: cell) :
                NSBezierPath(roundedRect: cell, xRadius: 5, yRadius: 5)
            let color: NSColor = i == 1 ? .systemBlue :
                [2, 4, 5, 6, 7].contains(i) ? .white : NSColor(white: 0.52, alpha: 1)
            color.setFill()
            key.fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        let file = "icon_\(points)x\(points)" + (scale == 2 ? "@2x" : "") + ".png"
        try bitmap.representation(using: .png, properties: [:])!.write(to: folder.appendingPathComponent(file))
    }
}
