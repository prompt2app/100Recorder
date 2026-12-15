import SwiftUI
import AVKit
import ImageIO

final class VideoCardModel: ObservableObject {
    let url: URL
    let player: AVPlayer?
    @Published private(set) var duration: Double = 0
    @Published private(set) var size: Int64 = 0
    @Published private(set) var pixel: CGSize = .zero
    @Published private(set) var presentationSize: CGSize = .zero
    @Published private(set) var time: Double = 0
    @Published private(set) var playing = false
    @Published private(set) var markers: [Double] = []
    @Published private(set) var draft = VideoDraft.empty
    @Published private(set) var ready = false
    @Published private(set) var undoHistory: [VideoDraft] = []
    @Published private(set) var redoHistory: [VideoDraft] = []
    @Published private(set) var speechSources: [VideoSpeechSource] = []
    @Published private(set) var speechLoading = false
    @Published private(set) var savedURL: URL?
    @Published private(set) var busy: String?
    @Published private(set) var progress: Double?
    @Published private(set) var message: String?
    @Published private(set) var previewError: String?
    @Published private(set) var draftError: String?

    private var playerObservation: Any?
    private var playbackStatus: NSKeyValueObservation?
    private var presentationObservation: NSKeyValueObservation?
    private var previewTask: Task<Void, Never>?
    private var persistTask: Task<Void, Never>?
    private var recognitionTask: Task<Void, Never>?
    private var replayObservation: Any?
    private var replayID: UUID?
    private var replayEnd: Double?
    private var audioTracks: [VideoAudioGain.Track] = []
    private let liveAudioGain = VideoAudioGain.LiveGain()
    private var replayTrackIDs: Set<CMPersistentTrackID>?
    @Published private var pendingAudioGainDB: Double?
    @Published private(set) var audioPreviewError: String?
    @Published private(set) var replayingLine: UUID?
    private var closed = false
    private var previewGeneration = 0
    private var editingText: UUID?
    private var operationID: UUID?
    private var exportTask: Task<Void, Never>?
    private var isSeeking = false
    private var seekGeneration = 0

    var isGIF: Bool { url.pathExtension.lowercased() == "gif" }
    var canEdit: Bool { ["mp4", "mov"].contains(url.pathExtension.lowercased()) }
    var includeSubtitles: Bool { draft.burnsSubtitles }
    var recognizing: Bool { recognitionTask != nil }
    var orderedLines: [VideoSubtitle] { draft.subtitles.sorted { $0.start < $1.start } }
    var canExport: Bool { (canEdit || isGIF) && ready && duration > 0 }
    var exporting: Bool { exportTask != nil }
    var hasAudioGainControl: Bool { canEdit && !audioTracks.isEmpty }
    var audioGainDB: Double { pendingAudioGainDB ?? draft.effectiveAudioGainDB }
    private var hasActiveSubtitles: Bool { !VideoComposition.activeSubtitles(in: draft).isEmpty }

