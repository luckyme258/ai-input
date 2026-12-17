#Requires -Version 5.1
<#
    ai-input 自检：一条命令看清这套装到底好不好

    检查六项，任何一项失败退出码为 1：
      1. 环境：64 位、PowerShell 版本、是否管理员
      2. 文件：comhost + 引擎 + 词典齐不齐
      3. 运行时：.NET 8 桌面运行时在不在"宿主能找到的位置"
      4. 注册表：HKCU 类注册指向的路径是否就是本目录；HKLM profile 与类别
      5. 探针：向 TSF 要一次 profile 描述（拿不到就说明系统不认这个输入法）
      6. 引擎：当前生效的是 cs 还是 zig，对应文件在不在

    第 5 项是唯一"真的问了系统"的检查，其余都是看现场。
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Continue'

$Root        = Split-Path -Parent $PSScriptRoot
$Clsid       = '{8f3c2a10-7d44-4c9b-9e2a-1b6d5a7c8f90}'
$ProfileGuid = '{9a1c7d42-3e6b-4f0a-8c5d-2b7e1f0a9c34}'
$TipKey      = "HKLM:\SOFTWARE\Microsoft\CTF\TIP\$Clsid\LanguageProfile\0x00000804\$ProfileGuid"
$CatKey      = "HKLM:\SOFTWARE\Microsoft\CTF\TIP\$Clsid\Category\Item\$Clsid\{34745C63-B2F0-4784-8B67-5E12C8701A31}"
$Comhost     = Join-Path $Root 'AiIme.Tsf.comhost.dll'

$fail = 0
function Pass([string]$Text) { Write-Host "  PASS  $Text" -ForegroundColor Green }
function Fail([string]$Text) { Write-Host "  FAIL  $Text" -ForegroundColor Red; $script:fail++ }
function Info([string]$Text) { Write-Host "        $Text" -ForegroundColor DarkGray }

Write-Host "ai-input selftest   $Root" -ForegroundColor Cyan

Write-Host ''
Write-Host '[1] 环境'
if ([Environment]::Is64BitProcess) { Pass '64 位进程' } else { Fail '32 位进程（TSF 需要 64 位宿主）' }
Info "PowerShell $($PSVersionTable.PSVersion)  OS $([Environment]::OSVersion.Version)"
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
Info "管理员: $isAdmin（自检不需要，只有安装/卸载需要）"

Write-Host ''
Write-Host '[2] 文件'
foreach ($name in @('AiIme.Tsf.comhost.dll','AiIme.Tsf.dll','AiIme.Tsf.deps.json','AiIme.Tsf.runtimeconfig.json','AiIme.Core.dll','aiime.dll','dict.bin')) {
    $p = Join-Path $Root $name
    if (Test-Path $p) { $len = (Get-Item $p).Length; Info ("{0,-32} {1,10:N0} B" -f $name, $len) }
    else { Fail "缺少 $name" }
}
if (Test-Path (Join-Path $Root 'portable.txt')) { Pass 'portable.txt 在（数据落本目录）' }
else { Info '没有 portable.txt → 数据走 %LOCALAPPDATA%\AiIme' }

Write-Host ''
Write-Host '[3] .NET 8 桌面运行时（宿主可达的位置）'
$roots = @()
if ($env:DOTNET_ROOT) { $roots += $env:DOTNET_ROOT }
foreach ($k in @('HKLM:\SOFTWARE\dotnet\Setup\InstalledVersions\x64','HKLM:\SOFTWARE\WOW6432Node\dotnet\Setup\InstalledVersions\x64')) {
    if (Test-Path $k) {
        $loc = (Get-ItemProperty $k -Name InstallLocation -ErrorAction SilentlyContinue).InstallLocation
        if ($loc) { $roots += $loc }
    }
}
$roots += (Join-Path $env:ProgramFiles 'dotnet')
$runtime = $null
foreach ($r in $roots) {
    $desktop = Join-Path $r 'shared\Microsoft.WindowsDesktop.App'
    if (-not (Test-Path $desktop)) { continue }
    $v = Get-ChildItem $desktop -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -like '8.*' } | Select-Object -First 1
    if ($v) { $runtime = $v.FullName; break }
}
if ($runtime) { Pass "找到 $runtime" } else { Fail '没找到，宿主加载 comhost 会报 0x80008083' }

Write-Host ''
Write-Host '[4] 注册表'
$hkcu = "HKCU:\Software\Classes\CLSID\$Clsid\InprocServer32"
if (Test-Path $hkcu) {
    $cur = (Get-ItemProperty $hkcu).'(default)'
    if ($cur -eq $Comhost) { Pass "HKCU 类注册指向本目录" }
    else { Fail "HKCU 指向别处: $cur（跑 relocate.ps1）" }
} else { Fail 'HKCU 里没有类注册（跑 install.ps1）' }

if (Test-Path "HKLM:\SOFTWARE\Classes\CLSID\$Clsid\InprocServer32") {
    Info '机器级 CLSID 也在: ' + (Get-ItemProperty "HKLM:\SOFTWARE\Classes\CLSID\$Clsid\InprocServer32").'(default)'
}

