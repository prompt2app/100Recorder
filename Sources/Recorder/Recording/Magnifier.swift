import AppKit
import SwiftUI

/// 录制中的放大工具：局部放大镜或整幅缓动推近。
final class MagnifierController {
    private let rect: CGRect
    private let recorder: ScreenRecorder
    private let model = MagnifierModel()
    private var toolbar: HostingPanel<MagnifierToolbar>?
    private var overlay: MagnifierOverlayWindow?
    private var keyMonitor: Any?
    private var escapeMonitor: Any?
    private var lensWindow: LensWindow?
    private var timer: Timer?
    private var previewPending = false
    private var appliedLens: ScreenRecorder.Lens?
    private var displayedLens: ScreenRecorder.Lens?
    private var lensRevision = 0
    var onChange: ((Bool) -> Void)?
    var onPush: (() -> Void)?
    var anchor: () -> CGRect = { .zero }
    var isMainToolbarPoint: (CGPoint) -> Bool = { _ in false }
    var pushShortcutHint: () -> String? = { nil }
    var circleShortcutHint: () -> String? = { nil }

    var isActive: Bool { toolbar != nil }
    var isSelecting: Bool { overlay != nil }
    var candidateMode: MagnifierMode { model.mode }
    private(set) var selectedPoint: CGPoint?

    init(rect: CGRect, recorder: ScreenRecorder, factor: Double) {
        self.rect = rect
        self.recorder = recorder
        model.factor = factor
    }

