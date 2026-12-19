//! M1 命令行：词典加载 + 召回 + 排序的基准与对拍工具。
//! 不接任何 UI、不接 TSF —— 这个工具的存在意义是「用数据回答值不值得移植」。
//!
//! 用法（zig-out\bin\aiime.exe）：
//!   aiime bench  <词典目录|tsv> [迭代次数]   加载耗时 + 召回/排序耗时
//!   aiime recall <词典目录|tsv> <拼音>        列出候选
//!   aiime keys   <词典目录|tsv>               逐字击键回放

const std = @import("std");
const engine = @import("engine");
const eval = @import("eval.zig");
const fsx = engine.fsx;

const default_queries = [_][]const u8{
    "a",   "n",     "ni",   "nihao",   "nihaoma", "shijie",
    "zh",  "zhong", "xian", "w",       "ceshi",   "shurufa",
};

fn nowNs(io: std.Io) i96 {
    return std.Io.Timestamp.now(io, .real).nanoseconds;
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
    \\  aiime segs   <词典目录|tsv|bin> <拼音>        列出全部切法（诊断：前缀剪枝后实际枚举到的路，即 recall 真用的那批）
    \\  aiime reach  <词典> <最小音节> <最大音节> [抽样数]  从词典反查可达率（自证式召回测试）
    \\  aiime keys   <词典目录|tsv|bin>               逐字击键回放
    \\  aiime eval   <词典> <语料.tsv> [候选上限]      离线评测（headless，只打数字）
    \\  aiime pack   <词典目录|tsv> <输出.bin>        预编译词典（绿色分发形态）
    \\  aiime profile <profile.db>                    读用户记忆库，打印规模/抽样/查询耗时
    \\  aiime dump   <profile.db> <表名>              按 rowid 顺序导出整表（对拍用）
    \\  aiime rank   <词典> <拼音> [profile.db] [上文词...]  带个人记忆的排序（省略 db 即纯静态）
    \\  aiime learn  <学习目录> <词> <拼音> [上文词]          追加一条学习事件（按 UTC 天分片）
    \\  aiime lstat  <学习目录> [now_ts]                     重放日志、按半衰期算权重并打印前 10
    \\  aiime rerank <词典> <拼音> <学习目录> [上文词]        带学习层的召回排序（验证上浮）
    \\  aiime bencharr <词典> [每键轮数]                     召回 + JSON 出口 vs 结构体数组出口的耗时
    \\  aiime env    [词典]                             自检：内核版本 / 裸 IO 是否可用 / 词典能否读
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
        var show: usize = 20;
        if (argv.len >= 5) show = std.fmt.parseInt(usize, argv[4], 10) catch 20;
        try runRecall(io, gpa, arena, argv[2], argv[3], show, null, w);
    } else if (std.mem.eql(u8, cmd, "eval")) {
        if (argv.len < 4) return usageErr(io, "eval 需要词典路径与语料 TSV");
        var max_c: usize = 10;
        var t9 = false;
        var seg_mode = false;
        var seg_w = engine.SegWeights{};
        var t9_w: f64 = 2.0;
        var t9_compose = false;
        var t9_wp: f64 = std.math.nan(f64);
        for (argv[4..]) |a| {
            if (std.mem.eql(u8, a, "--t9")) {
                t9 = true;
            } else if (std.mem.eql(u8, a, "--t9compose")) {
                t9_compose = true;
            } else if (std.mem.startsWith(u8, a, "--t9wp=")) {
                t9_wp = std.fmt.parseFloat(f64, a["--t9wp=".len..]) catch t9_wp;
            } else if (std.mem.startsWith(u8, a, "--t9ip=")) {
                seg_w.t9_init_pen = std.fmt.parseFloat(f64, a["--t9ip=".len..]) catch seg_w.t9_init_pen;
            } else if (std.mem.startsWith(u8, a, "--t9w=")) {
                t9_w = std.fmt.parseFloat(f64, a["--t9w=".len..]) catch t9_w;
            } else if (std.mem.eql(u8, a, "--seg")) {
                seg_mode = true;
            } else if (std.mem.startsWith(u8, a, "--segw=")) {
                // --segw=<syl_bonus>,<word_penalty>,<idx_w>
                var it = std.mem.splitScalar(u8, a["--segw=".len..], ',');
                if (it.next()) |v| seg_w.syl_bonus = std.fmt.parseFloat(f64, v) catch seg_w.syl_bonus;
                if (it.next()) |v| seg_w.word_penalty = std.fmt.parseFloat(f64, v) catch seg_w.word_penalty;
                if (it.next()) |v| seg_w.idx_w = std.fmt.parseFloat(f64, v) catch seg_w.idx_w;
            } else {
                max_c = std.fmt.parseInt(usize, a, 10) catch max_c;
            }
        }
        try eval.run(io, gpa, arena, argv[2], argv[3], max_c, t9, seg_mode, seg_w, t9_w, t9_compose, t9_wp, w);
    } else if (std.mem.eql(u8, cmd, "t9")) {
        if (argv.len < 4) return usageErr(io, "t9 需要词典路径与数字串（2~9）");
        var show: usize = 20;
        if (argv.len >= 5) show = std.fmt.parseInt(usize, argv[4], 10) catch 20;
        try runT9(io, gpa, arena, argv[2], argv[3], show, w);
    } else if (std.mem.eql(u8, cmd, "span")) {
        if (argv.len < 4) return usageErr(io, "span 需要词典路径与拼音");
        try runSpan(io, gpa, argv[2], argv[3], w);
    } else if (std.mem.eql(u8, cmd, "reach")) {
        if (argv.len < 5) return usageErr(io, "reach 需要 词典 / 最小音节 / 最大音节 [抽样数]");
        const lo = std.fmt.parseInt(usize, argv[3], 10) catch return usageErr(io, "最小音节不是数字");
        const hi = std.fmt.parseInt(usize, argv[4], 10) catch return usageErr(io, "最大音节不是数字");
        var samples: usize = 200;
        if (argv.len >= 6) samples = std.fmt.parseInt(usize, argv[5], 10) catch 200;
        try runReach(io, gpa, arena, argv[2], lo, hi, samples, w);
    } else if (std.mem.eql(u8, cmd, "segs")) {
        if (argv.len < 4) return usageErr(io, "segs 需要词典路径与拼音");
        try runSegs(io, gpa, argv[2], argv[3], w);
    } else if (std.mem.eql(u8, cmd, "seg")) {
        if (argv.len < 4) return usageErr(io, "seg 需要词典路径与整串拼音");
        var show: usize = 10;
        var study_dir: ?[]const u8 = null;
        var ai: usize = 4;
        while (ai < argv.len) : (ai += 1) {
            if (std.mem.startsWith(u8, argv[ai], "--study=")) {
                study_dir = argv[ai]["--study=".len..];
            } else {
                show = std.fmt.parseInt(usize, argv[ai], 10) catch 10;
            }
        }
        try runCompose(io, gpa, arena, argv[2], argv[3], show, study_dir, w);
    } else if (std.mem.eql(u8, cmd, "t9seg")) {
        if (argv.len < 4) return usageErr(io, "t9seg 需要词典路径与数字串");
        var show: usize = 10;
        var study_dir: ?[]const u8 = null;
        var tw = engine.SegWeights{};
        var ai: usize = 4;
        while (ai < argv.len) : (ai += 1) {
            if (std.mem.startsWith(u8, argv[ai], "--study=")) {
                study_dir = argv[ai]["--study=".len..];
            } else if (std.mem.startsWith(u8, argv[ai], "--t9wp=")) {
                tw.word_penalty = std.fmt.parseFloat(f64, argv[ai]["--t9wp=".len..]) catch tw.word_penalty;
            } else if (std.mem.startsWith(u8, argv[ai], "--t9ip=")) {
                tw.t9_init_pen = std.fmt.parseFloat(f64, argv[ai]["--t9ip=".len..]) catch tw.t9_init_pen;
            } else {
                show = std.fmt.parseInt(usize, argv[ai], 10) catch 10;
            }
        }
        try runT9Compose(io, gpa, arena, argv[2], argv[3], show, study_dir, tw, w);
    } else if (std.mem.eql(u8, cmd, "keys")) {
        if (argv.len < 3) return usageErr(io, "keys 需要词典路径");
        try runKeys(io, gpa, arena, argv[2], w);
    } else if (std.mem.eql(u8, cmd, "pack")) {
        if (argv.len < 4) return usageErr(io, "pack 需要源词典路径与输出 .bin 路径");
        try runPack(io, gpa, arena, argv[2], argv[3], w);
    } else if (std.mem.eql(u8, cmd, "profile")) {
        if (argv.len < 3) return usageErr(io, "profile 需要 profile.db 路径");
        try runProfile(io, gpa, argv[2], w);
    } else if (std.mem.eql(u8, cmd, "dump")) {
        if (argv.len < 4) return usageErr(io, "dump 需要 profile.db 路径与表名");
        try runDump(io, arena, argv[2], argv[3], w);
    } else if (std.mem.eql(u8, cmd, "rank")) {
        if (argv.len < 4) return usageErr(io, "rank 需要词典路径与拼音");
        const db_path: ?[]const u8 = if (argv.len >= 5) argv[4] else null;
        try runRank(io, gpa, arena, argv[2], argv[3], db_path, argv[5..], w);
    } else if (std.mem.eql(u8, cmd, "rerank")) {
        if (argv.len < 5) return usageErr(io, "rerank 需要 词典 / 拼音 / 学习目录 [上文词]");
        try runRerank(io, gpa, arena, argv[2], argv[3], argv[4], if (argv.len >= 6) argv[5] else "", w);
    } else if (std.mem.eql(u8, cmd, "learn")) {
        if (argv.len < 4) return usageErr(io, "learn 需要 学习目录 / 词 / 拼音 [上文词]");
        try runLearn(io, arena, argv[2], argv[3], if (argv.len >= 5) argv[4] else "", if (argv.len >= 6) argv[5] else "", w);
    } else if (std.mem.eql(u8, cmd, "env")) {
        try runEnv(io, gpa, if (argv.len >= 3) argv[2] else null, w);
    } else if (std.mem.eql(u8, cmd, "bencharr")) {
        if (argv.len < 3) return usageErr(io, "bencharr 需要词典路径 [每键轮数]");
        const iters = if (argv.len >= 4)
            (std.fmt.parseInt(usize, argv[3], 10) catch return usageErr(io, "轮数不是数字"))
        else
            50;
        try runBenchArr(io, gpa, argv[2], iters, w);
    } else if (std.mem.eql(u8, cmd, "lstat")) {
        if (argv.len < 3) return usageErr(io, "lstat 需要学习目录 [now_ts]");
        try runLStat(io, gpa, argv[2], if (argv.len >= 4) argv[3] else null, w);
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

fn runProfile(io: std.Io, gpa: std.mem.Allocator, path: []const u8, w: *std.Io.Writer) !void {
    const p = try engine.Profile.load(gpa, io, path);
    defer {
        p.deinit();
        gpa.destroy(p);
    }

    try w.print("profile.db {d:.2} MB｜word_freq {d}｜bigram {d}｜trigram {d}｜加载 {d:.2} ms\n", .{
        @as(f64, @floatFromInt(p.stats.bytes)) / (1024.0 * 1024.0),
        p.stats.words,
        p.stats.bigrams,
        p.stats.trigrams,
        p.stats.load_ms,
    });

    // 查询耗时：取真实存在的键，跑 10 万次看单次成本
    var probe_word: []const u8 = "你好";
    var it = p.word_freq.iterator();
    if (it.next()) |kv| probe_word = kv.key_ptr.*;

    var probe_bg: [2][]const u8 = .{ "你好", "世界" };
    var bit = p.bigram.iterator();
    if (bit.next()) |kv| {
        const k = kv.key_ptr.*;
        if (std.mem.indexOfScalar(u8, k, 0)) |sep| {
            probe_bg = .{ k[0..sep], k[sep + 1 ..] };
        }
    }

    const iters: usize = 100_000;
    var sink: u64 = 0;
    var i: usize = 0;

    var t0 = nowNs(io);
    while (i < iters) : (i += 1) {
        sink +%= @intFromFloat(p.wordFreq(probe_word));
    }
    var t1 = nowNs(io);
    const wf_us = us(@divTrunc(t1 - t0, @as(i96, @intCast(iters))));

    t0 = nowNs(io);
    i = 0;
    while (i < iters) : (i += 1) {
        sink +%= p.bigramCount(probe_bg[0], probe_bg[1]);
    }
    t1 = nowNs(io);
    const bg_us = us(@divTrunc(t1 - t0, @as(i96, @intCast(iters))));

    try w.print("抽样：词频「{s}」= {d:.4}｜bigram「{s}/{s}」= {d}\n", .{
        probe_word, p.wordFreq(probe_word), probe_bg[0], probe_bg[1], p.bigramCount(probe_bg[0], probe_bg[1]),
    });
    try w.print("单次查询耗时（{d} 次平均）：wordFreq {d:.3} µs｜bigramCount {d:.3} µs｜校验 {} \n", .{
        iters, wf_us, bg_us, sink,
    });
}

fn runDump(io: std.Io, arena: std.mem.Allocator, path: []const u8, table: []const u8, w: *std.Io.Writer) !void {
    const bytes = try fsx.readAll(io, arena, path, 256 << 20);
    const db = try engine.sqlite_ro.Db.open(arena, bytes);
    const root = (try db.tableRoot(table)) orelse {
        try usageErr(io, "库里没有这张表");
        return error.TableNotFound;
    };

    const rows = try db.tableRows(root);
    defer engine.sqlite_ro.Db.freeRows(arena, rows);

    for (rows) |r| {
        for (r.cols, 0..) |c, i| {
            if (i > 0) try w.writeAll("\t");
            switch (c) {
                .null => try w.writeAll("NULL"),
                .integer => |v| try w.print("{d}", .{v}),
                .real => |v| try w.print("{d:.6}", .{v}),
                .text => |s| try w.writeAll(s),
                .blob => |b| try w.print("<blob {d}>", .{b.len}),
            }
        }
        try w.writeAll("\n");
    }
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

/// 诊断：把某条拼音的全部切法打出来（看贪心到底切到哪、备用切法有没有生成）。

/// `learn`：追加一条学习事件（上屏）。ts 取当前秒，seq 取当前毫秒（同机唯一）。
/// `rerank`：带学习层权重召回一次，验证「用户选过的词会不会上浮」。
fn runRerank(io: std.Io, gpa: std.mem.Allocator, arena: std.mem.Allocator, dict_path: []const u8, py: []const u8, study_dir: []const u8, prev: []const u8, w: *std.Io.Writer) !void {
    var d = try engine.openDict(gpa, io, dict_path);
    defer d.deinit();

    const now: i64 = @intCast(@divFloor(@divFloor(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_ms), 1000));
    var st = try engine.learn.replay(gpa, io, study_dir, now, engine.learn.default_half_life_days);
    defer st.deinit();

    var store = engine.Store{ .learn = &st };
    var cands = try d.recall(arena, py);
    var prevs: [1][]const u8 = undefined;
    var ctx: engine.InputContext = .{};
    if (prev.len > 0) {
        prevs[0] = prev;
        ctx = .{ .previous = prevs[0..1] };
    }
    engine.rank.rank(cands, ctx, &store, .{});

    try w.print("学习层：事件 {d}｜词 {d}｜now={d}\n", .{ st.events, st.count(), now });
    if (prev.len > 0) try w.print("上文：{s}\n", .{prev});
    const show = @min(@as(usize, 10), cands.len);
    for (cands[0..show], 1..) |c, i| {
        const lw = st.weight(c.text);
        if (lw > 0) {
            try w.print("{d}. {s}  {s}  score={d:.4}  学习w={d:.3}\n", .{ i, c.text, c.pinyin, c.score, lw });
        } else {
            try w.print("{d}. {s}  {s}  score={d:.4}\n", .{ i, c.text, c.pinyin, c.score });
        }
    }
}

fn runLearn(io: std.Io, arena: std.mem.Allocator, dir_path: []const u8, word_in: []const u8, py: []const u8, prev: []const u8, w: *std.Io.Writer) !void {
    const word = word_in;
    const now_ms = @divFloor(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_ms);
    const ev = engine.learn.Event{
        .ts = @intCast(@divFloor(now_ms, 1000)),
        .dev = "cli",
        .seq = @intCast(@max(@as(i128, 1), now_ms)),
        .word = word,
        .py = py,
        .prev = prev,
        .act = "pick",
        .rank = 0,
        .keys = @intCast(py.len),
    };
    try engine.learn.append(io, arena, dir_path, ev);
    try w.print("已追加：ts={d} dev=cli seq={d} word={s} py={s} prev={s}\n", .{ ev.ts, ev.seq, word, py, prev });
}

/// `lstat`：重放目录下所有分片，按半衰期算权重并打印前 10。
fn runLStat(io: std.Io, gpa: std.mem.Allocator, dir_path: []const u8, now_arg: ?[]const u8, w: *std.Io.Writer) !void {
    const now: i64 = if (now_arg) |s|
        (std.fmt.parseInt(i64, s, 10) catch 0)
    else
        @intCast(@divFloor(@divFloor(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_ms), 1000));

    var st = try engine.learn.replay(gpa, io, dir_path, now, engine.learn.default_half_life_days);
    defer st.deinit();

    try w.print("事件 {d}｜去重 {d}｜坏行 {d}｜词 {d}｜字节 {d}｜now={d}\n", .{
        st.events, st.dups, st.bad_lines, st.count(), st.bytes, now,
    });

    const Item = struct { word: []const u8, w: f64 };
    var list: std.ArrayListUnmanaged(Item) = .empty;
    defer list.deinit(gpa);
    var it = st.word_w.iterator();
    while (it.next()) |e| try list.append(gpa, .{ .word = e.key_ptr.*, .w = e.value_ptr.* });
    std.mem.sortUnstable(Item, list.items, {}, struct {
        fn lt(_: void, x: Item, y: Item) bool {
            if (x.w != y.w) return x.w > y.w;
            return std.mem.lessThan(u8, x.word, y.word);
        }
    }.lt);
    const show = @min(@as(usize, 10), list.items.len);
    for (list.items[0..show], 1..) |x, i| {
        try w.print("{d}. {s}  w={d:.4}\n", .{ i, x.word, x.w });
    }
}
fn runSegs(
    io: std.Io,
    gpa: std.mem.Allocator,
    path: []const u8,
    query: []const u8,
    w: *std.Io.Writer,
) !void {
    const d = try loadDict(io, gpa, path);
    defer {
        d.deinit();
        gpa.destroy(d);
    }

    var buf: [128]u8 = undefined;
    const n_in = @min(query.len, buf.len);
    for (query[0..n_in], 0..) |ch, i| buf[i] = std.ascii.toLower(ch);

    var segs: engine.segment.Segs = .{};
    const n = d.segmentationsPruned(buf[0..n_in], &segs);
    try w.print("「{s}」切法 {d} 条（上限 {d}）：\n", .{ buf[0..n_in], n, engine.segment.max_segs });
    var i: usize = 0;
    while (i < segs.n) : (i += 1) {
        try w.print("  [{d}] ", .{i});
        for (segs.tokens(i), 0..) |t, k| {
            if (k > 0) try w.writeAll("|");
            try w.writeAll(t);
        }
        var kb: [160]u8 = undefined;
        const key = engine.segment.joinKey(segs.tokens(i), &kb) orelse "";
        try w.writeAll("   键「");
        for (key) |ch| try w.writeByte(if (ch == 0) '|' else ch);
        try w.print("」命中键条数 {d}\n", .{d.rangeOf(key)});
    }
}

fn countSyllables(pinyin: []const u8) usize {
    var it = std.mem.tokenizeScalar(u8, pinyin, ' ');
    var n: usize = 0;
    while (it.next()) |_| n += 1;
    return n;
}

/// "ni hao" → "nihao"；超长返回 null。
fn concatPinyin(pinyin: []const u8, buf: []u8) ?[]const u8 {
    var w: usize = 0;
    var it = std.mem.tokenizeScalar(u8, pinyin, ' ');
    while (it.next()) |tok| {
        if (w + tok.len > buf.len) return null;
        @memcpy(buf[w .. w + tok.len], tok);
        w += tok.len;
    }
    return buf[0..w];
}

/// 自证式召回测试：从词典里按音节数抽样，把词条的拼音拼成一串喂给 recall，
/// 看这个词条自己能不能被找回来（可达率 / top-1 / top-10）。
/// 这是 WO-03 的判据来源：不靠人手编语料，直接问词典自己。
fn runReach(
    io: std.Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    path: []const u8,
    lo: usize,
    hi: usize,
    max_samples: usize,
    w: *std.Io.Writer,
) !void {
    const d = try loadDict(io, gpa, path);
    defer {
        d.deinit();
        gpa.destroy(d);
    }

    const total_entries = d.entries.len;
    var total_seen: usize = 0;
    var total_reach: usize = 0;

    var syl_cnt: usize = lo;
    while (syl_cnt <= hi) : (syl_cnt += 1) {
        var total: usize = 0;
        for (d.entries) |e| {
            if (countSyllables(e.pinyin) == syl_cnt) total += 1;
        }
        if (total == 0) {
            try w.print("{d} 音节：词典里没有此类词条\n", .{syl_cnt});
            continue;
        }

        const step = @max(@as(usize, 1), total / @max(@as(usize, 1), max_samples));
        var seen: usize = 0;
        var reach: usize = 0;
        var top1: usize = 0;
        var top10: usize = 0;
        var nth: usize = 0;
        var miss1: []const u8 = "";
        var miss2: []const u8 = "";
        var miss3: []const u8 = "";
        var miss_n: usize = 0;

        // top-1 未中的归因（WO-17 的判据来源）：到底是被「主切法」压了、
        // 还是 base 词频本身就更低、还是 exact/词长/下标这些规则判的。
        var c_seg: usize = 0;
        var c_base: usize = 0;
        var c_exact: usize = 0;
        var c_len: usize = 0;
        var c_idx: usize = 0;
        // 同音竞争：同一条拼音下有多少个候选，直接决定 top-1 的理论上界（= 1/k）。
        var rival_sum: usize = 0;
        var rival_n: usize = 0;
        var wsum: f64 = 0;
        var wsum_top1: f64 = 0;
        var ceiling_sum: f64 = 0;

        for (d.entries) |e| {
            if (countSyllables(e.pinyin) != syl_cnt) continue;
            nth += 1;
            if (nth % step != 0) continue;
            if (seen == max_samples) break;
            seen += 1;

            var qbuf: [128]u8 = undefined;
            const q = concatPinyin(e.pinyin, &qbuf) orelse continue;
            if (q.len == 0) continue;

            const cands = d.recall(arena, q) catch continue;
            var pos: usize = 0;
            for (cands, 0..) |c, i| {
                if (std.mem.eql(u8, c.text, e.word)) {
                    pos = i + 1;
                    break;
                }
            }
            if (pos > 0) {
                reach += 1;
                var rivals: usize = 0;
                for (cands) |c| {
                    if (std.mem.eql(u8, c.pinyin, e.pinyin)) rivals += 1;
                }
                rival_sum += rivals;
                rival_n += 1;
                // 均匀抽样下「按词频完美排序」时的 top-1 上界：同音串里每个词各占 1/r。
                ceiling_sum += if (rivals == 0) @as(f64, 0) else 1.0 / @as(f64, @floatFromInt(rivals));
                wsum += e.base;
                if (pos == 1) {
                    top1 += 1;
                    wsum_top1 += e.base;
                } else {
                    // 只统计「可达但没排第一」的样本，按 model.better 的比较顺序归因。
                    const win = cands[0];
                    const me = cands[pos - 1];
                    if (win.exact != me.exact) {
                        c_exact += 1;
                    } else if (win.seg != me.seg) {
                        c_seg += 1;
                    } else if (win.base_freq != me.base_freq) {
                        c_base += 1;
                    } else if (win.text.len != me.text.len) {
                        c_len += 1;
                    } else {
                        c_idx += 1;
                    }
                }
                if (pos <= 10) top10 += 1;
            } else if (miss_n == 0) {
                miss1 = e.word;
                miss_n = 1;
            } else if (miss_n == 1) {
                miss2 = e.word;
                miss_n = 2;
            } else if (miss_n == 2) {
                miss3 = e.word;
                miss_n = 3;
            }
        }

        const pf = struct {
            fn pct(a: usize, b: usize) f64 {
                if (b == 0) return 0;
                return @as(f64, @floatFromInt(a)) * 100.0 / @as(f64, @floatFromInt(b));
            }
        };
        try w.print("{d} 音节：词条 {d}｜抽样 {d}｜可达 {d} ({d:.1}%)｜top-1 {d} ({d:.1}%)｜top-10 {d} ({d:.1}%)\n", .{
            syl_cnt, total, seen, reach, pf.pct(reach, seen), top1, pf.pct(top1, seen), top10, pf.pct(top10, seen),
        });
        if (miss_n > 0) {
            try w.print("    未命中示例：{s}", .{miss1});
            if (miss_n > 1) try w.print("、{s}", .{miss2});
            if (miss_n > 2) try w.print("、{s}", .{miss3});
            try w.writeAll("\n");
        }
        if (c_seg + c_base + c_exact + c_len + c_idx > 0) {
            try w.print("    top-1 未中归因：exact {d}｜被主切法压 {d}｜base 更低 {d}｜词更长 {d}｜纯下标 {d}\n", .{
                c_exact, c_seg, c_base, c_len, c_idx,
            });
        }
        try w.print("    同音竞争：平均 {d:.2} 个/串｜top-1 理论上界 {d:.1}%（完美词频排序也到不了更高）｜使用量加权 top-1 {d:.1}%\n", .{
            if (rival_n == 0) @as(f64, 0) else @as(f64, @floatFromInt(rival_sum)) / @as(f64, @floatFromInt(rival_n)),
            if (rival_n == 0) @as(f64, 0) else ceiling_sum * 100.0 / @as(f64, @floatFromInt(rival_n)),
            if (wsum <= 0) @as(f64, 0) else wsum_top1 * 100.0 / wsum,
        });
        total_seen += seen;
        total_reach += reach;
    }

    try w.print("合计：抽样 {d}，可达 {d}（{d:.1}%）\n", .{
        total_seen, total_reach,
        if (total_seen == 0) @as(f64, 0) else @as(f64, @floatFromInt(total_reach)) * 100.0 / @as(f64, @floatFromInt(total_seen)),
    });
    _ = total_entries;
}

fn runRecall(
    io: std.Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    path: []const u8,
    query: []const u8,
    show: usize,
    study_dir: ?[]const u8,
    w: *std.Io.Writer,
) !void {
    const d = try loadDict(io, gpa, path);
    defer {
        d.deinit();
        gpa.destroy(d);
    }

    // `--study=<dir>`：把个人词库接进连打，用来复现「用户选过的整句会不会翻头」。
    var st: engine.learn.Store = undefined;
    if (study_dir) |sd| {
        const now_s: i64 = @intCast(@divFloor(@divFloor(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_ms), 1000));
        st = try engine.learn.replay(gpa, io, sd, now_s, engine.learn.default_half_life_days);
        d.attachLearn(&st);
        try w.print("个人词库：{s}｜事件 {d}｜词 {d}\n", .{ sd, st.events, st.count() });
    }
    defer if (study_dir != null) st.deinit();

    const cands = try d.recall(arena, query);
    var store = engine.Store{};
    engine.rank.rank(cands, .{}, &store, .{});

    try w.print("查询「{s}」命中 {d} 条\n", .{ query, cands.len });
    const n = @min(cands.len, show);
    for (cands[0..n], 0..) |c, i| {
        try w.print("{d:>3}. {s:<12} {s:<20} base={d:.4} score={d:.4}\n", .{
            i + 1, c.text, c.pinyin, c.base_freq, c.score,
        });
    }
}

fn runT9(
    io: std.Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    path: []const u8,
    digits: []const u8,
    show: usize,
    w: *std.Io.Writer,
) !void {
    const d = try loadDict(io, gpa, path);
    defer {
        d.deinit();
        gpa.destroy(d);
    }

    var t0 = std.Io.Timestamp.now(io, .awake).nanoseconds;
    const cands = try d.recallT9(arena, digits, 0);
    const recall_us = @as(f64, @floatFromInt(std.Io.Timestamp.now(io, .awake).nanoseconds - t0)) / 1000.0;
    t0 = std.Io.Timestamp.now(io, .awake).nanoseconds;
    var store = engine.Store{};
    engine.rank.rank(cands, .{}, &store, .{ .t9_fit = 2.0 });
    const rank_us = @as(f64, @floatFromInt(std.Io.Timestamp.now(io, .awake).nanoseconds - t0)) / 1000.0;

    try w.print("T9 查询「{s}」命中 {d} 条（召回 {d:.0} µs / 排序 {d:.0} µs，数字键 {d} 条）\n", .{
        digits, cands.len, recall_us, rank_us, d.t9.len,
    });
    const n = @min(cands.len, show);
    for (cands[0..n], 0..) |c, i| {
        try w.print("{d:>3}. {s:<12} {s:<20} base={d:.4} score={d:.4} fit={d}\n", .{
            i + 1, c.text, c.pinyin, c.base_freq, c.score, c.t9_fit,
        });
    }
}

fn runCompose(
    io: std.Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    path: []const u8,
    query: []const u8,
    show: usize,
    study_dir: ?[]const u8,
    w: *std.Io.Writer,
) !void {
    const d = try loadDict(io, gpa, path);
    defer {
        d.deinit();
        gpa.destroy(d);
    }

    // `--study=<dir>`：把个人词库接进连打，用来复现「用户选过的整句会不会翻头」。
    var st: engine.learn.Store = undefined;
    if (study_dir) |sd| {
        const now_s: i64 = @intCast(@divFloor(@divFloor(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_ms), 1000));
        st = try engine.learn.replay(gpa, io, sd, now_s, engine.learn.default_half_life_days);
        d.attachLearn(&st);
        try w.print("个人词库：{s}｜事件 {d}｜词 {d}\n", .{ sd, st.events, st.count() });
    }
    defer if (study_dir != null) st.deinit();

    const t0 = std.Io.Timestamp.now(io, .awake).nanoseconds;
    const hits = try d.compose(arena, query, show, .{});
    const us_elapsed = @as(f64, @floatFromInt(std.Io.Timestamp.now(io, .awake).nanoseconds - t0)) / 1000.0;

    try w.print("连打「{s}」拼出 {d} 条整句（{d:.0} µs）\n", .{ query, hits.len, us_elapsed });
    for (hits, 0..) |h, i| {
        try w.print("{d:>3}. {s:<24} {d} 词  score={d:.4}\n", .{ i + 1, h.text, h.words, h.score });
    }
}

fn runT9Compose(
    io: std.Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    path: []const u8,
    digits: []const u8,
    show: usize,
    study_dir: ?[]const u8,
    tw: engine.SegWeights,
    w: *std.Io.Writer,
) !void {
    const d = try loadDict(io, gpa, path);
    defer {
        d.deinit();
        gpa.destroy(d);
    }

    var st: engine.learn.Store = undefined;
    if (study_dir) |sd| {
        const now_s: i64 = @intCast(@divFloor(@divFloor(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_ms), 1000));
        st = try engine.learn.replay(gpa, io, sd, now_s, engine.learn.default_half_life_days);
        d.attachLearn(&st);
        try w.print("个人词库：{s}｜事件 {d}｜词 {d}\n", .{ sd, st.events, st.count() });
    }
    defer if (study_dir != null) st.deinit();

    const t0 = std.Io.Timestamp.now(io, .awake).nanoseconds;
    const hits = try engine.dict.composeDigits(d, arena, digits, show, tw);
    const us_elapsed = @as(f64, @floatFromInt(std.Io.Timestamp.now(io, .awake).nanoseconds - t0)) / 1000.0;

    try w.print("数字「{s}」拼出 {d} 条整句（{d:.0} µs，状态 {d}，转移 {d}，push {d}，ins {d}）\n", .{
        digits,     hits.len,           us_elapsed,
        engine.dict.last_nodes, engine.dict.last_trans, engine.dict.last_push, engine.dict.last_ins,
    });
    for (hits, 0..) |h, i| {
        try w.print("{d:>3}. {s:<24} {d} 词  score={d:.4}\n", .{ i + 1, h.text, h.words, h.score });
    }
}

fn runRank(
    io: std.Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    path: []const u8,
    query: []const u8,
    db_path: ?[]const u8,
    ctx_words: []const []const u8,
    w: *std.Io.Writer,
) !void {
    const d = try loadDict(io, gpa, path);
    defer {
        d.deinit();
        gpa.destroy(d);
    }

    var prof: ?*engine.Profile = null;
    defer if (prof) |p| {
        p.deinit();
        gpa.destroy(p);
    };
    if (db_path) |db| {
        prof = try engine.Profile.load(gpa, io, db);
        try w.print("个人记忆：{s}（{d} 词 / {d} bigram / {d} trigram，加载 {d:.1} ms）\n", .{
            db, prof.?.stats.words, prof.?.stats.bigrams, prof.?.stats.trigrams, prof.?.stats.load_ms,
        });
    }

    var store = engine.Store{ .profile = prof };

    const cands = try d.recall(arena, query);
    // 上文词必须是 previous 而不是 recent：previous 才喂 bigram/trigram，
    // recent 是"这一会话里刚打过、给个 +0.8 的惯性"，两者语义不同。
    const ctx = engine.InputContext{ .previous = ctx_words };
    engine.rank.rank(cands, ctx, &store, .{});

    try w.print("查询「{s}」命中 {d} 条", .{ query, cands.len });
    if (ctx_words.len > 0) {
        try w.writeAll("｜上文：");
        for (ctx_words, 0..) |cw, i| {
            if (i > 0) try w.writeAll(" ");
            try w.print("「{s}」", .{cw});
        }
    }
    try w.writeAll("\n");

    const tail2 = ctx.tail(2);
    const n = @min(cands.len, 20);
    for (cands[0..n], 0..) |c, i| {
        const bg: u64 = if (tail2.len >= 1) store.bigramCount(tail2[tail2.len - 1], c.text) else 0;
        const tg: u64 = if (tail2.len >= 2) store.trigramCount(tail2[tail2.len - 2], tail2[tail2.len - 1], c.text) else 0;
        try w.print("{d:>3}. {s:<12} base={d:.4} user={d:.2} bg={d} tg={d} score={d:.4}\n", .{
            i + 1, c.text, c.base_freq, store.wordFreq(c.text), bg, tg, c.score,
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


/// `bencharr`：同一个键，三条路的耗时对照 ——
///   ① 召回+排序（引擎本体）② 拼 JSON（旧出口）③ 装结构体数组（新出口）。
/// 目的：给"安卓每次按键要不要走 JSON"一个可复现的数字，而不是拍脑袋。
/// 安卓真机直接跑这个子命令（交叉编译后 adb push），PC 与手机的差就一眼可见。
fn runBenchArr(
    io: std.Io,
    gpa: std.mem.Allocator,
    path: []const u8,
    iters: usize,
    w: *std.Io.Writer,
) !void {
    const d = try loadDict(io, gpa, path);
    defer {
        d.deinit();
        gpa.destroy(d);
    }

    var store = engine.Store{};

    // 键集合：短的（单/双音节，最常按）与长的（整句）都要有，避免只测好走的路。
    const keys = [_][]const u8{
        "n",   "ni",    "nh",   "nihao", "xian",   "cs",
        "sj",  "zhong", "shijie", "nihaoma", "ceshi", "shurufa",
        "xianjiaotongdaxue", "woxiangqubeijing",
    };

    var r1 = std.ArrayListUnmanaged(i96).empty; // 召回+排序
    var r2 = std.ArrayListUnmanaged(i96).empty; // JSON
    var r3 = std.ArrayListUnmanaged(i96).empty; // 数组
    defer r1.deinit(gpa);
    defer r2.deinit(gpa);
    defer r3.deinit(gpa);

    try w.print("bencharr｜词典 {d} 词条｜每键 {d} 轮｜键 {d} 个\n\n", .{ d.entries.len, iters, keys.len });
    try w.writeAll("键              条数   召回+排序µs   JSONµs    数组µs   JSON/数组\n");
    try w.writeAll("---------------------------------------------------------------\n");

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    for (keys) |q| {
        var last_count: usize = 0;
        var q1: i96 = 0;
        var q2: i96 = 0;
        var q3: i96 = 0;

        for (0..iters) |_| {
            _ = arena.reset(.retain_capacity);
            const a = arena.allocator();

            const t0 = nowNs(io);
            const cands = try d.recall(a, q);
            engine.rank.rank(cands, .{}, &store, .{});
            const t1 = nowNs(io);

            const json = try engine.abi.buildJson(a, cands, 0);
            const t2 = nowNs(io);

            const chunk = try engine.abi.buildChunk(a, cands, 0);
            const t3 = nowNs(io);

            std.mem.doNotOptimizeAway(json.len);
            std.mem.doNotOptimizeAway(chunk.len);

            last_count = engine.abi.hdrOf(chunk).count;
            q1 += t1 - t0;
            q2 += t2 - t1;
            q3 += t3 - t2;
            try r1.append(gpa, t1 - t0);
            try r2.append(gpa, t2 - t1);
            try r3.append(gpa, t3 - t2);
        }

        const f: f64 = @floatFromInt(iters);
        try w.print("{s:<16} {d:>4}   {d:>9.2}  {d:>8.2}  {d:>8.2}   {d:>6.2}x\n", .{
            q,
            last_count,
            us(@intFromFloat(@as(f64, @floatFromInt(q1)) / f)),
            us(@intFromFloat(@as(f64, @floatFromInt(q2)) / f)),
            us(@intFromFloat(@as(f64, @floatFromInt(q3)) / f)),
            if (q3 > 0) @as(f64, @floatFromInt(q2)) / @as(f64, @floatFromInt(q3)) else 0,
        });
    }

    std.mem.sortUnstable(i96, r1.items, {}, std.sort.asc(i96));
    std.mem.sortUnstable(i96, r2.items, {}, std.sort.asc(i96));
    std.mem.sortUnstable(i96, r3.items, {}, std.sort.asc(i96));

    const p50 = r1.items.len / 2;
    const p95 = @min(r1.items.len - 1, r1.items.len * 95 / 100);

    try w.print("\n全量 P50：召回+排序 {d:.2}µs｜JSON {d:.2}µs｜数组 {d:.2}µs\n", .{
        us(r1.items[p50]), us(r2.items[p50]), us(r3.items[p50]),
    });
    try w.print("全量 P95：召回+排序 {d:.2}µs｜JSON {d:.2}µs｜数组 {d:.2}µs\n", .{
        us(r1.items[p95]), us(r2.items[p95]), us(r3.items[p95]),
    });
}


/// `env`：这台机器到底能不能跑我们的引擎。判据不是"猜内核版本"，
/// 而是逐条实测：裸 IO（fsx）能不能读、std.Io 的 statFile 能不能用。
/// 后者失败 + 前者成功 = 老内核（无 statx），仍可支持（走 fsx）。
fn runEnv(io: std.Io, gpa: std.mem.Allocator, dict_path: ?[]const u8, w: *std.Io.Writer) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    try w.writeAll("== 环境自检 ==\n");

    // Android 上 SELinux 常把 /proc/sys/kernel/* 挡成空文件，退到 /proc/version。
    const rel = blk: {
        if (fsx.readAll(io, a, "/proc/sys/kernel/osrelease", 4096) catch null) |r| {
            const t = std.mem.trim(u8, r, " \r\n\t");
            if (t.len > 0) break :blk t;
        }
        if (fsx.readAll(io, a, "/proc/version", 4096) catch null) |r| {
            const t = std.mem.trim(u8, r, " \r\n\t");
            break :blk if (t.len > 0) t else "（读不到）";
        }
        break :blk "（读不到）";
    };
    try w.print("内核版本        {s}\n", .{rel});

    // ① 裸 IO：目录判定
    const probe_dir = "/data/local/tmp";
    const dir_ok = fsx.isDir(io, probe_dir) or fsx.isDir(io, ".");
    try w.print("fsx.isDir       {s}\n", .{if (dir_ok) "OK" else "FAIL"});

    // ② std.Io 的 statFile（内部 statx，4.11 才有）
    const st = std.Io.Dir.cwd().statFile(io, ".", .{});
    if (st) |_| {
        try w.print("std statFile    OK（内核有 statx，≥4.11）\n", .{});
    } else |e| {
        try w.print("std statFile    FAIL（{s}）→ 老内核，无 statx\n", .{@errorName(e)});
    }

    // ③ 词典能不能真读（按需）
    if (dict_path) |dp| {
        const got = fsx.readAll(io, a, dp, 512 << 20);
        if (got) |bytes| {
            const magic = if (bytes.len >= 4) bytes[0..4] else "";
            try w.print("词典读取        OK {d} 字节 magic={s}\n", .{ bytes.len, magic });
        } else |e| {
            try w.print("词典读取        FAIL {s}\n", .{@errorName(e)});
        }
    }

    const verdict = if (dir_ok) "可运行（fsx 裸 IO 通）" else "不可运行（裸 IO 都失败）";
    try w.print("\n结论            {s}\n", .{verdict});
    try w.writeAll("最低支持目标：内核 4.4（Android 6+）；4.11 以下不支持 statx，走 fsx。\n");
}
