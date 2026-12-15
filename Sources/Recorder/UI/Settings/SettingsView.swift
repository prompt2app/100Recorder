import SwiftUI
import AVFoundation

final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    static let shared = SettingsWindowController()

    private init() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 730, height: 706),
                         styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
                         backing: .buffered, defer: false)
        w.title = "100Recorder"
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        w.isReleasedWhenClosed = false
        w.contentView = NSHostingView(rootView: SettingsRoot().environmentObject(Settings.shared))
        w.setContentSize(NSSize(width: 730, height: 706))
        w.center()
        super.init(window: w)
        w.delegate = self
    }

    required init?(coder: NSCoder) { fatalError() }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    /// 主题切换：截一张旧画面盖在上面淡出，实现平滑过渡
    func crossfade(_ change: () -> Void) {
        guard let w = window, w.isVisible, !Theme.reduceMotion, let view = w.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            change()
            return
        }
        view.cacheDisplay(in: view.bounds, to: rep)
        let img = NSImage(size: view.bounds.size)
        img.addRepresentation(rep)
        let cover = NSImageView(frame: view.bounds)
        cover.image = img
        cover.autoresizingMask = [.width, .height]
        view.addSubview(cover)
        change()
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.3
            cover.animator().alphaValue = 0
        }, completionHandler: { cover.removeFromSuperview() })
    }
}

enum SettingsPage { case video, audio }

struct SettingsRoot: View {
    @EnvironmentObject var s: Settings
    @State private var page: SettingsPage = CommandLine.arguments.contains("--audio") ? .audio : .video

    var body: some View {
        VStack(spacing: 0) {
            // 标题栏：白色通栏，标题紧跟红绿灯
            HStack {
                Text("100Recorder").font(.system(size: 13, weight: .semibold)).foregroundStyle(DS.text)
                    .padding(.leading, 78)
                Spacer()
            }
            .frame(height: 30)
            .background(DS.content, ignoresSafeAreaEdges: [])

            HStack(spacing: 0) {
                Sidebar(page: $page)
                    .frame(width: 180)
                    .background(DS.sidebar, ignoresSafeAreaEdges: [])
                ScrollView {
                    Group {
                        if page == .video { VideoPage() } else { AudioPage() }
                    }
                    .padding(.leading, 27)
                    .padding(.trailing, 24)
                    .padding(.top, 20)
                    .padding(.bottom, 24)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollIndicators(.never)
                .background(DS.content, ignoresSafeAreaEdges: [])
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
    }
}

private struct Sidebar: View {
    @Binding var page: SettingsPage
    @EnvironmentObject var s: Settings

    private var versionLabel: String {
        guard let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String else {
            return "100Recorder 开发版"
        }
        return "100Recorder \(version)"
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 8) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 64, height: 64)
                Text(versionLabel).font(.system(size: 12.5, weight: .medium)).foregroundStyle(DS.text)
            }
            .padding(.top, 14)
            .padding(.bottom, 20)

            VStack(spacing: 1) {
                NavRow(title: "录屏", icon: "video", colors: [Color(red: 1, green: 0.42, blue: 0.45), Color(red: 0.92, green: 0.22, blue: 0.36)],
                       selected: page == .video) { page = .video }
                NavRow(title: "录音", icon: "mic", colors: [Color(red: 1, green: 0.55, blue: 0.25), Color(red: 0.96, green: 0.30, blue: 0.30)],
                       selected: page == .audio) { page = .audio }
            }
            .padding(.horizontal, 11)

            Spacer()

            VStack(alignment: .leading, spacing: 7) {
                Text("外观").font(.system(size: 11)).foregroundStyle(DS.secondary).padding(.leading, 2)
                DSSegmented(selection: Binding(get: { s.p.appearance }, set: { mode in
                    SettingsWindowController.shared.crossfade {
                        s.p.appearance = mode
                        Theme.apply(mode)
                    }
                }), options: AppearanceMode.allCases, title: { $0.title }, segmentWidth: 50, height: 26)
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 14)
        }
    }
}

