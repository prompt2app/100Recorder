import AppKit
import SwiftUI
@preconcurrency import ScreenCaptureKit
import Carbon.HIToolbox

/// 框选范围：遮罩、十字线、放大镜、自动圈窗口、拖动框选、8 个调整点、设置面板
final class SelectionController {
    enum Phase { case choosing, adjusting }
    enum Handle { case move, n, s, e, w, ne, nw, se, sw }

    var onStart: ((CGRect, NSScreen, Prefs) -> Void)?
    var onCancel: (() -> Void)?

    private(set) var phase: Phase = .choosing
    private(set) var mouse: CGPoint = NSEvent.mouseLocation
    private(set) var hoverRect: CGRect?
    private(set) var dragRect: CGRect?
    private(set) var selection: CGRect = .zero
    private(set) var selectionScreen: NSScreen?
    private(set) var shots: [CGDirectDisplayID: CGImage] = [:]

    private var windows: [SelectionWindow] = []
    private struct WindowTarget {
        let rect: CGRect
        let appName: String?
    }
    private var windowTargets: [WindowTarget] = []
    private var hoveredWindow: WindowTarget?
    private var source: RecordingRangeSource = .dragged
    private var sourceRect: CGRect = .zero
    private var dragStart: CGPoint?
    private var dragScreen: NSScreen?
    private var handle: Handle?
    private var handleStartRect: CGRect = .zero
    private var handleStartMouse: CGPoint = .zero
    private var panelHost: NSHostingView<AnyView>?
    private var screenshotTask: Task<Void, Never>?
    private var terminationObserver: NSObjectProtocol?
    private let panelModel = RecordPanelModel()
    private var capturesScreenshots = true
    private var lastExitKeyDownTimestamp: TimeInterval?
    private var finished = false