    init(url: URL) {
        self.url = url
        player = url.pathExtension.lowercased() == "gif" ? nil : AVPlayer(url: url)
        if let player {
            playerObservation = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 20), queue: .main) { [weak self] t in
                guard let self, !self.isSeeking, t.seconds.isFinite else { return }
                self.time = self.clampTime(t.seconds)
            }
            playbackStatus = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
                DispatchQueue.main.async {
                    guard let self else { return }
                    let running = player.timeControlStatus != .paused
                    self.playing = running
                    if !running, let end = self.replayEnd,
                       player.currentTime().seconds >= end - 0.015 { self.stopReplay() }
                }
            }
            presentationObservation = player.currentItem?.observe(\.presentationSize, options: [.initial, .new]) { [weak self] item, _ in
                DispatchQueue.main.async { self?.presentationSize = item.presentationSize }
            }
        }
        Task { @MainActor in await load() }
    }

    deinit {
        previewTask?.cancel()
        persistTask?.cancel()
        recognitionTask?.cancel()
        exportTask?.cancel()
        if let observer = playerObservation { player?.removeTimeObserver(observer) }
        if let observer = replayObservation { player?.removeTimeObserver(observer) }
        player?.pause()
    }

    @MainActor private func load() async {
        size = Fmt.fileSize(url)
        if isGIF {
            if let src = CGImageSourceCreateWithURL(url as CFURL, nil) {
                duration = MediaTools.GIFDuration(src)
                if let image = CGImageSourceCreateImageAtIndex(src, 0, nil) {
                    pixel = CGSize(width: image.width, height: image.height)
                }
            }
            ready = true
            return
        }
        guard let asset = player?.currentItem?.asset else { return }
        if let d = try? await asset.load(.duration).seconds, d.isFinite { duration = max(0, d) }
        if let video = try? await asset.loadTracks(withMediaType: .video).first,
           let canvas = try? await SubtitleLayout.displayCanvas(for: video),
           canvas.width.isFinite, canvas.height.isFinite {
            pixel = canvas
        }
        guard !closed else { return }
        markers = MarkerStore.load(for: url).filter { $0.isFinite && $0 >= 0 && $0 <= duration }.sorted()
        if canEdit {
            draft = VideoDraft.load(for: url) ?? .empty
            if hasActiveSubtitles { refreshPreview() }
        }
        if canEdit, duration > 0 {
            let tracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
            var loadedAudio: [VideoAudioGain.Track] = []
            for track in tracks {
                let enabled = (try? await track.load(.isEnabled)) ?? true
                loadedAudio.append(.init(assetTrack: track, enabled: enabled))
            }
            guard !closed else { return }
            audioTracks = loadedAudio
            updateAudioGain()
            updateAudioMix()
        }
        ready = true
        guard canEdit, duration > 0 else { return }
        speechLoading = true
        defer { speechLoading = false }
        speechSources = (try? await Transcriber.videoSources(for: url)) ?? []
    }

    func clampTime(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(max(0, value), duration)
    }

    func seek(_ value: Double) {
        stopReplay()
        seekPaused(value)
    }

    private func seekPaused(_ value: Double, completion: ((Bool) -> Void)? = nil) {
        guard let player, !closed, duration > 0 else { return }
        player.pause()
        playing = false
        time = clampTime(value)
        seekGeneration += 1
        let generation = seekGeneration
        isSeeking = true
        player.seek(to: CMTime(seconds: time, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            DispatchQueue.main.async {
                guard let self, !self.closed, self.seekGeneration == generation else { return }
                self.isSeeking = false
                completion?(finished)
            }
        }
    }

    func replay(_ line: VideoSubtitle, sourceID: String) {
        let shouldStop = replayingLine == line.id
        stopReplay()
        guard let player, !closed else { return }
        player.pause()
        playing = false
        guard !shouldStop else { return }
        let start = clampTime(line.start), end = clampTime(line.start + line.duration)
        guard end > start else { return }
        let token = UUID()
        replayID = token
        replayingLine = line.id
        seekPaused(start) { [weak self, weak player] finished in
            guard let self, let player, self.replayID == token else { return }
            guard finished else { self.stopReplay(); return }
            // AVPlayerItem 原生的停止边界比周期观察器更适合短句。
            let endTime = CMTime(seconds: end, preferredTimescale: 600)
            self.replayEnd = end
            self.applyReplayMix(sourceID)
            player.currentItem?.forwardPlaybackEndTime = endTime
            self.replayObservation = player.addBoundaryTimeObserver(forTimes: [NSValue(time: endTime)], queue: .main) { [weak self] in
                guard let self, self.replayID == token else { return }
                self.seek(end)
            }
            player.play()
            self.playing = true
        }
    }

    private func stopReplay() {
        guard replayID != nil else { return }
        replayID = nil
        replayEnd = nil
        replayingLine = nil
        if let observer = replayObservation { player?.removeTimeObserver(observer) }
        replayObservation = nil
        player?.currentItem?.forwardPlaybackEndTime = .invalid
        if replayTrackIDs != nil {
            replayTrackIDs = nil
            updateAudioMix()
        }
    }

    private func applyReplayMix(_ sourceID: String) {
        guard audioTracks.count > 1,
              let source = speechSources.first(where: { $0.id == sourceID }) ?? speechSources.first,
              !source.trackIDs.isEmpty else { return }
        replayTrackIDs = Set(source.trackIDs)
        updateAudioMix()
    }

    private func updateAudioMix() {
        guard let item = player?.currentItem, !audioTracks.isEmpty else { return }
        do {
            item.audioMix = try VideoAudioGain.mix(tracks: audioTracks, gain: liveAudioGain, selected: replayTrackIDs)
            audioPreviewError = nil
        } catch {
            item.audioMix = nil
            audioPreviewError = "无法预览声音放大：\(error.localizedDescription)"
        }
    }

    private func updateAudioGain() { liveAudioGain.set(audioGainDB) }

    func setAudioGain(_ value: Double) {
        guard hasAudioGainControl, ready, busy == nil else { return }
        let value = VideoAudioGain.normalized(value)
        if pendingAudioGainDB != nil {
            pendingAudioGainDB = value
            updateAudioGain()
        } else {
            commitAudioGain(value)
        }
    }

    func setAudioGainEditing(_ editing: Bool) {
        if editing {
            guard hasAudioGainControl, ready, busy == nil, pendingAudioGainDB == nil else { return }
            pendingAudioGainDB = draft.effectiveAudioGainDB
        } else if let value = pendingAudioGainDB {
            pendingAudioGainDB = nil
            commitAudioGain(value)
        }
    }

    private func commitAudioGain(_ value: Double) {
        guard value != draft.effectiveAudioGainDB else { updateAudioGain(); return }
        edit(refreshVideo: false) { $0.audioGainDB = value == 0 ? nil : value }
    }

    func pause() {
        stopReplay()
        player?.pause()
        playing = false
    }

    func togglePlay() {
        guard let player, !closed, duration > 0 else { return }
        if replayingLine != nil || playing || player.timeControlStatus != .paused {
            stopReplay()
            player.pause()
            playing = false
        } else {
            if time >= duration - 0.03 { seek(0) }
            player.play()
            playing = true
        }
    }

    private func refreshPreview() {
        guard !closed, let item = player?.currentItem else { return }
        let snapshot = draft
        previewTask?.cancel()
        previewGeneration += 1
        let generation = previewGeneration
        previewError = nil
        if !hasActiveSubtitles {
            if item.videoComposition != nil {
                item.videoComposition = nil
                if !playing, replayID == nil { seek(time) }
            }
            return
        }
        previewTask = Task { @MainActor [weak self, weak item] in
            do {
                try await Task.sleep(for: .milliseconds(90))
                guard let item else { return }
                let composition = try await VideoComposition.make(asset: item.asset, draft: snapshot)
                guard let self, !Task.isCancelled, generation == self.previewGeneration else { return }
                item.videoComposition = composition
                if !self.playing, self.replayID == nil { self.seek(self.time) }
            } catch {
                guard let self, !Task.isCancelled, generation == self.previewGeneration else { return }
                self.previewError = "无法更新预览：\(error.localizedDescription)"
            }
        }
    }

    private func didEdit(coalesceText: UUID? = nil, refreshVideo: Bool = true) {
        editingText = coalesceText
        updateAudioGain()
        if refreshVideo { refreshPreview() }
        persistTask?.cancel()
        persistTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(240))
            guard !Task.isCancelled else { return }
            self?.persistDraft()
        }
    }

    func flushDraft() {
        setAudioGainEditing(false)
        persistTask?.cancel()
        finishTextEdit()
        persistDraft()
    }

    func close() {
        guard !closed else { return }
        closed = true
        cancelRecognition()
        cancelExport()
        pause()
        player?.currentItem?.cancelPendingSeeks()
        previewTask?.cancel()
        flushDraft()
    }

    private func persistDraft() {
        guard canEdit, ready, !undoHistory.isEmpty || !redoHistory.isEmpty else { return }
        do {
            try draft.save(for: url)
            if draftError != nil { draftError = nil }
        } catch {
            draftError = "无法保留编辑草稿：\(error.localizedDescription)"
        }
    }

    private func edit(coalesceText: UUID? = nil, refreshVideo: Bool = true, _ transform: (inout VideoDraft) -> Void) {
        var next = draft
        transform(&next)
        guard next != draft else { return }
        if coalesceText == nil || coalesceText != editingText {
            undoHistory.append(draft)
            if undoHistory.count > 80 { undoHistory.removeFirst() }
        }
        redoHistory.removeAll()
        draft = next
        didEdit(coalesceText: coalesceText, refreshVideo: refreshVideo)
    }

    func finishTextEdit() { editingText = nil }

    func undo() {
        guard busy == nil else { return }
        setAudioGainEditing(false)
        guard let previous = undoHistory.popLast() else { return }
        redoHistory.append(draft)
        draft = previous
        didEdit()
    }

    func redo() {
        guard busy == nil else { return }
        setAudioGainEditing(false)
        guard let next = redoHistory.popLast() else { return }
        undoHistory.append(draft)
        draft = next
        didEdit()
    }

    func setIncludeSubtitles(_ isOn: Bool) {
        guard includeSubtitles != isOn else { return }
        edit { $0.includeSubtitles = isOn }
    }

    func setSubtitleStyle(_ style: SubtitleStyle) {
        guard style != draft.effectiveSubtitleStyle else { return }
        edit { $0.subtitleStyle = style }
    }

    private var minSpan: Double { min(0.1, duration) }
    private func clampStart(_ start: Double) -> Double { min(clampTime(start), max(0, duration - minSpan)) }
    private func clampLength(_ span: Double, from start: Double) -> Double {
        min(duration - start, max(minSpan, span.isFinite ? span : minSpan))
    }

    func addSubtitle() -> UUID {
        let start = clampStart(time)
        let subtitle = VideoSubtitle(start: start, duration: clampLength(3, from: start), text: "")
        edit { $0.subtitles.append(subtitle) }
        showSubtitle(subtitle)
        return subtitle.id
    }

    func updateSubtitle(_ id: UUID, show: Bool = true, _ transform: (inout VideoSubtitle) -> Void) {
        edit { next in
            guard let i = next.subtitles.firstIndex(where: { $0.id == id }) else { return }
            transform(&next.subtitles[i])
            let start = clampStart(next.subtitles[i].start)
            next.subtitles[i].start = start
            next.subtitles[i].duration = clampLength(next.subtitles[i].duration, from: start)
        }
        if show, let subtitle = draft.subtitles.first(where: { $0.id == id }) { showSubtitle(subtitle) }
    }

    func updateText(_ id: UUID, text: String) {
        edit(coalesceText: id) { next in
            guard let i = next.subtitles.firstIndex(where: { $0.id == id }) else { return }
            next.subtitles[i].text = text
        }
    }

    private let subtitlePages = SubtitlePageCache()

    var subtitleCanvas: CGSize { subtitleRenderSize ?? pixel }
    private var subtitleRenderSize: CGSize? { player?.currentItem?.videoComposition?.renderSize }

    func subtitlePage(_ subtitle: VideoSubtitle) -> String? {
        guard let layout = SubtitleLayout(canvas: subtitleCanvas) else { return nil }
        let pages = subtitlePages.pages(subtitle.text, layout: layout)
        return SubtitlePageCache.pageIndex(count: pages.count, subtitle: subtitle, at: time).map { pages[$0] }
    }

    func showSubtitle(_ subtitle: VideoSubtitle) {
        let layout = SubtitleLayout(canvas: subtitleCanvas)
        let pages = layout.map { subtitlePages.pages(subtitle.text, layout: $0).count } ?? 1
        let target = SubtitlePageCache.editingTime(for: subtitle, current: time, pageCount: pages)
        if target == time { pause() } else { seek(target) }
    }
    func removeSubtitle(_ id: UUID) { edit { $0.subtitles.removeAll { $0.id == id } } }

    func setSubtitlePosition(_ position: SubtitlePosition, lineID: UUID? = nil) {
        edit { next in
            if let lineID {
                guard let index = next.subtitles.firstIndex(where: { $0.id == lineID }) else { return }
                next.subtitles[index].positionOverride = position
            } else {
                next.subtitlePosition = position
            }
        }
    }

    func resetSubtitlePosition(_ id: UUID) {
        edit { next in
            guard let index = next.subtitles.firstIndex(where: { $0.id == id }) else { return }
            next.subtitles[index].positionOverride = nil
        }
    }

    func replaceText(_ query: String, with replacement: String, in lineID: UUID? = nil) {
        guard !query.isEmpty, query != replacement, busy == nil else { return }
        var count = 0
        edit { next in
            for index in next.subtitles.indices where lineID == nil || next.subtitles[index].id == lineID {
                let text = next.subtitles[index].text
                let updated = text.replacingOccurrences(of: query, with: replacement, options: .caseInsensitive)
                if text != updated { next.subtitles[index].text = updated; count += 1 }
            }
        }
        message = count > 0 ? "已替换 \(count) 句文字。" : "没有可替换的文字。"
    }

    private var transcript: [TranscriptLine] {
        orderedLines.compactMap { line in
            guard !line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return TranscriptLine(time: line.start, text: line.text, duration: line.duration)
        }
    }

    var hasText: Bool {
        draft.subtitles.contains { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    func copyTranscript(srt: Bool = false) {
        guard hasText else { return }
        let text = srt ? TranscriptExport.srt(transcript, duration: duration) : TranscriptExport.plainText(transcript)
        NSPasteboard.general.clearContents()
        let copied = NSPasteboard.general.setString(text, forType: .string)
        message = copied ? (srt ? "已复制 SRT 字幕。" : "已复制全文。") : "无法写入剪贴板。"
    }

    func saveTranscript(srt: Bool, onSaved: @escaping (URL) -> Void) {
        guard hasText, !closed else { return }
        let text = srt ? TranscriptExport.srt(transcript, duration: duration) : TranscriptExport.plainText(transcript)
        TranscriptExport.save(text, source: url, ext: srt ? "srt" : "txt") { [weak self] result in
            switch result {
            case .success(let url):
                self?.message = "已导出：\(url.lastPathComponent)"
                onSaved(url)
            case .failure(let error):
                self?.message = "导出失败：\(error.localizedDescription)"
            }
        }
    }

    func recognize(sourceID: String, replacing: Bool, select: @escaping (UUID) -> Void) {
        guard !closed, busy == nil, replacing || draft.subtitles.isEmpty,
              let source = speechSources.first(where: { $0.id == sourceID }) ?? speechSources.first else { return }
        let token = startOperation("正在生成文字稿…")
        let url = self.url
        recognitionTask = Task { @MainActor [weak self] in
            let outcome = await Transcriber.transcribeVideo(url, source: source, force: replacing)
            guard let self, !Task.isCancelled, self.operationID == token, !self.closed else { return }
            self.recognitionTask = nil
            self.finishRecognition(outcome, token: token, select: select)
        }
    }

    private func finishRecognition(_ outcome: Transcriber.VideoOutcome, token: UUID, select: (UUID) -> Void) {
        switch outcome {
        case .unavailable(let reason):
            finishOperation(token, message: reason + "。")
        case .lines(let lines, let missedRanges):
            let subtitles = lines.compactMap { line -> VideoSubtitle? in
                guard let recognizedSpan = line.duration, recognizedSpan.isFinite, recognizedSpan > 0,
                      line.time.isFinite, line.time >= 0, line.time < duration,
                      !line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                return VideoSubtitle(start: line.time, duration: min(recognizedSpan, duration - line.time), text: line.text)
            }
            guard let first = subtitles.first else {
                finishOperation(token, message: "没有识别到语音。仍可手动添加一句。")
                return
            }
            if replayingLine != nil { pause() }
            // 成功前不动旧句表；替换作为一次操作可整体撤销，不改变现有字幕开关和全局位置。
            edit { $0.subtitles = subtitles }
            let warning = missedRanges.isEmpty ? "" : "有 \(missedRanges.count) 段声音未识别，请对照原片校对。"
            finishOperation(token, message: "已生成 \(subtitles.count) 句文字。" + warning)
            select(first.id)
        }
    }

    func cancelRecognition() {
        guard let task = recognitionTask, let token = operationID else { return }
        recognitionTask = nil
        task.cancel()
        finishOperation(token, message: "已取消识别，原有文字未改动。")
    }

    private func startOperation(_ title: String, determinate: Bool = false) -> UUID {
        setAudioGainEditing(false)
        let token = UUID()
        operationID = token
        busy = title
        progress = determinate ? 0 : nil
        message = nil
        return token
    }

    private func updateOperation(_ token: UUID, progress p: Double) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.operationID == token, p.isFinite else { return }
            self.progress = max(self.progress ?? 0, min(1, p))
        }
    }

    private func finishOperation(_ token: UUID, message: String) {
        guard operationID == token else { return }
        operationID = nil
        busy = nil
        progress = nil
        self.message = message
    }

    @MainActor func export(to output: URL, format: MediaExportFormat, compressed: Bool, replaceExisting: Bool,
                           onSaved: @escaping (URL, MediaExportFormat, Bool) -> Void) {
        guard !closed, canExport, busy == nil else { return }
        flushDraft()
        let snapshot = draft, source = url
        let token = startOperation("正在导出 \(format.title)…", determinate: true)
        exportTask = Task { @MainActor [weak self] in
            do {
                try await MediaTools.export(source: source, to: output, draft: snapshot, format: format,
                                            compressed: compressed, replaceExisting: replaceExisting,
                                            progress: { [weak self] p in self?.updateOperation(token, progress: p) })
                // 提交成功才写历史；取消在提交前生效。
                onSaved(output, format, compressed)
                self?.savedURL = output
                self?.finishOperation(token, message: "已导出：\(output.lastPathComponent)（\(Fmt.size(Fmt.fileSize(output)))）")
            } catch is CancellationError {
                self?.finishOperation(token, message: "已取消导出，原片未改动。")
            } catch {
                self?.finishOperation(token, message: "导出失败，原片仍在：\(error.localizedDescription)")
            }
            self?.exportTask = nil
        }
    }

    func cancelExport() { exportTask?.cancel() }
}

