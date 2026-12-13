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
};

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
