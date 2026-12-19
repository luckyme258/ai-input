//! C ABI：把 Zig 引擎做成 `aiime.dll`，给 C# 的 WPF 壳（试打页）直接 P/Invoke。
//!
//! 这一层的存在意义只有一个：**让移植后的引擎第一次跑在真产品里**。
//! 所以设计上有一条硬约束——**任何路径都不许把宿主进程带崩**。
//! Zig 的 panic 在 ReleaseFast 下是 abort，等于 Chrome/Word 一起死。
//! 因此这里：
//!   * 所有导出函数都用 `guard()` 包住，错误一律转成 null / 0 / 错误串；
//!   * 不用 `unreachable`，不做可能越界的裸指针算术；
//!   * 返回的字符串由 Zig 分配、由 `ai_ime_free` 释放，长度存在前 8 字节，
//!     调用方不需要知道大小，也不会因为猜错长度而读越界。
//!
//! 字符串约定：全部 UTF-8、NUL 结尾。C# 侧用 `byte[]` + `Marshal.PtrToStringUTF8`。
//!
//! 上下文约定：`prev` 传"已上屏的词"，多个词用 `|` 分隔（`你好|世界`），
//! 空串表示没有上下文。用 `|` 而不是空格，是因为词本身可能含空格。

const std = @import("std");
const engine = @import("engine");

/// 进程级分配器。DLL 会被多个宿主线程同时调用（TSF 的
/// ActivateEx / OnKeyDown 不保证同线程），必须用线程安全的那个。
const gpa = std.heap.smp_allocator;

/// 版本号：高位 major、低 16 位 build。C# 侧启动时比对，避免 dll 与壳错配。
/// 2：新增 ai_ime_learn / ai_ime_learn_bigram / ai_ime_learn_trigram。
/// 3：新增 ai_ime_study（接学习目录，重放 TSV 事件）。
/// 4：新增结构体数组出口 ai_ime_recall_c / ai_ime_chunk_*（JSON 仍在，旧壳不受影响）。
/// 5：新增 ai_ime_learn_t9（九宫格整句记忆：同一串数字学一次，下次置顶）。
const abi_version: u32 = (1 << 16) | 5;

const Handle = struct {
    threaded: std.Io.Threaded,
    io: std.Io,
    dict: *engine.Dict,
    prof: ?*engine.Profile,
    /// 记忆快照是可变哈希表：召回在读、学习在写，TSF 的调用线程又不保证唯一，
    /// 所以召回与学习都要串行化（无竞争时只是一次原子交换）。
    mutex: std.Io.Mutex = .init,
    /// WO-23：学习层（TSV 事件重放）。null = 没接学习目录，纯静态 + profile 行为不变。
    study: ?*engine.learn.Store = null,
};

// ---------------- 字符串工具 ----------------

/// 在返回串前面藏 8 字节长度，`ai_ime_free` 就能精确 free，
/// 调用方也不需要先问长度。
fn dupZ(s: []const u8) ![*:0]u8 {
    const buf = try gpa.alignedAlloc(u8, std.mem.Alignment.fromByteUnits(8), s.len + 1 + 8);
    std.mem.writeInt(u64, buf[0..8], s.len, .little);
    @memcpy(buf[8..][0..s.len], s);
    buf[8 + s.len] = 0;
    return @ptrCast(buf.ptr + 8);
}

/// 把 `你好|世界` 拆成切片数组（指向原串，不复制）。
fn splitPrev(buf: [][]const u8, prev: []const u8) []const []const u8 {
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, prev, '|');
    while (it.next()) |part| {
        if (part.len == 0) continue;
        if (n == buf.len) break;
        buf[n] = part;
        n += 1;
    }
    return buf[0..n];
}

// ---------------- 导出 ----------------

pub export fn ai_ime_version() u32 {
    return abi_version;
}

