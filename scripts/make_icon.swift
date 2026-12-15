import AppKit

// 红色圆角方块 + 白圈红点，与设计稿一致
let out = CommandLine.arguments[1]
try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
let specs: [(Int, String)] = [(16,"16x16"),(32,"16x16@2x"),(32,"32x32"),(64,"32x32@2x"),(128,"128x128"),(256,"128x128@2x"),(256,"256x256"),(512,"256x256@2x"),(512,"512x512"),(1024,"512x512@2x")]
for (px, name) in specs {
    let s = CGFloat(px)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let inset = s * 0.09
    let box = NSRect(x: inset, y: inset, width: s - inset*2, height: s - inset*2)
    let shadow = NSShadow(); shadow.shadowColor = NSColor.black.withAlphaComponent(0.25); shadow.shadowBlurRadius = s*0.03; shadow.shadowOffset = NSSize(width: 0, height: -s*0.012)
    shadow.set()
    let path = NSBezierPath(roundedRect: box, xRadius: box.width*0.225, yRadius: box.width*0.225)
    NSGradient(starting: NSColor(red: 1.0, green: 0.45, blue: 0.42, alpha: 1), ending: NSColor(red: 0.93, green: 0.16, blue: 0.22, alpha: 1))!.draw(in: path, angle: -90)
    NSShadow().set()
    let c = NSPoint(x: s/2, y: s/2)
    let r1 = box.width*0.27
    NSColor.white.setFill()
    NSBezierPath(ovalIn: NSRect(x: c.x-r1, y: c.y-r1, width: r1*2, height: r1*2)).fill()
    let r2 = box.width*0.15
    NSColor(red: 0.96, green: 0.22, blue: 0.25, alpha: 1).setFill()
    NSBezierPath(ovalIn: NSRect(x: c.x-r2, y: c.y-r2, width: r2*2, height: r2*2)).fill()
    NSGraphicsContext.restoreGraphicsState()
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(out)/icon_\(name).png"))
}
