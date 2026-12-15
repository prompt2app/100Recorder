import AVFoundation
import CoreImage

/// 预览与导出只共享画面合成；转写所选音源不会影响成片音轨。
enum VideoComposition {
    static func activeSubtitles(in draft: VideoDraft, includeSubtitles: Bool = true) -> [VideoSubtitle] {
        guard includeSubtitles, draft.burnsSubtitles else { return [] }
        return draft.subtitles.filter {
            isValidRange(start: $0.start, duration: $0.duration) && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    static func activeSubtitleIndex(in subtitles: [VideoSubtitle], at time: Double) -> Int? {
        // 旧稿可含重叠区间，仍保留原时标；只显示起点最晚的一句，同起点沿用句表顺序。
        var best: Int?
        for (index, subtitle) in subtitles.enumerated() where time >= subtitle.start && time < subtitle.start + subtitle.duration {
            if let best, subtitles[best].start >= subtitle.start { continue }
            best = index
        }
        return best
    }

    // 保留 track 参数供旧调用端使用；录后不再应用旧草稿中的放大数据。
    static func make(asset: AVAsset, draft: VideoDraft, track _: CursorTrack? = nil,
                     includeSubtitles: Bool = true) async throws -> AVVideoComposition? {
        let subtitles = activeSubtitles(in: draft, includeSubtitles: includeSubtitles)
        guard !subtitles.isEmpty else { return nil }
        let cache = SubtitleBitmapCache()
        return try await AVMutableVideoComposition.videoComposition(with: asset) { request in
            let time = request.compositionTime.seconds
            let bounds = request.sourceImage.extent
            guard time.isFinite, !bounds.isEmpty, !bounds.isInfinite else {
                request.finish(with: request.sourceImage, context: nil)
                return
            }
            guard let index = activeSubtitleIndex(in: subtitles, at: time),
                  let bitmap = cache.bitmap(index: index, subtitle: subtitles[index], at: time,
                                            canvas: bounds.size, style: draft.effectiveSubtitleStyle) else {
                request.finish(with: request.sourceImage, context: nil)
                return
            }
            let rect = subtitleRect(at: draft.position(for: subtitles[index]), canvas: bounds.size, size: bitmap.extent.size)
            let image = bitmap.transformed(by: CGAffineTransform(translationX: bounds.minX + rect.minX,
                                                                       y: bounds.maxY - rect.maxY))
                .composited(over: request.sourceImage)
            request.finish(with: image.cropped(to: bounds), context: nil)
        }
    }

    /// 返回给预览定位柄使用的实际文字块，坐标为画面左上原点的像素坐标。
    static func subtitleRect(_ text: String, at position: SubtitlePosition, canvas: CGSize) -> CGRect? {
        guard let line = SubtitleLayout(canvas: canvas)?.line(text) else { return nil }
        return subtitleRect(at: position, canvas: canvas, size: line.size)
    }

    private static func subtitleRect(at position: SubtitlePosition, canvas: CGSize, size: CGSize) -> CGRect {
        let x = min(max(unit(position.x) * canvas.width - size.width / 2, 0), canvas.width - size.width)
        let y = min(max(unit(position.y) * canvas.height - size.height / 2, 0), canvas.height - size.height)
        return CGRect(origin: CGPoint(x: x.rounded(.down), y: y.rounded(.down)), size: size)
    }

    private static func isValidRange(start: Double, duration: Double) -> Bool {
        start.isFinite && duration.isFinite && duration >= 0.001 && (start + duration).isFinite
    }

    private static func unit(_ x: Double) -> Double { x.isFinite ? min(max(x, 0), 1) : 0.5 }

    /// 录制逐帧复用：焦点为源图像内的归一化坐标，左上为 (0, 0)。
    static func zoomed(_ image: CIImage, scale: Double, focus: CGPoint) -> CIImage {
        let size = image.extent
        guard scale > 1.002, scale.isFinite, !size.isEmpty, !size.isInfinite else { return image }
        let w = size.width / scale, h = size.height / scale
        let x = min(max(unit(focus.x) * size.width - w / 2, 0), size.width - w)
        let y = min(max((1 - unit(focus.y)) * size.height - h / 2, 0), size.height - h)
        // 不先裁去取样边缘，否则缩放插值可能在边缘混入透明像素。
        return image.clampedToExtent()
            .transformed(by: CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                                              tx: size.minX - (size.minX + x) * scale,
                                              ty: size.minY - (size.minY + y) * scale))
            .cropped(to: size)
    }

    /// 独立读取/写入每条音轨，避免 AVAssetExportSession 将多个音源混成一条或只导出启用轨。
    static func export(source: URL, to destination: URL, draft: VideoDraft, track: CursorTrack? = nil,
                       includeSubtitles: Bool = true, replaceExisting: Bool = false, compressed: Bool = false,
                       progress: @escaping (Double) -> Void = { _ in }) async throws {
        let fm = FileManager.default
        let output = try MediaExportFile(source: source, destination: destination, replaceExisting: replaceExisting)
        let type: AVFileType
        switch destination.pathExtension.lowercased() {
        case "mp4": type = .mp4
        case "mov": type = .mov
        default: throw RecError("视频仅支持导出 MP4 或 MOV")
        }
        let temp = output.temporary
        defer { try? fm.removeItem(at: temp) }
        try Task.checkCancellation()
        let roles = VideoAudioTracks.load(for: source)
        let asset = AVURLAsset(url: source)
        let gain = VideoAudioGain.multiplier(draft.effectiveAudioGainDB)
        // 无声文件即使残留了增益设置，仍可走原有的无重编码路径。
        let gainedTracks = gain > 1 ? try await asset.loadTracks(withMediaType: .audio) : []
        if gainedTracks.isEmpty, !compressed, source.pathExtension.lowercased() == destination.pathExtension.lowercased(),
           activeSubtitles(in: draft, includeSubtitles: includeSubtitles).isEmpty {
            try Task.checkCancellation()
            try fm.copyItem(at: VideoSidecar.canonicalURL(source), to: temp)
            try output.commit()
            persistRoles(roles, at: destination)
            await MainActor.run { progress(1) }
            return
        }

        let duration = try await asset.load(.duration)
        guard duration.seconds.isFinite, duration.seconds > 0,
              let video = try await asset.loadTracks(withMediaType: .video).first else {
            throw RecError("找不到可导出的画面")
        }
        let composition = try await make(asset: asset, draft: draft, track: track, includeSubtitles: includeSubtitles)
        let audio = gain > 1 ? gainedTracks : try await asset.loadTracks(withMediaType: .audio)
        var audioTracks: [VideoAudioGain.Track] = []
        for track in audio {
            audioTracks.append(try await .init(assetTrack: track, enabled: track.load(.isEnabled)))
        }
        let enabledTrackCount = audioTracks.filter(\.enabled).count
        let reader = try AVAssetReader(asset: asset)
        let writer = try AVAssetWriter(outputURL: temp, fileType: type)
        let videoSettings: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        let size: CGSize
        let videoOutput: AVAssetReaderOutput
        if let composition {
            let output = AVAssetReaderVideoCompositionOutput(videoTracks: [video], videoSettings: videoSettings)
            output.videoComposition = composition
            videoOutput = output
            size = composition.renderSize
        } else {
            videoOutput = AVAssetReaderTrackOutput(track: video, outputSettings: videoSettings)
            size = try await video.load(.naturalSize)
        }
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else {
            throw RecError("原片的画面尺寸无效")
        }
        let codec: AVVideoCodecType = size.width > 4096 || size.height > 4096 ? .hevc : .h264
        let width = Int(size.width.rounded()), height = Int(size.height.rounded())
        var encodeSettings: [String: Any] = [
            AVVideoCodecKey: codec,
            AVVideoWidthKey: width, AVVideoHeightKey: height,
        ]
        if compressed {
            encodeSettings[AVVideoCompressionPropertiesKey] = [
                AVVideoAverageBitRateKey: MediaTools.compressedBitrate(width: width, height: height)
            ]
        }
        guard writer.canApply(outputSettings: encodeSettings, forMediaType: .video) else {
            throw RecError("当前设备不支持导出此尺寸的视频")
        }
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: encodeSettings)
        if composition == nil { videoInput.transform = try await video.load(.preferredTransform) }
        var streams = [try connect(videoOutput, videoInput, reader: reader, writer: writer)]
        for track in audioTracks {
            let original = track.assetTrack
            let formats = try await original.load(.formatDescriptions)
            let format = formats.first
            let canPassThrough = gain == 1 && formats.count == 1 && format?.mediaSubType.rawValue == kAudioFormatMPEG4AAC
            let input: AVAssetWriterInput
            let output: AVAssetReaderTrackOutput
            if canPassThrough, let format {
                // Recorder 的原声为 AAC；直接拷贝编码包，保留采样率、声道和时间戳。
                output = AVAssetReaderTrackOutput(track: original, outputSettings: nil)
                input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: format)
            } else {
                let description = format?.audioStreamBasicDescription
                let channels = min(max(Int(description?.mChannelsPerFrame ?? 2), 1), 2)
                let sourceRate = description?.mSampleRate ?? 48_000
                let sampleRate = gain > 1 && sourceRate.isFinite && sourceRate > 0 ? sourceRate : 48_000
                output = AVAssetReaderTrackOutput(track: original, outputSettings: gain > 1 ? VideoAudioGain.readerSettings : [AVFormatIDKey: kAudioFormatLinearPCM])
                input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC, AVNumberOfChannelsKey: channels,
                    AVSampleRateKey: sampleRate, AVEncoderBitRateKey: 64_000 * channels,
                ])
            }
            input.marksOutputTrackAsEnabled = track.enabled
            let ceiling = VideoAudioGain.ceiling(activeTracks: track.enabled ? enabledTrackCount : 1)
            let start = gain > 1 ? try await original.load(.segments).first { !$0.isEmpty }?.timeMapping.target.start : nil
            streams.append(try connect(output, input, reader: reader, writer: writer, gain: gain,
                                       ceiling: ceiling, audioStart: start ?? .invalid))
        }

        guard reader.startReading(), writer.startWriting() else {
            throw reader.error ?? writer.error ?? RecError("无法开始导出视频")
        }
        writer.startSession(atSourceTime: .zero)
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for (index, stream) in streams.enumerated() {
                    group.addTask {
                        try await transfer(stream, reader: reader, writer: writer, duration: duration.seconds,
                                           progress: index == 0 ? progress : nil)
                    }
                }
                try await group.waitForAll()
            }
            try Task.checkCancellation()
            writer.endSession(atSourceTime: duration)
            await writer.finishWriting()
            guard writer.status == .completed else { throw writer.error ?? RecError("视频导出失败") }
            let result = AVURLAsset(url: temp)
            let exportedAudio = try await result.loadTracks(withMediaType: .audio)
            guard exportedAudio.count == audio.count else {
                throw RecError("导出没有保留全部音轨，原片未改动")
            }
            // writer 按源音轨顺序逐一添加轨道，但会重新分配每条轨的 ID。
            let ids = Dictionary(uniqueKeysWithValues: zip(audio, exportedAudio).map { ($0.trackID, $1.trackID) })
            let exportedRoles = roles.map {
                VideoAudioTracks(microphone: $0.microphone.flatMap { ids[$0] }, system: $0.system.flatMap { ids[$0] })
            }
            try Task.checkCancellation()
            try output.commit()
            persistRoles(exportedRoles, at: destination)
            await MainActor.run { progress(1) }
        } catch {
            if reader.status == .reading { reader.cancelReading() }
            if writer.status == .writing { writer.cancelWriting() }
            throw error
        }
    }

    private static func persistRoles(_ roles: VideoAudioTracks?, at destination: URL) {
        do {
            if let roles {
                try roles.save(for: destination)
            } else {
                let sidecar = VideoSidecar.location("video-audio-roles", for: destination)
                if FileManager.default.fileExists(atPath: sidecar.path) { try FileManager.default.removeItem(at: sidecar) }
            }
        } catch {
            Log.write("无法保存导出视频的音轨角色：\(error.localizedDescription)")
        }
    }

    private typealias Stream = (output: AVAssetReaderOutput, input: AVAssetWriterInput,
                                gain: Float, ceiling: Float, audioStart: CMTime)

    private static func connect(_ output: AVAssetReaderOutput, _ input: AVAssetWriterInput,
                                reader: AVAssetReader, writer: AVAssetWriter,
                                gain: Float = 1, ceiling: Float = 1, audioStart: CMTime = .invalid) throws -> Stream {
        guard reader.canAdd(output), writer.canAdd(input) else { throw RecError("无法保留原片的画面或音轨") }
        output.alwaysCopiesSampleData = false
        reader.add(output)
        writer.add(input)
        return (output, input, gain, ceiling, audioStart)
    }

    private static func transfer(_ stream: Stream, reader: AVAssetReader, writer: AVAssetWriter,
                                 duration: Double, progress: ((Double) -> Void)?) async throws {
        var reported = ContinuousClock.now
        while true {
            try Task.checkCancellation()
            guard writer.status == .writing, reader.status != .failed, reader.status != .cancelled else {
                throw reader.error ?? writer.error ?? RecError("视频导出中断")
            }
            if !stream.input.isReadyForMoreMediaData {
                try await Task.sleep(for: .milliseconds(5))
                continue
            }
            let step: (done: Bool, time: Double) = try autoreleasepool {
                guard let sample = stream.output.copyNextSampleBuffer() else {
                    if reader.status == .failed { throw reader.error ?? RecError("无法读取原片") }
                    stream.input.markAsFinished()
                    return (true, 0)
                }
                if let trimmed = try VideoAudioGain.droppingPadding(sample, before: stream.audioStart) {
                    let rendered = try VideoAudioGain.rendered(trimmed, multiplier: stream.gain, ceiling: stream.ceiling)
                    guard stream.input.append(rendered) else { throw writer.error ?? RecError("无法写入导出文件") }
                }
                return (false, sample.presentationTimeStamp.seconds)
            }
            if step.done { return }
            if let progress, step.time.isFinite, reported.duration(to: .now) >= .milliseconds(200) {
                reported = .now
                let fraction = min(max(step.time / duration, 0), 0.99)
                await MainActor.run { progress(fraction) }
            }
        }
    }
}

