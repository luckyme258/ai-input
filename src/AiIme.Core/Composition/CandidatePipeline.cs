using AiIme.Core.Dictionary;
using AiIme.Core.Models;
using AiIme.Core.Ranking;

namespace AiIme.Core.Composition;

/// <summary>
/// 召回 + 排序的唯一入口。
///
/// 存在的理由：两条引擎路的调用形状不同，而这个分叉**不该在外壳里复制**。
///   · C# 路：<c>Recall(pinyin)</c> 拿一批候选，再交给 <see cref="CandidateRanker"/> 打分排序；
///   · Zig 路：<c>Recall(pinyin, context, max)</c> 一次把召回和排序都做完（排序在 C 侧）。
///
/// 以前这个 if 分别写在 WPF 的 `MainWindow` 和 TSF 的 `CompositionState` 里，
/// 只要有一处漏了，就会出现"某个宿主里 bigram 分没生效"这种极难排查的差异。
/// 现在两处都走这里。
/// </summary>
public sealed class CandidatePipeline
{
    private readonly IPinyinDictionary _dictionary;
    private readonly CandidateRanker _ranker;

    public CandidatePipeline(IPinyinDictionary dictionary, CandidateRanker ranker)
    {
        _dictionary = dictionary ?? throw new ArgumentNullException(nameof(dictionary));
        _ranker = ranker ?? throw new ArgumentNullException(nameof(ranker));
    }

    /// <summary>当前走的是不是 Zig 引擎（排序在 C 侧）。</summary>
    public bool IsZig => _dictionary is IPinyinEngine;

    /// <param name="max">上限，只对 Zig 路生效（C# 路由词典自身的 MaxRecall 控制）。</param>
    public IReadOnlyList<Candidate> Query(string pinyin, InputContext context, int max = 20)
    {
        if (_dictionary is IPinyinEngine engine)
        {
            return engine.Recall(pinyin, context, max);
        }

        return _ranker.Rank(_dictionary.Recall(pinyin), context);
    }
}
