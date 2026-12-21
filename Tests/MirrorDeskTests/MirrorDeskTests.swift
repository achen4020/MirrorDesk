import CryptoKit
import Foundation
import Network
import XCTest
@testable import MirrorDesk

final class MirrorDeskTests: XCTestCase {
    let phone = AndroidDevice(id: "USB-012", state: "device", model: "测试手机", kind: .usb)

    @MainActor
    func testThemeFollowsSystemByDefaultAndPersists() throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let model = rig.model()
        XCTAssertEqual(model.theme, .system)
        XCTAssertNil(model.theme.appearance)
        model.theme = .light
        XCTAssertEqual(rig.model().theme, .light)
        XCTAssertEqual(rig.model().theme.appearance?.name, .aqua)
        model.theme = .dark
        XCTAssertEqual(rig.model().theme.appearance?.name, .darkAqua)
        model.theme = .system
        XCTAssertEqual(rig.model().theme, .system)
        UserDefaults(suiteName: rig.suite)?.set("unknown", forKey: DeskTheme.key)
        XCTAssertEqual(rig.model().theme, .system)
    }

    func testDeviceListPreservesTransportAndAuthorization() {
        let list = AndroidDevice.parse("""
        * daemon started successfully
        List of devices attached
        ABC device usb:12 model:Pixel_8 transport_id:1
        NOAUTH unauthorized transport_id:2
        192.168.8.20:41005 offline transport_id:3
        adb-pixel-vSR0._adb-tls-connect._tcp device model:Pixel_9 transport_id:5
        emulator-5554 device model:Tablet
        """)
        XCTAssertEqual(list.map(\.kind), [.usb, .usb, .wireless, .wireless, .emulator])
        XCTAssertEqual(list.first?.transportID, "1")
        XCTAssertEqual(list[0].model, "Pixel 8")
        XCTAssertEqual(list[1].stateName, "等待手机授权")
        XCTAssertFalse(list[2].ready)
        XCTAssertTrue(AndroidDevice.parse("List of devices attached\n").isEmpty)
    }

    func testReferenceDefaultsAndExclusiveScreenModes() throws {
        let args = try MirrorOptions().arguments(for: phone, recording: nil)
        XCTAssertEqual(Array(args.prefix(2)), ["--serial", phone.id])
        for flag in ["--video-bit-rate=50M", "--max-fps=30", "--no-audio"] { XCTAssertTrue(args.contains(flag)) }
        for flag in ["--turn-screen-off", "--no-power-on", "--max-size", "--record"] {
            XCTAssertFalse(args.contains(where: { $0.hasPrefix(flag) }))
        }
    }

    func testAllTogglesSizeAndRecordingWithUnicodePath() throws {
        var options = MirrorOptions()
        options.screenOff = true
        options.fullscreen = true
        options.onTop = true
        options.preferText = true
        options.audio = true
        options.record = true
        options.bitRate = 8
        options.fps = 60
        options.maxSize = 1920
        options.seconds = " 12 "
        let file = URL(fileURLWithPath: "/tmp/投屏 01.mp4")
        let args = try options.arguments(for: phone, recording: file)
        for flag in ["--turn-screen-off", "--fullscreen", "--always-on-top", "--prefer-text", "--audio-codec=aac",
                     "--video-bit-rate=8M", "--max-fps=60", "--max-size=1920", "--time-limit=12", "--record=" + file.path] {
            XCTAssertTrue(args.contains(flag), flag)
        }
        XCTAssertFalse(args.contains("--no-audio"))
        XCTAssertNotEqual(options.nextRecording(), options.nextRecording())
        for value in ["0", "-1", "0.5", "bad", "999999999999999999"] {
            options.seconds = value
            XCTAssertThrowsError(try options.arguments(for: phone, recording: file))
        }
        options.record = false
        XCTAssertNil(options.nextRecording())
        XCTAssertFalse(try options.arguments(for: phone, recording: nil).contains(where: { $0.hasPrefix("--time-limit") }))
    }

    func testWirelessAddressesAndFailedAdbExitZero() throws {
        XCTAssertEqual(try WirelessAddress.endpoint(host: " 192.168.0.2 ", port: "5555"), "192.168.0.2:5555")
        XCTAssertEqual(try WirelessAddress.endpoint(host: "[fd00::3]", port: "37123"), "[fd00::3]:37123")
        for host in ["999.2.3.4", "1.2.3.4:5543", "phone ; echo"] {
            XCTAssertThrowsError(try WirelessAddress.endpoint(host: host, port: "5555"))
        }
        for port in ["0", "-1", "65536", "1.2", ""] { XCTAssertThrowsError(try WirelessAddress.port(port)) }
        XCTAssertNoThrow(try WirelessAddress.validate(code: "002350"))
        XCTAssertThrowsError(try WirelessAddress.validate(code: "１２３４５６"))
        let endpoint = "192.168.0.2:5555"
        XCTAssertThrowsError(try CommandOutput(status: 0, text: "failed to connect to 192.168.0.2:5555").connected(to: endpoint))
        XCTAssertThrowsError(try CommandOutput(status: 0, text: "cannot connect to 192.168.0.2:5555: Connection refused").connected(to: endpoint))
        XCTAssertNoThrow(try CommandOutput(status: 0, text: "already connected to 192.168.0.2:5555").connected(to: endpoint))
        let network = "6: rmnet0 inet 10.1.2.3/32\n3: wlan0 inet 192.168.0.2/24 brd 192.168.0.255 scope global wlan0"
        XCTAssertEqual(WirelessAddress.phoneWiFiIP(network), "192.168.0.2")
        XCTAssertNil(WirelessAddress.phoneWiFiIP("3: tun0 inet 10.0.0.5/32"))
    }

    func testCommandRunnerDrainsOutputAndBoundsHungCalls() async throws {
        let awk = URL(fileURLWithPath: "/usr/bin/awk")
        let result = try await Command.run(awk, ["BEGIN { for (i=0;i<16000;i++) print \"abcdef\" }"])
        XCTAssertEqual(result.status, 0)
        XCTAssertGreaterThan(result.text.count, 65_536)
        do {
            _ = try await Command.run(URL(fileURLWithPath: "/bin/sleep"), ["20"], timeout: 0.15)
            XCTFail("Expected timeout")
        } catch { XCTAssertTrue(error.localizedDescription.contains("超时")) }
    }

    func testEngineInstallerVerifiesBeforeReplacementAndAllowsRetry() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let fm = FileManager.default
        let package = rig.folder.appendingPathComponent(EngineInstall.stem)
        let archive = rig.folder.appendingPathComponent("package.tar.gz")
        let destination = rig.folder.appendingPathComponent("install/" + EngineInstall.stem)
        try fm.createDirectory(at: package, withIntermediateDirectories: false)
        try fm.copyItem(at: XCTUnwrap(rig.tools.adb), to: package.appendingPathComponent("adb"))
        try fm.copyItem(at: XCTUnwrap(rig.tools.scrcpy), to: package.appendingPathComponent("scrcpy"))
        try Data("fixture-server".utf8).write(to: package.appendingPathComponent("scrcpy-server"))
        _ = try await Command.run(URL(fileURLWithPath: "/usr/bin/tar"), ["-czf", archive.path, "-C", rig.folder.path, EngineInstall.stem]).checked("打包")
        let digest = SHA256.hash(data: try Data(contentsOf: archive)).map { String(format: "%02x", $0) }.joined()
        try await EngineInstall.installArchive(archive, expectedSHA: digest, at: destination) { _ in }
        let marker = destination.appendingPathComponent("old-install.txt")
        try Data().write(to: marker)
        do {
            try await EngineInstall.installArchive(archive, expectedSHA: EngineInstall.checksum, at: destination) { _ in }
            XCTFail("Expected checksum mismatch")
        } catch { XCTAssertTrue(error.localizedDescription.contains("校验不匹配")) }
        XCTAssertTrue(fm.fileExists(atPath: marker.path))
        try await EngineInstall.installArchive(archive, expectedSHA: digest, at: destination) { _ in }
        XCTAssertFalse(fm.fileExists(atPath: marker.path))
        XCTAssertTrue(fm.isExecutableFile(atPath: destination.appendingPathComponent("scrcpy").path))
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("scrcpy-server")), Data("fixture-server".utf8))
    }

    @MainActor
    func testDeviceSelectionStreamStopAndRecordingLifecycle() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let model = rig.model()
        await model.inspectTools()
        XCTAssertTrue(model.engineReady)
        await model.scan(manual: true)
        XCTAssertEqual(model.selectedID, "USB-012")
        XCTAssertEqual(model.androidVersion, "14")
        XCTAssertEqual(model.selectedName, "Test Device")
        model.options.record = true
        model.options.folder = rig.folder.path
        model.startMirror()
        XCTAssertEqual(model.phase, .starting)
        for _ in 0..<100 where model.phase != .running { try await Task.sleep(nanoseconds: 30_000_000) }
        XCTAssertEqual(model.phase, .running)
        XCTAssertEqual(model.frameSize, "1080 × 2400")
        XCTAssertEqual(textureDimensions(in: "INFO: Texture (VideoToolbox): 3040x1904"), "3040 × 1904")
        XCTAssertNil(textureDimensions(in: "[server] INFO: Device: Test Device (Android 14)"))
        model.stopMirror()
        for _ in 0..<180 where model.active { try await Task.sleep(nanoseconds: 45_000_000) }
        XCTAssertEqual(model.phase, .idle)
        XCTAssertNotNil(model.lastRecording)
        XCTAssertNil(model.notice)
        // Test fixtures write a marker file in place of recorded media.
        let saved = try XCTUnwrap(model.lastRecording)
        XCTAssertEqual(try String(contentsOf: saved), "fixture\n")
        XCTAssertTrue(model.logs.contains { $0.text.contains("录屏已保存") })
    }

    @MainActor
    func testUnauthorizedDeviceAndEngineLaunchFailure() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let marker = rig.folder.appendingPathComponent("unauthorized")
        try Data().write(to: marker)
        let model = rig.model()
        await model.scan()
        XCTAssertEqual(model.selected?.stateName, "等待手机授权")
        model.startMirror()
        XCTAssertFalse(model.active)
        XCTAssertFalse(try rig.trace().contains("getprop"))
        try FileManager.default.removeItem(at: marker)
        try Data().write(to: rig.folder.appendingPathComponent("fail-mirror"))
        await model.scan()
        model.startMirror()
        for _ in 0..<90 where model.active { try await Task.sleep(nanoseconds: 30_000_000) }
        XCTAssertEqual(model.phase, .idle)
        XCTAssertTrue(model.notice?.contains("ERROR: Test encoder failed") == true)
        XCTAssertNil(model.lastRecording)
    }

    @MainActor
    func testPairThenConnectAndDisconnectUsesOnlySelectedEndpoint() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let model = rig.model()
        await model.scan()
        model.wifiMethod = .pairing
        model.host = "192.168.8.20"
        model.pairPort = "43000"
        model.pairCode = "002350"
        await model.wirelessAction()
        XCTAssertEqual(model.wifiMethod, .direct)
        XCTAssertEqual(model.pairCode, "")
        XCTAssertEqual(model.connectPort, "")
        model.connectPort = "41512"
        await model.wirelessAction()
        XCTAssertEqual(model.selectedID, "192.168.8.20:41512", model.logs.map(\.text).joined(separator: "\n"))
        let device = try XCTUnwrap(model.selected)
        await model.wirelessAction(disconnect: device)
        XCTAssertEqual(model.selectedID, "USB-012")
        let calls = try rig.trace()
        XCTAssertTrue(calls.contains("pair 192.168.8.20:43000\n"))
        XCTAssertTrue(calls.contains("connect 192.168.8.20:41512"))
        XCTAssertTrue(calls.contains("disconnect 192.168.8.20:41512"))
        XCTAssertFalse(calls.contains("002350"))
        XCTAssertFalse(model.logs.contains { $0.text.contains("002350") })
        let relaunched = rig.model()
        await relaunched.scan(manual: true)
        XCTAssertNil(relaunched.savedWireless)
        XCTAssertFalse(FileManager.default.fileExists(atPath: rig.folder.appendingPathComponent("address").path))
    }

    @MainActor
    func testRelaunchRestoresWirelessDeviceAfterADBForgetsItsTransport() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let first = rig.model()
        first.host = "192.168.8.20"
        await first.wirelessAction()
        try FileManager.default.removeItem(at: rig.folder.appendingPathComponent("address"))

        let relaunched = rig.model()
        await relaunched.scan()
        XCTAssertEqual(relaunched.selectedID, "192.168.8.20:5555")
        XCTAssertEqual(relaunched.selected?.ready, true)
        XCTAssertEqual(relaunched.phase, .idle)
    }

    @MainActor
    func testRediscoveryFollowsSameDeviceAcrossIPAndPortChanges() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let first = rig.model()
        let old = "192.168.8.20:41512"
        let new = "192.168.8.35:39107"
        first.host = "192.168.8.20"
        first.connectPort = "41512"
        try rig.write("adb-USB-012-QXjCrW _adb-tls-connect._tcp. " + old, to: "mdns")
        await first.wirelessAction()
        try FileManager.default.removeItem(at: rig.folder.appendingPathComponent("address"))
        try rig.write(old, to: "reject-address")
        try rig.write("""
        adb-USB-012-QXjCrW _adb-tls-pairing._tcp 192.168.8.35:44444
        adb-OTHER-As34pq _adb-tls-connect._tcp 192.168.8.20:41111
        adb-USB-012-QXjCrW _adb-tls-connect._tcp. \(new)
        """, to: "mdns")

        let relaunched = rig.model()
        await relaunched.scan()
        XCTAssertEqual(relaunched.selectedID, new)
        XCTAssertEqual(relaunched.host, "192.168.8.35")
        XCTAssertEqual(relaunched.connectPort, "39107")
        let calls = try rig.trace()
        XCTAssertFalse(calls.contains("connect 192.168.8.20:41111"))
        XCTAssertFalse(calls.contains("connect 192.168.8.35:44444"))
    }

    @MainActor
    func testOldSettingsAndManualPortDiscoveryOnlyUseConnectServiceAtEnteredIP() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let prefs = try XCTUnwrap(UserDefaults(suiteName: rig.suite))
        let old = "192.168.8.20:41512"
        prefs.set(old, forKey: "selectedID")
        prefs.set("192.168.8.20", forKey: "wirelessHost")
        prefs.set("41512", forKey: "wirelessPort")
        try rig.write(old, to: "reject-address")
        try rig.write("""
        adb-USB-012-123456 _adb-tls-pairing._tcp. 192.168.8.20:41234
        adb-OTHER-123456 _adb-tls-connect._tcp. 192.168.8.35:49999
        adb-USB-012-123456 _adb-tls-connect._tcp. 192.168.8.20:39993
        """, to: "mdns")
        let model = rig.model()
        await model.scan()
        XCTAssertNil(model.selectedID)
        model.connectPort = ""
        await model.wirelessAction()
        XCTAssertEqual(model.selectedID, "192.168.8.20:39993", model.wifiMessage)
        XCTAssertEqual(model.connectPort, "39993")
        XCTAssertEqual(model.savedWireless?.serial, "USB-012")
        let trace = try rig.trace()
        XCTAssertFalse(trace.contains("connect 192.168.8.20:41234"))
        XCTAssertFalse(trace.contains("connect 192.168.8.35:49999"))
    }

    @MainActor
    func testReassignedIPRequiresAnExplicitDeviceSelection() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let first = rig.model()
        first.host = "192.168.8.20"
        await first.wirelessAction()
        try rig.write("OTHER", to: "serial")
        let relaunched = rig.model()
        await relaunched.scan()
        XCTAssertTrue(relaunched.wifiError)
        XCTAssertNil(relaunched.selectedID)
        XCTAssertEqual(relaunched.savedWireless?.serial, "USB-012")
        relaunched.select("192.168.8.20:5555")
        for _ in 0..<100 where relaunched.savedWireless?.serial != "OTHER" {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(relaunched.selectedID, "192.168.8.20:5555")
        XCTAssertEqual(relaunched.savedWireless?.serial, "OTHER")
    }

    @MainActor
    func testAutoRetryWaitsButManualRefreshRecoversWithoutOverwritingFormEdits() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let model = rig.model()
        model.host = "192.168.8.20"
        await model.wirelessAction()
        try FileManager.default.removeItem(at: rig.folder.appendingPathComponent("address"))
        try rig.write("192.168.8.20:5555", to: "reject-address")
        await model.scan()
        XCTAssertTrue(model.wifiError)
        let failures = try rig.trace().components(separatedBy: .newlines).filter { $0.hasPrefix("connect ") }.count
        await model.scan()
        XCTAssertEqual(try rig.trace().components(separatedBy: .newlines).filter { $0.hasPrefix("connect ") }.count, failures)
        try FileManager.default.removeItem(at: rig.folder.appendingPathComponent("reject-address"))
        model.host = "192.168.8.45"
        await model.scan(manual: true)
        XCTAssertEqual(model.selectedID, "192.168.8.20:5555")
        XCTAssertEqual(model.host, "192.168.8.45")
        XCTAssertFalse(model.wifiError)
    }

    @MainActor
    func testPairingRemembersGUIDWhenConnectAdvertisementArrivesAfterRelaunch() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let model = rig.model()
        model.wifiMethod = .pairing
        model.host = "192.168.8.20"
        model.pairPort = "43000"
        model.pairCode = "002350"
        try rig.write("adb-USB-012-123456", to: "pair-guid")
        await model.wirelessAction()
        try rig.write("adb-USB-012-123456 _adb-tls-connect._tcp 192.168.8.21:45001", to: "mdns")
        let relaunched = rig.model()
        await relaunched.scan()
        XCTAssertEqual(relaunched.selectedID, "192.168.8.21:45001")
        XCTAssertFalse(try rig.trace().contains("connect 192.168.8.20:43000"))
    }

    @MainActor
    func testRecoveryReusesMDNSTransportThatAppearsDuringConnect() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let model = rig.model()
        model.host = "192.168.8.20"
        let alias = "adb-USB-012-123456._adb-tls-connect._tcp"
        try rig.write("adb-USB-012-123456 _adb-tls-connect._tcp 192.168.8.20:5555", to: "mdns")
        try rig.write(alias, to: "auto-alias")
        await model.wirelessAction()
        XCTAssertEqual(model.selectedID, alias, model.wifiMessage)
        XCTAssertEqual(model.selected?.ready, true)
    }

    @MainActor
    func testInterruptedWirelessMirrorRestoresTransportAndWaitsForUserToRestartMirroring() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let model = rig.model()
        model.host = "192.168.8.20"
        await model.wirelessAction()
        model.startMirror()
        for _ in 0..<100 where model.phase != .running { try await Task.sleep(nanoseconds: 30_000_000) }
        XCTAssertEqual(model.phase, .running)
        try rig.write("", to: "drop-during-mirror")
        for _ in 0..<100 {
            let connects = try rig.trace().components(separatedBy: .newlines).filter { $0 == "connect 192.168.8.20:5555" }
            if model.phase == .idle && model.selected?.ready == true && connects.count == 2 { break }
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        XCTAssertEqual(model.phase, .idle)
        XCTAssertTrue(FileManager.default.fileExists(atPath: rig.folder.appendingPathComponent("address").path))
        XCTAssertEqual(model.selected?.ready, true)
    }

    func testPermissionFailureIdentifiesTheADBTarget() {
        let reply = CommandOutput(status: 0, text: "failed to connect to '192.168.8.20:5555': Operation not permitted")
        XCTAssertThrowsError(try reply.connected(to: "192.168.8.20:5555")) { error in
            XCTAssertEqual((error as? ADBAddressFailure)?.endpoint, "192.168.8.20:5555")
            XCTAssertEqual((error as? ADBAddressFailure)?.reason, .denied)
            XCTAssertTrue(error.localizedDescription.contains("Operation not permitted"))
        }
        XCTAssertNoThrow(try reply.checkAccess(to: "192.168.8.20:555"))
    }

    func testNoRouteMatchesOnlyTheReportedEndpointRegardlessOfExitCode() {
        let endpoint = "192.0.2.105:35601"
        for status: Int32 in [0, 1] {
            let reply = CommandOutput(status: status, text: "failed to connect to '\(endpoint)': No route to host")
            XCTAssertThrowsError(try reply.checkAccess(to: endpoint)) { error in
                XCTAssertEqual((error as? ADBAddressFailure)?.reason, .noRoute)
            }
            XCTAssertNoThrow(try reply.checkAccess(to: "192.0.2.105:3560"))
            XCTAssertNoThrow(try reply.checkAccess(to: "192.0.2.59:35601"))
        }
        let ipv6 = "[fd00::3]:37123"
        let down = CommandOutput(status: 1, text: "cannot connect to \(ipv6): Host is down")
        XCTAssertThrowsError(try down.connected(to: ipv6)) { error in
            XCTAssertEqual((error as? ADBAddressFailure)?.reason, .noRoute)
        }
        XCTAssertEqual(WirelessPath.failure(.posix(.EHOSTUNREACH), localNetworkDenied: false), .noRoute)
        XCTAssertEqual(WirelessPath.failure(.posix(.ENETUNREACH), localNetworkDenied: true), .localNetworkDenied)
        XCTAssertEqual(WirelessPath.failure(.posix(.ECONNREFUSED), localNetworkDenied: false), .refused)
    }

    @MainActor
    func testNoRouteDistinguishesPrivacyAndWifiPathWithoutRestartingADB() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let endpoint = "192.0.2.105:35601"
        try rig.write(endpoint, to: "no-route")
        var path = WirelessPath.localNetworkDenied
        let model = DeskModel(defaults: UserDefaults(suiteName: rig.suite)!, fixedTools: rig.tools,
                              probe: { _ in path })
        model.host = "192.0.2.105"
        model.connectPort = "35601"
        await model.wirelessAction()
        XCTAssertEqual(model.networkRemedy, .openSettings)
        path = .noRoute
        await model.wirelessAction()
        XCTAssertNil(model.networkRemedy)
        XCTAssertTrue(model.wifiMessage.contains(endpoint))
        XCTAssertFalse(model.wifiMessage.contains("权限"))
        path = .reachableViaWiFi
        await model.wirelessAction()
        XCTAssertNil(model.networkRemedy)
        XCTAssertTrue(model.wifiMessage.contains("网线"))
        XCTAssertTrue(model.hasWirelessTarget)
        model.connectPort = "35602"
        await model.reconnectWireless()
        XCTAssertEqual(model.page, .wireless)
        XCTAssertFalse(try rig.trace().contains("35602"))
        XCTAssertFalse(try rig.trace().contains("kill-server"))
    }

    @MainActor
    func testNoRouteCanRecoverWhenAppReachesDeviceAndADBIsIdle() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let endpoint = "192.0.2.105:35601"
        try rig.write(endpoint, to: "no-route")
        try rig.write("", to: "no-usb")
        var checked = [String]()
        let model = DeskModel(defaults: UserDefaults(suiteName: rig.suite)!, fixedTools: rig.tools,
                              probe: { checked.append($0); return .reachable })
        model.host = "192.0.2.105"
        model.connectPort = "35601"
        await model.wirelessAction()
        XCTAssertEqual(checked, [endpoint])
        XCTAssertEqual(model.networkRemedy, .restartADB)
        XCTAssertFalse(model.wifiMessage.contains("被拒绝"))
        XCTAssertFalse(try rig.trace().contains("kill-server"))
        await model.restartADBAndRetry()
        XCTAssertEqual(checked, [endpoint, endpoint])
        XCTAssertEqual(model.selectedID, endpoint, model.wifiMessage)
        XCTAssertNil(model.networkRemedy)
    }

    @MainActor
    func testSavedDevicePermissionDenialStopsAutomaticAttempts() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let endpoint = "192.0.2.59:41517"
        // Permission recovery requires an identified device. An address-only
        // preference must wait for confirmation before attempting any network I/O.
        let first = rig.model()
        first.host = "192.0.2.59"
        first.connectPort = "41517"
        await first.wirelessAction()
        XCTAssertEqual(first.savedWireless?.serial, "USB-012")
        try FileManager.default.removeItem(at: rig.folder.appendingPathComponent("address"))
        try rig.write("", to: "deny-connect")
        var checked = [String]()
        let model = DeskModel(defaults: UserDefaults(suiteName: rig.suite)!, fixedTools: rig.tools,
                              probe: { checked.append($0); return .localNetworkDenied }, retryBaseSeconds: 1)
        await model.scan()
        XCTAssertEqual(checked, [endpoint])
        XCTAssertEqual(model.networkRemedy, .openSettings)
        XCTAssertFalse(model.wifiMessage.contains("同一 Wi-Fi"))
        XCTAssertTrue(model.wifiMessage.contains("本地网络"))
        // Even past the configured retry delay, permission denial pauses automatic retries.
        try await Task.sleep(nanoseconds: 1_100_000_000)
        await model.scan()
        XCTAssertEqual(checked, [endpoint])
        try FileManager.default.removeItem(at: rig.folder.appendingPathComponent("deny-connect"))
        await model.scan(manual: true)
        XCTAssertEqual(model.selectedID, endpoint)
        XCTAssertNil(model.networkRemedy)
        XCTAssertFalse(try rig.trace().contains("kill-server"))
    }

    @MainActor
    func testReachableEndpointCanRepairIdleLocalADBAndReconnect() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        try rig.write("", to: "deny-connect")
        try rig.write("", to: "no-usb")
        let model = DeskModel(defaults: UserDefaults(suiteName: rig.suite)!, fixedTools: rig.tools,
                              probe: { _ in .reachable })
        model.host = "192.0.2.59"
        model.connectPort = "41517"
        await model.wirelessAction()
        XCTAssertEqual(model.networkRemedy, .restartADB)
        XCTAssertFalse(try rig.trace().contains("kill-server"))
        await model.restartADBAndRetry()
        XCTAssertEqual(model.selectedID, "192.0.2.59:41517", model.wifiMessage)
        XCTAssertNil(model.networkRemedy)
        let trace = try rig.trace().components(separatedBy: .newlines)
        XCTAssertEqual(trace.filter { $0 == "kill-server" }.count, 1)
        XCTAssertEqual(trace.filter { $0 == "start-server" }.count, 1)
    }

    @MainActor
    func testRepairProtectsOtherDevicesAndDistinguishesAClosedPort() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        try rig.write("", to: "deny-connect")
        var result = WirelessPath.reachable
        let model = DeskModel(defaults: UserDefaults(suiteName: rig.suite)!, fixedTools: rig.tools,
                              probe: { _ in result })
        model.host = "192.0.2.59"
        model.connectPort = "41517"
        await model.wirelessAction()
        await model.restartADBAndRetry()
        XCTAssertFalse(try rig.trace().contains("kill-server"))
        XCTAssertTrue(model.wifiMessage.contains("设备"))
        result = .refused
        await model.wirelessAction()
        XCTAssertNil(model.networkRemedy)
        XCTAssertTrue(model.wifiMessage.contains("41517"))
        XCTAssertTrue(model.wifiMessage.contains("端口"))
        XCTAssertFalse(model.wifiMessage.contains("本地网络"))
    }

    @MainActor
    func testRepairStopsAfterOneRestartIfADBIsStillDenied() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let model = DeskModel(defaults: UserDefaults(suiteName: rig.suite)!, fixedTools: rig.tools,
                              probe: { _ in .reachable })
        try rig.write("", to: "deny-connect")
        try rig.write("", to: "no-usb")
        try rig.write("", to: "deny-after-restart")
        model.host = "192.0.2.59"
        await model.wirelessAction()
        await model.restartADBAndRetry()
        XCTAssertEqual(model.networkRemedy, .openSettings)
        XCTAssertTrue(model.wifiMessage.contains("重启后的 ADB"))
        await model.restartADBAndRetry()
        XCTAssertEqual(try rig.trace().components(separatedBy: .newlines).filter { $0 == "kill-server" }.count, 1)
    }

    @MainActor
    func testRepairUsesCurrentEndpointAndPreservesUnknownTransports() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let model = DeskModel(defaults: UserDefaults(suiteName: rig.suite)!, fixedTools: rig.tools,
                              probe: { _ in .reachable })
        try rig.write("", to: "deny-connect")
        try rig.write("", to: "no-usb")
        model.host = "192.0.2.59"
        await model.wirelessAction()
        model.connectPort = "41517"
        await model.restartADBAndRetry()
        XCTAssertNil(model.networkRemedy)
        await model.wirelessAction()
        try rig.write("", to: "other-transport")
        await model.restartADBAndRetry()
        XCTAssertTrue(model.wifiMessage.contains("取消重启"))
        XCTAssertFalse(try rig.trace().contains("kill-server"))
    }

    @MainActor
    func testRefreshRepairsOnlyTheOfflineWirelessTransport() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let model = rig.model()
        model.host = "192.168.8.20"
        await model.wirelessAction()
        try rig.write("", to: "offline")
        await model.scan(manual: true)
        XCTAssertEqual(model.selectedID, "192.168.8.20:5555")
        XCTAssertEqual(model.selected?.ready, true)
        let calls = try rig.trace().components(separatedBy: .newlines)
        XCTAssertTrue(calls.contains("disconnect 192.168.8.20:5555"))
        XCTAssertFalse(calls.contains("disconnect"))
        XCTAssertFalse(calls.contains("kill-server"))
        XCTAssertFalse(calls.contains("reconnect offline"))
    }

    @MainActor
    func testWirelessStartupRetriesOnceAndCleansTerminalOutput() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let model = rig.model()
        model.host = "192.168.8.20"
        await model.wirelessAction()
        XCTAssertEqual(model.selected?.kind, .wireless)
        try Data().write(to: rig.folder.appendingPathComponent("fail-reverse"))
        model.startMirror()
        for _ in 0..<100 where model.phase != .running { try await Task.sleep(nanoseconds: 30_000_000) }
        XCTAssertEqual(model.phase, .running)
        XCTAssertTrue(model.logs.contains { $0.text.contains("重试一次") })
        XCTAssertFalse(model.logs.contains { $0.text.contains("\u{1B}") })
        let attempts = try String(contentsOf: rig.folder.appendingPathComponent("mirror-attempts"))
        let lines = attempts.split(separator: "\n")
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines.last?.contains("--force-adb-forward") == true)
        model.stopMirror()
        for _ in 0..<100 where model.active { try await Task.sleep(nanoseconds: 30_000_000) }
        XCTAssertNil(model.notice)
    }

    @MainActor
    func testUSBSwitchConfirmsWirelessTransportAndHandlesErrors() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let model = DeskModel(defaults: UserDefaults(suiteName: rig.suite)!, fixedTools: rig.tools,
                              probe: { _ in .refused })
        await model.scan()
        model.wifiMethod = .usb
        model.usbPort = "5557"
        await model.wirelessAction()
        XCTAssertFalse(model.wifiError)
        XCTAssertEqual(model.selectedID, "192.168.8.20:5557")
        let trace = try rig.trace()
        XCTAssertTrue(trace.contains("-s USB-012 tcpip 5557"))
        XCTAssertTrue(trace.contains("-s 192.168.8.20:5557 get-state"))
        model.wifiMethod = .direct
        model.connectPort = "123"
        await model.wirelessAction()
        XCTAssertTrue(model.wifiError)
        XCTAssertEqual(model.selectedID, "192.168.8.20:5557")
    }

    func testIPv6PartsRequiresBracketsAndOptionsDecodesPartialJSON() throws {
        XCTAssertNil(WirelessAddress.parts(of: "2001:db8::1:80"))
        let parsed = try XCTUnwrap(WirelessAddress.parts(of: "[2001:db8::1]:80"))
        XCTAssertEqual(parsed.host, "2001:db8::1")
        XCTAssertEqual(parsed.port, "80")

        let partial = Data(#"{"bitRate":12,"audio":true}"#.utf8)
        let decoded = try JSONDecoder().decode(MirrorOptions.self, from: partial)
        XCTAssertEqual(decoded.bitRate, 12)
        XCTAssertTrue(decoded.audio)
        XCTAssertEqual(decoded.fps, 30)
        XCTAssertEqual(decoded.maxSize, 0)
        XCTAssertFalse(decoded.record)
    }

    func testCommandRunnerCancelsRunningProcessOnTaskCancellation() async {
        let start = ContinuousClock.now
        let task = Task {
            try await Command.run(URL(fileURLWithPath: "/bin/sleep"), ["20"], timeout: 10)
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            let elapsed = start.duration(to: .now)
            XCTAssertLessThan(elapsed, .seconds(3))
        } catch {
            XCTFail("Expected CancellationError, got: \(error)")
        }
    }

    func testMirrorProcessExitsPromptlyWhenGrandchildKeepsPTYOpen() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("mirror-pty-test-" + UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let script = dir.appendingPathComponent("fake-scrcpy")
        try """
        #!/bin/sh
        echo "INFO: Texture: 1080x2400"
        /bin/sleep 4 &
        exit 0
        """.write(to: script, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let started = ContinuousClock.now
        let exited = expectation(description: "MirrorProcess exited without hanging on grandchild PTY")
        var receivedLines = [String]()
        var exitStatus: Int32 = -1
        let process = try MirrorProcess(
            executable: script,
            arguments: [],
            environment: ProcessInfo.processInfo.environment,
            onLine: { receivedLines.append($0) },
            onExit: { status in
                exitStatus = status
                exited.fulfill()
            }
        )
        try process.start()
        await fulfillment(of: [exited], timeout: 2.0)
        XCTAssertEqual(exitStatus, 0)
        XCTAssertTrue(receivedLines.contains("INFO: Texture: 1080x2400"))
        XCTAssertLessThan(started.duration(to: .now), .seconds(2))
    }

    @MainActor
    func testInstallSelectsConnectedDeviceImmediatelyBeforeSwitchingPage() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let model = DeskModel(
            defaults: UserDefaults(suiteName: rig.suite)!,
            fixedTools: rig.tools,
            engineInstaller: { _, progress in
                progress("正在展开并检查工具…")
            }
        )
        model.page = .tools
        await model.install()
        XCTAssertEqual(model.installProgress, "")
        XCTAssertEqual(model.page, .mirror)
        XCTAssertEqual(model.selectedID, "USB-012")
        XCTAssertEqual(model.androidVersion, "14")
    }

    @MainActor
    func testManualDirectConnectOverridesReassignedIPWhileAutoRecoveryProtects() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let first = rig.model()
        first.host = "192.168.8.20"
        await first.wirelessAction()
        XCTAssertEqual(first.savedWireless?.serial, "USB-012")

        try rig.write("OTHER", to: "serial")
        let relaunched = rig.model()
        await relaunched.scan()
        XCTAssertTrue(relaunched.wifiError)
        XCTAssertNil(relaunched.selectedID)
        XCTAssertEqual(relaunched.savedWireless?.serial, "USB-012")

        relaunched.wifiMethod = .direct
        relaunched.host = "192.168.8.20"
        relaunched.connectPort = "5555"
        await relaunched.wirelessAction()
        XCTAssertFalse(relaunched.wifiError, relaunched.wifiMessage)
        XCTAssertEqual(relaunched.selectedID, "192.168.8.20:5555")
        XCTAssertEqual(relaunched.savedWireless?.serial, "OTHER")
    }
}

