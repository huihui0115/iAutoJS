//
//  AppController.swift
//  iAutoJS v0.4.0 应用核心协调器（统一管理驱动、隔离式 JS 运行时、四重保活、内存自愈、免电脑自激活、本地 Web Studio 与自建云控底座）
//

import Combine
import Foundation
import UIKit

final class AppController: ObservableObject {
    @Published private(set) var provisioningInfo: [String: Any] = [:]
    @Published private(set) var lastReportJSON: String = ""
    @Published private(set) var wifiIP: String = "127.0.0.1"
    @Published private(set) var driverName: String = "InactiveProbeDriver (未激活)"
    @Published var autoKeepAliveWhenRunning: Bool = true
    @Published var loopIntervalSeconds: Int = 0
    @Published private(set) var isLoopingEnabled: Bool = false

    let jsRuntime = JSRuntime(driver: InactiveProbeDriver())
    let scriptStore = ScriptStore()
    let keepAliveManager = KeepAlivePiPManager()
    let pairingController = SelfPairingController()
    let cloudAgent = CloudAgent()
    let healthMonitor = MemoryAndDeviceMonitor.shared
    private(set) var localServer: LocalServer!

    private var loopTimer: DispatchSourceTimer?
    private var cancellables = Set<AnyCancellable>()

    init() {
        // 确保主线程设备指标缓存在第一时间初始化
        _ = DeviceMetricsCache.shared
        _ = MemoryAndDeviceMonitor.shared

        self.localServer = LocalServer(controller: self, port: 8900)
        self.jsRuntime.scriptStore = self.scriptStore
        self.jsRuntime.keepAliveManager = self.keepAliveManager
        self.jsRuntime.cloudAgent = self.cloudAgent
        self.pairingController.attach(appController: self)
        self.cloudAgent.attach(appController: self)

        // 绑定 JSRuntime 与画中画悬浮窗状态联动
        self.jsRuntime.onPiPStatusUpdate = { [weak self] banner in
            self?.keepAliveManager.updateStatusBanner(banner)
        }
        self.keepAliveManager.isScriptRunningProvider = { [weak self] in
            self?.jsRuntime.isRunning ?? false
        }
        self.keepAliveManager.onStopScriptRequested = { [weak self] in
            self?.stopAllExecution()
        }

        // 转发子模块状态变更以驱动顶层视图刷新
        jsRuntime.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)

