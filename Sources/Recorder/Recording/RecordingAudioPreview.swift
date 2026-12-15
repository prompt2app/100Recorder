import AppKit
import AVFoundation
import Combine
@preconcurrency import ScreenCaptureKit

struct RecordingAudioInput: Equatable {
    let isGIF: Bool
    let microphone: Bool
    let micUID: String?
    let systemSound: Bool

    init(_ p: Prefs) {
        isGIF = p.videoFormat == .gif
        microphone = !isGIF && p.micEnabled
        micUID = microphone ? p.micID : nil
        systemSound = !isGIF && p.recordSystemAudio
    }
}

enum RecordingAudioTrack: CaseIterable, Hashable {
    case microphone, system

    var title: String { self == .microphone ? "麦克风" : "电脑声音" }
    var output: SCStreamOutputType { self == .microphone ? .microphone : .audio }
}

/// 显式试音，PCM 只存在内存中。跨选区保留释放状态，防止刚退出时新流与旧流并发。
final class RecordingAudioPreview: ObservableObject {
    static let shared = RecordingAudioPreview()

    @Published private(set) var capturing = false
    @Published private(set) var playing: RecordingAudioTrack?
    @Published private(set) var status: String?
    @Published private(set) var available: [RecordingAudioTrack] = []

    private var task: Task<Void, Never>?
    private var clips: [RecordingAudioTrack: AVAudioPCMBuffer] = [:]
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var playbackObserver: NSObjectProtocol?
    private var cancelled = false

    var blocksRecording: Bool { capturing || playing != nil }

    func start(input: RecordingAudioInput, displayID: CGDirectDisplayID) {
        guard task == nil, !input.isGIF, input.microphone || input.systemSound else { return }
        reset()
        cancelled = false
        capturing = true
        status = "准备试音…"
        task = Task { @MainActor [weak self] in
            var result: [RecordingAudioTrack: AVAudioPCMBuffer] = [:]
            var message: String?
            do {
                result = try await Self.capture(input, displayID: displayID) { seconds in
                    guard self?.cancelled == false else { return }
                    self?.status = "试音中，剩余 \(seconds) 秒"
                }
                let missing = [input.microphone ? RecordingAudioTrack.microphone : nil,
                               input.systemSound ? RecordingAudioTrack.system : nil]
                    .compactMap { $0 }.filter { result[$0] == nil }.map(\.title)
                if result.isEmpty { message = "没收到音频，请检查设备或播放电脑声音。" }
                else if missing.isEmpty { message = "试音完成。可分别回听；片段不会保存。" }
                else { message = "未收到\(missing.joined(separator: "、"))，可回听其他音轨。" }
            } catch is CancellationError {
                // 取消不显示错误，也不保留未完成片段。
            } catch {
                message = "试音失败：\(error.localizedDescription)"
            }
            guard let self else { return }
            if !self.cancelled {
                self.clips = result
                self.available = RecordingAudioTrack.allCases.filter { result[$0] != nil }
                self.status = message
            } else {
                self.status = nil
            }
            self.task = nil
            self.capturing = false
        }
    }

    func reset() {
        cancelled = true
        task?.cancel()
        stopPlayback()
        available = []
        clips = [:]
        status = capturing ? "正在结束试音…" : nil
    }

