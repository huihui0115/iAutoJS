//
//  LocalServer.swift
//  iAutoJS 零第三方依赖本地 HTTP 调试服务 (Network.framework, 默认端口 8900)
//

import Combine
import Foundation
import Network

final class LocalServer: ObservableObject {
    @Published private(set) var isListening: Bool = false
    @Published private(set) var port: UInt16 = 8900

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "com.iautojs.httpserver", qos: .utility)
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
                    LogStore.shared.info("本地 Web 调试台已启动: http://\(ip):\(self.port)")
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
            newListener.start(queue: queue)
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
        connection.start(queue: queue)
        receiveLoop(connection: connection, buffer: Data())
    }

    private func receiveLoop(connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self else {
                connection.cancel()
                return
            }
            if error != nil {
                connection.cancel()
                return
            }

            var nextBuffer = buffer
            if let data = data {
                nextBuffer.append(data)
            }

            // 限制单次请求最大 2MB，防止异常内存占用
            if nextBuffer.count > 2 * 1024 * 1024 {
                self.sendResponse(connection: connection, status: "413 Payload Too Large", contentType: "text/plain; charset=utf-8", body: Data("请求体过大".utf8))
                return
            }

            let sep = Data("\r\n\r\n".utf8)
            if let headerRange = nextBuffer.range(of: sep) {
                let headerData = nextBuffer[..<headerRange.lowerBound]
                let headerText = String(data: headerData, encoding: .utf8) ?? ""
                let contentLength = self.parseContentLength(headerText)
                let bodyStart = headerRange.upperBound
                let receivedBodyCount = nextBuffer.count - bodyStart

                if receivedBodyCount >= contentLength || isComplete {
                    let bodyEnd = min(nextBuffer.count, bodyStart + contentLength)
                    let bodyData = nextBuffer[bodyStart..<bodyEnd]
                    self.routeRequest(connection: connection, headerText: headerText, bodyData: Data(bodyData))
                    return
                }
            }

            if isComplete {
                connection.cancel()
            } else {
                self.receiveLoop(connection: connection, buffer: nextBuffer)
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

    private func routeRequest(connection: NWConnection, headerText: String, bodyData: Data) {
        let firstLine = headerText.components(separatedBy: "\r\n").first ?? ""
        let parts = firstLine.split(separator: " ")
        let method = parts.count > 0 ? String(parts[0]).uppercased() : "GET"
        let rawPath = parts.count > 1 ? String(parts[1]) : "/"
        let path = rawPath.split(separator: "?").first.map(String.init) ?? "/"

        if method == "OPTIONS" {
            sendResponse(connection: connection, status: "204 No Content", contentType: "text/plain", body: Data())
            return
        }

        switch (method, path) {
        case ("GET", "/"):
            sendResponse(connection: connection, status: "200 OK", contentType: "text/html; charset=utf-8", body: Data(Self.dashboardHTML.utf8))
        case ("GET", "/api/status"):
            sendJSON(connection: connection, object: controller.buildStatusDictionary())
        case ("GET", "/api/logs"):
            let logs = LogStore.shared.snapshot(limit: 200).map {
                ["id": $0.id, "timestamp": $0.timestamp, "level": $0.level, "message": $0.message]
            }
            sendJSON(connection: connection, object: ["ok": true, "logs": logs])
        case ("POST", "/api/probe/ddi"):
            let res = controller.runDDIScan()
            sendJSON(connection: connection, object: ["ok": true, "items": res])
        case ("POST", "/api/probe/xctest"):
            let obj = (try? JSONSerialization.jsonObject(with: bodyData)) as? [String: Any]
            let uuid = obj?["sessionUUID"] as? String
            let res = controller.runXCTestLoadProbe(sessionUUID: uuid)
            sendJSON(connection: connection, object: res)
        case ("POST", "/api/probe/session"):
            let res = controller.runDaemonSessionProbe()
            sendJSON(connection: connection, object: res)
        case ("POST", "/api/probe/enable-automation"):
            let res = controller.runEnableAutomationMode()
            sendJSON(connection: connection, object: res)
        case ("POST", "/api/probe/methods"):
            let obj = (try? JSONSerialization.jsonObject(with: bodyData)) as? [String: Any]
            let clsName = (obj?["className"] as? String) ?? "XCAXClient_iOS"
            let res = SelfRunnerBridge.inspectMethods(className: clsName)
            sendJSON(connection: connection, object: res)
        case ("GET", "/api/nodes"):
            let res = controller.runDumpForegroundNodes(maxDepth: 24, maxNodes: 300, includeSpringBoard: true)
            sendJSON(connection: connection, object: res)
        case ("GET", "/api/screenshot"):
            do {
                let data = try SelfRunnerBridge.captureScreenshotJPEG(quality: 0.7)
                sendResponse(connection: connection, status: "200 OK", contentType: "image/jpeg", body: data)
            } catch {
                sendJSON(connection: connection, status: "500 Internal Server Error", object: ["ok": false, "error": error.localizedDescription])
            }
        case ("POST", "/api/action/tap"):
            let obj = (try? JSONSerialization.jsonObject(with: bodyData)) as? [String: Any]
            let x = (obj?["x"] as? Double) ?? 220.0
            let y = (obj?["y"] as? Double) ?? 480.0
            let ms = (obj?["durationMs"] as? Int) ?? 40
            let res = controller.runSynthesizeTap(x: x, y: y, durationMs: ms)
            sendJSON(connection: connection, object: res)
        case ("POST", "/api/action/key"):
            let obj = (try? JSONSerialization.jsonObject(with: bodyData)) as? [String: Any]
            let key = (obj?["key"] as? String) ?? "home"
            let res = SelfRunnerBridge.pressHardwareButton(named: key)
            sendJSON(connection: connection, object: res)
        case ("POST", "/api/app/launch"):
            let obj = (try? JSONSerialization.jsonObject(with: bodyData)) as? [String: Any]
            let bid = (obj?["bundleId"] as? String) ?? "com.apple.Preferences"
            let res = SelfRunnerBridge.launchApplication(bundleID: bid)
            sendJSON(connection: connection, object: res)
        case ("POST", "/api/js/run"):
            let obj = (try? JSONSerialization.jsonObject(with: bodyData)) as? [String: Any]
            let code = (obj?["code"] as? String) ?? String(data: bodyData, encoding: .utf8) ?? ""
            let name = (obj?["name"] as? String) ?? "remote.js"
            let started = controller.jsRuntime.run(code: code, name: name)
            sendJSON(connection: connection, object: ["ok": started])
        case ("POST", "/api/js/stop"):
            controller.jsRuntime.stop()
            sendJSON(connection: connection, object: ["ok": true])
        default:
            sendJSON(connection: connection, status: "404 Not Found", object: ["ok": false, "error": "未知路由: \(method) \(path)"])
        }
    }

    private func sendJSON(connection: NWConnection, status: String = "200 OK", object: Any) {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted])) ?? Data("{}".utf8)
        sendResponse(connection: connection, status: status, contentType: "application/json; charset=utf-8", body: data)
    }

    private func sendResponse(connection: NWConnection, status: String, contentType: String, body: Data) {
        let header = [
            "HTTP/1.1 \(status)",
            "Content-Type: \(contentType)",
            "Content-Length: \(body.count)",
            "Access-Control-Allow-Origin: *",
            "Access-Control-Allow-Methods: GET, POST, OPTIONS",
            "Access-Control-Allow-Headers: Content-Type",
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

    // 内置轻量中文暗色 Web 调试面板（可直接在电脑浏览器或手机 Safari PWA 打开）
    private static let dashboardHTML = #"""
<!doctype html>
<html lang="zh-CN">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width,initial-scale=1" />
  <title>iAutoJS Stage 1 控制台</title>
  <style>
    :root { --bg:#0d1117; --card:#161b22; --bd:#30363d; --tx:#e6edf3; --sub:#8b949e; --acc:#2f81f7; --ok:#3fb950; --warn:#d29922; --err:#f85149; }
    * { box-sizing:border-box; }
    body { margin:0; padding:16px; background:var(--bg); color:var(--tx); font:14px/1.5 -apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif; }
    .wrap { max-width:960px; margin:0 auto; display:grid; gap:14px; }
    .card { background:var(--card); border:1px solid var(--bd); border-radius:10px; padding:14px; }
    h1 { margin:0 0 6px; font-size:18px; }
    h2 { margin:0 0 10px; font-size:14px; color:var(--sub); }
    .btns { display:flex; flex-wrap:wrap; gap:8px; }
    button { background:var(--acc); color:#fff; border:none; border-radius:6px; padding:8px 12px; cursor:pointer; font-weight:600; }
    button.sec { background:#21262d; border:1px solid var(--bd); }
    button.danger { background:var(--err); }
    textarea { width:100%; min-height:150px; background:#090c10; color:#c9d1d9; border:1px solid var(--bd); border-radius:6px; padding:10px; font:13px/1.5 Consolas,Menlo,monospace; }
    pre { margin:0; max-height:280px; overflow:auto; background:#090c10; border:1px solid var(--bd); border-radius:6px; padding:10px; font:12px/1.45 Consolas,Menlo,monospace; white-space:pre-wrap; word-break:break-all; }
    .grid { display:grid; grid-template-columns:repeat(auto-fit,minmax(160px,1fr)); gap:8px; }
    .kv { background:#090c10; border:1px solid var(--bd); border-radius:6px; padding:8px; }
    .kv b { display:block; font-size:11px; color:var(--sub); }
  </style>
</head>
<body>
  <div class="wrap">
    <div class="card">
      <h1>iAutoJS Stage 1 本地调试控制台</h1>
      <div class="grid" id="statusGrid">加载状态中...</div>
    </div>
    <div class="card">
      <h2>底层权限与 Self-Runner 探针</h2>
      <div class="btns">
        <button onclick="callApi('/api/probe/ddi')">1. 扫描 DDI 路径</button>
        <button onclick="callApi('/api/probe/xctest')">2. 测试 dlopen XCTest</button>
        <button class="sec" onclick="callApi('/api/probe/session')">3. 探测 DaemonSession</button>
        <button class="sec" onclick="refreshStatus()">刷新状态</button>
      </div>
      <pre id="probeOut" style="margin-top:10px;">点击上方按钮查看 JSON 探测结果...</pre>
    </div>
    <div class="card">
      <h2>热推送 JS 脚本 (JavaScriptCore)</h2>
      <textarea id="code">log("来自 Web 控制台的热更新脚本！");
log("iOS:", device.systemVersion, "PID:", device.pid, "分辨率(pt):", device.width + "x" + device.height);
const btn = node().type("Button").textContains("允许").findOne(200);
log("节点查询结果:", btn ? btn.text : "无匹配（未激活属正常）");</textarea>
      <div class="btns" style="margin-top:8px;">
        <button onclick="runJs()">运行脚本</button>
        <button class="danger" onclick="stopJs()">停止脚本</button>
      </div>
    </div>
    <div class="card">
      <h2>实时日志（每 2 秒自动刷新）</h2>
      <pre id="logOut">加载中...</pre>
    </div>
  </div>
  <script>
    async function refreshStatus() {
      const r = await fetch('/api/status').then(x => x.json());
      const p = r.provisioning || {};
      const items = [
        ['系统版本', 'iOS ' + r.systemVersion],
        ['进程 PID', r.pid],
        ['逻辑分辨率(pt)', r.widthPt + ' x ' + r.heightPt + ' (@' + r.scale + 'x)'],
        ['get-task-allow', p.parsed ? String(p.getTaskAllow) : '未解析'],
        ['VPN 扩展权限', p.parsed ? String(p.hasNetworkExtension) : '未解析'],
        ['驱动状态', r.driverName]
      ];
      document.getElementById('statusGrid').innerHTML = items.map(
        ([k, v]) => `<div class="kv"><b>${k}</b><span>${v}</span></div>`
      ).join('');
    }
    async function callApi(url) {
      document.getElementById('probeOut').textContent = '执行中...';
      const r = await fetch(url, { method:'POST' }).then(x => x.json());
      document.getElementById('probeOut').textContent = JSON.stringify(r, null, 2);
      refreshLogs();
    }
    async function runJs() {
      const code = document.getElementById('code').value;
      await fetch('/api/js/run', { method:'POST', headers:{'Content-Type':'application/json'}, body:JSON.stringify({ name:'web.js', code }) });
      setTimeout(refreshLogs, 200);
    }
    async function stopJs() {
      await fetch('/api/js/stop', { method:'POST' });
      setTimeout(refreshLogs, 200);
    }
    async function refreshLogs() {
      try {
        const r = await fetch('/api/logs').then(x => x.json());
        document.getElementById('logOut').textContent = (r.logs || []).map(x => `[${x.timestamp}] [${x.level}] ${x.message}`).join('\n');
      } catch (e) {}
    }
    refreshStatus(); refreshLogs(); setInterval(refreshLogs, 2000);
  </script>
</body>
</html>
"""#
}
