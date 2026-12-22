//
//  SelfPairingController.swift
//  iAutoJS 免电脑 6 位码自配对 (iOS 27+) 与免 VPN 纯软件隧道本机自激活控制器
//

import Combine
import Darwin
import Foundation
import IAutoDeviceFFI
import Network
import NetworkExtension
import UIKit
import UserNotifications

/// 触发并确认 iOS 本地网络权限的轻量 Bonjour 回环探针
final class LocalNetworkPermissionProbe {
    private var browser: NWBrowser?
    private var listener: NWListener?
    private let lock = NSLock()
    private var completed = false
    private let probeType = "_iautoprobe._tcp"

    func requestPermission(timeout: TimeInterval = 25.0, completion: @escaping (Bool) -> Void) {
        let params = NWParameters.tcp
        params.includePeerToPeer = true

        let finish: (Bool) -> Void = { [weak self] ok in
            guard let self = self else { return }
            self.lock.lock()
            let already = self.completed
            self.completed = true
            self.lock.unlock()
            guard !already else { return }

            self.browser?.cancel()
            self.browser = nil
            self.listener?.cancel()
            self.listener = nil
            DispatchQueue.main.async { completion(ok) }
        }

        let nwListener = try? NWListener(using: params)
        nwListener?.service = NWListener.Service(name: "iAutoJSProbe", type: probeType)
        nwListener?.newConnectionHandler = { $0.cancel() }
        nwListener?.stateUpdateHandler = { state in
            if case .failed = state { finish(false) }
        }
        self.listener = nwListener

        let nwBrowser = NWBrowser(for: .bonjour(type: probeType, domain: nil), using: params)
        nwBrowser.stateUpdateHandler = { state in
            if case .failed = state { finish(false) }
        }
        nwBrowser.browseResultsChangedHandler = { results, _ in
            if !results.isEmpty { finish(true) }
        }
        self.browser = nwBrowser

        nwListener?.start(queue: .main)
        nwBrowser.start(queue: .main)

        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
            finish(false)
        }
    }
}

/// 解析本机或同局域网广播的 _remoted._tcp / _remotepairing._tcp 服务地址与端口
final class RemotedBonjourResolver: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    struct Endpoint {
        let host: String
        let port: UInt16
        let scopeId: UInt32
        let serviceType: String
    }

    private var browsers: [NetServiceBrowser] = []
    private var resolvingServices: [NetService] = []
    private var nwAuthTriggerBrowser: NWBrowser?
    private var timeoutWorkItem: DispatchWorkItem?
    private var localIPSet: Set<String> = []
    private var fallbackCandidate: Endpoint?
    private var finishBlock: ((Endpoint?) -> Void)?
    private var finished = false

    deinit {
        timeoutWorkItem?.cancel()
        nwAuthTriggerBrowser?.cancel()
        for b in browsers {
            b.delegate = nil
            b.stop()
        }
        for s in resolvingServices {
            s.delegate = nil
            s.stop()
        }
    }

    private func stopActiveBrowsersOnMain() {
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        nwAuthTriggerBrowser?.cancel()
        nwAuthTriggerBrowser = nil
        for b in browsers {
            b.delegate = nil
            b.stop()
        }
        for s in resolvingServices {
            s.delegate = nil
            s.stop()
        }
        browsers.removeAll()
        resolvingServices.removeAll()
    }

    func discover(preferLocalIPv4: String, timeout: TimeInterval = 4.5, completion: @escaping (Endpoint?) -> Void) {
        let ifaceInfo = SelfRunnerBridge.localNetworkInterfaceAddresses()
        let rawList = (ifaceInfo["allIPs"] as? [String]) ?? []
        var ipSet = Set(rawList.map { $0.lowercased() })
        if !preferLocalIPv4.isEmpty && preferLocalIPv4 != "127.0.0.1" {
            ipSet.insert(preferLocalIPv4.lowercased())
        }

        DispatchQueue.main.async {
            // 先彻底停止上一轮残留的 NetServiceBrowser / NWBrowser 与超时定时器，避免 mDNS 句柄泄漏
            self.stopActiveBrowsersOnMain()
            self.finished = false
            self.localIPSet = ipSet
            self.fallbackCandidate = nil
            self.finishBlock = completion

            // 同时启动现代 NWBrowser，确保首次未点过 6 位码（由电脑直接导入凭证）的用户在冷启动时 100% 触发 iOS『允许本地网络』授权弹窗
            let nwParams = NWParameters.tcp
            nwParams.includePeerToPeer = true
            let trigger = NWBrowser(for: .bonjour(type: "_remoted._tcp", domain: nil), using: nwParams)
            trigger.start(queue: .main)
            self.nwAuthTriggerBrowser = trigger

            for type in ["_remoted._tcp.", "_remotepairing._tcp."] {
                let b = NetServiceBrowser()
                b.delegate = self
                b.includesPeerToPeer = true
                b.searchForServices(ofType: type, inDomain: "local.")
                self.browsers.append(b)
            }

            let work = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                self.complete(with: self.fallbackCandidate)
            }
            self.timeoutWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: work)
        }
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        service.delegate = self
        service.includesPeerToPeer = true
        resolvingServices.append(service)
        service.resolve(withTimeout: 3.2)
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        guard !finished, sender.port > 0 else { return }
        let defaultScope = if_nametoindex("en0")
        var chosenHost: String?
        var chosenScope: UInt32 = defaultScope
        var matchedThisDevice = false

        if let addrs = sender.addresses {
            for data in addrs {
                data.withUnsafeBytes { rawBuf in
                    guard let base = rawBuf.baseAddress else { return }
                    let family = base.assumingMemoryBound(to: sockaddr.self).pointee.sa_family
                    if family == sa_family_t(AF_INET6) {
                        let sin6 = base.assumingMemoryBound(to: sockaddr_in6.self).pointee
                        var addr6 = sin6.sin6_addr
                        var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                        if inet_ntop(AF_INET6, &addr6, &buf, socklen_t(buf.count)) != nil {
                            let ipStr = String(cString: buf)
                            if !ipStr.isEmpty && ipStr != "::1" {
                                let isSelf = self.localIPSet.contains(ipStr.lowercased())
                                if isSelf || chosenHost == nil {
                                    chosenHost = ipStr
                                    if sin6.sin6_scope_id != 0 {
                                        chosenScope = sin6.sin6_scope_id
                                    }
                                }
                                if isSelf { matchedThisDevice = true }
                            }
                        }
                    } else if family == sa_family_t(AF_INET) {
                        let sin4 = base.assumingMemoryBound(to: sockaddr_in.self).pointee
                        var addr4 = sin4.sin_addr
                        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                        if inet_ntop(AF_INET, &addr4, &buf, socklen_t(buf.count)) != nil {
                            let ipStr = String(cString: buf)
                            if !ipStr.isEmpty {
                                let isSelf = self.localIPSet.contains(ipStr.lowercased())
                                if chosenHost == nil || (isSelf && !matchedThisDevice) {
                                    chosenHost = ipStr
                                }
                                if isSelf { matchedThisDevice = true }
                            }
                        }
                    }
                }
            }
        }

        if chosenHost == nil, let hostName = sender.hostName, !hostName.isEmpty {
            chosenHost = hostName.hasSuffix(".") ? String(hostName.dropLast()) : hostName
        }

        if let host = chosenHost {
            let ep = Endpoint(
                host: host,
                port: UInt16(sender.port),
                scopeId: chosenScope,
                serviceType: sender.type
            )
            if matchedThisDevice {
                // 精准命中本机网卡 IP，立即完成！绝不误连同局域网其他 iPhone
                complete(with: ep)
            } else if fallbackCandidate == nil {
                fallbackCandidate = ep
            }
        }
    }

    private func complete(with endpoint: Endpoint?) {
        guard !finished else { return }
        finished = true
        stopActiveBrowsersOnMain()
        let cb = finishBlock
        finishBlock = nil
        cb?(endpoint)
    }
}

