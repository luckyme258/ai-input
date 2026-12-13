using AiIme.Core.Models;

namespace AiIme.Core.Dictionary;

/// <summary>
/// 「已经排好序」的引擎接口：一次调用同时完成召回与排序。
///
/// 存在的理由：Zig 引擎把 rank 放在引擎内部（bigram/trigram 与用户词频都在它那边），
/// 而 <see cref="IPinyinDictionary.Recall(string)"/> 只传拼音、拿不到上文的词，
/// 排序信息就丢了。所以给它一条独立的、带上下文的入口。
///
/// 只实现了 <see cref="IPinyinDictionary"/> 的旧词典（TrieDictionary）不走这条路，
/// 外壳按 `is IPinyinEngine` 判断，两条路可以共存——这正是 M3 灰度需要的能力。
/// </summary>
public interface IPinyinEngine
{
    /// <summary>召回并按上下文排序，返回已排序的候选（越靠前越好）。</summary>
    IReadOnlyList<Candidate> Recall(string pinyinPrefix, InputContext context, int max = 20);
}
