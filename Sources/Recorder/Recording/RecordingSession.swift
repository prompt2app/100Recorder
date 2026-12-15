import AppKit
import SwiftUI
import AVFoundation

/// 一次录屏：管理录制引擎和录制期间的所有浮窗
final class RecordingSession {
    let rect: CGRect
    let screen: NSScreen
    let format: VideoFormat
    let finalURL: URL
    let finishAction: FinishAction
    let saveMode: SaveMode
    private let recorder: ScreenRecorder
    private let prefs: Prefs
    private let recordsMicrophone: Bool
    private let recordsSystemSound: Bool
    private(set) var editingSource: URL?
    private let model = RecordingModel()
    private let annoModel = AnnotationModel()

    private var border: BorderWindow?
    private var controlBar: HostingPanel<ControlBarView>?
    private var annoWindow: AnnotationWindow?
    private var annoBar: HostingPanel<AnnotationToolbar>?
    private var keyCast: KeyCastWindow?
    private var camera: CameraWindow?
    private var toastPanel: NSPanel?
    private var toastWork: DispatchWorkItem?

    private var uiTimer: Timer?
    private var controlBarOrigin: CGPoint?
    private var monitors: [Any] = []
    private var markers: [TimeInterval] = []
    private var maxMicLevel: Float = 0
    private var micChecked = false
    private var lastDiskCheck: TimeInterval = 0
    private var stopping = false

    var onFinished: ((URL?, [TimeInterval]) -> Void)?
    /// 录完转换 GIF 的进度 0...1
    var onProcessing: ((Double) -> Void)?
    /// 自测用：额外要录进视频的本软件窗口
    var extraRecordedWindows: [NSWindow] = []

    init(rect: CGRect, screen: NSScreen, prefs p: Prefs = Settings.shared.p) {
        prefs = p
        self.rect = rect
        self.screen = screen
        format = p.videoFormat
        finishAction = p.videoFinish
        saveMode = p.saveMode
        recordsMicrophone = p.micEnabled && format != .gif
        recordsSystemSound = p.recordSystemAudio && format != .gif
        let folder = saveMode == .clipboard ? Paths.clipboardFolder : URL(fileURLWithPath: p.videoFolder)
        finalURL = Paths.newFile(prefix: "录屏", ext: format.rawValue, in: folder)
        // 中间文件与最终文件同卷，避免写入未完成就被当作成片。
        let suffix = format == .mov ? "mov" : "mp4"
        let recURL = folder.appendingPathComponent(".录制中-\(UUID().uuidString).\(suffix)")
        let opts = ScreenRecorder.Options(
            rect: rect, screen: screen, fps: p.fps, clarity: p.clarity,
            container: format == .mov ? .mov : .mp4,
            withAudio: format != .gif,
            micUID: p.micID, micEnabled: p.micEnabled, systemAudio: p.recordSystemAudio,
            showCursor: p.showCursor, showClicks: p.showClicks,
            hideDesktopIcons: p.hideDesktopIcons, hideNotifications: p.dndWhileRecording)
        recorder = ScreenRecorder(options: opts, url: recURL)
        model.micEnabled = p.micEnabled && format != .gif
        model.zoomFactor = p.zoomFactor
    }

    // MARK: 开始

    func start() async throws {
        await MainActor.run { buildWindows(prefs) }
        recorder.onMicLevel = { [weak self] l in
            DispatchQueue.main.async { self?.micLevel(l) }
        }
        recorder.onFailure = { [weak self] msg in
            self?.toast(msg, icon: "exclamationmark.triangle.fill", color: Color(nsColor: Theme.red), dark: false)
            self?.stop()
        }
        do {
            try await recorder.start()
        } catch {
            await MainActor.run { uninstallKeyMonitors() }
            throw error
        }
        await MainActor.run {
            guard !stopping else { return }
            RecoveryStore.begin(recordingAt: recorder.url, final: finalURL, format: format)
            startTimers()
            installKeyMonitors()
            checkDisk(force: true)
        }
    }

