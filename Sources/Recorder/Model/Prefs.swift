import AppKit
import Combine

enum AppearanceMode: String, Codable, CaseIterable {
    case light, dark, auto
    var title: String {
        switch self { case .light: "白天"; case .dark: "夜间"; case .auto: "自动" }
    }
}

enum SaveMode: String, Codable, CaseIterable {
    case file, clipboard, both
    var title: String {
        switch self { case .file: "本地文件"; case .clipboard: "复制到剪贴板"; case .both: "两者" }
    }
}

enum FinishAction: String, Codable, CaseIterable {
    case none, card, play, reveal
    var title: String {
        switch self { case .none: "无"; case .card: "弹出小卡片"; case .play: "直接播放"; case .reveal: "在文件夹中显示" }
    }
}

enum Clarity: String, Codable, CaseIterable {
    case sd, hd, uhd
    var title: String {
        switch self { case .sd: "标清"; case .hd: "高清"; case .uhd: "超清" }
    }
    /// 输出短边上限（像素）
    var shortSideCap: CGFloat {
        switch self { case .sd: 720; case .hd: 1080; case .uhd: .greatestFiniteMagnitude }
    }
}

enum VideoFormat: String, Codable, CaseIterable {
    case mp4, mov, gif
}

enum AudioFormat: String, Codable, CaseIterable {
    case mp3, m4a, wav
}

enum AudioQuality: String, Codable, CaseIterable {
    case standard, high, lossless
    var title: String {
        switch self { case .standard: "标准"; case .high: "高"; case .lossless: "无损" }
    }
}

enum AnnotationEnd: String, Codable, CaseIterable {
    case keep, clear
    var title: String {
        switch self { case .keep: "保留"; case .clear: "清空" }
    }
}

struct SavedRegion: Codable, Equatable {
    var x: Double, y: Double, w: Double, h: Double
    var displayID: UInt32
    var rect: CGRect { CGRect(x: x, y: y, width: w, height: h) }
}

struct Prefs: Codable, Equatable {
    var appearance: AppearanceMode = .auto
    var hotkeys: [String: Hotkey] = HotkeyAction.defaultMap

    // 录屏页
    var videoFolder: String = Paths.defaultVideoFolder.path
    var saveMode: SaveMode = .file
    var videoFinish: FinishAction = .card
    var autoZoom = true
    var zoomFactor: Double = 2
    var lensCircle = false
    var dndWhileRecording = true
    var hideDesktopIcons = true
    var annotationEnd: AnnotationEnd = .keep

    // 录屏设置面板（记住上次选择）
    var micEnabled = true
    var micID: String? = nil
    var clarity: Clarity = .hd
    var fps = 30
    var videoFormat: VideoFormat = .mp4
    var cameraID: String? = nil
    var durationLimit = 0
    var countdown = 3
    var recordSystemAudio = true
    var showClicks = true
    var showCursor = true
    var showKeys = false
    var lastRegion: SavedRegion? = nil

    // 录音页
    var audioFormat: AudioFormat = .mp3
    var audioFolder: String = Paths.defaultAudioFolder.path
    var audioFinish: FinishAction = .card
    var audioMicID: String? = nil
    var audioSystemSound = false
    var noiseReduction = true
    var autoTranscribe = true
    var audioQuality: AudioQuality = .high

    var onboardingShown = false

    func hotkey(_ a: HotkeyAction) -> Hotkey { hotkeys[a.rawValue] ?? .none }
}

final class Settings: ObservableObject {
    static let shared = Settings()
    private static let key = "prefs.v1"

    @Published var p: Prefs {
        didSet { if p != oldValue { save() } }
    }

    private init() {
        p = Settings.load()
    }

    /// 用默认值打底再覆盖已保存的值，新增字段不会因为旧数据缺字段而丢失全部设置
    private static func load() -> Prefs {
        let defaults = Prefs()
        guard let data = UserDefaults.standard.data(forKey: key),
              let stored = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let baseData = try? JSONEncoder().encode(defaults),
              var base = try? JSONSerialization.jsonObject(with: baseData) as? [String: Any]
        else { return defaults }
        for (k, v) in stored { base[k] = v }
        guard let merged = try? JSONSerialization.data(withJSONObject: base),
              var prefs = try? JSONDecoder().decode(Prefs.self, from: merged)
        else { return defaults }
        prefs.hotkeys = HotkeyAction.mergingDefaults(into: prefs.hotkeys)
        return prefs
    }

    private func save() {
        if let data = try? JSONEncoder().encode(p) {
            UserDefaults.standard.set(data, forKey: Settings.key)
        }
    }
}
