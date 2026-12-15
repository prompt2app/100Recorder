import SwiftUI
import AVKit

/// 录完卡片：右下角弹出，可移动
final class CardWindow: NSPanel {
    private static var open: [CardWindow] = []
    var onDismiss: (() -> Void)?

    init<V: View>(_ view: V) {
        let host = NSHostingView(rootView: view)
        let size = host.fittingSize
        super.init(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovableByWindowBackground = true
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        contentView = host
    }

    override var canBecomeKey: Bool { true }

    func present() {
        CardWindow.open.forEach { $0.dismiss() }
        CardWindow.open = [self]
        let vis = NSScreen.main?.visibleFrame ?? NSScreen.primary.visibleFrame
        setFrameOrigin(CGPoint(x: vis.maxX - frame.width - 16, y: vis.minY + 16))
        alphaValue = 0
        orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = Theme.reduceMotion ? 0 : 0.2
            animator().alphaValue = 1
        }
    }

    func dismiss() {
        if isVisible { onDismiss?() }
        orderOut(nil)
        CardWindow.open.removeAll { $0 === self }
    }

    func fitResultContent(_ size: CGSize) {
        guard isVisible, size.width > 0, size.height > 0 else { return }
        let contentSize = contentRect(forFrameRect: frame).size
        guard abs(contentSize.height - size.height) > 1 || abs(contentSize.width - size.width) > 1 else { return }
        let oldOrigin = frame.origin
        setContentSize(size)
        let visible = screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSScreen.primary.visibleFrame
        setFrameOrigin(CGPoint(x: max(visible.minX, min(oldOrigin.x, visible.maxX - frame.width)),
                               y: max(visible.minY, min(oldOrigin.y, visible.maxY - frame.height))))
    }
}

private struct CardButton: View {
    let title: String, icon: String
    var tint: Color = DS.text
    var disabledHint: String? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 10.5, weight: .medium))
                if !title.isEmpty { Text(title).font(.system(size: 12)) }
            }
            .foregroundStyle(tint)
            .frame(maxWidth: .infinity)
            .frame(height: 28)
            .background(RoundedRectangle(cornerRadius: 7).fill(DS.field))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabledHint != nil)
        .opacity(disabledHint != nil ? 0.6 : 1)
        .help(disabledHint ?? title)
    }
}

private struct CloseButton: View {
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
                .frame(width: 20, height: 20).background(Circle().fill(.regularMaterial))
        }
        .buttonStyle(.plain)
        .help("关闭卡片")
    }
}

private struct DeleteConfirm: View {
    let onConfirm: () -> Void
    let onCancel: () -> Void
    var body: some View {
        HStack(spacing: 8) {
            Text("确定删除？").font(.system(size: 12))
            Spacer()
            Button("移到废纸篓", role: .destructive, action: onConfirm).controlSize(.small)
            Button("取消", action: onCancel).controlSize(.small)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.red.opacity(0.08)))
    }
}

private func cardBackground<V: View>(_ v: V) -> some View {
    v.padding(12)
        .frame(width: 296)
        .background(RoundedRectangle(cornerRadius: 14).fill(DS.card))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(DS.cardBorder, lineWidth: 0.5))
        .clipShape(RoundedRectangle(cornerRadius: 14))
}

// MARK: - 生成放大效果中

final class ProcessingModel: ObservableObject {
    @Published var progress: Double = 0
}

struct ProcessingCardView: View {
    @ObservedObject var m: ProcessingModel

    var body: some View {
        cardBackground(VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "plus.magnifyingglass").foregroundStyle(DS.blue)
                Text("正在给点击处加放大效果…").font(.system(size: 13, weight: .semibold)).foregroundStyle(DS.text)
                Spacer()
                Text("\(Int(m.progress * 100))%").font(.system(size: 12, design: .monospaced)).foregroundStyle(DS.secondary)
            }
            ProgressView(value: m.progress).tint(DS.blue)
        })
    }
}

// MARK: - 录音卡片

final class AudioCardModel: ObservableObject {
    let url: URL
    @Published var duration: Double = 0
    @Published var size: Int64 = 0
    @Published var wave: [Float] = []
    @Published var playing = false
    @Published var progress: Double = 0
    @Published var transcript: [TranscriptLine]?
    @Published var transcriptNote: String?
    @Published var confirmDelete = false
    @Published var copied = false
    @Published var recognizing = false
    @Published var exportNote: String?
    private var player: AVAudioPlayer?
    private var timer: Timer?

    init(url: URL, transcribe: Bool) {
        self.url = url
        size = Fmt.fileSize(url)
        Task { @MainActor in
            duration = await MediaTools.duration(url)
            let w = await Task.detached { MediaTools.waveform(url, bins: 44) }.value
            wave = w
        }
        transcript = Transcriber.cached(url)
        if transcribe, transcript == nil { generateTranscript() }
    }

    func generateTranscript() {
        guard !recognizing else { return }
        recognizing = true
        transcriptNote = "正在本机转文字…"
        Task { @MainActor [weak self, url] in
            let outcome = await Transcriber.transcribe(url)
            guard let self else { return }
            recognizing = false
            switch outcome {
            case .lines(let lines):
                transcript = lines
                transcriptNote = lines.isEmpty ? "没有识别到说话内容" : nil
            case .unavailable(let reason):
                transcriptNote = reason
            }
        }
    }

