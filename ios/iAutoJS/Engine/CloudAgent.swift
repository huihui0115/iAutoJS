//
//  CloudAgent.swift
//  iAutoJS v0.4.0 零第三方依赖自建云控/群控中控服务器反向长连接底座
//  （基于原生 URLSessionWebSocketTask + Security Keychain 设备唯一 ID，支持任务/模板下发、参数覆盖、15s心跳遥测、按需分级二进制帧投屏与验证码人工接管）
//

import Combine
import Foundation
import Security
import UIKit

final class CloudAgent: NSObject, ObservableObject {
    enum ConnectionState: Equatable {
        case disconnected
        case connecting
        case connected
        case reconnecting(Int)
    }

    @Published var serverURL: String {
        didSet {
            lock.lock()
            _serverURLSnapshot = serverURL
            lock.unlock()
            UserDefaults.standard.set(serverURL, forKey: Self.kServerURLKey)
        }
    }
    private var tokenSaveWorkItem: DispatchWorkItem?

    @Published var token: String {
        didSet {
            let latest = token
            lock.lock()
            _tokenSnapshot = latest
            tokenSaveWorkItem?.cancel()
            let work = DispatchWorkItem {
                Self.saveSecretToKeychain(account: Self.kTokenKeychainAccount, value: latest)
                UserDefaults.standard.removeObject(forKey: Self.kTokenKey)
            }
            tokenSaveWorkItem = work
            lock.unlock()
            // 异步防抖落盘 Keychain，彻底消除 iPhone 7 输入时每键卡顿
            workQueue.asyncAfter(deadline: .now() + 0.35, execute: work)
        }
    }
    @Published var deviceAlias: String {
        didSet {
            lock.lock()
            _aliasSnapshot = deviceAlias
            lock.unlock()
            UserDefaults.standard.set(deviceAlias, forKey: Self.kAliasKey)
        }
    }
    @Published var groupTags: String {
        didSet {
            lock.lock()
            _tagsSnapshot = groupTags
            lock.unlock()
            UserDefaults.standard.set(groupTags, forKey: Self.kTagsKey)
        }
    }
    @Published var autoConnect: Bool {
        didSet { UserDefaults.standard.set(autoConnect, forKey: Self.kAutoConnectKey) }
    }

    @Published private(set) var state: ConnectionState = .disconnected
    @Published private(set) var deviceId: String
    @Published private(set) var activeCloudTaskId: String = ""
    @Published private(set) var isWaitingForHuman: Bool = false
    @Published private(set) var humanWaitReason: String = ""

    private weak var appController: AppController?
    private let lock = NSLock()
    /// 拆分三独立队列：controlQueue 保障心跳/Pong/日志永不被 cmd.eval 或截屏流饿死
    private let workQueue = DispatchQueue(label: "com.iautojs.cloudagent.control", qos: .utility)
    private let evalQueue = DispatchQueue(label: "com.iautojs.cloudagent.eval", qos: .userInitiated)
    private let streamQueue = DispatchQueue(label: "com.iautojs.cloudagent.stream", qos: .utility)

    private var _serverURLSnapshot: String = ""
    private var _tokenSnapshot: String = ""
    private var _aliasSnapshot: String = ""
    private var _tagsSnapshot: String = "TikTok"
    private var _activeTaskIdSnapshot: String = ""
    private var _waitingHumanSnapshot: Bool = false
    private var _humanReasonSnapshot: String = ""

    private var urlSession: URLSession?
    private var wsTask: URLSessionWebSocketTask?
    private var isSocketOpen: Bool = false
    private var shouldStayConnected: Bool = false
    private var reconnectAttempt: Int = 0
    private var reconnectWorkItem: DispatchWorkItem?
    private var lastPongUptime: TimeInterval = 0
    private var isScreenFrameInFlight: Bool = false
    private var isLogBatchInFlight: Bool = false

    private var heartbeatTimer: DispatchSourceTimer?
    private var logPushTimer: DispatchSourceTimer?
    private var screenStreamTimer: DispatchSourceTimer?
    private var screenStreamExpireTime: TimeInterval = 0
    private var screenStreamMode: String = "wall" // "wall" | "control"
    private var screenStreamFormat: String = "binary" // "binary" | "json"
    private var lastPushedLogSeq: UInt64 = 0

    // 云端下发的当前任务动态配置覆盖字典（赋能 defineConfig 零改代码云端注入参数）
    private var currentTaskConfigOverride: [String: Any] = [:]

