//! C ABI 的数据形态：候选结构体数组的**内存布局**与 JSON 两种出口。
//!
//! 为什么要单独一层：安卓侧（JNI / Kotlin）每次按键都要拿候选，如果只能走 JSON，
//! 就得在热路径上拼一遍字符串、再解析一遍，这层开销会盖过引擎本身。
//! 所以 C ABI 提供两条出口：
//!   * `buildJson` —— 兼容旧壳（WPF 试打页、现有 Python 脚本）；
//!   * `buildChunk` —— 一次分配、结构体数组直出，字符串内联在同一块内存里。
//!
//! 布局（全部 8 字节对齐）：
//! ```text
//! [ Hdr (16B) ][ Cand * count ][ 字符串区：text\0 pinyin\0 text\0 pinyin\0 ... ]
//! ```
//! `Hdr.len` 是整块字节数，释放时只认它；`Cand.text/pinyin` 指进同一块内存，
//! 生命周期与 chunk 相同。C 侧等价声明见 `docs/引擎路线图-判断前进回退.md` 附的片段，
//! 以及 `capi.zig` 顶部注释。

const std = @import("std");
const model = @import("model.zig");

/// 与 C 侧 `AiCand` 逐字段对齐。顺序不可动——动了就是 ABI 破坏。
pub const Cand = extern struct {
    /// 上屏文本（NUL 结尾，指进 chunk 字符串区）
    text: [*:0]const u8,
    /// 命中的拼音串（NUL 结尾，同上）
    pinyin: [*:0]const u8,
    /// 排序分（rank 层写入）
    score: f64,
    /// 基础词频，已归一化 0~1
    base: f64,
    /// 1 = 拼音与输入完全相等
    exact: u8,
    /// 第几条切法产生（255 = 首字母兜底）
    seg: u8,
    /// 该切法的音节数（0 = 未知）
    syl: u8,
    _pad: u8 = 0,
};

pub const Hdr = extern struct {
    /// 整块字节数（含 Hdr 与字符串区），`ai_ime_chunk_free` 只认这个
    len: u64,
    count: u32,
    _pad: u32 = 0,
};

pub const align_bytes = 8;

/// 一次召回结果的字符串区总字节（每条 text + pinyin 各带一个 NUL）。
fn strBytes(cands: []const model.Candidate, count: usize) usize {
    var n: usize = 0;
    for (cands[0..count]) |c| n += c.text.len + 1 + c.pinyin.len + 1;
    return n;
}

/// 取实际返回条数：`max<=0` 时按 9（手机候选行长度的保守值）。
pub fn limitOf(total: usize, max: usize) usize {
    if (max == 0) return @min(@as(usize, 9), total);
    return @min(max, total);
}

/// 把候选装进一块连续内存，返回 8 字节对齐的字节切片。
/// 调用方负责 free（同 allocator）。
pub fn buildChunk(a: std.mem.Allocator, cands: []const model.Candidate, max: usize) ![]align(align_bytes) u8 {
    const count = limitOf(cands.len, max);
    const strs = strBytes(cands, count);
    const total = @sizeOf(Hdr) + count * @sizeOf(Cand) + strs;

    const buf = try a.alignedAlloc(u8, std.mem.Alignment.fromByteUnits(align_bytes), total);
    errdefer a.free(buf);

    const hdr: *Hdr = @ptrCast(@alignCast(buf.ptr));
    hdr.* = .{ .len = total, .count = @intCast(count) };

    const items: [*]Cand = @ptrCast(@alignCast(buf.ptr + @sizeOf(Hdr)));
    var sp: [*]u8 = buf.ptr + @sizeOf(Hdr) + count * @sizeOf(Cand);

    for (cands[0..count], 0..) |c, i| {
        const text_ptr: [*:0]const u8 = @ptrCast(sp);
        @memcpy(sp[0..c.text.len], c.text);
        sp[c.text.len] = 0;
        sp += c.text.len + 1;

        const py_ptr: [*:0]const u8 = @ptrCast(sp);
        @memcpy(sp[0..c.pinyin.len], c.pinyin);
        sp[c.pinyin.len] = 0;
        sp += c.pinyin.len + 1;

        items[i] = .{
            .text = text_ptr,
            .pinyin = py_ptr,
            .score = c.score,
            .base = c.base_freq,
            .exact = if (c.exact) 1 else 0,
            .seg = c.seg,
            .syl = c.syl,
        };
    }
    return buf;
}

