import AppKit
import AVFoundation
import CoreImage
import ImageIO
import Speech

/// 自测：Recorder --selftest，把录屏、录音主要功能自动跑一遍，结果写到日志后退出。
/// 测试文件放在临时目录，跑完删除；原有设置测试前备份、测试后还原。
@MainActor
enum SelfTest {
    private static var passed = 0
    private static var failed: [String] = []

    static func run() {
        Task { @MainActor in
            let saved = Settings.shared.p
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("recorder-selftest")
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            Settings.shared.p.videoFolder = dir.path
            Settings.shared.p.audioFolder = dir.path
            Settings.shared.p.countdown = 0
            Settings.shared.p.videoFinish = .none
            Settings.shared.p.audioFinish = .none
            Settings.shared.p.saveMode = .file
            Settings.shared.p.durationLimit = 0
            Log.write("===== 自测开始 =====")

            if ProcessInfo.processInfo.environment["REC_AUDIO_ONLY"] == nil {
            // 0. 画中画放大：录制区域盖一个测试图案窗口，只录这个图案，检查小窗效果
            Settings.shared.p.videoFormat = .mp4
            Settings.shared.p.zoomFactor = 2
            if let url = await recordPattern() {
                await checkVideo(url, name: "框选放大（方形→圆形→关闭）", minDuration: 5, maxDuration: 6.6, audioTracks: 2)
                let keep = URL(fileURLWithPath: "/tmp/recorder-pip-test.mp4")
                try? FileManager.default.removeItem(at: keep)
                try? FileManager.default.copyItem(at: url, to: keep)
            }
            if ProcessInfo.processInfo.environment["REC_PIP_ONLY"] == nil {
            // 1. 全屏 mp4：整幅慢推、手动放大、暂停/继续、标注、打点
            Settings.shared.p.videoFormat = .mp4
            Settings.shared.p.cameraID = nil
            if let url = await record(full: true, seconds: 7, actions: { s in
                try? await Task.sleep(for: .seconds(1)); s.testPushZoom()
                try? await Task.sleep(for: .seconds(1.5)); s.testLens(circle: false)
                try? await Task.sleep(for: .seconds(0.5)); s.togglePause()
                try? await Task.sleep(for: .seconds(1)); s.togglePause()
                try? await Task.sleep(for: .seconds(0.5)); s.toggleAnnotate()
                try? await Task.sleep(for: .seconds(0.5)); s.toggleAnnotate()
                s.addMarker()
            }) {
                await checkVideo(url, name: "全屏 mp4 + 放大/暂停/标注/打点", minDuration: 4.5, maxDuration: 7.5, audioTracks: 2)
                // 2. 压缩
                do {
                    let out = dir.appendingPathComponent("compressed.mp4")
                    try await MediaTools.export(source: url, to: out, draft: .empty, format: .mp4, compressed: true)
                    let ok = await MediaTools.duration(out) > 1
                    check("压缩", ok, "\(Fmt.size(Fmt.fileSize(url))) → \(Fmt.size(Fmt.fileSize(out)))")
                } catch { check("压缩", false, "\(error)") }
                // 4. 卡片能正常加载
                let m = VideoCardModel(url: url)
                try? await Task.sleep(for: .seconds(1.5))
                check("视频卡片加载", m.duration > 0 && m.pixel.width > 0, "时长 \(m.duration) 尺寸 \(m.pixel)")
            }

            // 5. 区域 mov，不录麦克风
            Settings.shared.p.videoFormat = .mov
            Settings.shared.p.micEnabled = false
            if let url = await record(full: false, seconds: 3, actions: { _ in }) {
                await checkVideo(url, name: "区域 mov（不录麦克风）", minDuration: 2, maxDuration: 3.6, audioTracks: 1)
            }
            Settings.shared.p.micEnabled = true

            // 6. gif
            Settings.shared.p.videoFormat = .gif
            if let url = await record(full: false, seconds: 3, actions: { _ in }) {
                let frames = CGImageSourceCreateWithURL(url as CFURL, nil).map { CGImageSourceGetCount($0) } ?? 0
                check("gif", frames > 10, "\(frames) 帧 \(Fmt.size(Fmt.fileSize(url)))")
            }

            // 7. 60 帧 超清
            Settings.shared.p.videoFormat = .mp4
            Settings.shared.p.fps = 60
            Settings.shared.p.clarity = .uhd
            if let url = await record(full: true, seconds: 3, actions: { s in
                try? await Task.sleep(for: .seconds(1)); s.testPushZoom()
            }) {
                await checkVideo(url, name: "全屏 60 帧超清 + 整幅慢推", minDuration: 2, maxDuration: 3.6, audioTracks: 2)
            }

            }
            }
            // 8. 录音三种格式
            for f in AudioFormat.allCases {
                Settings.shared.p.audioFormat = f
                if let url = await recordAudio(seconds: 3) {
                    let d = await MediaTools.duration(url)
                    check("录音 \(f.rawValue)", d > 2 && d < 4, "时长 \(String(format: "%.1f", d))s 大小 \(Fmt.size(Fmt.fileSize(url)))")
                    if f == .mp3 {
                        let w = MediaTools.waveform(url, bins: 40)
                        check("录音波形", w.count >= 30, "\(w.count) 段")
                        switch await Transcriber.transcribe(url) {
                        case .lines(let l): check("转文字", true, "\(l.count) 句")
                        case .unavailable(let why): Log.write("自测 ⚠️ 转文字未执行：\(why)")
                        }
                    }
                }
            }

            // 9. 录音 + 电脑声音（混音）
            Settings.shared.p.audioFormat = .m4a
            Settings.shared.p.audioSystemSound = true
            if let url = await recordAudio(seconds: 3) {
                let d = await MediaTools.duration(url)
                check("录音 + 电脑声音", d > 2 && d < 4, "时长 \(String(format: "%.1f", d))s 大小 \(Fmt.size(Fmt.fileSize(url)))")
            }
            // 10. 关闭降噪
            Settings.shared.p.audioSystemSound = false
            Settings.shared.p.noiseReduction = false
            Settings.shared.p.audioFormat = .mp3
            if let url = await recordAudio(seconds: 3) {
                let d = await MediaTools.duration(url)
                check("录音（不降噪）", d > 2 && d < 4, "时长 \(String(format: "%.1f", d))s")
            }

            Settings.shared.p = saved
            try? FileManager.default.removeItem(at: dir)
            Log.write("===== 自测结束：通过 \(passed) 项，失败 \(failed.count) 项 \(failed.isEmpty ? "" : failed.joined(separator: "、")) =====")
            try? await Task.sleep(for: .seconds(0.5))
            NSApp.terminate(nil)
        }
    }

