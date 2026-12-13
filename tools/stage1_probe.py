#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
iAutoJS Stage 1 USB 远程联调与探针脚本
功能：通过 pymobiledevice3 拉起手机上的 iAutoJS，建立 usbmux 端口转发，
      自动执行 /api/status、DDI 路径扫描、dlopen(XCTest)、DaemonSession 探测与热推 JS 自检。
"""

import argparse
import json
import subprocess
import sys
import time
import urllib.request
from pathlib import Path
from typing import Any, Optional

OUTPUT_DIR = Path(__file__).resolve().parent / "stage0_probe" / "output"


def detect_device_and_app(udid: str, bundle_id: str):
    """自动发现已连接的 USB 设备和已签装的 iAutoJS Bundle ID"""
    if not udid:
        out = subprocess.check_output(
            [sys.executable, "-m", "pymobiledevice3", "usbmux", "list"],
            text=True, encoding="utf-8", errors="replace", timeout=15
        )
        devs = json.loads(out)
        if not devs:
            raise RuntimeError("未检测到已连接的 USB iOS 设备")
        usb = [d for d in devs if str(d.get("ConnectionType", "")).upper() == "USB"]
        sel = usb[0] if usb else devs[0]
        udid = sel.get("UniqueDeviceID") or sel.get("Identifier") or ""

    if not bundle_id:
        out = subprocess.check_output(
            [sys.executable, "-m", "pymobiledevice3", "apps", "list", "--udid", udid, "--type", "User"],
            text=True, encoding="utf-8", errors="replace", timeout=20
        )
        apps = json.loads(out)
        for bid, info in apps.items():
            if "iautojs" in bid.lower() or "iautojs" in str(info.get("CFBundleDisplayName", "")).lower():
                bundle_id = bid
                break
        if not bundle_id:
            raise RuntimeError("未在手机上找到已安装的 iAutoJS，请先签名安装。")

    return udid, bundle_id


def http_json(port: int, method: str, path: str, body: Optional[dict] = None) -> Any:
    url = f"http://127.0.0.1:{port}{path}"
    data = json.dumps(body).encode("utf-8") if body is not None else None
    headers = {"Content-Type": "application/json"} if data else {}
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    with urllib.request.urlopen(req, timeout=15) as resp:
        return json.loads(resp.read().decode("utf-8"))


def main() -> int:
    parser = argparse.ArgumentParser(description="iAutoJS Stage 1 USB 自动联调探针")
    parser.add_argument("--udid", default="", help="目标设备 UDID（留空自动识别）")
    parser.add_argument("--bundle-id", default="", help="iAutoJS Bundle ID（留空自动识别）")
    parser.add_argument("--local-port", type=int, default=18900, help="本地转发端口")
    parser.add_argument("--no-launch", action="store_true", help="不主动拉起 App（已在前台运行时使用）")
    args = parser.parse_args()

    udid, bid = detect_device_and_app(args.udid, args.bundle_id)
    print(f"目标设备 UDID : {udid}")
    print(f"目标 BundleID : {bid}")

    if not args.no_launch:
        print("\n=== [1/6] 通过 CoreDevice 拉起 iAutoJS ===")
        p = subprocess.run(
            [sys.executable, "-m", "pymobiledevice3", "developer", "core-device", "launch-application", "--udid", udid, bid],
            capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=35
        )
        print(f"exit={p.returncode}")
        if p.stdout.strip():
            print(p.stdout.strip()[:600])
        if p.stderr.strip():
            print(p.stderr.strip()[:600])
        time.sleep(2.0)

    print(f"\n=== [2/6] 建立 usbmux 端口转发 127.0.0.1:{args.local_port} -> 手机 8900 ===")
    fwd = subprocess.Popen(
        [sys.executable, "-m", "pymobiledevice3", "usbmux", "forward", "--udid", udid, str(args.local_port), "8900"],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, encoding="utf-8", errors="replace"
    )

    result: dict = {"udid": udid, "bundleId": bid}
    try:
        connected = False
        last_err = ""
        for _ in range(8):
            try:
                st = http_json(args.local_port, "GET", "/api/status")
                result["status"] = st
                connected = True
                print("\n=== [3/6] /api/status ===")
                print(json.dumps(st, ensure_ascii=False, indent=2))
                break
            except Exception as exc:
                last_err = str(exc)
                time.sleep(1.0)

        if not connected:
            print(f"\n[连接失败] {last_err}")
            print("可能原因：")
            print("  1. 手机尚未在「设置 -> 通用 -> VPN 与设备管理」信任当前 Apple ID 开发者证书；")
            print("  2. 手机未解锁或首次弹出「允许访问本地网络」权限框尚未点击允许；")
            print("  3. 请手动在手机桌面点开一次 iAutoJS，然后再重跑本脚本。")
            return 2

        print("\n=== [4/6] /api/probe/ddi (扫描 DDI 镜像路径) ===")
        ddi = http_json(args.local_port, "POST", "/api/probe/ddi")
        result["ddi"] = ddi
        hits = [x for x in ddi.get("items", []) if x.get("exists")]
        print(f"命中路径数: {len(hits)} / {len(ddi.get('items', []))}")
        for h in hits:
            print(f"  [存在] {h.get('path')} (readable={h.get('readable')})")

        print("\n=== [5/6] /api/probe/xctest (测试 dlopen XCTest & 私有类反射) ===")
        xc = http_json(args.local_port, "POST", "/api/probe/xctest")
        result["xctest"] = xc
        print(json.dumps(xc, ensure_ascii=False, indent=2))

        print("\n=== [6/6] /api/probe/session (探测 XCTRunnerDaemonSession) ===")
        sess = http_json(args.local_port, "POST", "/api/probe/session")
        result["session"] = sess
        print(json.dumps(sess, ensure_ascii=False, indent=2))

        print("\n=== [附加] /api/js/run (热推 JS 脚本到手机 JavaScriptCore) ===")
        js_code = (
            'log("USB 热推 JS 成功! iOS=" + device.systemVersion + " PID=" + device.pid'
            ' + " pt=" + device.width + "x" + device.height);'
            'const b = node().type("Button").textContains("确定").findOne(100);'
            'log("链式 node() 测试完成, result=" + b);'
        )
        run_res = http_json(args.local_port, "POST", "/api/js/run", {"name": "usb_selftest.js", "code": js_code})
        print("run:", run_res)
        time.sleep(0.8)

        logs = http_json(args.local_port, "GET", "/api/logs")
        result["logs"] = logs.get("logs", [])
        print("\n=== 手机端最近日志 ===")
        for item in result["logs"][-20:]:
            print(f"[{item['timestamp']}] [{item['level']}] {item['message']}")

        OUTPUT_DIR.mkdir(parents=True, exist_ok=True)
        out_file = OUTPUT_DIR / "stage1_probe.json"
        out_file.write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding="utf-8")
        print(f"\n完整结果已保存至: {out_file}")
        return 0
    finally:
        fwd.terminate()
        try:
            fwd.wait(timeout=3)
        except Exception:
            fwd.kill()


if __name__ == "__main__":
    raise SystemExit(main())