    func togglePlay() {
        if player == nil { player = try? AVAudioPlayer(contentsOf: url) }
        guard let player else { return }
        if player.isPlaying {
            player.pause()
            playing = false
            timer?.invalidate()
        } else {
            player.play()
            playing = true
            timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                guard let self, let p = self.player else { return }
                self.progress = p.duration > 0 ? p.currentTime / p.duration : 0
                if !p.isPlaying { self.playing = false; self.timer?.invalidate() }
            }
        }
    }

    func stop() {
        player?.stop()
        timer?.invalidate()
        playing = false
    }
}

struct AudioCardView: View {
    @ObservedObject var m: AudioCardModel
    var onClose: () -> Void
    var onTextSaved: (URL) -> Void = { _ in }

    var body: some View {
        cardBackground(VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Button(action: m.togglePlay) {
                    Image(systemName: m.playing ? "pause.fill" : "play.fill")
                        .font(.system(size: 13, weight: .bold)).foregroundStyle(.white)
                        .frame(width: 34, height: 34).background(Circle().fill(DS.red))
                }
                .buttonStyle(.plain)
                HStack(spacing: 2.2) {
                    ForEach(m.wave.indices, id: \.self) { i in
                        let played = Double(i) / Double(max(m.wave.count, 1)) < m.progress
                        Capsule()
                            .fill(played ? DS.red : DS.dyn(0xDCDCE0, 0x48484A))
                            .frame(width: 2.4, height: max(3, CGFloat(m.wave[i]) * 34))
                    }
                }
                .frame(height: 40)
                .clipped()
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity)
            .frame(height: 64)
            .background(RoundedRectangle(cornerRadius: 10).fill(DS.field))
            .overlay(alignment: .topTrailing) { CloseButton(action: { m.stop(); onClose() }).padding(5) }

            VStack(alignment: .leading, spacing: 3) {
                Text(m.url.lastPathComponent).font(.system(size: 13, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                Text("已保存 · \(Fmt.duration(m.duration)) · \(Fmt.size(m.size))").font(.system(size: 11.5)).foregroundStyle(DS.secondary)
            }

            if m.transcript != nil || m.transcriptNote != nil {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Image(systemName: "textformat.characters").font(.system(size: 11)).foregroundStyle(DS.secondary)
                        Spacer()
                        Text("文字稿 · 本机识别").font(.system(size: 10.5)).foregroundStyle(DS.secondary)
                    }
                    if let t = m.transcript, !t.isEmpty {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(t.indices, id: \.self) { i in
                                    let l = t[i]
                                    (Text(Fmt.duration(l.time) + "  ").foregroundColor(.secondary) + Text(l.text))
                                        .font(.system(size: 12))
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .textSelection(.enabled)
                                }
                            }
                        }
                        .frame(maxHeight: 96)
                    } else if let note = m.transcriptNote {
                        HStack(spacing: 6) {
                            if note.hasPrefix("正在") { ProgressView().controlSize(.small) }
                            Text(note).font(.system(size: 11.5)).foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(DS.field))
            }

            if let note = m.exportNote {
                Text(note).font(.system(size: 11)).foregroundStyle(DS.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if m.confirmDelete {
                DeleteConfirm(onConfirm: delete, onCancel: { m.confirmDelete = false })
            } else {
                HStack(spacing: 6) {
                    if let lines = m.transcript, !lines.isEmpty {
                        CardButton(title: m.copied ? "已复制" : "复制文字", icon: m.copied ? "checkmark" : "doc.on.doc") {
                            NSPasteboard.general.clearContents()
                            m.copied = NSPasteboard.general.setString(TranscriptExport.plainText(lines), forType: .string)
                        }
                        CardButton(title: "导出 TXT", icon: "square.and.arrow.up") {
                            TranscriptExport.save(TranscriptExport.plainText(lines), source: m.url, ext: "txt") { result in
                                switch result {
                                case .success(let url):
                                    onTextSaved(url)
                                    m.exportNote = "已导出：\(url.lastPathComponent)"
                                case .failure(let error):
                                    m.exportNote = "导出失败：\(error.localizedDescription)"
                                }
                            }
                        }
                    } else {
                        CardButton(title: "生成文字稿", icon: "textformat", disabledHint: m.recognizing ? "正在本机识别" : nil,
                                   action: m.generateTranscript)
                    }
                    CardButton(title: "", icon: "folder") { NSWorkspace.shared.activateFileViewerSelecting([m.url]) }
                        .frame(width: 32)
                        .accessibilityLabel("在 Finder 中显示")
                    CardButton(title: "", icon: "trash", tint: DS.red) { m.confirmDelete = true }
                        .frame(width: 32)
                        .accessibilityLabel("删除录音")
                }
            }
        })
    }

    private func delete() {
        m.stop()
        NSWorkspace.shared.recycle([m.url]) { _, _ in }
        onClose()
    }
}
