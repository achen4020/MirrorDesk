import AppKit
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

struct PhoneFilesView: View {
    @ObservedObject var model: DeskModel
    @ObservedObject var files: PhoneBrowser

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack(spacing: 10) {
                SectionTitle(title: "手机文件")
                Spacer()
                DeviceMenu(model: model, title: deviceTitle)
                if files.connection != nil {
                    Button { pickFiles(apk: true) } label: {
                        Label("安装 APK", systemImage: "shippingbox")
                    }
                    .buttonStyle(PillButton(primary: true)).disabled(files.busy)
                    .help("从 Mac 选择 APK 并安装到当前设备")
                }
            }
            if files.connection == nil {
                placeholder
            } else {
                VStack(spacing: 0) {
                    navigation.padding(.horizontal, 16).padding(.top, 16).padding(.bottom, 11)
                    actions.padding(.horizontal, 16).padding(.bottom, 10)
                    table
                    Hairline()
                    footer
                }
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .card()
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(files.dragging ? Ink.accent : Color.clear, lineWidth: 2))
                .dropDestination(for: URL.self) { urls, _ in
                    guard !files.busy, !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return false }
                    files.upload(urls)
                    return true
                } isTargeted: { files.dragging = $0 }
            }
        }
        .buttonStyle(PillButton())
        .padding(.horizontal, 26).padding(.top, 8).padding(.bottom, 24)
        .onAppear { files.attach(model.fileConnection, load: true) }
        .onDisappear { files.preview = nil }
        .quickLookPreview($files.preview)
        .sheet(item: $files.editor) { form in
            if let draft = files.draft { PhoneEditorSheet(files: files, form: form, draft: draft) }
        }
        .alert("从手机删除 \(files.deleting.count) 项？",
               isPresented: Binding(get: { !files.deleting.isEmpty }, set: { if !$0 { files.deleting = [] } }),
               presenting: files.deleting) { entries in
            Button("删除", role: .destructive) { files.delete(entries) }
            Button("取消", role: .cancel) {}
        } message: { entries in
            let names = entries.prefix(3).map(\.id).joined(separator: "、")
            let contents = entries.contains(where: \.isFolder) ? "及所选文件夹中的全部内容，包括映台未显示的项目" : ""
            Text("将永久删除「\(names)」\(entries.count > 3 ? "等项目" : "")\(contents)。")
        }
    }

    private var deviceTitle: String {
        // While a job finishes, keep naming the device it runs on.
        guard let device = files.switching ? files.connection?.device : model.selected else { return "选择设备" }
        return device.model + " · " + device.kind.rawValue
    }

    private var placeholder: some View {
        VStack(spacing: 14) {
            Image(systemName: "externaldrive.badge.wifi").font(.system(size: 36)).foregroundStyle(Ink.accent)
            Subhead(title: model.selected?.stateName ?? "连接 Android 设备")
            Text("用 USB 或无线调试连接手机，并在手机上允许这台 Mac 调试。")
                .foregroundStyle(Ink.secondary).multilineTextAlignment(.center)
            if !files.status.isEmpty {
                Text(files.status).font(.callout).foregroundStyle(files.failed ? Ink.warning : Ink.secondary)
                    .multilineTextAlignment(.center).lineLimit(4).textSelection(.enabled)
            }
            HStack {
                Button("刷新设备") { Task { await model.scan(manual: true) } }
                    .disabled(model.wifiBusy || model.scanning || model.tools.adb == nil)
                Button(model.tools.adb == nil ? "设置 ADB" : "无线连接") {
                    model.page = model.tools.adb == nil ? .tools : .wireless
                }.buttonStyle(PillButton(primary: true))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .card()
    }

    private var navigation: some View {
        HStack(spacing: 10) {
            Button { files.open(files.folder.parent) } label: { Label("返回上一级", systemImage: "chevron.left") }.buttonStyle(RoundButton())
                .disabled(files.folder == .root).help("返回上一级")
            Menu {
                Button("手机存储") { files.open(.root) }
                Divider()
                ForEach(["Download", "DCIM", "Pictures", "Movies", "Music", "Documents"], id: \.self) { name in
                    Button(name) {
                        if let path = try? PhonePath.root.child(name) { files.open(path) }
                    }
                }
            } label: {
                PillLabel(title: "前往", symbol: "folder")
            }.plainMenu().fixedSize()
            Button("手机存储") { files.open(.root) }.buttonStyle(.plain).foregroundStyle(Ink.secondary).fixedSize()
            if files.folder != .root {
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(Ink.secondary)
                Menu {
                    ForEach(Array(files.folder.components.indices), id: \.self) { index in
                        Button(files.folder.components[index]) {
                            let components = files.folder.components.prefix(index + 1)
                            if let path = try? components.reduce(PhonePath.root, { try $0.child($1) }) { files.open(path) }
                        }
                    }
                } label: {
                    Text(files.folder.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                }.plainMenu().help(files.folder.path)
            }
            Spacer(minLength: 0)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(Ink.secondary)
                TextField("搜索当前文件夹", text: $files.query).textFieldStyle(.plain)
                if !files.query.isEmpty {
                    Button { files.query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(Ink.secondary)
                }
            }.font(.system(size: 12.5)).padding(.horizontal, 12).frame(height: 31)
                .background(Ink.surface.opacity(0.45), in: Capsule()).overlay(Capsule().strokeBorder(Ink.line))
                .frame(minWidth: 116, idealWidth: 156, maxWidth: 188)
            Button { files.open(files.folder) } label: { Label("刷新当前文件夹", systemImage: "arrow.clockwise") }.buttonStyle(RoundButton())
                .help("刷新当前文件夹（⌘R）")
        }
        .disabled(files.busy)
    }

    private var actions: some View {
        HStack(spacing: 9) {
            Menu {
                Button("新建文件夹") { files.editor = .folder }
                Button("新建文本文件") { files.editor = .text }
            } label: { PillLabel(title: "新建", symbol: "plus") }.plainMenu().fixedSize()
            Button { pickFiles(apk: false) } label: {
                Label("上传", systemImage: "arrow.up.to.line")
            }.help("从 Mac 上传文件或文件夹，也可从 Finder 拖入")
            Button { download(files.selected) } label: {
                Label("下载到 Mac", systemImage: "arrow.down.to.line")
            }.disabled(files.selection.isEmpty)
            Spacer(minLength: 0)
            Button {
                if let item = files.selected.first { files.editor = .rename(item) }
            } label: { Label("重命名", systemImage: "pencil") }.buttonStyle(RoundButton()).disabled(files.selection.count != 1).help("重命名")
            Button { files.deleting = files.selected } label: { Label("从手机删除", systemImage: "trash") }.buttonStyle(RoundButton())
                .disabled(files.selection.isEmpty).help("从手机删除")
            Menu {
                Picker("排序", selection: $files.order) {
                    ForEach(FileOrder.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
            } label: { PillLabel(title: files.order.rawValue, symbol: "arrow.up.arrow.down") }.plainMenu().fixedSize().help("排序")
        }
        .disabled(files.busy)
    }

    private var table: some View {
        let entries = files.visible
        return Table(entries, selection: $files.selection) {
            TableColumn("名称") { file in
                HStack(spacing: 8) {
                    Image(systemName: symbol(file)).foregroundStyle(file.isFolder ? Ink.accent : file.isAPK ? Ink.spot : Ink.secondary)
                        .font(.system(size: 15)).frame(width: 20)
                    Text(file.id).foregroundStyle(Color.primary).lineLimit(1).truncationMode(.middle).help(file.id)
                    if file.isAPK {
                        Spacer(minLength: 4)
                        Button("安装") { files.install(file) }.buttonStyle(.borderless)
                            .help("安装到当前设备").disabled(files.busy)
                    }
                }.padding(.vertical, 4)
            }.width(min: 160, ideal: 220)
            TableColumn("大小") { file in
                Text(file.isFolder ? "—" : ByteCountFormatter.string(fromByteCount: file.bytes, countStyle: .file))
                    .foregroundStyle(Ink.secondary).lineLimit(1)
            }.width(min: 70, ideal: 88, max: 112)
            TableColumn("修改时间") { file in
                Text(file.modified, format: .dateTime.year().month(.twoDigits).day().hour().minute())
                    .font(.caption).foregroundStyle(Ink.secondary).lineLimit(1)
            }.width(min: 128, ideal: 145, max: 170)
        }
        .tableStyle(.inset(alternatesRowBackgrounds: false)).scrollContentBackground(.hidden)
        .contextMenu(forSelectionType: String.self) { ids in
            let targets = entries.filter { ids.contains($0.id) }
            if !targets.isEmpty {
                contextActions(targets).disabled(files.busy)
            }
        } primaryAction: { ids in
            guard !files.busy, ids.count == 1, let item = entries.first(where: { ids.contains($0.id) }) else { return }
            if item.isFolder { files.open(item.location) }
            else if item.isText { files.edit(item) }
            else { files.quickLook(item) }
        }
        .onDeleteCommand {
            if !files.busy { files.deleting = files.selected }
        }
        .overlay {
            if entries.isEmpty && !files.busy && !files.failed {
                Text(!files.query.isEmpty ? "没有匹配的项目"
                     : files.skipped > 0 ? "此文件夹中的 \(files.skipped) 个项目因名称无法识别而未显示"
                     : "文件夹为空，可从 Finder 拖入文件")
                    .foregroundStyle(Ink.secondary).allowsHitTesting(false)
            }
        }
    }

    @ViewBuilder
    private func contextActions(_ entries: [PhoneItem]) -> some View {
        if entries.count == 1, let file = entries.first {
            if file.isFolder {
                Button("打开文件夹") { files.open(file.location) }
            } else {
                if file.isAPK { Button("安装 APK") { files.install(file) } }
                Button("快速查看") { files.quickLook(file) }
                Button("编辑文本") { files.edit(file) }.disabled(file.isAPK)
            }
            Button("重命名") { files.editor = .rename(file) }
            Divider()
        }
        Button("下载到 Mac…") { download(entries) }
        Button("删除…", role: .destructive) { files.deleting = entries }
    }

    private func symbol(_ file: PhoneItem) -> String {
        if file.isFolder { return "folder.fill" }
        if file.isAPK { return "shippingbox.fill" }
        if file.isText { return "doc.text" }
        switch (file.id as NSString).pathExtension.lowercased() {
        case "jpg", "jpeg", "png", "heic", "webp", "gif": return "photo"
        case "mp4", "mkv", "mov", "webm": return "film"
        case "m4a", "mp3", "wav", "flac": return "music.note"
        case "zip", "rar", "7z", "gz": return "doc.zipper"
        default: return "doc"
        }
    }

    private var footer: some View {
        HStack(spacing: 9) {
            if files.busy {
                if let upload = files.uploadProgress, upload.totalBytes > 0 {
                    VStack(spacing: 5) {
                        HStack(spacing: 10) {
                            Text(files.progress).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 0)
                            Text("\(byteLabel(upload.bytesSent)) / \(byteLabel(upload.totalBytes))")
                                .monospacedDigit().fixedSize()
                            Text("\(Int(upload.fraction * 100))%")
                                .monospacedDigit().fontWeight(.semibold).foregroundStyle(Ink.accent)
                                .frame(width: 36, alignment: .trailing)
                        }
                        ProgressView(value: upload.fraction).progressViewStyle(.linear).tint(Ink.accent)
                            .accessibilityLabel("上传进度")
                    }
                } else {
                    ProgressView().controlSize(.small)
                    Text(files.progress).lineLimit(1).truncationMode(.middle)
                    Spacer()
                }
                if files.switching { Text("设备已变化，任务结束后切换").foregroundStyle(Ink.warning).fixedSize() }
                if files.cancellable { Button("取消") { files.cancel() } }
            } else {
                if !files.status.isEmpty {
                    Image(systemName: files.failed ? "exclamationmark.circle" : "checkmark.circle")
                        .foregroundStyle(files.failed ? Ink.warning : Ink.accent)
                    Text(files.status).lineLimit(3).textSelection(.enabled).help(files.status)
                }
                if !files.downloaded.isEmpty {
                    Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting(files.downloaded) }
                        .buttonStyle(.link)
                }
                Spacer(minLength: 2)
                if files.skipped > 0 {
                    Text("未显示 \(files.skipped) 项").foregroundStyle(Ink.warning).fixedSize()
                        .help("这些项目的名称无法识别，或与同一文件夹中的其他项目无法区分")
                }
                Text(files.selection.isEmpty ? "\(files.visible.count) 项" : "已选 \(files.selection.count) 项").fixedSize()
            }
        }.font(.caption).foregroundStyle(Ink.secondary)
            .padding(.horizontal, 14).padding(.vertical, 10).frame(minHeight: 40)
    }

    private func byteLabel(_ bytes: Int64) -> String {
        bytes == 0 ? "0 B" : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func pickFiles(apk: Bool) {
        let target = files.connection
        let panel = NSOpenPanel()
        panel.title = apk ? "选择安装到 \(deviceTitle) 的 APK" : "上传到 \(files.folder.path)"
        panel.prompt = apk ? "安装" : "上传"
        panel.canChooseDirectories = !apk
        panel.allowsMultipleSelection = !apk
        if apk, let type = UTType(filenameExtension: "apk") { panel.allowedContentTypes = [type] }
        guard panel.runModal() == .OK, target == files.connection else { return }
        if apk, let url = panel.url { files.install(url) }
        else if !apk { files.upload(panel.urls) }
    }

    private func download(_ entries: [PhoneItem]) {
        let target = files.connection
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        guard let folder = chooseDirectory(title: "下载到 Mac", current: downloads), target == files.connection else { return }
        files.download(entries, to: folder)
    }
}

private struct PhoneEditorSheet: View {
    @ObservedObject var files: PhoneBrowser
    let form: FileEditor
    @ObservedObject var draft: FileDraft

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Subhead(title: form.title)
            if case .edit = form {
                Text(draft.name).lineLimit(1).truncationMode(.middle)
            } else {
                TextField("名称", text: $draft.name).inputBox()
            }
            if form.editsText {
                TextEditor(text: $draft.text)
                    .font(.system(.body, design: .monospaced))
                    .scrollContentBackground(.hidden).padding(8).frame(minHeight: 245)
                    .background(Ink.surface, in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Ink.line))
            }
            if files.switching {
                Text("设备连接已变化，内容已保留。重新连接同一台手机后可以继续保存，也可以先复制内容。")
                    .foregroundStyle(Ink.warning).fixedSize(horizontal: false, vertical: true)
            }
            if files.failed { Text(files.status).foregroundStyle(Ink.warning).lineLimit(3).textSelection(.enabled) }
            HStack {
                if files.busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("取消") { files.editor = nil }.keyboardShortcut(.cancelAction)
                Button("保存") { files.save(form, name: draft.name, text: draft.text) }
                    .buttonStyle(PillButton(primary: true)).keyboardShortcut(.defaultAction)
                    .disabled(draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .disabled(files.busy)
        .interactiveDismissDisabled(files.busy)
        .buttonStyle(PillButton()).foregroundStyle(Ink.text).tint(Ink.accent)
        .padding(22).frame(width: form.editsText ? 520 : 350).background(Ink.canvas)
    }
}
