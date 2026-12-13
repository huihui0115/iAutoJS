//
//  JSRuntime.swift
//  iAutoJS 基于系统 JavaScriptCore 的完整脚本运行时（覆盖节点树/手势/跨App/OCR/多点找色/Watcher/Storage/HTTP/PiP）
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
        return Int(v.toInt32())
    }

    static func rect(from jsVal: JSValue?) -> NodeRect? {
        guard let v = jsVal, v.isArray, let arr = v.toArray(), arr.count >= 4 else { return nil }
        let nums = arr.compactMap { ($0 as? NSNumber)?.doubleValue }
        guard nums.count >= 4 else { return nil }
        return NodeRect(x: nums[0], y: nums[1], width: nums[2], height: nums[3])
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

// MARK: - 1. 原生节点对象 (UINodeObject)

@objc protocol JSNodeObjectExport: JSExport {
    var uid: String { get }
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

    func click() -> Bool
    func longClick() -> Bool
    func performClick() -> Bool
    func setText(_ input: String) -> Bool
    func ocr() -> [[String: Any]]
}

@objc final class JSNodeObject: NSObject, JSNodeObjectExport {
    private let node: UINode
    private let treeContext: NodeTreeSnapshotContext?
    private weak var runtime: JSRuntime?

    init(node: UINode, treeContext: NodeTreeSnapshotContext?, runtime: JSRuntime) {
        self.node = node
        self.treeContext = treeContext
        self.runtime = runtime
    }

    var uid: String { node.uid }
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
        guard let runtime = runtime,
              !node.parentUid.isEmpty,
              let p = treeContext?.nodesByUid[node.parentUid] else {
            return nil
        }
        return JSNodeObject(node: p, treeContext: treeContext, runtime: runtime)
    }

    func children() -> [JSNodeObject] {
        guard let runtime = runtime, let ctx = treeContext else { return [] }
        return node.childUids.compactMap { cid in
            guard let c = ctx.nodesByUid[cid] else { return nil }
            return JSNodeObject(node: c, treeContext: ctx, runtime: runtime)
        }
    }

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

    func setText(_ input: String) -> Bool {
        guard let runtime = runtime else { return false }
        _ = runtime.driver.tap(x: node.bounds.centerX, y: node.bounds.centerY, durationMs: 40)
        runtime.interruptibleSleep(ms: 250, allowWatchers: false)
        return runtime.driver.inputText(input)
    }

    func ocr() -> [[String: Any]] {
        VisionEngine.recognizeText(regionPt: node.bounds).map { $0.toDictionary() }
    }
}

// MARK: - 2. 链式原生节点选择器 (NodeSelector)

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
    let query = NodeQuery()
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
        let treeCtx = NodeTreeSnapshotContext(nodes: raw)
        return query.filter(raw, mapper: mapper).map {
            JSNodeObject(node: $0, treeContext: treeCtx, runtime: runtime)
        }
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

// MARK: - 3. 触控手势与键盘桥接 (gesture)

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

    func tap() -> Bool {
        let x = JSArgs.double(at: 0)
        let y = JSArgs.double(at: 1)
        let ms = max(10, JSArgs.int(at: 2, default: 40))
        return runtime?.driver.tap(x: x, y: y, durationMs: ms) ?? false
    }

    func tapNorm() -> Bool {
        let nx = JSArgs.double(at: 0)
        let ny = JSArgs.double(at: 1)
        let ms = max(10, JSArgs.int(at: 2, default: 40))
        let pt = CoordinateMapper.current().normToPt(nx: nx, ny: ny)
        return runtime?.driver.tap(x: Double(pt.x), y: Double(pt.y), durationMs: ms) ?? false
    }

    func longPress() -> Bool {
        let x = JSArgs.double(at: 0)
        let y = JSArgs.double(at: 1)
        let ms = max(200, JSArgs.int(at: 2, default: 800))
        return runtime?.driver.tap(x: x, y: y, durationMs: ms) ?? false
    }

    func swipe() -> Bool {
        let x1 = JSArgs.double(at: 0)
        let y1 = JSArgs.double(at: 1)
        let x2 = JSArgs.double(at: 2)
        let y2 = JSArgs.double(at: 3)
        let ms = max(50, JSArgs.int(at: 4, default: 350))
        return runtime?.driver.swipe(x1: x1, y1: y1, x2: x2, y2: y2, durationMs: ms) ?? false
    }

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

