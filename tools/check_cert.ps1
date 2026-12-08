<#
.SYNOPSIS
    iAutoJS 一键核验 iOS .p12 证书与 .mobileprovision 描述文件（兼容 Windows PowerShell 5.1）
.DESCRIPTION
    自动解析证书类型（Apple Development / Apple Distribution）、私钥完整性、有效期、
    get-task-allow、Network Extensions、App Groups、通配符 Bundle ID、UDID 绑定列表，
    并交叉验证 .p12 与 .mobileprovision 是否真正匹配。
.EXAMPLE
    .\tools\check_cert.ps1 -P12Path ".\certs\dev.p12" -Password "1" -ProvisionPath ".\certs\dev.mobileprovision"
.EXAMPLE
    .\tools\check_cert.ps1 -ProvisionPath ".\certs\dev.mobileprovision" -DeviceUdid "00008140-XXXXXXXX"
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [string]$P12Path,

    [Parameter(Mandatory = $false)]
    [string]$Password = "",

    [Parameter(Mandatory = $false)]
    [string]$ProvisionPath,

    [Parameter(Mandatory = $false)]
    [string]$DeviceUdid
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# 输出带颜色的标签行
function Write-Item {
    param(
        [string]$Label,
        [string]$Value,
        [ConsoleColor]$Color = [ConsoleColor]::White
    )
    Write-Host ("  {0,-22}: " -f $Label) -NoNewline -ForegroundColor Gray
    Write-Host $Value -ForegroundColor $Color
}

# 递归解析 Apple XML plist 节点为 PowerShell 原生对象
function ConvertFrom-PlistNode {
    param([System.Xml.XmlNode]$Node)
    if ($null -eq $Node) { return $null }

    switch ($Node.Name) {
        "dict" {
            $result = [ordered]@{}
            $children = @($Node.ChildNodes | Where-Object { $_.NodeType -eq [System.Xml.XmlNodeType]::Element })
            for ($i = 0; $i -lt $children.Count; $i += 2) {
                $keyNode = $children[$i]
                $valNode = if (($i + 1) -lt $children.Count) { $children[$i + 1] } else { $null }
                if ($keyNode.Name -eq "key") {
                    $result[$keyNode.InnerText] = ConvertFrom-PlistNode -Node $valNode
                }
            }
            return $result
        }
        "array" {
            $list = New-Object System.Collections.ArrayList
            foreach ($child in $Node.ChildNodes) {
                if ($child.NodeType -eq [System.Xml.XmlNodeType]::Element) {
                    [void]$list.Add((ConvertFrom-PlistNode -Node $child))
                }
            }
            return ,$list.ToArray()
        }
        "string"  { return $Node.InnerText }
        "integer" { return [long]$Node.InnerText }
        "real"    { return [double]$Node.InnerText }
        "true"    { return $true }
        "false"   { return $false }
        "date"    {
            try { return [datetime]::Parse($Node.InnerText).ToLocalTime() }
            catch { return $Node.InnerText }
        }
        "data"    {
            $clean = ($Node.InnerText -replace "\s+", "")
            return $clean
        }
        default   { return $Node.InnerText }
    }
}

Write-Host ""
Write-Host "============================================================" -ForegroundColor Cyan
Write-Host "  iAutoJS 证书与描述文件一键核验工具" -ForegroundColor Cyan
Write-Host "============================================================" -ForegroundColor Cyan

if ([string]::IsNullOrWhiteSpace($P12Path) -and [string]::IsNullOrWhiteSpace($ProvisionPath)) {
    Write-Host ""
    Write-Host "用法示例：" -ForegroundColor Yellow
    Write-Host '  .\tools\check_cert.ps1 -P12Path ".\certs\my.p12" -Password "1" -ProvisionPath ".\certs\my.mobileprovision"'
    Write-Host '  .\tools\check_cert.ps1 -ProvisionPath ".\certs\my.mobileprovision" -DeviceUdid "你的UDID"'
    Write-Host ""
    exit 0
}

$p12Cert = $null
$p12Thumbprint = $null
$p12IsDev = $false
$p12IsDist = $false
$p12Expired = $false

