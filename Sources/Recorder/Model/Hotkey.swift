import AppKit
import Carbon.HIToolbox

enum HotkeyAction: String, Codable, CaseIterable {
    case recordToggle, pauseToggle, annotateToggle, zoomToggle, pushZoomToggle
    case marker, spotlight, teleprompter, mosaic
    case audioToggle, audioPause
    case toolbarToggle

    static let videoActions: [Self] = [.recordToggle, .pauseToggle, .annotateToggle, .zoomToggle, .pushZoomToggle, .marker, .toolbarToggle]
    static let audioActions: [Self] = [.audioToggle, .audioPause]
    static let configurableActions = videoActions + audioActions

    var title: String {
        switch self {
        case .recordToggle: "开始/停止录屏"
        case .pauseToggle: "暂停/恢复录屏"
        case .annotateToggle: "开始/停止标注"
        case .zoomToggle: "打开/关闭圆形放大"
        case .pushZoomToggle: "打开/关闭整幅慢推"
        case .marker: "打点标记"
        case .toolbarToggle: "显示/隐藏工具条"
        case .spotlight: "聚光灯"
        case .teleprompter: "提词器"
        case .mosaic: "马赛克"
        case .audioToggle: "开始/停止录音"
        case .audioPause: "暂停/继续录音"
        }
    }

    static let defaultMap: [String: Hotkey] = [
        recordToggle.rawValue: Hotkey(key: kVK_ANSI_W, .option),
        pauseToggle.rawValue: Hotkey(key: kVK_ANSI_P, .option),
        annotateToggle.rawValue: Hotkey(key: kVK_ANSI_A, [.option, .shift]),
        zoomToggle.rawValue: Hotkey(key: kVK_ANSI_Z, .option),
        pushZoomToggle.rawValue: Hotkey(key: kVK_ANSI_Z, [.option, .shift]),
        marker.rawValue: Hotkey(key: kVK_ANSI_M, .option),
        toolbarToggle.rawValue: Hotkey(key: kVK_ANSI_H, [.option, .shift]),
        spotlight.rawValue: Hotkey(key: kVK_ANSI_S, .option),
        teleprompter.rawValue: Hotkey(key: kVK_ANSI_T, .option),
        mosaic.rawValue: Hotkey(key: kVK_ANSI_B, .option),
        audioToggle.rawValue: Hotkey(key: kVK_ANSI_T, .command),
        audioPause.rawValue: Hotkey(key: kVK_ANSI_P, [.option, .shift]),
    ]

    /// 已存的条目（包括主动清除的 .none）优先；仅为缺失的动作补默认值。
    static func mergingDefaults(into stored: [String: Hotkey]) -> [String: Hotkey] {
        var merged = stored
        var used = Set(configurableActions.compactMap { stored[$0.rawValue] }.filter { !$0.isEmpty })
        for action in allCases where merged[action.rawValue] == nil {
            let key = defaultMap[action.rawValue] ?? .none
            if configurableActions.contains(action), !key.isEmpty {
                merged[action.rawValue] = used.insert(key).inserted ? key : Hotkey.none
            } else {
                merged[action.rawValue] = key
            }
        }
        return merged
    }
}

struct Hotkey: Codable, Equatable, Hashable {
    var keyCode: Int
    var mods: UInt

    static let none = Hotkey(keyCode: -1, mods: 0)
    static let relevant: NSEvent.ModifierFlags = [.command, .option, .control, .shift]

    init(keyCode: Int, mods: UInt) {
        self.keyCode = keyCode
        self.mods = mods
    }

    init(key: Int, _ flags: NSEvent.ModifierFlags) {
        keyCode = key
        mods = flags.intersection(Hotkey.relevant).rawValue
    }

    var isEmpty: Bool { keyCode < 0 }
    var flags: NSEvent.ModifierFlags { NSEvent.ModifierFlags(rawValue: mods) }
    var hasPrimaryModifier: Bool { !flags.intersection([.command, .option, .control]).isEmpty }

    var modifierSymbols: String { Hotkey.symbols(for: flags) }

    static func symbols(for f: NSEvent.ModifierFlags) -> String {
        var s = ""
        if f.contains(.control) { s += "⌃" }
        if f.contains(.option) { s += "⌥" }
        if f.contains(.shift) { s += "⇧" }
        if f.contains(.command) { s += "⌘" }
        return s
    }

    var display: String {
        isEmpty ? "" : modifierSymbols + Hotkey.keyName(keyCode)
    }

    /// 按键提示用：符号之间留空格，例如「⌘ C」
    var spacedDisplay: String {
        (Array(modifierSymbols).map(String.init) + [Hotkey.keyName(keyCode)]).joined(separator: " ")
    }

