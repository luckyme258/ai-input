//! A2 验收用例（P2 格图 + 束搜索）。
//!
//! 独立于 `zig build test`：本文件在 P2 完成前**预期是红的**，用 `zig build gate` 跑。
//! 目的：把 P2 要解决的缺陷变成可执行的判据，改完必须由红转绿。
//!
//! 现状（2026-12-18 实测）：切法是「整条路径 DFS 枚举 + 全局只留 8 条」，
//! 同一前缀的最长选择会派生大量近亲，把预算吃光，跨前缀的替代路径永远轮不到：
//!   xianjiaotongdaxue → 8 条全以 `xian|` 开头，`xi|an|...` 从未出现
//!   baoshangangtiezongchang → 8 条全是 `bao|shang|ang|...` 的变体，`shan|gang` 从未出现

const std = @import("std");
const engine = @import("engine");

/// 用一段临时 TSV 建词典，查 `query`，返回候选里是否出现过 `word`。
/// 复制判定结果而不外传切片，避免词典释放后悬垂。
fn hasWord(a: std.mem.Allocator, body: []const u8, query: []const u8, word: []const u8) !bool {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    try tmp.dir.writeFile(io, .{ .sub_path = "a.tsv", .data = body });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);

    const d = try engine.Dict.load(a, io, path_buf[0..n]);
    defer {
        d.deinit();
        a.destroy(d);
    }

    const hits = try d.recall(a, query);
    defer a.free(hits);

    var found = false;
    for (hits) |h| {
        if (std.mem.eql(u8, h.text, word)) found = true;
    }
    return found;
}

/// 六音节整词的对照组：只有「最短的一条路」能拼出它，其余切法都无解。
/// 这正是被 8 条上限挡住的典型场景。
const xian_jiaotong =
    "先\txian\tx\t9000\n" ++
    "西安\txi an\txa\t3000\n" ++
    "交通\tjiao tong\tjt\t3000\n" ++
    "交通大学\tjiao tong da xue\tjtdx\t800\n" ++
    "大学\tda xue\tdx\t3000\n" ++
    "加\tjia\tj\t2000\n" ++
    "机\tji\tj\t2000\n" ++
    "奥\tao\ta\t1000\n" ++
    "哦\to\to\t1000\n" ++
    "啊\ta\ta\t1000\n" ++
    "需\txu\tx\t1000\n" ++
    "额\te\te\t1000\n" ++
    "西安交通大学\txi an jiao tong da xue\txajtdx\t400\n";

test "A2-1 六音节整词可达：西安交通大学（当前红）" {
    const ok = try hasWord(std.testing.allocator, xian_jiaotong, "xianjiaotongdaxue", "西安交通大学");
    std.debug.print("\n[gate] xianjiaotongdaxue → 西安交通大学 可达={}\n", .{ok});
    try std.testing.expect(ok);
}

const bao_shan =
    "宝\tbao\tb\t5000\n" ++
    "山\tshan\ts\t4000\n" ++
    "上\tshang\ts\t6000\n" ++
    "昂\tang\ta\t800\n" ++
    "港\tgang\tg\t3000\n" ++
    "铁\ttie\tt\t4000\n" ++
    "提\tti\tt\t2000\n" ++
    "额\te\te\t1000\n" ++
    "安\tan\ta\t3000\n" ++
    "总\tzong\tz\t4000\n" ++
    "厂\tchang\tc\t3000\n" ++
    "产\tchan\tc\t2000\n" ++
    "查\tcha\tc\t2000\n" ++
    "宝山钢铁总厂\tbao shan gang tie zong chang\tbsgtzc\t400\n";

test "A2-2 六音节整词可达：宝山钢铁总厂（当前红）" {
    const ok = try hasWord(std.testing.allocator, bao_shan, "baoshangangtiezongchang", "宝山钢铁总厂");
    std.debug.print("\n[gate] baoshangangtiezongchang → 宝山钢铁总厂 可达={}\n", .{ok});
    try std.testing.expect(ok);
}

test "A2-3 一字双解不许退化：xian → 先 与 西安 同在（当前绿，作回归保护）" {
    const body = "先\txian\tx\t9000\n" ++ "西安\txi an\txa\t3000\n";
    try std.testing.expect(try hasWord(std.testing.allocator, body, "xian", "先"));
    try std.testing.expect(try hasWord(std.testing.allocator, body, "xian", "西安"));
}

test "A2-4 一字双解不许退化：tian → 天 与 提案 同在（当前绿，作回归保护）" {
    const body = "天\ttian\tt\t9000\n" ++ "提案\tti an\tta\t2000\n";
    try std.testing.expect(try hasWord(std.testing.allocator, body, "tian", "天"));
    try std.testing.expect(try hasWord(std.testing.allocator, body, "tian", "提案"));
}
