//
//  JSRuntime.swift
//  iAutoJS v0.5.0 基于系统 JavaScriptCore 的高性能隔离式脚本运行时
//  （会话隔离、真·原生独立 VM 多线程 threads.*、加密脚本包内存模块加载、跨 App 手机弹窗 Toast、VPN/二维码/画面防卡死指纹与内存自愈）
//

import Combine
import Foundation
import JavaScriptCore
import UIKit

/// 从 JSContext.currentArguments() 安全解析多参数与可选参数的工具集（彻底规避 JSExport 多参驼峰改名问题）
private enum JSArgs {
    static func all() -> [JSValue] {
        (JSContext.currentArguments() as? [JSValue]) ?? []
    }

    static func value(at index: Int) -> JSValue? {
        let args = all()
        guard index < args.count else { return nil }
        let v = args[index]
        return (v.isUndefined || v.isNull) ? nil : v
    }

    /// 保留 JS 的 null 语义（仅过滤越界与 undefined），根治 storage.get/set(null) 与 http.postJSON(null) 折叠异常
    static func rawValue(at index: Int) -> JSValue? {
        let args = all()
        guard index < args.count else { return nil }
        let v = args[index]
        return v.isUndefined ? nil : v
    }

    static func string(at index: Int, default defaultValue: String = "") -> String {
        guard let v = value(at: index) else { return defaultValue }
        return v.toString() ?? defaultValue
    }

    static func optString(at index: Int) -> String? {
        guard let v = value(at: index) else { return nil }
        return v.toString()
    }

    static func double(at index: Int, default defaultValue: Double = 0.0) -> Double {
        guard let v = value(at: index) else { return defaultValue }
        let d = v.toDouble()
        return d.isNaN ? defaultValue : d
    }

    static func int(at index: Int, default defaultValue: Int = 0) -> Int {
        guard let v = value(at: index) else { return defaultValue }
        let d = v.toDouble()
        if d.isNaN { return defaultValue }
        if !d.isFinite { return d > 0 ? Int(Int32.max) : Int(Int32.min) }
        if d >= Double(Int32.max) { return Int(Int32.max) }
        if d <= Double(Int32.min) { return Int(Int32.min) }
        return Int(d.rounded(.towardZero))
    }

    static func bool(at index: Int, default defaultValue: Bool = false) -> Bool {
        guard let v = value(at: index) else { return defaultValue }
        return v.toBool()
    }

    static func rect(from jsVal: JSValue?) -> NodeRect? {
        guard let v = jsVal, !v.isUndefined, !v.isNull else { return nil }
        if v.isArray, let arr = v.toArray(), arr.count >= 4 {
            let nums = arr.compactMap { ($0 as? NSNumber)?.doubleValue }
            guard nums.count >= 4 else { return nil }
            return NodeRect(x: nums[0], y: nums[1], width: nums[2], height: nums[3])
        }
        if v.isObject, let dict = v.toDictionary() {
            if let x = (dict["x"] as? NSNumber)?.doubleValue,
               let y = (dict["y"] as? NSNumber)?.doubleValue,
               let w = (dict["width"] as? NSNumber)?.doubleValue,
               let h = (dict["height"] as? NSNumber)?.doubleValue {
                return NodeRect(x: x, y: y, width: w, height: h)
            }
        }
        return nil
    }
}

/// 打包工程运行时上下文（承载加密 bundle.iaenc 内存解码后的多文件模块字典、包专属 images 目录、UI 表单配置与商业授权信息）
struct JSExecutionPackageContext {
    let packageCode: String
    let packageDirURL: URL?
    let entryModule: String
    let inMemoryModules: [String: String]
    let uiConfig: [String: Any]
    var licenseInfo: [String: Any] = ["licensed": true, "mode": "free"]

    /// 入口模块所在的相对子目录（例如 "src/main.js" -> "src"，"main.js" -> ""）
    var entryDirectory: String {
        let clean = entryModule.replacingOccurrences(of: "\\", with: "/")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let idx = clean.lastIndex(of: "/") else { return "" }
        return String(clean[..<idx])
    }

    /// 兼容带/不带 .js 后缀、带/不带 src/ 前缀及目录 index.js 的内存模块查找，同时返回规范化命中路径供 require 缓存去重与子目录推导
    func resolveModule(_ requestedPath: String) -> (resolvedPath: String, code: String)? {
        guard !inMemoryModules.isEmpty else { return nil }
        var clean = requestedPath.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
        while clean.hasPrefix("./") {
            clean.removeFirst(2)
        }
        clean = clean.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !clean.isEmpty else { return nil }

        var bases: [String] = [clean]
        if !clean.hasPrefix("src/") {
            bases.append("src/" + clean)
        } else {
            let stripped = String(clean.dropFirst(4))
            if !stripped.isEmpty {
                bases.append(stripped)
            }
        }

        var candidates: [String] = []
        for b in bases {
            if b.hasSuffix(".js") {
                candidates.append(b)
            } else {
                candidates.append(b + ".js")
                candidates.append(b)
                candidates.append(b + "/index.js")
            }
        }

        for cand in candidates {
            if let hit = inMemoryModules[cand] {
                return (cand, hit)
            }
        }
        // 大小写不敏感兜底，保留原始精确键名
        var lowerMap: [String: (origKey: String, src: String)] = [:]
        for (k, v) in inMemoryModules {
            lowerMap[k.lowercased()] = (k, v)
        }
        for cand in candidates {
            if let hit = lowerMap[cand.lowercased()] {
                return (hit.origKey, hit.src)
            }
        }
        return nil
    }

    func resolveModuleCode(_ requestedPath: String) -> String? {
        resolveModule(requestedPath)?.code
    }
}

/// 同一次节点树快照上下文，供 parent() / children() 零耗时树导航使用
final class NodeTreeSnapshotContext {
    let nodesByUid: [String: UINode]

    init(nodes: [UINode]) {
        var dict: [String: UINode] = [:]
        dict.reserveCapacity(nodes.count)
        for n in nodes where !n.uid.isEmpty {
            dict[n.uid] = n
        }
        self.nodesByUid = dict
    }
}

/// 隔离式单次 JS 执行会话（彻底隔离长任务 run()、子线程 threads.start() 与并发单步 evaluateQuickExpression()）
final class JSExecutionSession {
    weak var runtime: JSRuntime?
    let packageContext: JSExecutionPackageContext?
    let isChildThread: Bool
    weak var rootSession: JSExecutionSession?

    private let lock = NSLock()
    private let cancelSignal = DispatchSemaphore(value: 0)
    private var cancelSignaled: Bool = false
    private var _cancelled: Bool = false
    private var cancelledReentryCount: Int = 0
    private var childSessions: [JSExecutionSession] = []
    private var accumulatedSleepMs: Int = 0
    private var sessionSharedStore: [String: String] = [:]

    // 仅在所属 JSContext 执行线程内访问的弹窗守护规则
    private var watcherRules: [WatcherRule] = []
    private var isEvaluatingWatcher: Bool = false
    private var lastWatcherCheckTime = Date.distantPast

    init(
        runtime: JSRuntime,
        packageContext: JSExecutionPackageContext? = nil,
        isChildThread: Bool = false,
        rootSession: JSExecutionSession? = nil
    ) {
        self.runtime = runtime
        self.packageContext = packageContext
        self.isChildThread = isChildThread
        self.rootSession = rootSession
    }

    var packageImagesDirectory: URL? {
        packageContext?.packageDirURL?.appendingPathComponent("images", isDirectory: true)
    }

    private var effectiveRoot: JSExecutionSession {
        rootSession ?? self
    }

    func setSharedValue(key: String, jsonValue: String?) {
        let root = effectiveRoot
        root.lock.lock()
        if let v = jsonValue {
            root.sessionSharedStore[key] = v
        } else {
            root.sessionSharedStore.removeValue(forKey: key)
        }
        root.lock.unlock()
    }

    func getSharedValue(key: String) -> String? {
        let root = effectiveRoot
        root.lock.lock()
        defer { root.lock.unlock() }
        return root.sessionSharedStore[key]
    }

    func clearSharedValues() {
        let root = effectiveRoot
        root.lock.lock()
        root.sessionSharedStore.removeAll()
        root.lock.unlock()
    }

    var driver: AutomationDriver {
        runtime?.driver ?? InactiveProbeDriver()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _cancelled
    }

    func registerChildSession(_ child: JSExecutionSession) {
        var shouldCancelImmediately = false
        lock.lock()
        if _cancelled {
            shouldCancelImmediately = true
        } else {
            childSessions.append(child)
        }
        lock.unlock()

        if shouldCancelImmediately {
            child.cancel()
        }
    }

    func unregisterChildSession(_ child: JSExecutionSession) {
        lock.lock()
        childSessions.removeAll { $0 === child }
        lock.unlock()
    }

    func cancelAllChildren() {
        lock.lock()
        let children = childSessions
        childSessions.removeAll()
        lock.unlock()

        for c in children {
            c.cancel()
        }
    }

    func cancel() {
        lock.lock()
        _cancelled = true
        let needSignal = !cancelSignaled
        cancelSignaled = true
        let children = childSessions
        childSessions.removeAll()
        lock.unlock()

        if needSignal {
            cancelSignal.signal()
        }
        for c in children {
            c.cancel()
        }
    }

    func registerWatcherRule(_ rule: WatcherRule) {
        for old in watcherRules where old.name == rule.name {
            old.vm?.removeManagedReference(old.callback, withOwner: old.owner)
        }
        watcherRules.removeAll { $0.name == rule.name }
        watcherRules.append(rule)
    }

    func unregisterWatcherRule(name: String) {
        for old in watcherRules where old.name == name {
            old.vm?.removeManagedReference(old.callback, withOwner: old.owner)
        }
        watcherRules.removeAll { $0.name == name }
    }

    func clearWatcherRules() {
        for old in watcherRules {
            old.vm?.removeManagedReference(old.callback, withOwner: old.owner)
        }
        watcherRules.removeAll()
    }

    /// 若当前会话已被用户请求停止，立即向当前 JSContext 注入取消异常；若业务脚本在死循环 try...catch 中恶意吞异常，自动施加 50ms 休眠压制 CPU
    @discardableResult
    func throwCancelledIfNeeded() -> Bool {
        lock.lock()
        let cancelled = _cancelled
        var reentry = 0
        if cancelled {
            cancelledReentryCount += 1
            reentry = cancelledReentryCount
        }
        lock.unlock()
        guard cancelled else { return false }

        if reentry > 12 {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if let ctx = JSContext.current(), ctx.exception == nil {
            ctx.exception = JSValue(newErrorFromMessage: "__IAUTOJS_CANCELLED__", in: ctx)
        }
        return true
    }

    @discardableResult
    func evaluateWatchersIfNeeded(force: Bool = false) -> Int {
        let drv = driver
        guard !watcherRules.isEmpty, !isEvaluatingWatcher, !isCancelled, drv.isActive else {
            return 0
        }
        let now = Date()
        if !force && now.timeIntervalSince(lastWatcherCheckTime) < 0.8 {
            return 0
        }
        lastWatcherCheckTime = now
        isEvaluatingWatcher = true
        defer { isEvaluatingWatcher = false }

        let mapper = CoordinateMapper.current()
        let treeDepth = max(20, NodeSnapshotCache.shared.currentTreeOptions().maxDepth)
        let rawNodes = drv.snapshotNodes(maxDepth: treeDepth, includeSpringBoard: true, visibleOnly: true)
        guard !rawNodes.isEmpty else { return 0 }
        let treeCtx = NodeTreeSnapshotContext(nodes: rawNodes)

        var hitCount = 0
        for rule in watcherRules {
            if isCancelled { break }
            if let matched = rule.selector.query.filter(rawNodes, mapper: mapper).first,
               let fn = rule.callback.value {
                hitCount += 1
                let nodeObj = JSNodeObject(node: matched, treeContext: treeCtx, session: self)
                _ = fn.call(withArguments: [nodeObj])
            }
        }
        return hitCount
    }

    /// 基于 DispatchSemaphore 的 <1ms 瞬时可中断休眠（无轮询 CPU 唤醒；有弹窗守护时按 800ms 周期检测）
    func interruptibleSleep(ms: Int, allowWatchers: Bool = true) {
        let clamped = max(0, ms)
        guard clamped > 0 else {
            _ = throwCancelledIfNeeded()
            return
        }
        let startUptime = ProcessInfo.processInfo.systemUptime
        let targetEnd = startUptime + Double(clamped) / 1000.0
        let watchEnabled = allowWatchers && !isChildThread && clamped >= 80 && !watcherRules.isEmpty

        while !isCancelled {
            if watchEnabled {
                autoreleasepool {
                    _ = evaluateWatchersIfNeeded(force: false)
                }
                if isCancelled { break }
            }
            let remainingSec = targetEnd - ProcessInfo.processInfo.systemUptime
            if remainingSec <= 0 { break }
            let sliceSec = watchEnabled ? min(0.80, remainingSec) : remainingSec
            let sliceNs = Int(max(1.0, (sliceSec * 1_000_000_000.0).rounded()))
            let waitRes = cancelSignal.wait(timeout: .now() + .nanoseconds(sliceNs))
            if waitRes == .success {
                // 收到急停信号后立即还原许可，防止极端重入并马上退出
                break
            }
        }
        let actualElapsedMs = max(0, Int(((ProcessInfo.processInfo.systemUptime - startUptime) * 1000.0).rounded()))
        accumulatedSleepMs += actualElapsedMs
        if accumulatedSleepMs >= 30_000 {
            accumulatedSleepMs = 0
            if let ctx = JSContext.current() {
                JSGarbageCollect(ctx.jsGlobalContextRef)
            }
        }
        _ = throwCancelledIfNeeded()
    }
}

// MARK: - 1. 原生节点对象 (UINodeObject)

@objc protocol JSNodeObjectExport: JSExport {
    var uid: String { get }
    var parentUid: String { get }
    var childUids: [String] { get }
    var type: String { get }
    var id: String { get }
    var label: String { get }
    var title: String { get }
    var text: String { get }
    var value: String { get }
    var bounds: [String: Any] { get }
    var depth: Int { get }
    var visible: Bool { get }
    var enabled: Bool { get }
    var selected: Bool { get }
    var process: String { get }

    func parent() -> JSNodeObject?
    func children() -> [JSNodeObject]
    func child(_ index: Int) -> JSNodeObject?
    func siblings() -> [JSNodeObject]

    func click() -> Bool
    func longClick() -> Bool
    func performClick() -> Bool
    func setText(_ input: String) -> Bool
    func ocr() -> [[String: Any]]
}

@objc final class JSNodeObject: NSObject, JSNodeObjectExport {
    private let node: UINode
    private let treeContext: NodeTreeSnapshotContext?
    private weak var session: JSExecutionSession?

    init(node: UINode, treeContext: NodeTreeSnapshotContext?, session: JSExecutionSession) {
        self.node = node
        self.treeContext = treeContext
        self.session = session
    }

    var uid: String { node.uid }
    var parentUid: String { node.parentUid }
    var childUids: [String] { node.childUids }
    var type: String { node.type }
    var id: String { node.identifier }
    var label: String { node.label }
    var title: String { node.title }
    var text: String { node.text }
    var value: String { node.value }
    var bounds: [String: Any] { node.bounds.toDictionary() }
    var depth: Int { node.depth }
    var visible: Bool { node.visible }
    var enabled: Bool { node.enabled }
    var selected: Bool { node.selected }
    var process: String { node.process }

    func parent() -> JSNodeObject? {
        guard let session = session,
              !node.parentUid.isEmpty,
              let p = treeContext?.nodesByUid[node.parentUid] else {
            return nil
        }
        return JSNodeObject(node: p, treeContext: treeContext, session: session)
    }

    func children() -> [JSNodeObject] {
        guard let session = session, let ctx = treeContext else { return [] }
        return node.childUids.compactMap { cid in
            guard let c = ctx.nodesByUid[cid] else { return nil }
            return JSNodeObject(node: c, treeContext: ctx, session: session)
        }
    }

    func child(_ index: Int) -> JSNodeObject? {
        guard let session = session, let ctx = treeContext else { return nil }
        let uids = node.childUids
        guard !uids.isEmpty else { return nil }
        let resolvedIdx = index < 0 ? (uids.count + index) : index
        guard resolvedIdx >= 0 && resolvedIdx < uids.count,
              let c = ctx.nodesByUid[uids[resolvedIdx]] else {
            return nil
        }
        return JSNodeObject(node: c, treeContext: ctx, session: session)
    }

    func siblings() -> [JSNodeObject] {
        guard let session = session,
              let ctx = treeContext,
              !node.parentUid.isEmpty,
              let p = ctx.nodesByUid[node.parentUid] else {
            return []
        }
        return p.childUids.compactMap { cid in
            guard cid != node.uid, let c = ctx.nodesByUid[cid] else { return nil }
            return JSNodeObject(node: c, treeContext: ctx, session: session)
        }
    }

