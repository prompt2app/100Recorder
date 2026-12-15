import AppKit
import SwiftUI
import AVFoundation
import Combine

enum RecordingRangeSource {
    case dragged, window(String?), fullScreen, previous
}

struct RecordingRangeSummary {
    let displayID: CGDirectDisplayID
    let displayName: String
    let dimensions: String
    let source: String
    let fullScreen: Bool

    init(rect: CGRect, screen: NSScreen, source: RecordingRangeSource, edited: Bool) {
        displayID = screen.displayID
        displayName = screen.localizedName
        let scale = screen.backingScaleFactor
        dimensions = "\(Int((rect.width * scale).rounded())) × \(Int((rect.height * scale).rounded()))"
        fullScreen = rect == screen.frame
        let origin: String
        switch source {
        case .dragged: origin = "手动框选"
        case .window(let name):
            if let name, !name.isEmpty { origin = "\(name) 窗口位置取框" }
            else { origin = "窗口位置取框" }
        case .fullScreen: origin = "全屏"
        case .previous: origin = "上次范围"
        }
        self.source = edited ? "\(origin) · 已调整" : origin
    }
}

final class RecordPanelModel: ObservableObject {
    let meter = MicLevelMonitor()
    let preview = RecordingAudioPreview.shared
    var allowsAudioCapture = true
    @Published var range: RecordingRangeSummary?
    @Published private(set) var mics: [AVCaptureDevice] = []
    @Published private(set) var cameras: [AVCaptureDevice] = []
    @Published private(set) var accessibilityGranted = false
    @Published private(set) var microphoneGranted = false
    @Published private(set) var cameraGranted = false
    @Published private(set) var presets: [RecordingPreset] = []
    @Published var namingPreset = false
    @Published var presetName = ""
    @Published var presetMessage: String?

    private let store = RecordingPresetStore()
    private var subscriptions: Set<AnyCancellable> = []
    private var visible = false

    func show() {
        refreshPermissions()
        guard !visible else { return }
        visible = true
        updateDevices()
        presets = store.load()
        var input = RecordingAudioInput(Settings.shared.p)
        Settings.shared.$p.dropFirst().sink { [weak self] prefs in
            guard let self, self.visible else { return }
            let changed = RecordingAudioInput(prefs)
            guard changed != input else { return }
            input = changed
            self.preview.reset()
            self.updateMeter(input, busy: self.preview.blocksRecording)
        }.store(in: &subscriptions)
        preview.$capturing.dropFirst().sink { [weak self] capturing in
            guard let self, self.visible else { return }
            self.updateMeter(input, busy: capturing || self.preview.playing != nil)
        }.store(in: &subscriptions)
        preview.$playing.dropFirst().sink { [weak self] playing in
            guard let self, self.visible else { return }
            self.updateMeter(input, busy: self.preview.capturing || playing != nil)
        }.store(in: &subscriptions)
        for event in [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification] {
            NotificationCenter.default.publisher(for: event)
                .receive(on: DispatchQueue.main).sink { [weak self] notification in
                    guard let self, self.visible else { return }
                    self.updateDevices()
                    if let device = notification.object as? AVCaptureDevice, device.hasMediaType(.audio) {
                        self.preview.reset()
                        self.meter.stop()
                        self.updateMeter(input, busy: self.preview.blocksRecording)
                    }
                }.store(in: &subscriptions)
        }
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                guard let self, self.visible else { return }
                let wasMicrophoneGranted = self.microphoneGranted
                self.refreshPermissions()
                if wasMicrophoneGranted != self.microphoneGranted {
                    self.updateMeter(input, busy: self.preview.blocksRecording)
                }
            }.store(in: &subscriptions)
        updateMeter(input, busy: preview.blocksRecording)
    }

    func refreshPermissions() {
        let accessibility = AccessibilityAccess.isTrusted
        let microphone = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        let camera = AVCaptureDevice.authorizationStatus(for: .video) == .authorized
        if accessibilityGranted != accessibility { accessibilityGranted = accessibility }
        if microphoneGranted != microphone { microphoneGranted = microphone }
        if cameraGranted != camera { cameraGranted = camera }
    }

    func hide() {
        visible = false
        subscriptions.removeAll()
        preview.reset()
        meter.stop()
        dismissPresetName()
        presetMessage = nil
    }

    func beginPreview(_ prefs: Prefs) {
        guard allowsAudioCapture, let id = range?.displayID else { return }
        presetMessage = nil
        preview.start(input: RecordingAudioInput(prefs), displayID: id)
    }

    private func updateDevices() {
        mics = Devices.microphones()
        cameras = Devices.cameras()
    }

    private func updateMeter(_ input: RecordingAudioInput, busy: Bool) {
        guard allowsAudioCapture, !busy, input.microphone, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
              input.micUID.map({ uid in mics.contains { $0.uniqueID == uid } }) ?? (Devices.defaultMicrophone() != nil)
        else { meter.stop(); return }
        meter.start(uid: input.micUID)
    }

    var cleanPresetName: String { presetName.trimmingCharacters(in: .whitespacesAndNewlines) }
    var canSavePreset: Bool { !cleanPresetName.isEmpty && cleanPresetName.count <= 24 }

    func beginPresetName() {
        presetMessage = nil
        presetName = ""
        namingPreset = true
    }

    func dismissPresetName() {
        namingPreset = false
        presetName = ""
    }

    func savePreset(_ prefs: Prefs) {
        guard canSavePreset else { return }
        let name = cleanPresetName
        guard !presets.contains(where: { $0.name.compare(name, options: [.caseInsensitive, .widthInsensitive]) == .orderedSame }) else {
            presetMessage = "已有同名方案，请换一个名称。"
            return
        }
        do {
            let updated = presets + [RecordingPreset(name: name, prefs: prefs)]
            try store.save(updated)
            presets = updated
            dismissPresetName()
            presetMessage = "已保存方案「\(name)」。"
        } catch {
            presetMessage = "未能保存方案。"
        }
    }

    func applyPreset(_ preset: RecordingPreset, in settings: Settings) {
        var prefs = settings.p
        preset.apply(to: &prefs)
        preview.reset()
        settings.p = prefs
        presetMessage = "已应用方案「\(preset.name)」。"
    }

    func removePreset(_ preset: RecordingPreset) {
        do {
            let updated = presets.filter { $0.id != preset.id }
            try store.save(updated)
            presets = updated
            presetMessage = "已删除方案「\(preset.name)」。"
        } catch {
            presetMessage = "未能删除方案。"
        }
    }
}

