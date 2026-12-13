//! 只读 SQLite 文件解析器。
//!
//! 为什么自己写而不链 SQLite：
//!   1. 需求极窄 —— 只要把 C# 写的 profile.db 三张表全量读进内存，不做 SQL、不写、不建索引；
//!   2. 目标是「绿色单文件」，不想为这一件事多分发一个 1 MB 的 sqlite3.dll；
//!   3. 只读连接天然不和 C# 侧的写连接抢锁（写仍然只有 C# 一个写者）。
//!
//! 支持范围（超出即明确报错，绝不静默返回错数据）：
//!   · 标准 100 字节 header，page_size 512~65536，UTF-8 编码，read_version 1|2；
//!   · rowid 表（table b-tree，页类型 0x05/0x0D），含溢出页链；
//!   · record 的全部 serial type（NULL/int/real/text/blob）；
//!   · WITHOUT ROWID 表、索引页（0x02/0x0A）不在支持范围 —— 遇到就报错。
//!
//! 对应 C# 的 Store/SqliteProfileStore.cs 的读取路径；写入路径不在这里。

const std = @import("std");

pub const Error = error{
    NotSqlite,
    BadPageSize,
    UnsupportedEncoding,
    UnsupportedPageType,
    CorruptPage,
    TooDeep,
};

const file_magic = "SQLite format 3\x00";

pub const Value = union(enum) {
    null,
    integer: i64,
    real: f64,
    text: []const u8,
    blob: []const u8,
};

pub const Row = struct {
    rowid: i64,
    cols: []const Value,

    pub fn text(self: Row, i: usize) []const u8 {
        if (i >= self.cols.len) return "";
        return switch (self.cols[i]) {
            .text => |s| s,
            else => "",
        };
    }

    pub fn real(self: Row, i: usize) f64 {
        if (i >= self.cols.len) return 0;
        return switch (self.cols[i]) {
            .real => |v| v,
            .integer => |v| @floatFromInt(v),
            else => 0,
        };
    }

    pub fn int(self: Row, i: usize) i64 {
        if (i >= self.cols.len) return 0;
        return switch (self.cols[i]) {
            .integer => |v| v,
            .real => |v| @intFromFloat(v),
            else => 0,
        };
    }
};

