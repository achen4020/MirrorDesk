import AppKit
import SwiftUI

struct WirelessRemedyButton: View {
    @ObservedObject var model: DeskModel

    var body: some View {
        switch model.networkRemedy {
        case .openSettings:
            Button("打开本地网络设置") {
                if let url = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_LocalNetwork"),
                   NSWorkspace.shared.open(url) { return }
                model.report(DeskError("请打开「系统设置 → 隐私与安全性 → 本地网络」，允许映台访问。"))
            }
        case .restartADB:
            Button("重启 ADB 并重试") { Task { await model.restartADBAndRetry() } }
                .disabled(model.wifiBusy || model.scanning || model.active || model.filesBusy)
                .help("仅在本机 ADB 的设备列表为空时重启服务，并从映台重试连接。")
        case .pair:
            Button("重新配对此 Mac") { model.openPairing() }
                .disabled(model.wifiBusy || model.active)
        case nil: EmptyView()
        }
    }
}

// Colors, spacing and component rules are documented in docs/界面设计.md.
enum Ink {
    static func adaptive(_ day: UInt32, _ night: UInt32, dayAlpha: CGFloat = 1, nightAlpha: CGFloat = 1) -> Color {
        func make(_ hex: UInt32, _ alpha: CGFloat) -> NSColor {
            NSColor(srgbRed: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
                    blue: CGFloat(hex & 255) / 255, alpha: alpha)
        }
        return Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? make(night, nightAlpha) : make(day, dayAlpha)
        })
    }
    static let canvas = adaptive(0xDFE4EA, 0x151B29)
    static let glow = adaptive(0xA9CBEF, 0x1F4470)
    static let card = adaptive(0xF7F9FC, 0x263045, dayAlpha: 0.74, nightAlpha: 0.7)
    static let cardEdge = adaptive(0xFFFFFF, 0xAAC3EB, dayAlpha: 0.55, nightAlpha: 0.16)
    static let surface = adaptive(0xFFFFFF, 0x2B3650)
    static let line = adaptive(0x465A7D, 0xAAC3EB, dayAlpha: 0.2, nightAlpha: 0.18)
    static let selected = adaptive(0xFFFFFF, 0xFFFFFF, dayAlpha: 0.8, nightAlpha: 0.11)
    static let text = adaptive(0x0F1A3A, 0xEEF3FC)
    static let secondary = adaptive(0x515D75, 0xA3B0C8)
    static let accent = adaptive(0x1F6FC2, 0x6DB5F7)
    static let action = adaptive(0x0D1B42, 0xDBE9FB)
    static let onAction = adaptive(0xFFFFFF, 0x0D1B42)
    static let spot = adaptive(0xD42A68, 0xFF6F9F)
    static let warning = adaptive(0xB25A00, 0xFFB057)
    static let waveDeep = adaptive(0x5AA9F0, 0x3D8AD6)
    static let wavePale = adaptive(0xB9D9F7, 0x274D78)
}

struct Backdrop: View {
    var body: some View {
        GeometryReader { area in
            let reach = max(area.size.width, area.size.height) * 0.42
            ZStack {
                Ink.canvas
                glow(.init(x: 0, y: 0.72), reach)
                glow(.init(x: 1, y: 0), reach)
                glow(.init(x: 0.5, y: 1.05), reach).opacity(0.7)
            }
        }.accessibilityHidden(true)
    }

    private func glow(_ center: UnitPoint, _ radius: CGFloat) -> some View {
        RadialGradient(colors: [Ink.glow, Ink.glow.opacity(0)], center: center, startRadius: 0, endRadius: radius)
    }
}

extension View {
    func card(radius: CGFloat = 18) -> some View {
        background(Ink.card, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Ink.cardEdge))
    }

    // Menus draw their own label so they match the pill buttons on every macOS version.
    func plainMenu() -> some View {
        menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
    }

    func inputBox() -> some View { modifier(InputBox()) }
}

private struct InputBox: ViewModifier {
    @FocusState private var focused: Bool
    func body(content: Content) -> some View {
        content.textFieldStyle(.plain).focused($focused)
            .padding(.horizontal, 12).padding(.vertical, 7)
            .background(Ink.surface, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10)
                .strokeBorder(focused ? Ink.accent : Ink.line, lineWidth: focused ? 2 : 1))
    }
}

