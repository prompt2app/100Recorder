import AVFoundation
import Darwin
import AppKit
import ImageIO
import UniformTypeIdentifiers
import CLame

enum MediaExportFormat: String, CaseIterable, Codable, Identifiable {
    case mp4, mov, gif
    var id: Self { self }
    var title: String { rawValue.uppercased() }
    var contentType: UTType {
        switch self {
        case .mp4: return .mpeg4Movie
        case .mov: return .quickTimeMovie
        case .gif: return .gif
        }
    }
}

/// 输出始终先写入同一目录的隐藏临时文件，再以单次重命名提交。
struct MediaExportFile {
    let source: URL
    let destination: URL
    let temporary: URL
    let replaceExisting: Bool

    init(source: URL, destination: URL, replaceExisting: Bool) throws {
        self.source = source
        self.destination = destination
        self.replaceExisting = replaceExisting
        self.temporary = destination.deletingLastPathComponent()
            .appendingPathComponent(".recorder-export-\(UUID().uuidString).\(destination.pathExtension)")
        try Self.checkOriginal(source, destination)
        if !replaceExisting, FileManager.default.fileExists(atPath: destination.path) {
            throw RecError("目标文件已存在，请另选保存位置")
        }
    }

    private static func checkOriginal(_ source: URL, _ destination: URL) throws {
        let from = VideoSidecar.canonicalURL(source), to = VideoSidecar.canonicalURL(destination)
        let fm = FileManager.default
        let first = try? fm.attributesOfItem(atPath: from.path), second = try? fm.attributesOfItem(atPath: to.path)
        let sameFile = first?[.systemFileNumber] != nil && first?[.systemNumber] != nil &&
            first?[.systemFileNumber] as? NSNumber == second?[.systemFileNumber] as? NSNumber &&
            first?[.systemNumber] as? NSNumber == second?[.systemNumber] as? NSNumber
        guard from != to, !sameFile else { throw RecError("不能覆盖原片，请另选保存位置") }
    }

    func commit() throws {
        try Task.checkCancellation()
        try Self.checkOriginal(source, destination)
        let status = temporary.withUnsafeFileSystemRepresentation { from in
            destination.withUnsafeFileSystemRepresentation { to in
                if replaceExisting { return Darwin.rename(from, to) }
                return renamex_np(from, to, UInt32(RENAME_EXCL))
            }
        }
        if status != 0 {
            let code = errno
            if code == EEXIST { throw RecError("目标文件已存在，请另选保存位置") }
            throw RecError("无法保存导出文件：\(String(cString: strerror(code)))")
        }
    }
}

enum MediaTools {
    static let maximumGIFFrames = 900

    static func gifFPS(compressed: Bool) -> Double { compressed ? 8 : 12 }

    static func export(source: URL, to destination: URL, draft: VideoDraft, format: MediaExportFormat,
                       compressed: Bool = false, replaceExisting: Bool = false,
                       progress: @escaping (Double) -> Void = { _ in }) async throws {
        guard destination.pathExtension.lowercased() == format.rawValue else {
            throw RecError("文件扩展名必须与所选导出格式一致")
        }
        if format == .gif {
            _ = try await makeGIF(from: source, to: destination, fps: gifFPS(compressed: compressed),
                                  maxWidth: compressed ? 640 : 960, draft: draft,
                                  replaceExisting: replaceExisting, progress: progress)
        } else {
            try await VideoComposition.export(source: source, to: destination, draft: draft,
                                              replaceExisting: replaceExisting, compressed: compressed, progress: progress)
        }
    }

    // MARK: GIF

