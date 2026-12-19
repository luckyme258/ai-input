//! 离线评测（headless）：喂输入串、比期望文本、打数字。
//!
//! 无界面、无按键模拟、不进任何宿主进程——引擎入口本来就是纯函数
//! `recall(pinyin, prev, max)`，所以「机器替人敲」在这里退化成「读文件 + 调函数」。
//!
//! 语料 TSV（每行一条，`#` 开头为注释，四列，空列也要留 TAB）：
//!   pinyin <TAB> expected <TAB> prev(用 | 分隔，可为空) <TAB> tag
//!
//! 用法：aiime eval <词典> <语料.tsv> [候选上限=10]

const std = @import("std");
const engine = @import("engine");
const fsx = engine.fsx;

/// 首选命中之外还要额外按几次才选到：候选格 6 个/屏，翻一页算一次。
const per_screen: usize = 6;
const max_miss_report: usize = 12;

const Bucket = struct {
    tag: []const u8,
    total: usize = 0,
    top1: usize = 0,
    mrr: f64 = 0,
    empty: usize = 0,
    keys: usize = 0,
    chars: usize = 0,
};

fn nowNs(io: std.Io) i96 {
    return std.Io.Timestamp.now(io, .awake).nanoseconds;
}

fn msOf(ns: i96) f64 {
    return @as(f64, @floatFromInt(ns)) / 1_000_000.0;
}

/// 插入排序：评测集规模在千级，避免依赖 std.sort 的版本差异。
fn sortAsc(items: []f64) void {
    var i: usize = 1;
    while (i < items.len) : (i += 1) {
        const x = items[i];
        var j = i;
        while (j > 0 and items[j - 1] > x) : (j -= 1) items[j] = items[j - 1];
        items[j] = x;
    }
}

fn pct(part: usize, total: usize) f64 {
    if (total == 0) return 0;
    return @as(f64, @floatFromInt(part)) / @as(f64, @floatFromInt(total)) * 100.0;
}

/// 拼音 → 数字键串（a-z→2~9，丢空格与隔音符），把同一份语料改写成九宫格查询。
/// 两类查询共用同一套期望文本，所以 top-1 / MRR 可以直接横向对比。
fn digitsOf(py: []const u8, out: []u8) []const u8 {
    var n: usize = 0;
    for (py) |ch| {
        const d: u8 = switch (ch) {
            'a', 'b', 'c' => '2',
            'd', 'e', 'f' => '3',
            'g', 'h', 'i' => '4',
            'j', 'k', 'l' => '5',
            'm', 'n', 'o' => '6',
            'p', 'q', 'r', 's' => '7',
            't', 'u', 'v' => '8',
            'w', 'x', 'y', 'z' => '9',
            else => continue,
        };
        if (n == out.len) break;
        out[n] = d;
        n += 1;
    }
    return out[0..n];
}

