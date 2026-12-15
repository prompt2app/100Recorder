import AVFoundation
import SwiftUI

/// 设置页、录屏面板里的麦克风音量条
final class MicLevelMonitor: ObservableObject {
    @Published var level: Float = 0
    private var engine: AVAudioEngine?
    private var deviceUID: String?

    func start(uid: String?) {
        if engine != nil && uid == deviceUID { return }
        stop()
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                AVCaptureDevice.requestAccess(for: .audio) { ok in
                    if ok { DispatchQueue.main.async { self.start(uid: uid) } }
                }
            }
            return
        }
        deviceUID = uid
        let e = AVAudioEngine()
        let input = e.inputNode
        if let uid, let id = Devices.audioDeviceID(forUID: uid) {
            try? input.auAudioUnit.setDeviceID(id)
        }
        let fmt = input.outputFormat(forBus: 0)
        guard fmt.sampleRate > 0, fmt.channelCount > 0 else { return }
        input.installTap(onBus: 0, bufferSize: 1024, format: fmt) { [weak self] buf, _ in
            let l = AudioMath.level(buf)
            DispatchQueue.main.async { self?.level = l }
        }
        do {
            try e.start()
            engine = e
        } catch {
            input.removeTap(onBus: 0)
        }
    }

    func stop() {
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        level = 0
    }

    deinit { stop() }
}

enum AudioMath {
    /// RMS → 0...1（-50dB 到 0dB 线性映射）
    static func level(_ buf: AVAudioPCMBuffer) -> Float {
        guard let ch = buf.floatChannelData, buf.frameLength > 0 else { return 0 }
        let n = Int(buf.frameLength)
        var sum: Float = 0
        let p = ch[0]
        for i in 0..<n { sum += p[i] * p[i] }
        return level(rms: sqrt(sum / Float(n)))
    }

    static func level(rms: Float) -> Float {
        guard rms > 0 else { return 0 }
        let db = 20 * log10(rms)
        return max(0, min(1, (db + 50) / 50))
    }
}

struct LevelBars: View {
    var level: Float
    var count = 12
    var color: Color = .green
    var width: CGFloat = 3
    var height: CGFloat = 12

    var body: some View {
        HStack(spacing: 2) {
            ForEach(0..<count, id: \.self) { i in
                RoundedRectangle(cornerRadius: 1)
                    .fill(Float(i) / Float(count) < level ? color : Color.primary.opacity(0.15))
                    .frame(width: width, height: height)
            }
        }
        .animation(Theme.reduceMotion ? nil : .linear(duration: 0.08), value: level)
    }
}
