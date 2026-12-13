#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
iAutoJS 通用命令行工具 (CLI)
供开发者、VS Code 任务以及任何命令行 AI Agent (Codex / Claude Code / DeepSeek / Aider) 直接控制真机与调试脚本。
"""

import argparse
import json
import subprocess
import sys
import time
from pathlib import Path

from iauto_client import IAutoClient, PROJECT_ROOT, load_connection_config, save_connection_config


def cmd_connect(args: argparse.Namespace) -> int:
    cfg = load_connection_config()
    target = args.target.strip()
    if target.lower() in ("usb", "auto"):
        cfg["mode"] = target.lower()
        save_connection_config(cfg)
        print(f"已切换连接模式为: {cfg['mode']}")
    else:
        if ":" in target:
            host, port_s = target.rsplit(":", 1)
            cfg["wifiHost"] = host
            cfg["port"] = int(port_s)
        else:
            cfg["wifiHost"] = target
        cfg["mode"] = "wifi"
        save_connection_config(cfg)
        print(f"已绑定无线调试目标: http://{cfg['wifiHost']}:{cfg['port']}")

    with IAutoClient() as client:
        st = client.get_status()
        print(f"✓ 连通成功 [{st['_channel']}] -> iOS {st.get('systemVersion')} | 驱动激活={st.get('driverActive')}")
    return 0


def cmd_status(args: argparse.Namespace) -> int:
    with IAutoClient(host_override=args.host) as client:
        st = client.get_status()
        print(json.dumps(st, ensure_ascii=False, indent=2))
    return 0


def cmd_activate(_args: argparse.Namespace) -> int:
    activator = PROJECT_ROOT / "tools" / "oneclick_activator.py"
    return subprocess.call([sys.executable, str(activator)])


def cmd_inspect(args: argparse.Namespace) -> int:
    with IAutoClient(host_override=args.host) as client:
        snap = client.capture_inspection(include_ocr=args.ocr, save_files=True)
        if args.json:
            print(json.dumps(snap, ensure_ascii=False, indent=2))
            return 0

        dev = snap["device"]
        print(
            f"=== 真机界面快照 | iOS {dev['ios']} | {dev['widthPt']}x{dev['heightPt']}pt | "
            f"前台={dev['foregroundApp']} | 驱动激活={dev['driverActive']} | 耗时={snap['costMs']}ms ==="
        )
        if snap["screenshotPath"]:
            print(f"截图已保存: {snap['screenshotPath']}")
        print(f"\n--- 可见关键原生节点 ({len(snap['compactNodes'])} / 总计 {snap['totalNodes']}) ---")
        for line in snap["compactNodes"]:
            print(" ", line)
        if args.ocr:
            print(f"\n--- Apple Vision OCR 文字 ({len(snap['ocrItems'])}) ---")
            for item in snap["ocrItems"]:
                print(f'  "{item["text"]}" @ center=({item["center"][0]}, {item["center"][1]})')
    return 0


def cmd_eval(args: argparse.Namespace) -> int:
    with IAutoClient(host_override=args.host) as client:
        res = client.eval_expression(args.expression)
        print(json.dumps(res, ensure_ascii=False))
        return 0 if res.get("ok") else 1


def cmd_run(args: argparse.Namespace) -> int:
    script_path = Path(args.file).resolve()
    if not script_path.exists():
        print(f"未找到脚本文件: {script_path}", file=sys.stderr)
        return 1
    code = script_path.read_text(encoding="utf-8")

    with IAutoClient(host_override=args.host) as client:
        synced = client.sync_local_dependencies(script_path)
        if synced:
            print(f"已自动同步 {len(synced)} 个本地 require 模块: {', '.join(synced)}")

        seen_ids = set()
        if not args.clear_logs:
            for entry in client.get_logs(limit=200):
                seen_ids.add(entry.get("id"))

        res = client.run_script(code=code, name=script_path.name, clear_logs_first=args.clear_logs)
        if not res.get("ok"):
            print("启动失败：手机端已有脚本正在运行，请先执行 `iauto stop`。", file=sys.stderr)
            return 1
        print(f"▶ 已推送运行: {script_path.name} ({client.channel})")

        if args.wait <= 0:
            return 0

        deadline = time.time() + args.wait
        while time.time() < deadline:
            time.sleep(0.5)
            logs = client.get_logs(limit=150)
            for item in logs:
                eid = item.get("id")
                if eid not in seen_ids:
                    seen_ids.add(eid)
                    print(f"[{item.get('timestamp')}] [{item.get('level')}] {item.get('message')}")
            st = client.get_status()
            if not st.get("jsRunning"):
                # 再读一次尾部日志确保不丢最后一行
                for item in client.get_logs(limit=50):
                    eid = item.get("id")
                    if eid not in seen_ids:
                        seen_ids.add(eid)
                        print(f"[{item.get('timestamp')}] [{item.get('level')}] {item.get('message')}")
                break
    return 0


def cmd_stop(args: argparse.Namespace) -> int:
    with IAutoClient(host_override=args.host) as client:
        client.stop_script()
        print("■ 已向手机发送停止信号。")
    return 0


def cmd_logs(args: argparse.Namespace) -> int:
    with IAutoClient(host_override=args.host) as client:
        if args.clear:
            client.request_json("POST", "/api/logs/clear")
            print("日志已清空。")
            return 0
        for item in client.get_logs(limit=args.limit):
            print(f"[{item.get('timestamp')}] [{item.get('level')}] {item.get('message')}")
    return 0


def cmd_deploy(args: argparse.Namespace) -> int:
    script_path = Path(args.file).resolve()
    if not script_path.exists():
        print(f"未找到脚本文件: {script_path}", file=sys.stderr)
        return 1
    code = script_path.read_text(encoding="utf-8")
    name = args.name or script_path.name
    with IAutoClient(host_override=args.host) as client:
        synced = client.sync_local_dependencies(script_path)
        res = client.deploy_script(name=name, code=code)
        print(f"✓ 已部署至手机本地脱机脚本库: {name} (附加模块: {len(synced)}) -> ok={res.get('ok')}")
    return 0


def cmd_data(args: argparse.Namespace) -> int:
    with IAutoClient(host_override=args.host) as client:
        if args.sub == "list":
            q = args.remote or ""
            res = client.request_json("GET", f"/api/fs/list?dir={q}")
            for f in res.get("files", []):
                print(f)
        elif args.sub == "push":
            local_p = Path(args.local).resolve()
            remote_p = args.remote or local_p.name
            res = client.push_data_file(remote_p, local_p.read_text(encoding="utf-8"))
            print(f"✓ 已上传 {local_p.name} -> 手机 data/{remote_p} ({res.get('bytes', 0)} bytes)")
        elif args.sub == "pull":
            content = client.pull_data_file(args.remote)
            if args.local:
                out_p = Path(args.local).resolve()
                out_p.write_text(content, encoding="utf-8")
                print(f"✓ 已下载手机 data/{args.remote} -> {out_p}")
            else:
                print(content)
    return 0


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(prog="iauto", description="iAutoJS 真机控制、节点探查与脚本热推 CLI 工具")
    p.add_argument("--host", default="", help="可选：临时指定手机 Wi-Fi IP 或 'usb'")
    sub = p.add_subparsers(dest="cmd", required=True)

    sp_conn = sub.add_parser("connect", help="绑定无线 Wi-Fi IP (如 192.168.9.107) 或切回 usb/auto 模式")
    sp_conn.add_argument("target", help="手机 IP[:端口] 或 usb / auto")
    sp_conn.set_defaults(func=cmd_connect)

    sp_st = sub.add_parser("status", help="查看真机状态与驱动激活信息")
    sp_st.set_defaults(func=cmd_status)

    sp_act = sub.add_parser("activate", help="USB 一键挂载 DDI 并激活手机脱机驱动")
    sp_act.set_defaults(func=cmd_activate)

    sp_ins = sub.add_parser("inspect", help="抓取当前真机截图、精简原生节点树与可选 OCR")
    sp_ins.add_argument("--ocr", action="store_true", help="同时执行 Apple Vision OCR")
    sp_ins.add_argument("--json", action="store_true", help="输出原始 JSON")
    sp_ins.set_defaults(func=cmd_inspect)

    sp_ev = sub.add_parser("eval", help="在真机上单步执行一行极简 JS 表达式并返回结果")
    sp_ev.add_argument("expression", help="例如: \"click('Follow')\" 或 \"checkIP()\"")
    sp_ev.set_defaults(func=cmd_eval)

    sp_run = sub.add_parser("run", help="推送本地 .js 脚本到真机运行并流式输出日志")
    sp_run.add_argument("file", help="本地 JS 脚本路径")
    sp_run.add_argument("--wait", type=int, default=15, help="等待并流式输出日志的最长秒数 (0=立即返回)")
    sp_run.add_argument("--clear-logs", action="store_true", help="运行前清空旧日志")
    sp_run.set_defaults(func=cmd_run)

    sp_stop = sub.add_parser("stop", help="紧急停止真机当前运行的脚本")
    sp_stop.set_defaults(func=cmd_stop)

    sp_logs = sub.add_parser("logs", help="读取或清空真机运行日志")
    sp_logs.add_argument("--limit", type=int, default=100, help="条数上限")
    sp_logs.add_argument("--clear", action="store_true", help="清空日志")
    sp_logs.set_defaults(func=cmd_logs)

    sp_dep = sub.add_parser("deploy", help="将本地脚本持久化保存至手机端本地脱机脚本库")
    sp_dep.add_argument("file", help="本地 JS 脚本路径")
    sp_dep.add_argument("--name", default="", help="可选：保存在手机上的脚本名")
    sp_dep.set_defaults(func=cmd_deploy)

    sp_data = sub.add_parser("data", help="读写手机沙盒 Documents/data/ 下的账号队列或采集报表")
    sp_data.add_argument("sub", choices=["list", "push", "pull"])
    sp_data.add_argument("remote", nargs="?", default="", help="手机 data/ 相对路径 (push 时为本地路径)")
    sp_data.add_argument("local", nargs="?", default="", help="本地目标或远端名称")
    sp_data.set_defaults(func=cmd_data)

    return p


def main() -> int:
    parser = build_parser()
    args = parser.parse_args()
    # 修正 data push <local> [remote] 参数顺序人性化体验
    if args.cmd == "data" and args.sub == "push":
        local_arg = args.remote
        remote_arg = args.local
        args.local = local_arg
        args.remote = remote_arg
    try:
        return args.func(args)
    except KeyboardInterrupt:
        return 130
    except Exception as exc:
        print(f"[iauto 错误] {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