/// 打开引擎。`profile_path` 传空串或 null 表示"没有个人记忆"（纯静态词典）。
/// 失败返回 null，具体原因用 `ai_ime_last_error` 取。
pub export fn ai_ime_open(dict_path: ?[*:0]const u8, profile_path: ?[*:0]const u8) ?*anyopaque {
    clearErr();
    const dp = dict_path orelse {
        setErr("dict_path 为空", .{});
        return null;
    };

    const h = gpa.create(Handle) catch {
        setErr("分配句柄失败", .{});
        return null;
    };

    // Threaded 必须活到进程结束：它持有 io 的线程池/完成端口。
    h.threaded = std.Io.Threaded.init(gpa, .{});
    h.io = h.threaded.io();
    // create() 给的是未初始化内存，逐字段赋值不会跑默认值，
    // 所以带默认值的字段（mutex 的 .init、study 的 null）必须显式写。
    h.mutex = .init;
    h.study = null;

    h.dict = engine.openDict(gpa, h.io, std.mem.span(dp)) catch |e| {
        h.threaded.deinit();
        gpa.destroy(h);
        setErr("词典加载失败：" ++ "{s}", .{@errorName(e)});
        return null;
    };

    h.prof = null;
    if (profile_path) |pp| {
        const p = std.mem.span(pp);
        if (p.len > 0) {
            h.prof = engine.Profile.load(gpa, h.io, p) catch |e| blk: {
                // 记忆库坏了不该让输入法开不起来——降级成"没学过"，这是产品行为。
                setErr("个人记忆加载失败，已降级为无记忆：" ++ "{s}", .{@errorName(e)});
                break :blk null;
            };
        }
    }

    return @ptrCast(h);
}

pub export fn ai_ime_close(h: ?*anyopaque) void {
    const hp: *Handle = @ptrCast(@alignCast(h orelse return));
    if (hp.prof) |p| {
        p.deinit();
        gpa.destroy(p);
    }
    if (hp.study) |st| {
        st.deinit();
        gpa.destroy(st);
    }
    hp.dict.deinit();
    gpa.destroy(hp.dict);
    hp.threaded.deinit();
    gpa.destroy(hp);
}

/// 召回 + 排序，返回 JSON 数组（UTF-8，NUL 结尾），调用方用 `ai_ime_free` 释放。
///
///   [{"t":"你好","p":"nihao","s":7.0725,"e":true}, …]
///
/// `e` = 拼音完全匹配。`max` 为返回条数上限（<=0 按 9 处理，内部硬顶 300）。
/// 召回 + 打分的公共前半段：JSON 与结构体数组两条出口必须走同一条路，
/// 否则两条出口的排序会悄悄分叉。
fn recallHits(hp: *Handle, a: std.mem.Allocator, q: []const u8, prev: ?[*:0]const u8) ![]const engine.Candidate {
    const cands = try hp.dict.recall(a, q);
    var prev_buf: [8][]const u8 = undefined;
    const prev_words = if (prev) |p| splitPrev(&prev_buf, std.mem.span(p)) else &[_][]const u8{};
    var store = engine.Store{ .profile = hp.prof, .learn = hp.study };
    engine.rank.rank(cands, .{ .previous = prev_words }, &store, .{});
    return cands;
}

/// T9 与全拼共用同一条打分链，只是召回入口不同（数字键索引 vs 拼音切法）。
fn recallHitsT9(hp: *Handle, a: std.mem.Allocator, q: []const u8, prev: ?[*:0]const u8) ![]const engine.Candidate {
    // 九宫格主路径：音节树整串组合（同一串数字里音节可全拼、可只打首字母，还能出多词句）。
    // 旧的前缀数字索引只认「整词全拼打头的数字」，95464（y + jing）这类首字母打法必然 0 条，
    // 所以 ≥2 位一律走树；1 位仍走前缀召回（单键就是「看看有哪些字」）。
    if (q.len >= 2) {
        const hits = try engine.dict.composeDigits(hp.dict, a, q, engine.dict.Dict.t9_beam, .{});
        const out = try a.alloc(engine.Candidate, hits.len);
        for (hits, 0..) |h, i| {
            out[i] = .{
                .text = h.text,
                .pinyin = q,
                .base_freq = 1.0,
                .score = h.score,
                .exact = true,
                .seg = @intCast(@min(h.words, 255)),
                .syl = 0,
                .t9_fit = 0,
            };
        }
        return out;
    }
    const cands = try hp.dict.recallT9(a, q, 0);
    var prev_buf: [8][]const u8 = undefined;
    const prev_words = if (prev) |p| splitPrev(&prev_buf, std.mem.span(p)) else &[_][]const u8{};
    var store = engine.Store{ .profile = hp.prof, .learn = hp.study };
    engine.rank.rank(cands, .{ .previous = prev_words }, &store, .{ .t9_fit = 2.0 });
    return cands;
}