struct VideoCardView: View {
    @ObservedObject var m: VideoCardModel
    var onExport: (MediaExportFormat, Bool) -> Void
    var onTextSaved: (URL) -> Void = { _ in }

    @State private var selectedSubtitle: UUID?
    @State private var showsExport = false
    @State private var format: MediaExportFormat = .mp4
    @State private var compressed = false
    @GestureState private var subtitleTranslation: CGSize = .zero
    @State private var speechSourceID = ""
    @State private var search = ""
    @State private var replacement = ""
    @State private var replacingText = false
    @State private var confirmsRecognition = false
    @State private var editingGlobalPosition = false
    @FocusState private var searchFocus: Bool
    @FocusState private var textFocus: UUID?

    private let markerInk = DS.dyn(0x945000, 0xFFBB66)
    private var canMakeChanges: Bool { m.ready && m.canEdit && m.duration > 0 && m.busy == nil }
    private var subtitle: VideoSubtitle? { m.draft.subtitles.first { $0.id == selectedSubtitle } }

    var body: some View {
        GeometryReader { geo in
            VStack(alignment: .leading, spacing: 10) {
                if m.canEdit { toolBar }
                if m.canEdit, geo.size.width >= 770 {
                    HStack(alignment: .top, spacing: 12) {
                        previewPane
                            .frame(width: (geo.size.width - 40) * 0.55, alignment: .topLeading)
                        Divider()
                        subtitleEditor.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    }
                } else if m.canEdit {
                    VStack(spacing: 8) {
                        previewPane.frame(height: max(140, (geo.size.height - 130) * 0.46))
                        Divider()
                        subtitleEditor.frame(maxHeight: .infinity, alignment: .topLeading)
                    }
                } else {
                    previewPane
                }
                footer
            }
            .padding(14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .background(DS.content)
        .background(ResultKeyHandler(action: handleKey))
        .onChange(of: textFocus) { _, _ in m.finishTextEdit() }
        .onChange(of: m.draft) { _, next in validateSelection(in: next) }
        .alert("重新识别文字稿？", isPresented: $confirmsRecognition) {
            Button("取消", role: .cancel) {}
            Button("重新识别", role: .destructive) { recognize(replacing: true) }
        } message: {
            Text("识别成功后会替换现有句子和单句位置，手动修改也会被替换。取消或识别失败时保留原稿。")
        }
    }

    private var previewPane: some View {
        VStack(alignment: .leading, spacing: 8) {
            previewColumn
            if m.canEdit { subtitlePositionBar }
            if m.isGIF {
                Text("GIF 不包含音频。")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
        .frame(maxHeight: .infinity, alignment: .topLeading)
    }

    private var previewColumn: some View {
        VStack(alignment: .leading, spacing: 8) {
            preview
            if m.player != nil {
                playback
                if m.hasAudioGainControl { audioGainControls }
                if let subtitle {
                    Button {
                        textFocus = nil
                        editingGlobalPosition = false
                        m.replay(subtitle, sourceID: speechSourceID)
                    } label: {
                        let replaying = m.replayingLine == subtitle.id
                        Label(replaying ? "停止回听" : "回听当前句", systemImage: replaying ? "stop.fill" : "play.fill")
                            .font(.system(size: 11))
                    }.buttonStyle(.borderless)
                }
                if !m.markers.isEmpty { markerMenu }
            }
        }
    }

    private func validateSelection(in draft: VideoDraft) {
        if let id = selectedSubtitle, !draft.subtitles.contains(where: { $0.id == id }) { selectedSubtitle = nil }
    }

    private var preview: some View {
        GeometryReader { geo in
            let video = fitted(in: geo.size)
            ZStack(alignment: .topLeading) {
                Color.black
                if let player = m.player {
                    ResultPlayerLayer(player: player)
                    if canMakeChanges, m.includeSubtitles, !m.playing,
                              video.width > 0, video.height > 0 {
                        if editingGlobalPosition {
                            globalPositionPicker(video: video)
                        } else if let subtitle, displaysDragHandle(for: subtitle) {
                            subtitleHandle(subtitle, video: video)
                        }
                    }
                } else {
                    ResultGIFImage(url: m.url)
                }
            }
            .coordinateSpace(name: "resultPreview")
        }
        .frame(minHeight: 60, maxHeight: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .accessibilityLabel("视频预览")
    }

    private func fitted(in container: CGSize) -> CGRect {
        let size = m.presentationSize.width > 0 && m.presentationSize.height > 0 ? m.presentationSize : m.pixel
        guard container.width > 0, container.height > 0, size.width > 0, size.height > 0 else { return .zero }
        let scale = min(container.width / size.width, container.height / size.height)
        let width = size.width * scale, height = size.height * scale
        return CGRect(x: (container.width - width) / 2, y: (container.height - height) / 2, width: width, height: height)
    }

    private func displaysDragHandle(for line: VideoSubtitle) -> Bool {
        guard m.subtitleCanvas.width > 0, m.subtitleCanvas.height > 0,
              m.time >= line.start, m.time < line.start + line.duration else { return false }
        let active = VideoComposition.activeSubtitles(in: m.draft)
        return VideoComposition.activeSubtitleIndex(in: active, at: m.time).map { active[$0].id == line.id } ?? true
    }

    private func subtitleHandle(_ subtitle: VideoSubtitle, video: CGRect) -> some View {
        let canvas = m.subtitleCanvas
        let position = m.draft.position(for: subtitle)
        let page = m.subtitlePage(subtitle)
        let layout = page.flatMap { VideoComposition.subtitleRect($0, at: position, canvas: canvas) }
        let scaleX = video.width / canvas.width, scaleY = video.height / canvas.height
        let center = CGPoint(x: video.minX + (layout.map { $0.midX * scaleX } ?? position.x * video.width),
                             y: video.minY + (layout.map { $0.midY * scaleY } ?? position.y * video.height))
        let box = CGSize(width: min(video.width, layout.map { $0.width * scaleX } ?? 28),
                         height: min(video.height, layout.map { $0.height * scaleY } ?? 24))
        let x = min(max(center.x + subtitleTranslation.width, video.minX + box.width / 2), video.maxX - box.width / 2)
        let y = min(max(center.y + subtitleTranslation.height, video.minY + box.height / 2), video.maxY - box.height / 2)
        return RoundedRectangle(cornerRadius: 4)
            .strokeBorder(.white.opacity(0.9), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
            .background(subtitleTranslation == .zero ? .clear : .black.opacity(0.35), in: RoundedRectangle(cornerRadius: 4))
            .overlay {
                if layout == nil || subtitleTranslation != .zero {
                    Image(systemName: "arrow.up.and.down.and.arrow.left.and.right")
                        .font(.system(size: 10, weight: .semibold)).foregroundStyle(.white)
                }
            }
            .frame(width: box.width, height: box.height)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .named("resultPreview"))
                .updating($subtitleTranslation) { value, state, _ in state = value.translation }
                .onEnded { value in
                    let point = normalized(CGPoint(x: center.x + value.translation.width, y: center.y + value.translation.height), in: video)
                    m.setSubtitlePosition(SubtitlePosition(x: point.x, y: point.y), lineID: subtitle.id)
                })
            .help("拖动只改变当前句的字幕位置")
            .accessibilityLabel("拖动当前句的字幕位置")
            .position(x: x, y: y)
    }

    private func normalized(_ point: CGPoint, in rect: CGRect) -> CGPoint {
        CGPoint(x: min(1, max(0, (point.x - rect.minX) / rect.width)),
                y: min(1, max(0, (point.y - rect.minY) / rect.height)))
    }

    private var playback: some View {
        HStack(spacing: 9) {
            Button(action: togglePlay) {
                Image(systemName: m.playing ? "pause.fill" : "play.fill").frame(width: 19)
            }
            .buttonStyle(.bordered).controlSize(.small).disabled(m.duration <= 0)
            .help(m.playing ? "暂停预览（空格）" : "播放预览（空格）")
            VStack(spacing: 0) {
                Slider(value: Binding(get: { m.time }, set: seek), in: 0...max(0.001, m.duration))
                    .labelsHidden().disabled(m.duration <= 0).accessibilityLabel("播放进度")
                if !m.markers.isEmpty {
                    GeometryReader { geo in
                        let span = max(0, geo.size.width - 14)
                        ForEach(m.markers.indices, id: \.self) { index in
                            let time = m.markers[index]
                            Button { seek(time) } label: {
                                Diamond().fill(markerInk).frame(width: 6, height: 6).frame(width: 12, height: 12).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .position(x: 7 + span * time / max(0.001, m.duration), y: 5)
                            .help("跳到打点 \(index + 1)：\(resultTime(time))")
                        }
                    }.frame(height: 10)
                }
            }
            Text("\(resultTime(m.time)) / \(resultTime(m.duration))")
                .font(.system(size: 11, weight: .medium).monospacedDigit()).foregroundStyle(.secondary)
                .fixedSize()
        }
    }

    private var audioGainControls: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Label("声音放大", systemImage: "speaker.wave.2")
                    .fixedSize()
                Slider(value: Binding(get: { m.audioGainDB }, set: { m.setAudioGain($0) }),
                       in: VideoAudioGain.range, step: 1, onEditingChanged: { m.setAudioGainEditing($0) })
                    .labelsHidden().controlSize(.small).accessibilityLabel("声音放大")
                Text(m.audioGainDB == 0 ? "0 dB" : "+\(m.audioGainDB.formatted(.number.precision(.fractionLength(0...1)))) dB")
                    .monospacedDigit().foregroundStyle(.secondary).fixedSize()
                Button("重置") { m.setAudioGain(0) }
                    .buttonStyle(.borderless).disabled(m.audioGainDB == 0)
                    .help("恢复原音量")
            }
            .font(.system(size: 11))
            .disabled(m.busy != nil)
            .help("即时预览；仅导出新视频时应用，不改原片")
            if let error = m.audioPreviewError {
                Text(error).font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
    }

    private var markerMenu: some View {
        Menu {
            ForEach(m.markers.indices, id: \.self) { i in
                Button("第 \(i + 1) 个打点 · \(resultTime(m.markers[i]))") { seek(m.markers[i]) }
            }
        } label: {
            Label("\(m.markers.count) 个录制打点", systemImage: "flag.fill").font(.system(size: 11, weight: .medium)).foregroundStyle(markerInk)
        }
        .menuStyle(.borderlessButton).fixedSize()
    }

    private var toolBar: some View {
        HStack(spacing: 4) {
            Label("文字稿与字幕", systemImage: "text.bubble")
                .font(.system(size: 12, weight: .semibold)).foregroundStyle(DS.text)
            Spacer()
            Button { undo() } label: { Image(systemName: "arrow.uturn.backward") }
                .help("撤销（⌘Z）").disabled(m.undoHistory.isEmpty || m.busy != nil)
            Button { redo() } label: { Image(systemName: "arrow.uturn.forward") }
                .help("重做（⇧⌘Z）").disabled(m.redoHistory.isEmpty || m.busy != nil)
        }
        .buttonStyle(.borderless).controlSize(.small)
        .padding(.horizontal, 9).padding(.vertical, 4)
        .background(DS.field, in: RoundedRectangle(cornerRadius: 8))
    }

    private var subtitlePositionBar: some View {
        let position = m.draft.globalSubtitlePosition
        return HStack(spacing: 6) {
            Text("字幕位置（全部）").fixedSize()
            Spacer(minLength: 0)
            Button(position == .top ? "上方 ✓" : "上方") { setGlobalSubtitlePosition(.top) }
            Button(position == .bottom ? "下方 ✓" : "下方") { setGlobalSubtitlePosition(.bottom) }
            Button(editingGlobalPosition ? "取消" : position != .top && position != .bottom ? "自定义 ✓" : "自定义") {
                if editingGlobalPosition {
                    editingGlobalPosition = false
                } else {
                    textFocus = nil
                    previewSubtitlePosition()
                    editingGlobalPosition = true
                }
            }
        }
        .font(.system(size: 11)).controlSize(.small)
        .padding(7).background(DS.field, in: RoundedRectangle(cornerRadius: 7))
        .disabled(!canMakeChanges || !m.includeSubtitles)
        .help("使用全局位置的字幕会一起移动，单句覆盖不受影响")
    }

    private func globalPositionPicker(video: CGRect) -> some View {
        Rectangle().fill(.white.opacity(0.06))
            .overlay { Rectangle().strokeBorder(.white.opacity(0.75), style: StrokeStyle(lineWidth: 1, dash: [4, 4])) }
            .overlay(alignment: .top) {
                Label("点选全局字幕位置 · Esc 取消", systemImage: "plus.viewfinder")
                    .font(.system(size: 11, weight: .medium)).foregroundStyle(.white)
                    .padding(.horizontal, 8).padding(.vertical, 4).background(.black.opacity(0.8), in: Capsule()).padding(8)
                    .allowsHitTesting(false)
            }
            .frame(width: video.width, height: video.height)
            .contentShape(Rectangle())
            .onTapGesture { location in
                let point = normalized(location, in: CGRect(origin: .zero, size: video.size))
                setGlobalSubtitlePosition(SubtitlePosition(x: point.x, y: point.y))
            }
            .position(x: video.midX, y: video.midY)
    }

    private func setGlobalSubtitlePosition(_ position: SubtitlePosition) {
        editingGlobalPosition = false
        m.setSubtitlePosition(position)
        previewSubtitlePosition()
    }

    private func previewSubtitlePosition() {
        if let current = subtitle, current.positionOverride == nil, !current.text.isEmpty {
            m.showSubtitle(current)
        } else if let first = m.orderedLines.first(where: { $0.positionOverride == nil && !$0.text.isEmpty }) {
            chooseLine(first)
        } else {
            m.pause()
        }
    }

    private var subtitleEditor: some View {
        VStack(alignment: .leading, spacing: 6) {
            recognitionBar
            if !m.draft.subtitles.isEmpty {
                searchBar
                if replacingText { replaceBar }
            }
            transcriptList
            if let subtitle { lineControls(subtitle).disabled(!canMakeChanges) }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(m.includeSubtitles ? "预览和导出均带字幕" : "不把字幕写入画面")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    Toggle("将文字作为字幕", isOn: Binding(get: { m.includeSubtitles }, set: setIncludeSubtitles))
                        .toggleStyle(.switch).controlSize(.mini).disabled(!canMakeChanges)
                }
                subtitleStylePicker
            }
            .padding(7).background(DS.field, in: RoundedRectangle(cornerRadius: 7))
        }
        .font(.system(size: 12)).controlSize(.small)
    }

    private var subtitleStylePicker: some View {
        let selected = m.draft.effectiveSubtitleStyle
        return HStack(spacing: 4) {
            Text("样式").font(.system(size: 11)).foregroundStyle(.secondary).fixedSize()
                .accessibilityHidden(true)
            ForEach(SubtitleStyle.allCases) { style in
                Button {
                    textFocus = nil
                    m.setSubtitleStyle(style)
                } label: {
                    ZStack {
                        RoundedRectangle(cornerRadius: 4).fill(Color(white: 0.27))
                        if let image = SubtitleStyleSamples.images[style] {
                            Image(decorative: image, scale: 3)
                                .resizable().scaledToFit().padding(2)
                        }
                        RoundedRectangle(cornerRadius: 4)
                            .strokeBorder(style == selected ? DS.blue : .white.opacity(0.18),
                                          lineWidth: style == selected ? 2 : 1)
                    }
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(style.title)
                .accessibilityLabel(style.title)
                .accessibilityAddTraits(style == selected ? .isSelected : [])
            }
            Spacer(minLength: 0)
        }
        .disabled(!canMakeChanges)
    }

    private enum SubtitleStyleSamples {
        static let images: [SubtitleStyle: CGImage] = {
            guard let layout = SubtitleLayout(canvas: CGSize(width: 800, height: 740)) else { return [:] }
            return Dictionary(uniqueKeysWithValues: SubtitleStyle.allCases.compactMap { style in
                layout.image("字", style: style).map { (style, $0) }
            })
        }()
    }

    private var recognitionBar: some View {
        HStack(spacing: 6) {
            if m.recognizing {
                Button("取消识别") { m.cancelRecognition() }
            } else {
                Button(m.draft.subtitles.isEmpty ? "生成文字稿" : "重新识别") {
                    textFocus = nil
                    searchFocus = false
                    if m.draft.subtitles.isEmpty { recognize(replacing: false) }
                    else { confirmsRecognition = true }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canMakeChanges || m.speechLoading || m.speechSources.isEmpty)
                .help("只在本机识别，不上传音频")
            }
            Spacer(minLength: 0)
            if !m.speechSources.isEmpty {
                Picker("音源", selection: Binding(get: { speechSourceID.isEmpty ? (m.speechSources.first?.id ?? "") : speechSourceID },
                                                   set: { speechSourceID = $0 })) {
                    ForEach(m.speechSources) { Text($0.title).tag($0.id) }
                }
                .labelsHidden().frame(width: 116).disabled(m.busy != nil)
                .accessibilityLabel("识别音源")
            } else if m.ready {
                Text(m.speechLoading ? "正在读取音轨…" : "无可识别音轨")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
    }

    private var searchBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("搜索文字", text: $search).textFieldStyle(.plain).focused($searchFocus)
                .onSubmit { if let first = filteredLines.first { chooseLine(first) } }
            if !search.isEmpty {
                Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.borderless).help("清空搜索")
            }
            Button(replacingText ? "收起替换" : "查找并替换") {
                replacingText.toggle()
                if replacingText && search.isEmpty { searchFocus = true }
            }.buttonStyle(.borderless).disabled(!canMakeChanges)
            Button { addSubtitle() } label: { Label("添加一句", systemImage: "plus") }
                .buttonStyle(.borderless).disabled(!canMakeChanges)
        }
        .padding(7).background(DS.field, in: RoundedRectangle(cornerRadius: 7))
    }

    private var filteredLines: [VideoSubtitle] {
        let lines = m.orderedLines
        return search.isEmpty ? lines : lines.filter { $0.text.range(of: search, options: .caseInsensitive) != nil }
    }

    private var replaceBar: some View {
        HStack(spacing: 6) {
            TextField("替换为（留空即删除）", text: $replacement).textFieldStyle(.roundedBorder)
            Button("替换本句") {
                if let subtitle { m.replaceText(search, with: replacement, in: subtitle.id) }
            }.disabled(subtitle == nil || !filteredLines.contains { $0.id == selectedSubtitle })
            Button("全部替换") { m.replaceText(search, with: replacement) }
                .disabled(filteredLines.isEmpty)
        }
        .disabled(!canMakeChanges || search.isEmpty)
    }

    private var transcriptList: some View {
        let lines = filteredLines
        return Group {
            if m.draft.subtitles.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(m.recognizing ? "正在本机识别，可以继续预览视频。" : "生成文字稿后可逐句校对，也可手动添加。")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                    Button { addSubtitle() } label: { Label("添加一句", systemImage: "plus") }.disabled(!canMakeChanges)
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                    .background(DS.field, in: RoundedRectangle(cornerRadius: 7))
            } else if lines.isEmpty {
                Text("没有匹配的句子")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(DS.field, in: RoundedRectangle(cornerRadius: 7))
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 4) {
                            ForEach(lines) { line in transcriptRow(line).id(line.id) }
                        }
                    }
                    .onChange(of: selectedSubtitle) { _, id in
                        if let id { proxy.scrollTo(id) }
                    }
                }
            }
        }
        .frame(minHeight: 36, maxHeight: .infinity)
    }

    private func transcriptRow(_ line: VideoSubtitle) -> some View {
        let selected = line.id == selectedSubtitle
        return HStack(spacing: 6) {
            Button { chooseLine(line) } label: {
                Text(resultTime(line.start)).monospacedDigit().frame(minWidth: 42, alignment: .leading)
            }.buttonStyle(.plain).help("定位到 \(resultTime(line.start))")
            if selected && canMakeChanges {
                TextField("输入本句文字", text: Binding(get: {
                    m.draft.subtitles.first { $0.id == line.id }?.text ?? ""
                }, set: { m.updateText(line.id, text: $0) }), axis: .vertical)
                .lineLimit(1...3).textFieldStyle(.plain).focused($textFocus, equals: line.id)
                .accessibilityLabel("编辑当前句文字")
            } else {
                Button { chooseLine(line) } label: {
                    Text(line.text.isEmpty ? "未填写" : line.text).lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
            if selected {
                let replaying = m.replayingLine == line.id
                Button(replaying ? "停止" : "回听") {
                    textFocus = nil
                    editingGlobalPosition = false
                    m.replay(line, sourceID: speechSourceID)
                }.help("只播放所选音源的这一句").fixedSize()
            }
        }
        .padding(.horizontal, 7).padding(.vertical, 5).frame(minHeight: 30)
        .background(selected ? DS.blue.opacity(0.12) : DS.field, in: RoundedRectangle(cornerRadius: 7))
        .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(selected ? DS.blue.opacity(0.28) : .clear).allowsHitTesting(false) }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func lineControls(_ line: VideoSubtitle) -> some View {
        HStack(spacing: 6) {
            ResultNumberField(title: "开始（秒）", value: line.start) { value in m.updateSubtitle(line.id) { $0.start = value } }
            ResultNumberField(title: "持续（秒）", value: line.duration) { value in m.updateSubtitle(line.id) { $0.duration = value } }
            Spacer(minLength: 0)
            if m.includeSubtitles {
                Menu(line.positionOverride == nil ? "位置：随全局" : "位置：单句") {
                    Button("定位后拖动本句") { chooseLine(line, inside: true) }
                    Button("使用全局位置") { m.resetSubtitlePosition(line.id); chooseLine(line, inside: true) }
                        .disabled(line.positionOverride == nil)
                }
                .fixedSize().help("定位后可在预览中拖动本句字幕")
            }
            Button {
                textFocus = nil
                m.removeSubtitle(line.id)
            } label: { Image(systemName: "trash") }.help("删除这句文字")
        }.id(line.id)
    }

    private func chooseLine(_ line: VideoSubtitle, inside: Bool = false) {
        textFocus = nil
        searchFocus = false
        editingGlobalPosition = false
        selectedSubtitle = line.id
        if inside || m.includeSubtitles { m.showSubtitle(line) } else { m.seek(line.start) }
    }

    private func recognize(replacing: Bool) {
        editingGlobalPosition = false
        m.recognize(sourceID: speechSourceID, replacing: replacing) { id in
            search = ""
            selectedSubtitle = id
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let busy = m.busy {
                HStack(spacing: 6) {
                    if let progress = m.progress { ProgressView(value: progress).frame(width: 62) }
                    else { ProgressView().controlSize(.small) }
                    Text(busy)
                    if let progress = m.progress { Text("\(Int(progress * 100))%").monospacedDigit() }
                }.font(.system(size: 11)).foregroundStyle(.secondary)
            }
            ForEach([m.message, m.previewError, m.draftError].compactMap { $0 }, id: \.self) {
                Text($0).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2).help($0)
            }
            HStack(spacing: 8) {
                Text("原片  \(Fmt.size(m.size))\(m.pixel.width > 0 ? "  \(Int(m.pixel.width))×\(Int(m.pixel.height))" : "")")
                    .font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if m.canEdit {
                    Text("更改自动保存为草稿").font(.system(size: 10)).foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 7) {
                Button { m.pause(); NSWorkspace.shared.open(m.url) } label: { Label(m.isGIF ? "打开 GIF" : "播放原片", systemImage: "play.rectangle") }
                Button { NSWorkspace.shared.activateFileViewerSelecting([m.url]) } label: { Label("在 Finder 中显示原片", systemImage: "folder") }.labelStyle(.iconOnly)
                    .help("在 Finder 中显示原片")
                if let output = m.savedURL {
                    Menu("最近导出") {
                        Button("打开导出文件") { m.pause(); NSWorkspace.shared.open(output) }
                        Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([output]) }
                    }.fixedSize()
                }
                Spacer(minLength: 0)
                if m.canEdit {
                    Menu("文字 / 字幕") {
                        Button("复制全文") { m.copyTranscript() }
                        Button("保存 TXT 纯文字…") { m.saveTranscript(srt: false, onSaved: onTextSaved) }
                        Button("保存 SRT 字幕…") { m.saveTranscript(srt: true, onSaved: onTextSaved) }
                        Divider()
                        Button("复制 SRT 字幕") { m.copyTranscript(srt: true) }
                    }.fixedSize().disabled(!m.hasText)
                }
                if m.exporting {
                    Button("取消导出") { m.cancelExport() }
                } else {
                    Button("导出…", action: openExport)
                        .buttonStyle(.borderedProminent).disabled(!m.canExport || m.busy != nil)
                        .help("导出视频或 GIF（⌘S）；不会覆盖原片")
                        .popover(isPresented: $showsExport, arrowEdge: .bottom) { exportOptions }
                }
            }.controlSize(.small)
        }
    }

    private var exportOptions: some View {
        let isGIF = format == .gif
        let limit = Double(MediaTools.maximumGIFFrames) / MediaTools.gifFPS(compressed: compressed)
        let exceedsLimit = isGIF && m.duration > limit && !(m.isGIF && !compressed)
        return VStack(alignment: .leading, spacing: 10) {
            Text("导出格式").font(.system(size: 13, weight: .semibold))
            Picker("导出格式", selection: $format) {
                ForEach(m.isGIF ? [.gif] : MediaExportFormat.allCases) { format in
                    Text(format == .gif ? "无声 GIF" : "视频 \(format.title)").tag(format)
                }
            }
            .pickerStyle(.segmented).labelsHidden()
            .onChange(of: format) { _, _ in compressed = false }
            Toggle("压缩", isOn: $compressed)
            Text(isGIF
                 ? (compressed ? "压缩会降低动画尺寸和帧率。长片耗时较久，文件也可能较大。" : "GIF 没有声音；长片耗时较久，文件也可能较大。")
                 : (compressed ? "使用较低的视频码率，保留朝向和音轨。不保证文件一定变小。" : "同格式且没有字幕时原样复制，否则按标准画质导出。"))
                .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if exceedsLimit {
                Text("当前档位最多 \(Fmt.duration(limit))。\(m.isGIF ? "请取消压缩。" : "请改用视频导出或较短素材。")")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("取消") { showsExport = false }
                Button("选择保存位置…") {
                    showsExport = false
                    let selected = format, compress = compressed
                    // 先撤掉弹窗，再挂原生保存面板。
                    DispatchQueue.main.async { onExport(selected, compress) }
                }.buttonStyle(.borderedProminent).disabled(exceedsLimit)
            }
        }
        .padding(14)
        .frame(width: 304)
    }

    private func openExport() {
        if showsExport { return }
        format = m.isGIF ? .gif : (MediaExportFormat(rawValue: m.url.pathExtension.lowercased()) ?? .mp4)
        compressed = false
        showsExport = true
    }

    private func setIncludeSubtitles(_ isOn: Bool) {
        textFocus = nil
        editingGlobalPosition = false
        m.setIncludeSubtitles(isOn)
    }

    private func addSubtitle() {
        search = ""
        searchFocus = false
        editingGlobalPosition = false
        let id = m.addSubtitle()
        selectedSubtitle = id
        // 等行内输入框进入视图树后再请求焦点。
        DispatchQueue.main.async {
            if selectedSubtitle == id { textFocus = id }
        }
    }

    private func seek(_ time: Double) { editingGlobalPosition = false; m.seek(time) }
    private func togglePlay() { editingGlobalPosition = false; m.togglePlay() }
    private func undo() { editingGlobalPosition = false; m.undo() }
    private func redo() { editingGlobalPosition = false; m.redo() }

    private func handleKey(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        switch (event.charactersIgnoringModifiers?.lowercased(), flags) {
        case ("z", .command) where m.canEdit && m.busy == nil:
            undo(); return true
        case ("z", [.command, .shift]) where m.canEdit && m.busy == nil:
            redo(); return true
        case ("s", .command) where m.canExport && m.busy == nil:
            openExport(); return true
        case ("f", .command) where !m.draft.subtitles.isEmpty:
            searchFocus = true; return true
        case (" ", []) where m.player != nil && m.duration > 0:
            if !event.isARepeat { togglePlay() }; return true
        default:
            if event.keyCode == 53, flags.isEmpty {
                if editingGlobalPosition { editingGlobalPosition = false; return true }
            }
            return false
        }
    }
}

