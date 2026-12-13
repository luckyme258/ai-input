using AiIme.Core.Learning;
using AiIme.Core.Models;
using AiIme.Core.Ranking;

namespace AiIme.Core.Zig;

/// <summary>
/// 「什么都不做」的排序器：候选已经由 Zig 引擎排好，原样返回。
///
/// 为什么还需要它：<see cref="MainWindow"/> 和 TSF 侧都持有一个
/// <see cref="CandidateRanker"/>（走 Zig 引擎时外壳也会走到排序这一步）。
/// 让它继承 CandidateRanker 而不是把那些调用点全部改成可空，
/// 是为了让两条引擎路径的装配形状完全一致——灰度切换只需要换工厂里的一行。
///
/// 注意 <see cref="CandidateRanker.Rank"/> 是 virtual，这里覆写它；
/// 千万不要在这里调 base，那会用 C# 的权重把 Zig 的分数覆盖掉。
/// </summary>
public sealed class PassThroughRanker : CandidateRanker
{
    public PassThroughRanker() : base(new NoopStore())
    {
    }

    public override IReadOnlyList<Candidate> Rank(IEnumerable<Candidate> candidates, InputContext context)
        => candidates as IReadOnlyList<Candidate> ?? candidates.ToList();

    /// <summary>
    /// Zig 模式下 C# 不再读学习数据（读也在 Zig 那边），
    /// 这个桩只为满足基类构造函数要求，任何调用都返回 0 / 空。
    /// </summary>
    private sealed class NoopStore : IUserProfileStore
    {
        public double GetWordFrequency(string word) => 0;

        public void AddWordFrequency(string word, double weight = 1.0)
        {
        }

        public long GetBigramCount(string previous, string next) => 0;

        public void AddBigram(string previous, string next)
        {
        }

        public long GetTrigramCount(string w1, string w2, string next) => 0;

        public void AddTrigram(string w1, string w2, string next)
        {
        }

        public void DecayFrequencies(double factor)
        {
        }

        public void Reset()
        {
        }
    }
}