    static func makeGIF(from src: URL, to dst: URL, fps: Double = 12, maxWidth: CGFloat = 960,
                        draft: VideoDraft = .empty, replaceExisting: Bool = false,
                        progress: @escaping (Double) -> Void = { _ in }) async throws -> URL {
        guard fps.isFinite, (1...30).contains(fps), maxWidth.isFinite, (1...4096).contains(maxWidth) else {
            throw RecError("GIF 的导出尺寸或帧率无效")
        }
        let file = try MediaExportFile(source: src, destination: dst, replaceExisting: replaceExisting)
        let fm = FileManager.default
        defer { try? fm.removeItem(at: file.temporary) }
        try Task.checkCancellation()
        if src.pathExtension.lowercased() == "gif", fps == gifFPS(compressed: false), maxWidth == 960,
           VideoComposition.activeSubtitles(in: draft).isEmpty {
            try fm.copyItem(at: VideoSidecar.canonicalURL(src), to: file.temporary)
        } else if src.pathExtension.lowercased() == "gif" {
            try await encodeExistingGIF(from: src, to: file.temporary, fps: fps, maxWidth: maxWidth, progress: progress)
        } else {
            let asset = AVURLAsset(url: src)
            let duration = try await asset.load(.duration).seconds
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.videoComposition = try await VideoComposition.make(asset: asset, draft: draft)
            gen.maximumSize = CGSize(width: maxWidth, height: maxWidth)
            // 精确取样以保持字幕时刻；文件尾部的最后一个源帧可能短于总时长。
            gen.requestedTimeToleranceBefore = .zero
            gen.requestedTimeToleranceAfter = .zero
            try await encodeGIF(to: file.temporary, duration: duration, fps: fps, progress: progress) { time in
                let requested = CMTime(seconds: time, preferredTimescale: 60_000)
                do { return try await gen.image(at: requested).image }
                catch {
                    try Task.checkCancellation()
                    gen.requestedTimeToleranceBefore = CMTime(seconds: 0.25, preferredTimescale: 600)
                    defer { gen.requestedTimeToleranceBefore = .zero }
                    return try await gen.image(at: requested).image
                }
            }
        }
        try file.commit()
        await MainActor.run { progress(1) }
        return dst
    }

    private static func GIFDelay(_ source: CGImageSource, _ index: Int) -> Double {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [String: Any]
        let gif = properties?[kCGImagePropertyGIFDictionary as String] as? [String: Any]
        let delay = (gif?[kCGImagePropertyGIFUnclampedDelayTime as String] as? Double)
            ?? (gif?[kCGImagePropertyGIFDelayTime as String] as? Double) ?? 0.1
        return delay.isFinite && delay >= 0.02 ? delay : 0.1
    }

    static func GIFDuration(_ source: CGImageSource) -> Double {
        (0..<CGImageSourceGetCount(source)).reduce(0) { $0 + GIFDelay(source, $1) }
    }

