//! 候选打分排序。对应 C# 的 AiIme.Core/Ranking/CandidateRanker.cs。
//!
//! 公式与权重逐项照抄（权重是 init 属性，等于配置项，一个字都不能改）：
//!   score = 1.0 * 基础词频
//!         + 2.0 * 个人加权词频（衰减后）
//!         + 1.5 * ( log10(1+bigram) + log10(1+trigram) )
//!         + 0.8 * 会话内近期上浮
//!         + 1.0 * 本地模型置信度（未接入模型时恒为 0）
//!
//! 差异：C# 用 LINQ OrderByDescending（稳定排序）。这里用插入排序保证稳定，
//! 因为候选 ≤300，300² 的最坏比较次数在微秒级，换取「同分顺序不漂移」。

const std = @import("std");
const model = @import("model.zig");
const profile_mod = @import("profile.zig");
const learn_mod = @import("learn.zig");

pub const Weights = struct {
    base: f64 = 1.0,
    user: f64 = 2.0,
    /// 学习层事件权重（衰减后的 w）的放大系数。
    /// 定标依据：base 的取值范围就是 0~1，所以「一次选择」只该值 0.4 ——
    /// 能压过同音的低频词（如 你好 0.07 vs 南海 0.21），但压不过极高频词（城市 1.0）；
    /// 连选三次（≈1.2）才翻过最常用的词，符合「用几次才记住」的直觉。
    learn: f64 = 0.4,
    context: f64 = 1.5,
    recent: f64 = 0.8,
    model: f64 = 1.0,
    /// 九宫格贴合度的分值刻度（**只有 T9 调用点传非 0**，26 键恒为 0 = 完全关闭）。
    /// 打分项是 `t9_fit / (1 + fit)`：fit=0 → +t9_fit，fit=1 → 一半，fit=2 → 三分之一……
    /// 取 2.0 的理由：一个 fit 台阶至少值 1.0，比 base 的整个 0~1 区间还大，
    /// 所以「键数刚好读完」永远压过「base 恰好是 1.0」，但学习分（连选几次到 1.2+）仍能翻过来。
    t9_fit: f64 = 0,
};

/// 个人记忆存储。`profile == null` 等价于「还没学习过任何东西」的零值行为，
/// 所以调用点、测试都不需要关心有没有真库。
pub const Store = struct {
    profile: ?*const profile_mod.Profile = null,
    /// WO-22：学习层（TSV 事件重放）也可作为 user 分来源。null = 未接学习层。
    learn: ?*const learn_mod.Store = null,

    pub fn learnWeight(self: *Store, word: []const u8) f64 {
        const l = self.learn orelse return 0;
        return l.weight(word);
    }

    pub fn wordFreq(self: *Store, word: []const u8) f64 {
        const p = self.profile orelse return 0;
        return p.wordFreq(word);
    }

    pub fn bigramCount(self: *Store, prev: []const u8, next: []const u8) u64 {
        const p = self.profile orelse return 0;
        return p.bigramCount(prev, next);
    }

    pub fn trigramCount(self: *Store, w1: []const u8, w2: []const u8, next: []const u8) u64 {
        const p = self.profile orelse return 0;
        return p.trigramCount(w1, w2, next);
    }
};

fn containsWord(list: []const []const u8, word: []const u8) bool {
    for (list) |w| {
        if (std.mem.eql(u8, w, word)) return true;
    }
    return false;
}

