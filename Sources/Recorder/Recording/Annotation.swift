import AppKit
import Carbon.HIToolbox
import Combine
import SwiftUI

enum AnnoTool: String, CaseIterable {
    case pen, highlighter, arrow, rect, ellipse, text, eraser, line, diamond

    enum ShiftConstraint { case angle, equalSides }

    var isFreehand: Bool { self == .pen || self == .highlighter }

    fileprivate var canMoveByOutline: Bool {
        switch self {
        case .arrow, .line, .rect, .ellipse, .diamond: true
        default: false
        }
    }

    var shiftConstraint: ShiftConstraint? {
        switch self {
        case .arrow, .line: .angle
        case .rect, .ellipse, .diamond: .equalSides
        default: nil
        }
    }
    var icon: String {
        switch self {
        case .pen: "pencil.tip"
        case .highlighter: "highlighter"
        case .arrow: "arrow.up.right"
        case .rect: "rectangle"
        case .ellipse: "circle"
        case .text: "textformat"
        case .eraser: "eraser"
        case .line: "line.diagonal"
        case .diamond: "diamond"
        }
    }
    var shortcut: Int {
        switch self {
        case .pen: kVK_ANSI_1
        case .highlighter: kVK_ANSI_2
        case .arrow: kVK_ANSI_3
        case .rect: kVK_ANSI_4
        case .ellipse: kVK_ANSI_5
        case .text: kVK_ANSI_6
        case .eraser: kVK_ANSI_7
        case .line: kVK_ANSI_8
        case .diamond: kVK_ANSI_9
        }
    }

    var title: String {
        switch self {
        case .pen: "画笔"
        case .highlighter: "荧光笔"
        case .arrow: "箭头"
        case .rect: "方框"
        case .ellipse: "圆圈"
        case .text: "文字"
        case .eraser: "橡皮擦"
        case .line: "直线"
        case .diamond: "菱形"
        }
    }

    var help: String {
        let key = "\(title)（\(Hotkey.keyName(shortcut))）"
        switch shiftConstraint {
        case .angle: return key + " · Shift：吸附到 45°"
        case .equalSides: return key + " · Shift：锁定宽高比"
        case nil: return key
        }
    }
}

final class AnnotationModel: ObservableObject {
    static let colors: [NSColor] = [
        NSColor(red: 1.0, green: 0.23, blue: 0.19, alpha: 1),
        NSColor(red: 1.0, green: 0.80, blue: 0.0, alpha: 1),
        NSColor(red: 0.18, green: 0.48, blue: 1.0, alpha: 1),
        NSColor(red: 0.20, green: 0.78, blue: 0.35, alpha: 1),
        .white,
    ]
    @Published var tool: AnnoTool = .arrow
    @Published var colorIndex = 1
    @Published var canUndo = false
    @Published var canRedo = false
    @Published var canClear = false
    var color: NSColor { Self.colors[colorIndex] }
}

struct Stroke {
    var tool: AnnoTool
    var color: NSColor
    var points: [CGPoint]
    var text: String = ""
}

/// 保留鼠标的原始位置；只在生成预览或提交笔迹时应用约束，松开 Shift 即可恢复。
struct AnnotationDrag {
    private var rawStroke: Stroke
    var shift: Bool
    var tool: AnnoTool { rawStroke.tool }

    init(tool: AnnoTool, color: NSColor, start: CGPoint, shift: Bool) {
        rawStroke = Stroke(tool: tool, color: color, points: [start, start])
        self.shift = shift
    }

    mutating func move(to point: CGPoint, shift: Bool) {
        self.shift = shift
        if tool.isFreehand { rawStroke.points.append(point) }
        else { rawStroke.points[1] = point }
    }

    var preview: Stroke {
        var stroke = rawStroke
        if shift, let constraint = tool.shiftConstraint {
            stroke.points[1] = constrainedEndpoint(from: stroke.points[0], to: stroke.points[1], by: constraint)
        }
        return stroke
    }

    var completed: Stroke? {
        let a = rawStroke.points[0], b = rawStroke.points[1]
        guard tool.isFreehand || hypot(b.x - a.x, b.y - a.y) > 3 else { return nil }
        return preview
    }