    /// 只读回归指定视频的麦克风轨；不保存缓存或文字稿，不打印讲话内容。
    static func videoTranscript(source: URL) {
        Task { @MainActor in
            guard SFSpeechRecognizer.authorizationStatus() == .authorized else {
                print("当前实例未取得语音识别授权，未读取视频"); exit(EXIT_FAILURE)
            }
            var roles = VideoAudioTracks.load(for: source) ?? VideoAudioTracks()
            if roles.microphone == nil {
                do {
                    for track in try await AVURLAsset(url: source).loadTracks(withMediaType: .audio) {
                        let formats = try await track.load(.formatDescriptions)
                        if let format = formats.first, format.audioStreamBasicDescription?.mChannelsPerFrame == 1 {
                            roles.microphone = track.trackID
                            break
                        }
                    }
                } catch { print("无法读取测试素材音轨"); exit(EXIT_FAILURE) }
            }
            guard let mic = roles.microphone else { print("未找到麦克风或单声道测试轨"); exit(EXIT_FAILURE) }
            let audio = VideoSpeechSource(id: "track-\(mic)", title: "麦克风", trackIDs: [mic])
            switch await Transcriber.transcribeVideo(source, source: audio, roles: roles, force: true, cacheResult: false) {
            case .lines(let lines, let missedRanges):
                print("录屏转写：\(lines.count) 句，\(lines.map { $0.text.count }.reduce(0, +)) 字，\(missedRanges.count) 个有声区间未识别")
                for line in lines {
                    print(String(format: "%.2f–%.2f 秒：%d 字", line.time, line.time + (line.duration ?? 0), line.text.count))
                }
                exit(EXIT_SUCCESS)
            case .unavailable(let message):
                print(message)
                exit(EXIT_FAILURE)
            }
        }
    }

