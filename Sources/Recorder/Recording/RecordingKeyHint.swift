import AppKit
import ApplicationServices
import AVFoundation
import Carbon.HIToolbox
import CoreImage
import CoreText

/// 只生成固定标签。绝不读取 NSEvent 的 characters（包括忽略修饰键的版本）。
struct RecordingKeyLabel: Equatable {
    let text: String
    private init(_ text: String) { self.text = text }
    static var fixture: Self? { make(Hotkey(key: kVK_ANSI_C, .command)) }

    private static let controls: [Int: String] = [
        kVK_Escape: "Esc", kVK_Return: "↩", kVK_ANSI_KeypadEnter: "⌤", kVK_Tab: "⇥",
        kVK_Delete: "⌫", kVK_ForwardDelete: "⌦", kVK_LeftArrow: "←", kVK_RightArrow: "→",
        kVK_UpArrow: "↑", kVK_DownArrow: "↓", kVK_Home: "↖", kVK_End: "↘",
        kVK_PageUp: "⇞", kVK_PageDown: "⇟",
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
        kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
        kVK_F13: "F13", kVK_F14: "F14", kVK_F15: "F15", kVK_F16: "F16",
        kVK_F17: "F17", kVK_F18: "F18", kVK_F19: "F19", kVK_F20: "F20",
    ]

    /// 组合键须为已知系统快捷键，或由 Carbon 实际分派、且确实在录制中处理的 Recorder 快捷键。
    static func make(_ key: Hotkey, isRepeat: Bool = false, handledByRecorder: Bool = false) -> Self? {
        guard !isRepeat else { return nil }
        let key = Hotkey(key: key.keyCode, key.flags)
        if let name = controls[key.keyCode], key.flags.isEmpty {
            return Self(name)
        }
        guard Hotkey.systemReserved[key] != nil || (handledByRecorder && key.hasPrimaryModifier) else { return nil }
        let name = controls[key.keyCode] ?? Hotkey.keyName(key.keyCode)
        guard !name.hasPrefix("#") else { return nil }
        let parts = Array(key.modifierSymbols).map(String.init) + [name]
        return Self(parts.joined(separator: " "))
    }
}

/// 仅在主线程检查实时状态。AX 失败、超时或不能确认焦点都不展示；不读取值、标题或选中文字。
enum RecordingKeyPrivacy {
    private static let blockedRoles: Set<String> = [
        kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole, kAXSecureTextFieldSubrole,
        kAXSearchFieldSubrole, kAXUnknownRole, kAXApplicationRole,
    ]

    static func allows(secureInput: Bool, role: String?, subrole: String?, editable: Bool = false,
                       protectedContent: Bool = false) -> Bool {
        guard !secureInput, let role, !blockedRoles.contains(role), !editable, !protectedContent else { return false }
        return subrole.map { !blockedRoles.contains($0) } ?? true
    }

    private static func isAvailableOrUnsupported(_ field: Any) -> Bool {
        let value = field as CFTypeRef
        if CFGetTypeID(value) == CFNullGetTypeID() { return true }
        guard CFGetTypeID(value) == AXValueGetTypeID() else { return true }
        let errorValue = value as! AXValue
        var error: AXError = .failure
        return AXValueGetValue(errorValue, .axError, &error) && (error == .attributeUnsupported || error == .noValue)
    }

    static func allowsCurrentFocus() -> Bool {
        guard AccessibilityAccess.isTrusted, !IsSecureEventInputEnabled() else { return false }
        // 本应用的 field editor 可在 AX 元数据更新以前就接管焦点。
        if NSApp.isActive, NSApp.keyWindow?.firstResponder is NSTextInputClient { return false }
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return false }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.05)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return false }
        let focus = value as! AXUIElement
        AXUIElementSetMessagingTimeout(focus, 0.05)
        var metadata: CFArray?
        // AXEditable 并非所有应用都提供；标准文本/密码角色仍无条件禁止。
        let keys = [kAXRoleAttribute, kAXSubroleAttribute, "AXEditable", NSAccessibility.Attribute.containsProtectedContent.rawValue]
        guard AXUIElementCopyMultipleAttributeValues(focus, keys as CFArray, [], &metadata) == .success,
              let fields = metadata as? [Any], fields.count == keys.count,
              fields.dropFirst().allSatisfy(isAvailableOrUnsupported),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return false }
        return allows(secureInput: IsSecureEventInputEnabled(), role: fields[0] as? String,
                      subrole: fields[1] as? String, editable: fields[2] as? Bool == true,
                      protectedContent: fields[3] as? Bool == true)
    }
}

