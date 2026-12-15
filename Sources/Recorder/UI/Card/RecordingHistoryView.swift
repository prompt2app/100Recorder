import SwiftUI

/// 菜单栏常驻应用没有全局 File 菜单；只给使用此类的当前窗口补上原生关闭命令。
final class RecorderDocumentWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if isKeyWindow, event.window === self, modifiers == .command,
           event.charactersIgnoringModifiers?.lowercased() == "w" {
            if !event.isARepeat { performClose(nil) }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

final class RecordingHistoryWindowController: NSWindowController {
    static let shared = RecordingHistoryWindowController()

    private init() {
        let window = RecorderDocumentWindow(contentRect: CGRect(x: 0, y: 0, width: 550, height: 410),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "录制记录"
        window.minSize = CGSize(width: 490, height: 320)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: RecordingHistoryView())
        window.center()
        super.init(window: window)
    }

    required init?(coder: NSCoder) { nil }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        window?.makeKeyAndOrderFront(nil)
    }
}

private struct RecordingHistoryView: View {
    @ObservedObject private var history = RecordingHistory.shared
    @State private var kind: RecordingEntry.Kind?
    @State private var query = ""
    @State private var message: String?

    private var visibleEntries: [RecordingEntry] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return history.entries.filter { entry in
            (kind == nil || entry.kind == kind) && (needle.isEmpty ||
                ([entry.original, entry.finished, entry.text, entry.subtitles].compactMap { $0 } + entry.exports.map(\.url))
                    .contains { $0.lastPathComponent.localizedStandardContains(needle) })
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(DS.secondary)
                    TextField("搜索文件名", text: $query).textFieldStyle(.plain)
                }
                .padding(8)
                .background(DS.field, in: RoundedRectangle(cornerRadius: 7))
                DSSegmented(selection: $kind, options: [nil, .video, .audio], title: { $0?.rawValue ?? "全部" }, segmentWidth: 48)
            }
            if let note = history.error ?? message {
                Text(note).font(.system(size: 12)).foregroundStyle(.secondary)
            }
            if visibleEntries.isEmpty {
                VStack(spacing: 7) {
                    Image(systemName: "clock.arrow.circlepath").font(.system(size: 25)).foregroundStyle(DS.secondary)
                    Text(history.entries.isEmpty ? "还没有录制记录" : "没有找到符合条件的记录").font(.system(size: 13, weight: .medium))
                    if history.entries.isEmpty {
                        Text("成功保存的录屏和录音会出现在这里。试音不计入记录。").font(.system(size: 12)).foregroundStyle(DS.secondary)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 7) { ForEach(visibleEntries) { row($0) } }
                }
            }
            Text("原片、成片、导出和文字文件分别保留。移除记录不会删除文件。")
                .font(.system(size: 11)).foregroundStyle(DS.secondary)
        }
        .padding(15)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(DS.content)
    }

    private func row(_ entry: RecordingEntry) -> some View {
        let exists = available(entry.original)
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 7) {
                Image(systemName: entry.kind == .video ? "record.circle" : "waveform").foregroundStyle(DS.blue)
                Text(entry.original.lastPathComponent).font(.system(size: 13, weight: .semibold))
                    .lineLimit(1).truncationMode(.middle)
                Spacer()
                Text(entry.kind.rawValue + " · " + entry.createdAt.formatted(.dateTime.month().day().hour().minute()))
                    .font(.system(size: 11)).foregroundStyle(DS.secondary)
            }
            if !exists {
                Text("原文件已移走或删除").font(.system(size: 11)).foregroundStyle(DS.secondary)
            }
            HStack(spacing: 7) {
                if exists {
                    Button(entry.kind == .video ? "继续编辑" : "打开录音卡片") {
                        if entry.kind == .video { AppController.shared.showVideoCard(entry.original, saveMode: entry.saveMode) }
                        else { AppController.shared.showAudioCard(entry.original, transcribe: false) }
                    }
                    Button(entry.kind == .video ? "打开原片" : "播放录音") { open(entry.original) }
                }
                if let url = entry.finished {
                    Button(available(url) ? "打开成片" : "成片失联") { open(url) }.disabled(!available(url))
                }
                if let url = entry.text {
                    Button(available(url) ? "打开文字稿" : "文字稿失联") { open(url) }.disabled(!available(url))
                }
                Spacer(minLength: 0)
                if !entry.exports.isEmpty {
                    Menu("导出 (\(entry.exports.count))") {
                        ForEach(entry.exports) { exported in
                            let exists = available(exported.url)
                            let suffix = exists ? (exported.compressed ? "（压缩）" : "") : "（文件失联）"
                            Button(exported.url.lastPathComponent + suffix) { open(exported.url) }.disabled(!exists)
                        }
                    }.fixedSize()
                }
                Menu {
                    if let url = entry.subtitles {
                        Button("打开字幕文件") { open(url) }.disabled(!available(url))
                    }
                    if exists { Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([entry.original]) } }
                    Button("移除记录") { history.remove(entry.id) }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("其它操作")
            }
            .controlSize(.small)
        }
        .padding(10)
        .background(DS.field, in: RoundedRectangle(cornerRadius: 8))
    }

    private func available(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    private func open(_ url: URL) {
        message = available(url) && NSWorkspace.shared.open(url) ? nil : "无法打开「\(url.lastPathComponent)」。"
    }
}
