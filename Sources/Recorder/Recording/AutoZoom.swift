import AVFoundation
import CoreImage

/// 录制时记下的鼠标数据（坐标归一化，左上原点；时间为视频内秒数）
struct CursorTrack: Codable {
    var width = 0, height = 0
    var zoomFactor: Double = 2
    var samples: [[Double]] = []   // [t, x, y]
    var clicks: [[Double]] = []    // [t, x, y]
    var manual: [Double] = []      // ⌥Z 按下的时间：奇数次开始放大，偶数次还原

    static func load(for url: URL) -> CursorTrack? {
        VideoSidecar.load("video-cursor-tracks", for: url)
    }

    /// 旧侧写只有文件名。仅在调用者已独立确认素材身份时才应读取。
    static func loadLegacy(for url: URL) -> CursorTrack? {
        guard let data = try? Data(contentsOf: Paths.sidecar("tracks", for: url)) else { return nil }
        return try? JSONDecoder().decode(CursorTrack.self, from: data)
    }

    func save(for url: URL) {
        do { try VideoSidecar.save(self, kind: "video-cursor-tracks", for: url) }
        catch { Log.write("无法保存鼠标轨迹：\(error.localizedDescription)") }
    }
}

struct ZoomSegment: Codable, Equatable {
    var start: Double
    var end: Double
    var scale: Double
}

/// 主流录屏软件的做法：录完后在点击处平滑推近镜头，镜头跟着鼠标，停下后拉回全屏
enum AutoZoom {
    static let rampIn = 0.6, rampOut = 0.7

    /// 点击 → 放大片段：点击前 0.4 秒开始推近，最后一次点击后保持 1.8 秒；相隔不到 2 秒的点击合并成一段
    static func segments(_ t: CursorTrack, duration: Double) -> [ZoomSegment] {
        guard duration.isFinite, duration > 0, t.zoomFactor.isFinite, t.zoomFactor > 1 else { return [] }
        var raw: [ZoomSegment] = []
        let clicks = t.clicks.compactMap(\.first).filter { $0.isFinite && $0 >= 0 && $0 < duration }.sorted()
        var i = 0
        while i < clicks.count {
            let s = max(0, clicks[i] - 0.4)
            var e = clicks[i] + 1.8
            while i + 1 < clicks.count && clicks[i + 1] <= e + 0.2 {
                i += 1
                e = clicks[i] + 1.8
            }
            raw.append(ZoomSegment(start: s, end: min(e, duration), scale: t.zoomFactor))
            i += 1
        }
        var m = 0
        while m < t.manual.count {
            let s = t.manual[m]
            let end = m + 1 < t.manual.count ? t.manual[m + 1] : duration
            if s.isFinite, end.isFinite, s >= 0, min(end, duration) - s > 0.3 {
                raw.append(ZoomSegment(start: s, end: min(end, duration), scale: t.zoomFactor))
            }
            m += 2
        }
        // 合并重叠或间隔很短的片段，避免镜头频繁进出
        raw.sort { $0.start < $1.start }
        var out: [ZoomSegment] = []
        for seg in raw {
            if var last = out.last, seg.start <= last.end + rampIn + rampOut {
                last.end = max(last.end, seg.end)
                out[out.count - 1] = last
            } else {
                out.append(seg)
            }
        }
        return out.filter { $0.end - $0.start > 0.5 }
    }

    static func ease(_ x: Double) -> Double {
        let c = min(max(x, 0), 1)
        return c < 0.5 ? 4 * c * c * c : 1 - pow(-2 * c + 2, 3) / 2
    }

    static func scale(at time: Double, _ segs: [ZoomSegment]) -> Double {
        var s = 1.0
        for g in segs where time > g.start - 0.01 && time < g.end + rampOut {
            let k = ease((time - g.start) / rampIn) * ease((g.end + rampOut - time) / rampOut)
            s = max(s, 1 + (g.scale - 1) * k)
        }
        return s
    }

    /// 平滑后的鼠标轨迹：正反两次指数平滑，镜头跟随不抖也不滞后
    static func smoothed(_ t: CursorTrack) -> [[Double]] {
        var a = t.samples.filter { $0.count >= 3 && $0[0].isFinite && $0[1].isFinite && $0[2].isFinite }
        a.sort { $0[0] < $1[0] }
        guard a.count > 2 else { return a }
        let k = 0.12
        for i in 1..<a.count {
            a[i][1] = a[i - 1][1] + (a[i][1] - a[i - 1][1]) * k
            a[i][2] = a[i - 1][2] + (a[i][2] - a[i - 1][2]) * k
        }
        for i in stride(from: a.count - 2, through: 0, by: -1) {
            a[i][1] = a[i + 1][1] + (a[i][1] - a[i + 1][1]) * k
            a[i][2] = a[i + 1][2] + (a[i][2] - a[i + 1][2]) * k
        }
        return a
    }

    static func focus(at time: Double, _ s: [[Double]]) -> CGPoint {
        guard let first = s.first else { return CGPoint(x: 0.5, y: 0.5) }
        if time <= first[0] { return CGPoint(x: first[1], y: first[2]) }
        var lo = 0, hi = s.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if s[mid][0] <= time { lo = mid } else { hi = mid - 1 }
        }
        let a = s[lo], b = s[min(lo + 1, s.count - 1)]
        let f = b[0] > a[0] ? min(max((time - a[0]) / (b[0] - a[0]), 0), 1) : 0
        return CGPoint(x: a[1] + (b[1] - a[1]) * f, y: a[2] + (b[2] - a[2]) * f)
    }

    /// 生成带放大效果的视频（音轨原样保留）
    static func render(source: URL, to dst: URL, segments: [ZoomSegment], track: CursorTrack,
                       progress: @escaping (Double) -> Void) async throws {
        let draft = VideoDraft(automaticZoom: segments.map {
            AutomaticZoomSegment(start: $0.start, end: $0.end, scale: $0.scale)
        })
        try await VideoComposition.export(source: source, to: dst, draft: draft, track: track,
                                          includeSubtitles: false, replaceExisting: true, progress: progress)
    }

    /// 原始录像（不带放大）存在这里，随时可以「去掉放大」或重新调整
    static func rawURL(for url: URL) -> URL {
        let dir = Paths.support.appendingPathComponent("raw")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(url.lastPathComponent)
    }
}