pub fn run(
    io: std.Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    dict_path: []const u8,
    corpus_path: []const u8,
    max_c: usize,
    t9: bool,
    seg: bool,
    seg_w: engine.SegWeights,
    t9_w: f64,
    t9_compose: bool,
    t9_wp: f64,
    w: *std.Io.Writer,
) !void {
    const t_load0 = nowNs(io);
    const d = try engine.openDict(gpa, io, dict_path);
    defer {
        d.deinit();
        gpa.destroy(d);
    }
    const load_ms = msOf(nowNs(io) - t_load0);

    const bytes = try fsx.readAll(io, arena, corpus_path, 16 << 20);

    var buckets: std.ArrayList(Bucket) = .empty;
    defer buckets.deinit(gpa);

    var lat: std.ArrayList(f64) = .empty;
    defer lat.deinit(gpa);

    var misses: std.ArrayList(u8) = .empty;
    defer misses.deinit(gpa);

    var total: usize = 0;
    var top1: usize = 0;
    var empty_n: usize = 0;
    var mrr_sum: f64 = 0;
    var keys_sum: usize = 0;
    var chars_sum: usize = 0;
    var miss_shown: usize = 0;

    var it = std.mem.splitScalar(u8, bytes, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;

        var flds = std.mem.splitScalar(u8, line, '\t');
        const py = std.mem.trim(u8, flds.next() orelse continue, " ");
        const exp = std.mem.trim(u8, flds.next() orelse continue, " ");
        if (py.len == 0 or exp.len == 0) continue;
        const prev_raw = std.mem.trim(u8, flds.next() orelse "", " ");
        const tag = blk: {
            const t = std.mem.trim(u8, flds.next() orelse "", " ");
            break :blk if (t.len == 0) "未标注" else t;
        };

        // 上文：`你好|世界` → 两个词
        var prev_buf: [8][]const u8 = undefined;
        var prev_n: usize = 0;
        if (prev_raw.len != 0) {
            var pit = std.mem.splitScalar(u8, prev_raw, '|');
            while (pit.next()) |p| {
                if (p.len == 0 or prev_n == prev_buf.len) continue;
                prev_buf[prev_n] = p;
                prev_n += 1;
            }
        }

        var sa = std.heap.ArenaAllocator.init(gpa);
        defer sa.deinit();
        const scratch = sa.allocator();

        const t0 = nowNs(io);
        var dbuf: [128]u8 = undefined;
        const query = if (t9) digitsOf(py, &dbuf) else py;
        if (query.len == 0) continue;
        const cands = if (t9)
            try d.recallT9(scratch, query, 0)
        else
            try d.recall(scratch, py);
        var store = engine.Store{};
        engine.rank.rank(cands, .{ .previous = prev_buf[0..prev_n] }, &store, if (t9) .{ .t9_fit = t9_w } else .{});

        // 候选文本池：`--seg` 时先走连打组合；组合不出整句（比如输入是简拼 `tq`）
        // 就退回原来的召回+排序，保证同一份语料两种模式可比。
        var texts: [64][]const u8 = undefined;
        var n_texts: usize = 0;
        if (seg and !t9) {
            const hits = try d.compose(scratch, py, max_c, seg_w);
            for (hits) |h| {
                if (n_texts == texts.len) break;
                texts[n_texts] = h.text;
                n_texts += 1;
            }
        }
        // T9 走音节树整串组合：同一串数字里音节可全拼、可只打首字母，和多词句
        if (t9 and t9_compose) {
            var cw = seg_w;
            if (!std.math.isNan(t9_wp)) cw.word_penalty = t9_wp;
            const hits = try engine.dict.composeDigits(d, scratch, query, max_c, cw);
            for (hits) |h| {
                if (n_texts == texts.len) break;
                texts[n_texts] = h.text;
                n_texts += 1;
            }
        }
        if (n_texts == 0) {
            const n0 = @min(cands.len, texts.len);
            for (cands[0..n0], 0..) |c, i| texts[i] = c.text;
            n_texts = n0;
        }

        const t1 = nowNs(io);
        try lat.append(gpa, msOf(t1 - t0));

        const n = @min(n_texts, max_c);
        var hit_at: ?usize = null;
        for (texts[0..n], 0..) |tx, i| {
            if (std.mem.eql(u8, tx, exp)) {
                hit_at = i;
                break;
            }
        }

        const chars = std.unicode.utf8CountCodepoints(exp) catch exp.len;
        const sel: usize = if (hit_at) |i| (if (i == 0) 0 else i / per_screen + 1) else 0;
        const keys: usize = query.len + sel;

        total += 1;
        chars_sum += chars;
        if (n_texts == 0) empty_n += 1;
        if (hit_at) |i| {
            if (i == 0) top1 += 1;
            mrr_sum += 1.0 / @as(f64, @floatFromInt(i + 1));
            keys_sum += keys;
        } else {
            keys_sum += query.len + (n / per_screen + 1);
            if (miss_shown < max_miss_report) {
                miss_shown += 1;
                var mbuf: [256]u8 = undefined;
                const line_out = try std.fmt.bufPrint(&mbuf, "  x {s:<22} 期望「{s}」-> 实际「{s}」\n", .{
                    py, exp, if (n_texts > 0) texts[0] else "（空）",
                });
                try misses.appendSlice(gpa, line_out);
            }
        }

        // 分标签聚合
        var b: ?*Bucket = null;
        for (buckets.items) |*x| {
            if (std.mem.eql(u8, x.tag, tag)) {
                b = x;
                break;
            }
        }
        if (b == null) {
            try buckets.append(gpa, .{ .tag = tag });
            b = &buckets.items[buckets.items.len - 1];
        }
        b.?.total += 1;
        b.?.chars += chars;
        if (n_texts == 0) b.?.empty += 1;
        if (hit_at) |i| {
            if (i == 0) b.?.top1 += 1;
            b.?.mrr += 1.0 / @as(f64, @floatFromInt(i + 1));
            b.?.keys += keys;
        } else {
            b.?.keys += query.len + (n / per_screen + 1);
        }
    }

    if (total == 0) {
        try w.print("语料里没有可用样本：{s}\n", .{corpus_path});
        return;
    }

    sortAsc(lat.items);
    const p50 = lat.items[lat.items.len / 2];
    const p95 = lat.items[@min(lat.items.len - 1, (lat.items.len * 95) / 100)];

    try w.print(
        \\
        \\== 评测 == {s}   模式 {s}
        \\词典 {d} 词条 / 加载 {d:.2} ms / 语料 {d} 条 / 候选上限 {d}
        \\
        \\top-1        {d:.1}%   ({d}/{d})
        \\MRR@前{d}     {d:.4}
        \\空候选       {d:.1}%   ({d}/{d})
        \\按键/字      {d:.2}
        \\P50 / P95    {d:.3} / {d:.3} ms  （单次召回+排序）
        \\
    , .{
        corpus_path,
        if (t9) "九宫格（同一语料压成 2~9）" else if (seg) "全拼 + 连打组合" else "全拼",
        d.stats.entries,          load_ms,
        total,                    max_c,
        pct(top1, total),         top1, total,
        max_c,                    mrr_sum / @as(f64, @floatFromInt(total)),
        pct(empty_n, total),      empty_n, total,
        @as(f64, @floatFromInt(keys_sum)) / @as(f64, @floatFromInt(@max(1, chars_sum))),
        p50, p95,
    });

    try w.print("-- 分标签 --\n  {s:<8} {s:>5} {s:>8} {s:>9} {s:>7}\n", .{ "标签", "条数", "top-1", "MRR", "按键/字" });
    for (buckets.items) |b| {
        try w.print("  {s:<10} {d:>5} {d:>7.1}% {d:>9.4} {d:>7.2}\n", .{
            b.tag,
            b.total,
            pct(b.top1, b.total),
            b.mrr / @as(f64, @floatFromInt(b.total)),
            @as(f64, @floatFromInt(b.keys)) / @as(f64, @floatFromInt(@max(1, b.chars))),
        });
    }

    if (miss_shown > 0) {
        try w.print("\n-- 前 {d} 条未命中 --\n{s}", .{ miss_shown, misses.items });
    }
}
