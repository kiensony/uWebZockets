const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const sql_enabled = b.option(bool, "sql", "Compile the optional SQL consumer") orelse false;
    const sqlite_enabled = b.option(bool, "sqlite", "Compile the optional SQLite consumer") orelse false;
    const sessions_enabled = b.option(bool, "sessions", "Compile the optional sealed-session consumer") orelse false;
    const jwt_enabled = b.option(bool, "jwt", "Compile the optional JWT consumer") orelse false;
    const exercise_sql = b.option(bool, "exercise-sql", "Reference SQL from the consumer") orelse true;
    const proto_only = b.option(bool, "proto", "Compile a standalone Protobuf consumer") orelse false;
    const uwebzockets = b.dependency("uwebzockets", .{
        .target = target,
        .optimize = optimize,
        .sql = sql_enabled,
        .sqlite = sqlite_enabled,
        .sessions = sessions_enabled,
        .jwt = jwt_enabled,
        .proto = proto_only,
    });

    const executable = b.addExecutable(.{
        .name = "package_consumer",
        .root_module = b.createModule(.{
            .root_source_file = b.path(if (proto_only) "proto_only.zig" else "main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    if (proto_only) {
        executable.root_module.addImport("uz.proto", uwebzockets.module("uz.proto"));
    } else {
        executable.root_module.addImport("uWebZockets", uwebzockets.module("uWebZockets"));
        const options = b.addOptions();
        options.addOption(bool, "exercise_sql", exercise_sql);
        options.addOption(bool, "sessions", sessions_enabled);
        options.addOption(bool, "jwt", jwt_enabled);
        options.addOption(bool, "sql", sql_enabled);
        executable.root_module.addOptions("consumer_options", options);
    }
    b.installArtifact(executable);

    const check = b.step("check", "Compile a downstream package consumer");
    check.dependOn(&executable.step);
}
