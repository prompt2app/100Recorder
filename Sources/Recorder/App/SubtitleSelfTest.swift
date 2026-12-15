import AVFoundation
import ImageIO

/// 不调用语音服务、不访问录屏；测试输入为人工词时标和合成视频。
enum SubtitleSelfTest {
    static func unitChecks() -> [(String, Bool)] {
        let portrait = SubtitleLayout(canvas: CGSize(width: 360, height: 640))!
        let landscape = SubtitleLayout(canvas: CGSize(width: 640, height: 360))!
        let text = "前面是 2026 Recorder，后面是逐词时间。\n然后检查字幕不换行以及中英混排。"
        let pages = portrait.pages(text)
        let words = [
            SubtitleTimedWord(text: "Recorder ", start: 0.10, end: 0.29),
            SubtitleTimedWord(text: "2026，", start: 0.30, end: 0.47),
            SubtitleTimedWord(text: "保留停顿。", start: 0.90, end: 1.14),
            SubtitleTimedWord(text: "片尾", start: 1.80, end: 2.10),
        ]
        let timed = portrait.timedLines(words, duration: 2.0)
        let longWord = String(repeating: "a\u{301}", count: 100)
        let split = portrait.timedLines([.init(text: longWord, start: 0.45, end: 0.92)], duration: 2)
        let overlap = portrait.timedLines([.init(text: "一句。", start: 0.2, end: 0.58),
                                           .init(text: "下一句。", start: 0.5, end: 0.8)], duration: 1)
        let line = VideoSubtitle(start: 0.55, duration: 0.91, text: text, x: 0.12, y: 0.73)
        let step = line.duration / Double(max(1, pages.count))
        let boundary = line.start + line.duration * (1 / Double(max(1, pages.count)))
        let laterPageTime = boundary + step / 2
        let editingTime = SubtitlePageCache.editingTime(for: line, current: laterPageTime, pageCount: pages.count)
        let editingPage = SubtitlePageCache.pageIndex(count: pages.count, subtitle: line, at: editingTime)
        let editingRect = editingPage.flatMap {
            VideoComposition.subtitleRect(pages[$0], at: line.positionOverride ?? .bottom, canvas: portrait.canvas)
        }
        let legacy = Data("""
        {"automaticZoom":[],"manualZoom":[],"subtitles":[{"id":"00000000-0000-0000-0000-000000000001","start":0.55,"duration":0.91,"text":"旧句","x":0.12,"y":0.73}]}
        """.utf8)
        let draft = try? JSONDecoder().decode(VideoDraft.self, from: legacy)
        let styledRoundTrips = SubtitleStyle.allCases.allSatisfy { style in
            guard var original = draft else { return false }
            original.subtitleStyle = style
            guard let encoded = try? JSONEncoder().encode(original),
                  let decoded = try? JSONDecoder().decode(VideoDraft.self, from: encoded) else { return false }
            return decoded.effectiveSubtitleStyle == style && decoded.subtitles == draft?.subtitles
        }
        let sample = "字 Recorder 2026"
        let rasters = SubtitleStyle.allCases.compactMap { portrait.image(sample, style: $0) }
        let colors = Set(rasters.compactMap { $0.dataProvider?.data as Data? })
        let unchangedSRT = TranscriptExport.srt([.init(time: line.start, text: line.text, duration: line.duration)], duration: 2)
        let wordTiming = timed.count == 3 && timed.map(\.text) == ["Recorder 2026，", "保留停顿。", "片尾"] &&
            near(timed[0].time, 0.10) && near(end(timed[0]), 0.47) && near(timed[1].time, 0.90) &&
            near(end(timed[1]), 1.14) && near(end(timed[2]), 2.0)
        let widthWords = (0..<10).map { index in
            SubtitleTimedWord(text: index == 2 ? "中英，" : "2026", start: Double(index) * 0.2, end: Double(index) * 0.2 + 0.16)
        }
        let widthTimed = portrait.timedLines(widthWords, duration: 2.1)
        return [
            ("横竖画幅保持同一字号、按实际宽度分页", near(portrait.fontSize, landscape.fontSize) && pages.count > landscape.pages(text).count && pages.allSatisfy { portrait.line($0) != nil && !$0.contains("\n") }),
            ("字幕使用首尾词时标，保留停顿、截在视频片尾", wordTiming),
            ("字幕按宽度分段优先标点且保持词边界", widthTimed.count > 1 && widthTimed.first?.text == "2026 2026中英，" && near(end(widthTimed[0]), 0.56) && near(widthTimed[1].time, 0.60)),
            ("超宽单词按字素拆分并只分摊该词的时间", split.count > 1 && split.map(\.text).joined() == longWord && split.allSatisfy { portrait.line($0.text) != nil } && near(split.first?.time, 0.45) && near(split.last.map(end), 0.92)),
            ("相邻识别区间半开且不重叠", overlap.count == 2 && near(end(overlap[0]), overlap[1].time) && VideoComposition.activeSubtitleIndex(in: overlap.map { .init(start: $0.time, duration: $0.duration ?? 0, text: $0.text) }, at: 0.5) == 1),
            ("原句显示分页的边界为半开区间，SRT 保留原文", pages.count > 1 && SubtitlePageCache.pageIndex(count: pages.count, subtitle: line, at: boundary.nextDown) == 0 && SubtitlePageCache.pageIndex(count: pages.count, subtitle: line, at: boundary) == 1 && SubtitlePageCache.pageIndex(count: pages.count, subtitle: line, at: line.start + line.duration) == nil && unchangedSRT.contains(line.text.replacingOccurrences(of: "\n", with: "\r\n"))),
            ("进入长句编辑保持第二页时间和对应定位框", editingTime == laterPageTime && editingPage == 1 && editingRect?.size == portrait.line(pages[1])?.size),
            ("旧草稿回退白字黑底，八种样式可保存且不改原句", draft?.effectiveSubtitleStyle == .whiteOnBlack && draft?.burnsSubtitles == true && draft?.subtitles.first?.positionOverride == line.positionOverride && styledRoundTrips),
            ("八种画面预设各异、边界相同", rasters.count == 8 && colors.count == 8 && rasters.allSatisfy { $0.width == rasters.first?.width && $0.height == rasters.first?.height }),
        ]
    }