private struct ResultNumberField: View {
    let title: String
    let value: Double
    let onCommit: (Double) -> Void
    @State private var input = ""
    @FocusState private var editing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.system(size: 10)).foregroundStyle(.secondary)
            TextField(title, text: $input).labelsHidden().textFieldStyle(.roundedBorder)
                .font(.system(size: 11).monospacedDigit()).frame(width: 57)
                .focused($editing).onSubmit(commit)
        }
        .onAppear { input = format(value) }
        .onChange(of: value) { _, next in if !editing { input = format(next) } }
        .onChange(of: editing) { _, focused in if !focused { commit() } }
    }

    private func commit() {
        if let next = Double(input.replacingOccurrences(of: ",", with: ".")), next.isFinite, abs(next - value) >= 0.005 {
            onCommit(next)
        } else { input = format(value) }
    }

    private func format(_ value: Double) -> String { String(format: "%.2f", value) }
}

private struct Diamond: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.midX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
        p.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.midY))
        p.closeSubpath()
        return p
    }
}

private func resultTime(_ value: Double) -> String {
    let ticks = Int(max(0, value) * 10)
    let seconds = ticks / 10
    if seconds >= 3600 {
        return String(format: "%d:%02d:%02d.%d", seconds / 3600, seconds / 60 % 60, seconds % 60, ticks % 10)
    }
    return String(format: "%d:%02d.%d", seconds / 60, seconds % 60, ticks % 10)
}

