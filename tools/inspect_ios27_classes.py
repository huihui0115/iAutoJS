#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""通过 USB 端口转发反射读取运行中 iAutoJS 内存里加载的 iOS 私有类方法表"""

import json
import subprocess
import sys
import time
import urllib.request
from pathlib import Path

UDID = "00008140-0011782C14D8801C"
CLASSES = [
    "XCAXClient_iOS",
    "XCTRunnerDaemonSession",
    "XCUIDevice",
    "XCUIScreen",
    "XCUIApplication",
    "XCUIElement",
    "XCElementSnapshot",
    "XCSynthesizedEventRecord",
    "XCPointerEventPath",
    "XCTRunnerAutomationSession",
]


def post(path: str, body: dict):
    req = urllib.request.Request(
        "http://127.0.0.1:18900" + path,
        data=json.dumps(body).encode("utf-8"),
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=15) as resp:
        return json.loads(resp.read().decode("utf-8"))


def main():
    fwd = subprocess.Popen(
        [sys.executable, "-m", "pymobiledevice3", "usbmux", "forward", "--udid", UDID, "18900", "8900"],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    time.sleep(0.8)
    out = {}
    try:
        for cls in CLASSES:
            res = post("/api/probe/methods", {"className": cls})
            out[cls] = res
            print(f"\n=== {cls} (ok={res.get('ok')}) ===")
            if res.get("ok"):
                print("  classMethods:", res.get("classMethods", [])[:40])
                inst = [
                    m
                    for m in res.get("instanceMethods", [])
                    if any(
                        k in m.lower()
                        for k in (
                            "snap", "app", "client", "elem", "screen", "synth",
                            "auto", "proxy", "tree", "child", "frame", "label",
                            "init", "shared", "default", "active", "system",
                            "ax", "touch", "event", "hid", "press", "button",
                            "screenshot", "query", "launch", "terminate"
                        )
                    )
                ]
                print(f"  keyInstance ({len(inst)}/{len(res.get('instanceMethods', []))}):")
                for m in inst[:55]:
                    print(f"    - {m}")
        dst = Path(__file__).resolve().parent / "stage0_probe" / "output" / "ios27_methods.json"
        dst.write_text(json.dumps(out, ensure_ascii=False, indent=2), encoding="utf-8")
        print(f"\n完整方法表已保存: {dst}")
    finally:
        fwd.terminate()


if __name__ == "__main__":
    main()
