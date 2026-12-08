//
//  JSRuntime.swift
//  iAutoJS 基于系统 JavaScriptCore 的脚本执行引擎（0 额外包体，支持协作式安全中断）
//

import Combine
import Foundation
import JavaScriptCore
import UIKit

/// 从 JSContext.currentArguments() 安全读取可选参数的辅助工具
private enum JSArgs {
    static func all() -> [JSValue] {
        (JSContext.currentArguments() as? [JSValue]) ?? []
    }

    static func double(at index: Int, default defaultValue: Double = 0.0) -> Double {
        let args = all()
        guard index < args.count else { return defaultValue }
        let v = args[index]
        if v.isUndefined || v.isNull { return defaultValue }
        let d = v.toDouble()
        return d.isNaN ? defaultValue : d
    }

    static func int(at index: Int, default defaultValue: Int = 0) -> Int {
        let args = all()
        guard index < args.count else { return defaultValue }
        let v = args[index]
        if v.isUndefined || v.isNull { return defaultValue }
        return Int(v.toInt32())
    }
}

// MARK: - JSExport 桥接协议（多参/可选参统一采用零参签名 + JSContext.currentArguments，避免 selector 改名与编译坑）

@objc protocol JSNodeObjectExport: JSExport {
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

    func click() -> Bool
    func longClick() -> Bool
    func performClick() -> Bool
}

@objc final class JSNodeObject: NSObject, JSNodeObjectExport {
    private let node: UINode
    private weak var runtime: JSRuntime?

    init(node: UINode, runtime: JSRuntime) {
        self.node = node
        self.runtime = runtime
    }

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

    func click() -> Bool {
        guard let runtime = runtime else { return false }
        let jitter = abs(JSArgs.double(at: 0, default: 0.0))
        let dx = jitter > 0 ? Double.random(in: -jitter...jitter) : 0.0
        let dy = jitter > 0 ? Double.random(in: -jitter...jitter) : 0.0
        return runtime.driver.tap(x: node.bounds.centerX + dx, y: node.bounds.centerY + dy, durationMs: 40)
    }

    func longClick() -> Bool {
        guard let runtime = runtime else { return false }
        let ms = max(200, JSArgs.int(at: 0, default: 800))
        return runtime.driver.tap(x: node.bounds.centerX, y: node.bounds.centerY, durationMs: ms)
    }

    func performClick() -> Bool {
        runtime?.driver.performSemanticClick(nodeUid: node.uid) ?? false
    }
}

@objc protocol JSNodeSelectorExport: JSExport {
    func type(_ elementType: String) -> JSNodeSelector
    func text(_ value: String) -> JSNodeSelector
    func textContains(_ substring: String) -> JSNodeSelector
    func textMatches(_ pattern: String) -> JSNodeSelector
    func id(_ identifier: String) -> JSNodeSelector
    func idContains(_ substring: String) -> JSNodeSelector
    func visible(_ isVisible: Bool) -> JSNodeSelector
    func includeOffscreen() -> JSNodeSelector
    func enabled(_ isEnabled: Bool) -> JSNodeSelector
    func selected(_ isSelected: Bool) -> JSNodeSelector
    func boundsInside() -> JSNodeSelector
    func maxDepth(_ depth: Int) -> JSNodeSelector
    func includeSystemAlerts(_ include: Bool) -> JSNodeSelector

    func findAll() -> [JSNodeObject]
    func findOne() -> JSNodeObject?
    func exists() -> Bool
    func waitGone() -> Bool
}

@objc final class JSNodeSelector: NSObject, JSNodeSelectorExport {
    private let query = NodeQuery()
    private weak var runtime: JSRuntime?