// MARK: - 4. 应用生命周期控制 (app)

@objc protocol JSAppExport: JSExport {
    func launch(_ bundleId: String) -> Bool
    func terminate(_ bundleId: String) -> Bool
    func currentBundleId() -> String
    func openURL(_ url: String) -> Bool
}

@objc final class JSAppBridge: NSObject, JSAppExport {
    private weak var runtime: JSRuntime?
    init(runtime: JSRuntime) { self.runtime = runtime }

    func launch(_ bundleId: String) -> Bool { runtime?.driver.launchApp(bundleId: bundleId) ?? false }
    func terminate(_ bundleId: String) -> Bool { runtime?.driver.terminateApp(bundleId: bundleId) ?? false }
    func currentBundleId() -> String { runtime?.driver.currentBundleId() ?? "" }
    func openURL(_ url: String) -> Bool { runtime?.driver.openURL(url) ?? false }
}

// MARK: - 5. Apple Vision 硬件加速 OCR 桥接 (ocr)

@objc protocol JSOCRExport: JSExport {
    func recognize() -> [[String: Any]]
    func findText() -> [String: Any]?
    func clickText() -> Bool
    func setLang()
}

@objc final class JSOCRBridge: NSObject, JSOCRExport {
    private weak var runtime: JSRuntime?
    init(runtime: JSRuntime) { self.runtime = runtime }

    /// JS 调用: ocr.recognize(region?)
    func recognize() -> [[String: Any]] {
        let region = JSArgs.rect(from: JSArgs.value(at: 0))
        return VisionEngine.recognizeText(regionPt: region).map { $0.toDictionary() }
    }

    private func searchOCRItem(substring: String, timeoutMs: Int, region: NodeRect?) -> OCRResultItem? {
        guard let runtime = runtime, !substring.isEmpty else { return nil }
        let deadline = Date().addingTimeInterval(Double(max(0, timeoutMs)) / 1000.0)
        repeat {
            if runtime.isCancelled { return nil }
            let list = VisionEngine.recognizeText(regionPt: region)
            if let hit = list.first(where: { $0.text.contains(substring) }) {
                return hit
            }
            if timeoutMs <= 0 || Date() >= deadline { break }
            runtime.interruptibleSleep(ms: 250)
        } while !runtime.isCancelled && Date() < deadline
        return nil
    }

    /// JS 调用: ocr.findText(substring, timeoutMs?, region?)
    func findText() -> [String: Any]? {
        let sub = JSArgs.string(at: 0)
        let timeoutMs = JSArgs.int(at: 1, default: 0)
        let region = JSArgs.rect(from: JSArgs.value(at: 2))
        return searchOCRItem(substring: sub, timeoutMs: timeoutMs, region: region)?.toDictionary()
    }

    /// JS 调用: ocr.clickText(substring, timeoutMs?, region?)
    func clickText() -> Bool {
        guard let runtime = runtime else { return false }
        let sub = JSArgs.string(at: 0)
        let timeoutMs = JSArgs.int(at: 1, default: 0)
        let region = JSArgs.rect(from: JSArgs.value(at: 2))
        guard let hit = searchOCRItem(substring: sub, timeoutMs: timeoutMs, region: region) else {
            return false
        }
        return runtime.driver.tap(x: hit.bounds.centerX, y: hit.bounds.centerY, durationMs: 40)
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
}

// MARK: - 6. 内存级高速取色与多点找色桥接 (images)

@objc protocol JSImagesExport: JSExport {
    func getColor() -> String
    func matchColor() -> Bool
    func findColor() -> [String: Double]?
    func findMultiColor() -> [String: Double]?
}

@objc final class JSImagesBridge: NSObject, JSImagesExport {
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

    /// JS 调用: images.getColor(x, y)
    func getColor() -> String {
        VisionEngine.getColorAtPt(x: JSArgs.double(at: 0), y: JSArgs.double(at: 1))
    }

    /// JS 调用: images.matchColor(x, y, hexColor, similarity?)
    func matchColor() -> Bool {
        let x = JSArgs.double(at: 0)
        let y = JSArgs.double(at: 1)
        let hex = JSArgs.string(at: 2)
        let sim = JSArgs.double(at: 3, default: 0.92)
        return VisionEngine.matchColorAtPt(x: x, y: y, hex: hex, similarity: sim)
    }

