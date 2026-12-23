//
//  NodeSelector.swift
//  iAutoJS v0.4.0 原生节点模型、链式选择器、零阻塞坐标映射器与 90ms 动作感知/withSnapshot 锁帧节点缓存
//

import CoreGraphics
import Foundation
import UIKit

/// 屏幕逻辑点矩形 (单位：pt)
struct NodeRect: Codable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double

    var centerX: Double { x + width / 2.0 }
    var centerY: Double { y + height / 2.0 }
    var isEmpty: Bool { width <= 0 || height <= 0 }

    func isInside(_ container: NodeRect) -> Bool {
        x >= container.x &&
        y >= container.y &&
        (x + width) <= (container.x + container.width) &&
        (y + height) <= (container.y + container.height)
    }

    /// 自动识别 0.0~1.0 跨机型归一化比例范围并换算为当前真机屏幕逻辑 pt（若本身 >1.0 则直接按逻辑 pt 返回）
    func resolvedForScreen(width screenW: Double, height screenH: Double) -> NodeRect {
        let sw = max(280.0, screenW)
        let sh = max(280.0, screenH)
        let isNorm = (
            x >= 0.0 && y >= 0.0 && width > 0.0 && height > 0.0 &&
            x <= 1.02 && y <= 1.02 && width <= 1.05 && height <= 1.05 &&
            (x + width) <= 1.15 && (y + height) <= 1.15
        )
        if isNorm {
            return NodeRect(x: x * sw, y: y * sh, width: width * sw, height: height * sh)
        }
        return self
    }

    /// 智能容差区域归属判定（兼顾苹果 7 16:9 与 16 Pro Max 19.5:9 跨机型比例缩放后的边缘微偏，剔除占满全屏 >=88% 的透明背景壳）
    func matchesRegion(_ container: NodeRect, screenWidth: Double, screenHeight: Double, tolerancePt: Double = 5.0) -> Bool {
        guard !isEmpty, !container.isEmpty else { return false }
        let screenArea = max(1.0, screenWidth * screenHeight)
        let myArea = width * height
        let targetArea = max(1.0, container.width * container.height)
        if myArea >= screenArea * 0.88 && targetArea < screenArea * 0.82 {
            return false
        }
        let tx0 = container.x - tolerancePt
        let ty0 = container.y - tolerancePt
        let tx1 = container.x + container.width + tolerancePt
        let ty1 = container.y + container.height + tolerancePt

        if x >= tx0 && y >= ty0 && (x + width) <= tx1 && (y + height) <= ty1 {
            return true
        }
        let cx = centerX, cy = centerY
        if cx >= tx0 && cx <= tx1 && cy >= ty0 && cy <= ty1 && myArea <= targetArea * 2.6 {
            return true
        }
        let ix0 = max(tx0, x)
        let iy0 = max(ty0, y)
        let ix1 = min(tx1, x + width)
        let iy1 = min(ty1, y + height)
        if ix1 > ix0 && iy1 > iy0 {
            let interArea = (ix1 - ix0) * (iy1 - iy0)
            if interArea >= myArea * 0.45 && myArea <= targetArea * 2.6 {
                return true
            }
        }
        return false
    }

    func containsPoint(px: Double, py: Double) -> Bool {
        px >= x && px <= (x + width) && py >= y && py <= (y + height)
    }

    func intersects(width screenW: Double, height screenH: Double) -> Bool {
        guard !isEmpty else { return false }
        return (x + width) > 0 && x < screenW && (y + height) > 0 && y < screenH
    }

    func toDictionary() -> [String: Any] {
        [
            "x": x,
            "y": y,
            "width": width,
            "height": height,
            "centerX": centerX,
            "centerY": centerY
        ]
    }
}

/// 统一原生无障碍节点模型（对应 iauto.d.ts 中的 UINodeObject）
struct UINode: Identifiable, Codable {
    let uid: String
    let parentUid: String
    let childUids: [String]
    let type: String
    let identifier: String
    let label: String
    let title: String
    let value: String
    let bounds: NodeRect
    let depth: Int
    let visible: Bool
    let enabled: Bool
    let selected: Bool
    let process: String

