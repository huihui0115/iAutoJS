#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
iAutoJS v0.8.0 多文件脚本工程脚手架、打包前静态体检、局域网直发载荷组装与 IAPKG2 认证加密脚本包打包器
打包后的脚本文件夹 build/<编号>/ 可直接放到任意 HTTP 服务器或本机 server_packages/<编号>/ 下，
供手机端 iAutoJS 输入编号一键下载运行（手机端无明文 JS，且不可查看或编辑打包脚本源码）。
"""

import base64
import datetime
import hashlib
import hmac
import json
import os
import re
import shutil
import subprocess
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

from cryptography.hazmat.primitives import padding as sym_padding
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes

PROJECT_ROOT = Path(__file__).resolve().parent.parent
TYPES_DTS_PATH = PROJECT_ROOT / "types" / "iauto.d.ts"
DEFAULT_SERVER_PACKAGES_DIR = PROJECT_ROOT / "server_packages"

BUNDLE_MAGIC_V2 = b"IAPKG2"
PBKDF2_ROUNDS = 12_000
IMAGE_EXTENSIONS = {".png", ".jpg", ".jpeg", ".webp"}

_REGEX_EXPR_KEYWORDS = {
    "return", "throw", "case", "delete", "void", "typeof",
    "instanceof", "in", "of", "new", "yield", "await", "else", "do",
}
_REGEX_CTRL_PAREN_KEYWORDS = {"if", "while", "for", "with", "switch", "catch"}
_REGEX_PRECEDING_PUNCT = set("([{:;,=?!&|^~*%<>")


def _derive_root_secret_bytes() -> bytes:
    mask = [
        0x5A, 0xA5, 0x3C, 0xC3, 0x7E, 0x81, 0x19, 0xE6,
        0x4B, 0xB4, 0x2D, 0xD2, 0x6F, 0x90, 0x08, 0xF7,
    ]
    obf = [
        0x13, 0xE4, 0x69, 0x97, 0x31, 0xDE, 0x53, 0xB5,
        0x14, 0xE4, 0x66, 0x95, 0x30, 0xC6, 0x3A, 0xA8,
        0x1B, 0xE0, 0x7D, 0x87, 0x21, 0xB3, 0x29, 0xD4,
        0x7D, 0xEB, 0x60, 0x93, 0x2C, 0xCF, 0x43, 0xC6,
    ]
    return bytes(obf[i] ^ mask[i & 15] for i in range(len(obf)))


def sanitize_package_code(raw_code: str) -> str:
    clean = str(raw_code or "").strip()
    if not clean or len(clean) > 48 or not re.match(r"^[A-Za-z0-9_-]+$", clean):
        raise ValueError(f"无效的脚本包编号 '{raw_code}'（仅允许字母、数字、下划线或连字符，如 1001）")
    return clean


def strip_js_comments_safe(code: str) -> str:
    """
    词法状态机级 JS 注释安全剥离器（1:1 严格保留源代码行号）：
    1. 完整支持双引号、单引号以及含嵌套 `${ ... }` 表达式栈的模板字符串 `` `...` ``；
    2. 精准区分后缀自增/自减 (`i++ / total` 为除法) 与二元加减 (`a + /re/.test(s)` 为正则)；
    3. 精准区分控制流圆括号 (`if (ok) /re/.test(s)` 为正则) 与普通调用圆括号 (`fn() / 2` 为除法)；
    4. 所有单行与多行注释剥离后严格保留原始换行符数量，确保真机异常行号与源码 100% 对齐！
    """
    n = len(code)
    out: List[str] = []
    i = 0

    # Token 类别: INIT | OP | KW_EXPR | KW_CTRL | IDENT | NUM | CLOSE_PAREN | CLOSE_CTRL_PAREN | CLOSE_OTHER | POSTFIX | LIT
    prev_kind = "INIT"
    # 圆括号栈: True 表示该 '(' 由 if/while/for/with/switch/catch 引导，闭合 ')' 后允许紧跟正则字面量
    paren_stack: List[bool] = []
    # 模板字符串嵌套栈: 记录进入 `${` 时当前外层普通 `{` 的深度，遇到匹配 `}` 时自动回到模板字符串扫描
    tpl_brace_stack: List[int] = []
    brace_depth = 0

    def can_start_regex() -> bool:
        return prev_kind in ("INIT", "OP", "KW_EXPR", "CLOSE_CTRL_PAREN")

    def scan_template_tail(pos: int) -> int:
        nonlocal prev_kind
        while pos < n:
            c = code[pos]
            if c == "\\" and (pos + 1) < n:
                out.append(c)
                out.append(code[pos + 1])
                pos += 2
                continue
            if c == "$" and (pos + 1) < n and code[pos + 1] == "{":
                out.append("${")
                tpl_brace_stack.append(brace_depth)
                prev_kind = "OP"
                return pos + 2
            out.append(c)
            pos += 1
            if c == "`":
                prev_kind = "LIT"
                return pos
        prev_kind = "LIT"
        return pos

    while i < n:
        ch = code[i]
        nxt = code[i + 1] if (i + 1) < n else ""

        # 0. 若当前位于模板字符串 `${ ... }` 插值内部且遇到配对闭合 '}'，立即回到外层模板字符串继续扫描
        if ch == "}" and tpl_brace_stack and brace_depth == tpl_brace_stack[-1]:
            tpl_brace_stack.pop()
            out.append("}")
            i = scan_template_tail(i + 1)
            continue

        # 1. 单行注释 //（剥离注释文本但保留行尾换行符，守恒行号）
        if ch == "/" and nxt == "/":
            i += 2
            while i < n and code[i] not in ("\n", "\r"):
                i += 1
            continue

        # 2. 多行注释 /* ... */（原样输出内部包含的换行符，非换行处补单个空格防粘连标识符）
        if ch == "/" and nxt == "*":
            i += 2
            newlines = 0
            while i < n:
                if code[i] == "\n":
                    newlines += 1
                if code[i] == "*" and (i + 1) < n and code[i + 1] == "/":
                    i += 2
                    break
                i += 1
            out.append("\n" * newlines if newlines > 0 else " ")
            continue

        # 3. 单引号 / 双引号字符串
        if ch in ('"', "'"):
            quote = ch
            out.append(ch)
            i += 1
            while i < n:
                c = code[i]
                out.append(c)
                if c == "\\" and (i + 1) < n:
                    out.append(code[i + 1])
                    i += 2
                    continue
                i += 1
                if c == quote:
                    break
            prev_kind = "LIT"
            continue

        # 4. 模板字符串 `...`（支持任意层 `${ ... }` 嵌套）
        if ch == "`":
            out.append(ch)
            i = scan_template_tail(i + 1)
            continue

        # 5. 正则表达式字面量 /.../flags（含 [...] 字符类保护）
        if ch == "/" and can_start_regex():
            out.append(ch)
            i += 1
            in_charset = False
            while i < n:
                c = code[i]
                out.append(c)
                if c == "\\" and (i + 1) < n:
                    out.append(code[i + 1])
                    i += 2
                    continue
                if c == "[":
                    in_charset = True
                elif c == "]" and in_charset:
                    in_charset = False
                elif c == "/" and not in_charset:
                    i += 1
                    while i < n and code[i].isalpha():
                        out.append(code[i])
                        i += 1
                    break
                elif c in ("\n", "\r"):
                    i += 1
                    break
                i += 1
            prev_kind = "LIT"
            continue

        # 6. 自增 ++ / 自减 -- 与二元 + / -
        if ch in ("+", "-"):
            if nxt == ch:
                out.append(ch + ch)
                i += 2
                # 若紧跟在操作数之后则为后缀 i++ / i--（其后 '/' 为除法）；否则为前缀 ++i（操作数尚未出现）
                if prev_kind in ("IDENT", "NUM", "CLOSE_PAREN", "CLOSE_OTHER", "LIT"):
                    prev_kind = "POSTFIX"
                else:
                    prev_kind = "OP"
                continue
            out.append(ch)
            i += 1
            prev_kind = "OP"
            continue

        # 7. 圆括号与花括号配对追踪
        if ch == "(":
            out.append(ch)
            paren_stack.append(prev_kind == "KW_CTRL")
            prev_kind = "OP"
            i += 1
            continue

        if ch == ")":
            out.append(ch)
            is_ctrl = paren_stack.pop() if paren_stack else False
            prev_kind = "CLOSE_CTRL_PAREN" if is_ctrl else "CLOSE_PAREN"
            i += 1
            continue

        if ch == "{":
            brace_depth += 1
            out.append(ch)
            prev_kind = "OP"
            i += 1
            continue

        if ch == "}":
            if brace_depth > 0:
                brace_depth -= 1
            out.append(ch)
            # 代码块闭合 '}' 后换行的新语句允许以正则开头，对象字面量闭合作为保守 OP/INIT 兼容语句起点正则
            prev_kind = "OP"
            i += 1
            continue

        if ch == "]":
            out.append(ch)
            prev_kind = "CLOSE_OTHER"
            i += 1
            continue

        # 8. 标识符与关键字
        if ch.isalpha() or ch in ("_", "$"):
            start = i
            while i < n and (code[i].isalnum() or code[i] in ("_", "$")):
                i += 1
            word = code[start:i]
            out.append(word)
            if word in _REGEX_EXPR_KEYWORDS:
                prev_kind = "KW_EXPR"
            elif word in _REGEX_CTRL_PAREN_KEYWORDS:
                prev_kind = "KW_CTRL"
            else:
                prev_kind = "IDENT"
            continue

        # 9. 数字字面量
        if ch.isdigit():
            start = i
            while i < n and (code[i].isalnum() or code[i] in (".", "_")):
                i += 1
            out.append(code[start:i])
            prev_kind = "NUM"
            continue

        # 10. 空白与其他标点运算符
        out.append(ch)
        if not ch.isspace():
            if ch in _REGEX_PRECEDING_PUNCT or ch == "/":
                prev_kind = "OP"
            else:
                prev_kind = "CLOSE_OTHER"
        i += 1

    stripped = "".join(out)
    # 仅去除每行尾部多余空白，严格保留所有空行与原始行号 1:1 映射！
    lines = [ln.rstrip() for ln in stripped.split("\n")]
    return "\n".join(lines)


def _derive_keys_v2(code: str, salt: bytes) -> Tuple[bytes, bytes]:
    pwd = _derive_root_secret_bytes() + f":{code}".encode("utf-8")
    dk = hashlib.pbkdf2_hmac("sha256", pwd, salt, PBKDF2_ROUNDS, dklen=64)
    return dk[:32], dk[32:]


def _compute_hmac_v2(mac_key: bytes, code: str, salt: bytes, iv: bytes, cipher: bytes) -> bytes:
    h = hmac.new(mac_key, digestmod=hashlib.sha256)
    h.update(BUNDLE_MAGIC_V2)
    h.update(code.encode("utf-8"))
    h.update(salt)
    h.update(iv)
    h.update(cipher)
    return h.digest()


def encrypt_bundle_iaenc(
    main_entry: str,
    modules: Dict[str, str],
    code: str,
    require_license: bool = False,
    license_server: str = "",
) -> bytes:
    """生成 IAPKG2 认证加密包：PBKDF2-SHA256(12000轮) + 16B随机Salt + AES-256-CBC(16B随机IV) + Encrypt-then-HMAC-SHA256"""
    safe_code = sanitize_package_code(code)
    body_obj: Dict[str, Any] = {
        "format": 2,
        "main": main_entry,
        "modules": modules,
        "requireLicense": bool(require_license),
    }
    if license_server:
        body_obj["licenseServer"] = str(license_server).strip()
    plain_bytes = json.dumps(body_obj, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    salt = os.urandom(16)
    iv = os.urandom(16)
    enc_key, mac_key = _derive_keys_v2(safe_code, salt)

    padder = sym_padding.PKCS7(128).padder()
    padded = padder.update(plain_bytes) + padder.finalize()
    encryptor = Cipher(algorithms.AES(enc_key), modes.CBC(iv)).encryptor()
    cipher_bytes = encryptor.update(padded) + encryptor.finalize()
    tag = _compute_hmac_v2(mac_key, safe_code, salt, iv, cipher_bytes)
    return BUNDLE_MAGIC_V2 + salt + iv + tag + cipher_bytes


def _verify_bundle_iaenc_internal(data: bytes, code: str) -> Tuple[str, Dict[str, str]]:
    safe_code = sanitize_package_code(code)
    if len(data) <= 70 or data[:6] != BUNDLE_MAGIC_V2:
        raise ValueError("无效的 IAPKG2 文件头")
    salt = data[6:22]
    iv = data[22:38]
    tag = data[38:70]
    cipher_bytes = data[70:]
    if len(cipher_bytes) % 16 != 0:
        raise ValueError("密文块长度非法")
    enc_key, mac_key = _derive_keys_v2(safe_code, salt)
    expected_tag = _compute_hmac_v2(mac_key, safe_code, salt, iv, cipher_bytes)
    if not hmac.compare_digest(tag, expected_tag):
        raise ValueError("bundle.iaenc HMAC 完整性校验失败（文件已被篡改或编号不匹配）")
    decryptor = Cipher(algorithms.AES(enc_key), modes.CBC(iv)).decryptor()
    padded = decryptor.update(cipher_bytes) + decryptor.finalize()
    unpadder = sym_padding.PKCS7(128).unpadder()
    plain_bytes = unpadder.update(padded) + unpadder.finalize()
    obj = json.loads(plain_bytes.decode("utf-8"))
    modules = obj.get("modules")
    if not isinstance(modules, dict) or not modules:
        raise ValueError("bundle.iaenc 模块为空")
    return str(obj.get("main") or "src/main.js"), modules


def init_project_folder(
    folder_path: Path,
    code: str = "1001",
    name: Optional[str] = None,
) -> Dict[str, Any]:
    """
    载入或初始化一个脚本工程文件夹：
    若文件夹为空或缺少标准目录结构，自动创建：
    - project.json  (工程配置与服务器下载编号)
    - src/          (多 JS 代码模块目录：main.js + tasks/ + utils/)
    - images/       (找图小图 PNG 存放目录)
    - ui/ui.json    (手机端可视化参数设置界面定义)
    - jsconfig.json (VS Code 全量 API 中文智能提示关联)
    已存在的文件绝不覆盖！
    """
    folder = Path(folder_path).resolve()
    folder.mkdir(parents=True, exist_ok=True)
    safe_code = sanitize_package_code(code)
    proj_name = (name or folder.name or f"脚本工程_{safe_code}").strip()

    created_files: List[str] = []

    src_dir = folder / "src"
    tasks_dir = src_dir / "tasks"
    utils_dir = src_dir / "utils"
    images_dir = folder / "images"
    ui_dir = folder / "ui"

    for d in (src_dir, tasks_dir, utils_dir, images_dir, ui_dir):
        d.mkdir(parents=True, exist_ok=True)

    proj_json_path = folder / "project.json"
    if not proj_json_path.exists():
        proj_meta = {
            "code": safe_code,
            "name": proj_name,
            "version": "1.0.0",
            "description": "多文件模块化 iOS 自动化脚本工程",
            "main": "src/main.js",
            "requireLicense": False,
        }
        proj_json_path.write_text(json.dumps(proj_meta, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        created_files.append("project.json")

    ui_json_path = ui_dir / "ui.json"
    if not ui_json_path.exists() and not (folder / "ui.json").exists():
        default_ui = {
            "title": f"{proj_name} 参数设置",
            "subtitle": "支持多标签分组、滑块与多套预设方案切换，点击『保存配置并立即启动』生效",
            "tabs": [
                {
                    "title": "基础任务",
                    "items": [
                        {
                            "type": "segmented",
                            "key": "mode",
                            "label": "运行模式",
                            "options": ["智能养号", "精准截流", "视频发布"],
                            "default": "智能养号",
                        },
                        {
                            "type": "select",
                            "key": "country",
                            "label": "目标代理国家",
                            "options": ["US", "GB", "JP", "DE", "SG"],
                            "default": "US",
                        },
                        {
                            "type": "slider",
                            "key": "maxCount",
                            "label": "单轮刷视频条数",
                            "default": 25,
                            "min": 5,
                            "max": 300,
                            "step": 5,
                            "unit": "条",
                        },
                        {
                            "type": "slider",
                            "key": "likePercent",
                            "label": "随机点赞概率",
                            "default": 15,
                            "min": 0,
                            "max": 100,
                            "step": 5,
                            "unit": "%",
                        },
                        {
                            "type": "multiselect",
                            "key": "actions",
                            "label": "随机互动组合",
                            "options": ["点赞", "收藏", "看评论", "随机关注"],
                            "default": ["点赞", "看评论"],
                        },
                    ],
                },
                {
                    "title": "话术与环境",
                    "items": [
                        {
                            "type": "switch",
                            "key": "autoVpn",
                            "label": "未开 VPN 时自动连接 VPN",
                            "default": True,
                        },
                        {
                            "type": "switch",
                            "key": "launchTikTok",
                            "label": "自检完成后自动启动 TikTok",
                            "default": False,
                        },
                        {
                            "type": "text",
                            "key": "keyword",
                            "label": "搜索关键词",
                            "default": "fitness",
                            "placeholder": "留空则直接刷推荐流",
                        },
                        {
                            "type": "textarea",
                            "key": "commentTpl",
                            "label": "随机评论 Spintax 话术",
                            "default": "{Awesome|Great|Nice} {video|clip}! {🔥|❤️|👏}",
                        },
                    ],
                },
            ],
        }
        ui_json_path.write_text(json.dumps(default_ui, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        created_files.append("ui/ui.json")

    # 若工程中还没有任何 .js 文件，自动生成清晰的多文件拆分模板
    existing_js = [p for p in folder.rglob("*.js") if "build" not in p.parts and "node_modules" not in p.parts]
    if not existing_js:
        main_js = src_dir / "main.js"
        env_js = utils_dir / "env.js"
        task_js = tasks_dir / "warmup.js"

        main_js.write_text(
            """// 主入口文件：负责读取手机 UI 界面参数并串联各个业务子模块
