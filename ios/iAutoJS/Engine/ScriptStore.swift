//
//  ScriptStore.swift
//  iAutoJS 本地脚本仓库（支持手机端 UI 与电脑 Web IDE 双向实时同步、持久化与内置模板）
//

import Combine
import Foundation

struct ScriptItem: Identifiable, Codable, Equatable {
    let id: String
    var name: String
    var code: String
    var updatedAt: String

    func toDictionary() -> [String: Any] {
        [
            "id": id,
            "name": name,
            "code": code,
            "updatedAt": updatedAt
        ]
    }
}

final class ScriptStore: ObservableObject {
    @Published private(set) var scripts: [ScriptItem] = []
    @Published var selectedScriptId: String = ""

    private let fileURL: URL
    private let lock = NSLock()

    init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("scripts", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.fileURL = dir.appendingPathComponent("scripts_v2.json")
        loadOrSeedDefaults()
    }

    var selectedScript: ScriptItem? {
        scripts.first(where: { $0.id == selectedScriptId }) ?? scripts.first
    }

    private static func nowString() -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return fmt.string(from: Date())
    }

    private func loadOrSeedDefaults() {
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([ScriptItem].self, from: data),
           !decoded.isEmpty {
            self.scripts = decoded
            self.selectedScriptId = decoded[0].id
            return
        }

        let ts = Self.nowString()
        let defaults: [ScriptItem] = [
            ScriptItem(
                id: "demo-cross-app",
                name: "01_跨App原生节点实战.js",
                code: """
                // 跨 App 启动系统『设置』并用原生节点树精准定位与点击
                pip.setStatus("准备启动系统设置");
                log("当前设备:", device.model, "iOS", device.systemVersion, "驱动激活:", device.driverActive);

                watcher.register("系统权限弹窗", node().type("Button").textContains("允许"), (btn) => {
                  log("[Watcher] 自动点击权限弹窗:", btn.text);
                  btn.click(2);
                });

                if (app.launch("com.apple.Preferences")) {
                  log("已切换到系统『设置』，等待节点树渲染...");
                  sleep(1200);

                  pip.setStatus("查找『通用』节点");
                  const general = node().textContains("通用").findOne(3000)
                               || node().textContains("General").findOne(1000);
                  if (general) {
                    log("命中节点:", general.type, general.text, JSON.stringify(general.bounds));
                    general.click(2);
                    sleep(1000);

                    pip.setStatus("读取通用页节点");
                    const about = node().textContains("关于本机").findOne(2000)
                               || node().textContains("About").findOne(1000);
                    log("关于本机节点:", about ? about.text : "未在首屏，尝试上滑...");
                  } else {
                    log("首屏未找到『通用』，向上滑动一屏...");
                    gesture.swipeNorm(0.5, 0.72, 0.5, 0.30, 380);
                  }
                } else {
                  log("启动『设置』失败，请确认已完成驱动激活！");
                }
                pip.setStatus("脚本执行完毕");
                """,
                updatedAt: ts
            ),
            ScriptItem(
                id: "demo-vision-ocr",
                name: "02_Vision_OCR与多点找色.js",
                code: """
                // Apple Vision 硬件加速 OCR + 内存级 RGBA 高速取色/多点找色示例
                pip.setStatus("执行全屏 OCR 识别");
                const t0 = Date.now();
                const items = ocr.recognize();
                log("全屏 OCR 耗时:", (Date.now() - t0) + "ms, 识别行数:", items.length);

                for (let i = 0; i < Math.min(8, items.length); i++) {
                  const it = items[i];
                  log(`  [${i}] "${it.text}" (${Math.round(it.confidence * 100)}%) @ (${Math.round(it.bounds.centerX)}, ${Math.round(it.bounds.centerY)})`);
                }

                const centerX = Math.round(device.width / 2);
                const centerY = Math.round(device.height / 2);
                const hex = images.getColor(centerX, centerY);
                log(`屏幕中心 (${centerX}, ${centerY}) 颜色:`, hex);

                if (hex) {
                  const hit = images.findMultiColor(hex, [[0, 0, hex]], {
                    region: [centerX - 20, centerY - 20, 40, 40],
                    similarity: 0.95
                  });
                  log("局部多点找色验证:", hit ? JSON.stringify(hit) : "未命中");
                }
                pip.setStatus("OCR与图色测试完成");
                """,
                updatedAt: ts
            ),
            ScriptItem(
                id: "demo-storage-http",
                name: "03_状态持久化与网络请求.js",
                code: """
                // 本地 Storage 持久化计数 + 父子节点树遍历自检
                const count = parseInt(storage.get("run_count", "0") || "0", 10) + 1;
                storage.set("run_count", String(count));
                log("本脚本累计运行次数:", count);

                const allNodes = node().maxDepth(10).findAll();
                log("当前屏幕可见原生节点总数:", allNodes.length);
                if (allNodes.length > 0) {
                  const sample = allNodes[Math.min(3, allNodes.length - 1)];
                  const p = sample.parent();
                  log("样本节点:", sample.type, sample.text, "| 父节点:", p ? p.type : "root", "| 子节点数:", sample.children().length);
                }
                """,
                updatedAt: ts
            )
        ]

        self.scripts = defaults
        self.selectedScriptId = defaults[0].id
        persist(defaults)
    }

    @discardableResult
    func upsertScript(id: String? = nil, name: String, code: String) -> ScriptItem {
        lock.lock()
        var list = scripts
        let ts = Self.nowString()
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "未命名脚本.js"
            : name.trimmingCharacters(in: .whitespacesAndNewlines)

        let item: ScriptItem
        if let targetId = id, let idx = list.firstIndex(where: { $0.id == targetId }) {
            list[idx].name = cleanName
            list[idx].code = code
            list[idx].updatedAt = ts
            item = list[idx]
        } else if let idxByName = list.firstIndex(where: { $0.name == cleanName }) {
            list[idxByName].code = code
            list[idxByName].updatedAt = ts
            item = list[idxByName]
        } else {
            item = ScriptItem(
                id: "scr_\(Int(Date().timeIntervalSince1970 * 1000))",
                name: cleanName,
                code: code,
                updatedAt: ts
            )
            list.insert(item, at: 0)
        }
        persist(list)
        lock.unlock()

        let finalList = list
        DispatchQueue.main.async {
            self.scripts = finalList
            self.selectedScriptId = item.id
        }
        return item
    }

    func deleteScript(id: String) {
        lock.lock()
        var list = scripts
        list.removeAll { $0.id == id }
        if list.isEmpty {
            list.append(ScriptItem(
                id: "scr_default",
                name: "main.js",
                code: "log('Hello iAutoJS!');\n",
                updatedAt: Self.nowString()
            ))
        }
        persist(list)
        lock.unlock()

        let finalList = list
        DispatchQueue.main.async {
            self.scripts = finalList
            if !finalList.contains(where: { $0.id == self.selectedScriptId }) {
                self.selectedScriptId = finalList[0].id
            }
        }
    }

    private func persist(_ list: [ScriptItem]) {
        if let data = try? JSONEncoder().encode(list) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}
