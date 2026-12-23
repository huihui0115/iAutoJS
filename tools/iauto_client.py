#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
iAutoJS v1.0.1 电脑端核心通信与编排客户端 (供 CLI / MCP Server / VS Code 插件共同调用)
支持：
1. Wi-Fi 无线直连 & USB 自动端口转发双通道真实 HTTP 存活探测与无感切换；
2. 多文件工程局域网直发手机内存运行 (`/api/project/debug-run`) 与加密脚本包安装 (`/api/packages/install`)；
3. 本地 require('./...') / require('../...') 模块依赖 + findImage/clickImage/clickImageRandom 小图模板自动同步；
4. AI 高密度原生无障碍节点树摘要压缩。
"""

import base64
import concurrent.futures
import json
import os
import re
import socket
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import zlib
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

PROJECT_ROOT = Path(__file__).resolve().parent.parent
SNAP_DIR = PROJECT_ROOT / ".iauto"
CONFIG_FILE = SNAP_DIR / "connection.json"
DISCOVERED_FILE = SNAP_DIR / "discovered_devices.json"
DEBUG_IMG_CACHE_FILE = SNAP_DIR / "debug_img_cache.json"

BINARY_EXTENSIONS = {".png", ".jpg", ".jpeg", ".webp", ".gif", ".mp4", ".mov", ".m4v", ".plist", ".bin"}

# 局域网与本地 USB 转发请求强制直连，避免被电脑 Clash/V2Ray 系统 HTTP 代理劫持导致超时
_DIRECT_HTTP_OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def load_connection_config() -> Dict[str, Any]:
    if CONFIG_FILE.exists():
        try:
            return json.loads(CONFIG_FILE.read_text(encoding="utf-8-sig"))
        except Exception:
            pass
    return {"mode": "auto", "wifiHost": "", "port": 8900, "usbLocalPort": 18900, "apiToken": ""}


def _atomic_write_json_file(path: Path, data: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.{os.getpid()}.{int(time.time() * 1000)}.tmp")
    tmp.write_text(json.dumps(data, ensure_ascii=False, indent=2), encoding="utf-8")
    tmp.replace(path)


def save_connection_config(cfg: Dict[str, Any]) -> None:
    _atomic_write_json_file(CONFIG_FILE, cfg)


def _is_local_port_occupied(port: int) -> bool:
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=0.25):
            return True
    except OSError:
        return False


def _pick_ephemeral_local_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


def _http_status_reachable(host: str, port: int, timeout: float = 1.0, api_token: str = "") -> bool:
    """真实探测 HTTP /api/status JSON 响应，避免拔掉数据线后残留僵尸 usbmux forward 端口假活"""
    if not host or port <= 0:
        return False
    url = f"http://{host}:{port}/api/status"
    headers: Dict[str, str] = {}
    tok = api_token or os.environ.get("IAUTO_API_TOKEN", "").strip()
    if tok:
        headers["X-IAuto-Token"] = tok
    try:
        req = urllib.request.Request(url, headers=headers, method="GET")
        with _DIRECT_HTTP_OPENER.open(req, timeout=timeout) as resp:
            if resp.status != 200:
                return False
            data = json.loads(resp.read().decode("utf-8"))
            return isinstance(data, dict) and ("pid" in data)
    except Exception:
        return False


def _detect_usb_udid(preferred_udid: str = "") -> Optional[str]:
    pref = preferred_udid.strip().lower()
    try:
        import asyncio
        try:
            asyncio.get_running_loop()
            in_running_loop = True
        except RuntimeError:
            in_running_loop = False
        if not in_running_loop:
            from pymobiledevice3.usbmux import list_devices
            devs = asyncio.run(list_devices())
            if not devs:
                return None
            if pref:
                for d in devs:
                    if str(d.serial).lower() == pref:
                        return str(d.serial)
                return None
            usb = [d for d in devs if d.is_usb]
            return (usb[0] if usb else devs[0]).serial
    except Exception:
        pass
    try:
        env = os.environ.copy()
        env["PYTHONIOENCODING"] = "utf-8"
        env["NO_COLOR"] = "1"
        res = subprocess.run(
            [sys.executable, "-m", "pymobiledevice3", "usbmux", "list"],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=6,
            env=env,
        )
        if res.returncode != 0:
            return None
        devs_json = json.loads(res.stdout or "[]")
        if not devs_json:
            return None
        if pref:
            for d in devs_json:
                u = str(d.get("UniqueDeviceID") or d.get("Identifier") or "")
                if u.lower() == pref:
                    return u
            return None
        usb_j = [d for d in devs_json if str(d.get("ConnectionType", "")).upper() == "USB"]
        return (usb_j[0] if usb_j else devs_json[0]).get("UniqueDeviceID")
    except Exception:
        return None


def dedicated_usb_port_for_udid(udid: str) -> int:
    """为指定 UDID 分配确定性独立本地转发端口 (18901~18989)，防止多台 USB 手机同时连接时串端口"""
    clean = udid.strip().lower()
    if not clean:
        return 18900
    return 18901 + (zlib.crc32(clean.encode("utf-8")) % 89)


def _strip_js_comments(code: str) -> str:
    try:
        from iauto_project import strip_js_comments_safe
        return strip_js_comments_safe(code)
    except Exception:
        pattern = re.compile(
            r"""("(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|`(?:\\.|[^`\\])*`)|(/\*[\s\S]*?\*/|//[^\r\n]*)"""
        )
        return pattern.sub(lambda m: m.group(1) if m.group(1) else "", code)


