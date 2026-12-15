import AVFoundation
import CryptoKit
import ImageIO

/// 给 --selftest-video-effects 使用的合成素材测试，不需要录屏、麦克风或真实用户文件。
enum VideoAudioGainSelfTest {
    struct Result {
        let name: String
        let passed: Bool
        let detail: String
    }

    static func run() async throws -> [Result] {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("recorder-gain-test-\(UUID())", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let source = dir.appendingPathComponent("source.mov")
        try await makeSource(source)
        defer {
            for file in [source, dir.appendingPathComponent("boost.mov"), dir.appendingPathComponent("boost.mp4"),
                         dir.appendingPathComponent("unchanged.mov"), dir.appendingPathComponent("disabled.mov"),
                         dir.appendingPathComponent("disabled-out.mov")] {
                try? fm.removeItem(at: VideoSidecar.location("video-audio-roles", for: file))
            }
        }
        let originalHash = try SHA256.hash(data: Data(contentsOf: source))
        let asset = AVURLAsset(url: source)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard tracks.count == 2 else { throw RecError("合成素材没有生成两条音轨") }
        let roles = VideoAudioTracks(microphone: tracks[0].trackID, system: tracks[1].trackID)
        try roles.save(for: source)
        let originals = try tracks.map { try measure(asset, tracks: [$0]) }
        var originalRanges: [CMTimeRange] = []
        for track in tracks { originalRanges.append(try await audibleRange(of: track)) }
        guard originals[0].channels == 1, originals[1].channels == 2,
              abs(originals[0].start - 0.2) < 0.03, abs(originals[1].start - 0.42) < 0.03,
              originals.allSatisfy({ $0.rms.first ?? 0 > 0.03 && $0.peak > 0.6 }) else {
            throw RecError("合成素材音量、声道或起始时间不符合预期：\(originals)")
        }

        let gain = VideoAudioGain.LiveGain()
        let mixTracks = tracks.map { VideoAudioGain.Track(assetTrack: $0, enabled: true) }
        let preview = try VideoAudioGain.mix(tracks: mixTracks, gain: gain, selected: [tracks[0].trackID])
        let reference = try measure(asset, tracks: tracks, mix: preview)
        gain.set(6)
        let tapped = try measure(asset, tracks: tracks, mix: preview)
        let tapRatio = tapped.rms[0] / reference.rms[0]
        gain.set(0)
        let restored = try measure(asset, tracks: tracks, mix: preview)
        let nativeMix = try VideoAudioGain.mix(tracks: mixTracks, gain: gain)
        gain.set(12)
        let summed = try measure(asset, tracks: tracks, mix: nativeMix)
        var results = [
            Result(name: "旧稿默认原音", passed: try JSONDecoder().decode(VideoDraft.self, from: Data("{\"automaticZoom\":[],\"manualZoom\":[],\"subtitles\":[]}".utf8)).effectiveAudioGainDB == 0, detail: "缺少增益字段"),
            Result(name: "预览 Tap 增益、峰值与恢复", passed: abs(tapRatio - 1.995) < 0.05 && tapped.peak < 0.46 && abs(restored.rms[0] - reference.rms[0]) < 0.0001 && summed.peak < 0.90,
                   detail: "选轨 +6 dB 振幅比 \(tapRatio)，单轨峰值 \(tapped.peak)，双轨 +12 dB 叠加峰值 \(summed.peak)"),
        ]
        let unchanged = dir.appendingPathComponent("unchanged.mov")
        try await VideoComposition.export(source: source, to: unchanged, draft: .empty)
        let fastPath = try SHA256.hash(data: Data(contentsOf: unchanged)) == originalHash
        results.append(Result(name: "0 dB 保持透传快路径", passed: fastPath, detail: "文件散列一致"))
        var draft = VideoDraft.empty
        draft.audioGainDB = 6
        for ext in ["mov", "mp4"] {
            let target = dir.appendingPathComponent("boost.\(ext)")
            try await VideoComposition.export(source: source, to: target, draft: draft, compressed: ext == "mp4")
            let export = AVURLAsset(url: target)
            let exportTracks = try await export.loadTracks(withMediaType: .audio)
            let mapped = VideoAudioTracks.load(for: target)
            var exportStats: [Statistics] = []
            var valid = exportTracks.count == 2 && mapped?.microphone == exportTracks.first?.trackID
                && mapped?.system == exportTracks.last?.trackID
            var ratios: [Float] = []
            for (index, track) in exportTracks.enumerated() where index < originals.count {
                let before = originals[index]
                let after = try measure(export, tracks: [track])
                let channelRatios = zip(after.rms, before.rms).map(/)
                ratios += channelRatios
                exportStats.append(after)
                let enabled = try await track.load(.isEnabled)
                let formats = try await track.load(.formatDescriptions)
                let range = try await audibleRange(of: track)
                valid = valid && enabled && formats.first?.mediaSubType.rawValue == kAudioFormatMPEG4AAC
                    && abs(originalRanges[index].start.seconds - range.start.seconds) < 0.002
                    && abs(originalRanges[index].end.seconds - range.end.seconds) < 0.002
                    && before.channels == after.channels && abs(before.start - after.start) < 0.025
                    && abs(before.end - after.end) < 0.025 && channelRatios.allSatisfy { abs($0 - 1.995) < 0.15 }
                    && after.peak < 0.58
            }
            results.append(Result(name: "\(ext.uppercased()) 双轨增益、声道、角色和时序", passed: valid,
                                  detail: "振幅比 \(ratios)，PCM 峰值 \(exportStats.map(\.peak))，音轨区间 \(exportStats.map { [$0.start, $0.end] })"))
        }
        let disabled = dir.appendingPathComponent("disabled.mov")
        try await makeSource(disabled, systemEnabled: false)
        let disabledTarget = dir.appendingPathComponent("disabled-out.mov")
        try await VideoComposition.export(source: disabled, to: disabledTarget, draft: draft)
        let disabledOutput = AVURLAsset(url: disabledTarget)
        let disabledTracks = try await disabledOutput.loadTracks(withMediaType: .audio)
        var enabledStates: [Bool] = []
        for track in disabledTracks { enabledStates.append(try await track.load(.isEnabled)) }
        results.append(Result(name: "保留禁用音轨状态", passed: enabledStates == [true, false], detail: "启用状态 \(enabledStates)"))

        let gif = dir.appendingPathComponent("silent.gif")
        _ = try await MediaTools.makeGIF(from: source, to: gif, fps: 10, maxWidth: 128, draft: draft)
        let image = CGImageSourceCreateWithURL(gif as CFURL, nil)
        results.append(Result(name: "GIF 导出仍为无声图像", passed: image.map { CGImageSourceGetCount($0) > 1 } ?? false, detail: "增益设置不影响 GIF 编码"))

        let cancelledURL = dir.appendingPathComponent("cancelled.mp4")
        let cancellation = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await VideoComposition.export(source: source, to: cancelledURL, draft: draft)
        }
        var didCancel = false
        do { try await cancellation.value } catch is CancellationError { didCancel = true }
        var refusedOverwrite = false
        do { try await VideoComposition.export(source: source, to: source, draft: draft, replaceExisting: true) }
        catch { refusedOverwrite = true }
        let intact = try SHA256.hash(data: Data(contentsOf: source)) == originalHash
        results.append(Result(name: "取消与原片保护", passed: didCancel && !fm.fileExists(atPath: cancelledURL.path) && refusedOverwrite && intact,
                              detail: "取消未写目标，拒绝覆盖原片，原片散列未变"))
        return results
    }

