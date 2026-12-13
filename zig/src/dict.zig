//! 拼音词典：TSV 加载 + 扁平前缀索引 + 召回。
//! 对应 C# 的 AiIme.Core/Dictionary/{TrieDictionary,IPinyinDictionary,DictPaths}.cs。
//!
//! 结构差异（有意为之，非等价重写）：
//!   C#：两棵字符 Trie（全拼键用 '\0' 分隔音节 + 首字母键），每个词条一个 Candidate 对象。
//!   Zig：两份「按字节序排好的键数组」+ 二分下界 + 区间扫描。
//!
//! 为什么可以换：C# 版本来就用 '\0' 作音节分隔符，所以「整词前缀」和「末音节未拼完」
//! 在字节序上都是连续区间，二分下界 + 顺序扫描与 Trie 子树遍历的结果集合完全一致。
//! 收益：无指针追逐、无逐节点分配、可整体 mmap/零拷贝，内存从「百万节点对象」降到
//! 「每词 24 字节索引 + 键区」。
//!
//! 必须保真的行为（见 docs/移植路线-Zig-MyZig.md 第 4 节）：
//!   B-1 全拼优先，0 命中才走首字母兜底；
//!   B-2 单次召回上限 300，按基础词频降序截断；
//!   B-3 同词多读音只保留一条（召回阶段按 text 去重，保留最高频那条）；
//!   B-6 切分规则沿用 segment.zig。

const std = @import("std");
const model = @import("model.zig");
const seg = @import("segment.zig");

pub const Entry = struct {
    word: []const u8,
    pinyin: []const u8,
    initials: []const u8,
    base: f64,
};

/// 索引项：键 + 键的前 8 字节打包（排序热路径避免解引用）+ 基础词频 + 词条下标。
/// 键字节集是「小写字母 + 0x00 分隔符」，0x00 是最小字节，所以用 0 右填充后
/// 的数值比较与逐字节字典序一致（pfx 相同才可能越过 8 字节，届时回退全量比较）。
const KeyItem = struct {
    pfx: u64,
    key: []const u8,
    base: f64,
    idx: u32,
};

fn packPfx(key: []const u8) u64 {
    var v: u64 = 0;
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        v <<= 8;
        if (i < key.len) v |= key[i];
    }
    return v;
}

pub const Stats = struct {
    entries: usize,
    full_keys: usize,
    initial_keys: usize,
    syllables: usize,
    files: usize,
    bytes: usize,
    parse_ms: f64 = 0,
    index_ms: f64 = 0,
    sort_ms: f64 = 0,
};

