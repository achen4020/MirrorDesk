import Foundation
import SwiftUI

enum FileEditor: Identifiable {
    case folder, text, rename(PhoneItem), edit(PhoneDocument)

    var id: String { title }
    var title: String {
        switch self {
        case .folder: return "新建文件夹"
        case .text: return "新建文本文件"
        case .rename: return "重命名"
        case .edit: return "编辑文本"
        }
    }
    var initialName: String {
        switch self {
        case .folder: return ""
        case .text: return "未命名.txt"
        case .rename(let item): return item.id
        case .edit(let document): return document.file.id
        }
    }
    var editsText: Bool {
        switch self {
        case .text, .edit: return true
        default: return false
        }
    }
}

final class FileDraft: ObservableObject {
    @Published var name: String
    @Published var text = ""

    init(_ form: FileEditor) {
        name = form.initialName
        if case .edit(let document) = form { text = document.text }
    }
}

enum FileOrder: String, CaseIterable {
    case name = "名称", modified = "最近修改", size = "大小"

    func before(_ a: PhoneItem, _ b: PhoneItem) -> Bool {
        if a.isFolder != b.isFolder { return a.isFolder }
        if self == .modified, a.modified != b.modified { return a.modified > b.modified }
        if self == .size, a.bytes != b.bytes { return a.bytes > b.bytes }
        return a.id.localizedStandardCompare(b.id) == .orderedAscending
    }
}

@MainActor
final class PhoneBrowser: ObservableObject {
    @Published private(set) var connection: AndroidFiles?
    @Published private(set) var folder = PhonePath.root
    @Published private(set) var items: [PhoneItem] = []
    @Published private(set) var skipped = 0
    @Published var dragging = false
    @Published var selection: Set<String> = []
    @Published var query = "" {
        didSet { selection.removeAll() }
    }
    @Published var order = FileOrder.name {
        didSet { items.sort(by: order.before) }
    }
    @Published var editor: FileEditor? {
        didSet {
            if let editor {
                draft = FileDraft(editor)
                failed = false
                status = ""
            } else { settle() }
        }
    }
    // Outlives the sheet, so leaving the page doesn't reset what was typed.
    private(set) var draft: FileDraft?
    @Published var deleting: [PhoneItem] = [] {
        didSet { if !deleting.isEmpty { deletionSource = connection } }
    }
    @Published var preview: URL? {
        didSet { if preview == nil { clearPreview() } }
    }
    @Published private(set) var status = ""
    @Published private(set) var failed = false
    @Published private(set) var progress = ""
    @Published private(set) var uploadProgress: UploadProgress?
    @Published private(set) var cancellable = false
    @Published private(set) var downloaded: [URL] = []
    private var previewDirectory: URL?
    private var deletionSource: AndroidFiles?
    // The latest device requested while a job or an open editor still needs the current one.
    @Published private var pending: (target: AndroidFiles?, load: Bool)?
    // A job's result, shown again after the switch that had to wait for it.
    private var carried: (text: String, failed: Bool)?
    // Set once the app is quitting. No new work may start after the current job.
    var closing = false
    private(set) var task: Task<Void, Never>?

    var busy: Bool { !progress.isEmpty }
    var switching: Bool { pending != nil }
    var visible: [PhoneItem] {
        query.isEmpty ? items : items.filter { $0.id.localizedStandardContains(query) }
    }
    var selected: [PhoneItem] { items.filter { selection.contains($0.id) } }

    // Running jobs and unsaved edits belong to the device they started on.
    // Only the most recent request is kept, and returning to the same device drops it.
    func attach(_ target: AndroidFiles?, load: Bool) {
        guard target != connection else {
            pending = nil
            if load, !busy { reload() }
            return
        }
        pending = (target, load)
        settle()
    }

    private func settle(carrying result: (text: String, failed: Bool)? = nil) {
        guard let next = pending, task == nil, !closing else { return }
        if editor != nil {
            // The same phone with a new transport may still receive the draft.
            guard let connection, let target = next.target, connection.isSamePhone(as: target) else { return }
            self.connection = target
            pending = nil
            return
        }
        pending = nil
        if let result, !result.text.isEmpty, let device = connection?.device {
            carried = ("「\(device.model)」" + result.text, result.failed)
        }
        connection = next.target
        status = carried?.text ?? ""
        failed = carried?.failed ?? false
        dragging = false
        folder = .root
        items = []
        skipped = 0
        query = ""
        deleting = []
        downloaded = []
        preview = nil
        if next.load { reload() }
    }

    private func reload() {
        let folder = folder
        perform("正在打开 \(folder.name)…", carry: false) { client in
            try await self.load(folder, using: client)
            let note = self.carried
            self.carried = nil
            self.failed = note?.failed ?? false
            return note?.text ?? ""
        }
    }

    private func clearPreview() {
        if let previewDirectory { try? FileManager.default.removeItem(at: previewDirectory) }
        previewDirectory = nil
    }

    func cancel() {
        guard cancellable else { return }
        task?.cancel()
    }

    private func load(_ path: PhonePath, using client: AndroidFiles) async throws {
        let listing = try await client.list(path)
        try Task.checkCancellation()
        if folder != path { query = "" }
        folder = path
        items = listing.items.sorted(by: order.before)
        skipped = listing.skipped
        selection.removeAll()
    }

