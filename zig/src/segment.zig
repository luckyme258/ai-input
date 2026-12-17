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

/// 某个位置上所有**合法音节长度**（降序，最多 max_syllable_len 条）。
///
/// 这是格图的地基：现在的 `segmentations()` 枚举的是「整条路径」，
/// 于是同一前缀的最长选择会派生大量近亲把预算吃光（`xianjiaotongdaxue`
/// 8 条全以 `xian|` 开头，`xi|an|...` 永远轮不到）。
/// 改成「按位置问：这里能切几字节」之后，DP 只会在同一位置合并状态，
/// 近亲变体不再互相挤压。
///
/// 注意：长度为 1 的位置只承认 a/o/e 单韵母（与 `longestMatch` 一致）；
/// 不成音节的单字节残片不在这里返回，由调用方显式加一条残片边。
pub fn lengthsAt(s: []const u8, start: usize, syl: Syllables, out: *[max_syllable_len]usize) usize {
    if (start >= s.len) return 0;
    const rest = s.len - start;
    const max = @min(max_syllable_len, rest);
    var n: usize = 0;
    var len = max;
    while (len >= 1) : (len -= 1) {
        if (len == 1) {
            if (isSingleVowel(s[start]) and syl.has(s[start .. start + 1])) {
                out[n] = 1;
                n += 1;
            }
            continue;
        }
        if (syl.has(s[start .. start + len])) {
            out[n] = len;
            n += 1;
        }
    }
    return n;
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

// ---------------- 多切法（WO-01） ----------------
//
// 单切法的病根：一个位置只给一条路，`henan` 被切成 `hen`+`an` → 查不到 `河南`；
// `xian` 永远吃整节 → 永远出不了 `西安`。这里把「一条路」换成「最多 8 条路」。
//
// 顺序有担保：**第 0 条与 segment() 完全一致**（每位置先试最长音节），
// 所以热门前缀表、简拼兜底这些依赖「主切法」的逻辑不需要改。

pub const max_segs: usize = 8;
pub const max_tokens: usize = 64;

/// 多条切法。token 全部指向 `norm`，零分配。
pub const Segs = struct {
    toks: [max_segs][max_tokens][]const u8 = undefined,
    lens: [max_segs]usize = [_]usize{ 0, 0, 0, 0, 0, 0, 0, 0 },
    n: usize = 0,

    pub fn tokens(self: *const Segs, i: usize) []const []const u8 {
        return self.toks[i][0..self.lens[i]];
    }
};

const Enumer = struct {
    norm: []const u8,
    syl: Syllables,
    out: *Segs,
    cur: [max_tokens][]const u8 = undefined,

    /// 深搜枚举切法：每位置先试最长音节，回溯时依次试更短的合法音节。
    /// 到 8 条就停 —— 防 `aaaaaaaa` 这类指数爆炸。
    fn walk(self: *Enumer, pos: usize, depth: usize) void {
        if (self.out.n == max_segs) return;
        if (pos == self.norm.len) {
            @memcpy(self.out.toks[self.out.n][0..depth], self.cur[0..depth]);
            self.out.lens[self.out.n] = depth;
            self.out.n += 1;
            return;
        }
        if (depth == max_tokens) return;

        const m = longestMatch(self.norm, pos, self.syl);
        if (m == 0) {
            // 不成音节：单字节残片，唯一走法（与 segment() 一致）
            self.cur[depth] = self.norm[pos .. pos + 1];
            self.walk(pos + 1, depth + 1);
            return;
        }

        var len = m;
        while (len >= 1) : (len -= 1) {
            if (!self.syl.has(self.norm[pos .. pos + len])) continue;
            self.cur[depth] = self.norm[pos .. pos + len];
            self.walk(pos + len, depth + 1);
            if (self.out.n == max_segs) return;
        }
    }
};

/// 枚举切法，结果写进 `out`，返回条数（= `out.n`）。
/// 含空格的输入只有一种切法（按空格分段），与 `segment()` 同义。
pub fn segmentations(norm: []const u8, syl: Syllables, out: *Segs) usize {
    out.n = 0;
    if (norm.len == 0) return 0;

    if (std.mem.indexOfScalar(u8, norm, ' ') != null) {
        var it = std.mem.tokenizeScalar(u8, norm, ' ');
        var n: usize = 0;
        while (it.next()) |tok| {
            if (n == max_tokens) break;
            out.toks[0][n] = tok;
            n += 1;
        }
        out.lens[0] = n;
        out.n = if (n > 0) 1 else 0;
        return out.n;
    }

    var e = Enumer{ .norm = norm, .syl = syl, .out = out };
    e.walk(0, 0);
    return out.n;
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
    "a",   "ai", "an",  "ba", "bang", "chang", "chuang", "de",  "e",    "hao",
    "he",  "hen", "jia", "ma", "nan",  "ni",    "o",      "shi", "tian", "xi",
    "xian", "zhuang", "zuo",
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

// ---------------- 多切法 ----------------

fn hasSeg(s: *const Segs, parts: []const []const u8) bool {
    var i: usize = 0;
    while (i < s.n) : (i += 1) {
        const t = s.tokens(i);
        if (t.len != parts.len) continue;
        var same = true;
        for (t, parts) |a, b| {
            if (!std.mem.eql(u8, a, b)) {
                same = false;
                break;
            }
        }
        if (same) return true;
    }
    return false;
}

test "多切法：第 0 条与 segment() 一致" {
    const cases = [_][]const u8{ "nihao", "xian", "henan", "zhongguo", "nb", "a" };
    for (cases) |c| {
        var one: [64][]const u8 = undefined;
        const n1 = segment(c, .{ .items = &testSyllables }, &one);

        var s: Segs = .{};
        const n2 = segmentations(c, .{ .items = &testSyllables }, &s);
        try std.testing.expect(n2 >= 1);
        const t0 = s.tokens(0);
        try std.testing.expectEqual(n1, t0.len);
        for (0..n1) |i| try std.testing.expectEqualStrings(one[i], t0[i]);
    }
}

test "多切法：xian 同时给出 [xian] 与 [xi,an]" {
    var s: Segs = .{};
    _ = segmentations("xian", .{ .items = &testSyllables }, &s);
    try std.testing.expect(hasSeg(&s, &.{"xian"}));
    try std.testing.expect(hasSeg(&s, &.{ "xi", "an" }));
}

test "多切法：henan 同时给出 [hen,an] 与 [he,nan]" {
    var s: Segs = .{};
    _ = segmentations("henan", .{ .items = &testSyllables }, &s);
    try std.testing.expect(hasSeg(&s, &.{ "hen", "an" }));
    try std.testing.expect(hasSeg(&s, &.{ "he", "nan" }));
}

test "多切法：条数上限 8（防指数爆炸）" {
    var s: Segs = .{};
    const n = segmentations("aaaaaaaaaaaaaaaa", .{ .items = &testSyllables }, &s);
    try std.testing.expect(n <= max_segs);
}

test "lengthsAt：按位置枚举，降序，单韵母只认 a/o/e" {
    const syl = Syllables{ .items = &testSyllables };

    // "xianjia..." 位置 0：xian(4) 与 xi(2) 都合法，降序返回
    var buf: [max_syllable_len]usize = undefined;
    var n = lengthsAt("xianjia", 0, syl, &buf);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqual(@as(usize, 4), buf[0]); // xian
    try std.testing.expectEqual(@as(usize, 2), buf[1]); // xi

    // "an" 位置 0：an(2) 与 a(1) 都合法
    n = lengthsAt("an", 0, syl, &buf);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqual(@as(usize, 2), buf[0]);
    try std.testing.expectEqual(@as(usize, 1), buf[1]);

    // "ni" 位置 1（i）：i 不是 a/o/e，单字节不成音节 → 0 条
    n = lengthsAt("ni", 1, syl, &buf);
    try std.testing.expectEqual(@as(usize, 0), n);

    // 越界安全
    n = lengthsAt("ni", 2, syl, &buf);
    try std.testing.expectEqual(@as(usize, 0), n);
}

test "lengthsAt：与贪心最长匹配自洽（最长项 == segment 的首个 token）" {
    const syl = Syllables{ .items = &testSyllables };
    const cases = [_][]const u8{ "xian", "anhao", "nihaoma", "chuangzuo" };
    for (cases) |c| {
        var buf: [max_syllable_len]usize = undefined;
        const n = lengthsAt(c, 0, syl, &buf);
        var out: [16][]const u8 = undefined;
        var got: usize = 0;
        const want = segment(c, syl, &out);
        _ = &got;
        if (n == 0) continue;
        try std.testing.expectEqual(out[0].len, buf[0]);
        try std.testing.expect(want >= 1);
    }
}