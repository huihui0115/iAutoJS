//
//  SelfPairingController.swift
//  iAutoJS 免电脑 6 位码自配对 (iOS 27+) 与免 VPN 纯软件隧道本机自激活控制器
//

import Combine
import Darwin
import Foundation
import IAutoDeviceFFI
import Network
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
    private var localIPSet: Set<String> = []
    private var fallbackCandidate: Endpoint?
    private var finishBlock: ((Endpoint?) -> Void)?
    private var finished = false

    func discover(preferLocalIPv4: String, timeout: TimeInterval = 4.5, completion: @escaping (Endpoint?) -> Void) {
        let ifaceInfo = SelfRunnerBridge.localNetworkInterfaceAddresses()
        let rawList = (ifaceInfo["allIPs"] as? [String]) ?? []
        var ipSet = Set(rawList.map { $0.lowercased() })
        if !preferLocalIPv4.isEmpty && preferLocalIPv4 != "127.0.0.1" {
            ipSet.insert(preferLocalIPv4.lowercased())
        }

        DispatchQueue.main.async {
            self.finished = false
            self.localIPSet = ipSet
            self.fallbackCandidate = nil
            self.finishBlock = completion
            self.browsers.removeAll()
            self.resolvingServices.removeAll()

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

            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard let self = self else { return }
                self.complete(with: self.fallbackCandidate)
            }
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
        nwAuthTriggerBrowser?.cancel()
        nwAuthTriggerBrowser = nil
        for b in browsers { b.stop() }
        for s in resolvingServices { s.stop() }
        browsers.removeAll()
        resolvingServices.removeAll()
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

    private func launchRustPairHost() {
        let outPath = Self.rpPairingFilePath
        let retainedCtx = Unmanaged.passRetained(self).toOpaque()

        DispatchQueue.global(qos: .userInitiated).async {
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

    /// 执行免电脑、免 VPN 本机自激活（支持 App 冷启动自动静默调用；优先走 RemotePairing 纯软件 CDTunnel，支持无 mDNS 缓存端口直连回退与传统 Lockdown 回退）
    func startOnDeviceSelfActivation(silentAuto: Bool = false) {
        guard !isBusy else { return }
        if appController?.jsRuntime.driver.isActive == true { return }
        refreshPairingFileStatus()

        if FileManager.default.fileExists(atPath: Self.rpPairingFilePath) {
            guard tryAcquireBusy() else { return }
            DispatchQueue.main.async { self.phase = .activating("正在自动连接本机驱动服务...") }
            LogStore.shared.info(silentAuto ? "检测到本地 RemotePairing 凭证，正在后台全自动自激活驱动..." : "开始免电脑本机自激活 (纯软件 CDTunnel)...")

            if let manual = parseManualEndpoint(manualEndpoint) {
                runRpSelfActivationCandidates([(manual.0, manual.1, if_nametoindex("en0"))], silentAuto: silentAuto)
                return
            }

            let resolver = RemotedBonjourResolver()
            self.bonjourResolver = resolver
            resolver.discover(preferLocalIPv4: SelfRunnerBridge.localWiFiIPAddress(), timeout: 4.2) { [weak self] ep in
                guard let self = self else { return }
                self.bonjourResolver = nil

                var candidates: [(String, UInt16, UInt32)] = []
                if let ep = ep {
                    LogStore.shared.info("已锁定本机服务 \(ep.serviceType) -> [\(ep.host)]:\(ep.port)")
                    candidates.append((ep.host, ep.port, ep.scopeId))
                }

                // 补充无 mDNS 直连候选（上次成功缓存的 remoted 端口 + 默认 49152 端口），应对路由器 AP 隔离或户外 4G/5G 环境
                let ifaceInfo = SelfRunnerBridge.localNetworkInterfaceAddresses()
                let en0V6 = (ifaceInfo["en0IPv6"] as? String) ?? ""
                let en0Scope = ((ifaceInfo["en0ScopeId"] as? NSNumber)?.uint32Value) ?? if_nametoindex("en0")
                let wifiIP = SelfRunnerBridge.localWiFiIPAddress()

                var fallbackPorts: [UInt16] = []
                let savedPort = UserDefaults.standard.integer(forKey: Self.cachedRpPortKey)
                if savedPort > 0 && savedPort <= 65535 {
                    fallbackPorts.append(UInt16(savedPort))
                }
                if !fallbackPorts.contains(UInt16(49152)) {
                    fallbackPorts.append(UInt16(49152))
                }

                for p in fallbackPorts {
                    if !en0V6.isEmpty {
                        candidates.append((en0V6, p, en0Scope))
                    }
                    if wifiIP != "127.0.0.1" {
                        candidates.append((wifiIP, p, en0Scope))
                    }
                    candidates.append(("::1", p, UInt32(0)))
                    candidates.append(("127.0.0.1", p, UInt32(0)))
                }

                // 去重
                var uniqueCandidates: [(String, UInt16, UInt32)] = []
                var seen = Set<String>()
                for c in candidates {
                    let key = "\(c.0):\(c.1)"
                    if !seen.contains(key) {
                        seen.insert(key)
                        uniqueCandidates.append(c)
                    }
                }

                if uniqueCandidates.isEmpty {
                    self.releaseBusy()
                    let msg = "未发现本机 _remoted._tcp 服务（请确认手机已开启开发者模式并在弹窗中允许本地网络权限）"
                    if !silentAuto { LogStore.shared.warn(msg) }
                    DispatchQueue.main.async { self.phase = silentAuto ? .idle : .failed(msg) }
                    return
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
            runLockdownSelfActivation()
            return
        }

        if !silentAuto {
            let msg = "尚未保存本机配对凭证，请先插电脑运行一次激活器或执行 6 位码配对"
            LogStore.shared.warn(msg)
            DispatchQueue.main.async { self.phase = .failed(msg) }
        }
    }

    private func runRpSelfActivationCandidates(_ candidates: [(String, UInt16, UInt32)], silentAuto: Bool) {
        let pairPath = Self.rpPairingFilePath
        let pid = UInt32(SelfRunnerBridge.currentProcessID())
        let major = UInt8(clamping: DeviceMetricsCache.shared.snapshot.iosMajorVersion)
        let retainedCtx = Unmanaged.passRetained(self).toOpaque()

        DispatchQueue.global(qos: .userInitiated).async {
            var finalRc: Int32 = 1
            var finalUuid = ""
            var finalSvcCount: Int32 = 0
            var finalErr = ""
            var hitPort: UInt16 = 0

            for (host, port, scopeId) in candidates {
                var res = IAutoFFIResult()
                let rc = host.withCString { hostC in
                    pairPath.withCString { pathC in
                        iauto_self_activate_rp(
                            hostC,
                            port,
                            scopeId,
                            pathC,
                            pid,
                            major,
                            authorizedTrampoline,
                            retainedCtx,
                            &res
                        )
                    }
                }
                let uuid = Self.readCStr(res.session_uuid)
                let svcCount = res.rsd_service_count
                let errText = Self.readCStr(res.error)
                iauto_result_free(&res)

                finalRc = rc
                if rc == 0 {
                    finalUuid = uuid
                    finalSvcCount = svcCount
                    hitPort = port
                    break
                } else if finalErr.isEmpty && !errText.isEmpty {
                    finalErr = errText
                }
            }

            Unmanaged<SelfPairingController>.fromOpaque(retainedCtx).release()

            DispatchQueue.main.async {
                self.releaseBusy()
                if finalRc == 0 {
                    if hitPort > 0 {
                        UserDefaults.standard.set(Int(hitPort), forKey: Self.cachedRpPortKey)
                    }
                    let msg = "本机全自动自激活成功 (RSD服务:\(finalSvcCount), Session:\(finalUuid.prefix(8)))"
                    LogStore.shared.info(msg)
                    self.phase = .activated(msg)
                } else {
                    let msg = finalErr.isEmpty ? "本机自激活未连通 (code=\(finalRc))" : finalErr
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

    private func runLockdownSelfActivation() {
        let pairPath = Self.lockdownPairingFilePath
        let pid = UInt32(SelfRunnerBridge.currentProcessID())
        let major = UInt8(clamping: DeviceMetricsCache.shared.snapshot.iosMajorVersion)
        let manual = parseManualEndpoint(manualEndpoint)
        let wifiIP = SelfRunnerBridge.localWiFiIPAddress()
        let candidates: [(String, UInt16)]
        if let manualEp = manual {
            candidates = [manualEp]
        } else if wifiIP != "127.0.0.1" {
            candidates = [("127.0.0.1", UInt16(62078)), (wifiIP, UInt16(62078))]
        } else {
            candidates = [("127.0.0.1", UInt16(62078))]
        }
        let retainedCtx = Unmanaged.passRetained(self).toOpaque()

        DispatchQueue.global(qos: .userInitiated).async {
            var finalRc: Int32 = 1
            var finalUuid = ""
            var finalErr = ""

            for (host, port) in candidates {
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
                finalErr = Self.readCStr(res.error)
                iauto_result_free(&res)
                if rc == 0 { break }
            }
            Unmanaged<SelfPairingController>.fromOpaque(retainedCtx).release()

            DispatchQueue.main.async {
                self.releaseBusy()
                if finalRc == 0 {
                    let msg = "本机自动激活成功 (Session:\(finalUuid.prefix(8)))"
                    LogStore.shared.info(msg)
                    self.phase = .activated(msg)
                } else {
                    let msg = finalErr.isEmpty ? "Lockdown 自激活失败" : finalErr
                    LogStore.shared.error(msg)
                    self.phase = .failed(msg)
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

    /// 在 Rust testmanagerd DTX 会话存活期间同步执行进程内 dlopen 与 DaemonSession 握手
    fileprivate func handleAuthorizedInProcess(sessionUUID: String) {
        LogStore.shared.info("testmanagerd 已授权本机 PID！立即在进程内执行 XCTest 加载与握手 (UUID=\(sessionUUID))...")
        _ = appController?.runXCTestLoadProbe(sessionUUID: sessionUUID)
        _ = appController?.runDaemonSessionProbe()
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
        return nil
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
            "rpPath": Self.rpPairingFilePath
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