    static func checks(source _: URL, folder: URL) async throws -> [(String, Bool)] {
        var result = unitChecks()
        let scratch = folder.appendingPathComponent("subtitle-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: scratch) }
        for rotated in [false, true] {
            let title = rotated ? "旋转竖屏" : "横屏"
            let source = scratch.appendingPathComponent("fixture-\(rotated).mov")
            try await fixture(to: source, rotated: rotated)
            let asset = AVURLAsset(url: source)
            guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw RecError("字幕自测缺少合成视频轨") }
            let canvas = try await SubtitleLayout.displayCanvas(for: track)
            guard let layout = SubtitleLayout(canvas: canvas) else { throw RecError("字幕自测缺少画布") }
            result.append(("\(title)按变换后的有效尺寸识别和排版", canvas == (rotated ? CGSize(width: 180, height: 320) : CGSize(width: 320, height: 180))))
            let text = String(repeating: "字幕分页 Recorder 2026！", count: 5)
            let subtitle = VideoSubtitle(start: 0.25, duration: 1.5, text: text, x: 0, y: 0.1)
            var draft = VideoDraft(subtitles: [subtitle], includeSubtitles: true, subtitlePosition: .bottom, subtitleStyle: .blackOnYellow)
            let pages = layout.pages(text)
            guard pages.count > 1,
                  let composition = try await VideoComposition.make(asset: asset, draft: draft),
                  let rect = VideoComposition.subtitleRect(pages[0], at: draft.position(for: subtitle), canvas: canvas) else {
                throw RecError("字幕自测没有生成分页或合成")
            }
            let point = CGPoint(x: rect.minX + 2, y: rect.midY)
            let inside = 0.25 + 1.5 / Double(pages.count) / 2
            let preview = try await sample(asset, time: inside, composition: composition)
            let before = try await sample(asset, time: 0.10, composition: composition)
            let output = scratch.appendingPathComponent(rotated ? "portrait.mov" : "landscape.mp4")
            try await VideoComposition.export(source: source, to: output, draft: draft)
            let burn = try await sample(AVURLAsset(url: output), time: inside)
            result.append(("\(title)预览布局框、预设与成片烧录同位置同颜色", composition.renderSize == canvas &&
                           preview.width == Int(canvas.width) && preview.height == Int(canvas.height) &&
                           burn.width == preview.width && burn.height == preview.height &&
                           yellow(pixel(preview, at: point)) && yellow(pixel(burn, at: point)) && !yellow(pixel(before, at: point))))
            if !rotated {
                let gif = scratch.appendingPathComponent("styled.gif")
                _ = try await MediaTools.makeGIF(from: source, to: gif, maxWidth: canvas.width, draft: draft)
                let frames = CGImageSourceCreateWithURL(gif as CFURL, nil)
                let image = frames.flatMap { CGImageSourceCreateImageAtIndex($0, 4, nil) }
                result.append(("GIF 和视频使用同一字幕样式与布局", image.map { yellow(pixel($0, at: point)) } ?? false))
                draft.subtitleStyle = .whiteOnBlack
                let defaultComposition = try await VideoComposition.make(asset: asset, draft: draft)
                let defaultPreview = try await sample(asset, time: inside, composition: defaultComposition)
                result.append(("更换样式更新画面而不改句表", !yellow(pixel(defaultPreview, at: point)) && draft.subtitles == [subtitle]))

                let outlined = VideoSubtitle(start: 0.25, duration: 1.5, text: "AV 字幕", x: 0.5, y: 0.25)
                draft.subtitles = [outlined]
                draft.subtitleStyle = .yellowOutline
                let outlinedOutput = scratch.appendingPathComponent("outline.mov")
                try await VideoComposition.export(source: source, to: outlinedOutput, draft: draft)
                let outlinedFrame = try await sample(AVURLAsset(url: outlinedOutput), time: 0.5)
                if let box = VideoComposition.subtitleRect(outlined.text, at: draft.position(for: outlined), canvas: canvas) {
                    let colors = rgb(outlinedFrame, in: box)
                    result.append(("黄字黑边成片同时有内侧黄字和外侧黑边，无黑底",
                                   colors.contains(where: yellow) && colors.contains { $0[0] < 48 && $0[1] < 48 && $0[2] < 48 } &&
                                   !yellow(pixel(outlinedFrame, at: CGPoint(x: box.minX + 1, y: box.midY))) &&
                                   pixel(outlinedFrame, at: CGPoint(x: box.minX + 1, y: box.midY)).first ?? 0 >= 60))
                } else { result.append(("黄字黑边成片的排版框", false)) }
            }
        }
        return result
    }

