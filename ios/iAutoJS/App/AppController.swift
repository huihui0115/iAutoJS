//
//  AppController.swift
//  iAutoJS v0.7.0 应用核心协调器
//  （冷启动全自动无感自激活、URL Scheme 快捷指令唤醒、双击音量键急停、每日多时段定时调度、加密脚本包运行、跨 App Toast、四重保活与云控底座）
//

import Combine
import Foundation
import UIKit
import UserNotifications

final class AppController: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    @Published private(set) var provisioningInfo: [String: Any] = [:]
    @Published private(set) var lastReportJSON: String = ""
    @Published private(set) var wifiIP: String = "127.0.0.1"
    @Published private(set) var driverName: String = "InactiveProbeDriver (未激活)"
    @Published var autoKeepAliveWhenRunning: Bool = true
    @Published var loopIntervalSeconds: Int = 0
    @Published private(set) var isLoopingEnabled: Bool = false
    @Published var dailyScheduleTimesText: String = UserDefaults.standard.string(forKey: "iauto.daily.schedule.times") ?? "09:00, 14:30, 21:00" {
        didSet {
            UserDefaults.standard.set(dailyScheduleTimesText, forKey: "iauto.daily.schedule.times")
        }
    }
    @Published private(set) var isDailyScheduleEnabled: Bool = false
    @Published var inAppToastText: String? = nil

    let jsRuntime = JSRuntime(driver: InactiveProbeDriver())
    let scriptStore = ScriptStore()
    let packageStore = PackageStore()
    let keepAliveManager = KeepAlivePiPManager()
    let pairingController = SelfPairingController()
    let cloudAgent = CloudAgent()
    let healthMonitor = MemoryAndDeviceMonitor.shared
    private(set) var localServer: LocalServer!

    private var loopTimer: DispatchSourceTimer?
    private var dailyScheduleTimer: DispatchSourceTimer?
    private var lastTriggeredScheduleSlot: String = ""
    private var lastAutoReactivateUptime: TimeInterval = 0
    private let stateLock = NSLock()
    private let debugDirLock = NSLock()
    private var pendingReadyRunToken: UUID?
    private var lastDebugProjectCode: String = ""
    private var toastDismissWorkItem: DispatchWorkItem?
    private var notificationAuthRequested = false
    private var cancellables = Set<AnyCancellable>()

    override init() {
        super.init()
        // 确保主线程设备指标缓存在第一时间初始化
        _ = DeviceMetricsCache.shared
        _ = MemoryAndDeviceMonitor.shared

        UNUserNotificationCenter.current().delegate = self

        self.localServer = LocalServer(controller: self, port: 8900)
        self.jsRuntime.scriptStore = self.scriptStore
        self.jsRuntime.packageStore = self.packageStore
        self.jsRuntime.keepAliveManager = self.keepAliveManager
        self.jsRuntime.cloudAgent = self.cloudAgent
        self.pairingController.attach(appController: self)
        self.cloudAgent.attach(appController: self)

        // 绑定 JSRuntime 画中画状态与手机弹窗 Toast 回调
        self.jsRuntime.onPiPStatusUpdate = { [weak self] banner in
            self?.keepAliveManager.updateStatusBanner(banner)
        }
        self.jsRuntime.onToastRequest = { [weak self] msg, banner, durationMs in
            self?.showToast(message: msg, banner: banner, durationMs: durationMs)
        }
        self.keepAliveManager.isScriptRunningProvider = { [weak self] in
            self?.jsRuntime.isRunning ?? false
        }
        self.keepAliveManager.onStopScriptRequested = { [weak self] in
            self?.stopAllExecution()
        }
        self.keepAliveManager.onVolumeEmergencyStopRequested = { [weak self] in
            self?.stopAllExecution()
            self?.showToast(message: "⛔ 已通过双击音量键紧急停止脚本", banner: true, durationMs: 3200)
        }

        // 转发子模块状态变更以驱动顶层视图刷新
        jsRuntime.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)

        packageStore.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)

        cloudAgent.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)

        pairingController.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)

        keepAliveManager.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)

        healthMonitor.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)

        refreshDeviceState()
        localServer.start()

        // 杀后台重进 App 全自动无感自激活：冷启动 0.8s 首次触发 + 用户点完首次『允许本地网络』系统弹窗切回前台时立即自动触发 + 6s 温和兜底复查
        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.attemptAutoSelfActivationOnLaunch()
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            self?.attemptAutoSelfActivationOnLaunch()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 6.0) { [weak self] in
            self?.attemptAutoSelfActivationOnLaunch()
        }

        if UserDefaults.standard.bool(forKey: "iauto.daily.schedule.enabled") {
            setDailyScheduleEnabled(true)
        }
    }

    deinit {
        loopTimer?.cancel()
        dailyScheduleTimer?.cancel()
    }

    /// 冷启动检测到本机已有配对凭证时，自动静默执行本机自激活，无需用户再次点激活按钮
    func attemptAutoSelfActivationOnLaunch() {
        pairingController.refreshPairingFileStatus()
        guard !jsRuntime.driver.isActive, pairingController.hasAnyPairingCredential else { return }
        LogStore.shared.info("检测到本机已存激活配对凭证，正在后台静默自动激活原生节点驱动...")
        pairingController.startOnDeviceSelfActivation(silentAuto: true)
    }

    // MARK: - 手机弹窗 Toast（应用内底部安卓风气泡 + 跨 App 顶部原生胶囊横幅通知）

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        if notification.request.identifier == "iauto.live.toast" {
            // 在 iAutoJS 自己的前台界面已展示底部安卓风悬浮胶囊，不重复叠顶部通知
            completionHandler([])
        } else {
            completionHandler([.banner, .list, .sound])
        }
    }

    func showToast(message: String, banner: Bool = true, durationMs: Int = 2500) {
        let sec = max(1.0, Double(durationMs) / 1000.0)
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.toastDismissWorkItem?.cancel()
            self.inAppToastText = message

            let work = DispatchWorkItem { [weak self] in
                self?.inAppToastText = nil
            }
            self.toastDismissWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + sec, execute: work)

            let isBackground = (UIApplication.shared.applicationState != .active)
            if banner && isBackground {
                self.deliverTopBannerToast(message: message, clearAfterSec: max(2.2, sec))
            } else if banner && !self.notificationAuthRequested {
                // 首次在前台调用 toast 时预申请一次横幅通知权限，确保切入 TikTok 后台后可弹出顶部胶囊
                self.notificationAuthRequested = true
                UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
            }
        }
    }

    private func deliverTopBannerToast(message: String, clearAfterSec: Double) {
        let center = UNUserNotificationCenter.current()
        if !notificationAuthRequested {
            notificationAuthRequested = true
            center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
        let content = UNMutableNotificationContent()
        content.title = "iAutoJS"
        content.body = message
        let req = UNNotificationRequest(identifier: "iauto.live.toast", content: content, trigger: nil)
        center.add(req, withCompletionHandler: nil)

        // 自动清理通知中心记录，绝不在下拉通知栏堆积历史气泡
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + clearAfterSec + 0.8) {
            center.removeDeliveredNotifications(withIdentifiers: ["iauto.live.toast"])
        }
    }

    // MARK: - 设备状态与全量快照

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
            LogStore.shared.info("状态已刷新 | PID=\(SelfRunnerBridge.currentProcessID()) | \(snap.humanModelName) (\(snap.hardwareMachine)) iOS \(snap.systemVersion) | RAM=\(Int(snap.totalRAMMB))MB | IP=\(ip) | get-task-allow=\(parsed ? String(gta) : "未解析")")
        }
    }

    /// 任意线程 100% 零 DispatchQueue.main.sync 阻塞生成完整状态快照
    func buildStatusDictionary() -> [String: Any] {
        let snap = DeviceMetricsCache.shared.snapshot
        let mapper = CoordinateMapper.current()
        let drv = jsRuntime.driver
        let vpnInfo = SelfRunnerBridge.detectVPNStatus()
        let fgInfo = SelfRunnerBridge.foregroundApplicationInfo()
        let fgBundleId = (fgInfo["bundleId"] as? String) ?? ""

        return [
            "appVersion": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.7.0",
            "buildNumber": Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "21",
            "bundleId": Bundle.main.bundleIdentifier ?? "",
            "pid": Int(SelfRunnerBridge.currentProcessID()),
            "model": snap.model,
            "modelName": snap.humanModelName,
            "machine": snap.hardwareMachine,
            "hasHomeButton": snap.hasPhysicalHomeButton,
            "systemVersion": snap.systemVersion,
            "totalRAMMB": snap.totalRAMMB,
            "freeDiskMB": SelfRunnerBridge.freeDiskSpaceMB(),
            "isLowMemoryDevice": snap.isLowMemoryDevice,
            "widthPt": mapper.screenWidthPt,
            "heightPt": mapper.screenHeightPt,
            "scale": mapper.scale,
            "pixelWidth": mapper.pixelWidth,
            "pixelHeight": mapper.pixelHeight,
            "wifiIP": SelfRunnerBridge.localWiFiIPAddress(),
            "httpPort": Int(localServer.port),
            "vpn": vpnInfo,
            "driverName": drv.name,
            "driverActive": drv.isActive,
            "jsRunning": jsRuntime.isRunning,
            "activeScriptName": jsRuntime.activeScriptName,
            "installedPackages": packageStore.packagesSnapshot().map { $0.toDictionary() },
            "packageServerURL": packageStore.packageServerBaseURL,
            "keepAliveActive": keepAliveManager.isBackgroundAudioActive,
            "locationKeepAliveActive": keepAliveManager.isLocationKeepAliveActive,
            "volumeEmergencyStopEnabled": keepAliveManager.volumeEmergencyStopEnabled,
            "dailyScheduleEnabled": isDailyScheduleEnabled,
            "dailyScheduleTimes": Self.parseNormalizedScheduleTimes(dailyScheduleTimesText),
            "pipActive": keepAliveManager.isPiPActive,
            "pipStatus": keepAliveManager.statusBanner,
            "foregroundApp": fgBundleId,
            "foregroundAppInfo": fgInfo,
            "health": MemoryAndDeviceMonitor.shared.healthDictionary(),
            "cloud": cloudAgent.statusDictionary(),
            "pairing": pairingController.statusDictionary(),
            "provisioning": SelfRunnerBridge.inspectEmbeddedProvisioning()
        ]
    }

    // MARK: - 单脚本、已安装加密脚本包、局域网开发工程直发运行与定时调度

    @discardableResult
    func runScript(
        code: String,
        name: String,
        packageContext: JSExecutionPackageContext? = nil,
        completion: ((Bool, String?) -> Void)? = nil
    ) -> Bool {
        if autoKeepAliveWhenRunning && !keepAliveManager.isBackgroundAudioActive {
            keepAliveManager.setBackgroundAudioEnabled(true)
        }
        if keepAliveManager.autoStartPiPOnBackground {
            keepAliveManager.armAndTryAutoStartPiP(tryImmediateStart: false)
        }
        return jsRuntime.run(code: code, name: name, packageContext: packageContext, completion: completion)
    }

    /// 运行手机上已安装（按编号下载）的加密脚本包
    @discardableResult
    func runInstalledPackage(
        code: String,
        overrideUIConfig: [String: Any]? = nil,
        completion: ((Bool, String?) -> Void)? = nil
    ) -> (Bool, String?) {
        switch packageStore.prepareExecutionContext(forCode: code, overrideUIConfig: overrideUIConfig) {
        case .success(let prepared):
            DispatchQueue.main.async {
                self.packageStore.selectedPackageCode = code
            }
            let started = runScript(
                code: prepared.entrySource,
                name: prepared.displayName,
                packageContext: prepared.context,
                completion: completion
            )
            return (started, started ? nil : "已有任务正在运行")
        case .failure(let err):
            LogStore.shared.error("启动脚本包 #\(code) 失败: \(err.localizedDescription)")
            completion?(false, err.localizedDescription)
            return (false, err.localizedDescription)
        }
    }

    /// 供电脑 VS Code 在开发期直接将工程文件夹（多 JS 模块 + images + ui 默认值）发送到手机内存运行（零源码落盘，不可在手机编辑）
    func runDebugProjectPayload(_ payload: [String: Any]) -> (Bool, String?) {
        guard let modules = payload["modules"] as? [String: String], !modules.isEmpty else {
            return (false, "工程内未找到任何 JS 模块文件")
        }
        let proj = (payload["project"] as? [String: Any]) ?? payload
        let codeId = (proj["code"] as? String) ?? "dev"
        let name = (proj["name"] as? String) ?? "VSCode工程调试"
        let mainEntry = (proj["main"] as? String) ?? "src/main.js"
        let uiCfg = (payload["uiConfig"] as? [String: Any]) ?? [:]
        let imagesMap = (payload["imagesBase64"] as? [String: String]) ?? [:]

        debugDirLock.lock()
        defer { debugDirLock.unlock() }
        // 若正在运行任务且未先停止，严禁提前删除旧工程图片模板目录
        if jsRuntime.isRunning {
            return (false, "已有脚本正在运行，请先停止后再热推工程")
        }
        // 支持图片哈希缓存免重传增量热推：跨工程切换 (A->B->A) 时强制清理旧工程图片防止漏图
        let cachesDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let debugPkgDir = cachesDir.appendingPathComponent("iauto_dev_debug", isDirectory: true)
        let debugImgDir = debugPkgDir.appendingPathComponent("images", isDirectory: true)
        let projectSwitched = (!lastDebugProjectCode.isEmpty && lastDebugProjectCode != codeId)
        lastDebugProjectCode = codeId
        let incrementalImages = ((payload["incrementalImages"] as? Bool) ?? false) && !projectSwitched
        let expectedRelList = payload["expectedImages"] as? [String]

        if !incrementalImages {
            try? FileManager.default.removeItem(at: debugImgDir)
        }
        try? FileManager.default.createDirectory(at: debugImgDir, withIntermediateDirectories: true)

        if let expectedList = expectedRelList, incrementalImages {
            let keepSet = Set(expectedList.map { $0.hasPrefix("images/") ? $0 : "images/\($0)" })
            if let enumerator = FileManager.default.enumerator(at: debugImgDir, includingPropertiesForKeys: [.isRegularFileKey]) {
                let rootPath = debugPkgDir.standardizedFileURL.path
                let prefix = rootPath.hasSuffix("/") ? rootPath : (rootPath + "/")
                for case let fileURL as URL in enumerator {
                    let stdPath = fileURL.standardizedFileURL.path
                    if stdPath.hasPrefix(prefix) {
                        let rel = String(stdPath.dropFirst(prefix.count))
                        if !rel.contains("/") { continue }
                        var isDir: ObjCBool = false
                        if FileManager.default.fileExists(atPath: stdPath, isDirectory: &isDir), !isDir.boolValue, !keepSet.contains(rel) {
                            try? FileManager.default.removeItem(at: fileURL)
                        }
                    }
                }
            }
        }

        if !imagesMap.isEmpty {
            for (imgRel, b64) in imagesMap {
                let normRel = imgRel.hasPrefix("images/") ? imgRel : "images/\(imgRel)"
                if let dest = PackageStore.resolveSafeFileInPackage(pkgDir: debugPkgDir, relativePath: normRel),
                   let data = Data(base64Encoded: b64, options: .ignoreUnknownCharacters) {
                    try? FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try? data.write(to: dest, options: .atomic)
                }
            }
        }

        let execCtx = JSExecutionPackageContext(
            packageCode: codeId,
            packageDirURL: debugPkgDir,
            entryModule: mainEntry,
            inMemoryModules: modules,
            uiConfig: uiCfg
        )
        guard let entrySource = modules[mainEntry] ?? execCtx.resolveModuleCode(mainEntry) else {
            return (false, "工程中未找到入口模块: \(mainEntry)")
        }

        let started = runScript(code: entrySource, name: "[调试] \(name)", packageContext: execCtx)
        return (started, started ? nil : "手机端已有脚本正在运行，请先停止")
    }

    func startLoopingSelectedPackage(intervalSeconds: Int) {
        stopLoopTimerOnly()
        let sec = max(5, intervalSeconds)
        DispatchQueue.main.async {
            self.loopIntervalSeconds = sec
            self.isLoopingEnabled = true
        }
        if !keepAliveManager.isBackgroundAudioActive {
            keepAliveManager.setBackgroundAudioEnabled(true)
        }
        LogStore.shared.info("已开启定时循环任务：每 \(sec) 秒自动检查并运行当前选中的脚本包")

        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 0.2, repeating: .seconds(sec))
        timer.setEventHandler { [weak self] in
            guard let self = self, !self.jsRuntime.isRunning else { return }
            let targetCode = self.packageStore.selectedPackageCode
            if !targetCode.isEmpty {
                _ = self.runInstalledPackage(code: targetCode)
            } else if let script = self.scriptStore.selectedScript {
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
        stateLock.lock()
        pendingReadyRunToken = nil
        stateLock.unlock()
        stopLoopTimerOnly()
        cloudAgent.resumeHumanIntervention(approved: false)
        jsRuntime.stop()
    }

    // MARK: - URL Scheme (iautojs://) 快捷指令无人值守唤醒与每日多时段定时调度

    static func parseNormalizedScheduleTimes(_ raw: String) -> [String] {
        let normalizedSep = raw
            .replacingOccurrences(of: "，", with: ",")
            .replacingOccurrences(of: ";", with: ",")
            .replacingOccurrences(of: "；", with: ",")
            .replacingOccurrences(of: "\n", with: ",")
        var out: [String] = []
        for token in normalizedSep.split(separator: ",") {
            let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "：", with: ":")
            let parts = trimmed.split(separator: ":")
            guard parts.count == 2,
                  let hh = Int(parts[0]),
                  let mm = Int(parts[1]),
                  (0...23).contains(hh),
                  (0...59).contains(mm) else {
                continue
            }
            let slot = String(format: "%02d:%02d", hh, mm)
            if !out.contains(slot) {
                out.append(slot)
            }
        }
        return out
    }

    func setDailyScheduleEnabled(_ enabled: Bool) {
        dailyScheduleTimer?.cancel()
        dailyScheduleTimer = nil
        UserDefaults.standard.set(enabled, forKey: "iauto.daily.schedule.enabled")
        DispatchQueue.main.async {
            self.isDailyScheduleEnabled = enabled
        }
        guard enabled else {
            LogStore.shared.info("已关闭每日定时自动开跑任务")
            return
        }
        if !keepAliveManager.isBackgroundAudioActive {
            keepAliveManager.setBackgroundAudioEnabled(true)
        }
        let slots = Self.parseNormalizedScheduleTimes(dailyScheduleTimesText)
        LogStore.shared.info("已开启每日定时任务，设定时刻: \(slots.isEmpty ? "(未配置有效 HH:mm)" : slots.joined(separator: ", "))")

        let fmtDayMin = DateFormatter()
        fmtDayMin.locale = Locale(identifier: "en_US_POSIX")
        fmtDayMin.dateFormat = "yyyy-MM-dd HH:mm"
        let fmtHHMM = DateFormatter()
        fmtHHMM.locale = Locale(identifier: "en_US_POSIX")
        fmtHHMM.dateFormat = "HH:mm"

        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 2.0, repeating: .seconds(15))
        timer.setEventHandler { [weak self] in
            guard let self = self, !self.jsRuntime.isRunning else { return }
            let currentSlots = Self.parseNormalizedScheduleTimes(self.dailyScheduleTimesText)
            guard !currentSlots.isEmpty else { return }
            let now = Date()
            let hhmm = fmtHHMM.string(from: now)
            guard currentSlots.contains(hhmm) else { return }
            let uniqueKey = fmtDayMin.string(from: now)
            guard self.lastTriggeredScheduleSlot != uniqueKey else { return }
            self.lastTriggeredScheduleSlot = uniqueKey

            let targetCode = self.packageStore.selectedPackageCode.isEmpty
                ? (self.packageStore.packagesSnapshot().first?.code ?? "")
                : self.packageStore.selectedPackageCode
            if !targetCode.isEmpty {
                LogStore.shared.info("⏰ 命中每日定时时刻 [\(hhmm)]，正在自动启动脚本包 #\(targetCode)...")
                self.launchPackageWhenDriverReady(code: targetCode, allowDownloadIfMissing: false)
            } else if let script = self.scriptStore.selectedScript {
                LogStore.shared.info("⏰ 命中每日定时时刻 [\(hhmm)]，正在自动启动脚本 \(script.name)...")
                _ = self.runScript(code: script.code, name: script.name)
            }
        }
        timer.resume()
        dailyScheduleTimer = timer
    }

    /// 供 URL Scheme / 定时调度调用：若 App 刚被系统快捷指令从冷启动拉起（驱动尚在自激活），自动等待自激活完成后无缝启动脚本包
    func launchPackageWhenDriverReady(code: String, allowDownloadIfMissing: Bool = true, forceUpdate: Bool = false) {
        let cleanCode = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanCode.isEmpty else { return }
        let token = UUID()
        stateLock.lock()
        pendingReadyRunToken = token
        stateLock.unlock()

        if !jsRuntime.driver.isActive {
            attemptAutoSelfActivationOnLaunch()
        }

        let isTokenValid: () -> Bool = { [weak self] in
            guard let self = self else { return false }
            self.stateLock.lock()
            defer { self.stateLock.unlock() }
            return self.pendingReadyRunToken == token
        }

        let executeLaunch: () -> Void = { [weak self] in
            guard let self = self, isTokenValid() else { return }
            // 若刚刚通过 URL Scheme 触发 stopAllExecution()，短暂等待旧线程退出释放 runningFlag，避免误报『已有任务正在运行』
            if self.jsRuntime.isRunning {
                DispatchQueue.global(qos: .userInitiated).async {
                    let waitStop = Date().addingTimeInterval(1.8)
                    while self.jsRuntime.isRunning && Date() < waitStop {
                        Thread.sleep(forTimeInterval: 0.08)
                    }
                    DispatchQueue.main.async {
                        if isTokenValid() {
                            self.performPreparedLaunch(code: cleanCode, allowDownloadIfMissing: allowDownloadIfMissing, forceUpdate: forceUpdate, isTokenValid: isTokenValid)
                        }
                    }
                }
                return
            }
            self.performPreparedLaunch(code: cleanCode, allowDownloadIfMissing: allowDownloadIfMissing, forceUpdate: forceUpdate, isTokenValid: isTokenValid)
        }

        if jsRuntime.driver.isActive {
            executeLaunch()
            return
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let deadline = Date().addingTimeInterval(22.0)
            while Date() < deadline {
                guard let self = self, isTokenValid() else { return }
                if self.jsRuntime.driver.isActive {
                    DispatchQueue.main.async { executeLaunch() }
                    return
                }
                Thread.sleep(forTimeInterval: 0.35)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self = self, isTokenValid() else { return }
                LogStore.shared.warn("等待驱动自激活超时，尝试直接启动脚本包 #\(cleanCode)")
                executeLaunch()
            }
        }
    }

    private func performPreparedLaunch(
        code cleanCode: String,
        allowDownloadIfMissing: Bool,
        forceUpdate: Bool,
        isTokenValid: @escaping () -> Bool
    ) {
        guard isTokenValid() else { return }
        let hasInstalled = packageStore.packagesSnapshot().contains { $0.code == cleanCode }
        if forceUpdate || (!hasInstalled && allowDownloadIfMissing) {
            LogStore.shared.info("正在从服务器自动拉取脚本包 #\(cleanCode)...")
            packageStore.downloadAndInstallPackage(byCode: cleanCode) { [weak self] dlOk, dlMsg in
                guard let self = self, isTokenValid() else { return }
                if dlOk {
                    let (ok, err) = self.runInstalledPackage(code: cleanCode)
                    if ok {
                        self.showToast(message: "🚀 已自动下载并启动 #\(cleanCode)", banner: true)
                    } else if let err = err {
                        self.showToast(message: "启动 #\(cleanCode) 失败: \(err)", banner: true)
                    }
                } else {
                    if hasInstalled {
                        _ = self.runInstalledPackage(code: cleanCode)
                    } else {
                        self.showToast(message: "下载 #\(cleanCode) 失败: \(dlMsg)", banner: true)
                    }
                }
            }
        } else {
            let (ok, err) = runInstalledPackage(code: cleanCode)
            if ok {
                showToast(message: "🚀 已自动启动脚本包 #\(cleanCode)", banner: true)
            } else if let err = err {
                showToast(message: "启动 #\(cleanCode) 失败: \(err)", banner: true)
            }
        }
    }

    func handleIncomingURL(_ url: URL) {
        guard url.scheme?.lowercased() == "iautojs" else { return }
        let action = (url.host ?? "").lowercased()
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var queryMap: [String: String] = [:]
        for item in comps?.queryItems ?? [] {
            queryMap[item.name.lowercased()] = item.value ?? ""
        }
        LogStore.shared.info("收到外部 URL Scheme 指令: \(url.absoluteString)")

        switch action {
        case "stop":
            stopAllExecution()
            showToast(message: "⛔ 已通过快捷指令停止脚本", banner: true)
        case "activate":
            pairingController.startOnDeviceSelfActivation(silentAuto: false)
            showToast(message: "⚡ 正在执行本机驱动自激活...", banner: false)
        case "run":
            let pathCode = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
            let code = !(queryMap["code"] ?? "").isEmpty
                ? (queryMap["code"] ?? "")
                : (!pathCode.isEmpty ? pathCode : packageStore.selectedPackageCode)
            let forceUpdate = (queryMap["update"] == "1" || queryMap["update"] == "true")
            if code.isEmpty {
                showToast(message: "⚠️ URL 未指定脚本编号 (示例: iautojs://run?code=1001)", banner: false)
                return
            }
            if jsRuntime.isRunning {
                stopAllExecution()
            }
            launchPackageWhenDriverReady(code: code, allowDownloadIfMissing: true, forceUpdate: forceUpdate)
        default:
            break
        }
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
            // 仅在加载成功时重置 AX 缓存，待 runDaemonSessionProbe() 握手成功后才切为『已激活』绿灯（消灭假绿灯）
            if classes["XCAXClient_iOS"] == true || classes["XCTRunnerDaemonSession"] == true {
                SelfRunnerBridge.resetAXSubsystemState()
                let pendingName = "SelfRunnerDriver (等待会话握手)"
                DispatchQueue.main.async { self.driverName = pendingName }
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
        let hasProxy = (result["hasDaemonProxy"] as? Bool) ?? false
        let hasAX = (result["axClientAvailable"] as? Bool) ?? false
        let msg = (result["message"] as? String) ?? ""
        if ok && (hasProxy || hasAX) {
            SelfRunnerBridge.resetAXSubsystemState()
            let autoRes = SelfRunnerBridge.enableAutomationMode()
            let autoOk = (autoRes["ok"] as? Bool) ?? false
            let newDrv = SelfRunnerDriver()
            newDrv.onAuthorizationLost = { [weak self] in
                guard let self = self else { return }
                let now = ProcessInfo.processInfo.systemUptime
                self.stateLock.lock()
                let elapsed = now - self.lastAutoReactivateUptime
                let allow = elapsed > 12.0
                if allow { self.lastAutoReactivateUptime = now }
                self.stateLock.unlock()
                DispatchQueue.main.async {
                    self.driverName = "SelfRunnerDriver (授权已失效，自动重连中)"
                    self.objectWillChange.send()
                }
                LogStore.shared.warn("检测到 testmanagerd 授权失效 (Not authorized)，正在降级驱动状态...")
                if allow && self.pairingController.hasAnyPairingCredential {
                    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.8) { [weak self] in
                        LogStore.shared.info("正在尝试自动重新发起本机自激活续期...")
                        self?.pairingController.startOnDeviceSelfActivation(silentAuto: true)
                    }
                }
            }
            jsRuntime.driver = newDrv
            DispatchQueue.main.async { self.driverName = newDrv.name }
            keepAliveManager.updateStatusBanner("驱动已激活")
            LogStore.shared.info("DaemonSession 握手就绪并已激活驱动 (proxy=\(hasProxy), ax=\(hasAX), autoMode=\(autoOk)): \(msg)")
            if keepAliveManager.autoStartPiPOnBackground {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) { [weak self] in
                    self?.keepAliveManager.armAndTryAutoStartPiP(tryImmediateStart: true)
                }
            }
        } else {
            let reason = ok ? "DaemonProxy 与 AXClient 均不可用，未切换为已激活态" : msg
            LogStore.shared.warn("DaemonSession 探测未通过: \(reason)")
            var failRes = result
            failRes["ok"] = false
            failRes["message"] = reason
            updateLastReport(["action": "daemon_session_probe", "result": failRes])
            return failRes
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