    func open(mode: MagnifierMode = .circle) {
        if isActive {
            chooseMode(mode)
            return
        }
        model.mode = mode
        let tb = HostingPanel(MagnifierToolbar(m: model,
                                               onMode: { [weak self] in self?.chooseToolbarMode($0) },
                                               onFactor: { [weak self] in self?.chooseFactor($0) },
                                               onClose: { [weak self] in self?.close() },
                                               pushShortcutHint: { [weak self] in self?.pushShortcutHint() },
                                               circleShortcutHint: { [weak self] in self?.circleShortcutHint() }), key: true)
        tb.level = .popUpMenu
        // 原生阴影不占窗口内容区，避免透明留白吃掉选点点击。
        tb.hasShadow = true
        toolbar = tb
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handleKey(event)
        }
        if AccessibilityAccess.isTrusted {
            escapeMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard Self.isEscape(event), !event.isARepeat else { return }
                self?.close()
            }
        }
        let o = MagnifierOverlayWindow(rect: rect)
        o.mode = mode
        o.isBlocked = { [weak self] point in
            guard let self else { return true }
            if self.isMainToolbarPoint(point) { return true }
            guard let bar = self.toolbar else { return true }
            return CGPath(roundedRect: bar.frame, cornerWidth: 13, cornerHeight: 13, transform: nil).contains(point)
        }
        o.outline = { [weak self] point in
            guard let self, self.candidateMode != .push else { return nil }
            let lens = self.makeLens(at: point)
            return (self.recorder.lensSourceFrame(lens), lens.circle)
        }
        o.onDone = { [weak self] in self?.selected($0) }
        overlay = o
        repositionToolbar()
        tb.orderFrontRegardless()
        o.show()
        onChange?(true)
    }

    func repositionToolbar() {
        guard let toolbar else { return }
        let a = anchor()
        let vis = (NSScreen.containing(CGPoint(x: a.midX, y: a.midY)) ?? recorder.options.screen).visibleFrame
        let size = toolbar.frame.size
        // 主工具条的可见内容与子条相隔 4pt。
        let above = a.maxY + 4, below = a.minY - size.height - 4
        let y = above + size.height <= vis.maxY || below < vis.minY ? above : below
        toolbar.setFrameOrigin(CGPoint(x: min(max(a.midX - size.width / 2, vis.minX), max(vis.minX, vis.maxX - size.width)),
                                       y: min(max(y, vis.minY), max(vis.minY, vis.maxY - size.height))))
        overlay?.refreshOutline()
    }

    func close() {
        guard isActive else { return }
        recorder.clearZoom()
        overlay?.dismiss()
        overlay = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
        keyMonitor = nil
        escapeMonitor = nil
        toolbar?.orderOut(nil)
        toolbar = nil
        clearLensPreview()
        selectedPoint = nil
        model.appliedMode = nil
        onChange?(false)
    }

    private static func isEscape(_ event: NSEvent) -> Bool {
        event.keyCode == 53 && event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
    }

    private func handleKey(_ event: NSEvent) -> NSEvent? {
        let window = event.window ?? NSApp.keyWindow
        let inTool = window != nil && (window === toolbar || window === overlay)
        if Self.isEscape(event) {
            if !event.isARepeat { close() }
            return inTool ? nil : event
        }
        guard inTool, event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else { return event }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "c": chooseToolbarMode(.circle)
        case "s": chooseToolbarMode(.square)
        case "1": chooseFactor(1.5)
        case "2": chooseFactor(2)
        case "3": chooseFactor(3)
        default: return event
        }
        return nil
    }

    private func chooseToolbarMode(_ mode: MagnifierMode) {
        if mode == .push { onPush?() }
        else { chooseMode(mode) }
    }

    private func chooseMode(_ mode: MagnifierMode) {
        guard candidateMode != mode else { return }
        // 确认新焦点后才替换正在录入的效果。
        model.mode = mode
        overlay?.mode = mode
        overlay?.cancelClick()
        overlay?.refreshOutline()
    }

    private func chooseFactor(_ factor: Double) {
        guard model.factor != factor else { return }
        model.factor = factor
        Settings.shared.p.zoomFactor = factor
        overlay?.cancelClick()
        overlay?.refreshOutline()
        if model.appliedMode == candidateMode, let selectedPoint { selected(selectedPoint) }
    }

    private func makeLens(at point: CGPoint) -> ScreenRecorder.Lens {
        recorder.pointLens(at: point, factor: model.factor, circle: candidateMode == .circle)
    }

    private func selected(_ point: CGPoint) {
        guard isActive else { return }
        selectedPoint = point
        model.appliedMode = candidateMode
        if candidateMode == .push {
            recorder.setPushZoom(at: point, factor: model.factor)
            clearLensPreview()
            return
        }
        let lens = makeLens(at: point)
        guard lens != appliedLens else { return }
        lensRevision += 1
        appliedLens = lens
        recorder.setLens(lens)
        previewFrame()
        if timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.previewFrame() }
        }
    }

    private func clearLensPreview() {
        timer?.invalidate()
        timer = nil
        lensRevision += 1
        appliedLens = nil
        displayedLens = nil
        lensWindow?.orderOut(nil)
        lensWindow = nil
    }

    private func previewFrame() {
        guard !previewPending, let lens = appliedLens else { return }
        previewPending = true
        let revision = lensRevision
        recorder.lensPreview(for: lens) { [weak self] img in
            DispatchQueue.main.async {
                guard let self else { return }
                self.previewPending = false
                guard revision == self.lensRevision, let img else { return }
                self.showPreview(img, for: lens)
            }
        }
    }

    private func showPreview(_ img: CGImage, for lens: ScreenRecorder.Lens) {
        let frame = recorder.lensFrame(lens)
        let window = lensWindow ?? LensWindow(frame: frame)
        lensWindow = window
        // 保留旧镜头的位置和内容，直到新点的首帧就绪；不把旧图挪到新位置。
        if displayedLens != lens {
            window.update(frame: frame, circle: lens.circle)
            displayedLens = lens
        }
        window.show(img)
        if !window.isVisible {
            window.alphaValue = 0
            window.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = Theme.reduceMotion ? 0 : 0.15
                window.animator().alphaValue = 1
            }
        }
    }
}

enum MagnifierMode: Equatable { case circle, square, push }

private final class MagnifierModel: ObservableObject {
    @Published var factor: Double = 2
    @Published var mode: MagnifierMode = .circle
    @Published var appliedMode: MagnifierMode?
}