    var id: String { uid }

    /// 合并显示文本（优先 label，其次 title，最后 value）
    var text: String {
        if !label.isEmpty { return label }
        if !title.isEmpty { return title }
        return value
    }

    func toDictionary() -> [String: Any] {
        [
            "uid": uid,
            "parentUid": parentUid,
            "childUids": childUids,
            "type": type,
            "identifier": identifier,
            "label": label,
            "title": title,
            "text": text,
            "value": value,
            "x": bounds.x,
            "y": bounds.y,
            "width": bounds.width,
            "height": bounds.height,
            "bounds": bounds.toDictionary(),
            "depth": depth,
            "visible": visible,
            "enabled": enabled,
            "selected": selected,
            "process": process
        ]
    }
}

/// 统一坐标映射器（基于 DeviceMetricsCache 原子快照，100% 零 DispatchQueue.main.sync 死锁）
struct CoordinateMapper {
    let screenWidthPt: Double
    let screenHeightPt: Double
    let scale: Double

    var pixelWidth: Int { Int((screenWidthPt * scale).rounded()) }
    var pixelHeight: Int { Int((screenHeightPt * scale).rounded()) }

    static func current() -> CoordinateMapper {
        let snap = DeviceMetricsCache.shared.snapshot
        var widthPt = snap.widthPt
        var heightPt = snap.heightPt
        let fgSize = SelfRunnerBridge.currentActiveForegroundScreenSizePt()
        if fgSize.width >= 200.0 && fgSize.height >= 200.0 {
            widthPt = Double(fgSize.width)
            heightPt = Double(fgSize.height)
        }
        return CoordinateMapper(
            screenWidthPt: widthPt,
            screenHeightPt: heightPt,
            scale: snap.scale
        )
    }

    /// 归一化坐标 (0~1) -> 逻辑点 (pt)
    func normToPt(nx: Double, ny: Double) -> CGPoint {
        let clampedX = min(max(nx, 0.0), 1.0)
        let clampedY = min(max(ny, 0.0), 1.0)
        return CGPoint(x: clampedX * screenWidthPt, y: clampedY * screenHeightPt)
    }

    /// 物理像素 (px) -> 逻辑点 (pt)
    func pixelToPt(px: Double, py: Double) -> CGPoint {
        guard scale > 0 else { return CGPoint(x: px, y: py) }
        return CGPoint(x: px / scale, y: py / scale)
    }

    /// 逻辑点 (pt) -> 物理像素 (px)
    func ptToPixel(x: Double, y: Double) -> CGPoint {
        CGPoint(x: x * scale, y: y * scale)
    }
}

/// 线程局部 withSnapshot 节点帧容器（彻底隔离主脚本与 threads.start 子线程的锁帧快照）
private final class ThreadLockedNodeFrame: NSObject {
    var depthCount: Int = 0
    var nodes: [UINode] = []
    var visibleNodes: [UINode] = []
    var capturedMaxDepth: Int = 0
    var capturedIncludeSB: Bool = false

    func clearFrameKeepDepth() {
        nodes.removeAll()
        visibleNodes.removeAll()
        capturedMaxDepth = 0
        capturedIncludeSB = false
    }
}

/// 原生节点树全局裁剪参数与 90ms 动作感知微缓存 + withSnapshot 线程局部锁帧管理器
final class NodeSnapshotCache {
    static let shared = NodeSnapshotCache()
    private static let tlsFrameKey = "com.iautojs.tls.nodeLockedFrame"

    private let lock = NSLock()
    private var defaultMaxDepth: Int = 28
    private var defaultMaxNodes: Int = 800
    private var defaultMaxChildren: Int = 80
    private var defaultIncludeSpringBoard: Bool = true
    private var defaultWaitForQuiescence: Bool = false
    private var defaultSnapshotTimeoutMs: Int = 3000

    private var cachedNodes: [UINode] = []
    private var cachedVisibleNodes: [UINode] = []
    private var cachedTimestamp: TimeInterval = 0
    private var cachedDepth: Int = 0
    private var cachedIncludeSB: Bool = false

