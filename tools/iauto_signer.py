#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
iAutoJS v0.5.0 Windows 全权限双重签名与真机一键安装激活引擎
解决 Sideloadly 默认剥离 NetworkExtension (PacketTunnel) 权限的问题：
1. 自动生成本地私钥与 CSR 证书请求文件 (`certs/iauto_dev.csr`)，无需 Mac 钥匙串；
2. 自动将苹果后台下载的 `development.cer` 与本地私钥合成为标准 `.p12` 证书（也支持直接放入现成 `.p12`）；
3. 自动解析 `certs/` 目录下的主包与 `.TunnelProv` 插件 `.mobileprovision` 描述文件，校验 `get-task-allow` 与 `packet-tunnel-provider` 权限；
4. 调用 `zsign` 多描述文件原生匹配模式精准签名 `TunnelProv.appex` 与 `iAutoJS.app`，输出 `dist/iAutoJS-signed.ipa`；
5. 自动通过 USB 安装至 iPhone 并无缝衔接一键激活 + 写入单包离线自激活凭证！
"""

import argparse
import asyncio
import datetime
import plistlib
import shutil
import subprocess
import sys
from pathlib import Path
from typing import Any, Dict, Tuple

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import rsa
from cryptography.hazmat.primitives.serialization import pkcs12
from cryptography.x509.oid import NameOID

PROJECT_ROOT = Path(__file__).resolve().parent.parent
CERTS_DIR = PROJECT_ROOT / "certs"
DIST_DIR = PROJECT_ROOT / "dist"

DEFAULT_KEY_FILE = CERTS_DIR / "iauto_dev.key"
DEFAULT_CSR_FILE = CERTS_DIR / "iauto_dev.csr"
DEFAULT_P12_FILE = CERTS_DIR / "iauto_dev.p12"
DEFAULT_P12_PASS = "123456"


def ensure_csr_and_key(force_new: bool = False) -> Tuple[Path, Path]:
    """生成 2048-bit RSA 私钥与苹果开发者标准 CSR 文件"""
    CERTS_DIR.mkdir(parents=True, exist_ok=True)
    if DEFAULT_KEY_FILE.is_file() and not force_new:
        private_key = serialization.load_pem_private_key(DEFAULT_KEY_FILE.read_bytes(), password=None)
    else:
        private_key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
        pem_key = private_key.private_bytes(
            encoding=serialization.Encoding.PEM,
            format=serialization.PrivateFormat.TraditionalOpenSSL,
            encryption_algorithm=serialization.NoEncryption(),
        )
        DEFAULT_KEY_FILE.write_bytes(pem_key)

    csr = (
        x509.CertificateSigningRequestBuilder()
        .subject_name(
            x509.Name(
                [
                    x509.NameAttribute(NameOID.COUNTRY_NAME, "CN"),
                    x509.NameAttribute(NameOID.COMMON_NAME, "iAutoJS Developer"),
                    x509.NameAttribute(NameOID.EMAIL_ADDRESS, "dev@iautojs.local"),
                ]
            )
        )
        .sign(private_key, hashes.SHA256())
    )
    DEFAULT_CSR_FILE.write_bytes(csr.public_bytes(serialization.Encoding.PEM))
    return DEFAULT_KEY_FILE, DEFAULT_CSR_FILE


def resolve_or_build_p12(p12_pass_hint: str = "") -> Tuple[Path, str]:
    """优先从 .cer + iauto_dev.key 自动合成最新 .p12；若已有现成 .p12 亦可直接使用"""
    CERTS_DIR.mkdir(parents=True, exist_ok=True)
    cer_files = sorted(CERTS_DIR.glob("*.cer"), key=lambda p: p.stat().st_mtime, reverse=True)

    if cer_files and DEFAULT_KEY_FILE.is_file():
        private_key = serialization.load_pem_private_key(DEFAULT_KEY_FILE.read_bytes(), password=None)
        pub_numbers = private_key.public_key().public_numbers()
        for cer_path in cer_files:
            raw = cer_path.read_bytes()
            try:
                cert = (
                    x509.load_pem_x509_certificate(raw)
                    if raw.lstrip().startswith(b"-----")
                    else x509.load_der_x509_certificate(raw)
                )
            except Exception:
                continue
            if cert.public_key().public_numbers() == pub_numbers:
                p12_bytes = pkcs12.serialize_key_and_certificates(
                    name=b"iAutoJS Development",
                    key=private_key,
                    cert=cert,
                    cas=None,
                    encryption_algorithm=serialization.BestAvailableEncryption(DEFAULT_P12_PASS.encode("utf-8")),
                )
                DEFAULT_P12_FILE.write_bytes(p12_bytes)
                print(
                    f"      ✓ 已自动将 [{cer_path.name}] 与本地私钥合成为永久证书: "
                    f"{DEFAULT_P12_FILE.name} (密码: {DEFAULT_P12_PASS})"
                )
                return DEFAULT_P12_FILE, DEFAULT_P12_PASS

    p12_files = sorted(CERTS_DIR.glob("*.p12"), key=lambda p: p.stat().st_mtime, reverse=True)
    if not p12_files:
        if cer_files:
            raise RuntimeError(
                f"检测到 {cer_files[0].name}，但公钥与本地 {DEFAULT_KEY_FILE.name} 不匹配！\n"
                f"请使用当前 {DEFAULT_CSR_FILE} 在苹果后台重新创建下载一个 Apple Development `.cer` 证书。"
            )
        raise RuntimeError(
            f"未在 {CERTS_DIR} 找到证书文件！\n"
            f"请将苹果开发者后台下载的 `.cer`（上传 {DEFAULT_CSR_FILE} 生成）或现成的 `.p12` 放入 {CERTS_DIR} 目录。"
        )

    chosen_p12 = p12_files[0]
    raw_p12 = chosen_p12.read_bytes()
    candidates = [p12_pass_hint] if p12_pass_hint else [DEFAULT_P12_PASS, "", "1", "1234", "12345678", "apple"]
    for pwd in candidates:
        try:
            pkcs12.load_key_and_certificates(raw_p12, pwd.encode("utf-8") if pwd else None)
            print(f"      ✓ 已校验加载证书: {chosen_p12.name}")
            return chosen_p12, pwd
        except Exception:
            continue

    raise RuntimeError(f"无法打开证书 {chosen_p12.name}（密码不匹配，请使用 --p12-pass 指定正确密码）")


def parse_mobileprovision(path: Path) -> Dict[str, Any]:
    raw = path.read_bytes()
    start = raw.find(b"<?xml")
    end = raw.find(b"</plist>")
    if start < 0 or end < 0:
        raise RuntimeError(f"无效的描述文件格式: {path.name}")
    xml_bytes = raw[start : end + len(b"</plist>")]
    data = plistlib.loads(xml_bytes)
    ent = data.get("Entitlements") or {}
    app_id_full = str(ent.get("application-identifier") or "")
    team_ids = data.get("TeamIdentifier") or []
    team_id = str(team_ids[0]) if team_ids else str(ent.get("com.apple.developer.team-identifier") or "")
    prefix = f"{team_id}."
    bundle_id = app_id_full[len(prefix) :] if app_id_full.startswith(prefix) else app_id_full
    net_ext = ent.get("com.apple.developer.networking.networkextension") or []
    vpn_api = ent.get("com.apple.developer.networking.vpn.api") or []
    dev_certs_der = [bytes(c) for c in (data.get("DeveloperCertificates") or []) if isinstance(c, (bytes, bytearray))]
    return {
        "path": path,
        "name": str(data.get("Name") or path.name),
        "teamId": team_id,
        "teamName": str(data.get("TeamName") or ""),
        "appIdFull": app_id_full,
        "bundleId": bundle_id,
        "getTaskAllow": bool(ent.get("get-task-allow")),
        "hasPacketTunnel": "packet-tunnel-provider" in net_ext,
        "netExtList": list(net_ext),
        "vpnApiList": list(vpn_api),
        "creationDate": data.get("CreationDate") or datetime.datetime.min,
        "expirationDate": data.get("ExpirationDate") or datetime.datetime.max,
        "provisionedDevices": data.get("ProvisionedDevices") or [],
        "developerCerts": dev_certs_der,
    }


def select_main_and_tunnel_profiles() -> Tuple[Dict[str, Any], Dict[str, Any]]:
    prov_files = list(CERTS_DIR.glob("*.mobileprovision")) + list(CERTS_DIR.glob("*.provisionprofile"))
    if len(prov_files) < 2:
        raise RuntimeError(
            f"在 {CERTS_DIR} 中仅找到 {len(prov_files)} 个 `.mobileprovision` 描述文件！\n"
            "开启单包内置离线自回环需要 **2 个** Development 描述文件：\n"
            "  1) 主程序描述文件 (如 `com.iautojs.runner.8CVMJVH52U`，开启 Network Extensions)\n"
            "  2) 内置回环插件描述文件 (如 `com.iautojs.runner.8CVMJVH52U.TunnelProv`，开启 Network Extensions)\n"
            f"请将两个 `.mobileprovision` 文件一并放入 {CERTS_DIR} 目录（无需改文件名）！"
        )

    parsed_by_bid: Dict[str, Dict[str, Any]] = {}
    for pf in prov_files:
        info = parse_mobileprovision(pf)
        bid = info["bundleId"]
        if "*" in bid:
            continue
        if bid not in parsed_by_bid or info["creationDate"] > parsed_by_bid[bid]["creationDate"]:
            parsed_by_bid[bid] = info

    ext_candidates = [v for k, v in parsed_by_bid.items() if k.endswith(".TunnelProv")]
    if not ext_candidates:
        found_list = ", ".join(parsed_by_bid.keys())
        raise RuntimeError(
            f"未找到以 `.TunnelProv` 结尾的内置回环插件描述文件（当前仅识别到: {found_list}）！\n"
            "请在苹果开发者后台创建一个 Bundle ID 为 `<主程序BundleID>.TunnelProv` 的 App ID（勾选 Network Extensions）并生成下载描述文件。"
        )

    main_prof = None
    ext_prof = None
    for ext in sorted(ext_candidates, key=lambda x: x["creationDate"], reverse=True):
        expected_main_bid = ext["bundleId"][: -len(".TunnelProv")]
        if expected_main_bid in parsed_by_bid:
            main_prof = parsed_by_bid[expected_main_bid]
            ext_prof = ext
            break

    if not main_prof or not ext_prof:
        found_list = ", ".join(parsed_by_bid.keys())
        raise RuntimeError(
            f"主程序与插件描述文件的 Bundle ID 前缀不匹配（当前已识别: {found_list}）！\n"
            "插件 Bundle ID 必须严格等于 `<主程序BundleID>.TunnelProv`。"
        )

    if not main_prof["getTaskAllow"]:
        raise RuntimeError(
            f"❌ 主程序描述文件 [{main_prof['name']}] 的 `get-task-allow` 为 false（选成了分发类型）！\n"
            "请在苹果后台 Profiles 创建时选择 **【iOS App Development】** 开发类型！"
        )
    if not main_prof["hasPacketTunnel"]:
        raise RuntimeError(
            f"❌ 主程序描述文件 [{main_prof['name']}] ({main_prof['bundleId']}) 未包含 `Network Extensions` 权限！\n"
            "请在苹果后台 Identifiers 点开该 ID，勾选 **【Network Extensions】** 保存后，重新编辑下载该描述文件。"
        )
    if not ext_prof["hasPacketTunnel"]:
        raise RuntimeError(
            f"❌ 插件描述文件 [{ext_prof['name']}] ({ext_prof['bundleId']}) 未包含 `Network Extensions` 权限！\n"
            "请在苹果后台 Identifiers 点开该插件 ID，勾选 **【Network Extensions】** 保存后，重新编辑下载该描述文件。"
        )

    now_utc_naive = datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None)
    for tag, prof in (("主程序", main_prof), ("内置回环插件", ext_prof)):
        exp = prof["expirationDate"]
        exp_naive = exp.astimezone(datetime.timezone.utc).replace(tzinfo=None) if getattr(exp, "tzinfo", None) else exp
        if exp_naive <= now_utc_naive:
            raise RuntimeError(
                f"❌ {tag}描述文件 [{prof['name']}] 已于 {exp} 过期！请在苹果开发者后台重新生成并下载描述文件。"
            )

    return main_prof, ext_prof


def verify_p12_matches_profiles(p12_path: Path, p12_pass: str, main_prof: Dict[str, Any], ext_prof: Dict[str, Any]) -> None:
    """预检 .p12 签名证书是否包含在主程序与插件两份描述文件的 DeveloperCertificates 列表中"""
    _, cert, _ = pkcs12.load_key_and_certificates(
        p12_path.read_bytes(),
        p12_pass.encode("utf-8") if p12_pass else None,
    )
    if cert is None:
        raise RuntimeError(f"证书文件 {p12_path.name} 中未包含有效的 X.509 证书")
    cert_der = cert.public_bytes(serialization.Encoding.DER)
    now_utc_naive = datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None)
    not_after = getattr(cert, "not_valid_after_utc", None)
    not_after_naive = not_after.replace(tzinfo=None) if not_after is not None else cert.not_valid_after
    if not_after_naive <= now_utc_naive:
        raise RuntimeError(f"❌ 开发者证书 [{p12_path.name}] 已于 {not_after_naive} 过期！")

    for tag, prof in (("主程序", main_prof), ("内置回环插件", ext_prof)):
        allowed_ders = prof.get("developerCerts") or []
        if allowed_ders and cert_der not in allowed_ders:
            raise RuntimeError(
                f"❌ 当前证书 [{p12_path.name}] 未勾选进{tag}描述文件 [{prof['name']}] 中！\n"
                "请在苹果开发者后台 Profiles 编辑该描述文件，勾选当前开发证书后重新下载放入 certs/ 目录。"
            )


def locate_zsign() -> Path:
    candidates = [
        DIST_DIR / "zsign" / "zsign.exe",
        DIST_DIR / "zsign.exe",
        PROJECT_ROOT / "tools" / "zsign.exe",
    ]
    for p in DIST_DIR.glob("zsign/**/zsign.exe"):
        candidates.append(p)
    for c in candidates:
        if c.is_file():
            return c
    which = shutil.which("zsign")
    if which:
        return Path(which)
    raise RuntimeError("未找到 zsign.exe 签名引擎，请确认 dist/zsign/zsign.exe 存在。")


def sign_full_permission_ipa(
    unsigned_ipa: Path,
    output_ipa: Path,
    p12_path: Path,
    p12_pass: str,
    main_prof: Dict[str, Any],
    ext_prof: Dict[str, Any],
) -> Path:
    zsign_bin = locate_zsign()
    if not unsigned_ipa.is_file():
        raise RuntimeError(f"未找到待签名的原包: {unsigned_ipa}")

    output_ipa.parent.mkdir(parents=True, exist_ok=True)
    if output_ipa.exists():
        output_ipa.unlink()

    cmd = [
        str(zsign_bin),
        "-k", str(p12_path),
        "-p", p12_pass,
        "-m", str(main_prof["path"]),
        "-m", str(ext_prof["path"]),
        "-b", main_prof["bundleId"],
        "-f",
        "-z", "6",
        "-o", str(output_ipa),
        str(unsigned_ipa),
    ]
    res = subprocess.run(cmd, capture_output=True, text=True, encoding="utf-8", errors="replace")
    if res.returncode != 0 or not output_ipa.is_file():
        raise RuntimeError(f"zsign 签名失败:\n{res.stdout}\n{res.stderr}")
    return output_ipa


async def sign_install_and_activate(
    unsigned_ipa: Path,
    output_ipa: Path,
    p12_pass: str = "",
    sign_only: bool = False,
) -> int:
    print("========================================================")
    print("   🔐 iAutoJS v0.5.0 全权限单包签名 & 一键真机安装引擎")
    print("========================================================")
    ensure_csr_and_key(force_new=False)

    print("[1/4] 正在校验开发者证书与双通道描述文件权限...")
    p12_path, real_pass = resolve_or_build_p12(p12_pass)
    main_prof, ext_prof = select_main_and_tunnel_profiles()
    verify_p12_matches_profiles(p12_path, real_pass, main_prof, ext_prof)
    print(f"      ✓ 主包描述文件: {main_prof['bundleId']} (有效期至 {main_prof['expirationDate']})")
    print(f"      ✓ 插件描述文件: {ext_prof['bundleId']} (PacketTunnel=True, get-task-allow=True)")

    print("[2/4] 正在执行双层原生权限签名 (主程序 + 内置 10.7.0.1 瞬时自回环扩展)...")
    signed_path = sign_full_permission_ipa(unsigned_ipa, output_ipa, p12_path, real_pass, main_prof, ext_prof)
    size_mb = signed_path.stat().st_size / (1024 * 1024)
    print(f"      ✓ 签名打包成功: {signed_path} ({size_mb:.2f} MB)")

    if sign_only:
        return 0

    print("[3/4] 正在通过 USB 将全权限单包安装至连接的 iPhone...")
    from oneclick_activator import activate_pipeline, pmd3_run
    from pymobiledevice3.usbmux import list_devices

    devs = await list_devices()
    if not devs:
        raise RuntimeError(f"未检测到 USB 连接的 iPhone！已生成签好名的 IPA: {signed_path}，请插线后重试。")
    usb_devs = [d for d in devs if d.is_usb]
    udid = (usb_devs[0] if usb_devs else devs[0]).serial

    for tag, prof in (("主程序", main_prof), ("内置回环插件", ext_prof)):
        if prof["provisionedDevices"] and udid not in prof["provisionedDevices"]:
            raise RuntimeError(
                f"❌ 当前连接的手机 UDID ({udid}) 尚未勾选进{tag}描述文件 [{prof['name']}] 中！\n"
                "请在苹果开发者后台 Devices 添加该 UDID，并在两个 Profiles 中均编辑勾选该设备后重新下载描述文件。"
            )

    # 覆盖安装前先将前台切至系统设置释放旧进程调试态文件锁，避免 iOS 17-27 installd 挂起等待
    try:
        pmd3_run("developer", "core-device", "launch-application", "--udid", udid, "com.apple.Preferences", timeout=8)
    except Exception:
        pass

    inst = pmd3_run("apps", "install", "--udid", udid, str(signed_path), timeout=120)
    if inst.returncode != 0:
        raise RuntimeError(f"安装 IPA 到真机失败:\n{inst.stdout}\n{inst.stderr}")
    print("      ✓ 全权限 iAutoJS 单包已成功安装至手机！")

    print("[4/4] 正在自动执行首次激活并写入永久免电脑/4G离线自激活凭证...\n")
    return await activate_pipeline(udid=udid, bundle_id=main_prof["bundleId"], local_port=18900, keep_usb_studio=False)


def main() -> int:
    ap = argparse.ArgumentParser(description="iAutoJS v0.5.0 Windows 全权限双重签名与安装激活工具")
    ap.add_argument("--gen-csr", action="store_true", help="仅在 certs/ 目录生成苹果开发者 CSR 请求文件与本地私钥")
    ap.add_argument("--force-new-key", action="store_true", help="强制重新生成新私钥与 CSR")
    ap.add_argument("--ipa", default=str(DIST_DIR / "iAutoJS-unsigned.ipa"), help="待签名的未签名 IPA 路径")
    ap.add_argument("--out", default=str(DIST_DIR / "iAutoJS-signed.ipa"), help="签名后输出的 IPA 路径")
    ap.add_argument("--p12-pass", default="", help="指定 .p12 密码（若用本工具 .cer 自动合成则无需填写）")
    ap.add_argument("--sign-only", action="store_true", help="仅签名生成 IPA，不执行 USB 安装与激活")
    args = ap.parse_args()

    try:
        if args.gen_csr:
            key_path, csr_path = ensure_csr_and_key(force_new=args.force_new_key)
            print(f"✓ 已生成私钥: {key_path}")
            print(f"✓ 已生成 CSR : {csr_path}")
            return 0
        return asyncio.run(
            sign_install_and_activate(
                unsigned_ipa=Path(args.ipa).resolve(),
                output_ipa=Path(args.out).resolve(),
                p12_pass=args.p12_pass,
                sign_only=args.sign_only,
            )
        )
    except Exception as exc:
        print(f"\n[签名/安装中止] {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