    private static func end(_ line: TranscriptLine) -> Double { line.time + (line.duration ?? 0) }
    private static func near(_ a: Double?, _ b: Double) -> Bool { a.map { abs($0 - b) < 0.00001 } ?? false }

    private static func fixture(to url: URL, rotated: Bool) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let width = 320, height = 180
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
        ])
        if rotated { input.transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: CGFloat(height), ty: 0) }
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        guard writer.canAdd(input) else { throw RecError("字幕自测无法添加合成画面") }
        writer.add(input)
        var pixels: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &pixels) == kCVReturnSuccess,
              let pixels, writer.startWriting() else { throw writer.error ?? RecError("字幕自测无法创建合成画面") }
        defer { if writer.status == .writing { writer.cancelWriting() } }
        CVPixelBufferLockBaseAddress(pixels, [])
        if let base = CVPixelBufferGetBaseAddress(pixels) { memset(base, 74, CVPixelBufferGetBytesPerRow(pixels) * height) }
        CVPixelBufferUnlockBaseAddress(pixels, [])
        writer.startSession(atSourceTime: .zero)
        for i in 0..<48 {
            while !input.isReadyForMoreMediaData, writer.status == .writing { try await Task.sleep(for: .milliseconds(5)) }
            guard adaptor.append(pixels, withPresentationTime: CMTime(value: Int64(i), timescale: 24)) else {
                throw writer.error ?? RecError("字幕自测无法写入合成画面")
            }
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? RecError("字幕自测无法保存合成视频") }
    }

    private static func sample(_ asset: AVAsset, time: Double, composition: AVVideoComposition? = nil) async throws -> CGImage {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.videoComposition = composition
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        return try await generator.image(at: CMTime(seconds: time, preferredTimescale: 60_000)).image
    }

    private static func pixel(_ image: CGImage, at point: CGPoint) -> [UInt8] {
        rgb(image, in: CGRect(x: floor(point.x), y: floor(point.y), width: 1, height: 1)).first ?? []
    }

    private static func rgb(_ image: CGImage, in rect: CGRect) -> [[UInt8]] {
        guard let crop = image.cropping(to: rect) else { return [] }
        var bytes = [UInt8](repeating: 0, count: crop.width * crop.height * 4)
        bytes.withUnsafeMutableBytes { data in
            guard let color = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: data.baseAddress, width: crop.width, height: crop.height,
                                          bitsPerComponent: 8, bytesPerRow: crop.width * 4, space: color,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return }
            context.draw(crop, in: CGRect(x: 0, y: 0, width: crop.width, height: crop.height))
        }
        return stride(from: 0, to: bytes.count, by: 4).map { Array(bytes[$0..<($0 + 4)]) }
    }

    private static func yellow(_ rgba: [UInt8]) -> Bool {
        rgba.count == 4 && rgba[0] > 165 && rgba[1] > 138 && rgba[2] < 130
    }
}
