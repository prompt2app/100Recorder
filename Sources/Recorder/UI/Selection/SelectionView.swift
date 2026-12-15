import AppKit

final class SelectionView: NSView {
    private unowned let c: SelectionController
    private let screen: NSScreen
    private var tracking: NSTrackingArea?

    init(controller: SelectionController, screen: NSScreen) {
        c = controller
        self.screen = screen
        super.init(frame: NSRect(origin: .zero, size: screen.frame.size))
    }

    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let t = NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeAlways, .inVisibleRect, .cursorUpdate], owner: self)
        addTrackingArea(t)
        tracking = t
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
    }

    override func mouseMoved(with e: NSEvent) { c.mouseMoved(); c.cursor(at: NSEvent.mouseLocation).set() }
    override func cursorUpdate(with event: NSEvent) { c.cursor(at: NSEvent.mouseLocation).set() }
    override func mouseDown(with e: NSEvent) { window?.makeKey(); window?.makeFirstResponder(self); c.mouseDown(); c.cursor(at: NSEvent.mouseLocation).set() }
    override func mouseDragged(with e: NSEvent) { c.mouseDragged() }
    override func mouseUp(with e: NSEvent) { c.mouseUp(); c.cursor(at: NSEvent.mouseLocation).set() }
    override func keyDown(with e: NSEvent) { c.keyDown(e) }
    override func rightMouseDown(with e: NSEvent) { c.cancel() }

    private func local(_ r: CGRect) -> CGRect { r.offsetBy(dx: -screen.frame.minX, dy: -screen.frame.minY) }
    private func local(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x - screen.frame.minX, y: p.y - screen.frame.minY) }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let mouseHere = NSMouseInRect(c.mouse, screen.frame, false)
        let hole: CGRect?
        switch c.phase {
        case .choosing: hole = c.dragRect ?? c.hoverRect
        case .adjusting: hole = c.selectionScreen == screen ? c.selection : nil
        }

        // 遮罩
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.42).cgColor)
        if let hole, hole.intersects(screen.frame) {
            let h = local(hole)
            ctx.addRect(bounds)
            ctx.addRect(h)
            ctx.fillPath(using: .evenOdd)
        } else {
            ctx.fill(bounds)
        }

        if let hole, hole.intersects(screen.frame) {
            let h = local(hole)
            ctx.setStrokeColor(Theme.blue.cgColor)
            ctx.setLineWidth(2)
            ctx.stroke(h.insetBy(dx: -1, dy: -1))
            drawSizeBadge(for: h, size: hole.size)
            if c.phase == .adjusting { drawHandles(h) }
        }

        if mouseHere && (c.phase == .choosing) {
            drawCrosshair(ctx, at: local(c.mouse))
            drawMagnifier(ctx, at: c.mouse)
            drawHint()
        }
    }

    private func drawSizeBadge(for r: CGRect, size: CGSize) {
        let s = screen.backingScaleFactor
        let text = "\(Int(size.width * s)) × \(Int(size.height * s))"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
        let ts = (text as NSString).size(withAttributes: attrs)
        var box = CGRect(x: r.minX, y: r.maxY + 6, width: ts.width + 14, height: ts.height + 6)
        if box.maxY > bounds.maxY - 4 { box.origin.y = r.maxY - box.height - 6; box.origin.x = r.minX + 6 }
        Theme.blue.setFill()
        NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4).fill()
        (text as NSString).draw(at: CGPoint(x: box.minX + 7, y: box.minY + 3), withAttributes: attrs)
    }

    private func drawHandles(_ r: CGRect) {
        let sz = SelectionController.handleSize
        for (_, p) in c.handlePoints(r) {
            let box = CGRect(x: p.x - sz / 2, y: p.y - sz / 2, width: sz, height: sz)
            NSColor.white.setFill()
            NSBezierPath(rect: box).fill()
            Theme.blue.setStroke()
            let path = NSBezierPath(rect: box)
            path.lineWidth = 1.5
            path.stroke()
        }
    }

    private func drawCrosshair(_ ctx: CGContext, at p: CGPoint) {
        ctx.setStrokeColor(Theme.blue.withAlphaComponent(0.85).cgColor)
        ctx.setLineWidth(1)
        ctx.move(to: CGPoint(x: 0, y: p.y + 0.5)); ctx.addLine(to: CGPoint(x: bounds.maxX, y: p.y + 0.5))
        ctx.move(to: CGPoint(x: p.x + 0.5, y: 0)); ctx.addLine(to: CGPoint(x: p.x + 0.5, y: bounds.maxY))
        ctx.strokePath()
    }

    // MARK: 放大镜

    private func drawMagnifier(_ ctx: CGContext, at global: CGPoint) {
        let cells = 15
        let side: CGFloat = 135
        let header: CGFloat = 24, footer: CGFloat = 24
        let total = CGSize(width: side, height: side + header + footer)
        let p = local(global)

        // 默认在鼠标右下方，靠边自动换边
        var origin = CGPoint(x: p.x + 22, y: p.y - 22 - total.height)
        if origin.x + total.width > bounds.maxX - 6 { origin.x = p.x - 22 - total.width }
        if origin.y < 6 { origin.y = p.y + 22 }
        let box = CGRect(origin: origin, size: total)

        NSColor(white: 0.12, alpha: 0.96).setFill()
        NSBezierPath(roundedRect: box, xRadius: 8, yRadius: 8).fill()
        let grid = CGRect(x: box.minX, y: box.minY + footer, width: side, height: side)

        var colorName = "", hex = "------"
        let scale = screen.backingScaleFactor
        let px = Int(((global.x - screen.frame.minX) * scale).rounded(.down))
        let py = Int(((screen.frame.maxY - global.y) * scale).rounded(.down))

        if let img = c.shots[screen.displayID] {
            let half = cells / 2
            let src = CGRect(x: px - half, y: py - half, width: cells, height: cells)
            ctx.saveGState()
            ctx.addPath(CGPath(rect: grid, transform: nil))
            ctx.clip()
            ctx.setFillColor(NSColor.black.cgColor)
            ctx.fill(grid)
            let clipped = src.intersection(CGRect(x: 0, y: 0, width: img.width, height: img.height))
            if !clipped.isNull, let crop = img.cropping(to: clipped) {
                let cell = side / CGFloat(cells)
                let dst = CGRect(x: grid.minX + (clipped.minX - src.minX) * cell,
                                 y: grid.maxY - (clipped.maxY - src.minY) * cell,
                                 width: clipped.width * cell, height: clipped.height * cell)
                ctx.interpolationQuality = .none
                ctx.draw(crop, in: dst)
            }
            ctx.restoreGState()
            if let (r, g, b) = pixel(img, px, py) {
                hex = String(format: "%02X%02X%02X", r, g, b)
                colorName = ColorNames.name(r: r, g: g, b: b)
            }
        } else {
            NSColor(white: 0.2, alpha: 1).setFill()
            NSBezierPath(rect: grid).fill()
        }

        // 网格线
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.08).cgColor)
        ctx.setLineWidth(0.5)
        let cell = side / CGFloat(cells)
        for i in 1..<cells {
            ctx.move(to: CGPoint(x: grid.minX + CGFloat(i) * cell, y: grid.minY)); ctx.addLine(to: CGPoint(x: grid.minX + CGFloat(i) * cell, y: grid.maxY))
            ctx.move(to: CGPoint(x: grid.minX, y: grid.minY + CGFloat(i) * cell)); ctx.addLine(to: CGPoint(x: grid.maxX, y: grid.minY + CGFloat(i) * cell))
        }
        ctx.strokePath()
        let center = CGRect(x: grid.minX + CGFloat(cells / 2) * cell, y: grid.minY + CGFloat(cells / 2) * cell, width: cell, height: cell)
        ctx.setStrokeColor(Theme.blue.cgColor)
        ctx.setLineWidth(1.5)
        ctx.stroke(center)
        ctx.setStrokeColor(Theme.blue.withAlphaComponent(0.8).cgColor)
        ctx.setLineWidth(1)
        ctx.stroke(grid.insetBy(dx: 0.5, dy: 0.5))

        let titleAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11.5, weight: .semibold), .foregroundColor: NSColor.white]
        let t = colorName.isEmpty ? "取色中…" : colorName
        let ts = (t as NSString).size(withAttributes: titleAttrs)
        (t as NSString).draw(at: CGPoint(x: box.midX - ts.width / 2, y: grid.maxY + (header - ts.height) / 2), withAttributes: titleAttrs)

        let footAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedSystemFont(ofSize: 10, weight: .regular), .foregroundColor: NSColor(white: 0.85, alpha: 1)]
        ("\(px), \(py)" as NSString).draw(at: CGPoint(x: box.minX + 8, y: box.minY + 6), withAttributes: footAttrs)
        let hs = (hex as NSString).size(withAttributes: footAttrs)
        (hex as NSString).draw(at: CGPoint(x: box.maxX - 8 - hs.width, y: box.minY + 6), withAttributes: footAttrs)
    }

    private func pixel(_ img: CGImage, _ x: Int, _ y: Int) -> (Int, Int, Int)? {
        guard x >= 0, y >= 0, x < img.width, y < img.height,
              let one = img.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)) else { return nil }
        var data = [UInt8](repeating: 0, count: 4)
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let bctx = CGContext(data: &data, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: cs,
                                   bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        bctx.draw(one, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return (Int(data[0]), Int(data[1]), Int(data[2]))
    }

    // MARK: 左下角提示

    private func drawHint() {
        var parts: [(String, Bool)] = [("单击取窗口范围 · ", false), ("F", true), (" 选择全屏 · 拖动鼠标框选 · ", false)]
        if Settings.shared.p.lastRegion != nil { parts += [("回车", true), (" 用上次区域 · ", false)] }
        parts += [("Esc", true), (" 取消", false)]

        let font = NSFont.systemFont(ofSize: 12, weight: .medium)
        let keyFont = NSFont.systemFont(ofSize: 11, weight: .bold)
        var width: CGFloat = 0
        for (t, k) in parts {
            width += (t as NSString).size(withAttributes: [.font: k ? keyFont : font]).width + (k ? 12 : 0)
        }
        let box = CGRect(x: 24, y: 24, width: width + 24, height: 32)
        NSColor(white: 0.1, alpha: 0.88).setFill()
        NSBezierPath(roundedRect: box, xRadius: 8, yRadius: 8).fill()
        var x = box.minX + 12
        for (t, k) in parts {
            let attrs: [NSAttributedString.Key: Any] = [.font: k ? keyFont : font, .foregroundColor: NSColor.white]
            let s = (t as NSString).size(withAttributes: attrs)
            if k {
                let cap = CGRect(x: x, y: box.midY - 10, width: s.width + 10, height: 20)
                Theme.red.setFill()
                NSBezierPath(roundedRect: cap, xRadius: 4, yRadius: 4).fill()
                (t as NSString).draw(at: CGPoint(x: x + 5, y: box.midY - s.height / 2), withAttributes: attrs)
                x += s.width + 12
            } else {
                (t as NSString).draw(at: CGPoint(x: x, y: box.midY - s.height / 2), withAttributes: attrs)
                x += s.width
            }
        }
    }
}
