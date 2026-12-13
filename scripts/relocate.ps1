#Requires -Version 5.1
<#
    ai-input 换目录：把 HKCU 的类注册重新指向"脚本所在包"的当前路径

    用途：整个文件夹挪到别处（换盘、放 U 盘、拷到另一台同用户机器）之后，
    只需要跑这一条。不需要管理员 —— 因为 COM 类注册在 HKCU 下。

    注意：机器级 profile 里的 profile 定义不记路径，只有 CLSID 的 InprocServer32
    记路径，所以换目录不需要碰 HKLM。
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$Root    = Split-Path -Parent $PSScriptRoot
$Clsid   = '{8f3c2a10-7d44-4c9b-9e2a-1b6d5a7c8f90}'
$Comhost = Join-Path $Root 'AiIme.Tsf.comhost.dll'
$clsidKey = "HKCU:\Software\Classes\CLSID\$Clsid\InprocServer32"

if (-not (Test-Path $Comhost)) {
    Write-Host "XX  当前目录缺 comhost: $Comhost" -ForegroundColor Red
    exit 1
}

if (-not (Test-Path $clsidKey)) {
    Write-Host "!!  还没安装过。先跑 install.ps1" -ForegroundColor Yellow
    exit 2
}

$old = (Get-ItemProperty -Path $clsidKey).'(default)'
Set-ItemProperty -Path $clsidKey -Name '(default)' -Value $Comhost
Set-ItemProperty -Path $clsidKey -Name 'ThreadingModel' -Value 'Both'

Write-Host "   旧路径: $old"
Write-Host "   新路径: $Comhost" -ForegroundColor Green

if ($old -ne $Comhost) {
    Write-Host ''
    Write-Host '已改指向。正在运行的宿主（浏览器/Word）里还是旧的那份，重启它们即可。' -ForegroundColor Yellow
}
exit 0