    private func constrainedEndpoint(from a: CGPoint, to b: CGPoint, by constraint: AnnoTool.ShiftConstraint) -> CGPoint {
        let dx = b.x - a.x, dy = b.y - a.y
        guard dx != 0 || dy != 0 else { return a }
        switch constraint {
        case .angle:
            let step = CGFloat.pi / 4
            let angle = (atan2(dy, dx) / step).rounded() * step
            let length = hypot(dx, dy)
            return CGPoint(x: a.x + length * cos(angle), y: a.y + length * sin(angle))
        case .equalSides:
            let side = max(abs(dx), abs(dy))
            return CGPoint(x: a.x + (dx < 0 ? -side : side), y: a.y + (dy < 0 ? -side : side))
        }
    }
}

/// 从按下时的原始笔迹计算平移，不累加每个鼠标事件的误差。
struct AnnotationMove {
    private static let dragThreshold: CGFloat = 3
    let index: Int
    let original: Stroke
    let start: CGPoint
    private(set) var hasDragged = false
    private var offset = CGPoint.zero

    init(index: Int, original: Stroke, start: CGPoint) {
        self.index = index
        self.original = original
        self.start = start
    }

    mutating func update(to point: CGPoint) {
        let delta = CGPoint(x: point.x - start.x, y: point.y - start.y)
        guard hasDragged || hypot(delta.x, delta.y) > Self.dragThreshold else { return }
        hasDragged = true
        offset = delta
    }

    var translated: Stroke? {
        guard hasDragged, offset != .zero else { return nil }
        var stroke = original
        stroke.points = original.points.map { CGPoint(x: $0.x + offset.x, y: $0.y + offset.y) }
        return stroke
    }
}

/// 预览、已提交的图形和橡皮擦共用同一条描边，以及同一个可选的填充路径。
struct AnnotationGeometry {
    let outline: CGPath
    let fill: CGPath?
    let lineWidth: CGFloat
    let opacity: CGFloat

    init?(_ stroke: Stroke) {
        guard let a = stroke.points.first, let b = stroke.points.last else { return nil }
        let path = CGMutablePath()
        var fillPath: CGPath?
        let width: CGFloat
        switch stroke.tool {
        case .pen, .highlighter:
            width = stroke.tool == .pen ? 4 : 20
            if stroke.points.allSatisfy({ $0 == a }) {
                fillPath = CGPath(ellipseIn: CGRect(x: a.x - width / 2, y: a.y - width / 2, width: width, height: width), transform: nil)
            } else {
                path.addLines(between: stroke.points)
            }
        case .line, .arrow:
            guard a != b else { return nil }
            width = stroke.tool == .arrow ? 5 : 4
            path.addLines(between: [a, b])
            if stroke.tool == .arrow {
                let angle = atan2(b.y - a.y, b.x - a.x), length: CGFloat = 20
                let head = CGMutablePath()
                head.addLines(between: [b,
                    CGPoint(x: b.x - length * cos(angle - .pi / 7), y: b.y - length * sin(angle - .pi / 7)),
                    CGPoint(x: b.x - length * cos(angle + .pi / 7), y: b.y - length * sin(angle + .pi / 7)),
                ])
                head.closeSubpath()
                fillPath = head
            }
        case .rect, .ellipse, .diamond:
            guard a != b else { return nil }
            width = 4
            let box = CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
            if box.width == 0 || box.height == 0 {
                path.addLines(between: [a, b])
            } else if stroke.tool == .rect {
                path.addRoundedRect(in: box, cornerWidth: min(4, box.width / 2), cornerHeight: min(4, box.height / 2))
            } else if stroke.tool == .ellipse {
                path.addEllipse(in: box)
            } else {
                path.addLines(between: [
                    CGPoint(x: box.midX, y: box.maxY), CGPoint(x: box.maxX, y: box.midY),
                    CGPoint(x: box.midX, y: box.minY), CGPoint(x: box.minX, y: box.midY),
                ])
                path.closeSubpath()
            }
        case .text, .eraser:
            return nil
        }
        outline = path
        fill = fillPath
        lineWidth = width
        opacity = stroke.tool == .highlighter ? 0.38 : 1
    }

