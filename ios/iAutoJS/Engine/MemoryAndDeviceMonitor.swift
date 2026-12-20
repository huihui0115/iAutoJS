//
//  MemoryAndDeviceMonitor.swift
//  iAutoJS 零死锁设备指标缓存 + iPhone 7 (2GB RAM) 防 Jetsam OOM 内存自愈与健康遥测中心
//

import Combine
import Darwin
import Foundation
import JavaScriptCore
import UIKit
import os

/// 线程安全的设备静态与动态屏幕指标快照（彻底消灭后台 DispatchQueue.main.sync 死锁风险）
struct DeviceMetricsSnapshot {
    let widthPt: Double
    let heightPt: Double
    let scale: Double
    let orientationRaw: Int
    let model: String
    let deviceName: String
    let hardwareMachine: String
    let humanModelName: String
    let systemVersion: String
    let iosMajorVersion: Int
    let totalRAMMB: Double

    /// 是否为 2GB 及以下物理内存的老机型（如 iPhone 6s / 6s Plus / iPhone 7 / iPhone 8）
    var isLowMemoryDevice: Bool {
        totalRAMMB <= 2400.0
    }

    /// 是否为带实体 Home 键的经典机型（用于多任务后台切换与控制中心手势自动适配）
    var hasPhysicalHomeButton: Bool {
        if widthPt > 0 && (heightPt / widthPt) < 1.90 {
            return true
        }
        return hardwareMachine.hasPrefix("iPhone8,") ||
               hardwareMachine.hasPrefix("iPhone9,") ||
               hardwareMachine == "iPhone10,1" || hardwareMachine == "iPhone10,4" ||
               hardwareMachine == "iPhone10,2" || hardwareMachine == "iPhone10,5" ||
               hardwareMachine == "iPhone12,8" || hardwareMachine == "iPhone14,6"
    }
}

final class DeviceMetricsCache {
    static let shared = DeviceMetricsCache()

    private let lock = NSLock()
    private var cached: DeviceMetricsSnapshot