private struct ResultPlayerLayer: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> Host {
        let view = Host()
        view.playerLayer.videoGravity = .resizeAspect
        view.playerLayer.player = player
        return view
    }
    func updateNSView(_ view: Host, context: Context) { view.playerLayer.player = player }

    final class Host: NSView {
        let playerLayer = AVPlayerLayer()
        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer?.addSublayer(playerLayer)
        }
        required init?(coder: NSCoder) { nil }
        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            playerLayer.frame = bounds
            CATransaction.commit()
        }
    }
}

private struct ResultGIFImage: NSViewRepresentable {
    let url: URL
    func makeNSView(context: Context) -> NSImageView {
        let view = NSImageView()
        view.image = NSImage(contentsOf: url)
        view.animates = true
        view.imageScaling = .scaleProportionallyUpOrDown
        return view
    }
    func updateNSView(_ view: NSImageView, context: Context) {}
}

/// Only the active result window handles these keys. AppKit text inputs get first refusal.
private struct ResultKeyHandler: NSViewRepresentable {
    let action: (NSEvent) -> Bool
    func makeNSView(context: Context) -> KeyView { KeyView() }
    func updateNSView(_ view: KeyView, context: Context) {
        view.action = action
    }
    static func dismantleNSView(_ view: KeyView, coordinator: ()) { view.stopMonitoring() }

    final class KeyView: NSView {
        var action: ((NSEvent) -> Bool)?
        private var monitor: Any?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopMonitoring()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.window, event.window === window, window.isKeyWindow,
                      !(window.firstResponder is NSText), !(window.firstResponder is NSTextInputClient) else { return event }
                return self.action?(event) == true ? nil : event
            }
        }
        func stopMonitoring() {
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        }
        deinit { stopMonitoring() }
    }
}
