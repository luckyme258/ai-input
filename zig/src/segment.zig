//! 拼音音节切分。对应 C# 的 AiIme.Core/Composition/PinyinSegmenter.cs。
//!
//! 规则（与 C# 版逐条一致）：
//! - 输入含空格：直接按空格分段（连续空格忽略）；
//! - 否则从左到右最长匹配，音节上限 6；
//! - a/o/e 可单字母成节；
//! - 匹配不到音节的字符单独成残片，交给后续前缀召回兜底。
//!
//! 差异：C# 用 HashSet<string> 查音节；这里用「已排序的音节数组 + 二分」，
//! 因为词典加载时天然知道全部音节，排序一次即可，避免哈希表的内存与哈希开销。

const std = @import("std");

pub const max_syllable_len: usize = 6;

/// 音节表：调用方保证按字节序升序且无重复（dict 加载时构建）。
pub const Syllables = struct {
    items: []const []const u8,

    pub fn has(self: Syllables, s: []const u8) bool {
        if (s.len == 0) return false;
        var lo: usize = 0;
        var hi: usize = self.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            switch (std.mem.order(u8, self.items[mid], s)) {
                .lt => lo = mid + 1,
                .gt => hi = mid,
                .eq => return true,
            }
        }
        return false;
    }
};

fn isSingleVowel(ch: u8) bool {
    return ch == 'a' or ch == 'o' or ch == 'e';
}

fn longestMatch(s: []const u8, start: usize, syl: Syllables) usize {
    const rest = s.len - start;
    const max = @min(max_syllable_len, rest);
    var len = max;
    while (len >= 2) : (len -= 1) {
        if (syl.has(s[start .. start + len])) return len;
    }
    if (max >= 1 and isSingleVowel(s[start]) and syl.has(s[start .. start + 1])) return 1;
    return 0;
}

/// 切分。`norm` 必须已 trim + 转小写（纯 ASCII 字母与空格）。
/// 结果写入 `out`，返回 token 数量；token 指向 `norm`，零分配。
pub fn segment(norm: []const u8, syl: Syllables, out: [][]const u8) usize {
    if (norm.len == 0) return 0;

    if (std.mem.indexOfScalar(u8, norm, ' ') != null) {
        var n: usize = 0;
        var it = std.mem.tokenizeScalar(u8, norm, ' ');
        while (it.next()) |tok| {
            if (n == out.len) break;
            out[n] = tok;
            n += 1;
        }
        return n;
    }

    var n: usize = 0;
    var i: usize = 0;
    while (i < norm.len) {
        if (n == out.len) break;
        const m = longestMatch(norm, i, syl);
        if (m > 0) {
            out[n] = norm[i .. i + m];
            n += 1;
            i += m;
        } else {
            out[n] = norm[i .. i + 1];
            n += 1;
            i += 1;
        }
    }
    return n;
}

/// 把 token 序列拼成词典键：音节之间用 0x00 分隔（与 C# 的 pinyin.Replace(' ', '\0') 同构）。
/// 返回写入长度；容量不足返回 null。
pub fn joinKey(tokens: []const []const u8, buf: []u8) ?[]const u8 {
    var w: usize = 0;
    for (tokens, 0..) |t, i| {
        if (i > 0) {
            if (w == buf.len) return null;
            buf[w] = 0;
            w += 1;
        }
        if (w + t.len > buf.len) return null;
        @memcpy(buf[w .. w + t.len], t);
        w += t.len;
    }
    return buf[0..w];
}

// ---------------- tests ----------------

const testSyllables = [_][]const u8{
    "a",  "ai", "an", "ba", "bang", "chang", "chuang", "de", "e", "hao",
    "jia", "ma",  "ni", "o",  "shi", "tian", "xi", "xian", "zhuang", "zuo",
};

fn tseg(input: []const u8, out: [][]const u8) usize {
    return segment(input, .{ .items = &testSyllables }, out);
}

test "空格分段优先" {
    var out: [16][]const u8 = undefined;
    const n = tseg("ni hao", &out);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqualStrings("ni", out[0]);
    try std.testing.expectEqualStrings("hao", out[1]);
}

test "最长匹配：xian 整节优先于 xi+an" {
    var out: [16][]const u8 = undefined;
    const n = tseg("xian", &out);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqualStrings("xian", out[0]);
}

test "最长匹配：nihao 切 ni+hao" {
    var out: [16][]const u8 = undefined;
    const n = tseg("nihao", &out);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqualStrings("ni", out[0]);
    try std.testing.expectEqualStrings("hao", out[1]);
}

test "残片保留：不成音节的字符单独成 token" {
    var out: [16][]const u8 = undefined;
    const n = tseg("nb", &out);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqualStrings("n", out[0]);
    try std.testing.expectEqualStrings("b", out[1]);
}

test "单韵母 a/o/e 可成节" {
    var out: [16][]const u8 = undefined;
    const n = tseg("a", &out);
    try std.testing.expectEqual(@as(usize, 1), n);
}

test "joinKey 用 0x00 连接" {
    const toks = [_][]const u8{ "ni", "hao" };
    var buf: [16]u8 = undefined;
    const k = joinKey(&toks, &buf).?;
    try std.testing.expectEqual(@as(usize, 6), k.len);
    try std.testing.expectEqual(@as(u8, 0), k[2]);
    try std.testing.expectEqualStrings("hao", k[3..]);
}
