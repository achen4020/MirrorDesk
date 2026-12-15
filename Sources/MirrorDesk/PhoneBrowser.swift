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
            if editor != nil {
                failed = false
                status = ""
            }
        }
    }
    @Published var deleting: [PhoneItem] = []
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
    private var session = UUID()
    private(set) var task: Task<Void, Never>?

    var busy: Bool { !progress.isEmpty }
    var visible: [PhoneItem] {
        query.isEmpty ? items : items.filter { $0.id.localizedStandardContains(query) }
    }
    var selected: [PhoneItem] { items.filter { selection.contains($0.id) } }

    func attach(_ target: AndroidFiles?, load: Bool) {
        if connection != target {
            session = UUID()
            task?.cancel()
            task = nil
            progress = ""
            uploadProgress = nil
            cancellable = false
            status = ""
            failed = false
            connection = target
            dragging = false
            folder = .root
            items = []
            query = ""
            editor = nil
            deleting = []
            downloaded = []
            preview = nil
        }
        if load, !busy { open(folder) }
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
        let entries = try await client.list(path)
        try Task.checkCancellation()
        if folder != path { query = "" }
        folder = path
        items = entries.sorted(by: order.before)
        selection.removeAll()
    }

    // File jobs outlive a sidebar switch. A device change cancels the old job
    // and prevents its completion from replacing the new device's contents.
    private func perform(_ title: String, refresh: Bool = false, canCancel: Bool = false,
                         action: @escaping (AndroidFiles) async throws -> String) {
        guard let client = connection, !busy else { return }
        progress = title
        status = ""
        failed = false
        downloaded = []
        cancellable = canCancel
        let session = session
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
                guard self.session == session else { return }
                if Task.isCancelled { finishCancellation(refresh: refresh); return }
                failed = true
                uploadProgress = nil
                status = error.localizedDescription
            }
            guard self.session == session else { return }
            guard !Task.isCancelled else { finishCancellation(refresh: refresh); return }
            if refresh && verified {
                cancellable = false
                do { try await load(folder, using: client) }
                catch {
                    guard self.session == session else { return }
                    failed = true
                    status += " 刷新失败，请重试。" + error.localizedDescription
                }
            }
            finish()
        }
    }

    private func finishCancellation(refresh: Bool) {
        finish()
        let message = "操作已取消，已完成的项目会保留。"
        if refresh {
            perform("正在刷新…") { client in
                try await self.load(self.folder, using: client)
                return message
            }
        } else { status = message }
    }

    private func finish() {
        progress = ""
        uploadProgress = nil
        cancellable = false
        task = nil
    }

    func open(_ path: PhonePath) {
        perform("正在打开 \(path.name)…") { client in
            try await self.load(path, using: client)
            return ""
        }
    }

    func edit(_ item: PhoneItem) {
        perform("正在读取 \(item.id)…", canCancel: true) { client in
            let document = try await client.readText(item)
            try Task.checkCancellation()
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
        perform("正在保存…", refresh: true) { client in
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
        let session = session
        perform("正在计算上传大小…", refresh: true, canCancel: true) { client in
            try await client.upload(urls, into: folder) { update in
                guard self.session == session else { return }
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