/// 同一张透明角标用于桌面反馈和成片；frame 为视频像素坐标（左下为原点）。
struct RecordingKeyBadge {
    static let duration: TimeInterval = 1.25
    let image: CGImage
    let frame: CGRect

    init?(_ label: RecordingKeyLabel, outputSize: CGSize) {
        let short = min(outputSize.width, outputSize.height)
        guard short.isFinite, short >= 16 else { return nil }
        let margin = floor(min(32, max(2, short * 0.028)))
        let availableWidth = floor(outputSize.width - 2 * margin)
        let availableHeight = floor(outputSize.height - 2 * margin)
        let nominalFont = min(42, max(12, short * 0.045))
        let traits = [kCTFontWeightTrait: 0.3] as CFDictionary
        let descriptor = CTFontDescriptorCreateWithAttributes([kCTFontTraitsAttribute: traits] as CFDictionary)
        func layout(_ fontSize: CGFloat) -> (line: CTLine, ink: CGRect, size: CGSize) {
            let font = CTFontCreateWithFontDescriptor(descriptor, fontSize, nil)
            let attributed = NSAttributedString(string: label.text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1),
            ])
            let line = CTLineCreateWithAttributedString(attributed)
            let ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
            let size = CGSize(width: ceil(ink.width + fontSize * 1.1), height: ceil(max(ink.height, fontSize) + fontSize * 0.50))
            return (line, ink, size)
        }
        let ideal = layout(nominalFont)
        let scale = min(1, availableWidth / ideal.size.width, availableHeight / ideal.size.height)
        let fitted = scale == 1 ? ideal : layout(max(1, floor(nominalFont * scale)))
        let size = fitted.size
        guard size.width.isFinite, size.height.isFinite, size.width >= 1, size.height >= 1,
              size.width <= availableWidth, size.height <= availableHeight,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                                      bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let local = CGRect(origin: .zero, size: size)
        let radius = size.height * 0.26
        context.setFillColor(red: 0.055, green: 0.067, blue: 0.088, alpha: 0.90)
        context.addPath(CGPath(roundedRect: local, cornerWidth: radius, cornerHeight: radius, transform: nil))
        context.fillPath()
        context.textMatrix = .identity
        context.textPosition = CGPoint(x: local.midX - fitted.ink.midX, y: local.midY - fitted.ink.midY)
        CTLineDraw(fitted.line, context)
        guard let image = context.makeImage() else { return nil }
        self.image = image
        self.frame = CGRect(x: margin, y: margin, width: size.width, height: size.height)
    }

    func screenFrame(in rect: CGRect, outputSize: CGSize) -> CGRect {
        let sx = rect.width / outputSize.width, sy = rect.height / outputSize.height
        return frame.applying(CGAffineTransform(scaleX: sx, y: sy)).offsetBy(dx: rect.minX, dy: rect.minY)
    }

    func over(_ image: CIImage) -> CIImage {
        let badge = CIImage(cgImage: self.image)
            .transformed(by: CGAffineTransform(translationX: image.extent.minX + frame.minX,
                                                y: image.extent.minY + frame.minY))
        return badge.composited(over: image)
    }
}

/// 只存一张已过滤标签的位图及其到期时间，不存任何键盘事件。由采集串行队列访问。
struct RecordingKeyHintLifetime {
    private var current: (badge: RecordingKeyBadge, expires: TimeInterval)?

    mutating func show(_ badge: RecordingKeyBadge, at time: TimeInterval) {
        current = (badge, time + RecordingKeyBadge.duration)
    }

    mutating func badge(at time: TimeInterval) -> RecordingKeyBadge? {
        guard let current, time < current.expires else { clear(); return nil }
        return current.badge
    }

    mutating func clear() { current = nil }
}

