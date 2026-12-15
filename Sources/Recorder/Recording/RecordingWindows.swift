import AppKit
import SwiftUI
import AVFoundation

final class RecordingModel: ObservableObject {
    @Published var elapsed: TimeInterval = 0
    @Published var level: Float = 0
    @Published var paused = false
    @Published var zoomed = false
    @Published var annotating = false
    @Published var ready = false
    @Published var micEnabled = true
    var zoomFactor: Double = 2
}

// MARK: - 录制区域细蓝边

final class BorderWindow: FloatingPanel {
    init(rect: CGRect) {
        super.init(frame: rect.insetBy(dx: -3, dy: -3))
        ignoresMouseEvents = true
        contentView = BorderView()
    }

    private final class BorderView: NSView {
        override func draw(_ dirtyRect: NSRect) {
            Theme.blue.withAlphaComponent(0.9).setStroke()
            let p = NSBezierPath(rect: bounds.insetBy(dx: 1.5, dy: 1.5))
            p.lineWidth = 1.5
            p.stroke()
        }
    }
}

// MARK: - 底部控制条

struct ControlBarView: View {
    @ObservedObject var m: RecordingModel
    @ObservedObject private var hotkeys = HotkeyManager.shared
    var onAction: (HotkeyAction) -> Void
    var onDrag: (CGPoint) -> Void

    var body: some View {
        HStack(spacing: 6) {
            ToolbarDragHandle(onDrag: onDrag)
                .frame(width: 20, height: 28)
                .overlay {
                    Image(systemName: "circle.grid.2x3.fill")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.65))
                        .allowsHitTesting(false)
                }
                .accessibilityLabel("拖动录制工具条")
            Circle().fill(m.paused ? Color.orange : Color(nsColor: Theme.red)).frame(width: 9, height: 9)
            Text(Fmt.duration(m.elapsed))
                .font(.system(size: 14, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white)
            if m.micEnabled {
                LevelBars(level: m.level, count: 5, color: Color(nsColor: Theme.green), width: 3, height: 12)
            }
            Rectangle().fill(.white.opacity(0.15)).frame(width: 1, height: 18).padding(.horizontal, 4)
            barButton(m.paused ? "play.fill" : "pause.fill", help: m.paused ? "继续录制" : "暂停录制", action: .pauseToggle)
            barButton("stop.fill", tint: Color(nsColor: Theme.red), help: "停止并保存", action: .recordToggle)
            barButton("plus.magnifyingglass", active: m.zoomed, help: "打开/关闭圆形放大", action: .zoomToggle)
            barButton("pencil.tip", active: m.annotating, help: m.annotating ? "结束标注" : "开始标注", action: .annotateToggle)
            barButton("flag", help: "打点标记", action: .marker)
            barButton("eye.slash", help: "隐藏工具条（可从菜单栏恢复）", action: .toolbarToggle)
        }
        .padding(.horizontal, 12)
        .frame(height: 44)
        .background(RoundedRectangle(cornerRadius: 13).fill(Color(red: 0.17, green: 0.17, blue: 0.2).opacity(0.96)))
        .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(.white.opacity(0.08)))
        .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
        .padding(10)
        .fixedSize()
    }

    private func barButton(_ icon: String, tint: Color = .white, active: Bool = false, help: String, action: HotkeyAction) -> some View {
        let hint = hotkeys.activeHotkey(action).map { help + " · " + $0.display } ?? help
        return Button { onAction(action) } label: {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(active ? .white : tint)
                .frame(width: 28, height: 28)
                .background(RoundedRectangle(cornerRadius: 7).fill(active ? Color(nsColor: Theme.blue) : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!m.ready)
        .help(hint)
        .accessibilityLabel(help)
    }
}

/// 用屏幕坐标锚定鼠标与窗口的差值，拖动过程中不会随窗口移动产生累计误差。
private struct ToolbarDragHandle: NSViewRepresentable {
    var onDrag: (CGPoint) -> Void

    func makeNSView(context: Context) -> DragView { DragView() }
    func updateNSView(_ view: DragView, context: Context) { view.onDrag = onDrag }

    final class DragView: NSView {
        var onDrag: ((CGPoint) -> Void)?
        private var offset = CGPoint.zero

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }

        override func mouseDown(with event: NSEvent) {
            guard let window else { return }
            let p = NSEvent.mouseLocation
            offset = CGPoint(x: p.x - window.frame.minX, y: p.y - window.frame.minY)
        }

        override func mouseDragged(with event: NSEvent) {
            let p = NSEvent.mouseLocation
            onDrag?(CGPoint(x: p.x - offset.x, y: p.y - offset.y))
        }
    }
}

// MARK: - 提示气泡（打点、警告）

struct ToastView: View {
    let text: String
    var icon: String = "info.circle.fill"
    var color: Color = Color(nsColor: Theme.yellow)
    var dark = true

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: icon).font(.system(size: 12, weight: .semibold))
            Text(text).font(.system(size: 12.5, weight: .semibold))
        }
        .foregroundStyle(dark ? .black : .white)
        .padding(.horizontal, 14)
        .frame(height: 30)
        .background(Capsule().fill(color))
        .shadow(color: .black.opacity(0.3), radius: 6, y: 2)
        .padding(8)
        .fixedSize()
    }
}