/// 放大子工具条：慢推按钮与全局快捷键走同一会话动作。
private struct MagnifierToolbar: View {
    @ObservedObject var m: MagnifierModel
    @ObservedObject private var hotkeys = HotkeyManager.shared
    var onMode: (MagnifierMode) -> Void
    var onFactor: (Double) -> Void
    var onClose: () -> Void
    var pushShortcutHint: () -> String?
    var circleShortcutHint: () -> String?

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "plus.magnifyingglass").font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
            let circleHint = circleShortcutHint().map { "C / " + $0 } ?? "C"
            seg([("圆形", circleHint, .circle), ("方形", "S", .square), ("整幅慢推", pushShortcutHint(), .push)],
                selected: m.mode, set: onMode)
            seg([("1.5×", "1", 1.5), ("2×", "2", 2.0), ("3×", "3", 3.0)], selected: m.factor, set: onFactor)
            Rectangle().fill(.white.opacity(0.15)).frame(width: 1, height: 18)
            ZStack {
                Text("单击可换位置").hidden()
                Text("单击画面选点").hidden()
                Text(m.appliedMode == m.mode ? "单击可换位置" : "单击画面选点")
            }
            .font(.system(size: 12)).foregroundStyle(.white.opacity(0.6))
            Button(action: onClose) {
                Image(systemName: "xmark").font(.system(size: 11, weight: .bold)).foregroundStyle(.white.opacity(0.8))
                    .frame(width: 24, height: 24).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("关闭放大（Esc）")
        }
        .padding(.horizontal, 12)
        .frame(height: 42)
        .background(RoundedRectangle(cornerRadius: 13).fill(Color(red: 0.17, green: 0.17, blue: 0.2).opacity(0.96)))
        .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(.white.opacity(0.08)))
        .fixedSize()
    }

    private func seg<T: Equatable>(_ items: [(String, String?, T)], selected: T, set: @escaping (T) -> Void) -> some View {
        HStack(spacing: 0) {
            ForEach(items.indices, id: \.self) { i in
                let (title, shortcut, value) = items[i]
                let on = value == selected
                Button { set(value) } label: {
                    Text(title)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(on ? .white : .white.opacity(0.65))
                        .padding(.horizontal, 9).frame(height: 24)
                        .background(RoundedRectangle(cornerRadius: 6).fill(on ? DS.blue : .clear))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(shortcut.map { "\(title)（\($0)）" } ?? title)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 8).fill(.white.opacity(0.08)))
    }
}

/// 选点窗只覆盖录制区域，且低于两个工具条；整窗会被录屏过滤器排除。
private final class MagnifierOverlayWindow: FloatingPanel {
    var outline: ((CGPoint) -> (CGRect, Bool)?)?
    var onDone: ((CGPoint) -> Void)?
    var isBlocked: (CGPoint) -> Bool = { _ in false }
    var mode: MagnifierMode = .circle {
        didSet { if let contentView { invalidateCursorRects(for: contentView) } }
    }