    private static func encodeExistingGIF(from src: URL, to temp: URL, fps: Double, maxWidth: CGFloat,
                                          progress: @escaping (Double) -> Void) async throws {
        guard let source = CGImageSourceCreateWithURL(src as CFURL, nil) else { throw RecError("无法读取 GIF 原片") }
        let count = CGImageSourceGetCount(source)
        var endTimes: [Double] = []
        for index in 0..<count {
            try Task.checkCancellation()
            endTimes.append((endTimes.last ?? 0) + GIFDelay(source, index))
        }
        var index = 0
        try await encodeGIF(to: temp, duration: endTimes.last ?? 0, fps: fps, progress: progress) { time in
            while index + 1 < count && time >= endTimes[index] { index += 1 }
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, index, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: Int(maxWidth),
            ] as CFDictionary) else { throw RecError("无法读取 GIF 的第 \(index + 1) 帧") }
            return image
        }
    }

    private static func encodeGIF(to temp: URL, duration: Double, fps: Double, progress: @escaping (Double) -> Void,
                                  frame: (Double) async throws -> CGImage) async throws {
        guard duration.isFinite, duration > 0 else { throw RecError("无法读取原片的时长") }
        let frameCount = ceil(duration * fps)
        guard frameCount <= Double(maximumGIFFrames) else {
            throw RecError("GIF 超过 \(maximumGIFFrames) 帧（当前档位最长 \(Fmt.duration(Double(maximumGIFFrames) / fps))）；请选择视频导出或使用较短素材。")
        }
        let count = max(1, Int(frameCount))
        guard let dest = CGImageDestinationCreateWithURL(temp as CFURL, UTType.gif.identifier as CFString, count, nil) else {
            throw RecError("无法创建 GIF 文件")
        }
        CGImageDestinationSetProperties(dest, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        for i in 0..<count {
            try Task.checkCancellation()
            let t = Double(i) / fps
            let img = try await frame(t)
            // GIF 的时间单位是百分之一秒；以累计时间取整，避免长片每帧四舍五入累积误差。
            let end = min(duration, Double(i + 1) / fps)
            let delay = max(0.02, ((end * 100).rounded() - (t * 100).rounded()) / 100)
            autoreleasepool {
                CGImageDestinationAddImage(dest, img, [kCGImagePropertyGIFDictionary: [
                    kCGImagePropertyGIFUnclampedDelayTime: delay, kCGImagePropertyGIFDelayTime: delay,
                ]] as CFDictionary)
            }
            if i % 8 == 0 { await MainActor.run { progress(Double(i + 1) / Double(count + 1)) } }
        }
        try Task.checkCancellation()
        guard CGImageDestinationFinalize(dest) else { throw RecError("GIF 生成失败") }
    }

    static func compressedBitrate(width: Int, height: Int) -> Double {
        min(max(Double(width) * Double(height) * 0.75, 300_000), 8_000_000)
    }

    // MARK: 缩略图、波形

    static func thumbnails(_ url: URL, count: Int, height: CGFloat) async -> [CGImage] {
        let asset = AVURLAsset(url: url)
        guard let d = try? await asset.load(.duration).seconds, d > 0 else { return [] }
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: height * 3, height: height)
        var out: [CGImage] = []
        for i in 0..<count {
            let t = CMTime(seconds: d * (Double(i) + 0.5) / Double(count), preferredTimescale: 600)
            if let img = try? await gen.image(at: t).image { out.append(img) }
        }
        return out
    }

    static func waveform(_ url: URL, bins: Int) -> [Float] {
        guard let file = try? AVAudioFile(forReading: url) else { return [] }
        let total = file.length
        guard total > 0 else { return [] }
        let per = max(1, Int(total) / bins)
        let fmt = file.processingFormat
        guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(per)) else { return [] }
        var result: [Float] = []
        for _ in 0..<bins {
            do { try file.read(into: buf, frameCount: AVAudioFrameCount(per)) } catch { break }
            guard buf.frameLength > 0, let ch = buf.floatChannelData else { break }
            var peak: Float = 0
            for i in 0..<Int(buf.frameLength) { peak = max(peak, abs(ch[0][i])) }
            result.append(peak)
        }
        let m = max(result.max() ?? 1, 0.01)
        return result.map { $0 / m }
    }

    static func duration(_ url: URL) async -> Double {
        (try? await AVURLAsset(url: url).load(.duration).seconds) ?? 0
    }

    static func videoSize(_ url: URL) async -> CGSize {
        guard let t = try? await AVURLAsset(url: url).loadTracks(withMediaType: .video).first,
              let s = try? await t.load(.naturalSize) else { return .zero }
        return s
    }
}

// MARK: - 录音编码：mp3（LAME）/ m4a（AAC、ALAC）/ wav

