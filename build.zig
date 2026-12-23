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

    const web_server_module = b.createModule(.{
        .root_source_file = b.path("web/server.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "sqbyte", .module = module }},
    });
    const web_step = b.step("web", "Build sqbyte-web, the browser UI (needs bun)");
    web_step.dependOn(&b.addInstallArtifact(addWeb(b, target, optimize, strip, module), .{}).step);

    const unit_tests = b.addTest(.{ .root_module = module });
    const web_tests = b.addTest(.{ .root_module = web_server_module });
    const test_step = b.step("test", "Run all tests");
    test_step.dependOn(&b.addRunArtifact(unit_tests).step);
    test_step.dependOn(&b.addRunArtifact(web_tests).step);
}

/// web/ui を bun でビルドし、出来た index.html を埋め込んだ sqbyte-web を作る。
/// web ステップからだけ使うので、ほかのステップは bun なしでビルドできる
fn addWeb(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, strip: ?bool, sqbyte: *std.Build.Module) *std.Build.Step.Compile {
    const ui_directory = b.path("web/ui");
    const install = b.addSystemCommand(&.{ "bun", "install", "--frozen-lockfile" });
    install.setCwd(ui_directory);
    install.has_side_effects = true;
    const check = b.addSystemCommand(&.{ "bun", "run", "check" });
    check.setCwd(ui_directory);
    check.has_side_effects = true;
    check.step.dependOn(&install.step);
    const build_ui = b.addSystemCommand(&.{ "bun", "run", "vite", "build", "--emptyOutDir", "--outDir" });
    build_ui.setCwd(ui_directory);
    // 入力のファイルを並べる代わりに、毎回ビルドする
    build_ui.has_side_effects = true;
    build_ui.step.dependOn(&check.step);
    const ui_output = build_ui.addOutputDirectoryArg("dist");

    const page_files = b.addWriteFiles();
    _ = page_files.addCopyFile(ui_output.path(b, "index.html"), "index.html");
    const page = page_files.add("page.zig", "pub const html = @embedFile(\"index.html\");\n");

    return b.addExecutable(.{
        .name = "sqbyte-web",
        .root_module = b.createModule(.{
            .root_source_file = b.path("web/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .link_libc = true,
            .imports = &.{
                .{ .name = "sqbyte", .module = sqbyte },
                .{ .name = "page", .module = b.createModule(.{ .root_source_file = page }) },
            },
        }),
    });
}
