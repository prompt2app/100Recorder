import AppKit
import SwiftUI
import AVFoundation

/// 全局调度：快捷键 → 框选 / 录屏 / 录音，状态栏图标
final class AppController: NSObject, NSMenuDelegate {
    static let shared = AppController()

    private var statusItem: NSStatusItem!
    private var selection: SelectionController?
    private var countdown: CountdownWindow?
    private var session: RecordingSession?
    private var audio: AudioSession?
    private var audioStarting = false
    private var audioPermissionPending = false
    private var errorPanel: CardWindow?
    private var processingCard: CardWindow?
    private var videoWindows: [URL: VideoResultWindowController] = [:]
    private let processing = ProcessingModel()
    private static let recentVideoKey = "recentVideoSource"
    private static let recentSaveModeKey = "recentVideoSaveMode"

    func setup() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = NSImage(systemSymbolName: "record.circle", accessibilityDescription: "100Recorder")
        statusItem.button?.imagePosition = .imageLeading
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        HotkeyManager.shared.onAction = { [weak self] a in
            if HotkeyAction.videoActions.contains(a) { self?.session?.showHandledKey(a) }
            self?.handle(a)
        }
        HotkeyManager.shared.install()
    }

    // MARK: 状态栏

    func statusTitle(recording t: TimeInterval?, paused: Bool) {
        guard let button = statusItem?.button else { return }
        if let t {
            button.image = NSImage(systemSymbolName: paused ? "pause.circle.fill" : "record.circle.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(paletteColors: [paused ? .systemOrange : .systemRed]))
            button.title = " " + Fmt.duration(t)
            button.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        } else {
            button.image = NSImage(systemSymbolName: "record.circle", accessibilityDescription: "100Recorder")
            button.title = ""
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let p = Settings.shared.p
        func item(_ title: String, _ hk: Hotkey? = nil, _ action: @escaping () -> Void) {
            let i = NSMenuItem(title: title + (hk.map { $0.isEmpty ? "" : "    \($0.display)" } ?? ""), action: #selector(menuAction(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = action
            menu.addItem(i)
        }
        func command(_ title: String, _ action: HotkeyAction) {
            item(title, HotkeyManager.shared.activeHotkey(action)) { [weak self] in self?.handle(action) }
        }
        func unavailable(_ title: String) {
            let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            i.isEnabled = false
            menu.addItem(i)
        }
        if let session {
            if session.acceptsCommands {
                command("停止录屏并保存", .recordToggle)
                command(session.paused ? "继续录屏" : "暂停录屏", .pauseToggle)
                command(session.annotating ? "结束标注" : "开始标注", .annotateToggle)
                command(session.circleZoomSelected ? "关闭圆形放大" : "打开圆形放大", .zoomToggle)
                command(session.pushZoomSelected ? "关闭整幅慢推" : "打开整幅慢推", .pushZoomToggle)
                command("打点标记", .marker)
                command(session.toolbarVisible ? "隐藏录制工具条" : "显示录制工具条", .toolbarToggle)
            } else {
                unavailable(session.isStopping ? "正在保存录屏…" : "正在启动录屏…")
            }
        } else if audioStarting || audioPermissionPending {
            unavailable("正在启动录音…")
        } else if audio != nil {
            command("停止录音并保存", .audioToggle)
            command("暂停/继续录音", .audioPause)
        } else if selection != nil || countdown != nil {
            command(countdown == nil ? "取消选区" : "取消倒计时", .recordToggle)
        } else {
            command("开始录屏", .recordToggle)
            command("开始录音", .audioToggle)
        }
        menu.addItem(.separator())
        if let path = UserDefaults.standard.string(forKey: Self.recentVideoKey),
           FileManager.default.fileExists(atPath: path) {
            let mode = UserDefaults.standard.string(forKey: Self.recentSaveModeKey).flatMap(SaveMode.init(rawValue:))
            item("打开最近的录屏") { [weak self] in self?.showVideoCard(URL(fileURLWithPath: path), saveMode: mode) }
        }
        item("录制记录…") { RecordingHistoryWindowController.shared.show() }
        item("打开录屏文件夹") { NSWorkspace.shared.open(Self.ensure(p.videoFolder)) }
        item("打开录音文件夹") { NSWorkspace.shared.open(Self.ensure(p.audioFolder)) }
        menu.addItem(.separator())
        item("设置…") { SettingsWindowController.shared.show() }
        item("权限引导…") { PermissionWindowController.shared.show() }
        menu.addItem(.separator())
        item("退出 100Recorder") { NSApp.terminate(nil) }
    }

    private static func ensure(_ path: String) -> URL {
        let u = URL(fileURLWithPath: path)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    @objc private func menuAction(_ sender: NSMenuItem) {
        (sender.representedObject as? () -> Void)?()
    }

    // MARK: 快捷键

    func handle(_ a: HotkeyAction) {
        if HotkeyAction.videoActions.contains(a), let session {
            session.perform(a)
            return
        }
        switch a {
        case .recordToggle:
            if let countdown { countdown.cancel(); self.countdown = nil }
            else if let selection { selection.cancel() }
            else { startSelection() }
        case .audioToggle:
            guard !audioStarting else { return }
            if let audio { audio.stop() } else { startAudio() }
        case .audioPause:
            if !audioStarting { audio?.togglePause() }
        default:
            break
        }
    }

    // MARK: 录屏

    func startSelection() {
        guard selection == nil, countdown == nil, session == nil, audio == nil, !audioPermissionPending else { return }
        guard PermissionWindowController.screenGranted else {
            PermissionWindowController.shared.show()
            return
        }
        let s = SelectionController()
        s.onCancel = { [weak self] in self?.selection = nil }
        s.onStart = { [weak self] rect, screen, prefs in
            self?.selection = nil
            self?.beginRecording(rect: rect, screen: screen, prefs: prefs)
        }
        selection = s
        s.begin()
    }

    private func beginRecording(rect: CGRect, screen: NSScreen, prefs: Prefs) {
        let secs = prefs.countdown
        if secs > 0 {
            let c = CountdownWindow(rect: rect, seconds: secs)
            countdown = c
            c.run { [weak self, weak c] in
                guard let self, let c, self.countdown === c else { return }
                self.countdown = nil
                self.launchSession(rect: rect, screen: screen, prefs: prefs)
            }
        } else {
            launchSession(rect: rect, screen: screen, prefs: prefs)
        }
    }

    private func launchSession(rect: CGRect, screen: NSScreen, prefs: Prefs) {
        guard session == nil, audio == nil, !audioPermissionPending else { return }
        let s = RecordingSession(rect: rect, screen: screen, prefs: prefs)
        session = s
        s.onProcessing = { [weak self] p in self?.showProcessing(p) }
        s.onFinished = { [weak self, weak s] url, _ in
            guard let self, let s else { return }
            self.session = nil
            self.processingCard?.dismiss()
            self.processingCard = nil
            self.finishVideo(url, source: s.editingSource, action: s.finishAction, saveMode: s.saveMode)
        }
        Task {
            do {
                try await s.start()
                await MainActor.run { s.enableCommands() }
            } catch {
                Log.write("开始录屏失败：\(error)")
                await MainActor.run {
                    s.stop()
                    self.showError("没能开始录屏", error.localizedDescription)
                }
            }
        }
    }

    /// 开发调试：不弹界面，直接录主屏中间一块，几秒后停止并写日志
    func testRecord(seconds: Double) {
        let scr = NSScreen.main!
        let env = ProcessInfo.processInfo.environment
        let r = env["REC_FULL"] != nil ? scr.frame : CGRect(x: scr.frame.midX - 320, y: scr.frame.midY - 180, width: 640, height: 360)
        let s = RecordingSession(rect: r, screen: scr)
        session = s
        s.onFinished = { url, _ in
            Log.write("测试录制结果：\(url?.path ?? "失败") 大小=\(url.map { Fmt.fileSize($0) } ?? 0)")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { NSApp.terminate(nil) }
        }
        Task {
            do { try await s.start() } catch { Log.write("测试录制启动失败：\(error)") }
            if env["REC_ZOOM"] != nil {
                try? await Task.sleep(for: .seconds(1))
                await MainActor.run { s.testLens(circle: false) }
                Log.write("测试：已触发放大")
            }
            try? await Task.sleep(for: .seconds(seconds))
            await MainActor.run { s.stop() }
        }
    }

    /// 开发调试：直接录几秒音，写日志后退出
    func testAudio(seconds: Double) {
        let a = AudioSession()
        audio = a
        a.onFinished = { url, err in
            Log.write("测试录音结果：\(url?.path ?? "失败 \(err ?? "")") 大小=\(url.map { Fmt.fileSize($0) } ?? 0)")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { NSApp.terminate(nil) }
        }
        Task {
            do { try await a.start() } catch { Log.write("测试录音启动失败：\(error)") }
            try? await Task.sleep(for: .seconds(seconds))
            await MainActor.run { a.stop() }
        }
    }

    private func finishVideo(_ url: URL?, source: URL?, action: FinishAction, saveMode: SaveMode) {
        guard let url else {
            showError("未能保存录屏", "录制可能太短或被系统中断；若有可用的恢复文件，下次打开时可以恢复。")
            return
        }
        let original = source ?? url
        RecordingHistory.shared.add(original, kind: .video, finished: url, saveMode: saveMode)
        UserDefaults.standard.set(original.path, forKey: Self.recentVideoKey)
        UserDefaults.standard.set(saveMode.rawValue, forKey: Self.recentSaveModeKey)
        if saveMode != .file { copyVideoLink(url) }
        switch action {
        case .none: break
        case .card: showVideoCard(original, saveMode: saveMode)
        case .play: NSWorkspace.shared.open(url)
        case .reveal: NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    private func copyVideoLink(_ url: URL) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([url as NSURL])
    }

    private func showProcessing(_ p: Double) {
        processing.progress = p
        if processingCard == nil {
            let card = CardWindow(ProcessingCardView(m: processing))
            processingCard = card
            card.present()
        }
    }

    // 文字稿现常驻；opensTranscript 保留给旧的调试入口调用。
    func showVideoCard(_ url: URL, saveMode: SaveMode? = nil, opensTranscript _: Bool = false) {
        let source = VideoSidecar.canonicalURL(url)
        if let existing = videoWindows[source] { existing.show(); return }
        let controller = VideoResultWindowController(url: source, onSaved: { [weak self] saved, format, compressed in
            MarkerStore.save(MarkerStore.load(for: source), for: saved)
            RecordingHistory.shared.linkExport(saved, format: format, compressed: compressed, for: source)
            if let saveMode, saveMode != .file { self?.copyVideoLink(saved) }
        }, onTextSaved: { RecordingHistory.shared.linkText($0, for: source) })
        controller.onClose = { [weak self] in self?.videoWindows[source] = nil }
        videoWindows[source] = controller
        controller.show()
    }

    func showAudioCard(_ url: URL, transcribe: Bool) {
        weak var card: CardWindow?
        let model = AudioCardModel(url: url, transcribe: transcribe)
        let panel = CardWindow(AudioCardView(m: model, onClose: { card?.dismiss() },
                                            onTextSaved: { RecordingHistory.shared.linkText($0, for: url) }))
        panel.onDismiss = { [weak model] in model?.stop() }
        card = panel
        panel.present()
    }

    // MARK: 录音

    func startAudio() {
        guard audio == nil, session == nil, selection == nil, countdown == nil, !audioPermissionPending,
              !RecordingAudioPreview.shared.blocksRecording else { return }
        let st = AVCaptureDevice.authorizationStatus(for: .audio)
        if st == .notDetermined {
            audioPermissionPending = true
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] ok in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.audioPermissionPending = false
                    if ok { self.startAudio() }
                    else { PermissionWindowController.shared.show() }
                }
            }
            return
        }
        guard st == .authorized else {
            PermissionWindowController.shared.show()
            return
        }
        let a = AudioSession()
        audioStarting = true
        audio = a
        a.onFinished = { [weak self] url, err in
            self?.audioStarting = false
            self?.audio = nil
            if let url { self?.finishAudio(url) } else { self?.showError("录音保存失败", err ?? "") }
        }
        Task {
            do {
                try await a.start()
                await MainActor.run { self.audioStarting = false }
            } catch {
                await MainActor.run {
                    self.audioStarting = false
                    self.audio = nil
                    self.showError("没能开始录音", error.localizedDescription)
                }
            }
        }
    }

    private func finishAudio(_ url: URL) {
        RecordingHistory.shared.add(url, kind: .audio)
        let p = Settings.shared.p
        switch p.audioFinish {
        case .none:
            if p.autoTranscribe { Task { _ = await Transcriber.transcribe(url) } }
        case .card:
            showAudioCard(url, transcribe: p.autoTranscribe)
        case .play: NSWorkspace.shared.open(url)
        case .reveal: NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    // MARK: 提示

    func showError(_ title: String, _ detail: String) {
        var card: CardWindow?
        let view = VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(title).font(.system(size: 13, weight: .semibold))
                Spacer()
                Button("知道了") { card?.dismiss() }.controlSize(.small)
            }
            if !detail.isEmpty { Text(detail).font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
        }
        .padding(14)
        .frame(width: 320)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color(nsColor: .windowBackgroundColor)))
        card = CardWindow(view)
        card?.present()
    }

    /// 异常退出后询问是否恢复
    func checkRecovery() {
        guard let e = RecoveryStore.pending() else { return }
        let rec = URL(fileURLWithPath: e.recording)
        Task { @MainActor in
            // 没写完的文件读不出时长，就没有可恢复的内容
            if await MediaTools.duration(rec) > 0 {
                self.askRecovery(e, rec)
            } else {
                Log.write("上次录制中断，文件无法读取，已移到废纸篓：\(rec.path)")
                NSWorkspace.shared.recycle([rec]) { _, _ in }
                RecoveryStore.end()
            }
        }
    }

    private func askRecovery(_ e: RecoveryStore.Entry, _ rec: URL) {
        var card: CardWindow?
        let view = VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.counterclockwise.circle.fill").foregroundStyle(.orange)
                Text("上次录屏意外中断了").font(.system(size: 13, weight: .semibold))
            }
            Text("已经录下的部分还在，要恢复出来吗？").font(.system(size: 12)).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("不要了，移到废纸篓") {
                    NSWorkspace.shared.recycle([rec]) { _, _ in }
                    RecoveryStore.end()
                    card?.dismiss()
                }
                .controlSize(.small)
                Button("恢复这段录屏") {
                    card?.dismiss()
                    Task { @MainActor in
                        let final = URL(fileURLWithPath: e.final)
                        let folder = final.deletingLastPathComponent()
                        let fm = FileManager.default
                        let out = Paths.newFile(prefix: "录屏恢复", ext: e.format, in: folder)
                        do {
                            if e.format == "gif" {
                                _ = try await MediaTools.makeGIF(from: rec, to: out)
                                try? fm.removeItem(at: rec)
                            } else {
                                try fm.moveItem(at: rec, to: out)
                            }
                            RecoveryStore.end()
                            RecordingHistory.shared.add(out, kind: .video)
                            self.showVideoCard(out)
                        } catch {
                            self.showError("恢复失败，录制文件仍保留", error.localizedDescription)
                        }
                    }
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(14)
        .frame(width: 340)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color(nsColor: .windowBackgroundColor)))
        card = CardWindow(view)
        card?.present()
    }
}
