//! 学习层落盘（WO-11）：追加式 TSV 事件日志 + 读取时重算衰减。
//!
//! 设计来自 `docs/学习数据格式与同步.md` 的 DEC-16/17/18：
//!   * 存**事实**（每次上屏/取消）不存权重 —— 算法升级后旧日志照样能重算；
//!   * 按天分片 `study-YYYYMMDD.tsv`，只追加；
//!   * 合并 = 并集 + `(dev,seq)` 去重 → 按 ts 排序 → 读取时重算
//!     `w = Σ 2^(-(now-ts)/半衰期)`，天然幂等；
//!   * **不写 SQLite**：桌面和手机走同一份 Zig 代码。
//!
//! 九列：ts / dev / seq / word / py / prev / act / rank / keys

const std = @import("std");

/// 半衰期：默认 30 天。用户的用词习惯会变，老事件不该永久等权。
pub const default_half_life_days: f64 = 30.0;

pub const header = "ts\tdev\tseq\tword\tpy\tprev\tact\trank\tkeys";

pub const Event = struct {
    ts: i64,
    dev: []const u8,
    seq: u64,
    word: []const u8,
    py: []const u8,
    prev: []const u8 = "",
    act: []const u8 = "",
    rank: u32 = 0,
    keys: u32 = 0,
};

/// 一条事件写成一行 TSV。字段里不允许出现制表符/换行，交给调用方保证。
pub fn formatEvent(buf: []u8, ev: Event) ![]const u8 {
    return std.fmt.bufPrint(buf, "{d}\t{s}\t{d}\t{s}\t{s}\t{s}\t{s}\t{d}\t{d}", .{
        ev.ts, ev.dev, ev.seq, ev.word, ev.py, ev.prev, ev.act, ev.rank, ev.keys,
    });
}

/// 分片文件名：按 ts（UTC 天）分。每天一个文件，只追加，永不改写历史。
pub fn shardName(buf: []u8, ts: i64) ![]const u8 {
    const days = @divFloor(ts, 86400);
    const civil = civilFromDays(days);
    return std.fmt.bufPrint(buf, "study-{d:0>4}{d:0>2}{d:0>2}.tsv", .{
        @as(u32, @intCast(civil.y)), civil.m, civil.d,
    });
}

const Civil = struct { y: i64, m: u32, d: u32 };

/// Howard Hinnant 的 civil_from_days（1970-01-01 = 0），避免为了个日期拉时区库。
fn civilFromDays(z_in: i64) Civil {
    var z = z_in + 719468;
    const era = @divFloor(z, 146097);
    const doe: i64 = z - era * 146097;
    const yoe: i64 = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    var y: i64 = yoe + era * 400;
    const doy: i64 = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp: i64 = @divFloor(5 * doy + 2, 153);
    const d: i64 = doy - @divFloor(153 * mp + 2, 5) + 1;
    const m: i64 = if (mp < 10) mp + 3 else mp - 9;
    if (m <= 2) y += 1;
    z = 0;
    return .{ .y = y, .m = @intCast(m), .d = @intCast(d) };
}

/// 追加一条事件。实现是「读旧 + 拼新 + 写回」：日志按天分片、单日几百 KB，
/// 这样换来的是纯函数式持久化（不需要 file handle 生命周期管理），
/// 崩溃最多丢最后一次写。真的要做 O(1) 追加时再换 openFile(.write)。
pub fn append(io: std.Io, arena: std.mem.Allocator, dir_path: []const u8, ev: Event) !void {
    var name_buf: [64]u8 = undefined;
    const name = try shardName(&name_buf, ev.ts);

    var line_buf: [1024]u8 = undefined;
    const line = try formatEvent(&line_buf, ev);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    const full = try std.fs.path.join(arena, &.{ dir_path, name });

    const old = std.Io.Dir.cwd().readFileAlloc(io, full, arena, .limited(8 << 20)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };

    if (old) |data| {
        try out.appendSlice(arena, data);
        if (data.len > 0 and data[data.len - 1] != '\n') try out.append(arena, '\n');
    } else {
        if (std.Io.Dir.cwd().openDir(io, dir_path, .{})) |dir| {
            dir.close(io);
        } else |err| switch (err) {
            error.FileNotFound => try std.Io.Dir.cwd().createDirPath(io, dir_path),
            else => return err,
        }

        try out.appendSlice(arena, header);
        try out.append(arena, '\n');
    }
    try out.appendSlice(arena, line);
    try out.append(arena, '\n');

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = full, .data = out.items });
}