class IAutoClient:
    """自动管理 USB 转发或 Wi-Fi 直连的真机客户端"""

    def __init__(self, host_override: str = "", port_override: int = 0, token_override: str = ""):
        self.cfg = load_connection_config()
        self.host_override = host_override or os.environ.get("IAUTO_HOST", "").strip()
        env_port = 0
        try:
            env_port = int(os.environ.get("IAUTO_PORT", "0") or 0)
        except ValueError:
            env_port = 0
        self.port_override = port_override or env_port
        self.api_token = (
            token_override
            or os.environ.get("IAUTO_API_TOKEN", "").strip()
            or str(self.cfg.get("apiToken", "")).strip()
        )
        self._fwd_proc: Optional[subprocess.Popen] = None
        self.base_url: str = ""
        self.channel: str = ""

    def __enter__(self) -> "IAutoClient":
        self.connect()
        return self

    def __exit__(self, exc_type, exc_val, exc_tb) -> None:
        self.close()

    def connect(self) -> str:
        if self.base_url:
            return self.base_url

        # 1. 显式指定了 host（完整兼容 IP、IP:port、http://IP:port、IPv6 与 usb[:udid]）
        if self.host_override and not self.host_override.lower().startswith("usb"):
            raw_h = self.host_override.strip()
            normalized = raw_h if raw_h.startswith(("http://", "https://")) else f"http://{raw_h}"
            parsed_h = urllib.parse.urlparse(normalized)
            hostname = parsed_h.hostname or raw_h
            disp_host = f"[{hostname}]" if ":" in hostname and not hostname.startswith("[") else hostname
            port = self.port_override or parsed_h.port or int(self.cfg.get("port", 8900))
            if not _http_status_reachable(disp_host, port, timeout=1.8, api_token=self.api_token):
                raise RuntimeError(
                    f"无法连接指定手机地址 http://{disp_host}:{port}（请确认手机 iAutoJS 已打开且处于同一局域网）。"
                )
            self.base_url = f"http://{disp_host}:{port}"
            self.channel = f"wifi({disp_host}:{port})"
            return self.base_url

        mode = str(self.cfg.get("mode", "auto")).lower()
        saved_wifi = str(self.cfg.get("wifiHost", "")).strip()
        saved_udid = str(self.cfg.get("usbUdid", "")).strip()
        remote_port = int(self.cfg.get("port", 8900))
        usb_port = dedicated_usb_port_for_udid(saved_udid) if (mode == "usb" and saved_udid) else int(self.cfg.get("usbLocalPort", 18900))

        # 1b. 显式临时指定 --host usb 或 usb:<udid>
        if self.host_override and self.host_override.lower().startswith("usb"):
            parts = self.host_override.split(":", 1)
            saved_udid = parts[1].strip() if len(parts) > 1 else saved_udid
            mode = "usb"
            usb_port = dedicated_usb_port_for_udid(saved_udid) if saved_udid else usb_port

        # 2. 若 mode == wifi 且已配 wifiHost
        if mode == "wifi" and saved_wifi and _http_status_reachable(saved_wifi, remote_port, timeout=1.5, api_token=self.api_token):
            self.base_url = f"http://{saved_wifi}:{remote_port}"
            self.channel = f"wifi({saved_wifi}:{remote_port})"
            return self.base_url

        # 3. 复用已存在且真实响应 /api/status 的本地 USB 转发端口
        if _http_status_reachable("127.0.0.1", usb_port, timeout=0.6, api_token=self.api_token):
            self.base_url = f"http://127.0.0.1:{usb_port}"
            self.channel = f"usb-existing(127.0.0.1:{usb_port})"
            self._remember_wifi_ip_quietly()
            return self.base_url

        # 4. 检测 USB 设备并临时拉起 usbmux forward（支持锁定指定 usbUdid 多机不串台）
        udid = _detect_usb_udid(saved_udid if mode == "usb" else "")
        if udid:
            target_local_port = _pick_ephemeral_local_port() if _is_local_port_occupied(usb_port) else usb_port
            self._fwd_proc = subprocess.Popen(
                [sys.executable, "-m", "pymobiledevice3", "usbmux", "forward", "--udid", udid, str(target_local_port), str(remote_port)],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            for _ in range(14):
                if _http_status_reachable("127.0.0.1", target_local_port, timeout=0.6, api_token=self.api_token):
                    self.base_url = f"http://127.0.0.1:{target_local_port}"
                    self.channel = f"usb({udid[:10]}... -> 127.0.0.1:{target_local_port})"
                    self._remember_wifi_ip_quietly()
                    return self.base_url
                time.sleep(0.25)
            self.close()

        # 若明确锁定了某台 USB 手机但未连上，直接报明确提示而不是静默滑去另一台 Wi-Fi 手机
        if mode == "usb" and saved_udid:
            raise RuntimeError(
                f"无法通过 USB 连接指定手机 (UDID: {saved_udid})！\n"
                "请确认该手机已插好 USB 数据线，且已在手机屏幕上打开 iAutoJS 主界面。"
            )

        # 5. USB 未插线时，自动回退尝试上次记录的手机局域网 Wi-Fi IP
        if saved_wifi and _http_status_reachable(saved_wifi, remote_port, timeout=1.8, api_token=self.api_token):
            self.base_url = f"http://{saved_wifi}:{remote_port}"
            self.channel = f"wifi-fallback({saved_wifi}:{remote_port})"
            return self.base_url

        raise RuntimeError(
            "未检测到已连接手机！\n"
            "• 有线方式：请插上 USB 数据线并打开手机上的 iAutoJS；\n"
            "• 无线方式：请执行 `iauto connect <手机端显示的Wi-Fi地址>` 绑定局域网地址。"
        )

    def _remember_wifi_ip_quietly(self) -> None:
        try:
            st = self.request_json("GET", "/api/status", timeout=3)
            changed = False
            ip = str(st.get("wifiIP", "")).strip()
            if ip and ip != "127.0.0.1" and ip != self.cfg.get("wifiHost"):
                self.cfg["wifiHost"] = ip
                changed = True
            tok = str(st.get("apiToken", "")).strip()
            if tok and tok != self.cfg.get("apiToken"):
                self.cfg["apiToken"] = tok
                self.api_token = tok
                changed = True
            if changed:
                save_connection_config(self.cfg)
        except Exception:
            pass

    def close(self) -> None:
        if self._fwd_proc is not None:
            self._fwd_proc.terminate()
            try:
                self._fwd_proc.wait(timeout=2)
            except Exception:
                self._fwd_proc.kill()
            self._fwd_proc = None

    def request_raw(
        self,
        method: str,
        path: str,
        body: Any = None,
        timeout: int = 25,
        allow_http_error_json: bool = False,
    ) -> Tuple[bytes, str]:
        self.connect()
        url = f"{self.base_url}{path}"
        data: Optional[bytes] = None
        headers: Dict[str, str] = {}
        if self.api_token:
            headers["X-IAuto-Token"] = self.api_token
        if body is not None:
            if isinstance(body, (bytes, bytearray)):
                data = bytes(body)
                headers["Content-Type"] = "application/octet-stream"
            elif isinstance(body, str):
                data = body.encode("utf-8")
                headers["Content-Type"] = "text/plain; charset=utf-8"
            else:
                data = json.dumps(body, ensure_ascii=False).encode("utf-8")
                headers["Content-Type"] = "application/json; charset=utf-8"
        req = urllib.request.Request(url, data=data, headers=headers, method=method)
        try:
            with _DIRECT_HTTP_OPENER.open(req, timeout=timeout) as resp:
                return resp.read(), resp.headers.get("Content-Type", "")
        except urllib.error.HTTPError as http_err:
            err_bytes = b""
            try:
                err_bytes = http_err.read()
            except Exception:
                pass
            if allow_http_error_json and err_bytes:
                try:
                    parsed = json.loads(err_bytes.decode("utf-8"))
                    if isinstance(parsed, dict) and ("ok" in parsed or "error" in parsed):
                        return err_bytes, "application/json; charset=utf-8"
                except Exception:
                    pass
            detail = ""
            if err_bytes:
                try:
                    parsed = json.loads(err_bytes.decode("utf-8", errors="replace"))
                    if isinstance(parsed, dict):
                        detail = str(parsed.get("error") or parsed.get("message") or "")
                except Exception:
                    detail = err_bytes.decode("utf-8", errors="replace").strip()[:200]
            msg = f"HTTP {http_err.code} ({path})" + (f": {detail}" if detail else "")
            raise RuntimeError(msg) from None

    def request_json(self, method: str, path: str, body: Any = None, timeout: int = 25) -> Dict[str, Any]:
        raw, _ = self.request_raw(method, path, body=body, timeout=timeout, allow_http_error_json=True)
        return json.loads(raw.decode("utf-8"))

    # ---------------- 高阶业务操作 ----------------

    def get_status(self) -> Dict[str, Any]:
        st = self.request_json("GET", "/api/status", timeout=8)
        st["_channel"] = self.channel
        return st

    def capture_inspection(
        self,
        include_ocr: bool = False,
        save_files: bool = True,
        region: Optional[List[float]] = None,
        points: Optional[List[List[float]]] = None,
        screen_only: bool = False,
    ) -> Dict[str, Any]:
        SNAP_DIR.mkdir(parents=True, exist_ok=True)
        st = self.get_status()
        if screen_only:
            nodes_res: Dict[str, Any] = {"ok": True, "nodes": [], "costMs": 0, "mode": "screenOnly"}
        elif points:
            nodes_res = self.request_json("POST", "/api/nodes/points", {"points": points, "maxDepth": 4}, timeout=15)
        elif region and len(region) >= 4:
            nodes_res = self.request_json("POST", "/api/nodes/region", {"region": region[:4], "maxNodes": 260}, timeout=15)
        else:
            nodes_res = self.request_json("GET", "/api/nodes?maxDepth=22&maxNodes=550", timeout=20)
        raw_nodes = nodes_res.get("nodes") or []

        screenshot_path = ""
        if save_files:
            try:
                jpg_bytes, _ = self.request_raw("GET", "/api/screenshot?q=0.68", timeout=15)
                img_file = SNAP_DIR / "latest_screen.jpg"
                img_file.write_bytes(jpg_bytes)
                screenshot_path = str(img_file)
            except Exception:
                pass
            (SNAP_DIR / "latest_nodes.json").write_text(
                json.dumps(nodes_res, ensure_ascii=False, indent=2), encoding="utf-8"
            )

        ocr_items: List[Dict[str, Any]] = []
        if include_ocr:
            try:
                ocr_res = self.request_json("POST", "/api/ocr", {}, timeout=25)
                ocr_items = ocr_res.get("items") or []
                if save_files:
                    (SNAP_DIR / "latest_ocr.json").write_text(
                        json.dumps(ocr_res, ensure_ascii=False, indent=2), encoding="utf-8"
                    )
            except Exception:
                pass

        compact_lines = format_compact_ui_tree(raw_nodes)
        return {
            "device": {
                "model": st.get("model"),
                "machine": st.get("machine", ""),
                "ios": st.get("systemVersion"),
                "widthPt": st.get("widthPt"),
                "heightPt": st.get("heightPt"),
                "scale": st.get("scale"),
                "driverActive": st.get("driverActive"),
                "foregroundApp": st.get("foregroundApp"),
                "health": st.get("health", {}),
                "channel": self.channel,
            },
            "totalNodes": len(raw_nodes),
            "costMs": nodes_res.get("costMs", 0),
            "pointHits": nodes_res.get("pointHits", []),
            "screenshotPath": screenshot_path,
            "compactNodes": compact_lines,
            "ocrItems": [
                {
                    "text": x.get("text"),
                    "center": [
                        round(x.get("bounds", {}).get("centerX", 0), 1),
                        round(x.get("bounds", {}).get("centerY", 0), 1),
                    ],
                }
                for x in ocr_items
            ],
        }

    def sync_local_dependencies(self, entry_file: Path) -> List[str]:
        """自动扫描并同步本地 require('./...' / '../...') 模块以及 findImage/clickImage 引用的本地小图模板"""
        synced: List[str] = []
        visited_js = set()
        synced_tpl = set()
        entry_resolved = entry_file.resolve()
        base_dir = entry_resolved.parent

        req_pattern = re.compile(r"""require\(\s*['"]((?:\./|\.\./)[^'"]+)['"]\s*\)""")
        img_pattern = re.compile(
            r"""(?:findImage|findAllImages|existsImage|waitImage|clickImage|clickImageRandom|humanTap|solveSlider)\(\s*['"]([^'"]+)['"]"""
        )

        def _try_sync_template(img_ref: str, caller_dir: Path) -> None:
            if not img_ref or img_ref.startswith("data:image/") or img_ref in synced_tpl:
                return
            candidates = [
                caller_dir / img_ref,
                caller_dir / "templates" / img_ref,
                PROJECT_ROOT / "templates" / img_ref,
                PROJECT_ROOT / "scripts" / "templates" / img_ref,
                PROJECT_ROOT / img_ref,
            ]
            for c in list(candidates):
                if not c.suffix:
                    candidates.append(c.with_suffix(".png"))
            for cand in candidates:
                if cand.is_file():
                    synced_tpl.add(img_ref)
                    remote_rel = img_ref if "/" in img_ref.replace("\\", "/") else f"templates/{cand.name}"
                    self.push_binary_file(remote_rel, cand.read_bytes())
                    synced.append(f"tpl:{remote_rel}")
                    break

        def _walk(file_path: Path) -> None:
            if not file_path.exists() or file_path in visited_js:
                return
            visited_js.add(file_path)
            raw_text = file_path.read_text(encoding="utf-8-sig")
            clean_text = _strip_js_comments(raw_text)

            for img_ref in img_pattern.findall(clean_text):
                _try_sync_template(img_ref.strip(), file_path.parent)

            for req_rel in req_pattern.findall(clean_text):
                cand = (file_path.parent / req_rel).resolve()
                if not cand.exists() and not cand.suffix:
                    cand = cand.with_suffix(".js")
                if cand.is_file():
                    if cand.is_relative_to(base_dir):
                        rel_to_base = cand.relative_to(base_dir).as_posix()
                    elif cand.is_relative_to(PROJECT_ROOT):
                        rel_to_base = cand.relative_to(PROJECT_ROOT).as_posix()
                    else:
                        rel_to_base = cand.name
                    mod_code = cand.read_text(encoding="utf-8-sig")
                    self.request_json(
                        "POST",
                        "/api/fs/write",
                        {"path": f"modules/{rel_to_base}", "content": mod_code},
                    )
                    synced.append(rel_to_base)
                    _walk(cand)

        _walk(entry_resolved)
        return synced

    def eval_expression(self, expr: str) -> Dict[str, Any]:
        return self.request_json("POST", "/api/eval", {"code": expr}, timeout=25)

    def run_script(self, code: str, name: str = "cli.js", clear_logs_first: bool = False) -> Dict[str, Any]:
        if clear_logs_first:
            self.request_json("POST", "/api/logs/clear")
        return self.request_json("POST", "/api/js/run", {"name": name, "code": code})

    def stop_script(self) -> Dict[str, Any]:
        return self.request_json("POST", "/api/js/stop")

    def get_logs(self, limit: int = 120) -> List[Dict[str, Any]]:
        res = self.request_json("GET", f"/api/logs?limit={limit}")
        return res.get("logs") or []

    def deploy_script(self, name: str, code: str, script_id: Optional[str] = None) -> Dict[str, Any]:
        payload: Dict[str, Any] = {"name": name, "code": code}
        if script_id:
            payload["id"] = script_id
        return self.request_json("POST", "/api/scripts/save", payload)

    def push_data_file(self, remote_rel_path: str, content: str) -> Dict[str, Any]:
        return self.request_json("POST", "/api/fs/write", {"path": remote_rel_path, "content": content})

    def push_binary_file(self, remote_rel_path: str, raw_bytes: bytes) -> Dict[str, Any]:
        q = urllib.parse.quote(remote_rel_path)
        try:
            res = self.request_json("POST", f"/api/fs/write-raw?path={q}", raw_bytes, timeout=30)
            if res.get("ok"):
                return res
        except Exception:
            pass
        # 兼容旧版手机端无 /api/fs/write-raw 路由（含纯文本 404）时平滑回退 Base64 接口
        b64 = base64.b64encode(raw_bytes).decode("ascii")
        return self.request_json("POST", "/api/fs/write-base64", {"path": remote_rel_path, "base64": b64})

    def pull_data_file(self, remote_rel_path: str) -> str:
        q = urllib.parse.quote(remote_rel_path)
        res = self.request_json("GET", f"/api/fs/read?path={q}")
        if not res.get("ok", True):
            raise FileNotFoundError(res.get("error") or f"远端文件不存在: {remote_rel_path}")
        return str(res.get("content", ""))

    def pull_binary_file(self, remote_rel_path: str) -> bytes:
        q = urllib.parse.quote(remote_rel_path)
        try:
            raw, ctype = self.request_raw("GET", f"/api/fs/download?path={q}", timeout=25)
            if "application/json" not in ctype.lower():
                return raw
        except Exception:
            pass
        res = self.request_json("GET", f"/api/fs/read-base64?path={q}")
        if not res.get("ok", True):
            raise FileNotFoundError(res.get("error") or f"远端二进制文件不存在: {remote_rel_path}")
        return base64.b64decode(str(res.get("base64", "")))

    def pull_templates_to_project(self, project_folder: Path) -> Dict[str, Any]:
        """一键将手机端 Web Studio 截取保存在 data/templates/ 下的新小图同步拉回本地工程 images/ 目录"""
        folder = Path(project_folder).resolve()
        images_dir = folder / "images"
        images_dir.mkdir(parents=True, exist_ok=True)
        res = self.request_json("GET", "/api/fs/list?dir=templates")
        remote_files = [
            f for f in (res.get("files") or [])
            if Path(f).suffix.lower() in {".png", ".jpg", ".jpeg", ".webp"}
        ]
        downloaded: List[str] = []
        skipped: List[str] = []
        for fname in remote_files:
            rel_norm = str(fname).replace("\\", "/").lstrip("/")
            if ".." in rel_norm.split("/"):
                continue
            raw = self.pull_binary_file(f"templates/{rel_norm}")
            dest = images_dir / rel_norm
            dest.parent.mkdir(parents=True, exist_ok=True)
            if dest.is_file() and dest.read_bytes() == raw:
                skipped.append(rel_norm)
                continue
            dest.write_bytes(raw)
            downloaded.append(rel_norm)
        return {
            "ok": True,
            "imagesDir": str(images_dir),
            "downloaded": downloaded,
            "skipped": skipped,
            "remoteTotal": len(remote_files),
        }

    def crop_template_on_device(self, name: str, region: List[float]) -> Dict[str, Any]:
        return self.request_json("POST", "/api/vision/crop-template", {"name": name, "region": region})

    def find_image_on_device(
        self,
        template: str,
        threshold: float = 0.82,
        region: Optional[List[float]] = None,
        limit: int = 5,
    ) -> Dict[str, Any]:
        payload: Dict[str, Any] = {"template": template, "threshold": threshold, "limit": limit}
        if region and len(region) >= 4:
            payload["region"] = region[:4]
        return self.request_json("POST", "/api/vision/find-image", payload)

    # ---------------- v0.5.0 多文件工程直发调试与加密脚本包接口 ----------------

    def run_debug_project(self, payload: Dict[str, Any], clear_logs_first: bool = False) -> Dict[str, Any]:
        if clear_logs_first:
            self.request_json("POST", "/api/logs/clear")
        return self.request_json("POST", "/api/project/debug-run", payload, timeout=30)

    def run_debug_project_smart(
        self,
        project_folder: Path,
        clear_logs_first: bool = False,
        auto_stop_running: bool = True,
    ) -> Tuple[Dict[str, Any], Dict[str, Any]]:
        """
        开发期智能热推工程：
        1. 若手机正在运行上一轮旧脚本，自动先发送停止信号并等待最多 1.2s 释放；
        2. 按手机当前进程 PID + 项目路径对比本地小图 SHA256 缓存，未修改的小图零重传瞬间启动！
        """
        from iauto_project import build_debug_payload

        st = self.get_status()
        if auto_stop_running and st.get("jsRunning"):
            self.stop_script()
            for _ in range(10):
                time.sleep(0.12)
                st = self.get_status()
                if not st.get("jsRunning"):
                    break

        dev_id_key = f"{st.get('bundleId', '')}:{st.get('pid', 0)}"
        proj_resolved = str(Path(project_folder).resolve())
        cache_all: Dict[str, Any] = {}
        if DEBUG_IMG_CACHE_FILE.is_file():
            try:
                cache_all = json.loads(DEBUG_IMG_CACHE_FILE.read_text(encoding="utf-8-sig"))
            except Exception:
                cache_all = {}
        # 仅当手机上一次运行的是同一个工程且同一 PID 时才启用增量免重传，杜绝 A->B->A 切工程漏图！
        last_proj_on_dev = cache_all.get(f"__last_proj__:{dev_id_key}")
        dev_key = f"{dev_id_key}:{proj_resolved}"
        known_hashes = cache_all.get(dev_key) if last_proj_on_dev == proj_resolved else None
        supports_inc = int(str(st.get("buildNumber", "0")) or "0") >= 19 if str(st.get("buildNumber", "")).isdigit() else False
        payload, cur_hashes = build_debug_payload(
            project_folder,
            cached_image_hashes=known_hashes if (supports_inc and isinstance(known_hashes, dict)) else None,
        )
        res = self.run_debug_project(payload, clear_logs_first=clear_logs_first)
        if res.get("ok") and supports_inc:
            cache_all[dev_key] = cur_hashes
            cache_all[f"__last_proj__:{dev_id_key}"] = proj_resolved
            _atomic_write_json_file(DEBUG_IMG_CACHE_FILE, cache_all)
        return res, payload

    def install_package_payload(self, payload: Dict[str, Any]) -> Dict[str, Any]:
        return self.request_json("POST", "/api/packages/install", payload, timeout=35)

    def list_installed_packages(self) -> Dict[str, Any]:
        return self.request_json("GET", "/api/packages", timeout=10)

    def run_installed_package(self, code: str, ui_config: Optional[Dict[str, Any]] = None) -> Dict[str, Any]:
        body: Dict[str, Any] = {"code": code}
        if ui_config is not None:
            body["uiConfig"] = ui_config
        return self.request_json("POST", "/api/packages/run", body, timeout=15)

    def download_package_on_device(self, code: str, server_url: Optional[str] = None) -> Dict[str, Any]:
        body: Dict[str, Any] = {"code": code}
        if server_url:
            body["serverURL"] = server_url
        return self.request_json("POST", "/api/packages/download", body, timeout=45)


def format_compact_ui_tree(raw_nodes: List[Dict[str, Any]], max_items: int = 140) -> List[str]:
    """将冗长的原始无障碍树提炼为 AI 一眼可读的高信息密度可见控件摘要"""
    interactive_types = {
        "Button", "TextField", "SecureTextField", "SearchField", "TextView",
        "Switch", "Toggle", "Slider", "Link", "Tab", "Alert", "Dialog",
        "NavigationBar", "TabBar", "SegmentedControl", "Cell", "StaticText",
    }
    lines: List[str] = []
    for n in raw_nodes:
        if not n.get("visible", True):
            continue
        w = float(n.get("width", 0))
        h = float(n.get("height", 0))
        if w <= 1 or h <= 1:
            continue

        ntype = str(n.get("type", "Other"))
        ident = str(n.get("identifier", "")).strip()
        label = str(n.get("label", "")).strip()
        title = str(n.get("title", "")).strip()
        val = str(n.get("value", "")).strip()
        txt = label or title or val

        if not txt and not ident and ntype not in interactive_types:
            continue
        if ntype in ("StaticText", "Cell") and not txt and not ident:
            continue

        x = round(float(n.get("x", 0)))
        y = round(float(n.get("y", 0)))
        rw = round(w)
        rh = round(h)
        cx = round(x + w / 2.0)
        cy = round(y + h / 2.0)
        proc = str(n.get("process", ""))
        sb_tag = " [SpringBoard]" if proc == "SpringBoard" else ""

        parts = [f"[{n.get('uid', '')}] {ntype}{sb_tag}"]
        if txt:
            short_txt = txt.replace("\n", " ")[:60]
            parts.append(f'text="{short_txt}"')
        if ident:
            parts.append(f'id="{ident}"')
        if val and val != txt:
            parts.append(f'val="{val[:30]}"')
        if not n.get("enabled", True):
            parts.append("disabled")
        if n.get("selected", False):
            parts.append("selected")
        parts.append(f"rect=({x},{y},{rw}x{rh}) center=({cx},{cy})")

        lines.append(" ".join(parts))
        if len(lines) >= max_items:
            break
    return lines


# ==============================================================================
# 局域网手机 & USB 手机高速自动搜索引擎 (供 VS Code 插件 / CLI / MCP 调用)
# ==============================================================================

_APPLE_PRODUCT_MAP: Dict[str, str] = {
    "iPhone8,1": "iPhone 6s",
    "iPhone8,2": "iPhone 6s Plus",
    "iPhone8,4": "iPhone SE",
    "iPhone9,1": "iPhone 7",
    "iPhone9,3": "iPhone 7",
    "iPhone9,2": "iPhone 7 Plus",
    "iPhone9,4": "iPhone 7 Plus",
    "iPhone10,1": "iPhone 8",
    "iPhone10,4": "iPhone 8",
    "iPhone10,2": "iPhone 8 Plus",
    "iPhone10,5": "iPhone 8 Plus",
    "iPhone10,3": "iPhone X",
    "iPhone10,6": "iPhone X",
    "iPhone11,2": "iPhone XS",
    "iPhone11,4": "iPhone XS Max",
    "iPhone11,6": "iPhone XS Max",
    "iPhone11,8": "iPhone XR",
    "iPhone12,1": "iPhone 11",
    "iPhone12,3": "iPhone 11 Pro",
    "iPhone12,5": "iPhone 11 Pro Max",
    "iPhone12,8": "iPhone SE 2",
    "iPhone13,1": "iPhone 12 mini",
    "iPhone13,2": "iPhone 12",
    "iPhone13,3": "iPhone 12 Pro",
    "iPhone13,4": "iPhone 12 Pro Max",
    "iPhone14,4": "iPhone 13 mini",
    "iPhone14,5": "iPhone 13",
    "iPhone14,2": "iPhone 13 Pro",
    "iPhone14,3": "iPhone 13 Pro Max",
    "iPhone14,6": "iPhone SE 3",
    "iPhone14,7": "iPhone 14",
    "iPhone14,8": "iPhone 14 Plus",
    "iPhone15,2": "iPhone 14 Pro",
    "iPhone15,3": "iPhone 14 Pro Max",
    "iPhone15,4": "iPhone 15",
    "iPhone15,5": "iPhone 15 Plus",
    "iPhone16,1": "iPhone 15 Pro",
    "iPhone16,2": "iPhone 15 Pro Max",
    "iPhone17,3": "iPhone 16",
    "iPhone17,4": "iPhone 16 Plus",
    "iPhone17,1": "iPhone 16 Pro",
    "iPhone17,2": "iPhone 16 Pro Max",
}


def _fetch_iauto_status_http(host: str, port: int = 8900, timeout: float = 0.75) -> Optional[Dict[str, Any]]:
    try:
        with socket.create_connection((host, port), timeout=min(0.32, timeout)):
            pass
    except OSError:
        return None
    try:
        req = urllib.request.Request(f"http://{host}:{port}/api/status", method="GET")
        with _DIRECT_HTTP_OPENER.open(req, timeout=timeout) as resp:
            if resp.status != 200:
                return None
            data = json.loads(resp.read().decode("utf-8"))
            if isinstance(data, dict) and "pid" in data and ("appVersion" in data or "bundleId" in data):
                return data
    except Exception:
        return None
    return None


def _collect_local_lan_ipv4_prefixes() -> Tuple[List[str], List[str]]:
    """收集本机真实局域网 /24 前缀与 ARP 缓存活跃邻居 IP（自动跳过虚拟 TUN / VMware .1 宿主网关）"""
    local_ips: List[str] = []
    for probe_target in (("223.5.5.5", 53), ("114.114.114.114", 80)):
        try:
            with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
                s.connect(probe_target)
                ip = s.getsockname()[0]
                if ip and not ip.startswith(("127.", "169.254.", "198.18.", "198.19.")) and ip not in local_ips:
                    local_ips.append(ip)
        except Exception:
            pass

    try:
        _, _, host_ips = socket.gethostbyname_ex(socket.gethostname())
        for ip in host_ips:
            if ip and not ip.startswith(("127.", "169.254.", "198.18.", "198.19.")) and ip not in local_ips:
                local_ips.append(ip)
    except Exception:
        pass

    prefixes: List[str] = []
    for ip in local_ips:
        parts = ip.split(".")
        if len(parts) != 4:
            continue
        is_private = (
            parts[0] == "10"
            or (parts[0] == "192" and parts[1] == "168")
            or (parts[0] == "172" and 16 <= int(parts[1]) <= 31)
        )
        if not is_private:
            continue
        # VMware / VirtualBox 宿主机虚拟网卡尾号通常固定为 .1，排到后面优先扫真实物理路由器子网
        pfx = f"{parts[0]}.{parts[1]}.{parts[2]}"
        if pfx not in prefixes:
            if parts[3] == "1" and len(prefixes) > 0:
                prefixes.append(pfx)
            else:
                prefixes.insert(0, pfx)

    priority_ips: List[str] = []
    cfg = load_connection_config()
    saved_wifi = str(cfg.get("wifiHost") or "").strip("[] ")
    if re.match(r"^\d+\.\d+\.\d+\.\d+$", saved_wifi):
        priority_ips.append(saved_wifi)

    # 读取系统 ARP 表中已通信过的活跃局域网设备 IP（含跨子网路由可达设备）
    try:
        arp_res = subprocess.run(
            ["arp", "-a"],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="ignore",
            timeout=2.5,
        )
        for m in re.finditer(r"\b(\d{1,3}(?:\.\d{1,3}){3})\b", arp_res.stdout or ""):
            aip = m.group(1)
            if aip.endswith((".255", ".0")) or aip.startswith(("127.", "224.", "239.", "255.", "169.254.")):
                continue
            if aip not in priority_ips and aip not in local_ips:
                priority_ips.append(aip)
    except Exception:
        pass

    return prefixes[:3], priority_ips


def discover_lan_devices(port: int = 8900) -> List[Dict[str, Any]]:
    """高速并发扫描局域网内所有正在运行 iAutoJS (:8900) 的手机 (约 0.7~1.2s)"""
    prefixes, priority_ips = _collect_local_lan_ipv4_prefixes()
    candidate_ips: List[str] = []
    seen = set()

    for ip in priority_ips:
        if ip not in seen:
            seen.add(ip)
            candidate_ips.append(ip)

    for pfx in prefixes:
        for host_num in range(1, 255):
            ip = f"{pfx}.{host_num}"
            if ip not in seen:
                seen.add(ip)
                candidate_ips.append(ip)

    if not candidate_ips:
        return []

    found: List[Dict[str, Any]] = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=96) as pool:
        future_map = {pool.submit(_fetch_iauto_status_http, ip, port, 0.75): ip for ip in candidate_ips}
        for fut in concurrent.futures.as_completed(future_map):
            ip = future_map[fut]
            st = fut.result()
            if not st:
                continue
            machine = str(st.get("machine") or "")
            model_name = str(st.get("modelName") or _APPLE_PRODUCT_MAP.get(machine) or machine or "iPhone")
            found.append(
                {
                    "type": "wifi",
                    "target": f"{ip}:{port}",
                    "ip": ip,
                    "port": port,
                    "udid": "",
                    "name": model_name,
                    "model": machine,
                    "iosVersion": str(st.get("systemVersion") or ""),
                    "appRunning": True,
                    "driverActive": bool(st.get("driverActive")),
                    "appVersion": str(st.get("appVersion") or ""),
                    "buildNumber": str(st.get("buildNumber") or ""),
                    "deviceId": str(((st.get("cloud") or {}).get("deviceId")) or ""),
                }
            )

    found.sort(key=lambda d: (not d["driverActive"], d["ip"]))
    _merge_and_save_discovered_cache(wifi_items=found, usb_items=None)
    return found


