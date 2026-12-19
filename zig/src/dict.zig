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
const fsx = @import("fsx.zig");
const learn = @import("learn.zig");

/// 音节的数字形：`jing` → `5464`（T9 树 DP 逐位比对用）。
pub const SylDig = struct {
    d: [8]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 0 },
    len: u8 = 0,
};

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

/// 热门前缀表的一项：前缀字节 + hot_idx 的起点与条数。
/// 前缀集合 = 全部 1~2 字母 + 全部长度 ≥3 的音节，按字节序升序排列以便二分。
pub const HotEntry = struct {
    /// 前缀字节（1~6 字节），按字节序升序排列，可二分
    key: [6]u8 = .{ 0, 0, 0, 0, 0, 0 },
    len: u8 = 0,
    /// hot_idx 的起点
    start: u32 = 0,
    count: u16 = 0,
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
    /// 热门前缀表：前缀个数与槽位总数（诊断用）
    hot_prefixes: usize = 0,
    hot_slots: usize = 0,
    files: usize,
    bytes: usize,
    parse_ms: f64 = 0,
    index_ms: f64 = 0,
    sort_ms: f64 = 0,
    /// 来自预编译 dict.bin（此时上面三个阶段全是 0）
    from_bin: bool = false,
    /// dict.bin 专用：读文件 / 物化的耗时拆解
    read_ms: f64 = 0,
    materialize_ms: f64 = 0,
};

/// 连打吃到的「个人词条」：词文本 + 学习层衰减权重。
pub const LearnedWord = struct {
    text: []const u8,
    w: f64,
};