    func click() -> Bool {
        guard let session = session, !session.throwCancelledIfNeeded() else { return false }
        let jitter = abs(JSArgs.double(at: 0, default: 0.0))
        let dx = jitter > 0 ? Double.random(in: -jitter...jitter) : 0.0
        let dy = jitter > 0 ? Double.random(in: -jitter...jitter) : 0.0
        return session.driver.tap(x: node.bounds.centerX + dx, y: node.bounds.centerY + dy, durationMs: 40)
    }

    func longClick() -> Bool {
        guard let session = session, !session.throwCancelledIfNeeded() else { return false }
        let ms = max(200, JSArgs.int(at: 0, default: 800))
        return session.driver.tap(x: node.bounds.centerX, y: node.bounds.centerY, durationMs: ms)
    }

    func performClick() -> Bool {
        guard let session = session, !session.throwCancelledIfNeeded() else { return false }
        return session.driver.performSemanticClick(nodeUid: node.uid)
    }

    func setText(_ input: String) -> Bool {
        guard let session = session, !session.throwCancelledIfNeeded() else { return false }
        _ = session.driver.tap(x: node.bounds.centerX, y: node.bounds.centerY, durationMs: 40)
        session.interruptibleSleep(ms: 250, allowWatchers: false)
        if session.throwCancelledIfNeeded() { return false }
        return session.driver.inputText(input)
    }

    func ocr() -> [[String: Any]] {
        if session?.throwCancelledIfNeeded() == true { return [] }
        return VisionEngine.recognizeText(regionPt: node.bounds).map { $0.toDictionary() }
    }
}

// MARK: - 2. 链式原生节点选择器 (NodeSelector)

@objc protocol JSNodeSelectorExport: JSExport {
    func type(_ elementType: String) -> JSNodeSelector
    func text(_ value: String) -> JSNodeSelector
    func textContains(_ substring: String) -> JSNodeSelector
    func textMatches(_ pattern: String) -> JSNodeSelector
    func label(_ value: String) -> JSNodeSelector
    func labelContains(_ substring: String) -> JSNodeSelector
    func title(_ value: String) -> JSNodeSelector
    func titleContains(_ substring: String) -> JSNodeSelector
    func value(_ val: String) -> JSNodeSelector
    func valueContains(_ substring: String) -> JSNodeSelector
    func id(_ identifier: String) -> JSNodeSelector
    func idContains(_ substring: String) -> JSNodeSelector
    func depth(_ exactDepth: Int) -> JSNodeSelector
    func process(_ processName: String) -> JSNodeSelector
    func index(_ targetIndex: Int) -> JSNodeSelector
    func visible(_ isVisible: Bool) -> JSNodeSelector
    func includeOffscreen() -> JSNodeSelector
    func enabled(_ isEnabled: Bool) -> JSNodeSelector
    func selected(_ isSelected: Bool) -> JSNodeSelector
    func boundsInside() -> JSNodeSelector
    func region() -> JSNodeSelector
    func maxDepth(_ depth: Int) -> JSNodeSelector
    func includeSystemAlerts(_ include: Bool) -> JSNodeSelector

    func findAll() -> [JSNodeObject]
    func findOne() -> JSNodeObject?
    func exists() -> Bool
    func waitGone() -> Bool
}

@objc final class JSNodeSelector: NSObject, JSNodeSelectorExport {
    let query = NodeQuery()
    private var targetIndex: Int?
    private weak var session: JSExecutionSession?

    init(session: JSExecutionSession) {
        self.session = session
    }

    func type(_ elementType: String) -> JSNodeSelector {
        query.elementType = elementType
        return self
    }

    func text(_ value: String) -> JSNodeSelector {
        query.textExact = value
        return self
    }

    func textContains(_ substring: String) -> JSNodeSelector {
        query.textContainsStr = substring
        return self
    }

    func textMatches(_ pattern: String) -> JSNodeSelector {
        do {
            query.textRegex = try NSRegularExpression(pattern: pattern, options: [])
        } catch {
            LogStore.shared.error("正则表达式无效 (\(pattern)): \(error.localizedDescription)")
        }
        return self
    }

    func label(_ value: String) -> JSNodeSelector {
        query.labelExact = value
        return self
    }

    func labelContains(_ substring: String) -> JSNodeSelector {
        query.labelContainsStr = substring
        return self
    }

    func title(_ value: String) -> JSNodeSelector {
        query.titleExact = value
        return self
    }

    func titleContains(_ substring: String) -> JSNodeSelector {
        query.titleContainsStr = substring
        return self
    }

    func value(_ val: String) -> JSNodeSelector {
        query.valueExact = val
        return self
    }

    func valueContains(_ substring: String) -> JSNodeSelector {
        query.valueContainsStr = substring
        return self
    }

    func id(_ identifier: String) -> JSNodeSelector {
        query.idExact = identifier
        return self
    }

    func idContains(_ substring: String) -> JSNodeSelector {
        query.idContainsStr = substring
        return self
    }

    func depth(_ exactDepth: Int) -> JSNodeSelector {
        query.depthExact = exactDepth
        if exactDepth > query.maxDepthValue {
            query.maxDepthValue = exactDepth
        }
        return self
    }

    func process(_ processName: String) -> JSNodeSelector {
        query.processExact = processName
        return self
    }

    func index(_ idx: Int) -> JSNodeSelector {
        targetIndex = idx
        return self
    }

    func visible(_ isVisible: Bool) -> JSNodeSelector {
        query.visibleFilter = isVisible
        return self
    }

    func includeOffscreen() -> JSNodeSelector {
        query.visibleFilter = nil
        query.skipOffscreen = false
        return self
    }

    func enabled(_ isEnabled: Bool) -> JSNodeSelector {
        query.enabledFilter = isEnabled
        return self
    }

    func selected(_ isSelected: Bool) -> JSNodeSelector {
        query.selectedFilter = isSelected
        return self
    }

    /// JS 调用: boundsInside(x, y, width, height) 或 boundsInside([x, y, width, height])（支持 0~1 跨机型比例范围）
    func boundsInside() -> JSNodeSelector {
        if let first = JSArgs.value(at: 0), let parsed = JSArgs.rect(from: first) {
            query.boundsContainer = parsed
            return self
        }
        let x = JSArgs.double(at: 0, default: 0)
        let y = JSArgs.double(at: 1, default: 0)
        let w = JSArgs.double(at: 2, default: 0)
        let h = JSArgs.double(at: 3, default: 0)
        query.boundsContainer = NodeRect(x: x, y: y, width: w, height: h)
        return self
    }

    /// JS 调用: region(x, y, width, height) 或 region([x, y, width, height])（支持 0~1 跨机型比例范围）
    func region() -> JSNodeSelector {
        boundsInside()
    }

    func maxDepth(_ depth: Int) -> JSNodeSelector {
        query.maxDepthValue = max(1, depth)
        return self
    }

    func includeSystemAlerts(_ include: Bool) -> JSNodeSelector {
        query.includeSystemAlertsValue = include
        return self
    }

    private func matchRawList() -> [JSNodeObject] {
        guard let session = session, !session.throwCancelledIfNeeded() else { return [] }
        return autoreleasepool {
            let mapper = CoordinateMapper.current()
            let raw: [UINode]
            // 当选择器指定了局部 region（非全屏 >=86% 且不在 withSnapshot 锁帧中），自动直走原生区域极速探针通道，彻底杜绝 TikTok 首页全屏遍历卡死！
            if let reg = query.boundsContainer, !NodeSnapshotCache.shared.hasLockedThreadSnapshot() {
                let resolved = reg.resolvedForScreen(width: mapper.screenWidthPt, height: mapper.screenHeightPt)
                let screenArea = max(1.0, mapper.screenWidthPt * mapper.screenHeightPt)
                let regArea = resolved.width * resolved.height
                if regArea > 0.0 && regArea < screenArea * 0.86 {
                    raw = session.driver.snapshotNodesInRegion(
                        resolved,
                        maxNodes: 260,
                        visibleOnly: query.visibleFilter ?? false
                    )
                } else {
                    raw = session.driver.snapshotNodes(
                        maxDepth: query.maxDepthValue,
                        includeSpringBoard: query.includeSystemAlertsValue,
                        visibleOnly: query.visibleFilter ?? false
                    )
                }
            } else {
                raw = session.driver.snapshotNodes(
                    maxDepth: query.maxDepthValue,
                    includeSpringBoard: query.includeSystemAlertsValue,
                    visibleOnly: query.visibleFilter ?? false
                )
            }
            let treeCtx = NodeTreeSnapshotContext(nodes: raw)
            return query.filter(raw, mapper: mapper).map {
                JSNodeObject(node: $0, treeContext: treeCtx, session: session)
            }
        }
    }

    func findAll() -> [JSNodeObject] {
        let list = matchRawList()
        if let idx = targetIndex {
            let realIdx = idx < 0 ? (list.count + idx) : idx
            if realIdx >= 0 && realIdx < list.count {
                return [list[realIdx]]
            }
            return []
        }
        return list
    }

    /// JS 调用: findOne(timeoutMs?, intervalMs?)
    func findOne() -> JSNodeObject? {
        guard let session = session else { return nil }
        let timeoutMs = max(0, JSArgs.int(at: 0, default: 0))
        let intervalMs = max(50, JSArgs.int(at: 1, default: 150))

        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        repeat {
            if session.throwCancelledIfNeeded() { return nil }
            let allMatched = findAll()
            if let hit = allMatched.first {
                return hit
            }
            if timeoutMs == 0 || Date() >= deadline {
                break
            }
            session.interruptibleSleep(ms: intervalMs)
        } while !session.isCancelled && Date() < deadline

        _ = session.throwCancelledIfNeeded()
        return nil
    }

    func exists() -> Bool {
        findAll().first != nil
    }

    /// JS 调用: waitGone(timeoutMs, intervalMs?)
    func waitGone() -> Bool {
        guard let session = session else { return false }
        let timeoutMs = max(0, JSArgs.int(at: 0, default: 3000))
        let intervalMs = max(50, JSArgs.int(at: 1, default: 150))
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        while !session.throwCancelledIfNeeded() {
            if !exists() { return true }
            if Date() >= deadline { return false }
            session.interruptibleSleep(ms: intervalMs)
        }
        return false
    }
}

// MARK: - 3. 触控手势与键盘桥接 (gesture)

@objc protocol JSGestureExport: JSExport {
    func tap() -> Bool
    func tapNorm() -> Bool
    func longPress() -> Bool
    func swipe() -> Bool
    func swipeNorm() -> Bool
    func swipePath() -> Bool
    func multiTouch() -> Bool
    func pressKey(_ key: String) -> Bool
    func inputText(_ text: String) -> Bool
}

@objc final class JSGestureBridge: NSObject, JSGestureExport {
    private weak var session: JSExecutionSession?
    init(session: JSExecutionSession) { self.session = session }

    func tap() -> Bool {
        guard let session = session, !session.throwCancelledIfNeeded() else { return false }
        let x = JSArgs.double(at: 0)
        let y = JSArgs.double(at: 1)
        let ms = max(10, JSArgs.int(at: 2, default: 40))
        return session.driver.tap(x: x, y: y, durationMs: ms)
    }

    func tapNorm() -> Bool {
        guard let session = session, !session.throwCancelledIfNeeded() else { return false }
        let nx = JSArgs.double(at: 0)
        let ny = JSArgs.double(at: 1)
        let ms = max(10, JSArgs.int(at: 2, default: 40))
        let pt = CoordinateMapper.current().normToPt(nx: nx, ny: ny)
        return session.driver.tap(x: Double(pt.x), y: Double(pt.y), durationMs: ms)
    }

    func longPress() -> Bool {
        guard let session = session, !session.throwCancelledIfNeeded() else { return false }
        let x = JSArgs.double(at: 0)
        let y = JSArgs.double(at: 1)
        let ms = max(200, JSArgs.int(at: 2, default: 800))
        return session.driver.tap(x: x, y: y, durationMs: ms)
    }

    func swipe() -> Bool {
        guard let session = session, !session.throwCancelledIfNeeded() else { return false }
        let x1 = JSArgs.double(at: 0)
        let y1 = JSArgs.double(at: 1)
        let x2 = JSArgs.double(at: 2)
        let y2 = JSArgs.double(at: 3)
        let ms = max(50, JSArgs.int(at: 4, default: 350))
        return session.driver.swipe(x1: x1, y1: y1, x2: x2, y2: y2, durationMs: ms)
    }

    func swipeNorm() -> Bool {
        guard let session = session, !session.throwCancelledIfNeeded() else { return false }
        let mapper = CoordinateMapper.current()
        let p1 = mapper.normToPt(nx: JSArgs.double(at: 0), ny: JSArgs.double(at: 1))
        let p2 = mapper.normToPt(nx: JSArgs.double(at: 2), ny: JSArgs.double(at: 3))
        let ms = max(50, JSArgs.int(at: 4, default: 350))
        return session.driver.swipe(x1: Double(p1.x), y1: Double(p1.y), x2: Double(p2.x), y2: Double(p2.y), durationMs: ms)
    }

    /// JS 调用: gesture.swipePath([[x1, y1, pauseMs?], [x2, y2], ...], durationMs?)
    func swipePath() -> Bool {
        guard let session = session, !session.throwCancelledIfNeeded() else { return false }
        guard let arrVal = JSArgs.value(at: 0), arrVal.isArray, let rawList = arrVal.toArray() else {
            return false
        }
        var points: [[Double]] = []
        points.reserveCapacity(rawList.count)
        for elem in rawList {
            if let pair = elem as? [Any], pair.count >= 2,
               let x = (pair[0] as? NSNumber)?.doubleValue,
               let y = (pair[1] as? NSNumber)?.doubleValue {
                if pair.count >= 3, let pause = (pair[2] as? NSNumber)?.doubleValue, pause > 0 {
                    points.append([x, y, pause])
                } else {
                    points.append([x, y])
                }
            } else if let dict = elem as? [String: Any],
                      let x = (dict["x"] as? NSNumber)?.doubleValue,
                      let y = (dict["y"] as? NSNumber)?.doubleValue {
                if let pause = (dict["pauseMs"] as? NSNumber)?.doubleValue, pause > 0 {
                    points.append([x, y, pause])
                } else {
                    points.append([x, y])
                }
            }
        }
        guard points.count >= 2 else { return false }
        let ms = max(60, JSArgs.int(at: 1, default: 550))
        return session.driver.swipePath(points: points, durationMs: ms)
    }

    /// JS 调用: gesture.multiTouch([[[x1,y1],[x2,y2]], [[x3,y3],[x4,y4]]], durationMs?)
    func multiTouch() -> Bool {
        guard let session = session, !session.throwCancelledIfNeeded() else { return false }
        guard let arrVal = JSArgs.value(at: 0), arrVal.isArray, let rawFingers = arrVal.toArray() else {
            return false
        }
        var paths: [[[Double]]] = []
        for f in rawFingers {
            guard let fArr = f as? [Any], fArr.count >= 2 else { continue }
            var pts: [[Double]] = []
            for p in fArr {
                if let pair = p as? [Any], pair.count >= 2,
                   let x = (pair[0] as? NSNumber)?.doubleValue,
                   let y = (pair[1] as? NSNumber)?.doubleValue {
                    pts.append([x, y])
                } else if let dict = p as? [String: Any],
                          let x = (dict["x"] as? NSNumber)?.doubleValue,
                          let y = (dict["y"] as? NSNumber)?.doubleValue {
                    pts.append([x, y])
                }
            }
            if pts.count >= 2 { paths.append(pts) }
        }
        guard !paths.isEmpty else { return false }
        let ms = max(120, JSArgs.int(at: 1, default: 420))
        return session.driver.multiTouch(paths: paths, durationMs: ms)
    }

    func pressKey(_ key: String) -> Bool {
        guard let session = session, !session.throwCancelledIfNeeded() else { return false }
        return session.driver.pressKey(key)
    }

    func inputText(_ text: String) -> Bool {
        guard let session = session, !session.throwCancelledIfNeeded() else { return false }
        return session.driver.inputText(text)
    }
}

// MARK: - 4. 应用生命周期控制 (app)

@objc protocol JSAppExport: JSExport {
    func launch(_ bundleId: String) -> Bool
    func terminate(_ bundleId: String) -> Bool
    func currentBundleId() -> String
    func currentInfo() -> [String: Any]
    func openURL(_ url: String) -> Bool
    func isInstalled(_ bundleId: String) -> Bool
    func info(_ bundleId: String) -> [String: Any]
}

@objc final class JSAppBridge: NSObject, JSAppExport {
    private weak var session: JSExecutionSession?
    init(session: JSExecutionSession) { self.session = session }

