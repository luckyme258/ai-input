//! 引擎对外入口（M1 只有词典 + 切分 + 排序；存储与 C ABI 在 M2/M3）。

pub const model = @import("model.zig");
pub const segment = @import("segment.zig");
pub const dict = @import("dict.zig");
pub const rank = @import("rank.zig");

pub const Candidate = model.Candidate;
pub const InputContext = model.InputContext;
pub const Dict = dict.Dict;
pub const Store = rank.Store;

test {
    _ = @import("model.zig");
    _ = @import("segment.zig");
    _ = @import("dict.zig");
    _ = @import("rank.zig");
}
