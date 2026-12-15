import AVFoundation
import CoreText

/// 样式只影响画面；全部使用同一套字形和边界，切换时不重新断句。
enum SubtitleStyle: String, Codable, CaseIterable, Identifiable {
    case white, whiteOnBlack, whiteOutline, yellowOutline, warmYellow, blueOutline, blackOnWhite, blackOnYellow

    static let `default` = Self.whiteOnBlack
    var id: Self { self }

    var title: String {
        switch self {
        case .white: "纯白"
        case .whiteOnBlack: "白字黑底"
        case .whiteOutline: "白字黑边"
        case .yellowOutline: "黄字黑边"
        case .warmYellow: "暖黄"
        case .blueOutline: "浅蓝描边"
        case .blackOnWhite: "黑字白底"
        case .blackOnYellow: "黑字黄底"
        }
    }

    var foreground: CGColor {
        switch self {
        case .yellowOutline: Self.color(0xFFE042)
        case .warmYellow: Self.color(0xFFD28C)
        case .blueOutline: Self.color(0xBCE9FF)
        case .blackOnWhite, .blackOnYellow: CGColor(gray: 0, alpha: 1)
        default: CGColor(gray: 1, alpha: 1)
        }
    }

    var background: CGColor? {
        switch self {
        case .whiteOnBlack: CGColor(gray: 0, alpha: 0.74)
        case .blackOnWhite: Self.color(0xFFFFFF, alpha: 0.94)
        case .blackOnYellow: Self.color(0xFFE042, alpha: 0.94)
        default: nil
        }
    }

    var outline: CGColor? {
        switch self {
        case .whiteOutline, .yellowOutline: CGColor(gray: 0, alpha: 1)
        case .blueOutline: Self.color(0x143F60)
        default: nil
        }
    }

    private static func color(_ hex: Int, alpha: CGFloat = 1) -> CGColor {
        CGColor(srgbRed: CGFloat(hex >> 16 & 255) / 255,
                green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: alpha)
    }
}

struct SubtitleLayout {
    let canvas: CGSize
    let fontSize: CGFloat
    private let font: CTFont
    private let padX: CGFloat
    private let padY: CGFloat
    private let reserve: CGFloat
    private let maxWidth: CGFloat

    init?(canvas: CGSize) {
        guard canvas.width.isFinite, canvas.height.isFinite, canvas.width > 0, canvas.height > 0 else { return nil }
        self.canvas = canvas
        fontSize = max(8, min(canvas.width, canvas.height) * 0.042)
        font = CTFontCreateWithName("HelveticaNeue-Medium" as CFString, fontSize, nil)
        padX = ceil(fontSize * 0.50)
        padY = ceil(fontSize * 0.25)
        reserve = ceil(fontSize * 0.05) + 1
        maxWidth = floor(canvas.width * 0.90)
        guard maxWidth > 2 * padX, floor(canvas.height) > 2 * padY else { return nil }
    }

    /// 以变换后的轨道边界而非编码宽高分段；AVFoundation 的合成也应用 preferredTransform。
    static func displayCanvas(for track: AVAssetTrack) async throws -> CGSize {
        let size = try await track.load(.naturalSize)
        let transform = try await track.load(.preferredTransform)
        return CGRect(origin: .zero, size: size).applying(transform).integral.size
    }

    struct Line {
        let size: CGSize
        fileprivate let baseline: CGPoint
    }

