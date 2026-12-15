import AppKit

extension Array { subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil } }

private var demoSelection: SelectionController?

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--selftest-video-effects"), i + 2 < args.count {
            SelfTest.videoEffects(source: URL(fileURLWithPath: args[i + 1]), folder: URL(fileURLWithPath: args[i + 2]))
            return
        }
        if let i = args.firstIndex(of: "--selftest-video-transcript"), i + 1 < args.count {
            SelfTest.videoTranscript(source: URL(fileURLWithPath: args[i + 1]))
            return
        }
        if let i = args.firstIndex(of: "--preview-transcript"), i + 1 < args.count {
            Theme.apply(args.contains("--dark") ? .dark : .light)
            AppController.shared.showVideoCard(URL(fileURLWithPath: args[i + 1]), opensTranscript: true)
            return
        }
        Theme.apply(Settings.shared.p.appearance)
        AppController.shared.setup()
        AppController.shared.checkRecovery()

        // 开发调试：--settings 启动即打开设置窗口
        if CommandLine.arguments.contains("--light") { Theme.apply(.light) }
        if CommandLine.arguments.contains("--dark") { Theme.apply(.dark) }
        if CommandLine.arguments.contains("--settings") { SettingsWindowController.shared.show() }
        if args.contains("--selftest") { SelfTest.run() }
        if let i = args.firstIndex(of: "--audio-test") {
            AppController.shared.testAudio(seconds: Double(args[safe: i + 1] ?? "") ?? 4)
        }
        if let i = args.firstIndex(of: "--record-test") {
            AppController.shared.testRecord(seconds: Double(args[safe: i + 1] ?? "") ?? 4)
        }
        if args.contains("--panel-demo") {
            let s = SelectionController()
            demoSelection = s
            s.begin(capturesScreenshots: !args.contains("--no-capture"))
            let f = NSScreen.main!.frame
            s.demoSelect(CGRect(x: f.midX - 300, y: f.midY + 20, width: 600, height: 220))
        }
        if let i = args.firstIndex(of: "--card-video"), i + 1 < args.count {
            AppController.shared.showVideoCard(URL(fileURLWithPath: args[i + 1]))
        }
        if let i = args.firstIndex(of: "--card-audio"), i + 1 < args.count {
            AppController.shared.showAudioCard(URL(fileURLWithPath: args[i + 1]), transcribe: false)
        }

        if !Settings.shared.p.onboardingShown {
            Settings.shared.p.onboardingShown = true
            SettingsWindowController.shared.show()
            if !PermissionWindowController.allEssentialGranted {
                PermissionWindowController.shared.show()
            }
        }
    }

    /// 在访达里再次打开 App 时显示设置窗口
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        SettingsWindowController.shared.show()
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