    // 人工验证码/风控接管同步状态（按请求独立 Box 防并发串值）
    private final class HumanWaitTicket {
        let sem = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var approved: Bool = false
        func resolve(_ val: Bool) {
            lock.lock()
            approved = val
            lock.unlock()
            sem.signal()
        }
        func result() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return approved
        }
    }
    private var activeHumanTicket: HumanWaitTicket?

    private static let kServerURLKey = "com.iautojs.cloud.serverURL"
    private static let kTokenKey = "com.iautojs.cloud.token"
    private static let kTokenKeychainAccount = "com.iautojs.cloud.token.secret"
    private static let kAliasKey = "com.iautojs.cloud.alias"
    private static let kTagsKey = "com.iautojs.cloud.tags"
    private static let kAutoConnectKey = "com.iautojs.cloud.autoConnect"
    private static let kKeychainAccount = "com.iautojs.device.unique_id"

    private static func saveSecretToKeychain(account: String, value: String) {
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.iautojs.runner",
            kSecAttrAccount as String: account
        ]
        SecItemDelete(baseQuery as CFDictionary)
        guard !value.isEmpty, let data = value.data(using: .utf8) else { return }
        var addQuery = baseQuery
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(addQuery as CFDictionary, nil)
    }

    private static func loadSecretFromKeychain(account: String) -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.iautojs.runner",
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
           let data = item as? Data,
           let str = String(data: data, encoding: .utf8) {
            return str
        }
        return ""
    }

    override init() {
        let loadedServer = UserDefaults.standard.string(forKey: Self.kServerURLKey) ?? ""
        var loadedToken = Self.loadSecretFromKeychain(account: Self.kTokenKeychainAccount)
        // 无损迁移旧版明文 UserDefaults Token 到 Keychain
        if loadedToken.isEmpty, let legacyTok = UserDefaults.standard.string(forKey: Self.kTokenKey), !legacyTok.isEmpty {
            loadedToken = legacyTok
            Self.saveSecretToKeychain(account: Self.kTokenKeychainAccount, value: legacyTok)
            UserDefaults.standard.removeObject(forKey: Self.kTokenKey)
        }
        let loadedAlias = UserDefaults.standard.string(forKey: Self.kAliasKey) ?? ""
        let loadedTags = UserDefaults.standard.string(forKey: Self.kTagsKey) ?? "TikTok"
        self.deviceId = Self.loadOrCreateKeychainDeviceID()
        self.serverURL = loadedServer
        self.token = loadedToken
        self.deviceAlias = loadedAlias
        self.groupTags = loadedTags
        self.autoConnect = UserDefaults.standard.bool(forKey: Self.kAutoConnectKey)
        self._serverURLSnapshot = loadedServer
        self._tokenSnapshot = loadedToken
        self._aliasSnapshot = loadedAlias
        self._tagsSnapshot = loadedTags
        super.init()
    }

    deinit {
        disconnect()
    }

    func attach(appController: AppController) {
        self.appController = appController
        if autoConnect && !serverURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            connect()
        }
    }

    // MARK: - Keychain 硬件级持久化设备唯一 ID（卸载重签安装保持不变）

    func connectionContextSnapshot(fallbackServerURL: String = "") -> [String: String] {
        lock.lock()
        let rawSrv = _serverURLSnapshot
        let tok = _tokenSnapshot
        let al = _aliasSnapshot
        lock.unlock()
        let picked = rawSrv.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? fallbackServerURL : rawSrv
        let httpBase = PackageStore.normalizeServerHTTPBase(picked)
        return [
            "httpBaseURL": httpBase,
            "token": tok,
            "deviceId": deviceId,
            "alias": al.isEmpty ? DeviceMetricsCache.shared.snapshot.deviceName : al
        ]
    }

    static func loadOrCreateKeychainDeviceID() -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.iautojs.runner",
            kSecAttrAccount as String: kKeychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess,
           let data = item as? Data,
           let existing = String(data: data, encoding: .utf8),
           !existing.isEmpty {
            return existing
        }

        let hex16 = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(16))
        let generated = "dev_" + hex16
        if let raw = generated.data(using: .utf8) {
            let addQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "com.iautojs.runner",
                kSecAttrAccount as String: kKeychainAccount,
                kSecValueData as String: raw,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
            ]
            SecItemDelete(addQuery as CFDictionary)
            SecItemAdd(addQuery as CFDictionary, nil)
        }
        return String(generated)
    }

    // MARK: - 连接生命周期管理

    func connect() {
        lock.lock()
        let rawURL = _serverURLSnapshot.trimmingCharacters(in: .whitespacesAndNewlines)
        lock.unlock()
        guard let url = URL(string: rawURL),
              let scheme = url.scheme?.lowercased(),
              scheme == "ws" || scheme == "wss" else {
            LogStore.shared.warn("云控地址格式无效，请填写 ws:// 或 wss:// 开头的服务器地址")
            return
        }

        lock.lock()
        shouldStayConnected = true
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        lock.unlock()

        openSocket(url: url)
    }

    func disconnect() {
        stopPeriodicTimers()
        stopScreenStream()

        lock.lock()
        shouldStayConnected = false
        reconnectAttempt = 0
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        let oldTask = wsTask
        let oldSession = urlSession
        wsTask = nil
        urlSession = nil
        isSocketOpen = false
        isScreenFrameInFlight = false
        isLogBatchInFlight = false
        lock.unlock()

        oldTask?.cancel(with: .goingAway, reason: nil)
        oldSession?.invalidateAndCancel()

        DispatchQueue.main.async {
            self.state = .disconnected
        }
        LogStore.shared.info("已断开云控服务器连接")
    }

    private func openSocket(url: URL) {
        let cfg = URLSessionConfiguration.default
        cfg.waitsForConnectivity = false
        cfg.timeoutIntervalForRequest = 20
        // 弱引用代理包装，彻底打破 URLSession -> delegate(self) 强引用环
        let session = URLSession(configuration: cfg, delegate: CloudSocketDelegateProxy(owner: self), delegateQueue: nil)

        lock.lock()
        let curTok = _tokenSnapshot
        let curAttempt = reconnectAttempt
        let oldTask = wsTask
        let oldSession = urlSession
        var req = URLRequest(url: url)
        req.setValue(deviceId, forHTTPHeaderField: "X-Device-Id")
        if !curTok.isEmpty {
            req.setValue("Bearer \(curTok)", forHTTPHeaderField: "Authorization")
        }
        let task = session.webSocketTask(with: req)
        self.urlSession = session
        self.wsTask = task
        self.isSocketOpen = false
        self.lastPongUptime = ProcessInfo.processInfo.systemUptime
        self.isScreenFrameInFlight = false
        self.isLogBatchInFlight = false
        lock.unlock()

        oldTask?.cancel()
        oldSession?.invalidateAndCancel()

        DispatchQueue.main.async {
            self.state = curAttempt > 0 ? .reconnecting(curAttempt) : .connecting
        }

        task.resume()
        receiveNextMessage(from: task)
    }

    /// 原子解绑失败的 task 并确保单次断线只触发 1 次重连退避（消除 receive/didClose/didComplete 三重回调风暴与 URLSession 泄漏）
    private func scheduleReconnectIfNeeded(failedTask: URLSessionWebSocketTask?) {
        lock.lock()
        if let failed = failedTask {
            guard self.wsTask === failed else {
                lock.unlock()
                return
            }
        }
        let oldTask = self.wsTask
        let oldSession = self.urlSession
        self.wsTask = nil
        self.urlSession = nil
        self.isSocketOpen = false
        self.isScreenFrameInFlight = false
        self.isLogBatchInFlight = false

        guard shouldStayConnected else {
            lock.unlock()
            oldTask?.cancel()
            oldSession?.invalidateAndCancel()
            stopPeriodicTimers()
            stopScreenStream()
            DispatchQueue.main.async { self.state = .disconnected }
            return
        }

        reconnectAttempt += 1
        let attempt = reconnectAttempt
        let baseDelay = min(30.0, pow(2.0, Double(min(attempt, 5))))
        let jitter = Double.random(in: 0.0...1.5)
        let delay = baseDelay + jitter

        reconnectWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.lock.lock()
            let stillWanted = self.shouldStayConnected
            let raw = self._serverURLSnapshot.trimmingCharacters(in: .whitespacesAndNewlines)
            self.lock.unlock()
            guard stillWanted else { return }
            if let url = URL(string: raw), let sc = url.scheme?.lowercased(), sc == "ws" || sc == "wss" {
                self.openSocket(url: url)
            } else {
                LogStore.shared.warn("云控重连终止：服务器地址无效 (\(raw))")
                self.disconnect()
            }
        }
        reconnectWorkItem = item
        lock.unlock()

        oldTask?.cancel()
        oldSession?.invalidateAndCancel()
        stopPeriodicTimers()
        stopScreenStream()

        DispatchQueue.main.async {
            self.state = .reconnecting(attempt)
        }
        workQueue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    // MARK: - WebSocket 消息收发与标准协议信封 (v1)

    private func currentSocketTask() -> URLSessionWebSocketTask? {
        lock.lock()
        defer { lock.unlock() }
        return wsTask
    }

    private func receiveNextMessage(from task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self = self, self.currentSocketTask() === task else { return }
            switch result {
            case .success(let msg):
                self.lock.lock()
                self.lastPongUptime = ProcessInfo.processInfo.systemUptime
                self.lock.unlock()
                switch msg {
                case .string(let text):
                    self.handleIncomingJSONText(text)
                case .data(let data):
                    if let text = String(data: data, encoding: .utf8) {
                        self.handleIncomingJSONText(text)
                    }
                @unknown default:
                    break
                }
                self.receiveNextMessage(from: task)
            case .failure:
                self.scheduleReconnectIfNeeded(failedTask: task)
            }
        }
    }

    func sendEnvelope(
        type: String,
        id: String = UUID().uuidString,
        payload: [String: Any],
        completion: ((Bool) -> Void)? = nil
    ) {
        guard let task = currentSocketTask() else {
            completion?(false)
            return
        }
        let env: [String: Any] = [
            "v": 1,
            "id": id,
            "type": type,
            "ts": Int64(Date().timeIntervalSince1970 * 1000),
            "deviceId": deviceId,
            "payload": payload
        ]
        guard JSONSerialization.isValidJSONObject(env),
              let data = try? JSONSerialization.data(withJSONObject: env, options: []),
              let text = String(data: data, encoding: .utf8) else {
            completion?(false)
            return
        }
        task.send(.string(text)) { [weak self] err in
            if err != nil {
                completion?(false)
                self?.scheduleReconnectIfNeeded(failedTask: task)
            } else {
                completion?(true)
            }
        }
    }

    private func sendRegistrationAndStartTimers() {
        let metrics = DeviceMetricsCache.shared.snapshot
        let health = MemoryAndDeviceMonitor.shared.healthDictionary()
        lock.lock()
        let rawTags = _tagsSnapshot
        let aliasSnap = _aliasSnapshot
        lock.unlock()
        let tags = rawTags.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }

        let payload: [String: Any] = [
            "deviceId": deviceId,
            "alias": aliasSnap.isEmpty ? metrics.deviceName : aliasSnap,
            "tags": tags,
            "appVersion": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.5.0",
            "model": metrics.model,
            "machine": metrics.hardwareMachine,
            "systemVersion": metrics.systemVersion,
            "widthPt": metrics.widthPt,
            "heightPt": metrics.heightPt,
            "scale": metrics.scale,
            "wifiIP": SelfRunnerBridge.localWiFiIPAddress(),
            "driverActive": appController?.jsRuntime.driver.isActive ?? false,
            "jsRunning": appController?.jsRuntime.isRunning ?? false,
            "health": health
        ]
        sendEnvelope(type: "agent.register", payload: payload)
        startPeriodicTimers()
    }

    private func startPeriodicTimers() {
        stopPeriodicTimers()

        // 1. 15s 心跳遥测 + WebSocket Ping 真存活检测（超 38s 无 Pong 或 Ping 报错立即主动断线重连，彻底消灭切网半开假死！）
        let hb = DispatchSource.makeTimerSource(queue: workQueue)
        hb.schedule(deadline: .now() + 15.0, repeating: 15.0)
        hb.setEventHandler { [weak self] in
            guard let self = self, let task = self.currentSocketTask() else { return }
            let nowUp = ProcessInfo.processInfo.systemUptime
            self.lock.lock()
            let pongAge = nowUp - self.lastPongUptime
            let waitingSnap = self._waitingHumanSnapshot
            self.lock.unlock()

            if pongAge > 38.0 {
                LogStore.shared.warn("云控连接心跳超时 (\(Int(pongAge))s 无响应)，正在主动重连...")
                self.scheduleReconnectIfNeeded(failedTask: task)
                return
            }

            task.sendPing { [weak self] err in
                guard let self = self else { return }
                if err != nil {
                    self.scheduleReconnectIfNeeded(failedTask: task)
                } else {
                    self.lock.lock()
                    self.lastPongUptime = ProcessInfo.processInfo.systemUptime
                    self.lock.unlock()
                }
            }

            let health = MemoryAndDeviceMonitor.shared.healthDictionary()
            self.sendEnvelope(type: "agent.heartbeat", payload: [
                "jsRunning": self.appController?.jsRuntime.isRunning ?? false,
                "activeScript": self.appController?.jsRuntime.activeScriptName ?? "",
                "taskId": self.currentTaskIdSnapshot(),
                "waitingHuman": waitingSnap,
                "driverActive": self.appController?.jsRuntime.driver.isActive ?? false,
                "foregroundApp": SelfRunnerBridge.foregroundApplicationSummary(),
                "health": health
            ])
        }
        hb.resume()
        heartbeatTimer = hb

        // 2. 2.5s 增量批量日志推流（保留断线重连游标实现零丢日志；首次建连最多回溯最近 30 条启动排障日志）
        let latestLogSeq = LogStore.shared.snapshot(limit: 1).last?.seq ?? 0
        lock.lock()
        if lastPushedLogSeq == 0 || lastPushedLogSeq > latestLogSeq {
            lastPushedLogSeq = max(0, latestLogSeq - 30)
        }
        lock.unlock()
        let lp = DispatchSource.makeTimerSource(queue: workQueue)
        lp.schedule(deadline: .now() + 2.5, repeating: 2.5)
        lp.setEventHandler { [weak self] in
            guard let self = self else { return }
            self.lock.lock()
            if self.isLogBatchInFlight {
                self.lock.unlock()
                return
            }
            let baseSeq = self.lastPushedLogSeq
            self.lock.unlock()

            let (batch, latest) = LogStore.shared.entriesAfter(seq: baseSeq, limit: 60)
            guard !batch.isEmpty else { return }

            self.lock.lock()
            self.isLogBatchInFlight = true
            self.lock.unlock()

            let serialized = batch.map {
                ["seq": $0.seq, "ts": $0.timestamp, "level": $0.level, "msg": $0.message] as [String: Any]
            }
            self.sendEnvelope(
                type: "log.batch",
                payload: [
                    "taskId": self.currentTaskIdSnapshot(),
                    "items": serialized
                ],
                completion: { [weak self] ok in
                    guard let self = self else { return }
                    self.lock.lock()
                    if ok && latest > self.lastPushedLogSeq {
                        self.lastPushedLogSeq = latest
                    }
                    self.isLogBatchInFlight = false
                    self.lock.unlock()
                }
            )
        }
        lp.resume()
        logPushTimer = lp
    }

    private func stopPeriodicTimers() {
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
        logPushTimer?.cancel()
        logPushTimer = nil
    }

    // MARK: - 处理中控下发指令

    private func handleIncomingJSONText(_ text: String) {
        guard let data = text.data(using: .utf8),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = json["type"] as? String else {
            return
        }
        let msgId = (json["id"] as? String) ?? UUID().uuidString
        let payload = (json["payload"] as? [String: Any]) ?? [:]

        switch type {
        case "server.welcome", "pong":
            break

        case "task.start":
            handleTaskStart(msgId: msgId, payload: payload)

        case "task.stop":
            appController?.stopAllExecution()
            resumeHumanIntervention(approved: false)
            sendEnvelope(type: "task.ack", id: msgId, payload: ["ok": true, "action": "stop"])

        case "cmd.eval":
            let expr = (payload["code"] as? String) ?? ""
            evalQueue.async { [weak self] in
                guard let self = self, let ctrl = self.appController else { return }
                let res = ctrl.jsRuntime.evaluateQuickExpression(expr)
                self.sendEnvelope(type: "cmd.result", id: msgId, payload: res)
            }

        case "cmd.touch":
            handleRemoteTouchCommand(msgId: msgId, payload: payload)

        case "screen.start":
            let mode = (payload["mode"] as? String) ?? "wall"
            let format = (payload["format"] as? String) ?? "binary"
            let leaseSec = max(10.0, min(300.0, (payload["leaseSeconds"] as? Double) ?? 60.0))
            startOrRenewScreenStream(mode: mode, format: format, leaseSeconds: leaseSec)
            sendEnvelope(type: "screen.ack", id: msgId, payload: ["ok": true, "mode": mode])

        case "screen.stop":
            stopScreenStream()
            sendEnvelope(type: "screen.ack", id: msgId, payload: ["ok": true, "stopped": true])

        case "human.resume":
            let approved = (payload["approved"] as? Bool) ?? true
            resumeHumanIntervention(approved: approved)
            sendEnvelope(type: "human.ack", id: msgId, payload: ["ok": true])

        case "fs.write":
            if let rel = payload["path"] as? String {
                var ok = false
                if let b64 = payload["base64"] as? String {
                    ok = JSFileSystemBridge.writeBase64File(relativePath: rel, base64String: b64)
                } else if let content = payload["content"] as? String,
                          let url = JSFileSystemBridge.resolveSafeDataURL(rel),
                          url != JSFileSystemBridge.dataRootURL {
                    ok = JSFileSystemBridge.withFileLock {
                        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                        return (try? content.write(to: url, atomically: true, encoding: .utf8)) != nil
                    }
                }
                sendEnvelope(type: "fs.ack", id: msgId, payload: ["ok": ok, "path": rel])
            }

        default:
            sendEnvelope(type: "error", id: msgId, payload: ["message": "未知指令类型: \(type)"])
        }
    }

    private func handleTaskStart(msgId: String, payload: [String: Any]) {
        guard let ctrl = appController else { return }
        let taskId = (payload["taskId"] as? String) ?? "task_\(Int(Date().timeIntervalSince1970))"
        let name = (payload["name"] as? String) ?? "cloud_task.js"

        // 若当前已有脚本正在执行且未要求强制停止，直接拒绝并保留正在运行任务的 taskId 与 configOverride 不被污染
        if ctrl.jsRuntime.isRunning {
            if (payload["replaceRunning"] as? Bool) == true {
                ctrl.stopAllExecution()
                Thread.sleep(forTimeInterval: 0.15)
            } else {
                sendEnvelope(type: "task.ack", id: msgId, payload: [
                    "ok": false,
                    "taskId": taskId,
                    "error": "设备当前已有脚本正在运行，请先下发 task.stop"
                ])
                return
            }
        }

        // 1. 如有随包下发的小图模板或模块文件，先线程安全落盘到沙盒
        if let files = payload["files"] as? [[String: Any]] {
            for f in files {
                guard let path = f["path"] as? String else { continue }
                if let b64 = f["base64"] as? String {
                    _ = JSFileSystemBridge.writeBase64File(relativePath: path, base64String: b64)
                } else if let text = f["content"] as? String,
                          let url = JSFileSystemBridge.resolveSafeDataURL(path),
                          url != JSFileSystemBridge.dataRootURL {
                    JSFileSystemBridge.withFileLock {
                        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try? text.write(to: url, atomically: true, encoding: .utf8)
                    }
                }
            }
        }

        let cfgOverride = (payload["config"] as? [String: Any]) ?? [:]

        // 2. 若指定了加密脚本包编号 packageCode，直接运行（或自动带 Token 从服务器拉取后运行）该编号脚本包
        if let pkgCode = (payload["packageCode"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !pkgCode.isEmpty {
            let forceUpdate = (payload["forceUpdate"] as? Bool) ?? false
            let hasLocal = ctrl.packageStore.packagesSnapshot().contains { $0.code == pkgCode }
            let serverOverride = payload["packageServerURL"] as? String

            let launchPkg = { [weak self, weak ctrl] in
                guard let self = self, let ctrl = ctrl else { return }
                self.lock.lock()
                let prevOverride = self.currentTaskConfigOverride
                let prevTask = self._activeTaskIdSnapshot
                self.currentTaskConfigOverride = cfgOverride
                self._activeTaskIdSnapshot = taskId
                self.lock.unlock()

                let startedAt = Date()
                let (started, errMsg) = ctrl.runInstalledPackage(code: pkgCode, overrideUIConfig: cfgOverride) { [weak self] finishedNormally, errorMessage in
                    guard let self = self else { return }
                    let costMs = Int(Date().timeIntervalSince(startedAt) * 1000)
                    self.lock.lock()
                    if self._activeTaskIdSnapshot == taskId {
                        self.currentTaskConfigOverride = [:]
                        self._activeTaskIdSnapshot = ""
                    }
                    self.lock.unlock()
                    DispatchQueue.main.async {
                        if self.activeCloudTaskId == taskId { self.activeCloudTaskId = "" }
                    }
                    self.sendEnvelope(type: "task.finished", payload: [
                        "taskId": taskId,
                        "packageCode": pkgCode,
                        "ok": finishedNormally,
                        "error": errorMessage ?? "",
                        "durationMs": costMs
                    ])
                }
                if started {
                    DispatchQueue.main.async { self.activeCloudTaskId = taskId }
                } else {
                    self.lock.lock()
                    self.currentTaskConfigOverride = prevOverride
                    self._activeTaskIdSnapshot = prevTask
                    self.lock.unlock()
                }
                self.sendEnvelope(type: "task.ack", id: msgId, payload: [
                    "ok": started,
                    "taskId": taskId,
                    "packageCode": pkgCode,
                    "error": errMsg ?? ""
                ])
            }

            if forceUpdate || !hasLocal {
                lock.lock()
                let curSrv = self._serverURLSnapshot
                let curTok = self._tokenSnapshot
                lock.unlock()
                let fallbackServer = serverOverride ?? curSrv
                ctrl.packageStore.downloadAndInstallPackage(
                    byCode: pkgCode,
                    serverBaseOverride: fallbackServer,
                    authToken: curTok
                ) { ok, dlMsg in
                    if ok {
                        launchPkg()
                    } else {
                        self.sendEnvelope(type: "task.ack", id: msgId, payload: [
                            "ok": false,
                            "taskId": taskId,
                            "packageCode": pkgCode,
                            "error": dlMsg
                        ])
                    }
                }
            } else {
                launchPkg()
            }
            return
        }

        // 3. 解析要执行的单文件脚本源码（支持内联 code 或指定本机已保存的 scriptName）
        var resolvedCode = (payload["code"] as? String) ?? ""
        if resolvedCode.isEmpty, let scriptName = payload["scriptName"] as? String {
            resolvedCode = ctrl.scriptStore.allScriptsSnapshot().first(where: { $0.name == scriptName || $0.id == scriptName })?.code ?? ""
        }
        guard !resolvedCode.isEmpty else {
            sendEnvelope(type: "task.ack", id: msgId, payload: ["ok": false, "taskId": taskId, "error": "未提供可执行脚本源码"])
            return
        }

        if payload["saveToLibrary"] as? Bool == true {
            ctrl.scriptStore.upsertScript(id: nil, name: name, code: resolvedCode)
        }

        lock.lock()
        let prevOverride = currentTaskConfigOverride
        let prevTask = _activeTaskIdSnapshot
        currentTaskConfigOverride = cfgOverride
        _activeTaskIdSnapshot = taskId
        lock.unlock()

        let startedAt = Date()
        let started = ctrl.runScript(code: resolvedCode, name: name) { [weak self] finishedNormally, errorMessage in
            guard let self = self else { return }
            let costMs = Int(Date().timeIntervalSince(startedAt) * 1000)
            self.lock.lock()
            if self._activeTaskIdSnapshot == taskId {
                self.currentTaskConfigOverride = [:]
                self._activeTaskIdSnapshot = ""
            }
            self.lock.unlock()
            DispatchQueue.main.async {
                if self.activeCloudTaskId == taskId {
                    self.activeCloudTaskId = ""
                }
            }
            self.sendEnvelope(type: "task.finished", payload: [
                "taskId": taskId,
                "name": name,
                "ok": finishedNormally,
                "error": errorMessage ?? "",
                "durationMs": costMs
            ])
        }

        if started {
            DispatchQueue.main.async { self.activeCloudTaskId = taskId }
        } else {
            lock.lock()
            currentTaskConfigOverride = prevOverride
            _activeTaskIdSnapshot = prevTask
            lock.unlock()
        }
        sendEnvelope(type: "task.ack", id: msgId, payload: ["ok": started, "taskId": taskId])
    }

    private func handleRemoteTouchCommand(msgId: String, payload: [String: Any]) {
        guard let ctrl = appController else { return }
        let action = (payload["action"] as? String) ?? "tap"
        let mapper = CoordinateMapper.current()

        // 同时支持归一化坐标 (rx/ry, rx2/ry2: 0.0~1.0) 与绝对逻辑点 (x/y, x1/y1, x2/y2)
        let resolvePt: (String, String, [String], [String], Double, Double) -> (Double, Double) = {
            normKeyX, normKeyY, absKeysX, absKeysY, defX, defY in
            if let rx = (payload[normKeyX] as? NSNumber)?.doubleValue,
               let ry = (payload[normKeyY] as? NSNumber)?.doubleValue {
                let pt = mapper.normToPt(nx: rx, ny: ry)
                return (Double(pt.x), Double(pt.y))
            }
            var xVal: Double?
            for k in absKeysX {
                if let v = (payload[k] as? NSNumber)?.doubleValue { xVal = v; break }
            }
            var yVal: Double?
            for k in absKeysY {
                if let v = (payload[k] as? NSNumber)?.doubleValue { yVal = v; break }
            }
            return (xVal ?? defX, yVal ?? defY)
        }

        evalQueue.async { [weak self] in
            var ok = false
            switch action {
            case "tap":
                let (x, y) = resolvePt("rx", "ry", ["x", "x1"], ["y", "y1"], 200.0, 400.0)
                let ms = (payload["durationMs"] as? NSNumber)?.intValue ?? 45
                ok = (ctrl.runSynthesizeTap(x: x, y: y, durationMs: ms)["ok"] as? Bool) ?? false
            case "swipe":
                let (x1, y1) = resolvePt("rx", "ry", ["x1", "x"], ["y1", "y"], 200.0, 600.0)
                let (x2, y2) = resolvePt("rx2", "ry2", ["x2"], ["y2"], 200.0, 250.0)
                let ms = (payload["durationMs"] as? NSNumber)?.intValue ?? 300
                ok = (ctrl.runSynthesizeSwipe(x1: x1, y1: y1, x2: x2, y2: y2, durationMs: ms)["ok"] as? Bool) ?? false
            case "text":
                let txt = (payload["text"] as? String) ?? ""
                NodeSnapshotCache.shared.invalidate(forceEvenIfLocked: true)
                VisionEngine.invalidateLiveCachesOnAction()
                ok = (SelfRunnerBridge.synthesizeInputText(txt)["ok"] as? Bool) ?? false
            case "key":
                let key = (payload["key"] as? String) ?? "home"
                NodeSnapshotCache.shared.invalidate(forceEvenIfLocked: true)
                VisionEngine.invalidateLiveCachesOnAction()
                ok = (SelfRunnerBridge.pressHardwareButton(named: key)["ok"] as? Bool) ?? false
            default:
                break
            }
            self?.sendEnvelope(type: "cmd.ack", id: msgId, payload: ["ok": ok, "action": action])
        }
    }

    // MARK: - 按需双档位屏幕流推送（60s 租约自动停流，无人观看时 0% 截屏损耗）

    private func startOrRenewScreenStream(mode: String, format: String, leaseSeconds: TimeInterval) {
        lock.lock()
        let modeChanged = (screenStreamMode != mode || screenStreamFormat != format)
        screenStreamMode = mode
        screenStreamFormat = format
        screenStreamExpireTime = ProcessInfo.processInfo.systemUptime + leaseSeconds
        let needNewTimer = (screenStreamTimer == nil || modeChanged)
        let oldTimer = needNewTimer ? screenStreamTimer : nil
        if needNewTimer { screenStreamTimer = nil }
        lock.unlock()

        guard needNewTimer else { return }
        oldTimer?.cancel()

        let interval: TimeInterval = (mode == "control") ? 0.22 : 0.75
        let quality: Double = (mode == "control") ? 0.56 : 0.32

        let timer = DispatchSource.makeTimerSource(queue: streamQueue)
        timer.schedule(deadline: .now() + 0.05, repeating: interval)
        timer.setEventHandler { [weak self] in
            guard let self = self else { return }
            self.lock.lock()
            let expired = ProcessInfo.processInfo.systemUptime > self.screenStreamExpireTime
            if expired {
                self.lock.unlock()
                self.stopScreenStream()
                return
            }
            // 背压跳帧锁：若上一帧还在网络层发送队列中未发完，立即跳过本帧，彻底防止弱网 4G/跨国链路积压数百帧撑爆 2GB RAM！
            if self.isScreenFrameInFlight {
                self.lock.unlock()
                return
            }
            let fmt = self.screenStreamFormat
            let curMode = self.screenStreamMode
            let task = self.wsTask
            self.isScreenFrameInFlight = true
            self.lock.unlock()

            let releaseFlight = { [weak self] in
                guard let self = self else { return }
                self.lock.lock()
                self.isScreenFrameInFlight = false
                self.lock.unlock()
            }

            autoreleasepool {
                guard let task = task,
                      let jpeg = try? SelfRunnerBridge.captureScreenshotJPEG(quality: quality) else {
                    releaseFlight()
                    return
                }
                let mapper = CoordinateMapper.current()
                let w16 = UInt16(clamping: Int(mapper.screenWidthPt.rounded()))
                let h16 = UInt16(clamping: Int(mapper.screenHeightPt.rounded()))

                if fmt == "json" {
                    self.sendEnvelope(
                        type: "screen.frame",
                        payload: [
                            "mode": curMode,
                            "widthPt": Int(w16),
                            "heightPt": Int(h16),
                            "jpegBase64": jpeg.base64EncodedString()
                        ],
                        completion: { _ in releaseFlight() }
                    )
                } else {
                    // 16 字节紧凑二进制帧头: "IAJS" (4B) + frameType=1 (1B) + mode(1=wall,2=ctrl) + widthPt BE (2B) + heightPt BE (2B) + 6B reserved
                    var packet = Data(capacity: 16 + jpeg.count)
                    packet.append(contentsOf: [0x49, 0x41, 0x4A, 0x53]) // "IAJS"
                    packet.append(1)
                    packet.append(curMode == "control" ? 2 : 1)
                    packet.append(UInt8((w16 >> 8) & 0xFF))
                    packet.append(UInt8(w16 & 0xFF))
                    packet.append(UInt8((h16 >> 8) & 0xFF))
                    packet.append(UInt8(h16 & 0xFF))
                    packet.append(contentsOf: [0, 0, 0, 0, 0, 0])
                    packet.append(jpeg)
                    task.send(.data(packet)) { [weak self] err in
                        releaseFlight()
                        if err != nil {
                            self?.scheduleReconnectIfNeeded(failedTask: task)
                        }
                    }
                }
            }
        }
        timer.resume()
        screenStreamTimer = timer
    }

    private func stopScreenStream() {
        screenStreamTimer?.cancel()
        screenStreamTimer = nil
    }

    // MARK: - 供 JS 脚本调用的云端能力（参数读取、事件上报、遇到滑块验证码挂起请求人工接管）

    func taskConfigOverrideDictionary() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        return currentTaskConfigOverride
    }

    private func currentTaskIdSnapshot() -> String {
        lock.lock()
        defer { lock.unlock() }
        return _activeTaskIdSnapshot
    }

    func reportCustomEvent(eventName: String, data: [String: Any]) {
        sendEnvelope(type: "agent.event", payload: [
            "taskId": currentTaskIdSnapshot(),
            "event": eventName,
            "data": data
        ])
    }

    /// 脚本遇到验证码/二次验证时挂起当前线程，向中控推送快照并等待人工处理完成信号 (human.resume)
    func waitForHumanIntervention(reason: String, timeoutMs: Int, runtime: JSRuntime) -> Bool {
        let ticket = HumanWaitTicket()
        lock.lock()
        let prevTicket = activeHumanTicket
        activeHumanTicket = ticket
        _waitingHumanSnapshot = true
        _humanReasonSnapshot = reason
        let curTask = _activeTaskIdSnapshot
        lock.unlock()
        // 取消旧等待时明确传 false，避免与新请求串值
        prevTicket?.resolve(false)

        DispatchQueue.main.async {
            self.isWaitingForHuman = true
            self.humanWaitReason = reason
        }
        appController?.keepAliveManager.updateStatusBanner("等待人工: \(reason)")
        LogStore.shared.warn("[人工接管] 脚本已挂起等待协助: \(reason)")

        let shotB64 = (try? SelfRunnerBridge.captureScreenshotJPEG(quality: 0.45))?.base64EncodedString() ?? ""
        sendEnvelope(type: "human.required", payload: [
            "taskId": curTask,
            "reason": reason,
            "timeoutMs": timeoutMs,
            "screenshotBase64": shotB64
        ])

        let maxWaitSec = Double(max(1000, timeoutMs)) / 1000.0
        let deadline = Date().addingTimeInterval(maxWaitSec)
        var resumed = false

        while !runtime.isCancelled && Date() < deadline {
            if ticket.sem.wait(timeout: .now() + 0.25) == .success {
                resumed = ticket.result()
                break
            }
        }

        lock.lock()
        if activeHumanTicket === ticket {
            activeHumanTicket = nil
            _waitingHumanSnapshot = false
            _humanReasonSnapshot = ""
        }
        lock.unlock()

        DispatchQueue.main.async {
            self.isWaitingForHuman = false
            self.humanWaitReason = ""
        }
        appController?.keepAliveManager.updateStatusBanner(runtime.activeScriptName.isEmpty ? "执行中" : runtime.activeScriptName)
        return resumed && !runtime.isCancelled
    }

    func resumeHumanIntervention(approved: Bool = true) {
        lock.lock()
        let ticket = activeHumanTicket
        lock.unlock()
        ticket?.resolve(approved)
        if ticket != nil {
            LogStore.shared.info("[人工接管] 已收到恢复指令 (approved=\(approved))，脚本继续运行")
        }
    }

    func updateConfiguration(serverURL: String?, token: String?, alias: String?, tags: String?, autoConnect: Bool?) {
        lock.lock()
        if let u = serverURL { _serverURLSnapshot = u }
        if let t = token { _tokenSnapshot = t }
        if let a = alias { _aliasSnapshot = a }
        if let g = tags { _tagsSnapshot = g }
        lock.unlock()
        DispatchQueue.main.async {
            if let u = serverURL { self.serverURL = u }
            if let t = token { self.token = t }
            if let a = alias { self.deviceAlias = a }
            if let g = tags { self.groupTags = g }
            if let ac = autoConnect { self.autoConnect = ac }
        }
    }

    func statusDictionary() -> [String: Any] {
        lock.lock()
        let srvSnap = _serverURLSnapshot
        let aliasSnap = _aliasSnapshot
        let tagsSnap = _tagsSnapshot
        let taskSnap = _activeTaskIdSnapshot
        let waitSnap = _waitingHumanSnapshot
        let reasonSnap = _humanReasonSnapshot
        let taskExists = (wsTask != nil)
        let openedSnap = isSocketOpen
        let attemptSnap = reconnectAttempt
        lock.unlock()

        let stateStr: String
        if taskExists && openedSnap && attemptSnap == 0 {
            stateStr = "connected"
        } else if taskExists && !openedSnap && attemptSnap == 0 {
            stateStr = "connecting"
        } else if attemptSnap > 0 {
            stateStr = "reconnecting(\(attemptSnap))"
        } else {
            stateStr = "disconnected"
        }
        return [
            "deviceId": deviceId,
            "state": stateStr,
            "connected": taskExists && openedSnap && attemptSnap == 0,
            "serverURL": srvSnap,
            "alias": aliasSnap,
            "tags": tagsSnap,
            "autoConnect": autoConnect,
            "activeTaskId": taskSnap,
            "waitingHuman": waitSnap,
            "humanReason": reasonSnap
        ]
    }
}