    func launch(_ bundleId: String) -> Bool {
        guard let session = session, !session.throwCancelledIfNeeded() else { return false }
        return session.driver.launchApp(bundleId: bundleId)
    }
    func terminate(_ bundleId: String) -> Bool {
        guard let session = session, !session.throwCancelledIfNeeded() else { return false }
        return session.driver.terminateApp(bundleId: bundleId)
    }
    func currentBundleId() -> String {
        if session?.throwCancelledIfNeeded() == true { return "" }
        return session?.driver.currentBundleId() ?? ""
    }
    func currentInfo() -> [String: Any] {
        if session?.throwCancelledIfNeeded() == true { return [:] }
        return session?.driver.currentAppInfo() ?? [:]
    }
    func openURL(_ url: String) -> Bool {
        guard let session = session, !session.throwCancelledIfNeeded() else { return false }
        return session.driver.openURL(url)
    }
    func isInstalled(_ bundleId: String) -> Bool {
        if session?.throwCancelledIfNeeded() == true { return false }
        let clean = bundleId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return false }
        return SelfRunnerBridge.isApplicationInstalled(clean)
    }
    func info(_ bundleId: String) -> [String: Any] {
        if session?.throwCancelledIfNeeded() == true { return [:] }
        let clean = bundleId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return ["installed": false, "bundleId": ""] }
        return SelfRunnerBridge.applicationInfo(bundleID: clean)
    }
}

// MARK: - 5. Apple Vision 硬件加速 OCR 桥接 (ocr)

@objc protocol JSOCRExport: JSExport {
    func recognize() -> [[String: Any]]
    func findText() -> [String: Any]?
    func clickText() -> Bool
    func setLang()
    func setMode(_ mode: String)
}

@objc final class JSOCRBridge: NSObject, JSOCRExport {
    private weak var session: JSExecutionSession?
    init(session: JSExecutionSession) { self.session = session }

    private func parseOCROptions(from val: JSValue?) -> (region: NodeRect?, fast: Bool?, colorHex: String?, tolerance: Int) {
        guard let v = val, !v.isUndefined, !v.isNull else {
            return (nil, nil, nil, 38)
        }
        if v.isArray {
            return (JSArgs.rect(from: v), nil, nil, 38)
        }
        if v.isObject {
            let reg = JSArgs.rect(from: v.objectForKeyedSubscript("region")) ?? JSArgs.rect(from: v)
            var fastOpt: Bool?
            if let m = v.objectForKeyedSubscript("mode"), m.isString, let ms = m.toString() {
                fastOpt = (ms.lowercased() == "fast")
            } else if let f = v.objectForKeyedSubscript("fast"), !f.isUndefined, !f.isNull {
                fastOpt = f.toBool()
            }
            var colorHex: String?
            if let c = v.objectForKeyedSubscript("color"), c.isString {
                colorHex = c.toString()
            }
            var tol = 38
            if let t = v.objectForKeyedSubscript("tolerance"), !t.isUndefined, !t.isNull {
                let tv = Int(t.toInt32())
                if tv > 0 { tol = tv }
            }
            return (reg, fastOpt, colorHex, tol)
        }
        return (nil, nil, nil, 38)
    }

    /// JS 调用: ocr.recognize(regionOrOptions?)
    func recognize() -> [[String: Any]] {
        if session?.throwCancelledIfNeeded() == true { return [] }
        let opts = parseOCROptions(from: JSArgs.value(at: 0))
        return VisionEngine.recognizeText(
            regionPt: opts.region,
            fastOverride: opts.fast,
            colorFilterHex: opts.colorHex,
            colorTolerance: opts.tolerance
        ).map { $0.toDictionary() }
    }

    private func searchOCRItem(substring: String, timeoutMs: Int, optVal: JSValue?) -> OCRResultItem? {
        guard let session = session, !substring.isEmpty else { return nil }
        let opts = parseOCROptions(from: optVal)
        let deadline = Date().addingTimeInterval(Double(max(0, timeoutMs)) / 1000.0)
        repeat {
            if session.throwCancelledIfNeeded() { return nil }
            let hit: OCRResultItem? = autoreleasepool {
                let list = VisionEngine.recognizeText(
                    regionPt: opts.region,
                    fastOverride: opts.fast,
                    colorFilterHex: opts.colorHex,
                    colorTolerance: opts.tolerance
                )
                return list.first(where: { $0.text.contains(substring) })
            }
            if let hit = hit {
                return hit
            }
            if timeoutMs <= 0 || Date() >= deadline { break }
            session.interruptibleSleep(ms: 250)
        } while !session.isCancelled && Date() < deadline
        _ = session.throwCancelledIfNeeded()
        return nil
    }

    /// JS 调用: ocr.findText(substring, timeoutMs?, regionOrOptions?)
    func findText() -> [String: Any]? {
        let sub = JSArgs.string(at: 0)
        let timeoutMs = JSArgs.int(at: 1, default: 0)
        return searchOCRItem(substring: sub, timeoutMs: timeoutMs, optVal: JSArgs.value(at: 2))?.toDictionary()
    }

    /// JS 调用: ocr.clickText(substring, timeoutMs?, regionOrOptions?)
    func clickText() -> Bool {
        guard let session = session else { return false }
        let sub = JSArgs.string(at: 0)
        let timeoutMs = JSArgs.int(at: 1, default: 0)
        guard let hit = searchOCRItem(substring: sub, timeoutMs: timeoutMs, optVal: JSArgs.value(at: 2)) else {
            return false
        }
        return session.driver.tap(x: hit.bounds.centerX, y: hit.bounds.centerY, durationMs: 40)
    }

    /// JS 调用: ocr.setLang(["en-US"]) 或 ocr.setLang("en-US")
    func setLang() {
        guard let first = JSArgs.value(at: 0) else { return }
        if first.isArray, let arr = first.toArray() {
            let langs = arr.compactMap { $0 as? String }.filter { !$0.isEmpty }
            if !langs.isEmpty {
                VisionEngine.recognitionLanguages = langs
            }
        } else if let str = first.toString(), !str.isEmpty {
            VisionEngine.recognitionLanguages = [str]
        }
    }

    func setMode(_ mode: String) {
        VisionEngine.setOcrMode(mode)
    }
}

// MARK: - 6. Accelerate 毫秒级找图、截屏与内存级高速找色桥接 (images)

@objc protocol JSImagesExport: JSExport {
    func getColor() -> String
    func getColorRGB() -> [String: Any]?
    func matchColor() -> Bool
    func matchColors() -> Bool
    func findColor() -> [String: Double]?
    func findAllColors() -> [[String: Any]]
    func findMultiColor() -> [String: Double]?
    func findImage() -> [String: Any]?
    func findAllImages() -> [[String: Any]]
    func findSliderGap() -> [String: Any]?
    func generateQRCode() -> [String: Any]
    func screenshot() -> [String: Any]
    func captureFrame() -> [String: Any]
    func cropImage() -> [String: Any]
    func compareRegionChange() -> [String: Any]
    func waitScreenChange() -> [String: Any]
    func getImageSize() -> [String: Any]?
    func resizeImage() -> [String: Any]
}

@objc final class JSImagesBridge: NSObject, JSImagesExport {
    private weak var session: JSExecutionSession?
    init(session: JSExecutionSession? = nil) { self.session = session }
    private func parseColorOptions(from jsOpt: JSValue?) -> (NodeRect?, Double, Int) {
        guard let opt = jsOpt, opt.isObject else {
            return (nil, 0.92, 2)
        }
        let region = JSArgs.rect(from: opt.objectForKeyedSubscript("region"))
        var sim = 0.92
        if let simVal = opt.objectForKeyedSubscript("similarity"), !simVal.isUndefined, !simVal.isNull {
            let d = simVal.toDouble()
            if !d.isNaN && d > 0 { sim = d }
        }
        var step = 2
        if let stepVal = opt.objectForKeyedSubscript("step"), !stepVal.isUndefined, !stepVal.isNull {
            let s = Int(stepVal.toInt32())
            if s >= 1 { step = s }
        }
        return (region, sim, step)
    }

    private func parseTemplateOptions(from jsOpt: JSValue?) -> (
        region: NodeRect?,
        threshold: Double,
        maxResults: Int,
        templateScale: Double?,
        multiScale: Bool
    ) {
        guard let opt = jsOpt, !opt.isUndefined, !opt.isNull else {
            return (nil, 0.82, 8, nil, true)
        }
        if opt.isNumber {
            let d = opt.toDouble()
            return (nil, (!d.isNaN && d > 0) ? d : 0.82, 8, nil, true)
        }
        if opt.isArray {
            return (JSArgs.rect(from: opt), 0.82, 8, nil, true)
        }
        guard opt.isObject else {
            return (nil, 0.82, 8, nil, true)
        }

        let region = JSArgs.rect(from: opt.objectForKeyedSubscript("region"))
        var threshold = 0.82
        if let thVal = opt.objectForKeyedSubscript("threshold"), !thVal.isUndefined, !thVal.isNull {
            let d = thVal.toDouble()
            if !d.isNaN && d > 0 { threshold = d }
        } else if let simVal = opt.objectForKeyedSubscript("similarity"), !simVal.isUndefined, !simVal.isNull {
            let d = simVal.toDouble()
            if !d.isNaN && d > 0 { threshold = d }
        }

        var maxResults = 8
        let limitProp = opt.objectForKeyedSubscript("limit")
        let mrCandidate = (limitProp != nil && !limitProp!.isUndefined && !limitProp!.isNull)
            ? limitProp
            : opt.objectForKeyedSubscript("maxResults")
        if let mrVal = mrCandidate, !mrVal.isUndefined, !mrVal.isNull {
            let m = Int(mrVal.toInt32())
            if m >= 1 { maxResults = m }
        }

        var tplScale: Double?
        if let scVal = opt.objectForKeyedSubscript("templateScale"), !scVal.isUndefined, !scVal.isNull {
            let d = scVal.toDouble()
            if !d.isNaN && d >= 1.0 { tplScale = d }
        }

        var multiScale = true
        if let msVal = opt.objectForKeyedSubscript("multiScale"), !msVal.isUndefined, !msVal.isNull {
            multiScale = msVal.toBool()
        }
        return (region, threshold, maxResults, tplScale, multiScale)
    }

    func getColor() -> String {
        if session?.throwCancelledIfNeeded() == true { return "" }
        return VisionEngine.getColorAtPt(x: JSArgs.double(at: 0), y: JSArgs.double(at: 1))
    }

    func getColorRGB() -> [String: Any]? {
        if session?.throwCancelledIfNeeded() == true { return nil }
        return VisionEngine.getColorRGBAtPt(x: JSArgs.double(at: 0), y: JSArgs.double(at: 1))
    }

    func matchColor() -> Bool {
        if session?.throwCancelledIfNeeded() == true { return false }
        let x = JSArgs.double(at: 0)
        let y = JSArgs.double(at: 1)
        let hex = JSArgs.string(at: 2)
        let sim = JSArgs.double(at: 3, default: 0.92)
        return VisionEngine.matchColorAtPt(x: x, y: y, hex: hex, similarity: sim)
    }

    /// JS 调用: images.matchColors([[x, y, hex], ...] 或 [{x,y,color}, ...], similarity?)
    func matchColors() -> Bool {
        if session?.throwCancelledIfNeeded() == true { return false }
        guard let arrVal = JSArgs.value(at: 0), arrVal.isArray, let rawArr = arrVal.toArray() else { return false }
        var pts: [(Double, Double, String)] = []
        pts.reserveCapacity(rawArr.count)
        for item in rawArr {
            if let pair = item as? [Any], pair.count >= 3,
               let x = (pair[0] as? NSNumber)?.doubleValue,
               let y = (pair[1] as? NSNumber)?.doubleValue {
                pts.append((x, y, String(describing: pair[2])))
            } else if let dict = item as? [String: Any],
                      let x = (dict["x"] as? NSNumber)?.doubleValue,
                      let y = (dict["y"] as? NSNumber)?.doubleValue,
                      let hex = (dict["color"] as? String) ?? (dict["hex"] as? String) {
                pts.append((x, y, hex))
            }
        }
        guard !pts.isEmpty else { return false }
        var sim = 0.92
        if let opt = JSArgs.value(at: 1) {
            if opt.isNumber {
                let d = opt.toDouble()
                if d.isFinite && d > 0 { sim = d }
            } else if opt.isObject, let sv = opt.objectForKeyedSubscript("similarity"), sv.isNumber {
                let d = sv.toDouble()
                if d.isFinite && d > 0 { sim = d }
            }
        }
        return VisionEngine.matchColorsAtPts(points: pts, similarity: sim)
    }

    /// JS 调用: images.findAllColors(hex, options?)
    func findAllColors() -> [[String: Any]] {
        if session?.throwCancelledIfNeeded() == true { return [] }
        let hex = JSArgs.string(at: 0)
        guard !hex.isEmpty else { return [] }
        let optVal = JSArgs.value(at: 1)
        let (region, sim, step) = parseColorOptions(from: optVal)
        var maxResults = 50
        var clusterRadius = 10.0
        if let opt = optVal, opt.isObject {
            if let lim = opt.objectForKeyedSubscript("limit"), lim.isNumber {
                maxResults = max(1, Int(lim.toInt32()))
            } else if let mr = opt.objectForKeyedSubscript("maxResults"), mr.isNumber {
                maxResults = max(1, Int(mr.toInt32()))
            }
            if let cr = opt.objectForKeyedSubscript("clusterRadius"), cr.isNumber {
                let d = cr.toDouble()
                if d.isFinite && d >= 0 { clusterRadius = d }
            }
        }
        return VisionEngine.findAllColors(
            hex: hex,
            regionPt: region,
            similarity: sim,
            stepPt: step,
            maxResults: maxResults,
            clusterRadiusPt: clusterRadius
        )
    }

    func findColor() -> [String: Double]? {
        if session?.throwCancelledIfNeeded() == true { return nil }
        let hex = JSArgs.string(at: 0)
        let (region, sim, step) = parseColorOptions(from: JSArgs.value(at: 1))
        guard let pt = VisionEngine.findMultiColor(
            firstHex: hex,
            offsetsPt: [],
            regionPt: region,
            similarity: sim,
            stepPt: step
        ) else {
            return nil
        }
        return ["x": Double(pt.x), "y": Double(pt.y)]
    }

    func findMultiColor() -> [String: Double]? {
        if session?.throwCancelledIfNeeded() == true { return nil }
        let firstHex = JSArgs.string(at: 0)
        var parsedOffsets: [(Double, Double, String)] = []
        if let offVal = JSArgs.value(at: 1), offVal.isArray, let rawArr = offVal.toArray() {
            for item in rawArr {
                guard let sub = item as? [Any], sub.count >= 3 else { continue }
                let dx = (sub[0] as? NSNumber)?.doubleValue ?? 0
                let dy = (sub[1] as? NSNumber)?.doubleValue ?? 0
                let c = String(describing: sub[2])
                parsedOffsets.append((dx, dy, c))
            }
        }
        let (region, sim, step) = parseColorOptions(from: JSArgs.value(at: 2))
        guard let pt = VisionEngine.findMultiColor(
            firstHex: firstHex,
            offsetsPt: parsedOffsets,
            regionPt: region,
            similarity: sim,
            stepPt: step
        ) else {
            return nil
        }
        return ["x": Double(pt.x), "y": Double(pt.y)]
    }

    /// JS 调用: images.findImage(templatePath, options?)
    func findImage() -> [String: Any]? {
        if session?.throwCancelledIfNeeded() == true { return nil }
        let tpl = JSArgs.string(at: 0)
        guard !tpl.isEmpty else { return nil }
        let opts = parseTemplateOptions(from: JSArgs.value(at: 1))
        return VisionEngine.findImages(
            templatePath: tpl,
            regionPt: opts.region,
            threshold: opts.threshold,
            maxResults: 1,
            templateScale: opts.templateScale,
            multiScale: opts.multiScale
        ).first?.toDictionary()
    }

    /// JS 调用: images.findAllImages(templatePath, options?)
    func findAllImages() -> [[String: Any]] {
        if session?.throwCancelledIfNeeded() == true { return [] }
        let tpl = JSArgs.string(at: 0)
        guard !tpl.isEmpty else { return [] }
        let opts = parseTemplateOptions(from: JSArgs.value(at: 1))
        return VisionEngine.findImages(
            templatePath: tpl,
            regionPt: opts.region,
            threshold: opts.threshold,
            maxResults: opts.maxResults,
            templateScale: opts.templateScale,
            multiScale: opts.multiScale
        ).map { $0.toDictionary() }
    }

    /// JS 调用: images.findSliderGap(regionOrOptions?)
    func findSliderGap() -> [String: Any]? {
        if session?.throwCancelledIfNeeded() == true { return nil }
        var region: NodeRect?
        var skipLeft = 0.24
        var boxSize = 0
        if let arg0 = JSArgs.value(at: 0), !arg0.isUndefined, !arg0.isNull {
            if arg0.isArray {
                region = JSArgs.rect(from: arg0)
            } else if arg0.isObject {
                if let rVal = arg0.objectForKeyedSubscript("region"), !rVal.isUndefined, !rVal.isNull {
                    region = JSArgs.rect(from: rVal)
                } else {
                    region = JSArgs.rect(from: arg0)
                }
                if let slVal = arg0.objectForKeyedSubscript("skipLeftRatio"), slVal.isNumber {
                    let d = slVal.toDouble()
                    if d.isFinite && d > 0.05 && d < 0.8 { skipLeft = d }
                }
                if let bsVal = arg0.objectForKeyedSubscript("boxSize"), bsVal.isNumber {
                    let b = Int(bsVal.toInt32())
                    if b >= 20 && b <= 120 { boxSize = b }
                }
            }
        }
        return VisionEngine.detectSliderGap(regionPt: region, skipLeftRatio: skipLeft, expectedBoxSizePt: boxSize)
    }

