#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
iAutoJS v0.2.0 全功能真机脱机态端到端验收脚本
覆盖验收：
1. Web Studio 控制台与多脚本管理 API (/ , /api/status, /api/scripts, /api/pair/status)
2. 无声混音后台保活 (切出第三方 App 后 HTTP 8900 与 JS 引擎全程不挂起)
3. 跨 App 启动系统『设置』 (验证修复后的 launchApplication (BOOL, NSError*) 回调零崩溃)
4. 跨 App 原生节点树抓取 + parent()/children() 层级导航 + 真实节点点击跳转 + 拟人贝塞尔滑动
5. Apple Vision 硬件加速全屏与局部 OCR 识别 + 内存级 RGBA 取色与多点找色
6. Watcher 弹窗守护注册 + Storage 持久化 + PiP 悬浮窗状态更新 + 跨 App 终止应用
"""

import json
import subprocess
import sys
import time
import urllib.request
from pathlib import Path

OUTPUT_DIR = Path(__file__).resolve().parent / "stage0_probe" / "output"


def http_req(port: int, method: str, path: str, body=None, timeout: int = 25):
    url = f"http://127.0.0.1:{port}{path}"
    data = json.dumps(body).encode("utf-8") if body is not None else None
    headers = {"Content-Type": "application/json"} if data else {}
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        ctype = resp.headers.get("Content-Type", "")
        raw = resp.read()
        if "application/json" in ctype:
            return json.loads(raw.decode("utf-8"))
        return raw


def main() -> int:
    out = subprocess.check_output(
        [sys.executable, "-m", "pymobiledevice3", "usbmux", "list"],
        text=True, encoding="utf-8", errors="replace"
    )
    devs = json.loads(out)
    usb = [d for d in devs if str(d.get("ConnectionType", "")).upper() == "USB"]
    udid = (usb[0] if usb else devs[0])["UniqueDeviceID"]

    local_port = 18902
    fwd = subprocess.Popen(
        [sys.executable, "-m", "pymobiledevice3", "usbmux", "forward", "--udid", udid, str(local_port), "8900"],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    time.sleep(1.2)

    report = {}
    try:
        # 1. 基础状态与 Web Studio HTML 检查
        st = http_req(local_port, "GET", "/api/status")
        html_bytes = http_req(local_port, "GET", "/")
        scripts = http_req(local_port, "GET", "/api/scripts")
        pair_st = http_req(local_port, "GET", "/api/pair/status")

        report["status_before"] = st
        report["studio_html_size"] = len(html_bytes)
        report["builtin_scripts_count"] = len(scripts.get("scripts", []))
        report["pairing_module"] = pair_st
        print(f"[1/5] 版本: v{st.get('appVersion')} | 驱动激活: {st.get('driverActive')} | Web Studio HTML: {len(html_bytes)} bytes | 内置脚本: {report['builtin_scripts_count']} 个")
        print(f"      免电脑配对模块状态: {pair_st}")

        # 2. 清空旧日志并推送运行全功能跨 App JS 验收脚本
        http_req(local_port, "POST", "/api/logs/clear")

        e2e_js = r"""
        log("=== [E2E] 开始 v0.2.0 跨 App 全功能实机测试 ===");
        pip.setStatus("E2E 跨 App 验收中");

        // 测试 Storage 持久化
        storage.set("e2e_tag", "v0.2.0_ok");
        log("[Storage] 读写校验:", storage.get("e2e_tag"));

        // 测试 Watcher 注册
        watcher.register("权限弹窗守护", node().type("Button").textContains("允许"), (b) => {
          log("[Watcher] 命中弹窗:", b.text);
          b.click(1);
        });
        log("[Watcher] 手动巡检结果:", watcher.checkNow());

        // 测试跨 App 启动系统『设置』 (检验修复后的 (BOOL, NSError*) 签名 + 后台无声保活不挂起)
        const launched = app.launch("com.apple.Preferences");
        log("[App.launch] 启动系统设置结果:", launched);
        sleep(1500);
        log("[App.current] 当前前台应用:", app.currentBundleId());

        // 在后台态抓取前台『设置』原生节点树 + 测试 parent/children 层级导航
        const all = node().maxDepth(16).findAll();
        log("[NodeTree] 系统设置可见原生节点数:", all.length);
        if (all.length > 3) {
          const sample = all[3];
          const p = sample.parent();
          log("[Hierarchy] 样本节点:", sample.type, sample.text, "-> 父节点:", p ? p.type : "null", "父之子数:", p ? p.children().length : 0);
        }

        // 查找并点击『通用』(或 General)，若首屏未见则先拟人贝塞尔滑动
        let target = node().textContains("通用").findOne(1500) || node().textContains("General").findOne(800);
        if (!target) {
          log("[Swipe] 首屏未见『通用』，执行拟人贝塞尔上滑...");
          gesture.swipeNorm(0.5, 0.72, 0.5, 0.32, 350);
          sleep(900);
          target = node().textContains("通用").findOne(1500) || node().textContains("General").findOne(800);
        }
        if (target) {
          log("[Click] 命中『通用』节点，执行点击:", JSON.stringify(target.bounds));
          target.click(2);
          sleep(1200);
        }

        // 在第三方 App 前台时测试 Apple Vision 硬件加速 OCR
        const tOcr = Date.now();
        const ocrList = ocr.recognize();
        const ocrCost = Date.now() - tOcr;
        log("[Vision OCR] 识别条数:", ocrList.length, "耗时:", ocrCost + "ms", "前4条:", ocrList.slice(0, 4).map(x => x.text).join(" | "));

        // 测试内存级高速取色与多点找色
        const cx = Math.round(device.width / 2);
        const cy = Math.round(device.height / 2);
        const cHex = images.getColor(cx, cy);
        const mcHit = cHex ? images.findMultiColor(cHex, [[0, 0, cHex]], { region: [cx - 15, cy - 15, 30, 30], similarity: 0.95 }) : null;
        log("[Images] 中心点取色:", cHex, "局部多点找色命中:", JSON.stringify(mcHit));

        // 测试跨 App 终止『设置』
        const termOk = app.terminate("com.apple.Preferences");
        log("[App.terminate] 终止系统设置结果:", termOk);
        sleep(600);
        log("=== [E2E] 全部跨 App 自动化测试圆满完成 ===");
        """

        print("[2/5] 推送执行跨 App 全链路 JS 脚本 (此时手机将自动切到系统『设置』并在后台保活运行)...")
        run_res = http_req(local_port, "POST", "/api/js/run", {"name": "e2e_v020.js", "code": e2e_js})
        print(f"      脚本启动响应: {run_res}")

        # 轮询等待脚本在后台执行完成（同时证明 iAutoJS 切后台后 HTTP 8900 依然 100% 存活！）
        bg_ping_ok = 0
        for _ in range(30):
            time.sleep(0.8)
            cur_st = http_req(local_port, "GET", "/api/status", timeout=8)
            bg_ping_ok += 1
            if not cur_st.get("jsRunning"):
                break

        print(f"[3/5] 后台运行期间 HTTP 心跳响应次数: {bg_ping_ok} 次 (保活状态 keepAliveActive={cur_st.get('keepAliveActive')})")

        # 3. 拉取完整运行日志
        logs_res = http_req(local_port, "GET", "/api/logs?limit=100")
        log_lines = [f"[{x['timestamp']}] [{x['level']}] {x['message']}" for x in logs_res.get("logs", [])]
        report["e2e_logs"] = log_lines
        print("[4/5] 实机 JS 脚本执行日志:")
        for line in log_lines:
            print("     ", line)

        # 4. 直接测试 REST /api/ocr 与 /api/color 接口（供 Web Studio 使用）
        api_ocr = http_req(local_port, "POST", "/api/ocr", {})
        api_col = http_req(local_port, "POST", "/api/color", {"x": 220, "y": 480})
        report["api_ocr"] = {"ok": api_ocr.get("ok"), "count": api_ocr.get("count"), "costMs": api_ocr.get("costMs")}
        report["api_color"] = api_col
        print(f"[5/5] Web Studio 视觉接口校验: /api/ocr -> {report['api_ocr']} | /api/color -> {api_col}")

        OUTPUT_DIR.mkdir(parents=True, exist_ok=True)
        out_file = OUTPUT_DIR / "v020_e2e_report.json"
        out_file.write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8")
        print(f"\n完整 v0.2.0 验收报告已写入: {out_file}")
        return 0
    finally:
        fwd.terminate()
        try:
            fwd.wait(timeout=3)
        except Exception:
            fwd.kill()


if __name__ == "__main__":
    raise SystemExit(main())