    init(rect: CGRect) {
        super.init(frame: rect, level: NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue - 1), key: true)
        identifier = NSUserInterfaceItemIdentifier("Recorder.Magnifier.Selection")
        acceptsMouseMovedEvents = true
        contentView = PointView(frame: CGRect(origin: .zero, size: rect.size))
    }

    func show() {
        orderFrontRegardless()
        makeKey()
        makeFirstResponder(contentView)
        refreshOutline()
    }

    func dismiss() {
        cancelClick()
        (contentView as? PointView)?.restoreCursor()
        if containsSelectablePoint(NSEvent.mouseLocation), NSCursor.current === NSCursor.crosshair {
            NSCursor.arrow.set()
        }
        orderOut(nil)
    }

    func refreshOutline() { (contentView as? PointView)?.move(to: NSEvent.mouseLocation) }
    func cancelClick() { (contentView as? PointView)?.cancelClick() }

    private func containsSelectablePoint(_ point: CGPoint) -> Bool {
        NSMouseInRect(point, frame, false) && !isBlocked(point)
    }

    private final class PointView: NSView {
        private static let clickTolerance: CGFloat = 4
        private static let ringCursor = NSCursor(image: NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
            let ring = NSBezierPath(ovalIn: rect.insetBy(dx: 3, dy: 3))
            NSColor.black.withAlphaComponent(0.85).setStroke()
            ring.lineWidth = 3.5
            ring.stroke()
            NSColor.white.setStroke()
            ring.lineWidth = 1.5
            ring.stroke()
            return true
        }, hotSpot: NSPoint(x: 9, y: 9))

        private var tracking: NSTrackingArea?
        private var outlineRect: CGRect?
        private var outlineIsCircle = false
        private var pressedAt: CGPoint?
        private var owner: MagnifierOverlayWindow? { window as? MagnifierOverlayWindow }

        override var acceptsFirstResponder: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func resetCursorRects() {
            addCursorRect(bounds, cursor: owner?.mode == .push ? Self.ringCursor : .crosshair)
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let tracking { removeTrackingArea(tracking) }
            let area = NSTrackingArea(rect: .zero,
                                      options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways,
                                                .inVisibleRect, .enabledDuringMouseDrag],
                                      owner: self, userInfo: nil)
            tracking = area
            addTrackingArea(area)
        }

        func cancelClick() { pressedAt = nil }

        func restoreCursor() {
            if NSCursor.current === Self.ringCursor { NSCursor.arrow.set() }
        }

        func move(to screenPoint: CGPoint?) {
            var next: CGRect?
            var circle = false
            if let screenPoint, let owner, owner.containsSelectablePoint(screenPoint) {
                (owner.mode == .push ? Self.ringCursor : NSCursor.crosshair).set()
                if let (frame, isCircle) = owner.outline?(screenPoint) {
                    next = convert(owner.convertFromScreen(frame), from: nil).insetBy(dx: 1.5, dy: 1.5)
                    circle = isCircle
                }
            } else {
                restoreCursor()
            }
            guard outlineRect != next || outlineIsCircle != circle else { return }
            if let outlineRect { setNeedsDisplay(outlineRect.insetBy(dx: -3, dy: -3)) }
            outlineRect = next
            outlineIsCircle = circle
            if let next { setNeedsDisplay(next.insetBy(dx: -3, dy: -3)) }
        }

        private func point(for event: NSEvent) -> CGPoint? { owner?.convertPoint(toScreen: event.locationInWindow) }

        override func mouseEntered(with event: NSEvent) { move(to: point(for: event)) }
        override func mouseMoved(with event: NSEvent) { move(to: point(for: event)) }
        override func mouseExited(with event: NSEvent) {
            cancelClick()
            move(to: nil)
        }

        override func mouseDown(with event: NSEvent) {
            cancelClick()
            if let hit = point(for: event), owner?.containsSelectablePoint(hit) == true { pressedAt = hit }
        }

        private func isValidClick(at hit: CGPoint) -> Bool {
            guard let pressedAt, owner?.containsSelectablePoint(hit) == true else { return false }
            return hypot(hit.x - pressedAt.x, hit.y - pressedAt.y) <= Self.clickTolerance
        }

        override func mouseDragged(with event: NSEvent) {
            let hit = point(for: event)
            // 一旦出区或超过阈值，即使折返到原点也不再确认。
            if let hit, !isValidClick(at: hit) { cancelClick() }
            move(to: hit)
        }

        override func mouseUp(with event: NSEvent) {
            let hit = point(for: event)
            let valid = hit.map(isValidClick(at:)) ?? false
            cancelClick()
            move(to: hit)
            if valid, let hit { owner?.onDone?(hit) }
        }

        override func draw(_ dirtyRect: NSRect) {
            // 仅写入一个 alpha 量化级以保留 WindowServer 命中，不绘制可见的全区蒙层。
            if let cg = NSGraphicsContext.current?.cgContext {
                cg.saveGState()
                cg.setBlendMode(.copy)
                cg.setFillColor(gray: 0.5, alpha: 1.0 / 255)
                cg.fill(dirtyRect)
                cg.restoreGState()
            }
            guard let r = outlineRect else { return }
            let path = outlineIsCircle ? NSBezierPath(ovalIn: r) : NSBezierPath(roundedRect: r, xRadius: 3, yRadius: 3)
            NSColor.black.withAlphaComponent(0.65).setStroke()
            path.lineWidth = 3
            path.stroke()
            Theme.blue.setStroke()
            path.lineWidth = 1.5
            path.stroke()
        }
    }
}

/// 屏幕上显示的放大镜（和录进视频的一样，本身不会被录进去）
final class LensWindow: FloatingPanel {
    private let content = CALayer()
    private let ring = CAShapeLayer()

    init(frame: CGRect) {
        super.init(frame: frame)
        ignoresMouseEvents = true
        hasShadow = true
        let v = NSView(frame: CGRect(origin: .zero, size: frame.size))
        v.wantsLayer = true
        v.layer?.addSublayer(content)
        v.layer?.addSublayer(ring)
        content.contentsGravity = .resize
        content.masksToBounds = true
        ring.fillColor = nil
        ring.strokeColor = NSColor.white.cgColor
        ring.lineWidth = 3
        contentView = v
    }

    func update(frame: CGRect, circle: Bool) {
        let border: CGFloat = 3
        setFrame(frame.insetBy(dx: -border, dy: -border), display: false)
        contentView?.frame = CGRect(origin: .zero, size: self.frame.size)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        content.frame = CGRect(x: border, y: border, width: frame.width, height: frame.height)
        content.cornerRadius = circle ? frame.width / 2 : 10
        let outer = CGRect(origin: .zero, size: self.frame.size).insetBy(dx: 1.5, dy: 1.5)
        ring.path = circle ? CGPath(ellipseIn: outer, transform: nil)
                           : CGPath(roundedRect: outer, cornerWidth: 11.5, cornerHeight: 11.5, transform: nil)
        CATransaction.commit()
        invalidateShadow()
    }

    func show(_ img: CGImage) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        content.contents = img
        CATransaction.commit()
    }
}