private final class CloudSocketDelegateProxy: NSObject, URLSessionWebSocketDelegate {
    private weak var owner: CloudAgent?
    init(owner: CloudAgent) {
        self.owner = owner
    }
    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        owner?.urlSession(session, webSocketTask: webSocketTask, didOpenWithProtocol: `protocol`)
    }
    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        owner?.urlSession(session, webSocketTask: webSocketTask, didCloseWith: closeCode, reason: reason)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        owner?.urlSession(session, task: task, didCompleteWithError: error)
    }
}

extension CloudAgent: URLSessionWebSocketDelegate {
    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        guard currentSocketTask() === webSocketTask else { return }
        lock.lock()
        reconnectAttempt = 0
        isSocketOpen = true
        lastPongUptime = ProcessInfo.processInfo.systemUptime
        let srvSnap = _serverURLSnapshot
        lock.unlock()

        let derivedPkgBase = PackageStore.normalizeServerHTTPBase(srvSnap)
        DispatchQueue.main.async {
            self.state = .connected
            if let store = self.appController?.packageStore, !derivedPkgBase.isEmpty {
                if store.packageServerBaseURL.isEmpty || store.packageServerBaseURL == "http://192.168.1.100:9100" {
                    store.packageServerBaseURL = derivedPkgBase
                }
            }
        }
        LogStore.shared.info("已成功连接云控中控服务器: \(srvSnap) (deviceId=\(deviceId))")
        workQueue.async { [weak self] in
            self?.sendRegistrationAndStartTimers()
        }
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        scheduleReconnectIfNeeded(failedTask: webSocketTask)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let ws = task as? URLSessionWebSocketTask, error != nil else { return }
        scheduleReconnectIfNeeded(failedTask: ws)
    }
}
