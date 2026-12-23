#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
iAutoJS v1.0.1 通用命令行工具 (CLI)
供开发者、VS Code 任务以及任何命令行 AI Agent (Codex / Claude Code / DeepSeek / Aider) 直接控制真机、找图测试、多文件工程热推与加密打包。
"""

import argparse
import base64
import json
import subprocess
import sys
import time
import urllib.parse
from pathlib import Path

from iauto_client import (
    BINARY_EXTENSIONS,
    IAutoClient,
    PROJECT_ROOT,
    dedicated_usb_port_for_udid,
    discover_lan_devices,
    discover_usb_devices,
    load_connection_config,
    save_connection_config,
)
from iauto_project import (
    build_debug_payload,
    build_install_payload_from_dir,
    check_project_folder,
    init_project_folder,
    pack_project_folder,
)


def cmd_connect(args: argparse.Namespace) -> int:
    cfg = load_connection_config()
    prev_cfg = dict(cfg)
    target = args.target.strip()
    explicit_tok = getattr(args, "token", "").strip()
    explicit_label = getattr(args, "label", "").strip()
    if explicit_tok:
        cfg["apiToken"] = explicit_tok

    low = target.lower()
    if low == "auto":
        cfg["mode"] = "auto"
        cfg["usbUdid"] = ""
        cfg["deviceLabel"] = ""
        host_hint = ""
        mode_desc = "auto (优先 USB，拔线自动回退局域网 Wi-Fi)"
    elif low == "usb" or low.startswith("usb:"):
        picked_udid = target.split(":", 1)[1].strip() if ":" in target else ""
        cfg["mode"] = "usb"
        cfg["usbUdid"] = picked_udid
        cfg["usbLocalPort"] = dedicated_usb_port_for_udid(picked_udid) if picked_udid else 18900
        if explicit_label:
            cfg["deviceLabel"] = explicit_label
        host_hint = ""
        mode_desc = f"USB 调试手机: {picked_udid or '自动首台 USB 设备'} (端口 {cfg['usbLocalPort']})"
    else:
        normalized_url = target if (target.startswith("http://") or target.startswith("https://")) else f"http://{target}"
        parsed = urllib.parse.urlparse(normalized_url)
        if parsed.hostname:
            cfg["wifiHost"] = f"[{parsed.hostname}]" if ":" in parsed.hostname else parsed.hostname
        if parsed.port:
            cfg["port"] = int(parsed.port)
        qs = urllib.parse.parse_qs(parsed.query)
        if qs.get("token"):
            cfg["apiToken"] = str(qs["token"][0]).strip()
        cfg["mode"] = "wifi"
        cfg["usbUdid"] = ""
        if explicit_label:
            cfg["deviceLabel"] = explicit_label
        host_hint = f"http://{cfg['wifiHost']}:{cfg['port']}"
        mode_desc = f"局域网无线手机: {host_hint}"

    # 先验证连通再正式落盘，防止输错地址把原有可用配置写脏
    save_connection_config(cfg)
    try:
        with IAutoClient() as client:
            st = client.get_status()
            real_label = f"{st.get('modelName') or st.get('machine')} (iOS {st.get('systemVersion')})"
            cfg["deviceLabel"] = real_label
            save_connection_config(cfg)
            print(f"已绑定 {mode_desc}")
            print(
                f"✓ 连通成功 [{st['_channel']}] -> iAutoJS v{st.get('appVersion', '1.0.1')} | "
                f"{real_label} | 驱动激活={st.get('driverActive')}"
            )
    except Exception:
        save_connection_config(prev_cfg)
        raise
    return 0


def cmd_discover(args: argparse.Namespace) -> int:
    scan_usb = args.usb or args.all or (not args.usb and not args.lan)
    scan_lan = args.lan or args.all or (not args.usb and not args.lan)

    usb_list = discover_usb_devices(remote_port=args.port) if scan_usb else []
    lan_list = discover_lan_devices(port=args.port) if scan_lan else []

    if args.json:
        print(json.dumps({"ok": True, "usb": usb_list, "wifi": lan_list}, ensure_ascii=False))
        return 0

    if scan_usb:
        print(f"=== 🔌 USB 连接的手机 ({len(usb_list)} 台) ===")
        if not usb_list:
            print("  (未检测到插在电脑 USB 上的 iPhone)")
        for i, d in enumerate(usb_list, 1):
            st_txt = "🟢 驱动已激活" if d["driverActive"] else ("🟡 App已开(未激活)" if d["appRunning"] else "⚪ 请在手机打开 iAutoJS")
            print(f"  [{i}] {d['name']} | iOS {d['iosVersion']} | UDID={d['udid']} | {st_txt}")
            print(f"      一键连接命令: .\\iauto.cmd connect {d['target']}")
    if scan_lan:
        print(f"\n=== 🔍 局域网 Wi-Fi 发现的手机 ({len(lan_list)} 台) ===")
        if not lan_list:
            print("  (同局域网网段内暂未扫到打开 iAutoJS 的手机)")
        for i, d in enumerate(lan_list, 1):
            st_txt = "🟢 驱动已激活" if d["driverActive"] else "🟡 待激活"
            print(f"  [{i}] {d['name']} | iOS {d['iosVersion']} | IP={d['ip']}:{d['port']} | {st_txt}")
            print(f"      一键连接命令: .\\iauto.cmd connect {d['target']}")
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
    region_vals = None
    if getattr(args, "region", ""):
        parts = [float(x.strip()) for x in args.region.replace("[", "").replace("]", "").split(",") if x.strip()]
        if len(parts) < 4:
            print("--region 格式应为 x,y,w,h（支持 0~1 屏幕比例或逻辑 pt）", file=sys.stderr)
            return 1
        region_vals = parts[:4]

    points_vals = None
    if getattr(args, "points", ""):
        pts = []
        for seg in args.points.split(";"):
            seg = seg.strip()
            if not seg:
                continue
            xy = [float(v.strip()) for v in seg.split(",") if v.strip()]
            if len(xy) >= 2:
                pts.append([xy[0], xy[1]])
        if not pts:
            print("--points 格式应为 x1,y1;x2,y2（支持 0~1 屏幕比例或逻辑 pt）", file=sys.stderr)
            return 1
        points_vals = pts

    with IAutoClient(host_override=args.host) as client:
        snap = client.capture_inspection(
            include_ocr=args.ocr,
            save_files=True,
            region=region_vals,
            points=points_vals,
            screen_only=getattr(args, "screen_only", False),
        )
        if args.json:
            print(json.dumps(snap, ensure_ascii=False, indent=2))
            return 0

        dev = snap["device"]
        hp = dev.get("health") or {}
        mem_tag = f" | 内存={hp.get('footprintMB')}MB" if hp.get("footprintMB") else ""
        print(
            f"=== 真机界面快照 | {dev.get('machine') or dev.get('model')} iOS {dev['ios']} | "
            f"{dev['widthPt']}x{dev['heightPt']}pt | 前台={dev['foregroundApp']} | "
            f"驱动激活={dev['driverActive']}{mem_tag} | 耗时={snap['costMs']}ms ==="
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
    code = script_path.read_text(encoding="utf-8-sig")

    with IAutoClient(host_override=args.host) as client:
        synced = client.sync_local_dependencies(script_path)
        if synced:
            print(f"已自动同步 {len(synced)} 个本地依赖 (模块/小图模板): {', '.join(synced)}")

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
        has_err = _stream_logs_until_done(client, seen_ids, args.wait)
        return 1 if has_err else 0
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
    code = script_path.read_text(encoding="utf-8-sig")
    name = args.name or script_path.name
    with IAutoClient(host_override=args.host) as client:
        synced = client.sync_local_dependencies(script_path)
        res = client.deploy_script(name=name, code=code)
        print(f"✓ 已部署至手机本地脱机脚本库: {name} (同步依赖: {len(synced)}) -> ok={res.get('ok')}")
    return 0


def cmd_data(args: argparse.Namespace) -> int:
    with IAutoClient(host_override=args.host) as client:
        if args.sub == "list":
            q = urllib.parse.quote(args.remote or "")
            res = client.request_json("GET", f"/api/fs/list?dir={q}")
            for f in res.get("files", []):
                print(f)
        elif args.sub == "push":
            local_p = Path(args.local).resolve()
            if not local_p.is_file():
                print(f"本地文件不存在: {local_p}", file=sys.stderr)
                return 1
            remote_p = args.remote or local_p.name
            if local_p.suffix.lower() in BINARY_EXTENSIONS:
                raw = local_p.read_bytes()
                client.push_binary_file(remote_p, raw)
                print(f"✓ 已上传二进制文件 {local_p.name} -> 手机 data/{remote_p} ({len(raw)} bytes)")
            else:
                res = client.push_data_file(remote_p, local_p.read_text(encoding="utf-8-sig"))
                print(f"✓ 已上传文本文件 {local_p.name} -> 手机 data/{remote_p} ({res.get('bytes', 0)} bytes)")
        elif args.sub == "pull":
            ext = Path(args.remote).suffix.lower()
            if ext in BINARY_EXTENSIONS:
                raw = client.pull_binary_file(args.remote)
                out_p = Path(args.local or Path(args.remote).name).resolve()
                out_p.write_bytes(raw)
                print(f"✓ 已下载二进制文件 data/{args.remote} -> {out_p} ({len(raw)} bytes)")
            else:
                content = client.pull_data_file(args.remote)
                if args.local:
                    out_p = Path(args.local).resolve()
                    out_p.write_text(content, encoding="utf-8")
                    print(f"✓ 已下载手机 data/{args.remote} -> {out_p}")
                else:
                    print(content)
    return 0


def cmd_template(args: argparse.Namespace) -> int:
    with IAutoClient(host_override=args.host) as client:
        if args.sub == "crop":
            res = client.crop_template_on_device(args.name, [args.x, args.y, args.w, args.h])
            print(json.dumps(res, ensure_ascii=False, indent=2))
            return 0 if res.get("ok") else 1
        if args.sub == "test":
            local_cand = Path(args.name)
            tpl_name = args.name
            if local_cand.is_file():
                tpl_name = f"templates/{local_cand.name}"
                client.push_binary_file(tpl_name, local_cand.read_bytes())
            res = client.find_image_on_device(tpl_name, threshold=args.threshold)
            print(json.dumps(res, ensure_ascii=False, indent=2))
            return 0 if res.get("count", 0) > 0 else 1
        if args.sub == "pull":
            target_folder = Path(args.folder).resolve()
            res = client.pull_templates_to_project(target_folder)
            dl = res["downloaded"]
            sk = res["skipped"]
            print(f"✓ 已从手机 templates/ 同步找图小图到: {res['imagesDir']}")
            print(f"  新增/更新: {len(dl)} 张" + (f" ({', '.join(dl)})" if dl else "") + f" | 已是最新跳过: {len(sk)} 张")
            return 0
    return 0


def _stream_logs_until_done(client: IAutoClient, seen_ids: set, wait_sec: int) -> bool:
    if wait_sec <= 0:
        return False
    has_err = False
    deadline = time.time() + wait_sec
    while time.time() < deadline:
        time.sleep(0.5)
        try:
            logs = client.get_logs(limit=150)
            for item in logs:
                eid = item.get("id")
                if eid not in seen_ids:
                    seen_ids.add(eid)
                    lv = str(item.get("level") or "")
                    if lv.upper() == "ERROR":
                        has_err = True
                    print(f"[{item.get('timestamp')}] [{lv}] {item.get('message')}")
            st = client.get_status()
            if not st.get("jsRunning"):
                for item in client.get_logs(limit=50):
                    eid = item.get("id")
                    if eid not in seen_ids:
                        seen_ids.add(eid)
                        lv = str(item.get("level") or "")
                        if lv.upper() == "ERROR":
                            has_err = True
                        print(f"[{item.get('timestamp')}] [{lv}] {item.get('message')}")
                break
        except Exception:
            continue
    return has_err


def cmd_project(args: argparse.Namespace) -> int:
    folder = Path(args.folder).resolve()
    if args.sub == "check":
        res = check_project_folder(folder)
        if args.json:
            print(json.dumps(res, ensure_ascii=False, indent=2))
            return 0 if res["ok"] else 1
        print(
            f"=== 🩺 iAutoJS 工程静态体检: #{res['code']} {res['name']} "
            f"(模块 {res['moduleCount']} / 图片 {res['imageCount']} / UI参数 {res['uiKeyCount']}) ==="
        )
        for e in res["errors"]:
            print(f"  ❌ {e}")
        for w in res["warnings"]:
            print(f"  ⚠️ {w}")
        if not res["errors"] and not res["warnings"]:
            print("  ✅ 全部检查通过，无语法错误、无缺失图片、无参数错配！")
        return 0 if res["ok"] else 1
    if args.sub == "init":
        info = init_project_folder(folder, code=args.code, name=args.name or None)
        proj = info["project"]
        created = info["createdFiles"]
        print(f"✓ 已载入/初始化脚本工程: {info['folder']}")
        print(f"  编号: #{proj.get('code')} | 名称: {proj.get('name')} | 入口: {proj.get('main')}")
        if created:
            print(f"  新建脚手架文件 ({len(created)}): {', '.join(created)}")
        else:
            print("  检测到已有工程结构，未覆盖任何现有文件。")
        return 0

    if args.sub == "pack":
        chk = check_project_folder(folder)
        if not chk.get("ok"):
            print("✗ 打包前静态体检未通过，已拦截打包：", file=sys.stderr)
            for err in chk.get("errors") or []:
                print(f"  - {err}", file=sys.stderr)
            return 1
        for warn in chk.get("warnings") or []:
            print(f"  ⚠ {warn}")
        out_root = Path(args.out).resolve() if args.out else None
        res = pack_project_folder(folder, out_root=out_root, sync_to_local_server=not args.no_server_sync)
        print(
            f"✓ 脚本包打包成功！编号=#{res['code']}《{res['name']}》v{res['version']}\n"
            f"  合并加密 JS 模块: {res['moduleCount']} 个 | 找图小图: {res['imageCount']} 张 | bundle.iaenc: {res['bundleBytes']} bytes\n"
            f"  服务器发布文件夹: {res['outputDir']}"
        )
        if res["serverCopyDir"]:
            print(f"  已同步至本机测试服务器目录: {res['serverCopyDir']} (手机输入编号 {res['code']} 即可下载)")
        return 0

    if args.sub == "run":
        if not (folder / "project.json").is_file():
            init_project_folder(folder)
        with IAutoClient(host_override=args.host) as client:
            seen_ids = set()
            if not args.clear_logs:
                for entry in client.get_logs(limit=200):
                    seen_ids.add(entry.get("id"))
            res, payload = client.run_debug_project_smart(folder, clear_logs_first=args.clear_logs)
            if not res.get("ok"):
                print(f"启动工程失败: {res.get('error', '未知错误')}", file=sys.stderr)
                return 1
            proj = payload["project"]
            total_imgs = len(payload.get("expectedImages") or payload.get("imagesBase64") or [])
            sent_imgs = len(payload.get("imagesBase64") or {})
            img_desc = f"{total_imgs} (增量传输 {sent_imgs})" if payload.get("incrementalImages") else str(sent_imgs)
            print(
                f"▶ 已发送整个工程至手机运行 ({client.channel}): #{proj['code']}《{proj.get('name')}》 "
                f"[模块={len(payload['modules'])}, 图片={img_desc}]"
            )
            has_err = _stream_logs_until_done(client, seen_ids, args.wait)
        return 1 if has_err else 0

    if args.sub == "install":
        payload = build_install_payload_from_dir(folder)
        with IAutoClient(host_override=args.host) as client:
            res = client.install_package_payload(payload)
            if not res.get("ok"):
                print(f"安装脚本包失败: {res.get('error')}", file=sys.stderr)
                return 1
            print(
                f"✓ 已将加密脚本包 #{payload['code']}《{payload['manifest'].get('name')}》安装到手机！"
                "（手机端仅可配置 UI 参数与启动，无法查看或编辑代码）"
            )
        return 0

    return 0


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(prog="iauto", description="iAutoJS v1.0.1 真机控制、节点探查、高速找图、多文件工程热推与加密打包 CLI 工具")
    p.add_argument("--host", default="", help="可选：临时指定手机 Wi-Fi IP 或 'usb'")
    sub = p.add_subparsers(dest="cmd", required=True)

    sp_conn = sub.add_parser("connect", help="绑定局域网 Wi-Fi 手机 IP 或指定 USB 手机 UDID / auto 模式")
    sp_conn.add_argument("target", help="手机 IP[:端口] / usb:<UDID> / usb / auto")
    sp_conn.add_argument("--token", default="", help="可选：局域网访问口令")
    sp_conn.add_argument("--label", default="", help="可选：设备显示名称")
    sp_conn.set_defaults(func=cmd_connect)

    sp_disc = sub.add_parser("discover", help="自动搜索局域网 Wi-Fi 手机与电脑 USB 手机")
    sp_disc.add_argument("--lan", action="store_true", help="仅搜索局域网 Wi-Fi 手机")
    sp_disc.add_argument("--usb", action="store_true", help="仅搜索电脑 USB 手机")
    sp_disc.add_argument("--all", action="store_true", help="同时搜索 USB 与局域网手机")
    sp_disc.add_argument("--port", type=int, default=8900, help="手机端 HTTP 端口 (默认 8900)")
    sp_disc.add_argument("--json", action="store_true", help="输出结构化 JSON")
    sp_disc.set_defaults(func=cmd_discover)

    sp_st = sub.add_parser("status", help="查看真机状态、内存健康、云控连接与驱动激活信息")
    sp_st.set_defaults(func=cmd_status)

    sp_act = sub.add_parser("activate", help="USB 一键挂载 DDI 并激活手机脱机驱动")
    sp_act.set_defaults(func=cmd_activate)

    sp_ins = sub.add_parser("inspect", help="抓取当前真机截图、局部范围/多坐标/全屏原生节点与可选 OCR")
    sp_ins.add_argument("--screen-only", action="store_true", help="仅极速抓取屏幕截图，不请求节点树")
    sp_ins.add_argument("--region", default="", help="仅极速探测指定范围节点 x,y,w,h (支持 0~1 比例或逻辑 pt)")
    sp_ins.add_argument("--points", default="", help="多坐标批量识别节点 x1,y1;x2,y2 (支持 0~1 比例或逻辑 pt)")
    sp_ins.add_argument("--ocr", action="store_true", help="同时执行 Apple Vision OCR")
    sp_ins.add_argument("--json", action="store_true", help="输出原始 JSON")
    sp_ins.set_defaults(func=cmd_inspect)

    sp_ev = sub.add_parser("eval", help="在真机上单步执行一行极简 JS 表达式并返回结果")
    sp_ev.add_argument("expression", help="例如: \"click('Follow')\" 或 \"device.health()\"")
    sp_ev.set_defaults(func=cmd_eval)

    sp_run = sub.add_parser("run", help="推送本地 .js 脚本（自动同步 require 与小图模板）到真机运行")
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

    sp_data = sub.add_parser("data", help="读写手机沙盒 Documents/data/ 下的账号队列、小图或报表")
    sp_data.add_argument("sub", choices=["list", "push", "pull"])
    sp_data.add_argument("remote", nargs="?", default="", help="手机 data/ 相对路径 (push 时为本地路径)")
    sp_data.add_argument("local", nargs="?", default="", help="本地目标或远端名称")
    sp_data.set_defaults(func=cmd_data)

    sp_tpl = sub.add_parser("template", help="从真机当前屏幕截取小图模板或实测 Accelerate 找图耗时")
    tpl_sub = sp_tpl.add_subparsers(dest="sub", required=True)
    sp_crop = tpl_sub.add_parser("crop", help="从真机当前屏幕指定 pt 矩形截取保存小图模板到 data/templates/")
    sp_crop.add_argument("name", help="模板文件名，如 like_btn.png")
    sp_crop.add_argument("x", type=float)
    sp_crop.add_argument("y", type=float)
    sp_crop.add_argument("w", type=float)
    sp_crop.add_argument("h", type=float)
    sp_test = tpl_sub.add_parser("test", help="在真机当前屏幕上测试模板匹配并返回耗时与坐标")
    sp_test.add_argument("name", help="手机 templates/ 下的模板名或本地 .png 文件路径")
    sp_test.add_argument("--threshold", type=float, default=0.82, help="相似度阈值 (0.5~0.99)")
    sp_pull_tpl = tpl_sub.add_parser("pull", help="将手机 Web Studio 新截取的 templates/*.png 一键拉取进本地工程 images/ 目录")
    sp_pull_tpl.add_argument("folder", nargs="?", default=".", help="本地脚本工程文件夹路径 (默认当前目录)")
    sp_tpl.set_defaults(func=cmd_template)

    sp_proj = sub.add_parser("project", help="v0.5.0 多文件脚本工程管理：初始化目录、局域网直发手机运行、加密打包与安装")
    proj_sub = sp_proj.add_subparsers(dest="sub", required=True)

    sp_p_check = proj_sub.add_parser("check", help="打包前静态体检：检查 JS 语法、UI 参数键名匹配、缺失小图与多线程闭包陷阱")
    sp_p_check.add_argument("folder", help="脚本工程文件夹路径")
    sp_p_check.add_argument("--json", action="store_true", help="输出 JSON 体检报告")

    sp_p_init = proj_sub.add_parser("init", help="选择文件夹载入/初始化标准脚本工程 (src/ + images/ + ui/ + project.json)")
    sp_p_init.add_argument("folder", help="脚本工程文件夹路径")
    sp_p_init.add_argument("--code", default="1001", help="脚本编号 (供手机输入编号下载，默认 1001)")
    sp_p_init.add_argument("--name", default="", help="可选：脚本项目名称")

    sp_p_run = proj_sub.add_parser("run", help="局域网/USB 直接发送整个工程文件夹到手机运行调试")
    sp_p_run.add_argument("folder", help="脚本工程文件夹路径")
    sp_p_run.add_argument("--wait", type=int, default=15, help="等待并流式输出手机日志的秒数 (0=立即返回)")
    sp_p_run.add_argument("--clear-logs", action="store_true", help="运行前清空手机旧日志")

    sp_p_pack = proj_sub.add_parser("pack", help="将工程加密打包为 build/<编号>/ 文件夹 (供放入服务器按编号下载)")
    sp_p_pack.add_argument("folder", help="脚本工程文件夹路径")
    sp_p_pack.add_argument("--out", default="", help="可选：自定义打包输出根目录")
    sp_p_pack.add_argument("--no-server-sync", action="store_true", help="不同步复制到本机 server_packages/ 目录")

    sp_p_inst = proj_sub.add_parser("install", help="将加密打包好的脚本包通过局域网/USB 安装进手机列表")
    sp_p_inst.add_argument("folder", help="脚本工程文件夹或 build/<编号>/ 文件夹路径")

    sp_proj.set_defaults(func=cmd_project)

    return p


def main() -> int:
    raw_argv = sys.argv[1:]
    if len(raw_argv) == 2 and raw_argv[0] == "--b64-args":
        raw_argv = json.loads(base64.b64decode(raw_argv[1]).decode("utf-8"))
    parser = build_parser()
    args = parser.parse_args(raw_argv)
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
