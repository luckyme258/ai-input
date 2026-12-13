using System.Runtime.InteropServices;

namespace AiIme.Core.Zig;

/// <summary>
/// <c>aiime.dll</c>（Zig 引擎）的 P/Invoke 封装。
///
/// 与 C 侧的全部约定都在这里，别的类不应该再碰 DllImport：
///   * 字符串一律 UTF-8（<see cref="UnmanagedType.LPUTF8Str"/>），不是 UTF-16；
///   * <c>ai_ime_recall</c> 返回的指针必须交给 <c>ai_ime_free</c> 释放，不能自己 Marshal.FreeHGlobal；
///   * 返回 null 就去看 <c>ai_ime_last_error</c>，C 侧把原因存在 threadlocal 里。
///
/// 这个类不做任何业务判断，只负责"把字节搬过来"。
/// </summary>
public sealed class ZigEngine : IDisposable
{
    // 与 aiime.dll 的名字一致；dll 由 csproj 拷到输出目录。
    private const string Dll = "aiime";

    private IntPtr _handle;

    private ZigEngine(IntPtr handle) => _handle = handle;

    // ---------------- native ----------------

    [DllImport(Dll, CallingConvention = CallingConvention.Cdecl)]
    private static extern uint ai_ime_version();

    [DllImport(Dll, CallingConvention = CallingConvention.Cdecl)]
    private static extern IntPtr ai_ime_open(
        [MarshalAs(UnmanagedType.LPUTF8Str)] string dict,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string profile);

    [DllImport(Dll, CallingConvention = CallingConvention.Cdecl)]
    private static extern void ai_ime_close(IntPtr h);

    [DllImport(Dll, CallingConvention = CallingConvention.Cdecl)]
    private static extern IntPtr ai_ime_recall(
        IntPtr h,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string pinyin,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string prev,
        int max);

    [DllImport(Dll, CallingConvention = CallingConvention.Cdecl)]
    private static extern void ai_ime_free(IntPtr s);

    [DllImport(Dll, CallingConvention = CallingConvention.Cdecl)]
    private static extern int ai_ime_learn(
        IntPtr h,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string word,
        double delta);

    [DllImport(Dll, CallingConvention = CallingConvention.Cdecl)]
    private static extern int ai_ime_learn_bigram(
        IntPtr h,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string prev,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string next);

    [DllImport(Dll, CallingConvention = CallingConvention.Cdecl)]
    private static extern int ai_ime_learn_trigram(
        IntPtr h,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string w1,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string w2,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string next);

    [DllImport(Dll, CallingConvention = CallingConvention.Cdecl)]
    private static extern IntPtr ai_ime_last_error();

    // ---------------- 公共 ----------------

    /// <summary>ABI 版本，壳启动时比对，防止 dll 与壳错配。</summary>
    public static string VersionText
    {
        get
        {
            var v = ai_ime_version();
            return $"{(v >> 16) & 0xFFFF}.{v & 0xFFFF}";
        }
    }

    /// <summary>最近一次失败原因；成功时返回 null。</summary>
    public static string? LastError()
    {
        var p = ai_ime_last_error();
        return p == IntPtr.Zero ? null : Marshal.PtrToStringUTF8(p);
    }

    /// <summary>
    /// 打开引擎。<paramref name="profilePath"/> 传 null/空串即"没有个人记忆"。
    /// 记忆库损坏不会导致失败——C 侧会降级成无记忆并留一条 last_error。
    /// </summary>
    public static ZigEngine Open(string dictPath, string? profilePath)
    {
        var h = ai_ime_open(dictPath, profilePath ?? string.Empty);
        if (h == IntPtr.Zero)
        {
            throw new InvalidOperationException($"aiime.dll 打开失败：{LastError() ?? "未知原因"}");
        }
        return new ZigEngine(h);
    }

    /// <summary>
    /// 召回 + 排序，返回 JSON 原文。
    /// <paramref name="previousWords"/> 是已上屏的词，C 侧只取最后两个算 bigram/trigram。
    /// </summary>
    public string RecallJson(string pinyin, IReadOnlyList<string> previousWords, int max = 20)
    {
        ObjectDisposedException.ThrowIf(_handle == IntPtr.Zero, this);

        // C 侧用 '|' 分隔（词本身可能含空格，所以不能用空格）。
        var prev = previousWords.Count == 0
            ? string.Empty
            : string.Join('|', previousWords.Count > 2
                ? previousWords.Skip(previousWords.Count - 2)
                : previousWords);

        var p = ai_ime_recall(_handle, pinyin, prev, max);
        if (p == IntPtr.Zero)
        {
            throw new InvalidOperationException($"aiime.dll 召回失败：{LastError() ?? "未知原因"}");
        }

        try
        {
            return Marshal.PtrToStringUTF8(p) ?? "[]";
        }
        finally
        {
            ai_ime_free(p);
        }
    }

    // ---------------- 学习回调 ----------------
    //
    // 只在**写盘成功之后**调用：磁盘的唯一写者是 C# 的 SqliteProfileStore，
    // 这里只把同一份增量同步进 C 侧内存快照，让本次会话就能感受到变化。
    // 没有记忆库（纯词典模式）时 C 侧返回 0，这不是错误。

    /// <summary>词频 +<paramref name="delta"/>。返回 false 表示内存快照没更新成功。</summary>
    public bool LearnWord(string word, double delta)
    {
        ObjectDisposedException.ThrowIf(_handle == IntPtr.Zero, this);
        return ai_ime_learn(_handle, word, delta) != 0;
    }

    public bool LearnBigram(string previous, string next)
    {
        ObjectDisposedException.ThrowIf(_handle == IntPtr.Zero, this);
        return ai_ime_learn_bigram(_handle, previous, next) != 0;
    }

    public bool LearnTrigram(string w1, string w2, string next)
    {
        ObjectDisposedException.ThrowIf(_handle == IntPtr.Zero, this);
        return ai_ime_learn_trigram(_handle, w1, w2, next) != 0;
    }

    public void Dispose()
    {
        if (_handle == IntPtr.Zero) return;
        ai_ime_close(_handle);
        _handle = IntPtr.Zero;
    }
}