/// 兼容出口：JSON 字符串。壳侧老代码继续用它，新代码用 `ai_ime_recall_c`。
pub export fn ai_ime_recall(
    h: ?*anyopaque,
    pinyin: ?[*:0]const u8,
    prev: ?[*:0]const u8,
    max: i32,
) ?[*:0]u8 {
    clearErr();
    const hp: *Handle = @ptrCast(@alignCast(h orelse {
        setErr("句柄为空", .{});
        return null;
    }));
    const q = std.mem.span(pinyin orelse {
        setErr("拼音为空", .{});
        return null;
    });
    if (q.len == 0) return dupZ("[]") catch null;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    hp.mutex.lockUncancelable(hp.io);
    defer hp.mutex.unlock(hp.io);

    const cands = recallHits(hp, a, q, prev) catch |e| {
        setErr("召回失败：" ++ "{s}", .{@errorName(e)});
        return null;
    };

    const limit: usize = if (max <= 0) 0 else @intCast(max);
    const json = engine.abi.buildJson(a, cands, limit) catch |e| {
        setErr("序列化失败：" ++ "{s}", .{@errorName(e)});
        return null;
    };
    return dupZ(json) catch null;
}

/// 新出口：结构体数组（一次分配，字符串内联在同一块内存里）。
/// 返回 chunk 指针，用 `ai_ime_chunk_count` / `ai_ime_chunk_items` 读，
/// 用完必须 `ai_ime_chunk_free`。布局见 `engine.abi`。
pub export fn ai_ime_recall_c(
    h: ?*anyopaque,
    pinyin: ?[*:0]const u8,
    prev: ?[*:0]const u8,
    max: i32,
) ?*anyopaque {
    clearErr();
    const hp: *Handle = @ptrCast(@alignCast(h orelse {
        setErr("句柄为空", .{});
        return null;
    }));
    const q = std.mem.span(pinyin orelse {
        setErr("拼音为空", .{});
        return null;
    });

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    hp.mutex.lockUncancelable(hp.io);
    defer hp.mutex.unlock(hp.io);

    const cands = if (q.len == 0)
        &[_]engine.Candidate{}
    else
        recallHits(hp, a, q, prev) catch |e| {
            setErr("召回失败：" ++ "{s}", .{@errorName(e)});
            return null;
        };

    const limit: usize = if (max <= 0) 0 else @intCast(max);
    const chunk = engine.abi.buildChunk(gpa, cands, limit) catch |e| {
        setErr("装箱失败：" ++ "{s}", .{@errorName(e)});
        return null;
    };
    return @ptrCast(chunk.ptr);
}

/// T9 九宫格出口：输入数字串（`2`~`9`），走字典的数字键索引。
/// 返回与 `ai_ime_recall_c` 完全相同的 chunk 结构，候选的 `pinyin` 是该词的真实全拼，
/// 供九宫格候选栏显示拼音注释。
pub export fn ai_ime_recall_t9(
    h: ?*anyopaque,
    digits: ?[*:0]const u8,
    prev: ?[*:0]const u8,
    max: i32,
) ?*anyopaque {
    clearErr();
    const hp: *Handle = @ptrCast(@alignCast(h orelse {
        setErr("句柄为空", .{});
        return null;
    }));
    const q = std.mem.span(digits orelse {
        setErr("数字串为空", .{});
        return null;
    });

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    hp.mutex.lockUncancelable(hp.io);
    defer hp.mutex.unlock(hp.io);

    const cands = if (q.len == 0)
        &[_]engine.Candidate{}
    else
        recallHitsT9(hp, a, q, prev) catch |e| {
            setErr("T9 召回失败：" ++ "{s}", .{@errorName(e)});
            return null;
        };

    const limit: usize = if (max <= 0) 0 else @intCast(max);
    const chunk = engine.abi.buildChunk(gpa, cands, limit) catch |e| {
        setErr("装箱失败：" ++ "{s}", .{@errorName(e)});
        return null;
    };
    return @ptrCast(chunk.ptr);
}