private struct NavRow: View {
    let title: String, icon: String, colors: [Color], selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 25, height: 25)
                    .background(RoundedRectangle(cornerRadius: 7).fill(LinearGradient(colors: colors, startPoint: .top, endPoint: .bottom)))
                Text(title).font(.system(size: 13.5, weight: selected ? .semibold : .regular)).foregroundStyle(DS.text)
                Spacer()
            }
            .padding(.horizontal, 8)
            .frame(height: 37)
            .background(RoundedRectangle(cornerRadius: 9).fill(selected ? DS.navSelected : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 通用组件

struct SettingsCard<Content: View>: View {
    let icon: String, colors: [Color], title: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 27, height: 27)
                    .background(RoundedRectangle(cornerRadius: 7).fill(LinearGradient(colors: colors, startPoint: .top, endPoint: .bottom)))
                Text(title).font(.system(size: 16, weight: .semibold)).foregroundStyle(DS.text)
            }
            VStack(alignment: .leading, spacing: DS.rowGap) { content }
                .padding(.vertical, 16)
                .padding(.horizontal, 0)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 11).fill(DS.card))
                .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(DS.cardBorder, lineWidth: 1))
        }
    }
}

struct SettingRow<Content: View>: View {
    let label: String
    var hint: String? = nil
    var alignTop = false
    @ViewBuilder var content: Content

    var body: some View {
        HStack(alignment: alignTop ? .top : .center, spacing: 14) {
            Text(label)
                .font(.system(size: 13))
                .foregroundStyle(DS.text)
                .frame(width: DS.labelWidth, alignment: .trailing)
                .frame(height: alignTop ? DS.fieldHeight : nil)
            content
            if let hint {
                Text(hint).font(.system(size: 11)).foregroundStyle(DS.secondary).padding(.leading, -3)
            }
            Spacer(minLength: 0)
        }
        .frame(minHeight: DS.fieldHeight)
    }
}

private enum Grad {
    static let purple = [Color(red: 0.72, green: 0.45, blue: 1.0), Color(red: 0.52, green: 0.30, blue: 0.95)]
    static let blue = [Color(red: 0.35, green: 0.65, blue: 1.0), Color(red: 0.12, green: 0.45, blue: 0.95)]
    static let green = [Color(red: 0.35, green: 0.85, blue: 0.45), Color(red: 0.18, green: 0.70, blue: 0.35)]
    static let orange = [Color(red: 1.0, green: 0.62, blue: 0.25), Color(red: 0.98, green: 0.40, blue: 0.20)]
}

struct FolderPicker: View {
    @Binding var path: String
    let defaultURL: URL

    var body: some View {
        HStack(spacing: 11) {
            Menu {
                Button("「\(defaultURL.lastPathComponent)」（默认）") { path = defaultURL.path }
                Divider()
                Button("在访达中打开") { open() }
                Button("选择其他位置…") { choose() }
            } label: {
                DSFieldLabel(text: URL(fileURLWithPath: path).lastPathComponent)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .frame(width: DS.fieldWidth, height: DS.fieldHeight)
            .help(path)
            Button(action: choose) {
                Image(systemName: "folder").font(.system(size: 17)).foregroundStyle(DS.blue)
            }
            .buttonStyle(.plain)
            .help("选择保存位置")
        }
    }

    private func open() {
        let u = URL(fileURLWithPath: path)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        NSWorkspace.shared.open(u)
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "保存到这里"
        panel.directoryURL = URL(fileURLWithPath: path)
        if panel.runModal() == .OK, let u = panel.url { path = u.path }
    }
}

// MARK: - 录屏页

private struct VideoPage: View {
    @EnvironmentObject var s: Settings

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsCard(icon: "command", colors: Grad.purple, title: "快捷键") {
                ForEach(HotkeyAction.videoActions, id: \.self) { action in
                    SettingRow(label: action.title, alignTop: true) {
                        HotkeyField(action: action)
                    }
                }
            }
            SettingsCard(icon: "folder", colors: Grad.blue, title: "保存") {
                SettingRow(label: "保存路径") { FolderPicker(path: $s.p.videoFolder, defaultURL: Paths.defaultVideoFolder) }
                SettingRow(label: "保存方式") {
                    DSDropdown(selection: $s.p.saveMode, options: SaveMode.allCases, title: { $0.title })
                }
                SettingRow(label: "完成时动作") {
                    DSDropdown(selection: $s.p.videoFinish, options: FinishAction.allCases, title: { $0.title })
                }
            }
            SettingsCard(icon: "plus.magnifyingglass", colors: Grad.green, title: "录制增强") {
                SettingRow(label: "放大倍数", hint: "录制中使用放大工具时的初始倍数") {
                    DSSegmented(selection: $s.p.zoomFactor, options: [1.5, 2.0, 3.0], title: { $0 == 1.5 ? "1.5×" : "\(Int($0))×" })
                }
                SettingRow(label: "录制时开启勿扰", hint: "微信、邮件等通知不会被录进去") {
                    DSSwitch(isOn: $s.p.dndWhileRecording)
                }
                SettingRow(label: "录制时隐藏桌面图标", hint: "桌面看起来干干净净") {
                    DSSwitch(isOn: $s.p.hideDesktopIcons)
                }
                SettingRow(label: "标注结束时") {
                    DSSegmented(selection: $s.p.annotationEnd, options: AnnotationEnd.allCases, title: { $0.title })
                }
            }
        }
    }
}