    private static func audibleRange(of track: AVAssetTrack) async throws -> CMTimeRange {
        try await track.load(.segments).first { !$0.isEmpty }?.timeMapping.target ?? .invalid
    }

    private struct Statistics {
        let channels: Int
        let rms: [Float]
        let peak: Float
        let start: Double
        let end: Double
    }

    private static func measure(_ asset: AVAsset, tracks: [AVAssetTrack], mix: AVAudioMix? = nil) throws -> Statistics {
        let reader = try AVAssetReader(asset: asset)
        let output: AVAssetReaderOutput
        if let mix {
            let tapped = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: VideoAudioGain.readerSettings)
            tapped.audioMix = mix
            output = tapped
        } else {
            output = AVAssetReaderTrackOutput(track: tracks[0], outputSettings: VideoAudioGain.readerSettings)
        }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? RecError("无法读取音频自测素材") }
        var sums: [Double] = [], count = 0, peak: Float = 0
        var start = Double.infinity, end = 0.0
        while let sample = output.copyNextSampleBuffer() {
            guard let desc = sample.formatDescription else { throw RecError("音频自测采样格式缺失") }
            let format = AVAudioFormat(cmAudioFormatDescription: desc)
            let frames = sample.numSamples
            let channels = Int(format.channelCount)
            guard format.isInterleaved, let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else {
                throw RecError("音频自测无法分配 PCM")
            }
            pcm.frameLength = AVAudioFrameCount(frames)
            guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(frames), into: pcm.mutableAudioBufferList) == 0,
                  let floats = pcm.mutableAudioBufferList.pointee.mBuffers.mData?.assumingMemoryBound(to: Float.self) else {
                throw RecError("音频自测无法取得 PCM")
            }
            if sums.isEmpty { sums = [Double](repeating: 0, count: channels) }
            let pts = sample.presentationTimeStamp.seconds
            // Reader 可把容器 edit list 的起始空隙输出为静音，按首个有效信号检查相对偏移。
            end = max(end, pts + Double(frames) / format.sampleRate)
            for frame in 0..<frames {
                let time = pts + Double(frame) / format.sampleRate
                let measureRMS = time >= 0.6 && time < 0.8
                for channel in 0..<channels {
                    let value = floats[frame * channels + channel]
                    if abs(value) > 0.025 { start = min(start, time) }
                    if measureRMS { sums[channel] += Double(value * value) }
                    peak = max(peak, abs(value))
                }
                if measureRMS { count += 1 }
            }
        }
        guard reader.status == .completed, count > 0, !sums.isEmpty else {
            throw reader.error ?? RecError("音频自测未读到有效样本")
        }
        return Statistics(channels: sums.count, rms: sums.map { Float(sqrt($0 / Double(count))) }, peak: peak, start: start, end: end)
    }

    private static func makeSource(_ url: URL, systemEnabled: Bool = true) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264,
                                                                           AVVideoWidthKey: 160, AVVideoHeightKey: 96])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 160, kCVPixelBufferHeightKey as String: 96,
        ])
        let audios = (1...2).map { channels in
            AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC,
                                                                   AVSampleRateKey: 48_000, AVNumberOfChannelsKey: channels,
                                                                   AVEncoderBitRateKey: 64_000 * channels])
        }
        audios[1].marksOutputTrackAsEnabled = systemEnabled
        for input in [video] + audios { writer.add(input) }
        guard writer.startWriting() else { throw writer.error ?? RecError("无法创建双轨测试素材") }
        writer.startSession(atSourceTime: .zero)
        var frame: CVPixelBuffer?
        guard let pool = adaptor.pixelBufferPool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &frame) == 0, let frame else {
            throw RecError("无法分配测试素材画面")
        }
        CVPixelBufferLockBaseAddress(frame, [])
        if let bytes = CVPixelBufferGetBaseAddress(frame) { memset(bytes, 80, CVPixelBufferGetDataSize(frame)) }
        CVPixelBufferUnlockBaseAddress(frame, [])
        var videoIndex = 0, audioIndex = [9_600, 20_160]
        while videoIndex < 45 || audioIndex.contains(where: { $0 < 65_280 }) {
            guard writer.status == .writing else { throw writer.error ?? RecError("双轨测试素材写入中断") }
            var advanced = false
            if videoIndex < 45, video.isReadyForMoreMediaData {
                guard adaptor.append(frame, withPresentationTime: CMTime(value: Int64(videoIndex), timescale: 30)) else {
                    throw writer.error ?? RecError("无法写入双轨测试素材的画面")
                }
                videoIndex += 1
                advanced = true
                if videoIndex == 45 { video.markAsFinished() }
            }
            for index in audios.indices where audioIndex[index] < 65_280 && audios[index].isReadyForMoreMediaData {
                let sample = try makeTone(channels: index + 1, offset: audioIndex[index])
                guard audios[index].append(sample) else { throw writer.error ?? RecError("无法写入双轨测试素材的声音") }
                audioIndex[index] += sample.numSamples
                advanced = true
                if audioIndex[index] >= 65_280 { audios[index].markAsFinished() }
            }
            if !advanced { try await Task.sleep(for: .milliseconds(3)) }
        }
        writer.endSession(atSourceTime: CMTime(value: 45, timescale: 30))
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? RecError("双轨测试素材生成失败") }
    }

    private static func makeTone(channels: Int, offset: Int) throws -> CMSampleBuffer {
        let frames: AVAudioFrameCount = 480
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                         channels: AVAudioChannelCount(channels), interleaved: true),
              let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { throw RecError("无法生成测试音频") }
        pcm.frameLength = frames
        let samples = pcm.mutableAudioBufferList.pointee.mBuffers.mData!.assumingMemoryBound(to: Float.self)
        for frame in 0..<Int(frames) {
            let when = Double(offset + frame) / 48_000
            let tone = sin(2 * .pi * (channels == 1 ? 420 : 780) * when)
            let amplitude = when < 0.95 ? (channels == 1 ? 0.11 : 0.16) : 0.8
            for channel in 0..<channels { samples[frame * channels + channel] = Float(tone * amplitude / Double(channel + 1)) }
        }
        var sample: CMSampleBuffer?
        let timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000),
                                         presentationTimeStamp: CMTime(value: Int64(offset), timescale: 48_000),
                                         decodeTimeStamp: .invalid)
        guard CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false,
                                   makeDataReadyCallback: nil, refcon: nil, formatDescription: format.formatDescription,
                                   sampleCount: Int(frames), sampleTimingEntryCount: 1, sampleTimingArray: [timing],
                                   sampleSizeEntryCount: 1, sampleSizeArray: [channels * 4], sampleBufferOut: &sample) == 0,
              let sample, CMSampleBufferSetDataBufferFromAudioBufferList(sample, blockBufferAllocator: kCFAllocatorDefault,
                                                                        blockBufferMemoryAllocator: kCFAllocatorDefault,
                                                                        flags: 0, bufferList: pcm.audioBufferList) == 0,
              CMSampleBufferSetDataReady(sample) == 0 else { throw RecError("无法封装测试音频") }
        return sample
    }
}