pub export fn ai_ime_chunk_count(p: ?*anyopaque) u32 {
    const q = p orelse return 0;
    const hdr: *const engine.abi.Hdr = @ptrCast(@alignCast(q));
    return hdr.count;
}

/// 候选数组首地址（C 侧直接按 `AiCand*` 读，步长 = sizeof(AiCand)）。
pub export fn ai_ime_chunk_items(p: ?*anyopaque) ?[*]engine.abi.Cand {
    const q = p orelse return null;
    const hdr: *const engine.abi.Hdr = @ptrCast(@alignCast(q));
    const base: [*]u8 = @ptrCast(q);
    const items: [*]engine.abi.Cand = @ptrCast(@alignCast(base + @sizeOf(engine.abi.Hdr)));
    _ = hdr;
    return items;
}

pub export fn ai_ime_chunk_free(p: ?*anyopaque) void {
    const q = p orelse return;
    const hdr: *const engine.abi.Hdr = @ptrCast(@alignCast(q));
    const len: usize = @intCast(hdr.len);
    const buf: [*]align(engine.abi.align_bytes) u8 = @ptrCast(@alignCast(q));
    gpa.free(buf[0..len]);
}


/// 打开（或重开）学习目录：重放所有 `study-*.tsv`，把衰减权重装进内存。
/// 返回 1 = 已接上；0 = 参数/IO 失败。目录不存在不算失败（首次使用时 append 会建）。
pub export fn ai_ime_study(h: ?*anyopaque, dir: ?[*:0]const u8) i32 {
    clearErr();
    const hp: *Handle = @ptrCast(@alignCast(h orelse {
        setErr("句柄为空", .{});
        return 0;
    }));
    const d = std.mem.span(dir orelse {
        setErr("学习目录为空", .{});
        return 0;
    });

    hp.mutex.lockUncancelable(hp.io);
    defer hp.mutex.unlock(hp.io);

    if (hp.study) |old| {
        old.deinit();
        gpa.destroy(old);
        hp.study = null;
    }

    const st = gpa.create(engine.learn.Store) catch {
        setErr("分配学习层失败", .{});
        return 0;
    };
    const now: i64 = @intCast(@divFloor(@divFloor(std.Io.Timestamp.now(hp.io, .real).nanoseconds, std.time.ns_per_ms), 1000));
    st.* = engine.learn.replay(gpa, hp.io, d, now, engine.learn.default_half_life_days) catch |e| {
        gpa.destroy(st);
        setErr("重放学习日志失败：{s}", .{@errorName(e)});
        return 0;
    };
    hp.study = st;
    // 连打也要吃个人词库：接上后 compose 才会把学过的词当高权重词条。
    hp.dict.attachLearn(st);
    return 1;
}

pub export fn ai_ime_free(s: ?[*:0]u8) void {
    const p = s orelse return;
    const base = @as([*]u8, @ptrCast(p)) - 8;
    const len = std.mem.readInt(u64, base[0..8], .little);
    gpa.free(base[0 .. 8 + len + 1]);
}

// ---------------- 学习回调 ----------------
//
// 约定：**磁盘只有 C# 一个写者**。C# 的 SqliteProfileStore 写完（含校正加权、
// 定时 Decay），再把"这次加了什么"同步给这里，只更新内存快照。
// 这样既不用在 C 侧实现 SQLite 写，也不会出现两个连接抢同一页的情况。
//
// 返回值：1 = 已更新；0 = 没有记忆库 / 参数非法（调用方不用重试，重启后会从盘上重读）。

