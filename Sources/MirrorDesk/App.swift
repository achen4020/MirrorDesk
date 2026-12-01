import AppKit
import SwiftUI

@MainActor
final class DeskDelegate: NSObject, NSApplicationDelegate {
    weak var model: DeskModel?

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model, model.active else { return .terminateNow }
        model.afterStop = { sender.reply(toApplicationShouldTerminate: true) }
        model.stopMirror()
        return .terminateLater
    }
}

@main
struct MirrorDeskApp: App {
    @NSApplicationDelegateAdaptor(DeskDelegate.self) private var delegate
    @StateObject private var model = DeskModel()

    var body: some Scene {
        Window("映台", id: "control") {
            MainView(model: model)
                .onAppear { delegate.model = model }
                .task { await model.monitor() }
        }
        .defaultSize(width: 986, height: 726)
        .windowResizability(.contentMinSize)
        .commands {
            CommandMenu("投屏") {
                Button("刷新设备") { Task { await model.scan(manual: true) } }
                    .keyboardShortcut("r")
                Button(model.active ? "停止投屏" : "开始投屏") {
                    if model.active { model.stopMirror() } else { model.startMirror() }
                }
                .disabled(model.phase == .stopping || (!model.active && model.selected?.ready != true))
                Divider()
                Button("无线连接") { model.page = .wireless }
                Button("运行日志") { model.page = .logs }
                Button("工具设置") { model.page = .tools }
                    .keyboardShortcut(",")
            }
        }
    }
}