    /// 极短微缓存窗口：消除同一 JS 判断语句连续多次 exists/findOne 造成的重复 AX IPC
    private let microCacheTTL: TimeInterval = 0.090

    private init() {
        MemoryAndDeviceMonitor.shared.registerCachePurgeHook { [weak self] in
            self?.invalidate(forceEvenIfLocked: false)
        }
    }

    private static func currentThreadFrame(createIfMissing: Bool) -> ThreadLockedNodeFrame? {
        let dict = Thread.current.threadDictionary
        if let existing = dict[tlsFrameKey] as? ThreadLockedNodeFrame {
            return existing
        }
        guard createIfMissing else { return nil }
        let created = ThreadLockedNodeFrame()
        dict[tlsFrameKey] = created
        return created
    }

    func updateTreeOptions(maxDepth: Int?, maxNodes: Int?, maxChildren: Int?, includeSpringBoard: Bool?) {
        if let tls = Self.currentThreadFrame(createIfMissing: false) {
            tls.clearFrameKeepDepth()
        }
        lock.lock()
        if let d = maxDepth, d >= 1 { defaultMaxDepth = min(64, d) }
        if let n = maxNodes, n >= 20 { defaultMaxNodes = min(3000, n) }
        if let c = maxChildren, c >= 5 { defaultMaxChildren = min(500, c) }
        if let sb = includeSpringBoard { defaultIncludeSpringBoard = sb }
        cachedNodes.removeAll()
        cachedVisibleNodes.removeAll()
        cachedTimestamp = 0
        lock.unlock()
    }

    func updateDriverSettings(
        maxDepth: Int?,
        maxNodes: Int?,
        maxChildren: Int?,
        includeSpringBoard: Bool?,
        waitForQuiescence: Bool?,
        snapshotTimeoutMs: Int?
    ) -> [String: Any] {
        updateTreeOptions(maxDepth: maxDepth, maxNodes: maxNodes, maxChildren: maxChildren, includeSpringBoard: includeSpringBoard)
        lock.lock()
        if let q = waitForQuiescence { defaultWaitForQuiescence = q }
        if let t = snapshotTimeoutMs, t >= 300 { defaultSnapshotTimeoutMs = min(15000, t) }
        let appliedQ = defaultWaitForQuiescence
        let appliedT = defaultSnapshotTimeoutMs
        let res: [String: Any] = [
            "maxDepth": defaultMaxDepth,
            "maxNodes": defaultMaxNodes,
            "maxChildren": defaultMaxChildren,
            "includeSpringBoard": defaultIncludeSpringBoard,
            "waitForQuiescence": appliedQ,
            "snapshotTimeoutMs": appliedT
        ]
        lock.unlock()
        SelfRunnerBridge.applyAXDriverSettings(waitForQuiescence: appliedQ, snapshotTimeoutMs: appliedT)
        return res
    }