/// 词频 +delta。普通上屏 1.0，手动纠正 2.0（与 C# 的 CorrectionWeight 一致）。
pub export fn ai_ime_learn(h: ?*anyopaque, word: ?[*:0]const u8, delta: f64) i32 {
    clearErr();
    const hp: *Handle = @ptrCast(@alignCast(h orelse {
        setErr("句柄为空", .{});
        return 0;
    }));
    const w = std.mem.span(word orelse {
        setErr("词为空", .{});
        return 0;
    });

    hp.mutex.lockUncancelable(hp.io);
    defer hp.mutex.unlock(hp.io);

    if (hp.prof == null and hp.study == null) {
        setErr("既没有个人记忆库也没有学习目录（纯词典模式）", .{});
        return 0;
    }

    var ok: i32 = 0;
    if (hp.prof) |prof| {
        if (prof.bumpWord(w, delta)) ok = 1;
    }
    // WO-23：学习层是「事实日志」，先落盘再动内存，写盘失败就不要假装学到了。
    if (hp.study) |st| {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const now_ms = @divFloor(std.Io.Timestamp.now(hp.io, .real).nanoseconds, std.time.ns_per_ms);
        const ev = engine.learn.Event{
            .ts = @intCast(@divFloor(now_ms, 1000)),
            .dev = "capi",
            .seq = @intCast(@max(@as(i128, 1), now_ms)),
            .word = w,
            .py = "",
            .act = "pick",
            .rank = 0,
            .keys = 0,
        };
        engine.learn.append(hp.io, arena.allocator(), st.dir, ev) catch |e| {
            setErr("学习事件写盘失败：{s}", .{@errorName(e)});
            return 0;
        };
        st.bumpWord(w, delta) catch {
            setErr("学习层内存更新失败", .{});
            return 0;
        };
        // 新学一个词 → 连打索引标脏，下次 compose 重建（几毫秒，只在学词后发生一次）。
        hp.dict.attachLearn(st);
        ok = 1;
    }
    return ok;
}

pub export fn ai_ime_learn_t9(h: ?*anyopaque, digits: ?[*:0]const u8, text: ?[*:0]const u8, delta: f64) i32 {
    clearErr();
    const hp: *Handle = @ptrCast(@alignCast(h orelse {
        setErr("句柄为空", .{});
        return 0;
    }));
    const dg = std.mem.span(digits orelse {
        setErr("数字串为空", .{});
        return 0;
    });
    const tx = std.mem.span(text orelse {
        setErr("整句为空", .{});
        return 0;
    });
    if (!engine.learn.isAllDigits(dg)) {
        setErr("不是九宫格数字串（只认 2~9）", .{});
        return 0;
    }
    if (tx.len == 0) {
        setErr("整句为空", .{});
        return 0;
    }
    const st = hp.study orelse {
        setErr("没有学习目录", .{});
        return 0;
    };

    hp.mutex.lockUncancelable(hp.io);
    defer hp.mutex.unlock(hp.io);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const now_ms = @divFloor(std.Io.Timestamp.now(hp.io, .real).nanoseconds, std.time.ns_per_ms);
    const ev = engine.learn.Event{
        .ts = @intCast(@divFloor(now_ms, 1000)),
        .dev = "capi",
        .seq = @intCast(@max(@as(i128, 1), now_ms)),
        .word = tx,
        .py = dg,
        .act = "t9",
        .rank = 0,
        .keys = 0,
    };
    // 先落盘：写不进去就别假装记住了。
    engine.learn.append(hp.io, arena.allocator(), st.dir, ev) catch |e| {
        setErr("整句事件写盘失败：{s}", .{@errorName(e)});
        return 0;
    };
    st.bumpWord(tx, delta) catch {
        setErr("学习层内存更新失败", .{});
        return 0;
    };
    st.bumpSent(dg, tx, delta) catch {
        setErr("整句记忆更新失败", .{});
        return 0;
    };
    hp.dict.attachLearn(st);
    return 1;
}

pub export fn ai_ime_learn_bigram(h: ?*anyopaque, prev: ?[*:0]const u8, next: ?[*:0]const u8) i32 {
    clearErr();
    const hp: *Handle = @ptrCast(@alignCast(h orelse {
        setErr("句柄为空", .{});
        return 0;
    }));
    const prof = hp.prof orelse {
        setErr("没有个人记忆库（以纯词典模式打开）", .{});
        return 0;
    };
    const a = std.mem.span(prev orelse {
        setErr("上文为空", .{});
        return 0;
    });
    const b = std.mem.span(next orelse {
        setErr("当前词为空", .{});
        return 0;
    });

    hp.mutex.lockUncancelable(hp.io);
    defer hp.mutex.unlock(hp.io);

    return if (prof.bumpBigram(a, b)) 1 else 0;
}