/// 原地打分并按分数降序稳定排序。
pub fn rank(
    cands: []model.Candidate,
    ctx: model.InputContext,
    store: *Store,
    weights: Weights,
) void {
    const tail2 = ctx.tail(2);

    for (cands) |*c| {
        var score: f64 = weights.base * c.base_freq;

        score += weights.user * store.wordFreq(c.text);
        // WO-22：用户实际选过的词加权。学习层与 profile 可同时存在，两者相加。
        const lw = store.learnWeight(c.text) ;
        if (lw > 0) score += weights.learn * lw;

        var context_score: f64 = 0;
        if (tail2.len >= 1) {
            const bg = store.bigramCount(tail2[tail2.len - 1], c.text);
            if (bg > 0) context_score += std.math.log10(@as(f64, @floatFromInt(1 + bg)));
        }
        if (tail2.len >= 2) {
            const tg = store.trigramCount(tail2[tail2.len - 2], tail2[tail2.len - 1], c.text);
            if (tg > 0) context_score += std.math.log10(@as(f64, @floatFromInt(1 + tg)));
        }
        score += weights.context * context_score;

        if (containsWord(ctx.recent, c.text)) score += weights.recent;

        // 九宫格：按键数与拼音长度的贴合度参与打分，而不是只排顺序——
        // 只排顺序会被后面的稳定排序按 base 重新洗掉（426 实测：告诉 base=1.0 又把 刚 压回去）。
        if (weights.t9_fit != 0) {
            const fit = @as(f64, @floatFromInt(c.t9_fit));
            score += weights.t9_fit / (1.0 + fit);
        }

        c.score = score;
    }

    // 稳定插入排序：同分保持原相对顺序。
    var i: usize = 1;
    while (i < cands.len) : (i += 1) {
        const x = cands[i];
        var j = i;
        while (j > 0 and cands[j - 1].score < x.score) : (j -= 1) {
            cands[j] = cands[j - 1];
        }
        cands[j] = x;
    }
}

// ---------------- tests ----------------

test "基础分：高频词在前，同分稳定" {
    var cands = [_]model.Candidate{
        .{ .text = "a", .pinyin = "a", .base_freq = 0.1 },
        .{ .text = "b", .pinyin = "b", .base_freq = 0.5 },
        .{ .text = "c", .pinyin = "c", .base_freq = 0.1 },
    };
    var store = Store{};
    rank(&cands, .{}, &store, .{});
    try std.testing.expectEqualStrings("b", cands[0].text);
    try std.testing.expectEqualStrings("a", cands[1].text);
    try std.testing.expectEqualStrings("c", cands[2].text);
}

test "会话内上浮能压过基础分" {
    var cands = [_]model.Candidate{
        .{ .text = "b", .pinyin = "b", .base_freq = 0.5 },
        .{ .text = "a", .pinyin = "a", .base_freq = 0.1 },
    };
    var store = Store{};
    const recent = [_][]const u8{"a"};
    rank(&cands, .{ .recent = &recent }, &store, .{});
    try std.testing.expectEqualStrings("a", cands[0].text);
}

test "WO-22 学习层：一次选择压过低频词，压不过极高频词" {
    var st = learn_mod.Store{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator) };
    defer st.deinit();
    const a = st.arena.allocator();
    try st.word_w.put(a, "你好", 1.0); // 用户选过一次

    var store = Store{ .learn = &st };
    var cands = [_]model.Candidate{
        .{ .text = "你好", .pinyin = "ni hao", .base_freq = 0.07 },
        .{ .text = "南海", .pinyin = "nan hai", .base_freq = 0.21 },
        .{ .text = "城市", .pinyin = "cheng shi", .base_freq = 1.00 },
    };
    rank(&cands, .{}, &store, .{});

    // 极高频词仍在前（0.4 的加权不足以翻过 base=1.0）
    try std.testing.expectEqualStrings("城市", cands[0].text);
    // 学习过一次的「你好」反超同音低频的「南海」
    try std.testing.expectEqualStrings("你好", cands[1].text);
    try std.testing.expectEqualStrings("南海", cands[2].text);

    // 再选两次（w=3）应当翻过极高频
    st.word_w.getPtr("你好").?.* = 3.0;
    var c2 = [_]model.Candidate{
        .{ .text = "你好", .pinyin = "ni hao", .base_freq = 0.07 },
        .{ .text = "城市", .pinyin = "cheng shi", .base_freq = 1.00 },
    };
    rank(&c2, .{}, &store, .{});
    try std.testing.expectEqualStrings("你好", c2[0].text);
}