const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const Linkage = enum { static, dynamic, both };
    const linkage = b.option(Linkage, "linkage", "Library linkage: static, dynamic, or both") orelse .static;
    const is_windows = target.result.os.tag == .windows;

    const zmd_mod = b.addModule("zmd", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const lib_step = b.step("lib", "Build libzmd C-ABI library");
    const build_static = linkage == .static or linkage == .both;
    const build_dynamic = linkage == .dynamic or linkage == .both;

    var static_lib_for_test: ?*std.Build.Step.Compile = null;

    if (build_static) {
        const mod = b.createModule(.{
            .root_source_file = b.path("src/c_api.zig"),
            .target = target,
            .optimize = optimize,
            .pic = true,
        });
        const lib = b.addLibrary(.{
            .name = if (is_windows and linkage == .both) "zmd_static" else "zmd",
            .linkage = .static,
            .root_module = mod,
        });
        lib.installHeader(b.path("include/zmd.h"), "zmd.h");
        const inst = b.addInstallArtifact(lib, .{});
        lib_step.dependOn(&inst.step);
        b.getInstallStep().dependOn(&inst.step);
        static_lib_for_test = lib;
    }

    if (build_dynamic) {
        const mod = b.createModule(.{
            .root_source_file = b.path("src/c_api.zig"),
            .target = target,
            .optimize = optimize,
            .pic = true,
            .link_libc = true,
        });
        const lib = b.addLibrary(.{
            .name = "zmd",
            .linkage = .dynamic,
            .root_module = mod,
        });
        if (!build_static) lib.installHeader(b.path("include/zmd.h"), "zmd.h");
        const inst = b.addInstallArtifact(lib, .{});
        lib_step.dependOn(&inst.step);
        b.getInstallStep().dependOn(&inst.step);
    }

    // Unit tests + C-ABI test
    const test_step = b.step("test", "Run unit tests and C-ABI integration test");
    {
        const t_mod = b.createModule(.{
            .root_source_file = b.path("tests/unit_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zmd", .module = zmd_mod }},
        });
        const t = b.addTest(.{ .root_module = t_mod });
        test_step.dependOn(&b.addRunArtifact(t).step);

        const c_api_unit_mod = b.createModule(.{
            .root_source_file = b.path("src/c_api.zig"),
            .target = target,
            .optimize = optimize,
        });
        const c_api_unit_t = b.addTest(.{ .root_module = c_api_unit_mod });
        test_step.dependOn(&b.addRunArtifact(c_api_unit_t).step);
    }

    // Official CommonMark 0.31.2 Conformance Suite runner (652 cases)
    const spec_step = b.step("test-spec", "Run official CommonMark 0.31.2 spec.json suite (652 tests)");
    {
        const spec_exe = b.addExecutable(.{
            .name = "commonmark_spec_runner",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/commonmark_spec_test.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "zmd", .module = zmd_mod }},
            }),
        });
        spec_step.dependOn(&b.addRunArtifact(spec_exe).step);
    }

    // C-ABI integration test (-Wall -Wextra -Werror)
    const c_test_step = b.step("test-c", "Run C-ABI integration test");
    const c_static = static_lib_for_test orelse blk: {
        const mod = b.createModule(.{
            .root_source_file = b.path("src/c_api.zig"),
            .target = target,
            .optimize = optimize,
            .pic = true,
        });
        break :blk b.addLibrary(.{
            .name = "zmd",
            .linkage = .static,
            .root_module = mod,
        });
    };
    const c_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    c_mod.addCSourceFile(.{
        .file = b.path("tests/c_abi_test.c"),
        .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Wpedantic", "-Werror" },
    });
    c_mod.addIncludePath(b.path("include"));
    const c_exe = b.addExecutable(.{
        .name = "zmd_c_abi_test",
        .root_module = c_mod,
    });
    c_exe.root_module.linkLibrary(c_static);
    const run_c = b.addRunArtifact(c_exe);
    c_test_step.dependOn(&run_c.step);
    test_step.dependOn(&run_c.step);
}
