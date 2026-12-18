//! 裸文件 IO：Linux 上只用内核 **4.4** 也有的系统调用（openat / read / write /
//! close / mkdirat），绕开 `std.Io.Threaded` 走 `statx` 的那条路。
//!
//! 为什么必须绕：`statx` 是内核 **4.11** 才加入的（`std.Io.Threaded` 的
//! `statFile` / `file.stat` 全靠它）。2017–2019 年的中低端安卓机普遍是 4.4 / 4.9
//! 内核（实测 Redmi 6 Pro = 4.9.337），`statx` 直接返回 ENOSYS，
//! Zig 归一成 `error.Unexpected` —— 表现为"二进制能起、一读词典就退出码 1"。
//! 而这批机器正是 T9 九宫格用户的主力，所以不能只支持新机。
//!
//! 支持面：Linux 走裸系统调用（内核 ≥ 4.4）；其它平台（Windows 的 DLL / CLI）
//! 原样委托给 `std.Io`，一行行为都不变。这样引擎只有一套调用面，
//! 又不会为了老安卓把 Windows 侧改坏。
//!
//! 注意：**不要**在这里引入 `stat` 系调用。要知道"是不是目录"，用
//! `openat(O.DIRECTORY)` 成功与否来判断，这也是 4.4 就有的能力。

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const linux = std.os.linux;

const is_linux = builtin.os.tag == .linux;

/// 单文件上限：词典 6MB、profile 几十 MB，512MB 足够，也防手滑读进 /dev/zero。
pub const max_file_bytes: usize = 512 << 20;

fn check(rc: usize) !usize {
    switch (posix.errno(rc)) {
        .SUCCESS => return rc,
        .NOENT => return error.FileNotFound,
        .ACCES, .PERM => return error.AccessDenied,
        .ISDIR => return error.IsDir,
        .NOTDIR => return error.NotDir,
        .NAMETOOLONG => return error.NameTooLong,
        .NOSPC => return error.NoSpaceLeft,
        .EXIST => return error.PathAlreadyExists,
        .INVAL => return error.InvalidArgument,
        .MFILE, .NFILE => return error.ProcessFdQuotaExceeded,
        else => |e| return posix.unexpectedErrno(e),
    }
}

/// 读整个文件。Linux = 裸 syscall 循环读；其它平台 = std.Io。
pub fn readAll(io: std.Io, gpa: std.mem.Allocator, path: []const u8, limit: usize) ![]u8 {
    if (!is_linux) return std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(limit));

    const p = try posix.toPosixPath(path);
    const rc = linux.openat(posix.AT.FDCWD, &p, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    const fd: posix.fd_t = @intCast(try check(rc));
    defer _ = linux.close(fd);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(gpa);

    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const n = try posix.read(fd, &buf); // posix.read 已是 !usize
        if (n == 0) break;
        if (out.items.len + n > limit) return error.FileTooBig;
        try out.appendSlice(gpa, buf[0..n]);
    }
    return out.toOwnedSlice(gpa);
}

/// 只读文件头（词典认 magic 用），避免为了 4 字节把 6MB 全读进来。
pub fn readHead(io: std.Io, path: []const u8, buf: []u8) !usize {
    if (!is_linux) {
        var f = try std.Io.Dir.cwd().openFile(io, path, .{});
        defer f.close(io);
        return f.readPositionalAll(io, buf, 0);
    }

    const p = try posix.toPosixPath(path);
    const rc = linux.openat(posix.AT.FDCWD, &p, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    const fd: posix.fd_t = @intCast(try check(rc));
    defer _ = linux.close(fd);
    return check(linux.pread(fd, buf.ptr, buf.len, 0));
}

fn openWrite(io: std.Io, path: []const u8, append: bool) !posix.fd_t {
    _ = io;
    const p = try posix.toPosixPath(path);
    const rc = linux.openat(posix.AT.FDCWD, &p, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .TRUNC = !append,
        .APPEND = append,
        .CLOEXEC = true,
    }, 0o644);
    return @intCast(try check(rc));
}

fn writeLoop(fd: posix.fd_t, data: []const u8) !void {
    var off: usize = 0;
    while (off < data.len) {
        const n = try check(linux.write(fd, data.ptr + off, data.len - off));
        if (n == 0) return error.WriteZero;
        off += n;
    }
}

