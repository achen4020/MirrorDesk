import AppKit
import Darwin
import SwiftUI

@MainActor
final class DeskDelegate: NSObject, NSApplicationDelegate {
    weak var model: DeskModel?
    // Returns true to cancel the running file job, false to let it finish before quitting.
    var shouldCancelFileJob: (String) -> Bool = DeskDelegate.askToCancelFileJob
    var replyToTermination: (NSApplication) -> Void = { $0.reply(toApplicationShouldTerminate: true) }
    private var terminationFallback: DispatchWorkItem?

    private static func askToCancelFileJob(_ progress: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = "文件任务尚未完成"
        alert.informativeText = progress + "\n取消后，已完成的项目会保留。"
        alert.addButton(withTitle: "完成后退出")
        alert.addButton(withTitle: "取消任务并退出")
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertSecondButtonReturn
    }

    // Set before the first window appears. App-wide, so alerts and file panels match.
    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.appearance = DeskTheme.stored(in: .standard).appearance
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model else { return .terminateNow }
        if let task = model.files.task {
            // The window may already be closed, so its cancel button can be out of reach.
            // Deletes and installs aren't cancellable and always run to completion.
            if model.files.cancellable, shouldCancelFileJob(model.files.progress) {
                model.files.cancel()
            }
            model.files.closing = true
            Task {
                await task.value
                if self.applicationShouldTerminate(sender) == .terminateNow {
                    self.replyToTermination(sender)
                }
            }
            return .terminateLater
        }
        guard model.active else { return .terminateNow }
        var replied = false
        let finish: () -> Void = { [weak self] in
            guard !replied else { return }
            replied = true
            self?.terminationFallback?.cancel()
            self?.terminationFallback = nil
            if let self { self.replyToTermination(sender) }
            else { sender.reply(toApplicationShouldTerminate: true) }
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
                .onChange(of: model.theme) { NSApp.appearance = $0.appearance }
                .task { await model.monitor() }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1080, height: 720)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("工具设置") { model.page = .tools }
                    .keyboardShortcut(",")
            }
            CommandGroup(before: .toolbar) {
                Picker("外观", selection: $model.theme) {
                    ForEach(DeskTheme.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Divider()
            }
            CommandMenu("投屏") {
                Button(model.page == .files ? "刷新文件" : "刷新设备") {
                    if model.page == .files, model.fileConnection != nil { model.files.open(model.files.folder) }
                    else { Task { await model.scan(manual: true) } }
                }
                    .keyboardShortcut("r")
                    .disabled(model.scanning || model.wifiBusy || model.tools.adb == nil)
                Button(model.active ? "停止投屏" : "开始投屏") {
                    if model.active { model.stopMirror() } else { model.startMirror() }
                }
                .disabled(model.phase == .stopping || (!model.active && (model.wifiBusy || !model.installProgress.isEmpty || !model.engineReady || model.selected?.ready != true)))
                Divider()
                Button("手机文件") { model.page = .files }.keyboardShortcut("2")
                Button("无线连接") { model.page = .wireless }
                Button("运行日志") { model.page = .logs }
            }
        }
    }
}
