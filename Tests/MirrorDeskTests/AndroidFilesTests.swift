import AppKit
import Foundation
import XCTest
@testable import MirrorDesk

final class AndroidFilesTests: XCTestCase {
    private let listing = "-rw-rw---- 43 1700000000.125 1 a b'c.APK\0drwxrwxr-x 4096 1700000001 2 下载\0"

    private func client(_ rig: TestRig) async throws -> AndroidFiles {
        let devices = try await rig.tools.listedDevices()
        return AndroidFiles(tools: rig.tools, device: try XCTUnwrap(devices.first), wireless: nil)
    }

    func testPathsAndNullSeparatedListing() throws {
        let records = try PhoneItem.parse(listing + "-rw-rw---- 20 1750000000 3  多行\n文件.txt\0lrwxrwxrwx 4 0 4 link\0", in: .root)
        XCTAssertEqual(records.map(\.id), ["a b'c.APK", "下载", " 多行\n文件.txt"])
        XCTAssertTrue(records[0].isAPK)
        XCTAssertTrue(records[1].isFolder)
        XCTAssertTrue(records[2].isText)
        XCTAssertEqual(records[0].modified.timeIntervalSince1970, 1700000000.125)
        XCTAssertEqual(records[1].location.parent, .root)
        XCTAssertEqual(PhonePath.root.parent, .root)
        for invalid in ["", " ", ".", "..", "../test", "/system", "foo/bar", "a\0b", String(repeating: "a", count: 256)] {
            XCTAssertThrowsError(try PhonePath.root.child(invalid))
        }
        XCTAssertThrowsError(try PhoneItem.parse("-rw 42 0 4 ../etc\0", in: .root))
        XCTAssertThrowsError(try PhoneItem.parse("find: permission denied", in: .root))
    }

    func testPinnedTransportAndShellQuoting() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let phone = try await client(rig)
        let records = try PhoneItem.parse(listing, in: .root)
        let special = "a'; echo '$HOME"
        try await phone.createFolder(in: .root, name: special)
        try await phone.rename(records[0], to: "改名.apk")
        try await phone.delete(records[1])
        let calls = try rig.trace()
        XCTAssertTrue(calls.contains("-t 2 shell -T"))
        XCTAssertTrue(calls.contains(#"mkdir '/sdcard/a'\''; echo '\''$HOME'"#))
        XCTAssertTrue(calls.contains(#"mv -nT '/sdcard/a b'\''c.APK' '/sdcard/改名.apk'"#))
        XCTAssertTrue(calls.contains("rm -r '/sdcard/下载'"))
        let root = PhoneItem(location: .root, isFolder: true, bytes: 0, modified: Date(), inode: 0)
        do {
            try await phone.delete(root)
            XCTFail("The storage root must not be removed")
        } catch { XCTAssertEqual(try rig.trace(), calls) }
    }

    func testDownloadStagesPartialOutputAndPreservesConflicts() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let phone = try await client(rig)
        let file = try PhoneItem.parse(listing, in: .root)[0]
        let destination = rig.folder.appendingPathComponent("received")
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: false)
        try rig.write("", to: "fail-pull")
        do {
            try await phone.download(file, into: destination)
            XCTFail("Partial file published")
        } catch { XCTAssertTrue(try fm.contentsOfDirectory(atPath: destination.path).isEmpty) }
        try fm.removeItem(at: rig.folder.appendingPathComponent("fail-pull"))
        let output = try await phone.download(file, into: destination)
        XCTAssertEqual(try String(contentsOf: output), "payload")
        try Data("existing".utf8).write(to: output)
        do {
            try await phone.download(file, into: destination)
            XCTFail("Existing file replaced")
        } catch { XCTAssertEqual(try String(contentsOf: output), "existing") }
    }

    func testCancelledPushCleansOnlyItsStagingDirectory() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let phone = try await client(rig)
        try rig.write("", to: "hold")
        let job = Task { try await phone.upload(rig.folder.appendingPathComponent("hold"), into: .root) }
        for _ in 0..<100 {
            if try rig.trace().contains("-t 2 push ") { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        job.cancel()
        do { try await job.value; XCTFail("Expected cancellation") }
        catch is CancellationError {}
        let trace = try rig.trace()
        XCTAssertTrue(trace.contains("-t 2 push "))
        XCTAssertTrue(trace.contains("rm -r '/sdcard/.mirrordesk-"))
        XCTAssertFalse(trace.contains("mv -nT"))
        XCTAssertFalse(trace.contains("rm -r '/sdcard/hold'"))
    }

    func testFolderUploadRejectsLinksBeforeTransfer() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let phone = try await client(rig)
        let dir = rig.folder.appendingPathComponent("outbound")
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: dir.appendingPathComponent("link"), withDestinationURL: rig.folder.appendingPathComponent("adb"))
        do {
            try await phone.upload(dir, into: .root)
            XCTFail("Followed a symlink outside the upload")
        } catch { XCTAssertFalse(try rig.trace().contains(" push ")) }
    }

