namespace AiIme.Core.Models;

/// <summary>
/// 一条候选词。
/// </summary>
public sealed class Candidate
{
    /// <summary>显示给用户的文本（上屏文本）。</summary>
    public string Text { get; init; } = string.Empty;

    /// <summary>命中的拼音串（全拼或首字母）。</summary>
    public string Pinyin { get; init; } = string.Empty;

    /// <summary>词库里的首字母串（如 "nh"）。仅用于判定首字母兜底时是否完全匹配。</summary>
    public string Initials { get; init; } = string.Empty;

    /// <summary>来源：基础词库 / 用户学习 / 自造短语。</summary>
    public CandidateSource Source { get; init; }

    /// <summary>排序分（由 Ranking 层计算，越大越靠前）。</summary>
    public double Score { get; set; }

    /// <summary>基础通用词频（0~1，来自词库）。</summary>
    public double BaseFrequency { get; init; }

    /// <summary>
    /// 拼音是否与本次查询完全一致（而不是仅仅前缀命中）。
    /// 例如查 "nihao" 时，"你好"(ni hao) 是精确匹配，"你好吗"(ni hao ma) 不是。
    /// </summary>
    public bool Exact { get; set; }

    /// <summary>
    /// 词条在词库中的载入序号（= TSV 行号）。只用来给同分候选一个确定、可复现的顺序。
    /// 与 <c>dict.bin</c> 的 entries 下标一致（两端都按文件名排序加载同名 TSV）。
    /// </summary>
    public int EntryIndex { get; init; }

    /// <summary>
    /// 召回与同分的四级全序：拼音完全匹配 → 基础词频降序 → 短词优先 → 词条序号。
    ///
    /// 为什么需要它：基础词频归一化后绝大多数词都是 1.0，只比 base 的排序会退化成
    /// "词库迭代顺序"——同一批候选两次运行可能给出不同结果，跨引擎更不可能一致。
    /// 加上后两级（词长、序号）后成为一个全序，任何输入的结果都是唯一的。
    ///
    /// 与 <c>zig/src/model.zig</c> 的 <c>better()</c> 逐条对齐，改这里必须同步改那边。
    /// </summary>
    /// <returns>负数表示 a 应排在 b 前面。</returns>
    public static int CompareKey(Candidate a, Candidate b)
    {
        if (a.Exact != b.Exact) return a.Exact ? -1 : 1;

        if (a.BaseFrequency != b.BaseFrequency)
        {
            return a.BaseFrequency > b.BaseFrequency ? -1 : 1;
        }

        int la = a.Text.Length, lb = b.Text.Length;
        if (la != lb) return la < lb ? -1 : 1;

        return a.EntryIndex.CompareTo(b.EntryIndex);
    }
}

public enum CandidateSource
{
    /// <summary>内置/开源基础词库。</summary>
    Dictionary,

    /// <summary>用户历史输入学习得到。</summary>
    Learned,

    /// <summary>用户手动添加的自造词/短语。</summary>
    UserPhrase,
}