    // File jobs outlive a sidebar switch and a device change. The browser moves
    // to the new device after the job, including its cleanup, has ended.
    private func perform(_ title: String, refresh: Bool = false, canCancel: Bool = false,
                         whileSwitching: Bool = false, carry: Bool = true,
                         action: @escaping (AndroidFiles) async throws -> String) {
        guard let client = connection, !busy, !closing, whileSwitching || !switching else { return }
        progress = title
        status = ""
        failed = false
        downloaded = []
        cancellable = canCancel
        task = Task {
            var verified = false
            do {
                try await client.verify()
                try Task.checkCancellation()
                verified = true
                let result = try await action(client)
                try Task.checkCancellation()
                status = result
            } catch {
                if Task.isCancelled { finishCancellation(refresh: refresh); return }
                failed = true
                uploadProgress = nil
                status = error.localizedDescription
            }
            if refresh, verified, !closing, !switching {
                cancellable = false
                do { try await load(folder, using: client) }
                catch {
                    failed = true
                    status += " 刷新失败，请重试。" + error.localizedDescription
                }
            }
            finish(carry: carry)
        }
    }

    private func finishCancellation(refresh: Bool) {
        let message = "操作已取消，已完成的项目会保留。"
        if refresh, !closing, !switching {
            clearJob()
            perform("正在刷新…") { client in
                try await self.load(self.folder, using: client)
                return message
            }
        } else {
            status = message
            finish(carry: true)
        }
    }

    private func clearJob() {
        progress = ""
        uploadProgress = nil
        cancellable = false
        task = nil
    }

    private func finish(carry: Bool) {
        clearJob()
        settle(carrying: carry ? (status, failed) : nil)
    }

    func open(_ path: PhonePath) {
        perform("正在打开 \(path.name)…", carry: false) { client in
            try await self.load(path, using: client)
            return ""
        }
    }

    func edit(_ item: PhoneItem) {
        perform("正在读取 \(item.id)…", canCancel: true) { client in
            let document = try await client.readText(item)
            try Task.checkCancellation()
            guard !self.switching else { throw DeskError("设备连接已变化，请重新选择设备。") }
            self.editor = .edit(document)
            return ""
        }
    }

    func quickLook(_ item: PhoneItem) {
        perform("正在准备预览 \(item.id)…", canCancel: true) { client in
            let cache = try AndroidFiles.temporaryFolder()
            do {
                let url = try await client.download(item, into: cache)
                try Task.checkCancellation()
                self.clearPreview()
                self.previewDirectory = cache
                self.preview = url
            } catch {
                try? FileManager.default.removeItem(at: cache)
                throw error
            }
            return ""
        }
    }

    func save(_ form: FileEditor, name: String, text: String) {
        let folder = folder
        // Always saves to the device the draft came from. verify() rejects it if that device is gone.
        perform("正在保存…", refresh: true, whileSwitching: true) { client in
            switch form {
            case .folder: try await client.createFolder(in: folder, name: name)
            case .rename(let item): try await client.rename(item, to: name)
            case .text: try await client.writeText(text, name: name, in: folder, replacing: nil)
            case .edit(let document): try await client.writeText(text, name: name, in: folder, replacing: document)
            }
            try Task.checkCancellation()
            self.editor = nil
            self.query = ""
            return "已保存 \(name)"
        }
    }

    private func batch<T>(_ title: String, items: [T], name: KeyPath<T, String>,
                          refresh: Bool, canCancel: Bool,
                          action: @escaping (AndroidFiles, T) async throws -> Void) {
        guard !items.isEmpty else { return }
        perform(title, refresh: refresh, canCancel: canCancel) { client in
            var completed = 0
            for item in items {
                try Task.checkCancellation()
                let label = item[keyPath: name]
                self.progress = "\(title) \(completed + 1)/\(items.count) · \(label)"
                do {
                    // perform() verified the first item. The device may change during long batches.
                    if completed > 0 { try await client.verify() }
                    try await action(client, item)
                    completed += 1
                } catch {
                    throw DeskError("已\(title) \(completed)/\(items.count) 项。「\(label)」\(error.localizedDescription)")
                }
            }
            return "已\(title) \(completed) 项"
        }
    }

    func upload(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        let folder = folder
        perform("正在计算上传大小…", refresh: true, canCancel: true) { client in
            try await client.upload(urls, into: folder) { update in
                if self.uploadProgress?.itemIndex != update.itemIndex {
                    let name = urls[update.itemIndex].lastPathComponent
                    self.progress = "上传 \(update.itemIndex + 1)/\(urls.count) · \(name)"
                }
                self.uploadProgress = update
            }
            return "已上传 \(urls.count) 项"
        }
    }

    func download(_ entries: [PhoneItem], to destination: URL) {
        batch("下载", items: entries, name: \.id, refresh: false, canCancel: true) { client, entry in
            let url = try await client.download(entry, into: destination)
            try Task.checkCancellation()
            self.downloaded.append(url)
        }
    }

    func delete(_ entries: [PhoneItem]) {
        guard let deletionSource, deletionSource == connection else {
            failed = true
            status = "设备连接已变化，没有删除任何项目。请重新选择。"
            return
        }
        batch("删除", items: entries, name: \.id, refresh: true, canCancel: false) { client, entry in
            try await client.delete(entry)
        }
    }

    func install(_ url: URL) {
        perform("正在安装 \(url.lastPathComponent)，请留意手机提示…") { client in
            try await client.installAPK(url)
            return "已安装 \(url.lastPathComponent)"
        }
    }

    func install(_ file: PhoneItem) {
        perform("正在安装 \(file.id)，请留意手机提示…") { client in
            try await client.installAPK(file)
            return "已安装 \(file.id)"
        }
    }
}