    /// 只读取一段人工合成的素材，不录屏、不访问麦克风或私人桌面。
    static func videoEffects(source: URL, folder: URL) {
        Task { @MainActor in
            do {
                let duration = await MediaTools.duration(source)
                guard duration.isFinite, duration > 1.8 else { throw RecError("需要至少 1.8 秒的视频素材") }
                let sourceBytes = try Data(contentsOf: source)
                try workflowChecks(source: source, folder: folder)
                try recordingInteractionChecks(folder: folder)
                try selectionEscapeChecks()
                for (name, ok) in Transcriber.videoChunkSelfTest() {
                    check(name, ok, "合成音频，不调用系统识别")
                }
                RecordingKeyHintSelfTest.run { name, ok in check(name, ok, "仅使用合成键值和画面") }
                do {
                    let encoded = try await RecordingKeyHintSelfTest.encodedStaticFrames(in: folder)
                    check("按键提示实际写入成片左下角", encoded, "抽查合成 MP4 的显示前、显示中和消失后")
                } catch { check("按键提示成片", false, error.localizedDescription) }
                do {
                    for (name, ok) in try await SubtitleSelfTest.checks(source: source, folder: folder) {
                        check(name, ok, "合成视频与字幕")
                    }
                } catch { check("单行字幕导出", false, error.localizedDescription) }
                do {
                    for result in try await VideoAudioGainSelfTest.run() {
                        check(result.name, result.passed, result.detail)
                    }
                } catch { check("音轨增益导出", false, error.localizedDescription) }
                let original = AVURLAsset(url: source)
                let audioCount = try await original.loadTracks(withMediaType: .audio).count
                let withoutText = folder.appendingPathComponent("without-text.mp4")
                let withText = folder.appendingPathComponent("with-text.mov")
                let draft = VideoDraft(manualZoom: [ManualZoomSegment(start: 0, duration: 1.8, scale: 2, x: 0.12, y: 0.12)],
                                       subtitles: [VideoSubtitle(start: 0.4, duration: 1.1, text: "字幕测试", x: 0, y: 0)],
                                       includeSubtitles: true, subtitlePosition: .bottom)
                var inherited = draft
                inherited.subtitles[0].x = nil
                inherited.subtitles[0].y = nil
                inherited.subtitlePosition = .top
                let globalText = folder.appendingPathComponent("global-text.mp4")
                try await VideoComposition.export(source: source, to: withoutText, draft: draft, includeSubtitles: false)
                try await VideoComposition.export(source: source, to: withText, draft: draft)
                try await VideoComposition.export(source: source, to: globalText, draft: inherited)
                for url in [withoutText, withText, globalText] {
                    await checkVideo(url, name: url.lastPathComponent, minDuration: duration - 0.15,
                                     maxDuration: duration + 0.15, audioTracks: audioCount)
                }
                check("原片未改动", try Data(contentsOf: source) == sourceBytes, source.lastPathComponent)
                let src = try await sampleFrame(source)
                let zoom = try await sampleFrame(withoutText)
                let text = try await sampleFrame(withText)
                check("不再应用旧草稿的放大", frameDifference(src, zoom) == 0,
                      "相同时间的原片与无字幕导出画面一致")
                let focus = CGPoint(x: 0, y: 1)
                let transition = ScreenRecorder.PushTransition(from: .init(focus: focus),
                                                               to: .init(focus: focus, scale: 2), start: 1, duration: 1.2)
                check("整幅慢推用视频时间缓动", transition.value(at: 0.8).scale == 1 &&
                      abs(transition.value(at: 1.6).scale - 1.5) < 0.001 && transition.value(at: 2.5).scale == 2,
                      "开始前、动画中、结束后分别为 1×、1.5×、2×")
                let newFocus = CGPoint(x: 1, y: 0)
                let redirected = transition.retarget(to: .init(focus: newFocus, scale: 2), at: 1.6)
                check("连续慢推从当前焦点和倍率接续",
                      abs(redirected.value(at: 1.6).scale - 1.5) < 0.001 && redirected.value(at: 1.6).focus == focus &&
                      abs(redirected.value(at: 2.2).focus.x - 0.5) < 0.001 && redirected.value(at: 3).focus == newFocus,
                      "重选焦点时不跳回原始倍率")
                let scaled = VideoComposition.zoomed(CIImage(cgImage: src), scale: 2, focus: focus)
                check("贴边推近保持画面尺寸", scaled.extent.size == CGSize(width: src.width, height: src.height), "裁剪后尺寸不变")
                let textSize = CGSize(width: text.width, height: text.height)
                let topLeft = CGRect(x: 0, y: 0, width: textSize.width / 3, height: textSize.height / 3)
                let bottomRight = topLeft.offsetBy(dx: textSize.width * 2 / 3, dy: textSize.height * 2 / 3)
                if let a = zoom.cropping(to: topLeft), let b = text.cropping(to: topLeft),
                   let c = zoom.cropping(to: bottomRight), let d = text.cropping(to: bottomRight) {
                    check("单句位置覆盖全局下方", frameDifference(a, b) > frameDifference(c, d) + 700,
                          "文字按单句设置合成在左上角")
                } else { check("字幕定位", false, "无法比较画面") }
                let global = try await sampleFrame(globalText)
                let topCenter = topLeft.offsetBy(dx: textSize.width / 3, dy: 0)
                let bottomCenter = topCenter.offsetBy(dx: 0, dy: textSize.height * 2 / 3)
                if let a = zoom.cropping(to: topCenter), let b = global.cropping(to: topCenter),
                   let c = zoom.cropping(to: bottomCenter), let d = global.cropping(to: bottomCenter) {
                    check("未单独定位的字幕跟随全局上方", frameDifference(a, b) > frameDifference(c, d) + 700,
                          "文字只在上方中央合成")
                } else { check("全局字幕定位", false, "无法比较画面") }
                do {
                    try await VideoComposition.export(source: source, to: withoutText, draft: draft)
                    check("同名保护", false, "不应覆盖成片")
                } catch { check("同名保护", true, error.localizedDescription) }
                let compressed = folder.appendingPathComponent("compressed.mp4")
                try await MediaTools.export(source: source, to: compressed, draft: draft, format: .mp4, compressed: true)
                await checkVideo(compressed, name: "压缩视频保留时长和音轨", minDuration: duration - 0.15,
                                 maxDuration: duration + 0.15, audioTracks: audioCount)
                check("压缩视频有画面", try await sampleFrame(compressed).width == src.width,
                      "压缩不改变画面宽度")
                let normalGIF = folder.appendingPathComponent("normal.gif")
                let compressedGIF = folder.appendingPathComponent("compressed.gif")
                try await MediaTools.export(source: source, to: normalGIF, draft: draft, format: .gif, compressed: false)
                try await MediaTools.export(source: source, to: compressedGIF, draft: draft, format: .gif, compressed: true)
                if let a = CGImageSourceCreateWithURL(normalGIF as CFURL, nil),
                   let b = CGImageSourceCreateWithURL(compressedGIF as CFURL, nil) {
                    check("GIF 压缩减少帧数", CGImageSourceGetCount(a) > CGImageSourceGetCount(b) && CGImageSourceGetCount(b) > 0,
                          "标准 12 帧／秒，压缩 8 帧／秒")
                    let compressedTime = (0..<CGImageSourceGetCount(b)).reduce(0.0) { sum, index in
                        let frame = CGImageSourceCopyPropertiesAtIndex(b, index, nil) as? [CFString: Any]
                        let props = frame?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
                        return sum + (props?[kCGImagePropertyGIFUnclampedDelayTime] as? Double ?? 0)
                    }
                    check("压缩 GIF 不因降低帧率而明显缩短", abs(compressedTime - duration) <= 0.15,
                          "GIF 时长 \(compressedTime) 秒，原片 \(duration) 秒")
                } else { check("GIF 导出", false, "无法读取导出的 GIF") }
                do {
                    try await VideoComposition.export(source: source, to: source, draft: draft, replaceExisting: true)
                    check("原片覆盖保护", false, "不应覆盖原片")
                } catch {
                    check("原片覆盖保护", try Data(contentsOf: source) == sourceBytes, error.localizedDescription)
                }
                let cancelled = folder.appendingPathComponent("cancelled.gif")
                let task = Task { try await MediaTools.export(source: source, to: cancelled, draft: draft, format: .gif, compressed: true) }
                task.cancel()
                do {
                    try await task.value
                    check("取消导出", false, "取消后不应生成文件")
                } catch {
                    check("取消导出", !FileManager.default.fileExists(atPath: cancelled.path), "不留下导出文件")
                }
            } catch { check("视频成片", false, error.localizedDescription) }
            print("效果自测：通过 \(passed) 项，失败 \(failed.count) 项 \(failed.joined(separator: "、"))")
            exit(failed.isEmpty ? EXIT_SUCCESS : EXIT_FAILURE)
        }
    }