    init(runtime: JSRuntime) {
        self.runtime = runtime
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

    func id(_ identifier: String) -> JSNodeSelector {
        query.idExact = identifier
        return self
    }

    func idContains(_ substring: String) -> JSNodeSelector {
        query.idContainsStr = substring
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

    /// JS 调用: boundsInside(x, y, width, height)
    func boundsInside() -> JSNodeSelector {
        let x = JSArgs.double(at: 0, default: 0)
        let y = JSArgs.double(at: 1, default: 0)
        let w = JSArgs.double(at: 2, default: 0)
        let h = JSArgs.double(at: 3, default: 0)
        query.boundsContainer = NodeRect(x: x, y: y, width: w, height: h)
        return self
    }

    func maxDepth(_ depth: Int) -> JSNodeSelector {
        query.maxDepthValue = max(1, depth)
        return self
    }

    func includeSystemAlerts(_ include: Bool) -> JSNodeSelector {
        query.includeSystemAlertsValue = include
        return self
    }

    func findAll() -> [JSNodeObject] {
        guard let runtime = runtime else { return [] }
        let mapper = CoordinateMapper.current()
        let raw = runtime.driver.snapshotNodes(
            maxDepth: query.maxDepthValue,
            includeSpringBoard: query.includeSystemAlertsValue,
            visibleOnly: query.visibleFilter ?? false
        )
        return query.filter(raw, mapper: mapper).map { JSNodeObject(node: $0, runtime: runtime) }
    }

    /// JS 调用: findOne(timeoutMs?, intervalMs?)
    func findOne() -> JSNodeObject? {
        guard let runtime = runtime else { return nil }
        let timeoutMs = max(0, JSArgs.int(at: 0, default: 0))
        let intervalMs = max(50, JSArgs.int(at: 1, default: 150))

        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        repeat {
            if runtime.isCancelled { return nil }
            if let first = findAll().first {
                return first
            }
            if timeoutMs == 0 || Date() >= deadline {
                break
            }
            runtime.interruptibleSleep(ms: intervalMs)
        } while !runtime.isCancelled && Date() < deadline

        return nil
    }

    func exists() -> Bool {
        findAll().first != nil
    }

    /// JS 调用: waitGone(timeoutMs, intervalMs?)
    func waitGone() -> Bool {
        guard let runtime = runtime else { return false }
        let timeoutMs = max(0, JSArgs.int(at: 0, default: 3000))
        let intervalMs = max(50, JSArgs.int(at: 1, default: 150))
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        while !runtime.isCancelled {
            if !exists() { return true }
            if Date() >= deadline { return false }
            runtime.interruptibleSleep(ms: intervalMs)
        }
        return false
    }
}

@objc protocol JSGestureExport: JSExport {
    func tap() -> Bool
    func tapNorm() -> Bool
    func longPress() -> Bool
    func swipe() -> Bool
    func swipeNorm() -> Bool
    func pressKey(_ key: String) -> Bool
    func inputText(_ text: String) -> Bool
}

@objc final class JSGestureBridge: NSObject, JSGestureExport {
    private weak var runtime: JSRuntime?
    init(runtime: JSRuntime) { self.runtime = runtime }

    /// JS 调用: gesture.tap(x, y, durationMs?)
    func tap() -> Bool {
        let x = JSArgs.double(at: 0)
        let y = JSArgs.double(at: 1)
        let ms = max(10, JSArgs.int(at: 2, default: 40))
        return runtime?.driver.tap(x: x, y: y, durationMs: ms) ?? false
    }

    /// JS 调用: gesture.tapNorm(nx, ny, durationMs?)
    func tapNorm() -> Bool {
        let nx = JSArgs.double(at: 0)
        let ny = JSArgs.double(at: 1)
        let ms = max(10, JSArgs.int(at: 2, default: 40))
        let pt = CoordinateMapper.current().normToPt(nx: nx, ny: ny)
        return runtime?.driver.tap(x: Double(pt.x), y: Double(pt.y), durationMs: ms) ?? false
    }

    /// JS 调用: gesture.longPress(x, y, durationMs?)
    func longPress() -> Bool {
        let x = JSArgs.double(at: 0)
        let y = JSArgs.double(at: 1)
        let ms = max(200, JSArgs.int(at: 2, default: 800))
        return runtime?.driver.tap(x: x, y: y, durationMs: ms) ?? false
    }

    /// JS 调用: gesture.swipe(x1, y1, x2, y2, durationMs?)
    func swipe() -> Bool {
        let x1 = JSArgs.double(at: 0)
        let y1 = JSArgs.double(at: 1)
        let x2 = JSArgs.double(at: 2)
        let y2 = JSArgs.double(at: 3)
        let ms = max(50, JSArgs.int(at: 4, default: 350))
        return runtime?.driver.swipe(x1: x1, y1: y1, x2: x2, y2: y2, durationMs: ms) ?? false
    }

    /// JS 调用: gesture.swipeNorm(nx1, ny1, nx2, ny2, durationMs?)
    func swipeNorm() -> Bool {
        let mapper = CoordinateMapper.current()
        let p1 = mapper.normToPt(nx: JSArgs.double(at: 0), ny: JSArgs.double(at: 1))
        let p2 = mapper.normToPt(nx: JSArgs.double(at: 2), ny: JSArgs.double(at: 3))
        let ms = max(50, JSArgs.int(at: 4, default: 350))
        return runtime?.driver.swipe(x1: Double(p1.x), y1: Double(p1.y), x2: Double(p2.x), y2: Double(p2.y), durationMs: ms) ?? false
    }

    func pressKey(_ key: String) -> Bool {
        runtime?.driver.pressKey(key) ?? false
    }

    func inputText(_ text: String) -> Bool {
        runtime?.driver.inputText(text) ?? false
    }
}

@objc protocol JSAppExport: JSExport {
    func launch(_ bundleId: String) -> Bool
    func terminate(_ bundleId: String) -> Bool
    func currentBundleId() -> String
}

@objc final class JSAppBridge: NSObject, JSAppExport {
    private weak var runtime: JSRuntime?
    init(runtime: JSRuntime) { self.runtime = runtime }

    func launch(_ bundleId: String) -> Bool { runtime?.driver.launchApp(bundleId: bundleId) ?? false }
    func terminate(_ bundleId: String) -> Bool { runtime?.driver.terminateApp(bundleId: bundleId) ?? false }
    func currentBundleId() -> String { runtime?.driver.currentBundleId() ?? "" }
}

// MARK: - JSRuntime 管理器

final class JSRuntime: ObservableObject {
    @Published private(set) var isRunning: Bool = false

    var driver: AutomationDriver

    private let queue = DispatchQueue(label: "com.iautojs.jsruntime", qos: .userInitiated)
    private let stateLock = NSLock()
    private var cancelledFlag = false
    private var runningFlag = false

    var isCancelled: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return cancelledFlag
    }

    init(driver: AutomationDriver = InactiveProbeDriver()) {
        self.driver = driver
    }

    /// 异步执行 JS 脚本（若已有脚本运行则拒绝重入）
    @discardableResult
    func run(code: String, name: String = "inline.js") -> Bool {
        stateLock.lock()
        if runningFlag {
            stateLock.unlock()
            LogStore.shared.warn("已有脚本正在运行，请先停止后再启动。")
            return false
        }
        runningFlag = true
        cancelledFlag = false
        stateLock.unlock()

        DispatchQueue.main.async { self.isRunning = true }
        LogStore.shared.info("开始执行脚本: \(name) (\(code.count) 字符)")

        queue.async { [weak self] in
            guard let self = self else { return }
            defer {
                self.stateLock.lock()
                self.runningFlag = false
                self.stateLock.unlock()
                DispatchQueue.main.async { self.isRunning = false }
            }

            guard let context = JSContext() else {
                LogStore.shared.error("无法初始化 JSContext")
                return
            }

            context.exceptionHandler = { _, exception in
                guard let ex = exception else { return }
                let msg = ex.toString() ?? "未知 JS 异常"
                if msg.contains("__IAUTOJS_CANCELLED__") {
                    LogStore.shared.warn("脚本已被用户安全停止。")
                } else {
                    let line = ex.objectForKeyedSubscript("line")?.toInt32() ?? 0
                    LogStore.shared.error("JS 异常 (行 \(line)): \(msg)")
                }
            }

            self.injectGlobals(into: context)
            let start = Date()
            _ = context.evaluateScript(code, withSourceURL: URL(string: "iautojs:///\(name)"))
            let costMs = Int(Date().timeIntervalSince(start) * 1000)
            if !self.isCancelled {
                LogStore.shared.info("脚本执行结束: \(name) (耗时 \(costMs) ms)")
            }
        }
        return true
    }

    /// 请求停止当前运行中的脚本
    func stop() {
        stateLock.lock()
        let wasRunning = runningFlag
        cancelledFlag = true
        stateLock.unlock()
        if wasRunning {
            LogStore.shared.warn("已发送停止信号，等待当前步骤退出...")
        }
    }

    /// 按 50ms 分片的可中断休眠
    func interruptibleSleep(ms: Int) {
        let clamped = max(0, ms)
        var elapsed = 0
        while elapsed < clamped && !isCancelled {
            let chunk = min(50, clamped - elapsed)
            Thread.sleep(forTimeInterval: Double(chunk) / 1000.0)
            elapsed += chunk
        }
    }

    private func injectGlobals(into context: JSContext) {
        // log(...args)
        let logBlock: @convention(block) () -> Void = {
            let line = JSArgs.all().map { $0.toString() ?? "undefined" }.joined(separator: " ")
            LogStore.shared.js(line)
        }
        context.setObject(logBlock, forKeyedSubscript: "log" as NSString)

        // sleep(ms)
        let sleepBlock: @convention(block) (Int) -> Void = { [weak self] ms in
            guard let self = self else { return }
            self.interruptibleSleep(ms: ms)
            if self.isCancelled, let ctx = JSContext.current() {
                ctx.exception = JSValue(newErrorFromMessage: "__IAUTOJS_CANCELLED__", in: ctx)
            }
        }
        context.setObject(sleepBlock, forKeyedSubscript: "sleep" as NSString)

        // isStopped()
        let stoppedBlock: @convention(block) () -> Bool = { [weak self] in
            self?.isCancelled ?? true
        }
        context.setObject(stoppedBlock, forKeyedSubscript: "isStopped" as NSString)

        // node()
        let nodeFactory: @convention(block) () -> JSNodeSelector = { [weak self] in
            JSNodeSelector(runtime: self ?? JSRuntime())
        }
        context.setObject(nodeFactory, forKeyedSubscript: "node" as NSString)

        // device 只读信息
        let mapper = CoordinateMapper.current()
        var model = ""
        var sysVer = ""
        DispatchQueue.main.sync {
            model = UIDevice.current.model
            sysVer = UIDevice.current.systemVersion
        }
        let deviceDict: [String: Any] = [
            "model": model,
            "systemVersion": sysVer,
            "width": mapper.screenWidthPt,
            "height": mapper.screenHeightPt,
            "scale": mapper.scale,
            "pixelWidth": mapper.pixelWidth,
            "pixelHeight": mapper.pixelHeight,
            "pid": Int(SelfRunnerBridge.currentProcessID()),
            "driverActive": driver.isActive
        ]
        context.setObject(deviceDict, forKeyedSubscript: "device" as NSString)

        // gesture & app
        context.setObject(JSGestureBridge(runtime: self), forKeyedSubscript: "gesture" as NSString)
        context.setObject(JSAppBridge(runtime: self), forKeyedSubscript: "app" as NSString)
    }
}