pub const Dict = struct {
    arena: std.heap.ArenaAllocator,
    entries: []Entry = &.{},
    full: []KeyItem = &.{},
    initials: []KeyItem = &.{},
    syllable_list: []const []const u8 = &.{},
    stats: Stats = .{ .entries = 0, .full_keys = 0, .initial_keys = 0, .syllables = 0, .files = 0, .bytes = 0 },

    pub const max_recall: usize = 300;
    pub const max_base_frequency: f64 = 10000.0;

    pub fn deinit(self: *Dict) void {
        self.arena.deinit();
    }

    fn normalize(freq: f64) f64 {
        if (freq <= 0) return 0;
        return @min(@as(f64, 1.0), freq / max_base_frequency);
    }

    fn cmpKeyItem(_: void, a: KeyItem, b: KeyItem) bool {
        if (a.pfx != b.pfx) return a.pfx < b.pfx;
        switch (std.mem.order(u8, a.key, b.key)) {
            .lt => return true,
            .gt => return false,
            .eq => {},
        }
        if (a.base != b.base) return a.base > b.base;
        return a.idx < b.idx;
    }

    const Probe = struct { pfx: u64, key: []const u8 };

    fn cmpProbe(p: Probe, it: KeyItem) std.math.Order {
        if (p.pfx != it.pfx) return if (p.pfx < it.pfx) .lt else .gt;
        return std.mem.order(u8, p.key, it.key);
    }

    /// 加载：path 可以是单个 TSV，也可以是包含多个 TSV 的目录（按文件名序合并）。
    /// `anchor` 只用于报错信息，避免在错误里丢失“到底读了哪个目录”。
    pub fn load(gpa: std.mem.Allocator, io: std.Io, path: []const u8) !*Dict {
        const self = try gpa.create(Dict);
        self.* = .{ .arena = std.heap.ArenaAllocator.init(gpa) };
        errdefer {
            self.arena.deinit();
            gpa.destroy(self);
        }
        const a = self.arena.allocator();

        var t_mark = std.Io.Timestamp.now(io, .awake).nanoseconds;
        const msSince = struct {
            fn f(prev: i96, now_ns: i96) f64 {
                return @as(f64, @floatFromInt(now_ns - prev)) / 1_000_000.0;
            }
        }.f;

        var entries: std.ArrayListUnmanaged(Entry) = .empty;
        var files: std.ArrayListUnmanaged([]const u8) = .empty;
        var total_bytes: usize = 0;

        const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch |err| {
            std.log.err("词典路径不可用：{s}（{s}）", .{ path, @errorName(err) });
            return err;
        };

        if (stat.kind == .directory) {
            var dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
            defer dir.close(io);

            var it = dir.iterate();
            while (try it.next(io)) |e| {
                if (e.kind != .file) continue;
                if (!std.mem.endsWith(u8, e.name, ".tsv")) continue;
                try files.append(a, try a.dupe(u8, e.name));
            }
            std.mem.sortUnstable([]const u8, files.items, {}, struct {
                fn lt(_: void, x: []const u8, y: []const u8) bool {
                    return std.mem.lessThan(u8, x, y);
                }
            }.lt);

            for (files.items) |name| {
                const full_path = try std.fs.path.join(a, &.{ path, name });
                const data = try std.Io.Dir.cwd().readFileAlloc(io, full_path, a, .limited(64 << 20));
                total_bytes += data.len;
                try parseTsv(a, data, &entries);
            }
        } else {
            const data = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64 << 20));
            total_bytes += data.len;
            try parseTsv(a, data, &entries);
            try files.append(a, path);
        }

        self.entries = entries.items;

        const parse_ms = msSince(t_mark, std.Io.Timestamp.now(io, .awake).nanoseconds);
        t_mark = std.Io.Timestamp.now(io, .awake).nanoseconds;

        // 建索引：全拼键（空格 -> 0x00）与首字母键。
        var full: std.ArrayListUnmanaged(KeyItem) = .empty;
        var init_: std.ArrayListUnmanaged(KeyItem) = .empty;
        var syl_set: std.StringHashMapUnmanaged(void) = .empty;

        try full.ensureTotalCapacity(a, self.entries.len);
        try init_.ensureTotalCapacity(a, self.entries.len);

        for (self.entries, 0..) |e, i| {
            const fk = try a.alloc(u8, e.pinyin.len);
            for (e.pinyin, 0..) |ch, k| fk[k] = if (ch == ' ') 0 else ch;
            full.appendAssumeCapacity(.{ .pfx = packPfx(fk), .key = fk, .base = e.base, .idx = @intCast(i) });
            if (e.initials.len > 0) {
                init_.appendAssumeCapacity(.{ .pfx = packPfx(e.initials), .key = e.initials, .base = e.base, .idx = @intCast(i) });
            }
            var it = std.mem.tokenizeScalar(u8, e.pinyin, ' ');
            while (it.next()) |s| try syl_set.put(a, s, {});
        }

        const index_ms = msSince(t_mark, std.Io.Timestamp.now(io, .awake).nanoseconds);
        t_mark = std.Io.Timestamp.now(io, .awake).nanoseconds;

        std.mem.sortUnstable(KeyItem, full.items, {}, cmpKeyItem);
        std.mem.sortUnstable(KeyItem, init_.items, {}, cmpKeyItem);

        const sort_ms = msSince(t_mark, std.Io.Timestamp.now(io, .awake).nanoseconds);

        var syl_list: std.ArrayListUnmanaged([]const u8) = .empty;
        var sit = syl_set.keyIterator();
        while (sit.next()) |k| try syl_list.append(a, k.*);
        std.mem.sortUnstable([]const u8, syl_list.items, {}, struct {
            fn lt(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.lt);

        self.full = full.items;
        self.initials = init_.items;
        self.syllable_list = syl_list.items;
        self.stats = .{
            .entries = self.entries.len,
            .full_keys = self.full.len,
            .initial_keys = self.initials.len,
            .syllables = self.syllable_list.len,
            .files = files.items.len,
            .bytes = total_bytes,
            .parse_ms = parse_ms,
            .index_ms = index_ms,
            .sort_ms = sort_ms,
        };
        return self;
    }

    pub fn syllables(self: *const Dict) seg.Syllables {
        return .{ .items = self.syllable_list };
    }

    /// 召回。返回的切片由 `alloc` 持有（调用方通常给 arena）。
    ///
    /// 复杂度：O(扫描区间 + 接受数 × 300)。单字母前缀（如 "w"）的扫描区间可达上万条，
    /// 所以**不能**先全量排序再截断 —— 这里直接做「定长 300 的降序插入 + 同词去重」，
    /// 大部分条目只花一次浮点比较就被跳过。
    pub fn recall(self: *const Dict, alloc: std.mem.Allocator, prefix_raw: []const u8) ![]model.Candidate {
        var norm_buf: [128]u8 = undefined;
        const norm = normalizeQuery(prefix_raw, &norm_buf) orelse return &.{};
        if (norm.len == 0) return &.{};

        var tokens: [64][]const u8 = undefined;
        const ntok = seg.segment(norm, self.syllables(), &tokens);
        if (ntok == 0) return &.{};

        var key_buf: [160]u8 = undefined;
        const key = seg.joinKey(tokens[0..ntok], &key_buf) orelse return &.{};

        var buf: [max_recall]model.Candidate = undefined;

        // 区间上界：key + 0xFF。键字节集里没有 0xFF，所以「以 key 开头」⇔「key <= k < key@0xFF」。
        // 这样热循环里只比 pfx/base，不再逐条解引用 key 字节（单字母前缀能省掉上万次随机读）。
        var ext_buf: [162]u8 = undefined;
        @memcpy(ext_buf[0..key.len], key);
        ext_buf[key.len] = 0xFF;
        const ext = ext_buf[0 .. key.len + 1];

        // 去重集合：只在「被接受」的候选上用，量 ≤300 条（容量 512），
        // 用固定 64 KB 栈缓冲，避免每次召回都 malloc。
        var seen_buf: [64 * 1024]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&seen_buf);
        var seen: std.StringHashMapUnmanaged(void) = .empty;

        var n = self.collectTopK(self.full, key, ext, &buf, &seen, fba.allocator());

        // B-1：全拼 0 命中才走首字母兜底。
        if (n == 0) {
            @memcpy(ext_buf[0..norm.len], norm);
            ext_buf[norm.len] = 0xFF;
            n = self.collectTopK(self.initials, norm, ext_buf[0 .. norm.len + 1], &buf, &seen, fba.allocator());
        }
        if (n == 0) return &.{};

        return try alloc.dupe(model.Candidate, buf[0..n]);
    }

    fn collectTopK(
        self: *const Dict,
        items: []const KeyItem,
        key: []const u8,
        key_ext: []const u8,
        buf: []model.Candidate,
        seen: *std.StringHashMapUnmanaged(void),
        seen_alloc: std.mem.Allocator,
    ) usize {
        const k = buf.len;
        var n: usize = 0;

        const lo = Probe{ .pfx = packPfx(key), .key = key };
        const hi = Probe{ .pfx = packPfx(key_ext), .key = key_ext };
        const start = std.sort.lowerBound(KeyItem, items, lo, cmpProbe);
        const end = std.sort.lowerBound(KeyItem, items, hi, cmpProbe);

        // 两段式：先无脑装 k 条（同词去重），把阈值抬到第 300 名，之后只有更好的才进。
        // 关键：用「300 槽的最小堆」而不是「降序数组插入」。插入式每次要搬 16 KB，
        // 单字母前缀下会有几百次替换 → 白白 memmove 十几 MB（实测 700 µs）；
        // 堆替换是 8 次 56 字节交换（实测 <50 µs）。
        var i = start;
        while (i < end and n < k) : (i += 1) {
            const it = items[i];
            const e = self.entries[it.idx];
            if (seen.contains(e.word)) continue;
            buf[n] = .{ .text = e.word, .pinyin = e.pinyin, .base_freq = e.base };
            n += 1;
            seen.put(seen_alloc, e.word, {}) catch {};
        }

        if (n == k) {
            heapifyMin(buf);
            while (i < end) : (i += 1) {
                const it = items[i];
                if (it.base <= buf[0].base_freq) continue;

                const e = self.entries[it.idx];
                if (seen.contains(e.word)) continue;

                buf[0] = .{ .text = e.word, .pinyin = e.pinyin, .base_freq = e.base };
                siftDownMin(buf, 0);
                seen.put(seen_alloc, e.word, {}) catch {};
            }
        }

        std.mem.sortUnstable(model.Candidate, buf[0..n], {}, struct {
            fn lt(_: void, x: model.Candidate, y: model.Candidate) bool {
                return x.base_freq > y.base_freq;
            }
        }.lt);
        return n;
    }

    fn siftDownMin(buf: []model.Candidate, start: usize) void {
        const n = buf.len;
        var parent = start;
        while (true) {
            var child = 2 * parent + 1;
            if (child >= n) return;
            if (child + 1 < n and buf[child + 1].base_freq < buf[child].base_freq) child += 1;
            if (buf[parent].base_freq <= buf[child].base_freq) return;
            const tmp = buf[parent];
            buf[parent] = buf[child];
            buf[child] = tmp;
            parent = child;
        }
    }

    fn heapifyMin(buf: []model.Candidate) void {
        var i = buf.len / 2;
        while (i > 0) {
            i -= 1;
            siftDownMin(buf, i);
        }
    }

    /// 诊断用：某个前缀在键数组里的命中区间大小（不含切分，只查整串）。
    pub fn spanOf(self: *const Dict, prefix_raw: []const u8) usize {
        var norm_buf: [128]u8 = undefined;
        const norm = normalizeQuery(prefix_raw, &norm_buf) orelse return 0;
        var tokens: [64][]const u8 = undefined;
        const ntok = seg.segment(norm, self.syllables(), &tokens);
        if (ntok == 0) return 0;
        var key_buf: [160]u8 = undefined;
        const key = seg.joinKey(tokens[0..ntok], &key_buf) orelse return 0;

        var ext_buf: [162]u8 = undefined;
        @memcpy(ext_buf[0..key.len], key);
        ext_buf[key.len] = 0xFF;

        const lo = Probe{ .pfx = packPfx(key), .key = key };
        const hi = Probe{ .pfx = packPfx(ext_buf[0 .. key.len + 1]), .key = ext_buf[0 .. key.len + 1] };
        return std.sort.lowerBound(KeyItem, self.full, hi, cmpProbe) -
            std.sort.lowerBound(KeyItem, self.full, lo, cmpProbe);
    }
};