// MARK: - 按键桌面反馈（不加入采集窗口白名单）

final class KeyCastWindow: FloatingPanel {
    private let imageView = NSImageView()
    private var hideWork: DispatchWorkItem?

    init() {
        super.init(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        ignoresMouseEvents = true
        imageView.imageScaling = .scaleAxesIndependently
        contentView = imageView
    }

    func show(_ badge: RecordingKeyBadge, in rect: CGRect, outputSize: CGSize) {
        let frame = badge.screenFrame(in: rect, outputSize: outputSize)
        imageView.image = NSImage(cgImage: badge.image, size: frame.size)
        setFrame(frame, display: true)
        orderFrontRegardless()
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.clear() }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + RecordingKeyBadge.duration, execute: work)
    }

    func clear() {
        hideWork?.cancel()
        hideWork = nil
        orderOut(nil)
        imageView.image = nil
    }
}

// MARK: - 摄像头圆形小窗（会被录进视频）

final class CameraWindow: NSPanel {
    private let session = AVCaptureSession()

    init?(deviceUID: String, rect: CGRect) {
        guard let device = AVCaptureDevice(uniqueID: deviceUID),
              let input = try? AVCaptureDeviceInput(device: device) else { return nil }
        let side: CGFloat = 170
        let frame = CGRect(x: rect.maxX - side - 24, y: rect.minY + 24, width: side, height: side)
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel, .resizable], backing: .buffered, defer: false)
        level = .statusBar
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovableByWindowBackground = true
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        aspectRatio = CGSize(width: 1, height: 1)
        minSize = CGSize(width: 100, height: 100)
        maxSize = CGSize(width: 480, height: 480)

        session.sessionPreset = .high
        if session.canAddInput(input) { session.addInput(input) }
        let view = CameraView(frame: CGRect(origin: .zero, size: frame.size))
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        if let c = layer.connection, c.isVideoMirroringSupported {
            c.automaticallyAdjustsVideoMirroring = false
            c.isVideoMirrored = true
        }
        view.preview = layer
        contentView = view
        DispatchQueue.global(qos: .userInitiated).async { [session] in session.startRunning() }
        orderFrontRegardless()
    }

    func stop() {
        session.stopRunning()
        orderOut(nil)
    }

    private final class CameraView: NSView {
        var preview: AVCaptureVideoPreviewLayer? {
            didSet {
                wantsLayer = true
                layer?.masksToBounds = true
                if let preview { layer?.addSublayer(preview) }
                needsLayout = true
            }
        }

        override var mouseDownCanMoveWindow: Bool { true }

        override func layout() {
            super.layout()
            layer?.cornerRadius = bounds.width / 2
            layer?.borderWidth = 3
            layer?.borderColor = NSColor.white.cgColor
            preview?.frame = bounds
        }
    }
}

// MARK: - 倒计时

final class CountdownWindow: FloatingPanel {
    private let label = NSTextField(labelWithString: "")
    private var remaining: Int
    private var timer: Timer?
    private var done: (() -> Void)?

    init(rect: CGRect, seconds: Int) {
        remaining = seconds
        let side: CGFloat = 150
        super.init(frame: CGRect(x: rect.midX - side / 2, y: rect.midY - side / 2, width: side, height: side), level: .screenSaver)
        ignoresMouseEvents = true
        let v = NSView(frame: CGRect(x: 0, y: 0, width: side, height: side))
        v.wantsLayer = true
        v.layer?.cornerRadius = side / 2
        v.layer?.backgroundColor = NSColor(white: 0.08, alpha: 0.8).cgColor
        label.font = .monospacedDigitSystemFont(ofSize: 72, weight: .bold)
        label.textColor = .white
        label.alignment = .center
        label.frame = CGRect(x: 0, y: (side - 90) / 2, width: side, height: 90)
        v.addSubview(label)
        contentView = v
    }

    func run(_ completion: @escaping () -> Void) {
        done = completion
        label.stringValue = "\(remaining)"
        orderFrontRegardless()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.remaining -= 1
            if self.remaining <= 0 {
                self.finish()
            } else {
                self.label.stringValue = "\(self.remaining)"
            }
        }
    }

    func cancel() {
        timer?.invalidate()
        orderOut(nil)
        done = nil
    }

    private func finish() {
        timer?.invalidate()
        orderOut(nil)
        // 等倒计时窗口从屏幕上消失再开录
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [done] in done?() }
        done = nil
    }
}

/// 在指定位置显示一个 SwiftUI 浮窗
final class HostingPanel<V: View>: FloatingPanel {
    let host: NSHostingView<V>

    init(_ view: V, key: Bool = false, ignoresMouse: Bool = false) {
        host = NSHostingView(rootView: view)
        let size = host.fittingSize
        super.init(frame: CGRect(origin: .zero, size: size), key: key)
        host.frame = CGRect(origin: .zero, size: size)
        contentView = host
        ignoresMouseEvents = ignoresMouse
    }

    func fit() {
        let size = host.fittingSize
        setContentSize(size)
    }
}