# ------------------------------------------------------------
# 1. 解析 .p12 证书
# ------------------------------------------------------------
if (-not [string]::IsNullOrWhiteSpace($P12Path)) {
    Write-Host ""
    Write-Host "[1/3] 正在解析 .p12 证书..." -ForegroundColor Cyan
    if (-not (Test-Path -LiteralPath $P12Path)) {
        Write-Host "  [错误] 找不到文件: $P12Path" -ForegroundColor Red
        exit 1
    }

    $fullP12 = (Resolve-Path -LiteralPath $P12Path).Path
    try {
        $flags = [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::Exportable
        $p12Cert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2($fullP12, $Password, $flags)
    } catch {
        Write-Host "  [错误] 无法打开 .p12（通常是密码错误或文件损坏）: $($_.Exception.Message)" -ForegroundColor Red
        exit 1
    }

    $subject = $p12Cert.Subject
    $p12Thumbprint = $p12Cert.Thumbprint.ToUpperInvariant()
    $daysLeft = [math]::Floor(($p12Cert.NotAfter - (Get-Date)).TotalDays)
    $p12Expired = ($daysLeft -lt 0)

    if ($subject -match "Apple Development|iPhone Developer") {
        $p12IsDev = $true
        $typeText = "Development (开发/调试证书)"
        $typeColor = [ConsoleColor]::Green
    } elseif ($subject -match "Apple Distribution|iPhone Distribution") {
        $p12IsDist = $true
        $typeText = "Distribution (分发/企业证书)"
        $typeColor = [ConsoleColor]::Yellow
    } else {
        $typeText = "未知类型（请人工核对 Subject）"
        $typeColor = [ConsoleColor]::Yellow
    }

    Write-Item "文件路径" $fullP12
    Write-Item "证书主题 (Subject)" $subject
    Write-Item "证书类型" $typeText $typeColor
    Write-Item "包含私钥" ($(if ($p12Cert.HasPrivateKey) { "是 (有效)" } else { "否 (缺少私钥，无法签名！)" })) ($(if ($p12Cert.HasPrivateKey) { [ConsoleColor]::Green } else { [ConsoleColor]::Red }))
    Write-Item "生效时间" ($p12Cert.NotBefore.ToString("yyyy-MM-dd HH:mm:ss"))
    Write-Item "过期时间" ("{0} (剩余 {1} 天)" -f $p12Cert.NotAfter.ToString("yyyy-MM-dd HH:mm:ss"), $daysLeft) ($(if ($p12Expired) { [ConsoleColor]::Red } elseif ($daysLeft -lt 15) { [ConsoleColor]::Yellow } else { [ConsoleColor]::Green }))
    Write-Item "SHA1 指纹" $p12Thumbprint
}

# ------------------------------------------------------------
# 2. 解析 .mobileprovision 描述文件
# ------------------------------------------------------------
$provGetTaskAllow = $null
$provHasNetExt = $false
$provHasAppGroups = $false
$provIsWildcard = $false
$provIsEnterprise = $false
$provExpired = $false
$provThumbprints = @()
$provMatchP12 = $null
$provMatchUdid = $null

if (-not [string]::IsNullOrWhiteSpace($ProvisionPath)) {
    Write-Host ""
    Write-Host "[2/3] 正在解析 .mobileprovision 描述文件..." -ForegroundColor Cyan
    if (-not (Test-Path -LiteralPath $ProvisionPath)) {
        Write-Host "  [错误] 找不到文件: $ProvisionPath" -ForegroundColor Red
        exit 1
    }

    $fullProv = (Resolve-Path -LiteralPath $ProvisionPath).Path
    $rawBytes = [System.IO.File]::ReadAllBytes($fullProv)
    $rawText = [System.Text.Encoding]::UTF8.GetString($rawBytes)

    $m = [regex]::Match($rawText, "<plist\b[\s\S]*?</plist>")
    if (-not $m.Success) {
        Write-Host "  [错误] 描述文件中未找到合法的 <plist> 数据。" -ForegroundColor Red
        exit 1
    }

    $xmlDoc = New-Object System.Xml.XmlDocument
    $xmlDoc.XmlResolver = $null
    $xmlDoc.LoadXml($m.Value)
    $rootDict = $xmlDoc.SelectSingleNode("/plist/dict")
    $plist = ConvertFrom-PlistNode -Node $rootDict

    $name = if ($plist.Contains("Name")) { $plist["Name"] } else { "(无)" }
    $teamName = if ($plist.Contains("TeamName")) { $plist["TeamName"] } else { "(无)" }
    $teamIds = @(if ($plist.Contains("TeamIdentifier") -and $null -ne $plist["TeamIdentifier"]) { $plist["TeamIdentifier"] })
    $teamId = if ($teamIds.Count -gt 0) { [string]$teamIds[0] } else { "(无)" }
    $expDate = if ($plist.Contains("ExpirationDate")) { $plist["ExpirationDate"] } else { $null }
    $daysLeftProv = if ($expDate -is [datetime]) { [math]::Floor(($expDate - (Get-Date)).TotalDays) } else { 0 }
    $provExpired = ($expDate -is [datetime] -and $daysLeftProv -lt 0)
    $provIsEnterprise = ($plist.Contains("ProvisionsAllDevices") -and $plist["ProvisionsAllDevices"] -eq $true)

    $ent = if ($plist.Contains("Entitlements")) { $plist["Entitlements"] } else { @{} }
    $appId = if ($ent.Contains("application-identifier")) { $ent["application-identifier"] } else { "(无)" }
    $provIsWildcard = $appId.EndsWith(".*")
    if ($ent.Contains("get-task-allow")) {
        $provGetTaskAllow = [bool]$ent["get-task-allow"]
    }
    $provHasNetExt = $ent.Contains("com.apple.developer.networking.networkextension")
    $provHasAppGroups = $ent.Contains("com.apple.security.application-groups")

    $devices = @(if ($plist.Contains("ProvisionedDevices") -and $null -ne $plist["ProvisionedDevices"]) { $plist["ProvisionedDevices"] })
    if ($plist.Contains("DeveloperCertificates") -and $null -ne $plist["DeveloperCertificates"]) {
        foreach ($b64 in @($plist["DeveloperCertificates"])) {
            try {
                $der = [Convert]::FromBase64String($b64)
                $c = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2(,$der)
                $provThumbprints += $c.Thumbprint.ToUpperInvariant()
            } catch {}
        }
    }

    Write-Item "文件路径" $fullProv
    Write-Item "描述文件名称" $name
    Write-Item "团队名称 / TeamID" ("$teamName ($teamId)")
    Write-Item "App ID" ("$appId " + $(if ($provIsWildcard) { "[通配符 *]" } else { "[指定包名]" })) ($(if ($provIsWildcard) { [ConsoleColor]::Green } else { [ConsoleColor]::Cyan }))
    Write-Item "企业全设备分发" ($(if ($provIsEnterprise) { "是 (In-House 企业签)" } else { "否 (个人/组织 UDID 绑定)" })) ($(if ($provIsEnterprise) { [ConsoleColor]::Yellow } else { [ConsoleColor]::Green }))
    if ($expDate -is [datetime]) {
        Write-Item "过期时间" ("{0} (剩余 {1} 天)" -f $expDate.ToString("yyyy-MM-dd HH:mm:ss"), $daysLeftProv) ($(if ($provExpired) { [ConsoleColor]::Red } elseif ($daysLeftProv -lt 15) { [ConsoleColor]::Yellow } else { [ConsoleColor]::Green }))
    }
    Write-Item "已绑定 UDID 数量" ([string]$devices.Count)

    $gtaText = if ($provGetTaskAllow -eq $true) { "true (支持调试 / XCTest)" } elseif ($provGetTaskAllow -eq $false) { "false (不支持调试附加)" } else { "缺失 (等同 false)" }
    $gtaColor = if ($provGetTaskAllow -eq $true) { [ConsoleColor]::Green } else { [ConsoleColor]::Yellow }
    Write-Item "get-task-allow" $gtaText $gtaColor
    Write-Item "Network Extensions" ($(if ($provHasNetExt) { "已开启 (可内置回环 VPN 自激活)" } else { "未开启 (可用 PC 激活器或 LocalDevVPN)" })) ($(if ($provHasNetExt) { [ConsoleColor]::Green } else { [ConsoleColor]::Gray }))
    Write-Item "App Groups" ($(if ($provHasAppGroups) { "已开启" } else { "未开启" }))

    if (-not [string]::IsNullOrWhiteSpace($DeviceUdid)) {
        if ($provIsEnterprise) {
            $provMatchUdid = $true
            Write-Item "目标 UDID 匹配" "企业签不限制 UDID" ([ConsoleColor]::Green)
        } else {
            $target = $DeviceUdid.Trim()
            $provMatchUdid = ($devices -contains $target)
            Write-Item "目标 UDID 匹配" ($(if ($provMatchUdid) { "已包含 ($target)" } else { "未包含！请核对提供的 UDID" })) ($(if ($provMatchUdid) { [ConsoleColor]::Green } else { [ConsoleColor]::Red }))
        }
    }

    if ($null -ne $p12Thumbprint) {
        $provMatchP12 = ($provThumbprints -contains $p12Thumbprint)
        Write-Item "P12 与描述文件匹配" ($(if ($provMatchP12) { "匹配成功 (指纹一致)" } else { "不匹配！这两个文件不是同一套证书" })) ($(if ($provMatchP12) { [ConsoleColor]::Green } else { [ConsoleColor]::Red }))
    }

    Write-Host ""
    Write-Host "  [完整 Entitlements 键名]" -ForegroundColor DarkGray
    foreach ($k in $ent.Keys) {
        Write-Host "    - $k" -ForegroundColor DarkGray
    }
}

# ------------------------------------------------------------
# 3. 综合结论
# ------------------------------------------------------------
Write-Host ""
Write-Host "[3/3] 综合适配结论 (iAutoJS 方案一)" -ForegroundColor Cyan
Write-Host "------------------------------------------------------------" -ForegroundColor DarkCyan

if ($p12Expired -or $provExpired) {
    Write-Host "  [不可用] 证书或描述文件已过期，请更换有效证书。" -ForegroundColor Red
} elseif ($provMatchP12 -eq $false) {
    Write-Host "  [不可用] .p12 与 .mobileprovision 不匹配，无法签名安装。" -ForegroundColor Red
} elseif ($provMatchUdid -eq $false) {
    Write-Host "  [不可用] 描述文件未包含你的手机 UDID，安装会被系统拒绝。" -ForegroundColor Red
} elseif ($p12IsDev -or $provGetTaskAllow -eq $true) {
    Write-Host "  [极佳] 属于 Apple Development 开发证书 (get-task-allow = true)！" -ForegroundColor Green
    Write-Host "         -> 方案一 Self-Runner (iOS 15-27 原生节点树 + 全手势) 兼容性最佳。" -ForegroundColor Green
    if ($provHasNetExt) {
        Write-Host "         -> 且已带 Network Extensions，后期支持把回环 VPN 集成进同 1 个 IPA。" -ForegroundColor Green
    } else {
        Write-Host "         -> 未带 Network Extensions：可用 PC 一键激活器拔线脱机，或配合 LocalDevVPN。" -ForegroundColor Gray
    }
} elseif ($p12IsDist -or $provGetTaskAllow -eq $false -or $null -eq $provGetTaskAllow) {
    Write-Host "  [注意] 属于 Distribution 分发/企业证书 (get-task-allow != true)。" -ForegroundColor Yellow
    Write-Host "         -> 传统 XCTest 调试拉起会被 iOS 拒绝。" -ForegroundColor Yellow
    Write-Host "         -> 明天 Stage 1 会实测 Self-Runner 与纯协议通道 (axAuditDaemon + CoreDevice HID)；" -ForegroundColor Yellow
    Write-Host "         -> 强烈建议同时准备一个免费 Apple ID (开发证) 做对比验证，或换购开发版 P12。" -ForegroundColor Yellow
}

Write-Host ""