    var snapshot: DeviceMetricsSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return cached
    }

    private init() {
        let machine = Self.readHardwareMachine()
        let humanModel = Self.mapMachineToHumanName(machine)
        let totalMB = Double(ProcessInfo.processInfo.physicalMemory) / (1024.0 * 1024.0)
        let osVer = ProcessInfo.processInfo.operatingSystemVersion
        let sysVerStr = "\(osVer.majorVersion).\(osVer.minorVersion)" + (osVer.patchVersion > 0 ? ".\(osVer.patchVersion)" : "")

        // 初始化默认值，随后若在主线程则同步填充真实屏幕参数，否则异步主线程填充
        self.cached = DeviceMetricsSnapshot(
            widthPt: 375.0,
            heightPt: 667.0,
            scale: 2.0,
            orientationRaw: 1,
            model: "iPhone",
            deviceName: "iPhone",
            hardwareMachine: machine,
            humanModelName: humanModel,
            systemVersion: sysVerStr,
            iosMajorVersion: max(15, osVer.majorVersion),
            totalRAMMB: (totalMB * 10.0).rounded() / 10.0
        )

        if Thread.isMainThread {
            refreshOnMainThread()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.refreshOnMainThread()
            }
        }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScreenOrOrientationChange),
            name: UIDevice.orientationDidChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScreenOrOrientationChange),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
    }

    @objc private func handleScreenOrOrientationChange() {
        if Thread.isMainThread {
            refreshOnMainThread()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.refreshOnMainThread()
            }
        }
    }

    func refreshOnMainThread() {
        assert(Thread.isMainThread)
        let bounds = UIScreen.main.bounds
        let w = Double(bounds.width)
        let h = Double(bounds.height)
        let sc = Double(UIScreen.main.scale)

        var ori = 1
        if let activeScene = UIApplication.shared.connectedScenes
            .first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene {
            ori = activeScene.interfaceOrientation.rawValue
        } else if let firstScene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene }).first {
            ori = firstScene.interfaceOrientation.rawValue
        }
        if ori < 1 || ori > 4 { ori = 1 }

        let dev = UIDevice.current
        let verStr = dev.systemVersion
        let major = Int(verStr.split(separator: ".").first ?? "") ?? ProcessInfo.processInfo.operatingSystemVersion.majorVersion

        lock.lock()
        let prev = cached
        let updated = DeviceMetricsSnapshot(
            widthPt: w > 0 ? w : prev.widthPt,
            heightPt: h > 0 ? h : prev.heightPt,
            scale: sc > 0 ? sc : prev.scale,
            orientationRaw: ori,
            model: dev.model,
            deviceName: dev.name,
            hardwareMachine: prev.hardwareMachine,
            humanModelName: prev.humanModelName,
            systemVersion: verStr.isEmpty ? prev.systemVersion : verStr,
            iosMajorVersion: max(15, major),
            totalRAMMB: prev.totalRAMMB
        )
        cached = updated
        lock.unlock()

        SelfRunnerBridge.updateCachedScreen(
            width: updated.widthPt,
            height: updated.heightPt,
            scale: updated.scale,
            orientation: updated.orientationRaw
        )
    }

    private static func readHardwareMachine() -> String {
        var sysinfo = utsname()
        uname(&sysinfo)
        return withUnsafePointer(to: &sysinfo.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) {
                String(cString: $0)
            }
        }
    }

    static func mapMachineToHumanName(_ machine: String) -> String {
        let table: [String: String] = [
            "iPhone8,1": "iPhone 6s",
            "iPhone8,2": "iPhone 6s Plus",
            "iPhone8,4": "iPhone SE (1st)",
            "iPhone9,1": "iPhone 7",
            "iPhone9,3": "iPhone 7",
            "iPhone9,2": "iPhone 7 Plus",
            "iPhone9,4": "iPhone 7 Plus",
            "iPhone10,1": "iPhone 8",
            "iPhone10,4": "iPhone 8",
            "iPhone10,2": "iPhone 8 Plus",
            "iPhone10,5": "iPhone 8 Plus",
            "iPhone10,3": "iPhone X",
            "iPhone10,6": "iPhone X",
            "iPhone11,2": "iPhone XS",
            "iPhone11,4": "iPhone XS Max",
            "iPhone11,6": "iPhone XS Max",
            "iPhone11,8": "iPhone XR",
            "iPhone12,1": "iPhone 11",
            "iPhone12,3": "iPhone 11 Pro",
            "iPhone12,5": "iPhone 11 Pro Max",
            "iPhone12,8": "iPhone SE (2nd)",
            "iPhone13,1": "iPhone 12 mini",
            "iPhone13,2": "iPhone 12",
            "iPhone13,3": "iPhone 12 Pro",
            "iPhone13,4": "iPhone 12 Pro Max",
            "iPhone14,4": "iPhone 13 mini",
            "iPhone14,5": "iPhone 13",
            "iPhone14,2": "iPhone 13 Pro",
            "iPhone14,3": "iPhone 13 Pro Max",
            "iPhone14,6": "iPhone SE (3rd)",
            "iPhone14,7": "iPhone 14",
            "iPhone14,8": "iPhone 14 Plus",
            "iPhone15,2": "iPhone 14 Pro",
            "iPhone15,3": "iPhone 14 Pro Max",
            "iPhone15,4": "iPhone 15",
            "iPhone15,5": "iPhone 15 Plus",
            "iPhone16,1": "iPhone 15 Pro",
            "iPhone16,2": "iPhone 15 Pro Max",
            "iPhone17,1": "iPhone 16 Pro",
            "iPhone17,2": "iPhone 16 Pro Max",
            "iPhone17,3": "iPhone 16",
            "iPhone17,4": "iPhone 16 Plus",
            "iPhone17,5": "iPhone 16e",
            "iPhone18,1": "iPhone 17 Pro",
            "iPhone18,2": "iPhone 17 Pro Max",
            "iPhone18,3": "iPhone 17"
        ]
        return table[machine] ?? machine
    }
}

