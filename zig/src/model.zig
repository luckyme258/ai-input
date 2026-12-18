//! 模型层：候选与输入上下文。
//! 对应 C# 的 AiIme.Core/Models/Candidate.cs、InputContext.cs。
//! 差异：class -> struct，字符串一律 UTF-8 切片，不持有所有权（由词典/arena 持有）。

const std = @import("std");

pub const Candidate = struct {
    /// 上屏文本（词典里的 word 列）
    text: []const u8,
    /// 命中的拼音串（全拼或首字母）
    pinyin: []const u8,
    /// 基础通用词频，已归一化到 0~1（freq / 10000，封顶 1）
    base_freq: f64,
    /// 排序分，由 rank 层写入
    score: f64 = 0,
    /// 词条下标（仅引擎内部用于热门前缀表；过 C ABI 时一律置 0）
    idx: u32 = 0,
    /// 拼音与输入完全相等（而不是只匹配了前缀）
    exact: bool = false,
    /// 该候选由第几条切法产生（0 = 贪心主切法；255 = 首字母兜底）
    seg: u8 = 0,
    /// 产生它的那条切法有几个音节（0 = 未知/首字母兜底）
    syl: u8 = 0,
    /// 九宫格贴合度：候选拼音字母数与已敲数字键数之差（0 = 刚好把这一串键读完）。
    /// 只有 T9 召回会填；全拼路径恒为 0，`better()` 也不看它，所以对 26 键零影响。
    t9_fit: u8 = 0,
};

/// 候选的确定顺序（越靠前越好）：
///   1. 拼音完全匹配优先于"只是前缀匹配"：打 ni 时"你"要排在"年"(nian) 前面
///   2. 基础词频降序
///   3. 同频时短词优先（"世界" 排在 "世界大战" 前面）——这条是给用户的，不是给算法的
///   4. 仍相同则按词条下标（= 词典文件加载序，也就是 common-mit 在 hsk-basic 之前）
/// 第 1 条是实测补上的：词典里几乎所有词的 baseFreq 都被归一化成 1.0，
/// 于是第 2 条形同虚设，排序完全由后两条决定，才会出现“ni→年”“xian→向”这种结果。
/// 第 4 条只承担"确定性兜底"：早期用文本字节序，但字符串比较在热路径上贵
/// （同频同长的候选极多，实测 xian 召回 486 µs 里大半耗在这），而字节序对用户没有意义。
/// 下标同样确定、可复现，且与键区排序（key, base desc, idx asc）一致，堆里可以先到先得。
/// 注意：C# 的同分顺序依赖 Dictionary 迭代顺序，不可复现，这里明确换成规则。
pub fn better(a: Candidate, b: Candidate) bool {
    if (a.exact != b.exact) return a.exact;
    if (a.base_freq != b.base_freq) return a.base_freq > b.base_freq;
    if (a.text.len != b.text.len) return a.text.len < b.text.len;
    return a.idx < b.idx;
}

pub const Source = enum { dictionary, learned, user_phrase };

/// 输入上下文：只保留最近已上屏的词，供 bigram/trigram 与会话内上浮使用。
pub const InputContext = struct {
    previous: []const []const u8 = &.{},
    recent: []const []const u8 = &.{},

    /// 取上文最近 n 个词（越界自动截断）。
    pub fn tail(self: InputContext, n: usize) []const []const u8 {
        if (self.previous.len == 0) return &.{};
        const start = if (self.previous.len > n) self.previous.len - n else 0;
        return self.previous[start..];
    }
};

test "tail 截断" {
    const w = [_][]const u8{ "a", "b", "c" };
    const ctx = InputContext{ .previous = &w };
    const t = ctx.tail(2);
    try std.testing.expectEqual(@as(usize, 2), t.len);
    try std.testing.expectEqualStrings("b", t[0]);
    try std.testing.expectEqualStrings("c", t[1]);
}