    func testAPKInstallFromMacAndDeviceRequiresPackageManagerSuccess() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let phone = try await client(rig)
        let local = rig.folder.appendingPathComponent("my app.apk")
        try Data().write(to: local)
        try rig.write("Success\n", to: "install-result")
        try await phone.installAPK(local)
        let file = try PhoneItem.parse(listing, in: .root)[0]
        try await phone.installAPK(file)
        let trace = try rig.trace()
        XCTAssertTrue(trace.contains("-t 2 install -r --user current " + local.path))
        XCTAssertTrue(trace.contains(#"cat '/sdcard/a b'\''c.APK' | pm install -r --user current -S "$size""#))
        try rig.write("Failure [INSTALL_FAILED_INVALID_APK]\n", to: "install-result")
        do { try await phone.installAPK(local); XCTFail("ADB returned zero with a package error") }
        catch { XCTAssertTrue(error.localizedDescription.contains("INSTALL_FAILED_INVALID_APK")) }
        do { try await phone.installAPK(rig.folder.appendingPathComponent("adb")); XCTFail("Invalid extension") }
        catch { XCTAssertTrue(error.localizedDescription.contains("APK")) }
    }

    @MainActor
    func testBrowserUsesSelectedDeviceFiltersAndClearsDisconnectedState() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        try rig.write(listing, to: "listing")
        let model = rig.model()
        await model.scan()
        let files = model.files
        files.attach(model.fileConnection, load: true)
        await files.task?.value
        XCTAssertEqual(files.items.map(\.id), ["下载", "a b'c.APK"], files.status)
        files.selection = ["下载"]
        files.query = "apk"
        XCTAssertEqual(files.visible.map(\.id), ["a b'c.APK"])
        XCTAssertTrue(files.selection.isEmpty)
        files.editor = .text
        files.attach(nil, load: false)
        XCTAssertNil(files.editor)
        XCTAssertTrue(files.items.isEmpty)
        XCTAssertNil(files.connection)
    }

    @MainActor
    func testUploadTracksBytesAcrossFileAndNestedFolderBeforePushFinishes() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let browser = PhoneBrowser()
        let phone = try await client(rig)
        browser.attach(phone, load: false)
        try rig.write("", to: "listing")
        try rig.write("1234", to: "first.txt")
        let folder = rig.folder.appendingPathComponent("照片")
        let fm = FileManager.default
        try fm.createDirectory(at: folder.appendingPathComponent("nested"), withIntermediateDirectories: true)
        try rig.write("1234567890", to: "照片/nested/file.bin")
        try rig.write("ab", to: "照片/第二个.txt")
        try rig.write("", to: "hold-folder")
        try rig.write("5", to: "received-bytes")
        browser.upload([rig.folder.appendingPathComponent("first.txt"), folder])
        for _ in 0..<150 where browser.uploadProgress?.bytesSent != 9 {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(browser.busy)
        XCTAssertEqual(browser.uploadProgress?.totalBytes, 16)
        XCTAssertEqual(browser.uploadProgress?.bytesSent, 9)
        XCTAssertTrue(browser.progress.contains("2/2"))
        try rig.write("3", to: "received-bytes")
        try await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertEqual(browser.uploadProgress?.bytesSent, 9)
        try rig.write("30", to: "received-bytes")
        try await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertEqual(browser.uploadProgress?.bytesSent, 9)
        try fm.removeItem(at: rig.folder.appendingPathComponent("hold-folder"))
        await browser.task?.value
        XCTAssertFalse(browser.failed, browser.status)
        XCTAssertNil(browser.uploadProgress)
        XCTAssertTrue(browser.status.contains("已上传 2 项"))
    }

