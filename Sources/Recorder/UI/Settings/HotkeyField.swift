import SwiftUI
import Carbon.HIToolbox

/// 快捷键录制控件：点击 → 请按下快捷键… → 按下组合键即生效
struct HotkeyField: View {
    let action: HotkeyAction
    @EnvironmentObject var s: Settings
    @ObservedObject private var manager = HotkeyManager.shared

    @State private var recording = false
    @State private var liveMods: NSEvent.ModifierFlags = []
    @State private var error: String?
    @State private var justSet = false
    @State private var setToken = 0

    private var hk: Hotkey { s.p.hotkey(action) }
    private var warning: String? { error ?? (recording ? nil : manager.registrationErrors[action]) }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 10) {
                HStack(spacing: 0) {
                    Button(action: begin) {
                        Text(label)
                            .font(.system(size: isPlaceholder ? 13 : 14, weight: isPlaceholder ? .regular : .medium))
                            .foregroundStyle(textColor)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("录入「\(action.title)」快捷键")
                    .accessibilityLabel("设置「\(action.title)」快捷键")
                    .accessibilityValue(label)

                    if !hk.isEmpty {
                        Rectangle().fill(DS.fieldBorder).frame(width: 1, height: 15)
                        Button(action: clear) {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 13))
                                .foregroundStyle(DS.secondary)
                                .frame(width: DS.fieldHeight, height: DS.fieldHeight)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("清除这个快捷键")
                        .accessibilityLabel("清除「\(action.title)」快捷键")
                    }
                }
                .frame(width: DS.fieldWidth, height: DS.fieldHeight)
                .background(RoundedRectangle(cornerRadius: 7).fill(recording ? DS.content : DS.field))
                .overlay {
                    RoundedRectangle(cornerRadius: 7)
                        .strokeBorder(borderColor, lineWidth: (recording || warning != nil) ? 1.5 : 0.5)
                        .allowsHitTesting(false)
                }
                .background {
                    RoundedRectangle(cornerRadius: 9)
                        .stroke(recording ? DS.blueGlow : .clear, lineWidth: 3.5)
                        .padding(-2)
                }
                .background {
                    if recording {
                        KeyCatcher(onKey: handle, onFlags: { liveMods = $0 }, onCancel: stop)
                            .frame(width: 1, height: 1)
                            .opacity(0)
                            .accessibilityHidden(true)
                    }
                }

                if justSet {
                    Label("已设置", systemImage: "checkmark")
                        .font(.system(size: 12))
                        .foregroundStyle(DS.green)
                        .transition(.opacity)
                }
            }
            if let warning {
                Text(warning).font(.system(size: 11)).foregroundStyle(DS.red)
                    .fixedSize(horizontal: false, vertical: true)
            } else if recording {
                Text("直接按下组合键就设置好了，按 Esc 取消").font(.system(size: 11)).foregroundStyle(DS.secondary)
            }
        }
        .onDisappear(perform: stop)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in stop() }
    }

    private var isPlaceholder: Bool { recording ? liveMods.isEmpty : hk.isEmpty }

    private var label: String {
        if recording {
            return liveMods.isEmpty ? "请按下快捷键…" : Hotkey.symbols(for: liveMods) + " …"
        }
        return hk.isEmpty ? "未绑定" : hk.display
    }

    private var textColor: Color {
        if recording { return DS.blue }
        return hk.isEmpty ? DS.secondary : DS.text
    }

    private var borderColor: Color {
        if warning != nil { return DS.red }
        if recording { return DS.blue }
        return DS.fieldBorder
    }

    private func begin() {
        guard !recording else { return }
        error = nil
        setToken += 1
        justSet = false
        liveMods = []
        recording = true
        manager.suspend()
    }

    private func stop() {
        guard recording else { return }
        recording = false
        liveMods = []
        manager.resume()
    }

    private func clear() {
        error = nil
        setToken += 1
        justSet = false
        s.p.hotkeys[action.rawValue] = Hotkey.none
        if recording { stop() } else { manager.reload() }
    }

    private func handle(_ key: Hotkey) {
        guard recording else { return }
        if key.keyCode == kVK_Escape && key.flags.isEmpty {
            error = nil
            stop()
            return
        }
        guard key.hasPrimaryModifier else {
            error = "要带上 ⌘、⌥ 或 ⌃ 中的至少一个，例如 ⌥\(Hotkey.keyName(key.keyCode))"
            return
        }
        if let name = Hotkey.systemReserved[key] {
            fail("\(key.display) 已被系统「\(name)」占用，换一个吧")
            return
        }
        if let other = HotkeyAction.configurableActions.first(where: { $0 != action && s.p.hotkey($0) == key }) {
            fail("\(key.display) 已被本软件「\(other.title)」占用，换一个吧")
            return
        }
        if !manager.isAvailable(key) {
            fail("\(key.display) 已被其他软件占用，换一个吧")
            return
        }
        s.p.hotkeys[action.rawValue] = key
        error = nil
        stop()
        if manager.registrationErrors[action] != nil { return }
        setToken += 1
        let token = setToken
        withAnimation { justSet = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            if token == setToken { withAnimation { justSet = false } }
        }
    }

    private func fail(_ msg: String) {
        error = msg
        stop()
    }
}

/// 接管键盘的隐形视图
private struct KeyCatcher: NSViewRepresentable {
    var onKey: (Hotkey) -> Void
    var onFlags: (NSEvent.ModifierFlags) -> Void
    var onCancel: () -> Void

    func makeNSView(context: Context) -> CatcherView {
        let v = CatcherView()
        v.onKey = onKey
        v.onFlags = onFlags
        v.onCancel = onCancel
        return v
    }

    func updateNSView(_ v: CatcherView, context: Context) {
        v.onKey = onKey
        v.onFlags = onFlags
        v.onCancel = onCancel
    }

    final class CatcherView: NSView {
        var onKey: ((Hotkey) -> Void)?
        var onFlags: ((NSEvent.ModifierFlags) -> Void)?
        var onCancel: (() -> Void)?
        private var monitor: Any?
        private var done = false

        override var acceptsFirstResponder: Bool { true }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else {
                if let monitor { NSEvent.removeMonitor(monitor) }
                monitor = nil
                return
            }
            DispatchQueue.main.async { window.makeFirstResponder(self) }
            // 点别处即取消
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] e in
                self?.cancel()
                return e
            }
        }

        private func cancel() {
            guard !done else { return }
            done = true
            onCancel?()
        }

        private func emit(_ e: NSEvent) {
            guard !done else { return }
            let hk = Hotkey(key: Int(e.keyCode), e.modifierFlags)
            onKey?(hk)
        }

        override func keyDown(with e: NSEvent) { emit(e) }

        override func performKeyEquivalent(with e: NSEvent) -> Bool {
            if e.type == .keyDown { emit(e); return true }
            return super.performKeyEquivalent(with: e)
        }

        override func flagsChanged(with e: NSEvent) {
            onFlags?(e.modifierFlags.intersection(Hotkey.relevant))
        }

        override func resignFirstResponder() -> Bool {
            cancel()
            return true
        }

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }
    }
}