const { prepareDeviceEnv } = require("./utils/env");
const { runWarmupTask } = require("./tasks/warmup");

// 1. 读取用户在手机参数界面 (ui/ui.json) 填写的配置
const cfg = ui.getConfig();
toast("脚本已启动 · 机型: " + getDeviceModel());
log("[Main] 当前运行配置:", JSON.stringify(cfg));

// 2. 执行环境、保活与 VPN 检查
prepareDeviceEnv(cfg);

// 3. 执行主业务模块
runWarmupTask(cfg);
""",
            encoding="utf-8",
        )

        env_js.write_text(
            """// 环境检查与防杀后台子模块 (src/utils/env.js)
exports.prepareDeviceEnv = function (cfg) {
  // 开启苹果 7 双重防杀后台保活
  keepAlive({ audio: true, location: true });
  setOcrLang(["en-US"]);
  setOcrMode("fast");

  log("[Env] 手机型号:", getDeviceModel(), "| 剩余空间:", device.freeDiskMB(), "MB");
  log("[Env] 当前前台包名:", currentApp(), "| VPN 状态:", isVpnActive());

  if (cfg.autoVpn && !isVpnActive()) {
    toast("检测到 VPN 未连接，正在自动开启 VPN...");
    vpnOn();
  }
};
""",
            encoding="utf-8",
        )

        task_js.write_text(
            """// 核心自动化业务子模块 (src/tasks/warmup.js)
