import AppKit
import AVFoundation
import CoreImage
@preconcurrency import ScreenCaptureKit

/// 录屏引擎：ScreenCaptureKit 采集 → Core Image 合成（放大）→ AVAssetWriter 硬件编码
final class ScreenRecorder: NSObject, SCStreamOutput, SCStreamDelegate {
    struct Options {
        var rect: CGRect                 // Cocoa 全局坐标
        var screen: NSScreen
        var fps: Int
        var clarity: Clarity
        var container: AVFileType        // mp4 / mov
        var withAudio: Bool
        var micUID: String?              // nil 且 micEnabled=false 时不录麦克风
        var micEnabled: Bool
        var systemAudio: Bool
        var showCursor: Bool
        var showClicks: Bool
        var hideDesktopIcons: Bool
        var hideNotifications: Bool
    }

    let options: Options
    let url: URL
    private(set) var outSize: CGSize = .zero

    /// 需要被录进视频的本软件窗口（标注画布、摄像头）；按键桌面窗始终排除。
    var recordedWindowNumbers: Set<Int> = []

    var onMicLevel: ((Float) -> Void)?
    var onFailure: ((String) -> Void)?

    private let q = DispatchQueue(label: "recorder.capture", qos: .userInteractive)
    private var stream: SCStream?
    private var display: SCDisplay?
    private var writer: AVAssetWriter!
    private var videoIn: AVAssetWriterInput!
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor!
    private var sysIn: AVAssetWriterInput?
    private var micIn: AVAssetWriterInput?
    private var lastAudioPTS: [ObjectIdentifier: CMTime] = [:]
    private var latest: CVPixelBuffer?
    private var timer: DispatchSourceTimer?
    private var filterTimer: Timer?
    private var sessionStart: CMTime?
    private var lastVideoPTS: CMTime = .zero
    private var offset: CMTime = .zero
    private var paused = false
    private var pauseStart: CMTime?
    private var stopped = false
    private var lastFilterKey = ""
    private var keyHint = RecordingKeyHintLifetime()
    private let ci = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    init(options: Options, url: URL) {
        self.options = options
        self.url = url
    }

    // MARK: 开始

    /// 正式录屏与录前试音使用相同的设备和电脑声音格式。
    static func configureAudio(_ cfg: SCStreamConfiguration, systemSound: Bool, microphone: Bool, micUID: String?) {
        cfg.capturesAudio = systemSound
        cfg.excludesCurrentProcessAudio = true
        cfg.sampleRate = 48000
        cfg.channelCount = 2
        cfg.captureMicrophone = microphone
        if microphone { cfg.microphoneCaptureDeviceID = micUID ?? Devices.defaultMicrophone()?.uniqueID }
    }

