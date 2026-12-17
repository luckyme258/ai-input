//! 引擎对外入口（M1 只有词典 + 切分 + 排序；存储与 C ABI 在 M2/M3）。

pub const model = @import("model.zig");
pub const segment = @import("segment.zig");
pub const dict = @import("dict.zig");
pub const rank = @import("rank.zig");
/// 只读 SQLite 解析（读 C# 写的 profile.db；不依赖 sqlite3.dll）
pub const sqlite_ro = @import("sqlite_ro.zig");
/// 用户记忆的内存快照（word_freq / bigram / trigram）
pub const profile = @import("profile.zig");
pub const learn = @import("learn.zig");

pub const Candidate = model.Candidate;
pub const InputContext = model.InputContext;
pub const Dict = dict.Dict;
pub const Store = rank.Store;
pub const Profile = profile.Profile;
/// 预编译词典：`packDict` 把已加载的词典写成 dict.bin，`open` 自动识别 bin / TSV / 目录。
pub const packDict = dict.packDict;
pub const openDict = dict.open;

test {
    _ = @import("model.zig");
    _ = @import("segment.zig");
    _ = @import("dict.zig");
    _ = @import("rank.zig");
    _ = @import("sqlite_ro.zig");
    _ = @import("profile.zig");
}