    /// JS 调用: images.generateQRCode(text, savePath?, sizePx?)
    func generateQRCode() -> [String: Any] {
        if session?.throwCancelledIfNeeded() == true { return ["ok": false, "error": "cancelled"] }
        let text = JSArgs.string(at: 0)
        var savePath: String?
        var sizePx = 360
        if let arg1 = JSArgs.value(at: 1), !arg1.isUndefined, !arg1.isNull {
            if arg1.isString {
                savePath = arg1.toString()
                sizePx = JSArgs.int(at: 2, default: 360)
            } else if arg1.isObject {
                if let pVal = arg1.objectForKeyedSubscript("path"), pVal.isString {
                    savePath = pVal.toString()
                }
                if let sVal = arg1.objectForKeyedSubscript("size"), sVal.isNumber {
                    sizePx = Int(sVal.toInt32())
                }
            }
        }
        return VisionEngine.generateQRCode(text: text, saveRelPath: savePath, sizePx: sizePx)
    }

    /// JS 调用: images.screenshot(savePath?, region?, quality?)
    func screenshot() -> [String: Any] {
        if session?.throwCancelledIfNeeded() == true { return ["ok": false, "error": "cancelled"] }
        let path = JSArgs.optString(at: 0)
        let region = JSArgs.rect(from: JSArgs.value(at: 1))
        let quality = JSArgs.double(at: 2, default: 0.85)
        return VisionEngine.saveScreenshot(relativePath: path, regionPt: region, quality: quality)
    }

    /// JS 调用: images.captureFrame(savePath?)
    func captureFrame() -> [String: Any] {
        if session?.throwCancelledIfNeeded() == true { return ["ok": false, "error": "cancelled"] }
        return VisionEngine.captureFrameSnapshot(saveRelPath: JSArgs.optString(at: 0))
    }

    /// JS 调用: images.cropImage(srcOrNull, x, y, w, h, savePath?)
    func cropImage() -> [String: Any] {
        if session?.throwCancelledIfNeeded() == true { return ["ok": false, "error": "cancelled"] }
        let src = JSArgs.optString(at: 0)
        let x = JSArgs.double(at: 1)
        let y = JSArgs.double(at: 2)
        let w = JSArgs.double(at: 3)
        let h = JSArgs.double(at: 4)
        let savePath = JSArgs.optString(at: 5)
        return VisionEngine.cropImage(sourcePath: src, regionPt: NodeRect(x: x, y: y, width: w, height: h), saveRelPath: savePath)
    }

    /// JS 调用: images.compareRegionChange(regionOrNull?, prevToken?, pixelDiffThreshold?)
    func compareRegionChange() -> [String: Any] {
        if session?.throwCancelledIfNeeded() == true { return ["ok": false, "percent": 0.0, "changed": false, "error": "cancelled"] }
        let region = JSArgs.rect(from: JSArgs.value(at: 0))
        let prevToken = JSArgs.optString(at: 1)
        let thr = JSArgs.int(at: 2, default: 18)
        return VisionEngine.compareRegionChange(regionPt: region, prevToken: prevToken, pixelDiffThreshold: thr)
    }

    /// JS 调用: images.waitScreenChange(regionOrOpts?, timeoutMs?, minPercent?)
    func waitScreenChange() -> [String: Any] {
        guard let session = session, !session.throwCancelledIfNeeded() else {
            return ["changed": false, "percent": 0.0, "costMs": 0]
        }
        var region: NodeRect?
        var timeoutMs = 10_000
        var intervalMs = 250
        var minPercent = 1.5
        var pixelDiffThreshold = 18

        let arg0 = JSArgs.value(at: 0)
        if let a0 = arg0 {
            if a0.isNumber {
                timeoutMs = max(100, Int(a0.toInt32()))
                minPercent = max(0.1, JSArgs.double(at: 1, default: 1.5))
            } else if a0.isArray {
                region = JSArgs.rect(from: a0)
                timeoutMs = max(100, JSArgs.int(at: 1, default: 10_000))
                minPercent = max(0.1, JSArgs.double(at: 2, default: 1.5))
            } else if a0.isObject {
                if let rVal = a0.objectForKeyedSubscript("region"), !rVal.isUndefined, !rVal.isNull {
                    region = JSArgs.rect(from: rVal)
                } else {
                    region = JSArgs.rect(from: a0)
                }
                if let tVal = a0.objectForKeyedSubscript("timeoutMs"), tVal.isNumber {
                    timeoutMs = max(100, Int(tVal.toInt32()))
                } else if let tArg = JSArgs.value(at: 1), tArg.isNumber {
                    timeoutMs = max(100, Int(tArg.toInt32()))
                }
                if let iv = a0.objectForKeyedSubscript("intervalMs"), iv.isNumber {
                    intervalMs = max(80, Int(iv.toInt32()))
                }
                if let mp = a0.objectForKeyedSubscript("minPercent"), mp.isNumber {
                    let d = mp.toDouble()
                    if d.isFinite && d > 0 { minPercent = d }
                } else if let mpArg = JSArgs.value(at: 2), mpArg.isNumber {
                    let d = mpArg.toDouble()
                    if d.isFinite && d > 0 { minPercent = d }
                }
                if let pt = a0.objectForKeyedSubscript("pixelDiffThreshold"), pt.isNumber {
                    pixelDiffThreshold = max(1, Int(pt.toInt32()))
                }
            }
        } else {
            timeoutMs = max(100, JSArgs.int(at: 1, default: 10_000))
            minPercent = max(0.1, JSArgs.double(at: 2, default: 1.5))
        }

        let startUptime = ProcessInfo.processInfo.systemUptime
        let base = VisionEngine.compareRegionChange(regionPt: region, prevToken: nil, pixelDiffThreshold: pixelDiffThreshold)
        guard (base["ok"] as? Bool) == true, let baseToken = base["token"] as? String else {
            return ["changed": false, "percent": 0.0, "costMs": 0, "error": base["error"] ?? "初始采样失败"]
        }

        let deadline = startUptime + Double(timeoutMs) / 1000.0
        var lastPct = 0.0
        while ProcessInfo.processInfo.systemUptime < deadline && !session.isCancelled {
            session.interruptibleSleep(ms: intervalMs)
            if session.throwCancelledIfNeeded() {
                return ["changed": false, "percent": lastPct, "costMs": Int((ProcessInfo.processInfo.systemUptime - startUptime) * 1000.0)]
            }
            let cur = VisionEngine.compareRegionChange(regionPt: region, prevToken: baseToken, pixelDiffThreshold: pixelDiffThreshold)
            let pct = (cur["percent"] as? Double) ?? 0.0
            lastPct = pct
            if pct >= minPercent {
                return [
                    "changed": true,
                    "percent": pct,
                    "costMs": Int((ProcessInfo.processInfo.systemUptime - startUptime) * 1000.0)
                ]
            }
        }
        return [
            "changed": false,
            "percent": lastPct,
            "costMs": Int((ProcessInfo.processInfo.systemUptime - startUptime) * 1000.0)
        ]
    }

    /// JS 调用: images.getImageSize(path)
    func getImageSize() -> [String: Any]? {
        if session?.throwCancelledIfNeeded() == true { return nil }
        return VisionEngine.getImageSize(path: JSArgs.string(at: 0))
    }

    /// JS 调用: images.resizeImage(srcPath, dstPath, width, height, quality?)
    func resizeImage() -> [String: Any] {
        if session?.throwCancelledIfNeeded() == true { return ["ok": false, "error": "cancelled"] }
        let src = JSArgs.string(at: 0)
        let dst = JSArgs.string(at: 1)
        let w = JSArgs.int(at: 2, default: 0)
        let h = JSArgs.int(at: 3, default: 0)
        let q = JSArgs.double(at: 4, default: 0.88)
        return VisionEngine.resizeImage(sourcePath: src, destRelPath: dst, targetWidth: w, targetHeight: h, quality: q)
    }
}

// MARK: - 7. 全局弹窗守护器 (watcher)

@objc protocol JSWatcherExport: JSExport {
    func register()
    func unregister(_ name: String)
    func clear()
    func checkNow() -> Int
}

struct WatcherRule {
    let name: String
    let selector: JSNodeSelector
    let callback: JSManagedValue
    weak var vm: JSVirtualMachine?
    weak var owner: AnyObject?
}

@objc final class JSWatcherBridge: NSObject, JSWatcherExport {
    private weak var session: JSExecutionSession?
    init(session: JSExecutionSession) { self.session = session }

    func register() {
        guard let session = session,
              let ctx = JSContext.current() else { return }
        let name = JSArgs.string(at: 0)
        guard !name.isEmpty,
              let selVal = JSArgs.value(at: 1),
              let selObj = selVal.toObjectOf(JSNodeSelector.self) as? JSNodeSelector,
              let fnVal = JSArgs.value(at: 2),
              let managed = JSManagedValue(value: fnVal) else {
            LogStore.shared.warn("watcher.register 参数无效 (需要: name, node()选择器, 回调函数)")
            return
        }
        ctx.virtualMachine.addManagedReference(managed, withOwner: self)
        session.registerWatcherRule(WatcherRule(
            name: name,
            selector: selObj,
            callback: managed,
            vm: ctx.virtualMachine,
            owner: self
        ))
    }

    func unregister(_ name: String) {
        session?.unregisterWatcherRule(name: name)
    }

    func clear() {
        session?.clearWatcherRules()
    }

    func checkNow() -> Int {
        session?.evaluateWatchersIfNeeded(force: true) ?? 0
    }
}

// MARK: - 8. 多线程安全原子 JSON 键值持久化数据库 (storage，紧凑 JSON + 200ms 防抖刷盘，落盘于 Documents/data/storage/<namespace>.json)

@objc protocol JSStorageExport: JSExport {
    func open(_ namespace: String) -> JSStorageBridge
    func get() -> Any?
    func set() -> Bool
    func incr() -> Double
    func has(_ key: String) -> Bool
    func keys() -> [String]
    func all() -> [String: Any]
    func remove(_ key: String)
    func clear()
    func flush() -> Bool
}

@objc final class JSStorageBridge: NSObject, JSStorageExport {
    private static let storeLock = NSRecursiveLock()
    private static let diskWriteLock = NSLock()
    private static let persistQueue = DispatchQueue(label: "com.iautojs.storage.persist", qos: .utility)
    private static var memoryNamespaces: [String: [String: Any]] = [:]
    private static var dirtyNamespaces: Set<String> = []
    private static var flushScheduled: Bool = false
    private static var lifecycleHookInstalled: Bool = false

    private let legacyPrefix = "com.iautojs.script.storage."
    private let namespace: String

    override convenience init() {
        self.init(namespace: "default")
    }

    init(namespace rawNamespace: String) {
        let cleaned = rawNamespace
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "..", with: "_")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
        self.namespace = cleaned.isEmpty ? "default" : String(cleaned.prefix(64))
        super.init()
        Self.installLifecycleFlushHooksIfNeeded()
    }

    private static func installLifecycleFlushHooksIfNeeded() {
        storeLock.lock()
        let already = lifecycleHookInstalled
        lifecycleHookInstalled = true
        storeLock.unlock()
        guard !already else { return }

        let nc = NotificationCenter.default
        let names: [Notification.Name] = [
            UIApplication.willResignActiveNotification,
            UIApplication.didEnterBackgroundNotification,
            UIApplication.willTerminateNotification
        ]
        for n in names {
            nc.addObserver(forName: n, object: nil, queue: nil) { _ in
                _ = JSStorageBridge.flushAllPending()
            }
        }
    }

    /// 同步排空所有待落盘的脏命名空间（严格遵循 diskWriteLock -> storeLock 锁序，绝无死锁与旧快照反覆覆盖）
    @discardableResult
    static func flushAllPending() -> Bool {
        diskWriteLock.lock()
        defer { diskWriteLock.unlock() }

        storeLock.lock()
        let toFlush = Array(dirtyNamespaces)
        dirtyNamespaces.removeAll()
        flushScheduled = false
        var snapshots: [(String, [String: Any])] = []
        snapshots.reserveCapacity(toFlush.count)
        for ns in toFlush {
            if let dict = memoryNamespaces[ns] {
                snapshots.append((ns, dict))
            }
        }
        storeLock.unlock()

        var allOk = true
        for (ns, dict) in snapshots {
            guard JSONSerialization.isValidJSONObject(dict),
                  let data = try? JSONSerialization.data(withJSONObject: dict, options: []) else {
                allOk = false
                continue
            }
            if !JSFileSystemBridge.writeRawData(relativePath: "storage/\(ns).json", data: data) {
                allOk = false
            }
        }
        return allOk
    }

    func open(_ namespace: String) -> JSStorageBridge {
        JSStorageBridge(namespace: namespace)
    }

    func flush() -> Bool {
        Self.flushAllPending()
    }

    private var storageRelativePath: String {
        "storage/\(namespace).json"
    }

    private func loadNamespaceDictLocked() -> [String: Any] {
        if let cached = Self.memoryNamespaces[namespace] {
            return cached
        }
        var loaded: [String: Any] = [:]
        if let url = JSFileSystemBridge.resolveSafeDataURL(storageRelativePath),
           let data = try? Data(contentsOf: url),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            loaded = obj
        }
        Self.memoryNamespaces[namespace] = loaded
        return loaded
    }

    @discardableResult
    private func saveNamespaceDictLocked(_ dict: [String: Any]) -> Bool {
        guard JSONSerialization.isValidJSONObject(dict) else { return false }
        Self.memoryNamespaces[namespace] = dict
        Self.dirtyNamespaces.insert(namespace)
        if !Self.flushScheduled {
            Self.flushScheduled = true
            Self.persistQueue.asyncAfter(deadline: .now() + 0.20) {
                _ = Self.flushAllPending()
            }
        }
        return true
    }

    private static func sanitizeJSONValue(_ raw: Any?) -> Any? {
        guard let val = raw else { return nil }
        if val is NSNull { return NSNull() }
        if let s = val as? String { return s }
        if let b = val as? Bool { return b }
        if let n = val as? NSNumber {
            if !n.doubleValue.isFinite { return 0 }
            return n
        }
        if let arr = val as? [Any] {
            return arr.map { sanitizeJSONValue($0) ?? NSNull() }
        }
        if let dict = val as? [AnyHashable: Any] {
            var out: [String: Any] = [:]
            for (k, v) in dict {
                if let cleanV = sanitizeJSONValue(v) {
                    out[String(describing: k)] = cleanV
                }
            }
            return out
        }
        return String(describing: val)
    }

    func get() -> Any? {
        let key = JSArgs.string(at: 0)
        let defVal = JSArgs.rawValue(at: 1)
        let fallback: Any? = defVal.map { $0.isNull ? NSNull() : ($0.toObject() as Any) }
        guard !key.isEmpty else { return fallback }

        Self.storeLock.lock()
        defer { Self.storeLock.unlock() }
        let dict = loadNamespaceDictLocked()
        if let hit = dict[key] {
            if hit is NSNull {
                return NSNull()
            }
            return hit
        }
        // 向下兼容读取早期版本写在 UserDefaults 中的旧键值
        if namespace == "default", let legacy = UserDefaults.standard.string(forKey: legacyPrefix + key) {
            return legacy
        }
        return fallback
    }

    @discardableResult
    func set() -> Bool {
        let key = JSArgs.string(at: 0)
        guard !key.isEmpty else { return false }
        // 使用 rawValue 保留 JS null 语义；仅未传或显式 undefined 时删除键
        guard let rawVal = JSArgs.rawValue(at: 1) else {
            remove(key)
            return true
        }
        let cleanObj = rawVal.isNull ? NSNull() : (Self.sanitizeJSONValue(rawVal.toObject()) ?? NSNull())
        Self.storeLock.lock()
        defer { Self.storeLock.unlock() }
        var dict = loadNamespaceDictLocked()
        dict[key] = cleanObj
        return saveNamespaceDictLocked(dict)
    }

    /// 原子数值自增/自减计数器：storage.incr("today_likes", 1) -> 最新数值
    func incr() -> Double {
        let key = JSArgs.string(at: 0)
        let delta = JSArgs.double(at: 1, default: 1.0)
        guard !key.isEmpty else { return 0 }
        Self.storeLock.lock()
        defer { Self.storeLock.unlock() }
        var dict = loadNamespaceDictLocked()
        var current = 0.0
        if let n = dict[key] as? NSNumber {
            current = n.doubleValue
        } else if let s = dict[key] as? String, let parsed = Double(s) {
            current = parsed
        }
        let next = current + (delta.isFinite ? delta : 0.0)
        if next.rounded() == next && abs(next) < Double(Int64.max) {
            dict[key] = Int64(next)
        } else {
            dict[key] = next
        }
        _ = saveNamespaceDictLocked(dict)
        return next
    }

    func has(_ key: String) -> Bool {
        guard !key.isEmpty else { return false }
        Self.storeLock.lock()
        defer { Self.storeLock.unlock() }
        let dict = loadNamespaceDictLocked()
        if dict[key] != nil { return true }
        if namespace == "default", UserDefaults.standard.object(forKey: legacyPrefix + key) != nil {
            return true
        }
        return false
    }

    func keys() -> [String] {
        Self.storeLock.lock()
        defer { Self.storeLock.unlock() }
        return loadNamespaceDictLocked().keys.sorted()
    }

    func all() -> [String: Any] {
        Self.storeLock.lock()
        defer { Self.storeLock.unlock() }
        return loadNamespaceDictLocked()
    }

    func remove(_ key: String) {
        guard !key.isEmpty else { return }
        Self.storeLock.lock()
        defer { Self.storeLock.unlock() }
        var dict = loadNamespaceDictLocked()
        dict.removeValue(forKey: key)
        _ = saveNamespaceDictLocked(dict)
        if namespace == "default" {
            UserDefaults.standard.removeObject(forKey: legacyPrefix + key)
        }
    }

    func clear() {
        Self.storeLock.lock()
        defer { Self.storeLock.unlock() }
        _ = saveNamespaceDictLocked([:])
        if namespace == "default" {
            let defaults = UserDefaults.standard
            for k in defaults.dictionaryRepresentation().keys where k.hasPrefix(legacyPrefix) {
                defaults.removeObject(forKey: k)
            }
        }
    }
}