    func hits(_ point: CGPoint, tolerance: CGFloat = 8) -> Bool {
        if let fill, fill.contains(point) || (tolerance > 0 && Self.near(point, path: fill, width: 2 * tolerance)) {
            return true
        }
        return Self.near(point, path: outline, width: lineWidth + 2 * tolerance)
    }

    static func movableStrokeIndex(in strokes: [Stroke], at point: CGPoint, tool: AnnoTool, shift: Bool) -> Int? {
        guard !shift, tool != .text, tool != .eraser else { return nil }
        return strokes.indices.reversed().first { index in
            let stroke = strokes[index]
            return stroke.tool.canMoveByOutline && AnnotationGeometry(stroke)?.hits(point, tolerance: 4) == true
        }
    }

    private static func near(_ point: CGPoint, path: CGPath, width: CGFloat) -> Bool {
        guard path.boundingBoxOfPath.insetBy(dx: -width / 2, dy: -width / 2).contains(point) else { return false }
        return path.copy(strokingWithWidth: width, lineCap: .round, lineJoin: .round, miterLimit: 10).contains(point)
    }
}

/// 标注画布：覆盖录制区域，会被录进视频；标注时接管鼠标，不会误点下面的软件
final class AnnotationWindow: FloatingPanel {
    let canvas: CanvasView
    var onEscape: (() -> Void)?

    init(rect: CGRect, model: AnnotationModel) {
        canvas = CanvasView(frame: CGRect(origin: .zero, size: rect.size), model: model)
        super.init(frame: rect, key: true)
        level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue - 1)
        contentView = canvas
        setActive(false)
        orderFrontRegardless()
    }

    func setActive(_ on: Bool) {
        if !on { canvas.releaseCursor() }
        ignoresMouseEvents = !on
        acceptsMouseMovedEvents = on
        if on {
            NSApp.activate(ignoringOtherApps: true)
            makeKey()
            makeFirstResponder(canvas)
            canvas.refreshCursor()
        } else {
            canvas.endInteraction()
        }
    }

    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        guard !ignoresMouseEvents else { return super.performKeyEquivalent(with: e) }
        if firstResponder === canvas, canvas.handleShortcut(e) { return true }
        // 应用为菜单栏模式、没有「编辑」菜单时，文本也应使用自己的撤销历史。
        if let text = firstResponder as? NSTextView, text.isFieldEditor, Int(e.keyCode) == kVK_ANSI_Z {
            let flags = e.modifierFlags.intersection(Hotkey.relevant)
            if flags == .command { text.undoManager?.undo(); return true }
            if flags == [.command, .shift] { text.undoManager?.redo(); return true }
        }
        return super.performKeyEquivalent(with: e)
    }

    override func cancelOperation(_ sender: Any?) {
        if !ignoresMouseEvents, firstResponder === canvas { canvas.cancelOperation(sender) }
        else { super.cancelOperation(sender) }
    }
}

final class CanvasView: NSView, NSTextFieldDelegate {
    private let model: AnnotationModel
    private(set) var strokes: [Stroke] = []
    private var current: AnnotationDrag?
    private(set) var activeMove: AnnotationMove?
    private var tracking: NSTrackingArea?
    private var toolObservation: AnyCancellable?
    private var beforeErase: [Stroke]?
    private var undoStack: [[Stroke]] = []
    private var redoStack: [[Stroke]] = []
    private let historyLimit = 100
    private var editor: NSTextField?
    private var editorColor: NSColor = .white

