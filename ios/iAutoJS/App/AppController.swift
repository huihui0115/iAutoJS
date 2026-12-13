//
//  AppController.swift
//  iAutoJS 应用核心协调器（统一管理诊断探测、Self-Runner 驱动、JS 引擎与本地 Web 服务）
//

import Combine
import Foundation
import UIKit

final class AppController: ObservableObject {
    @Published private(set) var provisioningInfo: [String: Any] = [:]
    @Published private(set) var lastReportJSON: String = ""
    @Published private(set) var wifiIP: String = "127.0.0.1"
    @Published private(set) var driverName: String = "InactiveProbeDriver (未激活)"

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
            self.driverName = self.jsRuntime.driver.name
        }
        let gta = (prov["getTaskAllow"] as? Bool) ?? false
        let parsed = (prov["parsed"] as? Bool) ?? false
        LogStore.shared.info("应用状态已刷新 | PID=\(SelfRunnerBridge.currentProcessID()) | iOS=\(UIDevice.current.systemVersion) | get-task-allow=\(parsed ? String(gta) : "未解析")")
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
            "appVersion": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.1",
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
        LogStore.shared.info("开始扫描开发者磁盘镜像 (DDI) 与 usr/lib 路径...")
        let items = SelfRunnerBridge.scanDeveloperDiskPaths()
        let foundCount = items.filter { ($0["exists"] as? Bool) == true }.count
        LogStore.shared.info("DDI 扫描完成：命中 \(foundCount) / \(items.count) 项")
        for item in items where (item["exists"] as? Bool) == true {
            let path = item["path"] as? String ?? ""
            LogStore.shared.info("  [存在] \(path)")
        }
        updateLastReport(["action": "ddi_scan", "items": items])
        return items
    }

    @discardableResult
    func runXCTestLoadProbe(sessionUUID: String? = nil) -> [String: Any] {
        LogStore.shared.info("开始测试 Self-Runner dlopen(XCTest) | uuid=\(sessionUUID ?? "自动生成")")
        let result = SelfRunnerBridge.probeSelfRunnerLoad(sessionUUID: sessionUUID)
        let loaded = (result["loadedCount"] as? Int) ?? 0
        LogStore.shared.info("dlopen 完成：成功加载 \(loaded) 个库/框架")
        if let classes = result["classes"] as? [String: Bool] {
            let loadedClasses = classes.filter { $0.value }.map { $0.key }.sorted()
            LogStore.shared.info("命中核心私有类 (\(loadedClasses.count)): \(loadedClasses.joined(separator: ", "))")
            // 一旦核心节点与触控类已加载，切换 JS 引擎至 SelfRunnerDriver
            if classes["XCAXClient_iOS"] == true || classes["XCTRunnerDaemonSession"] == true {
                jsRuntime.driver = SelfRunnerDriver()
                DispatchQueue.main.async { self.driverName = self.jsRuntime.driver.name }
                LogStore.shared.info("已切换驱动至: \(jsRuntime.driver.name)")
            }
        }
        if let logs = result["loadLogs"] as? [[String: Any]] {
            for entry in logs where (entry["loaded"] as? Bool) == false {
                let path = entry["path"] as? String ?? ""
                let err = entry["error"] as? String ?? ""
                LogStore.shared.warn("  [未加载] \(path) -> \(err.prefix(160))")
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

    @discardableResult
    func runEnableAutomationMode() -> [String: Any] {
        LogStore.shared.info("请求开启系统自动化模式 (enableAutomationModeWithError:)...")
        let result = SelfRunnerBridge.enableAutomationMode()
        let ok = (result["ok"] as? Bool) ?? false
        let err = (result["error"] as? String) ?? (result["message"] as? String) ?? ""
        if ok {
            LogStore.shared.info("自动化模式开启成功！")
        } else {
            LogStore.shared.warn("自动化模式开启返回 false: \(err)")
        }
        updateLastReport(["action": "enable_automation", "result": result])
        return result
    }

    @discardableResult
    func runDumpForegroundNodes(maxDepth: Int = 24, maxNodes: Int = 300, includeSpringBoard: Bool = true) -> [String: Any] {
        LogStore.shared.info("正在通过 XCAXClient_iOS 拉取前台原生节点树...")
        let result = SelfRunnerBridge.dumpForegroundNodes(
            maxDepth: maxDepth,
            maxNodes: maxNodes,
            includeSpringBoard: includeSpringBoard
        )
        let ok = (result["ok"] as? Bool) ?? false
        let count = (result["nodeCount"] as? Int) ?? 0
        let cost = (result["costMs"] as? Int) ?? 0
        if ok {
            LogStore.shared.info("原生节点树抓取成功：共 \(count) 个节点，耗时 \(cost) ms")
        } else {
            let msg = (result["message"] as? String) ?? ((result["errors"] as? [String])?.joined(separator: "; ") ?? "空节点")
            LogStore.shared.warn("原生节点树抓取未命中 (\(cost) ms): \(msg)")
        }
        updateLastReport(["action": "dump_nodes", "nodeCount": count, "costMs": cost])
        return result
    }

    @discardableResult
    func runSynthesizeTap(x: Double, y: Double, durationMs: Int = 40) -> [String: Any] {
        LogStore.shared.info("合成物理点击 (\(Int(x)), \(Int(y))) duration=\(durationMs)ms")
        let result = SelfRunnerBridge.synthesizeTap(x: x, y: y, durationMs: durationMs)
        let ok = (result["ok"] as? Bool) ?? false
        if ok {
            LogStore.shared.info("物理点击合成成功！")
        } else {
            let err = (result["error"] as? String) ?? (result["message"] as? String) ?? ""
            LogStore.shared.warn("物理点击合成失败: \(err)")
        }
        return result
    }

    func runBuiltinJSSelfTest() {
        let code = """
        log("===== iAutoJS JavaScriptCore 自检 =====");
        log("型号:", device.model, "iOS:", device.systemVersion);
        log("分辨率(pt):", device.width + "x" + device.height, "物理(px):", device.pixelWidth + "x" + device.pixelHeight);
        log("PID:", device.pid, "驱动已激活:", device.driverActive);
        const all = node().includeOffscreen().maxDepth(12).findAll();
        log("当前原生节点数:", all.length);
        if (all.length > 0) {
          log("首个节点:", all[0].type, all[0].text, JSON.stringify(all[0].bounds));
        }
        log("===== 自检完成 =====");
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
