//! 用户记忆快照：把 C# 写的 profile.db（SQLite）在启动时一次性读进内存哈希表。
//!
//! 为什么不每次按键去查 SQLite：
//!   · 输入法一次连打要算几十条候选 × (1 次词频 + 1 次 bigram + 1 次 trigram)，
//!     SQLite 每次查询都是一次 B-tree 下降 + 字符串比较，量级在微秒以上；
//!   · 而三张表在真实使用下也就几千到几万行，全量读进哈希表只要几毫秒，
//!     之后每次查询是一次哈希 + 一次比较，百纳秒级；
//!   · 纯内存读取**完全不碰文件锁**，和 C# 侧唯一的写连接不会有任何竞争。
//!
//! 一致性：本模块只读。C# 写入后需要调用方重新 load 才会看到新数据；
//! 何时重载由上层（TSF/壳）决定，这里不轮询、不监听。

const std = @import("std");
const sqlite_ro = @import("sqlite_ro.zig");
const fsx = @import("fsx.zig");

pub const Stats = struct {
    bytes: usize = 0,
    words: usize = 0,
    bigrams: usize = 0,
    trigrams: usize = 0,
    load_ms: f64 = 0,
};

/// 复合键用 0x00 连接（词里不会出现 0x00，安全）。
pub const Profile = struct {
    arena: std.heap.ArenaAllocator,
    /// 整个 profile.db 的字节，所有字符串切片指向这里
    bytes: []const u8 = &.{},
    word_freq: std.StringHashMapUnmanaged(f64) = .empty,
    bigram: std.StringHashMapUnmanaged(u64) = .empty,
    trigram: std.StringHashMapUnmanaged(u64) = .empty,
    stats: Stats = .{},

    pub fn load(gpa: std.mem.Allocator, io: std.Io, path: []const u8) !*Profile {
        const t0 = std.Io.Timestamp.now(io, .awake).nanoseconds;

        const self = try gpa.create(Profile);
        self.* = .{ .arena = std.heap.ArenaAllocator.init(gpa) };
        errdefer {
            self.arena.deinit();
            gpa.destroy(self);
        }
        const a = self.arena.allocator();

        self.bytes = try fsx.readAll(io, a, path, 256 << 20);

        const db = try sqlite_ro.Db.open(a, self.bytes);

        if (try db.tableRoot("word_freq")) |root| {
            const rows = try db.tableRows(root);
            defer sqlite_ro.Db.freeRows(a, rows);
            try self.word_freq.ensureTotalCapacity(a, @intCast(rows.len));
            for (rows) |r| {
                const key = r.text(0);
                if (key.len == 0) continue;
                try self.word_freq.put(a, try a.dupe(u8, key), r.real(1));
            }
        }

        if (try db.tableRoot("bigram")) |root| {
            const rows = try db.tableRows(root);
            defer sqlite_ro.Db.freeRows(a, rows);
            try self.bigram.ensureTotalCapacity(a, @intCast(rows.len));
            for (rows) |r| {
                if (joinKey(a, &.{ r.text(0), r.text(1) })) |k| {
                    try self.bigram.put(a, k, @intCast(@max(0, r.int(2))));
                }
            }
        }

        if (try db.tableRoot("trigram")) |root| {
            const rows = try db.tableRows(root);
            defer sqlite_ro.Db.freeRows(a, rows);
            try self.trigram.ensureTotalCapacity(a, @intCast(rows.len));
            for (rows) |r| {
                if (joinKey(a, &.{ r.text(0), r.text(1), r.text(2) })) |k| {
                    try self.trigram.put(a, k, @intCast(@max(0, r.int(3))));
                }
            }
        }

        const t1 = std.Io.Timestamp.now(io, .awake).nanoseconds;
        self.stats = .{
            .bytes = self.bytes.len,
            .words = self.word_freq.count(),
            .bigrams = self.bigram.count(),
            .trigrams = self.trigram.count(),
            .load_ms = @as(f64, @floatFromInt(t1 - t0)) / 1_000_000.0,
        };
        return self;
    }

    pub fn deinit(self: *Profile) void {
        self.arena.deinit();
    }

    pub fn wordFreq(self: *const Profile, word: []const u8) f64 {
        return self.word_freq.get(word) orelse 0;
    }

    pub fn bigramCount(self: *const Profile, prev: []const u8, next: []const u8) u64 {
        if (prev.len + next.len + 1 > key_buf_len) return 0;
        var buf: [key_buf_len]u8 = undefined;
        const k = joinKeyBuf(&buf, &.{ prev, next }) orelse return 0;
        return self.bigram.get(k) orelse 0;
    }

    pub fn trigramCount(self: *const Profile, w1: []const u8, w2: []const u8, next: []const u8) u64 {
        if (w1.len + w2.len + next.len + 2 > key_buf_len) return 0;
        var buf: [key_buf_len]u8 = undefined;
        const k = joinKeyBuf(&buf, &.{ w1, w2, next }) orelse return 0;
        return self.trigram.get(k) orelse 0;
    }

    // ---------------- 学习回调（只改内存） ----------------
    //
    // 为什么不是"C 侧直接写 SQLite"：
    //   · 磁盘上只能有一个写者，否则两个连接对着同一页做 B-tree 修改，
    //     没有 WAL、没有 busy_timeout 的情况下必然互相踩；
    //   · C# 的 SqliteProfileStore 已经在写，还会带 Decay（整体乘 0.95）这类批量操作，
    //     那是 C 侧根本不该管的事。
    // 所以约定：C# 写盘成功后，把"这次加了什么"同步给 C 侧内存快照。
    // 两边加的是同一份增量，快照就不会漂。进程重启时再从盘上全量读一次。

    /// 词频 +delta（新词从 delta 开始）。返回 false 表示没有记忆库或分配失败。
    pub fn bumpWord(self: *Profile, word: []const u8, delta: f64) bool {
        if (word.len == 0) return false;
        if (self.word_freq.getPtr(word)) |p| {
            p.* += delta;
            return true;
        }

        const a = self.arena.allocator();
        const key = a.dupe(u8, word) catch return false;
        self.word_freq.put(a, key, delta) catch return false;
        return true;
    }

    /// bigram 计数 +1。
    pub fn bumpBigram(self: *Profile, prev: []const u8, next: []const u8) bool {
        return self.bumpNgram(&self.bigram, &.{ prev, next });
    }

    /// trigram 计数 +1。
    pub fn bumpTrigram(self: *Profile, w1: []const u8, w2: []const u8, next: []const u8) bool {
        return self.bumpNgram(&self.trigram, &.{ w1, w2, next });
    }

    fn bumpNgram(self: *Profile, m: *std.StringHashMapUnmanaged(u64), parts: []const []const u8) bool {
        for (parts) |p| if (p.len == 0) return false;

        var buf: [key_buf_len]u8 = undefined;
        const k = joinKeyBuf(&buf, parts) orelse return false;

        if (m.getPtr(k)) |p| {
            p.* += 1;
            return true;
        }

        const a = self.arena.allocator();
        const key = a.dupe(u8, k) catch return false;
        m.put(a, key, 1) catch return false;
        return true;
    }
};

