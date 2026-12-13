#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
iAutoJS 协同激活与闭环实测脚本 (PC testmanagerd 授权 + 手机 Self-Runner 握手 + 原生节点树 + 脱机验证)
"""

import argparse
import asyncio
import json
import subprocess
import sys
import time
import urllib.request
from pathlib import Path
from typing import Any, Optional, cast

from packaging.version import Version
from pymobiledevice3.dtx import NSUUID
from pymobiledevice3.lockdown import create_using_usbmux
from pymobiledevice3.remote import userspace_tunnel
from pymobiledevice3.services.dvt.testmanaged.dtx_services import (
    XCTestManager_DaemonConnectionInterface,
)
from pymobiledevice3.services.dvt.testmanaged.xctest_types import XCTCapabilities
from pymobiledevice3.services.dvt.testmanaged.xcuitest import (
    ProxyIdeToDaemonService,
    _TestManagerProvider,
)

OUTPUT_DIR = Path(__file__).resolve().parent / "stage0_probe" / "output"


def http_json(port: int, method: str, path: str, body: Optional[dict] = None, timeout: int = 20) -> Any:
    url = f"http://127.0.0.1:{port}{path}"
    data = json.dumps(body).encode("utf-8") if body is not None else None
    headers = {"Content-Type": "application/json"} if data else {}
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8"))


def find_device_and_app(udid: str, bundle_id: str):
    if not udid:
        out = subprocess.check_output(
            [sys.executable, "-m", "pymobiledevice3", "usbmux", "list"],
            text=True, encoding="utf-8", errors="replace", timeout=15
        )
        devs = json.loads(out)
        if not devs:
            raise RuntimeError("未检测到已连接的 USB 设备")
        usb = [d for d in devs if str(d.get("ConnectionType", "")).upper() == "USB"]
        udid = (usb[0] if usb else devs[0]).get("UniqueDeviceID") or ""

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
            raise RuntimeError("未在手机上找到 iAutoJS")
    return udid, bundle_id


async def run_activation(udid: str, bundle_id: str, local_port: int, enable_auto: bool, test_tap: bool) -> int:
    udid, bundle_id = find_device_and_app(udid, bundle_id)
    print(f"设备 UDID : {udid}")
    print(f"应用包名  : {bundle_id}")

    # 1. 拉起手机端 iAutoJS
    print("\n[1/7] 拉起手机端 iAutoJS...")
    subprocess.run(
        [sys.executable, "-m", "pymobiledevice3", "developer", "core-device", "launch-application", "--udid", udid, bundle_id],
        capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=30
    )
    time.sleep(2.0)

    # 2. 建立 USB 端口转发并读取当前 PID 与版本
    fwd = subprocess.Popen(
        [sys.executable, "-m", "pymobiledevice3", "usbmux", "forward", "--udid", udid, str(local_port), "8900"],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, encoding="utf-8", errors="replace"
    )
    report: dict = {"udid": udid, "bundleId": bundle_id}
    try:
        status = None
        for _ in range(8):
            try:
                status = http_json(local_port, "GET", "/api/status")
                break
            except Exception:
                time.sleep(1.0)
        if not status:
            raise RuntimeError("无法连接手机 iAutoJS 8900 端口，请确认 App 已打开在前台。")

        pid = int(status["pid"])
        ios_ver = str(status["systemVersion"])
        major = Version(ios_ver).major
        report["status"] = status
        print(f"[2/7] 已连通 iAutoJS v{status.get('appVersion')} | PID={pid} | iOS={ios_ver}")

        # 3. 与 testmanagerd 建立 DTX 控制会话并授权该 PID（保持会话直到手机端握手完成！）
        sid = NSUUID.uuid4()
        sid_str = str(sid).upper()
        print(f"[3/7] 建立 testmanagerd DTX 会话并授权 PID={pid} | SessionUUID={sid_str}...")
        provider_conn = (
            await userspace_tunnel.establish_userspace_rsd(serial=udid)
            if major >= 17
            else await create_using_usbmux(serial=udid)
        )
        try:
            ctrl_tm = _TestManagerProvider(provider_conn)
            main_tm = _TestManagerProvider(provider_conn)
            async with ctrl_tm, main_tm:
                ctrl_proxy = ProxyIdeToDaemonService(ctrl_tm)
                main_proxy = ProxyIdeToDaemonService(main_tm)
                async with ctrl_proxy, main_proxy:
                    ctrl_daemon = cast(XCTestManager_DaemonConnectionInterface, ctrl_proxy.service.remote_service)
                    main_daemon = cast(XCTestManager_DaemonConnectionInterface, main_proxy.service.remote_service)

                    await ctrl_daemon.init_ctrl_session(major)
                    if major >= 17:
                        await main_daemon._IDE_initiateSessionWithIdentifier_capabilities_(sid, XCTCapabilities({"XCTIssue": 1}))
                    else:
                        await main_daemon._IDE_initiateSessionWithIdentifier_forClient_atPath_protocolVersion_(
                            sid, "iAutoJS", "/Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild", 36
                        )
                    auth_ok = await ctrl_daemon.authorize_test(major, pid)
                    print(f"      testmanagerd PID 授权结果: {auth_ok}")
                    report["authorize_test"] = auth_ok

                    # 4. 在 DTX 会话保持期间，让手机端用同一 UUID 执行 dlopen + DaemonSession 握手
                    print("[4/7] 通知手机端加载 XCTest & XCUIAutomation (同 SessionUUID)...")
                    xc_res = http_json(local_port, "POST", "/api/probe/xctest", {"sessionUUID": sid_str})
                    report["xctest"] = xc_res
                    print(f"      已加载库数: {xc_res.get('loadedCount')} | 命中类: {xc_res.get('classes')}")

                    print("[5/7] 探测 XCTRunnerDaemonSession 握手...")
                    sess_res = http_json(local_port, "POST", "/api/probe/session")
                    report["session"] = sess_res
                    print(f"      握手结果: ok={sess_res.get('ok')} | {sess_res.get('message')} | hasDaemonProxy={sess_res.get('hasDaemonProxy')} | axClient={sess_res.get('axClientAvailable')}")

                    if enable_auto:
                        print("[5.5/7] 显式调用 enableAutomationModeWithError:...")
                        auto_res = http_json(local_port, "POST", "/api/probe/enable-automation", timeout=35)
                        report["enable_automation"] = auto_res
                        print(f"      结果: {auto_res}")

                    print("[6/7] 实测进程内抓取前台原生节点树 (/api/nodes)...")
                    nodes_res = http_json(local_port, "GET", "/api/nodes", timeout=25)
                    report["nodes_connected"] = {
                        "ok": nodes_res.get("ok"),
                        "nodeCount": nodes_res.get("nodeCount"),
                        "costMs": nodes_res.get("costMs"),
                        "errors": nodes_res.get("errors"),
                        "message": nodes_res.get("message"),
                        "sample": (nodes_res.get("nodes") or [])[:15],
                    }
                    print(f"      连线态抓取: ok={nodes_res.get('ok')} | 节点数={nodes_res.get('nodeCount')} | 耗时={nodes_res.get('costMs')} ms")
                    if nodes_res.get("errors") or nodes_res.get("message"):
                        print(f"      提示: {nodes_res.get('message') or nodes_res.get('errors')}")

                    if test_tap:
                        print("[附加] 实测进程内合成物理点击 (220, 480)...")
                        tap_res = http_json(local_port, "POST", "/api/action/tap", {"x": 220, "y": 480, "durationMs": 40})
                        report["tap"] = tap_res
                        print(f"      点击结果: {tap_res}")
        finally:
            await provider_conn.close()

        # 7. 关键验证：断开 testmanagerd DTX 连接后，测试手机端是否仍能脱机抓原生节点树！
        print("\n[7/7] 已断开 testmanagerd DTX 会话，验证【拔线脱机态】抓取原生节点树...")
        time.sleep(1.0)
        offline_nodes = http_json(local_port, "GET", "/api/nodes", timeout=25)
        report["nodes_offline"] = {
            "ok": offline_nodes.get("ok"),
            "nodeCount": offline_nodes.get("nodeCount"),
            "costMs": offline_nodes.get("costMs"),
            "errors": offline_nodes.get("errors"),
            "message": offline_nodes.get("message"),
            "sample": (offline_nodes.get("nodes") or [])[:10],
        }
        print(f"      脱机态抓取: ok={offline_nodes.get('ok')} | 节点数={offline_nodes.get('nodeCount')} | 耗时={offline_nodes.get('costMs')} ms")

        OUTPUT_DIR.mkdir(parents=True, exist_ok=True)
        out_path = OUTPUT_DIR / "self_runner_report.json"
        out_path.write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8")
        print(f"\n完整实测报告已保存: {out_path}")
        return 0
    finally:
        fwd.terminate()
        try:
            fwd.wait(timeout=3)
        except Exception:
            fwd.kill()


def main() -> int:
    parser = argparse.ArgumentParser(description="iAutoJS 协同激活与脱机原生节点树实测工具")
    parser.add_argument("--udid", default="", help="设备 UDID")
    parser.add_argument("--bundle-id", default="", help="iAutoJS Bundle ID")
    parser.add_argument("--local-port", type=int, default=18900, help="本地转发端口")
    parser.add_argument("--enable-auto", action="store_true", help="显式调用 enableAutomationModeWithError:")
    parser.add_argument("--test-tap", action="store_true", help="同时实测一次物理点击")
    args = parser.parse_args()
    return asyncio.run(run_activation(args.udid, args.bundle_id, args.local_port, args.enable_auto, args.test_tap))


if __name__ == "__main__":
    raise SystemExit(main())