// MARK: - 录音页

private struct AudioPage: View {
    @EnvironmentObject var s: Settings
    @StateObject private var meter = MicLevelMonitor()
    @State private var mics: [AVCaptureDevice] = Devices.microphones()

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsCard(icon: "command", colors: Grad.purple, title: "快捷键") {
                ForEach(HotkeyAction.audioActions, id: \.self) { action in
                    SettingRow(label: action.title, alignTop: true) { HotkeyField(action: action) }
                }
            }
            SettingsCard(icon: "folder", colors: Grad.blue, title: "保存") {
                SettingRow(label: "保存格式") {
                    DSDropdown(selection: $s.p.audioFormat, options: AudioFormat.allCases, title: { $0.rawValue })
                }
                SettingRow(label: "保存路径") { FolderPicker(path: $s.p.audioFolder, defaultURL: Paths.defaultAudioFolder) }
                SettingRow(label: "完成时动作") {
                    DSDropdown(selection: $s.p.audioFinish, options: FinishAction.allCases, title: { $0.title })
                }
            }
            SettingsCard(icon: "mic", colors: Grad.orange, title: "声音") {
                SettingRow(label: "麦克风") {
                    DSDropdown(selection: Binding(get: { s.p.audioMicID ?? "" }, set: { s.p.audioMicID = $0.isEmpty ? nil : $0 }),
                               options: [""] + mics.map(\.uniqueID),
                               title: { id in id.isEmpty ? (Devices.defaultMicrophone()?.localizedName ?? "系统默认") : (mics.first { $0.uniqueID == id }?.localizedName ?? id) },
                               width: 180)
                    MeterBars(level: meter.level).padding(.leading, 4)
                }
                SettingRow(label: "同时录电脑声音") { DSSwitch(isOn: $s.p.audioSystemSound) }
                SettingRow(label: "降低背景噪音", hint: "过滤风扇、键盘声") { DSSwitch(isOn: $s.p.noiseReduction) }
                SettingRow(label: "录完自动转文字", hint: "开会、上课录音直接变成文字稿") { DSSwitch(isOn: $s.p.autoTranscribe) }
                SettingRow(label: "音质") {
                    DSSegmented(selection: $s.p.audioQuality, options: AudioQuality.allCases, title: { $0.title }, segmentWidth: 40)
                }
            }
        }
        .onAppear {
            mics = Devices.microphones()
            meter.start(uid: s.p.audioMicID)
        }
        .onDisappear { meter.stop() }
        .onChange(of: s.p.audioMicID) { _, v in meter.start(uid: v) }
    }
}

/// 设计稿里的音量条：绿 → 黄，未亮为浅灰
struct MeterBars: View {
    var level: Float
    var count = 16

    var body: some View {
        HStack(spacing: 2) {
            ForEach(0..<count, id: \.self) { i in
                let lit = Float(i) / Float(count) < level
                RoundedRectangle(cornerRadius: 1)
                    .fill(lit ? (i >= count * 3 / 4 ? Color(red: 1, green: 0.8, blue: 0) : DS.green) : DS.switchOff)
                    .frame(width: 3.5, height: 11)
            }
        }
        .animation(Theme.reduceMotion ? nil : .linear(duration: 0.08), value: level)
    }
}