const key_buf_len = 256;

fn joinKey(a: std.mem.Allocator, parts: []const []const u8) ?[]const u8 {
    var total: usize = parts.len - 1;
    for (parts) |p| total += p.len;
    const buf = a.alloc(u8, total) catch return null;
    var n: usize = 0;
    for (parts, 0..) |p, i| {
        if (i > 0) {
            buf[n] = 0;
            n += 1;
        }
        @memcpy(buf[n..][0..p.len], p);
        n += p.len;
    }
    return buf;
}

fn joinKeyBuf(buf: []u8, parts: []const []const u8) ?[]const u8 {
    var n: usize = 0;
    for (parts, 0..) |p, i| {
        if (i > 0) {
            if (n >= buf.len) return null;
            buf[n] = 0;
            n += 1;
        }
        if (n + p.len > buf.len) return null;
        @memcpy(buf[n..][0..p.len], p);
        n += p.len;
    }
    return buf[0..n];
}

// ---------------- tests ----------------

const testing = std.testing;

/// 定位测试库。@src().file 在 0.17 里只给「相对根源文件目录」的路径
/// （zig test src/root.zig 时 profile.zig 的 @src().file 就是 "profile.zig"，
/// dirname 为 null），所以不能靠它拼路径，改按 CWD 试几个候选。
const test_db_candidates = [_][]const u8{
    "testdata/profile.db",
    "../testdata/profile.db",
    "zig/testdata/profile.db",
};