    func currentDriverSettings() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        return [
            "maxDepth": defaultMaxDepth,
            "maxNodes": defaultMaxNodes,
            "maxChildren": defaultMaxChildren,
            "includeSpringBoard": defaultIncludeSpringBoard,
            "waitForQuiescence": defaultWaitForQuiescence,
            "snapshotTimeoutMs": defaultSnapshotTimeoutMs
        ]
    }

    func currentTreeOptions() -> (maxDepth: Int, maxNodes: Int, maxChildren: Int, includeSpringBoard: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (defaultMaxDepth, defaultMaxNodes, defaultMaxChildren, defaultIncludeSpringBoard)
    }

    /// 进入 withSnapshot 锁帧区间：按当前线程 TLS 独立计数并冻结当前线程专属快照
    func lockSnapshot() {
        if let tls = Self.currentThreadFrame(createIfMissing: true) {
            tls.depthCount += 1
        }
    }

    /// 退出 withSnapshot 锁帧区间
    func unlockSnapshot() {
        guard let tls = Self.currentThreadFrame(createIfMissing: false) else { return }
        if tls.depthCount <= 1 {
            tls.depthCount = 0
            tls.clearFrameKeepDepth()
            Thread.current.threadDictionary.removeObject(forKey: Self.tlsFrameKey)
        } else {
            tls.depthCount -= 1
        }
    }

    func resetAllLocks() {
        Thread.current.threadDictionary.removeObject(forKey: Self.tlsFrameKey)
        lock.lock()
        cachedNodes.removeAll()
        cachedVisibleNodes.removeAll()
        cachedTimestamp = 0
        lock.unlock()
    }

    /// 任何点击、滑动、输入、按键、切 App 动作触发时立即失效缓存，杜绝脏读旧界面
    func invalidate(forceEvenIfLocked: Bool = false) {
        if forceEvenIfLocked, let tls = Self.currentThreadFrame(createIfMissing: false) {
            tls.clearFrameKeepDepth()
        }
        lock.lock()
        cachedNodes.removeAll()
        cachedVisibleNodes.removeAll()
        cachedTimestamp = 0
        lock.unlock()
    }

    /// 当前线程是否正处于 withSnapshot 锁帧且已持有有效全树快照
    func hasLockedThreadSnapshot() -> Bool {
        if let tls = Self.currentThreadFrame(createIfMissing: false), tls.depthCount > 0, !tls.nodes.isEmpty {
            return true
        }
        return false
    }

    func readCachedIfValid(requiredDepth: Int, includeSpringBoard: Bool, visibleOnly: Bool = false) -> [UINode]? {
        if let tls = Self.currentThreadFrame(createIfMissing: false), tls.depthCount > 0 {
            if !tls.nodes.isEmpty,
               tls.capturedMaxDepth >= requiredDepth,
               (!includeSpringBoard || tls.capturedIncludeSB) {
                return visibleOnly ? tls.visibleNodes : tls.nodes
            }
        }

        lock.lock()
        defer { lock.unlock() }
        guard !cachedNodes.isEmpty else { return nil }
        guard cachedDepth >= requiredDepth else { return nil }
        if includeSpringBoard && !cachedIncludeSB { return nil }

        let age = ProcessInfo.processInfo.systemUptime - cachedTimestamp
        if age >= 0 && age <= microCacheTTL {
            return visibleOnly ? cachedVisibleNodes : cachedNodes
        }
        return nil
    }

    func storeSnapshot(_ nodes: [UINode], depth: Int, includeSpringBoard: Bool) {
        guard !nodes.isEmpty else { return }
        let vis = nodes.filter { $0.visible }
        if let tls = Self.currentThreadFrame(createIfMissing: false), tls.depthCount > 0 {
            tls.nodes = nodes
            tls.visibleNodes = vis
            tls.capturedMaxDepth = depth
            tls.capturedIncludeSB = includeSpringBoard
        }
        lock.lock()
        cachedNodes = nodes
        cachedVisibleNodes = vis
        cachedDepth = depth
        cachedIncludeSB = includeSpringBoard
        cachedTimestamp = ProcessInfo.processInfo.systemUptime
        lock.unlock()
    }
}

/// 链式原生节点查询条件（在原生 Swift 层求值，避免全量 XML 序列化开销）
final class NodeQuery {
    var elementType: String?
    var textExact: String?
    var textContainsStr: String?
    var textRegex: NSRegularExpression?
    var labelExact: String?
    var labelContainsStr: String?
    var titleExact: String?
    var titleContainsStr: String?
    var valueExact: String?
    var valueContainsStr: String?
    var idExact: String?
    var idContainsStr: String?
    var depthExact: Int?
    var processExact: String?
    var visibleFilter: Bool? = true
    var skipOffscreen: Bool = true
    var enabledFilter: Bool?
    var selectedFilter: Bool?
    var boundsContainer: NodeRect?
    var maxDepthValue: Int = NodeSnapshotCache.shared.currentTreeOptions().maxDepth
    var includeSystemAlertsValue: Bool = NodeSnapshotCache.shared.currentTreeOptions().includeSpringBoard

