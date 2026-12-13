#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
iAutoJS 电脑端核心通信与编排客户端 (供 CLI / MCP Server / VS Code 插件共同调用)
支持：Wi-Fi 无线直连 & USB 自动端口转发双通道自动切换、本地 require 模块依赖自动同步、AI 高密度节点树摘要压缩。
"""

import json
import os
import re
import socket
import subprocess
import sys
import time
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

PROJECT_ROOT = Path(__file__).resolve().parent.parent
SNAP_DIR = PROJECT_ROOT / ".iauto"
CONFIG_FILE = SNAP_DIR / "connection.json"


def load_connection_config() -> Dict[str, Any]:
    if CONFIG_FILE.exists():
        try:
            return json.loads(CONFIG_FILE.read_text(encoding="utf-8"))
        except Exception:
            pass
    return {"mode": "auto", "wifiHost": "", "port": 8900, "usbLocalPort": 18900}


def save_connection_config(cfg: Dict[str, Any]) -> None:
    SNAP_DIR.mkdir(parents=True, exist_ok=True)
    CONFIG_FILE.write_text(json.dumps(cfg, ensure_ascii=False, indent=2), encoding="utf-8")


def _tcp_reachable(host: str, port: int, timeout: float = 0.8) -> bool:
    if not host:
        return False
    try:
        with socket.create_connection((host, port), timeout=timeout):
            return True
    except OSError:
        return False


def _detect_usb_udid() -> Optional[str]:
    try:
        res = subprocess.run(
            [sys.executable, "-m", "pymobiledevice3", "usbmux", "list"],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=6,
        )
        if res.returncode != 0:
            return None
        devs = json.loads(res.stdout or "[]")
        if not devs:
            return None
        usb = [d for d in devs if str(d.get("ConnectionType", "")).upper() == "USB"]
        return (usb[0] if usb else devs[0]).get("UniqueDeviceID")
    except Exception:
        return None


class IAutoClient:
    """自动管理 USB 转发或 Wi-Fi 直连的真机客户端"""

    def __init__(self, host_override: str = "", port_override: int = 0):
        self.cfg = load_connection_config()
        self.host_override = host_override or os.environ.get("IAUTO_HOST", "").strip()
        self.port_override = port_override or int(os.environ.get("IAUTO_PORT", "0") or 0)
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
            if not _tcp_reachable(self.host_override, port, timeout=1.5):
                raise RuntimeError(f"无法连接指定手机地址 http://{self.host_override}:{port}，请确认手机 iAutoJS 已打开且在同一局域网。")
            self.base_url = f"http://{self.host_override}:{port}"
            self.channel = f"wifi({self.host_override}:{port})"
            return self.base_url

        # 2. 若 mode == wifi 且已配 wifiHost
        mode = str(self.cfg.get("mode", "auto")).lower()
        saved_wifi = str(self.cfg.get("wifiHost", "")).strip()
        remote_port = int(self.cfg.get("port", 8900))
        usb_port = int(self.cfg.get("usbLocalPort", 18900))

        if mode == "wifi" and saved_wifi and _tcp_reachable(saved_wifi, remote_port, timeout=1.2):
            self.base_url = f"http://{saved_wifi}:{remote_port}"
            self.channel = f"wifi({saved_wifi}:{remote_port})"
            return self.base_url

        # 3. 复用已存在的本地 USB 转发端口
        if _tcp_reachable("127.0.0.1", usb_port, timeout=0.4):
            self.base_url = f"http://127.0.0.1:{usb_port}"
            self.channel = f"usb-existing(127.0.0.1:{usb_port})"
            self._remember_wifi_ip_quietly()
            return self.base_url

        # 4. 检测 USB 设备并临时拉起 usbmux forward
        udid = _detect_usb_udid()
        if udid:
            self._fwd_proc = subprocess.Popen(
                [sys.executable, "-m", "pymobiledevice3", "usbmux", "forward", "--udid", udid, str(usb_port), str(remote_port)],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            for _ in range(12):
                if _tcp_reachable("127.0.0.1", usb_port, timeout=0.4):
                    self.base_url = f"http://127.0.0.1:{usb_port}"
                    self.channel = f"usb({udid[:10]}... -> 127.0.0.1:{usb_port})"
                    self._remember_wifi_ip_quietly()
                    return self.base_url
                time.sleep(0.25)
            self.close()

        # 5. USB 未插线时，自动回退尝试上次记录的手机局域网 Wi-Fi IP
        if saved_wifi and _tcp_reachable(saved_wifi, remote_port, timeout=1.5):
            self.base_url = f"http://{saved_wifi}:{remote_port}"
            self.channel = f"wifi-fallback({saved_wifi}:{remote_port})"
            return self.base_url

        raise RuntimeError(
            "未检测到已连接手机！\n"
            "• 有线方式：请插上 USB 数据线并打开手机上的 iAutoJS；\n"
            "• 无线方式：请执行 `iauto connect <手机Wi-Fi_IP>` 绑定局域网地址。"
        )

    def _remember_wifi_ip_quietly(self) -> None:
        try:
            st = self.request_json("GET", "/api/status", timeout=3)
            ip = str(st.get("wifiIP", "")).strip()
            if ip and ip != "127.0.0.1" and ip != self.cfg.get("wifiHost"):
                self.cfg["wifiHost"] = ip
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

    def request_raw(self, method: str, path: str, body: Any = None, timeout: int = 25) -> Tuple[bytes, str]:
        self.connect()
        url = f"{self.base_url}{path}"
        data: Optional[bytes] = None
        headers: Dict[str, str] = {}
        if body is not None:
            if isinstance(body, (bytes, bytearray)):
                data = bytes(body)
            elif isinstance(body, str):
                data = body.encode("utf-8")
                headers["Content-Type"] = "text/plain; charset=utf-8"
            else:
                data = json.dumps(body, ensure_ascii=False).encode("utf-8")
                headers["Content-Type"] = "application/json; charset=utf-8"
        req = urllib.request.Request(url, data=data, headers=headers, method=method)
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.read(), resp.headers.get("Content-Type", "")

    def request_json(self, method: str, path: str, body: Any = None, timeout: int = 25) -> Dict[str, Any]:
        raw, _ = self.request_raw(method, path, body=body, timeout=timeout)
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
                "ios": st.get("systemVersion"),
                "widthPt": st.get("widthPt"),
                "heightPt": st.get("heightPt"),
                "driverActive": st.get("driverActive"),
                "foregroundApp": st.get("foregroundApp"),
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
        """扫描脚本中的 require('./xxx') 并将本地依赖模块自动上传至手机 data/modules/"""
        synced: List[str] = []
        visited = set()
        base_dir = entry_file.resolve().parent
        pattern = re.compile(r"""require\(\s*['"](\./[^'"]+)['"]\s*\)""")

        def _walk(file_path: Path) -> None:
            if not file_path.exists() or file_path in visited:
                return
            visited.add(file_path)
            text = file_path.read_text(encoding="utf-8")
            for match in pattern.findall(text):
                rel = match[2:]
                cand = (file_path.parent / rel).resolve()
                if not cand.exists() and not cand.suffix:
                    cand = cand.with_suffix(".js")
                if cand.exists():
                    rel_to_base = cand.relative_to(base_dir).as_posix() if cand.is_relative_to(base_dir) else cand.name
                    mod_code = cand.read_text(encoding="utf-8")
                    self.request_json(
                        "POST",
                        "/api/fs/write",
                        {"path": f"modules/{rel_to_base}", "content": mod_code},
                    )
                    synced.append(rel_to_base)
                    _walk(cand)

        _walk(entry_file.resolve())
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

    def pull_data_file(self, remote_rel_path: str) -> str:
        q = urllib.parse.quote(remote_rel_path)
        res = self.request_json("GET", f"/api/fs/read?path={q}")
        return str(res.get("content", ""))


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

        # 过滤既无文案也无 ID 的纯空白布局容器 Other / Group / Window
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