private enum PanelColor {
    static let bg = Color(red: 0.18, green: 0.18, blue: 0.215)        // #2E2E37
    static let field = Color(red: 0.24, green: 0.24, blue: 0.28)
    static let dropdown = Color(red: 0.20, green: 0.20, blue: 0.235)
    static let divider = Color.white.opacity(0.08)
    static let icon = Color.white.opacity(0.55)
    static let text = Color.white.opacity(0.92)
    static let hint = Color.white.opacity(0.45)
}

/// 框选后弹出的深色设置面板（设计稿 ② 选好范围）
struct RecordPanelView: View {
    @ObservedObject var model: RecordPanelModel
    @ObservedObject private var meter: MicLevelMonitor
    @ObservedObject private var preview: RecordingAudioPreview
    @EnvironmentObject var s: Settings
    @FocusState private var presetNameFocused: Bool
    var onStart: () -> Void
    var onReselect: () -> Void
    var onExit: () -> Void

    init(model: RecordPanelModel, onStart: @escaping () -> Void, onReselect: @escaping () -> Void,
         onExit: @escaping () -> Void) {
        self.model = model
        self.meter = model.meter
        self.preview = model.preview
        self.onStart = onStart
        self.onReselect = onReselect
        self.onExit = onExit
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // 顶部音量条：在面板外、框的下边
            HStack(spacing: 3) {
                ForEach(0..<36, id: \.self) { i in
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(Float(i) / 36 < meter.level ? DS.green : Color.white.opacity(0.18))
                        .frame(width: 8, height: 6)
                }
            }
            .padding(.leading, 14)
            .animation(Theme.reduceMotion ? nil : .linear(duration: 0.08), value: meter.level)

            VStack(spacing: 0) {
                HStack(alignment: .center, spacing: 0) {
                    VStack(alignment: .leading, spacing: 10) { leftColumn }
                        .padding(.leading, 16).padding(.trailing, 14).padding(.vertical, 16)
                    Rectangle().fill(PanelColor.divider).frame(width: 1)
                    VStack(alignment: .leading, spacing: 10) { middleColumn }
                        .padding(.leading, 16).padding(.trailing, 10).padding(.vertical, 16)
                        .frame(maxHeight: .infinity, alignment: .top)
                    startButton.frame(width: 104)
                }
                .fixedSize()
                Rectangle().fill(PanelColor.divider).frame(height: 1).padding(.horizontal, 16)
                footer
            }
            .fixedSize()
            .background(RoundedRectangle(cornerRadius: 12).fill(PanelColor.bg))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.white.opacity(0.06)))
            .compositingGroup()
            .shadow(color: .black.opacity(0.25), radius: 10, y: 4)
        }
        .padding(12)
        .fixedSize()
        .environment(\.colorScheme, .dark)
        .onExitCommand(perform: onExit)
        .onChange(of: s.p.showKeys) { _, _ in model.refreshPermissions() }
    }

    // MARK: 左列

    @ViewBuilder private var leftColumn: some View {
        PanelRow(icon: "mic", title: "麦克风") {
            PanelDropdown(
                selection: Binding(get: { s.p.micEnabled ? (s.p.micID ?? "default") : "off" }, set: { v in
                    var prefs = s.p
                    prefs.micEnabled = v != "off"
                    if v != "off" { prefs.micID = v == "default" ? nil : v }
                    s.p = prefs
                }),
                options: ["off", "default"] + model.mics.map(\.uniqueID),
                title: { id in
                    switch id {
                    case "off": return "不录"
                    case "default": return Self.shortName(Devices.defaultMicrophone()?.localizedName ?? "系统默认")
                    default: return Self.shortName(model.mics.first { $0.uniqueID == id }?.localizedName ?? "设备不可用")
                    }
                })
        }
        PanelRow(icon: "4k.tv", title: "清晰度") {
            PanelDropdown(selection: $s.p.clarity, options: Clarity.allCases, title: { $0.title })
        }
        PanelRow(icon: "gauge.with.dots.needle.33percent", title: "帧率") {
            PanelDropdown(selection: $s.p.fps, options: [15, 24, 30, 60], title: { "\($0)" })
        }
        PanelRow(icon: "tablecells", title: "格式") {
            PanelDropdown(selection: $s.p.videoFormat, options: VideoFormat.allCases, title: { $0.rawValue })
        }
        PanelRow(icon: "video", title: "摄像头") {
            PanelDropdown(selection: Binding(get: { s.p.cameraID ?? "" }, set: { s.p.cameraID = $0.isEmpty ? nil : $0 }),
                          options: [""] + model.cameras.map(\.uniqueID),
                          title: { id in id.isEmpty ? "无" : Self.shortName(model.cameras.first { $0.uniqueID == id }?.localizedName ?? "设备不可用") })
        }
        PanelRow(icon: "hourglass", title: "录屏时长") {
            PanelDropdown(selection: $s.p.durationLimit, options: [0, 1, 3, 5, 10, 30, 60],
                          title: { $0 == 0 ? "— 分钟" : "\($0) 分钟" })
        }
    }

    /// 「MacBook Pro麦克风」→「MacBook」，面板里放得下
    private static func shortName(_ s: String) -> String {
        let cut = s.replacingOccurrences(of: "麦克风", with: "").replacingOccurrences(of: "相机", with: "")
            .replacingOccurrences(of: " Pro", with: "").replacingOccurrences(of: " Air", with: "")
            .trimmingCharacters(in: .whitespaces)
        return cut.isEmpty ? s : String(cut.prefix(10))
    }

    // MARK: 中列

    @ViewBuilder private var middleColumn: some View {
        PanelRow(icon: "timer", title: "倒计时", labelWidth: 60) {
            PanelDropdown(selection: $s.p.countdown, options: [0, 3, 5, 10], title: { $0 == 0 ? "无" : "\($0) 秒" }, width: 120)
        }
        PanelCheck(title: "录电脑声音", isOn: $s.p.recordSystemAudio)
        PanelCheck(title: "显示鼠标点击", isOn: $s.p.showClicks)
        PanelCheck(title: "显示光标", isOn: $s.p.showCursor)
        PanelCheck(title: "显示按键", isOn: $s.p.showKeys)
            .help("录制时在画面左下角显示快捷键和常用功能键，不显示普通输入")
        if s.p.videoFormat == .gif {
            Text("gif 不带声音").font(.system(size: 11)).foregroundStyle(.orange)
        }
    }

    // MARK: 录前检查

    private var footer: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Text("本次将录入").font(.system(size: 12, weight: .semibold)).foregroundStyle(PanelColor.text)
                Text(rangeText).font(.system(size: 12)).foregroundStyle(PanelColor.text)
                    .lineLimit(1).truncationMode(.tail).help(rangeText)
                Spacer(minLength: 0)
                panelAction("重选范围", icon: "viewfinder", action: onReselect)
            }
            HStack(spacing: 6) {
                Text(inputText).lineLimit(1).help(inputText)
                Spacer(minLength: 0)
                if s.p.showKeys {
                    if model.accessibilityGranted {
                        Label("辅助功能已授权", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(DS.green)
                            .fixedSize()
                    } else {
                        Label("按键不显示：缺少辅助功能权限", systemImage: "exclamationmark.circle")
                            .foregroundStyle(.orange)
                            .fixedSize()
                    }
                }
            }
            .font(.system(size: 11)).foregroundStyle(PanelColor.hint)
            Text(model.range?.fullScreen == true
                 ? "全屏会录到屏幕上的弹窗，建议先开启系统专注模式。" : " ")
                .font(.system(size: 11)).foregroundStyle(.orange).lineLimit(1)

            HStack(spacing: 8) {
                if model.namingPreset {
                    TextField("方案名称（最多 24 字）", text: $model.presetName)
                        .textFieldStyle(.roundedBorder).font(.system(size: 12)).frame(width: 155)
                        .focused($presetNameFocused)
                        .onAppear { presetNameFocused = true }
                        .onSubmit { model.savePreset(s.p) }
                        .onExitCommand(perform: onExit)
                    panelAction("保存", action: { model.savePreset(s.p) }).disabled(!model.canSavePreset)
                    panelAction("取消", action: model.dismissPresetName)
                } else {
                    panelAction(preview.capturing ? "取消试音" : "试音 5 秒",
                                icon: preview.capturing ? "stop.fill" : "waveform") {
                        if preview.capturing { preview.reset() } else { model.beginPreview(s.p) }
                    }
                    .disabled(!model.allowsAudioCapture ||
                              (!preview.capturing && (audioInput.isGIF || (!audioInput.microphone && !audioInput.systemSound))))
                    .help(audioInput.isGIF ? "GIF 没有音轨" : "试音只采音频，不接收画面、不保存文件")
                    presetMenu
                    ForEach(preview.available, id: \.self) { track in
                        panelAction(preview.playing == track ? "停止回听" : "回听\(track.title)",
                                    icon: preview.playing == track ? "stop.fill" : "play.fill") {
                            model.presetMessage = nil
                            preview.play(track)
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(height: 25)
            let status = footerStatus
            Text(status ?? " ").font(.system(size: 11)).foregroundStyle(PanelColor.hint)
                .lineLimit(1).help(status ?? "")
        }
        .frame(width: 510, alignment: .leading)
        .padding(.horizontal, 16).padding(.vertical, 10)
    }

    private var rangeText: String {
        guard let range = model.range else { return "" }
        return "\(range.source) · \(range.displayName) · \(range.dimensions) 像素"
    }

    private var audioInput: RecordingAudioInput { RecordingAudioInput(s.p) }

    private var inputText: String {
        let input = audioInput
        var parts: [String] = []
        if input.isGIF { parts.append("GIF 无声音") }
        else {
            if input.microphone {
                let device = input.micUID.flatMap { uid in model.mics.first { $0.uniqueID == uid } }
                    ?? (input.micUID == nil ? Devices.defaultMicrophone() : nil)
                if !model.microphoneGranted { parts.append("麦克风（未授权）") }
                else if let device { parts.append("麦克风：\(Self.shortName(device.localizedName))") }
                else { parts.append("麦克风（不可用）") }
            }
            if input.systemSound { parts.append("电脑声音") }
            if parts.isEmpty { parts.append("无声音") }
        }
        if let id = s.p.cameraID {
            let device = model.cameras.first { $0.uniqueID == id }
            if !model.cameraGranted { parts.append("摄像头（未授权）") }
            else if let device { parts.append("摄像头：\(Self.shortName(device.localizedName))") }
            else { parts.append("摄像头（不可用）") }
        }
        if s.p.showCursor { parts.append("光标") }
        if s.p.showClicks { parts.append("鼠标点击") }
        if s.p.showKeys && model.accessibilityGranted { parts.append("按键") }
        return parts.joined(separator: " · ")
    }

    private var footerStatus: String? {
        if preview.capturing { return preview.status }
        if model.namingPreset { return model.presetMessage }
        if let playing = preview.playing { return "正在回听\(playing.title)…" }
        if let message = model.presetMessage { return message }
        if let status = preview.status { return status }
        if audioInput.isGIF { return "GIF 不带声音，不提供试音。" }
        if !audioInput.microphone && !audioInput.systemSound { return "启用麦克风或电脑声音后可试音。" }
        return nil
    }

    private var presetMenu: some View {
        Menu {
            Button("保存当前设置为方案…") { model.beginPresetName() }
            if !model.presets.isEmpty {
                Divider()
                ForEach(model.presets) { preset in
                    Button(preset.name) { model.applyPreset(preset, in: s) }
                }
                Divider()
                Menu("删除方案") {
                    ForEach(model.presets) { preset in
                        Button(preset.name, role: .destructive) { model.removePreset(preset) }
                    }
                }
            }
        } label: {
            actionLabel("常用方案", icon: "bookmark")
        }
        .fixedSize()
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
    }

    private func panelAction(_ title: String, icon: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) { actionLabel(title, icon: icon) }
            .buttonStyle(.plain)
    }

    private func actionLabel(_ title: String, icon: String?) -> some View {
        HStack(spacing: 5) {
            if let icon { Image(systemName: icon) }
            Text(title)
        }
        .font(.system(size: 11.5, weight: .medium)).foregroundStyle(PanelColor.text)
        .padding(.horizontal, 8).frame(height: 23)
        .background(RoundedRectangle(cornerRadius: 5).fill(PanelColor.field))
    }

    private var startButton: some View {
        let disabled = !model.allowsAudioCapture || preview.blocksRecording || model.namingPreset
        return VStack(spacing: 7) {
            Button(action: onStart) {
                ZStack {
                    Circle().fill(DS.red).frame(width: 56, height: 56)
                        .shadow(color: DS.red.opacity(0.6), radius: 12)
                    Circle().fill(.white).frame(width: 18, height: 18)
                }
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.defaultAction)
            .disabled(disabled)
            .opacity(disabled ? 0.42 : 1)
            .accessibilityLabel("开始录制")
            .help(preview.blocksRecording ? "请先结束试音或回听" : "开始录制（回车）")
            Text("开始").font(.system(size: 13, weight: .semibold)).foregroundStyle(PanelColor.text)
            Text("回车").font(.system(size: 10.5)).foregroundStyle(PanelColor.hint)
        }
    }
}

private struct PanelRow<Content: View>: View {
    let icon: String, title: String
    var labelWidth: CGFloat = 64
    @ViewBuilder var content: Content

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon).font(.system(size: 12)).foregroundStyle(PanelColor.icon).frame(width: 18)
            Text(title).font(.system(size: 13)).foregroundStyle(PanelColor.text)
                .frame(width: labelWidth, alignment: .leading)
            content
        }
        .frame(height: 24)
    }
}