    private func coreTextLine(_ text: String, style: SubtitleStyle, outlined: Bool = true) -> CTLine {
        var attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): style.foreground,
        ]
        if outlined, let outline = style.outline {
            attributes[NSAttributedString.Key(kCTStrokeColorAttributeName as String)] = outline
            // Core Text 的负百分比表示同时填字和描边；转成字体百分比使线宽服从统一预留。
            attributes[NSAttributedString.Key(kCTStrokeWidthAttributeName as String)] = -200 * (reserve - 1) / fontSize
        }
        return CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
    }

    func line(_ text: String) -> Line? {
        guard !text.isEmpty else { return nil }
        let line = coreTextLine(text, style: .default)
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        let advance = CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
        let ink = CTLineGetImageBounds(line, nil)
        let left = ink.isEmpty || ink.isNull ? 0 : min(0, ink.minX)
        let right = ink.isEmpty || ink.isNull ? advance : max(advance, ink.maxX)
        let bottom = ink.isEmpty || ink.isNull ? -descent : min(-descent, ink.minY)
        let top = ink.isEmpty || ink.isNull ? ascent : max(ascent, ink.maxY)
        let textWidth = max(ceil(fontSize), ceil(right - left) + reserve * 2)
        let textHeight = max(ceil(fontSize * 1.3), ceil(top - bottom + leading) + reserve * 2)
        let size = CGSize(width: textWidth + 2 * padX, height: textHeight + 2 * padY)
        guard size.width <= maxWidth, size.height <= floor(canvas.height) else { return nil }
        return Line(size: size, baseline: CGPoint(x: (size.width - right - left) / 2,
                                                 y: (size.height - top - bottom) / 2))
    }

    func image(_ text: String, style: SubtitleStyle) -> CGImage? {
        guard let line = line(text),
              let context = CGContext(data: nil, width: Int(line.size.width), height: Int(line.size.height),
                                      bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        if let background = style.background {
            context.setFillColor(background)
            context.addPath(CGPath(roundedRect: CGRect(origin: .zero, size: line.size),
                                   cornerWidth: padY, cornerHeight: padY, transform: nil))
            context.fillPath()
        }
        context.setLineJoin(.round)
        context.textPosition = line.baseline
        CTLineDraw(coreTextLine(text, style: style), context)
        if style.outline != nil {
            // 将填字再绘一次，保留细字笔画的完整内色。描边来自 Core Text 属性，而非 CGContext 文本模式。
            context.textPosition = line.baseline
            CTLineDraw(coreTextLine(text, style: style, outlined: false), context)
        }
        return context.makeImage()
    }

    /// 对旧稿和手动文字只生成显示页，不回写 ID、原文、起止时间或位置。
    func pages(_ rawText: String) -> [String] {
        let tokens = Self.displayTokens(rawText)
        return rows(tokens, text: { $0 }, joined: +, preferredAfter: Self.endsClause,
                    split: { self.characterPages($0) }).map { $0.joined().trimmingCharacters(in: .whitespaces) }
    }

    /// 按给定词时标生成新稿；仅超宽单词内部没有更细时标时才分摊该词自己的时长。
    func timedLines(_ words: [SubtitleTimedWord], duration: Double) -> [TranscriptLine] {
        guard duration.isFinite, duration > 0 else { return [] }
        var tokens: [SubtitleTimedWord] = []
        for (index, word) in words.enumerated() {
            let text = Self.singleLine(word.text)
            guard word.start.isFinite, word.end.isFinite, !text.trimmingCharacters(in: .whitespaces).isEmpty,
                  word.start >= 0, word.start < duration else { continue }
            // 同起点的词保留输入顺序；必要时在相同起点的词之间分摊这组的唯一可用时段。
            let end = min(duration, max(word.start, word.end))
            if let last = tokens.last, last.start == word.start {
                tokens[tokens.count - 1] = SubtitleTimedWord(text: Self.joinSpeech(last.text, text), start: last.start,
                                                            end: max(last.end, end))
                continue
            }
            let next = index + 1 < words.count ? words[index + 1].start : duration
            let validEnd = end > word.start ? end : min(duration, max(word.start, min(word.start + 0.12, next)))
            tokens.append(SubtitleTimedWord(text: text, start: word.start, end: validEnd))
        }
        var drafts: [(text: String, start: Double, end: Double)] = []
        var group: [SubtitleTimedWord] = []
        func flush() {
            let lines = rows(group, text: \.text, joined: Self.joinSpeech, preferredAfter: Self.endsClause) { word in
                let parts = pages(word.text)
                return parts.enumerated().map { index, text in
                    let step = (word.end - word.start) / Double(parts.count)
                    return SubtitleTimedWord(text: text, start: word.start + Double(index) * step,
                                             end: index == parts.count - 1 ? word.end : word.start + Double(index + 1) * step)
                }
            }
            for row in lines {
                guard let first = row.first, let last = row.last else { continue }
                drafts.append((row.reduce("") { Self.joinSpeech($0, $1.text) }.trimmingCharacters(in: .whitespaces),
                               first.start, last.end))
            }
            group.removeAll(keepingCapacity: true)
        }
        for index in tokens.indices {
            let token = tokens[index]
            if let prior = group.last, token.start - prior.end >= 0.30 { flush() }
            // 如果识别器将词尾标到了下一个词之后，以后一个词的起点截住。
            let next = index + 1 < tokens.count ? tokens[index + 1].start : duration
            let end = min(token.end > token.start ? token.end : token.start + 0.12, next)
            group.append(SubtitleTimedWord(text: token.text, start: token.start, end: end))
            if Self.endsSentence(token.text) { flush() }
        }
        flush()
        return drafts.compactMap { row in
            guard row.end > row.start else { return nil }
            return TranscriptLine(time: row.start, text: row.text, duration: row.end - row.start)
        }
    }

    private func rows<T>(_ tokens: [T], text: (T) -> String, joined: (String, String) -> String,
                         preferredAfter: (String) -> Bool, split: (T) -> [T]) -> [[T]] {
        var result: [[T]] = []
        var pending: [T] = []
        func content(_ row: [T]) -> String {
            row.reduce("") { joined($0, text($1)) }
        }
        for token in tokens {
            let value = text(token).trimmingCharacters(in: .whitespaces)
            if value.isEmpty { continue }
            if line(value) == nil {
                // 独立提交超宽词的各段，避免再次拼接时加空格或改变其字素边界。
                if !pending.isEmpty { result.append(pending); pending.removeAll(keepingCapacity: true) }
                result.append(contentsOf: split(token).map { [$0] })
                continue
            }
            while !pending.isEmpty, line(joined(content(pending), text(token)).trimmingCharacters(in: .whitespaces)) == nil {
                let cut = pending.lastIndex { preferredAfter(text($0)) }.map { $0 + 1 } ?? pending.count
                result.append(Array(pending.prefix(cut)))
                pending.removeFirst(cut)
            }
            pending.append(token)
        }
        if !pending.isEmpty { result.append(pending) }
        return result
    }

    private func characterPages(_ text: String) -> [String] {
        var parts: [String] = []
        var part = ""
        for character in text.trimmingCharacters(in: .whitespaces) {
            if line(part + String(character)) == nil, !part.isEmpty { parts.append(part); part = "" }
            part.append(character)
        }
        if !part.isEmpty { parts.append(part) }
        return parts
    }

    private static func singleLine(_ text: String) -> String {
        var result = ""
        for character in text {
            if character.isWhitespace {
                if result.last != " " { result += " " }
            } else { result.append(character) }
        }
        return result
    }

    private static func displayTokens(_ text: String) -> [String] {
        var result: [String] = []
        var pending = ""
        var groupsLetters = false
        var separates = false
        for character in singleLine(text) {
            if character.isWhitespace {
                separates = true
                continue
            }
            let letter = isWesternWord(character)
            let closing = "。？！?!，,、；;：:…)]}»”’）》】」』％%".contains(character)
            if !pending.isEmpty, separates || (!closing && !(groupsLetters && letter)) {
                result.append(pending)
                pending = ""
            }
            if separates { pending += " " }
            pending.append(character)
            groupsLetters = letter
            separates = false
        }
        if !pending.isEmpty { result.append(pending) }
        return result
    }

    private static func isWesternWord(_ character: Character) -> Bool {
        guard let first = character.unicodeScalars.first else { return false }
        return first.value <= 0x024F && (character.isLetter || character.isNumber)
    }

    private static func joinSpeech(_ left: String, _ right: String) -> String {
        guard let a = left.last, let b = right.first else { return left + right }
        // 相邻分块的西文识别词可能没有原始空格；中文词之间不补空格。
        return left + (isWesternWord(a) && isWesternWord(b) ? " " : "") + right
    }

    private static func endsClause(_ text: String) -> Bool { ends(text, punctuation: "。？！?!，,、；;：:…") }
    private static func endsSentence(_ text: String) -> Bool { ends(text, punctuation: "。？！?!") }
    private static func ends(_ text: String, punctuation: String) -> Bool {
        guard let last = text.last(where: { !$0.isWhitespace && !"”’）》】」』\"".contains($0) }) else { return false }
        return punctuation.contains(last)
    }
}