/// 内存水位自愈守护、电量/温度遥测与低亮度省电模式管理器
final class MemoryAndDeviceMonitor: ObservableObject {
    static let shared = MemoryAndDeviceMonitor()

    @Published private(set) var footprintMB: Double = 0.0
    @Published private(set) var availableMB: Double = 0.0
    @Published private(set) var batteryPercent: Int = -1
    @Published private(set) var isCharging: Bool = false
    @Published private(set) var thermalState: String = "nominal"
    @Published private(set) var isPowerSaveEnabled: Bool = false
    /// 启动默认开启前台与待机永不息屏（防止等待云控/定时任务期间自动锁屏）
    @Published private(set) var isKeepScreenOnEnabled: Bool = (UserDefaults.standard.object(forKey: "iauto.keep.screen.on") as? Bool) ?? true

    /// 供 JSRuntime 注册当前所有活跃 JSContext 提供者（含主脚本与 threads.start 子线程，用于内存紧迫时同步触发 JSC GC）
    var activeJSContextsProvider: (() -> [JSContext])?
    var activeJSContextProvider: (() -> JSContext?)?

    private static let persistedBrightnessKey = "com.iautojs.powersave.savedBrightness"

    private let lock = NSLock()
    private var cachePurgeHandlers: [() -> Void] = []
    private var watchdogTimer: DispatchSourceTimer?
    private var savedBrightness: CGFloat?
    private var isRelievingMemory: Bool = false

    private var cachedBatteryPercent: Int = -1
    private var cachedCharging: Bool = false
    private var cachedThermal: String = "nominal"
    private var cachedPowerSave: Bool = false

    private init() {
        restoreCrashedPowerSaveBrightnessIfNeeded()
        setupBatteryAndThermalObservers()
        startMemoryWatchdog()
    }

    /// 若上次开启省电降亮度 (2%) 挂机期间遇到手机断电或强杀，重开 App 时自动恢复原屏幕亮度
    private func restoreCrashedPowerSaveBrightnessIfNeeded() {
        guard UserDefaults.standard.object(forKey: Self.persistedBrightnessKey) != nil else { return }
        let prev = CGFloat(UserDefaults.standard.double(forKey: Self.persistedBrightnessKey))
        UserDefaults.standard.removeObject(forKey: Self.persistedBrightnessKey)
        guard prev > 0.05 && prev <= 1.0 else { return }
        DispatchQueue.main.async {
            if UIScreen.main.brightness <= 0.04 {
                UIScreen.main.brightness = prev
                LogStore.shared.info("已自动恢复上次省电模式前的屏幕亮度 (\(Int(prev * 100))%)")
            }
        }
    }

    deinit {
        watchdogTimer?.cancel()
        NotificationCenter.default.removeObserver(self)
    }

    /// 注册子系统缓存释放钩子（如 Vision 截屏/模板缓存、节点树微缓存）
    func registerCachePurgeHook(_ hook: @escaping () -> Void) {
        lock.lock()
        cachePurgeHandlers.append(hook)
        lock.unlock()
    }

    // MARK: - 精确读取 XNU Jetsam 物理内存指标 (phys_footprint & os_proc_available_memory)

