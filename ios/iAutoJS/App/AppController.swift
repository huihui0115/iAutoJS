//
//  AppController.swift
//  iAutoJS 应用核心协调器（统一管理诊断探测、JS 引擎与本地 Web 服务）
//

import Combine
import Foundation
import UIKit

final class AppController: ObservableObject {
    @Published private(set) var provisioningInfo: [String: Any] = [:]
    @Published private(set) var lastReportJSON: String = ""
    @Published private(set) var wifiIP: String = "127.0.0.1"

    let jsRuntime = JSRuntime(driver: InactiveProbeDriver())
    private(set) var localServer: LocalServer!

    init() {
        self.localServer = LocalServer(controller: self, port: 8900)
        refreshDeviceState()
        localServer.start()
    }

    func refreshDeviceState() {
        let prov = SelfRunnerBridge.inspectEmbeddedProvisioning()
        let ip = SelfRunnerBridge.localWiFiIPAddress()
        DispatchQueue.main.async {
            self.provisioningInfo = prov
            self.wifiIP = ip
        }
        let gta = (prov["getTaskAllow"] as? Bool) ?? false
        let parsed = (prov["parsed"] as? Bool) ?? false
        LogStore.shared.info("应用启动完成 | PID=\(SelfRunnerBridge.currentProcessID()) | iOS=\(UIDevice.current.systemVersion) | 描述文件解析=\(parsed) | get-task-allow=\(gta)")
    }

    func buildStatusDictionary() -> [String: Any] {
        let mapper = CoordinateMapper.current()
        var model = ""
        var sysVer = ""
        let read = {
            model = UIDevice.current.model
            sysVer = UIDevice.current.systemVersion
        }
        if Thread.isMainThread { read() } else { DispatchQueue.main.sync(execute: read) }

        return [
            "appVersion": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0",
            "bundleId": Bundle.main.bundleIdentifier ?? "",
            "pid": Int(SelfRunnerBridge.currentProcessID()),
            "model": model,
            "systemVersion": sysVer,
            "widthPt": mapper.screenWidthPt,
            "heightPt": mapper.screenHeightPt,
            "scale": mapper.scale,
            "pixelWidth": mapper.pixelWidth,
            "pixelHeight": mapper.pixelHeight,
            "wifiIP": SelfRunnerBridge.localWiFiIPAddress(),
            "httpPort": Int(localServer.port),
            "driverName": jsRuntime.driver.name,
            "driverActive": jsRuntime.driver.isActive,
            "jsRunning": jsRuntime.isRunning,
            "provisioning": SelfRunnerBridge.inspectEmbeddedProvisioning()
        ]
    }

    @discardableResult
    func runDDIScan() -> [[String: Any]] {
        LogStore.shared.info("开始扫描开发者磁盘镜像 (DDI) 候选路径...")
        let items = SelfRunnerBridge.scanDeveloperDiskPaths()
        let foundCount = items.filter { ($0["exists"] as? Bool) == true }.count
        LogStore.shared.info("DDI 扫描完成：命中 \(foundCount) / \(items.count) 项")
        for item in items where (item["exists"] as? Bool) == true {
            let path = item["path"] as? String ?? ""
            let readable = (item["readable"] as? Bool) ?? false
            LogStore.shared.info("  [存在] \(path) (readable=\(readable))")
        }
        updateLastReport(["action": "ddi_scan", "items": items])
        return items
    }

    @discardableResult
    func runXCTestLoadProbe() -> [String: Any] {
        LogStore.shared.info("开始测试 Self-Runner dlopen(XCTest)...")
        let result = SelfRunnerBridge.probeSelfRunnerLoad(withSessionUUID: nil)
        let loaded = (result["loadedCount"] as? Int) ?? 0
        LogStore.shared.info("dlopen 探测完成：成功加载 \(loaded) 个框架")
        if let classes = result["classes"] as? [String: Bool] {
            let loadedClasses = classes.filter { $0.value }.map { $0.key }.sorted()
            LogStore.shared.info("已识别私有类 (\(loadedClasses.count)): \(loadedClasses.joined(separator: ", "))")
        }
        if let logs = result["loadLogs"] as? [[String: Any]] {
            for entry in logs where (entry["loaded"] as? Bool) == false {
                let path = entry["path"] as? String ?? ""
                let err = entry["error"] as? String ?? ""
                LogStore.shared.warn("  [未加载] \(path) -> \(err)")
            }
        }
        updateLastReport(["action": "xctest_probe", "result": result])
        return result
    }

    @discardableResult
    func runDaemonSessionProbe() -> [String: Any] {
        LogStore.shared.info("开始探测 XCTRunnerDaemonSession.sharedSession...")
        let result = SelfRunnerBridge.probeDaemonSessionHandshake()
        let ok = (result["ok"] as? Bool) ?? false
        let msg = (result["message"] as? String) ?? ""
        if ok {
            LogStore.shared.info("DaemonSession 探测成功: \(msg)")
        } else {
            LogStore.shared.warn("DaemonSession 探测未通过: \(msg)")
        }
        updateLastReport(["action": "daemon_session_probe", "result": result])
        return result
    }

    func runBuiltinJSSelfTest() {
        let code = """
        log("===== iAutoJS JavaScriptCore 自检 =====");
        log("型号:", device.model, "iOS:", device.systemVersion);
        log("分辨率(pt):", device.width + "x" + device.height, "物理(px):", device.pixelWidth + "x" + device.pixelHeight);
        log("PID:", device.pid, "驱动已激活:", device.driverActive);
        const found = node().type("Button").textContains("确定").visible(true).findOne(150);
        log("链式选择器 findOne 测试:", found ? found.text : "空（未激活属正常）");
        sleep(120);
        log("sleep(120) 完成，isStopped =", isStopped());
        log("===== 自检通过 =====");
        """
        jsRuntime.run(code: code, name: "selftest.js")
    }

    func exportFullDiagnosticJSON() -> String {
        let payload: [String: Any] = [
            "status": buildStatusDictionary(),
            "lastReport": lastReportJSON,
            "logs": LogStore.shared.exportPlainText()
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted]),
           let text = String(data: data, encoding: .utf8) {
            return text
        }
        return LogStore.shared.exportPlainText()
    }

    private func updateLastReport(_ obj: [String: Any]) {
        if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted]),
           let text = String(data: data, encoding: .utf8) {
            DispatchQueue.main.async {
                self.lastReportJSON = text
            }
        }
    }
}