def _probe_single_usb_device(dev_entry: Dict[str, Any], remote_port: int = 8900) -> Dict[str, Any]:
    udid = str(dev_entry.get("UniqueDeviceID") or dev_entry.get("Identifier") or "").strip()
    prod_type = str(dev_entry.get("ProductType") or "")
    ios_ver = str(dev_entry.get("ProductVersion") or "")
    dev_name = str(dev_entry.get("DeviceName") or "")
    human_model = _APPLE_PRODUCT_MAP.get(prod_type) or prod_type or "iPhone"
    display_title = f"{human_model} ({dev_name})" if (dev_name and dev_name.lower() != "iphone" and dev_name != human_model) else human_model

    app_running = False
    driver_active = False
    wifi_ip = ""
    app_ver = ""
    build_no = ""

    temp_port = _pick_ephemeral_local_port()
    fwd = subprocess.Popen(
        [sys.executable, "-m", "pymobiledevice3", "usbmux", "forward", "--udid", udid, str(temp_port), str(remote_port)],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    try:
        for _ in range(5):
            time.sleep(0.16)
            st = _fetch_iauto_status_http("127.0.0.1", temp_port, timeout=0.45)
            if st:
                app_running = True
                driver_active = bool(st.get("driverActive"))
                wifi_ip = str(st.get("wifiIP") or "")
                app_ver = str(st.get("appVersion") or "")
                build_no = str(st.get("buildNumber") or "")
                if st.get("modelName"):
                    human_model = str(st["modelName"])
                    display_title = f"{human_model} ({dev_name})" if (dev_name and dev_name.lower() != "iphone" and dev_name != human_model) else human_model
                if st.get("systemVersion"):
                    ios_ver = str(st["systemVersion"])
                break
    finally:
        fwd.terminate()
        try:
            fwd.wait(timeout=1.5)
        except Exception:
            fwd.kill()

    return {
        "type": "usb",
        "target": f"usb:{udid}",
        "ip": wifi_ip if (wifi_ip and wifi_ip != "127.0.0.1") else "",
        "port": remote_port,
        "usbLocalPort": dedicated_usb_port_for_udid(udid),
        "udid": udid,
        "name": display_title,
        "model": prod_type,
        "iosVersion": ios_ver,
        "appRunning": app_running,
        "driverActive": driver_active,
        "appVersion": app_ver,
        "buildNumber": build_no,
    }


def discover_usb_devices(remote_port: int = 8900) -> List[Dict[str, Any]]:
    """扫描当前电脑 USB 连接的所有 iPhone，并并发探测手机端 iAutoJS 在线与激活状态"""
    raw_list: List[Dict[str, Any]] = []
    try:
        env = os.environ.copy()
        env["PYTHONIOENCODING"] = "utf-8"
        env["NO_COLOR"] = "1"
        res = subprocess.run(
            [sys.executable, "-m", "pymobiledevice3", "usbmux", "list"],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=6,
            env=env,
        )
        if res.returncode == 0 and res.stdout:
            parsed = json.loads(res.stdout)
            if isinstance(parsed, list):
                raw_list = parsed
    except Exception:
        raw_list = []

    # 优先保留物理 USB 连接条目，同一 UDID 去重
    by_udid: Dict[str, Dict[str, Any]] = {}
    for item in raw_list:
        u = str(item.get("UniqueDeviceID") or item.get("Identifier") or "").strip()
        if not u:
            continue
        conn_type = str(item.get("ConnectionType") or "").upper()
        if u not in by_udid or conn_type == "USB":
            by_udid[u] = item

    usb_entries = [v for v in by_udid.values() if str(v.get("ConnectionType") or "USB").upper() == "USB"]
    if not usb_entries:
        _merge_and_save_discovered_cache(wifi_items=None, usb_items=[])
        return []

    results: List[Dict[str, Any]] = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=max(1, min(8, len(usb_entries)))) as pool:
        futs = [pool.submit(_probe_single_usb_device, ent, remote_port) for ent in usb_entries]
        for f in concurrent.futures.as_completed(futs):
            try:
                results.append(f.result())
            except Exception:
                pass

    results.sort(key=lambda d: (not d["appRunning"], not d["driverActive"], d["udid"]))
    _merge_and_save_discovered_cache(wifi_items=None, usb_items=results)
    return results


def load_discovered_cache() -> Dict[str, List[Dict[str, Any]]]:
    if DISCOVERED_FILE.is_file():
        try:
            obj = json.loads(DISCOVERED_FILE.read_text(encoding="utf-8"))
            if isinstance(obj, dict):
                return {
                    "usb": list(obj.get("usb") or []),
                    "wifi": list(obj.get("wifi") or []),
                }
        except Exception:
            pass
    return {"usb": [], "wifi": []}


def _merge_and_save_discovered_cache(
    wifi_items: Optional[List[Dict[str, Any]]],
    usb_items: Optional[List[Dict[str, Any]]],
) -> None:
    cur = load_discovered_cache()
    if wifi_items is not None:
        cur["wifi"] = wifi_items
    if usb_items is not None:
        cur["usb"] = usb_items
    _atomic_write_json_file(DISCOVERED_FILE, cur)
