#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
iAutoJS v1.0.1 Windows 全自动一键激活核心引擎
流程：识别 USB 真机 -> 自动检查/挂载 DDI -> 拉起手机 iAutoJS -> testmanagerd 授权 PID
     -> 手机进程内加载 XCTest 与 DaemonSession 握手 -> 脱机态原生节点树验收
"""

import argparse
import asyncio
import json
import subprocess
import sys
import time
import urllib.request
import webbrowser
from pathlib import Path
from typing import Any, Optional, Tuple, cast

from packaging.version import Version
from pymobiledevice3.dtx import NSUUID
from pymobiledevice3.exceptions import RemotePairingCompletedError
from pymobiledevice3.lockdown import create_using_usbmux
from pymobiledevice3.usbmux import list_devices
from pymobiledevice3.remote import userspace_tunnel
from pymobiledevice3.remote.tunnel_service import RemotePairingLockdownService
from pymobiledevice3.services.installation_proxy import InstallationProxyService
from pymobiledevice3.services.dvt.testmanaged.dtx_services import (
    XCTestManager_DaemonConnectionInterface,
)
from pymobiledevice3.services.dvt.testmanaged.xctest_types import XCTCapabilities
from pymobiledevice3.services.dvt.testmanaged.xcuitest import (
    ProxyIdeToDaemonService,
    _TestManagerProvider,
)


import os
import socket


def _build_env_with_local_proxy() -> dict:
    env = os.environ.copy()
    env["PYTHONIOENCODING"] = "utf-8"
    env["NO_COLOR"] = "1"
    if not env.get("HTTPS_PROXY"):
        for port in (7897, 7890, 10809):
            try:
                with socket.create_connection(("127.0.0.1", port), timeout=0.25):
                    env["HTTPS_PROXY"] = f"http://127.0.0.1:{port}"
                    env["HTTP_PROXY"] = f"http://127.0.0.1:{port}"
                    break
            except OSError:
                pass
    return env


def pmd3_run(*args: str, timeout: int = 30) -> subprocess.CompletedProcess:
    return subprocess.run(
        [sys.executable, "-m", "pymobiledevice3", *args],
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
        timeout=timeout,
        env=_build_env_with_local_proxy(),
    )


_DIRECT_HTTP_OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}))
RELAY_DEFAULT_PORT = 9101


def _sync_pc_connection_config(wifi_ip: str, api_token: str) -> None:
    """将 USB 握手拿到的手机 Wi-Fi IP 与局域网 API 口令同步至电脑 .iauto/connection.json，确保拔线后无线调试免输口令直连"""
    try:
        from iauto_client import load_connection_config, save_connection_config
        cfg = load_connection_config()
        changed = False
        if wifi_ip and wifi_ip != "127.0.0.1" and cfg.get("wifiHost") != wifi_ip:
            cfg["wifiHost"] = wifi_ip
            changed = True
        if api_token and cfg.get("apiToken") != api_token:
            cfg["apiToken"] = api_token
            changed = True
        if changed:
            save_connection_config(cfg)
    except Exception:
        pass


def _pick_free_usb_port_if_busy(preferred_port: int) -> int:
    try:
        with socket.create_connection(("127.0.0.1", preferred_port), timeout=0.25):
            # 端口已被占用，检查是否已经是发往 iAutoJS 的有效转发
            try:
                st = http_json(preferred_port, "GET", "/api/status", timeout=0.6)
                if isinstance(st, dict) and "pid" in st:
                    return preferred_port
            except Exception:
                pass
            with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
                s.bind(("127.0.0.1", 0))
                return int(s.getsockname()[1])
    except OSError:
        return preferred_port


def http_json(port: int, method: str, path: str, body: Optional[dict] = None, timeout: int = 20) -> Any:
    url = f"http://127.0.0.1:{port}{path}"
    data = json.dumps(body).encode("utf-8") if body is not None else None
    headers = {"Content-Type": "application/json"} if data else {}
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    with _DIRECT_HTTP_OPENER.open(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8"))


def _is_virtual_or_tun_ip(ip: str) -> bool:
    return (
        not ip
        or ip.startswith("127.")
        or ip.startswith("169.254.")
        or ip.startswith("198.18.")
        or ip.startswith("198.19.")
        or ip.startswith("10.7.0.")
    )


def detect_pc_lan_ip_for_phone(phone_wifi_ip: str) -> str:
    """根据手机 Wi-Fi 网段精准选择电脑物理网卡 IP（彻底免疫 Clash/Meta TUN 198.18.0.1 及 VMware/WSL 虚拟网卡干扰）"""
    candidates: list[str] = []
    try:
        for info in socket.getaddrinfo(socket.gethostname(), None, socket.AF_INET):
            ip = str(info[4][0])
            if not _is_virtual_or_tun_ip(ip) and ip not in candidates:
                candidates.append(ip)
    except Exception:
        pass

    phone_prefix24 = ".".join(phone_wifi_ip.split(".")[:3]) + "." if phone_wifi_ip.count(".") == 3 else ""
    if phone_prefix24:
        for ip in candidates:
            if ip.startswith(phone_prefix24):
                return ip

    targets = []
    if phone_wifi_ip and phone_wifi_ip != "127.0.0.1":
        targets.append((phone_wifi_ip, 8900))
    targets.append(("223.5.5.5", 53))
    for host, port in targets:
        try:
            with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
                s.connect((host, port))
                ip = s.getsockname()[0]
                if not _is_virtual_or_tun_ip(ip):
                    return ip
        except Exception:
            pass

    # 过滤常见 VMware .1 宿主网关尾号，优先返回真实物理以太网/WLAN 地址
    non_vm_gw = [ip for ip in candidates if not ip.endswith(".1")]
    if non_vm_gw:
        return non_vm_gw[0]
    return candidates[0] if candidates else ""


def ensure_local_relay_daemon(relay_port: int = RELAY_DEFAULT_PORT) -> bool:
    """确保电脑后台静默运行 :9101 无线重开自激活反射服务"""
    try:
        from cloud_server_demo import ensure_relay_daemon_in_background
        return ensure_relay_daemon_in_background(relay_port)
    except Exception:
        cloud_script = Path(__file__).resolve().parent / "cloud_server_demo.py"
        if not cloud_script.is_file():
            return False
        res = subprocess.run(
            [sys.executable, str(cloud_script), "--ensure-relay-daemon", "--relay-port", str(relay_port)],
            capture_output=True,
            timeout=6,
        )
        return res.returncode == 0


async def detect_device_and_bundle(udid: str, bundle_id: str) -> Tuple[str, str, dict, Optional[dict], Optional[bytes]]:
    devs = await list_devices()
    if not devs:
        raise RuntimeError("未检测到已插线的 iPhone/iPad！请检查数据线并确认手机已解锁且点击了『信任此电脑』。")

    chosen = None
    if udid:
        for d in devs:
            if d.serial == udid:
                chosen = d
                break
        if not chosen:
            raise RuntimeError(f"未找到指定 UDID: {udid}")
    else:
        usb = [d for d in devs if d.is_usb]
        chosen = usb[0] if usb else devs[0]

    udid = chosen.serial
    rp_plist_bytes: Optional[bytes] = None

    async with await create_using_usbmux(serial=udid) as ld:
        prod_ver = str(ld.product_version or "17.0")
        dev_info = {
            "DeviceName": ld.display_name or "iPhone",
            "ProductVersion": prod_ver,
            "ProductType": getattr(ld, "product_type", ""),
        }
        pair_record = ld.pair_record if isinstance(ld.pair_record, dict) else None

        # 开启无线 Lockdown 支持（供 iOS 15-16 老机型本机脱机重连 lockdownd:62078）
        try:
            await ld.set_value(True, domain="com.apple.mobile.wireless_lockdown", key="EnableWifiConnections")
        except Exception:
            pass

        if not bundle_id:
            apps = await InstallationProxyService(lockdown=ld).get_apps(
                application_type="User",
                calculate_sizes=False,
            )
            for bid, meta in apps.items():
                disp = str(meta.get("CFBundleDisplayName") or meta.get("CFBundleName") or "")
                if "iautojs" in bid.lower() or "iautojs" in disp.lower():
                    bundle_id = bid
                    break

        # 针对 iOS 17 ~ 27：通过已授信的 USB Lockdown 通道免 6 位码、零弹窗生成 RemotePairing 凭证 (rp_pairing_file.plist)！
        major_ver = Version(prod_ver.split()[0]).major
        if major_ver >= 17:
            try:
                import plistlib
                rp_svc = await RemotePairingLockdownService.create(ld)
                try:
                    await rp_svc.connect(autopair=True)
                except RemotePairingCompletedError:
                    pass
                finally:
                    await rp_svc.close()

                pr = rp_svc.pair_record
                if isinstance(pr, dict) and pr.get("public_key") and pr.get("private_key"):
                    rp_dict = {
                        "public_key": pr["public_key"],
                        "private_key": pr["private_key"],
                        "identifier": rp_svc.identifier,
                    }
                    if rp_svc.peer_alt_irk:
                        rp_dict["alt_irk"] = rp_svc.peer_alt_irk
                    rp_plist_bytes = plistlib.dumps(rp_dict)
            except Exception as rp_exc:
                print(f"      [提示] 自动生成 RemotePairing 凭证跳过: {rp_exc}")

    if not bundle_id:
        raise RuntimeError("未在手机上检测到已安装的 iAutoJS，请先使用 Sideloadly 或证书签名工具安装 IPA！")

    return udid, bundle_id, dev_info, pair_record, rp_plist_bytes


def ensure_ddi_mounted(udid: str) -> None:
    print("[2/6] 检查开发者磁盘镜像 (DDI) 挂载状态...")
    r = pmd3_run("mounter", "list", "--udid", udid, timeout=20)
    raw = (r.stdout or "").strip()
    mounted = r.returncode == 0 and len(raw) > 5 and raw != "[]" and raw != "{}"
    if mounted:
        print("      ✓ DDI 已挂载，直接复用！")
        return

    print("      检测到设备尚未挂载 DDI（可能刚重启过），正在免管理员自动签发并挂载...")
    m = pmd3_run("mounter", "auto-mount", "--udid", udid, timeout=120)
    combined = f"{m.stdout}\n{m.stderr}"
    if m.returncode != 0 and "already mounted" not in combined.lower():
        raise RuntimeError(f"自动挂载 DDI 失败（请确认手机已开启开发者模式且电脑可联网）:\n{combined[:400]}")
    print("      ✓ DDI 自动挂载成功！")


def sync_pairing_record_to_phone(
    udid: str,
    local_port: int,
    phone_wifi_ip: str = "",
    pair_record: Optional[dict] = None,
    rp_plist_bytes: Optional[bytes] = None,
) -> None:
    """将 Lockdown 凭证、iOS 17-27 免 6 位码 RemotePairing 凭证及电脑 :9101 无线反射配置同步写入手机，实现拔线杀后台重开 100% 全自动自激活！"""
    import plistlib

    # 0. 自动启动电脑后台静默 :9101 无线自激活反射守护，并将电脑局域网 IP 同步进手机
    relay_ok = ensure_local_relay_daemon(RELAY_DEFAULT_PORT)
    pc_lan_ip = detect_pc_lan_ip_for_phone(phone_wifi_ip)
    if pc_lan_ip:
        try:
            http_json(
                local_port,
                "POST",
                "/api/pair/relay-config",
                {
                    "relayHostIP": pc_lan_ip,
                    "relayPort": RELAY_DEFAULT_PORT,
                    "packageServerURL": f"http://{pc_lan_ip}:9100",
                },
                timeout=6,
            )
            if relay_ok:
                print(f"      ✓ 已启动电脑后台无线自激活反射守护 ({pc_lan_ip}:{RELAY_DEFAULT_PORT}) 并同步至手机！")
        except Exception:
            pass

    # 1. 写入 iOS 17 ~ 27 纯软件 CDTunnel 自激活核心凭证 (rp_pairing_file.plist)
    if rp_plist_bytes:
        try:
            req_rp = urllib.request.Request(
                f"http://127.0.0.1:{local_port}/api/pair/import?kind=rp",
                data=rp_plist_bytes,
                headers={"Content-Type": "application/octet-stream"},
                method="POST",
            )
            with _DIRECT_HTTP_OPENER.open(req_rp, timeout=8) as resp:
                res = json.loads(resp.read().decode("utf-8"))
                if res.get("ok"):
                    print("      ✓ 已免 6 位码自动写入 iOS 17~27 本机自激活凭证 (rp_pairing_file)！")
        except Exception:
            pass

    # 2. 写入 Lockdown 配对凭证 (供 iOS 15 ~ 16 苹果 7 等机型本机自激活)
    try:
        raw_plist: Optional[bytes] = None
        if pair_record:
            raw_plist = plistlib.dumps(pair_record)
        else:
            win_lockdown = Path(os.environ.get("ALLUSERSPROFILE", r"C:\ProgramData")) / "Apple" / "Lockdown" / f"{udid}.plist"
            if win_lockdown.is_file():
                raw_plist = win_lockdown.read_bytes()
        if not raw_plist:
            return

        # 同步缓存一份至本地 .iauto/lockdown_cache/<udid>.plist 及 IP->UDID 快速索引，供 :9101 无线自激活守护 0.15s 免插线秒级激活
        try:
            cache_dir = Path(__file__).resolve().parent.parent / ".iauto" / "lockdown_cache"
            cache_dir.mkdir(parents=True, exist_ok=True)
            (cache_dir / f"{udid}.plist").write_bytes(raw_plist)
            if phone_wifi_ip and phone_wifi_ip != "127.0.0.1":
                idx_file = cache_dir / "ip_index.json"
                idx_map: dict = {}
                if idx_file.is_file():
                    try:
                        idx_map = json.loads(idx_file.read_text("utf-8"))
                    except Exception:
                        idx_map = {}
                idx_map[phone_wifi_ip] = udid
                idx_file.write_text(json.dumps(idx_map, indent=2), encoding="utf-8")
        except Exception:
            pass

        req = urllib.request.Request(
            f"http://127.0.0.1:{local_port}/api/pair/import?kind=lockdown",
            data=raw_plist,
            headers={"Content-Type": "application/octet-stream"},
            method="POST",
        )
        with _DIRECT_HTTP_OPENER.open(req, timeout=8) as resp:
            res = json.loads(resp.read().decode("utf-8"))
            if res.get("ok") and not rp_plist_bytes:
                print("      ✓ 已自动将永久自激活配对凭证写入手机沙盒（后续杀后台重开 App 将自动激活）！")
    except Exception:
        pass


async def activate_pipeline(udid: str, bundle_id: str, local_port: int, keep_usb_studio: bool) -> int:
    print("========================================================")
    print("   ⚡ iAutoJS v1.0.1 一键脱机激活引擎 (iOS 15 - 27)")
    print("========================================================")
    print("[1/6] 正在扫描 USB 连接的 iOS 真机...")
    udid, bundle_id, dev_info, pair_record, rp_plist_bytes = await detect_device_and_bundle(udid, bundle_id)
    dev_name = dev_info.get("DeviceName", "iPhone")
    prod_ver = str(dev_info.get("ProductVersion", "27.0"))
    major = Version(prod_ver.split()[0]).major
    print(f"      ✓ 已识别设备: {dev_name} (iOS {prod_ver}) | UDID: {udid}")
    print(f"      ✓ 目标单包名: {bundle_id}")

    ensure_ddi_mounted(udid)

    print("[3/6] 正在自动唤醒手机端 iAutoJS 主程序...")
    if major >= 17:
        pmd3_run("developer", "core-device", "launch-application", "--udid", udid, bundle_id, timeout=30)
    else:
        pmd3_run("developer", "dvt", "launch", "--udid", udid, bundle_id, timeout=30)
    time.sleep(1.8)

    local_port = _pick_free_usb_port_if_busy(local_port)
    fwd = subprocess.Popen(
        [sys.executable, "-m", "pymobiledevice3", "usbmux", "forward", "--udid", udid, str(local_port), "8900"],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    try:
        status = None
        for _ in range(10):
            try:
                status = http_json(local_port, "GET", "/api/status", timeout=5)
                break
            except Exception:
                time.sleep(0.8)
        if not status:
            raise RuntimeError("无法连通手机端 iAutoJS 本地服务 (:8900)，请解锁手机并将 iAutoJS 切到前台重试。")

        pid = int(status["pid"])
        wifi_ip = str(status.get("wifiIP", "127.0.0.1")).strip()
        api_token = str(status.get("apiToken", "")).strip()
        app_ver = status.get("appVersion", "0.5.0")
        print(f"      ✓ 已握手 iAutoJS v{app_ver} | PID={pid} | 手机 Wi-Fi IP={wifi_ip}")
        _sync_pc_connection_config(wifi_ip, api_token)
        sync_pairing_record_to_phone(udid, local_port, wifi_ip, pair_record, rp_plist_bytes)

        # 写入凭证耗时约 1~2 秒，期间手机端冷启单包自激活可能已率先完成；复查最新状态，已就绪则绝不覆写 testmanagerd 会话！
        try:
            fresh_status = http_json(local_port, "GET", "/api/status", timeout=5)
            if isinstance(fresh_status, dict) and fresh_status.get("pid") == pid:
                status = fresh_status
        except Exception:
            pass

        if status.get("driverActive"):
            print("      ⚡ 检测到本机单包自激活已率先就绪，跳过重复 DTX 授权并直接执行脱机验收...")
        else:
            sid = NSUUID.uuid4()
            sid_str = str(sid).upper()
            print(f"[4/6] 建立 testmanagerd DTX 会话并授权主进程 PID={pid}...")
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
                            await main_daemon._IDE_initiateSessionWithIdentifier_capabilities_(
                                sid, XCTCapabilities({"XCTIssue": 1})
                            )
                        else:
                            await main_daemon._IDE_initiateSessionWithIdentifier_forClient_atPath_protocolVersion_(
                                sid, "iAutoJS", "/Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild", 36
                            )
                        auth_ok = await ctrl_daemon.authorize_test(major, pid)
                        print(f"      ✓ testmanagerd PID 授权通过: {auth_ok}")

                        print("[5/6] 触发手机进程内加载 XCTest 全家桶与本地 XPC 握手...")
                        xc_res = http_json(local_port, "POST", "/api/probe/xctest", {"sessionUUID": sid_str})
                        try:
                            http_json(
                                local_port,
                                "POST",
                                "/api/eval",
                                {"code": "setDriverSettings({ waitForQuiescence: false, snapshotTimeoutMs: 6000 })"},
                                timeout=5,
                            )
                        except Exception:
                            pass
                        sess_res = http_json(local_port, "POST", "/api/probe/session")
                        auto_res = http_json(local_port, "POST", "/api/probe/enable-automation", timeout=30)
                        print(
                            f"      ✓ 已加载 {xc_res.get('loadedCount')} 个系统框架 | "
                            f"DaemonSession={sess_res.get('ok')} | UI动作授权={auto_res.get('ok')}"
                        )
            finally:
                await provider_conn.close()

        print("[6/6] 已断开电脑 DTX 控制通道，正在验证【拔线脱机态】节点树与真机截屏闭环...")
        time.sleep(0.5)
        offline = {}
        for attempt in range(2):
            try:
                offline = http_json(local_port, "GET", "/api/nodes?maxDepth=24&maxNodes=400", timeout=20)
                if offline.get("ok"):
                    break
            except Exception as exc:
                offline = {"ok": False, "error": str(exc)}
            if attempt == 0:
                # 注意：[5/6] DTX 存活期已完成 enable-automation，断开 DTX 后切勿在 iOS 15 上重复调用以免触发 60s 等待
                time.sleep(0.6)

        if not offline.get("ok"):
            raise RuntimeError(f"脱机态原生节点树验收失败: {offline.get('error') or offline.get('message') or offline}")

        cnt = int(offline.get("nodeCount", 0))
        cost = offline.get("costMs", 0)
        if cnt <= 0:
            raise RuntimeError("脱机态原生节点树返回 0 个节点，驱动可能未真正就绪")
        print(f"      ✓ 脱机态原生节点树实测成功：{cnt} 个节点，耗时仅 {cost} ms！")

        # 同步验收真机截屏接口（防假绿灯：必须拿到真实 JPEG 数据）
        shot_ok = False
        shot_err = ""
        for _ in range(2):
            try:
                req = urllib.request.Request(f"http://127.0.0.1:{local_port}/api/screenshot?q=0.4", method="GET")
                with _DIRECT_HTTP_OPENER.open(req, timeout=15) as resp:
                    raw_img = resp.read()
                    if resp.status == 200 and len(raw_img) > 1000 and raw_img[:2] == b"\xff\xd8":
                        print(f"      ✓ 脱机态真机截屏实测成功：{len(raw_img)} 字节 JPEG！")
                        shot_ok = True
                        break
                    shot_err = f"返回异常图像 data={len(raw_img)}"
            except urllib.error.HTTPError as he:
                shot_err = f"HTTP {he.code}: {he.read().decode('utf-8', 'ignore')[:180]}"
            except Exception as exc:
                shot_err = str(exc)
            time.sleep(0.8)
        if not shot_ok:
            raise RuntimeError(f"脱机态真机截屏验收未通过: {shot_err}")

        print("\n========================================================")
        print(" 🎉 激活与双项脱机验收圆满成功！现在可以【拔掉 USB 数据线】脱机运行脚本！")
        if wifi_ip and wifi_ip != "127.0.0.1":
            print(f" 💻 局域网可视化 Web Studio : http://{wifi_ip}:8900")
        print(f" 🔌 USB 免局域网 Web Studio : http://127.0.0.1:{local_port}")
        print("========================================================")

        if keep_usb_studio:
            studio_url = f"http://127.0.0.1:{local_port}"
            print(f"\n正在为你自动打开电脑浏览器 Web Studio ({studio_url})...")
            print("保持本窗口开启即可享受 USB 零延迟高清实时投屏与节点拾取（按 Ctrl+C 退出转发）。")
            webbrowser.open(studio_url)
            while True:
                time.sleep(1.0)
        return 0
    finally:
        fwd.terminate()
        try:
            fwd.wait(timeout=3)
        except Exception:
            fwd.kill()


def main() -> int:
    parser = argparse.ArgumentParser(description="iAutoJS v1.0.1 Windows 一键脱机激活引擎")
    parser.add_argument("--udid", default="", help="指定设备 UDID")
    parser.add_argument("--bundle-id", default="", help="指定 iAutoJS Bundle ID")
    parser.add_argument("--local-port", type=int, default=18900, help="USB 本地映射端口")
    parser.add_argument("--open-studio", action="store_true", help="激活后保持 USB 转发并在浏览器打开可视化 Web Studio")
    args = parser.parse_args()
    try:
        return asyncio.run(activate_pipeline(args.udid, args.bundle_id, args.local_port, args.open_studio))
    except KeyboardInterrupt:
        print("\n已停止 USB 转发服务。")
        return 0
    except Exception as exc:
        print(f"\n[激活失败] {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