        cloudAgent.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)

        refreshDeviceState()
        localServer.start()
    }

    deinit {
        loopTimer?.cancel()
    }

    func refreshDeviceState() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            let prov = SelfRunnerBridge.inspectEmbeddedProvisioning()
            let ip = SelfRunnerBridge.localWiFiIPAddress()
            self.pairingController.refreshPairingFileStatus()
            let snap = DeviceMetricsCache.shared.snapshot
            let drvName = self.jsRuntime.driver.name

            DispatchQueue.main.async {
                DeviceMetricsCache.shared.refreshOnMainThread()
                self.provisioningInfo = prov
                self.wifiIP = ip
                self.driverName = drvName
            }
            let gta = (prov["getTaskAllow"] as? Bool) ?? false
            let parsed = (prov["parsed"] as? Bool) ?? false
            LogStore.shared.info("状态已刷新 | PID=\(SelfRunnerBridge.currentProcessID()) | \(snap.hardwareMachine) iOS \(snap.systemVersion) | RAM=\(Int(snap.totalRAMMB))MB | IP=\(ip) | get-task-allow=\(parsed ? String(gta) : "未解析")")
        }
    }

    /// 任意线程 100% 零 DispatchQueue.main.sync 阻塞生成完整状态快照
    func buildStatusDictionary() -> [String: Any] {
        let snap = DeviceMetricsCache.shared.snapshot
        let mapper = CoordinateMapper(screenWidthPt: snap.widthPt, screenHeightPt: snap.heightPt, scale: snap.scale)
        let drv = jsRuntime.driver

        return [
            "appVersion": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.4.0",
            "bundleId": Bundle.main.bundleIdentifier ?? "",
            "pid": Int(SelfRunnerBridge.currentProcessID()),
            "model": snap.model,
            "machine": snap.hardwareMachine,
            "systemVersion": snap.systemVersion,
            "totalRAMMB": snap.totalRAMMB,
            "isLowMemoryDevice": snap.isLowMemoryDevice,
            "widthPt": mapper.screenWidthPt,
            "heightPt": mapper.screenHeightPt,
            "scale": mapper.scale,
            "pixelWidth": mapper.pixelWidth,
            "pixelHeight": mapper.pixelHeight,
            "wifiIP": SelfRunnerBridge.localWiFiIPAddress(),
            "httpPort": Int(localServer.port),
            "driverName": drv.name,
            "driverActive": drv.isActive,
            "jsRunning": jsRuntime.isRunning,
            "activeScriptName": jsRuntime.activeScriptName,
            "keepAliveActive": keepAliveManager.isBackgroundAudioActive,
            "locationKeepAliveActive": keepAliveManager.isLocationKeepAliveActive,
            "pipActive": keepAliveManager.isPiPActive,
            "pipStatus": keepAliveManager.statusBanner,
            "foregroundApp": SelfRunnerBridge.foregroundApplicationSummary(),
            "health": MemoryAndDeviceMonitor.shared.healthDictionary(),
            "cloud": cloudAgent.statusDictionary(),
            "pairing": pairingController.statusDictionary(),
            "provisioning": SelfRunnerBridge.inspectEmbeddedProvisioning()
        ]
    }

    // MARK: - 脚本运行与定时循环调度

    @discardableResult
    func runScript(code: String, name: String, completion: ((Bool, String?) -> Void)? = nil) -> Bool {
        if autoKeepAliveWhenRunning && !keepAliveManager.isBackgroundAudioActive {
            keepAliveManager.setBackgroundAudioEnabled(true)
        }
        return jsRuntime.run(code: code, name: name, completion: completion)
    }

    func startLoopingSelectedScript(intervalSeconds: Int) {
        stopLoopTimerOnly()
        let sec = max(5, intervalSeconds)
        DispatchQueue.main.async {
            self.loopIntervalSeconds = sec
            self.isLoopingEnabled = true
        }
        if !keepAliveManager.isBackgroundAudioActive {
            keepAliveManager.setBackgroundAudioEnabled(true)
        }
        LogStore.shared.info("已开启定时循环任务：每 \(sec) 秒自动检查并运行当前选中脚本")

        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 0.2, repeating: .seconds(sec))
        timer.setEventHandler { [weak self] in
            guard let self = self, !self.jsRuntime.isRunning else { return }
            if let script = self.scriptStore.selectedScript {
                _ = self.runScript(code: script.code, name: script.name)
            }
        }
        timer.resume()
        loopTimer = timer
    }

    private func stopLoopTimerOnly() {
        loopTimer?.cancel()
        loopTimer = nil
        DispatchQueue.main.async { self.isLoopingEnabled = false }
    }

    func stopAllExecution() {
        stopLoopTimerOnly()
        cloudAgent.resumeHumanIntervention(approved: false)
        jsRuntime.stop()
    }

    // MARK: - 引擎激活与底层探针

    @discardableResult
    func runDDIScan() -> [[String: Any]] {
        LogStore.shared.info("开始扫描开发者磁盘镜像 (DDI) 与 usr/lib 路径...")
        let items = SelfRunnerBridge.scanDeveloperDiskPaths()
        let foundCount = items.filter { ($0["exists"] as? Bool) == true }.count
        LogStore.shared.info("DDI 扫描完成：命中 \(foundCount) / \(items.count) 项")
        updateLastReport(["action": "ddi_scan", "items": items])
        return items
    }

    @discardableResult
    func runXCTestLoadProbe(sessionUUID: String? = nil) -> [String: Any] {
        LogStore.shared.info("正在进程内加载 XCTest & XCUIAutomation | uuid=\(sessionUUID ?? "自动生成")")
        let result = SelfRunnerBridge.probeSelfRunnerLoad(sessionUUID: sessionUUID)
        let loaded = (result["loadedCount"] as? Int) ?? 0
        LogStore.shared.info("dlopen 完成：成功加载 \(loaded) 个开发者框架")
        if let classes = result["classes"] as? [String: Bool] {
            let loadedClasses = classes.filter { $0.value }.map { $0.key }.sorted()
            LogStore.shared.info("就绪核心类 (\(loadedClasses.count)): \(loadedClasses.joined(separator: ", "))")
            if classes["XCAXClient_iOS"] == true || classes["XCTRunnerDaemonSession"] == true {
                let newDrv = SelfRunnerDriver()
                jsRuntime.driver = newDrv
                DispatchQueue.main.async { self.driverName = newDrv.name }
                keepAliveManager.updateStatusBanner("驱动已激活")
                LogStore.shared.info("已切换自动化驱动至: \(newDrv.name)")
            }
        }
        updateLastReport(["action": "xctest_probe", "result": result])
        return result
    }

    @discardableResult
    func runDaemonSessionProbe() -> [String: Any] {
        LogStore.shared.info("正在执行 XCTRunnerDaemonSession 握手...")
        let result = SelfRunnerBridge.probeDaemonSessionHandshake()
        let ok = (result["ok"] as? Bool) ?? false
        let msg = (result["message"] as? String) ?? ""
        if ok {
            LogStore.shared.info("DaemonSession 握手就绪: \(msg)")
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
            LogStore.shared.info("系统自动化模式已就绪！")
        } else {
            LogStore.shared.warn("enableAutomation 返回 false: \(err)")
        }
        updateLastReport(["action": "enable_automation", "result": result])
        return result
    }

    @discardableResult
    func runDumpForegroundNodes(maxDepth: Int = 28, maxNodes: Int = 600, includeSpringBoard: Bool = true) -> [String: Any] {
        let opts = NodeSnapshotCache.shared.currentTreeOptions()
        let result = SelfRunnerBridge.dumpForegroundNodes(
            maxDepth: maxDepth,
            maxNodes: maxNodes,
            maxChildren: opts.maxChildren,
            includeSpringBoard: includeSpringBoard
        )
        let ok = (result["ok"] as? Bool) ?? false
        let count = (result["nodeCount"] as? Int) ?? 0
        let cost = (result["costMs"] as? Int) ?? 0
        if ok {
            LogStore.shared.info("原生节点树快照：\(count) 个节点，耗时 \(cost) ms")
        } else {
            let msg = (result["message"] as? String) ?? ((result["errors"] as? [String])?.joined(separator: "; ") ?? "空节点")
            LogStore.shared.warn("节点树抓取失败 (\(cost) ms): \(msg)")
        }
        return result
    }

    @discardableResult
    func runSynthesizeTap(x: Double, y: Double, durationMs: Int = 40) -> [String: Any] {
        NodeSnapshotCache.shared.invalidate(forceEvenIfLocked: true)
        VisionEngine.invalidateLiveCachesOnAction()
        return SelfRunnerBridge.synthesizeTap(x: x, y: y, durationMs: durationMs)
    }

    @discardableResult
    func runSynthesizeSwipe(x1: Double, y1: Double, x2: Double, y2: Double, durationMs: Int = 320) -> [String: Any] {
        NodeSnapshotCache.shared.invalidate(forceEvenIfLocked: true)
        VisionEngine.invalidateLiveCachesOnAction()
        return SelfRunnerBridge.synthesizeSwipe(x1: x1, y1: y1, x2: x2, y2: y2, durationMs: durationMs)
    }

    func runQuickOCRPreview() {
        DispatchQueue.global(qos: .userInitiated).async {
            let t0 = Date()
            let items = VisionEngine.recognizeText(regionPt: nil)
            let cost = Int(Date().timeIntervalSince(t0) * 1000)
            LogStore.shared.info("Vision 全屏 OCR 完成：共识别 \(items.count) 条文本，耗时 \(cost) ms")
            for item in items.prefix(10) {
                LogStore.shared.info("  [OCR] \"\(item.text)\" (\(Int(item.confidence * 100))%) @ (\(Int(item.bounds.centerX)), \(Int(item.bounds.centerY)))")
            }
            self.updateLastReport([
                "action": "vision_ocr",
                "costMs": cost,
                "count": items.count,
                "items": items.map { $0.toDictionary() }
            ])
        }
    }

    func runBuiltinJSSelfTest() {
        if let first = scriptStore.scripts.first {
            _ = runScript(code: first.code, name: first.name)
        }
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
