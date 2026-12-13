//! M1 命令行：词典加载 + 召回 + 排序的基准与对拍工具。
//! 不接任何 UI、不接 TSF —— 这个工具的存在意义是「用数据回答值不值得移植」。
//!
//! 用法（zig-out\bin\aiime.exe）：
//!   aiime bench  <词典目录|tsv> [迭代次数]   加载耗时 + 召回/排序耗时
//!   aiime recall <词典目录|tsv> <拼音>        列出候选
//!   aiime keys   <词典目录|tsv>               逐字击键回放

const std = @import("std");
const engine = @import("engine");

const default_queries = [_][]const u8{
    "a",   "n",     "ni",   "nihao",   "nihaoma", "shijie",
    "zh",  "zhong", "xian", "w",       "ceshi",   "shurufa",
};

fn nowNs(io: std.Io) i96 {
    return std.Io.Timestamp.now(io, .awake).nanoseconds;
}

fn ms(ns: i96) f64 {
    return @as(f64, @floatFromInt(ns)) / 1_000_000.0;
}

fn us(ns: i96) f64 {
    return @as(f64, @floatFromInt(ns)) / 1_000.0;
}

const usage =
    \\aiime — ai-input Zig 引擎（M1/M2）
    \\
    \\  aiime bench  <词典目录|tsv|bin> [迭代次数]   加载耗时 + 召回/排序耗时
    \\  aiime recall <词典目录|tsv|bin> <拼音>        列出候选
    \\  aiime span   <词典目录|tsv|bin> <拼音>        单次召回的耗时拆解
    \\  aiime keys   <词典目录|tsv|bin>               逐字击键回放
    \\  aiime pack   <词典目录|tsv> <输出.bin>        预编译词典（绿色分发形态）
    \\
;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(arena);

    var aw = std.Io.Writer.Allocating.init(gpa);
    defer aw.deinit();
    const w = &aw.writer;

    if (argv.len < 2) {
        try w.writeAll(usage);
        try std.Io.File.stdout().writeStreamingAll(io, aw.written());
        return;
    }

    const cmd = argv[1];
    if (std.mem.eql(u8, cmd, "bench")) {
        if (argv.len < 3) return usageErr(io, "bench 需要词典路径");
        var iters: usize = 50;
        if (argv.len >= 4) iters = std.fmt.parseInt(usize, argv[3], 10) catch 50;
        try runBench(io, gpa, arena, argv[2], iters, w);
    } else if (std.mem.eql(u8, cmd, "recall")) {
        if (argv.len < 4) return usageErr(io, "recall 需要词典路径与拼音");
        try runRecall(io, gpa, arena, argv[2], argv[3], w);
    } else if (std.mem.eql(u8, cmd, "span")) {
        if (argv.len < 4) return usageErr(io, "span 需要词典路径与拼音");
        try runSpan(io, gpa, argv[2], argv[3], w);
    } else if (std.mem.eql(u8, cmd, "keys")) {
        if (argv.len < 3) return usageErr(io, "keys 需要词典路径");
        try runKeys(io, gpa, arena, argv[2], w);
    } else if (std.mem.eql(u8, cmd, "pack")) {
        if (argv.len < 4) return usageErr(io, "pack 需要源词典路径与输出 .bin 路径");
        try runPack(io, gpa, arena, argv[2], argv[3], w);
    } else {
        try w.writeAll(usage);
    }

    try std.Io.File.stdout().writeStreamingAll(io, aw.written());
}

fn usageErr(io: std.Io, msg: []const u8) !void {
    var buf: [512]u8 = undefined;
    const s = try std.fmt.bufPrint(&buf, "{s}\n{s}", .{ msg, usage });
    try std.Io.File.stderr().writeStreamingAll(io, s);
}

fn loadDict(io: std.Io, gpa: std.mem.Allocator, path: []const u8) !*engine.Dict {
    const t0 = nowNs(io);
    const d = try engine.openDict(gpa, io, path);
    const t1 = nowNs(io);
    std.log.info("词典加载完成：{d} 词条 / {d} 音节 / 源{s} / {d:.2} MB / {d:.2} ms", .{
        d.stats.entries,
        d.stats.syllables,
        if (d.stats.from_bin) "dict.bin" else "TSV",
        @as(f64, @floatFromInt(d.stats.bytes)) / (1024.0 * 1024.0),
        ms(t1 - t0),
    });
    return d;
}

