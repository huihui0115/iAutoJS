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
        didSet { UserDefaults.standard.set(serverURL, forKey: Self.kServerURLKey) }
    }
    @Published var token: String {
        didSet { UserDefaults.standard.set(token, forKey: Self.kTokenKey) }
    }
    @Published var deviceAlias: String {
        didSet { UserDefaults.standard.set(deviceAlias, forKey: Self.kAliasKey) }
    }
    @Published var groupTags: String {
        didSet { UserDefaults.standard.set(groupTags, forKey: Self.kTagsKey) }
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
    private let workQueue = DispatchQueue(label: "com.iautojs.cloudagent", qos: .utility)

    private var urlSession: URLSession?
    private var wsTask: URLSessionWebSocketTask?
    private var shouldStayConnected: Bool = false
    private var reconnectAttempt: Int = 0
    private var reconnectWorkItem: DispatchWorkItem?

    private var heartbeatTimer: DispatchSourceTimer?
    private var logPushTimer: DispatchSourceTimer?
    private var screenStreamTimer: DispatchSourceTimer?
    private var screenStreamExpireTime: TimeInterval = 0
    private var screenStreamMode: String = "wall" // "wall" | "control"
    private var screenStreamFormat: String = "binary" // "binary" | "json"
    private var lastPushedLogSeq: UInt64 = 0

    // 云端下发的当前任务动态配置覆盖字典（赋能 defineConfig 零改代码云端注入参数）
    private var currentTaskConfigOverride: [String: Any] = [:]

    // 人工验证码/风控接管同步信号量
    private var humanResumeSemaphore: DispatchSemaphore?
    private var humanResumeResult: Bool = false

    private static let kServerURLKey = "com.iautojs.cloud.serverURL"
    private static let kTokenKey = "com.iautojs.cloud.token"
    private static let kAliasKey = "com.iautojs.cloud.alias"
    private static let kTagsKey = "com.iautojs.cloud.tags"
    private static let kAutoConnectKey = "com.iautojs.cloud.autoConnect"
    private static let kKeychainAccount = "com.iautojs.device.unique_id"

    override init() {
        self.deviceId = Self.loadOrCreateKeychainDeviceID()
        self.serverURL = UserDefaults.standard.string(forKey: Self.kServerURLKey) ?? ""
        self.token = UserDefaults.standard.string(forKey: Self.kTokenKey) ?? ""
        self.deviceAlias = UserDefaults.standard.string(forKey: Self.kAliasKey) ?? ""
        self.groupTags = UserDefaults.standard.string(forKey: Self.kTagsKey) ?? "TikTok"
        self.autoConnect = UserDefaults.standard.bool(forKey: Self.kAutoConnectKey)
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

    private static func loadOrCreateKeychainDeviceID() -> String {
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
        let trimmedURL = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmedURL),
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
        lock.lock()
        shouldStayConnected = false
        reconnectAttempt = 0
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        lock.unlock()

        stopPeriodicTimers()
        stopScreenStream()
        wsTask?.cancel(with: .goingAway, reason: nil)
        wsTask = nil
        urlSession?.invalidateAndCancel()
        urlSession = nil

        DispatchQueue.main.async {
            self.state = .disconnected
        }
        LogStore.shared.info("已断开云控服务器连接")
    }

    private func openSocket(url: URL) {
        wsTask?.cancel()
        urlSession?.invalidateAndCancel()

        DispatchQueue.main.async {
            self.state = self.reconnectAttempt > 0 ? .reconnecting(self.reconnectAttempt) : .connecting
        }

        let cfg = URLSessionConfiguration.default
        cfg.waitsForConnectivity = false
        cfg.timeoutIntervalForRequest = 20
        let session = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
        var req = URLRequest(url: url)
        req.setValue(deviceId, forHTTPHeaderField: "X-Device-Id")
        if !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        let task = session.webSocketTask(with: req)
        self.urlSession = session
        self.wsTask = task
        task.resume()
        receiveNextMessage(from: task)
    }

    private func scheduleReconnectIfNeeded() {
        stopPeriodicTimers()
        stopScreenStream()

        lock.lock()
        guard shouldStayConnected else {
            lock.unlock()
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
            let raw = self.serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if let url = URL(string: raw) {
                self.openSocket(url: url)
            }
        }
        reconnectWorkItem = item
        lock.unlock()

        DispatchQueue.main.async {
            self.state = .reconnecting(attempt)
        }
        workQueue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    // MARK: - WebSocket 消息收发与标准协议信封 (v1)

    private func receiveNextMessage(from task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self = self, self.wsTask === task else { return }
            switch result {
            case .success(let msg):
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
                self.scheduleReconnectIfNeeded()
            }
        }
    }

    func sendEnvelope(type: String, id: String = UUID().uuidString, payload: [String: Any]) {
        guard let task = wsTask else { return }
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
            return
        }
        task.send(.string(text)) { _ in }
    }

    private func sendRegistrationAndStartTimers() {
        let metrics = DeviceMetricsCache.shared.snapshot
        let health = MemoryAndDeviceMonitor.shared.healthDictionary()
        let tags = groupTags.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }

        let payload: [String: Any] = [
            "deviceId": deviceId,
            "alias": deviceAlias.isEmpty ? metrics.deviceName : deviceAlias,
            "tags": tags,
            "appVersion": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.4.0",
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

        // 1. 15s 心跳遥测 + WebSocket Ping
        let hb = DispatchSource.makeTimerSource(queue: workQueue)
        hb.schedule(deadline: .now() + 15.0, repeating: 15.0)
        hb.setEventHandler { [weak self] in
            guard let self = self else { return }
            self.wsTask?.sendPing { _ in }
            let health = MemoryAndDeviceMonitor.shared.healthDictionary()
            self.sendEnvelope(type: "agent.heartbeat", payload: [
                "jsRunning": self.appController?.jsRuntime.isRunning ?? false,
                "activeScript": self.appController?.jsRuntime.activeScriptName ?? "",
                "taskId": self.currentTaskIdSnapshot(),
                "waitingHuman": self.isWaitingForHuman,
                "statusBanner": self.appController?.keepAliveManager.statusBanner ?? "",
                "driverActive": self.appController?.jsRuntime.driver.isActive ?? false,
                "foregroundApp": SelfRunnerBridge.foregroundApplicationSummary(),
                "health": health
            ])
        }
        hb.resume()
        heartbeatTimer = hb

        // 2. 2.5s 增量批量日志推流（无新日志时 0 流量）
        lastPushedLogSeq = LogStore.shared.snapshot(limit: 1).last?.seq ?? 0
        let lp = DispatchSource.makeTimerSource(queue: workQueue)
        lp.schedule(deadline: .now() + 2.5, repeating: 2.5)
        lp.setEventHandler { [weak self] in
            guard let self = self else { return }
            let (batch, latest) = LogStore.shared.entriesAfter(seq: self.lastPushedLogSeq, limit: 60)
            guard !batch.isEmpty else { return }
            self.lastPushedLogSeq = latest
            let serialized = batch.map {
                ["seq": $0.seq, "ts": $0.timestamp, "level": $0.level, "msg": $0.message] as [String: Any]
            }
            self.sendEnvelope(type: "log.batch", payload: [
                "taskId": self.currentTaskIdSnapshot(),
                "items": serialized
            ])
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
            workQueue.async { [weak self] in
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
                    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    ok = ((try? content.write(to: url, atomically: true, encoding: .utf8)) != nil)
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

        // 1. 如有随包下发的小图模板或模块文件，先落盘到沙盒
        if let files = payload["files"] as? [[String: Any]] {
            for f in files {
                guard let path = f["path"] as? String else { continue }
                if let b64 = f["base64"] as? String {
                    _ = JSFileSystemBridge.writeBase64File(relativePath: path, base64String: b64)
                } else if let text = f["content"] as? String,
                          let url = JSFileSystemBridge.resolveSafeDataURL(path),
                          url != JSFileSystemBridge.dataRootURL {
                    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try? text.write(to: url, atomically: true, encoding: .utf8)
                }
            }
        }

        // 2. 保存云端动态配置覆盖（供脚本内 defineConfig 自动合并）
        let cfgOverride = (payload["config"] as? [String: Any]) ?? [:]
        lock.lock()
        currentTaskConfigOverride = cfgOverride
        lock.unlock()
        DispatchQueue.main.async { self.activeCloudTaskId = taskId }

        // 3. 若指定了加密脚本包编号 packageCode，直接运行（或自动从服务器拉取后运行）该编号脚本包
        if let pkgCode = (payload["packageCode"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !pkgCode.isEmpty {
            let forceUpdate = (payload["forceUpdate"] as? Bool) ?? false
            let hasLocal = ctrl.packageStore.packages.contains { $0.code == pkgCode }
            let serverOverride = payload["packageServerURL"] as? String

            let launchPkg = { [weak self, weak ctrl] in
                guard let self = self, let ctrl = ctrl else { return }
                let startedAt = Date()
                let (started, errMsg) = ctrl.runInstalledPackage(code: pkgCode, overrideUIConfig: cfgOverride) { [weak self] finishedNormally, errorMessage in
                    guard let self = self else { return }
                    let costMs = Int(Date().timeIntervalSince(startedAt) * 1000)
                    self.lock.lock()
                    self.currentTaskConfigOverride = [:]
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
                self.sendEnvelope(type: "task.ack", id: msgId, payload: [
                    "ok": started,
                    "taskId": taskId,
                    "packageCode": pkgCode,
                    "error": errMsg ?? ""
                ])
            }

            if forceUpdate || !hasLocal {
                let fallbackServer = serverOverride ?? self.serverURL
                ctrl.packageStore.downloadAndInstallPackage(byCode: pkgCode, serverBaseOverride: fallbackServer) { ok, dlMsg in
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

        // 4. 解析要执行的单文件脚本源码（支持内联 code 或指定本机已保存的 scriptName）
        var resolvedCode = (payload["code"] as? String) ?? ""
        if resolvedCode.isEmpty, let scriptName = payload["scriptName"] as? String {
            resolvedCode = ctrl.scriptStore.scripts.first(where: { $0.name == scriptName || $0.id == scriptName })?.code ?? ""
        }
        guard !resolvedCode.isEmpty else {
            sendEnvelope(type: "task.ack", id: msgId, payload: ["ok": false, "taskId": taskId, "error": "未提供可执行脚本源码"])
            return
        }

        if payload["saveToLibrary"] as? Bool == true {
            ctrl.scriptStore.upsertScript(id: nil, name: name, code: resolvedCode)
        }

        let startedAt = Date()
        let started = ctrl.runScript(code: resolvedCode, name: name) { [weak self] finishedNormally, errorMessage in
            guard let self = self else { return }
            let costMs = Int(Date().timeIntervalSince(startedAt) * 1000)
            self.lock.lock()
            self.currentTaskConfigOverride = [:]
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

        sendEnvelope(type: "task.ack", id: msgId, payload: ["ok": started, "taskId": taskId])
    }

    private func handleRemoteTouchCommand(msgId: String, payload: [String: Any]) {
        guard let ctrl = appController else { return }
        let action = (payload["action"] as? String) ?? "tap"
        let mapper = CoordinateMapper.current()

        // 同时支持归一化坐标 (rx, ry: 0.0~1.0) 与绝对逻辑点 (x, y)
        let resolvePt: (String, String, Double, Double) -> (Double, Double) = { normKeyX, normKeyY, fallbackX, fallbackY in
            if let rx = (payload[normKeyX] as? NSNumber)?.doubleValue,
               let ry = (payload[normKeyY] as? NSNumber)?.doubleValue {
                let pt = mapper.normToPt(nx: rx, ny: ry)
                return (Double(pt.x), Double(pt.y))
            }
            let x = (payload[fallbackX == 0 ? "x" : "x2"] as? NSNumber)?.doubleValue ?? fallbackX
            let y = (payload[fallbackY == 0 ? "y" : "y2"] as? NSNumber)?.doubleValue ?? fallbackY
            return (x, y)
        }

        workQueue.async { [weak self] in
            var ok = false
            switch action {
            case "tap":
                let (x, y) = resolvePt("rx", "ry", 0, 0)
                let ms = (payload["durationMs"] as? NSNumber)?.intValue ?? 45
                ok = (ctrl.runSynthesizeTap(x: x, y: y, durationMs: ms)["ok"] as? Bool) ?? false
            case "swipe":
                let (x1, y1) = resolvePt("rx", "ry", 0, 0)
                let (x2, y2) = resolvePt("rx2", "ry2", 1, 1)
                let ms = (payload["durationMs"] as? NSNumber)?.intValue ?? 300
                ok = (ctrl.runSynthesizeSwipe(x1: x1, y1: y1, x2: x2, y2: y2, durationMs: ms)["ok"] as? Bool) ?? false
            case "text":
                let txt = (payload["text"] as? String) ?? ""
                ok = (SelfRunnerBridge.synthesizeInputText(txt)["ok"] as? Bool) ?? false
            case "key":
                let key = (payload["key"] as? String) ?? "home"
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
        lock.unlock()

        guard needNewTimer else { return }
        screenStreamTimer?.cancel()

        let interval: TimeInterval = (mode == "control") ? 0.22 : 0.75
        let quality: Double = (mode == "control") ? 0.56 : 0.32

        let timer = DispatchSource.makeTimerSource(queue: workQueue)
        timer.schedule(deadline: .now() + 0.05, repeating: interval)
        timer.setEventHandler { [weak self] in
            guard let self = self else { return }
            self.lock.lock()
            let expired = ProcessInfo.processInfo.systemUptime > self.screenStreamExpireTime
            let fmt = self.screenStreamFormat
            let curMode = self.screenStreamMode
            self.lock.unlock()

            if expired {
                self.stopScreenStream()
                return
            }

            autoreleasepool {
                guard let task = self.wsTask,
                      let jpeg = try? SelfRunnerBridge.captureScreenshotJPEG(quality: quality) else {
                    return
                }
                let mapper = CoordinateMapper.current()
                let w16 = UInt16(clamping: Int(mapper.screenWidthPt.rounded()))
                let h16 = UInt16(clamping: Int(mapper.screenHeightPt.rounded()))

                if fmt == "json" {
                    self.sendEnvelope(type: "screen.frame", payload: [
                        "mode": curMode,
                        "widthPt": Int(w16),
                        "heightPt": Int(h16),
                        "jpegBase64": jpeg.base64EncodedString()
                    ])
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
                    task.send(.data(packet)) { _ in }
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
        activeCloudTaskId
    }

    func reportCustomEvent(eventName: String, data: [String: Any]) {
        sendEnvelope(type: "agent.event", payload: [
            "taskId": activeCloudTaskId,
            "event": eventName,
            "data": data
        ])
    }

    /// 脚本遇到验证码/二次验证时挂起当前线程，向中控推送快照并等待人工处理完成信号 (human.resume)
    func waitForHumanIntervention(reason: String, timeoutMs: Int, runtime: JSRuntime) -> Bool {
        let sem = DispatchSemaphore(value: 0)
        lock.lock()
        humanResumeSemaphore = sem
        humanResumeResult = false
        lock.unlock()

        DispatchQueue.main.async {
            self.isWaitingForHuman = true
            self.humanWaitReason = reason
        }
        appController?.keepAliveManager.updateStatusBanner("等待人工: \(reason)")
        LogStore.shared.warn("[人工接管] 脚本已挂起等待协助: \(reason)")

        let shotB64 = (try? SelfRunnerBridge.captureScreenshotJPEG(quality: 0.45))?.base64EncodedString() ?? ""
        sendEnvelope(type: "human.required", payload: [
            "taskId": activeCloudTaskId,
            "reason": reason,
            "timeoutMs": timeoutMs,
            "screenshotBase64": shotB64
        ])

        let maxWaitSec = Double(max(1000, timeoutMs)) / 1000.0
        let deadline = Date().addingTimeInterval(maxWaitSec)
        var resumed = false

        while !runtime.isCancelled && Date() < deadline {
            if sem.wait(timeout: .now() + 0.25) == .success {
                lock.lock()
                resumed = humanResumeResult
                lock.unlock()
                break
            }
        }

        lock.lock()
        humanResumeSemaphore = nil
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
        humanResumeResult = approved
        let sem = humanResumeSemaphore
        lock.unlock()
        sem?.signal()
        if sem != nil {
            LogStore.shared.info("[人工接管] 已收到恢复指令 (approved=\(approved))，脚本继续运行")
        }
    }

    func updateConfiguration(serverURL: String?, token: String?, alias: String?, tags: String?, autoConnect: Bool?) {
        DispatchQueue.main.async {
            if let u = serverURL { self.serverURL = u }
            if let t = token { self.token = t }
            if let a = alias { self.deviceAlias = a }
            if let g = tags { self.groupTags = g }
            if let ac = autoConnect { self.autoConnect = ac }
        }
    }

    func statusDictionary() -> [String: Any] {
        let stateStr: String
        switch state {
        case .disconnected: stateStr = "disconnected"
        case .connecting: stateStr = "connecting"
        case .connected: stateStr = "connected"
        case .reconnecting(let n): stateStr = "reconnecting(\(n))"
        }
        return [
            "deviceId": deviceId,
            "state": stateStr,
            "connected": state == .connected,
            "serverURL": serverURL,
            "alias": deviceAlias,
            "tags": groupTags,
            "autoConnect": autoConnect,
            "activeTaskId": activeCloudTaskId,
            "waitingHuman": isWaitingForHuman,
            "humanReason": humanWaitReason
        ]
    }
}

extension CloudAgent: URLSessionWebSocketDelegate {
    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        guard self.wsTask === webSocketTask else { return }
        lock.lock()
        reconnectAttempt = 0
        lock.unlock()

        DispatchQueue.main.async {
            self.state = .connected
        }
        LogStore.shared.info("已成功连接云控中控服务器: \(serverURL) (deviceId=\(deviceId))")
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
        guard self.wsTask === webSocketTask else { return }
        scheduleReconnectIfNeeded()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let ws = self.wsTask, ws === task, error != nil else { return }
        scheduleReconnectIfNeeded()
    }
}