/// 只使用固定标签和合成图；无需授予键盘或屏幕权限。
enum RecordingKeyHintSelfTest {
    static func run(_ check: (String, Bool) -> Void) {
        func label(_ code: Int, _ flags: NSEvent.ModifierFlags = [], repeated: Bool = false, handled: Bool = false) -> String? {
            RecordingKeyLabel.make(Hotkey(key: code, flags), isRepeat: repeated, handledByRecorder: handled)?.text
        }
        check("按键白名单：常用快捷键、控制键和功能键", label(kVK_ANSI_C, .command) == "⌘ C" &&
              label(kVK_Escape) == "Esc" && label(kVK_Return) == "↩" && label(kVK_LeftArrow) == "←" && label(kVK_F16) == "F16")
        check("按键白名单：只接受实际分派的 Recorder 自定义快捷键", label(kVK_ANSI_Z, .option, handled: true) == "⌥ Z" &&
              label(kVK_ANSI_Z, .option) == nil && label(kVK_ANSI_Z, [], handled: true) == nil)
        check("按键白名单：普通输入、死键、未知键及重复键不显示", label(kVK_ANSI_A) == nil &&
              label(kVK_ANSI_1, .shift) == nil && label(kVK_ANSI_Grave, .option) == nil && label(kVK_Space) == nil &&
              label(255, .command, handled: true) == nil && label(kVK_ANSI_C, .command, repeated: true) == nil &&
              label(kVK_Delete, repeated: true) == nil)
        check("按键隐私：安全输入、密码、可编辑和未知焦点一律不显示", !RecordingKeyPrivacy.allows(secureInput: true, role: kAXButtonRole, subrole: nil) &&
              !RecordingKeyPrivacy.allows(secureInput: false, role: kAXTextFieldRole, subrole: nil) &&
              !RecordingKeyPrivacy.allows(secureInput: false, role: kAXGroupRole, subrole: kAXSecureTextFieldSubrole) &&
              !RecordingKeyPrivacy.allows(secureInput: false, role: kAXGroupRole, subrole: nil, editable: true) &&
              !RecordingKeyPrivacy.allows(secureInput: false, role: kAXGroupRole, subrole: nil, protectedContent: true) &&
              !RecordingKeyPrivacy.allows(secureInput: false, role: nil, subrole: nil) &&
              RecordingKeyPrivacy.allows(secureInput: false, role: kAXButtonRole, subrole: nil))

        let size = CGSize(width: 320, height: 180)
        guard let fixture = RecordingKeyLabel.fixture, let badge = RecordingKeyBadge(fixture, outputSize: size) else {
            check("按键角标：创建合成图", false); return
        }
        let bounds = CGRect(origin: .zero, size: size)
        let base = CIImage(color: CIColor(red: 1, green: 0.6, blue: 0.4)).cropped(to: bounds)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CIContext(options: [.useSoftwareRenderer: true])
        func pixels(_ image: CIImage, _ box: CGRect) -> [UInt8] {
            let row = Int(box.width) * 4
            var result = [UInt8](repeating: 0, count: row * Int(box.height))
            result.withUnsafeMutableBytes {
                context.render(image, toBitmap: $0.baseAddress!, rowBytes: row, bounds: box, format: .RGBA8, colorSpace: space)
            }
            return result
        }
        let before = pixels(base, badge.frame)
        let opposite = CGRect(x: size.width - badge.frame.maxX, y: size.height - badge.frame.maxY,
                              width: badge.frame.width, height: badge.frame.height)
        var lifetime = RecordingKeyHintLifetime()
        lifetime.show(badge, at: 10)
        func compose(at time: Double) -> CIImage { ScreenRecorder.composeFrame(base, badge: lifetime.badge(at: time)) }
        let visible = compose(at: 10)
        let visiblePixels = pixels(visible, badge.frame)
        // 有亮字和暗底，且同一张原始静态帧过期后回到原样。
        let hasGlyph = stride(from: 0, to: visiblePixels.count, by: 4).contains {
            visiblePixels[$0] > 210 && visiblePixels[$0 + 1] > 210 && visiblePixels[$0 + 2] > 210
        }
        check("按键角标：静帧左下角出现并按时消失", hasGlyph && visiblePixels != before &&
              pixels(visible, opposite) == pixels(base, opposite) &&
              pixels(compose(at: 10 + RecordingKeyBadge.duration), badge.frame) == before)
        lifetime.show(badge, at: 20)
        lifetime.clear()
        check("按键角标：暂停清理，恢复后不重现", pixels(compose(at: 20.1), badge.frame) == before)

        let zoom = ScreenRecorder.PushZoom(focus: CGPoint(x: 0.9, y: 0.9), scale: 3)
        let pushed = ScreenRecorder.composeFrame(base, zoom: zoom, badge: badge)
        let pushedBase = ScreenRecorder.composeFrame(base, zoom: zoom)
        // 让圆形镜头直接盖住左下角；透明角标的底色应随背景变化，字形和几何不变。
        let dst = CGRect(x: badge.frame.midX - 25, y: badge.frame.midY - 25, width: 50, height: 50)
        let lensContent = CIImage(color: CIColor(red: 0.1, green: 1, blue: 0.2)).cropped(to: CGRect(origin: .zero, size: dst.size))
        let lens = (lensContent, dst, true, CGFloat(1))
        let circular = ScreenRecorder.composeFrame(base, lens: lens, badge: badge)
        let circularBase = ScreenRecorder.composeFrame(base, lens: lens).cropped(to: bounds)
        let pushedPixels = pixels(pushed, badge.frame), circularPixels = pixels(circular, badge.frame)
        check("按键角标：不随整幅慢推移位", pushedPixels != pixels(pushedBase, badge.frame) &&
              pushedPixels == pixels(badge.over(pushedBase), badge.frame))
        check("按键角标：绘在圆形放大之上", circularPixels != pixels(circularBase, badge.frame) &&
              circularPixels == pixels(badge.over(circularBase), badge.frame))

        let small = CGSize(width: 52, height: 94)
        let smallBadge = RecordingKeyBadge(fixture, outputSize: small)
        let screenRect = CGRect(x: -800, y: 450, width: 26, height: 47)
        let desktop = smallBadge?.screenFrame(in: screenRect, outputSize: small)
        check("按键角标：小竖屏选区及负坐标 Retina 桌面共用边距", smallBadge.map {
            CGRect(origin: .zero, size: small).contains($0.frame) && $0.frame.minX == $0.frame.minY &&
                desktop.map { screenRect.contains($0) && $0.minX < -790 && $0.minY < 460 } == true
        } == true)
    }