    var carbonModifiers: UInt32 {
        var m: UInt32 = 0
        if flags.contains(.command) { m |= UInt32(cmdKey) }
        if flags.contains(.option) { m |= UInt32(optionKey) }
        if flags.contains(.control) { m |= UInt32(controlKey) }
        if flags.contains(.shift) { m |= UInt32(shiftKey) }
        return m
    }

    static func keyName(_ code: Int) -> String {
        if let n = names[code] { return n }
        return "#\(code)"
    }

    private static let names: [Int: String] = [
        kVK_ANSI_A: "A", kVK_ANSI_B: "B", kVK_ANSI_C: "C", kVK_ANSI_D: "D", kVK_ANSI_E: "E",
        kVK_ANSI_F: "F", kVK_ANSI_G: "G", kVK_ANSI_H: "H", kVK_ANSI_I: "I", kVK_ANSI_J: "J",
        kVK_ANSI_K: "K", kVK_ANSI_L: "L", kVK_ANSI_M: "M", kVK_ANSI_N: "N", kVK_ANSI_O: "O",
        kVK_ANSI_P: "P", kVK_ANSI_Q: "Q", kVK_ANSI_R: "R", kVK_ANSI_S: "S", kVK_ANSI_T: "T",
        kVK_ANSI_U: "U", kVK_ANSI_V: "V", kVK_ANSI_W: "W", kVK_ANSI_X: "X", kVK_ANSI_Y: "Y",
        kVK_ANSI_Z: "Z",
        kVK_ANSI_0: "0", kVK_ANSI_1: "1", kVK_ANSI_2: "2", kVK_ANSI_3: "3", kVK_ANSI_4: "4",
        kVK_ANSI_5: "5", kVK_ANSI_6: "6", kVK_ANSI_7: "7", kVK_ANSI_8: "8", kVK_ANSI_9: "9",
        kVK_ANSI_Minus: "-", kVK_ANSI_Equal: "=", kVK_ANSI_LeftBracket: "[", kVK_ANSI_RightBracket: "]",
        kVK_ANSI_Semicolon: ";", kVK_ANSI_Quote: "'", kVK_ANSI_Comma: ",", kVK_ANSI_Period: ".",
        kVK_ANSI_Slash: "/", kVK_ANSI_Backslash: "\\", kVK_ANSI_Grave: "`",
        kVK_Return: "↩", kVK_Tab: "⇥", kVK_Space: "空格", kVK_Delete: "⌫", kVK_ForwardDelete: "⌦",
        kVK_Escape: "Esc", kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
        kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞", kVK_PageDown: "⇟",
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
        kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
    ]

    /// 常用的系统/通用快捷键，录制快捷键时用于冲突提示
    static let systemReserved: [Hotkey: String] = {
        var m: [Hotkey: String] = [:]
        func add(_ k: Int, _ f: NSEvent.ModifierFlags, _ name: String) { m[Hotkey(key: k, f)] = name }
        add(kVK_ANSI_C, .command, "拷贝")
        add(kVK_ANSI_V, .command, "粘贴")
        add(kVK_ANSI_X, .command, "剪切")
        add(kVK_ANSI_Z, .command, "撤销")
        add(kVK_ANSI_Z, [.command, .shift], "重做")
        add(kVK_ANSI_A, .command, "全选")
        add(kVK_ANSI_S, .command, "存储")
        add(kVK_ANSI_Q, .command, "退出")
        add(kVK_ANSI_W, .command, "关闭窗口")
        add(kVK_ANSI_H, .command, "隐藏")
        add(kVK_ANSI_M, .command, "最小化")
        add(kVK_ANSI_N, .command, "新建")
        add(kVK_ANSI_O, .command, "打开")
        add(kVK_ANSI_P, .command, "打印")
        add(kVK_ANSI_F, .command, "查找")
        add(kVK_ANSI_Comma, .command, "设置")
        add(kVK_Tab, .command, "切换应用")
        add(kVK_Space, .command, "聚焦搜索")
        add(kVK_Space, .control, "切换输入法")
        add(kVK_ANSI_3, [.command, .shift], "截取整个屏幕")
        add(kVK_ANSI_4, [.command, .shift], "截取所选部分")
        add(kVK_ANSI_5, [.command, .shift], "截屏和录屏")
        add(kVK_ANSI_Q, [.command, .control], "锁定屏幕")
        add(kVK_ANSI_F, [.command, .control], "全屏")
        add(kVK_Escape, [.command, .option], "强制退出")
        return m
    }()
}
