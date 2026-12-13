using System.Text.Json;
using AiIme.Core.Dictionary;
using AiIme.Core.Learning;
using AiIme.Core.Models;

namespace AiIme.Core.Zig;

/// <summary>
/// 用 Zig 引擎（<c>aiime.dll</c>）替换 C# 的 Trie 词典 + 排序器。
///
/// 它同时实现两个接口：
///   * <see cref="IPinyinDictionary"/> 保证旧代码（TSF 侧、现有调用点）能直接替换；
///   * <see cref="IPinyinEngine"/> 让外壳能用带上下文的一次调用拿到已排序结果。
///
/// 关键差异要记住：**排序发生在 C 侧**。所以外壳走这条路时不能再调
/// <see cref="Ranking.CandidateRanker"/>，否则就是拿 C# 的权重把 Zig 排好的顺序再打乱一遍。
/// </summary>
public sealed class ZigDictionary : IPinyinDictionary, IPinyinEngine, IDisposable, ILearnSink
{
    private readonly ZigEngine _engine;

    public ZigDictionary(ZigEngine engine) => _engine = engine;

    // ---------------- ILearnSink ----------------
    //
    // 只更新 C 侧内存快照。落盘由 C# 的 SqliteProfileStore 负责（唯一写者），
    // HabitLearner 会先写盘再回调这里，两边加的是同一份增量。

    public void OnWordFrequency(string word, double weight) => _engine.LearnWord(word, weight);

    public void OnBigram(string previous, string next) => _engine.LearnBigram(previous, next);

    public void OnTrigram(string w1, string w2, string next) => _engine.LearnTrigram(w1, w2, next);

    /// <summary>
    /// 无上下文召回。保留它是为了让 <see cref="IPinyinDictionary"/> 的旧调用点能工作，
    /// 但这样拿不到 bigram/trigram 分——真要用上下文请走 <see cref="IPinyinEngine"/>。
    /// </summary>
    public IReadOnlyList<Candidate> Recall(string pinyinPrefix)
        => Recall(pinyinPrefix, new InputContext(), 20);

    public IReadOnlyList<Candidate> Recall(string pinyinPrefix, InputContext context, int max = 20)
    {
        if (string.IsNullOrWhiteSpace(pinyinPrefix)) return Array.Empty<Candidate>();

        var json = _engine.RecallJson(pinyinPrefix, context.PreviousWords, max);
        return Parse(json);
    }

    /// <summary>没有"重载"的概念：词典在 DLL 打开时一次读入，进程内常驻。</summary>
    public void Load()
    {
    }

    public void Dispose() => _engine.Dispose();

    private static List<Candidate> Parse(string json)
    {
        var list = new List<Candidate>();
        using var doc = JsonDocument.Parse(json);
        foreach (var e in doc.RootElement.EnumerateArray())
        {
            list.Add(new Candidate
            {
                Text = e.GetProperty("t").GetString() ?? string.Empty,
                Pinyin = e.GetProperty("p").GetString() ?? string.Empty,
                BaseFrequency = e.GetProperty("b").GetDouble(),
                Score = e.GetProperty("s").GetDouble(),
                Exact = e.TryGetProperty("e", out var ex) && ex.GetBoolean(),
                Source = CandidateSource.Dictionary,
            });
        }
        return list;
    }
}
