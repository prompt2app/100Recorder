import AVFoundation
import SwiftUI
@preconcurrency import ScreenCaptureKit

/// 录音：AVAudioEngine 录麦克风（可开降噪），可选同时用 ScreenCaptureKit 录电脑声音，录完混音后编码成目标格式
final class AudioRecorder {
    private let engine = AVAudioEngine()
    private var micFile: AVAudioFile?
    private var sys: SystemAudioCapture?
    private let micTemp = FileManager.default.temporaryDirectory.appendingPathComponent("mic_\(UUID().uuidString).caf")
    private let lock = NSLock()
    private var paused = false
    private var startDate = Date()
    private var pausedTotal: TimeInterval = 0
    private var pausedAt: Date?
    private var configObserver: NSObjectProtocol?

    var onLevel: ((Float) -> Void)?

    func start(micUID: String?, noiseReduction: Bool, systemAudio: Bool) async throws {
        // 先启动电脑声音采集：后启动会打断降噪模式下的麦克风
        if systemAudio {
            let s = SystemAudioCapture()
            do { try await s.start() } catch { Log.write("电脑声音采集启动失败：\(error)") }
            sys = s
        }
        let input = engine.inputNode
        if let micUID, let id = Devices.audioDeviceID(forUID: micUID) {
            try? input.auAudioUnit.setDeviceID(id)
        }
        if noiseReduction {
            // 系统自带的语音处理：降噪 + 回声消除
            try? input.setVoiceProcessingEnabled(true)
        }
        let fmt = input.outputFormat(forBus: 0)
        guard fmt.sampleRate > 0, fmt.channelCount > 0 else { throw RecError("没有可用的麦克风") }
        Log.write("录音输入格式：\(fmt) 降噪=\(noiseReduction)")
        // 只写第 0 声道（降噪开启时是处理后的人声），存成单声道，避免 7~9 声道格式写不进文件
        guard let mono = AVAudioFormat(standardFormatWithSampleRate: fmt.sampleRate, channels: 1) else {
            throw RecError("麦克风格式不支持")
        }
        let file = try AVAudioFile(forWriting: micTemp, settings: mono.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        micFile = file
        input.installTap(onBus: 0, bufferSize: 2048, format: fmt) { [weak self] buf, _ in
            guard let self else { return }
            self.lock.lock()
            let p = self.paused
            self.lock.unlock()
            if !p, let src = buf.floatChannelData,
               let out = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: buf.frameLength), let dst = out.floatChannelData {
                out.frameLength = buf.frameLength
                dst[0].update(from: src[0], count: Int(buf.frameLength))
                do { try file.write(from: out) } catch { Log.write("写入录音失败：\(error)") }
            }
            let l = p ? 0 : AudioMath.level(buf)
            DispatchQueue.main.async { self.onLevel?(l) }
        }
        engine.prepare()
        try engine.start()
        // 音频设备变化（插拔耳机、其他程序占用）时引擎会停，自动重启
        configObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            guard let self, !self.engine.isRunning else { return }
            Log.write("麦克风被系统打断，正在恢复")
            do { try self.engine.start() } catch { Log.write("麦克风恢复失败：\(error)") }
        }
        startDate = Date()
    }

    var elapsed: TimeInterval {
        let pausing = pausedAt.map { Date().timeIntervalSince($0) } ?? 0
        return Date().timeIntervalSince(startDate) - pausedTotal - pausing
    }

    var isPaused: Bool { paused }

    func setPaused(_ p: Bool) {
        lock.lock()
        paused = p
        lock.unlock()
        sys?.setPaused(p)
        if p { pausedAt = Date() } else if let a = pausedAt { pausedTotal += Date().timeIntervalSince(a); pausedAt = nil }
    }

    /// 停止并输出成最终文件
    func stop(to dst: URL, format: AudioFormat, quality: AudioQuality) async throws -> URL {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        micFile = nil
        var source = micTemp
        if let sys {
            let sysURL = await sys.stop()
            Log.write("电脑声音文件：\(sysURL?.path ?? "无") \(sysURL.map { Fmt.fileSize($0) } ?? 0) 字节，麦克风 \(Fmt.fileSize(micTemp)) 字节")
            if let sysURL {
                do {
                    source = try await mix(micTemp, sysURL)
                    Log.write("混音完成 \(Fmt.fileSize(source)) 字节")
                } catch { Log.write("混音失败：\(error)") }
            }
            if let sysURL { try? FileManager.default.removeItem(at: sysURL) }
        }
        try await Task.detached {
            try AudioEncoder.encode(source, to: dst, format: format, quality: quality)
        }.value
        try? FileManager.default.removeItem(at: micTemp)
        if source != micTemp { try? FileManager.default.removeItem(at: source) }
        return dst
    }

    func cancel() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        try? FileManager.default.removeItem(at: micTemp)
    }

    private func mix(_ a: URL, _ b: URL) async throws -> URL {
        let comp = AVMutableComposition()
        for u in [a, b] {
            let asset = AVURLAsset(url: u)
            guard let t = try await asset.loadTracks(withMediaType: .audio).first else { continue }
            let d = try await asset.load(.duration)
            let ct = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
            try ct?.insertTimeRange(CMTimeRange(start: .zero, duration: d), of: t, at: .zero)
        }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("mix_\(UUID().uuidString).m4a")
        guard let s = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetAppleM4A) else { throw RecError("混音失败") }
        s.outputURL = out
        s.outputFileType = .m4a
        await s.export()
        guard s.status == .completed else { throw RecError("混音失败") }
        return out
    }
}

