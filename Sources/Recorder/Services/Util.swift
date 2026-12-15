import AppKit
import AVFoundation
import CoreAudio

enum Paths {
    static var defaultVideoFolder: URL {
        FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0].appendingPathComponent("录屏")
    }

    static var defaultAudioFolder: URL {
        FileManager.default.urls(for: .musicDirectory, in: .userDomainMask)[0].appendingPathComponent("录音")
    }

    static var support: URL {
        let u = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Recorder")
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    static var clipboardFolder: URL {
        let u = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Recorder/剪贴板")
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    static func sidecar(_ kind: String, for file: URL) -> URL {
        let dir = support.appendingPathComponent(kind)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(file.lastPathComponent + ".json")
    }

    /// 录屏_12月08日_14点30分.mp4，重名时追加 _2、_3
    static func newFile(prefix: String, ext: String, in folder: URL) -> URL {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "MM月dd日_HH点mm分"
        let base = "\(prefix)_\(f.string(from: Date()))"
        var url = folder.appendingPathComponent("\(base).\(ext)")
        var i = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent("\(base)_\(i).\(ext)")
            i += 1
        }
        return url
    }
}

enum Fmt {
    static func duration(_ t: TimeInterval) -> String {
        let s = max(0, Int(t.rounded(.down)))
        if s >= 3600 { return String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) }
        return String(format: "%02d:%02d", s / 60, s % 60)
    }

    static func size(_ bytes: Int64) -> String {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowedUnits = bytes > 1_000_000_000 ? [.useGB] : bytes > 1_000_000 ? [.useMB] : [.useKB]
        return f.string(fromByteCount: bytes).replacingOccurrences(of: " ", with: " ")
    }

    static func fileSize(_ url: URL) -> Int64 {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
    }
}

enum Devices {
    static func microphones() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone], mediaType: .audio, position: .unspecified).devices
    }

    static func cameras() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
                                         mediaType: .video, position: .unspecified).devices
    }

    static func defaultMicrophone() -> AVCaptureDevice? { AVCaptureDevice.default(for: .audio) }

    /// AVCaptureDevice.uniqueID（CoreAudio UID）→ AudioDeviceID
    static func audioDeviceID(forUID uid: String) -> AudioDeviceID? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var devID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var cfUID = uid as CFString
        let st = withUnsafePointer(to: &cfUID) { ptr in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr,
                                       UInt32(MemoryLayout<CFString>.size), ptr, &size, &devID)
        }
        return st == noErr && devID != 0 ? devID : nil
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }

    static var primary: NSScreen { NSScreen.screens.first ?? NSScreen.main! }

    static func containing(_ p: CGPoint) -> NSScreen? {
        NSScreen.screens.first { NSMouseInRect(p, $0.frame, false) }
    }
}

enum Geo {
    /// Cocoa 全局坐标（左下原点）↔ Quartz 全局坐标（主屏左上原点）
    static func toQuartz(_ r: CGRect) -> CGRect {
        CGRect(x: r.minX, y: NSScreen.primary.frame.height - r.maxY, width: r.width, height: r.height)
    }

    static func fromQuartz(_ r: CGRect) -> CGRect {
        CGRect(x: r.minX, y: NSScreen.primary.frame.height - r.maxY, width: r.width, height: r.height)
    }
}

enum ColorNames {
    private static let table: [(String, Int)] = [
        ("黑色", 0x000000), ("炭黑", 0x222222), ("暗岩灰", 0x2F3238), ("深灰", 0x404040), ("石板灰", 0x708090),
        ("灰色", 0x808080), ("银灰", 0xC0C0C0), ("浅灰", 0xDCDCDC), ("白色", 0xFFFFFF), ("象牙白", 0xFFFFF0),
        ("红色", 0xFF0000), ("深红", 0x8B0000), ("酒红", 0x800020), ("番茄红", 0xFF6347), ("珊瑚红", 0xFF7F50),
        ("粉红", 0xFFC0CB), ("玫红", 0xE6007E), ("橙色", 0xFFA500), ("深橙", 0xFF8C00), ("金色", 0xFFD700),
        ("黄色", 0xFFFF00), ("米色", 0xF5F5DC), ("卡其", 0xC3B091), ("棕色", 0x8B4513), ("巧克力色", 0xD2691E),
        ("绿色", 0x008000), ("草绿", 0x7CFC00), ("薄荷绿", 0x98FF98), ("橄榄绿", 0x808000), ("墨绿", 0x013220),
        ("青色", 0x00FFFF), ("青绿", 0x40E0D0), ("蓝绿", 0x008080), ("天蓝", 0x87CEEB), ("浅蓝", 0xADD8E6),
        ("道奇蓝", 0x1E90FF), ("宝蓝", 0x4169E1), ("蓝色", 0x0000FF), ("深蓝", 0x00008B), ("藏青", 0x000080),
        ("靛蓝", 0x4B0082), ("紫色", 0x800080), ("紫罗兰", 0xEE82EE), ("薰衣草紫", 0xE6E6FA), ("洋红", 0xFF00FF),
    ]

    static func name(r: Int, g: Int, b: Int) -> String {
        var best = ("", Int.max)
        for (n, hex) in table {
            let dr = r - (hex >> 16 & 0xFF), dg = g - (hex >> 8 & 0xFF), db = b - (hex & 0xFF)
            let d = 2 * dr * dr + 4 * dg * dg + 3 * db * db
            if d < best.1 { best = (n, d) }
        }
        return best.0
    }
}

enum Theme {
    static let blue = NSColor(red: 0.18, green: 0.48, blue: 1.0, alpha: 1)
    static let red = NSColor(red: 1.0, green: 0.23, blue: 0.19, alpha: 1)
    static let yellow = NSColor(red: 1.0, green: 0.80, blue: 0.0, alpha: 1)
    static let green = NSColor(red: 0.20, green: 0.78, blue: 0.35, alpha: 1)

    static func apply(_ mode: AppearanceMode) {
        switch mode {
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        case .auto: NSApp.appearance = nil
        }
    }

    static var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
}

/// 无边框浮动面板
class FloatingPanel: NSPanel {
    var allowKey = false
    override var canBecomeKey: Bool { allowKey }
    override var canBecomeMain: Bool { false }

    init(frame: NSRect, level: NSWindow.Level = .statusBar, key: Bool = false) {
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        allowKey = key
        self.level = level
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    }
}

/// 运行日志：~/Library/Logs/Recorder/recorder.log，排查录制问题用
enum Log {
    private static let q = DispatchQueue(label: "recorder.log")
    static let url: URL = {
        let dir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0].appendingPathComponent("Logs/Recorder")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("recorder.log")
    }()

    static func write(_ msg: String) {
        let line = "\(Date().formatted(.iso8601)) \(msg)\n"
        q.async {
            if let h = try? FileHandle(forWritingTo: url) {
                h.seekToEndOfFile()
                h.write(line.data(using: .utf8)!)
                try? h.close()
            } else {
                try? line.data(using: .utf8)!.write(to: url)
            }
        }
    }
}