/// 免电脑自配对与本机自激活核心管理器
final class SelfPairingController: ObservableObject {
    enum Phase: Equatable {
        case idle
        case waitingForSettings
        case pinCodeReady(String)
        case activating(String)
        case paired(String)
        case activated(String)
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var hasRpPairingFile: Bool = false
    @Published private(set) var hasLockdownPairingFile: Bool = false
    @Published var manualEndpoint: String = ""
    @Published var relayHostIP: String = UserDefaults.standard.string(forKey: SelfPairingController.relayHostIPKey) ?? "" {
        didSet {
            let trimmed = relayHostIP.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed != relayHostIP {
                relayHostIP = trimmed
                return
            }
            UserDefaults.standard.set(trimmed, forKey: Self.relayHostIPKey)
        }
    }
    @Published var relayPort: Int = {
        let p = UserDefaults.standard.integer(forKey: SelfPairingController.relayPortKey)
        return (p > 0 && p <= 65535) ? p : 9101
    }() {
        didSet {
            let safePort = (relayPort > 0 && relayPort <= 65535) ? relayPort : 9101
            UserDefaults.standard.set(safePort, forKey: Self.relayPortKey)
        }
    }

    private weak var appController: AppController?
    private var netService: NetService?
    private var permissionProbe: LocalNetworkPermissionProbe?
    private var bonjourResolver: RemotedBonjourResolver?
    private let stateLock = NSLock()
    private var busy = false

    private func tryAcquireBusy() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        if busy { return false }
        busy = true
        return true
    }

    private func releaseBusy() {
        stateLock.lock()
        busy = false
        stateLock.unlock()
    }

