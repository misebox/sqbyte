const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Remove debug information and unwind tables");
    const unwind_tables: ?std.builtin.UnwindTables = if (strip orelse false) .none else null;
    const options = b.addOptions();
    options.addOption([]const u8, "version", @import("build.zig.zon").version);
    options.addOption(bool, "json", b.option(bool, "json", "Include the JSON functions (default: true)") orelse true);

    const module = b.addModule("sqbyte", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .unwind_tables = unwind_tables,
        .link_libc = true,
    });
    module.addOptions("build_options", options);

    const cli = b.addExecutable(.{
        .name = "sqbyte",
        .root_module = b.createModule(.{
            .root_source_file = b.path("cli/cli.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .unwind_tables = unwind_tables,
            .link_libc = true,
            .imports = &.{.{ .name = "sqbyte", .module = module }},
        }),
    });
    b.installArtifact(cli);

    for ([_]std.builtin.LinkMode{ .static, .dynamic }) |linkage| {
        const library = b.addLibrary(.{
            .name = "sqbyte",
            .linkage = linkage,
            .root_module = b.createModule(.{
                .root_source_file = b.path("c/c_api.zig"),
                .target = target,
                .optimize = optimize,
                .strip = strip,
                .unwind_tables = unwind_tables,
                .link_libc = true,
                .pic = true,
                .imports = &.{.{ .name = "sqbyte", .module = module }},
            }),
        });
        // C コンパイラーだけでリンクできるようにする
        if (linkage == .static) library.bundle_compiler_rt = true;
        library.installHeader(b.path("include/sqbyte.h"), "sqbyte.h");
        b.installArtifact(library);
    }

    // target などは c/c_api.zig のモジュールから受け継ぐ
    const wasm_module = b.createModule(.{ .root_source_file = b.path("src/root.zig") });
    wasm_module.addOptions("build_options", options);
    const wasm = b.addExecutable(.{
        .name = "sqbyte",
        .root_module = b.createModule(.{
            .root_source_file = b.path("c/c_api.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding }),
            .optimize = .small,
            .strip = true,
            .imports = &.{.{ .name = "sqbyte", .module = wasm_module }},
        }),
    });
    wasm.entry = .disabled;
    wasm.rdynamic = true;
    const wasm_step = b.step("wasm", "Build the WebAssembly module and its JavaScript wrapper");
    const wasm_directory: std.Build.InstallDir = .{ .custom = "wasm" };
    wasm_step.dependOn(&b.addInstallArtifact(wasm, .{ .dest_dir = .{ .override = wasm_directory } }).step);
    wasm_step.dependOn(&b.addInstallFileWithDir(b.path("wasm/sqbyte.js"), wasm_directory, "sqbyte.js").step);

    const unit_tests = b.addTest(.{ .root_module = module });
    const test_step = b.step("test", "Run all tests");
    test_step.dependOn(&b.addRunArtifact(unit_tests).step);
}