exports.runWarmupTask = function (cfg) {
  tiktok.autoGuard();

  // 启动一个后台子线程并发执行状态监控或素材预准备
  const bgWorker = threads.start(function () {
    threads.setShared("workerStartedAt", Date.now());
    log("[子线程] 后台并发工作线程已就绪");
  });
  if (bgWorker) bgWorker.join(1500);

  if (!cfg.launchTikTok) {
    toast("多模块工程调通！(可在 UI 参数中开启自动启动 TikTok)");
    return;
  }

  ensureCountry(cfg.country || "US");
  startApp("tiktok", 3500);

  const total = Math.max(1, Number(cfg.maxCount ?? 20));
  for (let i = 1; i <= total && !isStopped(); i++) {
    toast("正在刷第 " + i + "/" + total + " 条视频");
    tiktok.watch(6, 14);
    const likeProb = Number(cfg.likePercent ?? 15) / 100.0;
    if (chance(Math.max(0, Math.min(1, likeProb)))) {
      tiktok.like();
    }
    const beforeFp = capturePageFingerprint();
    tiktok.next();

    // 基于滑屏前指纹检测 30 秒内页面是否有变化，防黑屏卡死
    if (!waitPageChangeSince(beforeFp, 30000)) {
      toast("页面 30 秒无变化，正在重启 TikTok！");
      restartApp("tiktok", 3500);
    }
  }
  toast("全部任务执行完成！");
};
""",
            encoding="utf-8",
        )
        created_files.extend(["src/main.js", "src/utils/env.js", "src/tasks/warmup.js"])

    img_readme = images_dir / "README.txt"
    if not any(images_dir.iterdir()):
        img_readme.write_text(
            "将找图用的 .png 小图放入此 images/ 文件夹中。\n"
            "在任意 JS 代码中可直接写：\n"
            "  clickImageRandom('like_btn.png', 3000);\n"
            "打包脚本时，此目录下的图片会自动随包封装。\n",
            encoding="utf-8",
        )
        created_files.append("images/README.txt")

    jsconfig_path = folder / "jsconfig.json"
    if not jsconfig_path.exists():
        dts_posix = TYPES_DTS_PATH.as_posix()
        jscfg = {
            "compilerOptions": {
                "target": "ES2021",
                "module": "commonjs",
                "checkJs": False,
                "allowJs": True,
            },
            "include": ["src/**/*.js", "*.js", dts_posix],
            "exclude": ["build", "node_modules"],
        }
        jsconfig_path.write_text(json.dumps(jscfg, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        created_files.append("jsconfig.json")

    proj_data = json.loads(proj_json_path.read_text(encoding="utf-8-sig"))
    return {
        "folder": str(folder),
        "project": proj_data,
        "createdFiles": created_files,
    }


def _collect_project_assets(folder_path: Path) -> Tuple[Dict[str, Any], Dict[str, Any], Dict[str, str], Dict[str, Path]]:
    folder = Path(folder_path).resolve()
    proj_file = folder / "project.json"
    if not proj_file.is_file():
        raise FileNotFoundError(f"未找到工程配置文件: {proj_file}（请先载入或初始化工程文件夹）")

    proj = json.loads(proj_file.read_text(encoding="utf-8-sig"))
    code = sanitize_package_code(proj.get("code", "1001"))
    proj["code"] = code
    main_rel = str(proj.get("main") or "src/main.js").replace("\\", "/").lstrip("./")
    proj["main"] = main_rel

    # 读取 ui/ui.json 或根目录 ui.json（兼容 Windows 记事本 UTF-8 BOM）
    ui_obj: Dict[str, Any] = {"title": proj.get("name", f"脚本 #{code}"), "items": []}
    for ui_cand in (folder / "ui" / "ui.json", folder / "ui.json"):
        if ui_cand.is_file():
            ui_obj = json.loads(ui_cand.read_text(encoding="utf-8-sig"))
            break

    # 收集工程内所有业务 .js 模块（排除 build / dist / node_modules / .git 与常见开发配置/测试脚本）
    excluded_roots = {"build", "dist", "node_modules", ".git", ".iauto", ".vscode"}
    modules: Dict[str, str] = {}
    for js_file in sorted(folder.rglob("*.js")):
        rel_parts = js_file.relative_to(folder).parts
        if any(p in excluded_roots for p in rel_parts):
            continue
        low_name = js_file.name.lower()
        if len(rel_parts) == 1 and (low_name.endswith(".config.js") or low_name.endswith(".test.js") or low_name.endswith(".spec.js")):
            continue
        rel_posix = js_file.relative_to(folder).as_posix()
        modules[rel_posix] = js_file.read_text(encoding="utf-8-sig")

    if not modules:
        raise ValueError(f"工程文件夹 {folder} 中没有任何 .js 代码文件")
    if main_rel not in modules:
        if f"src/{main_rel}" in modules:
            proj["main"] = f"src/{main_rel}"
        else:
            raise FileNotFoundError(f"工程未找到入口 JS 文件 '{main_rel}'（现有模块: {list(modules.keys())}）")

    # 收集 images/ 下的所有图片资源
    image_files: Dict[str, Path] = {}
    images_dir = folder / "images"
    if images_dir.is_dir():
        for img_p in sorted(images_dir.rglob("*")):
            if img_p.is_file() and img_p.suffix.lower() in IMAGE_EXTENSIONS:
                rel_img = "images/" + img_p.relative_to(images_dir).as_posix()
                image_files[rel_img] = img_p

    return proj, ui_obj, modules, image_files


def extract_default_ui_config(ui_obj: Dict[str, Any]) -> Dict[str, Any]:
    cfg: Dict[str, Any] = {}
    all_items: List[Any] = []
    if isinstance(ui_obj.get("tabs"), list) and ui_obj["tabs"]:
        for tab in ui_obj["tabs"]:
            if isinstance(tab, dict) and isinstance(tab.get("items"), list):
                all_items.extend(tab["items"])
    if isinstance(ui_obj.get("items"), list) and ui_obj["items"]:
        all_items.extend(ui_obj["items"])

    for item in all_items:
        if not isinstance(item, dict):
            continue
        ftype = str(item.get("type") or "text").lower()
        key = str(item.get("key") or "").strip()
        if not key or ftype in ("label", "section"):
            continue
        if "default" in item:
            cfg[key] = item["default"]
        elif ftype == "switch":
            cfg[key] = False
        elif ftype in ("number", "slider"):
            cfg[key] = item.get("min", 0)
        elif ftype in ("select", "segmented"):
            opts = item.get("options") or []
            cfg[key] = opts[0] if opts else ""
        elif ftype == "multiselect":
            cfg[key] = []
        else:
            cfg[key] = ""
    return cfg


def build_debug_payload(
    folder_path: Path,
    cached_image_hashes: Optional[Dict[str, str]] = None,
) -> Tuple[Dict[str, Any], Dict[str, str]]:
    """
    组装开发期局域网/USB 直发手机内存运行的载荷（多 JS + images + ui 默认参数）。
    若提供 cached_image_hashes，仅对新增或内容变更的小图编码 Base64，实现毫秒级增量热推！
    """
    folder = Path(folder_path).resolve()
    proj, ui_obj, modules, image_files = _collect_project_assets(folder)
    ui_cfg = extract_default_ui_config(ui_obj)

    dbg_cfg_file = folder / "debug_config.json"
    if dbg_cfg_file.is_file():
        try:
            ui_cfg.update(json.loads(dbg_cfg_file.read_text(encoding="utf-8-sig")))
        except Exception:
            pass

    images_b64: Dict[str, str] = {}
    current_hashes: Dict[str, str] = {}
    incremental = cached_image_hashes is not None
    for rel_img, img_p in image_files.items():
        raw_bytes = img_p.read_bytes()
        digest = hashlib.sha256(raw_bytes).hexdigest()
        current_hashes[rel_img] = digest
        if incremental and cached_image_hashes.get(rel_img) == digest:
            continue
        images_b64[rel_img] = base64.b64encode(raw_bytes).decode("ascii")

    payload: Dict[str, Any] = {
        "project": proj,
        "modules": modules,
        "imagesBase64": images_b64,
        "uiConfig": ui_cfg,
        "incrementalImages": incremental,
        "expectedImages": list(current_hashes.keys()),
    }
    return payload, current_hashes


def pack_project_folder(
    folder_path: Path,
    out_root: Optional[Path] = None,
    sync_to_local_server: bool = True,
) -> Dict[str, Any]:
    """
    将多文件工程打包为可放到服务器供手机输编号下载的加密脚本文件夹：
      <folder>/build/<编号>/
        ├── manifest.json
        ├── ui.json
        ├── bundle.iaenc   (所有 JS 模块剥离注释后合并并经 IAPKG1 SHA256 流加密，无明文源码)
        └── images/...
    """
    folder = Path(folder_path).resolve()
    proj, ui_obj, raw_modules, image_files = _collect_project_assets(folder)
    code = proj["code"]
    main_entry = proj["main"]

    req_license = bool(proj.get("requireLicense", False))
    lic_server = str(proj.get("licenseServer") or "").strip()
    compact_modules = {k: strip_js_comments_safe(v) for k, v in raw_modules.items()}
    encrypted_bytes = encrypt_bundle_iaenc(
        main_entry=main_entry,
        modules=compact_modules,
        code=code,
        require_license=req_license,
        license_server=lic_server,
    )

    # 原地自校验 IAPKG2 认证加密与防篡改验签，确保 100% 无损一致
    dec_main, dec_mods = _verify_bundle_iaenc_internal(encrypted_bytes, code=code)
    if dec_main != main_entry or set(dec_mods.keys()) != set(compact_modules.keys()):
        raise RuntimeError("bundle.iaenc 打包自校验未通过")

    target_root = Path(out_root).resolve() if out_root else (folder / "build")
    target_root.mkdir(parents=True, exist_ok=True)
    pkg_out_dir = target_root / code
    staging_dir = target_root / f".{code}.staging.{os.getpid()}"
    if staging_dir.exists():
        shutil.rmtree(staging_dir)
    staging_dir.mkdir(parents=True, exist_ok=True)

    file_list: List[str] = ["ui.json", "bundle.iaenc"]
    file_hashes: Dict[str, str] = {}
    (staging_dir / "bundle.iaenc").write_bytes(encrypted_bytes)
    file_hashes["bundle.iaenc"] = hashlib.sha256(encrypted_bytes).hexdigest()
    ui_bytes = (json.dumps(ui_obj, ensure_ascii=False, indent=2) + "\n").encode("utf-8")
    (staging_dir / "ui.json").write_bytes(ui_bytes)
    file_hashes["ui.json"] = hashlib.sha256(ui_bytes).hexdigest()

    for rel_img, src_img_path in image_files.items():
        dest_img = staging_dir / rel_img
        dest_img.parent.mkdir(parents=True, exist_ok=True)
        raw_img = src_img_path.read_bytes()
        dest_img.write_bytes(raw_img)
        file_list.append(rel_img)
        file_hashes[rel_img] = hashlib.sha256(raw_img).hexdigest()

    now_str = datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    manifest: Dict[str, Any] = {
        "formatVersion": 2,
        "code": code,
        "name": str(proj.get("name") or f"脚本 #{code}"),
        "version": str(proj.get("version") or "1.0.0"),
        "fileHashes": file_hashes,
        "description": str(proj.get("description") or ""),
        "main": main_entry,
        "files": file_list,
        "updatedAt": now_str,
        "requireLicense": req_license,
    }
    if lic_server:
        manifest["licenseServer"] = lic_server
    (staging_dir / "manifest.json").write_text(
        json.dumps(manifest, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
    )
    # 原子替换输出目录：确保中途出错绝不破坏原有可下载的旧版包
    backup_out = target_root / f".{code}.bak.{os.getpid()}"
    if backup_out.exists():
        shutil.rmtree(backup_out)
    try:
        if pkg_out_dir.exists():
            pkg_out_dir.rename(backup_out)
        staging_dir.rename(pkg_out_dir)
        if backup_out.exists():
            shutil.rmtree(backup_out)
    except Exception:
        if not pkg_out_dir.exists() and backup_out.exists():
            backup_out.rename(pkg_out_dir)
        if staging_dir.exists():
            shutil.rmtree(staging_dir)
        raise

    server_copy_dir = ""
    if sync_to_local_server:
        DEFAULT_SERVER_PACKAGES_DIR.mkdir(parents=True, exist_ok=True)
        srv_dest = DEFAULT_SERVER_PACKAGES_DIR / code
        if srv_dest.resolve() != pkg_out_dir.resolve():
            srv_stage = DEFAULT_SERVER_PACKAGES_DIR / f".{code}.staging.{os.getpid()}"
            if srv_stage.exists():
                shutil.rmtree(srv_stage)
            shutil.copytree(pkg_out_dir, srv_stage)
            if srv_dest.exists():
                shutil.rmtree(srv_dest)
            srv_stage.rename(srv_dest)
        server_copy_dir = str(srv_dest)

    return {
        "ok": True,
        "code": code,
        "name": manifest["name"],
        "version": manifest["version"],
        "moduleCount": len(compact_modules),
        "imageCount": len(image_files),
        "bundleBytes": len(encrypted_bytes),
        "outputDir": str(pkg_out_dir),
        "serverCopyDir": server_copy_dir,
        "manifest": manifest,
    }


def build_install_payload_from_dir(folder_or_packed_dir: Path) -> Dict[str, Any]:
    """从工程文件夹（自动先打包）或已打包的 build/<编号>/ 文件夹构造手机局域网安装载荷"""
    target = Path(folder_or_packed_dir).resolve()
    if (target / "project.json").is_file() and not (target / "bundle.iaenc").is_file():
        pack_res = pack_project_folder(target)
        packed_dir = Path(pack_res["outputDir"])
    elif (target / "manifest.json").is_file() and (target / "bundle.iaenc").is_file():
        packed_dir = target
    else:
        raise FileNotFoundError(f"目录 {target} 既不是有效脚本工程（缺 project.json）也不是已打包脚本文件夹（缺 bundle.iaenc）")

    manifest = json.loads((packed_dir / "manifest.json").read_text(encoding="utf-8-sig"))
    code = sanitize_package_code(manifest["code"])
    bundle_b64 = base64.b64encode((packed_dir / "bundle.iaenc").read_bytes()).decode("ascii")
    ui_text = (packed_dir / "ui.json").read_text(encoding="utf-8-sig") if (packed_dir / "ui.json").is_file() else "{}"

    images_b64: Dict[str, str] = {}
    img_root = packed_dir / "images"
    if img_root.is_dir():
        for p in sorted(img_root.rglob("*")):
            if p.is_file() and p.suffix.lower() in IMAGE_EXTENSIONS:
                rel = "images/" + p.relative_to(img_root).as_posix()
                images_b64[rel] = base64.b64encode(p.read_bytes()).decode("ascii")

    return {
        "code": code,
        "manifest": manifest,
        "uiJsonText": ui_text,
        "bundleBase64": bundle_b64,
        "imagesBase64": images_b64,
    }


def check_project_folder(folder_path: Path) -> Dict[str, Any]:
    """
    打包前静态工程体检器：
    1. 校验 project.json / ui.json 格式与 JS 模块是否存在语法错误（若环境含 node）；
    2. 校验代码中读取的 cfg.* / ui.get(...) 参数键是否已在 ui.json 中声明；
    3. 校验 findImage / clickImage / humanTap / solveSlider 引用的小图是否存在于 images/；
    4. 预警 require(...) 缺失模块与 threads.start() 疑似闭包捕获外部变量风险。
    """
    folder = Path(folder_path).resolve()
    proj, ui_obj, modules, image_files = _collect_project_assets(folder)
    errors: List[str] = []
    warnings: List[str] = []

    ui_defaults = extract_default_ui_config(ui_obj)
    ui_keys = set(ui_defaults.keys())
    img_names_lower = {k.lower() for k in image_files.keys()}
    img_basenames_lower = {Path(k).name.lower() for k in image_files.keys()}
    mod_keys_lower = {k.lower() for k in modules.keys()}

    cfg_read_re = re.compile(r"\bcfg\.([A-Za-z_][A-Za-z0-9_]*)\b")
    ui_get_re = re.compile(r"""\bui\.get\(\s*['"]([A-Za-z_][A-Za-z0-9_]*)['"]""")
    img_ref_re = re.compile(
        r"""(?:findImage|findAllImages|existsImage|waitImage|clickImage|clickImageRandom|humanTap|solveSlider)\(\s*['"]([^'"]+\.(?:png|jpg|jpeg|webp))['"]""",
        re.IGNORECASE,
    )
    req_re = re.compile(r"""\brequire\(\s*['"]((?:\./|\.\./)[^'"]+)['"]\s*\)""")
    thread_fn_re = re.compile(r"\bthreads\.start\(\s*(?:async\s+)?(?:function\b[^(]*\(([^)]*)\)|\(([^)]*)\)\s*=>)")

    node_bin = shutil.which("node")
    for rel_js, content in modules.items():
        if node_bin:
            chk = subprocess.run(
                [node_bin, "--check", str(folder / rel_js)],
                capture_output=True,
                text=True,
                encoding="utf-8",
                errors="replace",
                timeout=8,
            )
            if chk.returncode != 0:
                lines_err = (chk.stderr or chk.stdout or "").strip().splitlines()
                first_err = lines_err[0] if lines_err else f"exit={chk.returncode}"
                errors.append(f"[语法错误] {rel_js}: {first_err}")

        clean = strip_js_comments_safe(content)

        # 检查 ui 参数键是否拼错
        for k in sorted(set(cfg_read_re.findall(clean)) | set(ui_get_re.findall(clean))):
            if ui_keys and k not in ui_keys:
                warnings.append(f"[UI参数未声明] {rel_js} 读取了 '{k}'，但 ui.json 仅定义了: {', '.join(sorted(ui_keys))}")

        # 检查图片引用是否存在
        for img_ref in sorted(set(img_ref_re.findall(clean))):
            norm_img = img_ref.replace("\\", "/").lstrip("./").lower()
            base_img = Path(norm_img).name
            if (
                norm_img not in img_names_lower
                and f"images/{norm_img}" not in img_names_lower
                and base_img not in img_basenames_lower
            ):
                warnings.append(f"[缺少小图] {rel_js} 引用了 '{img_ref}'，但工程 images/ 目录下未找到该文件")

        # 检查相对 require 是否能找到对应模块
        caller_dir = Path(rel_js).parent
        for req_target in sorted(set(req_re.findall(clean))):
            cand_raw = (caller_dir / req_target).as_posix()
            parts: List[str] = []
            for p in cand_raw.split("/"):
                if p in ("", "."):
                    continue
                if p == "..":
                    if parts:
                        parts.pop()
                    continue
                parts.append(p)
            norm_mod = "/".join(parts)
            cands = [norm_mod, f"{norm_mod}.js", f"{norm_mod}/index.js"]
            if not any(c.lower() in mod_keys_lower for c in cands) and not any((folder / c).is_file() for c in cands):
                errors.append(f"[缺少模块] {rel_js} 中 require('{req_target}') 找不到目标文件")

        # 预警 threads.start 函数体内部疑似无参引用外部 cfg（仅检查对应函数体大括号范围，零误报）
        for m in thread_fn_re.finditer(clean):
            params_txt = (m.group(1) or m.group(2) or "").strip()
            if params_txt:
                continue
            brace_pos = clean.find("{", m.end())
            if brace_pos < 0 or brace_pos - m.end() > 16:
                continue
            depth = 0
            end_pos = brace_pos
            for idx in range(brace_pos, min(len(clean), brace_pos + 1200)):
                ch = clean[idx]
                if ch == "{":
                    depth += 1
                elif ch == "}":
                    depth -= 1
                    if depth == 0:
                        end_pos = idx
                        break
            body_txt = clean[brace_pos : end_pos + 1]
            if re.search(r"\bcfg\.", body_txt):
                warnings.append(
                    f"[多线程闭包提醒] {rel_js} 中 threads.start() 内部似乎直接使用了外部变量 cfg，请改用 threads.start((data) => {{ ... }}, cfg) 显式传参！"
                )

    return {
        "ok": len(errors) == 0,
        "code": proj["code"],
        "name": proj.get("name", ""),
        "moduleCount": len(modules),
        "imageCount": len(image_files),
        "uiKeyCount": len(ui_keys),
        "errors": errors,
        "warnings": warnings,
    }