struct SubtitleTimedWord {
    let text: String
    let start: Double
    let end: Double
}

/// 分页只取决于原句文字和画布；不按帧重复测量，样式和位置变化也不影响分页。
final class SubtitlePageCache: @unchecked Sendable {
    private let cache = NSCache<NSString, Entry>()

    private final class Entry {
        let pages: [String]
        init(_ pages: [String]) { self.pages = pages }
    }

    init() { cache.countLimit = 512 }

    func pages(_ text: String, layout: SubtitleLayout) -> [String] {
        let key = "\(layout.canvas.width)x\(layout.canvas.height):\(text)" as NSString
        if let entry = cache.object(forKey: key) { return entry.pages }
        let pages = layout.pages(text)
        cache.setObject(Entry(pages), forKey: key)
        return pages
    }

    static func editingTime(for subtitle: VideoSubtitle, current: Double, pageCount: Int) -> Double {
        // 当前就在本句区间时保留当前页；否则定位到第一页内部。
        if current >= subtitle.start, current < subtitle.start + subtitle.duration { return current }
        return subtitle.start + min(0.15, subtitle.duration / Double(max(1, pageCount)) / 2)
    }

    static func pageIndex(count: Int, subtitle: VideoSubtitle, at time: Double) -> Int? {
        let end = subtitle.start + subtitle.duration
        guard count > 0, time >= subtitle.start, time < end else { return nil }
        var low = 0, high = count
        // 直接比较原区间内的页边界，避免取整和浮点除法导致临界帧选错页。
        while low + 1 < high {
            let middle = low + (high - low) / 2
            let start = subtitle.start + subtitle.duration * (Double(middle) / Double(count))
            if time < start { high = middle } else { low = middle }
        }
        return low
    }
}