// MARK: - 9. 独立会话全功能同步/并发 HTTP 客户端与文件上传下载 (http)

private final class NoRedirectSessionDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

@objc protocol JSHttpExport: JSExport {
    func request() -> [String: Any]
    func get() -> [String: Any]
    func postJSON() -> [String: Any]
    func postForm() -> [String: Any]
    func put() -> [String: Any]
    func delete() -> [String: Any]
    func patch() -> [String: Any]
    func head() -> [String: Any]
    func uploadFile() -> [String: Any]
    func batch() -> [[String: Any]]
    func download() -> [String: Any]
}

@objc final class JSHttpBridge: NSObject, JSHttpExport {
    private static let noRedirectDelegate = NoRedirectSessionDelegate()

    private static let cookieSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.waitsForConnectivity = false
        cfg.httpMaximumConnectionsPerHost = 6
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        return URLSession(configuration: cfg)
    }()

    private static let ephemeralSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.waitsForConnectivity = false
        cfg.httpMaximumConnectionsPerHost = 6
        cfg.httpShouldSetCookies = false
        cfg.httpCookieAcceptPolicy = .never
        cfg.urlCache = nil
        return URLSession(configuration: cfg)
    }()

    private static let noRedirectCookieSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.waitsForConnectivity = false
        cfg.httpMaximumConnectionsPerHost = 6
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        return URLSession(configuration: cfg, delegate: noRedirectDelegate, delegateQueue: nil)
    }()

    private static let noRedirectEphemeralSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.waitsForConnectivity = false
        cfg.httpMaximumConnectionsPerHost = 6
        cfg.httpShouldSetCookies = false
        cfg.httpCookieAcceptPolicy = .never
        cfg.urlCache = nil
        return URLSession(configuration: cfg, delegate: noRedirectDelegate, delegateQueue: nil)
    }()

    private weak var session: JSExecutionSession?
    init(session: JSExecutionSession? = nil) { self.session = session }

    private static func selectSession(useCookies: Bool, followRedirects: Bool) -> URLSession {
        if followRedirects {
            return useCookies ? cookieSession : ephemeralSession
        }
        return useCookies ? noRedirectCookieSession : noRedirectEphemeralSession
    }

    private static func parseHeaders(_ jsVal: JSValue?) -> [String: String] {
        guard let v = jsVal, v.isObject, let rawDict = v.toDictionary() else { return [:] }
        return parseHeadersDict(rawDict)
    }

    private static func parseHeadersDict(_ rawDict: [AnyHashable: Any]) -> [String: String] {
        var out: [String: String] = [:]
        for (k, val) in rawDict {
            if val is NSNull { continue }
            out[String(describing: k)] = String(describing: val)
        }
        return out
    }

    private static func encodeJSONJSValue(_ payloadVal: JSValue?) -> Data? {
        guard let v = payloadVal, !v.isUndefined else { return nil }
        if v.isString {
            return v.toString()?.data(using: .utf8)
        } else if v.isNull {
            return Data("null".utf8)
        } else if v.isBoolean {
            return Data((v.toBool() ? "true" : "false").utf8)
        } else if v.isNumber, let num = v.toNumber() {
            return Data(num.stringValue.utf8)
        } else if let obj = v.toObject(), JSONSerialization.isValidJSONObject(obj) {
            return try? JSONSerialization.data(withJSONObject: obj, options: [])
        }
        return nil
    }

    private static func encodeJSONAny(_ obj: Any?) -> Data? {
        guard let val = obj else { return nil }
        if val is NSNull { return Data("null".utf8) }
        if let s = val as? String { return Data(s.utf8) }
        if let b = val as? Bool { return Data((b ? "true" : "false").utf8) }
        if let n = val as? NSNumber { return Data(n.stringValue.utf8) }
        if JSONSerialization.isValidJSONObject(val) {
            return try? JSONSerialization.data(withJSONObject: val, options: [])
        }
        return nil
    }

    private static func formURLEncode(_ dict: [AnyHashable: Any]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let pairs: [String] = dict.compactMap { k, v in
            if v is NSNull { return nil }
            let ks = String(describing: k).addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
            let vs = String(describing: v).addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
            return "\(ks)=\(vs)"
        }
        return Data(pairs.joined(separator: "&").utf8)
    }

    private static func inferMimeType(for fileName: String) -> String {
        switch (fileName as NSString).pathExtension.lowercased() {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "mp4": return "video/mp4"
        case "mov": return "video/quicktime"
        case "mp3": return "audio/mpeg"
        case "wav": return "audio/wav"
        case "json": return "application/json"
        case "txt", "log", "csv": return "text/plain; charset=utf-8"
        case "pdf": return "application/pdf"
        case "zip": return "application/zip"
        default: return "application/octet-stream"
        }
    }

    /// 通用全方法请求: http.request({ url, method?, headers?, body?, json?, form?, timeoutMs?, useCookies?, followRedirects?, maxBytes? })
    func request() -> [String: Any] {
        if session?.throwCancelledIfNeeded() == true { return ["status": 0, "ok": false, "body": "", "error": "cancelled"] }
        guard let optVal = JSArgs.value(at: 0), optVal.isObject, let optDict = optVal.toDictionary() else {
            return ["status": 0, "ok": false, "body": "", "error": "http.request 参数必须为配置对象"]
        }
        return executeRequestSpec(optDict)
    }

    private func executeRequestSpec(_ spec: [AnyHashable: Any]) -> [String: Any] {
        let urlStr = (spec["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let method = ((spec["method"] as? String) ?? "GET").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        var headers = (spec["headers"] as? [AnyHashable: Any]).map(Self.parseHeadersDict) ?? [:]
        let timeoutMs = max(500, (spec["timeoutMs"] as? NSNumber)?.intValue ?? 10_000)
        let useCookies = (spec["useCookies"] as? Bool) ?? true
        let followRedirects = (spec["followRedirects"] as? Bool) ?? true
        let maxBytes = max(4096, min(32 * 1024 * 1024, (spec["maxBytes"] as? NSNumber)?.intValue ?? (8 * 1024 * 1024)))

        var bodyData: Data?
        if let jsonVal = spec["json"] {
            bodyData = Self.encodeJSONAny(jsonVal)
            if !headers.keys.contains(where: { $0.lowercased() == "content-type" }) {
                headers["Content-Type"] = "application/json; charset=utf-8"
            }
        } else if let formDict = spec["form"] as? [AnyHashable: Any] {
            bodyData = Self.formURLEncode(formDict)
            if !headers.keys.contains(where: { $0.lowercased() == "content-type" }) {
                headers["Content-Type"] = "application/x-www-form-urlencoded; charset=utf-8"
            }
        } else if let bodyVal = spec["body"] {
            if let str = bodyVal as? String {
                bodyData = Data(str.utf8)
            } else if !(bodyVal is NSNull) {
                bodyData = Self.encodeJSONAny(bodyVal)
            }
        }

        return performRequest(
            urlStr: urlStr,
            method: method.isEmpty ? "GET" : method,
            body: bodyData,
            headers: headers,
            timeoutMs: timeoutMs,
            useCookies: useCookies,
            followRedirects: followRedirects,
            maxBytes: maxBytes
        )
    }

    func get() -> [String: Any] {
        if session?.throwCancelledIfNeeded() == true { return ["status": 0, "ok": false, "body": "", "error": "cancelled"] }
        let urlStr = JSArgs.string(at: 0)
        let headers = Self.parseHeaders(JSArgs.value(at: 1))
        let timeoutMs = max(500, JSArgs.int(at: 2, default: 10_000))
        return performRequest(urlStr: urlStr, method: "GET", body: nil, headers: headers, timeoutMs: timeoutMs)
    }

    func head() -> [String: Any] {
        if session?.throwCancelledIfNeeded() == true { return ["status": 0, "ok": false, "body": "", "error": "cancelled"] }
        let urlStr = JSArgs.string(at: 0)
        let headers = Self.parseHeaders(JSArgs.value(at: 1))
        let timeoutMs = max(500, JSArgs.int(at: 2, default: 10_000))
        return performRequest(urlStr: urlStr, method: "HEAD", body: nil, headers: headers, timeoutMs: timeoutMs)
    }

    func delete() -> [String: Any] {
        if session?.throwCancelledIfNeeded() == true { return ["status": 0, "ok": false, "body": "", "error": "cancelled"] }
        let urlStr = JSArgs.string(at: 0)
        let headers = Self.parseHeaders(JSArgs.value(at: 1))
        let timeoutMs = max(500, JSArgs.int(at: 2, default: 10_000))
        return performRequest(urlStr: urlStr, method: "DELETE", body: nil, headers: headers, timeoutMs: timeoutMs)
    }

    func postJSON() -> [String: Any] {
        performJSONMethod("POST")
    }

    func put() -> [String: Any] {
        performJSONMethod("PUT")
    }

    func patch() -> [String: Any] {
        performJSONMethod("PATCH")
    }

    private func performJSONMethod(_ method: String) -> [String: Any] {
        if session?.throwCancelledIfNeeded() == true { return ["status": 0, "ok": false, "body": "", "error": "cancelled"] }
        let urlStr = JSArgs.string(at: 0)
        // 使用 rawValue 保留 null 语义，http.postJSON(url, null) 精准发送 "null"
        let jsonData = Self.encodeJSONJSValue(JSArgs.rawValue(at: 1))
        var headers = Self.parseHeaders(JSArgs.value(at: 2))
        if !headers.keys.contains(where: { $0.lowercased() == "content-type" }) {
            headers["Content-Type"] = "application/json; charset=utf-8"
        }
        let timeoutMs = max(500, JSArgs.int(at: 3, default: 10_000))
        return performRequest(urlStr: urlStr, method: method, body: jsonData, headers: headers, timeoutMs: timeoutMs)
    }

    /// 表单提交: http.postForm(url, formObj, headers?, timeoutMs?)
    func postForm() -> [String: Any] {
        if session?.throwCancelledIfNeeded() == true { return ["status": 0, "ok": false, "body": "", "error": "cancelled"] }
        let urlStr = JSArgs.string(at: 0)
        var bodyData: Data?
        if let fVal = JSArgs.value(at: 1) {
            if fVal.isString {
                bodyData = fVal.toString()?.data(using: .utf8)
            } else if fVal.isObject, let dict = fVal.toDictionary() {
                bodyData = Self.formURLEncode(dict)
            }
        }
        var headers = Self.parseHeaders(JSArgs.value(at: 2))
        if !headers.keys.contains(where: { $0.lowercased() == "content-type" }) {
            headers["Content-Type"] = "application/x-www-form-urlencoded; charset=utf-8"
        }
        let timeoutMs = max(500, JSArgs.int(at: 3, default: 10_000))
        return performRequest(urlStr: urlStr, method: "POST", body: bodyData, headers: headers, timeoutMs: timeoutMs)
    }

    /// multipart/form-data 文件上传: http.uploadFile(url, fieldName, relFilePath, opts?)
    func uploadFile() -> [String: Any] {
        if session?.throwCancelledIfNeeded() == true { return ["status": 0, "ok": false, "body": "", "error": "cancelled"] }
        let urlStr = JSArgs.string(at: 0)
        let fieldName = JSArgs.string(at: 1, default: "file")
        let relPath = JSArgs.string(at: 2)
        guard !relPath.isEmpty,
              let fileURL = JSFileSystemBridge.resolveSafeDataURL(relPath),
              FileManager.default.fileExists(atPath: fileURL.path) else {
            return ["status": 0, "ok": false, "body": "", "error": "待上传文件不存在: \(relPath)"]
        }
        let fileSize = ((try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size]) as? NSNumber)?.intValue ?? 0
        guard fileSize <= 25 * 1024 * 1024 else {
            return ["status": 0, "ok": false, "body": "", "error": "单次上传文件超过 25MB 内存保护上限"]
        }
        guard let fileData = try? Data(contentsOf: fileURL) else {
            return ["status": 0, "ok": false, "body": "", "error": "读取待上传文件失败: \(relPath)"]
        }

        var headers: [String: String] = [:]
        var extraFields: [String: String] = [:]
        var fileName = fileURL.lastPathComponent
        var mimeType = Self.inferMimeType(for: fileName)
        var timeoutMs = 30_000
        var useCookies = true

        if let optVal = JSArgs.value(at: 3), optVal.isObject, let optDict = optVal.toDictionary() {
            if let hdrs = optDict["headers"] as? [AnyHashable: Any] {
                headers = Self.parseHeadersDict(hdrs)
            }
            if let flds = optDict["fields"] as? [AnyHashable: Any] {
                extraFields = Self.parseHeadersDict(flds)
            }
            if let fn = optDict["fileName"] as? String, !fn.isEmpty { fileName = fn }
            if let mt = optDict["mimeType"] as? String, !mt.isEmpty { mimeType = mt }
            if let t = (optDict["timeoutMs"] as? NSNumber)?.intValue { timeoutMs = max(1000, t) }
            if let uc = optDict["useCookies"] as? Bool { useCookies = uc }
        }

        let boundary = "----iAutoJSBoundary\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        var body = Data()
        for (k, v) in extraFields {
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"\(k)\"\r\n\r\n".utf8))
            body.append(Data("\(v)\r\n".utf8))
        }
        let safeField = fieldName.isEmpty ? "file" : fieldName
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"\(safeField)\"; filename=\"\(fileName)\"\r\n".utf8))
        body.append(Data("Content-Type: \(mimeType)\r\n\r\n".utf8))
        body.append(fileData)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        headers["Content-Type"] = "multipart/form-data; boundary=\(boundary)"
        return performRequest(
            urlStr: urlStr,
            method: "POST",
            body: body,
            headers: headers,
            timeoutMs: timeoutMs,
            useCookies: useCookies
        )
    }

    /// 原生 GCD 并发批量 HTTP 请求: http.batch([{ url, method?, headers?, json?, timeoutMs? }, ...], { concurrency?: 4 })
    func batch() -> [[String: Any]] {
        if session?.throwCancelledIfNeeded() == true { return [] }
        guard let arrVal = JSArgs.value(at: 0), arrVal.isArray, let rawItems = arrVal.toArray(), !rawItems.isEmpty else {
            return []
        }
        var concurrency = 4
        if let optVal = JSArgs.value(at: 1) {
            if optVal.isNumber {
                concurrency = max(1, min(8, Int(optVal.toInt32())))
            } else if optVal.isObject, let c = optVal.objectForKeyedSubscript("concurrency"), c.isNumber {
                concurrency = max(1, min(8, Int(c.toInt32())))
            }
        }

        let specs: [[AnyHashable: Any]] = rawItems.map { item in
            if let dict = item as? [AnyHashable: Any] {
                return dict
            }
            if let s = item as? String {
                return ["url": s, "method": "GET"]
            }
            return [:]
        }

        var results = Array<[String: Any]>(repeating: ["status": 0, "ok": false, "body": "", "error": "unexecuted"], count: specs.count)
        let resLock = NSLock()
        let group = DispatchGroup()
        let gate = DispatchSemaphore(value: concurrency)
        let workQueue = DispatchQueue(label: "com.iautojs.http.batch", qos: .userInitiated, attributes: .concurrent)

        for (idx, spec) in specs.enumerated() {
            if session?.isCancelled == true { break }
            gate.wait()
            if session?.isCancelled == true {
                gate.signal()
                break
            }
            group.enter()
            workQueue.async { [weak self] in
                defer {
                    gate.signal()
                    group.leave()
                }
                guard let self = self else { return }
                let resp: [String: Any]
                if self.session?.isCancelled == true {
                    resp = ["status": 0, "ok": false, "body": "", "error": "cancelled"]
                } else {
                    resp = self.executeRequestSpec(spec)
                }
                resLock.lock()
                results[idx] = resp
                resLock.unlock()
            }
        }
        group.wait()
        _ = session?.throwCancelledIfNeeded()
        return results
    }

    /// 流式下载远程文件到沙盒 Documents/data/<saveRelPath>（零内存膨胀，支持自定义 headers 与极速停止）
    /// JS 调用: http.download(url, saveRelPath, timeoutMsOrOpts?)
    func download() -> [String: Any] {
        if session?.throwCancelledIfNeeded() == true {
            return ["ok": false, "status": 0, "error": "cancelled"]
        }
        let urlStr = JSArgs.string(at: 0)
        let saveRelPath = JSArgs.string(at: 1)
        var timeoutMs = 60_000
        var customHeaders: [String: String] = [:]
        var useCookies = true
        if let arg2 = JSArgs.value(at: 2) {
            if arg2.isNumber {
                timeoutMs = max(1000, Int(arg2.toInt32()))
            } else if arg2.isObject, let opt = arg2.toDictionary() {
                if let t = (opt["timeoutMs"] as? NSNumber)?.intValue { timeoutMs = max(1000, t) }
                if let h = opt["headers"] as? [AnyHashable: Any] { customHeaders = Self.parseHeadersDict(h) }
                if let uc = opt["useCookies"] as? Bool { useCookies = uc }
            }
        }

        guard let url = URL(string: urlStr) else {
            return ["ok": false, "status": 0, "error": "无效的下载 URL: \(urlStr)"]
        }
        guard !saveRelPath.isEmpty,
              let destURL = JSFileSystemBridge.resolveSafeDataURL(saveRelPath),
              destURL != JSFileSystemBridge.dataRootURL else {
            return ["ok": false, "status": 0, "error": "无效的保存路径: \(saveRelPath)"]
        }

        let sem = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var statusCode = 0
        var savedBytes = 0
        var errMsg = ""

        var req = URLRequest(url: url, timeoutInterval: Double(timeoutMs) / 1000.0)
        req.httpMethod = "GET"
        for (k, v) in customHeaders {
            req.setValue(v, forHTTPHeaderField: k)
        }

        let urlSession = Self.selectSession(useCookies: useCookies, followRedirects: true)
        let task = urlSession.downloadTask(with: req) { tmpURL, resp, err in
            lock.lock()
            if let httpResp = resp as? HTTPURLResponse {
                statusCode = httpResp.statusCode
            }
            if let err = err {
                errMsg = err.localizedDescription
            } else if !(200...299).contains(statusCode) && statusCode != 0 {
                errMsg = "HTTP 状态码异常: \(statusCode)"
            } else if let tmpURL = tmpURL {
                JSFileSystemBridge.withFileLock {
                    do {
                        try FileManager.default.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                        if FileManager.default.fileExists(atPath: destURL.path) {
                            try FileManager.default.removeItem(at: destURL)
                        }
                        try FileManager.default.moveItem(at: tmpURL, to: destURL)
                        let attrs = try? FileManager.default.attributesOfItem(atPath: destURL.path)
                        savedBytes = (attrs?[.size] as? NSNumber)?.intValue ?? 0
                    } catch {
                        errMsg = "保存文件失败: \(error.localizedDescription)"
                    }
                }
            } else {
                errMsg = "未收到下载文件数据"
            }
            lock.unlock()
            sem.signal()
        }
        task.resume()

        let deadline = ProcessInfo.processInfo.systemUptime + Double(timeoutMs) / 1000.0 + 1.0
        var finished = false
        while ProcessInfo.processInfo.systemUptime < deadline {
            if session?.throwCancelledIfNeeded() == true {
                task.cancel()
                return ["ok": false, "status": 0, "path": saveRelPath, "bytes": 0, "error": "cancelled"]
            }
            if sem.wait(timeout: .now() + 0.05) == .success {
                finished = true
                break
            }
        }
        if !finished {
            task.cancel()
            lock.lock()
            if errMsg.isEmpty {
                errMsg = "下载超时 (>\(timeoutMs)ms)"
            }
            lock.unlock()
        }

        lock.lock()
        let finalStatus = statusCode
        let finalBytes = savedBytes
        let finalErr = errMsg
        lock.unlock()

        var out: [String: Any] = [
            "ok": finalErr.isEmpty,
            "status": finalStatus,
            "path": saveRelPath,
            "bytes": finalBytes
        ]
        if !finalErr.isEmpty {
            out["error"] = finalErr
        }
        return out
    }

    private func performRequest(
        urlStr: String,
        method: String,
        body: Data?,
        headers: [String: String],
        timeoutMs: Int,
        useCookies: Bool = true,
        followRedirects: Bool = true,
        maxBytes: Int = 8 * 1024 * 1024
    ) -> [String: Any] {
        guard let url = URL(string: urlStr) else {
            return ["status": 0, "ok": false, "body": "", "headers": [:], "error": "无效的 URL: \(urlStr)"]
        }
        var req = URLRequest(url: url, timeoutInterval: Double(timeoutMs) / 1000.0)
        req.httpMethod = method
        req.httpBody = body
        for (k, v) in headers {
            req.setValue(v, forHTTPHeaderField: k)
        }

        let sem = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var statusCode = 0
        var respBody = ""
        var respHeaders: [String: String] = [:]
        var finalURLStr = urlStr
        var respByteCount = 0
        var truncated = false
        var errMsg = ""

        let urlSession = Self.selectSession(useCookies: useCookies, followRedirects: followRedirects)
        let task = urlSession.dataTask(with: req) { data, resp, err in
            lock.lock()
            if let httpResp = resp as? HTTPURLResponse {
                statusCode = httpResp.statusCode
                if let u = httpResp.url?.absoluteString {
                    finalURLStr = u
                }
                for (k, v) in httpResp.allHeaderFields {
                    respHeaders[String(describing: k)] = String(describing: v)
                }
            }
            if let data = data {
                respByteCount = data.count
                let slice: Data
                if data.count > maxBytes {
                    slice = data.prefix(maxBytes)
                    truncated = true
                } else {
                    slice = data
                }
                respBody = String(data: slice, encoding: .utf8)
                    ?? String(data: slice, encoding: .isoLatin1)
                    ?? ""
            }
            if let err = err {
                errMsg = err.localizedDescription
            }
            lock.unlock()
            sem.signal()
        }
        task.resume()

        let deadline = ProcessInfo.processInfo.systemUptime + Double(timeoutMs) / 1000.0 + 0.5
        var finished = false
        while ProcessInfo.processInfo.systemUptime < deadline {
            if session?.throwCancelledIfNeeded() == true {
                task.cancel()
                return ["status": 0, "ok": false, "body": "", "headers": [:], "error": "cancelled"]
            }
            if sem.wait(timeout: .now() + 0.05) == .success {
                finished = true
                break
            }
        }
        if !finished {
            task.cancel()
            lock.lock()
            if errMsg.isEmpty {
                errMsg = "HTTP 请求超时 (>\(timeoutMs)ms)"
            }
            lock.unlock()
        }

        lock.lock()
        let finalStatus = statusCode
        let finalBody = respBody
        let finalHeaders = respHeaders
        let finalURL = finalURLStr
        let finalBytes = respByteCount
        let finalTrunc = truncated
        let finalErr = errMsg
        lock.unlock()

        var out: [String: Any] = [
            "status": finalStatus,
            "ok": (200...299).contains(finalStatus) && finalErr.isEmpty,
            "body": finalBody,
            "headers": finalHeaders,
            "finalURL": finalURL,
            "bytes": finalBytes
        ]
        if finalTrunc {
            out["truncated"] = true
        }
        if !finalErr.isEmpty {
            out["error"] = finalErr
        }
        return out
    }
}

