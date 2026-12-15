import SwiftUI
import ApplicationServices
import AVFoundation
import Speech

/// 实时查询当前运行的 Recorder 进程，不缓存，也不触发系统授权弹窗。
enum AccessibilityAccess {
    static var isTrusted: Bool { AXIsProcessTrusted() }

    /// 仅在用户主动点击授权按钮时请求。
    static func request() {
        guard !isTrusted else { return }
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(options),
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}

/// 首次使用权限引导
final class PermissionWindowController: NSWindowController {
    static let shared = PermissionWindowController()

    private init() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 520),
                         styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        w.title = "开启权限"
        w.titlebarAppearsTransparent = true
        w.isReleasedWhenClosed = false
        w.contentView = NSHostingView(rootView: PermissionView())
        w.center()
        super.init(window: w)
    }

    required init?(coder: NSCoder) { fatalError() }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    static var screenGranted: Bool { CGPreflightScreenCaptureAccess() }

    static var allEssentialGranted: Bool {
        screenGranted && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }
}

private enum Perm: CaseIterable {
    case screen, mic, camera, accessibility, speech

    var title: String {
        switch self {
        case .screen: "屏幕录制"
        case .mic: "麦克风"
        case .camera: "摄像头"
        case .accessibility: "辅助功能"
        case .speech: "语音识别"
        }
    }

    var detail: String {
        switch self {
        case .screen: "录屏必需"
        case .mic: "录制你的声音"
        case .camera: "录屏时显示摄像头小窗"
        case .accessibility: "录屏时显示按键、在其他应用中按 Esc 关闭放大"
        case .speech: "录音录完自动转文字（本机处理，不上传）"
        }
    }

    var icon: String {
        switch self {
        case .screen: "rectangle.dashed.badge.record"
        case .mic: "mic.fill"
        case .camera: "web.camera.fill"
        case .accessibility: "accessibility"
        case .speech: "text.bubble.fill"
        }
    }

    var color: Color {
        switch self {
        case .screen: .red
        case .mic: .orange
        case .camera: .green
        case .accessibility: .blue
        case .speech: .purple
        }
    }

    var granted: Bool {
        switch self {
        case .screen: CGPreflightScreenCaptureAccess()
        case .mic: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        case .camera: AVCaptureDevice.authorizationStatus(for: .video) == .authorized
        case .accessibility: AccessibilityAccess.isTrusted
        case .speech: SFSpeechRecognizer.authorizationStatus() == .authorized
        }
    }

    func request(onChange: @escaping () -> Void) {
        func openSettings(_ anchor: String) {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
                NSWorkspace.shared.open(url)
            }
        }
        switch self {
        case .screen:
            if !CGRequestScreenCaptureAccess() { openSettings("Privacy_ScreenCapture") }
        case .mic, .camera:
            let type: AVMediaType = self == .mic ? .audio : .video
            if AVCaptureDevice.authorizationStatus(for: type) == .notDetermined {
                AVCaptureDevice.requestAccess(for: type) { _ in DispatchQueue.main.async { onChange() } }
            } else {
                openSettings(self == .mic ? "Privacy_Microphone" : "Privacy_Camera")
            }
        case .accessibility:
            AccessibilityAccess.request()
        case .speech:
            if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
                SFSpeechRecognizer.requestAuthorization { _ in DispatchQueue.main.async { onChange() } }
            } else {
                openSettings("Privacy_SpeechRecognition")
            }
        }
        onChange()
    }
}

private struct PermissionView: View {
    @State private var granted: Set<Perm> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 48, height: 48)
                VStack(alignment: .leading, spacing: 3) {
                    Text("开启下面的权限，100Recorder 才能正常录制").font(.system(size: 15, weight: .semibold))
                    Text("点「去开启」会打开系统设置，打开对应开关后回到这里即可").font(.system(size: 12)).foregroundStyle(.secondary)
                }
            }
            .padding(.top, 20)

            VStack(spacing: 0) {
                ForEach(Array(Perm.allCases.enumerated()), id: \.offset) { i, p in
                    if i > 0 { Divider().padding(.leading, 48) }
                    row(p)
                }
            }
            .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.07)))

            if !granted.contains(.screen) {
                HStack(spacing: 10) {
                    Image(systemName: "info.circle").foregroundStyle(.secondary)
                    Text("在系统设置里打开「屏幕录制」开关后，需要重新启动 100Recorder 才会生效")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                    Spacer()
                    Button("重新启动 100Recorder", action: relaunch).controlSize(.small)
                }
            }
            Spacer(minLength: 0)
            HStack {
                Spacer()
                Button("完成") { PermissionWindowController.shared.close() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 20)
        .frame(width: 520, height: 520)
        .onAppear(perform: refresh)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            if let window = note.object as? NSWindow, window === PermissionWindowController.shared.window { refresh() }
        }
    }

    private func refresh() {
        granted = Set(Perm.allCases.filter(\.granted))
    }

    private func row(_ p: Perm) -> some View {
        HStack(spacing: 12) {
            Image(systemName: p.icon).font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
                .frame(width: 26, height: 26).background(RoundedRectangle(cornerRadius: 7).fill(p.color.gradient))
            VStack(alignment: .leading, spacing: 2) {
                Text(p.title).font(.system(size: 13, weight: .medium))
                Text(p.detail).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer()
            if granted.contains(p) {
                Label("已授权", systemImage: "checkmark.circle.fill").font(.system(size: 12)).foregroundStyle(.green)
            } else {
                Button("去开启 →") { p.request(onChange: refresh) }.controlSize(.small)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 54)
    }

    private func relaunch() {
        let path = Bundle.main.bundlePath
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "sleep 0.8; open \"\(path)\""]
        try? task.run()
        NSApp.terminate(nil)
    }
}
