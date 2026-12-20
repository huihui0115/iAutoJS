//
//  BuiltinLoopbackTunnel.swift
//  iAutoJS 单包内置 10.7.0.1 瞬时自回环控制器（免下载任何第三方软件、免电脑、4G/5G 杀后台重开 0.5 秒自动开回环激活完即关）
//

import Foundation
import NetworkExtension

final class BuiltinLoopbackTunnel {
    static let shared = BuiltinLoopbackTunnel()

    /// 激活完成后是否自动关闭内置回环隧道（默认开启，确保绝不长期占用系统 VPN 槽位，无缝让位给小火箭 Shadowrocket）
    static let autoDisconnectAfterActivateKey = "com.iautojs.tunnel.autoDisconnect"

    var autoDisconnectAfterActivate: Bool {
        get {
            if UserDefaults.standard.object(forKey: Self.autoDisconnectAfterActivateKey) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: Self.autoDisconnectAfterActivateKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.autoDisconnectAfterActivateKey)
        }
    }

    var providerBundleIdentifier: String {
        let mainId = Bundle.main.bundleIdentifier ?? "com.iautojs.runner"
        return "\(mainId).TunnelProv"
    }

    /// 检查当前安装包内是否包含 PlugIns/TunnelProv.appex 插件
    var hasEmbeddedExtensionBundle: Bool {
        guard let plugInsURL = Bundle.main.builtInPlugInsURL else { return false }
        let appexURL = plugInsURL.appendingPathComponent("TunnelProv.appex")
        return FileManager.default.fileExists(atPath: appexURL.path)
    }

    private init() {}

    /// 查询系统 VPN 偏好设置中是否已授权建立过内置回环配置
    func checkAuthorizationStatus(completion: @escaping (Bool) -> Void) {
        guard hasEmbeddedExtensionBundle else {
            DispatchQueue.main.async { completion(false) }
            return
        }
        let expectedBundleId = providerBundleIdentifier
        NETunnelProviderManager.loadAllFromPreferences { managers, _ in
            let found = (managers ?? []).contains { mgr in
                guard let proto = mgr.protocolConfiguration as? NETunnelProviderProtocol else { return false }
                return proto.providerBundleIdentifier == expectedBundleId
            }
            DispatchQueue.main.async { completion(found) }
        }
    }

    /// 供用户在手机『自动激活』页一键预授权 4G/5G 单包离线自回环配置（授权一次后，户外无电脑杀后台冷启动 0 弹窗瞬时自激活）
    func preauthorizeAndVerify(completion: @escaping (Bool, String) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let (ok, mgr, msg) = self.ensureConnectedSync(timeoutSeconds: 25.0)
            if ok {
                self.disconnect(mgr)
                DispatchQueue.main.async {
                    completion(true, "已成功授权并验证单包内置 10.7.0.1 离线自回环（户外 4G/5G 重开 App 将自动零弹窗秒激活）")
                }
            } else {
                DispatchQueue.main.async {
                    completion(false, msg)
                }
            }
        }
    }

    /// 确保内置 10.7.0.1 回环隧道处于已连接状态（同步阻塞工作线程等待就绪，首次使用时最多等待用户点击系统『允许添加 VPN 配置』弹窗 18s）
    func ensureConnectedSync(timeoutSeconds: TimeInterval = 18.0) -> (Bool, NETunnelProviderManager?, String) {
        guard hasEmbeddedExtensionBundle else {
            return (false, nil, "当前包未嵌入 TunnelProv 扩展")
        }

        final class LoadStateBox {
            private let lock = NSLock()
            private var _targetManager: NETunnelProviderManager?
            private var _loadErr: Error?
            func set(manager: NETunnelProviderManager?, error: Error?) {
                lock.lock()
                _targetManager = manager
                _loadErr = error
                lock.unlock()
            }
            func get() -> (NETunnelProviderManager?, Error?) {
                lock.lock()
                defer { lock.unlock() }
                return (_targetManager, _loadErr)
            }
        }

        let loadSem = DispatchSemaphore(value: 0)
        let box = LoadStateBox()
        let expectedBundleId = providerBundleIdentifier

        NETunnelProviderManager.loadAllFromPreferences { managers, error in
            if let error = error {
                box.set(manager: nil, error: error)
                loadSem.signal()
                return
            }
            let matched = (managers ?? []).first { mgr in
                guard let proto = mgr.protocolConfiguration as? NETunnelProviderProtocol else { return false }
                return proto.providerBundleIdentifier == expectedBundleId
            }
            let manager = matched ?? NETunnelProviderManager()
            let proto = (manager.protocolConfiguration as? NETunnelProviderProtocol) ?? NETunnelProviderProtocol()
            proto.providerBundleIdentifier = expectedBundleId
            proto.serverAddress = "10.7.0.1 (Local Loopback)"
            proto.providerConfiguration = [
                "TunnelDeviceIP": "10.7.0.2",
                "TunnelFakeIP": "10.7.0.1",
                "TunnelSubnetMask": "255.255.255.0"
            ]
            manager.protocolConfiguration = proto
            manager.localizedDescription = "iAutoJS Builtin Loopback"
            manager.isEnabled = true

            manager.saveToPreferences { saveError in
                if let saveError = saveError {
                    box.set(manager: nil, error: saveError)
                    loadSem.signal()
                    return
                }
                // iOS NetworkExtension 铁律：saveToPreferences 后必须重新 loadFromPreferences 才能 startVPNTunnel
                manager.loadFromPreferences { reloadError in
                    box.set(manager: manager, error: reloadError)
                    loadSem.signal()
                }
            }
        }

        let waited = loadSem.wait(timeout: .now() + timeoutSeconds)
        if waited == .timedOut {
            return (false, nil, "加载内置回环配置超时")
        }
        let (targetManager, loadErr) = box.get()
        if let err = loadErr {
            return (false, nil, "内置回环权限未就绪 (需使用付费开发者账号/带VPN权限证书签名): \(err.localizedDescription)")
        }
        guard let manager = targetManager else {
            return (false, nil, "加载内置回环配置超时")
        }

        if manager.connection.status == .connected {
            return (true, manager, "connected")
        }

        do {
            try manager.connection.startVPNTunnel(options: [
                "TunnelDeviceIP": "10.7.0.2" as NSString,
                "TunnelFakeIP": "10.7.0.1" as NSString
            ])
        } catch {
            return (false, manager, "启动内置回环隧道失败: \(error.localizedDescription)")
        }

        let deadline = Date().addingTimeInterval(min(max(timeoutSeconds, 4.0), 20.0))
        while Date() < deadline {
            let st = manager.connection.status
            if st == .connected {
                // 留 120ms 让 XNU 内核 utun 路由表生效
                Thread.sleep(forTimeInterval: 0.12)
                return (true, manager, "connected")
            }
            if st == .invalid {
                break
            }
            Thread.sleep(forTimeInterval: 0.06)
        }

        return (manager.connection.status == .connected, manager, "等待内置回环隧道连接超时 (status=\(manager.connection.status.rawValue))")
    }

    func disconnect(_ manager: NETunnelProviderManager?) {
        guard let manager = manager else { return }
        let st = manager.connection.status
        if st == .connected || st == .connecting || st == .reasserting {
            manager.connection.stopVPNTunnel()
        }
    }
}