    private func buildWindows(_ p: Prefs) {
        border = BorderWindow(rect: rect)
        border?.orderFrontRegardless()

        // 按键桌面提示不加入白名单；角标由引擎在成片内绘制。
        let anno = AnnotationWindow(rect: rect, model: annoModel)
        anno.onEscape = { [weak self] in self?.setAnnotating(false) }
        annoWindow = anno
        var recorded: Set<Int> = [anno.windowNumber]
        if let cam = p.cameraID, let w = CameraWindow(deviceUID: cam, rect: rect) {
            camera = w
            recorded.insert(w.windowNumber)
        }
        extraRecordedWindows.forEach { recorded.insert($0.windowNumber) }
        recorder.recordedWindowNumbers = recorded

        let bar = HostingPanel(ControlBarView(
            m: model,
            onAction: { [weak self] action in self?.perform(action) },
            onDrag: { [weak self] origin in self?.placeControlBar(at: origin) }))
        bar.level = .popUpMenu
        controlBar = bar
        bar.fit()
        placeControlBar()
        bar.orderFrontRegardless()
    }

    private func placeControlBar(at dragOrigin: CGPoint? = nil) {
        guard let bar = controlBar else { return }
        let size = bar.frame.size
        let initialY = rect.minY - size.height - 4
        let initial = CGPoint(x: rect.midX - size.width / 2,
                              y: initialY < screen.visibleFrame.minY + 4 ? rect.minY + 12 : initialY)
        let origin = dragOrigin ?? controlBarOrigin ?? initial
        let midpoint = CGPoint(x: origin.x + size.width / 2, y: origin.y + size.height / 2)
        let target = (dragOrigin != nil ? NSScreen.containing(NSEvent.mouseLocation) : nil)
            ?? NSScreen.containing(midpoint) ?? bar.screen ?? screen
        let clamped = clampToolbar(origin, size: size, in: target.visibleFrame)
        bar.setFrameOrigin(clamped)
        controlBarOrigin = clamped
        placeAnnotationBar()
        if model.zoomed { magnifier.repositionToolbar() }
    }

    private func clampToolbar(_ origin: CGPoint, size: CGSize, in vis: CGRect) -> CGPoint {
        let x = vis.minX + 4, y = vis.minY + 4
        return CGPoint(x: min(max(origin.x, x), max(x, vis.maxX - size.width - 4)),
                       y: min(max(origin.y, y), max(y, vis.maxY - size.height - 4)))
    }

    private func placeAnnotationBar() {
        guard let bar = controlBar, let tb = annoBar else { return }
        let anchor = bar.frame
        let vis = (NSScreen.containing(CGPoint(x: anchor.midX, y: anchor.midY)) ?? screen).visibleFrame
        let size = tb.frame.size
        let above = anchor.maxY - 8
        let y = above + size.height + 4 <= vis.maxY ? above : anchor.minY - size.height + 8
        tb.setFrameOrigin(clampToolbar(CGPoint(x: anchor.midX - size.width / 2, y: y), size: size, in: vis))
    }

