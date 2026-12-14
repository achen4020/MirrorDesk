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
                .disabled(model.wifiBusy || model.scanning || model.active)
                .help("仅在本机 ADB 的设备列表为空时重启服务，并从映台重试连接。")
        case .pair:
            Button("重新配对此 Mac") { model.openPairing() }
                .disabled(model.wifiBusy || model.active)
        case nil: EmptyView()
        }
    }
}

enum Ink {
    static func adaptive(_ day: UInt32, _ night: UInt32) -> Color {
        func make(_ hex: UInt32) -> NSColor {
            NSColor(srgbRed: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
                    blue: CGFloat(hex & 255) / 255, alpha: 1)
        }
        return Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? make(night) : make(day)
        })
    }
    static let canvas = adaptive(0xF7F8F6, 0x191D1D)
    static let rail = adaptive(0xEEF1ED, 0x202625)
    static let surface = adaptive(0xFFFFFF, 0x272D2C)
    static let line = adaptive(0xDAE1DC, 0x3C4643)
    static let selected = adaptive(0xD8E7DF, 0x28473E)
    static let accent = adaptive(0x126B57, 0x7BD3AE)
    static let secondary = adaptive(0x566660, 0xA9BBB2)
}

struct Panel<Content: View>: View {
    var padding: CGFloat = 17
    @ViewBuilder let content: () -> Content
    var body: some View {
        VStack(alignment: .leading, spacing: 12, content: content)
            .padding(padding).frame(maxWidth: .infinity, alignment: .leading)
            .background(Ink.surface, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Ink.line, lineWidth: 1))
    }
}

struct Subhead: View {
    let title: String
    var body: some View { Text(title).font(.system(size: 15, weight: .semibold)) }
}

struct SectionTitle: View {
    let title: String
    var body: some View { Text(title).font(.system(size: 25, weight: .bold)).tracking(-0.7) }
}

struct DeviceArt: View {
    var body: some View {
        Canvas { c, size in
            let sx = size.width / 170, sy = size.height / 116
            c.scaleBy(x: sx, y: sy)
            let stroke = StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round)
            let pale = Color(red: 0.65, green: 0.87, blue: 0.77)
            let bright = Color(red: 0.75, green: 0.96, blue: 0.74)
            let screen = Path(roundedRect: CGRect(x: 8, y: 12, width: 122, height: 76), cornerRadius: 8)
            c.fill(screen, with: .color(Color.white.opacity(0.025)))
            c.stroke(screen, with: .color(pale.opacity(0.72)), style: stroke)
            func line(_ points: [CGPoint], _ color: Color, _ width: CGFloat) {
                var path = Path()
                guard let first = points.first else { return }
                path.move(to: first)
                for point in points.dropFirst() { path.addLine(to: point) }
                c.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round))
            }
            line([.init(x: 8, y: 76), .init(x: 111, y: 76)], pale.opacity(0.45), 1.2)
            line([.init(x: 62, y: 89), .init(x: 59, y: 100), .init(x: 82, y: 100), .init(x: 78, y: 89)], pale.opacity(0.65), 1.8)
            line([.init(x: 46, y: 101), .init(x: 94, y: 101)], pale.opacity(0.85), 2)
            let phone = Path(roundedRect: CGRect(x: 113, y: 41, width: 45, height: 68), cornerRadius: 8)
            c.fill(phone, with: .color(Color(red: 0.12, green: 0.31, blue: 0.27)))
            c.stroke(phone, with: .color(bright), style: stroke)
            line([.init(x: 131, y: 47), .init(x: 141, y: 47)], bright.opacity(0.85), 2)
            line([.init(x: 130, y: 101), .init(x: 141, y: 101)], bright.opacity(0.85), 2)
            for offset in [0, 7, 14] {
                let x = CGFloat(32 + offset)
                let y = CGFloat(63 - offset)
                var p = Path()
                p.move(to: .init(x: x, y: 70))
                p.addQuadCurve(to: .init(x: 25, y: y), control: .init(x: x, y: y))
                c.stroke(p, with: .color(pale.opacity(0.82)), style: StrokeStyle(lineWidth: 1.7, lineCap: .round))
            }
        }.accessibilityHidden(true)
    }
}

struct DeskMark: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10).fill(LinearGradient(colors: [
                Color(red: 0.10, green: 0.32, blue: 0.27), Color(red: 0.11, green: 0.48, blue: 0.35)
            ], startPoint: .bottomLeading, endPoint: .topTrailing))
            Image(systemName: "rectangle.on.rectangle.angled").font(.system(size: 20, weight: .medium))
                .foregroundStyle(Color(red: 0.82, green: 0.98, blue: 0.83))
        }.frame(width: 38, height: 38).accessibilityHidden(true)
    }
}

struct ConfigPicker: View {
    let label: String
    let symbol: String
    let values: [Int]
    @Binding var selection: Int
    let format: (Int) -> String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(label, systemImage: symbol).font(.system(size: 12, weight: .medium)).foregroundStyle(Ink.secondary)
            Picker(label, selection: $selection) {
                ForEach(values, id: \.self) { Text(format($0)).tag($0) }
            }
            .labelsHidden().pickerStyle(.menu).frame(maxWidth: .infinity)
            .controlSize(.regular)
        }
        .padding(.horizontal, 13).padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Ink.surface, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Ink.line, lineWidth: 1))
    }
}

struct ToggleRow: View {
    let label: String
    let symbol: String
    @Binding var value: Bool
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).frame(width: 19).foregroundStyle(Ink.secondary)
            Text(label)
            Spacer(minLength: 3)
            Toggle(label, isOn: $value).labelsHidden().toggleStyle(.switch).controlSize(.small)
        }
        .frame(minHeight: 23)
    }
}

struct DeviceMenu: View {
    @ObservedObject var model: DeskModel
    let title: String
    var body: some View {
        Menu {
            ForEach(model.devices) { device in
                Button {
                    model.select(device.id)
                } label: {
                    let name = device.model + " · " + device.kind.rawValue + " · " + (device.ready ? device.id : device.stateName)
                    if device.id == model.selectedID { Label(name, systemImage: "checkmark") }
                    else { Text(name) }
                }
                .disabled(device.kind == .wireless && !device.ready)
            }
        } label: { Text(title) }
        .fixedSize().disabled(model.devices.isEmpty || model.active || model.wifiBusy)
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
