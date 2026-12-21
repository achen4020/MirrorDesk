import AppKit
import SwiftUI
import XCTest
@testable import MirrorDesk

private let usbListing = "-rw-rw---- 4 1700000000 1 note.txt\0drwxrwxr-x 4096 1700000001 2 first\0drwxrwxr-x 4096 1700000002 3 second\0"

@MainActor
private func waitUntil(_ condition: () throws -> Bool) async throws {
    for _ in 0..<250 {
        if try condition() { return }
        try await Task.sleep(nanoseconds: 20_000_000)
    }
    XCTFail("Timed out")
}

extension TestRig {
    fileprivate func remove(_ name: String) throws {
        try FileManager.default.removeItem(at: folder.appendingPathComponent(name))
    }
    fileprivate func calls(_ prefix: String) throws -> Int {
        try trace().components(separatedBy: .newlines).filter { $0.hasPrefix(prefix) }.count
    }
    @MainActor fileprivate func linked() async throws -> DeskModel {
        try write("", to: "no-usb")
        let model = model()
        model.host = "192.0.2.20"
        model.connectPort = "5555"
        await model.inspectTools()
        await model.wirelessAction()
        XCTAssertNotNil(model.fileConnection, model.wifiMessage)
        return model
    }
}

// A file job and an unsaved draft stay with the phone they started on.
final class FileSessionTests: XCTestCase {
    @MainActor
    private func show(_ model: DeskModel) async throws -> NSWindow {
        let window = NSWindow(contentRect: .init(x: -3000, y: -3000, width: 1000, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: MainView(model: model))
        window.orderBack(nil)
        try await Task.sleep(nanoseconds: 200_000_000)
        model.files.attach(model.fileConnection, load: false)
        return window
    }

    // The upload stays in adb push until "hold-folder" is removed.
    @MainActor
    private func startUpload(_ rig: TestRig, _ model: DeskModel) async throws {
        try rig.write("", to: "hold-folder")
        let source = rig.folder.appendingPathComponent("照片")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        try rig.write("1234", to: "照片/a.bin")
        model.files.upload([source])
        try await waitUntil { try rig.trace().contains(" push ") }
        XCTAssertTrue(model.filesBusy)
    }

    @MainActor
    func testRefreshAndFailedPollKeepWirelessUpload() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        try rig.write("", to: "listing")
        let model = try await rig.linked()
        let window = try await show(model)
        defer { window.close() }
        try await startUpload(rig, model)
        let connects = try rig.calls("connect ")
        await model.scan(manual: true)
        try rig.write("", to: "fail-devices")
        await model.scan()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(model.files.busy)
        try rig.remove("fail-devices")
        await model.scan()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(model.files.switching)
        XCTAssertEqual(try rig.calls("connect "), connects)
        XCTAssertEqual(try rig.calls("disconnect "), 0)
        try rig.remove("hold-folder")
        try await waitUntil { !model.files.busy }
        XCTAssertTrue(model.files.status.contains("已上传 1 项"), model.files.status)
    }