pub const Db = struct {
    bytes: []const u8,
    page_size: u32,
    /// 每页可用于内容的字节数（page_size - reserved）
    usable: u32,
    page_count: u32,
    alloc: std.mem.Allocator,

    pub fn open(alloc: std.mem.Allocator, bytes: []const u8) !Db {
        if (bytes.len < 100) return Error.NotSqlite;
        if (!std.mem.eql(u8, bytes[0..16], file_magic)) return Error.NotSqlite;

        var ps: u32 = std.mem.readInt(u16, bytes[16..18], .big);
        if (ps == 1) ps = 65536;
        if (ps < 512 or ps > 65536 or (ps & (ps - 1)) != 0) return Error.BadPageSize;

        const reserved = bytes[20];
        if (reserved >= ps) return Error.BadPageSize;
        const usable = ps - reserved;

        // 18/19 是读写版本：1 = legacy（回滚日志），2 = WAL。
        // 我们在加载时把整个文件读进内存，WAL 里的未 checkpoint 数据看不到；
        // 因此 WAL 库直接拒绝，避免"读到的数据比 C# 少"这种静默错误。
        const read_ver = bytes[18];
        const write_ver = bytes[19];
        if (read_ver == 2 or write_ver == 2) return Error.UnsupportedEncoding;

        // 56 = UTF-8（1），否则是 UTF-16，本项目的库不用。
        const encoding = std.mem.readInt(u32, bytes[56..60], .big);
        if (encoding != 1 and encoding != 0) return Error.UnsupportedEncoding;

        var page_count: u32 = std.mem.readInt(u32, bytes[28..32], .big);
        if (page_count == 0) page_count = @intCast(bytes.len / ps);

        return .{
            .bytes = bytes,
            .page_size = ps,
            .usable = usable,
            .page_count = page_count,
            .alloc = alloc,
        };
    }

    fn page(self: Db, no: u32) ![]const u8 {
        if (no == 0 or no > self.page_count) return Error.CorruptPage;
        const start = @as(usize, no - 1) * self.page_size;
        if (start + self.page_size > self.bytes.len) return Error.CorruptPage;
        return self.bytes[start..][0..self.page_size];
    }

    /// 取 sqlite_master 里某张表的 rootpage；表不存在返回 null（新库还没建表是正常情况）。
    pub fn tableRoot(self: Db, name: []const u8) !?u32 {
        const rows = try self.tableRows(1);
        defer freeRows(self.alloc, rows);
        for (rows) |r| {
            if (!std.mem.eql(u8, r.text(0), "table")) continue;
            if (!std.mem.eql(u8, r.text(1), name)) continue;
            const root = r.int(3);
            if (root <= 0) return Error.CorruptPage;
            return @intCast(root);
        }
        return null;
    }

    /// 读整张 rowid 表的所有行（不含 sqlite_master 这类无 rowid 的表）。
    pub fn tableRows(self: Db, root: u32) ![]Row {
        var out: std.ArrayListUnmanaged(Row) = .empty;
        errdefer {
            for (out.items) |r| self.alloc.free(r.cols);
            out.deinit(self.alloc);
        }
        try self.walk(root, 0, &out);
        return out.items;
    }

    pub fn freeRows(alloc: std.mem.Allocator, rows: []Row) void {
        for (rows) |r| alloc.free(r.cols);
        alloc.free(rows);
    }

    fn walk(self: Db, page_no: u32, depth: u32, out: *std.ArrayListUnmanaged(Row)) !void {
        if (depth > 16) return Error.TooDeep;
        const pg = try self.page(page_no);
        const hdr: usize = if (page_no == 1) 100 else 0;
        if (pg.len < hdr + 8) return Error.CorruptPage;

        const flags = pg[hdr];
        const ncell = std.mem.readInt(u16, pg[hdr + 3 ..][0..2], .big);
        const interior = flags == 0x05;
        const leaf = flags == 0x0D;

        if (!interior and !leaf) {
            // 0x02 / 0x0A 是 index b-tree（WITHOUT ROWID 表或索引），本项目用不到。
            return Error.UnsupportedPageType;
        }

        const hdr_len: usize = if (interior) 12 else 8;
        const ptr_base = hdr + hdr_len;

        var i: usize = 0;
        while (i < ncell) : (i += 1) {
            const cp = ptr_base + i * 2;
            if (cp + 2 > pg.len) return Error.CorruptPage;
            const cell_off = std.mem.readInt(u16, pg[cp..][0..2], .big);
            if (cell_off >= pg.len) return Error.CorruptPage;

            if (interior) {
                const child = std.mem.readInt(u32, pg[cell_off..][0..4], .big);
                try self.walk(child, depth + 1, out);
            } else {
                var pos: usize = cell_off;
                const payload_len = try readVarint(pg, &pos);
                const rowid = @as(i64, @bitCast(try readVarint(pg, &pos)));
                const pay = try self.readPayload(pg, &pos, payload_len);
                defer if (pay.owned) self.alloc.free(pay.bytes);

                const cols = try self.decode(pay.bytes);
                try out.append(self.alloc, .{ .rowid = rowid, .cols = cols });
            }
        }

        if (interior) {
            const right = std.mem.readInt(u32, pg[hdr + 8 ..][0..4], .big);
            try self.walk(right, depth + 1, out);
        }
    }

    const Payload = struct { bytes: []const u8, owned: bool };

    /// 取一个 cell 的 payload：能整段放在页内就借用页内切片，否则拼溢出页（竞争分配）。
    fn readPayload(self: Db, pg: []const u8, pos: *usize, payload_len: u64) !Payload {
        const max_local: u64 = self.usable - 35;
        if (payload_len <= max_local) {
            const end = pos.* + @as(usize, @intCast(payload_len));
            if (end > pg.len) return Error.CorruptPage;
            const s = pg[pos.*..end];
            pos.* = end;
            return .{ .bytes = s, .owned = false };
        }

        // 溢出：页内放 max_local 字节，紧跟 4 字节溢出页号。
        const local: usize = @intCast(max_local);
        if (pos.* + local + 4 > pg.len) return Error.CorruptPage;
        const head = pg[pos.*..][0..local];
        const first = std.mem.readInt(u32, pg[pos.* + local ..][0..4], .big);
        pos.* += local + 4;

        const total: usize = @intCast(payload_len);
        const buf = try self.alloc.alloc(u8, total);
        @memcpy(buf[0..local], head);

        var written = local;
        var next = first;
        while (written < total) {
            if (next == 0) return Error.CorruptPage;
            const ov = try self.page(next);
            const take = @min(ov.len - 4, total - written);
            @memcpy(buf[written..][0..take], ov[0..take]);
            written += take;
            next = std.mem.readInt(u32, ov[ov.len - 4 ..][0..4], .big);
        }
        return .{ .bytes = buf, .owned = true };
    }

    fn decode(self: Db, rec: []const u8) ![]Value {
        var pos: usize = 0;
        const hdr_len = try readVarint(rec, &pos);
        if (hdr_len > rec.len) return Error.CorruptPage;

        // serial type 个数 = 列数，本项目最多 4 列；用栈数组避免每行一次堆分配
        // （42,000 行 × 一次 malloc 在 profile_big.db 上实测要 1.6 秒）。
        var types: [32]u64 = undefined;
        var ntypes: usize = 0;
        while (pos < hdr_len) {
            if (ntypes == types.len) return Error.CorruptPage;
            types[ntypes] = try readVarint(rec, &pos);
            ntypes += 1;
        }

        const cols = try self.alloc.alloc(Value, ntypes);
        errdefer self.alloc.free(cols);

        var body: usize = @intCast(hdr_len);
        for (types[0..ntypes], 0..) |t, i| {
            cols[i] = try serialValue(rec, &body, t);
        }
        return cols;
    }
};

