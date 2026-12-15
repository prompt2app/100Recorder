import Foundation

struct RecordingExport: Codable, Equatable, Identifiable {
    var id = UUID()
    let url: URL
    let format: MediaExportFormat
    let compressed: Bool
    var createdAt = Date()
}

struct RecordingEntry: Codable, Equatable, Identifiable {
    enum Kind: String, Codable, CaseIterable { case video = "录屏", audio = "录音" }

    var id = UUID()
    let kind: Kind
    let original: URL
    var createdAt = Date()
    var finished: URL?
    var text: URL?
    var subtitles: URL?
    var saveMode: SaveMode?
    fileprivate var mediaExports: [RecordingExport]? = nil

    var exports: [RecordingExport] {
        get { mediaExports ?? [] }
        set { mediaExports = newValue }
    }
}

final class RecordingHistory: ObservableObject {
    static let shared = RecordingHistory(file: Paths.support.appendingPathComponent("recordings.json"))
    @Published private(set) var entries: [RecordingEntry] = []
    @Published private(set) var error: String?
    private let file: URL
    private var canWrite = true

    init(file: URL) {
        self.file = file
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            entries = try JSONDecoder().decode([RecordingEntry].self, from: Data(contentsOf: file))
        } catch {
            canWrite = false
            self.error = "无法读取录制记录，录制文件不受影响。"
        }
    }

    func add(_ original: URL, kind: RecordingEntry.Kind, finished: URL? = nil, saveMode: SaveMode? = nil) {
        let original = VideoSidecar.canonicalURL(original)
        var next = entries
        if let i = next.firstIndex(where: { $0.original == original }) {
            if let finished, finished != original { next[i].finished = finished }
        } else {
            next.insert(RecordingEntry(kind: kind, original: original, finished: finished == original ? nil : finished,
                                       saveMode: saveMode), at: 0)
        }
        update(next)
    }

    func linkFinished(_ finished: URL, for original: URL) {
        guard VideoSidecar.canonicalURL(finished) != VideoSidecar.canonicalURL(original) else { return }
        change(original) { $0.finished = finished }
    }

    func linkExport(_ exported: URL, format: MediaExportFormat, compressed: Bool, for original: URL) {
        let url = VideoSidecar.canonicalURL(exported)
        guard url != VideoSidecar.canonicalURL(original) else { return }
        change(original) {
            // 明确覆盖同一路径只更新该条，其他导出及旧版成片链接保留。
            $0.exports.removeAll { VideoSidecar.canonicalURL($0.url) == url }
            $0.exports.insert(RecordingExport(url: url, format: format, compressed: compressed), at: 0)
        }
    }

    func linkText(_ document: URL, for original: URL) {
        change(original) {
            if document.pathExtension.lowercased() == "srt" { $0.subtitles = document }
            else { $0.text = document }
        }
    }

    func remove(_ id: UUID) { update(entries.filter { $0.id != id }) }

    private func change(_ original: URL, _ apply: (inout RecordingEntry) -> Void) {
        let original = VideoSidecar.canonicalURL(original)
        guard let i = entries.firstIndex(where: { $0.original == original }) else { return }
        var next = entries
        apply(&next[i])
        update(next)
    }

    private func update(_ next: [RecordingEntry]) {
        guard canWrite, next != entries else { return }
        do {
            try JSONEncoder().encode(next).write(to: file, options: .atomic)
            entries = next
            error = nil
        } catch {
            self.error = "无法保存录制记录，录制文件不受影响。"
        }
    }
}