    static func currentFootprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0.0 }
        let mb = Double(info.phys_footprint) / (1024.0 * 1024.0)
        return (mb * 10.0).rounded() / 10.0
    }

    static func currentAvailableMemoryMB() -> Double {
        let availBytes = os_proc_available_memory()
        guard availBytes > 0 else { return 0.0 }
        let mb = Double(availBytes) / (1024.0 * 1024.0)
        return (mb * 10.0).rounded() / 10.0
    }

    /// 任意线程零阻塞读取完整设备健康状态字典（赋能 JS `device.health()` 与云控心跳上报）
    func healthDictionary() -> [String: Any] {
        let fp = Self.currentFootprintMB()
        let avail = Self.currentAvailableMemoryMB()
        let metrics = DeviceMetricsCache.shared.snapshot

        lock.lock()
        let bat = cachedBatteryPercent
        let chg = cachedCharging
        let therm = cachedThermal
        let ps = cachedPowerSave
        lock.unlock()

        return [
            "footprintMB": fp,
            "availableMB": avail,
            "totalRAMMB": metrics.totalRAMMB,
            "freeDiskMB": SelfRunnerBridge.freeDiskSpaceMB(),
            "isLowMemoryDevice": metrics.isLowMemoryDevice,
            "machine": metrics.hardwareMachine,
            "modelName": metrics.humanModelName,
            "battery": bat,
            "charging": chg,
            "thermalState": therm,
            "powerSave": ps
        ]
    }

    // MARK: - 主动内存泄压自愈 (防 iPhone 7 2GB RAM Jetsam 后台强杀)

    func performMemoryRelief(jsContext: JSContext? = nil, reason: String) {
        lock.lock()
        if isRelievingMemory {
            lock.unlock()
            return
        }
        isRelievingMemory = true
        let hooks = cachePurgeHandlers
        lock.unlock()
        defer {
            lock.lock()
            isRelievingMemory = false
            lock.unlock()
        }

        let beforeMB = Self.currentFootprintMB()
        autoreleasepool {
            for hook in hooks {
                hook()
            }
            // 运行期仅温和裁剪较早的无障碍节点句柄，保留最近 600 个活跃句柄供正在运行的脚本继续使用
            SelfRunnerBridge.trimCachedAXElements(toLimit: 600)
            LogStore.shared.trimTo(limit: 120)
            // 先行释放 native 脏页内存，避免被长耗时 JS 同步调用持有的 JSLock 延迟
            SelfRunnerBridge.relieveMemoryPressure()

            var contexts: [JSContext] = []
            if let explicit = jsContext {
                contexts.append(explicit)
            }
            if let list = activeJSContextsProvider?() {
                for c in list where !contexts.contains(where: { $0 === c }) {
                    contexts.append(c)
                }
            } else if let single = activeJSContextProvider?(), !contexts.contains(where: { $0 === single }) {
                contexts.append(single)
            }
            for ctx in contexts {
                // JSGarbageCollect 为公开 C API，内部自动持有 JSLockHolder，支持跨线程安全触发 GC
                JSGarbageCollect(ctx.jsGlobalContextRef)
            }
            SelfRunnerBridge.relieveMemoryPressure()
        }

        let afterMB = Self.currentFootprintMB()
        DispatchQueue.main.async {
            self.footprintMB = afterMB
            self.availableMB = Self.currentAvailableMemoryMB()
        }
        if beforeMB - afterMB >= 1.5 || reason.contains("系统警告") {
            LogStore.shared.info("内存自愈已完成 (\(reason)): \(beforeMB)MB -> \(afterMB)MB")
        }
    }

    // MARK: - 低功耗降亮度省电模式 (长时间挂机防发热降频)

    func setPowerSaveMode(_ enabled: Bool) {
        lock.lock()
        cachedPowerSave = enabled
        lock.unlock()

        DispatchQueue.main.async {
            self.isPowerSaveEnabled = enabled
            UIApplication.shared.isIdleTimerDisabled = enabled || self.isKeepScreenOnEnabled
            if enabled {
                if self.savedBrightness == nil {
                    let cur = UIScreen.main.brightness
                    let validPrev = cur > 0.04 ? cur : 0.5
                    self.savedBrightness = validPrev
                    UserDefaults.standard.set(Double(validPrev), forKey: Self.persistedBrightnessKey)
                }
                UIScreen.main.brightness = 0.02
                LogStore.shared.info("已开启挂机省电防发热模式（屏幕亮度降至 2%，禁止自动息屏）")
            } else {
                // 若用户省电期间已手动调亮屏幕（> 5%），则尊重用户新亮度不强行拉回旧值
                if let prev = self.savedBrightness, UIScreen.main.brightness <= 0.05 {
                    UIScreen.main.brightness = prev
                }
                self.savedBrightness = nil
                UserDefaults.standard.removeObject(forKey: Self.persistedBrightnessKey)
                LogStore.shared.info("已关闭省电模式并恢复屏幕亮度控制")
            }
        }
    }

    func setScreenBrightness(_ value: Double) {
        let clamped = CGFloat(min(max(value, 0.0), 1.0))
        DispatchQueue.main.async {
            UIScreen.main.brightness = clamped
        }
    }

    func getScreenBrightness() -> Double {
        if Thread.isMainThread {
            return Double(UIScreen.main.brightness)
        }
        var val = 0.5
        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            val = Double(UIScreen.main.brightness)
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 1.0)
        return val
    }

    func setKeepScreenOn(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: "iauto.keep.screen.on")
        DispatchQueue.main.async {
            self.isKeepScreenOnEnabled = enabled
            UIApplication.shared.isIdleTimerDisabled = enabled || self.isPowerSaveEnabled
        }
    }

    // MARK: - 电池、热状态监听与 10s 后台内存巡检

    private func setupBatteryAndThermalObservers() {
        let initMain = { [weak self] in
            UIDevice.current.isBatteryMonitoringEnabled = true
            if let strongSelf = self {
                UIApplication.shared.isIdleTimerDisabled = strongSelf.isKeepScreenOnEnabled || strongSelf.isPowerSaveEnabled
            }
            self?.refreshBatteryAndThermalOnMain()
        }
        if Thread.isMainThread {
            initMain()
        } else {
            DispatchQueue.main.async(execute: initMain)
        }

        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(handleBatteryOrThermalChanged), name: UIDevice.batteryLevelDidChangeNotification, object: nil)
        nc.addObserver(self, selector: #selector(handleBatteryOrThermalChanged), name: UIDevice.batteryStateDidChangeNotification, object: nil)
        nc.addObserver(self, selector: #selector(handleBatteryOrThermalChanged), name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
        nc.addObserver(self, selector: #selector(handleSystemMemoryWarning), name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        nc.addObserver(self, selector: #selector(handleAppDidBecomeActive), name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    @objc private func handleAppDidBecomeActive() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            UIApplication.shared.isIdleTimerDisabled = self.isKeepScreenOnEnabled || self.isPowerSaveEnabled
        }
    }

    @objc private func handleBatteryOrThermalChanged() {
        if Thread.isMainThread {
            refreshBatteryAndThermalOnMain()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.refreshBatteryAndThermalOnMain()
            }
        }
    }

    @objc private func handleSystemMemoryWarning() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.performMemoryRelief(reason: "收到 iOS 系统内存警告")
        }
    }

    private func refreshBatteryAndThermalOnMain() {
        let level = UIDevice.current.batteryLevel
        let pct = level >= 0 ? Int((level * 100.0).rounded()) : -1
        let state = UIDevice.current.batteryState
        let charging = (state == .charging || state == .full)
        let thermStr = Self.mapThermalState(ProcessInfo.processInfo.thermalState)

        lock.lock()
        cachedBatteryPercent = pct
        cachedCharging = charging
        cachedThermal = thermStr
        lock.unlock()

        self.batteryPercent = pct
        self.isCharging = charging
        self.thermalState = thermStr
    }

    private static func mapThermalState(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }

    private func startMemoryWatchdog() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 5.0, repeating: 10.0)
        timer.setEventHandler { [weak self] in
            guard let self = self else { return }
            let fp = Self.currentFootprintMB()
            let avail = Self.currentAvailableMemoryMB()
            let isLowRAM = DeviceMetricsCache.shared.snapshot.isLowMemoryDevice

            DispatchQueue.main.async {
                self.footprintMB = fp
                self.availableMB = avail
            }

            // iPhone 7 (2GB) 后台安全红线定为 75MB；大内存新机型定为 210MB
            let limitMB = isLowRAM ? 75.0 : 210.0
            let availTight = (avail > 0.0 && avail < (isLowRAM ? 38.0 : 60.0))
            if fp > limitMB || availTight {
                self.performMemoryRelief(reason: String(format: "水位巡检(占用%.1fMB/余量%.1fMB)", fp, avail))
            }
        }
        timer.resume()
        self.watchdogTimer = timer
    }
}