    func start() async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == options.screen.displayID }) else {
            throw RecError("找不到要录制的显示器")
        }
        self.display = display

        let scale = options.screen.backingScaleFactor
        var w = options.rect.width * scale, h = options.rect.height * scale
        let cap = options.clarity.shortSideCap
        if min(w, h) > cap { let f = cap / min(w, h); w *= f; h *= f }
        let ow = Int(w / 2) * 2, oh = Int(h / 2) * 2
        outSize = CGSize(width: ow, height: oh)

        let cfg = SCStreamConfiguration()
        cfg.width = ow
        cfg.height = oh
        let sf = options.screen.frame
        cfg.sourceRect = CGRect(x: options.rect.minX - sf.minX, y: sf.maxY - options.rect.maxY,
                                width: options.rect.width, height: options.rect.height)
        cfg.scalesToFit = true
        cfg.showsCursor = options.showCursor
        cfg.showMouseClicks = options.showClicks
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(options.fps))
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.colorSpaceName = CGColorSpace.sRGB
        cfg.queueDepth = 6
        if options.withAudio {
            Self.configureAudio(cfg, systemSound: options.systemAudio,
                                microphone: options.micEnabled, micUID: options.micUID)
        }

        Log.write("开始录制 rect=\(options.rect) 输出=\(ow)x\(oh) fps=\(options.fps) 麦克风=\(options.micEnabled) 系统声音=\(options.systemAudio) 文件=\(url.path)")
        try setupWriter(width: ow, height: oh)

        let filter = makeFilter(content)
        let stream = SCStream(filter: filter, configuration: cfg, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: q)
        if options.withAudio && options.systemAudio {
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: q)
        }
        if options.withAudio && options.micEnabled {
            try stream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: q)
        }
        self.stream = stream
        try await stream.startCapture()
        Log.write("采集已启动")

        let t = DispatchSource.makeTimerSource(flags: .strict, queue: q)
        t.schedule(deadline: .now(), repeating: 1.0 / Double(options.fps), leeway: .milliseconds(1))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t

        await MainActor.run {
            // 新出现的窗口（通知、本软件新浮窗）要及时排除
            self.filterTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                Task { await self?.refreshFilter() }
            }
        }
    }

    private func setupWriter(width: Int, height: Int) throws {
        try? FileManager.default.removeItem(at: url)
        writer = try AVAssetWriter(outputURL: url, fileType: options.container)
        // 不用 movieFragmentInterval：分段写入在 macOS 26 上会随机报 -16341 导致整段丢失

        let pixels = Double(width * height)
        let bitrate = min(max(pixels * Double(options.fps) * 0.07, 2_000_000), 60_000_000)
        let codec: AVVideoCodecType = (width > 4096 || height > 4096) ? .hevc : .h264
        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: bitrate,
            AVVideoExpectedSourceFrameRateKey: options.fps,
            AVVideoMaxKeyFrameIntervalKey: options.fps * 2,
        ]
        if codec == .h264 { compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel }
        let vs: [String: Any] = [
            AVVideoCodecKey: codec,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: compression,
        ]
        videoIn = AVAssetWriterInput(mediaType: .video, outputSettings: vs)
        videoIn.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoIn, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ])
        writer.add(videoIn)

        if options.withAudio && options.systemAudio {
            let a = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings(channels: 2))
            a.expectsMediaDataInRealTime = true
            writer.add(a)
            sysIn = a
        }
        if options.withAudio && options.micEnabled {
            let a = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings(channels: 1))
            a.expectsMediaDataInRealTime = true
            writer.add(a)
            micIn = a
        }
        guard writer.startWriting() else {
            throw RecError("无法创建视频文件：\(writer.error?.localizedDescription ?? "")")
        }
    }

    private func audioSettings(channels: Int) -> [String: Any] {
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = channels == 1 ? kAudioChannelLayoutTag_Mono : kAudioChannelLayoutTag_Stereo
        return [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48000,
            AVNumberOfChannelsKey: channels,
            AVEncoderBitRateKey: channels == 1 ? 96000 : 160000,
            AVChannelLayoutKey: Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size),
        ]
    }

    // MARK: 排除窗口

    private func makeFilter(_ content: SCShareableContent) -> SCContentFilter {
        let me = getpid()
        var excludedApps = content.applications.filter { $0.processID == me }
        if options.hideNotifications {
            excludedApps += content.applications.filter { $0.bundleIdentifier == "com.apple.notificationcenterui" }
        }
        var excepting = content.windows.filter {
            $0.owningApplication?.processID == me && recordedWindowNumbers.contains(Int($0.windowID))
        }
        if options.hideDesktopIcons, let finder = content.applications.first(where: { $0.bundleIdentifier == "com.apple.finder" }) {
            // 排除访达但保留它的普通窗口 → 只有桌面图标消失
            excludedApps.append(finder)
            excepting += content.windows.filter { $0.owningApplication?.processID == finder.processID && $0.windowLayer == 0 }
        }
        lastFilterKey = Self.key(excludedApps, excepting)
        return SCContentFilter(display: display!, excludingApplications: excludedApps, exceptingWindows: excepting)
    }

    private static func key(_ apps: [SCRunningApplication], _ wins: [SCWindow]) -> String {
        apps.map { "\($0.processID)" }.sorted().joined(separator: ",") + "|" + wins.map { "\($0.windowID)" }.sorted().joined(separator: ",")
    }

    func refreshFilter() async {
        guard !stopped, let stream,
              let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) else { return }
        let old = lastFilterKey
        let f = makeFilter(content)
        if lastFilterKey != old { try? await stream.updateContentFilter(f) }
    }

    // MARK: 采集回调

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sb.isValid, !stopped else { return }
        switch type {
        case .screen:
            guard let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
                  let raw = atts.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
                  let pb = sb.imageBuffer else { return }
            if latest == nil { Log.write("收到第一帧画面 \(CVPixelBufferGetWidth(pb))x\(CVPixelBufferGetHeight(pb))") }
            latest = pb
        case .audio:
            if let sysIn { appendAudio(sb, to: sysIn) }
        case .microphone:
            if let micIn { appendAudio(sb, to: micIn) }
            if let onMicLevel { onMicLevel(Self.level(of: sb)) }
        @unknown default:
            break
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        clearKeyHint()
        Log.write("采集被中断：\(error)")
        DispatchQueue.main.async { self.onFailure?("录制被系统中断：\(error.localizedDescription)") }
    }

    private func appendAudio(_ sb: CMSampleBuffer, to input: AVAssetWriterInput) {
        guard let start = sessionStart, !paused, input.isReadyForMoreMediaData else { return }
        let pts = sb.presentationTimeStamp
        guard pts >= start else { return }
        let adjusted = pts - offset
        let key = ObjectIdentifier(input)
        if let last = lastAudioPTS[key], adjusted <= last { return }
        guard let out = Self.retime(sb, by: offset) else { return }
        if input.append(out) {
            lastAudioPTS[key] = adjusted
        } else if writer.status == .failed {
            Log.write("写入声音失败：\(writer.error.map { String(describing: $0) } ?? "")")
        }
    }

    private static func retime(_ sb: CMSampleBuffer, by offset: CMTime) -> CMSampleBuffer? {
        if offset == .zero { return sb }
        var count: CMItemCount = 0
        CMSampleBufferGetSampleTimingInfoArray(sb, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count)
        var infos = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: count)
        CMSampleBufferGetSampleTimingInfoArray(sb, entryCount: count, arrayToFill: &infos, entriesNeededOut: &count)
        for i in infos.indices {
            infos[i].presentationTimeStamp = infos[i].presentationTimeStamp - offset
            infos[i].decodeTimeStamp = .invalid
        }
        var out: CMSampleBuffer?
        CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: sb, sampleTimingEntryCount: count,
                                              sampleTimingArray: &infos, sampleBufferOut: &out)
        return out
    }

    private static func level(of sb: CMSampleBuffer) -> Float {
        guard let desc = sb.formatDescription?.audioStreamBasicDescription,
              desc.mFormatID == kAudioFormatLinearPCM,
              desc.mFormatFlags & kAudioFormatFlagIsFloat != 0 else { return 0 }
        var rms: Float = 0
        try? sb.withAudioBufferList { list, _ in
            guard let b = list.first, let data = b.mData else { return }
            let n = Int(b.mDataByteSize) / MemoryLayout<Float>.size
            guard n > 0 else { return }
            let p = data.assumingMemoryBound(to: Float.self)
            var sum: Float = 0
            for i in 0..<n { sum += p[i] * p[i] }
            rms = sqrt(sum / Float(n))
        }
        return AudioMath.level(rms: rms)
    }

    // MARK: 定时出帧（画面静止时也能播放放大动画）

    private func tick() {
        guard !stopped, !paused, let src = latest else { return }
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        if sessionStart == nil {
            writer.startSession(atSourceTime: now)
            sessionStart = now
        }
        let pts = now - offset
        guard videoIn.isReadyForMoreMediaData, pts > lastVideoPTS else { return }
        if adaptor.append(compose(src, at: videoTime(now), badge: keyHint.badge(at: CACurrentMediaTime())), withPresentationTime: pts) {
            lastVideoPTS = pts
        } else if writer.status == .failed {
            stopped = true
            keyHint.clear()
            Log.write("写入画面失败：\(writer.error.map { String(describing: $0) } ?? "")")
            let msg = writer.error?.localizedDescription ?? "未知错误"
            DispatchQueue.main.async { self.onFailure?("写入视频失败：\(msg)") }
        }
    }

    /// 视频内的时间（秒，已扣除暂停）
    private func videoTime(_ hostNow: CMTime) -> Double {
        guard let start = sessionStart else { return 0 }
        return max(0, (hostNow - offset - start).seconds)
    }

    // MARK: 控制

    struct PushZoom {
        var focus = CGPoint(x: 0.5, y: 0.5)
        var scale: Double = 1
    }

    struct PushTransition {
        let from: PushZoom
        let to: PushZoom
        let start: Double
        let duration: Double

        func value(at time: Double) -> PushZoom {
            let t = min(max((time - start) / duration, 0), 1)
            let eased = t * t * (3 - 2 * t)
            return PushZoom(focus: CGPoint(x: from.focus.x + (to.focus.x - from.focus.x) * eased,
                                           y: from.focus.y + (to.focus.y - from.focus.y) * eased),
                            scale: from.scale + (to.scale - from.scale) * eased)
        }

        /// 重选时承接此刻的缩放和焦点，不退回原尺寸。
        func retarget(to target: PushZoom, at time: Double) -> PushTransition {
            var current = value(at: time)
            // 1× 时焦点不影响画面，直接对准新点以免首次推近时横移。
            if current.scale == 1 { current.focus = target.focus }
            return PushTransition(from: current, to: target, start: time, duration: duration)
        }
    }

    private var push: PushTransition?

    func setPushZoom(at point: CGPoint?, factor: Double = 1) {
        q.async {
            guard let point else {
                self.push = nil
                return
            }
            let time = self.videoTime(self.pauseStart ?? CMClockGetTime(CMClockGetHostTimeClock()))
            let r = self.options.rect
            let focus = CGPoint(x: (point.x - r.minX) / r.width, y: (r.maxY - point.y) / r.height)
            let target = PushZoom(focus: focus, scale: factor)
            self.push = self.push?.retarget(to: target, at: time)
                ?? PushTransition(from: PushZoom(focus: focus), to: target, start: time, duration: 1.2)
            self.lens = nil
        }
    }

    /// 下一个采集帧恢复原画面；两种效果一起清除，不产生缓退帧。
    func clearZoom() {
        q.async {
            self.push = nil
            self.lens = nil
        }
    }

    // MARK: 点选区域放大（放大镜）

    struct Lens: Equatable {
        var src: CGRect          // 被放大的区域，归一化，左上原点
        var factor: CGFloat
        var circle: Bool
    }

    private var lens: Lens?

    func setLens(_ l: Lens?) {
        q.async {
            self.lens = l
            if l != nil { self.push = nil }
        }
    }

    /// 点选的镜头取正方形源区域；靠近边缘由 lensRects 将取样和镜头各自移回画面内。
    func pointLens(at point: CGPoint, factor: CGFloat, circle: Bool) -> Lens {
        let r = options.rect
        let side = min(max(min(r.width, r.height) * 0.23, 48), 120)
        return Lens(src: CGRect(x: (point.x - r.minX - side / 2) / r.width,
                                y: (r.maxY - point.y - side / 2) / r.height,
                                width: side / r.width, height: side / r.height),
                    factor: factor, circle: circle)
    }

    /// 先以录制区域内的点数计算，再分别映射到预览和视频；贴边也不采到录制区外。
    private func lensRects(_ l: Lens) -> (src: CGRect, dst: CGRect) {
        let w = options.rect.width, h = options.rect.height
        let center = CGPoint(x: l.src.midX * w, y: l.src.midY * h)
        var sw = l.src.width * w, sh = l.src.height * h
        if l.circle { sw = max(sw, sh); sh = sw }
        let margin: CGFloat = 3 // 给 LensWindow 与 compose 的描边留出空间
        let fit = min(1, (w - 2 * margin) / (sw * l.factor), (h - 2 * margin) / (sh * l.factor))
        sw *= fit; sh *= fit
        func centered(width: CGFloat, height: CGFloat, inset: CGFloat) -> CGRect {
            CGRect(x: min(max(center.x - width / 2, inset), w - inset - width),
                   y: min(max(center.y - height / 2, inset), h - inset - height),
                   width: width, height: height)
        }
        return (centered(width: sw, height: sh, inset: 0),
                centered(width: sw * l.factor, height: sh * l.factor, inset: margin))
    }

    private func lensGeometry(_ l: Lens) -> (src: CGRect, dst: CGRect) {
        let g = lensRects(l)
        let scale = CGAffineTransform(scaleX: outSize.width / options.rect.width, y: outSize.height / options.rect.height)
        return (g.src.applying(scale), g.dst.applying(scale))
    }

    private func screenFrame(_ local: CGRect) -> CGRect {
        let r = options.rect
        return CGRect(x: r.minX + local.minX, y: r.maxY - local.maxY, width: local.width, height: local.height)
    }

    /// 屏幕上的预览窗和选点轮廓共用实际的合成几何。
    func lensFrame(_ l: Lens) -> CGRect { screenFrame(lensRects(l).dst) }
    func lensSourceFrame(_ l: Lens) -> CGRect { screenFrame(lensRects(l).src) }

    private func lensContent(_ base: CIImage, _ g: (src: CGRect, dst: CGRect)) -> CIImage {
        let H = outSize.height
        let crop = CGRect(x: g.src.minX, y: H - g.src.maxY, width: g.src.width, height: g.src.height)
        let sx = g.dst.width / g.src.width, sy = g.dst.height / g.src.height
        return base.clampedToExtent().cropped(to: crop)
            .transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY).concatenating(CGAffineTransform(scaleX: sx, y: sy)))
            .cropped(to: CGRect(origin: .zero, size: g.dst.size))
    }

    private static func shape(_ r: CGRect, circle: Bool, radius: CGFloat, color: CIColor) -> CIImage {
        if circle {
            let c = CIVector(x: r.midX, y: r.midY)
            let rad = r.width / 2
            return CIFilter(name: "CIRadialGradient", parameters: [
                "inputCenter": c, "inputRadius0": rad - 0.5, "inputRadius1": rad + 0.5,
                "inputColor0": color, "inputColor1": CIColor(red: 0, green: 0, blue: 0, alpha: 0),
            ])?.outputImage?.cropped(to: r.insetBy(dx: -1, dy: -1)) ?? .empty()
        }
        return CIFilter(name: "CIRoundedRectangleGenerator", parameters: [
            "inputExtent": CIVector(cgRect: r), "inputRadius": radius, "inputColor": color,
        ])?.outputImage ?? .empty()
    }

    private func compose(_ src: CVPixelBuffer, at time: Double, badge: RecordingKeyBadge?) -> CVPixelBuffer {
        var zoom: PushZoom?
        if let transition = push {
            let value = transition.value(at: time)
            if value.scale > 1 { zoom = value }
            else if time >= transition.start + transition.duration { push = nil }
        }
        guard zoom != nil || lens != nil || badge != nil else { return src }
        let base = CIImage(cvPixelBuffer: src)
        let renderedLens = lens.map { l in
            let g = lensGeometry(l)
            let dst = CGRect(x: g.dst.minX, y: outSize.height - g.dst.maxY, width: g.dst.width, height: g.dst.height)
            return (content: lensContent(base, g), dest: dst, circle: l.circle, scale: outSize.width / options.rect.width)
        }
        return rendered(Self.composeFrame(base, zoom: zoom, lens: renderedLens, badge: badge), fallback: src)
    }

    /// 同一合成入口用于采集和合成图自测。角标最后绘制，也不参与放大镜取样。
    static func composeFrame(_ base: CIImage, zoom: PushZoom? = nil,
                             lens: (content: CIImage, dest: CGRect, circle: Bool, scale: CGFloat)? = nil,
                             badge: RecordingKeyBadge? = nil) -> CIImage {
        let canvas: CIImage
        if let zoom {
            canvas = VideoComposition.zoomed(base, scale: zoom.scale, focus: zoom.focus)
        } else if let lens {
            canvas = composeLens(base, content: lens.content, dst: lens.dest, circle: lens.circle, scale: lens.scale)
        } else {
            canvas = base
        }
        return badge.map { $0.over(canvas.cropped(to: base.extent)) } ?? canvas
    }

    private static func composeLens(_ base: CIImage, content: CIImage, dst: CGRect, circle: Bool, scale k: CGFloat) -> CIImage {
        let border = 3 * k, radius = 10 * k
        let positioned = content.transformed(by: CGAffineTransform(translationX: dst.minX, y: dst.minY))
        let mask = shape(dst, circle: circle, radius: radius, color: .white)
        let clipped = positioned.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: CIImage.empty(), kCIInputMaskImageKey: mask])
        let outer = dst.insetBy(dx: -border, dy: -border)
        let ring = shape(outer, circle: circle, radius: radius + border, color: .white)
        let shadow = shape(outer.offsetBy(dx: 0, dy: -4 * k), circle: circle, radius: radius + border,
                           color: CIColor(red: 0, green: 0, blue: 0, alpha: 0.4))
            .applyingGaussianBlur(sigma: 10 * k).cropped(to: outer.insetBy(dx: -40 * k, dy: -40 * k))
        let layer = clipped.composited(over: ring).composited(over: shadow)
        return layer.composited(over: base)
    }

    private func rendered(_ image: CIImage, fallback: CVPixelBuffer) -> CVPixelBuffer {
        guard let pool = adaptor.pixelBufferPool else { return fallback }
        var out: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
        guard let out else { return fallback }
        ci.render(image, to: out, bounds: CGRect(origin: .zero, size: outSize), colorSpace: colorSpace)
        return out
    }

    /// 屏幕上的预览窗用：当前放大内容
    func lensPreview(for l: Lens, _ done: @escaping (CGImage?) -> Void) {
        q.async {
            guard self.lens == l, let src = self.latest else { done(nil); return }
            let g = self.lensGeometry(l)
            let img = self.lensContent(CIImage(cvPixelBuffer: src), g)
            done(self.ci.createCGImage(img, from: CGRect(origin: .zero, size: g.dst.size)))
        }
    }

    func showKeyHint(_ badge: RecordingKeyBadge) {
        let now = CACurrentMediaTime()
        q.async {
            guard !self.stopped, !self.paused else { return }
            self.keyHint.show(badge, at: now)
        }
    }

    func clearKeyHint() { q.async { self.keyHint.clear() } }

    func setPaused(_ p: Bool) {
        q.async {
            let now = CMClockGetTime(CMClockGetHostTimeClock())
            if p, !self.paused {
                self.keyHint.clear()
                self.paused = true
                self.pauseStart = now
            } else if !p, self.paused {
                if let ps = self.pauseStart, self.sessionStart != nil { self.offset = self.offset + (now - ps) }
                self.pauseStart = nil
                self.paused = false
            }
        }
    }

    /// 已录时长（不含暂停）
    func elapsed(_ done: @escaping (TimeInterval) -> Void) {
        q.async {
            guard let start = self.sessionStart else { done(0); return }
            let now = self.paused ? (self.pauseStart ?? CMClockGetTime(CMClockGetHostTimeClock())) : CMClockGetTime(CMClockGetHostTimeClock())
            done(max(0, (now - self.offset - start).seconds))
        }
    }

    var bytesPerSecond: Double {
        let pixels = Double(outSize.width * outSize.height)
        return min(max(pixels * Double(options.fps) * 0.07, 2_000_000), 60_000_000) / 8 + 32_000
    }

    func stop() async -> URL? {
        await MainActor.run {
            filterTimer?.invalidate()
            filterTimer = nil
        }
        timer?.cancel()
        timer = nil
        try? await stream?.stopCapture()
        stream = nil
        return await withCheckedContinuation { cont in
            q.async {
                self.stopped = true
                self.keyHint.clear()
                guard let writer = self.writer, self.sessionStart != nil, writer.status == .writing else {
                    Log.write("停止：没有可保存的内容 sessionStart=\(self.sessionStart != nil) status=\(self.writer?.status.rawValue ?? -1) error=\(self.writer?.error.map { String(describing: $0) } ?? "无")")
                    self.writer?.cancelWriting()
                    cont.resume(returning: nil)
                    return
                }
                self.videoIn.markAsFinished()
                self.sysIn?.markAsFinished()
                self.micIn?.markAsFinished()
                self.writer.endSession(atSourceTime: self.lastVideoPTS)
                self.writer.finishWriting {
                    Log.write("结束写入 status=\(self.writer.status.rawValue) error=\(self.writer.error.map { String(describing: $0) } ?? "无")")
                    cont.resume(returning: self.writer.status == .completed ? self.url : nil)
                }
            }
        }
    }
}

struct RecError: LocalizedError {
    let message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}
