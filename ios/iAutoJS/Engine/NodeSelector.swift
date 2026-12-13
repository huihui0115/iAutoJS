//
//  NodeSelector.swift
//  iAutoJS 原生节点模型（含父子层级）、链式选择器与统一坐标映射器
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

/// 统一坐标映射器（屏蔽逻辑点 pt、物理像素 px 与归一化坐标差异）
struct CoordinateMapper {
    let screenWidthPt: Double
    let screenHeightPt: Double
    let scale: Double

    var pixelWidth: Int { Int((screenWidthPt * scale).rounded()) }
    var pixelHeight: Int { Int((screenHeightPt * scale).rounded()) }

    static func current() -> CoordinateMapper {
        var width: Double = 0
        var height: Double = 0
        var scale: Double = 1

        let read = {
            let bounds = UIScreen.main.bounds
            width = Double(bounds.width)
            height = Double(bounds.height)
            scale = Double(UIScreen.main.scale)
        }
        if Thread.isMainThread {
            read()
        } else {
            DispatchQueue.main.sync(execute: read)
        }
        return CoordinateMapper(screenWidthPt: width, screenHeightPt: height, scale: scale)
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

/// 链式原生节点查询条件（在原生 Swift 层求值，避免全量 XML 序列化开销）
final class NodeQuery {
    var elementType: String?
    var textExact: String?
    var textContainsStr: String?
    var textRegex: NSRegularExpression?
    var idExact: String?
    var idContainsStr: String?
    var visibleFilter: Bool? = true
    var skipOffscreen: Bool = true
    var enabledFilter: Bool?
    var selectedFilter: Bool?
    var boundsContainer: NodeRect?
    var maxDepthValue: Int = 32
    var includeSystemAlertsValue: Bool = true

    func matches(_ node: UINode, screenWidth: Double, screenHeight: Double) -> Bool {
        if node.depth > maxDepthValue { return false }
        if !includeSystemAlertsValue && node.process == "SpringBoard" { return false }
        if let v = visibleFilter, node.visible != v { return false }
        if skipOffscreen && !node.bounds.intersects(width: screenWidth, height: screenHeight) {
            return false
        }
        if let e = enabledFilter, node.enabled != e { return false }
        if let s = selectedFilter, node.selected != s { return false }
        if let t = elementType, node.type != t { return false }
        if let idE = idExact, node.identifier != idE { return false }
        if let idC = idContainsStr, !node.identifier.contains(idC) { return false }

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
        if let rect = boundsContainer, !node.bounds.isInside(rect) {
            return false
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
    func tap(x: Double, y: Double, durationMs: Int) -> Bool
    func swipe(x1: Double, y1: Double, x2: Double, y2: Double, durationMs: Int) -> Bool
    func performSemanticClick(nodeUid: String) -> Bool
    func inputText(_ text: String) -> Bool
    func pressKey(_ key: String) -> Bool
    func launchApp(bundleId: String) -> Bool
    func terminateApp(bundleId: String) -> Bool
    func openURL(_ urlString: String) -> Bool
    func currentBundleId() -> String
}

/// 默认未激活占位驱动（绝不伪造成功；激活后由真实驱动替换）
final class InactiveProbeDriver: AutomationDriver {
    let name = "InactiveProbeDriver (未激活)"
    let isActive = false
    let supportsNodeTree = false

    func snapshotNodes(maxDepth: Int, includeSpringBoard: Bool, visibleOnly: Bool) -> [UINode] {
        []
    }

    func tap(x: Double, y: Double, durationMs: Int) -> Bool {
        LogStore.shared.warn("驱动未激活，忽略 tap(\(Int(x)), \(Int(y)))")
        return false
    }

    func swipe(x1: Double, y1: Double, x2: Double, y2: Double, durationMs: Int) -> Bool {
        LogStore.shared.warn("驱动未激活，忽略 swipe")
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
        let res = SelfRunnerBridge.openURL(urlString)
        return (res["ok"] as? Bool) ?? false
    }

    func currentBundleId() -> String {
        Bundle.main.bundleIdentifier ?? "com.iautojs.runner"
    }
}

/// 真实 Self-Runner 驱动（进程内直调 XCAXClient_iOS 原生节点树 + XCPointerEventPath 触控/文本合成）
final class SelfRunnerDriver: AutomationDriver {
    let name = "SelfRunnerDriver (XCTest 进程内直调)"
    private(set) var isActive: Bool = true
    let supportsNodeTree: Bool = true

    func snapshotNodes(maxDepth: Int, includeSpringBoard: Bool, visibleOnly: Bool) -> [UINode] {
        let res = SelfRunnerBridge.dumpForegroundNodes(
            maxDepth: maxDepth,
            maxNodes: 800,
            includeSpringBoard: includeSpringBoard
        )
        guard let rawList = res["nodes"] as? [[String: Any]] else {
            return []
        }
        var out: [UINode] = []
        out.reserveCapacity(rawList.count)
        for item in rawList {
            let visible = (item["visible"] as? Bool) ?? true
            // 注意：即便 visibleOnly 为 true，仍保留完整树索引关系由上层过滤，防止父节点因 CGRectZero 被提前丢弃断链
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

    func tap(x: Double, y: Double, durationMs: Int) -> Bool {
        let res = SelfRunnerBridge.synthesizeTap(x: x, y: y, durationMs: durationMs)
        let ok = (res["ok"] as? Bool) ?? false
        if !ok {
            let err = (res["error"] as? String) ?? (res["message"] as? String) ?? "未知错误"
            LogStore.shared.error("SelfRunner tap(\(Int(x)), \(Int(y))) 失败: \(err)")
        }
        return ok
    }

    func swipe(x1: Double, y1: Double, x2: Double, y2: Double, durationMs: Int) -> Bool {
        let res = SelfRunnerBridge.synthesizeSwipe(x1: x1, y1: y1, x2: x2, y2: y2, durationMs: durationMs)
        let ok = (res["ok"] as? Bool) ?? false
        if !ok {
            let err = (res["error"] as? String) ?? (res["message"] as? String) ?? "未知错误"
            LogStore.shared.error("SelfRunner swipe 失败: \(err)")
        }
        return ok
    }

    func performSemanticClick(nodeUid: String) -> Bool {
        let res = SelfRunnerBridge.performSemanticClick(nodeUID: nodeUid)
        let ok = (res["ok"] as? Bool) ?? false
        if !ok {
            let err = (res["error"] as? String) ?? (res["message"] as? String) ?? "AXPress 未命中"
            LogStore.shared.warn("performClick(\(nodeUid)) 返回 false: \(err)")
        }
        return ok
    }

    func inputText(_ text: String) -> Bool {
        let res = SelfRunnerBridge.synthesizeInputText(text)
        let ok = (res["ok"] as? Bool) ?? false
        if !ok {
            let err = (res["error"] as? String) ?? (res["message"] as? String) ?? "输入失败"
            LogStore.shared.error("inputText 失败: \(err)")
        }
        return ok
    }

    func pressKey(_ key: String) -> Bool {
        let res = SelfRunnerBridge.pressHardwareButton(named: key)
        return (res["ok"] as? Bool) ?? false
    }

    func launchApp(bundleId: String) -> Bool {
        let res = SelfRunnerBridge.launchApplication(bundleID: bundleId)
        let ok = (res["ok"] as? Bool) ?? false
        if !ok {
            let err = (res["error"] as? String) ?? (res["message"] as? String) ?? "启动失败"
            LogStore.shared.error("launchApp(\(bundleId)) 失败: \(err)")
        }
        return ok
    }

    func terminateApp(bundleId: String) -> Bool {
        let res = SelfRunnerBridge.terminateApplication(bundleID: bundleId)
        let ok = (res["ok"] as? Bool) ?? false
        if !ok {
            let err = (res["error"] as? String) ?? (res["message"] as? String) ?? "终止失败"
            LogStore.shared.warn("terminateApp(\(bundleId)) 返回 false: \(err)")
        }
        return ok
    }

    func openURL(_ urlString: String) -> Bool {
        let res = SelfRunnerBridge.openURL(urlString)
        return (res["ok"] as? Bool) ?? false
    }

    func currentBundleId() -> String {
        SelfRunnerBridge.foregroundApplicationSummary()
    }
}
