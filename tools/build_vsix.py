#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
零外部依赖将 tools/vscode-iautojs 打包为标准 Open Packaging Conventions (.vsix) 扩展包
"""

import json
import zipfile
from pathlib import Path
from xml.sax.saxutils import escape as xml_escape

ROOT = Path(__file__).resolve().parent.parent
EXT_DIR = ROOT / "tools" / "vscode-iautojs"
DIST_DIR = ROOT / "dist"

CONTENT_TYPES_XML = """<?xml version="1.0" encoding="utf-8"?>
<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
  <Default Extension="json" ContentType="application/json"/>
  <Default Extension="js" ContentType="application/javascript"/>
  <Default Extension="svg" ContentType="image/svg+xml"/>
  <Default Extension="code-snippets" ContentType="application/json"/>
  <Default Extension="vsixmanifest" ContentType="text/xml"/>
</Types>
"""

MANIFEST_TEMPLATE = """<?xml version="1.0" encoding="utf-8"?>
<PackageManifest Version="2.0.0" xmlns="http://schemas.microsoft.com/developer/vsx-schema/2011" xmlns:d="http://schemas.microsoft.com/developer/vsx-schema-design/2011">
  <Metadata>
    <Identity Language="en-US" Id="{name}" Version="{version}" Publisher="{publisher}"/>
    <DisplayName>{displayName}</DisplayName>
    <Description xml:space="preserve">{description}</Description>
    <Tags>ios,automation,tiktok,iautojs</Tags>
    <Categories>Other,Snippets</Categories>
    <GalleryFlags>Public</GalleryFlags>
    <Properties>
      <Property Id="Microsoft.VisualStudio.Code.Engine" Value="{vscode_engine}"/>
      <Property Id="Microsoft.VisualStudio.Code.ExtensionDependencies" Value=""/>
      <Property Id="Microsoft.VisualStudio.Code.ExtensionPack" Value=""/>
      <Property Id="Microsoft.VisualStudio.Code.ExtensionKind" Value="workspace"/>
    </Properties>
  </Metadata>
  <Installation>
    <InstallationTarget Id="Microsoft.VisualStudio.Code"/>
  </Installation>
  <Dependencies/>
  <Assets>
    <Asset Type="Microsoft.VisualStudio.Code.Manifest" Path="extension/package.json" Addressable="true"/>
  </Assets>
</PackageManifest>
"""


def main() -> int:
    pkg = json.loads((EXT_DIR / "package.json").read_text(encoding="utf-8"))
    DIST_DIR.mkdir(parents=True, exist_ok=True)
    out_vsix = DIST_DIR / f"{pkg['name']}-{pkg['version']}.vsix"

    manifest = MANIFEST_TEMPLATE.format(
        name=xml_escape(str(pkg["name"])),
        version=xml_escape(str(pkg["version"])),
        publisher=xml_escape(str(pkg["publisher"])),
        displayName=xml_escape(str(pkg["displayName"])),
        description=xml_escape(str(pkg["description"])),
        vscode_engine=xml_escape(str(pkg["engines"]["vscode"])),
    )

    with zipfile.ZipFile(out_vsix, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        zf.writestr("[Content_Types].xml", CONTENT_TYPES_XML.strip())
        zf.writestr("extension.vsixmanifest", manifest.strip())
        # 内置写入当前框架真实绝对路径，确保用户在空白 VS Code 窗口或任意外部脚本文件夹下都能精准调用框架与 .venv Python
        zf.writestr(
            "extension/framework_location.json",
            json.dumps({"frameworkRoot": str(ROOT.resolve())}, ensure_ascii=False, indent=2),
        )
        for file_path in sorted(EXT_DIR.rglob("*")):
            if file_path.is_file() and file_path.name != "framework_location.json":
                rel = file_path.relative_to(EXT_DIR).as_posix()
                zf.write(file_path, f"extension/{rel}")

    print(f"Built VSIX: {out_vsix} ({out_vsix.stat().st_size} bytes)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