fn testDbPath(io: std.Io) ?[]const u8 {
    for (test_db_candidates) |p| {
        _ = std.Io.Dir.cwd().statFile(io, p, .{}) catch continue;
        return p;
    }
    return null;
}

fn dbAvailable(io: std.Io) bool {
    return testDbPath(io) != null;
}

test "学习回调：存量词加增量、新词建条目、ngram 累加" {
    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    if (!dbAvailable(io)) return error.SkipZigTest;

    const db_path = testDbPath(io) orelse return error.SkipZigTest;
    const p = try Profile.load(testing.allocator, io, db_path);
    defer {
        p.deinit();
        testing.allocator.destroy(p);
    }

    // 存量词：3.5 + 1.0
    try testing.expect(p.bumpWord("你好", 1.0));
    try testing.expectApproxEqAbs(@as(f64, 4.5), p.wordFreq("你好"), 1e-12);

    // 纠正加权：+2.0
    try testing.expect(p.bumpWord("你好", 2.0));
    try testing.expectApproxEqAbs(@as(f64, 6.5), p.wordFreq("你好"), 1e-12);

    // 新词：直接等于增量
    try testing.expect(p.bumpWord("新时代", 1.0));
    try testing.expectApproxEqAbs(@as(f64, 1.0), p.wordFreq("新时代"), 1e-12);

    // ngram：存量 7 + 1；新组合从 1 起
    try testing.expect(p.bumpBigram("你好", "世界"));
    try testing.expectEqual(@as(u64, 8), p.bigramCount("你好", "世界"));
    try testing.expect(p.bumpBigram("新时代", "开始"));
    try testing.expectEqual(@as(u64, 1), p.bigramCount("新时代", "开始"));
    try testing.expect(p.bumpTrigram("新时代", "开始", "了"));
    try testing.expectEqual(@as(u64, 1), p.trigramCount("新时代", "开始", "了"));
}

test "从 profile.db 建内存快照并查询" {
    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    if (!dbAvailable(io)) return error.SkipZigTest;

    const db_path = testDbPath(io) orelse return error.SkipZigTest;
    const p = try Profile.load(testing.allocator, io, db_path);
    defer {
        p.deinit();
        testing.allocator.destroy(p);
    }

    try testing.expectEqual(@as(usize, 8), p.stats.words);
    try testing.expectEqual(@as(usize, 3), p.stats.bigrams);
    try testing.expectEqual(@as(usize, 1), p.stats.trigrams);

    try testing.expectApproxEqAbs(@as(f64, 3.5), p.wordFreq("你好"), 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 0.0), p.wordFreq("不存在的词"), 1e-12);

    try testing.expectEqual(@as(u64, 7), p.bigramCount("你好", "世界"));
    try testing.expectEqual(@as(u64, 0), p.bigramCount("世界", "你好"));

    try testing.expectEqual(@as(u64, 2), p.trigramCount("我们", "是", "中国人"));
    try testing.expectEqual(@as(u64, 0), p.trigramCount("我们", "是", "美国人"));
}

test "截断/非库文件被明确拒绝而不是崩" {
    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // 只有文件头、没有页内容 —— 必须报 NotSqlite，不能读出垃圾数据
    var stub: [56]u8 = undefined;
    @memset(&stub, 0);
    @memcpy(stub[0..16], "SQLite format 3\x00");
    try tmp.dir.writeFile(io, .{ .sub_path = "truncated.db", .data = &stub });
    const bytes = try tmp.dir.readFileAlloc(io, "truncated.db", testing.allocator, .limited(4096));
    defer testing.allocator.free(bytes);
    try testing.expectError(sqlite_ro.Error.NotSqlite, sqlite_ro.Db.open(testing.allocator, bytes));
}
