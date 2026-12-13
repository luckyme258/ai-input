#Requires -Version 5.1
<#
    ai-input 卸载：与自己安装的每一项对称清理

    做的事：
      1. 删 HKCU 的 COM 类注册（用户级，不需要管理员）
      2. 提权删 HKLM 的语言 profile、类别与机器级 CLSID
      3. 可选 -PurgeData 删个人数据（记忆库、引擎开关、日志）

    不删：词典、dll、脚本本身 —— 那是程序，不是数据。
#>
[CmdletBinding()]
param(
    [switch]$PurgeData
)

$ErrorActionPreference = 'Stop'

$Root    = Split-Path -Parent $PSScriptRoot
$Clsid   = '{8f3c2a10-7d44-4c9b-9e2a-1b6d5a7c8f90}'
$ToolExe = Join-Path $Root 'AiIme.Tsf.RegisterTool.exe'

function Step([string]$Text) { Write-Host "== $Text" -ForegroundColor Cyan }
function Ok([string]$Text)   { Write-Host "   OK  $Text" -ForegroundColor Green }
function Warn([string]$Text) { Write-Host "   !!  $Text" -ForegroundColor Yellow }

Step '1/3 删除用户级 COM 类注册'
$clsidKey = "HKCU:\Software\Classes\CLSID\$Clsid"
if (Test-Path $clsidKey) {
    Remove-Item -Path $clsidKey -Recurse -Force
    Ok 'HKCU CLSID 已删除'
} else {
    Ok '本来就没有'
}

Step '2/3 删除机器级 profile / 类别 / CLSID'
$machineAlive = (Test-Path "HKLM:\SOFTWARE\Microsoft\CTF\TIP\$Clsid") -or
                (Test-Path "HKLM:\SOFTWARE\Classes\CLSID\$Clsid")
if ($machineAlive) {
    if (-not (Test-Path $ToolExe)) {
        Warn "缺少注册工具，跳过机器级清理: $ToolExe"
    } else {
        Warn '需要一次管理员授权'
        $proc = Start-Process -FilePath $ToolExe -ArgumentList 'unregister' `
            -WorkingDirectory $Root -Verb RunAs -Wait -PassThru
        if ($proc.ExitCode -ne 0) { Warn "注册工具退出码 $($proc.ExitCode)，可能需要手动清理" }
        else { Ok '机器级部分已清理' }
    }
} else {
    Ok '本来就没有'
}

Step '3/3 个人数据'
$dataFiles = @('profile.db', 'engine.txt', 'shell.log', 'portable.txt')
$logsDir = Join-Path $Root 'logs'
if ($PurgeData) {
    foreach ($f in $dataFiles) {
        $p = Join-Path $Root $f
        if (Test-Path $p) { Remove-Item $p -Force }
    }
    if (Test-Path $logsDir) { Remove-Item $logsDir -Recurse -Force }
    Ok '已删除（记忆库、引擎开关、日志）'
} else {
    Ok '保留。要连数据一起删，加 -PurgeData'
}

Write-Host ''
Write-Host '卸载完成。' -ForegroundColor Green
Write-Host '重启一次 ctfmon.exe（或注销重登），输入法列表才会刷新。'
exit 0
