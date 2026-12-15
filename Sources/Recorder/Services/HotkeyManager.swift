import AppKit
import Carbon.HIToolbox
import Combine

/// 全局快捷键：Carbon RegisterEventHotKey，不需要辅助功能权限
final class HotkeyManager: ObservableObject {
    static let shared = HotkeyManager()
    private static let signature: OSType = 0x52_45_43_44 // 'RECD'

    var onAction: ((HotkeyAction) -> Void)?
    @Published private(set) var registrationErrors: [HotkeyAction: String] = [:]

    private var refs: [EventHotKeyRef] = []
    private var idMap: [UInt32: HotkeyAction] = [:]
    private var pressed: Set<UInt32> = []
    private var nextID: UInt32 = 0
    private var handler: EventHandlerRef?
    private var suspendCount = 0

    func install() {
        guard handler == nil else { return }
        let specs = [UInt32(kEventHotKeyPressed), UInt32(kEventHotKeyReleased)].map {
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: $0)
        }
        let status = specs.withUnsafeBufferPointer { buffer in
            InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
                var hk = EventHotKeyID()
                let st = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                           nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
                guard st == noErr, hk.signature == HotkeyManager.signature else { return OSStatus(eventNotHandledErr) }
                let id = hk.id
                let down = GetEventKind(event) == UInt32(kEventHotKeyPressed)
                DispatchQueue.main.async { HotkeyManager.shared.fire(id, down: down) }
                return noErr
            }, buffer.count, buffer.baseAddress, nil, &handler)
        }
        if status != noErr { Log.write("无法安装快捷键事件处理器：\(status)") }
        reload()
    }

    private func fire(_ id: UInt32, down: Bool) {
        guard suspendCount == 0, let action = idMap[id] else { return }
        if !down { pressed.remove(id); return }
        guard pressed.insert(id).inserted else { return }
        onAction?(action)
    }

    func reload() {
        unregisterAll()
        guard suspendCount == 0 else { return }
        let p = Settings.shared.p
        var errors: [HotkeyAction: String] = [:]
        var seen: [Hotkey: HotkeyAction] = [:]
        for action in HotkeyAction.configurableActions {
            let hk = p.hotkey(action)
            guard !hk.isEmpty else { continue }
            guard handler != nil else {
                errors[action] = "无法启用全局快捷键，可从菜单操作。"
                continue
            }
            if let other = seen[hk] {
                errors[action] = "与本软件「\(other.title)」冲突，快捷键未启用。"
                continue
            }
            seen[hk] = action
            nextID &+= 1
            let result = register(hk, id: nextID)
            if let ref = result.ref {
                refs.append(ref)
                idMap[nextID] = action
            } else {
                errors[action] = "注册失败（\(result.status)），可能被系统或其他软件占用。"
                Log.write("快捷键 \(action.rawValue) \(hk.display) 注册失败：\(result.status)")
            }
        }
        registrationErrors = errors
    }

    private func register(_ hk: Hotkey, id: UInt32) -> (ref: EventHotKeyRef?, status: OSStatus) {
        guard let keyCode = UInt32(exactly: hk.keyCode), hk.hasPrimaryModifier else { return (nil, -50) }
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(keyCode, hk.carbonModifiers, EventHotKeyID(signature: Self.signature, id: id),
                                         GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &ref)
        return (status == noErr ? ref : nil, status)
    }

    private func unregisterAll() {
        refs.forEach { UnregisterEventHotKey($0) }
        refs.removeAll()
        idMap.removeAll()
        pressed.removeAll()
    }

    /// 录制快捷键时暂停全局快捷键，避免按下的组合直接触发功能
    func suspend() {
        suspendCount += 1
        unregisterAll()
    }

    func resume() {
        suspendCount = max(0, suspendCount - 1)
        reload()
    }

    func activeHotkey(_ action: HotkeyAction) -> Hotkey? {
        idMap.values.contains(action) ? Settings.shared.p.hotkey(action) : nil
    }

    /// 试注册一次，判断是否被其他软件占用
    func isAvailable(_ hk: Hotkey) -> Bool {
        guard handler != nil, let ref = register(hk, id: 0).ref else { return false }
        UnregisterEventHotKey(ref)
        return true
    }
}