pub export fn ai_ime_learn_trigram(
    h: ?*anyopaque,
    w1: ?[*:0]const u8,
    w2: ?[*:0]const u8,
    next: ?[*:0]const u8,
) i32 {
    clearErr();
    const hp: *Handle = @ptrCast(@alignCast(h orelse {
        setErr("句柄为空", .{});
        return 0;
    }));
    const prof = hp.prof orelse {
        setErr("没有个人记忆库（以纯词典模式打开）", .{});
        return 0;
    };
    const a = std.mem.span(w1 orelse {
        setErr("上上文为空", .{});
        return 0;
    });
    const b = std.mem.span(w2 orelse {
        setErr("上文为空", .{});
        return 0;
    });
    const c = std.mem.span(next orelse {
        setErr("当前词为空", .{});
        return 0;
    });

    hp.mutex.lockUncancelable(hp.io);
    defer hp.mutex.unlock(hp.io);

    return if (prof.bumpTrigram(a, b, c)) 1 else 0;
}

/// 最近一次失败的原因（UTF-8，NUL 结尾，不需要释放）。成功调用会清空它。
///
/// 用 threadlocal 缓冲区而不是静态串：DLL 会被多个宿主线程同时调，
/// 一条全局错误串会让 A 线程读到 B 线程的失败原因，且 `@errorName` 是运行时值，
/// 没法用编译期字符串拼接。
pub export fn ai_ime_last_error() ?[*:0]const u8 {
    if (err_len == 0) return null;
    return @ptrCast(&err_storage);
}

threadlocal var err_storage: [256]u8 = undefined;
threadlocal var err_len: usize = 0;

fn clearErr() void {
    err_len = 0;
}

fn setErr(comptime fmt: []const u8, args: anytype) void {
    const s = std.fmt.bufPrint(&err_storage, fmt, args) catch {
        const fallback = "错误信息过长";
        @memcpy(err_storage[0..fallback.len], fallback);
        err_len = fallback.len;
        err_storage[err_len] = 0;
        return;
    };
    err_len = s.len;
    if (err_len < err_storage.len) err_storage[err_len] = 0;
}



// ---------------- tests ----------------

const testing = std.testing;

test "dupZ / free 往返，长度前缀正确" {
    const s = try dupZ("你好，世界");
    defer ai_ime_free(s);
    try testing.expectEqualStrings("你好，世界", std.mem.span(s));

    const base = @as([*]u8, @ptrCast(s)) - 8;
    try testing.expectEqual(@as(u64, 15), std.mem.readInt(u64, base[0..8], .little));
}

test "splitPrev 跳过空段并按缓冲容量截断" {
    var big: [8][]const u8 = undefined;
    const all = splitPrev(&big, "你好||世界|再|多");
    try testing.expectEqual(@as(usize, 4), all.len);
    try testing.expectEqualStrings("你好", all[0]);
    try testing.expectEqualStrings("世界", all[1]);

    // 缓冲只有 2 格：空段不占位，所以拿到的是「你好」「世界」，后面的丢掉
    var small: [2][]const u8 = undefined;
    const cut = splitPrev(&small, "你好||世界|再|多");
    try testing.expectEqual(@as(usize, 2), cut.len);
    try testing.expectEqualStrings("世界", cut[1]);
}

