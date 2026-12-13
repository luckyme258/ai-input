const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{
        .default_target = .{ .cpu_arch = .x86_64, .os_tag = .windows, .abi = .gnu },
    });
    const optimize = b.standardOptimizeOption(.{
        .preferred_optimize_mode = .ReleaseFast,
    });

    const engine_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const exe = b.addExecutable(.{
        .name = "aiime",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    exe.root_module.addImport("engine", engine_mod);
    b.installArtifact(exe);

    // 注意：0.17.1 的 Build 已经没有 `b.args` 字段了，run step 不再转发命令行参数。
    // 要带参数就直接跑 zig-out\bin\aiime.exe。
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    b.step("run", "运行 aiime").dependOn(&run_cmd.step);

    const tests = b.addTest(.{ .root_module = engine_mod });
    const run_tests = b.addRunArtifact(tests);
    b.step("test", "引擎单元测试").dependOn(&run_tests.step);
}
