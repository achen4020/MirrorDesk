import AppKit
import Darwin
import SwiftUI

@MainActor
final class DeskDelegate: NSObject, NSApplicationDelegate {
    weak var model: DeskModel?
    private var terminationFallback: DispatchWorkItem?

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model, model.active else { return .terminateNow }
        var replied = false
        let finish: () -> Void = { [weak self] in
            guard !replied else { return }
            replied = true
            self?.terminationFallback?.cancel()
            self?.terminationFallback = nil
            sender.reply(toApplicationShouldTerminate: true)
        }
        model.afterStop = finish
        let fallback = DispatchWorkItem { finish() }
        terminationFallback?.cancel()
        terminationFallback = fallback
        DispatchQueue.main.asyncAfter(deadline: .now() + 12, execute: fallback)
        model.stopMirror()
        return .terminateLater
    }
}

@main
struct MirrorDeskApp: App {
    @NSApplicationDelegateAdaptor(DeskDelegate.self) private var delegate
    @StateObject private var model = DeskModel()

    init() {
        signal(SIGPIPE, SIG_IGN)
    }

    var body: some Scene {
        Window("映台", id: "control") {
            MainView(model: model)
                .onAppear { delegate.model = model }
                .task { await model.monitor() }
        }
        .defaultSize(width: 986, height: 726)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("工具设置") { model.page = .tools }
                    .keyboardShortcut(",")
            }
            CommandMenu("投屏") {
                Button("刷新设备") { Task { await model.scan(manual: true) } }
                    .keyboardShortcut("r")
                    .disabled(model.scanning || model.wifiBusy || model.tools.adb == nil)
                Button(model.active ? "停止投屏" : "开始投屏") {
                    if model.active { model.stopMirror() } else { model.startMirror() }
                }
                .disabled(model.phase == .stopping || (!model.active && (model.wifiBusy || !model.installProgress.isEmpty || !model.engineReady || model.selected?.ready != true)))
                Divider()
                Button("无线连接") { model.page = .wireless }
                Button("运行日志") { model.page = .logs }
            }
        }
    }
}
