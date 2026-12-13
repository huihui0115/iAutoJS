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
    let systemVersion: String
    let iosMajorVersion: Int
    let totalRAMMB: Double

    /// 是否为 2GB 及以下物理内存的老机型（如 iPhone 6s / 6s Plus / iPhone 7 / iPhone 8）
    var isLowMemoryDevice: Bool {
        totalRAMMB <= 2400.0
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

    /// 供 JSRuntime 注册当前活跃 JSContext 提供者（弱引用返回，用于内存紧迫时触发 JSC 垃圾回收）
    var activeJSContextProvider: (() -> JSContext?)?

    private let lock = NSLock()
    private var cachePurgeHandlers: [() -> Void] = []
    private var watchdogTimer: DispatchSourceTimer?
    private var savedBrightness: CGFloat?

    private var cachedBatteryPercent: Int = -1
    private var cachedCharging: Bool = false
    private var cachedThermal: String = "nominal"
    private var cachedPowerSave: Bool = false

    private init() {
        setupBatteryAndThermalObservers()
        startMemoryWatchdog()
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
            "isLowMemoryDevice": metrics.isLowMemoryDevice,
            "machine": metrics.hardwareMachine,
            "battery": bat,
            "charging": chg,
            "thermalState": therm,
            "powerSave": ps
        ]
    }

    // MARK: - 主动内存泄压自愈 (防 iPhone 7 2GB RAM Jetsam 后台强杀)

    func performMemoryRelief(jsContext: JSContext? = nil, reason: String) {
        let beforeMB = Self.currentFootprintMB()

        lock.lock()
        let hooks = cachePurgeHandlers
        lock.unlock()

        for hook in hooks {
            hook()
        }
        SelfRunnerBridge.clearCachedAXElements()
        LogStore.shared.trimTo(limit: 120)

        if let ctx = jsContext ?? activeJSContextProvider?() {
            // JSGarbageCollect 为公开 C API，内部自动持有 JSLockHolder，支持跨线程安全触发 GC
            JSGarbageCollect(ctx.jsGlobalContextRef)
        }

        SelfRunnerBridge.relieveMemoryPressure()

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
            UIApplication.shared.isIdleTimerDisabled = enabled
            if enabled {
                if self.savedBrightness == nil {
                    self.savedBrightness = UIScreen.main.brightness
                }
                UIScreen.main.brightness = 0.02
                LogStore.shared.info("已开启挂机省电防发热模式（屏幕亮度降至 2%，禁止自动息屏）")
            } else {
                if let prev = self.savedBrightness {
                    UIScreen.main.brightness = prev
                    self.savedBrightness = nil
                }
                LogStore.shared.info("已恢复正常屏幕亮度")
            }
        }
    }

    // MARK: - 电池、热状态监听与 10s 后台内存巡检

    private func setupBatteryAndThermalObservers() {
        let initMain = { [weak self] in
            UIDevice.current.isBatteryMonitoringEnabled = true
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
