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

    // --- C ABI：aiime.dll，给 WPF 壳的试打页 P/Invoke ---
    // 不链 libc：DLL 只依赖 kernel32/ntdll，目标机不需要 VC++ 运行库，
    // 这是"绿色单文件"的前提。
    const capi_mod = b.createModule(.{
        .root_source_file = b.path("src/capi.zig"),
        .target = target,
        .optimize = optimize,
    });
    capi_mod.addImport("engine", engine_mod);

    const dll = b.addLibrary(.{
        .name = "aiime",
        .root_module = capi_mod,
        .linkage = .dynamic,
    });
    b.installArtifact(dll);

    // 一个 test step 只能建一次，两个模块的测试都挂到它上面。
    const tests = b.addTest(.{ .root_module = engine_mod });
    const capi_tests = b.addTest(.{ .root_module = capi_mod });
    const test_step = b.step("test", "引擎 + C ABI 单元测试");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    test_step.dependOn(&b.addRunArtifact(capi_tests).step);

    // --- A2 验收用例（P2 格图 + 束搜索）---
    // 与 test 分开：P2 完成前 `zig build gate` 预期失败（当前 2 红 2 绿），
    // 这样主测试保持全绿，验收判据又能被执行。
    const gate_mod = b.createModule(.{
        .root_source_file = b.path("src/a2_gate.zig"),
        .target = target,
        .optimize = optimize,
    });
    gate_mod.addImport("engine", engine_mod);

    const gate_tests = b.addTest(.{ .root_module = gate_mod });
    const gate_step = b.step("gate", "A2 验收用例（P2 未完成时预期红）");
    gate_step.dependOn(&b.addRunArtifact(gate_tests).step);
}
