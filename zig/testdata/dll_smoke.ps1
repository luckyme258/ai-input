# aiime.dll 冒烟测试：用真正的 Windows DLL 加载 + P/Invoke 调一遍，
# 而不是"Zig 里能编译过"就算数。
#
#   powershell -File testdata\dll_smoke.ps1
#
# 这一步验的是 C ABI 的三件事：句柄能开、JSON 能出、内存能还。

$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$dll = (Resolve-Path (Join-Path $here '..\zig-out\bin\aiime.dll')).Path
$dict = (Resolve-Path (Join-Path $here '..\dict.bin')).Path
$prof = (Resolve-Path (Join-Path $here '..\testdata\profile.db')).Path

Write-Host "DLL : $dll"
Write-Host "词典: $dict"
Write-Host "记忆: $prof"

$src = @'
using System;
using System.Runtime.InteropServices;

public static class AiIme {
    [DllImport(@"__DLL__", CallingConvention = CallingConvention.Cdecl)]
    public static extern uint ai_ime_version();

    [DllImport(@"__DLL__", CallingConvention = CallingConvention.Cdecl)]
    public static extern IntPtr ai_ime_open(
        [MarshalAs(UnmanagedType.LPUTF8Str)] string dict,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string profile);

    [DllImport(@"__DLL__", CallingConvention = CallingConvention.Cdecl)]
    public static extern void ai_ime_close(IntPtr h);

    [DllImport(@"__DLL__", CallingConvention = CallingConvention.Cdecl)]
    public static extern IntPtr ai_ime_recall(
        IntPtr h,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string pinyin,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string prev,
        int max);

    [DllImport(@"__DLL__", CallingConvention = CallingConvention.Cdecl)]
    public static extern void ai_ime_free(IntPtr s);

    [DllImport(@"__DLL__", CallingConvention = CallingConvention.Cdecl)]
    public static extern IntPtr ai_ime_last_error();

    public static string Err() {
        IntPtr p = ai_ime_last_error();
        return p == IntPtr.Zero ? null : Marshal.PtrToStringUTF8(p);
    }

    public static string Recall(IntPtr h, string py, string prev, int max) {
        IntPtr r = ai_ime_recall(h, py, prev, max);
        if (r == IntPtr.Zero) return null;
        try { return Marshal.PtrToStringUTF8(r); } finally { ai_ime_free(r); }
    }
}
'@.Replace('__DLL__', $dll)

Add-Type -TypeDefinition $src -Language CSharp

$v = [AiIme]::ai_ime_version()
Write-Host ("version = 0x{0:X8} (abi {1}.{2})" -f $v, ($v -shr 16), ($v -band 0xffff))

$sw = [Diagnostics.Stopwatch]::StartNew()
$h = [AiIme]::ai_ime_open($dict, $prof)
$sw.Stop()
if ($h -eq [IntPtr]::Zero) {
    Write-Host "open 失败: $([AiIme]::Err())" -ForegroundColor Red
    exit 1
}
Write-Host ("open 成功，耗时 {0:N1} ms" -f $sw.Elapsed.TotalMilliseconds)

try {
    $cases = @(
        @{ py = 'nihao'; prev = '' },
        @{ py = 'shijie'; prev = '你好' },
        @{ py = 'wo'; prev = '' },
        @{ py = 'zhong'; prev = '' },
        @{ py = 'ni'; prev = '' }
    )
    foreach ($c in $cases) {
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $json = [AiIme]::Recall($h, $c.py, $c.prev, 5)
        $sw.Stop()
        if ($null -eq $json) {
            Write-Host ("[{0}] 失败: {1}" -f $c.py, [AiIme]::Err()) -ForegroundColor Red
            continue
        }
        Write-Host ("[{0}] {1,6:N0} µs  {2}" -f $c.py, ($sw.Elapsed.TotalMilliseconds * 1000), $json)
    }

    # 1000 次连续调用的平均耗时（含 P/Invoke 与 JSON 序列化）
    $sw = [Diagnostics.Stopwatch]::StartNew()
    for ($i = 0; $i -lt 1000; $i++) { $null = [AiIme]::Recall($h, 'nihao', '', 9) }
    $sw.Stop()
    Write-Host ("1000 次 recall 平均 {0:N1} µs/次" -f ($sw.Elapsed.TotalMilliseconds * 1000 / 1000))
}
finally {
    [AiIme]::ai_ime_close($h)
    Write-Host 'close 完成（无崩溃即为通过）'
}
