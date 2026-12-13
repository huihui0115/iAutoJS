//
//  LocalServer.swift
//  iAutoJS v0.4.0 零第三方依赖并发 HTTP 服务与内置全功能 Web Studio
//  （并发 Worker 路由防阻塞 / 实时投屏 / 原生节点拾取器 / 框选一键截小图模板 / Accelerate 找图测试 / 云控配置 / 多脚本 IDE）
//

import Combine
import Foundation
import Network

final class LocalServer: ObservableObject {
    @Published private(set) var isListening: Bool = false
    @Published private(set) var port: UInt16 = 8900

    private var listener: NWListener?
    private let ioQueue = DispatchQueue(label: "com.iautojs.httpserver.io", qos: .userInitiated)
    private let workerQueue = DispatchQueue(label: "com.iautojs.httpserver.worker", qos: .userInitiated, attributes: .concurrent)
    private unowned let controller: AppController

    init(controller: AppController, port: UInt16 = 8900) {
        self.controller = controller
        self.port = port
    }

    func start() {
        guard listener == nil else { return }
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            LogStore.shared.error("无效的 HTTP 端口: \(port)")
            return
        }

        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let newListener = try NWListener(using: params, on: nwPort)
            newListener.stateUpdateHandler = { [weak self] state in
                guard let self = self else { return }
                switch state {
                case .ready:
                    DispatchQueue.main.async { self.isListening = true }
                    let ip = SelfRunnerBridge.localWiFiIPAddress()
                    LogStore.shared.info("iAutoJS Web Studio v0.5.0 已启动: http://\(ip):\(self.port)")
                case .failed(let err):
                    DispatchQueue.main.async { self.isListening = false }
                    LogStore.shared.error("HTTP 服务启动失败: \(err.localizedDescription)")
                case .cancelled:
                    DispatchQueue.main.async { self.isListening = false }
                default:
                    break
                }
            }
            newListener.newConnectionHandler = { [weak self] conn in
                self?.handleConnection(conn)
            }
            newListener.start(queue: ioQueue)
            self.listener = newListener
        } catch {
            LogStore.shared.error("创建 NWListener 异常: \(error.localizedDescription)")
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        DispatchQueue.main.async { self.isListening = false }
    }

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: ioQueue)
        // 30s 半开空闲连接自动清理保护，防止异常客户端占用 socket 句柄
        let timeoutWork = DispatchWorkItem { [weak connection] in
            connection?.cancel()
        }
        ioQueue.asyncAfter(deadline: .now() + 30.0, execute: timeoutWork)
        receiveLoop(connection: connection, buffer: Data(), parsedHeader: nil, timeoutWork: timeoutWork)
    }

    private struct ParsedHTTPHeader {
        let text: String
        let bodyStartOffset: Int
        let contentLength: Int
    }

    private func receiveLoop(
        connection: NWConnection,
        buffer: Data,
        parsedHeader: ParsedHTTPHeader?,
        timeoutWork: DispatchWorkItem
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self else {
                timeoutWork.cancel()
                connection.cancel()
                return
            }
            if error != nil {
                timeoutWork.cancel()
                connection.cancel()
                return
            }

            var nextBuffer = buffer
            if let data = data {
                nextBuffer.append(data)
            }

            if nextBuffer.count > 8 * 1024 * 1024 {
                timeoutWork.cancel()
                self.sendResponse(connection: connection, status: "413 Payload Too Large", contentType: "text/plain; charset=utf-8", body: Data("请求体过大".utf8))
                return
            }

            var headerInfo = parsedHeader
            if headerInfo == nil {
                let sep = Data("\r\n\r\n".utf8)
                if let headerRange = nextBuffer.range(of: sep) {
                    let headerData = nextBuffer[..<headerRange.lowerBound]
                    let headerText = String(data: headerData, encoding: .utf8) ?? ""
                    let cl = self.parseContentLength(headerText)
                    headerInfo = ParsedHTTPHeader(
                        text: headerText,
                        bodyStartOffset: headerRange.upperBound,
                        contentLength: cl
                    )
                }
            }

            if let h = headerInfo {
                let receivedBodyCount = nextBuffer.count - h.bodyStartOffset
                if receivedBodyCount >= h.contentLength || isComplete {
                    timeoutWork.cancel()
                    let bodyEnd = min(nextBuffer.count, h.bodyStartOffset + h.contentLength)
                    let bodySlice = Data(nextBuffer[h.bodyStartOffset..<bodyEnd])
                    let headerText = h.text
                    // 派发至并发工作池处理路由，确保 /api/js/stop 与 /api/status 永不被长耗时 eval/ocr 阻塞！
                    self.workerQueue.async { [weak self] in
                        self?.routeRequest(connection: connection, headerText: headerText, bodyData: bodySlice)
                    }
                    return
                }
            }

            if isComplete {
                timeoutWork.cancel()
                connection.cancel()
            } else {
                self.receiveLoop(connection: connection, buffer: nextBuffer, parsedHeader: headerInfo, timeoutWork: timeoutWork)
            }
        }
    }

    private func parseContentLength(_ headerText: String) -> Int {
        for line in headerText.components(separatedBy: "\r\n") {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2 && parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "content-length" {
                return max(0, Int(parts[1].trimmingCharacters(in: .whitespaces)) ?? 0)
            }
        }
        return 0
    }

    private func parseQueryParams(_ rawPath: String) -> [String: String] {
        guard let qIndex = rawPath.firstIndex(of: "?") else { return [:] }
        let query = String(rawPath[rawPath.index(after: qIndex)...])
        var map: [String: String] = [:]
        for pair in query.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            if kv.count == 2 {
                let k = String(kv[0]).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String(kv[0])
                let v = String(kv[1]).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String(kv[1])
                map[k] = v
            }
        }
        return map
    }

    private func routeRequest(connection: NWConnection, headerText: String, bodyData: Data) {
        let firstLine = headerText.components(separatedBy: "\r\n").first ?? ""
        let parts = firstLine.split(separator: " ")
        let method = parts.count > 0 ? String(parts[0]).uppercased() : "GET"
        let rawPath = parts.count > 1 ? String(parts[1]) : "/"
        let rawRoute = rawPath.split(separator: "?").first.map(String.init) ?? "/"
        let path = rawRoute.removingPercentEncoding ?? rawRoute
        let query = parseQueryParams(rawPath)

        if method == "OPTIONS" {
            sendResponse(connection: connection, status: "204 No Content", contentType: "text/plain", body: Data())
            return
        }

        let jsonBody = (try? JSONSerialization.jsonObject(with: bodyData)) as? [String: Any]

        switch (method, path) {
        case ("GET", "/"):
            sendResponse(connection: connection, status: "200 OK", contentType: "text/html; charset=utf-8", body: Data(Self.studioHTML.utf8))
        case ("GET", "/api/status"):
            sendJSON(connection: connection, object: controller.buildStatusDictionary())
        case ("GET", "/api/health"):
            sendJSON(connection: connection, object: ["ok": true, "health": MemoryAndDeviceMonitor.shared.healthDictionary()])
        case ("POST", "/api/health/gc"):
            MemoryAndDeviceMonitor.shared.performMemoryRelief(reason: "HTTP API 手动请求内存清理")
            sendJSON(connection: connection, object: ["ok": true, "health": MemoryAndDeviceMonitor.shared.healthDictionary()])
        case ("GET", "/api/logs"):
            let limit = Int(query["limit"] ?? "250") ?? 250
            let logs = LogStore.shared.snapshot(limit: max(10, min(500, limit))).map {
                ["seq": $0.seq, "id": $0.id, "timestamp": $0.timestamp, "level": $0.level, "message": $0.message] as [String: Any]
            }
            sendJSON(connection: connection, object: ["ok": true, "logs": logs])
        case ("POST", "/api/logs/clear"):
            LogStore.shared.clear()
            sendJSON(connection: connection, object: ["ok": true])

        // 探针与激活握手路由（100% 向下兼容激活器）
        case ("POST", "/api/probe/ddi"):
            let res = controller.runDDIScan()
            sendJSON(connection: connection, object: ["ok": true, "items": res])
        case ("POST", "/api/probe/xctest"):
            let uuid = jsonBody?["sessionUUID"] as? String
            let res = controller.runXCTestLoadProbe(sessionUUID: uuid)
            sendJSON(connection: connection, object: res)
        case ("POST", "/api/probe/session"):
            let res = controller.runDaemonSessionProbe()
            sendJSON(connection: connection, object: res)
        case ("POST", "/api/probe/enable-automation"):
            let res = controller.runEnableAutomationMode()
            sendJSON(connection: connection, object: res)
        case ("POST", "/api/probe/methods"):
            let clsName = (jsonBody?["className"] as? String) ?? "XCAXClient_iOS"
            let res = SelfRunnerBridge.inspectMethods(className: clsName)
            sendJSON(connection: connection, object: res)

        // 实时画面、节点树、OCR、取色、框选截小图模板与 Accelerate 找图测试
        case ("GET", "/api/nodes"):
            let maxDepth = Int(query["maxDepth"] ?? "28") ?? 28
            let maxNodes = Int(query["maxNodes"] ?? "600") ?? 600
            let maxChildren = Int(query["maxChildren"] ?? "80") ?? 80
            let includeSB = (query["sb"] ?? "1") != "0"
            let res = SelfRunnerBridge.dumpForegroundNodes(
                maxDepth: maxDepth,
                maxNodes: maxNodes,
                maxChildren: maxChildren,
                includeSpringBoard: includeSB
            )
            sendJSON(connection: connection, object: res)
        case ("GET", "/api/screenshot"):
            let q = Double(query["q"] ?? "0.62") ?? 0.62
            do {
                let data = try SelfRunnerBridge.captureScreenshotJPEG(quality: q)
                sendResponse(connection: connection, status: "200 OK", contentType: "image/jpeg", body: data)
            } catch {
                sendJSON(connection: connection, status: "503 Service Unavailable", object: ["ok": false, "error": error.localizedDescription])
            }
        case ("POST", "/api/ocr"):
            var region: NodeRect?
            if let arr = jsonBody?["region"] as? [NSNumber], arr.count >= 4 {
                region = NodeRect(x: arr[0].doubleValue, y: arr[1].doubleValue, width: arr[2].doubleValue, height: arr[3].doubleValue)
            }
            let fast = jsonBody?["fast"] as? Bool
            let colorHex = jsonBody?["color"] as? String
            let tol = (jsonBody?["tolerance"] as? NSNumber)?.intValue ?? 38
            let t0 = Date()
            let items = VisionEngine.recognizeText(regionPt: region, fastOverride: fast, colorFilterHex: colorHex, colorTolerance: tol).map { $0.toDictionary() }
            let costMs = Int(Date().timeIntervalSince(t0) * 1000)
            sendJSON(connection: connection, object: ["ok": true, "costMs": costMs, "count": items.count, "items": items])
        case ("POST", "/api/color"):
            let x = (jsonBody?["x"] as? NSNumber)?.doubleValue ?? 0
            let y = (jsonBody?["y"] as? NSNumber)?.doubleValue ?? 0
            let hex = VisionEngine.getColorAtPt(x: x, y: y)
            sendJSON(connection: connection, object: ["ok": !hex.isEmpty, "x": x, "y": y, "hex": hex])
        case ("POST", "/api/vision/crop-template"):
            let rawName = ((jsonBody?["name"] as? String) ?? "tpl_\(Int(Date().timeIntervalSince1970)).png").trimmingCharacters(in: .whitespacesAndNewlines)
            let safeName = rawName.hasSuffix(".png") ? rawName : "\(rawName).png"
            let relPath = safeName.contains("/") ? safeName : "templates/\(safeName)"
            var region: NodeRect?
            if let arr = jsonBody?["region"] as? [NSNumber], arr.count >= 4 {
                region = NodeRect(x: arr[0].doubleValue, y: arr[1].doubleValue, width: arr[2].doubleValue, height: arr[3].doubleValue)
            }
            let res = VisionEngine.saveScreenshot(relativePath: relPath, regionPt: region, quality: 1.0)
            sendJSON(connection: connection, object: res)
        case ("POST", "/api/vision/find-image"):
            let tpl = (jsonBody?["template"] as? String) ?? ""
            let threshold = (jsonBody?["threshold"] as? NSNumber)?.doubleValue ?? 0.82
            let limit = (jsonBody?["limit"] as? NSNumber)?.intValue ?? 5
            let multiScale = (jsonBody?["multiScale"] as? Bool) ?? true
            var region: NodeRect?
            if let arr = jsonBody?["region"] as? [NSNumber], arr.count >= 4 {
                region = NodeRect(x: arr[0].doubleValue, y: arr[1].doubleValue, width: arr[2].doubleValue, height: arr[3].doubleValue)
            }
            let t0 = Date()
            let hits = VisionEngine.findImages(
                templatePath: tpl,
                regionPt: region,
                threshold: threshold,
                maxResults: max(1, limit),
                multiScale: multiScale
            ).map { $0.toDictionary() }
            let costMs = Int(Date().timeIntervalSince(t0) * 1000)
            sendJSON(connection: connection, object: ["ok": true, "costMs": costMs, "count": hits.count, "matches": hits])

        // 远程触控、输入与应用控制
        case ("POST", "/api/action/tap"):
            let x = (jsonBody?["x"] as? NSNumber)?.doubleValue ?? 200.0
            let y = (jsonBody?["y"] as? NSNumber)?.doubleValue ?? 400.0
            let ms = (jsonBody?["durationMs"] as? NSNumber)?.intValue ?? 40
            let res = controller.runSynthesizeTap(x: x, y: y, durationMs: ms)
            sendJSON(connection: connection, object: res)
        case ("POST", "/api/action/swipe"):
            let x1 = (jsonBody?["x1"] as? NSNumber)?.doubleValue ?? 200.0
            let y1 = (jsonBody?["y1"] as? NSNumber)?.doubleValue ?? 600.0
            let x2 = (jsonBody?["x2"] as? NSNumber)?.doubleValue ?? 200.0
            let y2 = (jsonBody?["y2"] as? NSNumber)?.doubleValue ?? 250.0
            let ms = (jsonBody?["durationMs"] as? NSNumber)?.intValue ?? 320
            let res = controller.runSynthesizeSwipe(x1: x1, y1: y1, x2: x2, y2: y2, durationMs: ms)
            sendJSON(connection: connection, object: res)
        case ("POST", "/api/action/text"):
            let text = (jsonBody?["text"] as? String) ?? ""
            NodeSnapshotCache.shared.invalidate(forceEvenIfLocked: true)
            VisionEngine.invalidateLiveCachesOnAction()
            let res = SelfRunnerBridge.synthesizeInputText(text)
            sendJSON(connection: connection, object: res)
        case ("POST", "/api/action/semantic-click"):
            let uid = (jsonBody?["uid"] as? String) ?? ""
            NodeSnapshotCache.shared.invalidate(forceEvenIfLocked: true)
            VisionEngine.invalidateLiveCachesOnAction()
            let res = SelfRunnerBridge.performSemanticClick(nodeUID: uid)
            sendJSON(connection: connection, object: res)
        case ("POST", "/api/action/key"):
            let key = (jsonBody?["key"] as? String) ?? "home"
            NodeSnapshotCache.shared.invalidate(forceEvenIfLocked: true)
            VisionEngine.invalidateLiveCachesOnAction()
            let res = SelfRunnerBridge.pressHardwareButton(named: key)
            sendJSON(connection: connection, object: res)
        case ("POST", "/api/app/launch"):
            let bid = (jsonBody?["bundleId"] as? String) ?? "com.apple.Preferences"
            NodeSnapshotCache.shared.invalidate(forceEvenIfLocked: true)
            VisionEngine.invalidateLiveCachesOnAction()
            let res = SelfRunnerBridge.launchApplication(bundleID: bid)
            sendJSON(connection: connection, object: res)
        case ("POST", "/api/app/terminate"):
            let bid = (jsonBody?["bundleId"] as? String) ?? ""
            NodeSnapshotCache.shared.invalidate(forceEvenIfLocked: true)
            VisionEngine.invalidateLiveCachesOnAction()
            let res = SelfRunnerBridge.terminateApplication(bundleID: bid)
            sendJSON(connection: connection, object: res)
        case ("POST", "/api/app/open-url"):
            let url = (jsonBody?["url"] as? String) ?? ""
            NodeSnapshotCache.shared.invalidate(forceEvenIfLocked: true)
            VisionEngine.invalidateLiveCachesOnAction()
            let res = SelfRunnerBridge.openURL(url)
            sendJSON(connection: connection, object: res)

        // 脚本仓库管理与热推运行
        case ("GET", "/api/scripts"):
            let list = controller.scriptStore.scripts.map { $0.toDictionary() }
            sendJSON(connection: connection, object: ["ok": true, "scripts": list, "selectedId": controller.scriptStore.selectedScriptId])
        case ("POST", "/api/scripts/save"):
            let id = jsonBody?["id"] as? String
            let name = (jsonBody?["name"] as? String) ?? "script.js"
            let code = (jsonBody?["code"] as? String) ?? ""
            let saved = controller.scriptStore.upsertScript(id: id, name: name, code: code)
            sendJSON(connection: connection, object: ["ok": true, "script": saved.toDictionary()])
        case ("POST", "/api/scripts/delete"):
            if let id = jsonBody?["id"] as? String {
                controller.scriptStore.deleteScript(id: id)
            }
            sendJSON(connection: connection, object: ["ok": true])
        case ("POST", "/api/js/run"):
            let code = (jsonBody?["code"] as? String) ?? String(data: bodyData, encoding: .utf8) ?? ""
            let name = (jsonBody?["name"] as? String) ?? "studio.js"
            let started = controller.runScript(code: code, name: name)
            sendJSON(connection: connection, object: ["ok": started])
        case ("POST", "/api/js/stop"):
            controller.stopAllExecution()
            sendJSON(connection: connection, object: ["ok": true])
        case ("POST", "/api/eval"):
            let expr = (jsonBody?["code"] as? String) ?? String(data: bodyData, encoding: .utf8) ?? ""
            let res = controller.jsRuntime.evaluateQuickExpression(expr)
            sendJSON(connection: connection, object: res)

        // 数据与二进制小图模板文件同步 (供 VS Code 插件 / CLI / MCP / AI 工具读写)
        case ("GET", "/api/fs/list"):
            let sub = query["dir"] ?? ""
            guard let url = JSFileSystemBridge.resolveSafeDataURL(sub) else {
                sendJSON(connection: connection, status: "400 Bad Request", object: ["ok": false, "error": "非法路径"])
                return
            }
            let files = (try? FileManager.default.contentsOfDirectory(atPath: url.path))?.sorted() ?? []
            sendJSON(connection: connection, object: ["ok": true, "dir": sub, "files": files])
        case ("GET", "/api/fs/read"):
            let rel = query["path"] ?? ""
            let fsBridge = JSFileSystemBridge(scriptStore: controller.scriptStore)
            if let content = fsBridge.read(rel) {
                sendJSON(connection: connection, object: ["ok": true, "path": rel, "content": content])
            } else {
                sendJSON(connection: connection, status: "404 Not Found", object: ["ok": false, "error": "文件不存在: \(rel)"])
            }
        case ("GET", "/api/fs/read-base64"):
            let rel = query["path"] ?? ""
            let fsBridge = JSFileSystemBridge(scriptStore: controller.scriptStore)
            if let b64 = fsBridge.readBase64(rel) {
                sendJSON(connection: connection, object: ["ok": true, "path": rel, "base64": b64])
            } else {
                sendJSON(connection: connection, status: "404 Not Found", object: ["ok": false, "error": "文件不存在: \(rel)"])
            }
        case ("POST", "/api/fs/write"):
            let rel = (jsonBody?["path"] as? String) ?? query["path"] ?? ""
            guard let url = JSFileSystemBridge.resolveSafeDataURL(rel), url != JSFileSystemBridge.dataRootURL else {
                sendJSON(connection: connection, status: "400 Bad Request", object: ["ok": false, "error": "非法文件路径"])
                return
            }
            // 支持 base64 二进制直接写入（例如上传 PNG 小图模板）或纯文本 content 写入
            if let b64 = jsonBody?["base64"] as? String {
                let ok = JSFileSystemBridge.writeBase64File(relativePath: rel, base64String: b64)
                sendJSON(connection: connection, status: ok ? "200 OK" : "500 Internal Server Error", object: ["ok": ok, "path": rel])
                return
            }
            let content: String
            if let jsonDict = jsonBody {
                guard let explicitContent = jsonDict["content"] as? String else {
                    sendJSON(connection: connection, status: "400 Bad Request", object: ["ok": false, "error": "缺少 content 或 base64 字段"])
                    return
                }
                content = explicitContent
            } else {
                content = String(data: bodyData, encoding: .utf8) ?? ""
            }
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try content.write(to: url, atomically: true, encoding: .utf8)
                sendJSON(connection: connection, object: ["ok": true, "path": rel, "bytes": content.utf8.count])
            } catch {
                sendJSON(connection: connection, status: "500 Internal Server Error", object: ["ok": false, "error": error.localizedDescription])
            }
        case ("POST", "/api/fs/write-base64"):
            let rel = (jsonBody?["path"] as? String) ?? query["path"] ?? ""
            let b64 = (jsonBody?["base64"] as? String) ?? String(data: bodyData, encoding: .utf8) ?? ""
            let ok = JSFileSystemBridge.writeBase64File(relativePath: rel, base64String: b64)
            sendJSON(connection: connection, status: ok ? "200 OK" : "400 Bad Request", object: ["ok": ok, "path": rel])
        case ("POST", "/api/fs/delete"):
            let rel = (jsonBody?["path"] as? String) ?? query["path"] ?? ""
            let fsBridge = JSFileSystemBridge(scriptStore: controller.scriptStore)
            sendJSON(connection: connection, object: ["ok": fsBridge.remove(rel), "path": rel])
        case ("POST", "/api/album/save"):
            let src = (jsonBody?["source"] as? String) ?? ""
            let sysBridge = JSSystemBridge()
            let ok = sysBridge.saveToAlbum(src)
            sendJSON(connection: connection, object: ["ok": ok])
        case ("POST", "/api/album/clean"):
            let sysBridge = JSSystemBridge()
            let removed = sysBridge.cleanAlbum()
            sendJSON(connection: connection, object: ["ok": true, "removed": removed])

        // 后台保活、画中画、云控集群与免电脑自配对控制
        case ("POST", "/api/keepalive/toggle"):
            let next = (jsonBody?["enabled"] as? Bool) ?? !controller.keepAliveManager.isBackgroundAudioActive
            controller.keepAliveManager.setBackgroundAudioEnabled(next)
            if let loc = jsonBody?["location"] as? Bool {
                controller.keepAliveManager.setLocationKeepAliveEnabled(loc)
            }
            sendJSON(connection: connection, object: [
                "ok": true,
                "keepAliveActive": next,
                "locationKeepAliveActive": controller.keepAliveManager.isLocationKeepAliveActive
            ])
        case ("POST", "/api/pip/toggle"):
            DispatchQueue.main.async { self.controller.keepAliveManager.togglePiP() }
            sendJSON(connection: connection, object: ["ok": true])
        case ("GET", "/api/cloud/status"):
            sendJSON(connection: connection, object: controller.cloudAgent.statusDictionary())
        case ("POST", "/api/cloud/config"):
            controller.cloudAgent.updateConfiguration(
                serverURL: jsonBody?["serverURL"] as? String,
                token: jsonBody?["token"] as? String,
                alias: jsonBody?["alias"] as? String,
                tags: jsonBody?["tags"] as? String,
                autoConnect: jsonBody?["autoConnect"] as? Bool
            )
            if jsonBody?["connectNow"] as? Bool == true {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    self.controller.cloudAgent.connect()
                }
            } else if jsonBody?["disconnectNow"] as? Bool == true {
                controller.cloudAgent.disconnect()
            }
            sendJSON(connection: connection, object: ["ok": true, "cloud": controller.cloudAgent.statusDictionary()])
        case ("POST", "/api/human/resume"):
            let approved = (jsonBody?["approved"] as? Bool) ?? true
            controller.cloudAgent.resumeHumanIntervention(approved: approved)
            sendJSON(connection: connection, object: ["ok": true])

        case ("GET", "/api/pair/status"):
            sendJSON(connection: connection, object: controller.pairingController.statusDictionary())
        case ("POST", "/api/pair/start"):
            controller.pairingController.startSixDigitPairing()
            sendJSON(connection: connection, object: ["ok": true])
        case ("POST", "/api/pair/activate"):
            if let ep = jsonBody?["endpoint"] as? String, !ep.isEmpty {
                controller.pairingController.manualEndpoint = ep
            }
            controller.pairingController.startOnDeviceSelfActivation()
            sendJSON(connection: connection, object: ["ok": true])
        case ("POST", "/api/pair/import"):
            let kind = query["kind"] ?? "rp"
            let ok = controller.pairingController.importPairingFile(data: bodyData, kind: kind)
            sendJSON(connection: connection, object: ["ok": ok])
        case ("POST", "/api/pair/relay-config"):
            let hostIP = (jsonBody?["relayHostIP"] as? String) ?? ""
            let port = (jsonBody?["relayPort"] as? Int) ?? 9101
            controller.pairingController.updateRelayConfig(hostIP: hostIP, port: port)
            if let pkgSrv = (jsonBody?["packageServerURL"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !pkgSrv.isEmpty {
                let currentSrv = controller.packageStore.packageServerBaseURL
                if currentSrv.isEmpty || currentSrv == "http://192.168.1.100:9100" {
                    DispatchQueue.main.async {
                        self.controller.packageStore.packageServerBaseURL = pkgSrv
                    }
                }
            }
            sendJSON(connection: connection, object: [
                "ok": true,
                "relayHostIP": hostIP,
                "relayPort": port,
                "packageServerURL": controller.packageStore.packageServerBaseURL
            ])

        // 加密脚本包管理（按编号下载 / 局域网推送安装 / 参数读取与保存 / 运行）与 VS Code 工程局域网直发调试
        case ("GET", "/api/packages"):
            let pkgs = controller.packageStore.packages.map { $0.toDictionary() }
            sendJSON(connection: connection, object: [
                "ok": true,
                "serverURL": controller.packageStore.packageServerBaseURL,
                "selectedCode": controller.packageStore.selectedPackageCode,
                "packages": pkgs
            ])
        case ("POST", "/api/packages/download"):
            let code = (jsonBody?["code"] as? String) ?? query["code"] ?? ""
            let srv = jsonBody?["serverURL"] as? String
            let sem = DispatchSemaphore(value: 0)
            var dlOk = false
            var dlMsg = ""
            controller.packageStore.downloadAndInstallPackage(byCode: code, serverBaseOverride: srv) { ok, msg in
                dlOk = ok
                dlMsg = msg
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 45.0)
            sendJSON(connection: connection, status: dlOk ? "200 OK" : "400 Bad Request", object: [
                "ok": dlOk,
                "code": code,
                "message": dlMsg
            ])
        case ("POST", "/api/packages/install"):
            guard let bodyDict = jsonBody else {
                sendJSON(connection: connection, status: "400 Bad Request", object: ["ok": false, "error": "需要 JSON 请求体"])
                return
            }
            let (ok, msgOrCode) = controller.packageStore.installPushedPackage(payload: bodyDict)
            sendJSON(connection: connection, status: ok ? "200 OK" : "400 Bad Request", object: [
                "ok": ok,
                "code": ok ? msgOrCode : "",
                "error": ok ? "" : msgOrCode
            ])
        case ("POST", "/api/packages/run"):
            let code = (jsonBody?["code"] as? String) ?? query["code"] ?? controller.packageStore.selectedPackageCode
            let uiCfg = jsonBody?["uiConfig"] as? [String: Any]
            let (started, errMsg) = controller.runInstalledPackage(code: code, overrideUIConfig: uiCfg)
            sendJSON(connection: connection, status: started ? "200 OK" : "409 Conflict", object: [
                "ok": started,
                "code": code,
                "error": errMsg ?? ""
            ])
        case ("POST", "/api/packages/delete"):
            if let code = (jsonBody?["code"] as? String) ?? query["code"], !code.isEmpty {
                controller.packageStore.deletePackage(code: code)
            }
            sendJSON(connection: connection, object: ["ok": true])
        case ("POST", "/api/project/debug-run"):
            guard let bodyDict = jsonBody else {
                sendJSON(connection: connection, status: "400 Bad Request", object: ["ok": false, "error": "需要 JSON 工程载荷"])
                return
            }
            let (started, errMsg) = controller.runDebugProjectPayload(bodyDict)
            sendJSON(connection: connection, status: started ? "200 OK" : "400 Bad Request", object: [
                "ok": started,
                "error": errMsg ?? ""
            ])

        default:
            sendJSON(connection: connection, status: "404 Not Found", object: ["ok": false, "error": "未知路由: \(method) \(path)"])
        }
    }

    private func sendJSON(connection: NWConnection, status: String = "200 OK", object: Any) {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [])) ?? Data("{}".utf8)
        sendResponse(connection: connection, status: status, contentType: "application/json; charset=utf-8", body: data)
    }

    private func sendResponse(connection: NWConnection, status: String, contentType: String, body: Data) {
        let header = [
            "HTTP/1.1 \(status)",
            "Content-Type: \(contentType)",
            "Content-Length: \(body.count)",
            "Cache-Control: no-store",
            "Access-Control-Allow-Origin: *",
            "Access-Control-Allow-Methods: GET, POST, OPTIONS",
            "Access-Control-Allow-Headers: Content-Type, Authorization",
            "Connection: close",
            "",
            ""
        ].joined(separator: "\r\n")

        var packet = Data(header.utf8)
        packet.append(body)
        connection.send(content: packet, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    // MARK: - 内置电脑端专业级三栏可视化 Web Studio v0.5.0 (精准等比画布零裁切 + 框选截小图 + Accelerate 找图 + 节点拾取)
    private static let studioHTML = #"""
<!doctype html>
<html lang="zh-CN">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width,initial-scale=1" />
  <title>iAutoJS Studio v0.5.0 — 原生节点拾取 + 毫秒级找图工作台</title>
  <style>
    :root {
      --bg:#0b0f14; --panel:#131922; --panel2:#0e131a; --bd:#263040;
      --tx:#e6edf3; --sub:#8b98a9; --acc:#2f81f7; --ok:#3fb950; --warn:#d29922; --err:#f85149;
    }
    * { box-sizing:border-box; }
    body { margin:0; background:var(--bg); color:var(--tx); font:13px/1.45 -apple-system,BlinkMacSystemFont,"Segoe UI","PingFang SC",sans-serif; height:100vh; display:flex; flex-direction:column; overflow:hidden; }
    header { height:46px; background:var(--panel); border-bottom:1px solid var(--bd); padding:0 14px; display:flex; align-items:center; justify-content:space-between; gap:10px; flex-shrink:0; }
    .brand { display:flex; align-items:center; gap:8px; font-weight:700; font-size:15px; flex-wrap:wrap; }
    .badge { font-size:11px; padding:2px 8px; border-radius:99px; background:#1f2937; color:var(--sub); font-weight:600; }
    .badge.ok { background:rgba(63,185,80,.16); color:var(--ok); border:1px solid rgba(63,185,80,.35); }
    .badge.err { background:rgba(248,81,73,.16); color:var(--err); border:1px solid rgba(248,81,73,.35); }
    .top-actions { display:flex; align-items:center; gap:6px; flex-wrap:wrap; }
    button, select, input { font:inherit; color:var(--tx); }
    button { background:var(--acc); border:none; border-radius:6px; padding:5px 10px; cursor:pointer; font-weight:600; font-size:12px; }
    button:hover { filter:brightness(1.08); }
    button.sec { background:#1c2432; border:1px solid var(--bd); }
    button.ok { background:#238636; }
    button.danger { background:var(--err); }
    button.active { outline:2px solid #58a6ff; background:#1f3a68; }
    select, input[type="text"] { background:var(--panel2); border:1px solid var(--bd); border-radius:6px; padding:4px 8px; font-size:12px; }

    .workspace { flex:1; display:grid; grid-template-columns: 360px 380px 1fr; gap:1px; background:var(--bd); min-height:0; }
    .col { background:var(--panel); display:flex; flex-direction:column; min-height:0; overflow:hidden; }
    .col-hd { padding:8px 10px; background:var(--panel2); border-bottom:1px solid var(--bd); display:flex; align-items:center; justify-content:space-between; gap:6px; flex-shrink:0; font-weight:600; font-size:12px; }
    .toolbar { padding:6px 10px; border-bottom:1px solid var(--bd); display:flex; flex-wrap:wrap; gap:5px; align-items:center; flex-shrink:0; }

    .screen-stage { flex:1; background:#070a0e; display:flex; align-items:center; justify-content:center; padding:8px; position:relative; min-height:0; overflow:hidden; }
    .canvas-box { position:relative; box-sizing:content-box; line-height:0; border:1px solid var(--bd); border-radius:10px; overflow:hidden; box-shadow:0 8px 24px rgba(0,0,0,.5); flex-shrink:0; }
    #screenImg { display:block; width:100%; height:100%; object-fit:fill; user-select:none; -webkit-user-drag:none; }
    #overlayCanvas { position:absolute; left:0; top:0; width:100%; height:100%; cursor:crosshair; }
    .coord-bar { padding:6px 10px; border-top:1px solid var(--bd); background:var(--panel2); font-family:Consolas,Menlo,monospace; font-size:11px; color:var(--sub); display:flex; justify-content:space-between; align-items:center; flex-shrink:0; }
    .color-chip { display:inline-block; width:11px; height:11px; border-radius:3px; border:1px solid #fff; vertical-align:middle; margin-right:4px; }

    .tree-list { flex:1; overflow:auto; padding:6px; font-family:Consolas,Menlo,monospace; font-size:11.5px; }
    .tree-row { padding:3px 6px; border-radius:4px; cursor:pointer; white-space:nowrap; overflow:hidden; text-overflow:ellipsis; color:#c9d1d9; }
    .tree-row:hover { background:#1d2635; }
    .tree-row.sel { background:#1f3d73; color:#fff; font-weight:600; }
    .tree-type { color:#79c0ff; }
    .tree-txt { color:#a5d6ff; }
    .tree-id { color:#d2a8ff; }
    .inspector { height:255px; border-top:1px solid var(--bd); background:var(--panel2); padding:8px 10px; overflow:auto; flex-shrink:0; display:flex; flex-direction:column; gap:6px; }
    .code-gen { background:#080b10; border:1px solid var(--bd); border-radius:6px; padding:6px 8px; font-family:Consolas,Menlo,monospace; font-size:11.5px; color:#7ee787; word-break:break-all; }
    .kv-table { display:grid; grid-template-columns:72px 1fr; gap:3px 6px; font-size:11.5px; }
    .kv-table b { color:var(--sub); font-weight:500; }

    .editor-wrap { flex:1; display:flex; flex-direction:column; min-height:0; }
    #codeEditor { flex:1; width:100%; background:#080b10; color:#e6edf3; border:none; outline:none; padding:12px; font:13px/1.55 Consolas,Menlo,"JetBrains Mono",monospace; resize:none; tab-size:2; }
    .log-panel { height:225px; border-top:1px solid var(--bd); display:flex; flex-direction:column; background:#07090d; flex-shrink:0; }
    #logBox { flex:1; margin:0; padding:8px 10px; overflow:auto; font:11.5px/1.48 Consolas,Menlo,monospace; white-space:pre-wrap; word-break:break-all; }
    .log-JS { color:#58a6ff; } .log-WARN { color:#e3b341; } .log-ERROR { color:#ff7b72; } .log-INFO { color:#c9d1d9; }

    @media (max-width: 1080px) {
      body { overflow:auto; height:auto; }
      .workspace { grid-template-columns:1fr; height:auto; }
      .screen-stage { min-height:520px; }
      .tree-list { max-height:320px; }
      #codeEditor { min-height:280px; }
    }
  </style>
</head>
<body>
  <header>
    <div class="brand">
      <span>⚡ iAutoJS Studio</span>
      <span class="badge" id="verBadge">v0.5.0</span>
      <span class="badge" id="drvBadge">检测驱动中...</span>
      <span class="badge" id="devBadge">--</span>
      <span class="badge" id="memBadge">RAM --</span>
    </div>
    <div class="top-actions">
      <button class="sec" id="btnKeepAlive" onclick="toggleKeepAlive()">后台保活: 关</button>
      <button class="sec" onclick="togglePiP()">画中画浮窗</button>
      <button class="sec" onclick="selfActivate()">本机免电脑自激活</button>
      <button class="sec" onclick="promptLaunchApp()">启动指定App</button>
    </div>
  </header>

  <div class="workspace">
    <div class="col">
      <div class="col-hd">
        <span>📱 真机画面与交互</span>
        <label style="font-weight:400;color:var(--sub);cursor:pointer;">
          <input type="checkbox" id="chkLive" onchange="toggleLiveStream()" /> 实时流
        </label>
      </div>
      <div class="toolbar">
        <button id="modeInspect" class="sec active" onclick="setMode('inspect')">🎯 拾取</button>
        <button id="modeControl" class="sec" onclick="setMode('control')">👆 控屏</button>
        <button id="modeColor" class="sec" onclick="setMode('color')">🎨 取色</button>
        <button id="modeCrop" class="sec" onclick="setMode('crop')" title="在画面上拖拽框选小图图标保存为找图模板">✂️ 截小图</button>
        <button onclick="refreshSnapshotAndTree()">刷新</button>
      </div>
      <div class="screen-stage">
        <div class="canvas-box">
          <img id="screenImg" alt="点击『刷新』获取真机实时画面" onload="syncCanvasSize()" />
          <canvas id="overlayCanvas"></canvas>
        </div>
      </div>
      <div class="toolbar" style="border-top:1px solid var(--bd);border-bottom:none;justify-content:space-between;">
        <div style="display:flex;gap:4px;">
          <button class="sec" onclick="pressKey('home')">Home</button>
          <button class="sec" onclick="pressKey('volumeUp')">音量+</button>
          <button class="sec" onclick="pressKey('lock')">锁屏</button>
        </div>
        <div style="display:flex;gap:4px;flex:1;justify-content:flex-end;">
          <input type="text" id="quickText" placeholder="输入文字发送到手机..." style="width:135px;" onkeydown="if(event.key==='Enter')sendQuickText()" />
          <button class="sec" onclick="sendQuickText()">发送</button>
        </div>
      </div>
      <div class="coord-bar">
        <span id="coordInfo">坐标: (--, --) pt</span>
        <span id="colorInfo"></span>
      </div>
    </div>

    <div class="col">
      <div class="col-hd">
        <span>🌲 原生节点树 (<span id="nodeCount">0</span>)</span>
        <div style="display:flex;gap:4px;">
          <button class="sec" onclick="testFindImagePrompt()" style="padding:3px 7px;">测试找图</button>
          <button class="sec" onclick="runFullOCR()" style="padding:3px 7px;">OCR</button>
        </div>
      </div>
      <div class="toolbar">
        <input type="text" id="treeFilter" placeholder="搜索节点文本 / type / identifier..." style="flex:1;" oninput="renderTree()" />
        <label style="font-size:11px;color:var(--sub);"><input type="checkbox" id="chkVisOnly" checked onchange="renderTree()" />仅可见</label>
      </div>
      <div class="tree-list" id="treeList">点击左侧『刷新』拉取当前前台 App 原生节点树...</div>
      <div class="inspector">
        <div style="display:flex;justify-content:space-between;align-items:center;">
          <b style="font-size:12px;">选中属性 & 智能一行流代码</b>
          <div style="display:flex;gap:4px;">
            <button class="sec" style="padding:2px 7px;" onclick="copySelector()">复制</button>
            <button style="padding:2px 7px;" onclick="insertSelectorToEditor()">插入脚本</button>
            <button class="ok" style="padding:2px 7px;" onclick="testClickSelectedNode()">测试点击</button>
          </div>
        </div>
        <div class="code-gen" id="selectorBox">// 点击控件、吸管取色或使用『✂️ 截小图』框选图标</div>
        <div class="kv-table" id="nodeDetailGrid"></div>
      </div>
    </div>

    <div class="col">
      <div class="col-hd">
        <div style="display:flex;align-items:center;gap:6px;flex:1;">
          <span>📜 脚本:</span>
          <select id="scriptSelect" onchange="onSelectScript()" style="max-width:210px;"></select>
          <button class="sec" onclick="newScript()">新建</button>
          <button class="sec" onclick="saveCurrentScript()">保存</button>
          <button class="sec" onclick="deleteCurrentScript()">删除</button>
        </div>
        <div style="display:flex;gap:6px;">
          <button class="ok" onclick="runEditorCode()">▶ 运行 (Ctrl+Enter)</button>
          <button class="danger" onclick="stopJs()">■ 停止</button>
        </div>
      </div>
      <div class="editor-wrap">
        <textarea id="codeEditor" spellcheck="false" placeholder="在此编写 iAutoJS 自动化脚本..."></textarea>
      </div>
      <div class="log-panel">
        <div class="col-hd" style="padding:5px 10px;">
          <span>🖥 实时日志控制台</span>
          <div style="display:flex;gap:6px;">
            <button class="sec" style="padding:2px 8px;" onclick="clearLogs()">清空日志</button>
          </div>
        </div>
        <div id="logBox">连接中...</div>
      </div>
    </div>
  </div>

  <script>
    let deviceStatus = { widthPt: 0, heightPt: 0, scale: 3, loaded: false };
    let allNodes = [];
    let selectedNode = null;
    let hoveredNode = null;
    let ocrItems = [];
    let imageMatches = [];
    let cropPreviewRect = null;
    let interactMode = 'inspect'; // inspect | control | color | crop
    let liveTimer = null;
    let scriptsList = [];
    let currentScriptId = '';
    let dragStart = null;

    function getLogicalScreenSize() {
      if (deviceStatus && deviceStatus.loaded && deviceStatus.widthPt > 0 && deviceStatus.heightPt > 0) {
        return { w: deviceStatus.widthPt, h: deviceStatus.heightPt };
      }
      const appNode = allNodes.find(n => (n.type === 'Application' || n.type === 'Window') && n.width >= 300 && n.height >= 300);
      if (appNode) {
        return { w: appNode.width, h: appNode.height };
      }
      const img = document.getElementById('screenImg');
      if (img && img.naturalWidth > 0 && img.naturalHeight > 0) {
        const sc = (deviceStatus && deviceStatus.scale) ? deviceStatus.scale : (img.naturalWidth > 1000 ? 3 : 2);
        return { w: img.naturalWidth / sc, h: img.naturalHeight / sc };
      }
      return { w: 375, h: 667 };
    }

    function setMode(m) {
      interactMode = m;
      cropPreviewRect = null;
      ['Inspect','Control','Color','Crop'].forEach(k => {
        document.getElementById('mode' + k).classList.toggle('active', k.toLowerCase() === m);
      });
      drawOverlay();
    }

    async function fetchStatus() {
      try {
        const r = await fetch('/api/status').then(x => x.json());
        r.loaded = true;
        deviceStatus = r;
        document.getElementById('verBadge').textContent = 'v' + (r.appVersion || '0.5.0');
        const drv = document.getElementById('drvBadge');
        drv.textContent = r.driverActive ? ('已激活 · ' + (r.foregroundApp || '就绪')) : '驱动未激活';
        drv.className = 'badge ' + (r.driverActive ? 'ok' : 'err');
        document.getElementById('devBadge').textContent = `${r.modelName || r.machine || r.model} iOS ${r.systemVersion} | ${r.widthPt}x${r.heightPt}pt`;
        if (r.health) {
          const bat = r.health.battery >= 0 ? ` · 🔋${r.health.battery}%` : '';
          document.getElementById('memBadge').textContent = `占用 ${r.health.footprintMB}MB${bat}`;
        }
        const kaBtn = document.getElementById('btnKeepAlive');
        kaBtn.textContent = '后台保活: ' + (r.keepAliveActive ? '开' : '关');
        kaBtn.classList.toggle('active', !!r.keepAliveActive);
        syncCanvasSize();
      } catch (e) {}
    }

    function syncCanvasSize() {
      const stage = document.querySelector('.screen-stage');
      const box = document.querySelector('.canvas-box');
      const img = document.getElementById('screenImg');
      const cvs = document.getElementById('overlayCanvas');
      if (!stage || !box || !img || !cvs) return;

      const logical = getLogicalScreenSize();
      const natW = img.naturalWidth || logical.w;
      const natH = img.naturalHeight || logical.h;
      if (!natW || !natH) return;

      const isNarrow = window.innerWidth <= 1080;
      const stageW = Math.max(160, (stage.clientWidth || 340) - 18);
      const stageH = isNarrow
        ? Math.max(320, Math.min(620, Math.round(window.innerHeight * 0.72)))
        : Math.max(180, (stage.clientHeight || 560) - 18);

      // 严格按原图宽高比等比缩放，同时锁死容器、截图与 Canvas 尺寸，彻底杜绝底边被 overflow 裁切导致的坐标上移！
      const fitScale = Math.min(stageW / natW, stageH / natH);
      const dispW = Math.max(1, Math.round(natW * fitScale));
      const dispH = Math.max(1, Math.round(natH * fitScale));

      box.style.width = dispW + 'px';
      box.style.height = dispH + 'px';
      cvs.width = dispW;
      cvs.height = dispH;
      drawOverlay();
    }
    window.addEventListener('resize', syncCanvasSize);
    if (typeof ResizeObserver !== 'undefined') {
      const stageEl = document.querySelector('.screen-stage');
      if (stageEl) new ResizeObserver(() => syncCanvasSize()).observe(stageEl);
    }

    function refreshScreenshotOnly() {
      return new Promise((resolve) => {
        const img = document.getElementById('screenImg');
        img.onload = () => { syncCanvasSize(); resolve(); };
        img.onerror = () => resolve();
        img.src = '/api/screenshot?q=0.62&t=' + Date.now();
      });
    }

    async function refreshSnapshotAndTree() {
      ocrItems = [];
      imageMatches = [];
      if (!deviceStatus.loaded) {
        await fetchStatus();
      }
      await Promise.all([refreshScreenshotOnly(), fetchNodes()]);
      syncCanvasSize();
    }

    async function fetchNodes() {
      try {
        const r = await fetch('/api/nodes?maxDepth=30&maxNodes=650').then(x => x.json());
        allNodes = r.nodes || [];
        document.getElementById('nodeCount').textContent = allNodes.length + (r.costMs ? ` · ${r.costMs}ms` : '');
        renderTree();
        drawOverlay();
      } catch (e) {}
    }

    function toggleLiveStream() {
      const on = document.getElementById('chkLive').checked;
      if (liveTimer) { clearInterval(liveTimer); liveTimer = null; }
      if (on) {
        let busy = false;
        liveTimer = setInterval(async () => {
          if (busy) return;
          busy = true;
          await refreshScreenshotOnly();
          busy = false;
        }, 550);
      }
    }

    function clientToDevicePt(evt) {
      const cvs = document.getElementById('overlayCanvas');
      const rect = cvs.getBoundingClientRect();
      const logical = getLogicalScreenSize();
      if (!rect.width || !rect.height) return { x: 0, y: 0 };
      const rx = (evt.clientX - rect.left) / rect.width;
      const ry = (evt.clientY - rect.top) / rect.height;
      return {
        x: Math.max(0, Math.min(logical.w, rx * logical.w)),
        y: Math.max(0, Math.min(logical.h, ry * logical.h))
      };
    }

    function hitTestSmallestNode(pt) {
      let bestSemantic = null;
      let bestSemanticArea = Infinity;
      let bestAny = null;
      let bestAnyArea = Infinity;
      for (const n of allNodes) {
        if (!n.visible || n.width <= 0 || n.height <= 0) continue;
        if (n.type === 'Application' || n.type === 'Window') continue;
        if (pt.x >= n.x && pt.x <= n.x + n.width && pt.y >= n.y && pt.y <= n.y + n.height) {
          const area = n.width * n.height;
          if (area <= bestAnyArea) {
            bestAnyArea = area;
            bestAny = n;
          }
          const hasSemantics = Boolean((n.label || '').trim() || (n.title || '').trim() || (n.value || '').trim() || (n.identifier || '').trim() || n.type !== 'Other');
          if (hasSemantics && area <= bestSemanticArea) {
            bestSemanticArea = area;
            bestSemantic = n;
          }
        }
      }
      if (bestSemantic && (!bestAny || bestSemanticArea <= bestAnyArea * 3.2)) {
        return bestSemantic;
      }
      return bestAny || bestSemantic;
    }

    function drawOverlay() {
      const cvs = document.getElementById('overlayCanvas');
      const ctx = cvs.getContext('2d');
      ctx.clearRect(0, 0, cvs.width, cvs.height);
      const logical = getLogicalScreenSize();
      if (!logical.w || !logical.h) return;
      const sx = cvs.width / logical.w;
      const sy = cvs.height / logical.h;

      for (const item of ocrItems) {
        const b = item.bounds;
        ctx.strokeStyle = 'rgba(210,153,34,0.85)';
        ctx.lineWidth = 1.5;
        ctx.strokeRect(b.x * sx, b.y * sy, b.width * sx, b.height * sy);
      }

      for (const m of imageMatches) {
        ctx.strokeStyle = '#ff7b72';
        ctx.fillStyle = 'rgba(255,123,114,0.20)';
        ctx.lineWidth = 2;
        ctx.fillRect(m.x * sx, m.y * sy, m.width * sx, m.height * sy);
        ctx.strokeRect(m.x * sx, m.y * sy, m.width * sx, m.height * sy);
      }

      if (cropPreviewRect) {
        ctx.strokeStyle = '#a371f7';
        ctx.fillStyle = 'rgba(163,113,247,0.18)';
        ctx.lineWidth = 2;
        ctx.fillRect(cropPreviewRect.x * sx, cropPreviewRect.y * sy, cropPreviewRect.w * sx, cropPreviewRect.h * sy);
        ctx.strokeRect(cropPreviewRect.x * sx, cropPreviewRect.y * sy, cropPreviewRect.w * sx, cropPreviewRect.h * sy);
      }

      if (hoveredNode && hoveredNode !== selectedNode && interactMode === 'inspect') {
        ctx.strokeStyle = 'rgba(88,166,255,0.85)';
        ctx.fillStyle = 'rgba(88,166,255,0.12)';
        ctx.lineWidth = 1.5;
        ctx.fillRect(hoveredNode.x * sx, hoveredNode.y * sy, hoveredNode.width * sx, hoveredNode.height * sy);
        ctx.strokeRect(hoveredNode.x * sx, hoveredNode.y * sy, hoveredNode.width * sx, hoveredNode.height * sy);
      }

      if (selectedNode && interactMode === 'inspect') {
        ctx.strokeStyle = '#3fb950';
        ctx.fillStyle = 'rgba(63,185,80,0.18)';
        ctx.lineWidth = 2;
        ctx.fillRect(selectedNode.x * sx, selectedNode.y * sy, selectedNode.width * sx, selectedNode.height * sy);
        ctx.strokeRect(selectedNode.x * sx, selectedNode.y * sy, selectedNode.width * sx, selectedNode.height * sy);
      }
    }

    const cvsEl = document.getElementById('overlayCanvas');
    cvsEl.addEventListener('mousemove', (e) => {
      const pt = clientToDevicePt(e);
      document.getElementById('coordInfo').textContent = `坐标: (${Math.round(pt.x)}, ${Math.round(pt.y)}) pt`;
      if (interactMode === 'inspect') {
        const hit = hitTestSmallestNode(pt);
        if (hit !== hoveredNode) { hoveredNode = hit; drawOverlay(); }
      } else if (interactMode === 'crop' && dragStart) {
        cropPreviewRect = {
          x: Math.min(dragStart.pt.x, pt.x),
          y: Math.min(dragStart.pt.y, pt.y),
          w: Math.abs(pt.x - dragStart.pt.x),
          h: Math.abs(pt.y - dragStart.pt.y)
        };
        drawOverlay();
      }
    });

    cvsEl.addEventListener('mousedown', (e) => {
      dragStart = { pt: clientToDevicePt(e), time: Date.now() };
    });

    cvsEl.addEventListener('mouseup', async (e) => {
      const pt = clientToDevicePt(e);
      if (interactMode === 'inspect') {
        const hit = hitTestSmallestNode(pt);
        if (hit) selectNode(hit, true);
      } else if (interactMode === 'color') {
        const r = await fetch('/api/color', {
          method: 'POST', headers: {'Content-Type':'application/json'},
          body: JSON.stringify({ x: Math.round(pt.x), y: Math.round(pt.y) })
        }).then(x => x.json());
        if (r.hex) {
          document.getElementById('colorInfo').innerHTML = `<span class="color-chip" style="background:${r.hex}"></span>${r.hex}`;
          document.getElementById('selectorBox').textContent = `clickColor("${r.hex}"); // matchColor(${Math.round(pt.x)}, ${Math.round(pt.y)}, "${r.hex}")`;
        }
      } else if (interactMode === 'crop' && dragStart) {
        const rx = Math.round(Math.min(dragStart.pt.x, pt.x));
        const ry = Math.round(Math.min(dragStart.pt.y, pt.y));
        const rw = Math.round(Math.abs(pt.x - dragStart.pt.x));
        const rh = Math.round(Math.abs(pt.y - dragStart.pt.y));
        if (rw >= 6 && rh >= 6) {
          const scaleSuffix = Math.round(deviceStatus.scale || 2) >= 3 ? '@3x' : '@2x';
          const defaultName = `icon_${Date.now() % 10000}${scaleSuffix}.png`;
          const name = prompt(`保存框选区域 [${rx}, ${ry}, ${rw}, ${rh}] 为找图小图模板:`, defaultName);
          if (name) {
            const r = await fetch('/api/vision/crop-template', {
              method: 'POST', headers: {'Content-Type':'application/json'},
              body: JSON.stringify({ name, region: [rx, ry, rw, rh] })
            }).then(x => x.json());
            if (r.ok) {
              const shortName = name.endsWith('.png') ? name : (name + '.png');
              document.getElementById('selectorBox').textContent = `clickImage(${JSON.stringify(shortName)}); // saved to data/${r.path}`;
            }
          }
        }
        cropPreviewRect = null;
        drawOverlay();
      } else if (interactMode === 'control' && dragStart) {
        const dx = pt.x - dragStart.pt.x;
        const dy = pt.y - dragStart.pt.y;
        const dist = Math.hypot(dx, dy);
        const dt = Math.max(40, Date.now() - dragStart.time);
        if (dist > 18) {
          await fetch('/api/action/swipe', {
            method:'POST', headers:{'Content-Type':'application/json'},
            body: JSON.stringify({ x1: Math.round(dragStart.pt.x), y1: Math.round(dragStart.pt.y), x2: Math.round(pt.x), y2: Math.round(pt.y), durationMs: Math.min(800, Math.max(220, dt)) })
          });
        } else {
          await fetch('/api/action/tap', {
            method:'POST', headers:{'Content-Type':'application/json'},
            body: JSON.stringify({ x: Math.round(pt.x), y: Math.round(pt.y), durationMs: dt > 450 ? dt : 40 })
          });
        }
        setTimeout(refreshScreenshotOnly, 350);
      }
      dragStart = null;
    });

    async function testFindImagePrompt() {
      const tpl = prompt('输入要测试匹配的模板文件名 (位于 data/templates/):', '');
      if (!tpl) return;
      const r = await fetch('/api/vision/find-image', {
        method:'POST', headers:{'Content-Type':'application/json'},
        body: JSON.stringify({ template: tpl, threshold: 0.80 })
      }).then(x => x.json());
      imageMatches = r.matches || [];
      drawOverlay();
      if (imageMatches.length > 0) {
        const m = imageMatches[0];
        document.getElementById('selectorBox').textContent = `clickImage(${JSON.stringify(tpl)}); // 命中 (${Math.round(m.centerX)}, ${Math.round(m.centerY)}) 相似度=${m.score} 耗时=${r.costMs}ms`;
      } else {
        document.getElementById('selectorBox').textContent = `// 未匹配到模板 ${tpl} (耗时 ${r.costMs}ms)`;
      }
    }

    function buildSmartSelector(n) {
      const txt = (n.label || n.title || n.value || '').trim();
      if (n.identifier) {
        return `clickId(${JSON.stringify(n.identifier)});`;
      }
      if (txt && txt.length <= 24) {
        return `clickExact(${JSON.stringify(txt)});`;
      }
      if (txt) {
        return `click(${JSON.stringify(txt.slice(0, 16))});`;
      }
      const cx = Math.round(n.x + n.width / 2);
      const cy = Math.round(n.y + n.height / 2);
      return `click(${cx}, ${cy}); // [${n.type}]`;
    }

    function selectNode(n, scrollIntoTree) {
      selectedNode = n;
      drawOverlay();
      document.getElementById('selectorBox').textContent = buildSmartSelector(n);
      const rows = [
        ['UID / 进程', `${n.uid} · ${n.process || ''}`],
        ['类型 (type)', n.type],
        ['标识符 (id)', n.identifier || '-'],
        ['标签 (label)', n.label || '-'],
        ['标题 / 值', `${n.title || '-'} / ${n.value || '-'}`],
        ['逻辑坐标', `x:${Math.round(n.x)}, y:${Math.round(n.y)}, w:${Math.round(n.width)}, h:${Math.round(n.height)}`],
        ['状态', `visible:${n.visible} | enabled:${n.enabled} | depth:${n.depth}`]
      ];
      document.getElementById('nodeDetailGrid').innerHTML = rows.map(([k,v]) => `<b>${k}</b><span>${escapeHtml(String(v))}</span>`).join('');
      document.querySelectorAll('.tree-row').forEach(el => {
        const hit = el.dataset.uid === n.uid;
        el.classList.toggle('sel', hit);
        if (hit && scrollIntoTree) el.scrollIntoView({ block: 'nearest' });
      });
    }

    function renderTree() {
      const kw = (document.getElementById('treeFilter').value || '').trim().toLowerCase();
      const visOnly = document.getElementById('chkVisOnly').checked;
      const box = document.getElementById('treeList');
      const filtered = allNodes.filter(n => {
        if (visOnly && !n.visible) return false;
        if (!kw) return true;
        const blob = `${n.type} ${n.identifier} ${n.label} ${n.title} ${n.value} ${n.process}`.toLowerCase();
        return blob.includes(kw);
      });
      if (!filtered.length) {
        box.innerHTML = '<div style="padding:10px;color:var(--sub);">无匹配节点</div>';
        return;
      }
      box.innerHTML = filtered.map(n => {
        const pad = Math.min(18, n.depth || 0) * 10;
        const txt = n.label || n.title || n.value || '';
        const selCls = (selectedNode && selectedNode.uid === n.uid) ? ' sel' : '';
        return `<div class="tree-row${selCls}" data-uid="${n.uid}" style="padding-left:${6+pad}px" onclick="onTreeRowClick('${n.uid}')">`
          + `<span class="tree-type">[${escapeHtml(n.type)}]</span> `
          + (txt ? `<span class="tree-txt">"${escapeHtml(txt.slice(0,36))}"</span> ` : '')
          + (n.identifier ? `<span class="tree-id">#${escapeHtml(n.identifier)}</span>` : '')
          + `</div>`;
      }).join('');
    }

    function onTreeRowClick(uid) {
      const hit = allNodes.find(x => x.uid === uid);
      if (hit) selectNode(hit, false);
    }

    function copySelector() {
      const code = document.getElementById('selectorBox').textContent;
      navigator.clipboard?.writeText(code);
    }

    function insertSelectorToEditor() {
      const code = document.getElementById('selectorBox').textContent;
      if (!code || code.startsWith('//')) return;
      const ta = document.getElementById('codeEditor');
      const start = ta.selectionStart || ta.value.length;
      const end = ta.selectionEnd || ta.value.length;
      ta.value = ta.value.slice(0, start) + code + '\n' + ta.value.slice(end);
      ta.focus();
    }

    async function testClickSelectedNode() {
      if (!selectedNode) return;
      const cx = Math.round(selectedNode.x + selectedNode.width / 2);
      const cy = Math.round(selectedNode.y + selectedNode.height / 2);
      await fetch('/api/action/tap', {
        method:'POST', headers:{'Content-Type':'application/json'},
        body: JSON.stringify({ x: cx, y: cy, durationMs: 40 })
      });
      setTimeout(refreshSnapshotAndTree, 500);
    }

    async function runFullOCR() {
      const r = await fetch('/api/ocr', { method:'POST', headers:{'Content-Type':'application/json'}, body:'{}' }).then(x => x.json());
      ocrItems = r.items || [];
      drawOverlay();
      if (ocrItems.length > 0) {
        const first = ocrItems[0];
        document.getElementById('selectorBox').textContent = `smartClick(${JSON.stringify(first.text)}); // Vision OCR ${ocrItems.length} items (${r.costMs}ms)`;
      }
    }

    async function pressKey(key) {
      await fetch('/api/action/key', { method:'POST', headers:{'Content-Type':'application/json'}, body:JSON.stringify({ key }) });
      setTimeout(refreshScreenshotOnly, 400);
    }

    async function sendQuickText() {
      const inp = document.getElementById('quickText');
      if (!inp.value) return;
      await fetch('/api/action/text', { method:'POST', headers:{'Content-Type':'application/json'}, body:JSON.stringify({ text: inp.value }) });
      inp.value = '';
      setTimeout(refreshScreenshotOnly, 350);
    }

    async function loadScripts() {
      const r = await fetch('/api/scripts').then(x => x.json());
      scriptsList = r.scripts || [];
      const sel = document.getElementById('scriptSelect');
      sel.innerHTML = scriptsList.map(s => `<option value="${s.id}">${escapeHtml(s.name)}</option>`).join('');
      if (scriptsList.length > 0) {
        currentScriptId = r.selectedId || scriptsList[0].id;
        sel.value = currentScriptId;
        const cur = scriptsList.find(x => x.id === currentScriptId) || scriptsList[0];
        document.getElementById('codeEditor').value = cur.code;
      }
    }

    function onSelectScript() {
      currentScriptId = document.getElementById('scriptSelect').value;
      const cur = scriptsList.find(x => x.id === currentScriptId);
      if (cur) document.getElementById('codeEditor').value = cur.code;
    }

    async function newScript() {
      const name = prompt('请输入新脚本文件名:', `任务_${scriptsList.length + 1}.js`);
      if (!name) return;
      const r = await fetch('/api/scripts/save', {
        method:'POST', headers:{'Content-Type':'application/json'},
        body: JSON.stringify({ name, code: '// 新建自动化脚本\nstatus("Running");\nlog("开始运行:", device.model);\n' })
      }).then(x => x.json());
      await loadScripts();
      if (r.script) {
        currentScriptId = r.script.id;
        document.getElementById('scriptSelect').value = currentScriptId;
        onSelectScript();
      }
    }

    async function saveCurrentScript() {
      const cur = scriptsList.find(x => x.id === currentScriptId);
      const name = cur ? cur.name : 'main.js';
      const code = document.getElementById('codeEditor').value;
      await fetch('/api/scripts/save', {
        method:'POST', headers:{'Content-Type':'application/json'},
        body: JSON.stringify({ id: currentScriptId, name, code })
      });
      await loadScripts();
    }

    async function deleteCurrentScript() {
      if (!currentScriptId || !confirm('确认删除当前脚本？')) return;
      await fetch('/api/scripts/delete', {
        method:'POST', headers:{'Content-Type':'application/json'},
        body: JSON.stringify({ id: currentScriptId })
      });
      await loadScripts();
    }

    async function runEditorCode() {
      const cur = scriptsList.find(x => x.id === currentScriptId);
      const name = cur ? cur.name : 'studio.js';
      const code = document.getElementById('codeEditor').value;
      await fetch('/api/js/run', {
        method:'POST', headers:{'Content-Type':'application/json'},
        body: JSON.stringify({ name, code })
      });
      setTimeout(fetchLogs, 200);
    }

    async function stopJs() {
      await fetch('/api/js/stop', { method:'POST' });
      setTimeout(fetchLogs, 200);
    }

    async function toggleKeepAlive() {
      await fetch('/api/keepalive/toggle', { method:'POST', body:'{}' });
      fetchStatus();
    }

    async function togglePiP() {
      await fetch('/api/pip/toggle', { method:'POST' });
    }

    async function selfActivate() {
      await fetch('/api/pair/activate', { method:'POST', body:'{}' });
      setTimeout(fetchLogs, 400);
    }

    async function promptLaunchApp() {
      const bid = prompt('输入要跨进程启动的 Bundle ID (例如系统设置 com.apple.Preferences):', 'com.apple.Preferences');
      if (!bid) return;
      await fetch('/api/app/launch', { method:'POST', headers:{'Content-Type':'application/json'}, body:JSON.stringify({ bundleId: bid }) });
      setTimeout(refreshSnapshotAndTree, 1000);
    }

    async function clearLogs() {
      await fetch('/api/logs/clear', { method:'POST' });
      fetchLogs();
    }

    async function fetchLogs() {
      try {
        const r = await fetch('/api/logs?limit=180').then(x => x.json());
        const box = document.getElementById('logBox');
        const atBottom = (box.scrollHeight - box.scrollTop - box.clientHeight) < 40;
        box.innerHTML = (r.logs || []).map(x =>
          `<div class="log-${x.level}">[${escapeHtml(x.timestamp)}] [${x.level}] ${escapeHtml(x.message)}</div>`
        ).join('');
        if (atBottom) box.scrollTop = box.scrollHeight;
      } catch (e) {}
    }

    function escapeHtml(s) {
      return s.replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
    }

    window.addEventListener('keydown', (e) => {
      if ((e.ctrlKey || e.metaKey) && e.key === 'Enter') { e.preventDefault(); runEditorCode(); }
      if ((e.ctrlKey || e.metaKey) && e.key.toLowerCase() === 's') { e.preventDefault(); saveCurrentScript(); }
    });

    fetchStatus(); loadScripts(); fetchLogs();
    setInterval(fetchLogs, 1500);
    setInterval(fetchStatus, 3000);
  </script>
</body>
</html>
"""#
}