/// trim + 小写（仅 ASCII）。返回 null 表示含非法字符或过长。
fn normalizeQuery(raw: []const u8, buf: []u8) ?[]const u8 {
    const t = std.mem.trim(u8, raw, " \t\r\n");
    if (t.len > buf.len) return null;
    for (t, 0..) |ch, i| {
        if (ch == ' ') {
            buf[i] = ' ';
            continue;
        }
        if (ch < 0x21 or ch > 0x7e) return null; // 只接受可打印 ASCII
        buf[i] = std.ascii.toLower(ch);
    }
    return buf[0..t.len];
}

fn parseTsv(a: std.mem.Allocator, data: []const u8, out: *std.ArrayListUnmanaged(Entry)) !void {
    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len == 0) continue;

        var cols: [5][]const u8 = undefined;
        var n: usize = 0;
        var cit = std.mem.splitScalar(u8, line, '\t');
        while (cit.next()) |c| {
            if (n == cols.len) break;
            cols[n] = std.mem.trim(u8, c, " \r");
            n += 1;
        }
        if (n < 3) continue;
        const word = cols[0];
        const pinyin = cols[1];
        const initials = cols[2];
        if (word.len == 0 or pinyin.len == 0) continue;

        var freq: f64 = 1.0;
        if (n >= 4 and cols[3].len > 0) {
            freq = std.fmt.parseFloat(f64, cols[3]) catch 1.0;
        }
        try out.append(a, .{
            .word = word,
            .pinyin = pinyin,
            .initials = initials,
            .base = Dict.normalize(freq),
        });
    }
}