    @MainActor
    func testFailedPollKeepsDraftAndLeavingThePageKeepsItsText() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        try rig.write("", to: "listing")
        let model = rig.model()
        await model.scan()
        model.page = .files
        let window = try await show(model)
        defer { window.close() }
        try await waitUntil { !model.files.busy }
        model.files.editor = .text
        model.files.draft?.text = "未保存"
        try rig.write("", to: "fail-devices")
        await model.scan()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertNotNil(model.files.editor)
        XCTAssertTrue(model.files.switching)
        try rig.remove("fail-devices")
        await model.scan()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertFalse(model.files.switching)
        model.page = .logs
        try await Task.sleep(nanoseconds: 300_000_000)
        model.page = .files
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertNotNil(model.files.editor)
        XCTAssertEqual(model.files.draft?.text, "未保存")
    }

    @MainActor
    func testSwitchWaitsForUploadAndReportsItsResult() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        try rig.write("", to: "listing")
        let model = rig.model()
        await model.scan()
        let original = try XCTUnwrap(model.fileConnection)
        model.files.attach(original, load: false)
        try await startUpload(rig, model)
        model.files.attach(nil, load: false)
        let other = AndroidFiles(tools: rig.tools, device: AndroidDevice(id: "OTHER", state: "device", model: "另一台", kind: .usb, transportID: "3"), wireless: nil)
        model.files.attach(other, load: false)
        XCTAssertEqual(model.files.connection, original)
        model.files.open(.root)
        try rig.remove("hold-folder")
        try await waitUntil { !model.files.busy }
        XCTAssertEqual(model.files.connection, other)
        XCTAssertFalse(model.files.switching)
        XCTAssertEqual(model.files.status, "「Test Device」已上传 1 项")
        XCTAssertFalse(try rig.trace().contains("-t 3 "))
    }

    @MainActor
    func testDeviceActionsWaitForFileJob() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        try rig.write("", to: "listing")
        try rig.write("192.0.2.20:5555", to: "address")
        var installs = 0
        let model = DeskModel(defaults: UserDefaults(suiteName: rig.suite)!, fixedTools: rig.tools,
                              engineInstaller: { _, _ in installs += 1 })
        await model.scan()
        XCTAssertEqual(model.selectedID, "USB-012")
        model.files.attach(model.fileConnection, load: false)
        try await startUpload(rig, model)
        let wireless = try XCTUnwrap(model.devices.first { $0.kind == .wireless })
        model.select(wireless.id)
        await model.wirelessAction(disconnect: wireless)
        await model.install()
        XCTAssertEqual(model.selectedID, "USB-012")
        XCTAssertEqual(installs, 0)
        XCTAssertEqual(try rig.calls("disconnect "), 0)
        try rig.remove("hold-folder")
        try await waitUntil { !model.files.busy }
        await model.wirelessAction(disconnect: wireless)
        XCTAssertEqual(try rig.calls("disconnect "), 1)
    }

    @MainActor
    func testQuitWaitsForCleanupAfterTheDeviceChanged() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        try rig.write("", to: "listing")
        try rig.write("", to: "slow-clean")
        let model = rig.model()
        await model.scan()
        model.files.attach(model.fileConnection, load: false)
        try await startUpload(rig, model)
        model.files.attach(nil, load: false)
        model.files.cancel()
        let delegate = DeskDelegate()
        delegate.model = model
        var replies = 0
        delegate.shouldCancelFileJob = { _ in true }
        delegate.replyToTermination = { _ in
            replies += 1
            XCTAssertTrue((try? rig.trace().contains("CLEANED")) == true)
        }
        XCTAssertEqual(delegate.applicationShouldTerminate(.shared), .terminateLater)
        try await waitUntil { replies > 0 }
        XCTAssertNil(model.files.task)
        XCTAssertFalse(try rig.trace().contains("find . -mindepth"))
    }

    @MainActor
    func testDraftFollowsTheSamePhoneButNeverAnother() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        try rig.write(usbListing, to: "listing")
        let model = rig.model()
        await model.scan()
        let original = try XCTUnwrap(model.fileConnection)
        model.files.attach(original, load: false)
        model.files.editor = .text

        let other = AndroidFiles(tools: rig.tools, device: AndroidDevice(id: "OTHER", state: "device", model: "Test Device", kind: .usb, transportID: "3"), wireless: nil)
        model.files.attach(other, load: false)
        XCTAssertEqual(model.files.connection, original)
        try rig.write("9", to: "usb-transport")
        model.files.save(.text, name: "a.txt", text: "内容")
        await model.files.task?.value
        XCTAssertTrue(model.files.failed)
        XCTAssertNotNil(model.files.editor)
        XCTAssertFalse(try rig.trace().contains(" push "))

        await model.scan()
        model.files.attach(model.fileConnection, load: false)
        XCTAssertFalse(model.files.switching)
        XCTAssertNotNil(model.files.editor)
        model.files.save(.text, name: "a.txt", text: "内容")
        await model.files.task?.value
        XCTAssertNil(model.files.editor, model.files.status)
        XCTAssertTrue(try rig.trace().contains("-t 9 push "))
        XCTAssertFalse(try rig.trace().contains("-t 3 "))
    }

    @MainActor
    func testBatchAndDeletionStopWhenTheDeviceChanges() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        try rig.write(usbListing, to: "listing")
        try rig.write("", to: "slow-clean")
        let model = rig.model()
        await model.scan()
        let files = model.files
        files.attach(model.fileConnection, load: true)
        await files.task?.value
        let folders = files.items.filter(\.isFolder)
        XCTAssertEqual(folders.count, 2)
        files.deleting = folders
        files.delete(folders)
        try await waitUntil { try rig.trace().contains("rm -r '/sdcard/first'") }
        try rig.write("", to: "no-usb")
        await files.task?.value
        XCTAssertTrue(files.failed)
        XCTAssertTrue(files.status.contains("1/2"), files.status)
        XCTAssertFalse(try rig.trace().contains("rm -r '/sdcard/second'"))

        // A dialog opened for one phone must not delete from the next.
        files.deleting = folders
        files.attach(nil, load: false)
        let before = try rig.trace()
        files.delete(folders)
        XCTAssertTrue(files.failed)
        XCTAssertEqual(try rig.trace(), before)
    }

    func testUnusableNamesAreSkippedAndCounted() throws {
        let good = "-rw-rw---- 1 1700000000 1 good.txt\0"
        let invalid = String(decoding: Array("-rw-rw---- 1 1700000000 2 ".utf8) + [0xD6, 0xD0] + Array(".txt\0".utf8), as: UTF8.self)
        let twins = "-rw-rw---- 1 1700000000 3 \u{e9}.txt\0-rw-rw---- 1 1700000000 4 e\u{301}.txt\0"
        let mark = "-rw-rw---- 1 1700000000 5 \u{301}mark.txt\0"
        let listing = try PhoneItem.parse(good + invalid + twins + mark, in: .root)
        XCTAssertEqual(listing.items.map(\.inode), [1, 5])
        XCTAssertEqual(listing.skipped, 3)
        for broken in ["-rw-rw---- x 1700000000 1 a\0", "-rw-rw---- 1 1700000000 1 ..\0", "-rw-rw---- 1 1700000000 1 a/b\0", "-rw-rw---- 1 1700000000 1 \0"] {
            XCTAssertThrowsError(try PhoneItem.parse(good + broken, in: .root), broken)
        }
    }
}

