#Requires -Version 5.1
<#
  win.ps1 — Windows 客户端一键接入首尔节点
  ==========================================
  用法（管理员或普通用户均可，系统代理写在 HKCU）:

    powershell -ExecutionPolicy Bypass -File .\win.ps1 <订阅URL>
    powershell -ExecutionPolicy Bypass -File .\win.ps1 -Refresh
    powershell -ExecutionPolicy Bypass -File .\win.ps1 -Off

  做了什么:
    1. 下载 mihomo 内核（优先从订阅站点镜像，回退 GitHub）
    2. 拉取订阅写入 config.yaml
    3. 后台启动内核，监听 127.0.0.1:7890
    4. 写系统代理（HKCU，即时生效）
    5. 注册开机自启（HKCU Run）
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$SubUrl,
    [switch]$Refresh,
    [switch]$Off
)

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$Dir       = Join-Path $env:LOCALAPPDATA 'seoul-airport'
$Exe       = Join-Path $Dir 'mihomo.exe'
$Conf      = Join-Path $Dir 'config.yaml'
$SubFile   = Join-Path $Dir '.suburl'
$ProxyAddr = '127.0.0.1:7890'
$ProxyPort = 7890
$RunKey    = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$InetKey   = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
$GitHubZip = 'https://github.com/MetaCubeX/mihomo/releases/download/v1.19.34/mihomo-windows-amd64-compatible-v1.19.34.zip'
$MirrorName = 'mihomo-windows-amd64-compatible.zip'

function Info($m)  { Write-Host "  $m" -ForegroundColor Cyan }
function Ok($m)    { Write-Host "  [OK] $m" -ForegroundColor Green }
function Warn2($m) { Write-Host "  [!] $m" -ForegroundColor Yellow }
function Fail($m)  { Write-Host "  [X] $m" -ForegroundColor Red; exit 1 }

# ---------- 系统代理 ----------
$WinInetSrc = @'
using System;
using System.Runtime.InteropServices;
public class WbWinInet {
    [DllImport("wininet.dll", SetLastError = true, CharSet = CharSet.Auto)]
    public static extern bool InternetSetOption(IntPtr h, int opt, IntPtr buf, int len);
}
'@

function Initialize-WinInet {
    if (-not ('WbWinInet' -as [type])) {
        Add-Type -TypeDefinition $WinInetSrc -ErrorAction Stop
    }
}

function Sync-ProxySetting {
    [void][WbWinInet]::InternetSetOption([IntPtr]::Zero, 39, [IntPtr]::Zero, 0)  # SETTINGS_CHANGED
    [void][WbWinInet]::InternetSetOption([IntPtr]::Zero, 37, [IntPtr]::Zero, 0)  # REFRESH
}

function Set-SystemProxy {
    Initialize-WinInet
    Set-ItemProperty -Path $InetKey -Name ProxyEnable   -Value 1 -Type DWord
    Set-ItemProperty -Path $InetKey -Name ProxyServer   -Value $ProxyAddr -Type String
    Set-ItemProperty -Path $InetKey -Name ProxyOverride -Value '<local>;192.168.*;10.*;172.16.*;172.17.*' -Type String
    Sync-ProxySetting
    Ok "系统代理已开启 -> $ProxyAddr"
}

function Clear-SystemProxy {
    Initialize-WinInet
    Set-ItemProperty -Path $InetKey -Name ProxyEnable -Value 0 -Type DWord
    Sync-ProxySetting
    Ok '系统代理已关闭'
}

# ---------- 进程 ----------
function Get-CoreProcess {
    Get-CimInstance Win32_Process -Filter "Name = 'mihomo.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.ExecutablePath -eq $Exe }
}

function Stop-Core {
    $p = Get-CoreProcess
    if ($p) {
        foreach ($item in $p) { Stop-Process -Id $item.ProcessId -Force -ErrorAction SilentlyContinue }
        Start-Sleep -Milliseconds 700
    }
}

function Test-PortListening {
    $c = Get-NetTCPConnection -LocalPort $ProxyPort -State Listen -ErrorAction SilentlyContinue
    return [bool]$c
}

# ---------- 安装 ----------
function Install-Core {
    if (Test-Path $Exe) { Info "内核已存在: $Exe"; return }

    $origin = $null
    if ($SubUrl) {
        try { $u = [Uri]$SubUrl; $origin = $u.Scheme + '://' + $u.Authority } catch { }
    }
    $sources = @()
    if ($origin) { $sources += [pscustomobject]@{ Url = ($origin + '/dl/' + $MirrorName); Direct = $true } }
    $sources += [pscustomobject]@{ Url = $GitHubZip; Direct = $false }

    $tmp = Join-Path $env:TEMP ('mihomo-' + [guid]::NewGuid().ToString('N') + '.zip')
    $got = $false
    foreach ($src in $sources) {
        try {
            Info "下载内核: $($src.Url)"
            if ($src.Direct) {
                # 自建站点优先直连，避免经过本地代理绕一圈
                $wc = New-Object System.Net.WebClient
                $wc.Proxy = $null
                try { $wc.DownloadFile($src.Url, $tmp) } finally { $wc.Dispose() }
            } else {
                Invoke-WebRequest -Uri $src.Url -OutFile $tmp -UseBasicParsing -TimeoutSec 300
            }
            if ((Get-Item $tmp).Length -gt 5MB) { $got = $true; break }
            Warn2 '文件过小，视为失败'
        } catch {
            Warn2 '该源不可用，换下一个'
        }
    }
    if (-not $got) { Fail ('内核下载失败。可手动下载 ' + $MirrorName + ' 解压后把 exe 改名为 mihomo.exe 放到 ' + $Dir) }

    Expand-Archive -Path $tmp -DestinationPath $Dir -Force
    Remove-Item $tmp -Force -ErrorAction SilentlyContinue

    $found = Get-ChildItem -Path $Dir -Filter 'mihomo*.exe' | Select-Object -First 1
    if (-not $found) { Fail '压缩包内未找到 mihomo 可执行文件' }
    if ($found.FullName -ne $Exe) { Move-Item $found.FullName $Exe -Force }

    $ver = (& $Exe -v 2>&1 | Select-Object -First 1)
    Ok "内核就绪: $ver"
}