/// 合成实例固定样式；位图按原句、页码和画布缓存，替换样式后构建新的合成实例。
private final class SubtitleBitmapCache: @unchecked Sendable {
    private let pages = SubtitlePageCache()
    private let cache = NSCache<NSString, Bitmap>()

    private final class Bitmap {
        let image: CIImage
        init(_ image: CGImage) { self.image = CIImage(cgImage: image) }
    }

    init() { cache.totalCostLimit = 24 * 1024 * 1024 }

    func bitmap(index: Int, subtitle: VideoSubtitle, at time: Double, canvas: CGSize, style: SubtitleStyle) -> CIImage? {
        guard let layout = SubtitleLayout(canvas: canvas) else { return nil }
        let texts = pages.pages(subtitle.text, layout: layout)
        guard let page = SubtitlePageCache.pageIndex(count: texts.count, subtitle: subtitle, at: time) else { return nil }
        let key = "\(canvas.width)x\(canvas.height):\(index):\(page)" as NSString
        if let existing = cache.object(forKey: key) { return existing.image }
        guard let image = layout.image(texts[page], style: style) else { return nil }
        let bitmap = Bitmap(image)
        cache.setObject(bitmap, forKey: key, cost: image.bytesPerRow * image.height)
        return bitmap.image
    }
}