/// 从 chunk 取 header。
pub fn hdrOf(chunk: []const u8) *const Hdr {
    return @ptrCast(@alignCast(@constCast(chunk.ptr)));
}

/// 从 chunk 取候选数组。
pub fn itemsOf(chunk: []const u8) []Cand {
    const h = hdrOf(chunk);
    const base: [*]u8 = @constCast(chunk.ptr);
    const p: [*]Cand = @ptrCast(@alignCast(base + @sizeOf(Hdr)));
    return p[0..h.count];
}

fn writeJsonStr(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            else => if (c < 0x20)
                try w.print("\\u{x:0>4}", .{c})
            else
                try w.writeByte(c),
        }
    }
    try w.writeByte('"');
}

/// 兼容出口：与旧 `ai_ime_recall` 输出**逐字节一致**（`[{"t":..,"p":..,"s":..,"e":..,"b":..}]`）。
pub fn buildJson(a: std.mem.Allocator, cands: []const model.Candidate, max: usize) ![]u8 {
    var aw = std.Io.Writer.Allocating.init(a);
    defer aw.deinit();
    const w = &aw.writer;

    try w.writeByte('[');
    const count = limitOf(cands.len, max);
    for (cands[0..count], 0..) |c, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"t\":");
        try writeJsonStr(w, c.text);
        try w.writeAll(",\"p\":");
        try writeJsonStr(w, c.pinyin);
        try w.print(",\"s\":{d:.4},\"e\":{s},\"b\":{d:.4}}}", .{
            c.score,
            if (c.exact) "true" else "false",
            c.base_freq,
        });
    }
    try w.writeByte(']');
    return a.dupe(u8, aw.written());
}

// ---------------- tests ----------------

test "chunk：header/count/字符串内联/对齐/NUL 结尾" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cands = [_]model.Candidate{
        .{ .text = "你好", .pinyin = "ni hao", .base_freq = 0.5, .score = 1.25, .exact = true, .seg = 0, .syl = 2 },
        .{ .text = "南海", .pinyin = "nan hai", .base_freq = 0.2, .score = 0.209, .exact = false, .seg = 1, .syl = 2 },
    };

    const chunk = try buildChunk(a, &cands, 9);
    try std.testing.expect(@intFromPtr(chunk.ptr) % align_bytes == 0);

    const h = hdrOf(chunk);
    try std.testing.expectEqual(@as(u64, chunk.len), h.len);
    try std.testing.expectEqual(@as(u32, 2), h.count);

    const items = itemsOf(chunk);
    try std.testing.expectEqual(@as(usize, 2), items.len);
    try std.testing.expectEqualStrings("你好", std.mem.span(items[0].text));
    try std.testing.expectEqualStrings("ni hao", std.mem.span(items[0].pinyin));
    try std.testing.expectEqual(@as(u8, 1), items[0].exact);
    try std.testing.expectEqualStrings("南海", std.mem.span(items[1].text));
    try std.testing.expectEqual(@as(u8, 1), items[1].seg);
    try std.testing.expectApproxEqAbs(@as(f64, 0.209), items[1].score, 1e-9);
}

test "chunk：上限裁剪与 0 上限取 9" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var many: [20]model.Candidate = undefined;
    for (&many, 0..) |*c, i| c.* = .{ .text = "词", .pinyin = "ci", .base_freq = 0.1, .score = @floatFromInt(i) };

    const c2 = try buildChunk(a, &many, 2);
    try std.testing.expectEqual(@as(u32, 2), hdrOf(c2).count);

    const c9 = try buildChunk(a, &many, 0);
    try std.testing.expectEqual(@as(u32, 9), hdrOf(c9).count);
}

test "json：与旧出口格式一致（含转义）" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cands = [_]model.Candidate{
        .{ .text = "说\"话\"", .pinyin = "shuo", .base_freq = 1.0, .score = 2.0, .exact = true },
    };
    const s = try buildJson(a, &cands, 9);
    try std.testing.expectEqualStrings(
        "[{\"t\":\"说\\\"话\\\"\",\"p\":\"shuo\",\"s\":2.0000,\"e\":true,\"b\":1.0000}]",
        s,
    );
}
