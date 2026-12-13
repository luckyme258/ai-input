# 学习回调冒烟：验证 ai_ime_learn* 能不能在同一次会话里立刻改变排序。
#
#   pwsh -NoProfile -File testdata\learn_smoke.ps1
#
# 为什么要这个脚本：Zig 侧把 profile.db 读成内存快照，如果学习只写盘不同步快照，
# 用户会觉得"这输入法学不会东西"，要重启才生效。这里直接卡住这个行为。

$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$dll = (Resolve-Path (Join-Path $here '..\zig-out\bin\aiime.dll')).Path
$dict = (Resolve-Path (Join-Path $here '..\dict.bin')).Path
$prof = (Resolve-Path (Join-Path $here '..\testdata\profile.db')).Path

$src = @'
using System;
using System.Runtime.InteropServices;

public static class AiImeLearn {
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
    public static extern int ai_ime_learn(
        IntPtr h, [MarshalAs(UnmanagedType.LPUTF8Str)] string word, double delta);

    [DllImport(@"__DLL__", CallingConvention = CallingConvention.Cdecl)]
    public static extern int ai_ime_learn_bigram(
        IntPtr h,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string prev,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string next);

    [DllImport(@"__DLL__", CallingConvention = CallingConvention.Cdecl)]
    public static extern int ai_ime_learn_trigram(
        IntPtr h,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string w1,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string w2,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string next);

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

$h = [AiImeLearn]::ai_ime_open($dict, $prof)
if ($h -eq [IntPtr]::Zero) { Write-Host "open 失败: $([AiImeLearn]::Err())" -ForegroundColor Red; exit 1 }

function TopN([string]$py, [string]$prev, [int]$n) {
    $json = [AiImeLearn]::Recall($h, $py, $prev, $n)
    if ($null -eq $json) { throw "recall 失败: $([AiImeLearn]::Err())" }
    return ($json | ConvertFrom-Json)
}

$fail = 0
try {
    # ① 同会话词频：世界杯 初始不在前二
    $before = TopN 'shijie' '' 3
    Write-Host ("学之前 shijie → " + (($before | ForEach-Object { $_.t }) -join ' '))

    # 普通上屏 +1 不够明显，用纠正权重堆到能翻盘（等价于用户连续纠正 10 次）
    for ($i = 0; $i -lt 10; $i++) {
        if ([AiImeLearn]::ai_ime_learn($h, '世界杯', 2.0) -ne 1) { throw "ai_ime_learn 返回失败: $([AiImeLearn]::Err())" }
    }

    $after = TopN 'shijie' '' 3
    Write-Host ("学之后 shijie → " + (($after | ForEach-Object { $_.t }) -join ' '))
    if ($after[0].t -ne '世界杯') {
        Write-Host "✗ 词频学习没有立刻生效（期望首项 世界杯）" -ForegroundColor Red
        $fail++
    } else {
        Write-Host "✓ 词频学习同会话生效"
    }

    # ② bigram：上文 世界 之后，世界杯 应该被抬起来（1.5 * log10(1+20) ≈ 1.98）
    $bg = [AiImeLearn]::ai_ime_learn_bigram($h, '世界', '世界杯')
    $bg2 = [AiImeLearn]::ai_ime_learn_trigram($h, '新', '世界', '世界杯')
    if ($bg -ne 1 -or $bg2 -ne 1) { throw "ngram 学习返回失败: $([AiImeLearn]::Err())" }

    $scored = TopN 'shijie' '世界' 3
    $hit = $scored | Where-Object { $_.t -eq '世界杯' }
    if ($null -eq $hit -or $hit.s -le $after[0].s) {
        Write-Host "✗ bigram/trigram 没有进入打分" -ForegroundColor Red
        $fail++
    } else {
        Write-Host ("✓ ngram 学习进入打分（世界杯 score {0:N4}）" -f $hit.s)
    }

    # ③ 没有记忆库时应该"安静地失败"，而不是崩或抛异常
    $h2 = [AiImeLearn]::ai_ime_open($dict, '')
    try {
        $r = [AiImeLearn]::ai_ime_learn($h2, '世界杯', 1.0)
        if ($r -ne 0) { Write-Host "✗ 无记忆库时 ai_ime_learn 应返回 0" -ForegroundColor Red; $fail++ }
        else { Write-Host "✓ 无记忆库时返回 0 并留错误信息：$([AiImeLearn]::Err())" }
    }
    finally { [AiImeLearn]::ai_ime_close($h2) }
}
finally {
    [AiImeLearn]::ai_ime_close($h)
}

if ($fail -ne 0) { Write-Host "学习冒烟失败 $fail 项" -ForegroundColor Red; exit 1 }
Write-Host '学习冒烟全部通过 ✅'