    private var isBusy: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return busy
    }

    init(appController: AppController? = nil) {
        self.appController = appController
        refreshPairingFileStatus()
    }

    func attach(appController: AppController) {
        self.appController = appController
        refreshPairingFileStatus()
    }

    static var pairingDirectoryURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("pairing", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static var rpPairingFilePath: String {
        pairingDirectoryURL.appendingPathComponent("rp_pairing_file.plist").path
    }

    static var lockdownPairingFilePath: String {
        pairingDirectoryURL.appendingPathComponent("lockdown_pairing.plist").path
    }

    var hasAnyPairingCredential: Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: Self.rpPairingFilePath) || fm.fileExists(atPath: Self.lockdownPairingFilePath)
    }

    func refreshPairingFileStatus() {
        let fm = FileManager.default
        let rpExists = fm.fileExists(atPath: Self.rpPairingFilePath)
        let ldExists = fm.fileExists(atPath: Self.lockdownPairingFilePath)
        DispatchQueue.main.async {
            self.hasRpPairingFile = rpExists
            self.hasLockdownPairingFile = ldExists
        }
    }

    /// 导入外部配对文件数据 ("rp" 或 "lockdown")
    @discardableResult
    func importPairingFile(data: Data, kind: String) -> Bool {
        let path = (kind == "lockdown") ? Self.lockdownPairingFilePath : Self.rpPairingFilePath
        do {
            try data.write(to: URL(fileURLWithPath: path), options: .atomic)
            refreshPairingFileStatus()
            LogStore.shared.info("已成功导入配对文件 (\(kind)): \(path) (\(data.count) 字节)")
            return true
        } catch {
            LogStore.shared.error("保存配对文件失败: \(error.localizedDescription)")
            return false
        }
    }

    /// 启动 iOS 27+ 免电脑 6 位码无线自配对
    func startSixDigitPairing() {
        guard tryAcquireBusy() else { return }
        DispatchQueue.main.async { self.phase = .waitingForSettings }

        // 请求通知权限，以便用户在『设置 › 开发者』页面时直接在顶部横幅看到 6 位配对码
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }

        // 开启无声后台保活，确保切到系统设置页面时监听 socket 不被冻结
        appController?.keepAliveManager.setBackgroundAudioEnabled(true)

        let probe = LocalNetworkPermissionProbe()
        self.permissionProbe = probe
        LogStore.shared.info("正在请求本地网络权限并启动 iOS 27 6 位码自配对广播...")

        probe.requestPermission(timeout: 20.0) { [weak self] granted in
            guard let self = self else { return }
            self.permissionProbe = nil
            if !granted {
                self.releaseBusy()
                let msg = "未获得本地网络权限，请在『设置 › 隐私与安全性 › 本地网络』中允许 iAutoJS"
                LogStore.shared.error(msg)
                DispatchQueue.main.async { self.phase = .failed(msg) }
                return
            }
            self.launchRustPairHost()
        }
    }

    /// 使用 8MB 独立大栈线程运行 Rust tokio + jktcp 用户态协议栈 FFI，彻底根治 iOS GCD 工作线程仅 512KB 栈引发的 stack guard SIGBUS
    private static func spawnLargeStackRustThread(name: String, _ work: @escaping () -> Void) {
        let thread = Thread {
            autoreleasepool {
                work()
            }
        }
        thread.name = name
        thread.stackSize = 8 * 1024 * 1024
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    private func launchRustPairHost() {
        let outPath = Self.rpPairingFilePath
        let retainedCtx = Unmanaged.passRetained(self).toOpaque()

        Self.spawnLargeStackRustThread(name: "com.iautojs.rust.pairhost") {
            var res = IAutoFFIResult()
            let rc = "0.0.0.0".withCString { bindC in
                "iAutoJS".withCString { nameC in
                    "Mac17,7".withCString { modelC in
                        outPath.withCString { outC in
                            iauto_pair_run_host(
                                bindC,
                                0,
                                nameC,
                                modelC,
                                outC,
                                pairReadyTrampoline,
                                pairPinTrampoline,
                                retainedCtx,
                                &res
                            )
                        }
                    }
                }
            }

            let devName = Self.readCStr(res.device_name)
            let errText = Self.readCStr(res.error)
            iauto_result_free(&res)
            Unmanaged<SelfPairingController>.fromOpaque(retainedCtx).release()

            DispatchQueue.main.async {
                self.stopBonjourAdvertising()
                self.releaseBusy()
                self.refreshPairingFileStatus()
                if rc == 0 {
                    let summary = devName.isEmpty ? "本机配对凭证已生成" : "\(devName) 配对成功"
                    LogStore.shared.info("6 位码免电脑自配对成功！\(summary) -> \(outPath)")
                    self.phase = .paired(summary)
                    self.pushLocalNotification(
                        id: "iauto.pair.done",
                        title: "iAutoJS 配对成功",
                        body: "已保存免电脑自激活凭证，现在可随时点击『一键本机自激活』！"
                    )
                } else {
                    let msg = errText.isEmpty ? "配对未完成 (code=\(rc))" : errText
                    LogStore.shared.warn("6 位码自配对结束: \(msg)")
                    self.phase = .failed(msg)
                }
            }
        }
    }

    private static let cachedRpPortKey = "com.iautojs.rp.cachedPort"
    private static let relayHostIPKey = "com.iautojs.rp.relayHostIP"
    private static let relayPortKey = "com.iautojs.rp.relayPort"

    /// 更新局域网零插线自激活反射主机配置（由电脑一键激活器在插线激活时自动同步写入）
    func updateRelayConfig(hostIP: String, port: Int = 9101) {
        let cleanHost = hostIP.trimmingCharacters(in: .whitespacesAndNewlines)
        let safePort = (port > 0 && port <= 65535) ? port : 9101
        DispatchQueue.main.async {
            if !cleanHost.isEmpty {
                self.relayHostIP = cleanHost
            }
            self.relayPort = safePort
        }
        LogStore.shared.info("已更新局域网无线自激活反射主机: \(cleanHost):\(safePort)")
    }

    /// 收集所有可用的局域网单端口 SOCKS5 自激活反射通道 ("via:<host>:<port>@<phoneWiFiIP>")
    private func buildRelayHostSpecs(localWiFiIP: String) -> [String] {
        guard !localWiFiIP.isEmpty && localWiFiIP != "127.0.0.1" else { return [] }
        let port = (relayPort > 0 && relayPort <= 65535) ? relayPort : 9101
        var hosts: [String] = []

        let explicitHost = relayHostIP.trimmingCharacters(in: .whitespacesAndNewlines)
        if !explicitHost.isEmpty {
            hosts.append(explicitHost)
        }

        if let pkgURLStr = appController?.packageStore.packageServerBaseURL,
           let u = URL(string: pkgURLStr),
           let h = u.host, !h.isEmpty {
            let isDefaultPlaceholder = (h == "192.168.1.100" && !localWiFiIP.hasPrefix("192.168.1."))
            if h != "127.0.0.1" && h != "localhost" && !isDefaultPlaceholder && !hosts.contains(h) {
                hosts.append(h)
            }
        }

        if let cloudURLStr = appController?.cloudAgent.serverURL,
           let u = URL(string: cloudURLStr),
           let h = u.host, !h.isEmpty {
            if h != "127.0.0.1" && h != "localhost" && !hosts.contains(h) {
                hosts.append(h)
            }
        }

        return hosts.map { "via:\($0):\(port)@\(localWiFiIP)" }
    }

    /// 执行双通道免插线本机自激活（支持 App 冷启动自动静默调用：优先走 10.7.0.1 单机虚拟回环 + 局域网 :9101 零插线自动反射，兼容小火箭共存）
    func startOnDeviceSelfActivation(silentAuto: Bool = false) {
        guard !isBusy else { return }
        if appController?.jsRuntime.driver.isActive == true { return }
        probeResultLock.lock()
        currentActivationIsSilentAuto = silentAuto
        probeResultLock.unlock()
        refreshPairingFileStatus()

        if FileManager.default.fileExists(atPath: Self.rpPairingFilePath) {
            guard tryAcquireBusy() else { return }
            DispatchQueue.main.async { self.phase = .activating("正在自动连接本机驱动服务...") }
            LogStore.shared.info(silentAuto ? "检测到本地 RemotePairing 凭证，正在后台全自动自激活驱动..." : "开始免插线本机自激活 (双通道 CDTunnel)...")

            if let manual = parseManualEndpoint(manualEndpoint) {
                runRpSelfActivationCandidates([(manual.0, manual.1, if_nametoindex("en0"))], silentAuto: silentAuto)
                return
            }

            let wifiIP = SelfRunnerBridge.localWiFiIPAddress()
            let resolver = RemotedBonjourResolver()
            self.bonjourResolver = resolver
            // 收紧 Bonjour 发现超时至 0.85s（匹配本机时瞬间提前回调，无反射主机时不干等，助力 <1.5s 极速自激活）
            resolver.discover(preferLocalIPv4: wifiIP, timeout: 0.85) { [weak self] ep in
                guard let self = self else { return }
                self.bonjourResolver = nil
                if silentAuto, (self.appController?.jsRuntime.driver.isActive == true || self.isExternalActivationRecent) {
                    self.releaseBusy()
                    return
                }

                let ifaceInfo = SelfRunnerBridge.localNetworkInterfaceAddresses()
                let en0V6 = (ifaceInfo["en0IPv6"] as? String) ?? ""
                let en0Scope = ((ifaceInfo["en0ScopeId"] as? NSNumber)?.uint32Value) ?? if_nametoindex("en0")
                let latestWiFiIP = SelfRunnerBridge.localWiFiIPAddress()

                // 整理本机 RemotePairing 目标端口列表（优先 49152 与 Bonjour 实测发现端口）
                var rpPorts: [UInt16] = [UInt16(49152)]
                if let ep = ep {
                    LogStore.shared.info("已锁定本机服务 \(ep.serviceType) -> [\(ep.host)]:\(ep.port)")
                    if !rpPorts.contains(ep.port) {
                        rpPorts.insert(ep.port, at: 0)
                    }
                }
                let savedPort = UserDefaults.standard.integer(forKey: Self.cachedRpPortKey)
                if savedPort > 0 && savedPort <= 65535 && !rpPorts.contains(UInt16(savedPort)) {
                    rpPorts.append(UInt16(savedPort))
                }

                var candidates: [(String, UInt16, UInt32)] = []

                // 通道 1：户外/纯单机 10.7.0.1 虚拟网卡回环（开启 StosVPN / LocalDevVPN / Karing 10.7.0.1 时 0.4s 纯离线秒激活）
                for p in rpPorts {
                    candidates.append(("10.7.0.1", p, UInt32(0)))
                }

                // 通道 2：工作室/局域网 :9101 零插线单端口 SOCKS5 自动反射（绕过 iOS 17.4~27 本机网卡自回环拦截，与小火箭 VPN 100% 共存）
                let relaySpecs = self.buildRelayHostSpecs(localWiFiIP: latestWiFiIP)
                for spec in relaySpecs {
                    for p in rpPorts {
                        candidates.append((spec, p, UInt32(0)))
                    }
                }

                // 通道 3：本机网卡直连兜底（兼容未拦截本机回环的系统版本）
                if let ep = ep {
                    candidates.append((ep.host, ep.port, ep.scopeId))
                }
                for p in rpPorts {
                    if !en0V6.isEmpty {
                        candidates.append((en0V6, p, en0Scope))
                    }
                    if latestWiFiIP != "127.0.0.1" {
                        candidates.append((latestWiFiIP, p, en0Scope))
                    }
                    candidates.append(("127.0.0.1", p, UInt32(0)))
                }

                // 去重
                var uniqueCandidates: [(String, UInt16, UInt32)] = []
                var seen = Set<String>()
                for c in candidates {
                    let key = "\(c.0)|\(c.1)"
                    if !seen.contains(key) {
                        seen.insert(key)
                        uniqueCandidates.append(c)
                    }
                }

                DispatchQueue.main.async {
                    self.phase = .activating("正在建立纯软件隧道并自授权...")
                }
                self.runRpSelfActivationCandidates(uniqueCandidates, silentAuto: silentAuto)
            }
            return
        }

        if FileManager.default.fileExists(atPath: Self.lockdownPairingFilePath) {
            let major = DeviceMetricsCache.shared.snapshot.iosMajorVersion
            if major >= 17 {
                let msg = "当前为 iOS \(major)，需使用 RemotePairing 凭证自激活：请插电脑运行一次最新版激活器（自动免码导入）或点上方 6 位码配对一次"
                if !silentAuto {
                    LogStore.shared.warn(msg)
                    DispatchQueue.main.async { self.phase = .failed(msg) }
                } else {
                    LogStore.shared.info(msg)
                }
                return
            }
            guard tryAcquireBusy() else { return }
            DispatchQueue.main.async { self.phase = .activating("正在通过本机 Lockdown 自动激活驱动...") }
            // 在 iOS 15/16 上同样触发一次非阻塞轻量 Bonjour 探测，确保新装机首次启动能主动唤起 iOS『允许本地网络』系统弹窗
            let probeResolver = RemotedBonjourResolver()
            self.bonjourResolver = probeResolver
            probeResolver.discover(preferLocalIPv4: SelfRunnerBridge.localWiFiIPAddress(), timeout: 0.30) { [weak self] _ in
                self?.bonjourResolver = nil
            }
            runLockdownSelfActivation(silentAuto: silentAuto)
            return
        }

        if !silentAuto {
            let msg = "尚未保存本机配对凭证，请先插电脑运行一次激活器或执行 6 位码配对"
            LogStore.shared.warn(msg)
            DispatchQueue.main.async { self.phase = .failed(msg) }
        }
    }

    private func runRpSelfActivationCandidates(_ candidates: [(String, UInt16, UInt32)], silentAuto: Bool) {
        resetAuthorizedProbeResult()
        let pairPath = Self.rpPairingFilePath
        let pid = UInt32(SelfRunnerBridge.currentProcessID())
        let major = UInt8(clamping: DeviceMetricsCache.shared.snapshot.iosMajorVersion)
        let retainedCtx = Unmanaged.passRetained(self).toOpaque()

        Self.spawnLargeStackRustThread(name: "com.iautojs.rust.rpself") {
            var finalRc: Int32 = 1
            var finalUuid = ""
            var finalSvcCount: Int32 = 0
            var finalErr = ""
            var hitPort: UInt16 = 0
            var hitChannel = ""
            var candidatePorts: [UInt16] = []
            for (_, port, _) in candidates {
                if !candidatePorts.contains(port) {
                    candidatePorts.append(port)
                }
            }

            // 第一阶段：将全部常规候选通道打包给 Rust 单 Tokio Runtime 并发 TCP/SOCKS5 竞速探活（<=950ms 全部定胜负）
            let raceSpec = candidates.map { "\($0.0)|\($0.1)|\($0.2)" }.joined(separator: "\n")
            if !raceSpec.isEmpty {
                var res = IAutoFFIResult()
                let rc = raceSpec.withCString { specC in
                    pairPath.withCString { pathC in
                        iauto_self_activate_rp_race(
                            specC,
                            pathC,
                            pid,
                            major,
                            950,
                            authorizedTrampoline,
                            retainedCtx,
                            &res
                        )
                    }
                }
                let uuid = Self.readCStr(res.session_uuid)
                let svcCount = res.rsd_service_count
                let errText = Self.readCStr(res.error)
                let hitSpec = Self.readCStr(res.device_name)
                iauto_result_free(&res)

                finalRc = rc
                if rc == 0 {
                    finalUuid = uuid
                    finalSvcCount = svcCount
                    let parts = hitSpec.split(separator: "|", maxSplits: 1)
                    let hitHost = parts.count > 0 ? String(parts[0]) : ""
                    hitPort = parts.count > 1 ? (UInt16(parts[1]) ?? 0) : 0
                    hitChannel = hitHost.hasPrefix("via:") ? "局域网反射(竞速)" : (hitHost == "10.7.0.1" ? "10.7.0.1回环(竞速)" : "本机直连(竞速)")
                } else if !errText.isEmpty {
                    finalErr = errText
                }
            }

            // 第二阶段：若无电脑/户外 4G&5G 未连通且非外部激活期，立即拉起单包内置 TunnelProv 10.7.0.1 瞬时自回环（多端口并发竞速）
            let skipBuiltinForExternal = (self.appController?.jsRuntime.driver.isActive == true) || (silentAuto && self.isExternalActivationRecent)
            if finalRc != 0 && skipBuiltinForExternal {
                Unmanaged<SelfPairingController>.fromOpaque(retainedCtx).release()
                DispatchQueue.main.async {
                    self.releaseBusy()
                    if self.appController?.jsRuntime.driver.isActive == true {
                        self.phase = .activated("驱动已由外部激活通道就绪")
                    } else {
                        self.phase = .idle
                    }
                }
                return
            }
            if finalRc != 0 && BuiltinLoopbackTunnel.shared.hasEmbeddedExtensionBundle {
                DispatchQueue.main.async {
                    self.phase = .activating("正在启动单包内置瞬时回环自激活...")
                }
                LogStore.shared.info("未检测到局域网反射主机，正在启动单包内置 10.7.0.1 瞬时自回环隧道...")
                let (tunOk, tunMgr, tunMsg) = BuiltinLoopbackTunnel.shared.ensureConnectedSync()
                if tunOk {
                    let portsToTry = candidatePorts.isEmpty ? [UInt16(49152)] : candidatePorts
                    let tunRaceSpec = portsToTry.map { "10.7.0.1|\($0)|0" }.joined(separator: "\n")
                    var res = IAutoFFIResult()
                    let rc = tunRaceSpec.withCString { specC in
                        pairPath.withCString { pathC in
                            iauto_self_activate_rp_race(
                                specC,
                                pathC,
                                pid,
                                major,
                                900,
                                authorizedTrampoline,
                                retainedCtx,
                                &res
                            )
                        }
                    }
                    let uuid = Self.readCStr(res.session_uuid)
                    let svcCount = res.rsd_service_count
                    let errText = Self.readCStr(res.error)
                    let hitSpec = Self.readCStr(res.device_name)
                    iauto_result_free(&res)

                    finalRc = rc
                    if rc == 0 {
                        finalUuid = uuid
                        finalSvcCount = svcCount
                        let parts = hitSpec.split(separator: "|", maxSplits: 1)
                        hitPort = parts.count > 1 ? (UInt16(parts[1]) ?? 49152) : 49152
                        hitChannel = "单包内置回环"
                    } else if !errText.isEmpty {
                        finalErr = errText
                    }
                    if BuiltinLoopbackTunnel.shared.autoDisconnectAfterActivate {
                        BuiltinLoopbackTunnel.shared.disconnect(tunMgr)
                        LogStore.shared.info("单包内置瞬时回环已断开释放（注：若之前开着第三方代理 VPN，请在脚本开头调用 vpnOn() 恢复）")
                    }
                } else {
                    LogStore.shared.warn("内置回环未启动: \(tunMsg)")
                }
            }

            Unmanaged<SelfPairingController>.fromOpaque(retainedCtx).release()
            let (probeOk, probeErr) = self.consumeAuthorizedProbeResult()

            DispatchQueue.main.async {
                self.releaseBusy()
                if self.appController?.jsRuntime.driver.isActive == true {
                    let msg = "本机自动激活成功 [局域网无线直通]"
                    LogStore.shared.info(msg)
                    self.phase = .activated(msg)
                } else if finalRc == 0 && probeOk {
                    if hitPort > 0 {
                        UserDefaults.standard.set(Int(hitPort), forKey: Self.cachedRpPortKey)
                    }
                    let msg = "全自动自激活成功 [\(hitChannel)] (RSD:\(finalSvcCount), Session:\(finalUuid.prefix(8)))"
                    LogStore.shared.info(msg)
                    self.phase = .activated(msg)
                } else {
                    let hint = self.relayHostIP.isEmpty
                        ? "请电脑插线运行一次新版激活器(自动开启9101无线反射)，或确保已授权单包内置回环"
                        : "请确认电脑端激活器/服务器(\(self.relayHostIP):\(self.relayPort))在线且同Wi-Fi，或重试单包内置回环"
                    let raw: String
                    if finalRc == 0 && !probeOk {
                        raw = "PID 授权已通过，但驱动握手未就绪: \(probeErr)"
                    } else {
                        raw = finalErr.isEmpty ? "code=\(finalRc)" : finalErr
                    }
                    let msg = "\(raw)（提示：iOS 17.4~27 禁止普通网卡自连，\(hint)）"
                    if !silentAuto {
                        LogStore.shared.error("本机自激活失败: \(msg)")
                        self.phase = .failed(msg)
                    } else {
                        LogStore.shared.warn("静默自激活暂未就绪: \(msg)")
                        self.phase = .idle
                    }
                }
            }
        }
    }

    private func runLockdownSelfActivation(silentAuto: Bool = false) {
        resetAuthorizedProbeResult()
        let pairPath = Self.lockdownPairingFilePath
        let pid = UInt32(SelfRunnerBridge.currentProcessID())
        let major = UInt8(clamping: DeviceMetricsCache.shared.snapshot.iosMajorVersion)
        let manual = parseManualEndpoint(manualEndpoint)
        let wifiIP = SelfRunnerBridge.localWiFiIPAddress()
        var candidates: [(String, UInt16)] = []
        if let manualEp = manual {
            candidates = [manualEp]
        } else {
            // iOS 15/16 lockdownd:62078 硬绑定在物理 en0 Wi-Fi 网卡上，优先直走局域网 :9101 反射一击即中（免等 10.7.0.1 超时）
            for spec in buildRelayHostSpecs(localWiFiIP: wifiIP) {
                candidates.append((spec, UInt16(62078)))
            }
            candidates.append(("10.7.0.1", UInt16(62078)))
            candidates.append(("127.0.0.1", UInt16(62078)))
            if wifiIP != "127.0.0.1" {
                candidates.append((wifiIP, UInt16(62078)))
            }
        }
        let hasExplicitManual = (manual != nil)
        let retainedCtx = Unmanaged.passRetained(self).toOpaque()

        Self.spawnLargeStackRustThread(name: "com.iautojs.rust.ldself") {
            var finalRc: Int32 = 1
            var finalUuid = ""
            var finalErr = ""
            var bestProtocolErr = ""
            var hitChannel = "局域网/回环"

            for (host, port) in candidates {
                if self.appController?.jsRuntime.driver.isActive == true || (silentAuto && self.isExternalActivationRecent) {
                    Unmanaged<SelfPairingController>.fromOpaque(retainedCtx).release()
                    DispatchQueue.main.async {
                        self.releaseBusy()
                        if self.appController?.jsRuntime.driver.isActive == true {
                            self.phase = .activated("本机自动激活成功 [局域网无线直通]")
                        } else {
                            self.phase = .idle
                        }
                    }
                    return
                }
                var res = IAutoFFIResult()
                let rc = host.withCString { hostC in
                    pairPath.withCString { pathC in
                        iauto_self_activate_lockdown(
                            hostC,
                            port,
                            pathC,
                            pid,
                            major,
                            authorizedTrampoline,
                            retainedCtx,
                            &res
                        )
                    }
                }
                finalRc = rc
                finalUuid = Self.readCStr(res.session_uuid)
                let curErr = Self.readCStr(res.error)
                finalErr = curErr
                if !curErr.isEmpty && !curErr.hasPrefix("连接 lockdownd") {
                    bestProtocolErr = curErr
                }
                iauto_result_free(&res)
                if rc == 0 {
                    hitChannel = host.hasPrefix("via:") ? "局域网反射" : (host == "10.7.0.1" ? "10.7.0.1回环" : "本机直连")
                    break
                }
            }

            let skipBuiltinForExternal = (self.appController?.jsRuntime.driver.isActive == true) || (silentAuto && self.isExternalActivationRecent)
            if finalRc != 0 && skipBuiltinForExternal {
                Unmanaged<SelfPairingController>.fromOpaque(retainedCtx).release()
                DispatchQueue.main.async {
                    self.releaseBusy()
                    if self.appController?.jsRuntime.driver.isActive == true {
                        self.phase = .activated("驱动已由外部激活通道就绪")
                    } else {
                        self.phase = .idle
                    }
                }
                return
            }

            // 若常规通道未通且非手动单端点调试、且内嵌了 TunnelProv.appex，则按需尝试内置 10.7.0.1 回环
            if finalRc != 0 && !hasExplicitManual && BuiltinLoopbackTunnel.shared.hasEmbeddedExtensionBundle {
                DispatchQueue.main.async {
                    self.phase = .activating("正在启动单包内置瞬时回环自激活...")
                }
                LogStore.shared.info("正在启动单包内置 10.7.0.1 瞬时自回环隧道 (iOS \(major) Lockdown)...")
                let (tOk, mgr, tunMsg) = BuiltinLoopbackTunnel.shared.ensureConnectedSync(timeoutSeconds: silentAuto ? 10.0 : 18.0)
                if tOk {
                    defer {
                        if let m = mgr, BuiltinLoopbackTunnel.shared.autoDisconnectAfterActivate {
                            BuiltinLoopbackTunnel.shared.disconnect(m)
                            LogStore.shared.info("单包内置瞬时回环已断开释放")
                        }
                    }
                    var res = IAutoFFIResult()
                    let rc = "10.7.0.1".withCString { hostC in
                        pairPath.withCString { pathC in
                            iauto_self_activate_lockdown(
                                hostC,
                                62078,
                                pathC,
                                pid,
                                major,
                                authorizedTrampoline,
                                retainedCtx,
                                &res
                            )
                        }
                    }
                    finalRc = rc
                    finalUuid = Self.readCStr(res.session_uuid)
                    let tunErr = Self.readCStr(res.error)
                    if rc == 0 {
                        finalErr = ""
                        hitChannel = "单包内置回环"
                    } else if bestProtocolErr.isEmpty {
                        finalErr = tunErr
                    }
                    iauto_result_free(&res)
                } else {
                    LogStore.shared.warn("内置回环未启动: \(tunMsg)")
                }
            }
            if finalRc != 0 && !bestProtocolErr.isEmpty {
                finalErr = bestProtocolErr
            }
            Unmanaged<SelfPairingController>.fromOpaque(retainedCtx).release()
            let (probeOk, probeErr) = self.consumeAuthorizedProbeResult()

            DispatchQueue.main.async {
                self.releaseBusy()
                if self.appController?.jsRuntime.driver.isActive == true {
                    let msg = "本机自动激活成功 [局域网无线直通]"
                    LogStore.shared.info(msg)
                    self.phase = .activated(msg)
                } else if finalRc == 0 && probeOk {
                    let msg = "本机自动激活成功 [\(hitChannel)] (Session:\(finalUuid.prefix(8)))"
                    LogStore.shared.info(msg)
                    self.phase = .activated(msg)
                } else {
                    let msg: String
                    if finalRc == 0 && !probeOk {
                        msg = "Lockdown PID 授权通过，但驱动握手未就绪: \(probeErr)"
                    } else {
                        msg = finalErr.isEmpty ? "Lockdown 自激活失败" : finalErr
                    }
                    if !silentAuto {
                        LogStore.shared.error(msg)
                        self.phase = .failed(msg)
                    } else {
                        LogStore.shared.warn("静默 Lockdown 自激活暂未就绪: \(msg)")
                        self.phase = .idle
                    }
                }
            }
        }
    }

    // MARK: - Rust C 回调处理

    fileprivate func handleReadyToAdvertise(serviceId: String, port: Int32, txt: [String: Data]) {
        stopBonjourAdvertising()
        let svc = NetService(
            domain: "",
            type: "_remotepairing-pairable-host._tcp.",
            name: serviceId,
            port: port
        )
        svc.includesPeerToPeer = true
        svc.setTXTRecord(NetService.data(fromTXTRecord: txt))
        svc.publish()
        self.netService = svc
        LogStore.shared.info("已发布配对广播 (\(serviceId.prefix(8)):\(port))，请前往『设置 › 开发者』点击 iAutoJS")
    }

    fileprivate func handlePinChallenge(_ pin: String) {
        LogStore.shared.info("收到系统配对请求！6 位配对码: 【 \(pin) 】")
        phase = .pinCodeReady(pin)
        pushLocalNotification(
            id: "iauto.pair.pin",
            title: "iAutoJS 6位配对码：\(pin)",
            body: "请在当前系统弹窗中直接输入 \(pin) 完成本机免电脑配对。"
        )
    }

    private let probeResultLock = NSLock()
    private var lastAuthorizedProbeOK = false
    private var lastAuthorizedProbeErr = ""
    private var currentActivationIsSilentAuto = false
    private var lastExternalActivationUptime: TimeInterval = 0

    /// 当外部电脑激活器通过 /api/probe/xctest 接管激活时调用，15 秒内抑制冷启静默自激活以杜绝毫秒级并发撞车
    func markExternalActivationInProgress() {
        probeResultLock.lock()
        lastExternalActivationUptime = ProcessInfo.processInfo.systemUptime
        probeResultLock.unlock()
    }

    private var isExternalActivationRecent: Bool {
        probeResultLock.lock()
        let ts = lastExternalActivationUptime
        probeResultLock.unlock()
        return ts > 0 && (ProcessInfo.processInfo.systemUptime - ts) < 15.0
    }

    /// 在 Rust testmanagerd DTX 会话存活期间同步执行进程内 dlopen 与 DaemonSession 握手，并记录真实成败
    fileprivate func handleAuthorizedInProcess(sessionUUID: String) {
        probeResultLock.lock()
        let isSilent = currentActivationIsSilentAuto
        probeResultLock.unlock()
        // 若静默冷启自激活期间外部电脑 USB 激活器已接管或率先完成激活，立即让步杜绝毫秒级 UUID 覆盖撞车
        if isSilent, (appController?.jsRuntime.driver.isActive == true || isExternalActivationRecent) {
            LogStore.shared.info("检测到驱动正由外部通道激活或已就绪，静默自激活已自动让步防撞车。")
            probeResultLock.lock()
            lastAuthorizedProbeOK = true
            lastAuthorizedProbeErr = ""
            probeResultLock.unlock()
            return
        }
        LogStore.shared.info("testmanagerd 已授权本机 PID！立即在进程内执行 XCTest 加载与握手 (UUID=\(sessionUUID))...")
        let loadRes = appController?.runXCTestLoadProbe(sessionUUID: sessionUUID) ?? [:]
        let loadOk = (loadRes["ok"] as? Bool) ?? false
        let sessRes = loadOk ? (appController?.runDaemonSessionProbe() ?? [:]) : [:]
        let sessOk = (sessRes["ok"] as? Bool) ?? false
        if loadOk && sessOk {
            // 同步补发系统自动化模式授权，确保拔线冷启单包自激活后无需插线即可 100% 触控与抓全树
            _ = appController?.runEnableAutomationMode()
        }
        let errMsg: String
        if !loadOk {
            errMsg = (loadRes["message"] as? String) ?? "XCTest 框架加载失败"
        } else if !sessOk {
            errMsg = (sessRes["message"] as? String) ?? "DaemonSession 握手未通过"
        } else {
            errMsg = ""
        }
        probeResultLock.lock()
        lastAuthorizedProbeOK = loadOk && sessOk
        lastAuthorizedProbeErr = errMsg
        probeResultLock.unlock()
    }

    private func consumeAuthorizedProbeResult() -> (Bool, String) {
        probeResultLock.lock()
        defer { probeResultLock.unlock() }
        return (lastAuthorizedProbeOK, lastAuthorizedProbeErr)
    }

    private func resetAuthorizedProbeResult() {
        probeResultLock.lock()
        lastAuthorizedProbeOK = false
        lastAuthorizedProbeErr = ""
        probeResultLock.unlock()
    }

    private func stopBonjourAdvertising() {
        netService?.stop()
        netService = nil
    }

    private func parseManualEndpoint(_ raw: String) -> (String, UInt16)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let lastColon = trimmed.lastIndex(of: ":") {
            var hostPart = String(trimmed[..<lastColon])
            let portPart = String(trimmed[trimmed.index(after: lastColon)...])
            if hostPart.hasPrefix("[") && hostPart.hasSuffix("]") {
                hostPart = String(hostPart.dropFirst().dropLast())
            }
            if let p = UInt16(portPart), !hostPart.isEmpty {
                return (hostPart, p)
            }
        }
        return (trimmed, UInt16(49152))
    }

    private func pushLocalNotification(id: String, title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let req = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
    }

    func statusDictionary() -> [String: Any] {
        let phaseText: String
        var currentPin = ""
        switch phase {
        case .idle: phaseText = "idle"
        case .waitingForSettings: phaseText = "waitingForSettings"
        case .pinCodeReady(let pin):
            phaseText = "pinCodeReady"
            currentPin = pin
        case .activating(let step): phaseText = "activating: \(step)"
        case .paired(let msg): phaseText = "paired: \(msg)"
        case .activated(let msg): phaseText = "activated: \(msg)"
        case .failed(let err): phaseText = "failed: \(err)"
        }
        return [
            "phase": phaseText,
            "pin": currentPin,
            "busy": isBusy,
            "hasRpPairingFile": hasRpPairingFile,
            "hasLockdownPairingFile": hasLockdownPairingFile,
            "hasBuiltinTunnel": BuiltinLoopbackTunnel.shared.hasEmbeddedExtensionBundle,
            "rpPath": Self.rpPairingFilePath,
            "relayHostIP": relayHostIP,
            "relayPort": relayPort
        ]
    }

    fileprivate static func readCStr(_ ptr: UnsafeMutablePointer<CChar>?) -> String {
        guard let ptr = ptr else { return "" }
        return String(cString: ptr)
    }
}

