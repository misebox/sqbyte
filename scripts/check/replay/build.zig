const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const sqbyte = b.dependency("sqbyte", .{ .target = target, .optimize = optimize });
    const exe = b.addExecutable(.{
        .name = "replay",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/replay.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "sqbyte", .module = sqbyte.module("sqbyte") }},
        }),
    });
    b.installArtifact(exe);
}