if (Test-Path $TipKey) {
    Pass 'HKLM 语言 profile 在'
    $en = (Get-ItemProperty $TipKey -Name Enable -ErrorAction SilentlyContinue).Enable
    $desc = (Get-ItemProperty $TipKey -Name Description -ErrorAction SilentlyContinue).Description
    Info "Description=$desc  Enable=$en"
    if ($en -ne 1) { Fail 'Enable 不是 1' }
} else { Fail 'HKLM 语言 profile 缺失（跑 install.ps1，需要一次管理员）' }

if (Test-Path $CatKey) { Pass 'HKLM 键盘类别在' } else { Fail 'HKLM 键盘类别缺失' }

Write-Host ''
Write-Host '[5] 探针（问一次系统）'
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
[ComImport, Guid("1f02b6c5-7842-4ee6-8a0b-9a24183a95ca"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IAiImeProfiles {
    int Register(IntPtr a);
    int Unregister(IntPtr a);
    int AddLanguageProfile(IntPtr a, ushort b, IntPtr c, IntPtr d, int e, IntPtr f, int g, uint h);
    int RemoveLanguageProfile(IntPtr a, ushort b, IntPtr c);
    int EnumInputProcessorInfo(IntPtr a);
    int GetDefaultLanguageProfile(ushort a, IntPtr b, out Guid c, out Guid d);
    int SetDefaultLanguageProfile(ushort a, ref Guid b, ref Guid c);
    int ActivateLanguageProfile(ref Guid a, ushort b, ref Guid c);
    int GetActiveLanguageProfile(ref Guid a, out ushort b, out Guid c);
    int GetLanguageProfileDescription(ref Guid a, ushort b, ref Guid c, out IntPtr d);
}
public static class AiImeProbe {
    [DllImport("ole32.dll")] static extern int CoInitializeEx(IntPtr p, uint f);
    [DllImport("ole32.dll")] static extern int CoCreateInstance(ref Guid c, IntPtr o, uint ctx, ref Guid i, out IntPtr p);
    public static string Ask(string clsidText, ushort langid, string profileText) {
        CoInitializeEx(IntPtr.Zero, 0);
        Guid manager = new Guid("33c53a50-f456-4884-b049-85fd643ecfed");
        Guid iid = new Guid("1f02b6c5-7842-4ee6-8a0b-9a24183a95ca");
        IntPtr ppv;
        int hr = CoCreateInstance(ref manager, IntPtr.Zero, 1, ref iid, out ppv);
        if (hr != 0) return "CoCreateInstance 0x" + hr.ToString("X8");
        object raw = Marshal.GetObjectForIUnknown(ppv);
        IAiImeProfiles svc = (IAiImeProfiles)raw;
        Guid clsid = new Guid(clsidText);
        Guid profile = new Guid(profileText);
        IntPtr bstr;
        hr = svc.GetLanguageProfileDescription(ref clsid, langid, ref profile, out bstr);
        if (hr != 0) return "GetLanguageProfileDescription 0x" + hr.ToString("X8");
        string s = Marshal.PtrToStringBSTR(bstr);
        Marshal.FreeBSTR(bstr);
        return "OK:" + s;
    }
}
"@
try {
    $answer = [AiImeProbe]::Ask($Clsid, 0x0804, $ProfileGuid)
    if ($answer.StartsWith('OK:')) { Pass ('系统认得: ' + $answer.Substring(3)) }
    else { Fail "系统不认: $answer" }
} catch {
    Fail ('探针异常: ' + $_.Exception.Message)
}

Write-Host ''
Write-Host '[6] 引擎'
$mode = 'cs'
$from = '默认'
# 数据目录必须和运行时同一套规则，否则这里读到的 engine.txt 不是引擎真正读的那个。
$dataDir = Join-Path $env:LOCALAPPDATA 'AiIme'
if ($env:AIIME_HOME) { $dataDir = $env:AIIME_HOME }
elseif (Test-Path (Join-Path $Root 'portable.txt')) { $dataDir = $Root }
if ($env:AIIME_ENGINE) { $mode = $env:AIIME_ENGINE; $from = '环境变量 AIIME_ENGINE' }
else {
    $modeFile = Join-Path $dataDir 'engine.txt'
    if (Test-Path $modeFile) {
        $txt = (Get-Content $modeFile -Raw).Trim()
        if ($txt.Length -gt 0) { $mode = $txt; $from = $modeFile }
    }
}
Info "数据目录=$dataDir"
Info "模式=$mode  来源=$from"
if ($mode -eq 'zig') {
    if (Test-Path (Join-Path $Root 'aiime.dll')) { Pass 'Zig 模式，aiime.dll 在' } else { Fail 'Zig 模式但缺 aiime.dll' }
    if (Test-Path (Join-Path $Root 'dict.bin')) { Pass 'Zig 模式，dict.bin 在' } else { Fail 'Zig 模式但缺 dict.bin' }
} else {
    Pass 'C# 模式（Trie 词典）'
}

Write-Host ''
if ($fail -eq 0) {
    Write-Host '全部通过。' -ForegroundColor Green
    exit 0
} else {
    Write-Host "$fail 项失败。" -ForegroundColor Red
    exit 1
}
