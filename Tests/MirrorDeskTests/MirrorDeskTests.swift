import CryptoKit
import Foundation
import XCTest
@testable import MirrorDesk

final class MirrorDeskTests: XCTestCase {
    let phone = AndroidDevice(id: "USB-012", state: "device", model: "测试手机", kind: .usb)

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
        XCTAssertThrowsError(try CommandOutput(status: 0, text: "failed to connect to 192.168.0.2:5555").connected())
        XCTAssertThrowsError(try CommandOutput(status: 0, text: "cannot connect to 192.168.0.2:5555: Connection refused").connected())
        XCTAssertNoThrow(try CommandOutput(status: 0, text: "already connected to 192.168.0.2:5555").connected())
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
        let model = rig.model()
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
}

private struct TestRig {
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
        tools = Toolchain(adb: adb, scrcpy: scrcpy)
    }
    @MainActor func model() -> DeskModel { DeskModel(defaults: UserDefaults(suiteName: suite)!, fixedTools: tools) }
    func clean() {
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }
    func trace() throws -> String { try String(contentsOf: folder.appendingPathComponent("trace")) }

    static let adbScript = #"""
    #!/bin/sh
    cd "$(dirname "$0")" || exit 1
    echo "$*" >> trace
    case "$1" in
      version) echo "Android Debug Bridge version 1.0.41"; echo "Version 37.0.1" ;;
      devices)
        echo "List of devices attached"
        if [ -f unauthorized ]; then echo "USB-012 unauthorized transport_id:2"; exit 0; fi
        echo "USB-012 device usb:12 model:Test_Device transport_id:2"
        if [ -f address ]; then echo "$(cat address) device model:Test_Device transport_id:3"; fi ;;
      pair)
        read -r code
        if [ "$code" = "002350" ]; then echo "Successfully paired to $2"; else echo "Failed to pair"; fi ;;
      connect)
        if [ "$2" = "192.168.8.20:123" ]; then echo "failed to connect to $2"; exit 0; fi
        echo "$2" > address
        echo "connected to $2" ;;
      disconnect)
        if [ "$(cat address)" != "$2" ]; then exit 1; fi
        rm address
        echo "disconnected $2" ;;
      -s)
        case "$3" in
          shell)
            case "$4" in
              ip) echo "3: wlan0 inet 192.168.8.20/24 scope global wlan0" ;;
              getprop)
                if [ "$5" = "ro.product.model" ]; then echo "Test Device"; else echo "14"; fi ;;
            esac ;;
          get-state) echo device ;;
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
            *) echo "ERROR: Server connection failed"; exit 1 ;;
        esac
    fi
    for arg do
        case "$arg" in --record=*) file=${arg#--record=} ;; esac
    done
    finish() {
        if [ -n "$file" ]; then
            echo fixture > "$file"
            echo "INFO: Recording complete to mp4 file: $file"
        fi
        exit 0
    }
    trap finish INT TERM
    printf '\033[22;2t\033]0;scrcpy\007INFO: Texture: 1080x2400\n'
    while true; do sleep 0.1; done
    """#
}
