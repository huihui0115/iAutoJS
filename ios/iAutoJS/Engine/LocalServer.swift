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
    private var shouldKeepListening: Bool = false
    private var activeConnections: [ObjectIdentifier: NWConnection] = [:]
    private let ioQueue = DispatchQueue(label: "com.iautojs.httpserver.io", qos: .userInitiated)
    private let workerQueue = DispatchQueue(label: "com.iautojs.httpserver.worker", qos: .userInitiated, attributes: .concurrent)
    /// 独立拆分截屏、节点树与视觉重计算信号量：彻底消除 Web Studio 点击『刷新画面&节点』时 /api/screenshot 与 /api/nodes 互相抢锁弹 429 裂图
    private let slowRouteSemaphore = DispatchSemaphore(value: 3)
    private let screenshotSemaphore = DispatchSemaphore(value: 2)
    private let nodeTreeSemaphore = DispatchSemaphore(value: 1)
    private let heavyVisionSemaphore = DispatchSemaphore(value: 2)
    private let broadcastHub = ScreenBroadcastHub()
    private unowned let controller: AppController

    /// 单例共享帧扇出推流中心：多路 Web Studio 观看仅 1 路底层截屏，慢网自动丢旧帧零堆积，无人观看 0% CPU
    private final class ScreenBroadcastHub {
        private final class Subscriber {
            let id: ObjectIdentifier
            let connection: NWConnection
            let quality: Double
            let targetFps: Int
            var inFlight: Bool = false
            var closed: Bool = false

            init(connection: NWConnection, quality: Double, targetFps: Int) {
                self.id = ObjectIdentifier(connection)
                self.connection = connection
                self.quality = quality
                self.targetFps = targetFps
            }
        }

        private let lock = NSLock()
        private let captureQueue = DispatchQueue(label: "com.iautojs.mjpeg.capture", qos: .userInitiated)
        private var subscribers: [ObjectIdentifier: Subscriber] = [:]
        private var isLoopRunning = false
        private let maxSubscribers = 6

        func addSubscriber(
            connection: NWConnection,
            quality: Double,
            fps: Int,
            onUnauthorized: @escaping () -> Void,
            onDisconnect: @escaping (NWConnection) -> Void
        ) -> Bool {
            let safeQ = min(max(quality, 0.25), 0.90)
            let isLowMem = DeviceMetricsCache.shared.snapshot.isLowMemoryDevice
            let maxAllowedFps = isLowMem ? 8 : 15
            let safeFps = min(max(fps, 2), maxAllowedFps)

            lock.lock()
            if subscribers.count >= maxSubscribers {
                lock.unlock()
                return false
            }
            let sub = Subscriber(connection: connection, quality: safeQ, targetFps: safeFps)
            subscribers[sub.id] = sub
            let shouldStart = !isLoopRunning
            if shouldStart {
                isLoopRunning = true
            }
            lock.unlock()

            // 发送 MJPEG 长连接响应头
            let header = [
                "HTTP/1.1 200 OK",
                "Content-Type: multipart/x-mixed-replace; boundary=iautoframe",
                "Cache-Control: no-store, no-cache, must-revalidate",
                "Pragma: no-cache",
                "X-Frame-Options: DENY",
                "Connection: close",
                "",
                ""
            ].joined(separator: "\r\n")

            sub.inFlight = true
            connection.send(content: Data(header.utf8), completion: .contentProcessed { [weak self] err in
                guard let self = self else { return }
                if err != nil {
                    self.removeSubscriber(id: sub.id)
                    onDisconnect(connection)
                } else {
                    self.lock.lock()
                    sub.inFlight = false
                    self.lock.unlock()
                }
            })

            if shouldStart {
                captureQueue.async { [weak self] in
                    self?.runCaptureLoop(onUnauthorized: onUnauthorized, onDisconnect: onDisconnect)
                }
            }
            return true
        }

        func removeSubscriber(id: ObjectIdentifier) {
            lock.lock()
            if let sub = subscribers.removeValue(forKey: id) {
                sub.closed = true
            }
            lock.unlock()
        }

        func stopAll() {
            lock.lock()
            let all = Array(subscribers.values)
            subscribers.removeAll()
            for sub in all {
                sub.closed = true
            }
            lock.unlock()
            for sub in all {
                sub.connection.cancel()
            }
        }

        private func runCaptureLoop(
            onUnauthorized: @escaping () -> Void,
            onDisconnect: @escaping (NWConnection) -> Void
        ) {
            var consecutiveErrors = 0
            let crlfTail = Data("\r\n".utf8)

            while true {
                lock.lock()
                if subscribers.isEmpty {
                    isLoopRunning = false
                    lock.unlock()
                    return
                }
                let activeSubs = Array(subscribers.values)
                let targetFps = activeSubs.map(\.targetFps).max() ?? 10
                let bestQuality = activeSubs.map(\.quality).max() ?? 0.58
                let hasReadySub = activeSubs.contains { !$0.inFlight && !$0.closed }
                lock.unlock()

                let intervalSec = 1.0 / Double(max(2, targetFps))
                if !hasReadySub {
                    Thread.sleep(forTimeInterval: min(0.05, intervalSec * 0.5))
                    continue
                }

                let t0 = ProcessInfo.processInfo.systemUptime
                var frameData: Data?
                autoreleasepool {
                    do {
                        frameData = try SelfRunnerBridge.captureScreenshotJPEG(quality: bestQuality)
                    } catch {
                        let msg = error.localizedDescription.lowercased()
                        if msg.contains("not authorized") {
                            _ = SelfRunnerBridge.dumpForegroundNodes(maxDepth: 6, maxNodes: 30, maxChildren: 20, includeSpringBoard: false)
                            if let retry = try? SelfRunnerBridge.captureScreenshotJPEG(quality: bestQuality) {
                                frameData = retry
                            } else {
                                onUnauthorized()
                            }
                        }
                    }
                }

                guard let jpeg = frameData, !jpeg.isEmpty else {
                    consecutiveErrors += 1
                    let backoff = min(1.0, 0.25 * Double(consecutiveErrors))
                    Thread.sleep(forTimeInterval: backoff)
                    continue
                }
                consecutiveErrors = 0

                let partHeader = Data("--iautoframe\r\nContent-Type: image/jpeg\r\nContent-Length: \(jpeg.count)\r\n\r\n".utf8)

                lock.lock()
                let sendTargets = subscribers.values.filter { !$0.inFlight && !$0.closed }
                for sub in sendTargets {
                    sub.inFlight = true
                }
                lock.unlock()

                for sub in sendTargets {
                    sub.connection.batch {
                        sub.connection.send(content: partHeader, completion: .idempotent)
                        sub.connection.send(content: jpeg, completion: .idempotent)
                        sub.connection.send(content: crlfTail, completion: .contentProcessed { [weak self] err in
                            guard let self = self else { return }
                            if err != nil {
                                self.removeSubscriber(id: sub.id)
                                onDisconnect(sub.connection)
                            } else {
                                self.lock.lock()
                                sub.inFlight = false
                                self.lock.unlock()
                            }
                        })
                    }
                }

                let elapsed = ProcessInfo.processInfo.systemUptime - t0
                let sleepSec = intervalSec - elapsed
                if sleepSec > 0.005 {
                    Thread.sleep(forTimeInterval: sleepSec)
                }
            }
        }
    }

    private final class LockedResultBox<T> {
        private let lock = NSLock()
        private var value: T
        init(_ initial: T) { self.value = initial }
        func set(_ newValue: T) { lock.lock(); value = newValue; lock.unlock() }
        func get() -> T { lock.lock(); defer { lock.unlock() }; return value }
    }

    init(controller: AppController, port: UInt16 = 8900) {
        self.controller = controller
        self.port = port
    }

    func start() {
        ioQueue.async { [weak self] in
            guard let self = self else { return }
            self.shouldKeepListening = true
            self.startListenerOnIOQueue()
        }
    }

    private func startListenerOnIOQueue() {
        guard listener == nil, shouldKeepListening else { return }
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            LogStore.shared.error("无效的 HTTP 端口: \(port)")
            return
        }

        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let newListener = try NWListener(using: params, on: nwPort)
            newListener.stateUpdateHandler = { [weak self, weak newListener] state in
                guard let self = self else { return }
                switch state {
                case .ready:
                    DispatchQueue.main.async {
                        self.isListening = true
                        self.controller.attemptAutoSelfActivationOnLaunch()
                    }
                    let ip = SelfRunnerBridge.localWiFiIPAddress()
                    LogStore.shared.info("iAutoJS Web Studio v1.0.1 已启动: http://\(ip):\(self.port)")
                case .failed(let err):
                    DispatchQueue.main.async { self.isListening = false }
                    LogStore.shared.error("HTTP 服务监听异常 (\(err.localizedDescription))，将在 0.8s 后自动恢复...")
                    if self.listener === newListener {
                        newListener?.cancel()
                        self.listener = nil
                    }
                    if self.shouldKeepListening {
                        self.ioQueue.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                            self?.startListenerOnIOQueue()
                        }
                    }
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
        broadcastHub.stopAll()
        ioQueue.async { [weak self] in
            guard let self = self else { return }
            self.shouldKeepListening = false
            self.listener?.cancel()
            self.listener = nil
            let conns = Array(self.activeConnections.values)
            self.activeConnections.removeAll()
            for c in conns {
                c.cancel()
            }
        }
        DispatchQueue.main.async { self.isListening = false }
    }

    /// O(N) 线性增量游标 Chunked 解码器（每到来 TCP 分片仅向前推进一次 cursor，杜绝大工程上传时的 O(N^2) 重复扫描拷贝）
    private final class IncrementalChunkedDecoder {
        private enum Phase {
            case readingSize
            case readingData(remaining: Int)
            case readingDataCRLF
            case readingTrailers
            case done
            case invalid
        }

        private static let crlf = Data("\r\n".utf8)
        private static let doubleCrlf = Data("\r\n\r\n".utf8)
        private static let maxBodyBytes = 16 * 1024 * 1024

        private var cursor: Int
        private var phase: Phase = .readingSize
        private var output = Data()

        init(startOffset: Int) {
            self.cursor = startOffset
        }

        func advance(in buffer: Data) -> ChunkDecodeStatus {
            let end = buffer.count
            while true {
                switch phase {
                case .done:
                    return .complete(output)
                case .invalid:
                    return .invalid
                case .readingSize:
                    guard cursor < end else { return .incomplete }
                    guard let lineRange = buffer.range(of: Self.crlf, options: [], in: cursor..<end) else {
                        if end - cursor > 1024 {
                            phase = .invalid
                            return .invalid
                        }
                        return .incomplete
                    }
                    let sizeLineData = buffer[cursor..<lineRange.lowerBound]
                    guard sizeLineData.count <= 256,
                          let sizeLine = String(data: sizeLineData, encoding: .ascii) else {
                        phase = .invalid
                        return .invalid
                    }
                    let hexPart = sizeLine.split(separator: ";").first?.trimmingCharacters(in: .whitespaces) ?? ""
                    guard !hexPart.isEmpty,
                          hexPart.count <= 8,
                          let chunkSize = Int(hexPart, radix: 16),
                          chunkSize >= 0,
                          chunkSize <= Self.maxBodyBytes,
                          output.count + chunkSize <= Self.maxBodyBytes else {
                        phase = .invalid
                        return .invalid
                    }
                    cursor = lineRange.upperBound
                    if chunkSize == 0 {
                        phase = .readingTrailers
                    } else {
                        phase = .readingData(remaining: chunkSize)
                    }
                case .readingData(let remaining):
                    guard cursor < end else { return .incomplete }
                    let avail = min(remaining, end - cursor)
                    if avail > 0 {
                        output.append(buffer[cursor..<(cursor + avail)])
                        cursor += avail
                    }
                    let nextRem = remaining - avail
                    if nextRem == 0 {
                        phase = .readingDataCRLF
                    } else {
                        phase = .readingData(remaining: nextRem)
                        return .incomplete
                    }
                case .readingDataCRLF:
                    guard end - cursor >= 2 else { return .incomplete }
                    if buffer[cursor..<(cursor + 2)] != Self.crlf {
                        phase = .invalid
                        return .invalid
                    }
                    cursor += 2
                    phase = .readingSize
                case .readingTrailers:
                    guard cursor + 2 <= end else { return .incomplete }
                    if buffer[cursor..<(cursor + 2)] == Self.crlf {
                        cursor += 2
                        phase = .done
                        return .complete(output)
                    }
                    if let trailerEnd = buffer.range(of: Self.doubleCrlf, options: [], in: cursor..<end) {
                        cursor = trailerEnd.upperBound
                        phase = .done
                        return .complete(output)
                    }
                    if end - cursor > 8192 {
                        phase = .invalid
                        return .invalid
                    }
                    return .incomplete
                }
            }
        }
    }

    private final class ReceiveState {
        var buffer = Data()
        var parsedHeader: ParsedHTTPHeader?
        var chunkDecoder: IncrementalChunkedDecoder?
        var sent100Continue = false
        var idleTimeoutWork: DispatchWorkItem?

        init() {
            buffer.reserveCapacity(8192)
        }
    }

    private struct ParsedHTTPHeader {
        let text: String
        let headers: [String: String]
        let bodyStartOffset: Int
        let contentLength: Int
        let isChunked: Bool
        let expectsContinue: Bool
    }

    private static func isLoopbackConnection(_ connection: NWConnection) -> Bool {
        let ep = connection.currentPath?.remoteEndpoint ?? connection.endpoint
        if case let .hostPort(host, _) = ep {
            let raw = "\(host)".lowercased()
            return raw == "127.0.0.1" || raw == "::1" || raw.hasPrefix("::ffff:127.0.0.1") || raw == "localhost"
        }
        return false
    }

    private func untrackConnection(_ connection: NWConnection) {
        let key = ObjectIdentifier(connection)
        activeConnections.removeValue(forKey: key)
    }

    private func refreshIdleTimeout(for connection: NWConnection, state: ReceiveState, seconds: TimeInterval = 25.0) {
        state.idleTimeoutWork?.cancel()
        let work = DispatchWorkItem { [weak self, weak connection] in
            guard let conn = connection else { return }
            self?.untrackConnection(conn)
            conn.cancel()
        }
        state.idleTimeoutWork = work
        ioQueue.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func handleConnection(_ connection: NWConnection) {
        // 限制最大并发连接数（防半连接风暴撑爆 2GB RAM iPhone 7）
        if activeConnections.count >= 40 {
            let body = Data("{\"ok\":false,\"error\":\"并发连接数已达上限，请稍后重试\"}".utf8)
            let header = "HTTP/1.1 503 Service Unavailable\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            connection.start(queue: ioQueue)
            connection.send(content: Data(header.utf8) + body, completion: .contentProcessed { _ in
                connection.cancel()
            })
            return
        }
        let key = ObjectIdentifier(connection)
        activeConnections[key] = connection
        let state = ReceiveState()

        connection.stateUpdateHandler = { [weak self, weak connection] connState in
            guard let self = self, let conn = connection else { return }
            switch connState {
            case .failed, .cancelled:
                state.idleTimeoutWork?.cancel()
                self.broadcastHub.removeSubscriber(id: ObjectIdentifier(conn))
                self.untrackConnection(conn)
            default:
                break
            }
        }
        connection.start(queue: ioQueue)
        refreshIdleTimeout(for: connection, state: state, seconds: 25.0)
        receiveLoop(connection: connection, state: state)
    }

    private func receiveLoop(connection: NWConnection, state: ReceiveState) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self else {
                state.idleTimeoutWork?.cancel()
                connection.cancel()
                return
            }
            if error != nil {
                state.idleTimeoutWork?.cancel()
                self.untrackConnection(connection)
                connection.cancel()
                return
            }

            if let data = data, !data.isEmpty {
                state.buffer.append(data)
                // 每次有新分片到达即自动续期空闲超时，保证弱网上传多图大工程不会在第 30 秒被硬切断
                self.refreshIdleTimeout(for: connection, state: state, seconds: 25.0)
            }

            if state.buffer.count > 16 * 1024 * 1024 {
                state.idleTimeoutWork?.cancel()
                self.sendResponse(connection: connection, status: "413 Payload Too Large", contentType: "application/json; charset=utf-8", body: Data("{\"ok\":false,\"error\":\"请求体超过 16MB 上限\"}".utf8))
                return
            }

            if state.parsedHeader == nil {
                let sep = Data("\r\n\r\n".utf8)
                if let headerRange = state.buffer.range(of: sep) {
                    if headerRange.lowerBound > 65536 {
                        state.idleTimeoutWork?.cancel()
                        self.sendResponse(connection: connection, status: "431 Request Header Fields Too Large", contentType: "application/json; charset=utf-8", body: Data("{\"ok\":false,\"error\":\"请求头超过 64KB 上限\"}".utf8))
                        return
                    }
                    let headerData = state.buffer[..<headerRange.lowerBound]
                    let headerText = String(data: headerData, encoding: .utf8) ?? ""
                    let hdrMap = Self.parseHeadersMap(headerText)
                    let cl = max(0, Int(hdrMap["content-length"] ?? "0") ?? 0)
                    if cl > 16 * 1024 * 1024 {
                        state.idleTimeoutWork?.cancel()
                        self.sendResponse(connection: connection, status: "413 Payload Too Large", contentType: "application/json; charset=utf-8", body: Data("{\"ok\":false,\"error\":\"Content-Length 超过 16MB 上限\"}".utf8))
                        return
                    }
                    let isChunked = (hdrMap["transfer-encoding"]?.lowercased().contains("chunked") == true)
                    let expectsCont = (hdrMap["expect"]?.lowercased().contains("100-continue") == true)
                    let parsed = ParsedHTTPHeader(
                        text: headerText,
                        headers: hdrMap,
                        bodyStartOffset: headerRange.upperBound,
                        contentLength: cl,
                        isChunked: isChunked,
                        expectsContinue: expectsCont
                    )
                    state.parsedHeader = parsed
                    // 移除按请求头盲目 reserveCapacity(最高 16MB)，避免畸形 Content-Length 瞬间触发 Jetsam
                    if expectsCont && !state.sent100Continue {
                        state.sent100Continue = true
                        connection.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), completion: .contentProcessed { _ in })
                    }
                } else if state.buffer.count > 65536 {
                    state.idleTimeoutWork?.cancel()
                    self.sendResponse(connection: connection, status: "431 Request Header Fields Too Large", contentType: "application/json; charset=utf-8", body: Data("{\"ok\":false,\"error\":\"请求头超过 64KB 上限\"}".utf8))
                    return
                }
            }

            if let h = state.parsedHeader {
                if h.isChunked {
                    let decoder = state.chunkDecoder ?? {
                        let d = IncrementalChunkedDecoder(startOffset: h.bodyStartOffset)
                        state.chunkDecoder = d
                        return d
                    }()
                    switch decoder.advance(in: state.buffer) {
                    case .complete(let decodedBody):
                        state.idleTimeoutWork?.cancel()
                        let isLoopback = Self.isLoopbackConnection(connection)
                        self.workerQueue.async { [weak self] in
                            self?.routeRequest(
                                connection: connection,
                                headerText: h.text,
                                headers: h.headers,
                                bodyData: decodedBody,
                                isLoopback: isLoopback
                            )
                        }
                        return
                    case .invalid:
                        state.idleTimeoutWork?.cancel()
                        self.sendJSON(connection: connection, status: "400 Bad Request", object: ["ok": false, "error": "无效的 chunked 分块请求体"])
                        return
                    case .incomplete:
                        if isComplete {
                            state.idleTimeoutWork?.cancel()
                            self.sendJSON(connection: connection, status: "400 Bad Request", object: ["ok": false, "error": "分块请求体传输未完成即中断"])
                            return
                        }
                    }
                } else {
                    let receivedBodyCount = state.buffer.count - h.bodyStartOffset
                    if receivedBodyCount >= h.contentLength {
                        state.idleTimeoutWork?.cancel()
                        let bodyEnd = h.bodyStartOffset + h.contentLength
                        let bodySlice = Data(state.buffer[h.bodyStartOffset..<bodyEnd])
                        let isLoopback = Self.isLoopbackConnection(connection)
                        self.workerQueue.async { [weak self] in
                            self?.routeRequest(
                                connection: connection,
                                headerText: h.text,
                                headers: h.headers,
                                bodyData: bodySlice,
                                isLoopback: isLoopback
                            )
                        }
                        return
                    } else if isComplete {
                        // 对端提前发送 FIN 但字节数不足 Content-Length：拒绝残缺半包，绝不送入 JSON 解析器
                        state.idleTimeoutWork?.cancel()
                        self.sendJSON(
                            connection: connection,
                            status: "400 Bad Request",
                            object: ["ok": false, "error": "HTTP 请求体不完整 (\(receivedBodyCount)/\(h.contentLength) 字节)"]
                        )
                        return
                    }
                }
            }

            if isComplete {
                state.idleTimeoutWork?.cancel()
                self.untrackConnection(connection)
                connection.cancel()
            } else {
                self.receiveLoop(connection: connection, state: state)
            }
        }
    }

    private enum ChunkDecodeStatus {
        case incomplete
        case complete(Data)
        case invalid
    }

    private static func parseHeadersMap(_ headerText: String) -> [String: String] {
        var map: [String: String] = [:]
        for line in headerText.components(separatedBy: "\r\n").dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2 {
                let k = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
                let v = parts[1].trimmingCharacters(in: .whitespaces)
                map[k] = v
            }
        }
        return map
    }

    private static func isSameOriginOrNonBrowser(headers: [String: String]) -> Bool {
        guard let origin = headers["origin"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !origin.isEmpty else {
            // CLI / Python / Go 激活器 / 同源 GET 请求均不带跨站 Origin
            return true
        }
        guard let originURL = URL(string: origin), let originHost = originURL.host?.lowercased() else {
            return false
        }
        if let reqHostHeader = headers["host"]?.lowercased() {
            // 兼容 IPv6 字面量 Host（如 [fe80::1]:8900），避免 split(":") 截断错误
            let reqHostOnly: String
            if reqHostHeader.hasPrefix("[") {
                if let closeIdx = reqHostHeader.firstIndex(of: "]") {
                    reqHostOnly = String(reqHostHeader[...closeIdx])
                } else {
                    reqHostOnly = reqHostHeader
                }
            } else {
                reqHostOnly = reqHostHeader.split(separator: ":").first.map(String.init) ?? reqHostHeader
            }
            let normalizedOriginHost = originHost.contains(":") && !originHost.hasPrefix("[") ? "[\(originHost)]" : originHost
            let fullOriginHostPort: String
            if let p = originURL.port {
                fullOriginHostPort = "\(normalizedOriginHost):\(p)"
            } else {
                fullOriginHostPort = normalizedOriginHost
            }
            // 严格要求 Origin 与当前访问的 Host:Port 完全一致，阻止跨站网页跨域操控本地自动化接口（直接打开 IP:8900 免口令直通）
            if fullOriginHostPort == reqHostHeader || (originURL.port == nil && normalizedOriginHost == reqHostOnly) {
                return true
            }
        }
        return false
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

    private func routeRequest(
        connection: NWConnection,
        headerText: String,
        headers: [String: String],
        bodyData: Data,
        isLoopback: Bool
    ) {
        autoreleasepool {
        let firstLine = headerText.components(separatedBy: "\r\n").first ?? ""
        let parts = firstLine.split(separator: " ")
        let method = parts.count > 0 ? String(parts[0]).uppercased() : "GET"
        let rawPath = parts.count > 1 ? String(parts[1]) : "/"
        let rawRoute = rawPath.split(separator: "?").first.map(String.init) ?? "/"
        let path = rawRoute.removingPercentEncoding ?? rawRoute
        let query = parseQueryParams(rawPath)

        // 跨站恶意网页 CSRF 防御（拦截任何外部域名网页通过浏览器跨域请求本地接口，局域网内浏览器直接打开 IP:8900 免口令秒进）
        if !Self.isSameOriginOrNonBrowser(headers: headers) {
            sendJSON(connection: connection, status: "403 Forbidden", object: ["ok": false, "error": "禁止跨站网页访问本地自动化接口"])
            return
        }

        if method == "OPTIONS" {
            sendResponse(connection: connection, status: "204 No Content", contentType: "text/plain", body: Data())
            return
        }

        let jsonBody = (try? JSONSerialization.jsonObject(with: bodyData)) as? [String: Any]

        switch (method, path) {
        case ("GET", "/"):
            sendResponse(
                connection: connection,
                status: "200 OK",
                contentType: "text/html; charset=utf-8",
                body: Self.studioHTMLData
            )
        case ("GET", "/api/stream/mjpeg"):
            let q = Double(query["q"] ?? "0.58") ?? 0.58
            let fps = Int(query["fps"] ?? "10") ?? 10
            let added = broadcastHub.addSubscriber(
                connection: connection,
                quality: q,
                fps: fps,
                onUnauthorized: { [weak self] in
                    if let selfDrv = self?.controller.jsRuntime.driver as? SelfRunnerDriver {
                        selfDrv.markUnauthorized()
                    }
                },
                onDisconnect: { [weak self] conn in
                    self?.ioQueue.async {
                        self?.untrackConnection(conn)
                    }
                    conn.cancel()
                }
            )
            if !added {
                sendJSON(connection: connection, status: "429 Too Many Requests", object: ["ok": false, "error": "MJPEG 实时流观众已达上限 (6)"])
            }
            return
        case ("GET", "/api/status"):
            let st = controller.buildStatusDictionary()
            sendJSON(connection: connection, object: st)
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
            controller.pairingController.markExternalActivationInProgress()
            // 若冷启单包自激活已率先完成握手，直接复用已激活会话返回成功，严禁覆盖会话 UUID 引发双向并发撞车！
            if controller.jsRuntime.driver.isActive {
                LogStore.shared.info("驱动已通过本机自激活就绪，外部 /api/probe/xctest 自动复用现有授权会话防撞车。")
                sendJSON(connection: connection, object: ["ok": true, "loadedCount": 8, "reusedActiveDriver": true])
                return
            }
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
            guard nodeTreeSemaphore.wait(timeout: .now() + 11.0) == .success else {
                sendJSON(connection: connection, status: "429 Too Many Requests", object: ["ok": false, "error": "节点树查询繁忙，请稍候重试"])
                return
            }
            defer { nodeTreeSemaphore.signal() }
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
        case ("POST", "/api/nodes/region"):
            guard nodeTreeSemaphore.wait(timeout: .now() + 10.0) == .success else {
                sendJSON(connection: connection, status: "429 Too Many Requests", object: ["ok": false, "error": "局部节点探测繁忙，请稍候重试"])
                return
            }
            defer { nodeTreeSemaphore.signal() }
            func parseRegionNum(_ v: Any) -> Double? {
                if let n = v as? NSNumber { return n.doubleValue }
                if let d = v as? Double { return d }
                if let i = v as? Int { return Double(i) }
                if let s = v as? String { return Double(s) }
                return nil
            }
            guard let rawArr = jsonBody?["region"] as? [Any],
                  rawArr.count >= 4,
                  let rx = parseRegionNum(rawArr[0]),
                  let ry = parseRegionNum(rawArr[1]),
                  let rw = parseRegionNum(rawArr[2]),
                  let rh = parseRegionNum(rawArr[3]),
                  rw > 0, rh > 0 else {
                sendJSON(connection: connection, status: "400 Bad Request", object: ["ok": false, "error": "请提供有效的 region: [x, y, w, h] 参数"])
                return
            }
            let maxNodes = (jsonBody?["maxNodes"] as? NSNumber)?.intValue ?? 260
            let res = SelfRunnerBridge.dumpNodesInRegion(
                x: rx,
                y: ry,
                width: rw,
                height: rh,
                maxNodes: maxNodes
            )
            sendJSON(connection: connection, object: res)
        case ("POST", "/api/nodes/points"):
            guard nodeTreeSemaphore.wait(timeout: .now() + 10.0) == .success else {
                sendJSON(connection: connection, status: "429 Too Many Requests", object: ["ok": false, "error": "多坐标节点探测繁忙，请稍候重试"])
                return
            }
            defer { nodeTreeSemaphore.signal() }
            func parsePointNum(_ v: Any?) -> Double? {
                guard let val = v else { return nil }
                if let n = val as? NSNumber { return n.doubleValue }
                if let d = val as? Double { return d }
                if let i = val as? Int { return Double(i) }
                if let s = val as? String { return Double(s) }
                return nil
            }
            var nsPoints: [[NSNumber]] = []
            if let rawPts = jsonBody?["points"] as? [Any] {
                for item in rawPts {
                    if let pair = item as? [Any], pair.count >= 2,
                       let px = parsePointNum(pair[0]), let py = parsePointNum(pair[1]) {
                        nsPoints.append([NSNumber(value: px), NSNumber(value: py)])
                    } else if let dict = item as? [String: Any],
                              let px = parsePointNum(dict["x"]), let py = parsePointNum(dict["y"]) {
                        nsPoints.append([NSNumber(value: px), NSNumber(value: py)])
                    }
                }
            } else if let px = parsePointNum(jsonBody?["x"]), let py = parsePointNum(jsonBody?["y"]) {
                nsPoints.append([NSNumber(value: px), NSNumber(value: py)])
            }
            guard !nsPoints.isEmpty else {
                sendJSON(connection: connection, status: "400 Bad Request", object: ["ok": false, "error": "请提供有效的 points: [[x, y], ...] 坐标数组"])
                return
            }
            let maxDepth = (jsonBody?["maxDepth"] as? NSNumber)?.intValue ?? 4
            let res = SelfRunnerBridge.dumpNodes(atPoints: nsPoints, maxLocalDepth: maxDepth)
            sendJSON(connection: connection, object: res)
        case ("GET", "/api/screenshot"):
            guard screenshotSemaphore.wait(timeout: .now() + 5.0) == .success else {
                sendJSON(connection: connection, status: "429 Too Many Requests", object: ["ok": false, "error": "截屏队列繁忙"])
                return
            }
            defer { screenshotSemaphore.signal() }
            let q = Double(query["q"] ?? "0.62") ?? 0.62
            do {
                let data = try SelfRunnerBridge.captureScreenshotJPEG(quality: q)
                sendResponse(connection: connection, status: "200 OK", contentType: "image/jpeg", body: data)
            } catch {
                let errMsg = error.localizedDescription
                if errMsg.lowercased().contains("not authorized") {
                    // 偶发子系统未预热时尝试一次轻量节点探针后自动重试截屏
                    _ = SelfRunnerBridge.dumpForegroundNodes(maxDepth: 6, maxNodes: 30, maxChildren: 20, includeSpringBoard: false)
                    if let retryData = try? SelfRunnerBridge.captureScreenshotJPEG(quality: q) {
                        sendResponse(connection: connection, status: "200 OK", contentType: "image/jpeg", body: retryData)
                        return
                    }
                    if let selfDrv = controller.jsRuntime.driver as? SelfRunnerDriver {
                        selfDrv.markUnauthorized()
                    }
                }
                sendJSON(connection: connection, status: "503 Service Unavailable", object: ["ok": false, "error": errMsg])
            }
        case ("POST", "/api/ocr"):
            guard heavyVisionSemaphore.wait(timeout: .now() + 4.0) == .success else {
                sendJSON(connection: connection, status: "429 Too Many Requests", object: ["ok": false, "error": "OCR 队列繁忙"])
                return
            }
            defer { heavyVisionSemaphore.signal() }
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
            guard heavyVisionSemaphore.wait(timeout: .now() + 3.0) == .success else {
                sendJSON(connection: connection, status: "429 Too Many Requests", object: ["ok": false, "error": "找图队列繁忙"])
                return
            }
            defer { heavyVisionSemaphore.signal() }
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
        case ("POST", "/api/vision/slider-gap"):
            var region: NodeRect?
            if let arr = jsonBody?["region"] as? [NSNumber], arr.count >= 4 {
                region = NodeRect(x: arr[0].doubleValue, y: arr[1].doubleValue, width: arr[2].doubleValue, height: arr[3].doubleValue)
            }
            let skipLeft = (jsonBody?["skipLeftRatio"] as? NSNumber)?.doubleValue ?? 0.24
            let boxSize = (jsonBody?["boxSize"] as? NSNumber)?.intValue ?? 0
            let t0 = Date()
            let gap = VisionEngine.detectSliderGap(regionPt: region, skipLeftRatio: skipLeft, expectedBoxSizePt: boxSize)
            let costMs = Int(Date().timeIntervalSince(t0) * 1000)
            var resp: [String: Any] = ["ok": gap != nil, "costMs": costMs]
            if let gap = gap {
                resp["gap"] = gap
            }
            sendJSON(connection: connection, object: resp)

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
            let list = controller.scriptStore.allScriptsSnapshot().map { $0.toDictionary() }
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
            guard slowRouteSemaphore.wait(timeout: .now() + 2.0) == .success else {
                sendJSON(connection: connection, status: "429 Too Many Requests", object: ["ok": false, "error": "并发单步表达式过多，请稍后重试"])
                return
            }
            defer { slowRouteSemaphore.signal() }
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
        case ("GET", "/api/fs/download"):
            let rel = query["path"] ?? ""
            guard let url = JSFileSystemBridge.resolveSafeDataURL(rel),
                  url != JSFileSystemBridge.dataRootURL else {
                sendJSON(connection: connection, status: "400 Bad Request", object: ["ok": false, "error": "非法下载路径"])
                return
            }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir),
                  !isDir.boolValue,
                  let rawData = JSFileSystemBridge.withFileLock({ try? Data(contentsOf: url) }) else {
                sendJSON(connection: connection, status: "404 Not Found", object: ["ok": false, "error": "文件不存在: \(rel)"])
                return
            }
            let ext = url.pathExtension.lowercased()
            let mime: String
            switch ext {
            case "png": mime = "image/png"
            case "jpg", "jpeg": mime = "image/jpeg"
            case "json": mime = "application/json; charset=utf-8"
            case "txt", "csv", "js": mime = "text/plain; charset=utf-8"
            default: mime = "application/octet-stream"
            }
            let safeFileName = url.lastPathComponent.replacingOccurrences(of: "\"", with: "_")
            sendResponse(
                connection: connection,
                status: "200 OK",
                contentType: mime,
                body: rawData,
                extraHeaders: ["Content-Disposition: attachment; filename=\"\(safeFileName)\""]
            )
        case ("POST", "/api/fs/write-raw"):
            let rel = query["path"] ?? ""
            let ok = JSFileSystemBridge.writeRawData(relativePath: rel, data: bodyData)
            sendJSON(
                connection: connection,
                status: ok ? "200 OK" : "400 Bad Request",
                object: ["ok": ok, "path": rel, "bytes": bodyData.count]
            )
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
                try JSFileSystemBridge.withFileLock {
                    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try content.write(to: url, atomically: true, encoding: .utf8)
                }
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
            let ok = sysBridge.saveToAlbumFromExternalAPI(src)
            sendJSON(connection: connection, object: ["ok": ok])
        case ("POST", "/api/album/clean"):
            let keepLast = (jsonBody?["keepLast"] as? NSNumber)?.intValue ?? Int(query["keepLast"] ?? "0") ?? 0
            let sysBridge = JSSystemBridge()
            let removed = sysBridge.cleanAlbum(keepLastCount: keepLast)
            sendJSON(connection: connection, object: ["ok": true, "removed": removed, "keepLast": max(0, keepLast)])

        // 后台保活、画中画、云控集群与免电脑自配对控制
        case ("POST", "/api/keepalive/toggle"):
            let next = (jsonBody?["enabled"] as? Bool) ?? !controller.keepAliveManager.isBackgroundAudioActive
            let nextLoc = (jsonBody?["location"] as? Bool)
            controller.keepAliveManager.setBackgroundAudioEnabled(next)
            if let loc = nextLoc {
                controller.keepAliveManager.setLocationKeepAliveEnabled(loc)
            }
            sendJSON(connection: connection, object: [
                "ok": true,
                "keepAliveActive": next,
                "locationKeepAliveActive": nextLoc ?? controller.keepAliveManager.isLocationKeepAliveActive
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
            controller.pairingController.markExternalActivationInProgress()
            let kind = query["kind"] ?? "rp"
            let ok = controller.pairingController.importPairingFile(data: bodyData, kind: kind)
            sendJSON(connection: connection, object: ["ok": ok])
        case ("POST", "/api/pair/relay-config"):
            controller.pairingController.markExternalActivationInProgress()
            let hostIP = (jsonBody?["relayHostIP"] as? String) ?? ""
            let port = (jsonBody?["relayPort"] as? Int) ?? 9101
            controller.pairingController.updateRelayConfig(hostIP: hostIP, port: port)
            var updatedPkgSrv = controller.packageStore.packageServerBaseURL
            if let pkgSrv = (jsonBody?["packageServerURL"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !pkgSrv.isEmpty {
                let currentSrv = controller.packageStore.packageServerBaseURL
                // 若当前为空、出厂默认值或同样指向本地激活器 :9100 端口，自动随电脑当前网段 IP 同步更新
                if currentSrv.isEmpty || currentSrv == "http://192.168.1.100:9100" || currentSrv.hasSuffix(":9100") {
                    updatedPkgSrv = pkgSrv
                    DispatchQueue.main.async {
                        self.controller.packageStore.packageServerBaseURL = pkgSrv
                    }
                }
            }
            sendJSON(connection: connection, object: [
                "ok": true,
                "relayHostIP": hostIP,
                "relayPort": port,
                "packageServerURL": updatedPkgSrv
            ])

        // 加密脚本包管理（按编号下载 / 局域网推送安装 / 参数读取与保存 / 运行）与 VS Code 工程局域网直发调试
        case ("GET", "/api/packages"):
            let pkgs = controller.packageStore.packagesSnapshot().map { $0.toDictionary() }
            sendJSON(connection: connection, object: [
                "ok": true,
                "serverURL": controller.packageStore.packageServerBaseURL,
                "selectedCode": controller.packageStore.selectedPackageCode,
                "packages": pkgs
            ])
        case ("POST", "/api/packages/download"):
            guard slowRouteSemaphore.wait(timeout: .now() + 2.0) == .success else {
                sendJSON(connection: connection, status: "429 Too Many Requests", object: ["ok": false, "error": "已有下载任务正在执行"])
                return
            }
            defer { slowRouteSemaphore.signal() }
            let code = (jsonBody?["code"] as? String) ?? query["code"] ?? ""
            let srv = jsonBody?["serverURL"] as? String
            let sem = DispatchSemaphore(value: 0)
            let box = LockedResultBox<(Bool, String)>((false, "下载超时 (>45s)"))
            controller.packageStore.downloadAndInstallPackage(byCode: code, serverBaseOverride: srv) { ok, msg in
                box.set((ok, msg))
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 45.0)
            let (dlOk, dlMsg) = box.get()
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
        } // autoreleasepool
    }

    private func sendJSON(connection: NWConnection, status: String = "200 OK", object: Any) {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [])) ?? Data("{}".utf8)
        sendResponse(connection: connection, status: status, contentType: "application/json; charset=utf-8", body: data)
    }

    private func sendResponse(
        connection: NWConnection,
        status: String,
        contentType: String,
        body: Data,
        extraHeaders: [String] = []
    ) {
        var lines = [
            "HTTP/1.1 \(status)",
            "Content-Type: \(contentType)",
            "Content-Length: \(body.count)",
            "Cache-Control: no-store",
            "X-Frame-Options: DENY"
        ]
        lines.append(contentsOf: extraHeaders)
        lines.append("Connection: close")
        lines.append("")
        lines.append("")
        let header = lines.joined(separator: "\r\n")
        let headerData = Data(header.utf8)

        // 20s 写完成超时兜底，彻底防止对端 TCP Zero-Window 网络黑洞导致 NWConnection 句柄永久泄漏
        let writeGuard = DispatchWorkItem { [weak self, weak connection] in
            guard let conn = connection else { return }
            self?.untrackConnection(conn)
            conn.cancel()
        }
        ioQueue.asyncAfter(deadline: .now() + 20.0, execute: writeGuard)

        // 使用 NWConnection.batch 分段发送 header 与 body，零额外大块内存拼接拷贝
        connection.batch {
            if body.isEmpty {
                connection.send(content: headerData, completion: .contentProcessed { [weak self] _ in
                    writeGuard.cancel()
                    self?.ioQueue.async {
                        self?.untrackConnection(connection)
                    }
                    connection.cancel()
                })
            } else {
                connection.send(content: headerData, completion: .idempotent)
                connection.send(content: body, completion: .contentProcessed { [weak self] _ in
                    writeGuard.cancel()
                    self?.ioQueue.async {
                        self?.untrackConnection(connection)
                    }
                    connection.cancel()
                })
            }
        }
    }

    private static let studioHTMLData: Data = Data(studioHTML.utf8)

    // MARK: - 内置电脑端专业级三栏可视化 Web Studio Pro v0.5.0 (对标并超越 AScript/EasyClick: 多属性自由勾选 + 实时全屏命中高亮 + 8x放大镜多点找色 + 截小图模板库 + 区域OCR)
    private static let studioHTML = #"""
<!doctype html>
<html lang="zh-CN">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width,initial-scale=1" />
  <title>iAutoJS Studio Pro — 多参节点检索 · 多点图色 · 找图 · OCR 一体化工作台</title>
  <style>
    :root {
      --bg:#0b0f14; --panel:#131922; --panel2:#0d1219; --panel3:#18202c; --bd:#263142;
      --tx:#e6edf3; --sub:#8b98a9; --acc:#2f81f7; --ok:#3fb950; --warn:#e3b341; --err:#f85149; --purp:#a371f7;
    }
    * { box-sizing:border-box; }
    body { margin:0; background:var(--bg); color:var(--tx); font:12.5px/1.45 -apple-system,BlinkMacSystemFont,"Segoe UI","PingFang SC","Microsoft YaHei",sans-serif; height:100vh; display:flex; flex-direction:column; overflow:hidden; }
    header { height:44px; background:var(--panel); border-bottom:1px solid var(--bd); padding:0 12px; display:flex; align-items:center; justify-content:space-between; gap:8px; flex-shrink:0; }
    .brand { display:flex; align-items:center; gap:7px; font-weight:700; font-size:14px; flex-wrap:wrap; }
    .badge { font-size:11px; padding:2px 8px; border-radius:99px; background:#1e2736; color:var(--sub); font-weight:600; }
    .badge.ok { background:rgba(63,185,80,.16); color:var(--ok); border:1px solid rgba(63,185,80,.38); }
    .badge.warn { background:rgba(227,179,65,.16); color:var(--warn); border:1px solid rgba(227,179,65,.38); }
    .badge.err { background:rgba(248,81,73,.16); color:var(--err); border:1px solid rgba(248,81,73,.38); }
    .top-actions { display:flex; align-items:center; gap:5px; flex-wrap:wrap; }

    button, select, input, textarea { font:inherit; color:var(--tx); }
    button { background:var(--acc); border:none; border-radius:5px; padding:4px 9px; cursor:pointer; font-weight:600; font-size:12px; transition:filter .12s; white-space:nowrap; }
    button:hover { filter:brightness(1.1); }
    button.sec { background:#1b2331; border:1px solid var(--bd); font-weight:500; }
    button.ok { background:#238636; }
    button.warn { background:#9e6a03; }
    button.danger { background:var(--err); }
    button.active { outline:1.5px solid #58a6ff; background:#1c3b6e; color:#fff; }
    button.xs { padding:2px 7px; font-size:11px; border-radius:4px; }
    select, input[type="text"], input[type="number"] { background:var(--panel2); border:1px solid var(--bd); border-radius:5px; padding:3px 7px; font-size:12px; outline:none; }
    select:focus, input[type="text"]:focus, input[type="number"]:focus { border-color:#58a6ff; }
    input[type="checkbox"] { accent-color:var(--acc); cursor:pointer; }

    .workspace { flex:1; display:grid; grid-template-columns: 368px 488px 1fr; gap:1px; background:var(--bd); min-height:0; }
    .col { background:var(--panel); display:flex; flex-direction:column; min-height:0; overflow:hidden; }
    .col-hd { padding:6px 10px; background:var(--panel2); border-bottom:1px solid var(--bd); display:flex; align-items:center; justify-content:space-between; gap:6px; flex-shrink:0; font-weight:600; font-size:12px; }
    .toolbar { padding:5px 8px; border-bottom:1px solid var(--bd); display:flex; flex-wrap:wrap; gap:4px; align-items:center; flex-shrink:0; }

    /* 左栏：真机屏幕与 8x 像素放大镜 */
    .screen-stage { flex:1; background:#070a0e; display:flex; align-items:center; justify-content:center; padding:8px; position:relative; min-height:0; overflow:hidden; }
    .canvas-box { position:relative; box-sizing:content-box; line-height:0; border:1px solid var(--bd); border-radius:10px; overflow:hidden; box-shadow:0 8px 24px rgba(0,0,0,.55); flex-shrink:0; }
    #screenImg { display:block; width:100%; height:100%; object-fit:fill; user-select:none; -webkit-user-drag:none; }
    #overlayCanvas { position:absolute; left:0; top:0; width:100%; height:100%; cursor:crosshair; }
    .loupe-box { position:absolute; right:10px; top:10px; width:116px; background:rgba(13,18,25,.94); border:1px solid #58a6ff; border-radius:8px; padding:5px; pointer-events:none; display:none; box-shadow:0 6px 18px rgba(0,0,0,.65); z-index:20; text-align:center; }
    .loupe-box canvas { width:104px; height:104px; image-rendering:pixelated; border-radius:4px; border:1px solid var(--bd); display:block; margin:0 auto 4px; }
    .loupe-meta { font:10.5px/1.3 Consolas,Menlo,monospace; color:#e6edf3; }
    .coord-bar { padding:5px 10px; border-top:1px solid var(--bd); background:var(--panel2); font-family:Consolas,Menlo,monospace; font-size:11px; color:var(--sub); display:flex; justify-content:space-between; align-items:center; flex-shrink:0; }
    .color-chip { display:inline-block; width:11px; height:11px; border-radius:3px; border:1px solid #fff; vertical-align:middle; margin-right:4px; }

    /* 中栏：三大工作台页签 (节点检索 / 图色助手 / OCR与手势) */
    .tab-bar { display:flex; background:var(--panel2); border-bottom:1px solid var(--bd); flex-shrink:0; }
    .tab-btn { flex:1; padding:8px 6px; text-align:center; font-weight:600; font-size:12px; color:var(--sub); cursor:pointer; border-bottom:2px solid transparent; background:transparent; border-radius:0; }
    .tab-btn:hover { color:var(--tx); background:rgba(255,255,255,.03); }
    .tab-btn.active { color:#58a6ff; border-bottom-color:#58a6ff; background:rgba(47,129,247,.08); outline:none; }
    .tab-pane { display:none; flex:1; flex-direction:column; min-height:0; overflow:hidden; }
    .tab-pane.active { display:flex; }

    /* 节点树与类型快筛胶囊 */
    .chip-row { display:flex; gap:4px; flex-wrap:wrap; padding:5px 8px; border-bottom:1px solid var(--bd); background:#10161f; flex-shrink:0; }
    .chip { padding:2px 7px; border-radius:99px; font-size:11px; background:#1b2331; color:var(--sub); cursor:pointer; border:1px solid transparent; user-select:none; }
    .chip:hover { color:var(--tx); }
    .chip.active { background:#1c3b6e; color:#fff; border-color:#58a6ff; font-weight:600; }
    .tree-list { flex:1; min-height:130px; overflow:auto; padding:4px 6px; font-family:Consolas,Menlo,monospace; font-size:11.5px; }
    .tree-row { padding:2.5px 6px; border-radius:4px; cursor:pointer; white-space:nowrap; overflow:hidden; text-overflow:ellipsis; color:#c9d1d9; display:flex; align-items:center; gap:4px; }
    .tree-row:hover { background:#1d2635; }
    .tree-row.sel { background:#1f3d73; color:#fff; font-weight:600; }
    .tree-row.multi-hit { border-left:2px solid var(--warn); }
    .tree-twisty { display:inline-block; width:12px; text-align:center; color:var(--sub); font-size:10px; flex-shrink:0; }
    .tree-type { color:#79c0ff; }
    .tree-txt { color:#a5d6ff; }
    .tree-id { color:#d2a8ff; }

    /* 多参数自由勾选与代码生成器 */
    .builder-panel { border-top:2px solid var(--bd); background:var(--panel2); padding:8px 10px; overflow-y:auto; flex-shrink:0; max-height:62%; display:flex; flex-direction:column; gap:6px; }
    .sec-title { display:flex; justify-content:space-between; align-items:center; gap:6px; font-size:11.5px; font-weight:700; color:#c9d1d9; }
    .attr-list { display:flex; flex-direction:column; gap:4px; background:#0a0e14; border:1px solid var(--bd); border-radius:6px; padding:6px; }
    .attr-row { display:grid; grid-template-columns: 78px 66px 1fr; gap:4px; align-items:center; font-size:11.5px; }
    .attr-row label { display:flex; align-items:center; gap:4px; cursor:pointer; color:#c9d1d9; font-family:Consolas,Menlo,monospace; white-space:nowrap; overflow:hidden; }
    .attr-row select { padding:2px 4px; font-size:11px; }
    .attr-row input[type="text"], .attr-row input[type="number"] { padding:2px 6px; font-size:11.5px; font-family:Consolas,Menlo,monospace; width:100%; }
    .attr-inline { display:flex; flex-wrap:wrap; gap:8px; align-items:center; padding:2px 2px; font-size:11.5px; font-family:Consolas,Menlo,monospace; }
    .attr-inline label { display:flex; align-items:center; gap:3px; cursor:pointer; color:#c9d1d9; }

    .action-pills { display:flex; flex-wrap:wrap; gap:4px; }
    .act-pill { padding:3px 7px; border-radius:5px; font-size:11px; background:#19212e; border:1px solid var(--bd); color:#c9d1d9; cursor:pointer; user-select:none; }
    .act-pill:hover { border-color:#58a6ff; }
    .act-pill.active { background:#1f4380; border-color:#58a6ff; color:#fff; font-weight:600; }

    .code-box { width:100%; min-height:52px; max-height:95px; background:#070a0f; border:1px solid #304057; border-radius:6px; padding:6px 8px; font:12px/1.45 Consolas,Menlo,monospace; color:#7ee787; resize:vertical; outline:none; }
    .code-box:focus { border-color:#58a6ff; }
    .btn-bar { display:flex; gap:5px; flex-wrap:wrap; align-items:center; }

    /* 图色与模板工作台卡片 */
    .tool-scroll { flex:1; overflow-y:auto; padding:8px 10px; display:flex; flex-direction:column; gap:10px; }
    .card { background:var(--panel2); border:1px solid var(--bd); border-radius:7px; padding:8px 10px; display:flex; flex-direction:column; gap:6px; }
    .pt-list { display:flex; flex-direction:column; gap:3px; max-height:135px; overflow-y:auto; font:11px/1.4 Consolas,Menlo,monospace; }
    .pt-item { display:flex; align-items:center; justify-content:space-between; gap:6px; background:#090d13; padding:3px 6px; border-radius:4px; border:1px solid #1d2635; }
    .tpl-grid { display:grid; grid-template-columns:repeat(auto-fill, minmax(128px, 1fr)); gap:5px; max-height:145px; overflow-y:auto; }
    .tpl-item { background:#090d13; border:1px solid var(--bd); border-radius:5px; padding:4px 6px; cursor:pointer; display:flex; align-items:center; justify-content:space-between; gap:4px; font:11px Consolas,monospace; }
    .tpl-item.sel { border-color:#58a6ff; background:#16294a; color:#fff; }
    .ocr-list { display:flex; flex-direction:column; gap:3px; max-height:210px; overflow-y:auto; font:11.5px Consolas,monospace; }
    .ocr-row { background:#090d13; border:1px solid #1d2635; border-radius:4px; padding:4px 7px; cursor:pointer; display:flex; justify-content:space-between; gap:6px; }
    .ocr-row:hover, .ocr-row.sel { border-color:#58a6ff; background:#16294a; }

    /* 右栏：代码编辑器与控制台 */
    .editor-wrap { flex:1; display:flex; flex-direction:column; min-height:0; }
    #codeEditor { flex:1; width:100%; background:#080b10; color:#e6edf3; border:none; outline:none; padding:12px; font:13px/1.55 Consolas,Menlo,"JetBrains Mono",monospace; resize:none; tab-size:2; }
    .log-panel { height:220px; border-top:1px solid var(--bd); display:flex; flex-direction:column; background:#07090d; flex-shrink:0; }
    #logBox { flex:1; margin:0; padding:7px 10px; overflow:auto; font:11.5px/1.48 Consolas,Menlo,monospace; white-space:pre-wrap; word-break:break-all; }
    .log-JS { color:#58a6ff; } .log-WARN { color:#e3b341; } .log-ERROR { color:#ff7b72; } .log-INFO { color:#c9d1d9; }

    @media (max-width: 1120px) {
      body { overflow:auto; height:auto; }
      .workspace { grid-template-columns:1fr; height:auto; }
      .screen-stage { min-height:520px; }
      .tree-list { max-height:280px; }
      .builder-panel { max-height:none; }
      #codeEditor { min-height:280px; }
    }
  </style>
</head>
<body>
  <header>
    <div class="brand">
      <span>⚡ iAutoJS Studio Pro</span>
      <span class="badge" id="verBadge">v0.5.0</span>
      <span class="badge" id="drvBadge">检测驱动中...</span>
      <span class="badge" id="devBadge">--</span>
      <span class="badge" id="memBadge">RAM --</span>
    </div>
    <div class="top-actions">
      <button class="sec" id="btnKeepAlive" onclick="toggleKeepAlive()">后台保活: 关</button>
      <button class="sec" onclick="togglePiP()">画中画浮窗</button>
      <button class="sec" onclick="selfActivate()">本机自激活</button>
      <button class="sec" onclick="promptLaunchApp()">启动指定App</button>
    </div>
  </header>

  <div class="workspace">
    <!-- ==================== 左栏：真机画面 + 8倍放大镜 + 交互模式 ==================== -->
    <div class="col">
      <div class="col-hd">
        <span>📱 画面</span>
        <div style="display:flex;align-items:center;gap:5px;flex-wrap:wrap;">
          <label style="font-weight:400;color:var(--sub);cursor:pointer;font-size:11.5px;" title="开启后自动实时同步手机画面">
            <input type="checkbox" id="chkLive" onchange="toggleLiveStream()" /> 实时流
          </label>
          <button id="btnRefreshScreen" class="xs" onclick="refreshScreenOnlyManual()" title="仅极速获取真机截图 (约80ms)，绝不抓全屏节点防卡死">📷 获取画面</button>
          <button id="btnFetchRegionNodes" class="xs ok" onclick="fetchRegionNodesManual()" title="先在画面拖拽框选大致区域，再手动点击此按钮极速抓取范围内节点">🔲 范围获取节点</button>
        </div>
      </div>
      <div class="toolbar">
        <button id="modeInspect" class="sec active" onclick="setMode('inspect')" title="单击图标单点秒识节点；按住拖拽框选范围（松开仅画框，手动点[范围获取节点]才抓）">🎯 拾取节点</button>
        <button id="modeMultipoint" class="sec" onclick="setMode('multipoint')" title="在画面连续左键点击标记多个坐标点（右键删点），手动点[识别坐标节点]批量识别">📍 多坐标选点</button>
        <button id="modeColor" class="sec" onclick="setMode('color')" title="在画面上连续点击多点自动生成多点找色偏移串">🎨 多点取色</button>
        <button id="modeCrop" class="sec" onclick="setMode('crop')" title="拖拽框选查找区域 ROI（需手动点[范围获取节点]才抓）或截取保存找图小图">🔲 框选/截小图</button>
        <button id="modeControl" class="sec" onclick="setMode('control')" title="鼠标点击或滑动直接控制手机并录制坐标手势">👆 控屏录制</button>
      </div>
      <div id="multiPtBar" style="display:none;flex-direction:column;gap:4px;padding:5px 8px;border-bottom:1px solid var(--bd);background:#0f1722;flex-shrink:0;">
        <div style="display:flex;align-items:center;justify-content:space-between;gap:4px;flex-wrap:wrap;">
          <button id="btnFetchMultiPt" class="xs ok" onclick="fetchMultiPointNodesManual()" title="手动发起请求：一次性批量极速识别下方所有已标坐标点上的原生节点">📍 识别坐标节点 (<span id="multiPtCount">0</span>)</button>
          <div style="display:flex;gap:4px;">
            <button class="sec xs" onclick="buildMultiPointNodesCode()" title="生成跨机型比例自适应的多坐标批量识别 JS 代码">📝 多坐标代码</button>
            <button class="sec xs" onclick="clearPickedNodePoints()" title="清空所有已标记的坐标点">清空</button>
          </div>
        </div>
        <div id="multiPtChips" style="display:flex;flex-wrap:wrap;gap:4px;max-height:54px;overflow-y:auto;font:10.5px Consolas,Menlo,monospace;color:var(--sub);">
          在下方画面左键点击标记 1~N 个坐标点（右键撤销），再点『📍 识别坐标节点』
        </div>
      </div>
      <div class="screen-stage">
        <div class="canvas-box">
          <img id="screenImg" crossorigin="anonymous" alt="点击上方『📷 获取画面』获取真机截图" onload="onScreenImgLoaded()" />
          <canvas id="overlayCanvas"></canvas>
        </div>
        <div class="loupe-box" id="loupeBox">
          <canvas id="loupeCanvas" width="104" height="104"></canvas>
          <div class="loupe-meta" id="loupeMeta">(--, --)<br/>#000000</div>
        </div>
      </div>
      <div class="toolbar" style="border-top:1px solid var(--bd);border-bottom:none;justify-content:space-between;">
        <div style="display:flex;gap:4px;">
          <button class="sec xs" onclick="pressKey('home')">Home</button>
          <button class="sec xs" onclick="pressKey('volumeUp')">音量+</button>
          <button class="sec xs" onclick="pressKey('lock')">锁屏</button>
        </div>
        <div style="display:flex;gap:4px;flex:1;justify-content:flex-end;">
          <input type="text" id="quickText" placeholder="输入文字直发手机..." style="width:140px;" onkeydown="if(event.key==='Enter')sendQuickText()" />
          <button class="sec xs" onclick="sendQuickText()">发送</button>
        </div>
      </div>
      <div class="coord-bar">
        <span id="coordInfo">坐标: (--, --) pt</span>
        <span id="roiInfo" style="color:#a371f7;cursor:pointer;" onclick="clearRoiSelection()" title="点击清除当前紫色框选区域"></span>
        <span id="colorInfo"></span>
      </div>
    </div>

    <!-- ==================== 中栏：对标 AScript 三大可视化代码生成工作台 ==================== -->
    <div class="col">
      <div class="tab-bar">
        <button class="tab-btn active" id="tabBtnNode" onclick="switchInspectorTab('node')">🌲 节点多参检索</button>
        <button class="tab-btn" id="tabBtnColor" onclick="switchInspectorTab('color')">🎨 图色 / 找图助手</button>
        <button class="tab-btn" id="tabBtnOcr" onclick="switchInspectorTab('ocr')">🔤 OCR / 坐标手势</button>
      </div>

      <!-- ========== Tab 1: 节点树 + 多属性自由勾选代码生成器 ========== -->
      <div class="tab-pane active" id="paneNode">
        <div class="toolbar" style="justify-content:space-between;">
          <input type="text" id="treeFilter" placeholder="🔍 搜索文本 / id / type / value..." style="flex:1;" oninput="renderTree()" />
          <span style="font-size:11px;color:var(--sub);">共 <b id="nodeCount" style="color:var(--tx);">0</b></span>
          <label style="font-size:11px;color:var(--sub);cursor:pointer;"><input type="checkbox" id="chkVisOnly" checked onchange="renderTree()" />仅可见</label>
          <button id="btnFetchFullNodes" class="sec xs" onclick="fetchFullScreenNodesManual()" title="仅限普通浅层页面按需抓全屏树；TikTok 视频页请框选后点『🔲 范围获取节点』或用『📍 多坐标选点』">🌲 全屏</button>
        </div>
        <div class="chip-row" id="typeChips">
          <span class="chip active" data-t="ALL" onclick="setTypeChip('ALL')">全部</span>
          <span class="chip" data-t="HAS_TEXT" onclick="setTypeChip('HAS_TEXT')">有文本/ID</span>
          <span class="chip" data-t="Button" onclick="setTypeChip('Button')">Button</span>
          <span class="chip" data-t="StaticText" onclick="setTypeChip('StaticText')">Text</span>
          <span class="chip" data-t="INPUT" onclick="setTypeChip('INPUT')">输入框</span>
          <span class="chip" data-t="Image" onclick="setTypeChip('Image')">Image</span>
          <span class="chip" data-t="Switch" onclick="setTypeChip('Switch')">Switch</span>
          <span class="chip" data-t="Cell" onclick="setTypeChip('Cell')">Cell</span>
        </div>

        <div class="tree-list" id="treeList">💡 极速防卡抓节点：① 左屏拖拽框选大致区域 → 手动点『🔲 范围获取节点』；② 单击画面任意图标秒识单点；③ 切『📍 多坐标选点』标记多点批量识别。</div>

        <!-- 多参数自由勾选构建器 -->
        <div class="builder-panel">
          <div class="sec-title">
            <div style="display:flex;align-items:center;gap:6px;flex-wrap:wrap;">
              <span>⚙️ 多参数条件勾选</span>
              <span class="badge" id="matchCountBadge">未选节点</span>
            </div>
            <div style="display:flex;gap:3px;">
              <button class="sec xs" onclick="applyNodePreset('smart')" title="自动勾选最稳的唯一特征">⚡智能</button>
              <button class="sec xs" onclick="applyNodePreset('strict')" title="勾选类型+文本+状态多重严格约束">🔒多参</button>
              <button class="sec xs" onclick="applyNodePreset('coord')" title="不依赖任何属性，纯坐标点击">📍纯坐标</button>
            </div>
          </div>

          <div class="attr-list">
            <div class="attr-row">
              <label title="控件唯一标识符 accessibilityIdentifier"><input type="checkbox" id="chk_id" onchange="onAttrChanged()" />id 标识</label>
              <select id="op_id" onchange="onAttrChanged()">
                <option value="eq">= 精确</option>
                <option value="contains">⊃ 包含</option>
              </select>
              <input type="text" id="val_id" placeholder="无 identifier" oninput="document.getElementById('chk_id').checked=true;onAttrChanged()" />
            </div>
            <div class="attr-row">
              <label title="合并文本 (匹配 label / title / value，支持正则)"><input type="checkbox" id="chk_text" onchange="onAttrChanged()" />text 文本</label>
              <select id="op_text" onchange="onAttrChanged()">
                <option value="eq">= 精确</option>
                <option value="contains">⊃ 包含</option>
                <option value="regex">.* 正则</option>
              </select>
              <input type="text" id="val_text" placeholder="无文本" oninput="document.getElementById('chk_text').checked=true;onAttrChanged()" />
            </div>
            <div class="attr-row">
              <label title="原生控件类型 XCUIElementType"><input type="checkbox" id="chk_type" onchange="onAttrChanged()" />type 类型</label>
              <select id="op_type" disabled><option value="eq">= 精确</option></select>
              <input type="text" id="val_type" placeholder="如 Button / StaticText" oninput="document.getElementById('chk_type').checked=true;onAttrChanged()" />
            </div>
            <div class="attr-row">
              <label title="原生 accessibilityLabel"><input type="checkbox" id="chk_label" onchange="onAttrChanged()" />label 标签</label>
              <select id="op_label" onchange="onAttrChanged()">
                <option value="eq">= 精确</option>
                <option value="contains">⊃ 包含</option>
              </select>
              <input type="text" id="val_label" placeholder="无 label" oninput="document.getElementById('chk_label').checked=true;onAttrChanged()" />
            </div>
            <div class="attr-row">
              <label title="控件值 (如 Switch 开关 0/1 或输入框当前内容)"><input type="checkbox" id="chk_value" onchange="onAttrChanged()" />value 值</label>
              <select id="op_value" onchange="onAttrChanged()">
                <option value="eq">= 精确</option>
                <option value="contains">⊃ 包含</option>
              </select>
              <input type="text" id="val_value" placeholder="无 value" oninput="document.getElementById('chk_value').checked=true;onAttrChanged()" />
            </div>
            <div class="attr-row">
              <label title="限定控件位于大致区域内（图标小幅换位置仍可命中，且运行期自动走极速局部探测通道）"><input type="checkbox" id="chk_region" onchange="onRegionChkToggled()" />区域范围</label>
              <button class="sec xs" onclick="fillNodeRegionFromCropOrBounds()" title="优先套用画面紫色框选区，否则使用当前节点外扩容差区域">套用区域</button>
              <div style="display:flex;align-items:center;gap:5px;min-width:0;">
                <input type="text" id="val_region" style="flex:1;min-width:0;" placeholder="0~1 比例或 x,y,w,h (防图标换位&极速探测)" oninput="document.getElementById('chk_region').checked=true;onAttrChanged()" />
                <label style="flex-shrink:0;font-size:11px;color:#58a6ff;" title="勾选后输出 0~1 屏幕比例范围，跨苹果7(16:9) / 6SP / 16PM(19.5:9) 自适应完美通用"><input type="checkbox" id="chk_rel_region" checked onchange="onToggleRelRegion()" />📐比例</label>
              </div>
            </div>
            <div class="attr-inline">
              <label title="当全屏命中多个同条件控件时，指定取第几个 (从 0 开始)"><input type="checkbox" id="chk_index" onchange="onAttrChanged()" />序号 index:</label>
              <input type="number" id="val_index" value="0" style="width:52px;padding:1px 4px;" oninput="document.getElementById('chk_index').checked=true;onAttrChanged()" />
              <label><input type="checkbox" id="chk_enabled" onchange="onAttrChanged()" />enabled=<span id="txt_enabled">true</span></label>
              <label><input type="checkbox" id="chk_visible" onchange="onAttrChanged()" />visible=<span id="txt_visible">true</span></label>
              <label><input type="checkbox" id="chk_selected" onchange="onAttrChanged()" />selected=<span id="txt_selected">false</span></label>
              <label><input type="checkbox" id="chk_depth" onchange="onAttrChanged()" />depth=<span id="txt_depth">0</span></label>
            </div>
          </div>

          <!-- 动作与代码风格自由切换 -->
          <div class="sec-title">
            <span>🎬 选择生成动作</span>
            <div style="display:flex;align-items:center;gap:5px;font-weight:400;">
              <span style="color:var(--sub);">风格:</span>
              <select id="selCodeStyle" onchange="rebuildNodeCode()" style="padding:1px 5px;font-size:11px;">
                <option value="concise">极简函数 / 对象风 (推荐)</option>
                <option value="chain">链式 node().xxx() (类AS风)</option>
              </select>
              <span style="color:var(--sub);">超时ms:</span>
              <input type="number" id="inpTimeoutMs" value="3000" step="500" style="width:58px;padding:1px 4px;font-size:11px;" oninput="rebuildNodeCode()" />
            </div>
          </div>

          <div class="action-pills" id="nodeActionPills">
            <span class="act-pill active" data-act="clickRandom" onclick="setNodeAction('clickRandom')" title="在控件有效范围内随机防风控点击 (TikTok首选)">🎲 随机点</span>
            <span class="act-pill" data-act="click" onclick="setNodeAction('click')">👆 点击</span>
            <span class="act-pill" data-act="ifClick" onclick="setNodeAction('ifClick')">❓ 存在则点</span>
            <span class="act-pill" data-act="wait" onclick="setNodeAction('wait')">⏳ 等待出现</span>
            <span class="act-pill" data-act="exists" onclick="setNodeAction('exists')">🔍 判断存在</span>
            <span class="act-pill" data-act="waitGone" onclick="setNodeAction('waitGone')">💨 等待消失</span>
            <span class="act-pill" data-act="readText" onclick="setNodeAction('readText')">📖 读取文字</span>
            <span class="act-pill" data-act="input" onclick="setNodeAction('input')">⌨️ 输入文字</span>
            <span class="act-pill" data-act="scrollClick" onclick="setNodeAction('scrollClick')">📜 滑动找点</span>
            <span class="act-pill" data-act="findOne" onclick="setNodeAction('findOne')">🎯 查单个对象</span>
            <span class="act-pill" data-act="findAll" onclick="setNodeAction('findAll')">📚 查全部遍历</span>
          </div>

          <div id="inputExtraRow" style="display:none;align-items:center;gap:6px;">
            <span style="font-size:11px;color:var(--sub);">输入/粘贴文本:</span>
            <input type="text" id="inpActionText" value="Hello" style="flex:1;" oninput="rebuildNodeCode()" />
          </div>

          <textarea class="code-box" id="selectorBox" spellcheck="false">// 在左屏点击任意元素，或从上方节点树选择控件</textarea>

          <div class="btn-bar">
            <button class="sec xs" onclick="testNodeQueryOnDevice()" title="发送到手机真实引擎测试当前条件命中数">🔍 真机检索测试</button>
            <button class="ok xs" onclick="execGeneratedCodeNow('selectorBox')" title="立即在手机上运行上方这句代码并刷新画面">▶ 真机执行此句</button>
            <button class="xs" id="btnCopyNodeCode" onclick="copyCodeFrom('selectorBox', 'btnCopyNodeCode')">📋 复制代码</button>
            <button class="sec xs" onclick="insertCodeFrom('selectorBox')">⤵ 插入右侧脚本</button>
          </div>
        </div>
      </div>

      <!-- ========== Tab 2: 图色助手 (多点取色比色 + 截小图模板找图库) ========== -->
      <div class="tab-pane" id="paneColor">
        <div class="tool-scroll">
          <!-- 卡片 A: 多点取色 & 多点找色 -->
          <div class="card">
            <div class="sec-title">
              <span>🎨 多点取色 &amp; 多点找色生成器 (第一个点为基准色 P0)</span>
              <div style="display:flex;gap:4px;">
                <button class="sec xs" onclick="setMode('color')">吸管取色</button>
                <button class="sec xs" onclick="clearColorPoints()">清空点</button>
              </div>
            </div>
            <div style="font-size:11px;color:var(--sub);">
              提示：切到『🎨 多点取色』后在左屏连续点击特征像素（右上角自带 8x 放大镜），自动计算相对偏移 <code>dx|dy|#HEX</code>。
            </div>
            <div class="pt-list" id="colorPtList">
              <div style="color:var(--sub);padding:4px;">暂无取色点，请在左侧真机画面上点击取色...</div>
            </div>
            <div style="display:flex;flex-wrap:wrap;gap:8px;align-items:center;font-size:11.5px;">
              <label>相似度: <input type="number" id="colorSim" value="0.92" min="0.60" max="1.0" step="0.02" style="width:58px;" oninput="rebuildColorCode()" /></label>
              <label style="cursor:pointer;"><input type="checkbox" id="chkColorRegion" onchange="rebuildColorCode()" />限定框选区域 ROI</label>
              <select id="selColorAction" onchange="rebuildColorCode()" style="flex:1;min-width:130px;">
                <option value="clickColors">多点找色并点击 clickColors</option>
                <option value="findColors">多点找色返回坐标 findColors</option>
                <option value="ifFindColors">if 判断多点找色成功</option>
                <option value="matchAll">多点原位比色判断 matchColor</option>
                <option value="clickColor">单点找色点击 clickColor</option>
              </select>
            </div>
            <textarea class="code-box" id="colorCodeBox" spellcheck="false">// 在左屏点击 1~N 个颜色特征点自动生成多点找色代码</textarea>
            <div class="btn-bar">
              <button class="sec xs" onclick="testMultiColorOnDevice()">🔍 真机测试找色</button>
              <button class="ok xs" onclick="execGeneratedCodeNow('colorCodeBox')">▶ 真机执行</button>
              <button class="xs" id="btnCopyColor" onclick="copyCodeFrom('colorCodeBox', 'btnCopyColor')">📋 复制代码</button>
              <button class="sec xs" onclick="insertCodeFrom('colorCodeBox')">⤵ 插入脚本</button>
              <span id="colorTestRes" style="font-size:11px;color:var(--warn);"></span>
            </div>
          </div>

          <!-- 卡片 B: 框选截小图 & 模板找图库 -->
          <div class="card">
            <div class="sec-title">
              <span>🖼️ 框选截小图 &amp; Accelerate 多尺度找图库</span>
              <div style="display:flex;gap:4px;">
                <button class="sec xs" onclick="setMode('crop')">🔲 去左屏框选</button>
                <button class="sec xs" onclick="clearRoiSelection()" title="取消框选范围">清除ROI</button>
                <button class="sec xs" onclick="loadTemplateList()">刷新列表</button>
              </div>
            </div>

            <!-- 实时框选裁剪预览与一键保存 (免弹窗) -->
            <div id="cropSaveBar" style="display:flex;align-items:center;gap:8px;background:#090d13;padding:6px;border-radius:6px;border:1px dashed var(--bd);">
              <canvas id="cropThumbCanvas" width="46" height="46" style="width:46px;height:46px;background:#000;border:1px solid var(--bd);border-radius:4px;object-fit:contain;flex-shrink:0;"></canvas>
              <div style="flex:1;display:flex;flex-direction:column;gap:4px;">
                <div style="font-size:11px;color:var(--sub);" id="cropRectLabel">左屏切『🔲 框选/截小图』拖拽框出小图标</div>
                <div style="display:flex;gap:4px;">
                  <input type="text" id="inpTplName" placeholder="模板名 如 like_btn.png" style="flex:1;" />
                  <button class="ok xs" onclick="saveCroppedTemplateNow()">💾 保存小图</button>
                </div>
              </div>
            </div>

            <div class="tpl-grid" id="tplGrid"></div>

            <div style="display:flex;flex-wrap:wrap;gap:8px;align-items:center;font-size:11.5px;">
              <label>阈值: <input type="number" id="imgSim" value="0.82" min="0.55" max="0.99" step="0.02" style="width:56px;" oninput="rebuildImageCode()" /></label>
              <label style="cursor:pointer;"><input type="checkbox" id="chkImgRegion" onchange="rebuildImageCode()" />限定框选区</label>
              <select id="selImgAction" onchange="rebuildImageCode()" style="flex:1;min-width:135px;">
                <option value="clickImageRandom">防风控随机点图 clickImageRandom</option>
                <option value="clickImage">点击图片中心 clickImage</option>
                <option value="waitImage">等待图片出现 waitImage</option>
                <option value="existsImage">判断图片存在 existsImage</option>
                <option value="findAllImages">查找全部匹配 findAllImages</option>
              </select>
            </div>
            <textarea class="code-box" id="imgCodeBox" spellcheck="false">// 框选保存或点选上方任意 .png 模板生成找图代码</textarea>
            <div class="btn-bar">
              <button class="sec xs" onclick="testSelectedTemplateNow()">🔍 真机测试找图</button>
              <button class="ok xs" onclick="execGeneratedCodeNow('imgCodeBox')">▶ 真机执行</button>
              <button class="xs" id="btnCopyImg" onclick="copyCodeFrom('imgCodeBox', 'btnCopyImg')">📋 复制代码</button>
              <button class="sec xs" onclick="insertCodeFrom('imgCodeBox')">⤵ 插入脚本</button>
              <span id="imgTestRes" style="font-size:11px;color:var(--ok);"></span>
            </div>
          </div>
        </div>
      </div>

      <!-- ========== Tab 3: 区域/全屏 OCR & 跨机型自适应手势生成器 ========== -->
      <div class="tab-pane" id="paneOcr">
        <div class="tool-scroll">
          <div class="card">
            <div class="sec-title">
              <span>🔤 Apple Vision 硬件加速 OCR 识字检索</span>
              <div style="display:flex;gap:4px;">
                <label style="font-size:11px;font-weight:400;color:var(--sub);cursor:pointer;">
                  <input type="checkbox" id="chkOcrRegion" /> 仅识别框选区
                </label>
                <button class="xs" onclick="runStudioOCR()">⚡ 立即识别</button>
              </div>
            </div>
            <div style="display:flex;gap:6px;align-items:center;font-size:11.5px;">
              <span style="color:var(--sub);">动作:</span>
              <select id="selOcrAction" onchange="rebuildOcrCode()" style="flex:1;">
                <option value="ocrClick">OCR 识字点击 ocrClick</option>
                <option value="smartClick">原生节点优先+OCR兜底 smartClick</option>
                <option value="ocrFind">OCR 查找返回坐标对象 ocrFind</option>
                <option value="ocrAll">获取区域全部识别文本 ocrAll</option>
              </select>
              <span id="ocrStatBadge" style="font-size:11px;color:var(--sub);"></span>
            </div>
            <div class="ocr-list" id="ocrListBox">
              <div style="color:var(--sub);padding:4px;">点击『⚡ 立即识别』提取画面所有文字（WebView/游戏/特效字通吃）...</div>
            </div>
            <textarea class="code-box" id="ocrCodeBox" spellcheck="false">// 点击上方识别出的任意文字自动生成 OCR 代码</textarea>
            <div class="btn-bar">
              <button class="ok xs" onclick="execGeneratedCodeNow('ocrCodeBox')">▶ 真机执行</button>
              <button class="xs" id="btnCopyOcr" onclick="copyCodeFrom('ocrCodeBox', 'btnCopyOcr')">📋 复制代码</button>
              <button class="sec xs" onclick="insertCodeFrom('ocrCodeBox')">⤵ 插入脚本</button>
            </div>
          </div>

          <div class="card">
            <div class="sec-title">
              <span>👆 坐标与滑动手势生成器 (支持苹果7~16跨分辨率自适应比例)</span>
              <button class="sec xs" onclick="setMode('control')">切到控屏录制</button>
            </div>
            <div style="display:flex;gap:8px;align-items:center;font-size:11.5px;flex-wrap:wrap;">
              <label style="cursor:pointer;"><input type="checkbox" id="chkRelCoord" checked onchange="rebuildGestureCode()" />使用屏幕比例自适应 (<code>device.width * ...</code>)</label>
              <select id="selGestureAction" onchange="rebuildGestureCode()">
                <option value="auto">自动拟人 (点选=humanTap / 拖动=humanSwipe)</option>
                <option value="raw">基础直线 (click / swipe)</option>
                <option value="doubleTap">双击点赞 doubleTap</option>
                <option value="longClick">长按 longClick</option>
                <option value="dragSlider">拟人过滑块验证 dragSlider</option>
              </select>
            </div>
            <textarea class="code-box" id="gestureCodeBox" spellcheck="false">// 在左屏任意点击或拖拽滑动，自动生成比例自适应拟人代码</textarea>
            <div class="btn-bar">
              <button class="ok xs" onclick="execGeneratedCodeNow('gestureCodeBox')">▶ 真机重放</button>
              <button class="xs" id="btnCopyGes" onclick="copyCodeFrom('gestureCodeBox', 'btnCopyGes')">📋 复制代码</button>
              <button class="sec xs" onclick="insertCodeFrom('gestureCodeBox')">⤵ 插入脚本</button>
              <button class="sec xs" onclick="testSliderGapOnDevice()" title="可先框选拼图背景框再点此实测缺口坐标">🧩 识别滑块缺口</button>
              <span id="sliderGapRes" style="font-size:11px;color:#58a6ff;"></span>
            </div>
          </div>

          <div class="card">
            <div class="sec-title">
              <span>🎬 智能语义动作连续录制器 (优先生成节点选择器 + 贝塞尔滑动 + 随机延迟)</span>
              <div style="display:flex;gap:5px;align-items:center;">
                <span id="recStepBadge" class="badge">0 步</span>
                <button class="xs danger" id="btnToggleRec" onclick="toggleSmartRecording()">🔴 开始录制</button>
              </div>
            </div>
            <div style="display:flex;gap:10px;align-items:center;font-size:11.5px;flex-wrap:wrap;color:var(--sub);">
              <label style="cursor:pointer;"><input type="checkbox" id="chkRecSemantic" checked />优先反查唯一节点 (<code>id/text</code>)</label>
              <label style="cursor:pointer;"><input type="checkbox" id="chkRecDelay" checked />自动插入拟人随机停顿</label>
            </div>
            <textarea class="code-box" id="recCodeBox" style="min-height:92px;" spellcheck="false">// 点击『🔴 开始录制』后在左侧真机画面直接操作手机，自动录制成防风控 JS 脚本...</textarea>
            <div class="btn-bar">
              <button class="ok xs" onclick="execGeneratedCodeNow('recCodeBox')">▶ 真机回放全部</button>
              <button class="xs" id="btnCopyRec" onclick="copyCodeFrom('recCodeBox', 'btnCopyRec')">📋 复制整段</button>
              <button class="sec xs" onclick="insertCodeFrom('recCodeBox')">⤵ 插入编辑器</button>
              <button class="sec xs" onclick="undoLastRecordedStep()">↶ 撤销一步</button>
              <button class="sec xs" onclick="clearRecordedSteps()">🗑 清空</button>
            </div>
          </div>
        </div>
      </div>
    </div>

    <!-- ==================== 右栏：在线调试脚本编辑器 & 实时控制台 ==================== -->
    <div class="col">
      <div class="col-hd">
        <div style="display:flex;align-items:center;gap:6px;flex:1;flex-wrap:wrap;">
          <span>📜 调试脚本:</span>
          <select id="scriptSelect" onchange="onSelectScript()" style="max-width:200px;"></select>
          <button class="sec xs" onclick="newScript()">新建</button>
          <button class="sec xs" onclick="saveCurrentScript()">保存(Ctrl+S)</button>
          <button class="sec xs" onclick="deleteCurrentScript()">删除</button>
        </div>
        <div style="display:flex;gap:6px;">
          <button class="ok" onclick="runEditorCode()">▶ 运行 (Ctrl+Enter)</button>
          <button class="danger" onclick="stopJs()">■ 停止</button>
        </div>
      </div>
      <div class="editor-wrap">
        <textarea id="codeEditor" spellcheck="false" placeholder="在此编写测试片段，或直接点击中栏『📋 复制代码』粘贴到 VS Code 多文件工程中..."></textarea>
      </div>
      <div class="log-panel">
        <div class="col-hd" style="padding:5px 10px;">
          <span>🖥 实时日志控制台</span>
          <button class="sec xs" onclick="clearLogs()">清空日志</button>
        </div>
        <div id="logBox">连接中...</div>
      </div>
    </div>
  </div>

  <script>
    // iAutoJS Studio Pro 前端状态中心（局域网同源免口令直连）
    let deviceStatus = { widthPt: 0, heightPt: 0, scale: 3, loaded: false };
    let allNodes = [];
    let nodesByUid = {};
    let collapsedUids = new Set();
    let typeChipFilter = 'ALL';

    let selectedNode = null;
    let hoveredNode = null;
    let matchedNodesPreview = []; // 当前勾选的多参数在全屏实时命中的全部节点
    let nodeActionMode = 'clickRandom';

    // 图色、框选 ROI、模板与 OCR 状态
    let interactMode = 'inspect'; // inspect | color | crop | control
    let activeTab = 'node';       // node | color | ocr
    let offscreenCanvas = document.createElement('canvas');
    let offscreenCtx = offscreenCanvas.getContext('2d', { willReadFrequently: true });
    let screenPixelReady = false;

    let colorPoints = []; // [{ x, y, hex, enabled }]
    let colorHitMarker = null; // { x, y }
    let roiRect = null; // { x, y, w, h } 逻辑点框选区域
    let cropPreviewRect = null;
    let pickedNodePoints = []; // [{ x, y, hitUid, hitSummary }] 多坐标批量识别选点列表
    let pointHitByUid = {}; // { [uid]: [1, 2, ...] } 节点被哪些坐标点命中
    let regionFetchActive = false; // 当前节点池是否来自手动框选范围探测
    let nodeFetchInFlight = false;
    let templatesList = [];
    let selectedTemplate = '';
    let imageMatches = [];

    let ocrItems = [];
    let selectedOcrItem = null;
    let lastGesture = { type: 'tap', x1: 180, y1: 350, x2: 180, y2: 350, durationMs: 320 };
    let sliderGapMarker = null; // { gapLeftX, gapTopY, boxWidth, boxHeight, x, y, confidence }
    let isSmartRecording = false;
    let recordedLines = [];
    let lastRecordActionTs = 0;

    let liveTimer = null;
    let isMjpegLive = false;
    let statusInFlight = false;
    let logsInFlight = false;
    let refreshAllInFlight = false;
    let scriptsList = [];
    let currentScriptId = '';
    let dragStart = null;

    function getLogicalScreenSize() {
      if (deviceStatus && deviceStatus.loaded && deviceStatus.widthPt > 0 && deviceStatus.heightPt > 0) {
        return { w: deviceStatus.widthPt, h: deviceStatus.heightPt };
      }
      const appNode = allNodes.find(n => (n.type === 'Application' || n.type === 'Window') && n.width >= 300 && n.height >= 300);
      if (appNode) return { w: appNode.width, h: appNode.height };
      const img = document.getElementById('screenImg');
      if (img && img.naturalWidth > 0 && img.naturalHeight > 0) {
        const sc = (deviceStatus && deviceStatus.scale) ? deviceStatus.scale : (img.naturalWidth > 1000 ? 3 : 2);
        return { w: img.naturalWidth / sc, h: img.naturalHeight / sc };
      }
      return { w: 375, h: 667 };
    }

    function switchInspectorTab(tab) {
      activeTab = tab;
      ['Node','Color','Ocr'].forEach(k => {
        const low = k.toLowerCase();
        document.getElementById('tabBtn' + k).classList.toggle('active', low === tab);
        document.getElementById('pane' + k).classList.toggle('active', low === tab);
      });
      if (tab === 'color') loadTemplateList();
      drawOverlay();
    }

    function setMode(m) {
      interactMode = m;
      cropPreviewRect = null;
      ['Inspect','Multipoint','Color','Crop','Control'].forEach(k => {
        const el = document.getElementById('mode' + k);
        if (el) el.classList.toggle('active', k.toLowerCase() === m);
      });
      if (m === 'color' && activeTab !== 'color') switchInspectorTab('color');
      if (m === 'multipoint' && activeTab !== 'node') switchInspectorTab('node');
      renderMultiPointBar();
      document.getElementById('loupeBox').style.display = 'none';
      drawOverlay();
    }

    async function fetchStatus() {
      if (statusInFlight) return;
      statusInFlight = true;
      const ctrl = new AbortController();
      const timer = setTimeout(() => ctrl.abort(), 4500);
      try {
        const r = await fetch('/api/status', { signal: ctrl.signal }).then(x => x.json());
        r.loaded = true;
        deviceStatus = r;
        document.getElementById('verBadge').textContent = 'v' + (r.appVersion || '1.0.1');
        const drv = document.getElementById('drvBadge');
        drv.textContent = r.driverActive ? ('已激活 · ' + (r.foregroundApp || '就绪')) : '驱动未激活';
        drv.className = 'badge ' + (r.driverActive ? 'ok' : 'err');
        document.getElementById('devBadge').textContent = `${r.modelName || r.machine || r.model} iOS ${r.systemVersion} | ${r.widthPt}x${r.heightPt}pt`;
        if (r.health) {
          const bat = r.health.battery >= 0 ? ` · 🔋${r.health.battery}%` : '';
          document.getElementById('memBadge').textContent = `RAM ${r.health.footprintMB}MB${bat}`;
        }
        const kaBtn = document.getElementById('btnKeepAlive');
        kaBtn.textContent = '后台保活: ' + (r.keepAliveActive ? '开' : '关');
        kaBtn.classList.toggle('active', !!r.keepAliveActive);
        syncCanvasSize();
      } catch (e) {
        const drv = document.getElementById('drvBadge');
        if (drv) {
          drv.textContent = '连接已断开 · 请在手机打开 iAutoJS';
          drv.className = 'badge err';
        }
      } finally {
        clearTimeout(timer);
        statusInFlight = false;
      }
    }

    function syncOffscreenFromImg() {
      const img = document.getElementById('screenImg');
      if (img && img.naturalWidth > 0 && img.naturalHeight > 0) {
        if (offscreenCanvas.width !== img.naturalWidth || offscreenCanvas.height !== img.naturalHeight) {
          offscreenCanvas.width = img.naturalWidth;
          offscreenCanvas.height = img.naturalHeight;
        }
        try {
          offscreenCtx.drawImage(img, 0, 0);
          screenPixelReady = true;
        } catch (e) {}
      }
    }

    function onScreenImgLoaded() {
      syncOffscreenFromImg();
      syncCanvasSize();
      if (roiRect) updateCropThumbCanvas(roiRect);
    }

    function sampleLocalHexAtPt(pt) {
      if (isMjpegLive) syncOffscreenFromImg();
      if (!screenPixelReady) return '';
      const logical = getLogicalScreenSize();
      const px = Math.max(0, Math.min(offscreenCanvas.width - 1, Math.round((pt.x / logical.w) * offscreenCanvas.width)));
      const py = Math.max(0, Math.min(offscreenCanvas.height - 1, Math.round((pt.y / logical.h) * offscreenCanvas.height)));
      const d = offscreenCtx.getImageData(px, py, 1, 1).data;
      return '#' + [d[0], d[1], d[2]].map(v => v.toString(16).padStart(2, '0')).join('').toUpperCase();
    }

    function renderLoupe(pt) {
      if (isMjpegLive) syncOffscreenFromImg();
      const box = document.getElementById('loupeBox');
      if (!screenPixelReady || (interactMode !== 'color' && interactMode !== 'crop' && interactMode !== 'multipoint')) {
        box.style.display = 'none';
        return;
      }
      box.style.display = 'block';
      const logical = getLogicalScreenSize();
      const px = Math.max(0, Math.min(offscreenCanvas.width - 1, Math.round((pt.x / logical.w) * offscreenCanvas.width)));
      const py = Math.max(0, Math.min(offscreenCanvas.height - 1, Math.round((pt.y / logical.h) * offscreenCanvas.height)));
      const lc = document.getElementById('loupeCanvas');
      const lctx = lc.getContext('2d');
      lctx.imageSmoothingEnabled = false;
      lctx.fillStyle = '#000';
      lctx.fillRect(0, 0, 104, 104);
      const radius = 6; // 13x13 像素放大 8 倍 = 104x104
      lctx.drawImage(offscreenCanvas, px - radius, py - radius, 13, 13, 0, 0, 104, 104);
      // 中心像素瞄准框
      lctx.strokeStyle = '#ff7b72';
      lctx.lineWidth = 1.5;
      lctx.strokeRect(radius * 8, radius * 8, 8, 8);
      const hex = sampleLocalHexAtPt(pt);
      document.getElementById('loupeMeta').innerHTML = `(${Math.round(pt.x)}, ${Math.round(pt.y)}) pt<br/><span class="color-chip" style="background:${hex}"></span><b>${hex}</b>`;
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

      const isNarrow = window.innerWidth <= 1120;
      const stageW = Math.max(160, (stage.clientWidth || 340) - 16);
      const stageH = isNarrow
        ? Math.max(320, Math.min(620, Math.round(window.innerHeight * 0.72)))
        : Math.max(180, (stage.clientHeight || 560) - 16);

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

    function refreshScreenshotOnly(retried) {
      return new Promise((resolve) => {
        const img = document.getElementById('screenImg');
        isMjpegLive = false;
        const chk = document.getElementById('chkLive');
        if (chk && chk.checked && !liveTimer) {
          chk.checked = false;
        }
        img.onload = () => {
          img.removeAttribute('title');
          onScreenImgLoaded();
          resolve();
        };
        img.onerror = () => {
          if (!retried) {
            setTimeout(() => { refreshScreenshotOnly(true).then(resolve); }, 350);
            return;
          }
          img.title = '截屏失败：请确认手机未锁屏、iAutoJS 正在运行且驱动已激活';
          const badge = document.getElementById('nodeCount');
          if (badge && !badge.textContent.includes('截屏受阻')) {
            badge.textContent = (badge.textContent || '0') + ' · 截屏受阻';
          }
          resolve();
        };
        img.src = '/api/screenshot?q=0.68&t=' + Date.now();
      });
    }

    async function refreshScreenOnlyManual() {
      if (refreshAllInFlight) return;
      refreshAllInFlight = true;
      const btn = document.getElementById('btnRefreshScreen');
      if (btn) { btn.disabled = true; btn.textContent = '⏳ 截图中...'; }
      try {
        imageMatches = [];
        colorHitMarker = null;
        sliderGapMarker = null;
        if (!deviceStatus.loaded) await fetchStatus();
        await refreshScreenshotOnly(false);
        syncCanvasSize();
        fetchStatus();
      } finally {
        refreshAllInFlight = false;
        if (btn) { btn.disabled = false; btn.textContent = '📷 获取画面'; }
      }
    }

    async function refreshSnapshotAndTree() {
      await refreshScreenOnlyManual();
      if (roiRect && roiRect.w >= 6 && roiRect.h >= 6 && regionFetchActive) {
        await fetchRegionNodesManual();
      }
    }

    function applyFetchedNodesPayload(r, modeLabel, mergeExisting) {
      const box = document.getElementById('treeList');
      const incoming = Array.isArray(r.nodes) ? r.nodes : [];
      if (mergeExisting && allNodes.length > 0 && incoming.length > 0) {
        const seenSig = new Set(allNodes.map(n => `${n.type}|${Math.round(n.x)},${Math.round(n.y)},${Math.round(n.width)},${Math.round(n.height)}|${n.identifier||''}|${n.label||''}`));
        for (const n of incoming) {
          const sig = `${n.type}|${Math.round(n.x)},${Math.round(n.y)},${Math.round(n.width)},${Math.round(n.height)}|${n.identifier||''}|${n.label||''}`;
          const existIdx = allNodes.findIndex(x => x.uid === n.uid);
          if (existIdx >= 0) {
            allNodes[existIdx] = n;
          } else if (!seenSig.has(sig)) {
            allNodes.push(n);
            seenSig.add(sig);
          }
        }
      } else {
        allNodes = incoming;
      }
      nodesByUid = {};
      allNodes.forEach(n => { nodesByUid[n.uid] = n; });
      const tag = modeLabel ? ` · ${modeLabel}` : '';
      document.getElementById('nodeCount').textContent = allNodes.length + (r.costMs !== undefined ? ` (${r.costMs}ms${tag})` : tag);
      if (!allNodes.length && box) {
        const reason = r.error || r.message || (Array.isArray(r.errors) && r.errors.length ? r.errors.join('; ') : '所选位置未探测到原生节点（请确认驱动已激活且画面未锁屏）');
        box.innerHTML = `<div style="padding:10px;color:#ff7b72;">⚠️ 未获取到节点: ${escapeHtml(reason)}</div>`;
      } else {
        renderTree();
      }
      if (selectedNode) {
        const updated = allNodes.find(n => n.uid === selectedNode.uid);
        if (updated) selectedNode = updated;
        evaluateNodeMatchesLive();
      }
      drawOverlay();
    }

    // 严格手动触发：仅在用户点击『🔲 范围获取节点』按钮时抓取框选区域内的节点
    async function fetchRegionNodesManual() {
      if (nodeFetchInFlight) return;
      if (!roiRect || roiRect.w < 6 || roiRect.h < 6) {
        if (activeTab !== 'node') switchInspectorTab('node');
        if (interactMode !== 'crop' && interactMode !== 'inspect') setMode('crop');
        const box = document.getElementById('treeList');
        if (box) {
          box.innerHTML = '<div style="padding:10px;color:#e3b341;">🔲 请先在左侧真机画面上按住鼠标左键拖拽框选目标大致区域（松开鼠标仅画紫框锁定范围），然后再点『🔲 范围获取节点』！</div>';
        }
        return;
      }
      nodeFetchInFlight = true;
      const btn = document.getElementById('btnFetchRegionNodes');
      if (btn) { btn.disabled = true; btn.textContent = '⏳ 探测中...'; }
      if (activeTab !== 'node') switchInspectorTab('node');
      const ctrl = new AbortController();
      const timer = setTimeout(() => ctrl.abort(), 10500);
      try {
        const resp = await fetch('/api/nodes/region', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ region: [roiRect.x, roiRect.y, roiRect.w, roiRect.h], maxNodes: 260 }),
          signal: ctrl.signal
        });
        const r = await resp.json();
        regionFetchActive = true;
        pointHitByUid = {};
        applyFetchedNodesPayload(r, '局部范围', false);
        // 自动将当前框选范围按比例/pt设置填入区域范围并勾选
        const useRel = document.getElementById('chk_rel_region').checked;
        document.getElementById('val_region').value = formatRegionArray([roiRect.x, roiRect.y, roiRect.w, roiRect.h], useRel);
        document.getElementById('chk_region').checked = true;
        if (allNodes.length > 0) {
          const keepCur = selectedNode && allNodes.find(n => n.uid === selectedNode.uid);
          if (keepCur) {
            selectNode(keepCur, true);
          } else {
            const best = allNodes.find(n => n.visible && n.type !== 'Other' && n.type !== 'Application' && n.type !== 'Window')
              || allNodes.find(n => n.visible)
              || allNodes[0];
            if (best) selectNode(best, true);
          }
        } else {
          onAttrChanged();
        }
      } catch (e) {
        const box = document.getElementById('treeList');
        if (box) box.innerHTML = `<div style="padding:10px;color:#ff7b72;">⚠️ 范围节点请求失败 (${escapeHtml(e.message || String(e))})</div>`;
      } finally {
        clearTimeout(timer);
        nodeFetchInFlight = false;
        if (btn) { btn.disabled = false; btn.textContent = '🔲 范围获取节点'; }
      }
    }

    // 拾取模式下单击未缓存坐标：单点极速探测该坐标处的节点 (<90ms)
    async function fetchSinglePointNodeAt(pt) {
      if (nodeFetchInFlight) return;
      nodeFetchInFlight = true;
      const rx = Math.round(pt.x), ry = Math.round(pt.y);
      const badge = document.getElementById('nodeCount');
      const prevTxt = badge ? badge.textContent : '0';
      if (badge) badge.textContent = `单点识别 (${rx},${ry})...`;
      const ctrl = new AbortController();
      const timer = setTimeout(() => ctrl.abort(), 8000);
      try {
        const resp = await fetch('/api/nodes/points', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ points: [[rx, ry]], maxDepth: 4 }),
          signal: ctrl.signal
        });
        const r = await resp.json();
        applyFetchedNodesPayload(r, '单点秒识', allNodes.length > 0);
        const hitInfo = Array.isArray(r.pointHits) && r.pointHits[0] ? r.pointHits[0] : null;
        const hitUid = hitInfo ? (hitInfo.nodeUid || hitInfo.uid || '') : '';
        const targetNode = (hitUid && nodesByUid[hitUid])
          ? nodesByUid[hitUid]
          : hitTestSmallestNode(pt);
        if (targetNode) {
          if (activeTab !== 'node') switchInspectorTab('node');
          selectNode(targetNode, true);
        }
      } catch (e) {
        if (badge) badge.textContent = prevTxt;
      } finally {
        clearTimeout(timer);
        nodeFetchInFlight = false;
      }
    }

    function renderMultiPointBar() {
      const bar = document.getElementById('multiPtBar');
      const cnt = document.getElementById('multiPtCount');
      const chips = document.getElementById('multiPtChips');
      if (!bar || !cnt || !chips) return;
      bar.style.display = (interactMode === 'multipoint' || pickedNodePoints.length > 0) ? 'flex' : 'none';
      cnt.textContent = String(pickedNodePoints.length);
      if (!pickedNodePoints.length) {
        chips.innerHTML = '在下方画面左键点击标记 1~N 个坐标点（右键撤销），再手动点『📍 识别坐标节点』';
        return;
      }
      chips.innerHTML = pickedNodePoints.map((p, i) => {
        const hitTag = p.hitSummary ? ` <span style="color:#56d364;">→ ${escapeHtml(p.hitSummary)}</span>` : '';
        return `<span style="background:#162234;border:1px solid #2d4263;color:#e6edf3;padding:1px 6px;border-radius:99px;display:inline-flex;align-items:center;gap:4px;">`
          + `<b style="color:#39c5cf;">#${i + 1}</b>(${p.x},${p.y})${hitTag}`
          + `<span onclick="removePickedNodePoint(${i})" title="删除此坐标" style="cursor:pointer;color:#ff7b72;padding-left:2px;">✕</span>`
          + `</span>`;
      }).join('');
    }

    function removePickedNodePoint(idx) {
      if (idx >= 0 && idx < pickedNodePoints.length) {
        pickedNodePoints.splice(idx, 1);
        renderMultiPointBar();
        drawOverlay();
      }
    }

    function clearPickedNodePoints() {
      pickedNodePoints = [];
      pointHitByUid = {};
      renderMultiPointBar();
      renderTree();
      drawOverlay();
    }

    function buildMultiPointNodesCode() {
      if (activeTab !== 'node') switchInspectorTab('node');
      const box = document.getElementById('selectorBox');
      if (!pickedNodePoints.length) {
        box.value = '// 请先切到『📍 多坐标选点』在左屏点击标记 1~N 个目标坐标点';
        return;
      }
      const useRel = document.getElementById('chk_rel_region').checked;
      const logical = getLogicalScreenSize();
      const lines = pickedNodePoints.map((p, i) => {
        const comment = p.hitSummary ? ` // #${i + 1} (${p.x}, ${p.y}) -> ${p.hitSummary}` : ` // #${i + 1} (${p.x}, ${p.y})`;
        if (useRel) {
          const rx = Math.max(0, Math.min(1, p.x / logical.w)).toFixed(4);
          const ry = Math.max(0, Math.min(1, p.y / logical.h)).toFixed(4);
          return `  [${rx}, ${ry}],${comment}`;
        }
        return `  [${p.x}, ${p.y}],${comment}`;
      });
      box.value =
        `// 多坐标批量极速识别节点 (${useRel ? '0~1 跨机型比例自适应' : '逻辑 pt 坐标'}，不遍历全屏树)\n`
        + `const hits = nodesAt([\n${lines.join('\n')}\n], { detailed: true });\n`
        + 'for (const item of hits) {\n'
        + '  if (item.node) {\n'
        + '    log("坐标#" + (item.index + 1) + ":", item.node.type, item.node.text || item.node.id, item.node.bounds);\n'
        + '  }\n'
        + '}';
    }

    // 严格手动触发：一次性批量识别所有已标记坐标处的原生节点
    async function fetchMultiPointNodesManual() {
      if (nodeFetchInFlight) return;
      if (!pickedNodePoints.length) {
        setMode('multipoint');
        const box = document.getElementById('treeList');
        if (box) box.innerHTML = '<div style="padding:10px;color:#e3b341;">📍 请先在左侧画面上左键点击标记 1~N 个目标坐标点，然后再点『📍 识别坐标节点』！</div>';
        return;
      }
      nodeFetchInFlight = true;
      const btn = document.getElementById('btnFetchMultiPt');
      if (btn) { btn.disabled = true; btn.innerHTML = '⏳ 批量识别中...'; }
      if (activeTab !== 'node') switchInspectorTab('node');
      const ctrl = new AbortController();
      const timer = setTimeout(() => ctrl.abort(), 10500);
      try {
        const ptsPayload = pickedNodePoints.map(p => [Math.round(p.x), Math.round(p.y)]);
        const resp = await fetch('/api/nodes/points', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ points: ptsPayload, maxDepth: 4 }),
          signal: ctrl.signal
        });
        const r = await resp.json();
        regionFetchActive = false;
        pointHitByUid = {};
        const hits = Array.isArray(r.pointHits) ? r.pointHits : [];
        pickedNodePoints.forEach((p, idx) => {
          const h = hits[idx];
          const hUid = h ? (h.nodeUid || h.uid || (h.node && h.node.uid) || '') : '';
          if (h && (h.hit || h.matched) && hUid) {
            const nd = h.node || h;
            p.hitUid = hUid;
            const shortLabel = (nd.text || nd.label || nd.identifier || '').trim();
            const shortSlice = shortLabel ? ` "${Array.from(shortLabel).slice(0, 12).join('')}"` : '';
            p.hitSummary = `[${nd.type || 'Node'}]${shortSlice}`;
            if (!pointHitByUid[hUid]) pointHitByUid[hUid] = [];
            pointHitByUid[hUid].push(idx + 1);
          } else {
            p.hitUid = '';
            p.hitSummary = '未命中';
          }
        });
        applyFetchedNodesPayload(r, `多坐标×${pickedNodePoints.length}`, false);
        renderMultiPointBar();
        buildMultiPointNodesCode();
      } catch (e) {
        const box = document.getElementById('treeList');
        if (box) box.innerHTML = `<div style="padding:10px;color:#ff7b72;">⚠️ 多坐标识别请求失败 (${escapeHtml(e.message || String(e))})</div>`;
      } finally {
        clearTimeout(timer);
        nodeFetchInFlight = false;
        if (btn) {
          btn.disabled = false;
          btn.innerHTML = `📍 识别坐标节点 (<span id="multiPtCount">${pickedNodePoints.length}</span>)`;
        }
      }
    }

    async function fetchFullScreenNodesManual() {
      if (nodeFetchInFlight) return;
      nodeFetchInFlight = true;
      const btn = document.getElementById('btnFetchFullNodes');
      if (btn) { btn.disabled = true; btn.textContent = '⏳...'; }
      try {
        regionFetchActive = false;
        pointHitByUid = {};
        await fetchNodes();
      } finally {
        nodeFetchInFlight = false;
        if (btn) { btn.disabled = false; btn.textContent = '🌲 全屏'; }
      }
    }

    async function fetchNodes() {
      const box = document.getElementById('treeList');
      const ctrl = new AbortController();
      const timer = setTimeout(() => ctrl.abort(), 12000);
      try {
        const resp = await fetch('/api/nodes?maxDepth=22&maxNodes=550', { signal: ctrl.signal });
        const r = await resp.json();
        applyFetchedNodesPayload(r, '全屏', false);
      } catch (e) {
        if (box) {
          box.innerHTML = `<div style="padding:10px;color:#ff7b72;">⚠️ 全屏节点请求超时或失败 (${escapeHtml(e.message || String(e))})：TikTok 等深层视频页请框选区域后点左上角『🔲 范围获取节点』或使用『📍 多坐标选点』！</div>`;
        }
      } finally {
        clearTimeout(timer);
      }
    }

    function startPollingFallbackLive() {
      if (liveTimer) { clearInterval(liveTimer); liveTimer = null; }
      let busy = false;
      liveTimer = setInterval(async () => {
        if (busy) return;
        busy = true;
        await refreshScreenshotOnly();
        busy = false;
      }, 650);
    }

    function toggleLiveStream() {
      const on = document.getElementById('chkLive').checked;
      if (liveTimer) { clearInterval(liveTimer); liveTimer = null; }
      const img = document.getElementById('screenImg');
      if (on) {
        // 优先启用低延迟 MJPEG 实时推流（40-100ms 延迟，单路共享抓帧），断开时自动降级回轮询
        isMjpegLive = true;
        img.onload = () => {
          img.removeAttribute('title');
          onScreenImgLoaded();
        };
        img.onerror = () => {
          if (!isMjpegLive) return;
          isMjpegLive = false;
          if (document.getElementById('chkLive').checked) {
            startPollingFallbackLive();
          }
        };
        img.src = '/api/stream/mjpeg?q=0.58&fps=10&t=' + Date.now();
      } else {
        isMjpegLive = false;
        refreshScreenshotOnly();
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
      let bestSemantic = null, bestSemanticArea = Infinity;
      let bestAny = null, bestAnyArea = Infinity;
      for (const n of allNodes) {
        if (!n.visible || n.width <= 0 || n.height <= 0) continue;
        if (n.type === 'Application' || n.type === 'Window') continue;
        if (pt.x >= n.x && pt.x <= n.x + n.width && pt.y >= n.y && pt.y <= n.y + n.height) {
          const area = n.width * n.height;
          if (area <= bestAnyArea) { bestAnyArea = area; bestAny = n; }
          const hasSem = Boolean((n.label || '').trim() || (n.title || '').trim() || (n.value || '').trim() || (n.identifier || '').trim() || n.type !== 'Other');
          if (hasSem && area <= bestSemanticArea) { bestSemanticArea = area; bestSemantic = n; }
        }
      }
      if (bestSemantic && (!bestAny || bestSemanticArea <= bestAnyArea * 3.2)) return bestSemantic;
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

      // 1. 框选区域 ROI (紫色虚线)
      const activeCrop = cropPreviewRect || roiRect;
      if (activeCrop && activeCrop.w >= 4 && activeCrop.h >= 4) {
        ctx.save();
        ctx.strokeStyle = '#a371f7';
        ctx.fillStyle = 'rgba(163,113,247,0.10)';
        ctx.lineWidth = 1.8;
        ctx.setLineDash([5, 3]);
        ctx.fillRect(activeCrop.x * sx, activeCrop.y * sy, activeCrop.w * sx, activeCrop.h * sy);
        ctx.strokeRect(activeCrop.x * sx, activeCrop.y * sy, activeCrop.w * sx, activeCrop.h * sy);
        ctx.restore();
      }

      // 2. OCR 框
      if (activeTab === 'ocr') {
        for (const item of ocrItems) {
          const b = item.bounds;
          const isSel = selectedOcrItem === item;
          ctx.strokeStyle = isSel ? '#3fb950' : 'rgba(227,179,65,0.85)';
          ctx.fillStyle = isSel ? 'rgba(63,185,80,0.22)' : 'transparent';
          ctx.lineWidth = isSel ? 2.2 : 1.4;
          if (isSel) ctx.fillRect(b.x * sx, b.y * sy, b.width * sx, b.height * sy);
          ctx.strokeRect(b.x * sx, b.y * sy, b.width * sx, b.height * sy);
        }
      }

      // 3. 找图匹配框与滑块缺口识别定位框
      for (const m of imageMatches) {
        ctx.strokeStyle = '#ff7b72';
        ctx.fillStyle = 'rgba(255,123,114,0.20)';
        ctx.lineWidth = 2;
        ctx.fillRect(m.x * sx, m.y * sy, m.width * sx, m.height * sy);
        ctx.strokeRect(m.x * sx, m.y * sy, m.width * sx, m.height * sy);
      }
      if (sliderGapMarker) {
        const g = sliderGapMarker;
        const gx = g.gapLeftX * sx, gy = g.gapTopY * sy;
        const gw = (g.boxWidth || 44) * sx, gh = (g.boxHeight || 44) * sy;
        ctx.save();
        ctx.strokeStyle = '#39d353';
        ctx.fillStyle = 'rgba(57,211,83,0.18)';
        ctx.lineWidth = 2.2;
        ctx.fillRect(gx, gy, gw, gh);
        ctx.strokeRect(gx, gy, gw, gh);
        ctx.beginPath();
        ctx.strokeStyle = '#58a6ff';
        ctx.setLineDash([4, 3]);
        ctx.moveTo(gx, 0);
        ctx.lineTo(gx, cvs.height);
        ctx.stroke();
        ctx.fillStyle = '#58a6ff';
        ctx.font = 'bold 11px Consolas,monospace';
        ctx.fillText(`缺口 X=${g.gapLeftX}`, Math.max(4, gx + 4), Math.max(14, gy - 4));
        ctx.restore();
      }

      // 4. 多点取色特征点与找色命中十字靶心
      if (colorPoints.length > 0 && (activeTab === 'color' || interactMode === 'color')) {
        colorPoints.forEach((p, idx) => {
          if (!p.enabled) return;
          const cx = p.x * sx, cy = p.y * sy;
          ctx.beginPath();
          ctx.arc(cx, cy, 5, 0, Math.PI * 2);
          ctx.fillStyle = p.hex;
          ctx.fill();
          ctx.lineWidth = 1.8;
          ctx.strokeStyle = idx === 0 ? '#3fb950' : '#ffffff';
          ctx.stroke();
          ctx.fillStyle = '#fff';
          ctx.font = 'bold 10px Consolas,monospace';
          ctx.fillText('P' + idx, cx + 7, cy + 3);
        });
      }
      if (colorHitMarker) {
        const hx = colorHitMarker.x * sx, hy = colorHitMarker.y * sy;
        ctx.strokeStyle = '#ff7b72';
        ctx.lineWidth = 2;
        ctx.beginPath();
        ctx.arc(hx, hy, 9, 0, Math.PI * 2);
        ctx.moveTo(hx - 14, hy); ctx.lineTo(hx + 14, hy);
        ctx.moveTo(hx, hy - 14); ctx.lineTo(hx, hy + 14);
        ctx.stroke();
      }

      // 5. 多参数实时命中的全部兄弟节点 (橙色虚线 + #index 角标)
      if (activeTab === 'node' && matchedNodesPreview.length > 1) {
        ctx.save();
        ctx.setLineDash([4, 3]);
        ctx.font = 'bold 10px Consolas,monospace';
        matchedNodesPreview.forEach((mn, idx) => {
          if (selectedNode && mn.uid === selectedNode.uid) return;
          ctx.strokeStyle = 'rgba(227,179,65,0.9)';
          ctx.fillStyle = 'rgba(227,179,65,0.10)';
          ctx.lineWidth = 1.5;
          ctx.fillRect(mn.x * sx, mn.y * sy, mn.width * sx, mn.height * sy);
          ctx.strokeRect(mn.x * sx, mn.y * sy, mn.width * sx, mn.height * sy);
          ctx.fillStyle = '#e3b341';
          ctx.fillText('#' + idx, mn.x * sx + 2, Math.max(10, mn.y * sy - 2));
        });
        ctx.restore();
      }

      // 6. 多坐标选点标记靶心 (#1, #2, ...)
      if (pickedNodePoints.length > 0 && (activeTab === 'node' || interactMode === 'multipoint')) {
        ctx.save();
        ctx.font = 'bold 10.5px Consolas,monospace';
        pickedNodePoints.forEach((p, idx) => {
          const cx = p.x * sx, cy = p.y * sy;
          const hitOk = Boolean(p.hitUid);
          const mainCol = hitOk ? '#56d364' : '#39c5cf';
          ctx.strokeStyle = mainCol;
          ctx.fillStyle = hitOk ? 'rgba(86,211,100,0.22)' : 'rgba(57,197,207,0.22)';
          ctx.lineWidth = 1.8;
          ctx.beginPath();
          ctx.arc(cx, cy, 7, 0, Math.PI * 2);
          ctx.fill();
          ctx.stroke();
          ctx.beginPath();
          ctx.moveTo(cx - 11, cy); ctx.lineTo(cx + 11, cy);
          ctx.moveTo(cx, cy - 11); ctx.lineTo(cx, cy + 11);
          ctx.stroke();
          const label = '#' + (idx + 1);
          const tw = ctx.measureText(label).width + 6;
          const lx = Math.min(cvs.width - tw - 2, cx + 8);
          const ly = Math.max(13, cy - 6);
          ctx.fillStyle = 'rgba(13,18,25,0.88)';
          ctx.fillRect(lx - 2, ly - 10, tw, 13);
          ctx.fillStyle = mainCol;
          ctx.fillText(label, lx + 1, ly);
        });
        ctx.restore();
      }

      // 7. 鼠标悬停节点 & 当前选中节点 (亮绿实线框)
      if (hoveredNode && hoveredNode !== selectedNode && interactMode === 'inspect') {
        ctx.strokeStyle = 'rgba(88,166,255,0.88)';
        ctx.fillStyle = 'rgba(88,166,255,0.12)';
        ctx.lineWidth = 1.5;
        ctx.fillRect(hoveredNode.x * sx, hoveredNode.y * sy, hoveredNode.width * sx, hoveredNode.height * sy);
        ctx.strokeRect(hoveredNode.x * sx, hoveredNode.y * sy, hoveredNode.width * sx, hoveredNode.height * sy);
      }
      if (selectedNode && activeTab === 'node') {
        ctx.strokeStyle = '#3fb950';
        ctx.fillStyle = 'rgba(63,185,80,0.18)';
        ctx.lineWidth = 2.2;
        ctx.fillRect(selectedNode.x * sx, selectedNode.y * sy, selectedNode.width * sx, selectedNode.height * sy);
        ctx.strokeRect(selectedNode.x * sx, selectedNode.y * sy, selectedNode.width * sx, selectedNode.height * sy);
      }
    }

    function lockRoiSelectionOnly(rx, ry, rw, rh) {
      roiRect = { x: rx, y: ry, w: rw, h: rh };
      document.getElementById('roiInfo').textContent = `ROI:[${rx},${ry},${rw},${rh}] · 点[🔲范围获取节点]抓取 ✕`;
      updateCropThumbCanvas(roiRect);
      const scaleSuffix = Math.round(deviceStatus.scale || 2) >= 3 ? '@3x' : '@2x';
      const nameInp = document.getElementById('inpTplName');
      if (nameInp && !nameInp.value) nameInp.value = `tpl_${Date.now() % 10000}${scaleSuffix}.png`;
      const cropLbl = document.getElementById('cropRectLabel');
      if (cropLbl) cropLbl.textContent = `已框选区域: [${rx}, ${ry}, ${rw}, ${rh}] pt`;
      if (document.getElementById('chk_region').checked) {
        const logical = getLogicalScreenSize();
        if (!selectedNode || nodeMatchesRegionSmart(selectedNode, [rx, ry, rw, rh], logical)) {
          const useRel = document.getElementById('chk_rel_region').checked;
          document.getElementById('val_region').value = formatRegionArray([rx, ry, rw, rh], useRel);
          onAttrChanged();
        }
      }
      rebuildColorCode();
      rebuildImageCode();
      drawOverlay();
    }

    // ==================== 画布鼠标交互 ====================
    const cvsEl = document.getElementById('overlayCanvas');
    cvsEl.addEventListener('contextmenu', (e) => {
      if (interactMode === 'multipoint' && pickedNodePoints.length > 0) {
        e.preventDefault();
      }
    });
    cvsEl.addEventListener('mouseleave', () => {
      document.getElementById('loupeBox').style.display = 'none';
      if (hoveredNode) { hoveredNode = null; drawOverlay(); }
    });

    cvsEl.addEventListener('mousemove', (e) => {
      const pt = clientToDevicePt(e);
      const hex = sampleLocalHexAtPt(pt);
      document.getElementById('coordInfo').textContent = `坐标: (${Math.round(pt.x)}, ${Math.round(pt.y)}) pt`;
      if (hex) {
        document.getElementById('colorInfo').innerHTML = `<span class="color-chip" style="background:${hex}"></span>${hex}`;
      }
      renderLoupe(pt);

      if ((interactMode === 'crop' || interactMode === 'inspect') && dragStart) {
        const rw = Math.round(Math.abs(pt.x - dragStart.pt.x));
        const rh = Math.round(Math.abs(pt.y - dragStart.pt.y));
        if (interactMode === 'crop' || rw >= 8 || rh >= 8) {
          cropPreviewRect = {
            x: Math.round(Math.min(dragStart.pt.x, pt.x)),
            y: Math.round(Math.min(dragStart.pt.y, pt.y)),
            w: rw,
            h: rh
          };
          drawOverlay();
          return;
        }
      }
      if (interactMode === 'inspect') {
        const hit = hitTestSmallestNode(pt);
        if (hit !== hoveredNode) { hoveredNode = hit; drawOverlay(); }
      }
    });

    cvsEl.addEventListener('mousedown', (e) => {
      dragStart = { pt: clientToDevicePt(e), time: Date.now(), button: e.button };
    });

    cvsEl.addEventListener('mouseup', async (e) => {
      const pt = clientToDevicePt(e);
      const startInfo = dragStart;
      dragStart = null;

      if (interactMode === 'multipoint') {
        if (e.button === 2 || e.altKey) {
          if (pickedNodePoints.length > 0) {
            let nearIdx = -1, nearDist = 26;
            pickedNodePoints.forEach((p, idx) => {
              const d = Math.hypot(p.x - pt.x, p.y - pt.y);
              if (d < nearDist) { nearDist = d; nearIdx = idx; }
            });
            removePickedNodePoint(nearIdx >= 0 ? nearIdx : pickedNodePoints.length - 1);
          }
        } else if (e.button === 0) {
          pickedNodePoints.push({ x: Math.round(pt.x), y: Math.round(pt.y), hitUid: '', hitSummary: '' });
          renderMultiPointBar();
          drawOverlay();
        }
        return;
      }

      if (interactMode === 'inspect') {
        if (startInfo && startInfo.button === 0) {
          const rx = Math.round(Math.min(startInfo.pt.x, pt.x));
          const ry = Math.round(Math.min(startInfo.pt.y, pt.y));
          const rw = Math.round(Math.abs(pt.x - startInfo.pt.x));
          const rh = Math.round(Math.abs(pt.y - startInfo.pt.y));
          cropPreviewRect = null;
          // 拖拽超过 8pt 时：仅锁定紫色框选范围，严格绝不自动抓节点（等用户手动点『🔲 范围获取节点』）
          if (rw >= 8 && rh >= 8) {
            lockRoiSelectionOnly(rx, ry, rw, rh);
            return;
          }
        }
        if (e.button === 0) {
          const hit = hitTestSmallestNode(pt);
          if (hit) {
            if (activeTab !== 'node') switchInspectorTab('node');
            selectNode(hit, true);
          } else {
            await fetchSinglePointNodeAt(pt);
          }
        }
      } else if (interactMode === 'color') {
        const rx = Math.round(pt.x), ry = Math.round(pt.y);
        let hex = '';
        try {
          // 优先向手机真机请求未经过 JPEG 压缩的原始 1x1 像素无损 RGB，消除有损图色差
          const r = await fetch('/api/color', {
            method: 'POST', headers: {'Content-Type':'application/json'},
            body: JSON.stringify({ x: rx, y: ry })
          }).then(x => x.json());
          hex = r.hex || '';
        } catch (_) {}
        if (!hex) hex = sampleLocalHexAtPt(pt);
        if (hex) {
          colorPoints.push({ x: rx, y: ry, hex: hex.toUpperCase(), enabled: true });
          renderColorPoints();
          rebuildColorCode();
          drawOverlay();
        }
      } else if (interactMode === 'crop' && startInfo) {
        const rx = Math.round(Math.min(startInfo.pt.x, pt.x));
        const ry = Math.round(Math.min(startInfo.pt.y, pt.y));
        const rw = Math.round(Math.abs(pt.x - startInfo.pt.x));
        const rh = Math.round(Math.abs(pt.y - startInfo.pt.y));
        cropPreviewRect = null;
        if (rw >= 6 && rh >= 6) {
          // 松开鼠标仅画框记录范围，严格遵循“必须手动点按钮才抓节点”
          lockRoiSelectionOnly(rx, ry, rw, rh);
        } else {
          drawOverlay();
        }
      } else if (interactMode === 'control' && startInfo) {
        const x1 = Math.round(startInfo.pt.x), y1 = Math.round(startInfo.pt.y);
        const x2 = Math.round(pt.x), y2 = Math.round(pt.y);
        const dist = Math.hypot(x2 - x1, y2 - y1);
        const dt = Math.max(40, Date.now() - startInfo.time);
        if (dist > 18) {
          const dur = Math.min(800, Math.max(220, dt));
          lastGesture = { type: 'swipe', x1, y1, x2, y2, durationMs: dur };
          rebuildGestureCode();
          if (isSmartRecording) recordSwipeStep(x1, y1, x2, y2, dur);
          await fetch('/api/action/swipe', {
            method:'POST', headers:{'Content-Type':'application/json'},
            body: JSON.stringify({ x1, y1, x2, y2, durationMs: dur })
          });
        } else {
          const dur = dt > 450 ? dt : 45;
          const hitNodeBeforeTap = isSmartRecording ? hitTestSmallestNode({ x: x2, y: y2 }) : null;
          lastGesture = { type: dur > 450 ? 'long' : 'tap', x1: x2, y1: y2, x2, y2, durationMs: dur };
          rebuildGestureCode();
          if (isSmartRecording) recordTapStep(x2, y2, dur, hitNodeBeforeTap);
          await fetch('/api/action/tap', {
            method:'POST', headers:{'Content-Type':'application/json'},
            body: JSON.stringify({ x: x2, y: y2, durationMs: dur })
          });
        }
        setTimeout(() => {
          refreshScreenshotOnly();
        }, 360);
      }
    });

    // ==================== Tab 1: 节点树渲染 & 多参数自由勾选生成器 ====================
    function setTypeChip(t) {
      typeChipFilter = t;
      document.querySelectorAll('#typeChips .chip').forEach(el => {
        el.classList.toggle('active', el.dataset.t === t);
      });
      renderTree();
    }

    function isAncestorCollapsed(n) {
      let curPid = n.parentUid;
      let guard = 0;
      while (curPid && guard++ < 40) {
        if (collapsedUids.has(curPid)) return true;
        const p = nodesByUid[curPid];
        curPid = p ? p.parentUid : '';
      }
      return false;
    }

    function toggleCollapseNode(evt, uid) {
      evt.stopPropagation();
      if (collapsedUids.has(uid)) collapsedUids.delete(uid);
      else collapsedUids.add(uid);
      renderTree();
    }

    function renderTree() {
      const kw = (document.getElementById('treeFilter').value || '').trim().toLowerCase();
      const visOnly = document.getElementById('chkVisOnly').checked;
      const box = document.getElementById('treeList');
      const matchedUidSet = new Set(matchedNodesPreview.map(x => x.uid));
      const isFlatFilter = Boolean(kw) || typeChipFilter !== 'ALL';

      const filtered = allNodes.filter(n => {
        if (visOnly && !n.visible) return false;
        if (!isFlatFilter && isAncestorCollapsed(n)) return false;
        if (typeChipFilter === 'HAS_TEXT') {
          const hasT = Boolean((n.text || n.label || n.title || n.value || n.identifier || '').trim());
          if (!hasT) return false;
        } else if (typeChipFilter === 'INPUT') {
          if (!['TextField','SecureTextField','SearchField','TextView'].includes(n.type)) return false;
        } else if (typeChipFilter !== 'ALL') {
          if (n.type !== typeChipFilter) return false;
        }
        if (!kw) return true;
        const blob = `${n.type} ${n.identifier} ${n.label} ${n.title} ${n.value} ${n.process}`.toLowerCase();
        return blob.includes(kw);
      });

      if (!filtered.length) {
        box.innerHTML = '<div style="padding:10px;color:var(--sub);">无匹配节点（可切换上方『全部』胶囊或清空搜索词）</div>';
        return;
      }

      box.innerHTML = filtered.map(n => {
        const pad = isFlatFilter ? 4 : (Math.min(18, n.depth || 0) * 11 + 4);
        const txt = (n.text || n.label || n.title || n.value || '').trim();
        const shortTxt = txt ? Array.from(txt).slice(0, 34).join('') : '';
        const selCls = (selectedNode && selectedNode.uid === n.uid) ? ' sel' : '';
        const hitCls = (matchedUidSet.size > 1 && matchedUidSet.has(n.uid)) ? ' multi-hit' : '';
        const hasKids = !isFlatFilter && Array.isArray(n.childUids) && n.childUids.length > 0;
        const safeUid = escapeHtml(n.uid);
        const twisty = hasKids
          ? `<span class="tree-twisty" data-uid="${safeUid}" onclick="toggleCollapseNode(event, this.dataset.uid)">${collapsedUids.has(n.uid) ? '▸' : '▾'}</span>`
          : `<span class="tree-twisty"></span>`;
        const ptBadges = pointHitByUid[n.uid]
          ? `<span style="background:#153629;color:#56d364;border:1px solid #2b634a;border-radius:4px;padding:0 4px;font-size:10px;flex-shrink:0;">📍#${pointHitByUid[n.uid].join(',#')}</span>`
          : '';
        return `<div class="tree-row${selCls}${hitCls}" data-uid="${safeUid}" style="padding-left:${pad}px" onclick="onTreeRowClick(this.dataset.uid)" onmouseenter="onTreeRowHover(this.dataset.uid)">`
          + twisty
          + ptBadges
          + `<span class="tree-type">[${escapeHtml(n.type)}]</span>`
          + (shortTxt ? `<span class="tree-txt">"${escapeHtml(shortTxt)}"</span>` : '')
          + (n.identifier ? `<span class="tree-id">#${escapeHtml(n.identifier)}</span>` : '')
          + `</div>`;
      }).join('');
    }

    function onTreeRowClick(uid) {
      const hit = nodesByUid[uid];
      if (hit) selectNode(hit, false);
    }

    function onTreeRowHover(uid) {
      const hit = nodesByUid[uid];
      if (hit && hit !== hoveredNode) {
        hoveredNode = hit;
        drawOverlay();
      }
    }

    function isNormalizedRegionArray(reg) {
      if (!Array.isArray(reg) || reg.length < 4) return false;
      const [rx, ry, rw, rh] = reg;
      return rx >= 0 && ry >= 0 && rw > 0 && rh > 0
        && rx <= 1.0001 && ry <= 1.0001 && rw <= 1.0001 && rh <= 1.0001;
    }

    function resolveRegionToPt(reg) {
      if (!Array.isArray(reg) || reg.length < 4) return null;
      if (isNormalizedRegionArray(reg)) {
        const logical = getLogicalScreenSize();
        return [
          reg[0] * logical.w,
          reg[1] * logical.h,
          reg[2] * logical.w,
          reg[3] * logical.h
        ];
      }
      return reg.slice(0, 4);
    }

    function formatRegionArray(ptArr, useRel) {
      if (!Array.isArray(ptArr) || ptArr.length < 4) return '';
      const [x, y, w, h] = ptArr;
      if (!useRel) {
        return `${Math.round(x)}, ${Math.round(y)}, ${Math.round(w)}, ${Math.round(h)}`;
      }
      const logical = getLogicalScreenSize();
      const clamp01 = (v) => Math.max(0, Math.min(1, v));
      const rx = Number(clamp01(x / logical.w).toFixed(4));
      const ry = Number(clamp01(y / logical.h).toFixed(4));
      const rw = Number(Math.max(0.0001, clamp01(w / logical.w)).toFixed(4));
      const rh = Number(Math.max(0.0001, clamp01(h / logical.h)).toFixed(4));
      return `${rx}, ${ry}, ${rw}, ${rh}`;
    }

    function onToggleRelRegion() {
      const inp = document.getElementById('val_region');
      const useRel = document.getElementById('chk_rel_region').checked;
      const cur = parseRegionInput(inp.value);
      if (cur) {
        const ptArr = resolveRegionToPt(cur);
        if (ptArr) inp.value = formatRegionArray(ptArr, useRel);
      }
      onAttrChanged();
      if (pickedNodePoints.length > 0 && !selectedNode) {
        buildMultiPointNodesCode();
      }
    }

    function nodeMatchesRegionSmart(n, rawReg, logical) {
      const ptReg = resolveRegionToPt(rawReg);
      if (!ptReg || n.width <= 0 || n.height <= 0) return false;
      const [rx, ry, rw, rh] = ptReg;
      const scrArea = Math.max(1, logical.w * logical.h);
      const regArea = rw * rh;
      const nodeArea = n.width * n.height;
      // 剔除占满全屏 >= 88% 的透明背景容器壳
      if (regArea < scrArea * 0.85 && nodeArea >= scrArea * 0.88) return false;
      const tol = 5.0;
      const ex0 = rx - tol, ey0 = ry - tol, ex1 = rx + rw + tol, ey1 = ry + rh + tol;
      // 1) 完全在 5pt 外扩容差框内
      if (n.x >= ex0 && n.y >= ey0 && (n.x + n.width) <= ex1 && (n.y + n.height) <= ey1) return true;
      // 2) 控件中心落在容差框内（解决跨机型 16:9 / 19.5:9 按比例换算边缘压线 1~3pt 问题）
      const cx = n.x + n.width * 0.5, cy = n.y + n.height * 0.5;
      if (cx >= ex0 && cx <= ex1 && cy >= ey0 && cy <= ey1) return true;
      // 3) 交集面积占控件自身面积 >= 45%
      const ix0 = Math.max(n.x, rx), iy0 = Math.max(n.y, ry);
      const ix1 = Math.min(n.x + n.width, rx + rw), iy1 = Math.min(n.y + n.height, ry + rh);
      if (ix1 > ix0 && iy1 > iy0) {
        const interArea = (ix1 - ix0) * (iy1 - iy0);
        if (interArea / nodeArea >= 0.45) return true;
      }
      return false;
    }

    function selectNode(n, scrollIntoTree) {
      selectedNode = n;
      const mergedText = (n.text || n.label || n.title || n.value || '').trim();
      document.getElementById('val_id').value = n.identifier || '';
      document.getElementById('val_text').value = mergedText;
      document.getElementById('val_type').value = n.type || '';
      document.getElementById('val_label').value = n.label || '';
      document.getElementById('val_value').value = n.value || '';
      const mergedCodePoints = Array.from(mergedText);
      document.getElementById('op_id').value = 'eq';
      if (!(n.identifier || '').trim() && mergedText.startsWith('@') && mergedCodePoints.length > 1) {
        document.getElementById('op_text').value = 'regex';
        document.getElementById('val_text').value = '^@';
      } else if (!(n.identifier || '').trim() && /^Follow\s+\S+/i.test(mergedText)) {
        document.getElementById('op_text').value = 'contains';
        document.getElementById('val_text').value = 'Follow';
      } else {
        document.getElementById('op_text').value = mergedCodePoints.length > 26 ? 'contains' : 'eq';
        if (mergedCodePoints.length > 26) {
          document.getElementById('val_text').value = mergedCodePoints.slice(0, 18).join('');
        }
      }
      document.getElementById('op_label').value = 'eq';
      document.getElementById('op_value').value = 'eq';

      document.getElementById('txt_enabled').textContent = String(Boolean(n.enabled));
      document.getElementById('txt_visible').textContent = String(Boolean(n.visible));
      document.getElementById('txt_selected').textContent = String(Boolean(n.selected));
      document.getElementById('txt_depth').textContent = String(n.depth || 0);

      const useRel = document.getElementById('chk_rel_region').checked;
      const logical = getLogicalScreenSize();
      const inCurRoi = Boolean(roiRect && nodeMatchesRegionSmart(n, [roiRect.x, roiRect.y, roiRect.w, roiRect.h], logical));
      if (inCurRoi) {
        document.getElementById('val_region').value = formatRegionArray([roiRect.x, roiRect.y, roiRect.w, roiRect.h], useRel);
      } else {
        const pad = 22;
        const rx = Math.max(0, Math.floor(n.x - pad));
        const ry = Math.max(0, Math.floor(n.y - pad));
        const rw = Math.min(Math.round(logical.w) - rx, Math.ceil(n.width + pad * 2));
        const rh = Math.min(Math.round(logical.h) - ry, Math.ceil(n.height + pad * 2));
        document.getElementById('val_region').value = formatRegionArray([rx, ry, rw, rh], useRel);
      }

      if (['TextField','SecureTextField','SearchField','TextView'].includes(n.type) && nodeActionMode === 'clickRandom') {
        setNodeAction('input', true);
      }
      applyNodePreset('smart');

      document.querySelectorAll('.tree-row').forEach(el => {
        const hit = el.dataset.uid === n.uid;
        el.classList.toggle('sel', hit);
        if (hit && scrollIntoTree) el.scrollIntoView({ block: 'nearest' });
      });
    }

    function applyNodePreset(mode) {
      const n = selectedNode;
      ['id','text','type','label','value','region','index','enabled','visible','selected','depth'].forEach(k => {
        document.getElementById('chk_' + k).checked = false;
      });
      if (!n || mode === 'coord') {
        onAttrChanged();
        return;
      }
      const hasId = Boolean((n.identifier || '').trim());
      const rawTxt = (n.text || n.label || '').trim();
      const hasTxt = Boolean((document.getElementById('val_text').value || '').trim());
      const logical = getLogicalScreenSize();
      const inCurRoi = Boolean(roiRect && nodeMatchesRegionSmart(n, [roiRect.x, roiRect.y, roiRect.w, roiRect.h], logical));
      const inActiveRoi = Boolean(regionFetchActive && inCurRoi);

      if (mode === 'smart') {
        if (inActiveRoi) {
          document.getElementById('chk_region').checked = true;
        }
        if (hasId) {
          document.getElementById('chk_id').checked = true;
        } else if (hasTxt) {
          document.getElementById('chk_text').checked = true;
          evaluateNodeMatchesLive(true);
          if (matchedNodesPreview.length > 1 && n.type) {
            document.getElementById('chk_type').checked = true;
          }
        } else {
          document.getElementById('chk_type').checked = true;
        }
        evaluateNodeMatchesLive(true);
        if (matchedNodesPreview.length > 1) {
          const myIdx = matchedNodesPreview.findIndex(x => x.uid === n.uid);
          if (myIdx >= 0) {
            document.getElementById('val_index').value = myIdx;
            document.getElementById('chk_index').checked = true;
          }
        }
      } else if (mode === 'strict') {
        if (n.type) document.getElementById('chk_type').checked = true;
        if (hasId) document.getElementById('chk_id').checked = true;
        if (hasTxt && !(hasId && Array.from(rawTxt).length > 20)) {
          document.getElementById('chk_text').checked = true;
        }
        if (inCurRoi) document.getElementById('chk_region').checked = true;
        document.getElementById('chk_enabled').checked = true;
        document.getElementById('chk_visible').checked = true;
      }
      onAttrChanged();
    }

    function fillNodeRegionFromCropOrBounds() {
      const useRel = document.getElementById('chk_rel_region').checked;
      const logical = getLogicalScreenSize();
      const inCurRoi = Boolean(roiRect && (!selectedNode || nodeMatchesRegionSmart(selectedNode, [roiRect.x, roiRect.y, roiRect.w, roiRect.h], logical)));
      if (inCurRoi && roiRect) {
        document.getElementById('val_region').value = formatRegionArray([roiRect.x, roiRect.y, roiRect.w, roiRect.h], useRel);
      } else if (selectedNode) {
        const n = selectedNode;
        const rx = Math.max(0, Math.floor(n.x - 22));
        const ry = Math.max(0, Math.floor(n.y - 22));
        const rw = Math.min(Math.round(logical.w) - rx, Math.ceil(n.width + 44));
        const rh = Math.min(Math.round(logical.h) - ry, Math.ceil(n.height + 44));
        document.getElementById('val_region').value = formatRegionArray([rx, ry, rw, rh], useRel);
      }
      document.getElementById('chk_region').checked = true;
      onAttrChanged();
    }

    function parseRegionInput(str) {
      const nums = String(str || '').split(/[\s,[\]]+/).filter(Boolean).map(Number);
      if (nums.length >= 4 && nums.slice(0, 4).every(v => !isNaN(v))) {
        return nums.slice(0, 4);
      }
      return null;
    }

    function readCheckedCriteria() {
      const c = {};
      if (document.getElementById('chk_type').checked) {
        const v = document.getElementById('val_type').value.trim();
        if (v) c.type = v;
      }
      if (document.getElementById('chk_id').checked) {
        const v = document.getElementById('val_id').value;
        const op = document.getElementById('op_id').value;
        if (v) { if (op === 'eq') c.id = v; else c.idContains = v; }
      }
      if (document.getElementById('chk_text').checked) {
        const v = document.getElementById('val_text').value;
        const op = document.getElementById('op_text').value;
        if (v !== '') {
          if (op === 'eq') c.text = v;
          else if (op === 'contains') c.textContains = v;
          else {
            // 若用户习惯输入 JS 字面量 /pattern/，自动剥离首尾斜杠以兼容原生 NSRegularExpression
            const stripped = (v.length >= 2 && v.startsWith('/') && v.endsWith('/')) ? v.slice(1, -1) : v;
            c.textMatches = stripped;
          }
        }
      }
      if (document.getElementById('chk_label').checked) {
        const v = document.getElementById('val_label').value;
        const op = document.getElementById('op_label').value;
        if (v !== '') { if (op === 'eq') c.label = v; else c.labelContains = v; }
      }
      if (document.getElementById('chk_value').checked) {
        const v = document.getElementById('val_value').value;
        const op = document.getElementById('op_value').value;
        if (v !== '') { if (op === 'eq') c.value = v; else c.valueContains = v; }
      }
      if (document.getElementById('chk_enabled').checked) {
        c.enabled = document.getElementById('txt_enabled').textContent === 'true';
      }
      if (document.getElementById('chk_visible').checked) {
        c.visible = document.getElementById('txt_visible').textContent === 'true';
      }
      if (document.getElementById('chk_selected').checked) {
        c.selected = document.getElementById('txt_selected').textContent === 'true';
      }
      if (document.getElementById('chk_depth').checked) {
        c.depth = Number(document.getElementById('txt_depth').textContent || 0);
      }
      if (document.getElementById('chk_region').checked) {
        const reg = parseRegionInput(document.getElementById('val_region').value);
        if (reg) c.region = reg;
      }
      if (document.getElementById('chk_index').checked) {
        c.index = Number(document.getElementById('val_index').value || 0);
      }
      return c;
    }

    // 与手机端 NodeQuery.matches 100% 对齐的前端实时过滤引擎
    function evaluateNodeMatchesLive(skipUiUpdate) {
      const c = readCheckedCriteria();
      const keys = Object.keys(c).filter(k => k !== 'index');
      if (keys.length === 0) {
        matchedNodesPreview = [];
        if (!skipUiUpdate) {
          const b = document.getElementById('matchCountBadge');
          b.textContent = selectedNode ? '📍 纯坐标模式' : '未选属性';
          b.className = 'badge';
        }
        return;
      }

      const logical = getLogicalScreenSize();
      let rxObj = null;
      if (c.textMatches) {
        try { rxObj = new RegExp(c.textMatches); } catch (_) {}
      }

      const pool = allNodes.filter(n => {
        const visFilter = (c.visible !== undefined) ? c.visible : true;
        if (Boolean(n.visible) !== visFilter) return false;
        if (!((n.x + n.width) > 0 && n.x < logical.w && (n.y + n.height) > 0 && n.y < logical.h)) return false;
        if (c.type && n.type !== c.type) return false;
        if (c.id !== undefined && (n.identifier || '') !== c.id) return false;
        if (c.idContains && !(n.identifier || '').includes(c.idContains)) return false;

        const combined = n.text || n.label || n.title || n.value || '';
        if (c.text !== undefined) {
          if (!(combined === c.text || n.label === c.text || n.title === c.text || n.value === c.text)) return false;
        }
        if (c.textContains !== undefined) {
          if (!(combined.includes(c.textContains) || (n.label||'').includes(c.textContains) || (n.title||'').includes(c.textContains) || (n.value||'').includes(c.textContains))) return false;
        }
        if (c.textMatches !== undefined) {
          if (!rxObj) return false;
          const arr = [combined, n.label || '', n.title || '', n.value || ''];
          if (!arr.some(s => s && rxObj.test(s))) return false;
        }
        if (c.label !== undefined && (n.label || '') !== c.label) return false;
        if (c.labelContains && !(n.label || '').includes(c.labelContains)) return false;
        if (c.value !== undefined && (n.value || '') !== c.value) return false;
        if (c.valueContains && !(n.value || '').includes(c.valueContains)) return false;
        if (c.enabled !== undefined && Boolean(n.enabled) !== c.enabled) return false;
        if (c.selected !== undefined && Boolean(n.selected) !== c.selected) return false;
        if (c.depth !== undefined && Number(n.depth) !== c.depth) return false;
        if (c.region) {
          if (!nodeMatchesRegionSmart(n, c.region, logical)) return false;
        }
        return true;
      });

      matchedNodesPreview = pool;
      if (skipUiUpdate) return;

      const myIdx = selectedNode ? pool.findIndex(x => x.uid === selectedNode.uid) : -1;
      if (myIdx >= 0 && !document.getElementById('chk_index').checked) {
        document.getElementById('val_index').value = myIdx;
      }

      const badge = document.getElementById('matchCountBadge');
      if (pool.length === 0) {
        badge.textContent = '❌ 命中 0 个 (请放宽勾选)';
        badge.className = 'badge err';
      } else if (pool.length === 1) {
        badge.textContent = '✅ 唯一精准命中 (1 个)';
        badge.className = 'badge ok';
      } else {
        if (c.index !== undefined) {
          badge.textContent = `✅ 共 ${pool.length} 个 · 已锁定 index=${c.index}`;
          badge.className = 'badge ok';
        } else {
          const posHint = myIdx >= 0 ? ` (当前为 #${myIdx}，可勾 index)` : '';
          badge.textContent = `⚠️ 命中 ${pool.length} 个${posHint}`;
          badge.className = 'badge warn';
        }
      }
    }

    function onRegionChkToggled() {
      if (document.getElementById('chk_region').checked && selectedNode) {
        const curReg = parseRegionInput(document.getElementById('val_region').value);
        if (!curReg || !nodeMatchesRegionSmart(selectedNode, curReg, getLogicalScreenSize())) {
          fillNodeRegionFromCropOrBounds();
          return;
        }
      }
      onAttrChanged();
    }

    function onAttrChanged() {
      evaluateNodeMatchesLive(false);
      rebuildNodeCode();
      renderTree();
      drawOverlay();
    }

    function setNodeAction(act, skipRebuild) {
      nodeActionMode = act;
      document.querySelectorAll('#nodeActionPills .act-pill').forEach(el => {
        el.classList.toggle('active', el.dataset.act === act);
      });
      document.getElementById('inputExtraRow').style.display = (act === 'input') ? 'flex' : 'none';
      if (!skipRebuild) rebuildNodeCode();
    }

    function buildChainExpr(c) {
      let s = 'node()';
      if (c.type) s += `.type(${JSON.stringify(c.type)})`;
      if (c.id !== undefined) s += `.id(${JSON.stringify(c.id)})`;
      if (c.idContains) s += `.idContains(${JSON.stringify(c.idContains)})`;
      if (c.text !== undefined) s += `.text(${JSON.stringify(c.text)})`;
      if (c.textContains) s += `.textContains(${JSON.stringify(c.textContains)})`;
      if (c.textMatches) s += `.textMatches(${JSON.stringify(c.textMatches)})`;
      if (c.label !== undefined) s += `.label(${JSON.stringify(c.label)})`;
      if (c.labelContains) s += `.labelContains(${JSON.stringify(c.labelContains)})`;
      if (c.value !== undefined) s += `.value(${JSON.stringify(c.value)})`;
      if (c.valueContains) s += `.valueContains(${JSON.stringify(c.valueContains)})`;
      if (c.enabled !== undefined) s += `.enabled(${c.enabled})`;
      if (c.visible !== undefined) s += `.visible(${c.visible})`;
      if (c.selected !== undefined) s += `.selected(${c.selected})`;
      if (c.depth !== undefined) s += `.depth(${c.depth})`;
      if (c.region) s += `.region(${c.region.join(', ')})`;
      if (c.index !== undefined) s += `.index(${c.index})`;
      return s;
    }

    function buildObjectLiteralExpr(c) {
      const parts = [];
      for (const k of Object.keys(c)) {
        const v = c[k];
        if (Array.isArray(v)) parts.push(`${k}: [${v.join(', ')}]`);
        else parts.push(`${k}: ${JSON.stringify(v)}`);
      }
      return `{ ${parts.join(', ')} }`;
    }

    function rebuildNodeCode() {
      const c = readCheckedCriteria();
      const keys = Object.keys(c);
      const style = document.getElementById('selCodeStyle').value;
      const ms = Math.max(0, Number(document.getElementById('inpTimeoutMs').value || 3000));
      const msArg = (ms === 3000) ? '' : `, ${ms}`;
      const waitArg = (ms === 5000) ? '' : `, ${ms}`;
      const inpTxt = JSON.stringify(document.getElementById('inpActionText').value || '');
      const box = document.getElementById('selectorBox');

      // 0 参数时走纯坐标模式
      if (keys.length === 0) {
        if (!selectedNode) {
          box.value = '// 请先在左屏点击拾取目标元素';
          return;
        }
        const cx = Math.round(selectedNode.x + selectedNode.width / 2);
        const cy = Math.round(selectedNode.y + selectedNode.height / 2);
        const logical = getLogicalScreenSize();
        const rx = (cx / logical.w).toFixed(3), ry = (cy / logical.h).toFixed(3);
        box.value = `click(device.width * ${rx}, device.height * ${ry}); // (${cx}, ${cy}) [${selectedNode.type}]`;
        return;
      }

      const isSingleId = (keys.length === 1 && c.id !== undefined);
      const isSingleTextEq = (keys.length === 1 && c.text !== undefined);
      const isSingleTextContains = (keys.length === 1 && c.textContains !== undefined);

      // 构造 target 表达式
      let targetExpr = '';
      if (style === 'chain') {
        targetExpr = buildChainExpr(c);
      } else {
        if (isSingleTextContains) targetExpr = JSON.stringify(c.textContains);
        else targetExpr = buildObjectLiteralExpr(c);
      }

      const chain = buildChainExpr(c);
      let out = '';

      switch (nodeActionMode) {
        case 'clickRandom':
          if (style === 'concise' && isSingleId) out = `clickRandom({ id: ${JSON.stringify(c.id)} }${msArg});`;
          else if (style === 'concise' && isSingleTextEq) out = `clickRandom({ text: ${JSON.stringify(c.text)} }${msArg});`;
          else out = `clickRandom(${targetExpr}${msArg});`;
          break;
        case 'click':
          if (style === 'concise' && isSingleId) out = `clickId(${JSON.stringify(c.id)}${msArg});`;
          else if (style === 'concise' && isSingleTextEq) out = `clickExact(${JSON.stringify(c.text)}${msArg});`;
          else if (style === 'chain') out = `${chain}.findOne(${ms})?.click();`;
          else out = `click(${targetExpr}${msArg});`;
          break;
        case 'ifClick':
          out = `if (exists(${targetExpr})) {\n  clickRandom(${targetExpr});\n}`;
          break;
        case 'wait':
          if (style === 'concise' && isSingleId) out = `const el = waitId(${JSON.stringify(c.id)}${waitArg});`;
          else if (style === 'concise' && isSingleTextEq) out = `const el = waitExact(${JSON.stringify(c.text)}${waitArg});`;
          else if (style === 'chain') out = `const el = ${chain}.findOne(${ms});`;
          else out = `const el = wait(${targetExpr}${waitArg});`;
          break;
        case 'exists':
          if (style === 'concise' && isSingleId) out = `if (existsId(${JSON.stringify(c.id)})) {\n  \n}`;
          else if (style === 'chain') out = `if (${chain}.exists()) {\n  \n}`;
          else out = `if (exists(${targetExpr})) {\n  \n}`;
          break;
        case 'waitGone':
          out = style === 'chain' ? `${chain}.waitGone(${ms || 8000});` : `waitGone(${targetExpr}, ${ms || 8000});`;
          break;
        case 'readText':
          out = `const txt = readText(${targetExpr}${ms === 1500 ? '' : ', ' + ms});\nlog("读取结果:", txt);`;
          break;
        case 'input':
          out = `input(${targetExpr}, ${inpTxt});`;
          break;
        case 'scrollClick':
          out = `scrollClick(${targetExpr}, 5);`;
          break;
        case 'findOne':
          out = `const el = ${chain}.findOne(${ms});\nif (el) {\n  log(el.text, el.bounds);\n}`;
          break;
        case 'findAll':
          out = `const list = ${chain}.findAll();\nlog("共找到节点:", list.length);\nfor (const item of list) {\n  log(item.text, item.bounds);\n}`;
          break;
      }
      box.value = out;
    }

    async function testNodeQueryOnDevice() {
      const c = readCheckedCriteria();
      if (Object.keys(c).length === 0) return;
      const cNoIdx = Object.assign({}, c);
      delete cNoIdx.index;
      const chainTotal = buildChainExpr(cNoIdx);
      const chainExact = buildChainExpr(c);
      const expr = `(() => { const t0 = Date.now(); const allArr = ${chainTotal}.findAll(); const selArr = ${chainExact}.findAll(); return JSON.stringify({ totalCount: allArr.length, hitCount: selArr.length, costMs: Date.now() - t0, first: selArr[0] ? selArr[0].bounds : null }); })()`;
      const r = await fetch('/api/eval', {
        method:'POST', headers:{'Content-Type':'application/json'},
        body: JSON.stringify({ code: expr })
      }).then(x => x.json());
      if (r.ok && r.result) {
        try {
          const parsed = JSON.parse(JSON.parse(r.result));
          const b = document.getElementById('matchCountBadge');
          const idxNote = (c.index !== undefined) ? ` · index=${c.index}${parsed.hitCount > 0 ? '✓' : '越界'}` : '';
          b.textContent = `📱 真机实测: 共 ${parsed.totalCount} 个${idxNote} (${parsed.costMs}ms)`;
          b.className = 'badge ' + (parsed.hitCount > 0 ? 'ok' : 'err');
        } catch (_) {}
      }
    }

    // ==================== Tab 2: 多点取色 & 截小图模板找图助手 ====================
    function renderColorPoints() {
      const box = document.getElementById('colorPtList');
      if (!colorPoints.length) {
        box.innerHTML = '<div style="color:var(--sub);padding:4px;">暂无取色点，请在左侧真机画面上点击取色...</div>';
        return;
      }
      const base = colorPoints.find(p => p.enabled) || colorPoints[0];
      box.innerHTML = colorPoints.map((p, i) => {
        const isBase = (p === base);
        const rel = isBase ? '基准点 P0' : `偏移 ${p.x - base.x}|${p.y - base.y}`;
        return `<div class="pt-item">`
          + `<label style="display:flex;align-items:center;gap:5px;cursor:pointer;">`
          + `<input type="checkbox" ${p.enabled ? 'checked' : ''} onchange="toggleColorPt(${i}, this.checked)" />`
          + `<span class="color-chip" style="background:${p.hex}"></span><b>${p.hex}</b>`
          + `<span style="color:var(--sub);">(${p.x},${p.y}) · ${rel}</span></label>`
          + `<button class="sec xs" onclick="removeColorPt(${i})" style="padding:0 5px;">✕</button>`
          + `</div>`;
      }).join('');
    }

    function toggleColorPt(i, on) {
      if (colorPoints[i]) colorPoints[i].enabled = on;
      renderColorPoints();
      rebuildColorCode();
      drawOverlay();
    }

    function removeColorPt(i) {
      colorPoints.splice(i, 1);
      renderColorPoints();
      rebuildColorCode();
      drawOverlay();
    }

    function clearColorPoints() {
      colorPoints = [];
      colorHitMarker = null;
      renderColorPoints();
      rebuildColorCode();
      drawOverlay();
    }

    function getActiveMultiColorSpec() {
      const active = colorPoints.filter(p => p.enabled);
      if (!active.length) return null;
      const base = active[0];
      const offsets = active.slice(1).map(p => `${p.x - base.x}|${p.y - base.y}|${p.hex}`).join(',');
      const sim = Number(document.getElementById('colorSim').value || 0.92);
      const useReg = document.getElementById('chkColorRegion').checked && roiRect;
      const regStr = useReg ? `[${roiRect.x}, ${roiRect.y}, ${roiRect.w}, ${roiRect.h}]` : 'null';
      return { base, offsets, active, sim, useReg, regStr };
    }

    function rebuildColorCode() {
      const box = document.getElementById('colorCodeBox');
      const spec = getActiveMultiColorSpec();
      if (!spec) {
        box.value = '// 在左屏点击 1~N 个颜色特征点自动生成多点找色代码';
        return;
      }
      const act = document.getElementById('selColorAction').value;
      const { base, offsets, active, sim, regStr } = spec;

      if (act === 'clickColor' || (active.length === 1 && act !== 'matchAll')) {
        box.value = `clickColor("${base.hex}", ${regStr}, ${sim});`;
      } else if (act === 'clickColors') {
        box.value = `clickColors("${base.hex}", "${offsets}", ${regStr}, ${sim});`;
      } else if (act === 'findColors') {
        box.value = `const pt = findColors("${base.hex}", "${offsets}", ${regStr}, ${sim});\nif (pt) {\n  click(pt.x, pt.y);\n}`;
      } else if (act === 'ifFindColors') {
        box.value = `if (findColors("${base.hex}", "${offsets}", ${regStr}, ${sim})) {\n  \n}`;
      } else if (act === 'matchAll') {
        const conds = active.map(p => `matchColor(${p.x}, ${p.y}, "${p.hex}", ${sim})`).join(' && ');
        box.value = active.length > 1
          ? `if (withSnapshot(() => ${conds})) {\n  \n}`
          : `if (${conds}) {\n  \n}`;
      }
    }

    async function testMultiColorOnDevice() {
      const spec = getActiveMultiColorSpec();
      const resEl = document.getElementById('colorTestRes');
      if (!spec) { resEl.textContent = '请先取色'; return; }
      const { base, offsets, active, sim, regStr } = spec;
      const expr = active.length === 1
        ? `(() => { const t0=Date.now(); const p=findColor("${base.hex}", ${regStr}, ${sim}); return JSON.stringify({p, ms:Date.now()-t0}); })()`
        : `(() => { const t0=Date.now(); const p=findColors("${base.hex}", "${offsets}", ${regStr}, ${sim}); return JSON.stringify({p, ms:Date.now()-t0}); })()`;
      const r = await fetch('/api/eval', {
        method:'POST', headers:{'Content-Type':'application/json'},
        body: JSON.stringify({ code: expr })
      }).then(x => x.json());
      if (r.ok && r.result) {
        try {
          const data = JSON.parse(JSON.parse(r.result));
          if (data.p) {
            colorHitMarker = { x: data.p.x, y: data.p.y };
            resEl.style.color = 'var(--ok)';
            resEl.textContent = `✅ 命中 (${Math.round(data.p.x)}, ${Math.round(data.p.y)}) · ${data.ms}ms`;
          } else {
            colorHitMarker = null;
            resEl.style.color = 'var(--err)';
            resEl.textContent = `❌ 未找到 (${data.ms}ms)`;
          }
          drawOverlay();
        } catch (_) {}
      }
    }

    function updateCropThumbCanvas(rect) {
      if (!screenPixelReady || !rect) return;
      const logical = getLogicalScreenSize();
      const sx = Math.max(0, Math.round((rect.x / logical.w) * offscreenCanvas.width));
      const sy = Math.max(0, Math.round((rect.y / logical.h) * offscreenCanvas.height));
      const sw = Math.max(1, Math.round((rect.w / logical.w) * offscreenCanvas.width));
      const sh = Math.max(1, Math.round((rect.h / logical.h) * offscreenCanvas.height));
      const tc = document.getElementById('cropThumbCanvas');
      const tctx = tc.getContext('2d');
      tctx.clearRect(0, 0, tc.width, tc.height);
      const scale = Math.min(tc.width / sw, tc.height / sh);
      const dw = Math.round(sw * scale), dh = Math.round(sh * scale);
      tctx.drawImage(offscreenCanvas, sx, sy, sw, sh, Math.floor((tc.width - dw)/2), Math.floor((tc.height - dh)/2), dw, dh);
    }

    async function saveCroppedTemplateNow() {
      if (!roiRect) { alert('请先点『🔲 框选/截小图』在左屏框选一个小图标区域'); return; }
      let name = (document.getElementById('inpTplName').value || '').trim();
      if (!name) name = `tpl_${Date.now() % 10000}.png`;
      if (!name.endsWith('.png')) name += '.png';
      const r = await fetch('/api/vision/crop-template', {
        method: 'POST', headers: {'Content-Type':'application/json'},
        body: JSON.stringify({ name, region: [roiRect.x, roiRect.y, roiRect.w, roiRect.h] })
      }).then(x => x.json());
      if (r.ok) {
        selectedTemplate = name;
        document.getElementById('imgTestRes').textContent = `✓ 已保存 ${name}`;
        await loadTemplateList();
        rebuildImageCode();
      }
    }

    function clearRoiSelection() {
      roiRect = null;
      cropPreviewRect = null;
      regionFetchActive = false;
      document.getElementById('roiInfo').textContent = '';
      document.getElementById('cropRectLabel').textContent = '左屏切『🔲 框选/截小图』拖拽框出小图标';
      const tc = document.getElementById('cropThumbCanvas');
      tc.getContext('2d').clearRect(0, 0, tc.width, tc.height);
      rebuildColorCode();
      rebuildImageCode();
      rebuildOcrCode();
      drawOverlay();
    }

    async function loadTemplateList() {
      try {
        const r = await fetch('/api/fs/list?dir=templates').then(x => x.json());
        templatesList = (r.files || []).filter(f => /\.(png|jpg|jpeg)$/i.test(f));
        if (!selectedTemplate && templatesList.length > 0) selectedTemplate = templatesList[0];
        const grid = document.getElementById('tplGrid');
        if (!templatesList.length) {
          grid.innerHTML = '<div style="color:var(--sub);font-size:11px;grid-column:1/-1;">暂无已保存模板</div>';
          return;
        }
        grid.innerHTML = templatesList.map(f => {
          const sel = (f === selectedTemplate) ? ' sel' : '';
          const safeAttr = escapeHtml(f);
          return `<div class="tpl-item${sel}" data-tpl="${safeAttr}" onclick="onSelectTemplate(this.dataset.tpl)">`
            + `<span style="overflow:hidden;text-overflow:ellipsis;white-space:nowrap;" title="${safeAttr}">🖼️ ${safeAttr}</span>`
            + `<span style="display:flex;gap:4px;flex-shrink:0;">`
            + `<span data-tpl="${safeAttr}" onclick="downloadTemplateFile(event, this.dataset.tpl)" title="下载此小图到电脑放入工程 images/ 目录" style="color:#58a6ff;padding:0 2px;">⬇</span>`
            + `<span data-tpl="${safeAttr}" onclick="deleteTemplateFile(event, this.dataset.tpl)" title="删除模板" style="color:var(--sub);padding:0 2px;">✕</span>`
            + `</span>`
            + `</div>`;
        }).join('');
        rebuildImageCode();
      } catch (_) {}
    }

    function downloadTemplateFile(evt, name) {
      evt.stopPropagation();
      if (!name) return;
      const a = document.createElement('a');
      a.href = '/api/fs/download?path=' + encodeURIComponent('templates/' + name);
      a.download = name;
      document.body.appendChild(a);
      a.click();
      a.remove();
    }

    function onSelectTemplate(name) {
      selectedTemplate = name;
      loadTemplateList();
      rebuildImageCode();
    }

    async function deleteTemplateFile(evt, name) {
      evt.stopPropagation();
      await fetch('/api/fs/delete?path=' + encodeURIComponent('templates/' + name), { method: 'POST' });
      if (selectedTemplate === name) selectedTemplate = '';
      loadTemplateList();
    }

    function rebuildImageCode() {
      const box = document.getElementById('imgCodeBox');
      const tpl = selectedTemplate || (document.getElementById('inpTplName').value || '').trim();
      if (!tpl) {
        box.value = '// 框选保存或点选上方任意 .png 模板生成找图代码';
        return;
      }
      const sim = Number(document.getElementById('imgSim').value || 0.82);
      const useReg = document.getElementById('chkImgRegion').checked && roiRect;
      const act = document.getElementById('selImgAction').value;
      const optsParts = [];
      if (sim !== 0.82) optsParts.push(`threshold: ${sim}`);
      if (useReg) optsParts.push(`region: [${roiRect.x}, ${roiRect.y}, ${roiRect.w}, ${roiRect.h}]`);
      const optsArg = optsParts.length ? `, { ${optsParts.join(', ')} }` : '';
      const qTpl = JSON.stringify(tpl);

      if (act === 'clickImageRandom') box.value = `clickImageRandom(${qTpl}, 3000${optsArg});`;
      else if (act === 'clickImage') box.value = `clickImage(${qTpl}, 3000${optsArg});`;
      else if (act === 'waitImage') box.value = `const hit = waitImage(${qTpl}, 5000${optsArg});`;
      else if (act === 'existsImage') box.value = `if (existsImage(${qTpl}${optsArg})) {\n  \n}`;
      else if (act === 'findAllImages') box.value = `const hits = findAllImages(${qTpl}${optsArg});\nlog("匹配数量:", hits.length);`;
    }

    async function testSelectedTemplateNow() {
      const tpl = selectedTemplate || (document.getElementById('inpTplName').value || '').trim();
      const resEl = document.getElementById('imgTestRes');
      if (!tpl) { resEl.textContent = '请先选择模板'; return; }
      const threshold = Number(document.getElementById('imgSim').value || 0.82);
      const useReg = document.getElementById('chkImgRegion').checked && roiRect;
      const payload = { template: tpl, threshold };
      if (useReg) payload.region = [roiRect.x, roiRect.y, roiRect.w, roiRect.h];
      const r = await fetch('/api/vision/find-image', {
        method:'POST', headers:{'Content-Type':'application/json'},
        body: JSON.stringify(payload)
      }).then(x => x.json());
      imageMatches = r.matches || [];
      drawOverlay();
      if (imageMatches.length > 0) {
        const m = imageMatches[0];
        resEl.style.color = 'var(--ok)';
        resEl.textContent = `✅ 命中 ${imageMatches.length} 处 (${Math.round(m.centerX)},${Math.round(m.centerY)}) 分数=${m.score} · ${r.costMs}ms`;
      } else {
        resEl.style.color = 'var(--err)';
        resEl.textContent = `❌ 未匹配 (${r.costMs}ms)`;
      }
    }

    // ==================== Tab 3: OCR 识字 & 跨分辨率手势生成 ====================
    async function runStudioOCR() {
      const useReg = document.getElementById('chkOcrRegion').checked && roiRect;
      const payload = useReg ? { region: [roiRect.x, roiRect.y, roiRect.w, roiRect.h] } : {};
      const r = await fetch('/api/ocr', {
        method:'POST', headers:{'Content-Type':'application/json'},
        body: JSON.stringify(payload)
      }).then(x => x.json());
      ocrItems = r.items || [];
      selectedOcrItem = ocrItems[0] || null;
      document.getElementById('ocrStatBadge').textContent = `共 ${ocrItems.length} 条 (${r.costMs}ms)`;
      renderOcrList();
      rebuildOcrCode();
      drawOverlay();
    }

    function renderOcrList() {
      const box = document.getElementById('ocrListBox');
      if (!ocrItems.length) {
        box.innerHTML = '<div style="color:var(--sub);padding:4px;">未识别到文字</div>';
        return;
      }
      box.innerHTML = ocrItems.map((it, i) => {
        const sel = (it === selectedOcrItem) ? ' sel' : '';
        const b = it.bounds || {};
        return `<div class="ocr-row${sel}" onclick="onSelectOcrItem(${i})">`
          + `<span style="color:#a5d6ff;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;">"${escapeHtml(it.text)}"</span>`
          + `<span style="color:var(--sub);flex-shrink:0;">(${Math.round(b.centerX||0)},${Math.round(b.centerY||0)}) ${Math.round((it.confidence||0)*100)}%</span>`
          + `</div>`;
      }).join('');
    }

    function onSelectOcrItem(idx) {
      selectedOcrItem = ocrItems[idx] || null;
      renderOcrList();
      rebuildOcrCode();
      drawOverlay();
    }

    function rebuildOcrCode() {
      const box = document.getElementById('ocrCodeBox');
      const act = document.getElementById('selOcrAction').value;
      const useReg = document.getElementById('chkOcrRegion').checked && roiRect;
      const regArg = useReg ? `[${roiRect.x}, ${roiRect.y}, ${roiRect.w}, ${roiRect.h}]` : '';

      if (act === 'ocrAll') {
        box.value = `const items = ocrAll(${regArg});\nlog("OCR结果:", items.map(x => x.text));`;
        return;
      }
      if (!selectedOcrItem) {
        box.value = '// 点击上方识别出的任意文字自动生成 OCR 代码';
        return;
      }
      const qTxt = JSON.stringify(selectedOcrItem.text);
      if (act === 'ocrClick') {
        box.value = regArg ? `ocrClick(${qTxt}, 3000, ${regArg});` : `ocrClick(${qTxt}, 3000);`;
      } else if (act === 'smartClick') {
        box.value = `smartClick(${qTxt}, 3000);`;
      } else if (act === 'ocrFind') {
        box.value = regArg ? `const hit = ocrFind(${qTxt}, 3000, ${regArg});` : `const hit = ocrFind(${qTxt}, 3000);`;
      }
    }

    function fmtCoord(x, y, useRel) {
      const logical = getLogicalScreenSize();
      if (!useRel) return `${Math.round(x)}, ${Math.round(y)}`;
      const rx = (x / logical.w).toFixed(3);
      const ry = (y / logical.h).toFixed(3);
      return `device.width * ${rx}, device.height * ${ry}`;
    }

    function rebuildGestureCode() {
      const box = document.getElementById('gestureCodeBox');
      const rel = document.getElementById('chkRelCoord').checked;
      const mode = document.getElementById('selGestureAction').value;
      const g = lastGesture;

      if (mode === 'doubleTap') {
        box.value = `doubleTap(${fmtCoord(g.x2, g.y2, rel)});`;
      } else if (mode === 'longClick' || ((mode === 'auto' || mode === 'raw') && g.type === 'long')) {
        box.value = `longClick(${fmtCoord(g.x2, g.y2, rel)}, ${Math.max(600, g.durationMs)});`;
      } else if (mode === 'dragSlider') {
        const dist = Math.max(40, Math.round(g.x2 - g.x1));
        const logical = getLogicalScreenSize();
        const distExpr = rel ? `device.width * ${(dist / logical.w).toFixed(3)}` : `${dist}`;
        box.value = `dragSlider(${fmtCoord(g.x1, g.y1, rel)}, ${distExpr});`;
      } else if (g.type === 'swipe') {
        box.value = (mode === 'raw')
          ? `swipe(${fmtCoord(g.x1, g.y1, rel)}, ${fmtCoord(g.x2, g.y2, rel)}, ${g.durationMs});`
          : `humanSwipe(${fmtCoord(g.x1, g.y1, rel)}, ${fmtCoord(g.x2, g.y2, rel)}, ${g.durationMs});`;
      } else {
        box.value = (mode === 'raw')
          ? `click(${fmtCoord(g.x2, g.y2, rel)});`
          : `humanTap(${fmtCoord(g.x2, g.y2, rel)});`;
      }
    }

    async function testSliderGapOnDevice() {
      const resEl = document.getElementById('sliderGapRes');
      resEl.textContent = '识别中...';
      const payload = {};
      if (roiRect && roiRect.w >= 60 && roiRect.h >= 36) {
        payload.region = [roiRect.x, roiRect.y, roiRect.w, roiRect.h];
      }
      try {
        const r = await fetch('/api/vision/slider-gap', {
          method: 'POST', headers: {'Content-Type': 'application/json'},
          body: JSON.stringify(payload)
        }).then(x => x.json());
        if (r.ok && r.gap) {
          sliderGapMarker = r.gap;
          resEl.style.color = 'var(--ok)';
          resEl.textContent = `✅ 缺口左缘 X=${r.gap.gapLeftX} 中心(${r.gap.x},${r.gap.y}) 置信=${Math.round(r.gap.confidence*100)}% · ${r.costMs}ms`;
          const regCode = payload.region ? `[${payload.region.join(', ')}]` : 'null';
          document.getElementById('gestureCodeBox').value =
            `const gap = findSliderGap(${regCode === 'null' ? '' : regCode});\nif (gap) {\n  log("缺口位置:", gap.gapLeftX, "置信度:", gap.confidence);\n  // 或直接一键拟人过滑块: solveSlider("滑块按钮选择器或小图.png", ${regCode});\n}`;
          drawOverlay();
        } else {
          sliderGapMarker = null;
          resEl.style.color = 'var(--err)';
          resEl.textContent = `❌ 未检出明显拼图凹槽 (${r.costMs || 0}ms)`;
          drawOverlay();
        }
      } catch (_) {
        resEl.textContent = '请求失败';
      }
    }

    // ==================== 智能语义动作连续录制器 ====================
    function toggleSmartRecording() {
      isSmartRecording = !isSmartRecording;
      const btn = document.getElementById('btnToggleRec');
      if (isSmartRecording) {
        lastRecordActionTs = Date.now();
        btn.textContent = '⏹ 停止录制';
        btn.className = 'xs ok';
        if (activeTab !== 'ocr') switchInspectorTab('ocr');
        setMode('control');
        refreshScreenOnlyManual();
      } else {
        btn.textContent = '🔴 开始录制';
        btn.className = 'xs danger';
      }
    }

    function flushSmartRecorderBox() {
      document.getElementById('recStepBadge').textContent = `${recordedLines.length} 步`;
      const box = document.getElementById('recCodeBox');
      box.value = recordedLines.length
        ? recordedLines.join('\n')
        : '// 点击『🔴 开始录制』后在左侧真机画面直接操作手机，自动录制成防风控 JS 脚本...';
      box.scrollTop = box.scrollHeight;
    }

    function maybeRecordElapsedDelay() {
      if (!document.getElementById('chkRecDelay').checked) {
        lastRecordActionTs = Date.now();
        return;
      }
      const now = Date.now();
      const gap = now - lastRecordActionTs;
      lastRecordActionTs = now;
      if (recordedLines.length > 0 && gap >= 550) {
        const clamped = Math.min(12000, gap);
        const lo = Math.max(350, Math.round((clamped * 0.82) / 50) * 50);
        const hi = Math.max(lo + 250, Math.round((clamped * 1.22) / 50) * 50);
        recordedLines.push(`sleepRandom(${lo}, ${hi});`);
      }
    }

    function inferUniqueSemanticTargetExpr(n) {
      if (!n || !document.getElementById('chkRecSemantic').checked) return null;
      const visPool = allNodes.filter(x => x.visible && x.width > 0 && x.height > 0);
      const id = (n.identifier || '').trim();
      if (id) {
        const idHits = visPool.filter(x => (x.identifier || '') === id);
        if (idHits.length === 1) return `{ id: ${JSON.stringify(id)} }`;
      }
      const txt = (n.text || n.label || n.title || '').trim();
      const txtLen = Array.from(txt).length;
      if (txt && txtLen >= 1 && txtLen <= 24) {
        const txtHits = visPool.filter(x => {
          const t = (x.text || x.label || x.title || x.value || '').trim();
          return t === txt || (x.label || '') === txt || (x.title || '') === txt;
        });
        if (txtHits.length === 1) return `{ text: ${JSON.stringify(txt)} }`;
        if (n.type) {
          const typedHits = txtHits.filter(x => x.type === n.type);
          if (typedHits.length === 1) return `{ type: ${JSON.stringify(n.type)}, text: ${JSON.stringify(txt)} }`;
        }
      }
      return null;
    }

    function recordTapStep(x, y, dur, hitNode) {
      maybeRecordElapsedDelay();
      const rel = document.getElementById('chkRelCoord').checked;
      if (dur > 450) {
        recordedLines.push(`longClick(${fmtCoord(x, y, rel)}, ${Math.max(600, dur)});`);
      } else {
        const semExpr = inferUniqueSemanticTargetExpr(hitNode);
        if (semExpr) {
          recordedLines.push(`humanTap(${semExpr}); // [${hitNode.type}] (${x},${y})`);
        } else {
          const comment = hitNode ? ` // [${hitNode.type}]` : '';
          recordedLines.push(`humanTap(${fmtCoord(x, y, rel)});${comment}`);
        }
      }
      flushSmartRecorderBox();
    }

    function recordSwipeStep(x1, y1, x2, y2, dur) {
      maybeRecordElapsedDelay();
      const rel = document.getElementById('chkRelCoord').checked;
      recordedLines.push(`humanSwipe(${fmtCoord(x1, y1, rel)}, ${fmtCoord(x2, y2, rel)}, ${dur});`);
      flushSmartRecorderBox();
    }

    function undoLastRecordedStep() {
      if (!recordedLines.length) return;
      recordedLines.pop();
      if (recordedLines.length && /^sleepRandom\(/.test(recordedLines[recordedLines.length - 1])) {
        recordedLines.pop();
      }
      flushSmartRecorderBox();
    }

    function clearRecordedSteps() {
      recordedLines = [];
      lastRecordActionTs = Date.now();
      flushSmartRecorderBox();
    }

    // ==================== 通用一键真机执行、复制与插入脚本（兼容 HTTP 非安全上下文回退） ====================
    function copyCodeFrom(boxId, btnId) {
      const el = document.getElementById(boxId);
      const code = (el.value !== undefined ? el.value : el.textContent).trim();
      if (!code) return;
      const markDone = (ok) => {
        if (!btnId) return;
        const btn = document.getElementById(btnId);
        if (!btn) return;
        const old = btn.textContent;
        btn.textContent = ok ? '✅ 已复制' : '❌ 复制失败';
        setTimeout(() => { btn.textContent = old; }, 1100);
      };
      const fallbackCopy = () => {
        try {
          const tmp = document.createElement('textarea');
          tmp.value = code;
          tmp.setAttribute('readonly', '');
          tmp.style.position = 'fixed';
          tmp.style.left = '-9999px';
          document.body.appendChild(tmp);
          tmp.select();
          const ok = document.execCommand('copy');
          document.body.removeChild(tmp);
          markDone(ok);
        } catch (_) {
          markDone(false);
        }
      };
      if (navigator.clipboard && window.isSecureContext) {
        navigator.clipboard.writeText(code).then(() => markDone(true)).catch(fallbackCopy);
      } else {
        fallbackCopy();
      }
    }

    function insertCodeFrom(boxId) {
      const el = document.getElementById(boxId);
      const code = (el.value !== undefined ? el.value : el.textContent).trim();
      if (!code || code.startsWith('//')) return;
      const ta = document.getElementById('codeEditor');
      const start = ta.selectionStart ?? ta.value.length;
      const end = ta.selectionEnd ?? ta.value.length;
      const prefix = (start > 0 && ta.value[start - 1] !== '\n') ? '\n' : '';
      ta.value = ta.value.slice(0, start) + prefix + code + '\n' + ta.value.slice(end);
      ta.focus();
    }

    async function execGeneratedCodeNow(boxId) {
      const el = document.getElementById(boxId);
      const code = (el.value !== undefined ? el.value : el.textContent).trim();
      if (!code || code.startsWith('//')) return;
      await fetch('/api/js/run', {
        method:'POST', headers:{'Content-Type':'application/json'},
        body: JSON.stringify({ name: 'inspector_test.js', code })
      });
      setTimeout(() => { fetchLogs(); refreshSnapshotAndTree(); }, 650);
    }

    async function pressKey(key) {
      if (isSmartRecording) {
        maybeRecordElapsedDelay();
        if (key === 'home') recordedLines.push('home();');
        else if (key === 'lock') recordedLines.push('lock();');
        else recordedLines.push(`gesture.pressKey(${JSON.stringify(key)});`);
        flushSmartRecorderBox();
      }
      await fetch('/api/action/key', { method:'POST', headers:{'Content-Type':'application/json'}, body:JSON.stringify({ key }) });
      setTimeout(() => isSmartRecording ? refreshSnapshotAndTree() : refreshScreenshotOnly(), 450);
    }

    async function sendQuickText() {
      const inp = document.getElementById('quickText');
      if (!inp.value) return;
      const val = inp.value;
      if (isSmartRecording) {
        maybeRecordElapsedDelay();
        recordedLines.push(`humanType(${JSON.stringify(val)});`);
        flushSmartRecorderBox();
      }
      await fetch('/api/action/text', { method:'POST', headers:{'Content-Type':'application/json'}, body:JSON.stringify({ text: val }) });
      inp.value = '';
      setTimeout(() => isSmartRecording ? refreshSnapshotAndTree() : refreshScreenshotOnly(), 400);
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
        body: JSON.stringify({ name, code: '// 新建自动化脚本\nstatus("Running");\nlog("开始运行:", getDeviceModel());\n' })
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
      const bid = prompt('输入要跨进程启动的 App 别名或包名 (如 com.apple.Preferences / com.zhiliaoapp.musically):', 'com.apple.Preferences');
      if (!bid) return;
      await fetch('/api/app/launch', { method:'POST', headers:{'Content-Type':'application/json'}, body:JSON.stringify({ bundleId: bid }) });
      setTimeout(refreshSnapshotAndTree, 1000);
    }

    async function clearLogs() {
      await fetch('/api/logs/clear', { method:'POST' });
      fetchLogs();
    }

    async function fetchLogs() {
      if (logsInFlight) return;
      logsInFlight = true;
      const ctrl = new AbortController();
      const timer = setTimeout(() => ctrl.abort(), 4000);
      try {
        const r = await fetch('/api/logs?limit=180', { signal: ctrl.signal }).then(x => x.json());
        const box = document.getElementById('logBox');
        const atBottom = (box.scrollHeight - box.scrollTop - box.clientHeight) < 40;
        box.innerHTML = (r.logs || []).map(x =>
          `<div class="log-${x.level}">[${escapeHtml(x.timestamp)}] [${x.level}] ${escapeHtml(x.message)}</div>`
        ).join('');
        if (atBottom) box.scrollTop = box.scrollHeight;
      } catch (e) {
      } finally {
        clearTimeout(timer);
        logsInFlight = false;
      }
    }

    function escapeHtml(s) {
      return String(s).replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
    }

    window.addEventListener('keydown', (e) => {
      if ((e.ctrlKey || e.metaKey) && e.key === 'Enter') { e.preventDefault(); runEditorCode(); }
      if ((e.ctrlKey || e.metaKey) && e.key.toLowerCase() === 's') { e.preventDefault(); saveCurrentScript(); }
    });

    fetchStatus(); loadScripts(); fetchLogs();
    setTimeout(refreshScreenOnlyManual, 150);
    setInterval(fetchLogs, 1500);
    setInterval(fetchStatus, 3000);
  </script>
</body>
</html>
"""#
}
