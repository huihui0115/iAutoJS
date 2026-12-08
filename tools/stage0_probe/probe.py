#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
iAutoJS Stage 0 真机协议探路脚本（兼容 iOS 15 - 27，Windows 友好）

功能：
1. 检查本机 Python、pymobiledevice3 与 Apple Mobile Device Service 状态
2. 扫描 USB 连接的 iOS 设备（型号、系统版本、Build、UDID）
3. 检测开发者模式状态（支持 --reveal-dev-mode 显示入口）
4. 检测开发者磁盘镜像 (DDI) 状态（支持 --mount 自动下载并挂载）
5. 探测 lockdown / RSD (RemoteXPC) 可用服务列表并高亮关键自动化服务
6. 实测免 WDA DVT 截屏，记录耗时与分辨率
7. 实测免 WDA axAuditDaemon 原生节点服务探测
8. 可选实测免 WDA CoreDevice HID 点击（默认关闭，需显式传 --test-tap）
9. 生成中文 Markdown 诊断报告 output/probe_report.md 与 JSON 数据 output/probe_report.json
"""

import argparse
import json
import os
import platform
import re
import subprocess
import sys
import time
from datetime import datetime
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

SCRIPT_DIR = Path(__file__).resolve().parent
OUTPUT_DIR = SCRIPT_DIR / "output"

# 关键自动化服务关键字（用于高亮展示）
KEY_SERVICE_PATTERNS = {
    "testmanagerd": r"testmanagerd",
    "axAuditDaemon(原生节点)": r"axAuditDaemon|accessibility",
    "DVT/Instruments(截屏/进程)": r"instruments|dtservicehub|DVTSecureSocketProxy",
    "CoreDevice HID(无水印触控)": r"coredevice\..*hid|universal.*hid",
    "CoreDevice Display(画面流)": r"coredevice\.display",
    "RemotePairing(配对)": r"remotepairing|pairing",
    "AMFI(开发者模式)": r"amfi",
    "DebugServer(调试)": r"debugserver",
}


def run_cmd(cmd: List[str], timeout: int = 30) -> Tuple[int, str, str, int]:
    """执行子进程命令并返回 (退出码, stdout, stderr, 耗时ms)"""
    start = time.perf_counter()
    env = os.environ.copy()
    env["PYTHONIOENCODING"] = "utf-8"
    env["PYTHONUTF8"] = "1"
    try:
        proc = subprocess.run(
            cmd,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=timeout,
            env=env,
        )
        cost_ms = int((time.perf_counter() - start) * 1000)
        return proc.returncode, proc.stdout.strip(), proc.stderr.strip(), cost_ms
    except subprocess.TimeoutExpired as exc:
        cost_ms = int((time.perf_counter() - start) * 1000)
        out = (exc.stdout or "") if isinstance(exc.stdout, str) else ""
        err = f"命令执行超时（>{timeout}s）"
        return -1, out.strip(), err, cost_ms
    except Exception as exc:
        cost_ms = int((time.perf_counter() - start) * 1000)
        return -2, "", f"执行异常: {exc}", cost_ms


def pmd3_cmd(*args: str, timeout: int = 30) -> Tuple[int, str, str, int]:
    """调用当前虚拟环境中的 pymobiledevice3 CLI"""
    return run_cmd([sys.executable, "-m", "pymobiledevice3", *args], timeout=timeout)


def extract_json(text: str) -> Optional[Any]:
    """尽量从带日志前缀的 CLI 输出中提取 JSON 对象或数组"""
    if not text:
        return None
    text = text.strip()
    try:
        return json.loads(text)
    except Exception:
        pass
    for open_ch, close_ch in (("[", "]"), ("{", "}")):
        start = text.find(open_ch)
        end = text.rfind(close_ch)
        if start != -1 and end != -1 and end > start:
            try:
                return json.loads(text[start : end + 1])
            except Exception:
                continue
    return None


def parse_major_version(version_str: str) -> int:
    """提取 iOS 主版本号，例如 '27.0.1' -> 27"""
    m = re.match(r"^\s*(\d+)", str(version_str or ""))
    return int(m.group(1)) if m else 0


def check_apple_service_windows() -> str:
    """检查 Windows Apple Mobile Device Service 运行状态"""
    if platform.system() != "Windows":
        return "非 Windows 平台（跳过）"
    code, out, err, _ = run_cmd(
        [
            "powershell",
            "-NoProfile",
            "-Command",
            "(Get-Service -Name 'Apple Mobile Device Service' -ErrorAction SilentlyContinue).Status",
        ],
        timeout=8,
    )
    if code == 0 and out:
        return out.splitlines()[0].strip()
    return f"未检测到服务 ({err or '请安装 iTunes / Apple Devices 驱动'})"


def get_pmd3_version() -> Tuple[bool, str]:
    """检查 pymobiledevice3 是否已安装并返回版本号"""
    try:
        import importlib.metadata as meta

        ver = meta.version("pymobiledevice3")
        return True, ver
    except Exception:
        code, out, err, _ = pmd3_cmd("version", timeout=10)
        if code == 0 and out:
            return True, out.splitlines()[0].strip()
        return False, err or "未安装"


def discover_subcommands(group_args: List[str]) -> str:
    """查看某个 pymobiledevice3 命令组的 --help，便于适配跨版本 CLI 差异"""
    code, out, err, _ = pmd3_cmd(*group_args, "--help", timeout=10)
    return out if code == 0 else err


def get_image_size(path: Path) -> Optional[Tuple[int, int]]:
    """读取截图分辨率"""
    try:
        from PIL import Image

        with Image.open(path) as img:
            return img.size
    except Exception:
        return None


def build_udid_flag(udid: str) -> List[str]:
    return ["--udid", udid] if udid else []


def build_dev_transport_flags(udid: str, major: int, use_tunneld: bool) -> List[str]:
    """生成 iOS 17+ 免管理员 --userspace（默认）或 --tunnel 参数"""
    if major >= 17 and use_tunneld:
        return ["--tunnel", udid] if udid else ["--tunnel", ""]
    return ["--udid", udid] if udid else []


def probe_accessibility_api(udid: str, major: int, use_tunneld: bool, dump_nodes: bool) -> Dict[str, Any]:
    """尝试探测 axAuditDaemon 原生节点服务"""
    result: Dict[str, Any] = {
        "ok": False,
        "method": "",
        "cost_ms": 0,
        "summary": "",
        "raw_preview": "",
    }
    transport = build_dev_transport_flags(udid, major, use_tunneld)
    last_err = ""

    # 优先尝试无副作用的只读子命令
    for base in (
        ["developer", "accessibility", "capabilities"],
        ["developer", "accessibility", "supported-audit-types"],
    ):
        code, out, err, cost = pmd3_cmd(*base, *transport, timeout=30)
        if code == 0 and out:
            result["ok"] = True
            result["method"] = " ".join(base)
            result["cost_ms"] = cost
            result["summary"] = "axAuditDaemon 服务握手成功！"
            result["raw_preview"] = out[:1200]
            if dump_nodes:
                c2, o2, e2, cost2 = pmd3_cmd(
                    "developer", "accessibility", "list-items", *transport, timeout=35
                )
                result["nodes_ok"] = (c2 == 0 and bool(o2))
                result["nodes_cost_ms"] = cost2
                if result["nodes_ok"]:
                    (OUTPUT_DIR / "ax_nodes_sample.txt").write_text(o2, encoding="utf-8")
                    result["summary"] += f" 且已导出节点样本 ({cost2} ms)"
                else:
                    result["summary"] += f"（导出节点失败: {(e2 or o2)[:100]}）"
            return result
        last_err = (err or out)[:500]

    result["method"] = "developer accessibility capabilities"
    result["summary"] = f"axAuditDaemon 未通过: {last_err[:140]}"
    result["raw_preview"] = last_err
    return result


def build_markdown_report(report: Dict[str, Any]) -> str:
    """生成易读的中文 Markdown 诊断报告"""
    lines: List[str] = []
    lines.append("# iAutoJS Stage 0 真机协议探路报告")
    lines.append("")
    lines.append(f"- **生成时间**：{report['timestamp']}")
    lines.append(f"- **主机系统**：{report['env']['os']}")
    lines.append(f"- **Python 版本**：`{report['env']['python']}`")
    lines.append(f"- **pymobiledevice3 版本**：`{report['env']['pymobiledevice3']}`")
    lines.append(f"- **Apple USB 服务状态**：`{report['env']['apple_service']}`")
    lines.append("")

    dev = report.get("device")
    if not dev:
        lines.append("## ❌ 未检测到已连接的 iOS 设备")
        lines.append("")
        lines.append("请检查：")
        lines.append("1. 数据线是否支持数据传输（建议使用原装/高质量 Type-C 线）。")
        lines.append("2. 手机是否已解锁，并点击了 **「信任此电脑」**。")
        lines.append("3. Windows 服务 `Apple Mobile Device Service` 是否处于 `Running` 状态。")
        if report.get("usbmux_error"):
            lines.append("")
            lines.append("```text")
            lines.append(report["usbmux_error"])
            lines.append("```")
        return "\n".join(lines)

    lines.append("## 1. 目标设备信息")
    lines.append("")
    lines.append("| 字段 | 值 |")
    lines.append("| :--- | :--- |")
    for k in ("DeviceName", "ProductType", "ProductVersion", "BuildVersion", "UniqueDeviceID", "ConnectionType"):
        lines.append(f"| **{k}** | `{dev.get(k, '-')}` |")
    lines.append(f"| **开发者模式** | `{report['steps']['developer_mode'].get('summary', '-')}` |")
    lines.append(f"| **DDI 开发者镜像** | `{report['steps']['ddi'].get('summary', '-')}` |")
    lines.append("")

    lines.append("## 2. 关键自动化服务检测")
    lines.append("")
    matched = report["steps"]["services"].get("matched", {})
    lines.append("| 能力类别 | 状态 | 匹配到的服务名 |")
    lines.append("| :--- | :--- | :--- |")
    for label in KEY_SERVICE_PATTERNS.keys():
        items = matched.get(label, [])
        status = "✅ 可用" if items else "⚠️ 未列出"
        names = ", ".join(f"`{x}`" for x in items[:5]) if items else "-"
        lines.append(f"| {label} | {status} | {names} |")
    lines.append("")

    lines.append("## 3. 核心能力实测结果")
    lines.append("")
    shot = report["steps"]["screenshot"]
    lines.append(f"- **免 WDA DVT 截屏**：{'✅ 成功' if shot.get('ok') else '❌ 失败'}（耗时 `{shot.get('cost_ms', 0)} ms`） — {shot.get('summary', '')}")
    if shot.get("file"):
        lines.append(f"  - 文件：`{shot['file']}`，分辨率：`{shot.get('resolution', '-')}`，大小：`{shot.get('size_kb', 0)} KB`")

    ax = report["steps"]["accessibility"]
    lines.append(f"- **免 WDA 原生节点服务 (`axAuditDaemon`)**：{'✅ 成功' if ax.get('ok') else '⚠️ 未通过'}（耗时 `{ax.get('cost_ms', 0)} ms`） — {ax.get('summary', '')}")

    tap = report["steps"]["hid_tap"]
    if tap.get("skipped"):
        lines.append("- **免 WDA CoreDevice HID 点击**：⏭️ 已跳过（安全默认只读，传 `--test-tap` 可实测）")
    else:
        lines.append(f"- **免 WDA CoreDevice HID 点击**：{'✅ 成功' if tap.get('ok') else '❌ 失败'}（耗时 `{tap.get('cost_ms', 0)} ms`） — {tap.get('summary', '')}")
    lines.append("")

    lines.append("## 4. Stage 1 下一步建议")
    lines.append("")
    for tip in report.get("recommendations", []):
        lines.append(f"- {tip}")
    lines.append("")

    lines.append("## 5. 原始命令摘要（排错用）")
    lines.append("")
    for step_name, payload in report["steps"].items():
        preview = payload.get("raw_preview") or payload.get("error") or ""
        if preview:
            lines.append(f"### `{step_name}`")
            lines.append("```text")
            lines.append(str(preview)[:1500])
            lines.append("```")
            lines.append("")

    return "\n".join(lines)


def main() -> int:
    parser = argparse.ArgumentParser(description="iAutoJS Stage 0 真机协议探路工具 (iOS 15 - 27)")
    parser.add_argument("--udid", default="", help="指定目标设备 UDID（多台连接时使用）")
    parser.add_argument("--mount", action="store_true", help="若未挂载 DDI，自动下载并挂载开发者镜像")
    parser.add_argument("--reveal-dev-mode", action="store_true", help="触发手机显示「开发者模式」菜单入口")
    parser.add_argument("--dump-nodes", action="store_true", help="同时尝试通过 axAuditDaemon 导出前台节点样本")
    parser.add_argument("--use-tunneld", action="store_true", help="改用后台 tunneld 隧道（默认走免管理员 --userspace）")
    parser.add_argument("--test-tap", action="store_true", help="实测一次免 WDA CoreDevice HID 点击（会真实点击屏幕！）")
    parser.add_argument("--x", type=float, default=0.5, help="--test-tap 归一化 X 坐标 (0.0~1.0)，默认 0.5")
    parser.add_argument("--y", type=float, default=0.5, help="--test-tap 归一化 Y 坐标 (0.0~1.0)，默认 0.5")
    args = parser.parse_args()

    OUTPUT_DIR.mkdir(parents=True, exist_ok=True)
    pmd3_ok, pmd3_ver = get_pmd3_version()

    report: Dict[str, Any] = {
        "timestamp": datetime.now().strftime("%Y-%m-%d %H:%M:%S"),
        "env": {
            "os": f"{platform.system()} {platform.release()} ({platform.machine()})",
            "python": platform.python_version(),
            "pymobiledevice3": pmd3_ver,
            "apple_service": check_apple_service_windows(),
        },
        "device": None,
        "steps": {},
        "recommendations": [],
    }

    print("=" * 60)
    print("  iAutoJS Stage 0 真机协议探路工具")
    print("=" * 60)
    print(f"  Python          : {report['env']['python']}")
    print(f"  pymobiledevice3 : {pmd3_ver}")
    print(f"  Apple USB 服务   : {report['env']['apple_service']}")

    if not pmd3_ok:
        print("\n[错误] 当前 Python 环境未安装 pymobiledevice3。")
        print("请先执行：pip install -r tools/stage0_probe/requirements.txt")
        return 1

    # --------------------------------------------------------
    # 1. 扫描 USB 设备
    # --------------------------------------------------------
    print("\n[1/6] 正在扫描已连接的 iOS 设备...")
    code, out, err, _ = pmd3_cmd("usbmux", "list", timeout=15)
    devices = extract_json(out) if code == 0 else None
    if not isinstance(devices, list) or len(devices) == 0:
        report["usbmux_error"] = err or out or "usbmux list 返回空列表"
        md_path = OUTPUT_DIR / "probe_report.md"
        json_path = OUTPUT_DIR / "probe_report.json"
        md_path.write_text(build_markdown_report(report), encoding="utf-8")
        json_path.write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8")
        print("  [未检测到设备] 请插好数据线、解锁手机并点「信任此电脑」。")
        print(f"  已写入报告: {md_path}")
        return 2

    selected = None
    if args.udid:
        for d in devices:
            if d.get("UniqueDeviceID") == args.udid or d.get("Identifier") == args.udid:
                selected = d
                break
        if not selected:
            print(f"  [错误] 未找到指定 UDID: {args.udid}")
            return 2
    else:
        # 优先选择 USB 连接的设备
        usb_devs = [d for d in devices if str(d.get("ConnectionType", "")).upper() == "USB"]
        selected = usb_devs[0] if usb_devs else devices[0]

    udid = selected.get("UniqueDeviceID") or selected.get("Identifier") or ""
    selected["UniqueDeviceID"] = udid

    # 补充 lockdown info
    c_info, o_info, _, _ = pmd3_cmd("lockdown", "info", *build_udid_flag(udid), timeout=15)
    info_json = extract_json(o_info) if c_info == 0 else None
    if isinstance(info_json, dict):
        for k in ("DeviceName", "ProductType", "ProductVersion", "BuildVersion"):
            if info_json.get(k):
                selected[k] = info_json[k]

    version_str = str(selected.get("ProductVersion", ""))
    major = parse_major_version(version_str)
    report["device"] = selected

    print(f"  设备名称 : {selected.get('DeviceName', '-')}")
    print(f"  设备型号 : {selected.get('ProductType', '-')}")
    print(f"  系统版本 : iOS {version_str} (Build {selected.get('BuildVersion', '-')})")
    print(f"  UDID     : {udid}")

    # --------------------------------------------------------
    # 2. 检查开发者模式
    # --------------------------------------------------------
    print("\n[2/6] 正在检查「开发者模式」...")
    dev_step: Dict[str, Any] = {"ok": False, "summary": "", "raw_preview": ""}
    if major > 0 and major < 16:
        dev_step = {"ok": True, "summary": "iOS 15 无需开启开发者模式", "raw_preview": ""}
    else:
        if args.reveal_dev_mode:
            pmd3_cmd("amfi", "reveal-developer-mode", *build_udid_flag(udid), timeout=15)
        c_dm, o_dm, e_dm, cost = pmd3_cmd("amfi", "developer-mode-status", *build_udid_flag(udid), timeout=15)
        text = (o_dm or e_dm).strip()
        enabled = c_dm == 0 and ("true" in text.lower() or "enabled" in text.lower())
        dev_step = {
            "ok": enabled,
            "cost_ms": cost,
            "summary": "已开启" if enabled else f"未开启或未知 ({text[:120]})",
            "raw_preview": text,
        }
        if not enabled:
            report["recommendations"].append(
                "请先在手机「设置 → 隐私与安全性 → 开发者模式」开启开发者模式并重启（若看不到入口，可加 `--reveal-dev-mode` 运行本脚本）。"
            )
    report["steps"]["developer_mode"] = dev_step
    print(f"  状态: {dev_step['summary']}")

    # --------------------------------------------------------
    # 3. 检查 / 挂载 DDI 开发者镜像
    # --------------------------------------------------------
    print("\n[3/6] 正在检查开发者磁盘镜像 (DDI)...")
    c_m, o_m, e_m, cost_m = pmd3_cmd("mounter", "list", *build_udid_flag(udid), timeout=20)
    m_json = extract_json(o_m) if c_m == 0 else None
    mounted = bool(m_json) if isinstance(m_json, (list, dict)) else (c_m == 0 and len(o_m) > 5 and o_m != "[]")
    if not mounted and args.mount:
        print("  未检测到已挂载镜像，正在尝试自动下载并挂载 (--mount，可能需要联网耗时 20~60s)...")
        cm2, om2, em2, cost_m2 = pmd3_cmd("mounter", "auto-mount", *build_udid_flag(udid), timeout=120)
        mounted = cm2 == 0 or "already mounted" in (om2 + em2).lower()
        o_m = f"{om2}\n{em2}".strip()
        cost_m += cost_m2
    ddi_step = {
        "ok": mounted,
        "cost_ms": cost_m,
        "summary": "已挂载" if mounted else "未挂载（可加 --mount 参数自动挂载）",
        "raw_preview": (o_m or e_m)[:1200],
    }
    report["steps"]["ddi"] = ddi_step
    print(f"  状态: {ddi_step['summary']}")
    if not mounted:
        report["recommendations"].append("请使用 `--mount` 参数重新运行探路脚本，自动挂载当前系统对应的 DDI 开发者镜像。")

    # --------------------------------------------------------
    # 4. 扫描 RSD / RemoteXPC 服务列表
    # --------------------------------------------------------
    print("\n[4/6] 正在扫描设备开发者服务列表...")
    svc_names: List[str] = []
    svc_raw = ""
    transport_flags = build_dev_transport_flags(udid, major, args.use_tunneld)
    if major >= 17:
        for candidate in (
            ["remote", "rsd-info", *transport_flags],
            ["remote", "browse"],
        ):
            cs, os_, es_, _ = pmd3_cmd(*candidate, timeout=30)
            combined = (os_ or es_).strip()
            if cs == 0 and combined:
                svc_raw = combined
                found = re.findall(r"com\.apple\.[A-Za-z0-9._-]+", combined)
                if found:
                    svc_names = sorted(set(found))
                    break
            elif not svc_raw:
                svc_raw = combined
    else:
        svc_raw = "iOS 15/16 走传统 lockdownd 服务通道（无需 RSD 隧道）"
        svc_names = [
            "com.apple.testmanagerd.lockdown.secure",
            "com.apple.instruments.remoteserver.DVTSecureSocketProxy",
            "com.apple.accessibility.axAuditDaemon.remoteserver",
        ]

    matched: Dict[str, List[str]] = {}
    for label, pat in KEY_SERVICE_PATTERNS.items():
        rx = re.compile(pat, re.IGNORECASE)
        matched[label] = [s for s in svc_names if rx.search(s)]

    report["steps"]["services"] = {
        "ok": len(svc_names) > 0,
        "count": len(svc_names),
        "all_services": svc_names,
        "matched": matched,
        "raw_preview": svc_raw[:1500],
    }
    print(f"  共发现 com.apple.* 服务: {len(svc_names)} 个")
    for label, items in matched.items():
        mark = "OK  " if items else "MISS"
        print(f"    [{mark}] {label}: {', '.join(items[:2]) if items else '-'}")

    # --------------------------------------------------------
    # 5. 实测免 WDA DVT 截屏
    # --------------------------------------------------------
    print("\n[5/6] 正在实测免 WDA DVT 截屏...")
    shot_file = OUTPUT_DIR / "test_screenshot.png"
    if shot_file.exists():
        shot_file.unlink()
    shot_args = ["developer", "dvt", "screenshot", *transport_flags, str(shot_file)]
    c_sh, o_sh, e_sh, cost_sh = pmd3_cmd(*shot_args, timeout=35)
    shot_ok = c_sh == 0 and shot_file.exists() and shot_file.stat().st_size > 0
    res_tuple = get_image_size(shot_file) if shot_ok else None
    shot_step = {
        "ok": shot_ok,
        "cost_ms": cost_sh,
        "file": str(shot_file) if shot_ok else "",
        "size_kb": round(shot_file.stat().st_size / 1024, 1) if shot_ok else 0,
        "resolution": f"{res_tuple[0]}x{res_tuple[1]}" if res_tuple else "-",
        "summary": f"截屏成功 ({res_tuple[0]}x{res_tuple[1]} px)" if (shot_ok and res_tuple) else ("截屏成功" if shot_ok else f"失败: {(e_sh or o_sh)[:160]}"),
        "raw_preview": (e_sh or o_sh)[:1000],
    }
    report["steps"]["screenshot"] = shot_step
    print(f"  结果: {shot_step['summary']} ({cost_sh} ms)")

    # --------------------------------------------------------
    # 6. 实测 axAuditDaemon 原生节点服务 + 可选 HID 点击
    # --------------------------------------------------------
    print("\n[6/6] 正在探测 axAuditDaemon 原生节点服务...")
    ax_step = probe_accessibility_api(udid, major, args.use_tunneld, args.dump_nodes)
    report["steps"]["accessibility"] = ax_step
    print(f"  结果: {ax_step['summary']} ({ax_step.get('cost_ms', 0)} ms)")

    if args.test_tap:
        print(f"\n[附加测试] 正在实测免 WDA CoreDevice HID 点击 ({args.x}, {args.y})...")
        tap_args = ["developer", "core-device", "hid", "tap", *transport_flags, "--", str(args.x), str(args.y)]
        ct, ot, et, cost_t = pmd3_cmd(*tap_args, timeout=30)
        tap_step = {
            "skipped": False,
            "ok": ct == 0,
            "cost_ms": cost_t,
            "summary": f"点击成功 ({args.x}, {args.y})" if ct == 0 else f"失败: {(et or ot)[:160]}",
            "raw_preview": (ot or et)[:1000],
        }
        print(f"  结果: {tap_step['summary']} ({cost_t} ms)")
    else:
        tap_step = {"skipped": True, "ok": False, "summary": "默认跳过"}
    report["steps"]["hid_tap"] = tap_step

    # --------------------------------------------------------
    # 生成建议与报告文件
    # --------------------------------------------------------
    if major >= 27:
        report["recommendations"].append(
            "当前为 iOS 27+：Stage 3 可直接集成 6 位 PIN 码 `RemotePairing` 本机免电脑自配对。"
        )
    if shot_ok:
        report["recommendations"].append(
            "DVT 免 WDA 通道已通！下一步用 `tools/check_cert.ps1` 核验 P12 证书后，立即编译安装 Stage 1 单包 IPA 实测 `Self-Runner`。"
        )
    else:
        report["recommendations"].append(
            "若提示需要 `tunneld` 或权限不足，请尝试以管理员身份打开 PowerShell 单独运行 `pymobiledevice3 remote tunneld` 后重试本脚本。"
        )

    md_path = OUTPUT_DIR / "probe_report.md"
    json_path = OUTPUT_DIR / "probe_report.json"
    md_path.write_text(build_markdown_report(report), encoding="utf-8")
    json_path.write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8")

    print("\n" + "=" * 60)
    print(f"  探测完成！中文报告已保存到:\n  {md_path}")
    print("=" * 60)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