fn runBench(
    io: std.Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    path: []const u8,
    iters: usize,
    w: *std.Io.Writer,
) !void {
    _ = arena;
    const d = try loadDict(io, gpa, path);
    defer {
        d.deinit();
        gpa.destroy(d);
    }

    if (d.stats.from_bin) {
        try w.print("词条 {d}｜全拼键 {d}｜首字母键 {d}｜音节 {d}｜热门前缀 {d}({d} 槽)｜源 {d:.2} MB｜读盘 {d:.2} ms｜物化 {d:.2} ms\n", .{
            d.stats.entries,
            d.stats.full_keys,
            d.stats.initial_keys,
            d.stats.syllables,
            d.stats.hot_prefixes,
            d.stats.hot_slots,
            @as(f64, @floatFromInt(d.stats.bytes)) / (1024.0 * 1024.0),
            d.stats.read_ms,
            d.stats.materialize_ms,
        });
    } else {
        try w.print("词条 {d}｜全拼键 {d}｜首字母键 {d}｜音节 {d}｜热门前缀 {d}({d} 槽)｜源 {d:.2} MB｜解析 {d:.1} ms｜建索引 {d:.1} ms｜排序 {d:.1} ms\n", .{
            d.stats.entries,
            d.stats.full_keys,
            d.stats.initial_keys,
            d.stats.syllables,
            d.stats.hot_prefixes,
            d.stats.hot_slots,
            @as(f64, @floatFromInt(d.stats.bytes)) / (1024.0 * 1024.0),
            d.stats.parse_ms,
            d.stats.index_ms,
            d.stats.sort_ms,
        });
    }

    var store = engine.Store{};
    try w.writeAll("\n查询         命中  区间   平均µs    最差µs   首项\n");
    try w.writeAll("---------------------------------------------------------\n");

    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();

    var total_ns: i96 = 0;
    var total_calls: usize = 0;
    var worst_all: i96 = 0;

    for (default_queries) |q| {
        _ = scratch.reset(.retain_capacity);
        const sa = scratch.allocator();

        var hits: usize = 0;
        var first: []const u8 = "-";
        var sum: i96 = 0;
        var worst: i96 = 0;
        const t_bulk0 = nowNs(io);
        var i: usize = 0;
        while (i < iters) : (i += 1) {
            const t0 = nowNs(io);
            const cands = try d.recall(sa, q);
            engine.rank.rank(cands, .{}, &store, .{});
            const t1 = nowNs(io);
            const dt = t1 - t0;
            sum += dt;
            if (dt > worst) worst = dt;
            hits = cands.len;
            first = if (cands.len > 0) cands[0].text else "-";
        }
        const t_bulk1 = nowNs(io);
        total_ns += sum;
        total_calls += iters;
        if (worst > worst_all) worst_all = worst;

        try w.print("{s:<10} {d:>5} {d:>6}  {d:>8.1} {d:>8.1}  {s}\n", .{
            q,
            hits,
            d.spanOf(q),
            us(@divTrunc(t_bulk1 - t_bulk0, @as(i96, @intCast(iters)))),
            us(worst),
            first,
        });
    }

    try w.print("\n合计 {d} 次调用｜平均 {d:.1} µs｜最差 {d:.1} µs\n", .{
        total_calls,
        us(@divTrunc(total_ns, @as(i96, @intCast(total_calls)))),
        us(worst_all),
    });
}

fn runPack(
    io: std.Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    src: []const u8,
    dst: []const u8,
    w: *std.Io.Writer,
) !void {
    const d = try loadDict(io, gpa, src);
    defer {
        d.deinit();
        gpa.destroy(d);
    }

    const t0 = nowNs(io);
    const n = try engine.packDict(d, io, dst, arena);
    const t1 = nowNs(io);

    try w.print("已写入 {s}：{d:.2} MB｜{d} 词条 / {d} 全拼键 / {d} 首字母键 / {d} 热门前缀（{d} 槽）｜写盘 {d:.1} ms\n", .{
        dst,
        @as(f64, @floatFromInt(n)) / (1024.0 * 1024.0),
        d.stats.entries,
        d.stats.full_keys,
        d.stats.initial_keys,
        d.stats.hot_prefixes,
        d.stats.hot_slots,
        ms(t1 - t0),
    });

    // 立刻回读验证：同一份 bin 打开后跑一遍默认查询，确认候选与源一致。
    const t2 = nowNs(io);
    const back = try engine.openDict(gpa, io, dst);
    defer {
        back.deinit();
        gpa.destroy(back);
    }
    const t3 = nowNs(io);

    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();

    var mismatched: usize = 0;
    for (default_queries) |q| {
        _ = scratch.reset(.retain_capacity);
        const a1 = try d.recall(scratch.allocator(), q);
        const a2 = try back.recall(scratch.allocator(), q);
        if (a1.len != a2.len) {
            mismatched += 1;
            continue;
        }
        for (a1, a2) |x, y| {
            if (!std.mem.eql(u8, x.text, y.text)) {
                mismatched += 1;
                break;
            }
        }
    }

    try w.print("回读校验：{d} 次加载 {d:.2} ms｜{d} 条默认查询逐位一致 {s}\n", .{
        @as(usize, 1),
        ms(t3 - t2),
        default_queries.len,
        if (mismatched == 0) "✅" else "❌",
    });
    if (mismatched != 0) return error.PackVerifyFailed;
}