// MARK: - 10. 画中画悬浮窗控制 (pip)

@objc protocol JSPiPExport: JSExport {
    func setStatus(_ statusText: String)
}

@objc final class JSPiPBridge: NSObject, JSPiPExport {
    private weak var runtime: JSRuntime?
    init(runtime: JSRuntime) { self.runtime = runtime }

    func setStatus(_ statusText: String) {
        runtime?.onPiPStatusUpdate?(statusText)
    }
}

// MARK: - 11. 真·原生独立 VM 多线程引擎 (threads.*)

@objc protocol JSThreadHandleExport: JSExport {
    var id: Int { get }
    func isAlive() -> Bool
    func interrupt()
    func stop()
    func join() -> Bool
}

@objc final class JSThreadHandle: NSObject, JSThreadHandleExport {
    let id: Int
    private let childSession: JSExecutionSession
    private weak var parentSession: JSExecutionSession?
    private let stateLock = NSLock()
    private let finishSignal = DispatchSemaphore(value: 0)
    private var aliveFlag: Bool = true

    init(id: Int, childSession: JSExecutionSession, parentSession: JSExecutionSession?) {
        self.id = id
        self.childSession = childSession
        self.parentSession = parentSession
    }

    func markFinished() {
        stateLock.lock()
        let wasAlive = aliveFlag
        aliveFlag = false
        stateLock.unlock()
        if wasAlive {
            finishSignal.signal()
        }
    }

    func isAlive() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return aliveFlag
    }

    func interrupt() {
        childSession.cancel()
    }

    func stop() {
        childSession.cancel()
    }

    /// JS 调用: th.join(timeoutMs?) -> 子线程已完成返回 true，超时或父线程停止返回 false
    func join() -> Bool {
        let timeoutMs = JSArgs.int(at: 0, default: 0)
        let hasTimeout = timeoutMs > 0
        let deadline = ProcessInfo.processInfo.systemUptime + Double(max(0, timeoutMs)) / 1000.0
        while isAlive() {
            if parentSession?.throwCancelledIfNeeded() == true {
                return false
            }
            if hasTimeout {
                let rem = deadline - ProcessInfo.processInfo.systemUptime
                if rem <= 0 { return false }
                let waitSec = min(0.08, rem)
                if finishSignal.wait(timeout: .now() + waitSec) == .success {
                    // 归还信号防止重复 join 阻塞
                    finishSignal.signal()
                    return true
                }
            } else {
                if finishSignal.wait(timeout: .now() + 0.08) == .success {
                    finishSignal.signal()
                    return true
                }
            }
        }
        return true
    }
}

@objc protocol JSThreadsNativeExport: JSExport {
    func startSource(_ fnSource: String, _ initDataJSON: String?) -> JSThreadHandle?
    func setSharedRaw()
    func getSharedRaw(_ key: String) -> String?
    func clearShared()
    func stopAll()
}

@objc final class JSThreadsNativeBridge: NSObject, JSThreadsNativeExport {
    private static let idLock = NSLock()
    private static var nextThreadId: Int = 1
    private static var activeThreadCount: Int = 0

    private weak var session: JSExecutionSession?
    private weak var runtime: JSRuntime?

    init(session: JSExecutionSession, runtime: JSRuntime) {
        self.session = session
        self.runtime = runtime
    }

    func startSource(_ fnSource: String, _ initDataJSON: String?) -> JSThreadHandle? {
        guard let parentSession = session,
              let runtime = runtime,
              !parentSession.throwCancelledIfNeeded() else { return nil }
        let trimmed = fnSource.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        Self.idLock.lock()
        if Self.activeThreadCount >= 6 {
            Self.idLock.unlock()
            LogStore.shared.warn("threads.start 已达并发上限 (6 线程)，拒绝新建子线程以防 2GB 机型 OOM")
            return nil
        }
        Self.activeThreadCount += 1
        let tid = Self.nextThreadId
        Self.nextThreadId += 1
        Self.idLock.unlock()

        let rootRef = parentSession.rootSession ?? parentSession
        let childSession = JSExecutionSession(
            runtime: runtime,
            packageContext: parentSession.packageContext,
            isChildThread: true,
            rootSession: rootRef
        )
        parentSession.registerChildSession(childSession)
        let handle = JSThreadHandle(id: tid, childSession: childSession, parentSession: parentSession)
        let capturedInitJSON = initDataJSON

        DispatchQueue.global(qos: .userInitiated).async { [weak runtime, weak parentSession] in
            VisionEngine.bindCurrentThreadPackageImagesDirectory(childSession.packageImagesDirectory)
            defer {
                VisionEngine.bindCurrentThreadPackageImagesDirectory(nil)
                // 注意：不要在子线程退出时清空全局共享的 VisionEngine / NodeSnapshotCache 微缓存，以免破坏主线程或其他子线程的锁帧快照！
                Self.idLock.lock()
                Self.activeThreadCount = max(0, Self.activeThreadCount - 1)
                Self.idLock.unlock()
                parentSession?.unregisterChildSession(childSession)
                handle.markFinished()
            }
            guard let runtime = runtime, !childSession.isCancelled else { return }
            autoreleasepool {
                guard let childCtx = JSContext() else { return }
                runtime.registerChildContext(childCtx, id: tid)
                defer {
                    runtime.unregisterChildContext(id: tid)
                    childSession.clearWatcherRules()
                    JSGarbageCollect(childCtx.jsGlobalContextRef)
                }
                childCtx.exceptionHandler = { _, ex in
                    guard let ex = ex else { return }
                    let msg = ex.toString() ?? "未知子线程 JS 异常"
                    if !msg.contains("__IAUTOJS_CANCELLED__") {
                        LogStore.shared.error("[子线程 #\(tid)] JS 异常: \(msg)")
                    }
                }
                runtime.injectGlobals(into: childCtx, session: childSession)
                _ = childCtx.evaluateScript(PreludeJS.source, withSourceURL: URL(string: "iautojs:///prelude.js"))
                if let rawInit = capturedInitJSON, !rawInit.isEmpty {
                    childCtx.setObject(rawInit as NSString, forKeyedSubscript: "__threadInitDataJSON" as NSString)
                }
                let wrapped = """
                (function() {
                  var __arg = undefined;
                  if (typeof __threadInitDataJSON === "string") {
                    try { __arg = JSON.parse(__threadInitDataJSON); } catch (_) { __arg = __threadInitDataJSON; }
                    globalThis.__threadData = __arg;
                  }
                  return (\(trimmed))(__arg);
                })();
                """
                let topRes = childCtx.evaluateScript(wrapped, withSourceURL: URL(string: "iautojs:///thread_\(tid).js"))
                runtime.drainJSEventLoop(in: childCtx, session: childSession, topResult: topRes)
            }
        }
        return handle
    }

    func setSharedRaw() {
        if session?.throwCancelledIfNeeded() == true { return }
        let key = JSArgs.string(at: 0)
        guard !key.isEmpty else { return }
        let jsonStr = JSArgs.optString(at: 1)
        session?.setSharedValue(key: key, jsonValue: jsonStr)
    }

    func getSharedRaw(_ key: String) -> String? {
        if session?.throwCancelledIfNeeded() == true { return nil }
        guard !key.isEmpty else { return nil }
        return session?.getSharedValue(key: key)
    }

    func clearShared() {
        session?.clearSharedValues()
    }

    func stopAll() {
        session?.cancelAllChildren()
    }
}

// MARK: - JSRuntime 管理器

final class JSRuntime: ObservableObject {
    @Published private(set) var isRunning: Bool = false
    @Published private(set) var activeScriptName: String = ""

    private let driverLock = NSLock()
    private var _driver: AutomationDriver
    var driver: AutomationDriver {
        get {
            driverLock.lock()
            defer { driverLock.unlock() }
            return _driver
        }
        set {
            driverLock.lock()
            _driver = newValue
            driverLock.unlock()
        }
    }

    weak var scriptStore: ScriptStore?
    weak var packageStore: PackageStore?
    weak var keepAliveManager: KeepAlivePiPManager?
    weak var cloudAgent: CloudAgent?
    var onPiPStatusUpdate: ((String) -> Void)?
    /// 触发手机弹窗 Toast: (message, showTopBanner, durationMs)
    var onToastRequest: ((String, Bool, Int) -> Void)?

    private final class WeakJSContextBox {
        weak var value: JSContext?
        init(_ value: JSContext) { self.value = value }
    }

    private let queue = DispatchQueue(label: "com.iautojs.jsruntime", qos: .userInitiated)
    private let stateLock = NSLock()
    private var runningFlag = false
    private var activeMainSession: JSExecutionSession?
    private var activeEvalSessions: [Int: JSExecutionSession] = [:]
    private var nextEvalSessionId: Int = 900000
    private weak var activeMainContext: JSContext?
    private var activeChildContexts: [Int: WeakJSContextBox] = [:]

    fileprivate func registerChildContext(_ ctx: JSContext, id: Int) {
        stateLock.lock()
        activeChildContexts[id] = WeakJSContextBox(ctx)
        stateLock.unlock()
    }