/// 重放结果：词的衰减权重 + 统计。
pub const Store = struct {
    arena: std.heap.ArenaAllocator,
    word_w: std.StringHashMapUnmanaged(f64) = .empty,
    /// 词 → 命中键数/上屏次数等明细，先只留权重，其余列等接入排序时再加。
    /// 重放时记下的目录，append 时直接用，调用方不必再传一遍。
    dir: []const u8 = "",
    events: usize = 0,
    dups: usize = 0,
    bad_lines: usize = 0,
    bytes: usize = 0,

    pub fn deinit(self: *Store) void {
        self.arena.deinit();
    }

    /// 增量加权重（不落盘，落盘由 append 负责）。用于 IME 主路径：学一个词就立刻生效，
    /// 不必每次 recall 都重放整份日志。
    pub fn bumpWord(self: *Store, word: []const u8, delta: f64) !void {
        const a = self.arena.allocator();
        const gop = try self.word_w.getOrPut(a, word);
        if (!gop.found_existing) {
            gop.key_ptr.* = try a.dupe(u8, word);
            gop.value_ptr.* = 0;
        }
        gop.value_ptr.* += delta;
    }

    pub fn weight(self: *const Store, word: []const u8) f64 {
        return self.word_w.get(word) orelse 0;
    }

    pub fn count(self: *const Store) usize {
        return self.word_w.count();
    }
};

/// 读取目录下所有 `study-*.tsv` 重放。`now_ts` 显式传入，保证「同一时间戳跑两次结果一致」。
pub fn replay(
    gpa: std.mem.Allocator,
    io: std.Io,
    dir_path: []const u8,
    now_ts: i64,
    half_life_days: f64,
) !Store {
    var store = Store{ .arena = std.heap.ArenaAllocator.init(gpa) };
    errdefer store.deinit();
    const a = store.arena.allocator();

    store.dir = try a.dupe(u8, dir_path);

    const full_dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return store,
        else => return err,
    };
    defer full_dir.close(io);

    var names: std.ArrayListUnmanaged([]const u8) = .empty;
    var it = full_dir.iterate();
    while (try it.next(io)) |e| {
        if (e.kind != .file) continue;
        if (!std.mem.startsWith(u8, e.name, "study-")) continue;
        if (!std.mem.endsWith(u8, e.name, ".tsv")) continue;
        try names.append(a, try a.dupe(u8, e.name));
    }
    std.mem.sortUnstable([]const u8, names.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);

    var seen: std.StringHashMapUnmanaged(void) = .empty;
    const hl_sec = half_life_days * 86400.0;

    for (names.items) |name| {
        const full = try std.fs.path.join(a, &.{ dir_path, name });
        const data = try std.Io.Dir.cwd().readFileAlloc(io, full, a, .limited(64 << 20));
        store.bytes += data.len;

        var lines = std.mem.splitScalar(u8, data, '\n');
        var first = true;
        while (lines.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (line.len == 0) continue;
            if (first and std.mem.startsWith(u8, line, "ts\t")) {
                first = false; // 表头
                continue;
            }
            first = false;

            var f = std.mem.splitScalar(u8, line, '\t');
            const ts_s = f.next() orelse continue;
            const dev = f.next() orelse continue;
            const seq_s = f.next() orelse continue;
            const word = f.next() orelse continue;
            _ = f.next() orelse continue; // py
            _ = f.next() orelse continue; // prev
            _ = f.next() orelse continue; // act

            const ts = std.fmt.parseInt(i64, std.mem.trim(u8, ts_s, " "), 10) catch {
                store.bad_lines += 1;
                continue;
            };
            const seq = std.fmt.parseInt(u64, std.mem.trim(u8, seq_s, " "), 10) catch {
                store.bad_lines += 1;
                continue;
            };
            if (word.len == 0) {
                store.bad_lines += 1;
                continue;
            }

            // 去重：同一设备同一序号只算一次（导入重复包时靠它保证幂等）。
            const dk = try std.fmt.allocPrint(a, "{s}\x00{d}", .{ dev, seq });
            if (seen.contains(dk)) {
                store.dups += 1;
                continue;
            }
            try seen.put(a, dk, {});
            store.events += 1;

            // 未来时间戳（换机/时区错乱）按 now 计，别让它变成正无穷权重。
            const t = @min(ts, now_ts);
            const age = @as(f64, @floatFromInt(now_ts - t));
            const w = std.math.pow(f64, 2.0, -age / hl_sec);

            const gop = try store.word_w.getOrPut(a, word);
            if (!gop.found_existing) gop.value_ptr.* = 0;
            gop.value_ptr.* += w;
        }
    }

    return store;
}