enum AudioEncoder {
    static func encode(_ src: URL, to dst: URL, format: AudioFormat, quality: AudioQuality) throws {
        let input = try AVAudioFile(forReading: src)
        let fmt = input.processingFormat
        Log.write("录音编码：源 \(fmt) → \(format.rawValue)")
        try? FileManager.default.removeItem(at: dst)
        // 降噪开启时麦克风给出 7~9 声道（第 0 声道是处理后的人声），这种情况只取单声道
        let channels: AVAudioChannelCount = fmt.channelCount > 2 ? 1 : fmt.channelCount
        switch format {
        case .mp3:
            try encodeMP3(input, to: dst, bitrate: quality == .standard ? 128 : quality == .high ? 192 : 320)
        case .m4a:
            var settings: [String: Any] = [AVSampleRateKey: fmt.sampleRate, AVNumberOfChannelsKey: channels]
            if quality == .lossless {
                settings[AVFormatIDKey] = kAudioFormatAppleLossless
                settings[AVEncoderBitDepthHintKey] = 24
            } else {
                settings[AVFormatIDKey] = kAudioFormatMPEG4AAC
                settings[AVEncoderBitRateKey] = (quality == .standard ? 64_000 : 128_000) * Int(channels)
            }
            try copy(input, to: try AVAudioFile(forWriting: dst, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false))
        case .wav:
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: fmt.sampleRate, AVNumberOfChannelsKey: channels,
                AVLinearPCMBitDepthKey: quality == .lossless ? 24 : 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ]
            try copy(input, to: try AVAudioFile(forWriting: dst, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false))
        }
    }

    /// 读源文件 → 转成目标文件的处理格式（声道数可能不同）→ 写入
    private static func copy(_ input: AVAudioFile, to output: AVAudioFile) throws {
        let chunk: AVAudioFrameCount = 32768
        let inFmt = input.processingFormat, outFmt = output.processingFormat
        guard let inBuf = AVAudioPCMBuffer(pcmFormat: inFmt, frameCapacity: chunk) else { return }
        input.framePosition = 0
        if inFmt == outFmt {
            while input.framePosition < input.length {
                try input.read(into: inBuf, frameCount: chunk)
                if inBuf.frameLength == 0 { break }
                try output.write(from: inBuf)
            }
            return
        }
        guard let conv = AVAudioConverter(from: inFmt, to: outFmt),
              let outBuf = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: chunk) else { throw RecError("无法转换声音格式") }
        if inFmt.channelCount > outFmt.channelCount {
            // 多声道麦克风：只取前面的声道
            conv.channelMap = (0..<Int(outFmt.channelCount)).map { NSNumber(value: $0) }
        }
        while input.framePosition < input.length {
            try input.read(into: inBuf, frameCount: chunk)
            if inBuf.frameLength == 0 { break }
            try conv.convert(to: outBuf, from: inBuf)
            try output.write(from: outBuf)
        }
    }

    private static func encodeMP3(_ input: AVAudioFile, to dst: URL, bitrate: Int32) throws {
        let fmt = input.processingFormat
        let channels = fmt.channelCount > 2 ? 1 : Int(fmt.channelCount)
        guard let gf = lame_init() else { throw RecError("mp3 编码器初始化失败") }
        defer { lame_close(gf) }
        lame_set_in_samplerate(gf, Int32(fmt.sampleRate))
        lame_set_num_channels(gf, Int32(channels))
        lame_set_brate(gf, bitrate)
        lame_set_quality(gf, 2)
        if channels == 1 { lame_set_mode(gf, MONO) }
        guard lame_init_params(gf) >= 0 else { throw RecError("mp3 参数错误") }

        FileManager.default.createFile(atPath: dst.path, contents: nil)
        guard let fh = try? FileHandle(forWritingTo: dst) else { throw RecError("无法写入 mp3 文件") }
        defer { try? fh.close() }

        let chunk: AVAudioFrameCount = 8192
        guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: chunk) else { return }
        var mp3 = [UInt8](repeating: 0, count: Int(Double(chunk) * 1.25) + 7200)
        input.framePosition = 0
        while input.framePosition < input.length {
            try input.read(into: buf, frameCount: chunk)
            let n = Int32(buf.frameLength)
            if n == 0 { break }
            guard let ch = buf.floatChannelData else { break }
            let left = ch[0], right = channels > 1 ? ch[1] : ch[0]
            let written = lame_encode_buffer_ieee_float(gf, left, right, n, &mp3, Int32(mp3.count))
            if written > 0 { fh.write(Data(mp3[0..<Int(written)])) }
        }
        let tail = lame_encode_flush(gf, &mp3, Int32(mp3.count))
        if tail > 0 { fh.write(Data(mp3[0..<Int(tail)])) }
    }
}