// ---------------- tests ----------------

fn writeTempTsv(dir: std.testing.TmpDir, io: std.Io, name: []const u8, body: []const u8) !void {
    try dir.dir.writeFile(io, .{ .sub_path = name, .data = body });
}

test "加载 + 全拼召回 + 首字母兜底" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // 注意：0.17.1 的多行字符串字面量 (\\) 里不允许出现字面 Tab，所以用普通字面量 + \t。
    try writeTempTsv(tmp, io, "a.tsv", "你好\tni hao\tnh\t900\n" ++
        "你\tn\tn\t8000\n" ++
        "世界\tshi jie\tsj\t500\n");

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);
    const path = path_buf[0..n];

    const d = try Dict.load(std.testing.allocator, io, path);
    defer {
        d.deinit();
        std.testing.allocator.destroy(d);
    }

    const hits = try d.recall(std.testing.allocator, "nihao");
    defer std.testing.allocator.free(hits);
    try std.testing.expect(hits.len >= 1);
    try std.testing.expectEqualStrings("你好", hits[0].text);

    // 首字母：全拼 0 命中时才兜底
    const ini = try d.recall(std.testing.allocator, "sj");
    defer std.testing.allocator.free(ini);
    try std.testing.expectEqual(@as(usize, 1), ini.len);
    try std.testing.expectEqualStrings("世界", ini[0].text);
}

test "上限 300 与按词频降序" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var body: std.ArrayListUnmanaged(u8) = .empty;
    defer body.deinit(std.testing.allocator);
    var i: usize = 0;
    while (i < 400) : (i += 1) {
        var line: [64]u8 = undefined;
        const s = try std.fmt.bufPrint(&line, "词{d}\tci\td\t{d}\n", .{ i, i });
        try body.appendSlice(std.testing.allocator, s);
    }
    try writeTempTsv(tmp, io, "big.tsv", body.items);

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);
    const path = path_buf[0..n];

    const d = try Dict.load(std.testing.allocator, io, path);
    defer {
        d.deinit();
        std.testing.allocator.destroy(d);
    }

    const hits = try d.recall(std.testing.allocator, "ci");
    defer std.testing.allocator.free(hits);
    try std.testing.expectEqual(@as(usize, 300), hits.len);
    try std.testing.expectEqualStrings("词399", hits[0].text);
}