final class DeviceIdentityTests: XCTestCase {
    @MainActor
    func testUSBSwitchRejectsAnotherPhoneAtTheAddress() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        try rig.write("OTHER", to: "wireless-serial")
        let model = rig.model()
        await model.scan()
        model.wifiMethod = .usb
        await model.wirelessAction()
        XCTAssertTrue(model.wifiError)
        XCTAssertTrue(model.wifiMessage.contains("不是刚才用 USB 选择的手机"), model.wifiMessage)
        XCTAssertNil(model.savedWireless)
        XCTAssertEqual(model.selectedID, "USB-012")
    }

    @MainActor
    func testRetryAfterUSBSwitchStillChecksThePhone() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        try rig.write("", to: "deny-connect")
        let model = DeskModel(defaults: UserDefaults(suiteName: rig.suite)!, fixedTools: rig.tools, probe: { _ in .refused })
        await model.scan()
        model.wifiMethod = .usb
        await model.wirelessAction()
        XCTAssertEqual(model.wifiMethod, .direct)
        try rig.remove("deny-connect")
        try rig.write("OTHER", to: "wireless-serial")
        await model.wirelessAction()
        XCTAssertTrue(model.wifiError)
        XCTAssertNil(model.savedWireless)
        XCTAssertTrue(model.wifiMessage.contains("不是刚才用 USB 选择的手机"), model.wifiMessage)
    }

    @MainActor
    func testPhonesSharingASerialCannotBeUsed() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        try rig.write("", to: "twins")
        let model = rig.model()
        await model.inspectTools()
        await model.scan()
        XCTAssertEqual(model.devices.count, 2)
        XCTAssertFalse(model.devices.contains(where: \.ready))
        XCTAssertTrue(model.selected?.stateName.contains("序列号重复") == true)
        XCTAssertNil(model.fileConnection)
        model.startMirror()
        XCTAssertFalse(model.active)
        try rig.remove("twins")
        await model.scan()
        XCTAssertEqual(model.selectedID, "USB-012")
        XCTAssertNotNil(model.fileConnection)
    }

    @MainActor
    func testFailedSearchForANewPhonePausesTheOldOne() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let model = try await rig.linked()
        try rig.remove("address")
        model.host = "192.0.2.99"
        model.connectPort = ""
        await model.wirelessAction()
        XCTAssertTrue(model.wifiError)
        let connects = try rig.calls("connect ")
        await model.scan()
        XCTAssertEqual(try rig.calls("connect "), connects)
        XCTAssertEqual(model.savedWireless?.serial, "USB-012")

        model.host = "192.0.2.20"
        await model.wirelessAction()
        await model.scan()
        XCTAssertEqual(try rig.calls("connect "), connects, "A pending new phone still wins")
    }
}

