#Requires -Version 5.1
<#
    ai-input 可移植安装：一次提权 + 之后免维护

    做的事：
      1. 检查包内文件是否齐全
      2. 检查 .NET 8 桌面运行时（comhost 靠它启动 CLR，缺了宿主加载会失败）
      3. 写 portable.txt —— 让引擎把 profile.db / 日志落在程序目录里
      4. 写 HKCU 的 COM 类注册（用户级，不需要管理员）
      5. 检查机器级 TSF 语言 profile 与类别；缺了才提权一次补上

    为什么第 5 步必须机器级：实测 HKCU\Software\Microsoft\CTF\TIP 里的 profile
    不会被 TSF 认（GetLanguageProfileDescription 返回 E_FAIL），
    只有 HKLM 那份可见。所以"一次 UAC"是这类输入法的下限。
#>
[CmdletBinding()]
param(
    [ValidateSet('zig', 'cs', '')]
    [string]$EngineMode = ''
)

$ErrorActionPreference = 'Stop'

$Root        = Split-Path -Parent $PSScriptRoot
$Clsid       = '{8f3c2a10-7d44-4c9b-9e2a-1b6d5a7c8f90}'
$ProfileGuid = '{9a1c7d42-3e6b-4f0a-8c5d-2b7e1f0a9c34}'
$LangKey     = '0x00000804'
$CatId       = '{34745C63-B2F0-4784-8B67-5E12C8701A31}'
$Comhost     = Join-Path $Root 'AiIme.Tsf.comhost.dll'
$ToolExe     = Join-Path $Root 'AiIme.Tsf.RegisterTool.exe'
$TipKey      = "HKLM:\SOFTWARE\Microsoft\CTF\TIP\$Clsid\LanguageProfile\$LangKey\$ProfileGuid"
$CatKey      = "HKLM:\SOFTWARE\Microsoft\CTF\TIP\$Clsid\Category\Item\$Clsid\$CatId"

function Step([string]$Text) { Write-Host "== $Text" -ForegroundColor Cyan }
function Ok([string]$Text)   { Write-Host "   OK  $Text" -ForegroundColor Green }
function Warn([string]$Text) { Write-Host "   !!  $Text" -ForegroundColor Yellow }
function Die([string]$Text)  { Write-Host "   XX  $Text" -ForegroundColor Red; exit 1 }

Step '1/5 检查包内文件'
$required = @(
    'AiIme.Tsf.comhost.dll',
    'AiIme.Tsf.dll',
    'AiIme.Tsf.deps.json',
    'AiIme.Tsf.runtimeconfig.json',
    'AiIme.Core.dll',
    'aiime.dll',
    'dict.bin'
)
$missing = @()
foreach ($name in $required) {
    if (-not (Test-Path (Join-Path $Root $name))) { $missing += $name }
}
if ($missing.Count -gt 0) { Die ('缺少文件: ' + ($missing -join ', ')) }
Ok $Root

Step '2/5 检查 .NET 8 桌面运行时'
$roots = @()
if ($env:DOTNET_ROOT) { $roots += $env:DOTNET_ROOT }
foreach ($regKey in @(
        'HKLM:\SOFTWARE\dotnet\Setup\InstalledVersions\x64',
        'HKLM:\SOFTWARE\WOW6432Node\dotnet\Setup\InstalledVersions\x64')) {
    if (Test-Path $regKey) {
        $loc = (Get-ItemProperty $regKey -Name InstallLocation -ErrorAction SilentlyContinue).InstallLocation
        if ($loc) { $roots += $loc }
    }
}
$roots += (Join-Path $env:ProgramFiles 'dotnet')

$runtimeFound = $null
foreach ($r in $roots) {
    if (-not (Test-Path $r)) { continue }
    $desktop = Join-Path $r 'shared\Microsoft.WindowsDesktop.App'
    if (-not (Test-Path $desktop)) { continue }
    $ver = Get-ChildItem $desktop -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -like '8.*' } | Select-Object -First 1
    if ($ver) { $runtimeFound = $ver.FullName; break }
}
if (-not $runtimeFound) {
    Warn '没找到 .NET 8 桌面运行时。comhost 被宿主加载时会报 0x80008083，输入法无法激活。'
    Warn '下载: https://dotnet.microsoft.com/download/dotnet/8.0 （选 Windows x64 的 Desktop Runtime）'
    Die '装完运行时再跑一次本脚本。'
}
Ok $runtimeFound

Step '3/5 便携标记'
$marker = Join-Path $Root 'portable.txt'
if (Test-Path $marker) {
    Ok 'portable.txt 已在（数据就落在本目录）'
} else {
    Set-Content -Path $marker -Value 'ai-input portable mode' -Encoding ASCII
    Ok '已创建 portable.txt'
}
if ($EngineMode) {
    Set-Content -Path (Join-Path $Root 'engine.txt') -Value $EngineMode -Encoding ASCII
    Ok "引擎写为 $EngineMode"
} else {
    Write-Host '   --  未指定 -EngineMode，沿用现有设置（没有则默认 C# 引擎）'
}

Step '4/5 用户级 COM 类注册'
$clsidKey = "HKCU:\Software\Classes\CLSID\$Clsid"
New-Item -Path "$clsidKey\InprocServer32" -Force | Out-Null
Set-ItemProperty -Path $clsidKey -Name '(default)' -Value 'ai-input 拼音'
Set-ItemProperty -Path "$clsidKey\InprocServer32" -Name '(default)' -Value $Comhost
Set-ItemProperty -Path "$clsidKey\InprocServer32" -Name 'ThreadingModel' -Value 'Both'
Ok "HKCU -> $Comhost"

Step '5/5 机器级语言 profile 与类别'
$needMachine = $true
if ((Test-Path $TipKey) -and (Test-Path $CatKey)) { $needMachine = $false }

if ($needMachine) {
    if (-not (Test-Path $ToolExe)) { Die "缺少注册工具: $ToolExe" }
    Warn '需要一次管理员授权（写 HKLM 的 profile 与类别，TSF 才认这个输入法）'
    $proc = Start-Process -FilePath $ToolExe -ArgumentList 'register' `
        -WorkingDirectory $Root -Verb RunAs -Wait -PassThru
    if ($proc.ExitCode -ne 0) { Die "注册工具退出码 $($proc.ExitCode)" }
}
if (-not (Test-Path $TipKey)) { Die 'HKLM 语言 profile 仍然缺失' }
if (-not (Test-Path $CatKey)) { Die 'HKLM 类别注册仍然缺失' }
Ok '机器级部分就绪'

Write-Host ''
Write-Host '安装完成。' -ForegroundColor Green
Write-Host '下一步：'
Write-Host '  1) 重启一次输入法框架（注销重登最稳；或结束 ctfmon.exe 让它自动重启）'
Write-Host '  2) Win+Space 或 设置 > 时间和语言 > 语言和区域 > 键盘，选「ai-input 拼音」'
Write-Host '  3) 跑 selftest.ps1 复核'
Write-Host ''
Write-Host "数据目录: $Root （便携模式）"
exit 0
