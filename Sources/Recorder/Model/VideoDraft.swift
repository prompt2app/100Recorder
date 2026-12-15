import AVFoundation
import CryptoKit
import Foundation

struct AutomaticZoomSegment: Codable, Equatable, Identifiable {
    var id = UUID()
    var start: Double
    var end: Double
    var scale: Double
    var isEnabled = true
}

/// 固定焦点使用未放大画面坐标，左上为 (0, 0)，右下为 (1, 1)。
struct ManualZoomSegment: Codable, Equatable, Identifiable {
    var id = UUID()
    var start: Double
    var duration: Double
    var scale: Double
    var x: Double
    var y: Double

    static let scaleRange = 1.1...5.0
}

/// 文字块中心锚点使用放大后的可见画面坐标，左上为 (0, 0)。
struct SubtitlePosition: Codable, Equatable {
    var x: Double
    var y: Double

    static let top = SubtitlePosition(x: 0.5, y: 0.12)
    static let bottom = SubtitlePosition(x: 0.5, y: 0.88)
}

/// 同一份句表用于文字稿和画面字幕；时间单位为秒。缺少坐标时继承全局位置。
struct VideoSubtitle: Codable, Equatable, Identifiable {
    var id = UUID()
    var start: Double
    var duration: Double
    var text: String
    var x: Double? = nil
    var y: Double? = nil

    var positionOverride: SubtitlePosition? {
        get {
            guard let x, let y, x.isFinite, y.isFinite else { return nil }
            return SubtitlePosition(x: x, y: y)
        }
        set { x = newValue?.x; y = newValue?.y }
    }
}

struct VideoDraft: Codable, Equatable {
    var audioGainDB: Double? = nil
    var effectiveAudioGainDB: Double { VideoAudioGain.normalized(audioGainDB ?? 0) }

    var automaticZoom: [AutomaticZoomSegment] = []
    var manualZoom: [ManualZoomSegment] = []
    var subtitles: [VideoSubtitle] = []
    var includeSubtitles: Bool? = nil
    // 旧版文件没有此字段，且每句都序列化了坐标（包括未拖动的默认值）。
    var subtitlePosition: SubtitlePosition? = nil
    var subtitleStyle: SubtitleStyle? = nil

    static var empty: VideoDraft { VideoDraft(subtitlePosition: .bottom) }

    var burnsSubtitles: Bool {
        includeSubtitles ?? (subtitlePosition == nil && !subtitles.isEmpty)
    }

    var globalSubtitlePosition: SubtitlePosition { subtitlePosition ?? .bottom }
    var effectiveSubtitleStyle: SubtitleStyle { subtitleStyle ?? .default }

    func position(for line: VideoSubtitle) -> SubtitlePosition {
        line.positionOverride ?? globalSubtitlePosition
    }

    static func suggested(track: CursorTrack, duration: Double) -> VideoDraft {
        VideoDraft(automaticZoom: AutoZoom.segments(track, duration: duration).map {
            AutomaticZoomSegment(start: $0.start, end: $0.end, scale: $0.scale)
        }, subtitlePosition: .bottom)
    }

    static func load(for url: URL) -> VideoDraft? {
        guard var draft: VideoDraft = VideoSidecar.load("video-drafts", for: url) else { return nil }
        if draft.subtitlePosition == nil {
            draft.includeSubtitles = draft.burnsSubtitles
            for index in draft.subtitles.indices where draft.subtitles[index].positionOverride == .bottom {
                draft.subtitles[index].positionOverride = nil
            }
            draft.subtitlePosition = .bottom
        }
        return draft
    }

    func save(for url: URL) throws {
        try VideoSidecar.save(self, kind: "video-drafts", for: url)
    }
}

/// ID 必须来自对应素材的视频容器，不能将缺失的麦克风轨猜成系统声音轨，反之亦然。
struct VideoAudioTracks: Codable, Equatable {
    var microphone: CMPersistentTrackID? = nil
    var system: CMPersistentTrackID? = nil

    static func load(for url: URL) -> VideoAudioTracks? {
        VideoSidecar.load("video-audio-roles", for: url)
    }

    func save(for url: URL) throws {
        try VideoSidecar.save(self, kind: "video-audio-roles", for: url)
    }
}

/// 规范化完整路径的散列允许长路径及任意文件名，并隔离不同目录下的同名素材。
enum VideoSidecar {
    static func canonicalURL(_ url: URL) -> URL {
        url.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL
    }

    static func location(_ kind: String, for url: URL, variant: String = "") -> URL {
        let key = canonicalURL(url).path + "\0" + variant
        let hash = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return Paths.support.appendingPathComponent(kind, isDirectory: true)
            .appendingPathComponent(hash + ".json")
    }

    static func load<T: Decodable>(_ kind: String, for url: URL, variant: String = "") -> T? {
        guard let data = try? Data(contentsOf: location(kind, for: url, variant: variant)) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    static func save<T: Encodable>(_ value: T, kind: String, for url: URL, variant: String = "") throws {
        let sidecar = location(kind, for: url, variant: variant)
        try FileManager.default.createDirectory(at: sidecar.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(value).write(to: sidecar, options: .atomic)
    }
}