final class SessionRecoveryTests: XCTestCase {
    @MainActor
    func testFilesReturnDuringMirroringAfterAFailedPoll() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let model = try await rig.linked()
        model.startMirror()
        try await waitUntil { model.phase == .running }
        try rig.write("", to: "fail-devices")
        await model.scan()
        XCTAssertNil(model.fileConnection)
        try rig.remove("fail-devices")
        await model.scan()
        XCTAssertNotNil(model.fileConnection)
        model.stopMirror()
        try await waitUntil { !model.active }
    }

    @MainActor
    func testMissingRecordingIsReported() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        try rig.write("", to: "no-record")
        let model = rig.model()
        await model.scan()
        model.options.record = true
        model.options.folder = rig.folder.path
        model.startMirror()
        try await waitUntil { model.phase == .running }
        model.stopMirror()
        try await waitUntil { !model.active }
        XCTAssertTrue(model.notice?.contains("录屏没有保存") == true)
        XCTAssertNil(model.lastRecording)
    }

    @MainActor
    func testSelectingDuringInstallCannotBlockTheApp() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        try rig.write("192.0.2.20:5555", to: "address")
        var model: DeskModel!
        model = DeskModel(defaults: UserDefaults(suiteName: rig.suite)!, fixedTools: rig.tools,
                          engineInstaller: { _, _ in model.select("192.0.2.20:5555") })
        await model.scan()
        await model.install()
        XCTAssertEqual(model.installProgress, "")
        XCTAssertFalse(model.wifiBusy)
        XCTAssertEqual(model.selectedID, "USB-012")
        model.startMirror()
        try await waitUntil { model.phase == .running }
        model.stopMirror()
        try await waitUntil { !model.active }
    }

    @MainActor
    func testMissingServerIsNotReportedAsReady() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let model = rig.model()
        await model.inspectTools()
        XCTAssertTrue(model.engineReady)
        try rig.remove("scrcpy-server")
        await model.inspectTools()
        XCTAssertFalse(model.engineReady)
        XCTAssertEqual(model.versions["scrcpy"], "缺少 scrcpy-server")

        // Package managers keep it in share/scrcpy next to bin.
        let bin = rig.folder.appendingPathComponent("prefix/bin")
        let share = rig.folder.appendingPathComponent("prefix/share/scrcpy")
        let fm = FileManager.default
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        try fm.createDirectory(at: share, withIntermediateDirectories: true)
        try fm.copyItem(at: rig.folder.appendingPathComponent("scrcpy"), to: bin.appendingPathComponent("scrcpy"))
        try rig.write("", to: "prefix/share/scrcpy/scrcpy-server")
        let link = rig.folder.appendingPathComponent("linked-scrcpy")
        try fm.createSymbolicLink(at: link, withDestinationURL: bin.appendingPathComponent("scrcpy"))
        XCTAssertNotNil(Toolchain(adb: nil, scrcpy: link).server)
    }

    @MainActor
    func testStartupRetryChecksThePhoneAgain() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let model = try await rig.linked()
        try rig.write("", to: "fail-reverse")
        try rig.write("", to: "swap-on-fail")
        model.startMirror()
        try await waitUntil { model.notice != nil }
        XCTAssertFalse(model.active)
        let attempts = try String(contentsOf: rig.folder.appendingPathComponent("mirror-attempts"))
        XCTAssertFalse(attempts.contains("--force-adb-forward"))
    }
}
