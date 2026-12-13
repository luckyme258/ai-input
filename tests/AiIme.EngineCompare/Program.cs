using AiIme.Core.Dictionary;
using AiIme.Core.Models;
using AiIme.Core.Ranking;
using AiIme.Core.Store;
using AiIme.Core.Zig;

namespace AiIme.EngineCompare;

/// <summary>
/// 双跑对拍：同一批拼音，分别用 C# 引擎（Trie + CandidateRanker）和 Zig 引擎（aiime.dll）
/// 取前 N 个候选，逐条比对文本是否完全一致。
///
/// 用法：
///   aiime-compare                 # 用默认查询集
///   aiime-compare ni nihao wo     # 指定查询
///   aiime-compare --top 5 ni      # 指定条数
///
/// 退出码：全一致 0，有差异 1（可以直接挂到 CI 上）。
/// </summary>
internal static class Program
{
    private static readonly string[] DefaultQueries =
    {
        "a", "n", "ni", "nihao", "nihaoma", "shijie",
        "zh", "zhong", "xian", "w", "ceshi", "shurufa",
    };

    private static int Main(string[] args)
    {
        var top = 10;
        var queries = new List<string>();

        for (var i = 0; i < args.Length; i++)
        {
            if (args[i] == "--top" && i + 1 < args.Length && int.TryParse(args[++i], out var t)) top = t;
            else queries.Add(args[i]);
        }

        if (queries.Count == 0) queries.AddRange(DefaultQueries);

        // C# 侧
        var dictDir = DictPaths.ResolveDefaultDirectory();
        var csharpDict = new TrieDictionary(dictDir);
        csharpDict.Load();

        using var store = new SqliteProfileStore();
        var ranker = new CandidateRanker(store);

        // Zig 侧：优先 dict.bin（就在输出目录里），没有就退回 TSV 目录
        var zigDictPath = ResolveZigDict(dictDir);

        // 记忆库必须和 C# 侧**同一个文件**：否则一边带着用户词频、一边空记忆，
        // 差出来的不是引擎差异，而是"输入没对齐"。
        var profilePath = ResolveProfile();
        using var zigEngine = ZigEngine.Open(zigDictPath, profilePath);
        var zigDict = new ZigDictionary(zigEngine);

        Console.WriteLine($"C#  词典: {dictDir}");
        Console.WriteLine($"Zig 词典: {zigDictPath}");
        Console.WriteLine($"记忆库  : {profilePath ?? "(无)"}");
        Console.WriteLine($"Zig ABI : {ZigEngine.VersionText}");
        Console.WriteLine($"比对条数: 前 {top} 个候选\n");

        var ctx = new InputContext();
        var mismatched = 0;

        foreach (var q in queries)
        {
            var a = ranker.Rank(csharpDict.Recall(q), ctx).Take(top).Select(c => c.Text).ToList();
            var b = zigDict.Recall(q, ctx, top).Select(c => c.Text).ToList();

            var same = a.SequenceEqual(b);
            if (!same) mismatched++;

            Console.WriteLine($"{(same ? "✓" : "✗")} {q}");
            Console.WriteLine($"    C# : {string.Join(" ", a)}");
            if (!same) Console.WriteLine($"    Zig: {string.Join(" ", b)}");
        }

        Console.WriteLine();
        Console.WriteLine(mismatched == 0
            ? $"全部 {queries.Count} 条一致 ✅"
            : $"{mismatched}/{queries.Count} 条有差异");

        return mismatched == 0 ? 0 : 1;
    }

    private static string ResolveZigDict(string fallbackDir)
    {
        var baseDir = AppContext.BaseDirectory;
        foreach (var name in new[] { "dict.bin", Path.Combine("data", "dict.bin") })
        {
            var p = Path.Combine(baseDir, name);
            if (File.Exists(p)) return p;
        }
        return fallbackDir;
    }

    /// <summary>与 <c>SqliteProfileStore</c> 的默认路径保持一致。</summary>
    private static string? ResolveProfile()
    {
        var path = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "AiIme", "profile.db");
        return File.Exists(path) ? path : null;
    }
}
