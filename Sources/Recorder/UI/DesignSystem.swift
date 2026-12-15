import SwiftUI

/// 颜色、尺寸全部取自设计稿（修订版_方案A_白天/夜间.png）
enum DS {
    static func dyn(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { ap in
            let hex = ap.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        })
    }

    static let sidebar = dyn(0xF4F4F7, 0x2C2C2E)
    static let content = dyn(0xFFFFFF, 0x1C1C1E)
    static let card = dyn(0xFFFFFF, 0x1C1C1E)
    static let cardBorder = dyn(0xE6E6EB, 0x3A3A3C)
    static let field = dyn(0xF4F4F7, 0x2C2C2E)
    static let fieldBorder = dyn(0xE8E8ED, 0x38383A)
    static let track = dyn(0xEBEBEF, 0x3A3A3B)
    static let thumb = dyn(0xFFFFFF, 0x1C1C1E)
    static let navSelected = dyn(0xE8E8ED, 0x3A3A3C)
    static let switchOff = dyn(0xE5E5EA, 0x3A3A3C)
    static let text = dyn(0x1D1D1F, 0xF5F5F7)
    static let secondary = dyn(0x86868B, 0x98989D)
    static let tertiary = dyn(0xAEAEB2, 0x6E6E73)
    static let blue = Color(red: 0.0, green: 0.48, blue: 1.0)
    static let blueGlow = dyn(0xCFE2FF, 0x1D3A66)
    static let green = Color(red: 0.20, green: 0.78, blue: 0.35)
    static let red = Color(red: 1.0, green: 0.23, blue: 0.19)

    // 尺寸（设计稿像素 × 0.6）
    static let labelWidth: CGFloat = 150
    static let fieldWidth: CGFloat = 225
    static let fieldHeight: CGFloat = 29
    static let rowGap: CGFloat = 9
}

/// 灰底下拉框：文字左对齐，右侧小箭头
struct DSDropdown<T: Hashable>: View {
    @Binding var selection: T
    let options: [T]
    let title: (T) -> String
    var width: CGFloat = DS.fieldWidth
    var extra: [(String, () -> Void)] = []

    var body: some View {
        Menu {
            Picker("", selection: $selection) {
                ForEach(options, id: \.self) { Text(title($0)).tag($0) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
            if !extra.isEmpty {
                Divider()
                ForEach(extra.indices, id: \.self) { i in Button(extra[i].0, action: extra[i].1) }
            }
        } label: {
            DSFieldLabel(text: title(selection), width: width)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .frame(width: width, height: DS.fieldHeight)
    }
}

struct DSFieldLabel: View {
    let text: String
    var width: CGFloat = DS.fieldWidth

    var body: some View {
        HStack {
            Text(text).font(.system(size: 13)).foregroundStyle(DS.text).lineLimit(1)
            Spacer(minLength: 4)
            Image(systemName: "chevron.down").font(.system(size: 8.5, weight: .bold)).foregroundStyle(DS.secondary)
        }
        .padding(.horizontal, 10)
        .frame(width: width, height: DS.fieldHeight)
        .background(RoundedRectangle(cornerRadius: 6).fill(DS.field))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(DS.fieldBorder, lineWidth: 0.5))
        .contentShape(Rectangle())
    }
}

/// 灰色轨道 + 白色选中块的分段选择
struct DSSegmented<T: Hashable>: View {
    @Binding var selection: T
    let options: [T]
    let title: (T) -> String
    var segmentWidth: CGFloat = 36
    var height: CGFloat = 26

    var body: some View {
        HStack(spacing: 0) {
            ForEach(options, id: \.self) { o in
                let on = o == selection
                Text(title(o))
                    .font(.system(size: 12.5, weight: on ? .medium : .regular))
                    .foregroundStyle(on ? DS.text : DS.secondary)
                    .frame(width: segmentWidth, height: height - 4)
                    .background(
                        RoundedRectangle(cornerRadius: 5).fill(on ? DS.thumb : .clear)
                            .shadow(color: .black.opacity(on ? 0.12 : 0), radius: 1.5, y: 0.5)
                    )
                    .contentShape(Rectangle())
                    .onTapGesture {
                        withAnimation(Theme.reduceMotion ? nil : .easeOut(duration: 0.15)) { selection = o }
                    }
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 7).fill(DS.track))
    }
}

/// 绿色开关（35×20）
struct DSSwitch: View {
    @Binding var isOn: Bool

    var body: some View {
        ZStack(alignment: isOn ? .trailing : .leading) {
            Capsule().fill(isOn ? DS.green : DS.switchOff).frame(width: 35, height: 20)
            Circle().fill(.white).frame(width: 17, height: 17)
                .shadow(color: .black.opacity(0.2), radius: 1, y: 0.5)
                .padding(1.5)
        }
        .frame(width: 35, height: 20)
        .contentShape(Capsule())
        .onTapGesture {
            withAnimation(Theme.reduceMotion ? nil : .spring(response: 0.25, dampingFraction: 0.8)) { isOn.toggle() }
        }
    }
}
