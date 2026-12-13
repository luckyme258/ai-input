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

pub const Weights = struct {
    base: f64 = 1.0,
    user: f64 = 2.0,
    context: f64 = 1.5,
    recent: f64 = 0.8,
    model: f64 = 1.0,
};

/// 个人记忆存储。`profile == null` 等价于「还没学习过任何东西」的零值行为，
/// 所以调用点、测试都不需要关心有没有真库。
pub const Store = struct {
    profile: ?*const profile_mod.Profile = null,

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