    fileprivate func unregisterChildContext(id: Int) {
        stateLock.lock()
        activeChildContexts.removeValue(forKey: id)
        stateLock.unlock()
    }

    var isCancelled: Bool {
        stateLock.lock()
        let session = activeMainSession
        stateLock.unlock()
        return session?.isCancelled ?? false
    }

    init(driver: AutomationDriver = InactiveProbeDriver()) {
        self._driver = driver
        MemoryAndDeviceMonitor.shared.activeJSContextProvider = { [weak self] in
            guard let self = self else { return nil }
            self.stateLock.lock()
            defer { self.stateLock.unlock() }
            return self.activeMainContext
        }
        MemoryAndDeviceMonitor.shared.activeJSContextsProvider = { [weak self] in
            guard let self = self else { return [] }
            self.stateLock.lock()
            defer { self.stateLock.unlock() }
            var list: [JSContext] = []
            if let main = self.activeMainContext {
                list.append(main)
            }
            for box in self.activeChildContexts.values {
                if let c = box.value {
                    list.append(c)
                }
            }
            return list
        }
    }

    /// 异步执行长生命周期 JS 自动化脚本或加密脚本包（带会话隔离、子线程联动销毁与退出自动内存排空）
    @discardableResult
    func run(
        code: String,
        name: String = "inline.js",
        packageContext: JSExecutionPackageContext? = nil,
        completion: ((Bool, String?) -> Void)? = nil
    ) -> Bool {
        let session = JSExecutionSession(runtime: self, packageContext: packageContext, isChildThread: false)
        stateLock.lock()
        if runningFlag {
            let curName = activeScriptName
            stateLock.unlock()
            LogStore.shared.warn("已有脚本正在运行 (\(curName))，请先停止后再启动。")
            completion?(false, "已有脚本正在运行")
            return false
        }
        runningFlag = true
        activeMainSession = session
        stateLock.unlock()

        if let pkgImgDir = session.packageImagesDirectory {
            VisionEngine.activePackageImagesDirectory = pkgImgDir
            VisionEngine.clearCaches()
        } else {
            VisionEngine.activePackageImagesDirectory = nil
        }

        DispatchQueue.main.async {
            self.isRunning = true
            self.activeScriptName = name
        }
        onPiPStatusUpdate?(name)
        LogStore.shared.info("开始执行脚本: \(name) (\(code.count) 字符)")

        queue.async { [weak self] in
            guard let self = self else { return }
            if session.isCancelled {
                // 若任务在排队启动前就被紧急停止，跳过 VM 初始化与 PreludeJS 加载
                self.stateLock.lock()
                self.activeMainSession = nil
                self.runningFlag = false
                self.stateLock.unlock()
                DispatchQueue.main.async {
                    self.isRunning = false
                    self.activeScriptName = ""
                }
                return
            }
            var uncaughtError: String?
            VisionEngine.bindCurrentThreadPackageImagesDirectory(session.packageImagesDirectory)

            defer {
                VisionEngine.bindCurrentThreadPackageImagesDirectory(nil)
                session.cancelAllChildren()
                session.clearWatcherRules()
                NodeSnapshotCache.shared.resetAllLocks()
                VisionEngine.resetAllScreenLocks()
                VisionEngine.activePackageImagesDirectory = nil
                JSStorageBridge.flushAllPending()

                self.stateLock.lock()
                let ctxToCollect = self.activeMainContext
                self.activeMainContext = nil
                self.activeMainSession = nil
                self.runningFlag = false
                self.stateLock.unlock()

                if let ctx = ctxToCollect {
                    JSGarbageCollect(ctx.jsGlobalContextRef)
                }
                SelfRunnerBridge.clearCachedAXElements()
                SelfRunnerBridge.relieveMemoryPressure()

                DispatchQueue.main.async {
                    self.isRunning = false
                    self.activeScriptName = ""
                }
                self.onPiPStatusUpdate?("待命")
                let ok = !session.isCancelled && (uncaughtError == nil)
                completion?(ok, uncaughtError)
            }

            autoreleasepool {
                guard let context = JSContext() else {
                    uncaughtError = "无法初始化 JSContext"
                    LogStore.shared.error("无法初始化 JSContext")
                    return
                }
                self.stateLock.lock()
                self.activeMainContext = context
                self.stateLock.unlock()

                context.exceptionHandler = { _, exception in
                    guard let ex = exception else { return }
                    let msg = ex.toString() ?? "未知 JS 异常"
                    if msg.contains("__IAUTOJS_CANCELLED__") {
                        LogStore.shared.warn("脚本已被用户安全停止。")
                    } else {
                        let line = ex.objectForKeyedSubscript("line")?.toInt32() ?? 0
                        uncaughtError = "行 \(line): \(msg)"
                        LogStore.shared.error("JS 异常 (行 \(line)): \(msg)")
                    }
                }

                self.injectGlobals(into: context, session: session)
                _ = context.evaluateScript(PreludeJS.source, withSourceURL: URL(string: "iautojs:///prelude.js"))
                let start = Date()
                let safeNameEnc = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "script.js"
                let topResult = context.evaluateScript(code, withSourceURL: URL(string: "iautojs:///\(safeNameEnc)"))
                if uncaughtError == nil {
                    self.drainJSEventLoop(in: context, session: session, topResult: topResult)
                }
                let costMs = Int(Date().timeIntervalSince(start) * 1000)
                if !session.isCancelled && uncaughtError == nil {
                    LogStore.shared.info("脚本执行结束: \(name) (耗时 \(costMs) ms)")
                }
            }
        }
        return true
    }

    /// 每次单步调用 __stepEventLoop 并立即退出 JS 栈帧让 JavaScriptCore 自动排空 async/await 微任务队列
    fileprivate func drainJSEventLoop(in context: JSContext, session: JSExecutionSession, topResult: JSValue?) {
        guard !session.isCancelled else { return }
        if let top = topResult, !top.isUndefined, !top.isNull,
           let trackFn = context.objectForKeyedSubscript("__trackTopPromise"), !trackFn.isUndefined {
            _ = trackFn.call(withArguments: [top])
        }
        guard let stepFn = context.objectForKeyedSubscript("__stepEventLoop"), !stepFn.isUndefined else {
            return
        }
        var orphanTicks = 0
        while !session.isCancelled {
            guard let res = stepFn.call(withArguments: []), res.isNumber else { break }
            let waitMs = Int(res.toInt32())
            if waitMs < 0 {
                break
            }
            if waitMs == 15 {
                orphanTicks += 1
                if orphanTicks > 1200 { break } // 保护孤立未决 Promise 最多等待约 18s
            } else {
                orphanTicks = 0
            }
            if waitMs > 0 {
                session.interruptibleSleep(ms: min(waitMs, 60))
            }
        }
    }

    /// 停止当前正在运行的主脚本会话及其派生出的全部后台子线程
    func stop() {
        stateLock.lock()
        let wasRunning = runningFlag
        let session = activeMainSession
        let evals = Array(activeEvalSessions.values)
        stateLock.unlock()

        session?.cancel()
        for es in evals {
            es.cancel()
        }
        if wasRunning || !evals.isEmpty {
            LogStore.shared.warn("已发送停止信号（主线程、子线程与 eval 会话即将安全退出）...")
        }
    }