struct PillButton: ButtonStyle {
    var primary = false
    var wide = false
    func makeBody(configuration: Configuration) -> some View { Face(configuration: configuration, primary: primary, wide: wide) }

    private struct Face: View {
        let configuration: Configuration
        let primary: Bool
        let wide: Bool
        @Environment(\.isEnabled) private var enabled
        var body: some View {
            configuration.label
                .font(.system(size: 12.5, weight: primary ? .semibold : .regular)).lineLimit(1)
                .padding(.horizontal, 14).frame(height: wide ? 38 : 31)
                .frame(maxWidth: wide ? .infinity : nil)
                .foregroundStyle(primary ? Ink.onAction : Ink.text)
                .background(primary ? Ink.action : Ink.surface, in: Capsule())
                .overlay(Capsule().strokeBorder(primary ? Color.clear : Ink.line))
                .contentShape(Capsule())
                .opacity(enabled ? (configuration.isPressed ? 0.72 : 1) : 0.45)
        }
    }
}

struct RoundButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Face(configuration: configuration) }

    private struct Face: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var enabled
        var body: some View {
            configuration.label.labelStyle(.iconOnly)
                .font(.system(size: 12.5, weight: .medium)).foregroundStyle(Ink.text)
                .frame(width: 31, height: 31).background(Ink.surface, in: Circle()).contentShape(Circle())
                .opacity(enabled ? (configuration.isPressed ? 0.65 : 1) : 0.45)
        }
    }
}

struct PillLabel: View {
    let title: String
    var symbol: String? = nil
    var body: some View {
        HStack(spacing: 6) {
            if let symbol { Image(systemName: symbol) }
            Text(title).lineLimit(1).truncationMode(.middle)
            Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(Ink.secondary)
        }
        .font(.system(size: 12.5)).foregroundStyle(Ink.text)
        .padding(.horizontal, 14).frame(height: 31)
        .background(Ink.surface.opacity(0.45), in: Capsule())
        .overlay(Capsule().strokeBorder(Ink.line)).contentShape(Capsule())
    }
}

struct PillPicker<Value: Hashable>: View {
    let values: [Value]
    @Binding var selection: Value
    let title: (Value) -> String
    var body: some View {
        HStack(spacing: 3) {
            ForEach(values, id: \.self) { value in
                Button { selection = value } label: {
                    Text(title(value)).font(.system(size: 12.5, weight: value == selection ? .medium : .regular))
                        .foregroundStyle(value == selection ? Ink.text : Ink.secondary)
                        .padding(.horizontal, 18).frame(height: 29)
                        .background(value == selection ? Ink.surface : Color.clear, in: Capsule())
                        .contentShape(Capsule())
                }.buttonStyle(.plain)
                    .accessibilityAddTraits(value == selection ? .isSelected : [])
            }
        }.padding(3).background(Ink.card, in: Capsule()).overlay(Capsule().strokeBorder(Ink.cardEdge))
    }
}

struct Panel<Content: View>: View {
    var padding: CGFloat = 20
    @ViewBuilder let content: () -> Content
    var body: some View {
        VStack(alignment: .leading, spacing: 13, content: content)
            .padding(padding).frame(maxWidth: .infinity, alignment: .leading).card()
    }
}

struct Hairline: View {
    var body: some View { Rectangle().fill(Ink.line).frame(height: 1) }
}

struct Subhead: View {
    let title: String
    var body: some View { Text(title).font(.system(size: 15.5, weight: .medium)) }
}

struct SectionTitle: View {
    let title: String
    var body: some View { Text(title).font(.system(size: 24, weight: .medium)).lineLimit(1).fixedSize() }
}

struct Wave: Shape {
    let left: CGFloat
    let dip: CGFloat
    let right: CGFloat
    func path(in rect: CGRect) -> Path {
        Path { path in
            path.move(to: CGPoint(x: 0, y: rect.height * left))
            path.addCurve(to: CGPoint(x: rect.width, y: rect.height * right),
                          control1: CGPoint(x: rect.width * 0.28, y: rect.height * dip),
                          control2: CGPoint(x: rect.width * 0.6, y: rect.height * dip))
            path.addLine(to: CGPoint(x: rect.width, y: rect.height))
            path.addLine(to: CGPoint(x: 0, y: rect.height))
            path.closeSubpath()
        }
    }
}

