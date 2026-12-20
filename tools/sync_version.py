#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
iAutoJS 单一真相源版本号同步器
从 ios/project.yml 读取 MARKETING_VERSION / CURRENT_PROJECT_VERSION，
一键同步至全仓库客户端、Rust、插件、工具与文档中的版本声明。
"""

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PROJECT_YML = ROOT / "ios" / "project.yml"


def read_canonical_version() -> tuple[str, str]:
    txt = PROJECT_YML.read_text(encoding="utf-8")
    mv = re.search(r'MARKETING_VERSION:\s*"([^"]+)"', txt)
    bv = re.search(r'CURRENT_PROJECT_VERSION:\s*"([^"]+)"', txt)
    if not mv or not bv:
        raise RuntimeError("未能从 ios/project.yml 提取 MARKETING_VERSION / CURRENT_PROJECT_VERSION")
    return mv.group(1), bv.group(1)


def replace_file_patterns(rel_path: str, rules: list[tuple[str, str]]) -> bool:
    p = ROOT / rel_path
    if not p.is_file():
        return False
    orig = p.read_text(encoding="utf-8")
    cur = orig
    for pat, repl in rules:
        cur = re.sub(pat, repl, cur)
    if cur != orig:
        p.write_text(cur, encoding="utf-8")
        print(f"  [UPDATED] {rel_path}")
        return True
    return False


def main() -> int:
    ver, build = read_canonical_version()
    print(f"以 ios/project.yml 为单一真相源同步全仓版本 -> v{ver} (Build {build})")
    changed = 0

    targets: list[tuple[str, list[tuple[str, str]]]] = [
        (
            "ios/TunnelProv/Info.plist",
            [
                (r"(<key>CFBundleShortVersionString</key>\s*<string>)[^<]+(</string>)", r"\g<1>$(MARKETING_VERSION)\g<2>"),
                (r"(<key>CFBundleVersion</key>\s*<string>)[^<]+(</string>)", r"\g<1>$(CURRENT_PROJECT_VERSION)\g<2>"),
            ],
        ),
        (
            "core-rust/Cargo.toml",
            [(r'(?m)^version\s*=\s*"[^"]+"', f'version = "{ver}"')],
        ),
        (
            "ios/iAutoJS/App/AppController.swift",
            [
                (r"iAutoJS v\d+\.\d+\.\d+ 应用核心协调器", f"iAutoJS v{ver} 应用核心协调器"),
                (r'(\["CFBundleShortVersionString"\] as\? String\) \?\? ")\d+\.\d+\.\d+(")', rf"\g<1>{ver}\g<2>"),
                (r'(\["CFBundleVersion"\] as\? String\) \?\? ")\d+(")', rf"\g<1>{build}\g<2>"),
            ],
        ),
        (
            "ios/iAutoJS/Engine/LocalServer.swift",
            [
                (r"iAutoJS Web Studio v\d+\.\d+\.\d+", f"iAutoJS Web Studio v{ver}"),
                (r"iAutoJS Studio Pro</title>", "iAutoJS Studio Pro</title>"),
                (r"iAutoJS Studio Pro v\d+\.\d+\.\d+", f"iAutoJS Studio Pro v{ver}"),
                (r'(<span class="badge">v)\d+\.\d+\.\d+(</span>)', rf"\g<1>{ver}\g<2>"),
            ],
        ),
        (
            "ios/iAutoJS/Engine/CloudAgent.swift",
            [(r'(\["CFBundleShortVersionString"\] as\? String\) \?\? ")\d+\.\d+\.\d+(")', rf"\g<1>{ver}\g<2>")],
        ),
        (
            "ios/iAutoJS/Engine/PackageStore.swift",
            [(r'("version":\s*")0\.7\.0(")', rf"\g<1>{ver}\g<2>")],
        ),
        (
            "types/iauto.d.ts",
            [(r"iAutoJS v\d+\.\d+\.\d+", f"iAutoJS v{ver}")],
        ),
        (
            "tools/win_activator/main.go",
            [(r"iAutoJS v\d+\.\d+\.\d+ Windows 一键装机激活", f"iAutoJS v{ver} Windows 一键装机激活")],
        ),
        (
            "tools/iauto_cli.py",
            [
                (r"iAutoJS v\d+\.\d+\.\d+", f"iAutoJS v{ver}"),
                (r"get\('appVersion', '\d+\.\d+\.\d+'\)", f"get('appVersion', '{ver}')"),
            ],
        ),
        (
            "tools/iauto_client.py",
            [(r"iAutoJS v\d+\.\d+\.\d+", f"iAutoJS v{ver}")],
        ),
        (
            "tools/iauto_mcp_server.py",
            [
                (r"iAutoJS v\d+\.\d+\.\d+", f"iAutoJS v{ver}"),
                (r'("version":\s*")\d+\.\d+\.\d+(")', rf"\g<1>{ver}\g<2>"),
            ],
        ),
        (
            "tools/iauto_signer.py",
            [(r"iAutoJS v\d+\.\d+\.\d+", f"iAutoJS v{ver}")],
        ),
        (
            "tools/oneclick_activator.py",
            [(r"iAutoJS v\d+\.\d+\.\d+", f"iAutoJS v{ver}")],
        ),
        (
            "tools/cloud_server_demo.py",
            [
                (r'("serverVersion":\s*")\d+\.\d+\.\d+(")', rf"\g<1>{ver}\g<2>"),
                (r'("appVersion"\) or ")\d+\.\d+\.\d+(")', rf"\g<1>{ver}\g<2>"),
                (r"iAutoJS v\d+\.\d+\.\d+", f"iAutoJS v{ver}"),
            ],
        ),
        (
            "tools/vscode-iautojs/package.json",
            [
                (r'("version":\s*")\d+\.\d+\.\d+(")', rf"\g<1>{ver}\g<2>"),
                (r"iAutoJS v\d+\.\d+\.\d+", f"iAutoJS v{ver}"),
            ],
        ),
        (
            "AGENTS.md",
            [(r"iAutoJS v\d+\.\d+\.\d+", f"iAutoJS v{ver}")],
        ),
        (
            ".clinerules",
            [(r"iAutoJS v\d+\.\d+\.\d+", f"iAutoJS v{ver}")],
        ),
        (
            ".cursorrules",
            [(r"iAutoJS v\d+\.\d+\.\d+", f"iAutoJS v{ver}")],
        ),
    ]

    for rel, rules in targets:
        if replace_file_patterns(rel, rules):
            changed += 1

    print(f"同步完成，共更新 {changed} 个文件。")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
