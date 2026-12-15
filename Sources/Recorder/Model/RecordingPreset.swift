import Foundation

/// 常用方案只保存录制参数；不保存选区、文件去向或录音等其他偏好。
struct RecordingPreset: Codable, Equatable, Identifiable {
    var id = UUID()
    var name: String
    private let micEnabled: Bool
    private let micID: String?
    private let clarity: Clarity
    private let fps: Int
    private let videoFormat: VideoFormat
    private let cameraID: String?
    private let durationLimit: Int
    private let countdown: Int
    private let recordSystemAudio: Bool
    private let showClicks: Bool
    private let showCursor: Bool
    private let showKeys: Bool
    private let autoZoom: Bool
    private let zoomFactor: Double
    private let lensCircle: Bool
    private let dndWhileRecording: Bool
    private let hideDesktopIcons: Bool
    private let annotationEnd: AnnotationEnd

    init(name: String, prefs p: Prefs) {
        self.name = name
        micEnabled = p.micEnabled
        micID = p.micID
        clarity = p.clarity
        fps = p.fps
        videoFormat = p.videoFormat
        cameraID = p.cameraID
        durationLimit = p.durationLimit
        countdown = p.countdown
        recordSystemAudio = p.recordSystemAudio
        showClicks = p.showClicks
        showCursor = p.showCursor
        showKeys = p.showKeys
        autoZoom = p.autoZoom
        zoomFactor = p.zoomFactor
        lensCircle = p.lensCircle
        dndWhileRecording = p.dndWhileRecording
        hideDesktopIcons = p.hideDesktopIcons
        annotationEnd = p.annotationEnd
    }

    func apply(to p: inout Prefs) {
        p.micEnabled = micEnabled
        p.micID = micID
        p.clarity = clarity
        p.fps = fps
        p.videoFormat = videoFormat
        p.cameraID = cameraID
        p.durationLimit = durationLimit
        p.countdown = countdown
        p.recordSystemAudio = recordSystemAudio
        p.showClicks = showClicks
        p.showCursor = showCursor
        p.showKeys = showKeys
        p.autoZoom = autoZoom
        p.zoomFactor = zoomFactor
        p.lensCircle = lensCircle
        p.dndWhileRecording = dndWhileRecording
        p.hideDesktopIcons = hideDesktopIcons
        p.annotationEnd = annotationEnd
    }
}

struct RecordingPresetStore {
    private let defaults: UserDefaults
    private let key = "recording-presets.v1"

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    func load() -> [RecordingPreset] {
        guard let data = defaults.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([RecordingPreset].self, from: data)) ?? []
    }

    func save(_ presets: [RecordingPreset]) throws {
        defaults.set(try JSONEncoder().encode(presets), forKey: key)
    }
}