# ---------- 订阅 ----------
function Update-Subscription {
    if (-not (Test-Path $SubFile)) { Fail '未保存订阅地址，请先执行: .\win.ps1 <订阅URL>' }
    $url = (Get-Content $SubFile -Raw).Trim()
    Info '拉取订阅...'
    # 订阅在首尔本机，必须绕过系统代理，否则会绕一圈打到自己的代理端口
    $wc = New-Object System.Net.WebClient
    $wc.Proxy = $null
    $wc.Encoding = [Text.Encoding]::UTF8
    try { $body = $wc.DownloadString($url) } finally { $wc.Dispose() }
    if ($body -notmatch 'proxies:') { Fail '订阅内容异常（不是有效的 mihomo 配置）' }
    [IO.File]::WriteAllText($Conf, $body, (New-Object System.Text.UTF8Encoding -ArgumentList $false))
    Ok "配置已写入: $Conf"
}

# ---------- 启动 ----------
function Start-Core {
    $check = (& $Exe -t -d $Dir 2>&1) -join ' '
    if ($LASTEXITCODE -ne 0) { Fail "配置校验失败: $check" }

    Start-Process -FilePath $Exe -ArgumentList @('-d', "`"$Dir`"") -WindowStyle Hidden
    for ($i = 0; $i -lt 25; $i++) {
        Start-Sleep -Milliseconds 300
        if (Test-PortListening) { break }
    }
    if (-not (Test-PortListening)) { Fail "内核启动后未监听 $ProxyPort" }
    Ok "内核已监听 127.0.0.1:$ProxyPort"
}

function Set-Autostart {
    $cmd = '"' + $Exe + '" -d "' + $Dir + '"'
    Set-ItemProperty -Path $RunKey -Name 'SeoulAirport' -Value $cmd -Type String
    Ok '已注册开机自启'
}

function Remove-Autostart {
    Remove-ItemProperty -Path $RunKey -Name 'SeoulAirport' -ErrorAction SilentlyContinue
}

# ---------- 验证 ----------
function Test-Proxy {
    try {
        $r = Invoke-WebRequest -Uri 'https://www.gstatic.com/generate_204' -Proxy ('http://' + $ProxyAddr) -UseBasicParsing -TimeoutSec 20
        if ($r.StatusCode -ne 204) { Warn2 "gstatic 返回 $($r.StatusCode)，链路可能异常" }
        else { Ok '连通性: gstatic 204' }
    } catch {
        Warn2 "连通性测试失败: $($_.Exception.Message)"
        return
    }
    try {
        $ip = (Invoke-WebRequest -Uri 'https://ipinfo.io/ip' -Proxy ('http://' + $ProxyAddr) -UseBasicParsing -TimeoutSec 20).Content.Trim()
        Ok "出口 IP: $ip"
    } catch {
        Warn2 '出口 IP 查询失败（不影响使用）'
    }
}

# ---------- 主流程 ----------
Write-Host ''
Write-Host ' Seoul Airport — Windows 客户端' -ForegroundColor White

if ($Off) {
    Stop-Core
    Clear-SystemProxy
    Remove-Autostart
    Ok '已停止内核、关闭系统代理、移除开机自启'
    exit 0
}

New-Item -ItemType Directory -Path $Dir -Force | Out-Null

if ($Refresh) {
    Update-Subscription
    Stop-Core
    Start-Core
    Test-Proxy
    exit 0
}

if (-not $SubUrl) {
    Write-Host '  用法:' -ForegroundColor Yellow
    Write-Host '    .\win.ps1 <订阅URL>    安装并启动'
    Write-Host '    .\win.ps1 -Refresh     重新拉取订阅并重启'
    Write-Host '    .\win.ps1 -Off         关闭'
    exit 1
}

$SubUrl.Trim() | Out-File -FilePath $SubFile -Encoding ascii -NoNewline
Info "订阅地址已保存: $SubFile"

Install-Core
Update-Subscription
Stop-Core
Start-Core
Set-SystemProxy
Set-Autostart
Test-Proxy

Write-Host ''
Ok '接入完成。关闭: .\win.ps1 -Off'