struct WaveArt: View {
    var body: some View {
        ZStack {
            Wave(left: 0.5, dip: 0.9, right: 0.05).fill(Ink.wavePale.opacity(0.5))
            Wave(left: 0.68, dip: 0.95, right: 0.28)
                .fill(LinearGradient(colors: [Ink.wavePale, Ink.waveDeep], startPoint: .leading, endPoint: .trailing))
        }.accessibilityHidden(true)
    }
}

struct DeviceArt: View {
    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            VStack(spacing: 0) {
                RoundedRectangle(cornerRadius: 11).fill(Ink.surface)
                    .overlay(RoundedRectangle(cornerRadius: 5).fill(Ink.wavePale).padding(8))
                    .frame(width: 146, height: 96)
                Rectangle().fill(Ink.surface).frame(width: 8, height: 14)
                Capsule().fill(Ink.surface).frame(width: 48, height: 6)
            }.padding(.trailing, 32).padding(.bottom, 14)
            RoundedRectangle(cornerRadius: 12).fill(Ink.action)
                .overlay(RoundedRectangle(cornerRadius: 8).fill(Ink.waveDeep).padding(4.5))
                .frame(width: 56, height: 102)
        }.accessibilityHidden(true)
    }
}

struct DeskMark: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 3.5).strokeBorder(Ink.spot, lineWidth: 2.4)
                .frame(width: 17, height: 13).offset(x: -3, y: -3)
            RoundedRectangle(cornerRadius: 3).fill(Ink.spot).frame(width: 10, height: 14).offset(x: 6, y: 3)
        }.frame(width: 25, height: 23).accessibilityHidden(true)
    }
}

struct StatPicker: View {
    let label: String
    let symbol: String
    let values: [Int]
    @Binding var selection: Int
    let format: (Int) -> (value: String, unit: String)

    private func title(_ value: Int) -> String {
        let text = format(value)
        return text.unit.isEmpty ? text.value : text.value + " " + text.unit
    }

    var body: some View {
        Menu {
            Picker(label, selection: $selection) {
                ForEach(values, id: \.self) { Text(title($0)).tag($0) }
            }.pickerStyle(.inline).labelsHidden()
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(format(selection).value).font(.system(size: 23, weight: .medium)).monospacedDigit()
                    Text(format(selection).unit).font(.system(size: 12)).foregroundStyle(Ink.secondary)
                    Spacer(minLength: 2)
                    Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold)).foregroundStyle(Ink.secondary)
                }.lineLimit(1).minimumScaleFactor(0.75)
                HStack(spacing: 5) {
                    Image(systemName: symbol).foregroundStyle(Ink.spot)
                    Text(label).foregroundStyle(Ink.secondary).lineLimit(1)
                }.font(.system(size: 11.5))
            }
            .foregroundStyle(Ink.text).padding(.horizontal, 16).padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }
        .plainMenu().frame(maxWidth: .infinity)
        .accessibilityLabel(label).accessibilityValue(title(selection))
    }
}

struct ToggleRow: View {
    let label: String
    @Binding var value: Bool
    var body: some View {
        HStack(spacing: 8) {
            Text(label)
            Spacer(minLength: 3)
            Toggle(label, isOn: $value).labelsHidden().toggleStyle(.switch).controlSize(.small)
        }.frame(minHeight: 38)
    }
}

struct DeviceMenu: View {
    @ObservedObject var model: DeskModel
    let title: String
    var body: some View {
        Menu {
            // Phones with duplicate serials share an id.
            ForEach(Array(model.devices.enumerated()), id: \.offset) { _, device in
                Button {
                    model.select(device.id)
                } label: {
                    let name = device.model + " · " + device.kind.rawValue + " · " + (device.ready ? device.id : device.stateName)
                    if device.id == model.selectedID { Label(name, systemImage: "checkmark") }
                    else { Text(name) }
                }
                .disabled((device.kind == .wireless && !device.ready) || device.state == AndroidDevice.duplicateState)
            }
        } label: { PillLabel(title: title) }
        .plainMenu().fixedSize().disabled(model.devices.isEmpty || model.active || model.wifiBusy || model.filesBusy || !model.installProgress.isEmpty)
    }
}

@MainActor
func chooseDirectory(title: String, current: URL? = nil) -> URL? {
    let panel = NSOpenPanel()
    panel.title = title
    panel.prompt = "选择"
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = false
    panel.directoryURL = current
    return panel.runModal() == .OK ? panel.url : nil
}