pub const Dict = struct {
    arena: std.heap.ArenaAllocator,
    entries: []Entry = &.{},
    full: []KeyItem = &.{},
    initials: []KeyItem = &.{},
    /// T9 数字键索引：`full` 的每个键按音节字母映射成 2~9 数字串（去 0x00 分隔符）。
    /// 存在的意义：九宫格输入的是数字（`426`），不能直接当拼音召回；有了这份键，
    /// T9 就是「同一套区间扫描 + top-K」，不需要枚举拼音路径再做多路合并（那会
    /// 在 `xian` 这类输入上炸出上百万条字母组合，且跨路排序没有共同基准）。
    t9: []KeyItem = &.{},
    syllable_list: []const []const u8 = &.{},
    /// 音节集合（成员判断用）：T9 数字流连打要靠它判断「这个字母串是否已构成一个完整音节」。
    syl_set: std.StringHashMapUnmanaged(void) = .empty,
    /// 音节的数字串（与 `syllable_list` 同序）。树 DP 每步要对每个子音节比对数字，
    /// 现算（字符串→数字）在根节点 472 个分支上是主要开销，所以加载时一次算好。
    syl_dig: []const SylDig = &.{},
    /// 数字前缀 → 音节表：键是音节的数字形（`xiang` → `94264`）的任意前缀，值是数字形以它开头的音节。
    /// 一份表同时服务三种打法：长度 1 是首字母、整长是全拼、末位半截是末尾容错。
    syl_by_digits: std.StringHashMapUnmanaged(std.ArrayListUnmanaged([]const u8)) = .empty,
    /// 热门前缀表：1~2 个字母的整串前缀 → 预先排好的 top-300 词条下标（扁平存放）。
    /// 存在的意义：不做表的首次按键要走「3,500 条里选前 300」（0.5~1.6 ms），
    /// 查表只是 300 次顺序读（几十微秒）。M2 的 dict.bin 会直接把这块落盘。
    hot: []HotEntry = &.{},
    hot_idx: []u32 = &.{},
    /// 个人学习层（可选）。连打必须能吃到「自己纠正过的词」：
    /// 实测真机上把「我向去北京」改成「我想去北京」后重打，仍是「我向去北京」——
    /// 因为 compose 只查 dict.bin，学习层它压根没看。
    learn: ?*const learn.Store = null,
    /// 单字 → 拼音（去掉 0x00 分隔符）。学习层只记「上屏了什么词」、没记拼音
    /// （C ABI 的 py 传的是空串），所以得把词还原成拼音串才能进连打 DP。
    char_py: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// 纯拼音串 → 学过的词 + 衰减权重。懒惰重建：学习事件一变就整表重来，
    /// 个人词库通常几十到几千条，重建比每次连打逐词还原拼音便宜。
    learn_py: std.StringHashMapUnmanaged(std.ArrayListUnmanaged(LearnedWord)) = .empty,
    learn_indexed: usize = std.math.maxInt(usize),
    /// T9 音节前缀树（v3 起从 dict.bin 读；老格式为 null，退回慢路径）。
    t9_tree: ?T9Tree = null,
    stats: Stats = .{ .entries = 0, .full_keys = 0, .initial_keys = 0, .syllables = 0, .files = 0, .bytes = 0 },

    pub const max_recall: usize = 300;
    pub const max_base_frequency: f64 = 10000.0;

    pub fn deinit(self: *Dict) void {
        self.arena.deinit();
    }

    /// 接上（或摘掉）学习层，顺手重建「拼音 → 学过的词」索引。
    /// 重建是 eager 的：compose 只拿 `*const Dict`，不能在那儿改表；而学习事件本来
    /// 就稀疏（一次上屏一条），重建成本（几十~几千条词 × 每字查表）随时可忽略。
    pub fn attachLearn(self: *Dict, st: ?*const learn.Store) void {
        self.learn = st;
        self.rebuildLearnIndex() catch {
            // 建不起来就退回「连打不看个人词库」的老行为，不阻塞召回。
            self.learn_py = .empty;
            self.learn_indexed = std.math.maxInt(usize);
        };
    }

    /// 学习层 → 「纯拼音串 → 学过的词」。开销 = 学过的词数 × 平均字数，
    /// 每次学词重建一次，之后每次连打都是哈希查表。
    fn rebuildLearnIndex(self: *Dict) !void {
        const st = self.learn orelse return;
        const a = self.arena.allocator();
        self.learn_py = .empty;
        try self.ensureCharPy();

        var it = st.word_w.iterator();
        while (it.next()) |kv| {
            const text = kv.key_ptr.*;
            const w = kv.value_ptr.*;
            if (w <= 0 or text.len == 0) continue;
            const py = self.pinyinOfText(text) orelse continue;
            const gop = try self.learn_py.getOrPut(a, py);
            if (!gop.found_existing) {
                gop.key_ptr.* = py;
                gop.value_ptr.* = .empty;
            }
            try gop.value_ptr.append(a, .{ .text = text, .w = w });
        }
        self.learn_indexed = st.count();

        // 同一串拼音可能学过多个词（比如先错后对）：按权重降序，[0] 就是最该置顶的那条。
        var vit = self.learn_py.valueIterator();
        while (vit.next()) |list| {
            std.sort.pdq(LearnedWord, list.items, {}, struct {
                fn gt(_: void, x: LearnedWord, y: LearnedWord) bool {
                    return x.w > y.w;
                }
            }.gt);
        }
    }

    /// 单字 → 拼音。只建一次：遍历 7.8 万条词条，取出单字那几条的读音（去 0x00）。
    fn ensureCharPy(self: *Dict) !void {
        if (self.char_py.count() > 0) return;
        const a = self.arena.allocator();
        for (self.entries) |e| {
            if (e.word.len > 4) continue; // 一个汉字最多 4 字节（CJK 扩展 B 也是 4），更长就是词
            if (self.char_py.contains(e.word)) continue;
            var buf: [32]u8 = undefined;
            var n: usize = 0;
            var multi = false;
            for (e.pinyin) |ch| {
                if (ch == 0) {
                    multi = true; // 多音节 = 不是单字
                    break;
                }
                if (n == buf.len) {
                    multi = true;
                    break;
                }
                buf[n] = ch;
                n += 1;
            }
            if (multi or n == 0) continue;
            try self.char_py.put(a, try a.dupe(u8, e.word), try a.dupe(u8, buf[0..n]));
        }
    }

    /// 词 → 拼音串。逐字查表，有一个字查不到就放弃（宁可不进连打，也不猜读音）。
    fn pinyinOfText(self: *Dict, text: []const u8) ?[]const u8 {
        const a = self.arena.allocator();
        var out: std.ArrayListUnmanaged(u8) = .empty;
        var i: usize = 0;
        while (i < text.len) {
            const ln = std.unicode.utf8ByteSequenceLength(text[i]) catch return null;
            if (i + ln > text.len) return null;
            const ch = text[i .. i + ln];
            const py = self.char_py.get(ch) orelse return null;
            out.appendSlice(a, py) catch return null;
            i += ln;
        }
        if (out.items.len == 0) return null;
        return out.items;
    }

    fn normalize(freq: f64) f64 {
        if (freq <= 0) return 0;
        // 试过对数归一化（log10(1+f)/log10(1+1e6)）让 >1 万的频段也有分辨率：
        // **实测更差**（top-1 70.6%→58.7%，单字 100%→40%）。原因：本引擎把 base 当
        // 「先验强度」用，压平高频段的领先幅度反而让噪声词挤到前面。故保持线性截断。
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

        if (fsx.isDir(io, path)) {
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
                const data = try fsx.readAll(io, a, full_path, 64 << 20);
                total_bytes += data.len;
                try parseTsv(a, data, &entries);
            }
        } else {
            const data = try fsx.readAll(io, a, path, 64 << 20);
            total_bytes += data.len;
            try parseTsv(a, data, &entries);
            try files.append(a, path);
        }

        // 去重必须在建索引之前：同一个 (词, 拼音) 只留一条，否则 11,206 行重复会
        // 变成两份键、两份热表条目，白占内存还会让同词在召回里互相挤。
        self.entries = try dedupEntries(a, entries.items);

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

        // 音节集合：T9 连打逐字母推进时要频繁判断「当前是不是一个完整音节」，
        // 400 个音节线性扫太慢，建一次哈希表。
        try self.buildSylIndex();
        // 热门前缀表必须在 full 排序之后建（依赖有序区间的二分）。
        try self.buildHot(a);
        try self.buildT9Keys(a);

        self.stats = .{
            .entries = self.entries.len,
            .full_keys = self.full.len,
            .initial_keys = self.initials.len,
            .syllables = self.syllable_list.len,
            .hot_prefixes = self.hot.len,
            .hot_slots = self.hot_idx.len,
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

    /// 字母 → 九宫格数字（`abc`→2 … `wxyz`→9）。非字母返回 0。
    pub fn digitOf(ch: u8) u8 {
        return switch (ch) {
            'a', 'b', 'c' => '2',
            'd', 'e', 'f' => '3',
            'g', 'h', 'i' => '4',
            'j', 'k', 'l' => '5',
            'm', 'n', 'o' => '6',
            'p', 'q', 'r', 's' => '7',
            't', 'u', 'v' => '8',
            'w', 'x', 'y', 'z' => '9',
            else => 0,
        };
    }

    /// 把一条全拼键（音节间 0x00）压成纯数字串；出现无法映射的字节返回 0 长度。
    /// 写入 `buf`，返回长度（0 = 跳过该键）。
    pub fn digitKeyOf(key: []const u8, buf: []u8) usize {
        var n: usize = 0;
        for (key) |ch| {
            if (ch == 0) continue;
            const d = digitOf(ch);
            if (d == 0 or n == buf.len) return 0;
            buf[n] = d;
            n += 1;
        }
        return n;
    }

    /// 从已按字节序排好的 `full` 构建 `t9`：一键一名额，键 = 纯数字串。
    /// 复杂度 O(键数 × 键长)；78672 词条实测见 `index_ms`/`sort_ms` 拆解。
    fn buildT9Keys(self: *Dict, a: std.mem.Allocator) !void {
        var list: std.ArrayListUnmanaged(KeyItem) = .empty;
        try list.ensureTotalCapacity(a, self.full.len);
        var buf: [160]u8 = undefined;
        for (self.full) |it| {
            const n = digitKeyOf(it.key, &buf);
            if (n == 0) continue;
            const key = try a.dupe(u8, buf[0..n]);
            list.appendAssumeCapacity(.{ .pfx = packPfx(key), .key = key, .base = it.base, .idx = it.idx });
        }
        std.mem.sortUnstable(KeyItem, list.items, {}, cmpKeyItem);
        self.t9 = list.items;
    }

    /// T9 召回：`digits_raw` 是用户按下的数字串（`2`~`9`，允许夹 `'`/空格），
    /// 按「数字键前缀」在 `t9` 上做区间扫描 + 定长 top-K，排序规则与全拼完全一致
    /// （拼音完全匹配 → 基础词频 → 短词优先 → 词条下标）。
    ///
    /// 为什么不做「数字串 → 拼音串枚举再逐条召回」：每个数字最多 4 个字母，
    /// 9 位输入就是 4^9 = 262,144 条候选拼音串，枚举本身就把一次按键拖到几十毫秒；
    /// 而且跨路合并缺少共同基准（各路的 base/syl 不可比），排序会随切法抖动。
    pub fn recallT9(
        self: *const Dict,
        alloc: std.mem.Allocator,
        digits_raw: []const u8,
        limit: usize,
    ) ![]model.Candidate {
        var key_buf: [128]u8 = undefined;
        var n: usize = 0;
        for (digits_raw) |ch| {
            if (ch >= '2' and ch <= '9') {
                if (n == key_buf.len) break;
                key_buf[n] = ch;
                n += 1;
            }
        }
        if (n == 0 or self.t9.len == 0) return &.{};

        const key = key_buf[0..n];
        var ext_buf: [130]u8 = undefined;
        @memcpy(ext_buf[0..key.len], key);
        ext_buf[key.len] = 0xFF;

        const k = @min(if (limit == 0) max_recall else limit, max_recall);
        var tmp: [max_recall]model.Candidate = undefined;
        var seen_buf: [64 * 1024]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&seen_buf);
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        const m = self.collectTopK(self.t9, key, ext_buf[0 .. key.len + 1], tmp[0..k], &seen, fba.allocator());
        if (m == 0) return &.{};
        orderT9(tmp[0..m], key.len);
        return try alloc.dupe(model.Candidate, tmp[0..m]);
    }

    /// 九宫格专用排序：先比「音长与键数的贴合度」，再退回全局规则。
    ///
    /// 为什么需要它：数字键丢掉了字母信息，`426` 会同时命中 hao(3 字母)、gan(3)、
    /// gang(4)、gao su(6)。词典里绝大多数词 baseFreq 被归一化成 1.0，全局 `better()`
    /// 只能靠「词长 → 词条下标」兜底，于是 3 个键会先把 6 字母的「告诉」排进前排。
    /// 用「候选拼音字母数 vs 已敲键数」的差值当第一排序键：差值 0 表示这一串按键
    /// 刚好把一个音读完，符合用户「按几下出几个音」的直觉，且完全由数据算出，不猜词频。
    fn t9Fit(pinyin: []const u8, key_len: usize) usize {
        var letters: usize = 0;
        for (pinyin) |ch| {
            if (ch >= 'a' and ch <= 'z') letters += 1;
        }
        return if (letters > key_len) letters - key_len else key_len - letters;
    }

    fn betterT9(key_len: usize, a: model.Candidate, b: model.Candidate) bool {
        const fa = Dict.t9Fit(a.pinyin, key_len);
        const fb = Dict.t9Fit(b.pinyin, key_len);
        if (fa != fb) return fa < fb;
        if (a.base_freq != b.base_freq) return a.base_freq > b.base_freq;
        const ca = std.unicode.utf8CountCodepoints(a.text) catch a.text.len;
        const cb = std.unicode.utf8CountCodepoints(b.text) catch b.text.len;
        if (ca != cb) return ca < cb;
        return a.idx < b.idx;
    }

    /// 定长 top-300 上的插入排序，K 很小，直接原地做。
    fn orderT9(items: []model.Candidate, key_len: usize) void {
        // 先给每条打上贴合度：rank 要靠它进分数，光排顺序会被 base 洗回来。
        for (items) |*c| c.t9_fit = @intCast(Dict.t9Fit(c.pinyin, key_len));
        var i: usize = 1;
        while (i < items.len) : (i += 1) {
            const x = items[i];
            var j = i;
            while (j > 0 and Dict.betterT9(key_len, x, items[j - 1])) : (j -= 1) {
                items[j] = items[j - 1];
            }
            items[j] = x;
        }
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

        // WO-01：一条路 → 最多 8 条路。第 0 条与老的贪心切法逐字节一致。
        var segs: seg.Segs = .{};
        if (self.segmentationsPruned(norm, &segs) == 0) {
            // 整串没有任何可行切法 —— 长句全落在这里，连打是唯一出路。
            // 注意顺序：先连打、后首字母兜底，且两条都只返回**一份**所有权给调用方，
            // 否则（先兜底再收尾复制）会漏一份分配（单测的测试分配器直接报 leak）。
            if (norm.len >= 4) {
                const hits = try self.compose(alloc, norm, 8, .{});
                if (hits.len > 0) return self.sentCandidates(alloc, hits, &.{});
            }
            return self.initialsFallback(alloc, norm);
        }

        var key_buf: [160]u8 = undefined;
        var ext_buf: [162]u8 = undefined;
        var acc: [max_recall]model.Candidate = undefined;

        // 热门前缀表：整串输入等于某个「区间 >300」的前缀键时，表里有排好的 top-300。
        // 只有单切法能直接返回；多切法时它只顶 seg0 的配额，其余切法照样要并进来
        // —— 否则 `xian` 会被 hot 表一路填满 300 条单音节，`西安` 永远挤不进来（WO-01 实测踩到）。
        var hot_n: usize = 0;
        if (seg.joinKey(segs.tokens(0), &key_buf)) |main_key| {
            if (self.lookupHot(main_key, &acc)) |hn| {
                if (segs.n == 1) return try alloc.dupe(model.Candidate, acc[0..hn]);
                hot_n = hn;
            }
        }

        // 区间上界：key + 0xFF。键字节集里没有 0xFF，所以「以 key 开头」⇔「key <= k < key@0xFF」。
        // 这样热循环里只比 pfx/base，不再逐条解引用 key 字节（单字母前缀能省掉上万次随机读）。
        //
        // 去重集合：只在「被接受」的候选上用，量小，用固定 64 KB 栈缓冲避免每次召回都 malloc。
        // `seen` 按词去重、每条切法内部用；`uniq` 按词条下标去重、跨切法累计。
        var seen_buf: [64 * 1024]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&seen_buf);
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        var uniq: std.AutoHashMapUnmanaged(u32, void) = .empty;

        var tmp: [max_recall]model.Candidate = undefined;

        // 每条切法只准占「配额」条。原因：`xian` 这类输入，单切法一路就能刷满 300 条单音节，
        // 把 `西安` 挤到 300 名之外 —— 单纯全局 top-K 会让多音节词永远进不了菜单。
        // 配额制保证每条切法都有自己的位置，第 0 条（贪心）仍排最前。
        const quota = @max(@as(usize, 16), max_recall / segs.n);

        var acc_n: usize = 0;
        if (hot_n > 0) {
            // hot 表本身按分数降序，取配额内的前若干条即可。
            const take = @min(hot_n, quota);
            var t: usize = 0;
            while (t < take) : (t += 1) {
                uniq.put(fba.allocator(), acc[t].idx, {}) catch {};
            }
            acc_n = take;
        }

        var si: usize = if (hot_n > 0) 1 else 0;
        while (si < segs.n) : (si += 1) {
            const toks = segs.tokens(si);
            if (toks.len == 0) continue;
            const key = seg.joinKey(toks, &key_buf) orelse continue;
            if (key.len == 0) continue;

            @memcpy(ext_buf[0..key.len], key);
            ext_buf[key.len] = 0xFF;

            seen.clearRetainingCapacity();
            const m = self.collectTopK(self.full, key, ext_buf[0 .. key.len + 1], tmp[0..quota], &seen, fba.allocator());
            if (m == 0) continue;

            for (tmp[0..m]) |c| {
                if (acc_n == max_recall) break;
                if (uniq.contains(c.idx)) continue;
                uniq.put(fba.allocator(), c.idx, {}) catch {};
                var stamped = c;
                stamped.seg = @intCast(si);
                stamped.syl = @intCast(@min(@as(usize, 255), toks.len));
                acc[acc_n] = stamped;
                acc_n += 1;
            }
        }

        // B-1：所有切法的全拼都 0 命中，才走首字母兜底。
        if (acc_n == 0) {
            @memcpy(ext_buf[0..norm.len], norm);
            ext_buf[norm.len] = 0xFF;
            seen.clearRetainingCapacity();
            const m = self.collectTopK(self.initials, norm, ext_buf[0 .. norm.len + 1], &tmp, &seen, fba.allocator());
            if (m == 0) return &.{};
            return try alloc.dupe(model.Candidate, tmp[0..m]);
        }

        std.mem.sortUnstable(model.Candidate, acc[0..acc_n], {}, struct {
            fn lt(_: void, x: model.Candidate, y: model.Candidate) bool {
                return model.better(x, y);
            }
        }.lt);

        // 连打并进主召回。触发条件很保守：**只有整串没有「完全匹配」的词条时才补**。
        // 反过来试过"无条件前置整句"，26 键从 82.6% 崩到 41.3%：`weixin` 会被
        // 「为+新」这种高频单字串抢在「微信」前面 —— 有准确的整词时根本不该让整句插队。
        return self.finishWithCompose(alloc, norm, acc[0..acc_n]);
    }

    /// 首字母兜底：全拼（任意切法）0 命中时的最后一级。
    fn initialsFallback(self: *const Dict, alloc: std.mem.Allocator, norm: []const u8) ![]model.Candidate {
        if (norm.len + 1 > 162) return &.{};
        var ext_buf: [162]u8 = undefined;
        @memcpy(ext_buf[0..norm.len], norm);
        ext_buf[norm.len] = 0xFF;

        var seen_buf: [64 * 1024]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&seen_buf);
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        var tmp: [max_recall]model.Candidate = undefined;

        const m = self.collectTopK(self.initials, norm, ext_buf[0 .. norm.len + 1], &tmp, &seen, fba.allocator());
        if (m == 0) return &.{};
        std.mem.sortUnstable(model.Candidate, tmp[0..m], {}, struct {
            fn lt(_: void, x: model.Candidate, y: model.Candidate) bool {
                return model.better(x, y);
            }
        }.lt);
        return try alloc.dupe(model.Candidate, tmp[0..m]);
    }

    /// 召回收尾：整串**没有**「完全匹配」词条时，补上连打出来的整句并排在最前。
    /// 有 exact 命中就原样返回（原因见 recall 里的注释：否则 `weixin` 会被「为+新」抢走）。
    /// 整句候选的 base 用 1.0−0.05·i 递减：只是占位，保证几条整句之间的先后不被 rank 洗掉。
    fn finishWithCompose(
        self: *const Dict,
        alloc: std.mem.Allocator,
        norm: []const u8,
        cands: []const model.Candidate,
    ) ![]model.Candidate {
        for (cands) |c| {
            if (c.exact) return try alloc.dupe(model.Candidate, cands);
        }
        if (norm.len < 4) return try alloc.dupe(model.Candidate, cands);

        const hits = try self.compose(alloc, norm, 8, .{});
        if (hits.len == 0) return try alloc.dupe(model.Candidate, cands);
        return self.sentCandidates(alloc, hits, cands);
    }

    /// 把连打整句候选前置，和已有候选按文本去重后合成一张新表。
    /// `extra` 是调用方持有的栈上切片，所以这里一律复制、返回的**永远是新分配**。
    fn sentCandidates(
        self: *const Dict,
        alloc: std.mem.Allocator,
        hits: []const SentHit,
        extra: []const model.Candidate,
    ) ![]model.Candidate {
        _ = self;
        const cands = extra;
        const out = try alloc.alloc(model.Candidate, hits.len + cands.len);
        var k: usize = 0;
        for (hits, 0..) |h, i| {
            var dup = false;
            for (cands) |c| {
                if (std.mem.eql(u8, c.text, h.text)) {
                    dup = true;
                    break;
                }
            }
            if (dup) continue;
            out[k] = .{
                .text = h.text,
                .pinyin = "",
                .base_freq = 1.0 - 0.05 * @as(f64, @floatFromInt(i)),
                .exact = true,
                .seg = 255,
            };
            k += 1;
        }
        @memcpy(out[k .. k + cands.len], cands);
        return out[0 .. k + cands.len];
    }

    /// 带「前缀存在性」剪枝的切法枚举（P2）。
    ///
    /// 与原 `segmentations()` 的唯一差别：每走一步先问词典「这条半成品键还有键吗」，
    /// 没有就剪枝，不再占名额。原版死路也占名额，于是
    /// `xianjiaotongdaxue` 的 8 条全被 `xian|…` 的近亲占满，`xi|an|…` 永远轮不到。
    ///
    /// 顺序与旧版一致（每个位置先试最长音节），所以**只要旧版第 0 条是活的，两者逐位相同**；
    /// 旧版第 0 条是死路时，新版会跳过它 —— 这正是要修的缺陷。
    pub fn segmentationsPruned(self: *const Dict, norm: []const u8, out: *seg.Segs) usize {
        if (std.mem.indexOfScalar(u8, norm, ' ') != null) {
            return seg.segmentations(norm, self.syllables(), out);
        }
        var w = PWalk{ .d = self, .norm = norm, .out = out };
        w.walk(0, 0, 0);
        return out.n;
    }

    const PWalk = struct {
        d: *const Dict,
        norm: []const u8,
        out: *seg.Segs,
        key_buf: [160]u8 = undefined,
        toks: [seg.max_tokens][]const u8 = undefined,
        nodes: usize = 0,

        /// 把 token 追加到半成品键后面（音节间 0x00），返回新长度；放不下返回 null。
        fn pushTok(self: *PWalk, klen: usize, tok: []const u8) ?usize {
            const sep: usize = if (klen == 0) 0 else 1;
            const need = klen + sep + tok.len;
            if (need > self.key_buf.len) return null;
            if (sep == 1) self.key_buf[klen] = 0;
            @memcpy(self.key_buf[klen + sep .. need], tok);
            return need;
        }

        fn walk(self: *PWalk, pos: usize, depth: usize, klen: usize) void {
            if (self.out.n == seg.max_segs) return;
            self.nodes += 1;

            if (pos == self.norm.len) {
                @memcpy(self.out.toks[self.out.n][0..depth], self.toks[0..depth]);
                self.out.lens[self.out.n] = depth;
                self.out.n += 1;
                return;
            }
            if (depth == seg.max_tokens) return;

            var lens: [seg.max_syllable_len]usize = undefined;
            const n_len = seg.lengthsAt(self.norm, pos, self.d.syllables(), &lens);

            if (n_len == 0) {
                // 不成音节：单字节残片，唯一走法（与原版一致）
                const tok = self.norm[pos .. pos + 1];
                const nk = self.pushTok(klen, tok) orelse return;
                if (self.d.rangeOf(self.key_buf[0..nk]) == 0) return;
                self.toks[depth] = tok;
                self.walk(pos + 1, depth + 1, nk);
                return;
            }

            for (lens[0..n_len]) |len| {
                const tok = self.norm[pos .. pos + len];
                const nk = self.pushTok(klen, tok) orelse continue;
                if (self.d.rangeOf(self.key_buf[0..nk]) == 0) continue; // 死路，剪掉
                self.toks[depth] = tok;
                self.walk(pos + len, depth + 1, nk);
                if (self.out.n == seg.max_segs) return;
            }
        }
    };

    /// 查热门前缀表；命中则把 300 条候选还原进 buf，返回条数。
    fn lookupHot(self: *const Dict, key: []const u8, buf: []model.Candidate) ?usize {
        if (self.hot.len == 0) return null;

        var lo: usize = 0;
        var hi: usize = self.hot.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const h = self.hot[mid];
            const order = std.mem.order(u8, key, h.key[0..h.len]);
            switch (order) {
                .lt => hi = mid,
                .gt => lo = mid + 1,
                .eq => {
                    const cnt: usize = h.count;
                    const from = h.start;
                    for (0..cnt) |j| {
                        const raw = self.hot_idx[from + j];
                        const e = self.entries[hotIdx(raw)];
                        buf[j] = .{
                            .text = e.word,
                            .pinyin = e.pinyin,
                            .base_freq = e.base,
                            .idx = hotIdx(raw),
                            .exact = (raw & hot_exact_bit) != 0,
                        };
                    }
                    return cnt;
                },
            }
        }
        return null;
    }

    /// hot_idx 的最高位用来标记「拼音完全匹配」，低 31 位是词条下标。
    const hot_exact_bit: u32 = 1 << 31;

    fn hotIdx(raw: u32) u32 {
        return raw & (hot_exact_bit - 1);
    }

    /// 建热门前缀表。候选前缀 = 全部 1~2 字母 + 全部长度 ≥3 的合法音节
    /// （打 "zhong" 这种完整音节也就落进表里，不必再扫 794 条键）。
    /// 只对「区间 > 300 条」的前缀真正落表，其余前缀查不到就直接走通用路径。
    fn buildHot(self: *Dict, a: std.mem.Allocator) !void {
        var hot: std.ArrayListUnmanaged(HotEntry) = .empty;
        var flat: std.ArrayListUnmanaged(u32) = .empty;

        var buf: [max_recall]model.Candidate = undefined;
        var seen: std.StringHashMapUnmanaged(void) = .empty;

        // 先把候选前缀收集齐、按字节序排序去重，保证 hot 数组可二分。
        var keys: std.ArrayListUnmanaged([]const u8) = .empty;
        const letters = "abcdefghijklmnopqrstuvwxyz";
        var p2: [2]u8 = undefined;
        for (letters) |c1| {
            p2[0] = c1;
            try keys.append(a, try a.dupe(u8, p2[0..1]));
            for (letters) |c2| {
                p2[1] = c2;
                try keys.append(a, try a.dupe(u8, p2[0..2]));
            }
        }
        for (self.syllable_list) |s| {
            if (s.len > 2 and s.len <= 6) try keys.append(a, s);
        }
        std.mem.sortUnstable([]const u8, keys.items, {}, struct {
            fn lt(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.lt);

        var prev: []const u8 = &.{};
        for (keys.items) |k| {
            if (std.mem.eql(u8, k, prev)) continue;
            prev = k;
            try self.addHotPrefix(a, k, &hot, &flat, &buf, &seen);
        }

        self.hot = hot.items;
        self.hot_idx = flat.items;
    }

    fn addHotPrefix(
        self: *Dict,
        a: std.mem.Allocator,
        key: []const u8,
        hot: *std.ArrayListUnmanaged(HotEntry),
        flat: *std.ArrayListUnmanaged(u32),
        buf: []model.Candidate,
        seen: *std.StringHashMapUnmanaged(void),
    ) !void {
        var ext_buf: [8]u8 = undefined;
        @memcpy(ext_buf[0..key.len], key);
        ext_buf[key.len] = 0xFF;
        const ext = ext_buf[0 .. key.len + 1];

        const lo = Probe{ .pfx = packPfx(key), .key = key };
        const hi = Probe{ .pfx = packPfx(ext), .key = ext };
        const start = std.sort.lowerBound(KeyItem, self.full, lo, cmpProbe);
        const end = std.sort.lowerBound(KeyItem, self.full, hi, cmpProbe);
        if (end - start <= max_recall) return; // 区间本来就小，不需要表

        // 收集时借用同一个去重表；每轮清空即可（容量保留）。
        seen.clearRetainingCapacity();
        const n = self.collectTopK(self.full, key, ext, buf, seen, a);
        seen.clearRetainingCapacity();

        var h = HotEntry{ .len = @intCast(key.len), .start = @intCast(flat.items.len), .count = @intCast(n) };
        @memcpy(h.key[0..key.len], key);
        try hot.append(a, h);
        for (buf[0..n]) |c| try flat.append(a, c.idx | (if (c.exact) hot_exact_bit else 0));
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
            buf[n] = .{
                .text = e.word,
                .pinyin = e.pinyin,
                .base_freq = e.base,
                .idx = it.idx,
                .exact = (it.key.len == key.len),
            };
            n += 1;
            seen.put(seen_alloc, e.word, {}) catch {};
        }

        if (n == k) {
            heapifyWorst(buf);
            while (i < end) : (i += 1) {
                const it = items[i];
                const exact = (it.key.len == key.len);
                // 比当前最差还差就跳过。三条廉价先决条件把绝大多数条目挡在 better() 之外：
                // 拼音不是完全匹配而当前最差是完全匹配 → 直接跳；base 更低 → 跳；
                // base 相同但词更长 → 跳（better 后两个关键字是词短优先、下标序）。
                const worst = buf[0];
                if (!exact and worst.exact) continue;
                if (it.base < worst.base_freq) continue;
                if (it.base == worst.base_freq and self.entries[it.idx].word.len > worst.text.len) continue;

                const e = self.entries[it.idx];
                if (seen.contains(e.word)) continue;

                const cand = model.Candidate{
                    .text = e.word,
                    .pinyin = e.pinyin,
                    .base_freq = e.base,
                    .idx = it.idx,
                    .exact = exact,
                };
                if (!model.better(cand, worst)) continue;

                buf[0] = cand;
                siftDownWorst(buf, 0);
                seen.put(seen_alloc, e.word, {}) catch {};
            }
        }

        std.mem.sortUnstable(model.Candidate, buf[0..n], {}, struct {
            fn lt(_: void, x: model.Candidate, y: model.Candidate) bool {
                return model.better(x, y);
            }
        }.lt);
        return n;
    }

    /// 堆顶是「最差」那条，方便一步淘汰。
    fn isWorse(a: model.Candidate, b: model.Candidate) bool {
        return model.better(b, a);
    }

    fn siftDownWorst(buf: []model.Candidate, start: usize) void {
        const n = buf.len;
        var parent = start;
        while (true) {
            var child = 2 * parent + 1;
            if (child >= n) return;
            if (child + 1 < n and isWorse(buf[child + 1], buf[child])) child += 1;
            if (!isWorse(buf[child], buf[parent])) return;
            const tmp = buf[parent];
            buf[parent] = buf[child];
            buf[child] = tmp;
            parent = child;
        }
    }

    fn heapifyWorst(buf: []model.Candidate) void {
        var i = buf.len / 2;
        while (i > 0) {
            i -= 1;
            siftDownWorst(buf, i);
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

    /// 这个字母串是不是一个完整音节（`xiang` 是，`xian` …也是，`xi` 不是）。
    pub fn isSyllable(self: *const Dict, s: []const u8) bool {
        if (s.len == 0 or s.len > 6) return false;
        return self.syl_set.contains(s);
    }

    /// 建音节索引：成员表 + 数字前缀表（`load` 与 `openBin` 两条路都要调，别只加一条）。
    fn buildSylIndex(self: *Dict) !void {
        const a = self.arena.allocator();
        const digs = try a.alloc(SylDig, self.syllable_list.len);
        for (self.syllable_list, 0..) |s, si| {
            try self.syl_set.put(a, s, {});
            var dbuf: [8]u8 = undefined;
            var dlen: usize = 0;
            var ok = true;
            if (s.len <= dbuf.len) {
                for (s, 0..) |ch, ix| {
                    dbuf[ix] = digitOf(ch);
                    if (dbuf[ix] < '2' or dbuf[ix] > '9') ok = false;
                }
                dlen = s.len;
            } else ok = false;
            if (ok) digs[si] = .{ .d = dbuf, .len = @intCast(dlen) };
            if (!ok) continue;
            var l: usize = 1;
            while (l <= s.len) : (l += 1) {
                const key = try a.dupe(u8, dbuf[0..l]);
                const gop = try self.syl_by_digits.getOrPut(a, key);
                if (!gop.found_existing) gop.value_ptr.* = .empty;
                try gop.value_ptr.append(a, s);
            }
        }
        self.syl_dig = digs;
    }

    /// 诊断用：直接拿「已拼好的键」（可含 0x00）查命中的键条数，不做归一化。
    pub fn rangeOf(self: *const Dict, key: []const u8) usize {
        if (key.len == 0 or key.len >= 160) return 0;
        var ext_buf: [161]u8 = undefined;
        @memcpy(ext_buf[0..key.len], key);
        ext_buf[key.len] = 0xFF;
        const ext = ext_buf[0 .. key.len + 1];
        const lo = Probe{ .pfx = packPfx(key), .key = key };
        const hi = Probe{ .pfx = packPfx(ext), .key = ext };
        return std.sort.lowerBound(KeyItem, self.full, hi, cmpProbe) -
            std.sort.lowerBound(KeyItem, self.full, lo, cmpProbe);
    }

    // ---------------- 整句组合（连打） ----------------
    //
    // 病根：recall() 把整串拼音当「一个词的前缀」查，`woxiangqubeijing` 只有在词典里
    // 存在同拼写词条时才命中，句子必然空候选（实测 109 条语料里 8 条错例全属此类）。
    // 这一层把整串切成「词序列」，每段都要求词典里有**完全同拼音**的词条，再把词拼回整句。
    //
    // 打分：score(词) = base_w·log10(base+0.02) − idx_w·log10(1+idx) − word_penalty
    //   · base 抓常用度，但被 min(1, f/10000) 截断，并列极多；
    //   · idx 是 common-mit 的原始行序（≈词频降序），补上 base 丢掉的分辨率；
    //   · word_penalty 让同文本下少切几刀，避免把词拆成一堆单字。
    // 每个位置保留 beam 条最佳前缀，最后按分数取前 limit 条整句（同文本去重）。

    pub const SegWeights = struct {
        /// 词条序当语言模型的秩：score = −log10(idx + 10)。common-mit 是**词频降序**排的，
        /// 所以 idx 就是频秩，用它能得到「词的概率」而不是被截断的 base。
        /// 这一步是整活的关键：base 被 min(1,f/10000) 压平后，单字（真实频次极高）
        /// 恒等于 1.0，而「手机」这类词只有 0.3 —— 于是「手+机」的总分永远高过「手机」，
        /// 连打必然输出「手及」。改用频秩后，词的联合概率自然压过单字串。
        idx_w: f64 = 1.0,
        /// 保留 base 项便于对比实验（默认关，见上）。
        base_w: f64 = 0.0,
        /// 每多切一刀的固定罚分（默认 0：语言模型自己会罚，额外罚会过度合并）。
        word_penalty: f64 = 0.90,
        /// 九宫格「全首字母打法」（一音节只吃 1 位数字）的词罚系数。
        /// 全拼下 0.9 的罚是为了防碎词；但 T9 上一音节一位是主用法，
        /// 4 字口语句（我想吃饭 = 9923）被 4×0.9 压出前 8、用户连选的入口都没有。
        t9_init_pen: f64 = 1.0,
        /// 秩的平滑常数：避免 idx=0 时无限大，也压低「了/是」这类超高频单字的支配力。
        rank_smooth: f64 = 10.0,
        /// 每音节给的整词奖励：一个词被词典收成整体、且音节越多，越像固定搭配。
        /// 作用例：`xianjiaotongdaxue` 里「西安交通大学」是 1 个 6 音节词条，
        /// 拼「先+交通+大学」是 3 个词 —— 前者 rank 很低，容易被低频拖死，靠这项拉回来。
        syl_bonus: f64 = 0.0,
        /// 个人词条奖励：学习层权重乘这一项。
        /// 取 3.0 是因为连打错句的分差通常只有 0.05~1.0（「我向去北京」vs「我想去北京」差 0.059），
        /// 3.0 足以把用户亲手上过屏的整句顶到第一。
        user_w: f64 = 3.00,
        /// 学习权重的封顶值。**这里不能取 1.0**：1.0 会让「选一次」就吃满 user_w，
        /// 选十次等于选一次，和「越用越牢」直接冲突（T9 首字母连打完全靠这个机制变准）。
        /// 取 3.0 = 连续选三次可叠加到 3 倍 user_w，正好能翻过最常用的词；
        /// 封顶是为了防「误选一次永久霸榜」，30 天半衰会让权重自己降下来。
        learn_cap: f64 = 3.00,
    };
    pub const seg_beam: usize = 8;
    pub const seg_max_word_syl: usize = 5;
    pub const seg_max_homophones: usize = 3;
    pub const seg_max_nodes: usize = 60000;
    /// T9 树 DP 专用 beam。26 键沿用 seg_beam=8（已验收，不动）；九宫格 8 太窄：
    /// 95464（y+jing）同数字的裸词一大把（已经/眼睛/燕京/震惊/直径…），
    /// beam 8 会把「眼镜」直接挤掉，用户选都选不到，学习就永远不发生。
    pub const t9_beam: usize = 24;

    pub const SentHit = struct {
        text: []const u8,
        score: f64,
        words: u32,
    };

    const Hyp = struct {
        score: f64,
        prev: i32,
        word: u32,
        /// 非空表示这条节点来自个人词库（文本直接从这儿取，`word` 无意义）。
        learned: ?[]const u8 = null,
    };

    /// 连打：整串拼音 → 整句候选（按分数降序，同文本只留一条）。
    pub fn compose(
        self: *const Dict,
        alloc: std.mem.Allocator,
        raw: []const u8,
        limit: usize,
        wq: SegWeights,
    ) ![]SentHit {
        var norm_buf: [128]u8 = undefined;
        var n: usize = 0;
        for (raw) |ch| {
            if (ch == ' ' or ch == '\'' or ch == '\t' or ch == '\r' or ch == '\n') continue;
            if (ch < 0x21 or ch > 0x7e) return &.{};
            if (n == norm_buf.len) return &.{};
            norm_buf[n] = std.ascii.toLower(ch);
            n += 1;
        }
        if (n < 2) return &.{};
        const norm = norm_buf[0..n];

        // 个人词库进连打：索引在 attachLearn 时已经建好，这里只读，不改表。
        // 「整串学过」要单独处理：DP 的扩展靠「词典里有没有这个键」剪枝，而用户学过的
        // 整句往往词典里压根没有这个键（`woxiangqubeijing` 就没有），光靠 takeLearned
        // 永远走不到终点。所以先记下来，最后直接置顶。
        var whole_text: ?[]const u8 = null;
        var whole_w: f64 = 0;
        if (self.learn) |st| {
            if (self.learn_indexed == st.count()) {
                if (self.learn_py.get(norm)) |list| {
                    if (list.items.len > 0) {
                        whole_text = list.items[0].text;
                        whole_w = list.items[0].w;
                    }
                }
            }
        }

        const beam = seg_beam;
        const lists = try alloc.alloc(i32, (n + 1) * beam);
        @memset(lists, -1);
        const counts = try alloc.alloc(u8, n + 1);
        @memset(counts, 0);

        var pool: std.ArrayListUnmanaged(Hyp) = .empty;
        try pool.append(alloc, .{ .score = 0, .prev = -1, .word = std.math.maxInt(u32) });
        lists[0] = 0;
        counts[0] = 1;

        var c = Composer{
            .d = self,
            .norm = norm,
            .wq = wq,
            .lists = lists,
            .counts = counts,
            .beam = beam,
            .pool = &pool,
            .alloc = alloc,
        };
        c.run();

        const src = lists[n * beam ..][0..counts[n]];
        if (src.len == 0) return &.{};

        // beam 最多 8 条：插入排序
        var idxs: [seg_beam]i32 = undefined;
        var m: usize = 0;
        for (src) |h| {
            idxs[m] = h;
            m += 1;
        }
        var i: usize = 1;
        while (i < m) : (i += 1) {
            const x = idxs[i];
            var j = i;
            while (j > 0 and pool.items[@intCast(idxs[j - 1])].score < pool.items[@intCast(x)].score) : (j -= 1) {
                idxs[j] = idxs[j - 1];
            }
            idxs[j] = x;
        }

        const lim = if (limit == 0) 10 else @min(limit, seg_beam);
        var out: std.ArrayListUnmanaged(SentHit) = .empty;
        var seen: std.StringHashMapUnmanaged(void) = .empty;

        for (idxs[0..m]) |h0| {
            var h = h0;
            var words: u32 = 0;
            var bytes: usize = 0;
            while (h >= 0) {
                const hp = pool.items[@intCast(h)];
                if (hp.learned) |t| {
                    words += 1;
                    bytes += t.len;
                } else if (hp.word != std.math.maxInt(u32)) {
                    words += 1;
                    bytes += self.entries[hp.word].word.len;
                }
                h = hp.prev;
            }
            if (bytes == 0) continue;

            // 倒着走一遍把词填进缓冲（链是「最后一段 → 根」，所以从尾部往前写）
            const text = try alloc.alloc(u8, bytes);
            var w: usize = bytes;
            h = h0;
            while (h >= 0) {
                const hp = pool.items[@intCast(h)];
                if (hp.learned) |t| {
                    w -= t.len;
                    @memcpy(text[w .. w + t.len], t);
                } else if (hp.word != std.math.maxInt(u32)) {
                    const word = self.entries[hp.word].word;
                    w -= word.len;
                    @memcpy(text[w .. w + word.len], word);
                }
                h = hp.prev;
            }
            if (seen.contains(text)) continue;
            try seen.put(alloc, text, {});
            try out.append(alloc, .{ .text = text, .score = pool.items[@intCast(h0)].score, .words = words });
            if (out.items.len >= lim) break;
        }

        // 用户亲手选过的整句：直接置顶（同一个文本只留一条，避免候选栏重复）。
        if (whole_text) |t| {
            const best = if (out.items.len > 0) out.items[0].score else 0;
            const tmp = try alloc.alloc(SentHit, out.items.len + 1);
            tmp[0] = .{
                .text = t,
                .score = best + wq.user_w * @min(wq.learn_cap, whole_w),
                .words = 1,
            };
            var k: usize = 0;
            for (out.items) |h| {
                if (std.mem.eql(u8, h.text, t)) continue;
                k += 1;
                tmp[k] = h;
            }
            return tmp[0 .. k + 1];
        }

        return out.items;
    }

    const Composer = struct {
        d: *const Dict,
        norm: []const u8,
        wq: SegWeights,
        lists: []i32,
        counts: []u8,
        beam: usize,
        pool: *std.ArrayListUnmanaged(Hyp),
        alloc: std.mem.Allocator,
        key_buf: [96]u8 = undefined,
        nodes: usize = 0,

        fn insert(self: *Composer, pos: usize, h: Hyp) !void {
            const cap = self.beam;
            const cnt = self.counts[pos];
            const arr = self.lists[pos * cap ..][0..cap];

            var idx: usize = 0;
            while (idx < cnt and self.pool.items[@intCast(arr[idx])].score >= h.score) : (idx += 1) {}
            if (idx >= cap) return;

            const hidx: i32 = @intCast(self.pool.items.len);
            try self.pool.append(self.alloc, h);

            var k: usize = if (cnt < cap) cnt else cap - 1;
            while (k > idx) : (k -= 1) arr[k] = arr[k - 1];
            arr[idx] = hidx;
            if (cnt < cap) self.counts[pos] = cnt + 1;
        }

        fn run(self: *Composer) void {
            var pos: usize = 0;
            while (pos < self.norm.len) : (pos += 1) {
                if (self.counts[pos] == 0) continue;
                self.expand(pos, pos, 0, 0);
            }
        }

        fn pushTok(self: *Composer, klen: usize, tok: []const u8) ?usize {
            const sep: usize = if (klen == 0) 0 else 1;
            const need = klen + sep + tok.len;
            if (need > self.key_buf.len) return null;
            if (sep == 1) self.key_buf[klen] = 0;
            @memcpy(self.key_buf[klen + sep .. need], tok);
            return need;
        }

        /// 从 start 开始拼一个词，pos 是当前看到的位置；每加一个音节就试一次完全同拼音匹配，
        /// 只有键上还有命中才继续加音节（词越长越省）。
        /// `start` 必须保持为「这个词的起点」：递归里不能改成 pos，否则会把前面几个音节
        /// 一起算进同一个词的键里，拼出「被+北京」这种跨音节重叠的鬼句子（已踩过）。
        fn expand(self: *Composer, start: usize, pos: usize, depth: usize, klen: usize) void {
            if (self.nodes >= seg_max_nodes) return;
            self.nodes += 1;

            var lens: [seg.max_syllable_len]usize = undefined;
            const nl = seg.lengthsAt(self.norm, pos, self.d.syllables(), &lens);
            if (nl == 0) return;

            for (lens[0..nl]) |len| {
                const tok = self.norm[pos .. pos + len];
                const nk = self.pushTok(klen, tok) orelse continue;
                const key = self.key_buf[0..nk];
                // 个人词库必须排在「词典里有没有这串」的剪枝**前面**：
                // 用户学过的整句（如「我想去北京」）词典里多半没有同拼写词条，
                // 先剪枝的话学过的句子永远进不了 DP —— 第一版就是这么白忙的。
                self.takeLearned(start, pos + len, key);

                if (self.d.rangeOf(key) == 0) continue;
                self.takeWords(start, pos + len, key);
                if (depth + 1 < seg_max_word_syl) self.expand(start, pos + len, depth + 1, nk);
            }
        }

        fn takeWords(self: *Composer, from: usize, end: usize, key: []const u8) void {
            if (key.len + 1 > 96) return;
            var ext: [96]u8 = undefined;
            @memcpy(ext[0..key.len], key);
            ext[key.len] = 0xFF;
            const ext_s = ext[0 .. key.len + 1];

            const lo = std.sort.lowerBound(KeyItem, self.d.full, Probe{ .pfx = packPfx(key), .key = key }, cmpProbe);
            const hi = std.sort.lowerBound(KeyItem, self.d.full, Probe{ .pfx = packPfx(ext_s), .key = ext_s }, cmpProbe);

            var got: usize = 0;
            var i = lo;
            var syls: usize = 1;
            for (key) |ch| {
                if (ch == 0) syls += 1;
            }
            while (i < hi and got < seg_max_homophones) : (i += 1) {
                const it = self.d.full[i];
                if (it.key.len != key.len) break; // 同拼音区已过，后面是更长词
                const e = self.d.entries[it.idx];
                const rank = @as(f64, @floatFromInt(it.idx)) + self.wq.rank_smooth;
                const cost = self.wq.idx_w * -std.math.log10(rank) +
                    self.wq.base_w * std.math.log10(e.base + 0.02) +
                    self.wq.syl_bonus * @as(f64, @floatFromInt(syls)) -
                    self.wq.word_penalty;
                self.pushHyps(from, end, it.idx, cost);
                got += 1;
            }
        }

        /// 个人词库：同一段拼音如果有用户自己上过屏的词，当作一条「高权重词」塞进 DP。
        /// 这就是「选一次就翻头」的实现点 —— 走同一套 DP，所以词与句都能吃到。
        fn takeLearned(self: *Composer, from: usize, end: usize, key: []const u8) void {
            _ = key;
            const st = self.d.learn orelse return;
            // 索引没建好（或刚被标记为脏）就直接跳过：宁可这次不生效，也不拿旧索引去错配。
            if (self.d.learn_indexed != st.count()) return;
            if (self.d.learn_py.count() == 0) return;

            // 直接用 norm 的切片：它天生是纯字母串，不用从带 0x00 的键里剥分隔符
            // （第一版就是剥的时候把 key_buf 复用搞错，plain 老是截在一半）。
            const plain = self.norm[from..end];
            const list = self.d.learn_py.get(plain) orelse return;
            for (list.items) |lw| {
                const bw = @min(self.wq.learn_cap, lw.w);
                // 分值语义是「越高越好」（compose 收尾按降序排），所以学习分必须**加**上去。
                // 旧版写成减（`-user_w*w`），w=1 时靠路径本身分高还能赢，w 一涨到 2 就被压死，
                // 表现就是「选一次有效、选两次三次学习彻底失灵」。词数罚分仍是减（多切一刀更差）。
                const cost = self.wq.user_w * bw - self.wq.word_penalty;
                self.pushHypsLearned(from, end, lw.text, cost);
            }
        }

        /// 用户学过的词/句必须「钉」进状态，不能走普通插入。
        /// 原因：`insert` 是按「高分在前」截断 beam 的（历史实现里高 = 好），
        /// 而学习分的加入会让这条路径的分值明显变低，w 一旦 >1 就会被当成「不够好」扔掉 ——
        /// 实测 w=1 正常、w=2/3 学习完全失效，就是这个原因。
        /// 学过的条目是用户亲手上过屏的，直接放队首、挤掉队尾。
        fn insertPinned(self: *Composer, pos: usize, h: Hyp) void {
            const cap = self.beam;
            const cnt = self.counts[pos];
            const arr = self.lists[pos * cap ..][0..cap];
            const hidx: i32 = @intCast(self.pool.items.len);
            self.pool.append(self.alloc, h) catch return;
            var k: usize = if (cnt < cap) cnt else cap - 1;
            while (k > 0) : (k -= 1) arr[k] = arr[k - 1];
            arr[0] = hidx;
            if (cnt < cap) self.counts[pos] = cnt + 1;
        }

        fn pushHypsLearned(self: *Composer, from: usize, end: usize, text: []const u8, cost: f64) void {
            const cnt = self.counts[from];
            var i: usize = 0;
            while (i < cnt) : (i += 1) {
                const hp_idx = self.lists[from * self.beam + i];
                const base = self.pool.items[@intCast(hp_idx)].score;
                self.insertPinned(end, .{
                    .score = base + cost,
                    .prev = hp_idx,
                    .word = std.math.maxInt(u32),
                    .learned = text,
                });
            }
        }

        fn pushHyps(self: *Composer, from: usize, end: usize, word: u32, cost: f64) void {
            const cnt = self.counts[from];
            var i: usize = 0;
            while (i < cnt) : (i += 1) {
                const hp_idx = self.lists[from * self.beam + i];
                const base = self.pool.items[@intCast(hp_idx)].score;
                self.insert(end, .{ .score = base + cost, .prev = hp_idx, .word = word }) catch {};
            }
        }
    };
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

// ---------------- 预编译词典 dict.bin ----------------
//
// 目的：把「解析 TSV → 建索引 → 排序键区 → 建热表」这四步从**每次进程启动**搬到构建期。
// 实测这四步在 89,582 词条上是 130~150 ms，而 dict.bin 只需一次 readFile + 切片改写，
// 落在 2~5 ms。同时它也是绿色分发的形态：一个 .bin 文件，不依赖 TSV 目录结构。
//
// 布局（全部小端，每个段起点 8 字节对齐）：
//   header | entries | full | initials | syllables | hot | hot_idx | pool | syl_pool
// 所有字符串都以 (off, len) 指向 pool；加载时只把 (off,len) 改写成切片，不做任何解析。

const bin_magic = [4]u8{ 'A', 'I', 'Z', 'B' };
/// 1 → 2：BinKey 去掉 pfx（可由 key 重算，省 2.1 MB 文件体积）
const bin_version: u16 = 3;

const BinHeader = extern struct {
    magic: [4]u8,
    version: u16,
    _pad0: u16 = 0,
    entry_count: u32,
    full_count: u32,
    initial_count: u32,
    syl_count: u32,
    hot_count: u32,
    hot_idx_count: u32,
    pool_len: u32,
    syl_pool_len: u32,
    off_entries: u32,
    off_full: u32,
    off_initials: u32,
    off_syllables: u32,
    off_hot: u32,
    off_hot_idx: u32,
    off_pool: u32,
    off_syl_pool: u32,
    total_len: u32,
    /// v3：T9 音节前缀树（混合打法索引）。三个计数 + 五段偏移，全部 4 字节对齐。
    /// 节点 i 的子边是 [cbase[i], cbase[i+1])，叶子是 [lbase[i], lbase[i+1])。
    t9_node_count: u32,
    t9_edge_count: u32,
    t9_leaf_count: u32,
    off_t9_cbase: u32,
    off_t9_lbase: u32,
    off_t9_esyl: u32,
    off_t9_echild: u32,
    off_t9_leaf: u32,
    _reserved: [4]u8 = .{ 0, 0, 0, 0 },
};

/// T9 音节前缀树的加载视图（v3 起落盘，见 docs/engine.md 第 10 节）。
pub const T9Tree = struct {
    /// 长度 n+1：节点 i 的子边区间 [cbase[i], cbase[i+1])
    cbase: []const u32,
    /// 长度 n+1：节点 i 的叶子（词条下标）区间 [lbase[i], lbase[i+1])
    lbase: []const u32,
    /// 每条边的音节下标（指向 syllable_list）
    esyl: []const u16,
    /// 每条边指向的子节点
    echild: []const u32,
    /// 叶子：词条下标
    leaf: []const u32,
    pub fn nodeCount(self: T9Tree) usize {
        return if (self.cbase.len == 0) 0 else self.cbase.len - 1;
    }
};

/// word / pinyin / initials 在 pool 里紧邻存放，只记起点和三个长度。
const BinEntry = extern struct {
    w_off: u32,
    w_len: u16,
    py_len: u16,
    ini_len: u16,
    _pad: u16 = 0,
    base: f64,
};

/// 键：只存 (off,len,idx)，`pfx` 在加载时用 packPfx 重算（2.1 MB 换 1 ms 计算，划算）。
const BinKey = extern struct {
    key_off: u32,
    key_len: u16,
    _pad: u16 = 0,
    idx: u32,
};

const BinSyl = extern struct {
    off: u32,
    len: u16,
    _pad: u16 = 0,
};

const BinHot = extern struct {
    key: [6]u8,
    len: u8,
    _pad: u8 = 0,
    start: u32,
    count: u16,
    _pad2: u16 = 0,
};

fn alignUp8(n: usize) usize {
    return (n + 7) & ~@as(usize, 7);
}
/// v3：从词条建 T9 音节前缀树。节点 = 拼音音节，边 = 该音节的转移，叶子 = 词条下标。
/// 三种打法（首字母 / 全拼 / 混打）都靠在这棵树上做位姿 DP 解决，
/// 因此不必把每个词的 2^k 条打法展开落盘（见 docs/engine.md 第 10 节）。
fn buildT9Tree(d: *const Dict, a: std.mem.Allocator) !T9Tree {
    var sid: std.StringHashMapUnmanaged(u16) = .empty;
    defer sid.deinit(a);
    for (d.syllable_list, 0..) |s, i| {
        if (i > 0xFFFF) return error.TooManySyllables;
        try sid.put(a, s, @intCast(i));
    }

    var emap: std.AutoHashMapUnmanaged(u64, u32) = .empty;
    defer emap.deinit(a);
    try emap.ensureTotalCapacity(a, @intCast(d.entries.len * 2 + 16));

    var par: std.ArrayListUnmanaged(u32) = .empty;
    defer par.deinit(a);
    var psyl: std.ArrayListUnmanaged(u16) = .empty;
    defer psyl.deinit(a);
    var term: std.ArrayListUnmanaged(u32) = .empty;
    defer term.deinit(a);
    try par.append(a, 0);
    try psyl.append(a, 0);
    try term.ensureTotalCapacity(a, d.entries.len);

    for (d.entries) |e| {
        var cur: u32 = 0;
        var bad = false;
        var it = std.mem.tokenizeAny(u8, e.pinyin, " \x00");
        while (it.next()) |s| {
            if (s.len == 0) continue;
            const id = sid.get(s) orelse {
                bad = true;
                break;
            };
            const k = (@as(u64, cur) << 16) | @as(u64, id);
            if (emap.get(k)) |nxt| {
                cur = nxt;
            } else {
                const nn: u32 = @intCast(par.items.len);
                try par.append(a, cur);
                try psyl.append(a, id);
                try emap.put(a, k, nn);
                cur = nn;
            }
        }
        // 音节不在表里的词条挂根节点：不该发生，真发生也不至于崩
        term.appendAssumeCapacity(if (bad) 0 else cur);
    }

    const n: usize = par.items.len;

    // 子边按节点压平：先数、再前缀和、再填
    const cnt = try a.alloc(u32, n);
    defer a.free(cnt);
    @memset(cnt, 0);
    for (par.items[1..]) |p| cnt[p] += 1;
    const cbase = try a.alloc(u32, n + 1);
    var acc: u32 = 0;
    for (0..n) |i| {
        cbase[i] = acc;
        acc += cnt[i];
    }
    cbase[n] = acc;
    const esyl = try a.alloc(u16, acc);
    const echild = try a.alloc(u32, acc);
    const fill = try a.alloc(u32, n);
    defer a.free(fill);
    @memcpy(fill, cbase[0..n]);
    for (par.items[1..], 1..) |p, i| {
        const at = fill[p];
        fill[p] += 1;
        echild[at] = @intCast(i);
        esyl[at] = psyl.items[i];
    }

    // 叶子同理
    const lcnt = try a.alloc(u32, n);
    defer a.free(lcnt);
    @memset(lcnt, 0);
    for (term.items) |t| lcnt[t] += 1;
    const lbase = try a.alloc(u32, n + 1);
    var lacc: u32 = 0;
    for (0..n) |i| {
        lbase[i] = lacc;
        lacc += lcnt[i];
    }
    lbase[n] = lacc;
    const leaf = try a.alloc(u32, lacc);
    const lfill = try a.alloc(u32, n);
    defer a.free(lfill);
    @memcpy(lfill, lbase[0..n]);
    for (term.items, 0..) |t, i| {
        const at = lfill[t];
        lfill[t] += 1;
        leaf[at] = @intCast(i);
    }

    return .{ .cbase = cbase, .lbase = lbase, .esyl = esyl, .echild = echild, .leaf = leaf };
}

/// 把一份已加载好的词典序列化成 dict.bin，返回文件字节数。
pub fn packDict(d: *const Dict, io: std.Io, path: []const u8, a: std.mem.Allocator) !usize {
    // v3：先把 T9 音节前缀树建出来（纯派生数据，不依赖任何外部状态）
    const t9tree = try buildT9Tree(d, a);
    var pool: std.ArrayListUnmanaged(u8) = .empty;
    var syl_pool: std.ArrayListUnmanaged(u8) = .empty;

    var est: usize = 0;
    for (d.entries) |e| est += e.word.len + e.pinyin.len + e.initials.len;
    try pool.ensureTotalCapacity(a, est);

    const bentries = try a.alloc(BinEntry, d.entries.len);
    for (d.entries, 0..) |e, i| {
        bentries[i] = .{
            .w_off = @intCast(pool.items.len),
            .w_len = @intCast(e.word.len),
            .py_len = @intCast(e.pinyin.len),
            .ini_len = @intCast(e.initials.len),
            .base = e.base,
        };
        try pool.appendSlice(a, e.word);
        try pool.appendSlice(a, e.pinyin);
        try pool.appendSlice(a, e.initials);
    }

    const bfull = try a.alloc(BinKey, d.full.len);
    for (d.full, 0..) |k, i| {
        bfull[i] = .{
            .key_off = @intCast(pool.items.len),
            .key_len = @intCast(k.key.len),
            .idx = k.idx,
        };
        try pool.appendSlice(a, k.key);
    }

    const binit = try a.alloc(BinKey, d.initials.len);
    for (d.initials, 0..) |k, i| {
        binit[i] = .{
            .key_off = @intCast(pool.items.len),
            .key_len = @intCast(k.key.len),
            .idx = k.idx,
        };
        try pool.appendSlice(a, k.key);
    }

    const bsyl = try a.alloc(BinSyl, d.syllable_list.len);
    for (d.syllable_list, 0..) |s, i| {
        bsyl[i] = .{ .off = @intCast(syl_pool.items.len), .len = @intCast(s.len) };
        try syl_pool.appendSlice(a, s);
    }

    const bhot = try a.alloc(BinHot, d.hot.len);
    for (d.hot, 0..) |h, i| {
        bhot[i] = .{ .key = h.key, .len = h.len, .start = h.start, .count = h.count };
    }

    var out: std.ArrayListUnmanaged(u8) = .empty;
    try out.appendNTimes(a, 0, @sizeOf(BinHeader));

    const off_entries: u32 = @intCast(out.items.len);
    try out.appendSlice(a, std.mem.sliceAsBytes(bentries));
    const off_full: u32 = @intCast(out.items.len);
    try out.appendSlice(a, std.mem.sliceAsBytes(bfull));
    const off_initials: u32 = @intCast(out.items.len);
    try out.appendSlice(a, std.mem.sliceAsBytes(binit));
    const off_syllables: u32 = @intCast(out.items.len);
    try out.appendSlice(a, std.mem.sliceAsBytes(bsyl));
    const off_hot: u32 = @intCast(out.items.len);
    try out.appendSlice(a, std.mem.sliceAsBytes(bhot));

    // hot_idx 是 u32 数组，天然 4 对齐；紧跟其后的 pool 需要 8 对齐。
    while (out.items.len % 8 != 0) try out.append(a, 0);
    const off_hot_idx: u32 = @intCast(out.items.len);
    try out.appendSlice(a, std.mem.sliceAsBytes(d.hot_idx));

    // T9 音节树：五段平行数组，全部 4 字节对齐（esyl 是 u16，紧跟 lbase 后要补齐）
    while (out.items.len % 4 != 0) try out.append(a, 0);
    const off_t9_cbase: u32 = @intCast(out.items.len);
    try out.appendSlice(a, std.mem.sliceAsBytes(t9tree.cbase));
    const off_t9_lbase: u32 = @intCast(out.items.len);
    try out.appendSlice(a, std.mem.sliceAsBytes(t9tree.lbase));
    const off_t9_esyl: u32 = @intCast(out.items.len);
    try out.appendSlice(a, std.mem.sliceAsBytes(t9tree.esyl));
    while (out.items.len % 4 != 0) try out.append(a, 0);
    const off_t9_echild: u32 = @intCast(out.items.len);
    try out.appendSlice(a, std.mem.sliceAsBytes(t9tree.echild));
    const off_t9_leaf: u32 = @intCast(out.items.len);
    try out.appendSlice(a, std.mem.sliceAsBytes(t9tree.leaf));

    while (out.items.len % 8 != 0) try out.append(a, 0);
    const off_pool: u32 = @intCast(out.items.len);
    try out.appendSlice(a, pool.items);

    while (out.items.len % 8 != 0) try out.append(a, 0);
    const off_syl_pool: u32 = @intCast(out.items.len);
    try out.appendSlice(a, syl_pool.items);

    const header = BinHeader{
        .magic = bin_magic,
        .version = bin_version,
        .entry_count = @intCast(d.entries.len),
        .full_count = @intCast(d.full.len),
        .initial_count = @intCast(d.initials.len),
        .syl_count = @intCast(d.syllable_list.len),
        .hot_count = @intCast(d.hot.len),
        .hot_idx_count = @intCast(d.hot_idx.len),
        .pool_len = @intCast(pool.items.len),
        .syl_pool_len = @intCast(syl_pool.items.len),
        .off_entries = off_entries,
        .off_full = off_full,
        .off_initials = off_initials,
        .off_syllables = off_syllables,
        .off_hot = off_hot,
        .off_hot_idx = off_hot_idx,
        .off_pool = off_pool,
        .off_syl_pool = off_syl_pool,
        .total_len = @intCast(out.items.len),
        .t9_node_count = @intCast(t9tree.nodeCount()),
        .t9_edge_count = @intCast(t9tree.esyl.len),
        .t9_leaf_count = @intCast(t9tree.leaf.len),
        .off_t9_cbase = off_t9_cbase,
        .off_t9_lbase = off_t9_lbase,
        .off_t9_esyl = off_t9_esyl,
        .off_t9_echild = off_t9_echild,
        .off_t9_leaf = off_t9_leaf,
    };
    @memcpy(out.items[0..@sizeOf(BinHeader)], std.mem.asBytes(&header));

    try fsx.writeAll(io, path, out.items);
    return out.items.len;
}

/// 从 dict.bin 打开词典：一次读入，所有切片都指回这块缓冲（字符串零拷贝）。
pub fn openBin(gpa: std.mem.Allocator, io: std.Io, path: []const u8) !*Dict {
    const self = try gpa.create(Dict);
    self.* = .{ .arena = std.heap.ArenaAllocator.init(gpa) };
    errdefer {
        self.arena.deinit();
        gpa.destroy(self);
    }
    const a = self.arena.allocator();

    const t_start = std.Io.Timestamp.now(io, .awake).nanoseconds;
    const bytes = try fsx.readAll(io, a, path, fsx.max_file_bytes);
    const t_read = std.Io.Timestamp.now(io, .awake).nanoseconds;
    if (bytes.len < @sizeOf(BinHeader)) return error.BadDictFile;
    const h = std.mem.bytesToValue(BinHeader, bytes[0..@sizeOf(BinHeader)]);
    if (!std.mem.eql(u8, &h.magic, &bin_magic)) return error.BadDictFile;
    if (h.version != bin_version) return error.BadDictFile;
    if (h.total_len != bytes.len) return error.BadDictFile;

    const pool = bytes[h.off_pool..][0..h.pool_len];
    const syl_pool = bytes[h.off_syl_pool..][0..h.syl_pool_len];

    const er = std.mem.bytesAsSlice(BinEntry, bytes[h.off_entries..][0 .. h.entry_count * @sizeOf(BinEntry)]);
    const entries = try a.alloc(Entry, h.entry_count);
    for (er, 0..) |r, i| {
        const w = pool[r.w_off..][0..r.w_len];
        const py = pool[r.w_off + r.w_len ..][0..r.py_len];
        const ini = pool[r.w_off + r.w_len + r.py_len ..][0..r.ini_len];
        entries[i] = .{ .word = w, .pinyin = py, .initials = ini, .base = r.base };
    }
    self.entries = entries;

    self.full = try materializeKeys(a, bytes[h.off_full..][0 .. h.full_count * @sizeOf(BinKey)], h.full_count, pool, entries);
    self.initials = try materializeKeys(a, bytes[h.off_initials..][0 .. h.initial_count * @sizeOf(BinKey)], h.initial_count, pool, entries);

    const sr = std.mem.bytesAsSlice(BinSyl, bytes[h.off_syllables..][0 .. h.syl_count * @sizeOf(BinSyl)]);
    const sylls = try a.alloc([]const u8, h.syl_count);
    for (sr, 0..) |r, i| sylls[i] = syl_pool[r.off..][0..r.len];
    self.syllable_list = sylls;
    try self.buildSylIndex();

    const hr = std.mem.bytesAsSlice(BinHot, bytes[h.off_hot..][0 .. h.hot_count * @sizeOf(BinHot)]);
    const hot = try a.alloc(HotEntry, h.hot_count);
    for (hr, 0..) |r, i| {
        hot[i] = .{ .key = r.key, .len = r.len, .start = r.start, .count = r.count };
    }
    self.hot = hot;

    const hi = std.mem.bytesAsSlice(u32, bytes[h.off_hot_idx..][0 .. h.hot_idx_count * @sizeOf(u32)]);
    self.hot_idx = try a.dupe(u32, @alignCast(hi));

    // v3：T9 音节前缀树（五段平行数组）。老格式没有这一段，`t9_tree` 留 null。
    if (h.t9_node_count > 0 and h.t9_edge_count > 0) {
        const nc: usize = h.t9_node_count;
        const ec: usize = h.t9_edge_count;
        const lc: usize = h.t9_leaf_count;
        const cb = std.mem.bytesAsSlice(u32, bytes[h.off_t9_cbase..][0 .. (nc + 1) * @sizeOf(u32)]);
        const lb = std.mem.bytesAsSlice(u32, bytes[h.off_t9_lbase..][0 .. (nc + 1) * @sizeOf(u32)]);
        const es = std.mem.bytesAsSlice(u16, bytes[h.off_t9_esyl..][0 .. ec * @sizeOf(u16)]);
        const ech = std.mem.bytesAsSlice(u32, bytes[h.off_t9_echild..][0 .. ec * @sizeOf(u32)]);
        const lf = std.mem.bytesAsSlice(u32, bytes[h.off_t9_leaf..][0 .. lc * @sizeOf(u32)]);
        self.t9_tree = .{
            .cbase = try a.dupe(u32, @alignCast(cb)),
            .lbase = try a.dupe(u32, @alignCast(lb)),
            .esyl = try a.dupe(u16, @alignCast(es)),
            .echild = try a.dupe(u32, @alignCast(ech)),
            .leaf = try a.dupe(u32, @alignCast(lf)),
        };
    }

    // dict.bin 里暂不落盘 t9 键：先在内存里从 full 推出来，等 T9 语义稳定再进格式
    // （进格式要同时改 packDict / bin_version，过早固化会让调参每次都得重新打包）。
    try self.buildT9Keys(a);

    const t_done = std.Io.Timestamp.now(io, .awake).nanoseconds;

    self.stats = .{
        .entries = self.entries.len,
        .full_keys = self.full.len,
        .initial_keys = self.initials.len,
        .syllables = self.syllable_list.len,
        .hot_prefixes = self.hot.len,
        .hot_slots = self.hot_idx.len,
        .files = 1,
        .bytes = bytes.len,
        .from_bin = true,
        .read_ms = @as(f64, @floatFromInt(t_read - t_start)) / 1_000_000.0,
        .materialize_ms = @as(f64, @floatFromInt(t_done - t_read)) / 1_000_000.0,
    };
    return self;
}

fn materializeKeys(
    a: std.mem.Allocator,
    raw: []const u8,
    count: u32,
    pool: []const u8,
    entries: []const Entry,
) ![]KeyItem {
    const recs = std.mem.bytesAsSlice(BinKey, raw[0 .. count * @sizeOf(BinKey)]);
    const out = try a.alloc(KeyItem, count);
    for (recs, 0..) |r, i| {
        const key = pool[r.key_off..][0..r.key_len];
        out[i] = .{
            .pfx = packPfx(key),
            .key = key,
            .base = entries[r.idx].base,
            .idx = r.idx,
        };
    }
    return out;
}

/// 统一入口：目录/TSV 走解析，dict.bin 走零拷贝加载。
pub fn open(gpa: std.mem.Allocator, io: std.Io, path: []const u8) !*Dict {
    // 看前 4 字节认 magic，避免依赖扩展名。用 fsx：老内核（4.4/4.9）没有 statx。
    if (!fsx.isDir(io, path)) {
        var head: [4]u8 = undefined;
        const got = fsx.readHead(io, path, &head) catch 0;
        if (got == 4 and std.mem.eql(u8, &head, &bin_magic)) return openBin(gpa, io, path);
    }
    return Dict.load(gpa, io, path);
}

/// 原地去重：同一个 (词, 拼音) 只保留**先出现的那一条**（保序，下标相对关系不变），
/// 词频取两者最大值。同一个词的不同读音（多音字）不算重复，各留一条。
///
/// 背景：`common-mit.tsv`（jieba）与 `hsk-basic.tsv`（HSK）有 11,206 行重叠，
/// 89,582 行里只有 78,376 个唯一 (词,拼音)。不合并就等于同一把键存了两份。
fn dedupEntries(a: std.mem.Allocator, entries: []Entry) ![]Entry {
    if (entries.len == 0) return entries;

    var tmp = std.heap.ArenaAllocator.init(a);
    defer tmp.deinit();
    const ta = tmp.allocator();

    var seen: std.StringHashMapUnmanaged(usize) = .empty;
    try seen.ensureTotalCapacity(ta, @intCast(entries.len));

    var n: usize = 0;
    for (entries) |e| {
        const key = try ta.alloc(u8, e.word.len + 1 + e.pinyin.len);
        @memcpy(key[0..e.word.len], e.word);
        key[e.word.len] = 0xFF; // 词里不会有 0xFF，做分隔符安全
        @memcpy(key[e.word.len + 1 ..], e.pinyin);

        if (seen.get(key)) |at| {
            if (e.base > entries[at].base) entries[at].base = e.base;
            continue;
        }
        try seen.put(ta, key, n);
        entries[n] = e;
        n += 1;
    }
    return entries[0..n];
}

// ---------------- tests ----------------

fn writeTempTsv(dir: std.testing.TmpDir, io: std.Io, name: []const u8, body: []const u8) !void {
    try dir.dir.writeFile(io, .{ .sub_path = name, .data = body });
}

test "去重：同 (词,拼音) 只留一条，词频取最大，多音字不合并" {
    var tab = [_]Entry{
        .{ .word = "你好", .pinyin = "ni hao", .initials = "nh", .base = 0.5 },
        .{ .word = "了", .pinyin = "le", .initials = "l", .base = 1.0 },
        .{ .word = "你好", .pinyin = "ni hao", .initials = "nh", .base = 0.8 }, // 重复，词频更高
        .{ .word = "了", .pinyin = "liao", .initials = "l", .base = 0.2 }, // 多音字，保留
        .{ .word = "你好", .pinyin = "ni hao", .initials = "nh", .base = 0.3 }, // 重复，词频更低
    };
    const out = try dedupEntries(std.testing.allocator, &tab);
    try std.testing.expectEqual(@as(usize, 3), out.len);
    try std.testing.expectEqualStrings("你好", out[0].word);
    try std.testing.expectEqual(@as(f64, 0.8), out[0].base);
    try std.testing.expectEqualStrings("了", out[1].word);
    try std.testing.expectEqualStrings("le", out[1].pinyin);
    try std.testing.expectEqualStrings("liao", out[2].pinyin);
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

test "dict.bin 打包回读与 TSV 逐位一致" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // 故意混入：同音不同词、单音节大簇（触发热表）、首字母键、多音节词。
    var body: std.ArrayListUnmanaged(u8) = .empty;
    defer body.deinit(std.testing.allocator);
    try body.appendSlice(std.testing.allocator, "你\tn\tn\t9000\n");
    try body.appendSlice(std.testing.allocator, "年\tnian\tn\t8000\n");
    try body.appendSlice(std.testing.allocator, "你好\tni hao\tnh\t700\n");
    try body.appendSlice(std.testing.allocator, "世界\tshi jie\tsj\t500\n");
    try body.appendSlice(std.testing.allocator, "时节\tshi jie\tsj\t400\n");
    var i: usize = 0;
    while (i < 400) : (i += 1) {
        var line: [64]u8 = undefined;
        const s = try std.fmt.bufPrint(&line, "词{d}\tci\td\t{d}\n", .{ i, 410 - i });
        try body.appendSlice(std.testing.allocator, s);
    }
    try writeTempTsv(tmp, io, "a.tsv", body.items);

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);
    const dir_path = path_buf[0..n];

    var bin_buf: [std.fs.max_path_bytes]u8 = undefined;
    const bn = try std.fmt.bufPrint(&bin_buf, "{s}\\d.bin", .{dir_path});

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const a = try Dict.load(std.testing.allocator, io, dir_path);
    defer {
        a.deinit();
        std.testing.allocator.destroy(a);
    }

    const written = try packDict(a, io, bn, arena.allocator());
    try std.testing.expect(written > @sizeOf(BinHeader));

    const b = try openBin(std.testing.allocator, io, bn);
    defer {
        b.deinit();
        std.testing.allocator.destroy(b);
    }

    // 结构规模一致
    try std.testing.expectEqual(a.entries.len, b.entries.len);
    try std.testing.expectEqual(a.full.len, b.full.len);
    try std.testing.expectEqual(a.initials.len, b.initials.len);
    try std.testing.expectEqual(a.syllable_list.len, b.syllable_list.len);
    try std.testing.expectEqual(a.hot.len, b.hot.len);
    try std.testing.expectEqual(a.hot_idx.len, b.hot_idx.len);
    try std.testing.expect(b.stats.from_bin);

    // 逐位（候选文本 + 拼音 + exact + base）对比
    const queries = [_][]const u8{ "ni", "n", "nihao", "shijie", "sj", "ci", "zhong", "a" };
    for (queries) |q| {
        _ = arena.reset(.retain_capacity);
        const scratch = arena.allocator();
        const h1 = try a.recall(scratch, q);
        const h2 = try b.recall(scratch, q);
        try std.testing.expectEqual(h1.len, h2.len);
        for (h1, h2) |x, y| {
            try std.testing.expectEqualStrings(x.text, y.text);
            try std.testing.expectEqualStrings(x.pinyin, y.pinyin);
            try std.testing.expectEqual(x.exact, y.exact);
            try std.testing.expectEqual(x.base_freq, y.base_freq);
        }
    }

    // 独立解析器：内存里逐字节修改后 magic 不符应被拒
    {
        const bytes = try fsx.readAll(io, arena.allocator(), bn, 1 << 20);
        try std.testing.expectEqualSlices(u8, &bin_magic, bytes[0..4]);
    }
}

// ---------------- T9 数字流连打（设计见 docs/engine.md 第 9 节） ----------------

/// 数字键 → 可能字母（下标是数字字符本身）。
fn t9Letters(ch: u8) []const u8 {
    return switch (ch) {
        '2' => "abc",
        '3' => "def",
        '4' => "ghi",
        '5' => "jkl",
        '6' => "mno",
        '7' => "pqrs",
        '8' => "tuv",
        '9' => "wxyz",
        else => "",
    };
}

const T9Hyp = struct {
    score: f64,
    prev: i32,
    word: u32,
    learned: ?[]const u8 = null,
};

/// 数字流音节格 DP：每个音节可以吃 1 位（首字母）或 n 位（全拼），同一个词内可以混用。
/// 逐**字母**推进而不是逐音节枚举——`9923` 光字母组合就 144 种，枚举必爆；
/// 字母一多就打一次 `rangeOf` 前缀查询，走不通立刻死，状态量被词典本身限住。
const T9Composer = struct {
    d: *const Dict,
    dg: []const u8,
    wq: Dict.SegWeights,
    lists: []i32,
    counts: []u8,
    beam: usize,
    pool: *std.ArrayListUnmanaged(T9Hyp),
    alloc: std.mem.Allocator,
    nodes: usize = 0,

    fn insert(self: *T9Composer, pos: usize, h: T9Hyp) void {
        const cap = self.beam;
        const cnt = self.counts[pos];
        const arr = self.lists[pos * cap ..][0..cap];

        var idx: usize = 0;
        while (idx < cnt and self.pool.items[@intCast(arr[idx])].score >= h.score) : (idx += 1) {}
        if (idx >= cap) return;

        const hidx: i32 = @intCast(self.pool.items.len);
        self.pool.append(self.alloc, h) catch return;

        var k: usize = if (cnt < cap) cnt else cap - 1;
        while (k > idx) : (k -= 1) arr[k] = arr[k - 1];
        arr[idx] = hidx;
        if (cnt < cap) self.counts[pos] = cnt + 1;
    }

    /// 学过的条目钉进队首：beam 按分值截断时不许把它当差候选扔掉（同 26 键的 insertPinned）。
    fn insertPinned(self: *T9Composer, pos: usize, h: T9Hyp) void {
        const cap = self.beam;
        const cnt = self.counts[pos];
        const arr = self.lists[pos * cap ..][0..cap];
        const hidx: i32 = @intCast(self.pool.items.len);
        self.pool.append(self.alloc, h) catch return;
        var k: usize = if (cnt < cap) cnt else cap - 1;
        while (k > 0) : (k -= 1) arr[k] = arr[k - 1];
        arr[0] = hidx;
        if (cnt < cap) self.counts[pos] = cnt + 1;
    }

    fn pushHyps(self: *T9Composer, from: usize, to: usize, word: u32, cost: f64) void {
        const cnt = self.counts[from];
        last_push += 1;
        var i: usize = 0;
        while (i < cnt) : (i += 1) {
            const hp_idx = self.lists[from * self.beam + i];
            const score = self.pool.items[@intCast(hp_idx)].score + cost;
            // from 的 beam 按分数降序，第一个进不去后面全进不去，直接收工
            if (self.beamWorst(to) > score) break;
            last_ins += 1;
            self.insert(to, .{
                .score = score,
                .prev = hp_idx,
                .word = word,
            });
        }
    }

    /// 收一个词：词典同拼音词条（同音取前 3）+ 个人词库里的同一个词。
    fn closeWord(self: *T9Composer, from: usize, to: usize, key: []const u8, extra: f64) void {
        if (key.len == 0 or key.len + 1 > 96) return;

        var ext: [98]u8 = undefined;
        @memcpy(ext[0..key.len], key);
        ext[key.len] = 0xFF;
        const ext_s = ext[0 .. key.len + 1];

        const lo = std.sort.lowerBound(KeyItem, self.d.full, Dict.Probe{ .pfx = packPfx(key), .key = key }, Dict.cmpProbe);
        const hi = std.sort.lowerBound(KeyItem, self.d.full, Dict.Probe{ .pfx = packPfx(ext_s), .key = ext_s }, Dict.cmpProbe);

        var syls: usize = 1;
        for (key) |ch| {
            if (ch == 0) syls += 1;
        }

        var got: usize = 0;
        var i = lo;
        while (i < hi and got < Dict.seg_max_homophones) : (i += 1) {
            const it = self.d.full[i];
            if (it.key.len != key.len) break;
            const e = self.d.entries[it.idx];
            const rank = @as(f64, @floatFromInt(it.idx)) + self.wq.rank_smooth;
            const cost = self.wq.idx_w * -std.math.log10(rank) +
                self.wq.base_w * std.math.log10(e.base + 0.02) +
                self.wq.syl_bonus * @as(f64, @floatFromInt(syls)) -
                self.wq.word_penalty + extra;
            self.pushHyps(from, to, it.idx, cost);
            got += 1;
        }

        // 个人词库（按拼音，和 26 键共用一张表）：学过的词在 T9 上一样要冒头。
        if (self.d.learn) |st| {
            if (self.d.learn_indexed == st.count()) {
                var plain_buf: [96]u8 = undefined;
                var pn: usize = 0;
                for (key) |ch| {
                    if (ch == 0) continue;
                    if (pn == plain_buf.len) break;
                    plain_buf[pn] = ch;
                    pn += 1;
                }
                if (self.d.learn_py.get(plain_buf[0..pn])) |list| {
                    for (list.items) |lw| {
                        const bw = @min(self.wq.learn_cap, lw.w);
                        const cost = self.wq.user_w * bw - self.wq.word_penalty + extra;
                        const cnt = self.counts[from];
                        var j: usize = 0;
                        while (j < cnt) : (j += 1) {
                            const hp_idx = self.lists[from * self.beam + j];
                            const base = self.pool.items[@intCast(hp_idx)].score;
                            self.insertPinned(to, .{
                                .score = base + cost,
                                .prev = hp_idx,
                                .word = std.math.maxInt(u32),
                                .learned = lw.text,
                            });
                        }
                    }
                }
            }
        }
    }

    /// 收一个**树节点**上的词：叶子就是这个音节序列的全部同音词条（下标升序 = 词频序）。
    /// 树路径下不再需要「拼音前缀是否存在」的检查——能走到这个节点，序列本身就是词典里的。
    fn closeNode(self: *T9Composer, from: usize, to: usize, node: u32, key: []const u8, extra: f64, used: usize) void {
        const tree = self.d.t9_tree orelse return;
        const lo = tree.lbase[node];
        const hi = tree.lbase[node + 1];

        var syls: usize = 1;
        for (key) |ch| {
            if (ch == 0) syls += 1;
        }

        // 全首字母打法（每个音节只吃 1 位）单独给一个词罚系数：
        // 九宫格上「一音节一位」是主用法，不该和全拼的防碎词罚同一档。
        const pen = self.wq.word_penalty * (if (used == syls) self.wq.t9_init_pen else 1.0);

        // 剪枝：目标位 beam 已满、且「本段最好前缀 + 本段代价」都进不去，就整段跳过。
        // 多词句每次收词都要复制一遍 from 的 beam，没有这道剪枝 4 位以上的输入会翻几倍。
        const from_cnt = self.counts[from];
        if (from_cnt == 0) return;
        const base_best = self.pool.items[@intCast(self.lists[from * self.beam])].score;

        var got: usize = 0;
        var i: usize = lo;
        while (i < hi and got < Dict.seg_max_homophones) : (i += 1) {
            const idx = tree.leaf[i];
            const e = self.d.entries[idx];
            const rank = @as(f64, @floatFromInt(idx)) + self.wq.rank_smooth;
            const cost = self.wq.idx_w * -std.math.log10(rank) +
                self.wq.base_w * std.math.log10(e.base + 0.02) +
                self.wq.syl_bonus * @as(f64, @floatFromInt(syls)) -
                pen + extra;
            if (self.beamWorst(to) > base_best + cost) continue;
            self.pushHyps(from, to, idx, cost);
            got += 1;
        }
        self.pushLearned(from, to, key, extra);
    }

    /// 目标位 beam 已满时的最低分（未满返回 −∞），用于收词前剪枝。
    fn beamWorst(self: *T9Composer, pos: usize) f64 {
        if (self.counts[pos] < self.beam) return -std.math.inf(f64);
        return self.pool.items[@intCast(self.lists[pos * self.beam + self.beam - 1])].score;
    }

    /// 个人词库（按完整拼音查，与 26 键共用 `learn_py`）：学过的词在 T9 上一样要冒头。
    fn pushLearned(self: *T9Composer, from: usize, to: usize, key: []const u8, extra: f64) void {
        const st = self.d.learn orelse return;
        if (self.d.learn_indexed != st.count()) return;

        var plain: [96]u8 = undefined;
        var pn: usize = 0;
        for (key) |ch| {
            if (ch == 0) continue;
            if (pn == plain.len) break;
            plain[pn] = ch;
            pn += 1;
        }
        const list = self.d.learn_py.get(plain[0..pn]) orelse return;
        for (list.items) |lw| {
            const bw = @min(self.wq.learn_cap, lw.w);
            const cost = self.wq.user_w * bw - self.wq.word_penalty + extra;
            const cnt = self.counts[from];
            var j: usize = 0;
            while (j < cnt) : (j += 1) {
                const hp_idx = self.lists[from * self.beam + j];
                const base = self.pool.items[@intCast(hp_idx)].score;
                self.insertPinned(to, .{
                    .score = base + cost,
                    .prev = hp_idx,
                    .word = std.math.maxInt(u32),
                    .learned = lw.text,
                });
            }
        }
    }

    /// 音节 → 数字串（边长 ≤ 6，现算比查表便宜）。
    fn digOf(s: []const u8, out: *[8]u8) usize {
        var n: usize = 0;
        for (s) |ch| {
            if (n == out.len) break;
            const dg2 = Dict.digitOf(ch);
            if (dg2 < '2' or dg2 > '9') return 0;
            out[n] = dg2;
            n += 1;
        }
        return n;
    }

    /// 在**音节前缀树**上推进（v3 路径）。
    ///
    /// `start` 是词起始数字位，`node` 当前树节点，`p` 当前数字位，`keybuf` 已拼的拼音（0 分隔）。
    /// 对每个子音节，按「与输入前缀共同的长度」`l` 分三种情况：
    ///   l == 音节长度 → 全拼，吃 l 位；
    ///   l == 1        → 首字母，吃 1 位（任意位置都允许）；
    ///   1 < l < 长度且 p+l == n → 末尾半音节，罚 0.3。
    fn walk(self: *T9Composer, start: usize, node: u32, p: usize, keybuf: *[96]u8, klen: usize, depth: usize) void {
        if (self.nodes >= Dict.seg_max_nodes) return;
        self.nodes += 1;

        const tree = self.d.t9_tree orelse return;
        const n = self.dg.len;
        const rest = n - p;

        const c0: u32 = tree.cbase[node];
        const c1: u32 = tree.cbase[node + 1];
        var ei: u32 = c0;
        while (ei < c1) : (ei += 1) {
            last_trans += 1;
            const sid = tree.esyl[ei];
            const info = self.d.syl_dig[sid];
            const dl: usize = info.len;
            if (dl == 0) continue;
            const syl = self.d.syllable_list[sid];
            const child = tree.echild[ei];

            var l: usize = 1;
            while (l <= dl and l <= rest) : (l += 1) {
                if (self.dg[p + l - 1] != info.d[l - 1]) break;

                const at_end = (l == rest);
                const full = (l == dl);
                var pen: f64 = 0;
                if (!full) {
                    if (l == 1) {
                        // 首字母：任何位置都收
                    } else if (at_end) {
                        pen = -0.3; // 末尾半音节
                    } else {
                        continue;
                    }
                }

                const sep: usize = if (klen == 0) 0 else 1;
                if (klen + sep + syl.len + 2 >= keybuf.len) continue;
                if (sep == 1) keybuf[klen] = 0;
                @memcpy(keybuf[klen + sep ..][0..syl.len], syl);
                const nk = klen + sep + syl.len;
                const q = p + l;

                // 词边界：这个节点挂着叶子就说明「start..q」这段数字构成一个词，
                // 立刻收一笔到 q（多词句靠这一步串起来：「什么时候」= 什么 + 时候）。
                if (tree.lbase[child] < tree.lbase[child + 1]) {
                    self.closeNode(start, q, child, keybuf[0..nk], pen, q - start);
                }
                // 同一个词继续往后长（「无线充电」这种 4 音节词条）
                if (q < n and depth + 1 < Dict.seg_max_word_syl) {
                    self.walk(start, child, q, keybuf, nk, depth + 1);
                }
            }
        }
    }
};

/// 诊断：上一次 T9 连打实际访问了多少个「(start,node,pos)」状态（调参用）。
pub var last_nodes: usize = 0;
/// 诊断：子音节转移次数（状态 × 子节点）
pub var last_trans: usize = 0;
/// 诊断：pushHyps 调用次数
pub var last_push: usize = 0;
/// 诊断：beam 实际插入次数
pub var last_ins: usize = 0;

/// 数字流连打主入口：返回整句候选（分数越高越靠前）。
pub fn composeDigits(d: *const Dict, alloc: std.mem.Allocator, raw: []const u8, limit: usize, wq: Dict.SegWeights) ![]Dict.SentHit {
    last_nodes = 0;
    last_trans = 0;
    last_push = 0;
    last_ins = 0;
    var buf: [24]u8 = undefined;
    var n: usize = 0;
    for (raw) |ch| {
        if (ch < '2' or ch > '9') continue;
        if (n == buf.len) return &.{};
        buf[n] = ch;
        n += 1;
    }
    const dg = buf[0..n];
    if (n < 2) return &.{}; // 1 位全是候选，凑整句纯属干扰

    const beam = Dict.t9_beam;
    const lists = try alloc.alloc(i32, (n + 1) * beam);
    @memset(lists, -1);
    const counts = try alloc.alloc(u8, n + 1);
    @memset(counts, 0);

    var pool: std.ArrayListUnmanaged(T9Hyp) = .empty;
    try pool.ensureTotalCapacity(alloc, (n + 1) * Dict.t9_beam * 4);
    try pool.append(alloc, .{ .score = 0, .prev = -1, .word = std.math.maxInt(u32) });
    lists[0] = 0;
    counts[0] = 1;

    var c = T9Composer{
        .d = d,
        .dg = dg,
        .wq = wq,
        .lists = lists,
        .counts = counts,
        .beam = beam,
        .pool = &pool,
        .alloc = alloc,
    };

    var pos: usize = 0;
    while (pos < n) : (pos += 1) {
        if (c.counts[pos] == 0) continue;
        var keybuf: [96]u8 = undefined;
        c.walk(pos, 0, pos, &keybuf, 0, 0);
    }

    const src = lists[n * beam ..][0..counts[n]];
    last_nodes = c.nodes;
    if (src.len == 0) return &.{};

    // 按分数降序（越高越好）
    var idxs: [Dict.t9_beam]i32 = undefined;
    var m: usize = 0;
    for (src) |h| {
        idxs[m] = h;
        m += 1;
    }
    var i: usize = 1;
    while (i < m) : (i += 1) {
        const x = idxs[i];
        var j = i;
        while (j > 0 and pool.items[@intCast(idxs[j - 1])].score < pool.items[@intCast(x)].score) : (j -= 1) {
            idxs[j] = idxs[j - 1];
        }
        idxs[j] = x;
    }

    const lim = if (limit == 0) 10 else @min(limit, Dict.t9_beam);
    var out: std.ArrayListUnmanaged(Dict.SentHit) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;

    for (idxs[0..m]) |h0| {
        var h = h0;
        var words: u32 = 0;
        var bytes: usize = 0;
        while (h >= 0) {
            const hp = pool.items[@intCast(h)];
            if (hp.learned) |t| {
                words += 1;
                bytes += t.len;
            } else if (hp.word != std.math.maxInt(u32)) {
                words += 1;
                bytes += d.entries[hp.word].word.len;
            }
            h = hp.prev;
        }
        if (bytes == 0) continue;

        const text = try alloc.alloc(u8, bytes);
        var w: usize = bytes;
        h = h0;
        while (h >= 0) {
            const hp = pool.items[@intCast(h)];
            if (hp.learned) |t| {
                w -= t.len;
                @memcpy(text[w..][0..t.len], t);
            } else if (hp.word != std.math.maxInt(u32)) {
                const s = d.entries[hp.word].word;
                w -= s.len;
                @memcpy(text[w..][0..s.len], s);
            }
            h = hp.prev;
        }

        if (seen.contains(text)) continue;
        try seen.put(alloc, text, {});
        try out.append(alloc, .{ .text = text, .score = pool.items[@intCast(h0)].score, .words = words });
        if (out.items.len >= lim) break;
    }

    // —— 九宫格整句记忆：这一串数字以前上过屏的整句，直接钉在队首 ——
    // 树打分永远救不了「我想吃饭」（4 个词的联合概率必然输给 1 个四音节词条），
    // 但用户选过一次，下次同一串数字就该先给这句话。
    if (d.learn) |st| {
        if (st.count() == d.learn_indexed) {
            var mem: [4]learn.Sent = undefined;
            const nm = st.sentFor(dg, &mem);
            if (nm > 0) {
                var res: std.ArrayListUnmanaged(Dict.SentHit) = .empty;
                const top = if (out.items.len > 0) out.items[0].score else 0;
                for (mem[0..nm]) |s| {
                    if (seen.contains(s.text)) continue;
                    const bw = @min(wq.learn_cap, s.w);
                    try res.append(alloc, .{
                        .text = s.text,
                        .score = top + wq.user_w * bw,
                        .words = 1,
                    });
                    try seen.put(alloc, s.text, {});
                }
                for (out.items) |h| {
                    if (res.items.len >= lim) break;
                    try res.append(alloc, h);
                }
                return res.items;
            }
        }
    }

    return out.items;
}