    /// 把模拟事件直接交给 Recorder 自己的窗口，不注入系统输入，不启动采集。
    private static func recordingInteractionChecks(folder: URL) throws {
        guard let screen = NSScreen.main else { throw RecError("无显示器，无法验证录制浮窗") }
        let visible = screen.visibleFrame
        let rect = CGRect(x: visible.midX - 180, y: visible.midY - 120, width: 360, height: 240)
        let options = ScreenRecorder.Options(rect: rect, screen: screen, fps: 30, clarity: .sd,
                                             container: .mp4, withAudio: false, micUID: nil, micEnabled: false,
                                             systemAudio: false, showCursor: false, showClicks: false,
                                             hideDesktopIcons: false, hideNotifications: false)
        let recorder = ScreenRecorder(options: options, url: folder.appendingPathComponent("unused.mp4"))
        let magnifier = MagnifierController(rect: rect, recorder: recorder, factor: 2)
        magnifier.anchor = { CGRect(x: rect.midX - 125, y: rect.minY - 66, width: 250, height: 64) }
        defer { magnifier.close() }
        magnifier.open()
        guard let window = NSApp.windows.first(where: { $0.identifier?.rawValue == "Recorder.Magnifier.Selection" && $0.isVisible }),
              let selector = window.contentView else { throw RecError("未找到放大选点层") }

        let a = CGPoint(x: 75, y: 165), b = CGPoint(x: 225, y: 155)
        func send(_ kind: NSEvent.EventType, at point: CGPoint) throws {
            try sendMouse(kind, at: point, to: selector)
        }
        let globalA = window.convertPoint(toScreen: selector.convert(a, to: nil))
        let globalB = window.convertPoint(toScreen: selector.convert(b, to: nil))
        try send(.leftMouseDown, at: a)
        check("按下鼠标时尚未确认放大", magnifier.selectedPoint == nil, "只在有效松手后确认")
        try send(.leftMouseUp, at: a)
        check("第一点确认后保留选点层", magnifier.selectedPoint == globalA && window.isVisible, "无需重新选点")
        try send(.leftMouseDown, at: b)
        try send(.leftMouseDragged, at: CGPoint(x: -5, y: b.y))
        try send(.leftMouseUp, at: b)
        check("拖出选区再松手不换焦点", magnifier.selectedPoint == globalA, "只接受有效单击")
        magnifier.isMainToolbarPoint = { $0 == globalB }
        try send(.leftMouseDown, at: b)
        try send(.leftMouseUp, at: b)
        check("工具条位置不会确认选点", magnifier.selectedPoint == globalA, "工具条优先")
        magnifier.isMainToolbarPoint = { _ in false }
        try send(.leftMouseDown, at: b)
        try send(.leftMouseUp, at: b)
        check("连续单击替换为新焦点", magnifier.selectedPoint == globalB && window.isVisible, "只有当前焦点")
        magnifier.open(mode: .push)
        try send(.leftMouseDown, at: a)
        check("切换慢推并按下仍等候松手", magnifier.candidateMode == .push && magnifier.selectedPoint == globalB,
              "候选和已应用效果分开")
        try send(.leftMouseUp, at: a)
        check("慢推松手确认新焦点", magnifier.selectedPoint == globalA, "复用同一选点层")
        try send(.leftMouseDown, at: b)
        magnifier.close()
        try sendMouse(.leftMouseUp, at: b, to: selector, in: window)
        check("关闭时取消未完成选点", !magnifier.isActive && !window.isVisible && magnifier.selectedPoint == nil,
              "松手不会复活放大")
        try annotationInteractionChecks(rect: rect)
    }

