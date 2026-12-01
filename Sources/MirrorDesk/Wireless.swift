import Foundation

extension Toolchain {
    func connect(to endpoint: String) async throws {
        try await runADB(["connect", endpoint], timeout: 12).connected()
        let state = try await runADB(["-s", endpoint, "get-state"]).checked("确认设备状态")
        guard state.components(separatedBy: .newlines).contains("device") else {
            throw DeskError("手机尚未授权。请解锁手机，确认调试授权后重试。")
        }
    }

    func pair(at endpoint: String, code: String) async throws {
        try WirelessAddress.validate(code: code)
        let reply = try await runADB(["pair", endpoint], input: code, timeout: 25).checked("配对")
        guard reply.lowercased().contains("successfully paired to ") else {
            throw DeskError("配对未成功。请使用手机配对弹窗中的端口和当前 6 位配对码。")
        }
    }

    func switchToWiFi(_ device: AndroidDevice, port: String,
                      progress: @escaping @MainActor (String) -> Void) async throws -> String {
        guard device.ready, device.kind == .usb else { throw DeskError("请先选择一台已授权的 USB 设备。") }
        let number = try WirelessAddress.port(port)
        await progress("正在读取手机的 Wi-Fi 地址…")
        let addresses = try await runADB(["-s", device.id, "shell", "ip", "-o", "-4", "addr", "show"]).checked("读取手机网络地址")
        guard let ip = WirelessAddress.phoneWiFiIP(addresses) else {
            throw DeskError("未读到手机的 Wi-Fi 地址。请让手机和 Mac 加入同一个 Wi-Fi，然后重试。")
        }
        let endpoint = try WirelessAddress.endpoint(host: ip, port: String(number))
        await progress("正在为所选手机启用无线端口 \(number)…")
        _ = try await runADB(["-s", device.id, "tcpip", String(number)]).checked("启用无线端口")
        await progress("正在连接 " + endpoint + "…")
        var last = ""
        for delay in [550, 900, 1500, 2200] {
            try await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000)
            do { try await connect(to: endpoint); return endpoint }
            catch { last = error.localizedDescription }
        }
        throw DeskError("手机已切换到 TCP/IP 模式。请在「IP 直连」中重试 \(endpoint)。\n" + last)
    }
}