private struct PanelDropdown<T: Hashable>: View {
    @Binding var selection: T
    let options: [T]
    let title: (T) -> String
    var width: CGFloat = 94

    var body: some View {
        Menu {
            Picker("", selection: $selection) {
                ForEach(options, id: \.self) { Text(title($0)).tag($0) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            HStack {
                Text(title(selection)).font(.system(size: 12)).foregroundStyle(PanelColor.text).lineLimit(1)
                Spacer(minLength: 2)
                Image(systemName: "chevron.down").font(.system(size: 7.5, weight: .bold)).foregroundStyle(PanelColor.hint)
            }
            .padding(.horizontal, 8)
            .frame(width: width, height: 22)
            .background(RoundedRectangle(cornerRadius: 5).fill(PanelColor.dropdown))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(PanelColor.divider).allowsHitTesting(false))
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .frame(width: width, height: 22)
    }
}

private struct PanelCheck: View {
    let title: String
    @Binding var isOn: Bool

    var body: some View {
        HStack(spacing: 9) {
            ZStack {
                RoundedRectangle(cornerRadius: 4)
                    .fill(isOn ? DS.blue : .clear)
                    .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(isOn ? .clear : Color.white.opacity(0.4), lineWidth: 1))
                if isOn {
                    Image(systemName: "checkmark").font(.system(size: 8.5, weight: .heavy)).foregroundStyle(.white)
                }
            }
            .frame(width: 15, height: 15)
            Text(title).font(.system(size: 13)).foregroundStyle(PanelColor.text)
        }
        .frame(height: 24)
        .contentShape(Rectangle())
        .onTapGesture { isOn.toggle() }
    }
}