    func matches(_ node: UINode, screenWidth: Double, screenHeight: Double) -> Bool {
        if node.depth > maxDepthValue { return false }
        if let d = depthExact, node.depth != d { return false }
        if !includeSystemAlertsValue && node.process == "SpringBoard" { return false }
        if let proc = processExact, !proc.isEmpty, node.process != proc { return false }
        if let v = visibleFilter, node.visible != v { return false }
        if skipOffscreen && !node.bounds.intersects(width: screenWidth, height: screenHeight) {
            return false
        }
        if let e = enabledFilter, node.enabled != e { return false }
        if let s = selectedFilter, node.selected != s { return false }
        if let t = elementType, !t.isEmpty, node.type != t { return false }
        if let idE = idExact, node.identifier != idE { return false }
        if let idC = idContainsStr, !node.identifier.contains(idC) { return false }
        if let lbE = labelExact, node.label != lbE { return false }
        if let lbC = labelContainsStr, !node.label.contains(lbC) { return false }
        if let ttE = titleExact, node.title != ttE { return false }
        if let ttC = titleContainsStr, !node.title.contains(ttC) { return false }
        if let valE = valueExact, node.value != valE { return false }
        if let valC = valueContainsStr, !node.value.contains(valC) { return false }

        let combined = node.text
        if let tx = textExact {
            let hit = (combined == tx || node.label == tx || node.title == tx || node.value == tx)
            if !hit { return false }
        }
        if let tc = textContainsStr {
            let hit = (combined.contains(tc) || node.label.contains(tc) || node.title.contains(tc) || node.value.contains(tc))
            if !hit { return false }
        }
        if let rx = textRegex {
            let candidates = [combined, node.label, node.title, node.value]
            let hit = candidates.contains { str in
                guard !str.isEmpty else { return false }
                let range = NSRange(str.startIndex..<str.endIndex, in: str)
                return rx.firstMatch(in: str, options: [], range: range) != nil
            }
            if !hit { return false }
        }
        if let rect = boundsContainer {
            let resolvedRect = rect.resolvedForScreen(width: screenWidth, height: screenHeight)
            if !node.bounds.matchesRegion(resolvedRect, screenWidth: screenWidth, screenHeight: screenHeight) {
                return false
            }
        }
        return true
    }

    func filter(_ nodes: [UINode], mapper: CoordinateMapper) -> [UINode] {
        nodes.filter { matches($0, screenWidth: mapper.screenWidthPt, screenHeight: mapper.screenHeightPt) }
    }
}

/// 跨版本自动化驱动抽象接口
protocol AutomationDriver: AnyObject {
    var name: String { get }
    var isActive: Bool { get }
    var supportsNodeTree: Bool { get }

    func snapshotNodes(maxDepth: Int, includeSpringBoard: Bool, visibleOnly: Bool) -> [UINode]
    func snapshotNodesInRegion(_ rect: NodeRect, maxNodes: Int, visibleOnly: Bool) -> [UINode]
    func snapshotNodesAtPoints(_ points: [[Double]], maxLocalDepth: Int) -> (nodes: [UINode], pointHits: [[String: Any]])
    func tap(x: Double, y: Double, durationMs: Int) -> Bool
    func swipe(x1: Double, y1: Double, x2: Double, y2: Double, durationMs: Int) -> Bool
    func swipePath(points: [[Double]], durationMs: Int) -> Bool
    func multiTouch(paths: [[[Double]]], durationMs: Int) -> Bool
    func performSemanticClick(nodeUid: String) -> Bool
    func inputText(_ text: String) -> Bool
    func pressKey(_ key: String) -> Bool
    func launchApp(bundleId: String) -> Bool
    func terminateApp(bundleId: String) -> Bool
    func openURL(_ urlString: String) -> Bool
    func currentBundleId() -> String
    func currentAppInfo() -> [String: Any]
}

/// 默认未激活占位驱动（绝不伪造成功；激活后由真实驱动替换）
final class InactiveProbeDriver: AutomationDriver {
    let name = "InactiveProbeDriver (未激活)"
    let isActive = false
    let supportsNodeTree = false

    func snapshotNodes(maxDepth: Int, includeSpringBoard: Bool, visibleOnly: Bool) -> [UINode] {
        []
    }

    func snapshotNodesInRegion(_ rect: NodeRect, maxNodes: Int, visibleOnly: Bool) -> [UINode] {
        []
    }