    /// 合成源帧→录中合成函数→H.264→解码。不启动 ScreenCaptureKit，不读取屏幕或音频。
    static func encodedStaticFrames(in folder: URL) async throws -> Bool {
        let size = CGSize(width: 320, height: 180), bounds = CGRect(x: 0, y: 0, width: 320, height: 180)
        guard let fixture = RecordingKeyLabel.fixture, let badge = RecordingKeyBadge(fixture, outputSize: size) else { return false }
        let url = folder.appendingPathComponent("key-badge-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height),
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: Int(size.width), kCVPixelBufferHeightKey as String: Int(size.height),
        ])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? RecError("无法创建按键合成测试文件") }
        defer { if writer.status == .writing { writer.cancelWriting() } }
        writer.startSession(atSourceTime: .zero)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CIContext(options: [.useSoftwareRenderer: true])
        let base = CIImage(color: CIColor(red: 0.10, green: 0.86, blue: 0.28)).cropped(to: bounds)
        let zoom = ScreenRecorder.PushZoom(focus: CGPoint(x: 0.8, y: 0.65), scale: 2.5)
        var lifetime = RecordingKeyHintLifetime()
        for frame in 0..<26 {
            let time = Double(frame) / 10
            if frame == 3 || frame == 20 { lifetime.show(badge, at: time) }
            if frame == 22 { lifetime.clear() }
            let image = ScreenRecorder.composeFrame(base, zoom: zoom, badge: lifetime.badge(at: time))
            let deadline = CACurrentMediaTime() + 3
            while !input.isReadyForMoreMediaData, writer.status == .writing, CACurrentMediaTime() < deadline {
                try await Task.sleep(for: .milliseconds(2))
            }
            var buffer: CVPixelBuffer?
            guard input.isReadyForMoreMediaData, let pool = adaptor.pixelBufferPool,
                  CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer else {
                throw writer.error ?? RecError("无法分配按键合成测试帧")
            }
            context.render(image, to: buffer, bounds: bounds, colorSpace: colorSpace)
            guard adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(frame), timescale: 10)) else {
                throw writer.error ?? RecError("无法写入按键合成测试帧")
            }
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? RecError("无法保存按键合成测试文件") }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        func green(_ image: CGImage, at point: CGPoint) -> Int {
            var rgba = [UInt8](repeating: 0, count: 4)
            rgba.withUnsafeMutableBytes {
                context.render(CIImage(cgImage: image), toBitmap: $0.baseAddress!, rowBytes: 4,
                               bounds: CGRect(origin: point, size: CGSize(width: 1, height: 1)),
                               format: .RGBA8, colorSpace: colorSpace)
            }
            return Int(rgba[1])
        }
        let lowerLeft = CGPoint(x: badge.frame.minX + 4, y: floor(badge.frame.midY))
        let upperRight = CGPoint(x: size.width - lowerLeft.x - 1, y: size.height - lowerLeft.y - 1)
        for (frame, visible) in [(1, false), (8, true), (17, false), (21, true), (24, false)] {
            let (image, _) = try await generator.image(at: CMTime(value: Int64(frame), timescale: 10))
            let actual = green(image, at: lowerLeft)
            guard green(image, at: upperRight) > 170, visible ? actual < 145 : actual > 170 else { return false }
        }
        return true
    }
}
