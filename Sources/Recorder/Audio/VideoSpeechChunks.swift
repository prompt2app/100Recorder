import Foundation

/// 以 16 kHz 采样帧保存原视频时标。每次只保留一个短段及切点上下文。
struct VideoSpeechChunks {
    static let rate: Int64 = 16_000
    private static let coreLimit = rate * 75 / 10
    private static let context = rate / 4
    private static let window = rate / 50 // 20 ms

    struct Chunk {
        let samples: [Float]
        let start: Int64
        let core: Range<Int64>

        var audio: Range<Int64> { start..<(start + Int64(samples.count)) }
        var times: Range<Double> { seconds(audio) }

        private func seconds(_ frames: Range<Int64>) -> Range<Double> {
            Double(frames.lowerBound) / Double(rate)..<Double(frames.upperBound) / Double(rate)
        }

        /// 音量只用于寻找尚未覆盖的有声区间，任何基础段都会先送识别（包括轻声）。
        func uncovered(by words: [Range<Double>]) -> [Range<Int64>] {
            let padding = 0.25 // 为识别时标误差及词间短间隙留容差。
            let minimum = window * (words.isEmpty ? 6 : 12)
            var word = 0
            var result: [Range<Int64>] = []
            var first: Int64?
            var last: Int64 = 0
            var active: Int64 = 0
            func flush() {
                if let first, active >= minimum { result.append(first..<last) }
                first = nil
                active = 0
            }
            var frame = core.lowerBound
            while frame < core.upperBound {
                let end = min(frame + window, core.upperBound)
                let time = Double(frame + (end - frame) / 2) / Double(rate)
                while word < words.count, words[word].upperBound + padding < time { word += 1 }
                if word < words.count, words[word].lowerBound - padding <= time {
                    flush()
                } else if energy(in: samples, from: frame - start, to: end - start) >= 0.008 * 0.008 {
                    if first != nil, frame - last > rate / 4 { flush() }
                    if first == nil { first = frame }
                    last = end
                    active += end - frame
                }
                frame = end
            }
            flush()
            return result
        }

        func slice(_ range: Range<Int64>) -> Chunk? {
            let lower = max(audio.lowerBound, range.lowerBound - context)
            let upper = min(audio.upperBound, range.upperBound + context)
            guard lower..<upper != audio else { return nil }
            return Chunk(samples: Array(samples[Int(lower - start)..<Int(upper - start)]),
                         start: lower, core: range)
        }
    }

    private var samples: [Float] = []
    private var start: Int64 = 0
    private var coreStart: Int64 = 0
    var end: Int64 { start + Int64(samples.count) }
    var remaining: Int64 { coreStart + Self.coreLimit + Self.context - end }

    mutating func reset(at frame: Int64) {
        samples.removeAll(keepingCapacity: true)
        start = frame
        coreStart = frame
    }

    mutating func append(_ frames: UnsafeBufferPointer<Float>) {
        samples.append(contentsOf: frames)
    }

    mutating func appendSilence(_ count: Int64) {
        samples.append(contentsOf: repeatElement(0, count: Int(count)))
    }

    mutating func take(final: Bool = false) -> Chunk? {
        guard end > coreStart, final || remaining == 0 else { return nil }
        let pause = final ? nil : pauseCut()
        let cut = final ? end : (pause ?? coreStart + Self.coreLimit)
        let overlap = final || pause != nil ? 0 : Self.context
        let chunk = Chunk(samples: Array(samples.prefix(Int(cut + overlap - start))),
                          start: start, core: coreStart..<cut)
        let keepFrom = cut - overlap
        samples.removeFirst(Int(keepFrom - start))
        start = keepFrom
        coreStart = cut
        return chunk
    }

    /// 在目标切点前 1.5 秒找最近一段持续至少 160 ms 的低能量停顿。
    private func pauseCut() -> Int64? {
        var upper = coreStart + Self.coreLimit
        let lower = upper - Self.rate * 15 / 10
        var quiet: Int64 = 0
        while upper > lower {
            let from = upper - Self.window
            if Self.energy(in: samples, from: from - start, to: upper - start) < 0.003 * 0.003 {
                quiet += Self.window
                if quiet == Self.window * 8 { return from + quiet / 2 }
            } else {
                quiet = 0
            }
            upper = from
        }
        return nil
    }

    private static func energy(in samples: [Float], from: Int64, to: Int64) -> Float {
        samples[Int(from)..<Int(to)].reduce(Float(0)) { $0 + $1 * $1 } / Float(to - from)
    }
}
