namespace AiIme.Core.Learning;

/// <summary>
/// 学习增量的旁路接收方。
///
/// 存在的理由只有一个：**磁盘上只能有一个写者**。C# 的
/// <see cref="IUserProfileStore"/> 负责写 SQLite（含校正加权、定时衰减），
/// 而 Zig 引擎为了不做磁盘 I/O 把记忆读成了内存快照。
/// 两边都写盘 = 两个连接抢同一页；只让一边写盘、另一边靠这个回调同步内存，才对得上。
///
/// 也就是说：这里的实现**不负责持久化**，只更新内存里的那份快照。
/// </summary>
public interface ILearnSink
{
    /// <summary>词频 +weight（普通上屏 1.0，手动纠正 2.0）。</summary>
    void OnWordFrequency(string word, double weight);

    /// <summary>二元搭配 +1。</summary>
    void OnBigram(string previous, string next);

    /// <summary>三元搭配 +1。</summary>
    void OnTrigram(string w1, string w2, string next);
}