    fileprivate func injectGlobals(into context: JSContext, session: JSExecutionSession) {
        let logBlock: @convention(block) () -> Void = { [weak session] in
            if session?.throwCancelledIfNeeded() == true { return }
            let line = JSArgs.all().map { $0.toString() ?? "undefined" }.joined(separator: " ")
            LogStore.shared.js(line)
        }
        context.setObject(logBlock, forKeyedSubscript: "log" as NSString)

        let logLevelBlock: @convention(block) () -> Void = { [weak session] in
            if session?.throwCancelledIfNeeded() == true { return }
            let lv = JSArgs.string(at: 0, default: "JS").uppercased()
            let msg = JSArgs.string(at: 1)
            switch lv {
            case "WARN": LogStore.shared.warn(msg)
            case "ERROR": LogStore.shared.error(msg)
            case "INFO": LogStore.shared.info(msg)
            default: LogStore.shared.js(msg)
            }
        }
        context.setObject(logLevelBlock, forKeyedSubscript: "__logLevel" as NSString)

        let logErrorBlock: @convention(block) () -> Void = { [weak session] in
            if session?.throwCancelledIfNeeded() == true { return }
            let msg = JSArgs.string(at: 0)
            LogStore.shared.error(msg)
        }
        context.setObject(logErrorBlock, forKeyedSubscript: "__logError" as NSString)

        let suppressVolStopBlock: @convention(block) () -> Void = { [weak self] in
            let sec = JSArgs.double(at: 0, default: 2.5)
            self?.keepAliveManager?.suppressVolumeEmergencyStop(seconds: sec)
        }
        context.setObject(suppressVolStopBlock, forKeyedSubscript: "__suppressVolumeEmergencyStop" as NSString)

        let sleepBlock: @convention(block) (Int) -> Void = { [weak session] ms in
            guard let session = session else { return }
            session.interruptibleSleep(ms: ms)
        }
        context.setObject(sleepBlock, forKeyedSubscript: "sleep" as NSString)

        let stoppedBlock: @convention(block) () -> Bool = { [weak session] in
            session?.isCancelled ?? true
        }
        context.setObject(stoppedBlock, forKeyedSubscript: "isStopped" as NSString)

        let nodeFactory: @convention(block) () -> JSNodeSelector? = { [weak session] in
            guard let activeSession = session else { return nil }
            return JSNodeSelector(session: activeSession)
        }
        context.setObject(nodeFactory, forKeyedSubscript: "node" as NSString)

        // 原生区域极速节点抓取与多坐标批量节点识别钩子（支持 0~1 跨机型比例范围/坐标与逻辑 pt）
        let nodesInRegionBlock: @convention(block) () -> [JSNodeObject] = { [weak session] in
            guard let activeSession = session, !activeSession.throwCancelledIfNeeded() else { return [] }
            guard let rectArg = JSArgs.value(at: 0), let rawRect = JSArgs.rect(from: rectArg) else { return [] }
            let maxNodes = max(20, JSArgs.int(at: 1, default: 260))
            let mapper = CoordinateMapper.current()
            let resolved = rawRect.resolvedForScreen(width: mapper.screenWidthPt, height: mapper.screenHeightPt)
            let list = activeSession.driver.snapshotNodesInRegion(resolved, maxNodes: maxNodes, visibleOnly: true)
            let treeCtx = NodeTreeSnapshotContext(nodes: list)
            return list.map { JSNodeObject(node: $0, treeContext: treeCtx, session: activeSession) }
        }
        context.setObject(nodesInRegionBlock, forKeyedSubscript: "__findNodesInRegion" as NSString)

        let nodesAtPointsBlock: @convention(block) () -> [String: Any] = { [weak session] in
            guard let activeSession = session, !activeSession.throwCancelledIfNeeded() else {
                return ["nodes": [], "hits": []]
            }
            guard let ptsVal = JSArgs.value(at: 0), ptsVal.isArray, let rawArr = ptsVal.toArray() else {
                return ["nodes": [], "hits": []]
            }
            var parsedPts: [[Double]] = []
            for item in rawArr {
                if let pair = item as? [Any], pair.count >= 2,
                   let xNum = pair[0] as? NSNumber,
                   let yNum = pair[1] as? NSNumber {
                    parsedPts.append([xNum.doubleValue, yNum.doubleValue])
                } else if let dict = item as? [String: Any],
                          let xNum = dict["x"] as? NSNumber,
                          let yNum = dict["y"] as? NSNumber {
                    parsedPts.append([xNum.doubleValue, yNum.doubleValue])
                }
            }
            guard !parsedPts.isEmpty else { return ["nodes": [], "hits": []] }
            let maxLocalDepth = max(2, min(5, JSArgs.int(at: 1, default: 4)))
            let (uiNodes, rawHits) = activeSession.driver.snapshotNodesAtPoints(parsedPts, maxLocalDepth: maxLocalDepth)
            let treeCtx = NodeTreeSnapshotContext(nodes: uiNodes)
            var jsNodesByUid: [String: JSNodeObject] = [:]
            let jsNodes: [JSNodeObject] = uiNodes.map { n in
                let obj = JSNodeObject(node: n, treeContext: treeCtx, session: activeSession)
                jsNodesByUid[n.uid] = obj
                return obj
            }
            var formattedHits: [[String: Any]] = []
            for h in rawHits {
                let uid = (h["nodeUid"] as? String) ?? ""
                var entry: [String: Any] = [
                    "index": (h["index"] as? Int) ?? 0,
                    "x": (h["x"] as? Double) ?? 0,
                    "y": (h["y"] as? Double) ?? 0,
                    "hit": (h["hit"] as? Bool) ?? false,
                    "nodeUid": uid
                ]
                if let matchedObj = jsNodesByUid[uid] {
                    entry["node"] = matchedObj
                }
                formattedHits.append(entry)
            }
            return ["nodes": jsNodes, "hits": formattedHits]
        }
        context.setObject(nodesAtPointsBlock, forKeyedSubscript: "__recognizeNodesAtPoints" as NSString)

        // 系统小白点 (AssistiveTouch / 辅助触控) 原生状态直读与底层切换钩子
        let isAssistiveTouchBlock: @convention(block) () -> Bool = {
            SelfRunnerBridge.isAssistiveTouchEnabled()
        }
        let trySetAssistiveTouchBlock: @convention(block) () -> Bool = {
            let en = JSArgs.bool(at: 0, default: false)
            return SelfRunnerBridge.trySetAssistiveTouchDirect(en)
        }
        context.setObject(isAssistiveTouchBlock, forKeyedSubscript: "__isAssistiveTouchEnabled" as NSString)
        context.setObject(trySetAssistiveTouchBlock, forKeyedSubscript: "__trySetAssistiveTouchDirect" as NSString)

        // 零 main.sync 读取设备屏幕、机型与硬件指标
        let snap = DeviceMetricsCache.shared.snapshot
        let mapper = CoordinateMapper(screenWidthPt: snap.widthPt, screenHeightPt: snap.heightPt, scale: snap.scale)
        let hostAppName = (Bundle.main.infoDictionary?["CFBundleDisplayName"] as? String)
            ?? (Bundle.main.infoDictionary?["CFBundleName"] as? String)
            ?? "iAutoJS"
        let deviceDict: [String: Any] = [
            "model": snap.model,
            "modelName": snap.humanModelName,
            "name": snap.deviceName,
            "machine": snap.hardwareMachine,
            "hasHomeButton": snap.hasPhysicalHomeButton,
            "systemVersion": snap.systemVersion,
            "iosMajorVersion": snap.iosMajorVersion,
            "totalRAMMB": snap.totalRAMMB,
            "isLowMemoryDevice": snap.isLowMemoryDevice,
            "width": mapper.screenWidthPt,
            "height": mapper.screenHeightPt,
            "scale": mapper.scale,
            "pixelWidth": mapper.pixelWidth,
            "pixelHeight": mapper.pixelHeight,
            "pid": Int(SelfRunnerBridge.currentProcessID()),
            "appBundleId": Bundle.main.bundleIdentifier ?? "com.iautojs.runner",
            "appName": hostAppName,
            "driverActive": driver.isActive
        ]
        let screenMetricsBlock: @convention(block) () -> [String: Any] = {
            let cur = DeviceMetricsCache.shared.snapshot
            let curMapper = CoordinateMapper(screenWidthPt: cur.widthPt, screenHeightPt: cur.heightPt, scale: cur.scale)
            return [
                "width": curMapper.screenWidthPt,
                "height": curMapper.screenHeightPt,
                "scale": curMapper.scale,
                "pixelWidth": curMapper.pixelWidth,
                "pixelHeight": curMapper.pixelHeight,
                "orientation": cur.orientationRaw
            ]
        }
        context.setObject(screenMetricsBlock, forKeyedSubscript: "__getDeviceMetrics" as NSString)
        context.setObject(deviceDict, forKeyedSubscript: "device" as NSString)
        context.setObject((session.packageContext?.entryDirectory ?? "") as NSString, forKeyedSubscript: "__entryModuleDir" as NSString)

        // 锁帧批处理、节点裁剪参数、设备健康遥测、省电护航与保活控制原生钩子
        let lockSnapBlock: @convention(block) () -> Void = {
            NodeSnapshotCache.shared.lockSnapshot()
            VisionEngine.lockScreenSnapshot()
        }
        let unlockSnapBlock: @convention(block) () -> Void = {
            VisionEngine.unlockScreenSnapshot()
            NodeSnapshotCache.shared.unlockSnapshot()
        }
        context.setObject(lockSnapBlock, forKeyedSubscript: "__lockSnapshot" as NSString)
        context.setObject(unlockSnapBlock, forKeyedSubscript: "__unlockSnapshot" as NSString)

        let treeOptsBlock: @convention(block) () -> [String: Any] = {
            if let arg = JSArgs.value(at: 0), arg.isObject, let dict = arg.toDictionary() {
                let d = (dict["maxDepth"] as? NSNumber)?.intValue
                let n = (dict["maxNodes"] as? NSNumber)?.intValue
                let c = (dict["maxChildren"] as? NSNumber)?.intValue
                let sb = dict["includeSpringBoard"] as? Bool
                NodeSnapshotCache.shared.updateTreeOptions(maxDepth: d, maxNodes: n, maxChildren: c, includeSpringBoard: sb)
            }
            let cur = NodeSnapshotCache.shared.currentTreeOptions()
            return [
                "maxDepth": cur.maxDepth,
                "maxNodes": cur.maxNodes,
                "maxChildren": cur.maxChildren,
                "includeSpringBoard": cur.includeSpringBoard
            ]
        }
        context.setObject(treeOptsBlock, forKeyedSubscript: "__setTreeOptions" as NSString)

        let driverSettingsBlock: @convention(block) () -> [String: Any] = {
            if let arg = JSArgs.value(at: 0), arg.isObject, let dict = arg.toDictionary() {
                let d = (dict["maxDepth"] as? NSNumber)?.intValue ?? (dict["snapshotMaxDepth"] as? NSNumber)?.intValue
                let n = (dict["maxNodes"] as? NSNumber)?.intValue
                let c = (dict["maxChildren"] as? NSNumber)?.intValue
                let sb = dict["includeSpringBoard"] as? Bool
                let wq = dict["waitForQuiescence"] as? Bool
                let st = (dict["snapshotTimeoutMs"] as? NSNumber)?.intValue
                return NodeSnapshotCache.shared.updateDriverSettings(
                    maxDepth: d,
                    maxNodes: n,
                    maxChildren: c,
                    includeSpringBoard: sb,
                    waitForQuiescence: wq,
                    snapshotTimeoutMs: st
                )
            }
            return NodeSnapshotCache.shared.currentDriverSettings()
        }
        context.setObject(driverSettingsBlock, forKeyedSubscript: "__setDriverSettings" as NSString)

        let healthBlock: @convention(block) () -> [String: Any] = {
            MemoryAndDeviceMonitor.shared.healthDictionary()
        }
        context.setObject(healthBlock, forKeyedSubscript: "__deviceHealth" as NSString)

        let freeDiskBlock: @convention(block) () -> Double = {
            SelfRunnerBridge.freeDiskSpaceMB()
        }
        context.setObject(freeDiskBlock, forKeyedSubscript: "__freeDiskMB" as NSString)

        let powerSaveBlock: @convention(block) (Bool) -> Bool = { enabled in
            MemoryAndDeviceMonitor.shared.setPowerSaveMode(enabled)
            return enabled
        }
        context.setObject(powerSaveBlock, forKeyedSubscript: "__setPowerSave" as NSString)

        let setBrightnessBlock: @convention(block) (Double) -> Bool = { val in
            MemoryAndDeviceMonitor.shared.setScreenBrightness(val)
            return true
        }
        context.setObject(setBrightnessBlock, forKeyedSubscript: "__setBrightness" as NSString)

        let getBrightnessBlock: @convention(block) () -> Double = {
            MemoryAndDeviceMonitor.shared.getScreenBrightness()
        }
        context.setObject(getBrightnessBlock, forKeyedSubscript: "__getBrightness" as NSString)

        let keepScreenOnBlock: @convention(block) (Bool) -> Bool = { enabled in
            MemoryAndDeviceMonitor.shared.setKeepScreenOn(enabled)
            return enabled
        }
        context.setObject(keepScreenOnBlock, forKeyedSubscript: "__keepScreenOn" as NSString)

        let forceGCBlock: @convention(block) () -> [String: Any] = {
            MemoryAndDeviceMonitor.shared.performMemoryRelief(jsContext: JSContext.current(), reason: "JS主动调用gc()")
            return MemoryAndDeviceMonitor.shared.healthDictionary()
        }
        context.setObject(forceGCBlock, forKeyedSubscript: "__forceGC" as NSString)

        let keepAliveBlock: @convention(block) () -> [String: Any] = { [weak self] in
            guard let ka = self?.keepAliveManager else { return ["ok": false] }
            if let arg = JSArgs.value(at: 0) {
                if arg.isBoolean {
                    ka.setBackgroundAudioEnabled(arg.toBool())
                } else if arg.isObject, let dict = arg.toDictionary() {
                    if let audio = dict["audio"] as? Bool {
                        ka.setBackgroundAudioEnabled(audio)
                    }
                    if let loc = dict["location"] as? Bool {
                        ka.setLocationKeepAliveEnabled(loc)
                    }
                }
            } else {
                ka.setBackgroundAudioEnabled(true)
            }
            return [
                "ok": true,
                "audio": ka.isAudioKeepAliveEffective,
                "location": ka.isLocationKeepAliveEffective
            ]
        }
        context.setObject(keepAliveBlock, forKeyedSubscript: "__setKeepAlive" as NSString)

        // VPN 毫秒级状态探测、二维码扫描、防卡死画面指纹
        let detectVpnBlock: @convention(block) () -> [String: Any] = {
            SelfRunnerBridge.detectVPNStatus()
        }
        context.setObject(detectVpnBlock, forKeyedSubscript: "__detectVPN" as NSString)

        let scanQRBlock: @convention(block) () -> String? = {
            let region = JSArgs.rect(from: JSArgs.value(at: 0))
            return VisionEngine.scanQRCode(regionPt: region)
        }
        context.setObject(scanQRBlock, forKeyedSubscript: "__scanQRCode" as NSString)

        let visualHashBlock: @convention(block) () -> String = {
            VisionEngine.computeScreenVisualHash()
        }
        context.setObject(visualHashBlock, forKeyedSubscript: "__screenVisualHash" as NSString)

        // 手机弹窗 Toast（应用内底部安卓风胶囊 + 跨 App 顶部横幅通知）与原生阻塞对话框
        let toastBlock: @convention(block) () -> Bool = { [weak self] in
            let msg = JSArgs.string(at: 0)
            let banner = JSArgs.bool(at: 1, default: true)
            let durationMs = max(800, JSArgs.int(at: 2, default: 2500))
            guard !msg.isEmpty else { return false }
            self?.onPiPStatusUpdate?(msg)
            self?.onToastRequest?(msg, banner, durationMs)
            return true
        }
        context.setObject(toastBlock, forKeyedSubscript: "__showToast" as NSString)

        let dialogBlock: @convention(block) () -> [String: Any] = { [weak self, weak session] in
            let kind = JSArgs.string(at: 0, default: "alert")
            let title = JSArgs.string(at: 1, default: "iAutoJS")
            let message = JSArgs.string(at: 2, default: "")
            let defaultText = JSArgs.string(at: 3, default: "")
            return Self.presentBlockingAlert(
                kind: kind,
                title: title,
                message: message,
                defaultText: defaultText,
                session: session,
                runtime: self
            )
        }
        context.setObject(dialogBlock, forKeyedSubscript: "__showDialog" as NSString)

        // 动态 UI 配置表单读取、商业卡密状态读取与加密脚本包内存模块读取
        let uiCfgBlock: @convention(block) () -> [String: Any] = { [weak session] in
            session?.packageContext?.uiConfig ?? [:]
        }
        context.setObject(uiCfgBlock, forKeyedSubscript: "__getUIConfig" as NSString)

        let licInfoBlock: @convention(block) () -> [String: Any] = { [weak session] in
            session?.packageContext?.licenseInfo ?? ["licensed": true, "mode": "free"]
        }
        context.setObject(licInfoBlock, forKeyedSubscript: "__getLicenseInfo" as NSString)

        let cloudConnBlock: @convention(block) () -> [String: String] = { [weak self] in
            let fallbackBase = self?.packageStore?.packageServerBaseURL ?? ""
            if let cloud = self?.cloudAgent {
                return cloud.connectionContextSnapshot(fallbackServerURL: fallbackBase)
            }
            return [
                "httpBaseURL": PackageStore.normalizeServerHTTPBase(fallbackBase),
                "token": "",
                "deviceId": PackageStore.persistentHardwareDeviceId(),
                "alias": DeviceMetricsCache.shared.snapshot.deviceName
            ]
        }
        context.setObject(cloudConnBlock, forKeyedSubscript: "__cloudConnectionInfo" as NSString)

        let fsBridge = JSFileSystemBridge(scriptStore: scriptStore)
        let readModBlock: @convention(block) (String) -> [String: String]? = { [weak session] modPath in
            if let memHit = session?.packageContext?.resolveModule(modPath) {
                return ["resolvedPath": memHit.resolvedPath, "code": memHit.code]
            }
            if let diskCode = fsBridge.readScript(modPath) {
                return ["resolvedPath": modPath, "code": diskCode]
            }
            return nil
        }
        context.setObject(readModBlock, forKeyedSubscript: "__readModuleScript" as NSString)

        // 云控集群协同与人工打码接管钩子
        let cloudCfgBlock: @convention(block) () -> [String: Any] = { [weak self] in
            self?.cloudAgent?.taskConfigOverrideDictionary() ?? [:]
        }
        context.setObject(cloudCfgBlock, forKeyedSubscript: "__cloudGetConfig" as NSString)

        let cloudReportBlock: @convention(block) () -> Bool = { [weak self] in
            let evt = JSArgs.string(at: 0, default: "custom")
            let data = (JSArgs.value(at: 1)?.toDictionary() as? [String: Any]) ?? [:]
            self?.cloudAgent?.reportCustomEvent(eventName: evt, data: data)
            return true
        }
        context.setObject(cloudReportBlock, forKeyedSubscript: "__cloudReport" as NSString)

        let requestHumanBlock: @convention(block) () -> Bool = { [weak self, weak session] in
            if session?.throwCancelledIfNeeded() == true { return false }
            guard let self = self, let cloud = self.cloudAgent else { return false }
            let reason = JSArgs.string(at: 0, default: "请求人工处理验证码")
            let timeoutMs = JSArgs.int(at: 1, default: 300_000)
            return cloud.waitForHumanIntervention(reason: reason, timeoutMs: timeoutMs, runtime: self)
        }
        context.setObject(requestHumanBlock, forKeyedSubscript: "__requestHuman" as NSString)

        let sysBridge = JSSystemBridge()
        sysBridge.isCancelledCheck = { [weak session] in
            session?.throwCancelledIfNeeded() ?? false
        }
        sysBridge.onSuppressVolumeStop = { [weak self] sec in
            self?.keepAliveManager?.suppressVolumeEmergencyStop(seconds: sec)
        }

        context.setObject(JSGestureBridge(session: session), forKeyedSubscript: "gesture" as NSString)
        context.setObject(JSAppBridge(session: session), forKeyedSubscript: "app" as NSString)
        context.setObject(JSOCRBridge(session: session), forKeyedSubscript: "ocr" as NSString)
        context.setObject(JSImagesBridge(session: session), forKeyedSubscript: "images" as NSString)
        context.setObject(JSWatcherBridge(session: session), forKeyedSubscript: "watcher" as NSString)
        context.setObject(JSStorageBridge(), forKeyedSubscript: "storage" as NSString)
        context.setObject(JSHttpBridge(session: session), forKeyedSubscript: "http" as NSString)
        context.setObject(JSPiPBridge(runtime: self), forKeyedSubscript: "pip" as NSString)
        context.setObject(sysBridge, forKeyedSubscript: "sys" as NSString)
        context.setObject(JSCryptoBridge(), forKeyedSubscript: "crypto" as NSString)
        _ = context.evaluateScript("if (typeof crypto === 'object' && typeof crypto.digest === 'function') { crypto.hash = function(alg, text) { return crypto.digest(alg, text); }; }")
        context.setObject(JSThreadsNativeBridge(session: session, runtime: self), forKeyedSubscript: "__threadsNative" as NSString)
        context.setObject(fsBridge, forKeyedSubscript: "__fsNative" as NSString)
    }

    /// 主线程安全弹出可被脚本 stop() 随时中断的原生 UIAlertController（支持 alert / confirm / prompt）
    private static func presentBlockingAlert(
        kind: String,
        title: String,
        message: String,
        defaultText: String,
        session: JSExecutionSession?,
        runtime: JSRuntime?
    ) -> [String: Any] {
        if session?.throwCancelledIfNeeded() == true {
            return ["confirmed": false, "text": ""]
        }
        let lock = NSLock()
        var finished = false
        var confirmed = false
        var inputValue = defaultText
        weak var presentedAlert: UIAlertController?

        DispatchQueue.main.async {
            guard UIApplication.shared.applicationState == .active else {
                LogStore.shared.warn("\(kind)() 仅在前台生效，当前处于后台，已自动跳过并改发横幅提示。")
                runtime?.onToastRequest?("\(title): \(message)", true, 3000)
                lock.lock()
                confirmed = (kind == "alert")
                finished = true
                lock.unlock()
                return
            }

            let scene = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .first { $0.activationState == .foregroundActive }
                ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
            var topVC = scene?.windows.first(where: { $0.isKeyWindow })?.rootViewController
                ?? scene?.windows.first?.rootViewController
            while let next = topVC?.presentedViewController {
                topVC = next
            }
            guard let hostVC = topVC else {
                lock.lock()
                confirmed = (kind == "alert")
                finished = true
                lock.unlock()
                return
            }

            let alert = UIAlertController(title: title, message: message.isEmpty ? nil : message, preferredStyle: .alert)
            if kind == "prompt" {
                alert.addTextField { tf in
                    tf.text = defaultText
                }
            }
            if kind == "confirm" || kind == "prompt" {
                alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in
                    lock.lock()
                    confirmed = false
                    finished = true
                    lock.unlock()
                })
            }
            alert.addAction(UIAlertAction(title: "确定", style: .default) { _ in
                let txt = alert.textFields?.first?.text ?? defaultText
                lock.lock()
                confirmed = true
                inputValue = txt
                finished = true
                lock.unlock()
            })
            presentedAlert = alert
            hostVC.present(alert, animated: true)
        }

        let alertDeadline = Date().addingTimeInterval(120.0)
        while Date() < alertDeadline {
            lock.lock()
            let done = finished
            lock.unlock()
            if done { break }

            if session?.isCancelled == true {
                DispatchQueue.main.async {
                    presentedAlert?.dismiss(animated: false)
                }
                return ["confirmed": false, "text": ""]
            }
            Thread.sleep(forTimeInterval: 0.05)
        }

        lock.lock()
        let wasDone = finished
        let res: [String: Any] = ["confirmed": wasDone ? confirmed : (kind == "alert"), "text": inputValue, "timedOut": !wasDone]
        lock.unlock()
        if !wasDone {
            DispatchQueue.main.async {
                presentedAlert?.dismiss(animated: false)
            }
            LogStore.shared.warn("\(kind)() 等待用户操作超过 120s 已自动放行，防止脚本永久挂起")
        }
        return res
    }

    /// 供 AI 工具 (CLI / MCP / 云控) 单步执行一行极简 JS 表达式（注册进全局停止与内存 GC 监管，支持 /api/js/stop 中断）
    func evaluateQuickExpression(_ expression: String) -> [String: Any] {
        autoreleasepool {
            guard let context = JSContext() else {
                return ["ok": false, "error": "无法创建临时 JSContext"]
            }
            let evalSession = JSExecutionSession(runtime: self)
            stateLock.lock()
            let eid = nextEvalSessionId
            nextEvalSessionId += 1
            activeEvalSessions[eid] = evalSession
            activeChildContexts[eid] = WeakJSContextBox(context)
            stateLock.unlock()

            defer {
                stateLock.lock()
                activeEvalSessions.removeValue(forKey: eid)
                activeChildContexts.removeValue(forKey: eid)
                stateLock.unlock()
                evalSession.cancelAllChildren()
                evalSession.clearWatcherRules()
                JSStorageBridge.flushAllPending()
                JSGarbageCollect(context.jsGlobalContextRef)
            }

            var capturedError: String?
            context.exceptionHandler = { _, ex in
                if let ex = ex {
                    capturedError = ex.toString() ?? "JS 执行异常"
                }
            }
            injectGlobals(into: context, session: evalSession)
            _ = context.evaluateScript(PreludeJS.source, withSourceURL: URL(string: "iautojs:///prelude.js"))

            let t0 = Date()
            let resultVal = context.evaluateScript(expression, withSourceURL: URL(string: "iautojs:///eval.js"))
            let costMs = Int(Date().timeIntervalSince(t0) * 1000)

            if let err = capturedError {
                return ["ok": false, "costMs": costMs, "error": err]
            }
            var resultText = "undefined"
            if let v = resultVal, !v.isUndefined {
                if let jsonVal = context.objectForKeyedSubscript("JSON")?.invokeMethod("stringify", withArguments: [v]),
                   !jsonVal.isUndefined,
                   let s = jsonVal.toString() {
                    resultText = s
                } else {
                    resultText = v.toString() ?? "null"
                }
            }
            return [
                "ok": true,
                "costMs": costMs,
                "result": resultText
            ]
        }
    }
}
