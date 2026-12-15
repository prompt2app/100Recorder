import AVFoundation
import Foundation
import OSLog
import Speech

struct TranscriptLine: Codable, Hashable {
    var time: Double
    var text: String
    var duration: Double? = nil
}

struct VideoSpeechSource: Equatable, Identifiable {
    let id: String
    let title: String
    let trackIDs: [CMPersistentTrackID]
}

/// 只用本机离线识别，不上传录音或录屏音轨。
enum Transcriber {
    enum Outcome {
        case lines([TranscriptLine])
        case unavailable(String)
    }

    enum VideoOutcome {
        case lines([TranscriptLine], missedRanges: [Range<Double>])
        case unavailable(String)
    }

    private struct Word {
        let text: String
        let time: Double
        let end: Double
        let confidence: Float

        var range: Range<Double> { time..<end }
    }

    private static let videoLog = Logger(subsystem: "Recorder", category: "VideoSpeech")

    static func cached(_ url: URL) -> [TranscriptLine]? {
        // 旧目录按文件名索引，无法确认缓存属于哪个目录的录音，不做回退。
        guard let result: [TranscriptLine] = VideoSidecar.load("audio-transcripts", for: url),
              !result.isEmpty else { return nil }
        return result
    }

    static func authorize() async -> Bool {
        let st = SFSpeechRecognizer.authorizationStatus()
        if st == .authorized { return true }
        if st != .notDetermined { return false }
        return await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { cont.resume(returning: $0 == .authorized) }
        }
    }

    static func transcribe(_ url: URL) async -> Outcome {
        if let c = cached(url) { return .lines(c) }
        do {
            let recognizer = try await offlineRecognizer()
            let outcome = await recognize(url, offset: 0, using: recognizer, timeout: .seconds(300))
            switch outcome {
            case .lines(let lines):
                try Task.checkCancellation()
                try? VideoSidecar.save(lines, kind: "audio-transcripts", for: url)
                return outcome
            case .unavailable(let message):
                return .unavailable(message.isEmpty ? "录音中没有识别到语音" : message)
            }
        } catch {
            return .unavailable(error.localizedDescription)
        }
    }

    static func videoSources(for url: URL, roles: VideoAudioTracks? = nil) async throws -> [VideoSpeechSource] {
        let tracks = try await AVURLAsset(url: url).loadTracks(withMediaType: .audio)
        return sources(tracks: tracks, roles: roles ?? VideoAudioTracks.load(for: url))
    }

    private static func sources(tracks: [AVAssetTrack], roles: VideoAudioTracks?) -> [VideoSpeechSource] {
        let ids = tracks.map(\.trackID)
        var result: [VideoSpeechSource] = []
        var named: Set<CMPersistentTrackID> = []
        for (id, title) in [(roles?.microphone, "麦克风"), (roles?.system, "电脑声音")] {
            if let id, ids.contains(id), named.insert(id).inserted {
                result.append(VideoSpeechSource(id: "track-\(id)", title: title, trackIDs: [id]))
            }
        }
        for (index, id) in ids.enumerated() where !named.contains(id) {
            result.append(VideoSpeechSource(id: "track-\(id)", title: "音轨 \(index + 1)", trackIDs: [id]))
        }
        if ids.count > 1 { result.append(VideoSpeechSource(id: "mix", title: "混合声音", trackIDs: ids.sorted())) }
        return result
    }

    static func transcribeVideo(_ url: URL, source: VideoSpeechSource? = nil, roles: VideoAudioTracks? = nil,
                                force: Bool = false, cacheResult: Bool = true) async -> VideoOutcome {
        do {
            try Task.checkCancellation()
            let asset = AVURLAsset(url: url)
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            let available = sources(tracks: tracks, roles: roles ?? VideoAudioTracks.load(for: url))
            guard let first = available.first else { throw RecError("这段视频没有录制音轨") }
            let selected: VideoSpeechSource
            if let source {
                guard let match = available.first(where: { $0.id == source.id && $0.trackIDs == source.trackIDs }) else {
                    throw RecError("所选音源已失效，请重新选择")
                }
                selected = match
            } else { selected = first }
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let variant = "v3:" + selected.trackIDs.map(String.init).joined(separator: ",") +
                ":\(values?.contentModificationDate?.timeIntervalSinceReferenceDate ?? 0):\(values?.fileSize ?? 0)"
            try Task.checkCancellation()
            if !force, let cache: [TranscriptLine] = VideoSidecar.load("video-transcripts", for: url, variant: variant), !cache.isEmpty {
                return .lines(cache, missedRanges: [])
            }
            guard let video = try await asset.loadTracks(withMediaType: .video).first,
                  let layout = SubtitleLayout(canvas: try await SubtitleLayout.displayCanvas(for: video)) else {
                throw RecError("无法确定视频字幕的有效画幅")
            }
            let duration = try await asset.load(.duration).seconds
            let recognizer = try await offlineRecognizer()
            let selectedTracks = tracks.filter { selected.trackIDs.contains($0.trackID) }
            let (result, missed) = try await recognizeVideo(asset, tracks: selectedTracks, layout: layout,
                                                            duration: duration, using: recognizer)
            try Task.checkCancellation()
            guard !result.isEmpty else {
                throw RecError(missed.isEmpty ? "所选音源中没有识别到语音" : "检测到有声片段，但未能识别为文字")
            }
            if cacheResult, missed.isEmpty {
                try? VideoSidecar.save(result, kind: "video-transcripts", for: url, variant: variant)
            }
            return .lines(result, missedRanges: missed)
        } catch is CancellationError {
            return .unavailable("已取消转文字")
        } catch {
            return .unavailable("\(error.localizedDescription)；仍可手动添加文字")
        }
    }

    private static func offlineRecognizer() async throws -> SFSpeechRecognizer {
        guard await authorize() else { throw RecError("没有开启「语音识别」权限") }
        try Task.checkCancellation()
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")) else {
            throw RecError("本机不支持中文语音识别")
        }
        guard recognizer.supportsOnDeviceRecognition else {
            throw RecError("本机没有离线中文识别模型，未上传录音")
        }
        return recognizer
    }

    /// 用原视频 PTS 分段；小的时间间隙补静音，大间隙直接跳到下一帧。
    private static func recognizeVideo(_ asset: AVAsset, tracks: [AVAssetTrack], layout: SubtitleLayout,
                                       duration: Double, using recognizer: SFSpeechRecognizer) async throws -> ([TranscriptLine], [Range<Double>]) {
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent("recorder-speech-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: scratch) }
        let audioURL = scratch.appendingPathComponent("speech.wav")
        let rate = Double(VideoSpeechChunks.rate)
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false) else {
            throw RecError("无法设置转写音频格式")
        }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: true,
        ])
        // 混合时等权衰减，减少两路均满幅造成的削波。
        if tracks.count > 1 {
            let mix = AVMutableAudioMix()
            mix.inputParameters = tracks.map { track in
                let p = AVMutableAudioMixInputParameters(track: track)
                p.setVolume(1 / Float(tracks.count), at: .zero)
                return p
            }
            output.audioMix = mix
        }
        guard reader.canAdd(output) else { throw RecError("无法提取所选音轨") }
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? RecError("无法读取视频声音") }
        defer { if reader.status == .reading { reader.cancelReading() } }

        var chunks = VideoSpeechChunks()
        var didRead = false
        var words: [Word] = []
        var previous: VideoSpeechChunks.Chunk?
        var missed: [Range<Double>] = []

        func run(_ chunk: VideoSpeechChunks.Chunk, retry: Bool) async throws -> [Word] {
            try Task.checkCancellation()
            defer { try? fm.removeItem(at: audioURL) }
            try writeChunk(chunk, to: audioURL, format: format)
            do {
                let result = try await recognition(audioURL, using: recognizer, timeout: .seconds(30)) {
                    videoWords(from: $0, in: chunk.times)
                }
                try Task.checkCancellation()
                videoLog.debug("转写段 \(chunk.times.lowerBound, privacy: .public)–\(chunk.times.upperBound, privacy: .public) 秒，复试=\(retry, privacy: .public)，词数=\(result.count, privacy: .public)")
                return result
            } catch {
                videoLog.debug("转写段 \(chunk.times.lowerBound, privacy: .public)–\(chunk.times.upperBound, privacy: .public) 秒未完成，复试=\(retry, privacy: .public)")
                throw error
            }
        }

        func finish(_ chunk: VideoSpeechChunks.Chunk) async throws {
            var found = try await run(chunk, retry: false)
            let gaps = chunk.uncovered(by: found.map(\.range))
            // 单次最多复试两个明显遗漏的区间；连续的长缺口一分为二。
            let largeFirst = gaps.sorted { $0.count == $1.count ? $0.lowerBound < $1.lowerBound : $0.count > $1.count }
            var retries = Array(largeFirst.prefix(2))
            if let gap = retries.first,
               gap.count > Int(rate * 4) || (gap.count > Int(rate * 1.6) && chunk.slice(gap) == nil) {
                let middle = gap.lowerBound + (gap.upperBound - gap.lowerBound) / 2
                retries = [gap.lowerBound..<middle, middle..<gap.upperBound]
            }
            for gap in retries.sorted(by: { $0.lowerBound < $1.lowerBound }) {
                guard let retry = chunk.slice(gap) else { continue }
                let extra = try await run(retry, retry: true)
                merge(extra, into: &found, overlap: retry.times)
            }
            // 先和前段的上下文合并，再判断覆盖，避免把前段已识别的词算成遗漏。
            let overlap = previous.flatMap { prior -> Range<Double>? in
                let lower = max(prior.times.lowerBound, chunk.times.lowerBound)
                let upper = min(prior.times.upperBound, chunk.times.upperBound)
                return lower < upper ? lower..<upper : nil
            }
            merge(found, into: &words, overlap: overlap)
            if let prior = previous { recordMisses(in: prior) }
            previous = chunk
        }

        func recordMisses(in chunk: VideoSpeechChunks.Chunk) {
            // 等相邻段的上下文识别完成后再判断覆盖，只查看附近的词。
            let times = chunk.times
            let coverage = words.reversed().prefix { $0.time >= times.lowerBound - 0.5 }
                .filter { $0.time <= times.upperBound + 0.25 }.reversed().map(\.range)
            for gap in chunk.uncovered(by: coverage) {
                let range = Double(gap.lowerBound) / rate..<Double(gap.upperBound) / rate
                if let last = missed.last, range.lowerBound - last.upperBound <= 0.02 {
                    missed[missed.count - 1] = last.lowerBound..<range.upperBound
                } else {
                    missed.append(range)
                }
            }
        }

        while let sample = autoreleasepool(invoking: { output.copyNextSampleBuffer() }) {
            try Task.checkCancellation()
            let time = sample.presentationTimeStamp.seconds
            guard time.isFinite, abs(time) < 100_000_000, sample.numSamples > 0 else { continue }
            guard let stream = sample.formatDescription?.audioStreamBasicDescription,
                  stream.mSampleRate == rate, stream.mChannelsPerFrame == 1,
                  stream.mBitsPerChannel == 32, stream.mFormatFlags & kAudioFormatFlagIsFloat != 0 else {
                throw RecError("无法将所选音轨转换为转写音频格式")
            }
            let sampleStart = Int64((time * rate).rounded())
            let sampleEnd = sampleStart + Int64(sample.numSamples)
            guard sampleEnd > 0 else { continue }
            let start = max(0, sampleStart)
            if !didRead || start - chunks.end > Int64(rate) {
                if let tail = chunks.take(final: true) { try await finish(tail) }
                chunks.reset(at: start)
                didRead = true
            }
            while chunks.end < sampleEnd {
                try Task.checkCancellation()
                let end = chunks.end
                if end < start {
                    chunks.appendSilence(min(start - end, chunks.remaining))
                } else {
                    let count = min(sampleEnd - end, chunks.remaining)
                    try autoreleasepool {
                        guard let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
                              let data = pcm.floatChannelData?[0] else { throw RecError("无法分配语音音频缓冲区") }
                        pcm.frameLength = AVAudioFrameCount(count)
                        try sample.copyPCMData(fromRange: Int(end - sampleStart)..<Int(end - sampleStart + count),
                                               into: pcm.mutableAudioBufferList)
                        chunks.append(UnsafeBufferPointer(start: data, count: Int(count)))
                    }
                }
                if let chunk = chunks.take() { try await finish(chunk) }
            }
        }
        try Task.checkCancellation()
        guard reader.status == .completed else { throw reader.error ?? RecError("视频音轨读取中断") }
        if let tail = chunks.take(final: true) { try await finish(tail) }
        if let prior = previous { recordMisses(in: prior) }
        return (layout.timedLines(words.map { SubtitleTimedWord(text: $0.text, start: $0.time, end: $0.end) },
                                  duration: duration), missed)
    }

    private static func writeChunk(_ chunk: VideoSpeechChunks.Chunk, to url: URL, format: AVAudioFormat) throws {
        let count = AVAudioFrameCount(chunk.samples.count)
        guard let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count), let data = pcm.floatChannelData?[0] else {
            throw RecError("无法分配语音音频缓冲区")
        }
        pcm.frameLength = count
        chunk.samples.withUnsafeBufferPointer { samples in
            if let base = samples.baseAddress { data.update(from: base, count: samples.count) }
        }
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        try file.write(from: pcm)
    } // 关闭 WAV 后才开始识别。

    private static func videoWords(from transcription: SFTranscription, in audio: Range<Double>) -> [Word] {
        let formatted = transcription.formattedString as NSString
        let segments = transcription.segments
        return segments.enumerated().compactMap { index, segment -> Word? in
            guard segment.timestamp.isFinite, segment.timestamp >= 0 else { return nil }
            let time = audio.lowerBound + segment.timestamp
            guard time < audio.upperBound else { return nil }
            let duration = segment.duration.isFinite ? max(segment.duration, 0) : 0
            let text = formattedWord(in: formatted, segments: segments, index: index)
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return Word(text: text, time: time, end: min(audio.upperBound, time + duration), confidence: segment.confidence)
        }.sorted { $0.time < $1.time }
    }

    /// 只在两个输入都覆盖的区域做一对一匹配，保留同一输入内的重复，以及边缘不同的词。
    private static func merge(_ incoming: [Word], into words: inout [Word], overlap: Range<Double>?) {
        guard let first = incoming.first else { return }
        let tailStart = words.reversed().prefix { $0.time >= min(first.time, overlap?.lowerBound ?? first.time) - 0.25 }.count
        let split = words.count - tailStart
        var tail = Array(words[split...])
        let originalCount = tail.count
        var matched: Set<Int> = []
        func key(_ text: String) -> String {
            text.lowercased().filter { !$0.isWhitespace && !$0.isPunctuation }
        }
        for word in incoming {
            if let overlap, word.time < overlap.upperBound, word.end >= overlap.lowerBound {
                let normalized = key(word.text)
                let best = (0..<originalCount).filter { index in
                    let prior = tail[index]
                    return !normalized.isEmpty && !matched.contains(index) &&
                        prior.time < overlap.upperBound && prior.end >= overlap.lowerBound &&
                        abs(prior.time - word.time) <= 0.18 && key(prior.text) == normalized
                }.min { abs(tail[$0].time - word.time) < abs(tail[$1].time - word.time) }
                if let best {
                    matched.insert(best)
                    if word.confidence > tail[best].confidence { tail[best] = word }
                    continue
                }
            }
            tail.append(word)
        }
        words.replaceSubrange(split..., with: tail.sorted { $0.time < $1.time })
    }

    private static func recognize(_ url: URL, offset: Double, using recognizer: SFSpeechRecognizer,
                                  timeout: Duration) async -> Outcome {
        do {
            let result = try await recognition(url, using: recognizer, timeout: timeout) {
                lines(from: $0, offset: offset)
            }
            return result.isEmpty ? .unavailable("") : .lines(result)
        } catch is CancellationError {
            return .unavailable("已取消转文字")
        } catch {
            return .unavailable(error.localizedDescription)
        }
    }

    private static func recognition<Value>(_ url: URL, using recognizer: SFSpeechRecognizer, timeout: Duration,
                                           transform: @escaping (SFTranscription) -> [Value]) async throws -> [Value] {
        let request = SFSpeechURLRecognitionRequest(url: url)
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        request.addsPunctuation = true
        let state = RecognitionState<[Value]>()
        return try await withTaskCancellationHandler {
            let timer = Task {
                do { try await Task.sleep(for: timeout) } catch { return }
                state.complete(.failure(RecError("本机转文字超时")), cancel: true)
            }
            defer { timer.cancel() }
            return try await withCheckedThrowingContinuation { continuation in
                guard state.begin(continuation) else { return }
                let task = recognizer.recognitionTask(with: request) { result, error in
                    if let result, result.isFinal {
                        state.complete(.success(transform(result.bestTranscription)))
                    } else if let error {
                        let ns = error as NSError
                        // 系统语音服务没有将“未听到语音”公开成具名常量。
                        let noSpeech = ns.domain == "kAFAssistantErrorDomain" && ns.code == 1110
                        state.complete(noSpeech ? .success([]) : .failure(RecError("转文字失败：\(error.localizedDescription)")))
                    }
                }
                state.setTask(task)
            }
        } onCancel: {
            state.complete(.failure(CancellationError()), cancel: true)
        }
    }

    /// 按标点或停顿把词拼成句子，并保留每句覆盖的识别时间。
    private static func lines(from transcription: SFTranscription, offset: Double) -> [TranscriptLine] {
        var result: [TranscriptLine] = []
        var text = ""
        var start: Double?
        var end = 0.0
        let formatted = transcription.formattedString as NSString
        func flush() {
            let sentence = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let start, !sentence.isEmpty {
                result.append(TranscriptLine(time: start + offset, text: sentence, duration: max(0, end - start)))
            }
            text = ""
            start = nil
        }
        let segments = transcription.segments
        for (index, segment) in segments.enumerated() where segment.timestamp.isFinite && segment.timestamp >= 0 {
            if start != nil, segment.timestamp - end > 1.2 { flush() }
            if start == nil { start = segment.timestamp; end = segment.timestamp }
            text += formattedWord(in: formatted, segments: segments, index: index)
            end = max(end, segment.timestamp + (segment.duration.isFinite ? max(segment.duration, 0) : 0))
            if let last = text.last(where: { !$0.isWhitespace }), "。？！?!".contains(last) { flush() }
        }
        flush()
        return result
    }

    private static func formattedWord(in formatted: NSString, segments: [SFTranscriptionSegment], index: Int) -> String {
        let segment = segments[index]
        let range = segment.substringRange
        guard range.location >= 0, range.location <= formatted.length,
              range.length <= formatted.length - range.location else { return segment.substring }
        let next = index + 1 == segments.count ? formatted.length : segments[index + 1].substringRange.location
        // 自动加上的标点有时只存在于格式化正文的两个词之间。
        let upper = min(formatted.length, max(NSMaxRange(range), next))
        return formatted.substring(with: NSRange(location: range.location, length: upper - range.location))
    }

    static func videoChunkSelfTest() -> [(String, Bool)] {
        let rate = VideoSpeechChunks.rate
        var chunks = VideoSpeechChunks()
        chunks.reset(at: 2 * rate)
        func feed(quietTail: Int = 0) {
            let count = Int(chunks.remaining)
            var samples = Array(repeating: Float(0.1), count: count)
            for index in (count - quietTail)..<count { samples[index] = 0 }
            samples.withUnsafeBufferPointer { chunks.append($0) }
        }
        feed(quietTail: Int(rate / 2))
        let pause = chunks.take()
        let afterPause = chunks.take(final: true)
        chunks.reset(at: 2 * rate)
        feed()
        let hard = chunks.take()
        feed()
        let afterHard = chunks.take()
        let gaps = hard?.uncovered(by: [5..<9.5]) ?? []
        var words = [Word(text: "词", time: 9.4, end: 9.6, confidence: 0.3)]
        merge([Word(text: "词。", time: 9.42, end: 9.6, confidence: 0.7),
               Word(text: "词", time: 9.7, end: 9.8, confidence: 0.7),
               Word(text: "别", time: 9.45, end: 9.5, confidence: 0.7)],
              into: &words, overlap: 9.25..<9.75)
        return [
            ("静音切点无重叠", pause?.audio.upperBound == afterPause?.start && (pause?.times.upperBound ?? 0) < 9.5),
            ("原视频时间与连续硬切上下文", hard?.times == 2..<9.75 && afterHard?.times == 9.25..<17.25),
            ("部分识别仍发现未覆盖区间", gaps.count == 1 && gaps.first?.lowerBound == 2 * rate),
            ("重叠区只合并相同且时标接近的词", words.map(\.text) == ["词。", "别", "词"]),
        ]
    }

    static func plainText(_ lines: [TranscriptLine]) -> String {
        lines.map { "\(Fmt.duration($0.time)) \($0.text)" }.joined(separator: "\n")
    }

    private final class RecognitionState<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var result: Result<Value, Error>?
        private var continuation: CheckedContinuation<Value, Error>?
        private var task: SFSpeechRecognitionTask?
        private var cancelled = false

        func begin(_ continuation: CheckedContinuation<Value, Error>) -> Bool {
            lock.lock()
            if let result {
                lock.unlock()
                continuation.resume(with: result)
                return false
            }
            self.continuation = continuation
            lock.unlock()
            return true
        }

        func setTask(_ task: SFSpeechRecognitionTask) {
            lock.lock()
            if result == nil { self.task = task }
            let shouldCancel = cancelled
            lock.unlock()
            if shouldCancel { task.cancel() }
        }

        func complete(_ result: Result<Value, Error>, cancel: Bool = false) {
            lock.lock()
            guard self.result == nil else { lock.unlock(); return }
            self.result = result
            cancelled = cancel
            let continuation = self.continuation
            let task = self.task
            self.continuation = nil
            self.task = nil
            lock.unlock()
            if cancel { task?.cancel() }
            continuation?.resume(with: result)
        }
    }
}