    private func startTimers() {
        uiTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in self?.uiTick() }
    }

    private func installKeyMonitors() {
        guard prefs.showKeys, !stopping, !model.paused, monitors.isEmpty else { return }
        guard AccessibilityAccess.isTrusted else {
            toast("当前运行的 100Recorder 未取得辅助功能权限，本次不显示按键", icon: "keyboard", color: .orange)
            return
        }
        guard let global = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: { [weak self] in self?.keyPressed($0) }) else {
            toast("辅助功能已授权，但没能启动按键显示", icon: "keyboard", color: .orange)
            return
        }
        monitors.append(global)
        if let local = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            self?.keyPressed(event)
            return event
        }) {
            monitors.append(local)
        }
    }

    private func clearKeyHint() {
        keyCast?.clear()
        recorder.clearKeyHint()
    }

    private func uninstallKeyMonitors() {
        guard prefs.showKeys else { return }
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
        clearKeyHint()
    }

    private func keyPressed(_ event: NSEvent) {
        let key = Hotkey(key: Int(event.keyCode), event.modifierFlags)
        if let label = RecordingKeyLabel.make(key, isRepeat: event.isARepeat) { acceptKeyLabel(label) }
    }

    /// 仅 Carbon 分派的录制快捷键走这条路；点击菜单或工具条不会产生按键角标。
    func showHandledKey(_ action: HotkeyAction) {
        guard acceptsCommands, !monitors.isEmpty, action != .pauseToggle, action != .recordToggle,
              let key = HotkeyManager.shared.activeHotkey(action),
              let label = RecordingKeyLabel.make(key, handledByRecorder: true) else { return }
        acceptKeyLabel(label)
    }

    private func acceptKeyLabel(_ label: RecordingKeyLabel) {
        guard !monitors.isEmpty, !stopping, !model.paused else { return }
        guard RecordingKeyPrivacy.allowsCurrentFocus() else { clearKeyHint(); return }
        showKeyLabel(label, desktopFeedback: true)
    }

    private func showKeyLabel(_ label: RecordingKeyLabel, desktopFeedback: Bool) {
        guard prefs.showKeys, !stopping, !model.paused,
              let badge = RecordingKeyBadge(label, outputSize: recorder.outSize) else { return }
        recorder.showKeyHint(badge)
        if desktopFeedback {
            if keyCast == nil { keyCast = KeyCastWindow() }
            keyCast?.show(badge, in: rect, outputSize: recorder.outSize)
        }
    }

    /// 自测仅合成固定标签，不安装监听、不注入键盘事件，也不显示桌面反馈。
    func testKeyHint() {
        if let label = RecordingKeyLabel.fixture { showKeyLabel(label, desktopFeedback: false) }
    }

    // MARK: 状态刷新

    private func uiTick() {
        if keyCast?.isVisible == true, !RecordingKeyPrivacy.allowsCurrentFocus() { clearKeyHint() }
        recorder.elapsed { [weak self] t in
            DispatchQueue.main.async {
                guard let self else { return }
                self.model.elapsed = t
                AppController.shared.statusTitle(recording: t, paused: self.model.paused)
                let limit = self.prefs.durationLimit
                if limit > 0, t >= Double(limit * 60) { self.stop() }
                if !self.micChecked, t > 4, self.model.micEnabled {
                    self.micChecked = true
                    if self.maxMicLevel < 0.05 {
                        self.toast("麦克风好像没有声音，检查一下是否静音", icon: "mic.slash.fill", color: .orange)
                    }
                }
                self.checkDisk(force: false)
            }
        }
    }

    private func micLevel(_ l: Float) {
        model.level = l
        maxMicLevel = max(maxMicLevel, l)
    }

    private func checkDisk(force: Bool) {
        let now = CACurrentMediaTime()
        guard force || now - lastDiskCheck > 30 else { return }
        lastDiskCheck = now
        let values = try? finalURL.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        guard let free = values?.volumeAvailableCapacityForImportantUsage else { return }
        let minutes = Double(free) / recorder.bytesPerSecond / 60
        if minutes < 15 {
            toast("硬盘空间快满了，大约还能录 \(max(0, Int(minutes))) 分钟", icon: "externaldrive.fill.badge.exclamationmark", color: .orange)
        }
    }

    // MARK: 操作

    var acceptsCommands: Bool { model.ready && !stopping }
    var isStopping: Bool { stopping }
    var toolbarVisible: Bool { controlBar?.isVisible == true }
    var paused: Bool { model.paused }
    var annotating: Bool { model.annotating }
    var circleZoomSelected: Bool { model.zoomed && magnifier.candidateMode == .circle }
    var pushZoomSelected: Bool { model.zoomed && magnifier.candidateMode == .push }

    func enableCommands() { if !stopping { model.ready = true } }

    /// 状态栏菜单、快捷键及录制工具条共用动作与就绪判断。
    func perform(_ action: HotkeyAction) {
        guard acceptsCommands else { return }
        switch action {
        case .recordToggle: stop()
        case .pauseToggle: togglePause()
        case .annotateToggle: toggleAnnotate()
        case .zoomToggle: toggleZoom(.circle)
        case .pushZoomToggle: toggleZoom(.push)
        case .marker: addMarker()
        case .toolbarToggle: setToolbarVisible(!toolbarVisible)
        default: break
        }
    }

    private func setToolbarVisible(_ visible: Bool) {
        guard let bar = controlBar, visible != toolbarVisible else { return }
        if visible {
            placeControlBar()
            bar.orderFrontRegardless()
        } else {
            // 保留已提交的标注，但退出画布输入和放大。
            if model.annotating { setAnnotating(false, clearOnEnd: false) }
            if model.zoomed { magnifier.close() }
            bar.orderOut(nil)
            toastPanel?.orderOut(nil)
        }
    }

    func togglePause() {
        model.paused.toggle()
        recorder.setPaused(model.paused)
        if model.paused { uninstallKeyMonitors() }
        else { installKeyMonitors() }
        AppController.shared.statusTitle(recording: model.elapsed, paused: model.paused)
    }

    private lazy var magnifier: MagnifierController = {
        let m = MagnifierController(rect: rect, recorder: recorder, factor: prefs.zoomFactor)
        m.anchor = { [weak self] in self?.controlBar?.frame.insetBy(dx: 10, dy: 10) ?? .zero }
        m.onChange = { [weak self] on in self?.model.zoomed = on }
        m.onPush = { [weak self] in self?.perform(.pushZoomToggle) }
        m.circleShortcutHint = { HotkeyManager.shared.activeHotkey(.zoomToggle)?.display }
        m.pushShortcutHint = { HotkeyManager.shared.activeHotkey(.pushZoomToggle)?.display }
        m.isMainToolbarPoint = { [weak self] point in
            guard let bar = self?.controlBar, bar.isVisible else { return false }
            let body = NSBezierPath(roundedRect: bar.frame.insetBy(dx: 10, dy: 10), xRadius: 13, yRadius: 13)
            return body.contains(point)
        }
        return m
    }()

    private func toggleZoom(_ mode: MagnifierMode) {
        if magnifier.isActive, magnifier.candidateMode == mode {
            magnifier.close()
            return
        }
        if model.annotating { setAnnotating(false) }
        setToolbarVisible(true)
        magnifier.open(mode: mode)
    }

    /// 自测用：直接放大录制区域中间一块
    func testLens(circle: Bool) {
        recorder.setLens(ScreenRecorder.Lens(src: CGRect(x: 0.4, y: 0.4, width: 0.15, height: 0.15),
                                             factor: CGFloat(prefs.zoomFactor), circle: circle))
    }
    func testLensOff() { recorder.setLens(nil) }

    /// 自测用：对录制区域中间应用整幅慢推。
    func testPushZoom() { recorder.setPushZoom(at: CGPoint(x: rect.midX, y: rect.midY), factor: prefs.zoomFactor) }

    func toggleAnnotate() { setAnnotating(!model.annotating) }

    func setAnnotating(_ on: Bool, clearOnEnd: Bool = true) {
        guard on != model.annotating else { return }
        if on && magnifier.isActive { magnifier.close() }
        model.annotating = on
        annoWindow?.setActive(on)
        if on {
            setToolbarVisible(true)
            let tb = HostingPanel(AnnotationToolbar(
                model: annoModel,
                onUndo: { [weak self] in self?.annoWindow?.canvas.undo() },
                onRedo: { [weak self] in self?.annoWindow?.canvas.redo() },
                onClear: { [weak self] in self?.annoWindow?.canvas.clear() }))
            tb.level = .popUpMenu
            tb.fit()
            annoBar = tb
            placeAnnotationBar()
            tb.orderFrontRegardless()
        } else {
            annoBar?.orderOut(nil)
            annoBar = nil
            if clearOnEnd && prefs.annotationEnd == .clear { annoWindow?.canvas.clear() }
        }
    }

    func addMarker() {
        let t = model.elapsed
        markers.append(t)
        toast("已标记 \(Fmt.duration(t)) · 第 \(markers.count) 个记号", icon: "flag.fill")
    }

    func comingSoon(_ name: String) {
        toast("「\(name)」下一版提供", icon: "sparkles", color: Color(white: 0.2), dark: false)
    }

    func toast(_ text: String, icon: String = "info.circle.fill", color: Color = Color(nsColor: Theme.yellow), dark: Bool = true) {
        toastPanel?.orderOut(nil)
        let p = HostingPanel(ToastView(text: text, icon: icon, color: color, dark: dark), ignoresMouse: true)
        p.fit()
        let anchor = controlBar?.frame ?? CGRect(x: rect.midX, y: rect.minY + 40, width: 0, height: 0)
        p.setFrameOrigin(CGPoint(x: anchor.midX - p.frame.width / 2, y: anchor.maxY + (annoBar != nil ? 50 : 0)))
        p.orderFrontRegardless()
        toastPanel = p
        toastWork?.cancel()
        let w = DispatchWorkItem { [weak p] in p?.orderOut(nil) }
        toastWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4, execute: w)
    }

    // MARK: 停止

    func stop() {
        guard !stopping else { return }
        stopping = true
        uninstallKeyMonitors()
        setAnnotating(false)
        magnifier.close()
        uiTimer?.invalidate()
        let windows: [NSWindow?] = [border, controlBar, annoWindow, annoBar, toastPanel]
        windows.forEach { $0?.orderOut(nil) }
        camera?.stop()
        AppController.shared.statusTitle(recording: nil, paused: false)

        Task {
            let result = await finish()
            await MainActor.run {
                if let result {
                    RecoveryStore.end()
                    MarkerStore.save(markers, for: result)
                    if let editingSource, editingSource != result { MarkerStore.save(markers, for: editingSource) }
                } else if !FileManager.default.fileExists(atPath: recorder.url.path) {
                    RecoveryStore.end()
                }
                onFinished?(result, markers)
            }
        }
    }

    /// 放大已写入录制画面，停录后只保存原片或转换用户选定的 GIF 格式。
    private func finish() async -> URL? {
        guard let raw = await recorder.stop() else { return nil }
        let fm = FileManager.default
        if format == .gif {
            do {
                _ = try await MediaTools.makeGIF(from: raw, to: finalURL) { [weak self] p in
                    DispatchQueue.main.async { self?.onProcessing?(p) }
                }
                try? fm.removeItem(at: raw)
                return finalURL
            } catch {
                Log.write("生成 GIF 失败，保留 MP4 原片：\(error)")
                let fallback = Paths.newFile(prefix: "录屏原片", ext: "mp4", in: finalURL.deletingLastPathComponent())
                guard (try? fm.moveItem(at: raw, to: fallback)) != nil else { return nil }
                await MainActor.run { AppController.shared.showError("未能生成 GIF，已保存 MP4", error.localizedDescription) }
                return fallback
            }
        }

        do { try fm.moveItem(at: raw, to: finalURL) }
        catch { Log.write("保存原片失败，保留恢复文件：\(error)"); return nil }
        do { try await saveAudioRoles(for: finalURL) }
        catch { Log.write("保存录屏音轨信息失败：\(error)") }
        return finalURL
    }

    private func saveAudioRoles(for url: URL) async throws {
        let asset = AVURLAsset(url: url)
        var roles = VideoAudioTracks()
        for track in try await asset.loadTracks(withMediaType: .audio) {
            // 写入端固定用单声道麦克风、双声道电脑声音，空轨被省略也不会串轨。
            if recordsMicrophone && recordsSystemSound {
                let descriptions = try await track.load(.formatDescriptions)
                if let description = descriptions.first,
                   let channels = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee.mChannelsPerFrame {
                    if channels == 1 { roles.microphone = track.trackID }
                    if channels == 2 { roles.system = track.trackID }
                }
            } else if recordsMicrophone { roles.microphone = track.trackID }
            else if recordsSystemSound { roles.system = track.trackID }
        }
        try roles.save(for: url)
    }
}

enum MarkerStore {
    static func save(_ markers: [TimeInterval], for url: URL) {
        try? VideoSidecar.save(markers, kind: "markers", for: url)
    }

    static func load(for url: URL) -> [TimeInterval] {
        VideoSidecar.load("markers", for: url) ?? []
    }
}

/// 异常退出恢复：录制中写一个标记文件，正常结束时删除
enum RecoveryStore {
    private static var file: URL { Paths.support.appendingPathComponent("inprogress.json") }

    struct Entry: Codable { var recording: String; var final: String; var format: String }

    static func begin(recordingAt rec: URL, final: URL, format: VideoFormat) {
        let e = Entry(recording: rec.path, final: final.path, format: format.rawValue)
        if let d = try? JSONEncoder().encode(e) { try? d.write(to: file) }
    }

    static func end() { try? FileManager.default.removeItem(at: file) }

    static func pending() -> Entry? {
        guard let d = try? Data(contentsOf: file), let e = try? JSONDecoder().decode(Entry.self, from: d) else { return nil }
        return FileManager.default.fileExists(atPath: e.recording) ? e : { end(); return nil }()
    }
}