    @MainActor
    func testEmptyUploadDoesNotPollForProgressOrDivideByZero() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let phone = try await client(rig)
        try rig.write("", to: "empty.txt")
        var result: UploadProgress?
        try await phone.upload([rig.folder.appendingPathComponent("empty.txt")], into: .root) { result = $0 }
        XCTAssertEqual(result?.totalBytes, 0)
        XCTAssertEqual(result?.fraction, 0)
        XCTAssertFalse(try rig.trace().contains("stat -c %s"))
    }

    @MainActor
    func testUploadShowsLargeFileProgressAndClearsItUponCancellation() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let browser = PhoneBrowser()
        let phone = try await client(rig)
        browser.attach(phone, load: false)
        try rig.write("", to: "listing")
        try rig.write("", to: "hold")
        try rig.write("2500000000", to: "received-bytes")
        let source = rig.folder.appendingPathComponent("hold")
        let file = try FileHandle(forWritingTo: source)
        try file.truncate(atOffset: 5_000_000_000)
        try file.close()
        browser.upload([source])
        for _ in 0..<150 where browser.uploadProgress?.bytesSent != 2_500_000_000 {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(browser.uploadProgress?.fraction, 0.5)
        XCTAssertTrue(browser.cancellable)
        browser.cancel()
        await browser.task?.value
        await browser.task?.value
        XCTAssertFalse(browser.busy)
        XCTAssertNil(browser.uploadProgress)
        XCTAssertTrue(browser.status.contains("取消"))
        XCTAssertTrue(try rig.trace().contains("rm -r '/sdcard/.mirrordesk-"))
    }

    @MainActor
    func testChangedTransportStopsMutationAndRefresh() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let phone = try await client(rig)
        let browser = PhoneBrowser()
        browser.attach(phone, load: false)
        try rig.write("", to: "no-usb")
        browser.save(.folder, name: "new folder", text: "")
        await browser.task?.value
        XCTAssertTrue(browser.failed)
        XCTAssertFalse(try rig.trace().contains("shell -T"))
    }

    // Starts an upload that stays in adb push until "hold-folder" is removed.
    @MainActor
    private func quitDuringUpload(_ rig: TestRig, cancel: Bool) async throws -> (files: PhoneBrowser, prompts: () -> Int, replies: () -> Int, delegate: DeskDelegate) {
        try rig.write("", to: "listing")
        try rig.write("", to: "hold-folder")
        let source = rig.folder.appendingPathComponent("照片")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        try rig.write("1234", to: "照片/a.bin")
        let model = rig.model()
        await model.scan()
        model.files.attach(model.fileConnection, load: false)
        model.files.upload([source])
        for _ in 0..<150 {
            if try rig.trace().contains("-t 2 push ") { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(model.files.cancellable)
        let delegate = DeskDelegate()
        delegate.model = model
        var prompts = 0, replies = 0
        delegate.shouldCancelFileJob = { _ in prompts += 1; return cancel }
        delegate.replyToTermination = { _ in replies += 1 }
        XCTAssertEqual(delegate.applicationShouldTerminate(.shared), .terminateLater)
        // The delegate holds its model weakly; the returned closure keeps it alive.
        return (model.files, { _ = model; return prompts }, { replies }, delegate)
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<250 where !condition() { try await Task.sleep(nanoseconds: 20_000_000) }
    }

    @MainActor
    func testQuitCanCancelUploadAndCleansStagingBeforeExiting() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let quit = try await quitDuringUpload(rig, cancel: true)
        try await waitUntil { quit.replies() > 0 }
        XCTAssertEqual(quit.replies(), 1)
        XCTAssertEqual(quit.prompts(), 1)
        XCTAssertFalse(quit.files.busy)
        let trace = try rig.trace()
        XCTAssertTrue(trace.contains("rm -r '/sdcard/.mirrordesk-"))
        XCTAssertFalse(trace.contains("mv -nT"))
    }

    @MainActor
    func testQuitCanWaitForUploadToFinish() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let quit = try await quitDuringUpload(rig, cancel: false)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(quit.replies(), 0)
        XCTAssertTrue(quit.files.busy)
        try FileManager.default.removeItem(at: rig.folder.appendingPathComponent("hold-folder"))
        try await waitUntil { quit.replies() > 0 }
        XCTAssertEqual(quit.replies(), 1)
        XCTAssertEqual(quit.prompts(), 1)
        XCTAssertFalse(quit.files.failed, quit.files.status)
        XCTAssertTrue(try rig.trace().contains("mv -nT"))
    }

    @MainActor
    func testQuitWaitsForUncancellableJobWithoutPrompting() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        try rig.write("Success\n", to: "install-result")
        let apk = rig.folder.appendingPathComponent("app.apk")
        try Data().write(to: apk)
        let model = rig.model()
        await model.scan()
        model.files.attach(model.fileConnection, load: false)
        model.files.install(apk)
        let delegate = DeskDelegate()
        delegate.model = model
        var prompts = 0, replies = 0
        delegate.shouldCancelFileJob = { _ in prompts += 1; return true }
        delegate.replyToTermination = { _ in replies += 1 }
        XCTAssertEqual(delegate.applicationShouldTerminate(.shared), .terminateLater)
        try await waitUntil { replies > 0 }
        XCTAssertEqual(replies, 1)
        XCTAssertEqual(prompts, 0)
        XCTAssertTrue(model.files.status.contains("已安装"), model.files.status)
    }
}