struct TestRig {
    let folder: URL
    let suite = "app.mirrordesk.tests." + UUID().uuidString
    let tools: Toolchain
    init() throws {
        let fm = FileManager.default
        folder = fm.temporaryDirectory.appendingPathComponent("mirror-tests-" + UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let adb = folder.appendingPathComponent("adb")
        let scrcpy = folder.appendingPathComponent("scrcpy")
        try Self.adbScript.write(to: adb, atomically: true, encoding: .utf8)
        try Self.mirrorScript.write(to: scrcpy, atomically: true, encoding: .utf8)
        for file in [adb, scrcpy] { try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path) }
        try Data().write(to: folder.appendingPathComponent("scrcpy-server"))
        tools = Toolchain(adb: adb, scrcpy: scrcpy)
    }
    @MainActor func model() -> DeskModel { DeskModel(defaults: UserDefaults(suiteName: suite)!, fixedTools: tools) }
    func clean() {
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }
    func trace() throws -> String { try String(contentsOf: folder.appendingPathComponent("trace")) }
    func write(_ value: String, to name: String) throws {
        try Data(value.utf8).write(to: folder.appendingPathComponent(name))
    }

    static let adbScript = #"""
    #!/bin/sh
    cd "$(dirname "$0")" || exit 1
    echo "$*" >> trace
    case "$1" in
      version) echo "Android Debug Bridge version 1.0.41"; echo "Version 37.0.1" ;;
      devices)
        if [ -f fail-devices ]; then echo "error: protocol fault"; exit 1; fi
        echo "List of devices attached"
        if [ -f unauthorized ]; then echo "USB-012 unauthorized transport_id:2"; exit 0; fi
        if [ -f twins ]; then echo "SAME device usb:1 model:A transport_id:2"; echo "SAME device usb:2 model:B transport_id:3"; exit 0; fi
        if [ -f usb-transport ]; then echo "USB-012 device usb:12 model:Test_Device transport_id:$(cat usb-transport)"; exit 0; fi
        if [ ! -f no-usb ]; then echo "USB-012 device usb:12 model:Test_Device transport_id:2"; fi
        if [ -f other-transport ]; then echo "EXTERNAL future-state"; fi
        if [ -f online-alias ]; then echo "$(cat online-alias) device model:Test_Device transport_id:14"; fi
        if [ -f address ]; then
            state=device
            if [ -f offline ]; then state=offline; fi
            echo "$(cat address) $state model:Test_Device transport_id:3"
        fi ;;
      mdns)
        echo "List of discovered mdns services"
        if [ -f mdns ]; then cat mdns; fi ;;
      pair)
        read -r code
        if [ "$code" != "002350" ]; then echo "Failed to pair"; exit 0; fi
        rm -f incomplete-connect
        if [ -f pair-guid ]; then echo "Successfully paired to $2 [guid=$(cat pair-guid)]"; else echo "Successfully paired to $2"; fi ;;
      connect)
        if [ -f deny-connect ]; then echo "failed to connect to '$2': Operation not permitted"; exit 0; fi
        if [ -f no-route ] && [ "$2" = "$(cat no-route)" ]; then echo "failed to connect to '$2': No route to host"; exit 0; fi
        if [ -f incomplete-connect ]; then echo "failed to connect to $2"; exit 0; fi
        if [ -f reject-address ] && [ "$2" = "$(cat reject-address)" ]; then echo "failed to connect to $2: Connection refused"; exit 0; fi
        if [ -f offline ] && [ -f address ] && [ "$2" = "$(cat address)" ]; then echo "already connected to $2"; exit 0; fi
        if [ "$2" = "192.168.8.20:123" ]; then echo "failed to connect to $2"; exit 0; fi
        if [ -f auto-alias ]; then cat auto-alias > address; else echo "$2" > address; fi
        echo "connected to $2" ;;
      disconnect)
        if [ "$(cat address)" != "$2" ]; then exit 1; fi
        rm -f address offline
        echo "disconnected $2" ;;
      kill-server) : ;;
      start-server) if [ ! -f deny-after-restart ]; then rm -f deny-connect no-route; fi ;;
      -t)
        case "$2" in 2|3|9) ;; *) exit 17 ;; esac
        case "$3" in
          shell)
            case "$5" in
              *"find . -mindepth"*) cat listing ;;
              *"pm install"*) cat install-result ;;
              *"stat -c %s "*"/payload'"*|*"find "*"/payload'"*) cat received-bytes ;;
              *"rm -r"*) if [ -f slow-clean ]; then sleep 1; echo CLEANED >> trace; fi ;;
            esac ;;
          install) cat install-result ;;
          push)
            if [ -f hold ]; then exec /bin/sleep 20; fi
            if [ -f hold-folder ] && [ -d "$4" ]; then
                while [ -f hold-folder ]; do sleep 0.03; done
            fi ;;
          pull)
            printf 'payload' > "$5"
            if [ -f fail-pull ]; then exit 12; fi ;;
          *) exit 18 ;;
        esac ;;
      -s)
        case "$3" in
          shell)
            case "$4" in
              ip) echo "3: wlan0 inet 192.168.8.20/24 scope global wlan0" ;;
              getprop)
                case "$5" in
                  ro.product.model) echo "Test Device" ;;
                  ro.build.version.release) echo "14" ;;
                  ro.serialno)
                    if [ -f serial-read-error ]; then echo "error: device offline" >&2; exit 1; fi
                    if [ -f online-alias ] && [ "$2" = "$(cat online-alias)" ]; then echo "USB-012"
                    elif [ -f wireless-serial ] && [ "$2" != "USB-012" ]; then cat wireless-serial
                    elif [ -f serial ]; then cat serial
                    else echo "USB-012"
                    fi ;;
                esac ;;
            esac ;;
          get-state)
            if [ -f auto-alias ] && [ "$2" != "$(cat auto-alias)" ]; then echo "error: device '$2' not found"; exit 1; fi
            if [ -f offline ] && [ -f address ] && [ "$2" = "$(cat address)" ]; then echo "error: device offline"; exit 1; fi
            echo device ;;
          tcpip) echo "restarting in TCP mode port: $4" ;;
        esac ;;
      *) exit 19 ;;
    esac
    """#

    static let mirrorScript = #"""
    #!/bin/sh
    if [ "$1" = "--version" ]; then echo "scrcpy 5.0.1 <test fixture>"; exit 0; fi
    if [ ! -t 1 ]; then echo "ERROR: Expected line-buffered terminal output"; exit 1; fi
    if [ -e "$(dirname "$0")/fail-mirror" ]; then echo "ERROR: Test encoder failed"; exit 1; fi
    if [ -e "$(dirname "$0")/fail-reverse" ]; then
        echo "$*" >> "$(dirname "$0")/mirror-attempts"
        case " $* " in
            *" --force-adb-forward "*) ;;
            *) if [ -e "$(dirname "$0")/swap-on-fail" ]; then echo OTHER > "$(dirname "$0")/wireless-serial"; fi
               echo "ERROR: Server connection failed"; exit 1 ;;
        esac
    fi
    for arg do
        case "$arg" in --record=*) file=${arg#--record=} ;; esac
    done
    finish() {
        if [ -n "$file" ] && [ ! -e "$(dirname "$0")/no-record" ]; then
            echo fixture > "$file"
            echo "INFO: Recording complete to mp4 file: $file"
        fi
        exit 0
    }
    trap finish INT TERM
    printf '\033[22;2t\033]0;scrcpy\007INFO: Texture: 1080x2400\n'
    while true; do
        if [ -f "$(dirname "$0")/drop-during-mirror" ]; then
            rm -f "$(dirname "$0")/address"
            echo "WARN: Device disconnected"
            exit 2
        fi
        sleep 0.1
    done
    """#
}

final class WirelessRecoveryTests: XCTestCase {
    private let ip = "192.0.2.20"
    private let oldEndpoint = "192.0.2.20:5555"
    private let newEndpoint = "192.0.2.20:41234"
    private let guid = "adb-USB-012-kL0x39"

    @MainActor
    private func linked(_ rig: TestRig) async throws -> DeskModel {
        try rig.write("", to: "no-usb")
        let model = rig.model()
        model.host = ip
        model.connectPort = "5555"
        await model.wirelessAction()
        XCTAssertEqual(model.selectedID, oldEndpoint, model.wifiMessage)
        return model
    }

    @MainActor
    func testFailedNewAddressSuppressesOldReconnectAndRetainsVerifiedIdentity() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        _ = try await linked(rig)
        try FileManager.default.removeItem(at: rig.folder.appendingPathComponent("address"))
        let current = "192.0.2.105:35601"
        try rig.write(current, to: "no-route")
        let model = DeskModel(defaults: UserDefaults(suiteName: rig.suite)!, fixedTools: rig.tools,
                              probe: { _ in .unavailable })
        model.host = "192.0.2.105"
        model.connectPort = "35601"
        await model.wirelessAction()
        let message = model.wifiMessage
        XCTAssertTrue(message.contains(current))
        await model.scan()
        await model.scan(manual: true)
        XCTAssertEqual(model.wifiMessage, message)
        XCTAssertNil(model.selectedID)
        XCTAssertNil(model.networkRemedy)
        XCTAssertEqual(rig.model().savedWireless?.endpoint, oldEndpoint)
        XCTAssertEqual(rig.model().savedWireless?.serial, "USB-012")
        let attempts = try rig.trace().components(separatedBy: .newlines).filter { $0.hasPrefix("connect ") }
        XCTAssertEqual(attempts, ["connect " + oldEndpoint, "connect " + current])
        try FileManager.default.removeItem(at: rig.folder.appendingPathComponent("no-route"))
        await model.reconnectWireless()
        XCTAssertEqual(model.selectedID, current)
        XCTAssertEqual(rig.model().savedWireless?.endpoint, current)
    }

    @MainActor
    func testRediscoveredPhoneRequiresPairingAfterRouteRecovers() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        _ = try await linked(rig)
        try FileManager.default.removeItem(at: rig.folder.appendingPathComponent("address"))
        let current = "192.0.2.105:35601"
        try rig.write("\(guid) _adb-tls-connect._tcp. \(current)", to: "mdns")
        try rig.write(current, to: "no-route")
        try rig.write("", to: "incomplete-connect")
        let model = DeskModel(defaults: UserDefaults(suiteName: rig.suite)!, fixedTools: rig.tools,
                              probe: { _ in .reachable })
        await model.scan()
        XCTAssertEqual(model.networkRemedy, .restartADB)
        await model.restartADBAndRetry()
        XCTAssertEqual(model.networkRemedy, .pair(host: "192.0.2.105"))
        XCTAssertEqual(model.savedWireless?.endpoint, oldEndpoint)
        model.pairPort = "44444"
        model.pairCode = "123456"
        model.openPairing()
        XCTAssertEqual(model.wifiMethod, .pairing)
        XCTAssertEqual(model.host, "192.0.2.105")
        XCTAssertTrue(model.pairPort.isEmpty && model.pairCode.isEmpty)
        await model.scan(manual: true)
        try rig.write(guid, to: "pair-guid")
        model.pairPort = "33001"
        model.pairCode = "002350"
        await model.wirelessAction()
        XCTAssertEqual(model.selectedID, current, model.wifiMessage)
        XCTAssertEqual(rig.model().savedWireless?.endpoint, current)
        XCTAssertFalse(model.wifiError)
        XCTAssertNil(model.networkRemedy)
        let calls = try rig.trace().components(separatedBy: .newlines)
        XCTAssertEqual(calls.filter { $0.hasPrefix("pair ") }, ["pair 192.0.2.105:33001"])
        XCTAssertEqual(calls.filter { $0 == "kill-server" }.count, 1)
        XCTAssertFalse(calls.contains("connect 192.0.2.105:33001"))
        XCTAssertFalse(model.logs.contains { $0.text.contains("002350") })
    }

    @MainActor
    func testLiveVerifiedTCPDeviceSurvivesUnusableAlternateMDNSPort() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let model = try await linked(rig)
        XCTAssertEqual(model.savedWireless?.serial, "USB-012")
        try rig.write("\(guid) _adb-tls-connect._tcp. \(newEndpoint)", to: "mdns")
        try rig.write(newEndpoint, to: "reject-address")
        await model.scan(manual: true)
        XCTAssertTrue(model.devices.contains { $0.id == oldEndpoint && $0.ready })
        let raw = try await rig.tools.runADB(["-s", oldEndpoint, "shell", "getprop", "ro.serialno"])
        XCTAssertEqual(raw.text, "USB-012")
        XCTAssertEqual(model.selectedID, oldEndpoint, "The original authorized transport remains live. \(model.wifiMessage)")
    }

    @MainActor
    func testExistingOnlineTransportBypassesConnectBackoff() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let model = try await linked(rig)
        try FileManager.default.removeItem(at: rig.folder.appendingPathComponent("address"))
        try rig.write(oldEndpoint, to: "reject-address")
        await model.scan()
        XCTAssertTrue(model.wifiError)
        try rig.write(oldEndpoint, to: "address")
        await model.scan()
        XCTAssertTrue(model.devices.contains { $0.id == oldEndpoint && $0.ready })
        let selectedAfterAutoScan = model.selectedID
        await model.scan(manual: true)
        XCTAssertEqual(model.selectedID, oldEndpoint, "Manual scan should see the same device")
        XCTAssertEqual(selectedAfterAutoScan, oldEndpoint, "ADB already reported device online; manual refresh immediately succeeds.")
    }

    @MainActor
    func testUnknownIdentityMustNotTrustReassignedIPOnRelaunch() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        try rig.write("unknown", to: "serial")
        let model = try await linked(rig)
        XCTAssertNil(model.savedWireless?.serial)
        XCTAssertNil(model.savedWireless?.serviceID)
        try rig.write("OTHER", to: "serial")
        try FileManager.default.removeItem(at: rig.folder.appendingPathComponent("address"))
        let relaunched = rig.model()
        await relaunched.scan()
        XCTAssertNil(relaunched.selectedID, "IP alone allowed automatic selection of \(relaunched.savedWireless?.serial ?? "-") after relaunch.")
    }

    @MainActor
    func testManualRecheckFailureMustNotEraseVerifiedSerial() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let model = try await linked(rig)
        XCTAssertEqual(model.savedWireless?.serial, "USB-012")
        try rig.write("", to: "serial-read-error")
        let raw = try await rig.tools.runADB(["-s", oldEndpoint, "shell", "getprop", "ro.serialno"])
        XCTAssertNotEqual(raw.status, 0)
        await model.wirelessAction()
        XCTAssertTrue(model.wifiError)
        let afterReadFailure = model.savedWireless?.serial
        try FileManager.default.removeItem(at: rig.folder.appendingPathComponent("serial-read-error"))
        try rig.write("OTHER", to: "serial")
        let relaunch = rig.model()
        await relaunch.scan()
        XCTAssertEqual(afterReadFailure, "USB-012", model.wifiMessage)
        XCTAssertNil(relaunch.selectedID)
    }

    @MainActor
    func testPairingSuccessStaysVisibleWhileMDNSIsPending() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let model = rig.model()
        model.wifiMethod = .pairing
        model.host = ip
        model.pairPort = "44551"
        model.pairCode = "002350"
        try rig.write(guid, to: "pair-guid")
        await model.wirelessAction()
        XCTAssertEqual(model.savedWireless?.serviceID, guid + "._adb-tls-connect._tcp")
        XCTAssertTrue(model.logs.contains { $0.text.contains("配对成功") })
        XCTAssertFalse(model.wifiError, "ADB pairing succeeded; service not yet visible. \(model.wifiMessage)")
        await model.scan()
        XCTAssertTrue(model.wifiMessage.contains("配对成功"))
        try rig.write("\(guid) _adb-tls-connect._tcp. \(newEndpoint)", to: "mdns")
        await model.scan()
        XCTAssertEqual(model.selectedID, newEndpoint)
        XCTAssertFalse(model.wifiError)
    }

    @MainActor
    func testLiveAliasIsTriedAfterOldEndpointChangesOwner() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let model = try await linked(rig)
        XCTAssertEqual(model.savedWireless?.serial, "USB-012")
        let alias = guid + "._adb-tls-connect._tcp"
        try rig.write(alias, to: "online-alias")
        try rig.write("OTHER", to: "serial")
        let raw = try await rig.tools.runADB(["-s", alias, "shell", "getprop", "ro.serialno"])
        XCTAssertEqual(raw.text, "USB-012")
        let restored = rig.model()
        await restored.scan()
        XCTAssertTrue(restored.devices.contains { $0.id == alias && $0.ready })
        XCTAssertEqual(restored.selectedID, alias, "Both transports online. The saved serial matches the service only. \(restored.wifiMessage)")
    }

    @MainActor
    func testExplicitDisconnectDoesNotReSelectAliasWithoutVerification() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let model = try await linked(rig)
        let device = try XCTUnwrap(model.selected)
        await model.wirelessAction(disconnect: device)
        XCTAssertNil(model.savedWireless)
        XCTAssertNil(model.selectedID)
        let alias = guid + "._adb-tls-connect._tcp"
        try rig.write(alias, to: "address")
        await model.scan()
        XCTAssertNil(model.selectedID, "Device reappeared in ADB. After disconnect, the app reselected it without verifying its serial. \(model.wifiMessage)")
        let relaunched = rig.model()
        await relaunched.scan(manual: true)
        XCTAssertNil(relaunched.selectedID)
        XCTAssertTrue(relaunched.devices.contains { $0.id == alias })
        relaunched.select(alias)
        for _ in 0..<100 where relaunched.wifiBusy { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(relaunched.selectedID, alias)
        XCTAssertEqual(relaunched.savedWireless?.serial, "USB-012")
    }

    @MainActor
    func testAuthorizedServiceReturnsDuringLostPermission() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        _ = try await linked(rig)
        try FileManager.default.removeItem(at: rig.folder.appendingPathComponent("address"))
        try rig.write("", to: "deny-connect")
        let model = DeskModel(defaults: UserDefaults(suiteName: rig.suite)!, fixedTools: rig.tools, probe: { _ in .localNetworkDenied })
        await model.scan()
        XCTAssertEqual(model.networkRemedy, .openSettings)
        XCTAssertNil(model.selectedID)
        try FileManager.default.removeItem(at: rig.folder.appendingPathComponent("deny-connect"))
        try rig.write("\(guid) _adb-tls-connect._tcp. \(newEndpoint)", to: "mdns")
        await model.scan(manual: true)
        XCTAssertEqual(model.selectedID, newEndpoint, model.wifiMessage)
        XCTAssertNil(model.networkRemedy)
        XCTAssertFalse(try rig.trace().contains("kill-server"))
    }

    @MainActor
    func testLegacyAddressNeedsConfirmationEvenIfAnotherPhoneIsOnline() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: rig.suite))
        defaults.set(oldEndpoint, forKey: "selectedID")
        try rig.write("OTHER", to: "serial")
        try rig.write(oldEndpoint, to: "address")
        let model = rig.model()
        await model.scan()
        await model.scan(manual: true)
        XCTAssertNil(model.selectedID)
        XCTAssertTrue(model.needsWirelessConfirmation)
        XCTAssertEqual(model.host, ip)
        XCTAssertEqual(model.connectPort, "5555")
        XCTAssertFalse(try rig.trace().contains("connect "))
        XCTAssertFalse(try rig.trace().contains("getprop"))
        await model.wirelessAction()
        XCTAssertFalse(model.needsWirelessConfirmation)
        XCTAssertEqual(model.savedWireless?.serial, "OTHER")
    }

    @MainActor
    func testManualUnknownSerialDoesNotReplaceKnownIdentity() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let model = try await linked(rig)
        try rig.write("unknown", to: "serial")
        await model.wirelessAction()
        XCTAssertTrue(model.wifiError)
        XCTAssertEqual(model.savedWireless?.serial, "USB-012")
        XCTAssertEqual(rig.model().savedWireless?.serial, "USB-012")
    }

    @MainActor
    func testReassignedAddressBetweenScanAndStartCannotLaunchScrcpy() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let model = try await linked(rig)
        try rig.write("OTHER", to: "serial")
        model.startMirror()
        for _ in 0..<100 where model.wifiBusy { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(model.phase, .idle)
        XCTAssertNil(model.selectedID)
        XCTAssertEqual(model.savedWireless?.serial, "USB-012")
        XCTAssertTrue(model.wifiError)
        XCTAssertFalse(model.logs.contains { $0.text.contains("正在启动") })
    }

    @MainActor
    func testNewlyOnlineAdvertisedAddressIsVerifiedDuringBackoffWithoutConnecting() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let model = try await linked(rig)
        try FileManager.default.removeItem(at: rig.folder.appendingPathComponent("address"))
        try rig.write(oldEndpoint, to: "reject-address")
        await model.scan()
        XCTAssertTrue(model.wifiError)
        try rig.write("\(guid) _adb-tls-connect._tcp. \(newEndpoint)", to: "mdns")
        try rig.write(newEndpoint, to: "address")
        await model.scan()
        XCTAssertEqual(model.selectedID, newEndpoint)
        XCTAssertEqual(model.savedWireless?.endpoint, newEndpoint)
        XCTAssertFalse(try rig.trace().contains("connect " + newEndpoint))
    }

    @MainActor
    func testSecondLiveAdvertisementWinsOverStaleFirstAddress() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let model = try await linked(rig)
        let stale = "192.0.2.21:46001"
        try rig.write("""
        \(guid) _adb-tls-connect._tcp. \(stale)
        \(guid) _adb-tls-connect._tcp. \(newEndpoint)
        """, to: "mdns")
        try rig.write(stale, to: "reject-address")
        try rig.write(newEndpoint, to: "address")
        await model.scan(manual: true)
        XCTAssertEqual(model.selectedID, newEndpoint)
        XCTAssertEqual(model.savedWireless?.endpoint, newEndpoint)
        XCTAssertFalse(try rig.trace().contains("connect " + stale))
    }

    @MainActor
    func testPendingPairSurvivesRelaunchWithoutUsingPairingPort() async throws {
        let rig = try TestRig()
        defer { rig.clean() }
        let model = rig.model()
        model.wifiMethod = .pairing
        model.host = ip
        model.pairPort = "44551"
        model.pairCode = "002350"
        try rig.write(guid, to: "pair-guid")
        await model.wirelessAction()
        let restored = rig.model()
        await restored.scan()
        XCTAssertFalse(restored.wifiError)
        XCTAssertNil(restored.selectedID)
        XCTAssertFalse(try rig.trace().contains("connect " + ip + ":44551"))
        try rig.write("\(guid) _adb-tls-connect._tcp. \(newEndpoint)", to: "mdns")
        await restored.scan()
        XCTAssertEqual(restored.selectedID, newEndpoint)
    }
}