    func play(_ track: RecordingAudioTrack) {
        guard !capturing, let clip = clips[track] else { return }
        if playing == track { stopPlayback(); return }
        status = "试音完成。可分别回听；片段不会保存。"
        playing = track
        releasePlayer()
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: clip.format)
        do {
            try engine.start()
            self.engine = engine
            self.player = player
            playbackObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
            ) { [weak self, weak player] _ in
                guard let self, let player, self.player === player else { return }
                self.reset()
            }
            player.scheduleBuffer(clip, completionCallbackType: .dataPlayedBack) { [weak self, weak player] _ in
                DispatchQueue.main.async {
                    guard let self, let player, self.player === player else { return }
                    self.stopPlayback()
                }
            }
            player.play()
        } catch {
            engine.stop()
            playing = nil
            status = "无法播放试听音频：\(error.localizedDescription)"
        }
    }

    private func stopPlayback() {
        releasePlayer()
        if playing != nil { playing = nil }
    }

    private func releasePlayer() {
        if let playbackObserver { NotificationCenter.default.removeObserver(playbackObserver) }
        playbackObserver = nil
        let stoppedPlayer = player
        player = nil
        stoppedPlayer?.stop()
        engine?.stop()
        engine = nil
    }

    deinit {
        task?.cancel()
        if let playbackObserver { NotificationCenter.default.removeObserver(playbackObserver) }
        player?.stop()
        engine?.stop()
    }

    @MainActor
    private static func capture(_ input: RecordingAudioInput, displayID: CGDirectDisplayID,
                                onTick: (Int) -> Void) async throws -> [RecordingAudioTrack: AVAudioPCMBuffer] {
        try Task.checkCancellation()
        guard CGPreflightScreenCaptureAccess() else {
            throw RecError("请先在系统设置中允许屏幕与系统音频录制。")
        }
        if input.microphone {
            let access = AVCaptureDevice.authorizationStatus(for: .audio)
            let allowed: Bool
            if access == .notDetermined { allowed = await AVCaptureDevice.requestAccess(for: .audio) }
            else { allowed = access == .authorized }
            try Task.checkCancellation()
            guard allowed else { throw RecError("请先在系统设置中允许麦克风访问，或关闭麦克风后重试。") }
            let hasMic = input.micUID.map { uid in Devices.microphones().contains { $0.uniqueID == uid } }
                ?? (Devices.defaultMicrophone() != nil)
            guard hasMic else { throw RecError("所选麦克风不可用，请重新选择。") }
        }
        try Task.checkCancellation()
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        try Task.checkCancellation()
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw RecError("所选显示器不可用，请重选范围。")
        }
        let cfg = SCStreamConfiguration()
        // 系统要求显示器过滤器，但试音流只注册音频输出，不接收任何画面帧。
        cfg.width = 2
        cfg.height = 2
        cfg.showsCursor = false
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        ScreenRecorder.configureAudio(cfg, systemSound: input.systemSound,
                                      microphone: input.microphone, micUID: input.micUID)
        let receiver = PreviewReceiver()
        let stream = SCStream(filter: SCContentFilter(display: display, excludingWindows: []),
                              configuration: cfg, delegate: receiver)
        var added: [SCStreamOutputType] = []
        defer {
            for type in added { try? stream.removeStreamOutput(receiver, type: type) }
        }
        func add(_ track: RecordingAudioTrack) throws {
            try stream.addStreamOutput(receiver, type: track.output, sampleHandlerQueue: receiver.queue)
            added.append(track.output)
        }
        if input.microphone { try add(.microphone) }
        if input.systemSound { try add(.system) }
        try Task.checkCancellation()
        do {
            try await stream.startCapture()
            let clock = ContinuousClock()
            let end = clock.now + .seconds(5)
            var remaining = 0
            while clock.now < end {
                try Task.checkCancellation()
                if let error = receiver.failure { throw error }
                let duration = clock.now.duration(to: end).components
                let current = max(1, Int(duration.seconds) + (duration.attoseconds > 0 ? 1 : 0))
                if current != remaining { onTick(current); remaining = current }
                try await clock.sleep(until: min(clock.now + .milliseconds(100), end))
            }
        } catch {
            _ = receiver.finish()
            try? await stream.stopCapture()
            throw error
        }
        let clips = receiver.finish()
        try await stream.stopCapture()
        try Task.checkCancellation()
        if let error = receiver.failure { throw error }
        return clips
    }
}

/// 缓冲区只由采集队列处理；每轨最多累计五秒，停止后再交给播放端。
private final class PreviewReceiver: NSObject, SCStreamOutput, SCStreamDelegate {
    let queue = DispatchQueue(label: "recorder.audio-preview")
    private var receiving = true
    private var buffers: [RecordingAudioTrack: AVAudioPCMBuffer] = [:]
    private var error: Error?

    var failure: Error? { queue.sync { error } }

    func finish() -> [RecordingAudioTrack: AVAudioPCMBuffer] {
        queue.sync {
            receiving = false
            let result = buffers
            buffers.removeAll()
            return result
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async { if self.receiving { self.error = error } }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        let track: RecordingAudioTrack
        switch type {
        case .audio: track = .system
        case .microphone: track = .microphone
        default: return
        }
        guard receiving, sb.isValid, sb.numSamples > 0,
              var asbd = sb.formatDescription?.audioStreamBasicDescription,
              asbd.mFormatID == kAudioFormatLinearPCM, asbd.mSampleRate > 0,
              asbd.mChannelsPerFrame > 0,
              let source = AVAudioFormat(streamDescription: &asbd),
              let target = AVAudioFormat(standardFormatWithSampleRate: source.sampleRate, channels: source.channelCount)
        else { return }
        // 设备中途改变格式时，不混接不同采样率或声道布局的片段。
        if let existing = buffers[track], !existing.format.isEqual(target) { return }
        let capacity = AVAudioFrameCount(source.sampleRate * 5)
        let used = buffers[track]?.frameLength ?? 0
        let frames = min(AVAudioFrameCount(sb.numSamples), capacity - used)
        guard frames > 0, let pcm = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: frames) else { return }
        pcm.frameLength = frames
        guard (try? sb.copyPCMData(fromRange: 0..<Int(frames), into: pcm.mutableAudioBufferList)) != nil else { return }
        let converted: AVAudioPCMBuffer
        if source.commonFormat == .pcmFormatFloat32 && !source.isInterleaved {
            converted = pcm
        } else {
            guard let converter = AVAudioConverter(from: source, to: target),
                  let buf = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: frames),
                  (try? converter.convert(to: buf, from: pcm)) != nil else { return }
            converted = buf
        }
        guard let clip = buffers[track] ?? AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity),
              converted.frameLength > 0, let src = converted.floatChannelData else { return }
        clip.frameLength = used + converted.frameLength
        guard let dst = clip.floatChannelData else { return }
        for channel in 0..<Int(target.channelCount) {
            dst[channel].advanced(by: Int(used)).update(from: src[channel], count: Int(converted.frameLength))
        }
        buffers[track] = clip
    }
}