private let pairReadyTrampoline: IAutoPairReadyCb = { ctx, serviceID, port, keys, vals, count in
    guard let ctx = ctx, let serviceID = serviceID else { return }
    let controller = Unmanaged<SelfPairingController>.fromOpaque(ctx).takeUnretainedValue()
    let sid = String(cString: serviceID)
    var txt: [String: Data] = [:]
    if let keys = keys, let vals = vals {
        for i in 0..<Int(count) {
            guard let k = keys[i], let v = vals[i] else { continue }
            txt[String(cString: k)] = Data(String(cString: v).utf8)
        }
    }
    DispatchQueue.main.async {
        controller.handleReadyToAdvertise(serviceId: sid, port: Int32(port), txt: txt)
    }
}

private let pairPinTrampoline: IAutoPairPinCb = { pin, ctx in
    guard let ctx = ctx, let pin = pin else { return }
    let controller = Unmanaged<SelfPairingController>.fromOpaque(ctx).takeUnretainedValue()
    let pinStr = String(cString: pin)
    DispatchQueue.main.async {
        controller.handlePinChallenge(pinStr)
    }
}

private let authorizedTrampoline: IAutoAuthorizedCb = { uuidPtr, ctx in
    guard let ctx = ctx, let uuidPtr = uuidPtr else { return }
    let controller = Unmanaged<SelfPairingController>.fromOpaque(ctx).takeUnretainedValue()
    let uuid = String(cString: uuidPtr)
    controller.handleAuthorizedInProcess(sessionUUID: uuid)
}