    func snapshotNodesAtPoints(_ points: [[Double]], maxLocalDepth: Int) -> (nodes: [UINode], pointHits: [[String: Any]]) {
        ([], [])
    }

    func tap(x: Double, y: Double, durationMs: Int) -> Bool {
        LogStore.shared.warn("驱动未激活，忽略 tap(\(Int(x)), \(Int(y)))")
        return false
    }

    func swipe(x1: Double, y1: Double, x2: Double, y2: Double, durationMs: Int) -> Bool {
        LogStore.shared.warn("驱动未激活，忽略 swipe")
        return false
    }

    func swipePath(points: [[Double]], durationMs: Int) -> Bool {
        LogStore.shared.warn("驱动未激活，忽略 swipePath")
        return false
    }

    func multiTouch(paths: [[[Double]]], durationMs: Int) -> Bool {
        LogStore.shared.warn("驱动未激活，忽略 multiTouch")
        return false
    }

    func performSemanticClick(nodeUid: String) -> Bool {
        LogStore.shared.warn("驱动未激活，忽略 performClick(\(nodeUid))")
        return false
    }

    func inputText(_ text: String) -> Bool {
        LogStore.shared.warn("驱动未激活，忽略 inputText")
        return false
    }

    func pressKey(_ key: String) -> Bool {
        LogStore.shared.warn("驱动未激活，忽略 pressKey(\(key))")
        return false
    }

    func launchApp(bundleId: String) -> Bool {
        LogStore.shared.warn("驱动未激活，忽略 launchApp(\(bundleId))")
        return false
    }

    func terminateApp(bundleId: String) -> Bool {
        LogStore.shared.warn("驱动未激活，忽略 terminateApp(\(bundleId))")
        return false
    }

    func openURL(_ urlString: String) -> Bool {
        VisionEngine.invalidateLiveCachesOnAction()
        let res = SelfRunnerBridge.openURL(urlString)
        return (res["ok"] as? Bool) ?? false
    }

    func currentBundleId() -> String {
        Bundle.main.bundleIdentifier ?? "com.iautojs.runner"
    }

    func currentAppInfo() -> [String: Any] {
        let bid = currentBundleId()
        return ["bundleId": bid, "name": "iAutoJS", "pid": Int(SelfRunnerBridge.currentProcessID())]
    }
}

/// 真实 Self-Runner 驱动（进程内直调 XCAXClient_iOS 原生节点树 + XCPointerEventPath 触控/文本合成）
final class SelfRunnerDriver: AutomationDriver {
    let name = "SelfRunnerDriver (XCTest 进程内直调)"
    private let activeLock = NSLock()
    private var _isActive: Bool = true
    var isActive: Bool {
        activeLock.lock()
        defer { activeLock.unlock() }
        return _isActive
    }
    var onAuthorizationLost: (() -> Void)?
    let supportsNodeTree: Bool = true

    func markUnauthorized() {
        activeLock.lock()
        let changed = _isActive
        _isActive = false
        activeLock.unlock()
        if changed {
            onAuthorizationLost?()
        }
    }

    private func checkAuthorizationLostIfNeeded() {
        if SelfRunnerBridge.consumeAuthorizationLostFlag() {
            markUnauthorized()
        }
    }

    private func invalidateLiveCachesBeforeMutation() {
        NodeSnapshotCache.shared.invalidate(forceEvenIfLocked: true)
        VisionEngine.invalidateLiveCachesOnAction()
    }