    private static func selectionEscapeChecks() throws {
        guard let screen = NSScreen.main else { throw RecError("无显示器，无法验证选区取消") }
        for showsPanel in [false, true] {
            let selection = SelectionController()
            defer { selection.close() }
            var cancelled = 0
            selection.onCancel = { cancelled += 1 }
            selection.begin(capturesScreenshots: false)
            if showsPanel {
                selection.demoSelect(CGRect(x: screen.frame.midX - 180, y: screen.frame.midY - 110,
                                            width: 360, height: 220))
            }
            guard let window = NSApp.windows.compactMap({ $0 as? SelectionWindow }).first(where: { $0.isVisible && $0.targetScreen == screen }),
                  let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                windowNumber: window.windowNumber, context: nil, characters: "\u{1b}",
                                                charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53) else {
                throw RecError("无法构造选区 Esc 测试事件")
            }
            if showsPanel, let content = window.contentView {
                let control = NSButton(title: "合成测试控件", target: nil, action: nil)
                content.addSubview(control)
                window.makeFirstResponder(control)
            }
            window.sendEvent(escape)
            check(showsPanel ? "录前控件有焦点时 Esc 取消" : "选区 Esc 取消", cancelled == 1 && !window.isVisible,
                  "不开始录制，不采集屏幕")
        }
    }

    private static func annotationInteractionChecks(rect: CGRect) throws {
        let model = AnnotationModel()
        let window = AnnotationWindow(rect: rect, model: model)
        window.ignoresMouseEvents = false
        defer { window.setActive(false); window.orderOut(nil) }
        let canvas = window.canvas
        let a = CGPoint(x: 35, y: 35), b = CGPoint(x: 115, y: 115)
        let edge = CGPoint(x: a.x, y: 75), center = CGPoint(x: 75, y: 75)
        let destination = CGPoint(x: 80, y: 90), movedA = CGPoint(x: 80, y: 50)
        model.tool = .ellipse
        func drag(from start: CGPoint, to end: CGPoint, flags: NSEvent.ModifierFlags = []) throws {
            try sendMouse(.leftMouseDown, at: start, to: canvas, flags: flags)
            try sendMouse(.leftMouseDragged, at: end, to: canvas, flags: flags)
            try sendMouse(.leftMouseUp, at: end, to: canvas, flags: flags)
        }
        try drag(from: a, to: b)
        check("圆框只在边线上可抓取", canvas.interactionCursor(at: edge, shift: false) === NSCursor.openHand &&
              canvas.interactionCursor(at: center, shift: false) === NSCursor.crosshair,
              "空心处仍可新画")
        try sendMouse(.leftMouseDown, at: edge, to: canvas)
        try sendMouse(.leftMouseDragged, at: destination, to: canvas)
        check("拖动显示握住手形且仅预览", canvas.interactionCursor(at: destination, shift: false) === NSCursor.closedHand &&
              canvas.strokes.first?.points.first == a, "松手前不改已提交笔迹")
        var exited = false
        window.onEscape = { exited = true }
        canvas.cancelOperation(nil)
        try sendMouse(.leftMouseUp, at: destination, to: canvas)
        check("取消拖动恢复原位", !exited && canvas.strokes.count == 1 && canvas.strokes.first?.points.first == a,
              "取消后松手不提交，也不退出标注")
        try drag(from: edge, to: destination)
        let moved = canvas.strokes.first?.points
        canvas.undo()
        let restored = canvas.strokes.count == 1 && canvas.strokes.first?.points == [a, b]
        canvas.redo()
        check("一次拖动对应一次撤销和重做", moved?.first == movedA && restored && canvas.strokes.first?.points == moved,
              "移动图形不创建新笔迹")
        canvas.undo()
        try sendMouse(.leftMouseDown, at: edge, to: canvas)
        try sendMouse(.leftMouseUp, at: edge, to: canvas)
        check("单击边线不写历史", model.canRedo && canvas.strokes.count == 1, "未清除重做")
        try drag(from: edge, to: destination, flags: .shift)
        check("按住 Shift 从旧边线起笔", canvas.strokes.count == 2 && canvas.strokes.first?.points.first == a,
              "画新图，不移动旧图")
        let coincident = Stroke(tool: .ellipse, color: .white, points: [a, b])
        check("轮廓重合时只抓最上层", AnnotationGeometry.movableStrokeIndex(in: [coincident, coincident], at: edge,
                                                                       tool: .ellipse, shift: false) == 1,
              "按绘制顺序逆向命中")
        let bottomEdge = CGPoint(x: center.x, y: a.y)
        try sendMouse(.leftMouseDown, at: bottomEdge, to: canvas)
        try sendMouse(.leftMouseDragged, at: .zero, to: canvas)
        let wasMoving = canvas.activeMove?.translated != nil
        window.setActive(false)
        try sendMouse(.leftMouseUp, at: .zero, to: canvas)
        check("画布停用丢弃拖动预览", wasMoving && canvas.strokes.count == 2 && canvas.strokes.first?.points == [a, b],
              "未提交的位置不会写进历史")
    }

    private static func sendMouse(_ kind: NSEvent.EventType, at point: CGPoint, to view: NSView,
                                  in window: NSWindow? = nil, flags: NSEvent.ModifierFlags = []) throws {
        guard let w = window ?? view.window,
              let event = NSEvent.mouseEvent(with: kind, location: view.convert(point, to: nil), modifierFlags: flags,
                                             timestamp: 0, windowNumber: w.windowNumber, context: nil,
                                             eventNumber: 0, clickCount: 1, pressure: 1) else {
            throw RecError("无法构造录制浮窗测试事件")
        }
        switch kind {
        case .leftMouseDown: view.mouseDown(with: event)
        case .leftMouseDragged: view.mouseDragged(with: event)
        case .leftMouseUp: view.mouseUp(with: event)
        default: break
        }
    }

    private static func workflowChecks(source: URL, folder: URL) throws {
        let lines = [TranscriptLine(time: 1.25, text: "第二句", duration: 2),
                     TranscriptLine(time: 0.2, text: "第一句"), TranscriptLine(time: 1, text: " ")]
        let txt = TranscriptExport.plainText(lines)
        let srt = TranscriptExport.srt(lines, duration: 1.7)
        check("TXT 保留中文及逐句顺序", String(data: Data(txt.utf8), encoding: .utf8) == "第一句\n第二句", "独立纯文字")
        check("SRT 时标与片尾", srt == "1\r\n00:00:00,200 --> 00:00:01,250\r\n第一句\r\n\r\n2\r\n00:00:01,250 --> 00:00:01,700\r\n第二句\r\n", "毫秒格式、排序、忽略空白、末句不越界")

        let cleared = try JSONDecoder().decode([String: Hotkey].self,
                                               from: JSONEncoder().encode([HotkeyAction.recordToggle.rawValue: Hotkey.none]))
        let merged = HotkeyAction.mergingDefaults(into: cleared)
        check("清除快捷键后不会被默认值补回", merged[HotkeyAction.recordToggle.rawValue]?.isEmpty == true &&
              merged[HotkeyAction.marker.rawValue]?.isEmpty == false, "只给缺失项补默认值")
        let circleKey = HotkeyAction.zoomToggle.rawValue
        let pushKey = HotkeyAction.pushZoomToggle.rawValue
        let defaultPush = HotkeyAction.defaultMap[pushKey]!
        check("升级后新增慢推键，不改原放大设置",
              HotkeyAction.mergingDefaults(into: [circleKey: Hotkey.none])[pushKey] == defaultPush &&
              HotkeyAction.mergingDefaults(into: [circleKey: Hotkey.none])[circleKey]?.isEmpty == true,
              "原有清除状态保留，只补新动作")
        let conflicting = HotkeyAction.mergingDefaults(into: [circleKey: defaultPush])
        check("慢推默认键不覆盖现有自定义键",
              conflicting[circleKey] == defaultPush && conflicting[pushKey]?.isEmpty == true &&
              HotkeyAction.mergingDefaults(into: [pushKey: Hotkey.none])[pushKey]?.isEmpty == true,
              "冲突或主动清除时留空")
        var circle = AnnotationDrag(tool: .ellipse, color: .white, start: .zero, shift: false)
        circle.move(to: CGPoint(x: -40, y: 20), shift: true)
        check("Shift 正圆的预览和提交一致", circle.preview.points.last == CGPoint(x: -40, y: 40) &&
              circle.completed?.points == circle.preview.points, "约束保留拖动方向")
        circle.shift = false
        check("松开 Shift 恢复自由尺寸", circle.preview.points.last == CGPoint(x: -40, y: 20), "无需再次移动鼠标")
        var line = AnnotationDrag(tool: .line, color: .white, start: .zero, shift: true)
        line.move(to: CGPoint(x: 32, y: 25), shift: true)
        let endpoint = line.preview.points[1]
        check("Shift 直线吸附 45 度", abs(endpoint.x - endpoint.y) < 0.001, "横纵偏移相同")

        let index = folder.appendingPathComponent("test-recordings.json")
        let records = RecordingHistory(file: index)
        records.add(source, kind: .video, saveMode: .both)
        records.add(source, kind: .video)
        let finished = folder.appendingPathComponent("example-export.mov")
        let text = folder.appendingPathComponent("example-export.txt")
        let subs = folder.appendingPathComponent("example-export.srt")
        records.linkFinished(finished, for: source)
        let gif = folder.appendingPathComponent("example-animation.gif")
        records.linkExport(gif, format: .gif, compressed: true, for: source)
        records.linkText(text, for: source)
        records.linkText(subs, for: source)
        let loaded = RecordingHistory(file: index)
        if let entry = loaded.entries.first {
            check("录制记录去重、重读及关联", loaded.entries.count == 1 && entry.finished == finished && entry.text == text &&
                  entry.subtitles == subs && entry.saveMode == .both && entry.exports.count == 1 &&
                  entry.exports.first?.url == VideoSidecar.canonicalURL(gif) && entry.exports.first?.compressed == true,
                  "原片、旧成片、GIF、TXT 和 SRT 分开记录")
            loaded.remove(entry.id)
            check("移除记录不删除文件", RecordingHistory(file: index).entries.isEmpty &&
                  FileManager.default.fileExists(atPath: source.path), "只改本地索引")
        } else { check("录制记录读取", false, loaded.error ?? "没有记录") }

        var preferred = Prefs()
        preferred.videoFormat = .mov
        preferred.fps = 60
        preferred.micEnabled = false
        preferred.showKeys = true
        var current = Prefs()
        current.appearance = .dark
        current.videoFolder = folder.path
        current.audioFormat = .wav
        current.lastRegion = SavedRegion(x: 1, y: 2, w: 30, h: 40, displayID: 7)
        let before = current
        let preset = RecordingPreset(name: "自测方案", prefs: preferred)
        preset.apply(to: &current)
        check("常用方案只改录制设置", current.videoFormat == .mov && current.fps == 60 && !current.micEnabled && current.showKeys &&
              current.appearance == before.appearance && current.videoFolder == before.videoFolder &&
              current.hotkeys == before.hotkeys && current.lastRegion == before.lastRegion && current.audioFormat == before.audioFormat,
              "外观、快捷键、保存位置、范围和录音设置不变")

        let old = """
        {"subtitles":[{"id":"00000000-0000-0000-0000-000000000001","start":0.25,"duration":1,"text":"旧字幕","x":0.17,"y":0.26}],"automaticZoom":[],"manualZoom":[]}
        """
        let legacy = try JSONDecoder().decode(VideoDraft.self, from: Data(old.utf8))
        check("兼容 1.1 字幕草稿", legacy.burnsSubtitles && legacy.subtitles.first?.x == 0.17 && legacy.subtitles.first?.y == 0.26,
              "旧稿保留原坐标与隐式字幕开关")
        var fresh = VideoDraft.empty
        fresh.subtitles = [VideoSubtitle(start: 0.2, duration: 1, text: "新文字稿")]
        check("新文字稿默认不叠字幕", !fresh.burnsSubtitles && !fresh.subtitles.isEmpty, "有编辑稿不等于已开启字幕")
    }

    private static func sampleFrame(_ url: URL) async throws -> CGImage {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        return try await generator.image(at: CMTime(seconds: 1, preferredTimescale: 600)).image
    }

    private static func frameDifference(_ a: CGImage, _ b: CGImage) -> Int {
        func pixels(_ image: CGImage) -> [UInt8] {
            var rgba = [UInt8](repeating: 0, count: 48 * 48 * 4)
            rgba.withUnsafeMutableBytes { storage in
                let ctx = CGContext(data: storage.baseAddress, width: 48, height: 48, bitsPerComponent: 8,
                                    bytesPerRow: 48 * 4, space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
                ctx?.draw(image, in: CGRect(x: 0, y: 0, width: 48, height: 48))
            }
            return rgba
        }
        return zip(pixels(a), pixels(b)).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
    }

    private static func check(_ name: String, _ ok: Bool, _ detail: String) {
        if ok { passed += 1 } else { failed.append(name) }
        Log.write("自测 \(ok ? "✅" : "❌") \(name)：\(detail)")
    }

    private static func record(full: Bool, seconds: Double, actions: @escaping (RecordingSession) async -> Void) async -> URL? {
        let scr = NSScreen.main!
        let r = full ? scr.frame : CGRect(x: scr.frame.midX - 320, y: scr.frame.midY - 180, width: 640, height: 360)
        let s = RecordingSession(rect: r, screen: scr)
        return await withCheckedContinuation { (cont: CheckedContinuation<URL?, Never>) in
            s.onFinished = { url, _ in
                if url == nil { check("录制保存", false, "没有生成文件，详见上面的日志") }
                cont.resume(returning: url)
            }
            Task { @MainActor in
                do { try await s.start() } catch {
                    check("开始录制", false, "\(error)")
                }
                let t0 = Date()
                await actions(s)
                let rest = seconds - Date().timeIntervalSince(t0)
                if rest > 0 { try? await Task.sleep(for: .seconds(rest)) }
                s.stop()
            }
        }
    }

    private static func recordPattern() async -> URL? {
        let scr = NSScreen.main!
        let r = CGRect(x: scr.frame.midX - 400, y: scr.frame.midY - 225, width: 800, height: 450)
        let pattern = FloatingPanel(frame: r)
        pattern.contentView = PatternView(frame: CGRect(origin: .zero, size: r.size))
        pattern.orderFrontRegardless()
        defer { pattern.orderOut(nil) }
        let s = RecordingSession(rect: r, screen: scr)
        s.extraRecordedWindows = [pattern]
        return await withCheckedContinuation { (cont: CheckedContinuation<URL?, Never>) in
            s.onFinished = { url, _ in cont.resume(returning: url) }
            Task { @MainActor in
                do { try await s.start() } catch { check("开始录制", false, "\(error)") }
                try? await Task.sleep(for: .seconds(0.5))
                s.testLens(circle: false)
                try? await Task.sleep(for: .seconds(2))
                s.testLens(circle: true)
                try? await Task.sleep(for: .seconds(2))
                s.testLensOff()
                try? await Task.sleep(for: .seconds(1.5))
                s.stop()
            }
        }
    }

    private static func recordAudio(seconds: Double) async -> URL? {
        let a = AudioSession()
        return await withCheckedContinuation { (cont: CheckedContinuation<URL?, Never>) in
            a.onFinished = { url, err in
                if url == nil { check("录音保存", false, err ?? "") }
                cont.resume(returning: url)
            }
            Task { @MainActor in
                do { try await a.start() } catch { check("开始录音", false, "\(error)") }
                try? await Task.sleep(for: .seconds(seconds))
                a.stop()
            }
        }
    }

    private static func checkVideo(_ url: URL, name: String, minDuration: Double, maxDuration: Double, audioTracks: Int) async {
        let asset = AVURLAsset(url: url)
        let d = (try? await asset.load(.duration).seconds) ?? 0
        let v = (try? await asset.loadTracks(withMediaType: .video).count) ?? 0
        let a = (try? await asset.loadTracks(withMediaType: .audio).count) ?? 0
        let ok = d >= minDuration && d <= maxDuration && v == 1 && a == audioTracks
        check(name, ok, "时长 \(String(format: "%.1f", d))s 画面轨 \(v) 声音轨 \(a)（应为 \(audioTracks)）\(Fmt.size(Fmt.fileSize(url)))")
    }
}

/// 自测图案：网格 + 编号，方便看放大小窗里是不是鼠标附近的内容
private final class PatternView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        NSColor(white: 0.97, alpha: 1).setFill()
        bounds.fill()
        let step: CGFloat = 50
        var n = 0
        for y in stride(from: 0, to: bounds.height, by: step) {
            for x in stride(from: 0, to: bounds.width, by: step) {
                let hue = CGFloat(n % 12) / 12
                NSColor(hue: hue, saturation: 0.35, brightness: 0.95, alpha: 1).setFill()
                CGRect(x: x + 2, y: y + 2, width: step - 4, height: step - 4).fill()
                ("\(n)" as NSString).draw(at: CGPoint(x: x + 8, y: y + 15),
                                          withAttributes: [.font: NSFont.boldSystemFont(ofSize: 16), .foregroundColor: NSColor.black])
                n += 1
            }
        }
    }
}