    func begin(capturesScreenshots: Bool = true) {
        self.capturesScreenshots = capturesScreenshots
        panelModel.allowsAudioCapture = capturesScreenshots
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.close() }
        if capturesScreenshots { loadWindowRects() }
        for screen in NSScreen.screens {
            let w = SelectionWindow(screen: screen, controller: self)
            windows.append(w)
            w.orderFrontRegardless()
        }
        NSApp.activate(ignoringOtherApps: true)
        (windows.first { NSMouseInRect(mouse, $0.frame, false) } ?? windows.first)?.makeKey()
        updateHover()
        redraw()
        if capturesScreenshots {
            screenshotTask = Task { [weak self] in await self?.captureScreenshots() }
        }
    }

    func close() {
        guard !finished else { return }
        finished = true
        if let terminationObserver { NotificationCenter.default.removeObserver(terminationObserver) }
        terminationObserver = nil
        screenshotTask?.cancel()
        screenshotTask = nil
        panelModel.hide()
        panelHost?.removeFromSuperview()
        panelHost = nil
        shots.removeAll()
        windows.forEach { $0.orderOut(nil) }
        windows.removeAll()
    }

    func cancel() {
        guard !finished else { return }
        close()
        onCancel?()
    }

    func start() {
        guard capturesScreenshots, !finished, phase == .adjusting, !panelModel.preview.blocksRecording,
              !panelModel.namingPreset, let screen = selectionScreen, selection.width >= 8, selection.height >= 8 else { return }
        var prefs = Settings.shared.p
        prefs.lastRegion = SavedRegion(x: selection.minX, y: selection.minY,
                                       w: selection.width, h: selection.height, displayID: screen.displayID)
        Settings.shared.p = prefs
        let rect = selection
        close()
        onStart?(rect, screen, prefs)
    }

    // MARK: 数据准备

    private func loadWindowRects() {
        let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let me = getpid()
        windowTargets = info.compactMap { w in
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  (w[kCGWindowOwnerPID as String] as? pid_t) != me,
                  (w[kCGWindowAlpha as String] as? Double ?? 1) > 0.01,
                  let b = w[kCGWindowBounds as String] as? [String: Any],
                  let r = CGRect(dictionaryRepresentation: b as CFDictionary),
                  r.width > 40, r.height > 40
            else { return nil }
            return WindowTarget(rect: Geo.fromQuartz(r), appName: w[kCGWindowOwnerName as String] as? String)
        }
    }

    private func captureScreenshots() async {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) else { return }
        let mine = content.applications.filter { $0.processID == getpid() }
        for display in content.displays {
            guard !Task.isCancelled else { return }
            let scale = NSScreen.screens.first { $0.displayID == display.displayID }?.backingScaleFactor ?? 2
            let filter = SCContentFilter(display: display, excludingApplications: mine, exceptingWindows: [])
            let cfg = SCStreamConfiguration()
            cfg.width = Int(CGFloat(display.width) * scale)
            cfg.height = Int(CGFloat(display.height) * scale)
            cfg.showsCursor = false
            if let img = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) {
                await MainActor.run {
                    guard !self.finished else { return }
                    self.shots[display.displayID] = img
                    self.redraw()
                }
            }
        }
    }

    // MARK: 事件

    func redraw() { windows.forEach { $0.contentView?.needsDisplay = true } }

    private func updateHover() {
        hoveredWindow = windowTargets.first { NSMouseInRect(mouse, $0.rect, false) }
        hoverRect = hoveredWindow?.rect
    }

    func mouseMoved() {
        mouse = NSEvent.mouseLocation
        if phase == .choosing { updateHover() }
        redraw()
    }

    func mouseDown() {
        mouse = NSEvent.mouseLocation
        if phase == .adjusting {
            if let h = hitHandle(mouse) {
                handle = h
                handleStartRect = selection
                handleStartMouse = mouse
                return
            }
            // 点到框外：重新开始框选
            reselect()
        }
        updateHover()
        dragStart = mouse
        dragScreen = NSScreen.containing(mouse)
        dragRect = nil
    }

    func mouseDragged() {
        mouse = NSEvent.mouseLocation
        if phase == .adjusting, let handle {
            selection = adjusted(handleStartRect, handle, dx: mouse.x - handleStartMouse.x, dy: mouse.y - handleStartMouse.y)
            updatePanelRange()
            positionPanel()
            redraw()
            return
        }
        guard let start = dragStart, let scr = dragScreen else { return }
        let m = CGPoint(x: min(max(mouse.x, scr.frame.minX), scr.frame.maxX), y: min(max(mouse.y, scr.frame.minY), scr.frame.maxY))
        if dragRect != nil || hypot(m.x - start.x, m.y - start.y) > 4 {
            dragRect = CGRect(x: min(start.x, m.x), y: min(start.y, m.y), width: abs(m.x - start.x), height: abs(m.y - start.y)).integral
        }
        redraw()
    }

    func mouseUp() {
        mouse = NSEvent.mouseLocation
        if phase == .adjusting {
            handle = nil
            positionPanel()
            redraw()
            return
        }
        guard dragStart != nil else { return }
        defer { dragStart = nil; dragRect = nil; dragScreen = nil; redraw() }
        if let r = dragRect {
            if r.width >= 16, r.height >= 16, let scr = dragScreen { select(r, on: scr, source: .dragged) }
        } else if let scr = NSScreen.containing(mouse) {
            updateHover()
            if let target = hoveredWindow {
                select(target.rect.intersection(scr.frame), on: scr, source: .window(target.appName))
            } else {
                select(scr.frame, on: scr, source: .fullScreen)
            }
        }
    }

    fileprivate func handleExit(_ event: NSEvent?) {
        guard !finished else { return }
        if let event, event.type == .keyDown {
            guard !event.isARepeat, lastExitKeyDownTimestamp != event.timestamp else { return }
            // 同一次按键即使经多个响应路径送达，也只能退出一层。
            lastExitKeyDownTimestamp = event.timestamp
        }
        if panelModel.namingPreset {
            panelModel.dismissPresetName()
        } else {
            cancel()
        }
    }

    func keyDown(_ e: NSEvent) {
        switch Int(e.keyCode) {
        case kVK_Escape:
            handleExit(e)
        case kVK_ANSI_F where phase == .choosing:
            if let scr = NSScreen.containing(NSEvent.mouseLocation) { select(scr.frame, on: scr, source: .fullScreen) }
        case kVK_Return, kVK_ANSI_KeypadEnter:
            if phase == .adjusting {
                start()
            } else if let last = Settings.shared.p.lastRegion,
                      let scr = NSScreen.screens.first(where: { $0.displayID == last.displayID }),
                      scr.frame.intersects(last.rect) {
                select(last.rect.intersection(scr.frame), on: scr, source: .previous)
            }
        default:
            break
        }
    }

    func cursor(at p: CGPoint) -> NSCursor {
        guard phase == .adjusting else { return .crosshair }
        switch hitHandle(p) {
        case .move: return handle == nil ? .openHand : .closedHand
        case .n, .s: return .resizeUpDown
        case .e, .w: return .resizeLeftRight
        case .ne, .nw, .se, .sw: return .crosshair
        case nil: return .crosshair
        }
    }

    // MARK: 选区

    /// 开发调试：直接选中一块区域
    func demoSelect(_ r: CGRect) {
        if let scr = NSScreen.containing(CGPoint(x: r.midX, y: r.midY)) { select(r, on: scr, source: .dragged) }
    }

    private func select(_ r: CGRect, on screen: NSScreen, source: RecordingRangeSource) {
        let fitted = r.integral.intersection(screen.frame)
        guard !fitted.isNull, fitted.width >= 8, fitted.height >= 8 else { return }
        selection = fitted
        sourceRect = fitted
        self.source = source
        selectionScreen = screen
        phase = .adjusting
        let win = windows.first { $0.targetScreen == screen }
        win?.makeKey()
        win?.makeFirstResponder(win?.contentView)
        updatePanelRange()
        showPanel()
        redraw()
    }

    private func reselect() {
        guard !finished, phase == .adjusting else { return }
        let win = windows.first { $0.targetScreen == selectionScreen }
        panelModel.hide()
        panelHost?.removeFromSuperview()
        win?.makeFirstResponder(win?.contentView)
        phase = .choosing
        selectionScreen = nil
        selection = .zero
        handle = nil
        dragStart = nil
        dragRect = nil
        dragScreen = nil
        mouse = NSEvent.mouseLocation
        updateHover()
        redraw()
    }

    private func updatePanelRange() {
        guard let screen = selectionScreen else { return }
        panelModel.range = RecordingRangeSummary(rect: selection, screen: screen, source: source, edited: selection != sourceRect)
    }

    static let handleSize: CGFloat = 9

    func handlePoints(_ r: CGRect) -> [(Handle, CGPoint)] {
        [(.nw, CGPoint(x: r.minX, y: r.maxY)), (.n, CGPoint(x: r.midX, y: r.maxY)), (.ne, CGPoint(x: r.maxX, y: r.maxY)),
         (.w, CGPoint(x: r.minX, y: r.midY)), (.e, CGPoint(x: r.maxX, y: r.midY)),
         (.sw, CGPoint(x: r.minX, y: r.minY)), (.s, CGPoint(x: r.midX, y: r.minY)), (.se, CGPoint(x: r.maxX, y: r.minY))]
    }

    private func hitHandle(_ p: CGPoint) -> Handle? {
        for (h, c) in handlePoints(selection) where abs(p.x - c.x) <= 8 && abs(p.y - c.y) <= 8 { return h }
        return NSMouseInRect(p, selection, false) ? .move : nil
    }

    private func adjusted(_ r: CGRect, _ h: Handle, dx: CGFloat, dy: CGFloat) -> CGRect {
        guard let bounds = selectionScreen?.frame else { return r }
        var minX = r.minX, maxX = r.maxX, minY = r.minY, maxY = r.maxY
        switch h {
        case .move:
            let nx = min(max(r.minX + dx, bounds.minX), bounds.maxX - r.width)
            let ny = min(max(r.minY + dy, bounds.minY), bounds.maxY - r.height)
            return CGRect(x: nx, y: ny, width: r.width, height: r.height).integral
        case .n: maxY += dy
        case .s: minY += dy
        case .e: maxX += dx
        case .w: minX += dx
        case .ne: maxY += dy; maxX += dx
        case .nw: maxY += dy; minX += dx
        case .se: minY += dy; maxX += dx
        case .sw: minY += dy; minX += dx
        }
        minX = max(minX, bounds.minX); maxX = min(maxX, bounds.maxX)
        minY = max(minY, bounds.minY); maxY = min(maxY, bounds.maxY)
        if maxX - minX < 40 { if [.w, .nw, .sw].contains(h) { minX = maxX - 40 } else { maxX = minX + 40 } }
        if maxY - minY < 40 { if [.s, .sw, .se].contains(h) { minY = maxY - 40 } else { maxY = minY + 40 } }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY).integral
    }

    // MARK: 设置面板

    private func showPanel() {
        if panelHost == nil {
            let view = RecordPanelView(model: panelModel, onStart: { [weak self] in self?.start() },
                                       onReselect: { [weak self] in self?.reselect() },
                                       onExit: { [weak self] in self?.handleExit(NSApp.currentEvent) })
                .environmentObject(Settings.shared)
                .environment(\.colorScheme, .dark)
            panelHost = NSHostingView(rootView: AnyView(view))
        }
        panelModel.show()
        positionPanel()
    }

    private func positionPanel() {
        guard let host = panelHost, let screen = selectionScreen,
              let win = windows.first(where: { $0.targetScreen == screen }) else { return }
        let size = host.fittingSize
        let vis = screen.visibleFrame
        let gap: CGFloat = 14
        var origin = CGPoint(x: selection.midX - size.width / 2, y: selection.minY - gap - size.height)
        if origin.y < vis.minY + 8 {
            origin.y = selection.maxY + gap + 26
            if origin.y + size.height > vis.maxY - 8 {
                origin.y = max(selection.minY + 16, vis.minY + 16)
            }
        }
        origin.x = min(max(origin.x, vis.minX + 8), max(vis.minX + 8, vis.maxX - size.width - 8))
        origin.y = min(max(origin.y, vis.minY + 8), max(vis.minY + 8, vis.maxY - size.height - 8))
        let local = CGPoint(x: origin.x - screen.frame.minX, y: origin.y - screen.frame.minY)
        host.frame = CGRect(origin: local, size: size)
        if host.superview !== win.contentView {
            host.removeFromSuperview()
            win.contentView?.addSubview(host)
        }
    }
}

final class SelectionWindow: NSPanel {
    let targetScreen: NSScreen
    private weak var controller: SelectionController?

    init(screen: NSScreen, controller: SelectionController) {
        targetScreen = screen
        self.controller = controller
        super.init(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .screenSaver
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isReleasedWhenClosed = false
        acceptsMouseMovedEvents = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        setFrame(screen.frame, display: false)
        contentView = SelectionView(controller: controller, screen: screen)
    }

    override var canBecomeKey: Bool { true }

    // 仅处理沿响应链到达窗口的输入，原生菜单仍优先跟踪自己的事件。
    override func keyDown(with event: NSEvent) {
        guard Int(event.keyCode) == kVK_Escape, let controller else { return super.keyDown(with: event) }
        controller.handleExit(event)
    }

    override func cancelOperation(_ sender: Any?) {
        guard let controller else { return super.cancelOperation(sender) }
        controller.handleExit(NSApp.currentEvent)
    }
}