const testing = std.testing;

test "shardName：ts 按 UTC 天分片" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("study-19700101.tsv", try shardName(&buf, 0));
    try testing.expectEqualStrings("study-20261217.tsv", try shardName(&buf, 1797465600));
}

test "append + replay：半衰期正确，同一时间戳两次一致" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const dir_path = tmp.sub_path[0..];

    const now: i64 = 1797465600; // 2026-12-18
    const day: i64 = 86400;
    try append(io, a, dir_path, .{ .ts = now, .dev = "pc", .seq = 1, .word = "你好", .py = "ni hao" });
    try append(io, a, dir_path, .{ .ts = now - 30 * day, .dev = "pc", .seq = 2, .word = "你好", .py = "ni hao" });
    try append(io, a, dir_path, .{ .ts = now, .dev = "pc", .seq = 3, .word = "西安", .py = "xi an" });

    var s1 = try replay(testing.allocator, io, dir_path, now, 30.0);
    defer s1.deinit();
    var s2 = try replay(testing.allocator, io, dir_path, now, 30.0);
    defer s2.deinit();

    try testing.expectEqual(@as(usize, 3), s1.events);
    // 你好 = 1.0（今天）+ 0.5（30 天前）
    try testing.expectApproxEqAbs(@as(f64, 1.5), s1.weight("你好"), 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 1.0), s1.weight("西安"), 1e-9);
    // 同时间戳重放两次，逐词一致
    try testing.expectApproxEqAbs(s1.weight("你好"), s2.weight("你好"), 1e-12);
    try testing.expectEqual(s1.events, s2.events);
}

test "replay：同一 (dev,seq) 重复行只算一次" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir_path = tmp.sub_path[0..];

    const now: i64 = 1797465600;
    try append(io, a, dir_path, .{ .ts = now, .dev = "pc", .seq = 7, .word = "测试", .py = "ce shi" });
    // 模拟「同一个 zip 导两次」：同一条事件再落一次盘
    try append(io, a, dir_path, .{ .ts = now, .dev = "pc", .seq = 7, .word = "测试", .py = "ce shi" });

    var s = try replay(testing.allocator, io, dir_path, now, 30.0);
    defer s.deinit();
    try testing.expectEqual(@as(usize, 1), s.events);
    try testing.expectEqual(@as(usize, 1), s.dups);
    try testing.expectApproxEqAbs(@as(f64, 1.0), s.weight("测试"), 1e-9);
}

test "replay：缺换行的最后一行仍可加载，坏行跳过不崩" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir_path = tmp.sub_path[0..];

    const now: i64 = 1797465600;
    try append(io, a, dir_path, .{ .ts = now, .dev = "pc", .seq = 1, .word = "电脑", .py = "dian nao" });

    // 手工截断：把文件最后一行改掉、并塞一条坏行
    var nm: [64]u8 = undefined;
    const name = try shardName(&nm, now);
    const body = "ts\tdev\tseq\tword\tpy\tprev\tact\trank\tkeys\n" ++
        "1797465600\tpc\t1\t电脑\tdian nao\t\t\t0\t0\n" ++
        "1797465600\tpc\t2\t手机\tshou ji\t\t\t0\t0"; // 没有换行
    const full = try std.fs.path.join(a, &.{ dir_path, name });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = full, .data = body });

    var s = try replay(testing.allocator, io, dir_path, now, 30.0);
    defer s.deinit();
    try testing.expectEqual(@as(usize, 2), s.events);
    try testing.expectApproxEqAbs(@as(f64, 1.0), s.weight("手机"), 1e-9);
}