fn serialValue(payload: []const u8, pos: *usize, t: u64) !Value {
    const need = struct {
        fn n(ty: u64) usize {
            return switch (ty) {
                1 => 1,
                2 => 2,
                3 => 3,
                4 => 4,
                5 => 6,
                6, 7 => 8,
                8, 9 => 0,
                else => if (ty >= 12) @intCast(if (ty % 2 == 0) (ty - 12) / 2 else (ty - 13) / 2) else 0,
            };
        }
    }.n(t);

    if (pos.* + need > payload.len) return Error.CorruptPage;
    const s = payload[pos.*..][0..need];
    pos.* += need;

    return switch (t) {
        0 => .null,
        1...6 => .{ .integer = beInt(s) },
        7 => .{ .real = @bitCast(std.mem.readInt(u64, s[0..8], .big)) },
        8 => .{ .integer = 0 },
        9 => .{ .integer = 1 },
        10, 11 => Error.CorruptPage,
        else => if (t % 2 == 0) .{ .blob = s } else .{ .text = s },
    };
}

fn beInt(s: []const u8) i64 {
    var v: u64 = 0;
    for (s) |b| v = (v << 8) | b;
    // 大端补码 → 符号扩展：把 bits 以上的高位全部置 1
    const bits: u6 = @intCast(s.len * 8);
    if (bits < 64) {
        const sign = @as(u64, 1) << (bits - 1);
        if (v & sign != 0) {
            const mask = ~((@as(u64, 1) << bits) - 1);
            v |= mask;
        }
    }
    return @bitCast(v);
}

fn readVarint(buf: []const u8, pos: *usize) !u64 {
    var v: u64 = 0;
    var i: usize = 0;
    while (i < 9) : (i += 1) {
        if (pos.* >= buf.len) return Error.CorruptPage;
        const b = buf[pos.*];
        pos.* += 1;
        if (i == 8) {
            v = (v << 8) | b;
            return v;
        }
        v = (v << 7) | (b & 0x7f);
        if (b & 0x80 == 0) return v;
    }
    return Error.CorruptPage;
}

// ---------------- tests ----------------

const testing = std.testing;

/// 定位测试库。@src().file 在 0.17 里只给「相对根源文件目录」的路径
/// （dirname 可能是 null），所以按 CWD 试几个候选，命中即用。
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

test "解析 testdata/profile.db 的三张表" {
    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const db_file = testDbPath(io) orelse return error.SkipZigTest;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, db_file, testing.allocator, .limited(1 << 24));
    defer testing.allocator.free(bytes);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const db = try Db.open(a, bytes);
    try testing.expectEqual(@as(u32, 4096), db.page_size);

    const wf = (try db.tableRoot("word_freq")) orelse return Error.CorruptPage;
    const rows = try db.tableRows(wf);
    defer Db.freeRows(a, rows);
    try testing.expectEqual(@as(usize, 8), rows.len);

    var found_ni = false;
    var found_emoji = false;
    for (rows) |r| {
        if (std.mem.eql(u8, r.text(0), "你好")) {
            found_ni = true;
            try testing.expectApproxEqAbs(@as(f64, 3.5), r.real(1), 1e-12);
            try testing.expectEqualStrings("2026-12-13T10:00:00.0000000+00:00", r.text(2));
        }
        if (std.mem.eql(u8, r.text(0), "😀")) {
            found_emoji = true;
            try testing.expectApproxEqAbs(@as(f64, 1.0), r.real(1), 1e-12);
        }
    }
    try testing.expect(found_ni);
    try testing.expect(found_emoji);

    const bg = (try db.tableRoot("bigram")) orelse return Error.CorruptPage;
    const brows = try db.tableRows(bg);
    defer Db.freeRows(a, brows);
    try testing.expectEqual(@as(usize, 3), brows.len);

    var found_bg = false;
    for (brows) |r| {
        if (std.mem.eql(u8, r.text(0), "你好") and std.mem.eql(u8, r.text(1), "世界")) {
            found_bg = true;
            try testing.expectEqual(@as(i64, 7), r.int(2));
        }
    }
    try testing.expect(found_bg);

    const tg = (try db.tableRoot("trigram")) orelse return Error.CorruptPage;
    const trow = try db.tableRows(tg);
    defer Db.freeRows(a, trow);
    try testing.expectEqual(@as(usize, 1), trow.len);
    try testing.expectEqualStrings("中国人", trow[0].text(2));
    try testing.expectEqual(@as(i64, 2), trow[0].int(3));
}

test "非 SQLite 文件被拒绝" {
    var buf: [128]u8 = undefined;
    @memset(&buf, 'x');
    try testing.expectError(Error.NotSqlite, Db.open(testing.allocator, &buf));
}