    init(frame: CGRect, model: AnnotationModel) {
        self.model = model
        super.init(frame: frame)
        toolObservation = model.$tool.removeDuplicates().dropFirst().sink { [weak self] tool in
            // @Published 在赋值前发出，光标判定必须使用传入的新工具。
            self?.discardMove()
            self?.refreshCursor(tool: tool)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseMoved, .cursorUpdate, .activeInActiveApp, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseMoved(with e: NSEvent) { refreshCursor(shift: e.modifierFlags.contains(.shift)) }
    override func cursorUpdate(with e: NSEvent) { refreshCursor() }

    /// 使用画布局部坐标；不读取系统鼠标，便于在无采集自测中核对手势状态。
    func interactionCursor(at point: CGPoint, shift: Bool) -> NSCursor {
        interactionCursor(at: point, shift: shift, tool: model.tool)
    }

    private func interactionCursor(at point: CGPoint, shift: Bool, tool: AnnoTool) -> NSCursor {
        if let activeMove { return activeMove.hasDragged ? .closedHand : .openHand }
        guard current == nil, beforeErase == nil, editor == nil else { return .crosshair }
        return AnnotationGeometry.movableStrokeIndex(in: strokes, at: point, tool: tool, shift: shift) == nil
            ? .crosshair : .openHand
    }

    func refreshCursor(tool: AnnoTool? = nil, shift: Bool = NSEvent.modifierFlags.contains(.shift)) {
        guard let window, !window.ignoresMouseEvents, window.isVisible, editor == nil else { return }
        if activeMove?.hasDragged == true {
            NSCursor.closedHand.set()
            return
        }
        let screenPoint = NSEvent.mouseLocation
        let point = convert(window.convertPoint(fromScreen: screenPoint), from: nil)
        guard bounds.contains(point), NSWindow.windowNumber(at: screenPoint, belowWindowWithWindowNumber: 0) == window.windowNumber else {
            if NSCursor.current == .closedHand { NSCursor.arrow.set() }
            return
        }
        interactionCursor(at: point, shift: shift, tool: tool ?? model.tool).set()
    }

    func releaseCursor() {
        guard let window, !window.ignoresMouseEvents else { return }
        let screenPoint = NSEvent.mouseLocation
        if activeMove?.hasDragged == true || NSWindow.windowNumber(at: screenPoint, belowWindowWithWindowNumber: 0) == window.windowNumber {
            NSCursor.arrow.set()
        }
    }

    func undo() {
        endInteraction()
        guard let previous = undoStack.popLast() else { return }
        redoStack.append(strokes)
        strokes = previous
        refreshHistory()
    }

    func redo() {
        endInteraction()
        guard let next = redoStack.popLast() else { return }
        undoStack.append(strokes)
        strokes = next
        refreshHistory()
    }

    func clear() {
        endInteraction()
        guard !strokes.isEmpty else { return }
        let previous = strokes
        strokes.removeAll()
        remember(previous)
    }

    func endInteraction() {
        discardMove()
        finishErase()
        current = nil
        commitText()
        needsDisplay = true
        refreshCursor()
    }

    /// 只丢弃预览，不触碰已提交笔迹与撤销／重做栈。
    @discardableResult
    func cancelMove() -> Bool {
        guard discardMove() else { return false }
        refreshCursor()
        return true
    }

    @discardableResult
    private func discardMove() -> Bool {
        guard activeMove != nil else { return false }
        activeMove = nil
        needsDisplay = true
        return true
    }

    private func remember(_ previous: [Stroke]) {
        undoStack.append(previous)
        if undoStack.count > historyLimit { undoStack.removeFirst() }
        redoStack.removeAll()
        refreshHistory()
    }

    private func refreshHistory() {
        model.canUndo = !undoStack.isEmpty
        model.canRedo = !redoStack.isEmpty
        model.canClear = !strokes.isEmpty
        needsDisplay = true
        refreshCursor()
    }

    func handleShortcut(_ e: NSEvent) -> Bool {
        guard window?.ignoresMouseEvents == false, editor == nil else { return false }
        let flags = e.modifierFlags.intersection(Hotkey.relevant)
        if Int(e.keyCode) == kVK_ANSI_Z {
            if flags == .command { undo(); return true }
            if flags == [.command, .shift] { redo(); return true }
        }
        if flags.isEmpty, let tool = AnnoTool.allCases.first(where: { $0.shortcut == Int(e.keyCode) }) {
            model.tool = tool
            return true
        }
        return false
    }

    override func keyDown(with e: NSEvent) {
        if e.keyCode == kVK_Escape, e.modifierFlags.intersection(Hotkey.relevant).isEmpty {
            if !e.isARepeat { cancelOperation(nil) }
        } else if !handleShortcut(e) {
            super.keyDown(with: e)
        }
    }

    override func cancelOperation(_ sender: Any?) {
        if editor != nil { super.cancelOperation(sender) }
        else if !cancelMove() { (window as? AnnotationWindow)?.onEscape?() }
    }

    override func mouseDown(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        let shift = e.modifierFlags.contains(.shift)
        endInteraction()
        window?.makeFirstResponder(self)
        switch model.tool {
        case .text:
            beginText(at: p)
        case .eraser:
            beforeErase = strokes
            erase(at: p)
        default:
            if let index = AnnotationGeometry.movableStrokeIndex(in: strokes, at: p, tool: model.tool, shift: shift) {
                activeMove = AnnotationMove(index: index, original: strokes[index], start: p)
            } else {
                current = AnnotationDrag(tool: model.tool, color: model.color, start: p, shift: shift)
            }
        }
        refreshCursor(shift: shift)
    }

    override func mouseDragged(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        if beforeErase != nil { erase(at: p); return }
        let shift = e.modifierFlags.contains(.shift)
        if activeMove != nil {
            activeMove?.update(to: p)
            refreshCursor(shift: shift)
        } else if current != nil {
            current?.move(to: p, shift: shift)
        } else { return }
        needsDisplay = true
    }

    override func flagsChanged(with e: NSEvent) {
        let shift = e.modifierFlags.contains(.shift)
        if let current, current.tool.shiftConstraint != nil, current.shift != shift {
            self.current?.shift = shift
            needsDisplay = true
        }
        refreshCursor(shift: shift)
        super.flagsChanged(with: e)
    }

    override func mouseUp(with e: NSEvent) {
        let point = convert(e.locationInWindow, from: nil)
        let shift = e.modifierFlags.contains(.shift)
        defer { refreshCursor(shift: shift) }
        if beforeErase != nil {
            erase(at: point)
            finishErase()
            return
        }
        if var move = activeMove {
            activeMove = nil
            guard move.hasDragged else { return }
            move.update(to: point)
            if let translated = move.translated {
                let previous = strokes
                strokes[move.index] = translated
                remember(previous)
            }
            needsDisplay = true
            return
        }
        current?.move(to: point, shift: shift)
        let completed = current?.completed
        current = nil
        if let completed {
            let previous = strokes
            strokes.append(completed)
            remember(previous)
        }
        needsDisplay = true
    }

    private func finishErase() {
        guard let previous = beforeErase else { return }
        beforeErase = nil
        if previous.count != strokes.count { remember(previous) }
    }

    private func erase(at p: CGPoint) {
        let before = strokes.count
        strokes.removeAll { s in
            if s.tool == .text { return textRect(s).insetBy(dx: -6, dy: -6).contains(p) }
            return AnnotationGeometry(s)?.hits(p) == true
        }
        if strokes.count != before { needsDisplay = true }
    }

    // MARK: 文字

    private func beginText(at p: CGPoint) {
        let f = NSTextField(frame: CGRect(x: p.x, y: p.y - 18, width: 240, height: 34))
        f.font = .systemFont(ofSize: 20, weight: .bold)
        f.placeholderString = "输入文字，回车完成"
        f.isBordered = false
        f.drawsBackground = true
        f.backgroundColor = model.color
        f.textColor = textColor(on: model.color)
        f.focusRingType = .none
        f.delegate = self
        f.target = self
        f.action = #selector(textDone)
        editorColor = model.color
        addSubview(f)
        editor = f
        window?.makeFirstResponder(f)
        (f.currentEditor() as? NSTextView)?.allowsUndo = true
    }

    @objc private func textDone() { commitText() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard control === editor, commandSelector == #selector(NSResponder.cancelOperation(_:)) else { return false }
        finishText(commit: false)
        return true
    }

    func commitText() { finishText(commit: true) }

    private func finishText(commit: Bool) {
        guard let f = editor else { return }
        let t = (f.currentEditor()?.string ?? f.stringValue).trimmingCharacters(in: .whitespacesAndNewlines)
        editor = nil
        window?.makeFirstResponder(self)
        f.removeFromSuperview()
        if commit, !t.isEmpty {
            let previous = strokes
            strokes.append(Stroke(tool: .text, color: editorColor, points: [CGPoint(x: f.frame.minX, y: f.frame.minY)], text: t))
            remember(previous)
        }
        needsDisplay = true
    }

    private func textColor(on c: NSColor) -> NSColor {
        let rgb = c.usingColorSpace(.sRGB) ?? c
        return (rgb.redComponent * 0.3 + rgb.greenComponent * 0.6 + rgb.blueComponent * 0.1) > 0.6 ? .black : .white
    }

    private func textAttrs(_ s: Stroke) -> [NSAttributedString.Key: Any] {
        [.font: NSFont.systemFont(ofSize: 20, weight: .bold), .foregroundColor: textColor(on: s.color)]
    }

    private func textRect(_ s: Stroke) -> CGRect {
        let size = (s.text as NSString).size(withAttributes: textAttrs(s))
        return CGRect(x: s.points[0].x, y: s.points[0].y, width: size.width + 24, height: size.height + 12)
    }

    // MARK: 绘制

    override func draw(_ dirtyRect: NSRect) {
        let translated = activeMove?.translated
        for (index, stroke) in strokes.enumerated() {
            draw(activeMove?.index == index ? translated ?? stroke : stroke)
        }
        if let current { draw(current.preview) }
    }

    private func draw(_ s: Stroke) {
        if s.tool == .text {
            let r = textRect(s)
            s.color.setFill()
            NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6).fill()
            (s.text as NSString).draw(at: CGPoint(x: r.minX + 12, y: r.minY + 6), withAttributes: textAttrs(s))
            return
        }
        guard let geometry = AnnotationGeometry(s), let context = NSGraphicsContext.current?.cgContext else { return }
        let color = s.color.withAlphaComponent(geometry.opacity).cgColor
        context.saveGState()
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.setLineWidth(geometry.lineWidth)
        context.setStrokeColor(color)
        context.beginPath()
        context.addPath(geometry.outline)
        context.strokePath()
        if let fill = geometry.fill {
            context.setFillColor(color)
            context.addPath(fill)
            context.fillPath()
        }
        context.restoreGState()
    }
}

struct AnnotationToolbar: View {
    @ObservedObject var model: AnnotationModel
    var onUndo: () -> Void
    var onRedo: () -> Void
    var onClear: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            ForEach(AnnoTool.allCases, id: \.self) { t in
                Button { model.tool = t } label: {
                    Image(systemName: t.icon)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white)
                        .frame(width: 30, height: 30)
                        .background(RoundedRectangle(cornerRadius: 7).fill(model.tool == t ? Color(nsColor: Theme.blue) : .clear))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(t.help)
                .accessibilityLabel(t.title)
            }
            Rectangle().fill(.white.opacity(0.15)).frame(width: 1, height: 20).padding(.horizontal, 4)
            ForEach(AnnotationModel.colors.indices, id: \.self) { i in
                Button { model.colorIndex = i } label: {
                    Circle().fill(Color(nsColor: AnnotationModel.colors[i]))
                        .frame(width: 18, height: 18)
                        .overlay(Circle().strokeBorder(.white, lineWidth: model.colorIndex == i ? 2.5 : 0).padding(-3))
                        .frame(width: 26, height: 26)
                }
                .buttonStyle(.plain)
            }
            Rectangle().fill(.white.opacity(0.15)).frame(width: 1, height: 20).padding(.horizontal, 4)
            historyButton("arrow.uturn.backward", title: "撤销", help: "撤销（⌘Z）· 只影响后续画面", enabled: model.canUndo, action: onUndo)
            historyButton("arrow.uturn.forward", title: "重做", help: "重做（⇧⌘Z）· 只影响后续画面", enabled: model.canRedo, action: onRedo)
            historyButton("trash", title: "清空标注", help: "清空标注（可撤销）", enabled: model.canClear, action: onClear)
        }
        .padding(.horizontal, 10)
        .frame(height: 44)
        .background(RoundedRectangle(cornerRadius: 13).fill(Color(red: 0.17, green: 0.17, blue: 0.2).opacity(0.96)))
        .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(.white.opacity(0.08)))
        .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
        .padding(10)
        .fixedSize()
    }

    private func historyButton(_ icon: String, title: String, help: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white.opacity(enabled ? 1 : 0.3))
                .frame(width: 30, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .help(help)
        .accessibilityLabel(title)
    }
}