    /// JS 调用: images.findColor(hexColor, options?)
    func findColor() -> [String: Double]? {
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

    /// JS 调用: images.findMultiColor(firstColor, offsets, options?)
    func findMultiColor() -> [String: Double]? {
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
}

@objc final class JSWatcherBridge: NSObject, JSWatcherExport {
    private weak var runtime: JSRuntime?
    init(runtime: JSRuntime) { self.runtime = runtime }

    /// JS 调用: watcher.register(name, selector, handler)
    func register() {
        guard let runtime = runtime,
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
        runtime.registerWatcherRule(WatcherRule(name: name, selector: selObj, callback: managed))
    }

    func unregister(_ name: String) {
        runtime?.unregisterWatcherRule(name: name)
    }

    func clear() {
        runtime?.clearWatcherRules()
    }

    func checkNow() -> Int {
        runtime?.evaluateWatchersIfNeeded(force: true) ?? 0
    }
}

// MARK: - 8. 本地键值持久化存储 (storage)

@objc protocol JSStorageExport: JSExport {
    func get() -> String?
    func set()
    func remove(_ key: String)
    func clear()
}

@objc final class JSStorageBridge: NSObject, JSStorageExport {
    private let prefix = "com.iautojs.script.storage."

    /// JS 调用: storage.get(key, defaultValue?)
    func get() -> String? {
        let key = JSArgs.string(at: 0)
        guard !key.isEmpty else { return JSArgs.optString(at: 1) }
        if let val = UserDefaults.standard.string(forKey: prefix + key) {
            return val
        }
        return JSArgs.optString(at: 1)
    }

    /// JS 调用: storage.set(key, value)
    func set() {
        let key = JSArgs.string(at: 0)
        guard !key.isEmpty else { return }
        let val = JSArgs.string(at: 1)
        UserDefaults.standard.set(val, forKey: prefix + key)
    }

    func remove(_ key: String) {
        guard !key.isEmpty else { return }
        UserDefaults.standard.removeObject(forKey: prefix + key)
    }

    func clear() {
        let defaults = UserDefaults.standard
        for k in defaults.dictionaryRepresentation().keys where k.hasPrefix(prefix) {
            defaults.removeObject(forKey: k)
        }
    }
}

// MARK: - 9. 同步 HTTP 客户端 (http)

@objc protocol JSHttpExport: JSExport {
    func get() -> [String: Any]
    func postJSON() -> [String: Any]
}

@objc final class JSHttpBridge: NSObject, JSHttpExport {
    /// JS 调用: http.get(url, headers?, timeoutMs?)
    func get() -> [String: Any] {
        let urlStr = JSArgs.string(at: 0)
        let headers = (JSArgs.value(at: 1)?.toDictionary() as? [String: String]) ?? [:]
        let timeoutMs = max(500, JSArgs.int(at: 2, default: 10000))
        return performRequest(urlStr: urlStr, method: "GET", body: nil, headers: headers, timeoutMs: timeoutMs)
    }

    /// JS 调用: http.postJSON(url, payload, headers?, timeoutMs?)
    func postJSON() -> [String: Any] {
        let urlStr = JSArgs.string(at: 0)
        var jsonData: Data?
        if let payloadVal = JSArgs.value(at: 1) {
            if payloadVal.isString {
                jsonData = payloadVal.toString()?.data(using: .utf8)
            } else if let obj = payloadVal.toObject(), JSONSerialization.isValidJSONObject(obj) {
                jsonData = try? JSONSerialization.data(withJSONObject: obj, options: [])
            }
        }
        var headers = (JSArgs.value(at: 2)?.toDictionary() as? [String: String]) ?? [:]
        if headers["Content-Type"] == nil {
            headers["Content-Type"] = "application/json; charset=utf-8"
        }
        let timeoutMs = max(500, JSArgs.int(at: 3, default: 10000))
        return performRequest(urlStr: urlStr, method: "POST", body: jsonData, headers: headers, timeoutMs: timeoutMs)
    }

    private func performRequest(
        urlStr: String,
        method: String,
        body: Data?,
        headers: [String: String],
        timeoutMs: Int
    ) -> [String: Any] {
        guard let url = URL(string: urlStr) else {
            return ["status": 0, "ok": false, "body": "", "error": "无效的 URL: \(urlStr)"]
        }
        var req = URLRequest(url: url, timeoutInterval: Double(timeoutMs) / 1000.0)
        req.httpMethod = method
        req.httpBody = body
        for (k, v) in headers {
            req.setValue(v, forHTTPHeaderField: k)
        }

        let sem = DispatchSemaphore(value: 0)
        var statusCode = 0
        var respBody = ""
        var errMsg = ""

        let task = URLSession.shared.dataTask(with: req) { data, resp, err in
            if let httpResp = resp as? HTTPURLResponse {
                statusCode = httpResp.statusCode
            }
            if let data = data {
                respBody = String(data: data, encoding: .utf8) ?? ""
            }
            if let err = err {
                errMsg = err.localizedDescription
            }
            sem.signal()
        }
        task.resume()
        _ = sem.wait(timeout: .now() + Double(timeoutMs) / 1000.0 + 1.0)

        var out: [String: Any] = [
            "status": statusCode,
            "ok": (200...299).contains(statusCode) && errMsg.isEmpty,
            "body": respBody
        ]
        if !errMsg.isEmpty {
            out["error"] = errMsg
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

// MARK: - JSRuntime 管理器

final class JSRuntime: ObservableObject {
    @Published private(set) var isRunning: Bool = false
    @Published private(set) var activeScriptName: String = ""

    var driver: AutomationDriver
    weak var scriptStore: ScriptStore?
    var onPiPStatusUpdate: ((String) -> Void)?

    private let queue = DispatchQueue(label: "com.iautojs.jsruntime", qos: .userInitiated)
    private let stateLock = NSLock()
    private var cancelledFlag = false
    private var runningFlag = false

    // 当前运行上下文中的全局弹窗守护规则（仅在 queue 线程访问）
    private var watcherRules: [WatcherRule] = []
    private var isEvaluatingWatcher = false
    private var lastWatcherCheckTime = Date.distantPast

    var isCancelled: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return cancelledFlag
    }

    init(driver: AutomationDriver = InactiveProbeDriver()) {
        self.driver = driver
    }

    func registerWatcherRule(_ rule: WatcherRule) {
        watcherRules.removeAll { $0.name == rule.name }
        watcherRules.append(rule)
    }

    func unregisterWatcherRule(name: String) {
        watcherRules.removeAll { $0.name == name }
    }

    func clearWatcherRules() {
        watcherRules.removeAll()
    }

    @discardableResult
    func evaluateWatchersIfNeeded(force: Bool = false) -> Int {
        guard !watcherRules.isEmpty, !isEvaluatingWatcher, !isCancelled, driver.isActive else {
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
        let rawNodes = driver.snapshotNodes(maxDepth: 20, includeSpringBoard: true, visibleOnly: true)
        guard !rawNodes.isEmpty else { return 0 }
        let treeCtx = NodeTreeSnapshotContext(nodes: rawNodes)

        var hitCount = 0
        for rule in watcherRules {
            if isCancelled { break }
            if let matched = rule.selector.query.filter(rawNodes, mapper: mapper).first,
               let fn = rule.callback.value {
                hitCount += 1
                let nodeObj = JSNodeObject(node: matched, treeContext: treeCtx, runtime: self)
                _ = fn.call(withArguments: [nodeObj])
            }
        }
        return hitCount
    }

    /// 异步执行 JS 脚本（若已有脚本运行则拒绝重入）
    @discardableResult
    func run(code: String, name: String = "inline.js") -> Bool {
        stateLock.lock()
        if runningFlag {
            stateLock.unlock()
            LogStore.shared.warn("已有脚本正在运行 (\(activeScriptName))，请先停止后再启动。")
            return false
        }
        runningFlag = true
        cancelledFlag = false
        stateLock.unlock()

        DispatchQueue.main.async {
            self.isRunning = true
            self.activeScriptName = name
        }
        onPiPStatusUpdate?(name)
        LogStore.shared.info("开始执行脚本: \(name) (\(code.count) 字符)")

        queue.async { [weak self] in
            guard let self = self else { return }
            defer {
                self.watcherRules.removeAll()
                self.isEvaluatingWatcher = false
                self.stateLock.lock()
                self.runningFlag = false
                self.stateLock.unlock()
                DispatchQueue.main.async {
                    self.isRunning = false
                    self.activeScriptName = ""
                }
                self.onPiPStatusUpdate?("待命")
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
            _ = context.evaluateScript(PreludeJS.source, withSourceURL: URL(string: "iautojs:///prelude.js"))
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
            LogStore.shared.warn("已发送停止信号，等待当前原子步骤退出...")
        }
    }

    /// 按 50ms 分片的可中断休眠，并在等待期间自动触发已注册的弹窗守护 Watcher
    func interruptibleSleep(ms: Int, allowWatchers: Bool = true) {
        let clamped = max(0, ms)
        var elapsed = 0
        while elapsed < clamped && !isCancelled {
            if allowWatchers && elapsed > 0 && elapsed % 600 == 0 {
                _ = evaluateWatchersIfNeeded(force: false)
            }
            let chunk = min(50, clamped - elapsed)
            Thread.sleep(forTimeInterval: Double(chunk) / 1000.0)
            elapsed += chunk
        }
    }

    private func injectGlobals(into context: JSContext) {
        let logBlock: @convention(block) () -> Void = {
            let line = JSArgs.all().map { $0.toString() ?? "undefined" }.joined(separator: " ")
            LogStore.shared.js(line)
        }
        context.setObject(logBlock, forKeyedSubscript: "log" as NSString)

        let sleepBlock: @convention(block) (Int) -> Void = { [weak self] ms in
            guard let self = self else { return }
            self.interruptibleSleep(ms: ms)
            if self.isCancelled, let ctx = JSContext.current() {
                ctx.exception = JSValue(newErrorFromMessage: "__IAUTOJS_CANCELLED__", in: ctx)
            }
        }
        context.setObject(sleepBlock, forKeyedSubscript: "sleep" as NSString)

        let stoppedBlock: @convention(block) () -> Bool = { [weak self] in
            self?.isCancelled ?? true
        }
        context.setObject(stoppedBlock, forKeyedSubscript: "isStopped" as NSString)

        let nodeFactory: @convention(block) () -> JSNodeSelector = { [weak self] in
            JSNodeSelector(runtime: self ?? JSRuntime())
        }
        context.setObject(nodeFactory, forKeyedSubscript: "node" as NSString)

        let mapper = CoordinateMapper.current()
        var model = ""
        var sysVer = ""
        let readDev = {
            model = UIDevice.current.model
            sysVer = UIDevice.current.systemVersion
        }
        if Thread.isMainThread { readDev() } else { DispatchQueue.main.sync(execute: readDev) }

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

        context.setObject(JSGestureBridge(runtime: self), forKeyedSubscript: "gesture" as NSString)
        context.setObject(JSAppBridge(runtime: self), forKeyedSubscript: "app" as NSString)
        context.setObject(JSOCRBridge(runtime: self), forKeyedSubscript: "ocr" as NSString)
        context.setObject(JSImagesBridge(), forKeyedSubscript: "images" as NSString)
        context.setObject(JSWatcherBridge(runtime: self), forKeyedSubscript: "watcher" as NSString)
        context.setObject(JSStorageBridge(), forKeyedSubscript: "storage" as NSString)
        context.setObject(JSHttpBridge(), forKeyedSubscript: "http" as NSString)
        context.setObject(JSPiPBridge(runtime: self), forKeyedSubscript: "pip" as NSString)
        context.setObject(JSSystemBridge(), forKeyedSubscript: "sys" as NSString)
        context.setObject(JSFileSystemBridge(scriptStore: scriptStore), forKeyedSubscript: "__fsNative" as NSString)
    }

    /// 供 AI 工具 (CLI / MCP) 单步执行一行极简 JS 表达式并立即返回序列化结果（不干扰长时后台脚本或用于交互式试探）
    func evaluateQuickExpression(_ expression: String) -> [String: Any] {
        guard let context = JSContext() else {
            return ["ok": false, "error": "无法创建临时 JSContext"]
        }
        var capturedError: String?
        context.exceptionHandler = { _, ex in
            if let ex = ex {
                capturedError = ex.toString() ?? "JS 执行异常"
            }
        }
        injectGlobals(into: context)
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
