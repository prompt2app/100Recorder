import AVFoundation
import MediaToolbox
import Synchronization

/// 录后预览、导出共用同一条浮点 PCM 增益和峰值保护曲线。
enum VideoAudioGain {
    static let range = 0.0...12.0

    static func normalized(_ decibels: Double) -> Double {
        decibels.isFinite ? min(max(decibels, range.lowerBound), range.upperBound) : 0
    }

    static func multiplier(_ decibels: Double) -> Float {
        Float(pow(10, normalized(decibels) / 20))
    }

    static let readerSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVLinearPCMBitDepthKey: 32,
        AVLinearPCMIsFloatKey: true,
        AVLinearPCMIsBigEndianKey: false,
        AVLinearPCMIsNonInterleaved: false,
    ]

    /// 为叠加的启用音轨留余量；-1 dBFS 也给 AAC 重建峰值留少量空间。
    static func ceiling(activeTracks: Int) -> Float { 0.89125 / Float(max(1, activeTracks)) }

    private static func supports(_ format: AudioStreamBasicDescription) -> Bool {
        let flags = format.mFormatFlags
        let nonInterleaved = flags & kAudioFormatFlagIsNonInterleaved != 0
        return format.mFormatID == kAudioFormatLinearPCM && flags & kAudioFormatFlagIsFloat != 0
            && flags & kAudioFormatFlagIsBigEndian == 0 && format.mBitsPerChannel == 32
            && format.mChannelsPerFrame > 0
            && Int(format.mBytesPerFrame) == (nonInterleaved ? 1 : Int(format.mChannelsPerFrame)) * MemoryLayout<Float>.size
    }

    static func apply(to list: UnsafeMutablePointer<AudioBufferList>, frames: Int,
                      multiplier: Float, ceiling: Float) {
        guard multiplier > 1, frames > 0 else { return }
        let buffers = UnsafeMutableAudioBufferListPointer(list)
        guard !buffers.isEmpty else { return }
        for buffer in buffers {
            guard buffer.mNumberChannels > 0, buffer.mData != nil,
                  Int(buffer.mDataByteSize) / MemoryLayout<Float>.size / Int(buffer.mNumberChannels) >= frames else { return }
        }
        let knee = ceiling * 0.75
        let room = ceiling - knee
        for frame in 0..<frames {
            var peak: Float = 0
            for buffer in buffers {
                let data = buffer.mData!.assumingMemoryBound(to: Float.self)
                let channels = Int(buffer.mNumberChannels)
                for channel in 0..<channels {
                    let sample = data[frame * channels + channel]
                    if sample.isFinite { peak = max(peak, abs(sample)) }
                }
            }
            let target = peak * multiplier
            let factor: Float
            if target > knee {
                // 连续软拐点，按帧对各声道使用同一系数，避免峰值处改变立体声像。
                let limited = ceiling - (room * room) / (room + (target - knee))
                factor = limited / peak
            } else {
                factor = multiplier
            }
            for buffer in buffers {
                let data = buffer.mData!.assumingMemoryBound(to: Float.self)
                let channels = Int(buffer.mNumberChannels)
                for channel in 0..<channels {
                    let index = frame * channels + channel
                    let sample = data[index]
                    data[index] = sample.isFinite ? sample * factor : 0
                }
            }
        }
    }

    /// Reader 有时将 edit list 中的初始空隙解码成零；丢弃这些合成帧，不移动原始时标。
    static func droppingPadding(_ sample: CMSampleBuffer, before start: CMTime) throws -> CMSampleBuffer? {
        let pts = sample.presentationTimeStamp
        guard start.isNumeric, pts.isNumeric, pts < start, sample.numSamples > 0,
              let stream = sample.formatDescription?.audioStreamBasicDescription,
              let rate = CMTimeScale(exactly: stream.mSampleRate), rate > 0 else { return sample }
        let trim = CMTimeConvertScale(start - pts, timescale: rate, method: .roundTowardPositiveInfinity).value
        guard trim > 0 else { return sample }
        guard trim < sample.numSamples else { return nil }
        var trimmed: CMSampleBuffer?
        let range = CFRange(location: Int(trim), length: sample.numSamples - Int(trim))
        try check(CMSampleBufferCopySampleBufferForRange(allocator: kCFAllocatorDefault, sampleBuffer: sample,
                                                        sampleRange: range, sampleBufferOut: &trimmed))
        guard let trimmed else { throw RecError("无法保留原片的音轨起始空隙") }
        return trimmed
    }

    /// Reader 允许返回共享数据；先复制到自己拥有的 PCM，再用原始样本时序重新封装。
    static func rendered(_ sample: CMSampleBuffer, multiplier: Float, ceiling: Float) throws -> CMSampleBuffer {
        guard multiplier > 1, sample.numSamples > 0 else { return sample }
        guard let description = sample.formatDescription,
              let stream = description.audioStreamBasicDescription, supports(stream),
              let frames = Int32(exactly: sample.numSamples),
              let pcm = AVAudioPCMBuffer(pcmFormat: AVAudioFormat(cmAudioFormatDescription: description),
                                         frameCapacity: AVAudioFrameCount(frames)) else {
            throw RecError("无法处理原片的音频采样格式")
        }
        pcm.frameLength = AVAudioFrameCount(frames)
        try check(CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: frames, into: pcm.mutableAudioBufferList))
        apply(to: pcm.mutableAudioBufferList, frames: Int(frames), multiplier: multiplier, ceiling: ceiling)
        let timing = try sample.sampleTimingInfos()
        let sizes = try sample.sampleSizes()
        var result: CMSampleBuffer?
        try check(CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false,
                                      makeDataReadyCallback: nil, refcon: nil, formatDescription: description,
                                      sampleCount: sample.numSamples, sampleTimingEntryCount: timing.count,
                                      sampleTimingArray: timing, sampleSizeEntryCount: sizes.count,
                                      sampleSizeArray: sizes, sampleBufferOut: &result))
        guard let result else { throw RecError("无法封装放大后的音频") }
        try check(CMSampleBufferSetDataBufferFromAudioBufferList(result, blockBufferAllocator: kCFAllocatorDefault,
                                                               blockBufferMemoryAllocator: kCFAllocatorDefault,
                                                               flags: 0, bufferList: pcm.audioBufferList))
        for mode in [kCMAttachmentMode_ShouldPropagate, kCMAttachmentMode_ShouldNotPropagate] {
            if let attachments = CMCopyDictionaryOfAttachments(allocator: kCFAllocatorDefault, target: sample,
                                                              attachmentMode: mode) {
                CMSetAttachments(result, attachments: attachments, attachmentMode: mode)
            }
        }
        try check(CMSampleBufferSetDataReady(result))
        if sample.outputPresentationTimeStamp != result.outputPresentationTimeStamp {
            try check(CMSampleBufferSetOutputPresentationTimeStamp(result, newValue: sample.outputPresentationTimeStamp))
        }
        return result
    }

    private static func check(_ status: OSStatus) throws {
        guard status == noErr else { throw RecError("无法处理视频音频（\(status)）") }
    }

    /// 滑块仅更新原子值，不在播放中反复替换 audioMix；音频线程无需上锁或访问界面状态。
    final class LiveGain: Sendable {
        private let gainBits = Atomic<UInt32>(Float(1).bitPattern)
        var multiplier: Float { Float(bitPattern: gainBits.load(ordering: .relaxed)) }
        func set(_ decibels: Double) {
            gainBits.store(VideoAudioGain.multiplier(decibels).bitPattern, ordering: .relaxed)
        }
    }

    struct Track {
        let assetTrack: AVAssetTrack
        let enabled: Bool
    }

    static func mix(tracks: [Track], gain: LiveGain, selected: Set<CMPersistentTrackID>? = nil) throws -> AVAudioMix {
        let mixedTracks = tracks.filter(\.enabled).count
        let mix = AVMutableAudioMix()
        mix.inputParameters = try tracks.map { track in
            let id = track.assetTrack.trackID
            let parameters = AVMutableAudioMixInputParameters(track: track.assetTrack)
            let audible = selected?.contains(id) ?? track.enabled
            let volume = audible ? 1 / Float(max(1, selected?.count ?? 1)) : 0
            parameters.setVolume(volume, at: .zero)
            if audible {
                parameters.audioTapProcessor = try makeTap(gain: gain, ceiling: ceiling(activeTracks: track.enabled ? mixedTracks : 1))
            }
            return parameters
        }
        return mix
    }

    private final class TapContext {
        let gain: LiveGain
        let ceiling: Float
        var supported = false  // 仅由此 Tap 的 prepare/process 回调使用。
        init(gain: LiveGain, ceiling: Float) { self.gain = gain; self.ceiling = ceiling }
    }

    private static func makeTap(gain: LiveGain, ceiling: Float) throws -> MTAudioProcessingTap {
        let context = TapContext(gain: gain, ceiling: ceiling)
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: Unmanaged.passUnretained(context).toOpaque(),
            init: { _, clientInfo, storage in
                guard let clientInfo else { return }
                storage.pointee = Unmanaged<TapContext>.fromOpaque(clientInfo).retain().toOpaque()
            },
            finalize: { tap in Unmanaged<TapContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release() },
            prepare: { tap, _, format in
                let state = Unmanaged<TapContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                state.supported = VideoAudioGain.supports(format.pointee)
            },
            unprepare: nil,
            process: { tap, requested, _, buffers, actual, flags in
                let status = MTAudioProcessingTapGetSourceAudio(tap, requested, buffers, flags, nil, actual)
                guard status == noErr else { actual.pointee = 0; return }
                let state = Unmanaged<TapContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                guard state.supported else { return }
                VideoAudioGain.apply(to: buffers, frames: actual.pointee, multiplier: state.gain.multiplier, ceiling: state.ceiling)
            }
        )
        var tap: MTAudioProcessingTap?
        try withExtendedLifetime(context) {
            try check(MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PreEffects, &tap))
        }
        guard let tap else { throw RecError("无法创建音频预览处理器") }
        return tap
    }
}
