#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
iAutoJS v0.5.0 电脑端核心通信与编排客户端 (供 CLI / MCP Server / VS Code 插件共同调用)
支持：
1. Wi-Fi 无线直连 & USB 自动端口转发双通道真实 HTTP 存活探测与无感切换；
2. 多文件工程局域网直发手机内存运行 (`/api/project/debug-run`) 与加密脚本包安装 (`/api/packages/install`)；
3. 本地 require('./...') / require('../...') 模块依赖 + findImage/clickImage/clickImageRandom 小图模板自动同步；
4. AI 高密度原生无障碍节点树摘要压缩。
"""

import base64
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
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

PROJECT_ROOT = Path(__file__).resolve().parent.parent
SNAP_DIR = PROJECT_ROOT / ".iauto"
CONFIG_FILE = SNAP_DIR / "connection.json"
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


def save_connection_config(cfg: Dict[str, Any]) -> None:
    SNAP_DIR.mkdir(parents=True, exist_ok=True)
    CONFIG_FILE.write_text(json.dumps(cfg, ensure_ascii=False, indent=2), encoding="utf-8")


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


def _detect_usb_udid() -> Optional[str]:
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
        usb_j = [d for d in devs_json if str(d.get("ConnectionType", "")).upper() == "USB"]
        return (usb_j[0] if usb_j else devs_json[0]).get("UniqueDeviceID")
    except Exception:
        return None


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

        # 1. 显式指定了 host
        if self.host_override and self.host_override.lower() != "usb":
            port = self.port_override or int(self.cfg.get("port", 8900))
            if not _http_status_reachable(self.host_override, port, timeout=1.8, api_token=self.api_token):
                raise RuntimeError(
                    f"无法连接指定手机地址 http://{self.host_override}:{port}（请确认手机 iAutoJS 已打开且处于同一局域网）。"
                )
            self.base_url = f"http://{self.host_override}:{port}"
            self.channel = f"wifi({self.host_override}:{port})"
            return self.base_url

        mode = str(self.cfg.get("mode", "auto")).lower()
        saved_wifi = str(self.cfg.get("wifiHost", "")).strip()
        remote_port = int(self.cfg.get("port", 8900))
        usb_port = int(self.cfg.get("usbLocalPort", 18900))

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

        # 4. 检测 USB 设备并临时拉起 usbmux forward（若默认 18900 被僵尸进程占死，自动切换空闲临时端口）
        udid = _detect_usb_udid()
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

    def capture_inspection(self, include_ocr: bool = False, save_files: bool = True) -> Dict[str, Any]:
        SNAP_DIR.mkdir(parents=True, exist_ok=True)
        st = self.get_status()
        nodes_res = self.request_json("GET", "/api/nodes?maxDepth=26&maxNodes=600", timeout=20)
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
            r"""(?:findImage|findAllImages|existsImage|waitImage|clickImage|clickImageRandom)\(\s*['"]([^'"]+)['"]"""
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
        res = self.request_json("POST", f"/api/fs/write-raw?path={q}", raw_bytes, timeout=30)
        if res.get("ok"):
            return res
        # 兼容旧版手机端无 /api/fs/write-raw 路由时平滑回退 Base64 接口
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
            raw = self.pull_binary_file(f"templates/{fname}")
            dest = images_dir / fname
            if dest.is_file() and dest.read_bytes() == raw:
                skipped.append(fname)
                continue
            dest.write_bytes(raw)
            downloaded.append(fname)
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

        dev_key = f"{st.get('bundleId', '')}:{st.get('pid', 0)}:{Path(project_folder).resolve()}"
        cache_all: Dict[str, Dict[str, str]] = {}
        if DEBUG_IMG_CACHE_FILE.is_file():
            try:
                cache_all = json.loads(DEBUG_IMG_CACHE_FILE.read_text(encoding="utf-8-sig"))
            except Exception:
                cache_all = {}
        known_hashes = cache_all.get(dev_key)
        # 仅对 Build 19+ 支持 incrementalImages 的新包启用增量免重传
        supports_inc = int(str(st.get("buildNumber", "0")) or "0") >= 19 if str(st.get("buildNumber", "")).isdigit() else False
        payload, cur_hashes = build_debug_payload(
            project_folder,
            cached_image_hashes=known_hashes if (supports_inc and isinstance(known_hashes, dict)) else None,
        )
        res = self.run_debug_project(payload, clear_logs_first=clear_logs_first)
        if res.get("ok") and supports_inc:
            SNAP_DIR.mkdir(parents=True, exist_ok=True)
            cache_all[dev_key] = cur_hashes
            DEBUG_IMG_CACHE_FILE.write_text(json.dumps(cache_all, ensure_ascii=False, indent=2), encoding="utf-8")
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