    private static func parseRawNodeDictionaries(_ rawList: [[String: Any]]) -> [UINode] {
        var out: [UINode] = []
        out.reserveCapacity(rawList.count)
        for item in rawList {
            let visible = (item["visible"] as? Bool) ?? true
            let rect = NodeRect(
                x: (item["x"] as? Double) ?? 0,
                y: (item["y"] as? Double) ?? 0,
                width: (item["width"] as? Double) ?? 0,
                height: (item["height"] as? Double) ?? 0
            )
            let childUids = (item["childUids"] as? [String]) ?? []
            out.append(UINode(
                uid: (item["uid"] as? String) ?? "",
                parentUid: (item["parentUid"] as? String) ?? "",
                childUids: childUids,
                type: (item["type"] as? String) ?? "Other",
                identifier: (item["identifier"] as? String) ?? "",
                label: (item["label"] as? String) ?? "",
                title: (item["title"] as? String) ?? "",
                value: (item["value"] as? String) ?? "",
                bounds: rect,
                depth: (item["depth"] as? Int) ?? 0,
                visible: visible,
                enabled: (item["enabled"] as? Bool) ?? true,
                selected: (item["selected"] as? Bool) ?? false,
                process: (item["process"] as? String) ?? ""
            ))
        }
        return out
    }

    func snapshotNodes(maxDepth: Int, includeSpringBoard: Bool, visibleOnly: Bool) -> [UINode] {
        if let hit = NodeSnapshotCache.shared.readCachedIfValid(
            requiredDepth: maxDepth,
            includeSpringBoard: includeSpringBoard,
            visibleOnly: visibleOnly
        ) {
            return hit
        }

        return autoreleasepool {
            let opts = NodeSnapshotCache.shared.currentTreeOptions()
            let res = SelfRunnerBridge.dumpForegroundNodes(
                maxDepth: maxDepth,
                maxNodes: opts.maxNodes,
                maxChildren: opts.maxChildren,
                includeSpringBoard: includeSpringBoard
            )
            guard let rawList = res["nodes"] as? [[String: Any]] else {
                checkAuthorizationLostIfNeeded()
                return []
            }
            checkAuthorizationLostIfNeeded()
            let out = Self.parseRawNodeDictionaries(rawList)
            NodeSnapshotCache.shared.storeSnapshot(out, depth: maxDepth, includeSpringBoard: includeSpringBoard)
            return visibleOnly ? out.filter { $0.visible } : out
        }
    }

    func snapshotNodesInRegion(_ rect: NodeRect, maxNodes: Int = 260, visibleOnly: Bool = true) -> [UINode] {
        return autoreleasepool {
            let res = SelfRunnerBridge.dumpNodesInRegion(
                x: rect.x,
                y: rect.y,
                width: rect.width,
                height: rect.height,
                maxNodes: maxNodes
            )
            checkAuthorizationLostIfNeeded()
            guard let rawList = res["nodes"] as? [[String: Any]] else {
                return []
            }
            let out = Self.parseRawNodeDictionaries(rawList)
            return visibleOnly ? out.filter { $0.visible } : out
        }
    }

    func snapshotNodesAtPoints(_ points: [[Double]], maxLocalDepth: Int = 4) -> (nodes: [UINode], pointHits: [[String: Any]]) {
        guard !points.isEmpty else { return ([], []) }
        return autoreleasepool {
            let nsPoints = points.map { $0.map { NSNumber(value: $0) } }
            let res = SelfRunnerBridge.dumpNodes(atPoints: nsPoints, maxLocalDepth: maxLocalDepth)
            checkAuthorizationLostIfNeeded()
            let rawList = (res["nodes"] as? [[String: Any]]) ?? []
            let rawHits = (res["pointHits"] as? [[String: Any]]) ?? []
            let out = Self.parseRawNodeDictionaries(rawList)
            return (out, rawHits)
        }
    }

    func tap(x: Double, y: Double, durationMs: Int) -> Bool {
        invalidateLiveCachesBeforeMutation()
        let res = SelfRunnerBridge.synthesizeTap(x: x, y: y, durationMs: durationMs)
        let ok = (res["ok"] as? Bool) ?? false
        if !ok {
            let err = (res["error"] as? String) ?? (res["message"] as? String) ?? "未知错误"
            LogStore.shared.error("SelfRunner tap(\(Int(x)), \(Int(y))) 失败: \(err)")
        }
        return ok
    }

