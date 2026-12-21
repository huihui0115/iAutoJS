#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
iAutoJS v0.9.9 标准 MCP Server (stdio JSON-RPC 2.0)
兼容所有主流 AI 客户端：OpenAI Codex CLI、Claude Code、VS Code Cline/Roo Code (DeepSeek)、Cursor、Continue、Antigravity。
同时自适应支持 newline-delimited JSON (MCP 2024-11-05+) 与分片安全的 Content-Length 帧头模式，并复用持久 USB/Wi-Fi 连接通道。
"""

import atexit
import json
import os
import subprocess
import sys
import time
from pathlib import Path
from typing import Any, BinaryIO, Dict, List, Optional, Tuple

from iauto_client import IAutoClient, PROJECT_ROOT, discover_lan_devices, discover_usb_devices
from iauto_project import (
    build_install_payload_from_dir,
    check_project_folder,
    init_project_folder,
    pack_project_folder,
)

SERVER_INFO = {
    "name": "iautojs-mcp",
    "version": "0.9.9",
}

_CLIENT_POOL: Dict[str, IAutoClient] = {}


def _get_persistent_client(host: str) -> IAutoClient:
    key = host or "__auto__"
    client = _CLIENT_POOL.get(key)
    if client is not None:
        try:
            client.request_json("GET", "/api/health", timeout=2)
            return client
        except Exception:
            client.close()
            _CLIENT_POOL.pop(key, None)
    fresh = IAutoClient(host_override=host)
    fresh.connect()
    _CLIENT_POOL[key] = fresh
    return fresh


@atexit.register
def _cleanup_client_pool() -> None:
    for c in list(_CLIENT_POOL.values()):
        try:
            c.close()
        except Exception:
            pass
    _CLIENT_POOL.clear()

TOOLS_SCHEMA: List[Dict[str, Any]] = [
    {
        "name": "iauto_status",
        "description": "Get connected iPhone device info, hardware model, iOS version, screen resolution (pt), memory footprint/battery health, cloud agent state, foreground app, and driver activation state.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "host": {"type": "string", "description": "Optional Wi-Fi IP override; leave empty for auto USB/Wi-Fi detection."}
            },
        },
    },
    {
        "name": "iauto_activate",
        "description": "Auto-mount DeveloperDiskImage (DDI) and activate the on-device Self-Runner native node driver over USB.",
        "inputSchema": {"type": "object", "properties": {}},
    },
    {
        "name": "iauto_inspect_ui",
        "description": "Capture real-time iPhone screenshot (saved to .iauto/latest_screen.jpg), compact visible native accessibility node tree (type, text, id, rect, center), and optional Apple Vision OCR items. ALWAYS call this before writing UI selectors.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "include_ocr": {"type": "boolean", "description": "Run Apple Vision OCR in addition to native node tree.", "default": False},
                "host": {"type": "string", "description": "Optional Wi-Fi IP override."}
            },
        },
    },
    {
        "name": "iauto_eval",
        "description": "Execute a quick one-line iAutoJS concise JavaScript expression on the iPhone in an isolated JS session and immediately return its result (e.g. `click('Profile')`, `openApp('tiktok')`, `clickImage('like.png')`, `device.health()`, `readBelow('Followers')`).",
        "inputSchema": {
            "type": "object",
            "properties": {
                "expression": {"type": "string", "description": "JavaScript expression using iAutoJS v0.9.9 Prelude API."},
                "host": {"type": "string"}
            },
            "required": ["expression"],
        },
    },
    {
        "name": "iauto_crop_template",
        "description": "Crop a logical point rectangle [x, y, width, height] directly from the live iPhone screen and save it as a PNG template under `Documents/data/templates/<name>` on the phone for millisecond `findImage` / `clickImage` matching.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "name": {"type": "string", "description": "Template filename, e.g. 'gift_icon.png'."},
                "region": {
                    "type": "array",
                    "items": {"type": "number"},
                    "minItems": 4,
                    "maxItems": 4,
                    "description": "[x, y, width, height] in logical points (pt)."
                },
                "host": {"type": "string"}
            },
            "required": ["name", "region"],
        },
    },
    {
        "name": "iauto_find_image",
        "description": "Test hardware-accelerated Accelerate template matching (`findImage`) on the live iPhone screen and return matched coordinates, similarity score, and cost in milliseconds.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "template": {"type": "string", "description": "Template filename in phone `templates/` or local `.png` path."},
                "threshold": {"type": "number", "default": 0.82},
                "region": {
                    "type": "array",
                    "items": {"type": "number"},
                    "description": "Optional search ROI [x, y, width, height] in pt."
                },
                "host": {"type": "string"}
            },
            "required": ["template"],
        },
    },
    {
        "name": "iauto_run_script",
        "description": "Push and execute a JavaScript automation script (auto-syncing local require() modules and referenced PNG templates) on the iPhone, wait for execution logs, and return collected logs.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "file_path": {"type": "string", "description": "Optional path to a local .js file (auto-syncs local modules & PNG templates)."},
                "code": {"type": "string", "description": "Inline JS script source code (used if file_path is not provided)."},
                "name": {"type": "string", "description": "Script display name.", "default": "ai_task.js"},
                "wait_seconds": {"type": "number", "description": "Seconds to wait and collect live execution logs.", "default": 8},
                "host": {"type": "string"}
            },
        },
    },
    {
        "name": "iauto_stop_script",
        "description": "Immediately stop any currently running script on the iPhone.",
        "inputSchema": {
            "type": "object",
            "properties": {"host": {"type": "string"}},
        },
    },
    {
        "name": "iauto_get_logs",
        "description": "Read recent runtime logs ([JS], [INFO], [WARN], [ERROR]) from the iPhone.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "limit": {"type": "integer", "default": 80},
                "clear": {"type": "boolean", "default": False},
                "host": {"type": "string"}
            },
        },
    },
    {
        "name": "iauto_deploy_script",
        "description": "Save a verified script (and its local module/template dependencies) permanently into the iPhone's on-device offline script library so the user can run it unplugged.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "file_path": {"type": "string", "description": "Local .js file path to deploy."},
                "code": {"type": "string", "description": "Or inline JS source code."},
                "name": {"type": "string", "description": "Target script filename on phone, e.g. 'tiktok_task.js'."},
                "host": {"type": "string"}
            },
            "required": ["name"],
        },
    },
    {
        "name": "iauto_project_init",
        "description": "Initialize or load a multi-file iAutoJS v0.9.9 project folder (`project.json`, `src/main.js`, `images/`, `ui/ui.json`, `jsconfig.json`) without overwriting existing files.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "folder": {"type": "string", "description": "Project folder path."},
                "code": {"type": "string", "description": "Server download code ID (e.g. '1001').", "default": "1001"},
                "name": {"type": "string", "description": "Optional display name."}
            },
            "required": ["folder"],
        },
    },
    {
        "name": "iauto_project_run",
        "description": "Push and run an entire multi-file project folder (`src/**/*.js` + `images/*` + `ui/ui.json`) in memory on the iPhone (auto-stopping any previous run and using incremental image hash caching), then return collected logs.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "folder": {"type": "string", "description": "Project folder path."},
                "wait_seconds": {"type": "number", "default": 10},
                "clear_logs": {"type": "boolean", "default": True},
                "host": {"type": "string"}
            },
            "required": ["folder"],
        },
    },
    {
        "name": "iauto_project_pack",
        "description": "Encrypt and pack a multi-file project folder into `build/<code_id>/` (`bundle.iaenc` + `ui.json` + `images/` + `manifest.json`) and sync to local `server_packages/<code_id>/`.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "folder": {"type": "string", "description": "Project folder path."},
                "sync_to_local_server": {"type": "boolean", "default": True}
            },
            "required": ["folder"],
        },
    },
    {
        "name": "iauto_project_install",
        "description": "Encrypt-pack and install a project folder directly into the iPhone's Package Center list (source protected & non-editable on phone).",
        "inputSchema": {
            "type": "object",
            "properties": {
                "folder": {"type": "string", "description": "Project folder or `build/<code>/` path."},
                "host": {"type": "string"}
            },
            "required": ["folder"],
        },
    },
    {
        "name": "iauto_template_pull",
        "description": "Pull newly cropped PNG templates from the iPhone's `data/templates/` into the local project's `images/` directory.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "folder": {"type": "string", "description": "Local project folder path."},
                "host": {"type": "string"}
            },
            "required": ["folder"],
        },
    },
    {
        "name": "iauto_package_list",
        "description": "List all encrypted script packages currently installed on the iPhone.",
        "inputSchema": {
            "type": "object",
            "properties": {"host": {"type": "string"}},
        },
    },
    {
        "name": "iauto_package_run",
        "description": "Run an encrypted script package already installed on the iPhone by its code ID (e.g. '1001') with optional UI config overrides.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "code": {"type": "string", "description": "Installed package code ID."},
                "ui_config": {"type": "object", "description": "Optional runtime UI config overrides."},
                "host": {"type": "string"}
            },
            "required": ["code"],
        },
    },
    {
        "name": "iauto_find_slider_gap",
        "description": "Detect slider puzzle captcha notch/gap X-Y coordinates and confidence in <10ms using native Sobel groove + shadow analysis.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "region": {
                    "type": "array",
                    "items": {"type": "number"},
                    "description": "Optional [x, y, width, height] in logical points (pt) bounding the puzzle image.",
                },
                "skip_left_ratio": {"type": "number", "description": "Ratio of left side to skip (default 0.24)."},
                "host": {"type": "string"},
            },
        },
    },
    {
        "name": "iauto_discover",
        "description": "Discover connected USB iPhones and LAN Wi-Fi iAutoJS devices.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "mode": {"type": "string", "enum": ["all", "usb", "lan"], "description": "Discovery scope (default all)."},
            },
        },
    },
    {
        "name": "iauto_project_check",
        "description": "Run static pre-pack diagnostics on a multi-file iAutoJS project (JS syntax, ui.json key mismatch, missing images, require paths, threads.start closure warnings).",
        "inputSchema": {
            "type": "object",
            "properties": {
                "folder": {"type": "string", "description": "Project folder path."},
            },
            "required": ["folder"],
        },
    },
]


def execute_tool(name: str, args: Dict[str, Any]) -> str:
    host = str(args.get("host", "") or "").strip()

    if name == "iauto_activate":
        activator = PROJECT_ROOT / "tools" / "oneclick_activator.py"
        cmd = [sys.executable, str(activator)]
        udid = str(args.get("udid", "") or "").strip()
        if udid:
            cmd.extend(["--udid", udid])
        env = dict(os.environ)
        env["PYTHONIOENCODING"] = "utf-8"
        res = subprocess.run(
            cmd,
            env=env,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=150,
        )
        return f"exit_code={res.returncode}\n{res.stdout}\n{res.stderr}".strip()

    def _resolve_folder_arg(raw_folder: str) -> Path:
        p = Path(str(raw_folder or ".").strip())
        return p.resolve() if p.is_absolute() else (PROJECT_ROOT / p).resolve()

    if name == "iauto_project_init":
        folder = _resolve_folder_arg(args.get("folder", ""))
        code = str(args.get("code", "1001") or "1001")
        proj_name = str(args.get("name", "") or "").strip() or None
        return json.dumps(init_project_folder(folder, code=code, name=proj_name), ensure_ascii=False, indent=2)

    if name == "iauto_discover":
        mode = str(args.get("mode", "all") or "all").lower()
        out: Dict[str, Any] = {"ok": True}
        if mode in ("all", "usb"):
            out["usb"] = discover_usb_devices()
        if mode in ("all", "lan"):
            out["wifi"] = discover_lan_devices()
        return json.dumps(out, ensure_ascii=False, indent=2)

    if name == "iauto_project_check":
        folder = _resolve_folder_arg(args.get("folder", ""))
        return json.dumps(check_project_folder(folder), ensure_ascii=False, indent=2)

    if name == "iauto_project_pack":
        folder = _resolve_folder_arg(args.get("folder", ""))
        chk = check_project_folder(folder)
        if not chk.get("ok"):
            return json.dumps({"ok": False, "error": "打包前静态体检未通过", "check": chk}, ensure_ascii=False, indent=2)
        sync_srv = bool(args.get("sync_to_local_server", True))
        return json.dumps(pack_project_folder(folder, sync_to_local_server=sync_srv), ensure_ascii=False, indent=2)

    client = _get_persistent_client(host)

    if name == "iauto_status":
        return json.dumps(client.get_status(), ensure_ascii=False, indent=2)

    if name == "iauto_inspect_ui":
        snap = client.capture_inspection(include_ocr=bool(args.get("include_ocr", False)), save_files=True)
        lines = [
            f"Device: {json.dumps(snap['device'], ensure_ascii=False)}",
            f"Screenshot saved to: {snap['screenshotPath']}",
            f"Visible key nodes ({len(snap['compactNodes'])} / {snap['totalNodes']}, {snap['costMs']}ms):",
            *snap["compactNodes"],
        ]
        if snap["ocrItems"]:
            lines.append(f"Vision OCR items ({len(snap['ocrItems'])}):")
            lines.extend(json.dumps(x, ensure_ascii=False) for x in snap["ocrItems"])
        return "\n".join(lines)

    if name == "iauto_eval":
        expr = str(args.get("expression", ""))
        return json.dumps(client.eval_expression(expr), ensure_ascii=False, indent=2)

    if name == "iauto_crop_template":
        tpl_name = str(args.get("name", "tpl.png"))
        region = [float(x) for x in (args.get("region") or [0, 0, 32, 32])[:4]]
        return json.dumps(client.crop_template_on_device(tpl_name, region), ensure_ascii=False, indent=2)

    if name == "iauto_find_image":
        tpl = str(args.get("template", ""))
        p = Path(tpl)
        if not p.is_absolute() and (PROJECT_ROOT / p).is_file():
            p = (PROJECT_ROOT / p).resolve()
        if p.is_file():
            remote_name = f"templates/{p.name}"
            client.push_binary_file(remote_name, p.read_bytes())
            tpl = remote_name
        th = float(args.get("threshold", 0.82) or 0.82)
        reg = args.get("region")
        reg_list = [float(x) for x in reg[:4]] if isinstance(reg, list) and len(reg) >= 4 else None
        return json.dumps(client.find_image_on_device(tpl, threshold=th, region=reg_list), ensure_ascii=False, indent=2)

    if name == "iauto_run_script":
        fp = str(args.get("file_path", "") or "").strip()
        script_name = str(args.get("name", "ai_task.js") or "ai_task.js")
        synced: List[str] = []
        if fp:
            p = Path(fp)
            if not p.is_absolute():
                p = (PROJECT_ROOT / p).resolve()
            code = p.read_text(encoding="utf-8-sig")
            script_name = p.name
            synced = client.sync_local_dependencies(p)
        else:
            code = str(args.get("code", ""))

        if client.get_status().get("jsRunning"):
            client.stop_script()
            time.sleep(0.25)

        start_res = client.run_script(code=code, name=script_name, clear_logs_first=True)
        wait_sec = max(0.0, min(60.0, float(args.get("wait_seconds", 8) or 0)))
        deadline = time.time() + wait_sec
        while time.time() < deadline:
            time.sleep(0.5)
            if not client.get_status().get("jsRunning"):
                break
        raw_logs = client.get_logs(limit=120)
        has_error = any(str(x.get("level") or "").upper() == "ERROR" for x in raw_logs)
        logs = [
            f"[{x.get('timestamp')}] [{x.get('level')}] {x.get('message')}"
            for x in raw_logs
        ]
        return json.dumps(
            {"started": start_res, "hasError": has_error, "syncedDependencies": synced, "stillRunning": client.get_status().get("jsRunning"), "logs": logs},
            ensure_ascii=False,
            indent=2,
        )

    if name == "iauto_project_run":
        folder = _resolve_folder_arg(args.get("folder", ""))
        if not (folder / "project.json").is_file():
            raise FileNotFoundError(f"工程目录不存在或缺少 project.json: {folder}（请先调用 iauto_project_init 创建工程，已防止误写空目录）")
        clear_first = bool(args.get("clear_logs", True))
        start_res, payload = client.run_debug_project_smart(folder, clear_logs_first=clear_first)
        wait_sec = max(0.0, min(60.0, float(args.get("wait_seconds", 10) or 0)))
        deadline = time.time() + wait_sec
        while start_res.get("ok") and time.time() < deadline:
            time.sleep(0.5)
            if not client.get_status().get("jsRunning"):
                break
        raw_logs = client.get_logs(limit=150)
        has_error = any(str(x.get("level") or "").upper() == "ERROR" for x in raw_logs)
        logs = [
            f"[{x.get('timestamp')}] [{x.get('level')}] {x.get('message')}"
            for x in raw_logs
        ]
        return json.dumps(
            {
                "started": start_res,
                "hasError": has_error,
                "project": payload.get("project"),
                "moduleCount": len(payload.get("modules") or {}),
                "sentImages": len(payload.get("imagesBase64") or {}),
                "stillRunning": client.get_status().get("jsRunning"),
                "logs": logs,
            },
            ensure_ascii=False,
            indent=2,
        )

    if name == "iauto_project_install":
        folder = _resolve_folder_arg(args.get("folder", ""))
        payload = build_install_payload_from_dir(folder)
        res = client.install_package_payload(payload)
        return json.dumps(res, ensure_ascii=False, indent=2)

    if name == "iauto_template_pull":
        folder = _resolve_folder_arg(args.get("folder", ""))
        return json.dumps(client.pull_templates_to_project(folder), ensure_ascii=False, indent=2)

    if name == "iauto_package_list":
        return json.dumps(client.list_installed_packages(), ensure_ascii=False, indent=2)

    if name == "iauto_package_run":
        pkg_code = str(args.get("code", "")).strip()
        ui_cfg = args.get("ui_config") if isinstance(args.get("ui_config"), dict) else None
        return json.dumps(client.run_installed_package(pkg_code, ui_config=ui_cfg), ensure_ascii=False, indent=2)

    if name == "iauto_find_slider_gap":
        payload: Dict[str, Any] = {}
        if isinstance(args.get("region"), list) and len(args["region"]) >= 4:
            payload["region"] = args["region"][:4]
        if args.get("skip_left_ratio") is not None:
            payload["skipLeftRatio"] = float(args["skip_left_ratio"])
        res = client.request_json("POST", "/api/vision/slider-gap", payload)
        return json.dumps(res, ensure_ascii=False, indent=2)

    if name == "iauto_stop_script":
        return json.dumps(client.stop_script(), ensure_ascii=False)

    if name == "iauto_get_logs":
        if args.get("clear"):
            client.request_json("POST", "/api/logs/clear")
            return "Logs cleared."
        limit = int(args.get("limit", 80) or 80)
        lines = [
            f"[{x.get('timestamp')}] [{x.get('level')}] {x.get('message')}"
            for x in client.get_logs(limit=limit)
        ]
        return "\n".join(lines) if lines else "(no logs)"

    if name == "iauto_deploy_script":
        fp = str(args.get("file_path", "") or "").strip()
        target_name = str(args.get("name", "deployed.js"))
        synced = []
        if fp:
            p = Path(fp)
            if not p.is_absolute():
                p = (PROJECT_ROOT / p).resolve()
            code = p.read_text(encoding="utf-8-sig")
            synced = client.sync_local_dependencies(p)
        else:
            code = str(args.get("code", ""))
        res = client.deploy_script(name=target_name, code=code)
        return json.dumps({"ok": res.get("ok"), "name": target_name, "syncedDependencies": synced}, ensure_ascii=False)

    raise ValueError(f"Unknown tool: {name}")


# ============================================================================
# 自适应 JSON-RPC 2.0 stdio 传输层 (分片读取保护，兼容行分隔 JSON 与 Content-Length 帧头)
# ============================================================================

def _read_exact(stream: BinaryIO, length: int) -> Optional[bytes]:
    buf = bytearray()
    while len(buf) < length:
        chunk = stream.read(length - len(buf))
        if not chunk:
            return None
        buf.extend(chunk)
    return bytes(buf)


def read_message() -> Tuple[Optional[Dict[str, Any]], str]:
    stdin = sys.stdin.buffer
    while True:
        first_line = stdin.readline()
        if not first_line:
            return None, "line"
        stripped = first_line.strip()
        if not stripped:
            continue

        if stripped.lower().startswith(b"content-length:"):
            length = int(stripped.split(b":", 1)[1].strip())
            if length < 0 or length > 32 * 1024 * 1024:
                raise ValueError(f"非法的 Content-Length: {length}")
            while True:
                hdr = stdin.readline()
                if not hdr:
                    return None, "header"
                if hdr in (b"\r\n", b"\n"):
                    break
            body = _read_exact(stdin, length)
            if body is None:
                return None, "header"
            return json.loads(body.decode("utf-8")), "header"

        return json.loads(stripped.decode("utf-8")), "line"


def write_message(payload: Dict[str, Any], mode: str) -> None:
    raw = json.dumps(payload, ensure_ascii=False).encode("utf-8")
    out = sys.stdout.buffer
    if mode == "header":
        header = f"Content-Length: {len(raw)}\r\n\r\n".encode("ascii")
        out.write(header)
        out.write(raw)
    else:
        out.write(raw + b"\n")
    out.flush()


def handle_rpc(msg: Dict[str, Any]) -> Optional[Dict[str, Any]]:
    method = msg.get("method", "")
    msg_id = msg.get("id")
    params = msg.get("params") or {}

    if msg_id is None:
        return None

    if method == "initialize":
        client_proto = params.get("protocolVersion") or "2024-11-05"
        return {
            "jsonrpc": "2.0",
            "id": msg_id,
            "result": {
                "protocolVersion": client_proto,
                "capabilities": {"tools": {}},
                "serverInfo": SERVER_INFO,
            },
        }

    if method == "ping":
        return {"jsonrpc": "2.0", "id": msg_id, "result": {}}

    if method == "tools/list":
        return {"jsonrpc": "2.0", "id": msg_id, "result": {"tools": TOOLS_SCHEMA}}

    if method == "resources/list":
        return {"jsonrpc": "2.0", "id": msg_id, "result": {"resources": []}}

    if method == "prompts/list":
        return {"jsonrpc": "2.0", "id": msg_id, "result": {"prompts": []}}

    if method == "tools/call":
        tool_name = params.get("name", "")
        tool_args = params.get("arguments") or {}
        try:
            text_out = execute_tool(tool_name, tool_args)
            return {
                "jsonrpc": "2.0",
                "id": msg_id,
                "result": {
                    "content": [{"type": "text", "text": text_out}],
                    "isError": False,
                },
            }
        except Exception as exc:
            return {
                "jsonrpc": "2.0",
                "id": msg_id,
                "result": {
                    "content": [{"type": "text", "text": f"[MCP Tool Error] {exc}"}],
                    "isError": True,
                },
            }

    return {
        "jsonrpc": "2.0",
        "id": msg_id,
        "error": {"code": -32601, "message": f"Method not found: {method}"},
    }


def main() -> int:
    while True:
        try:
            msg, mode = read_message()
            if msg is None:
                break
            resp = handle_rpc(msg)
            if resp is not None:
                write_message(resp, mode)
        except Exception as exc:
            sys.stderr.write(f"[iauto-mcp fatal] {exc}\n")
            sys.stderr.flush()
            try:
                write_message(
                    {"jsonrpc": "2.0", "id": None, "error": {"code": -32700, "message": f"Parse/IO error: {exc}"}},
                    "line",
                )
            except Exception:
                pass
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
