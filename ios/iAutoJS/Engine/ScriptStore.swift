//
//  ScriptStore.swift
//  iAutoJS 本地脚本仓库（内置 TikTok 拟人养号、搜索互动与节点切换实战模板，兼容 iPhone 6sP / 7 / 16PM 全分辨率）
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
    private var backingScripts: [ScriptItem] = []

    init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("scripts", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.fileURL = dir.appendingPathComponent("scripts_v3.json")
        loadOrSeedDefaults()
    }

    var selectedScript: ScriptItem? {
        let list = allScriptsSnapshot()
        return list.first(where: { $0.id == selectedScriptId }) ?? list.first
    }

    func allScriptsSnapshot() -> [ScriptItem] {
        lock.lock()
        defer { lock.unlock() }
        return backingScripts
    }

    private static func nowString() -> String {
        let fmt = DateFormatter()
        fmt.calendar = Calendar(identifier: .gregorian)
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return fmt.string(from: Date())
    }

    private func loadOrSeedDefaults() {
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([ScriptItem].self, from: data),
           !decoded.isEmpty {
            lock.lock()
            self.backingScripts = decoded
            lock.unlock()
            self.scripts = decoded
            self.selectedScriptId = decoded[0].id
            return
        }

        let ts = Self.nowString()
        let defaults: [ScriptItem] = [
            ScriptItem(
                id: "tiktok-warmup",
                name: "01_TikTok_Auto_Warmup.js",
                code: """
                // TikTok Human-like Account Warmup (Works on iPhone 6s Plus / iPhone 7 / 16 Pro Max)
                setOcrLang(["en-US"]); // Fast English OCR on A9/A10 chips
                tiktok.autoGuard();    // Auto-dismiss system & in-app popups

                const TOTAL_VIDEOS = 25;
                const LIKE_RATE = 0.14; // 14% random double-tap like probability

                status("Launching TikTok...");
                if (!tiktok.open(3500)) {
                  toast("TikTok not installed!");
                } else {
                  for (let i = 1; i <= TOTAL_VIDEOS && !isStopped(); i++) {
                    status(`Watching ${i}/${TOTAL_VIDEOS}`);

                    // 15% chance quick skip (1.5~3s), 85% chance organic watch (6~16s)
                    if (chance(0.15)) {
                      tiktok.watch(1.5, 3);
                    } else {
                      tiktok.watch(6, 16);
                      if (chance(LIKE_RATE)) {
                        log(`[Video ${i}] Double-tap liked ❤️`);
                        tiktok.like();
                        sleepRandom(600, 1200);
                      }
                    }

                    tiktok.next();
                    sleepRandom(500, 1000);
                  }
                  status("Warmup Finished!");
                }
                """,
                updatedAt: ts
            ),
            ScriptItem(
                id: "tiktok-search-engage",
                name: "02_TikTok_Search_Engage.js",
                code: """
                // TikTok Niche Keyword Training (Train vertical algorithm tags)
                setOcrLang(["en-US"]);
                tiktok.autoGuard();

                const KEYWORD = "fitness motivation";

                status("Opening TikTok...");
                if (tiktok.open(3500)) {
                  // Tap Search button via native node or OCR fallback
                  if (click("Search", 2500) || smartClick("Search", 2000)) {
                    sleepRandom(800, 1300);
                    input(KEYWORD);
                    sleepRandom(500, 900);
                    smartClick("Search", 2500);
                    sleepRandom(2500, 3500);

                    // Tap first video card and watch 5 vertical videos
                    click(device.width * 0.28, device.height * 0.42);
                    sleepRandom(2000, 3000);

                    for (let i = 1; i <= 5 && !isStopped(); i++) {
                      status(`Niche Video ${i}/5`);
                      tiktok.watch(7, 15);
                      if (chance(0.25)) tiktok.like();
                      tiktok.next();
                    }
                    back();
                  }
                }
                status("Niche Training Done");
                """,
                updatedAt: ts
            ),
            ScriptItem(
                id: "tiktok-proxy-check",
                name: "03_Quick_SelfTest_API.js",
                code: """
                // Concise English API One-Liner Self-Test (Settings Demo)
                status("Testing Concise API");
                autoDismiss(["Allow", "Not Now", "允许"]);

                if (openApp("settings", 1200)) {
                  log("Foreground:", app.currentBundleId());
                  if (scrollClick("General", 3) || scrollClick("通用", 2)) {
                    log("Entered General settings!");
                    sleepRandom(800, 1200);
                    back();
                  }
                  killApp("settings");
                }
                status("Self-Test Passed");
                """,
                updatedAt: ts
            )
        ]

        lock.lock()
        self.backingScripts = defaults
        lock.unlock()
        self.scripts = defaults
        self.selectedScriptId = defaults[0].id
        persist(defaults)
    }

    @discardableResult
    func upsertScript(id: String? = nil, name: String, code: String) -> ScriptItem {
        lock.lock()
        var list = backingScripts
        let ts = Self.nowString()
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "untitled.js"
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
            let randSuffix = UUID().uuidString.prefix(6).lowercased()
            item = ScriptItem(
                id: "scr_\(Int(Date().timeIntervalSince1970 * 1000))_\(randSuffix)",
                name: cleanName,
                code: code,
                updatedAt: ts
            )
            list.insert(item, at: 0)
        }
        backingScripts = list
        persist(list)
        lock.unlock()

        let finalList = list
        if Thread.isMainThread {
            self.scripts = finalList
            self.selectedScriptId = item.id
        } else {
            DispatchQueue.main.async {
                self.scripts = finalList
                self.selectedScriptId = item.id
            }
        }
        return item
    }

    func deleteScript(id: String) {
        lock.lock()
        var list = backingScripts
        list.removeAll { $0.id == id }
        if list.isEmpty {
            list.append(ScriptItem(
                id: "scr_default",
                name: "main.js",
                code: "status('Ready');\ntiktok.open();\n",
                updatedAt: Self.nowString()
            ))
        }
        backingScripts = list
        persist(list)
        lock.unlock()

        let finalList = list
        let updateMain = {
            self.scripts = finalList
            if !finalList.contains(where: { $0.id == self.selectedScriptId }) {
                self.selectedScriptId = finalList[0].id
            }
        }
        if Thread.isMainThread {
            updateMain()
        } else {
            DispatchQueue.main.async(execute: updateMain)
        }
    }

    private func persist(_ list: [ScriptItem]) {
        do {
            let data = try JSONEncoder().encode(list)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            LogStore.shared.error("保存本地脚本库失败: \(error.localizedDescription)")
        }
    }
}