    func swipe(x1: Double, y1: Double, x2: Double, y2: Double, durationMs: Int) -> Bool {
        invalidateLiveCachesBeforeMutation()
        let res = SelfRunnerBridge.synthesizeSwipe(x1: x1, y1: y1, x2: x2, y2: y2, durationMs: durationMs)
        let ok = (res["ok"] as? Bool) ?? false
        if !ok {
            let err = (res["error"] as? String) ?? (res["message"] as? String) ?? "未知错误"
            LogStore.shared.error("SelfRunner swipe 失败: \(err)")
        }
        return ok
    }

    func swipePath(points: [[Double]], durationMs: Int) -> Bool {
        invalidateLiveCachesBeforeMutation()
        let nsPoints = points.map { $0.map { NSNumber(value: $0) } }
        let res = SelfRunnerBridge.synthesizeSwipePath(points: nsPoints, durationMs: durationMs)
        let ok = (res["ok"] as? Bool) ?? false
        if !ok {
            let err = (res["error"] as? String) ?? (res["message"] as? String) ?? "未知错误"
            LogStore.shared.error("SelfRunner swipePath 失败: \(err)")
        }
        return ok
    }

    func multiTouch(paths: [[[Double]]], durationMs: Int) -> Bool {
        invalidateLiveCachesBeforeMutation()
        let nsPaths = paths.map { finger in finger.map { $0.map { NSNumber(value: $0) } } }
        let res = SelfRunnerBridge.synthesizeMultiTouch(paths: nsPaths, durationMs: durationMs)
        let ok = (res["ok"] as? Bool) ?? false
        if !ok {
            let err = (res["error"] as? String) ?? (res["message"] as? String) ?? "未知错误"
            LogStore.shared.error("SelfRunner multiTouch 失败: \(err)")
        }
        return ok
    }

    func performSemanticClick(nodeUid: String) -> Bool {
        invalidateLiveCachesBeforeMutation()
        let res = SelfRunnerBridge.performSemanticClick(nodeUID: nodeUid)
        let ok = (res["ok"] as? Bool) ?? false
        if !ok {
            let err = (res["error"] as? String) ?? (res["message"] as? String) ?? "AXPress 未命中"
            LogStore.shared.warn("performClick(\(nodeUid)) 返回 false: \(err)")
        }
        return ok
    }

    func inputText(_ text: String) -> Bool {
        invalidateLiveCachesBeforeMutation()
        let res = SelfRunnerBridge.synthesizeInputText(text)
        let ok = (res["ok"] as? Bool) ?? false
        if !ok {
            let err = (res["error"] as? String) ?? (res["message"] as? String) ?? "输入失败"
            LogStore.shared.error("inputText 失败: \(err)")
        }
        return ok
    }

    func pressKey(_ key: String) -> Bool {
        invalidateLiveCachesBeforeMutation()
        let res = SelfRunnerBridge.pressHardwareButton(named: key)
        return (res["ok"] as? Bool) ?? false
    }

    func launchApp(bundleId: String) -> Bool {
        invalidateLiveCachesBeforeMutation()
        let res = SelfRunnerBridge.launchApplication(bundleID: bundleId)
        let ok = (res["ok"] as? Bool) ?? false
        if !ok {
            let err = (res["error"] as? String) ?? (res["message"] as? String) ?? "启动失败"
            LogStore.shared.error("launchApp(\(bundleId)) 失败: \(err)")
        }
        return ok
    }

    func terminateApp(bundleId: String) -> Bool {
        invalidateLiveCachesBeforeMutation()
        let res = SelfRunnerBridge.terminateApplication(bundleID: bundleId)
        let ok = (res["ok"] as? Bool) ?? false
        if !ok {
            let err = (res["error"] as? String) ?? (res["message"] as? String) ?? "终止失败"
            LogStore.shared.warn("terminateApp(\(bundleId)) 返回 false: \(err)")
        }
        return ok
    }

    func openURL(_ urlString: String) -> Bool {
        invalidateLiveCachesBeforeMutation()
        let res = SelfRunnerBridge.openURL(urlString)
        return (res["ok"] as? Bool) ?? false
    }

    func currentBundleId() -> String {
        SelfRunnerBridge.foregroundApplicationSummary()
    }

    func currentAppInfo() -> [String: Any] {
        SelfRunnerBridge.foregroundApplicationInfo()
    }
}