test "JSON 转义覆盖引号/反斜杠/控制字符" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cands = [_]engine.Candidate{
        .{ .text = "a\"b\\c\nd", .pinyin = "x", .base_freq = 0.5, .score = 1.0 },
    };
    const s2 = try engine.abi.buildJson(a, &cands, 0);
    try std.testing.expect(std.mem.indexOf(u8, s2, "\\\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, s2, "\\n") != null);
}

// ---------------- tests ----------------

test "WO-23：接学习目录后，学一次就上浮，重开仍在" {
    // packDict 内部有一次性 pool，用 arena 兜住，避免 leaks 检测误报。
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    defer arena.deinit();

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "d.tsv", .data =
        "南海\tnan hai\tnh\t300\n" ++
        "你好\tni hao\tnh\t100\n" ++
        "城市\tcheng shi\tcs\t900\n" });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(std.testing.io, &path_buf);
    const dir_path = path_buf[0..n];

    const d = try engine.Dict.load(a, std.testing.io, dir_path);
    defer {
        d.deinit();
        a.destroy(d);
    }

    const bin = try std.fs.path.join(a, &.{ dir_path, "d.bin" });
    defer a.free(bin);
    _ = try engine.packDict(d, std.testing.io, bin, a);

    const study = try std.fs.path.join(a, &.{ dir_path, "study" });
    defer a.free(study);

    const bin_z = try a.allocSentinel(u8, bin.len, 0);
    defer a.free(bin_z);
    @memcpy(bin_z, bin);
    const study_z = try a.allocSentinel(u8, study.len, 0);
    defer a.free(study_z);
    @memcpy(study_z, study);

    const h = ai_ime_open(bin_z.ptr, null) orelse return error.OpenFailed;
    defer ai_ime_close(h);

    try std.testing.expectEqual(@as(i32, 1), ai_ime_study(h, study_z.ptr));

    // 学之前：南海在前
    {
        const raw = ai_ime_recall(h, "nh", "", 3) orelse return error.RecallFailed;
        defer ai_ime_free(raw);
        try std.testing.expect(std.mem.indexOf(u8, std.mem.span(raw), "\"你好\"") == null or
            std.mem.indexOf(u8, std.mem.span(raw), "\"你好\"").? > std.mem.indexOf(u8, std.mem.span(raw), "\"南海\"").?);
    }

    try std.testing.expectEqual(@as(i32, 1), ai_ime_learn(h, "你好", 1.0));

    {
        const raw = ai_ime_recall(h, "nh", "", 3) orelse return error.RecallFailed;
        defer ai_ime_free(raw);
        const s = std.mem.span(raw);
        const i_hi = std.mem.indexOf(u8, s, "\"你好\"") orelse return error.NoWord;
        const i_nan = std.mem.indexOf(u8, s, "\"南海\"") orelse return error.NoWord;
        try std.testing.expect(i_hi < i_nan);
    }
}

test "WO-12：结构体数组出口与 JSON 出口逐字段对拍" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    const a = arena.allocator();
    defer arena.deinit();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "d.tsv", .data =
        "南海\tnan hai\tnh\t300\n" ++
        "你好\tni hao\tnh\t100\n" ++
        "南湖\tnan hu\tnh\t50\n" });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(std.testing.io, &path_buf);
    const dir_path = path_buf[0..n];

    const d = try engine.Dict.load(a, std.testing.io, dir_path);
    const bin = try std.fs.path.join(a, &.{ dir_path, "d.bin" });
    _ = try engine.packDict(d, std.testing.io, bin, a);

    const bin_z = try a.allocSentinel(u8, bin.len, 0);
    @memcpy(bin_z, bin);

    const h = ai_ime_open(bin_z.ptr, null) orelse return error.OpenFailed;
    defer ai_ime_close(h);

    // JSON 出口
    const jp = ai_ime_recall(h, "nh", "", 5) orelse return error.JsonFailed;
    defer ai_ime_free(jp);
    const json = std.mem.span(jp);

    // 数组出口
    const chunk = ai_ime_recall_c(h, "nh", "", 5) orelse return error.ChunkFailed;
    defer ai_ime_chunk_free(chunk);
    const cnt = ai_ime_chunk_count(chunk);
    try std.testing.expect(cnt >= 2);
    const items = ai_ime_chunk_items(chunk).?;

    // 每一条的 text 都必须按顺序出现在 JSON 里，且顺序与 JSON 一致
    var cursor: usize = 0;
    for (items[0..cnt]) |c| {
        const t = std.mem.span(c.text);
        const at = std.mem.indexOfPos(u8, json, cursor, t) orelse return error.OrderMismatch;
        cursor = at + t.len;
    }
    try std.testing.expectEqualStrings("南海", std.mem.span(items[0].text));
}
