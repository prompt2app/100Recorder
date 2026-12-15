import AppKit
import UniformTypeIdentifiers

enum TranscriptExport {
    static func plainText(_ lines: [TranscriptLine]) -> String {
        ordered(lines).map { cleaned($0.text) }.joined(separator: "\n")
    }

    static func srt(_ lines: [TranscriptLine], duration: Double) -> String {
        guard duration.isFinite, duration >= 0.001, duration < 1_000_000_000 else { return "" }
        let cues = ordered(lines).filter { $0.time.isFinite && $0.time >= 0 && $0.time < duration }
        let lastMS = Int64((duration * 1000).rounded(.down))
        var blocks: [String] = []
        for (i, cue) in cues.enumerated() {
            let startMS = min(lastMS - 1, Int64((cue.time * 1000).rounded(.down)))
            let next = cues[safe: i + 1]?.time ?? duration
            let fallback = next > cue.time ? min(next - cue.time, 3) : min(duration - cue.time, 3)
            let span = cue.duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? fallback
            let end = min(duration, cue.time + span)
            let endMS = min(lastMS, max(startMS + 1, Int64((end * 1000).rounded(.down))))
            blocks.append("\(blocks.count + 1)\r\n\(timestamp(startMS)) --> \(timestamp(endMS))\r\n\(cleaned(cue.text).replacingOccurrences(of: "\n", with: "\r\n"))")
        }
        return blocks.isEmpty ? "" : blocks.joined(separator: "\r\n\r\n") + "\r\n"
    }

    private static func ordered(_ lines: [TranscriptLine]) -> [TranscriptLine] {
        lines.enumerated().filter { $0.element.time.isFinite && !cleaned($0.element.text).isEmpty }
            .sorted { a, b in
                a.element.time == b.element.time ? a.offset < b.offset : a.element.time < b.element.time
            }.map(\.element)
    }

    private static func cleaned(_ text: String) -> String {
        text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    private static func timestamp(_ ms: Int64) -> String {
        String(format: "%02lld:%02lld:%02lld,%03lld", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000)
    }

    static func save(_ text: String, source: URL, ext: String, onResult: @escaping (Result<URL, Error>) -> Void) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            onResult(.failure(RecError("没有可以导出的文字")))
            return
        }
        let panel = NSSavePanel()
        panel.title = ext == "srt" ? "导出字幕文件" : "导出文字稿"
        panel.prompt = "导出"
        panel.directoryURL = source.deletingLastPathComponent()
        panel.nameFieldStringValue = source.deletingPathExtension().lastPathComponent + "." + ext
        panel.allowedContentTypes = [ext == "txt" ? .plainText : (UTType(filenameExtension: ext) ?? .text)]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.allowsOtherFileTypes = false
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { response in
            guard response == .OK, let destination = panel.url else { return }
            do {
                guard VideoSidecar.canonicalURL(source) != VideoSidecar.canonicalURL(destination) else {
                    throw RecError("不能覆盖录制文件，请另选保存位置")
                }
                try Data(text.utf8).write(to: destination, options: .atomic)
                onResult(.success(destination))
            } catch {
                onResult(.failure(error))
            }
        }
    }
}