/// 只录电脑声音
final class SystemAudioCapture: NSObject, SCStreamOutput {
    private var stream: SCStream?
    private var file: AVAudioFile?
    private let url = FileManager.default.temporaryDirectory.appendingPathComponent("sys_\(UUID().uuidString).caf")
    private let q = DispatchQueue(label: "recorder.sysaudio")
    private var paused = false

    func start() async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else { return }
        let cfg = SCStreamConfiguration()
        cfg.capturesAudio = true
        cfg.excludesCurrentProcessAudio = true
        cfg.sampleRate = 48000
        cfg.channelCount = 2
        cfg.width = 2
        cfg.height = 2
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        let s = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: cfg, delegate: nil)
        try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: q)
        try await s.startCapture()
        stream = s
    }

    func setPaused(_ p: Bool) { q.async { self.paused = p } }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, !paused, sb.isValid,
              var asbd = sb.formatDescription?.audioStreamBasicDescription,
              let fmt = AVAudioFormat(streamDescription: &asbd) else { return }
        let frames = AVAudioFrameCount(sb.numSamples)
        guard let pcm = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames) else { return }
        pcm.frameLength = frames
        guard (try? sb.copyPCMData(fromRange: 0..<sb.numSamples, into: pcm.mutableAudioBufferList)) != nil else { return }
        if file == nil {
            file = try? AVAudioFile(forWriting: url, settings: fmt.settings, commonFormat: fmt.commonFormat, interleaved: fmt.isInterleaved)
        }
        try? file?.write(from: pcm)
    }

    func stop() async -> URL? {
        try? await stream?.stopCapture()
        stream = nil
        return await withCheckedContinuation { cont in
            q.async {
                let ok = self.file != nil
                self.file = nil
                cont.resume(returning: ok ? self.url : nil)
            }
        }
    }
}

// MARK: - 录音浮窗（右上角）

final class AudioWidgetModel: ObservableObject {
    @Published var elapsed: TimeInterval = 0
    @Published var levels: [Float] = Array(repeating: 0, count: 28)
    @Published var paused = false

    func push(_ l: Float) {
        levels.removeFirst()
        levels.append(l)
    }
}

struct AudioWidgetView: View {
    @ObservedObject var m: AudioWidgetModel
    var onPause: () -> Void
    var onStop: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Circle().fill(m.paused ? Color.orange : Color(nsColor: Theme.red)).frame(width: 9, height: 9)
            Text(Fmt.duration(m.elapsed))
                .font(.system(size: 14, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white)
            HStack(spacing: 2) {
                ForEach(m.levels.indices, id: \.self) { i in
                    Capsule().fill(Color(nsColor: Theme.red))
                        .frame(width: 2.5, height: max(3, CGFloat(m.levels[i]) * 22))
                }
            }
            .frame(height: 24)
            Button(action: onPause) {
                Image(systemName: m.paused ? "play.fill" : "pause.fill").font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white).frame(width: 26, height: 26).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(m.paused ? "继续录音" : "暂停")
            Button(action: onStop) {
                Image(systemName: "stop.fill").font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color(nsColor: Theme.red)).frame(width: 26, height: 26).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("停止并保存")
        }
        .padding(.horizontal, 14)
        .frame(height: 42)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(white: 0.12).opacity(0.94)))
        .shadow(color: .black.opacity(0.3), radius: 10, y: 4)
        .padding(10)
        .fixedSize()
    }
}

/// 一次录音：快捷键开始，不弹主窗口
final class AudioSession {
    private let recorder = AudioRecorder()
    private let model = AudioWidgetModel()
    private var widget: HostingPanel<AudioWidgetView>?
    private var timer: Timer?
    private var stopping = false
    var onFinished: ((URL?, String?) -> Void)?

    func start() async throws {
        let p = Settings.shared.p
        recorder.onLevel = { [weak self] l in self?.model.push(l) }
        try await recorder.start(micUID: p.audioMicID, noiseReduction: p.noiseReduction, systemAudio: p.audioSystemSound)
        await MainActor.run {
            let w = HostingPanel(AudioWidgetView(m: model, onPause: { [weak self] in self?.togglePause() },
                                                 onStop: { [weak self] in self?.stop() }))
            w.fit()
            let vis = NSScreen.main?.visibleFrame ?? NSScreen.primary.visibleFrame
            w.setFrameOrigin(CGPoint(x: vis.maxX - w.frame.width - 8, y: vis.maxY - w.frame.height - 4))
            w.orderFrontRegardless()
            widget = w
            timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                guard let self else { return }
                self.model.elapsed = self.recorder.elapsed
                AppController.shared.statusTitle(recording: self.recorder.elapsed, paused: self.model.paused)
            }
        }
    }

    func togglePause() {
        model.paused.toggle()
        recorder.setPaused(model.paused)
    }

    func stop() {
        guard !stopping else { return }
        stopping = true
        timer?.invalidate()
        widget?.orderOut(nil)
        AppController.shared.statusTitle(recording: nil, paused: false)
        let p = Settings.shared.p
        let dst = Paths.newFile(prefix: "录音", ext: p.audioFormat.rawValue, in: URL(fileURLWithPath: p.audioFolder))
        Task {
            do {
                let url = try await recorder.stop(to: dst, format: p.audioFormat, quality: p.audioQuality)
                await MainActor.run { onFinished?(url, nil) }
            } catch {
                await MainActor.run { onFinished?(nil, error.localizedDescription) }
            }
        }
    }
}