/// 覆写整个文件（没有就建）。
pub fn writeAll(io: std.Io, path: []const u8, data: []const u8) !void {
    if (!is_linux) return std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });

    const fd = try openWrite(io, path, false);
    defer _ = linux.close(fd);
    try writeLoop(fd, data);
}

/// 追加（O_APPEND）。学习日志用它——比"读旧+拼新+写回"省一次全量读，
/// 也天然避免两个进程同时写时互相覆盖整份文件。
pub fn appendAll(io: std.Io, path: []const u8, data: []const u8) !void {
    if (!is_linux) {
        // 非 Linux 没有 O_APPEND 语义的封装，退回"读旧+写全"。
        const old = std.Io.Dir.cwd().readFileAlloc(io, path, std.heap.page_allocator, .limited(max_file_bytes)) catch |e| switch (e) {
            error.FileNotFound => try std.heap.page_allocator.alloc(u8, 0),
            else => return e,
        };
        defer std.heap.page_allocator.free(old);
        const merged = try std.heap.page_allocator.alloc(u8, old.len + data.len);
        defer std.heap.page_allocator.free(merged);
        @memcpy(merged[0..old.len], old);
        @memcpy(merged[old.len..], data);
        return std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = merged });
    }

    const fd = try openWrite(io, path, true);
    defer _ = linux.close(fd);
    try writeLoop(fd, data);
}

/// 是不是目录：`openat(O.DIRECTORY)` 能开就是。不碰 stat/statx。
pub fn isDir(io: std.Io, path: []const u8) bool {
    if (!is_linux) {
        const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
        return st.kind == .directory;
    }
    const p = posix.toPosixPath(path) catch return false;
    const rc = linux.openat(posix.AT.FDCWD, &p, .{ .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (posix.errno(rc) != .SUCCESS) return false;
    _ = linux.close(@intCast(rc));
    return true;
}

/// 递归建目录（逐级 mkdirat，已存在不算错）。
pub fn mkdirs(io: std.Io, path: []const u8) !void {
    if (!is_linux) return std.Io.Dir.cwd().createDirPath(io, path);

    var i: usize = 0;
    while (i <= path.len) : (i += 1) {
        if (i == path.len or path[i] == '/') {
            if (i == 0) continue;
            const seg = path[0..i];
            const p = try posix.toPosixPath(seg);
            const rc = linux.mkdirat(posix.AT.FDCWD, &p, 0o777);
            switch (posix.errno(rc)) {
                .SUCCESS, .EXIST => {},
                .NOENT => return error.FileNotFound,
                else => |e| return posix.unexpectedErrno(e),
            }
        }
    }
}

// ---------------- tests ----------------

test "readAll / writeAll / appendAll 往返" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(std.testing.io, &pb);
    const dir = pb[0..n];
    const path = try std.fs.path.join(a, &.{ dir, "x.tsv" });

    try writeAll(std.testing.io, path, "甲\n");
    try appendAll(std.testing.io, path, "乙\n");
    try appendAll(std.testing.io, path, "丙\n");

    const got = try readAll(std.testing.io, a, path, 1 << 20);
    try std.testing.expectEqualStrings("甲\n乙\n丙\n", got);

    var head: [4]u8 = undefined;
    const hn = try readHead(std.testing.io, path, &head);
    try std.testing.expectEqual(@as(usize, 4), hn);
    try std.testing.expectEqualStrings("甲\n乙\n"[0..4], &head);
}

test "isDir / mkdirs / 不存在的文件报 FileNotFound" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(std.testing.io, &pb);
    const dir = pb[0..n];

    try std.testing.expect(isDir(std.testing.io, dir));

    const deep = try std.fs.path.join(a, &.{ dir, "a", "b", "c" });
    try mkdirs(std.testing.io, deep);
    try std.testing.expect(isDir(std.testing.io, deep));
    try mkdirs(std.testing.io, deep); // 幂等

    const missing = try std.fs.path.join(a, &.{ dir, "nope.bin" });
    try std.testing.expect(!isDir(std.testing.io, missing));
    try std.testing.expectError(error.FileNotFound, readAll(std.testing.io, a, missing, 4096));
}