fn runRecall(
    io: std.Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    path: []const u8,
    query: []const u8,
    w: *std.Io.Writer,
) !void {
    const d = try loadDict(io, gpa, path);
    defer {
        d.deinit();
        gpa.destroy(d);
    }

    const cands = try d.recall(arena, query);
    var store = engine.Store{};
    engine.rank.rank(cands, .{}, &store, .{});

    try w.print("查询「{s}」命中 {d} 条\n", .{ query, cands.len });
    const n = @min(cands.len, 20);
    for (cands[0..n], 0..) |c, i| {
        try w.print("{d:>3}. {s:<12} {s:<20} base={d:.4} score={d:.4}\n", .{
            i + 1, c.text, c.pinyin, c.base_freq, c.score,
        });
    }
}

fn runSpan(io: std.Io, gpa: std.mem.Allocator, path: []const u8, q: []const u8, w: *std.Io.Writer) !void {
    const d = try loadDict(io, gpa, path);
    defer {
        d.deinit();
        gpa.destroy(d);
    }

    const iters: usize = 1000;
    var sum: usize = 0;
    var i: usize = 0;
    var t0 = nowNs(io);
    while (i < iters) : (i += 1) sum +%= d.spanOf(q);
    var t1 = nowNs(io);
    try w.print("键区扫描区间 {d} 条｜二分定位 {d:.3} µs\n", .{ sum / iters, us(@divTrunc(t1 - t0, @as(i96, @intCast(iters)))) });

    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const sa = scratch.allocator();

    sum = 0;
    i = 0;
    t0 = nowNs(io);
    while (i < iters) : (i += 1) {
        _ = scratch.reset(.retain_capacity);
        const c = try d.recall(sa, q);
        sum +%= c.len;
    }
    t1 = nowNs(io);
    try w.print("召回 {d} 条｜{d:.1} µs\n", .{ sum / iters, us(@divTrunc(t1 - t0, @as(i96, @intCast(iters)))) });

    _ = scratch.reset(.retain_capacity);
    const fixed = try d.recall(sa, q);
    var store = engine.Store{};
    t0 = nowNs(io);
    i = 0;
    while (i < iters) : (i += 1) engine.rank.rank(fixed, .{}, &store, .{});
    t1 = nowNs(io);
    try w.print("排序打分 {d} 条｜{d:.3} µs\n", .{ fixed.len, us(@divTrunc(t1 - t0, @as(i96, @intCast(iters)))) });
}


fn runKeys(
    io: std.Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    path: []const u8,
    w: *std.Io.Writer,
) !void {
    const d = try loadDict(io, gpa, path);
    defer {
        d.deinit();
        gpa.destroy(d);
    }

    const script = "nihaoshijie";
    try w.writeAll("逐字回放「ni hao shi jie」（每次多敲一个字母，看候选变化）：\n");
    var store = engine.Store{};
    var i: usize = 0;
    while (i < script.len) : (i += 1) {
        const prefix = script[0 .. i + 1];
        const t0 = nowNs(io);
        const cands = try d.recall(arena, prefix);
        engine.rank.rank(cands, .{}, &store, .{});
        const t1 = nowNs(io);
        const head = if (cands.len > 0) cands[0].text else "-";
        try w.print("  {s:<12} 命中 {d:>4}  首项 {s:<12} {d:.1} µs\n", .{
            prefix, cands.len, head, us(t1 - t0),
        });
    }
}
