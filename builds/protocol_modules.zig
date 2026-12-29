const std = @import("std");
const sanitizers = @import("sanitizers.zig");

/// Opt-in package exports. gRPC also enables the standalone Protobuf export.
pub const Features = struct {
    proto: bool,
    grpc: bool,

    pub fn configure(b: *std.Build) Features {
        const grpc = b.option(bool, "grpc", "Enable the optional native gRPC module") orelse false;
        const proto = b.option(bool, "proto", "Enable the optional standalone Protobuf module") orelse false;
        return .{ .proto = proto or grpc, .grpc = grpc };
    }
};

/// Optional packages and their independent test roots.
pub const Modules = struct {
    proto: *std.Build.Module,
    grpc: *std.Build.Module,
};

pub fn add_proto(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    enabled: bool,
) *std.Build.Module {
    const options: std.Build.Module.CreateOptions = .{
        .root_source_file = b.path("src/proto/root.zig"),
        .target = target,
        .optimize = optimize,
    };
    return if (enabled) b.addModule("uz.proto", options) else b.createModule(options);
}

pub fn add_grpc(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    core: *std.Build.Module,
    proto: *std.Build.Module,
    enabled: bool,
) *std.Build.Module {
    const options: std.Build.Module.CreateOptions = .{
        .root_source_file = b.path("src/grpc/root.zig"),
        .target = target,
        .optimize = optimize,
    };
    const grpc = if (enabled) b.addModule("uz.grpc", options) else b.createModule(options);
    grpc.addImport("uWebZockets", core);
    grpc.addImport("uz.proto", proto);
    return grpc;
}

pub fn add_examples(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    core: *std.Build.Module,
    features: Features,
    modules: Modules,
    recipes: *std.Build.Step,
) void {
    if (features.proto) {
        const codec = b.addExecutable(.{
            .name = "grpc_codec_bench",
            .root_module = b.createModule(.{
                .root_source_file = b.path("examples/grpc_codec_bench.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });
        codec.root_module.addImport("uz.proto", modules.proto);
        const install = b.addInstallArtifact(codec, .{});
        recipes.dependOn(&install.step);
        b.step("grpc-codec-bench", "Install the standalone Protobuf codec benchmark").dependOn(&install.step);
    }
    if (!features.grpc) return;
    const arena = b.addExecutable(.{
        .name = "grpc_httparena",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/grpc_httparena.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    arena.root_module.addImport("uWebZockets", core);
    arena.root_module.addImport("uz.proto", modules.proto);
    arena.root_module.addImport("uz.grpc", modules.grpc);
    const install = b.addInstallArtifact(arena, .{});
    recipes.dependOn(&install.step);
    b.step("grpc-httparena", "Install the native gRPC benchmark and interop server").dependOn(&install.step);
}

pub fn add_tests(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    sanitizer: sanitizers.Config,
    test_support: *std.Build.Module,
    proto: *std.Build.Module,
    filters: []const []const u8,
    unit: *std.Build.Step,
    full: *std.Build.Step,
    compile: *std.Build.Step,
) void {
    // Socket helpers and gRPC must share the same core module in the test.
    const grpc = add_grpc(b, target, optimize, test_support, proto, false);
    const cases = [_]Suite{
        .{ .name = "proto", .root = "tests/protocol-test/proto_tests.zig", .module = proto },
        .{ .name = "grpc", .root = "tests/protocol-test/grpc_tests.zig", .module = grpc },
    };
    for (cases) |suite| {
        const root = b.createModule(.{
            .root_source_file = b.path(suite.root),
            .target = target,
            .optimize = optimize,
        });
        root.addImport(b.fmt("uz.{s}", .{suite.name}), suite.module);
        if (suite.module == grpc) {
            root.addImport("test_support", test_support);
            root.addImport("uz.proto", proto);
            root.addAnonymousImport("skip", .{ .root_source_file = b.path("tests/skip.zig") });
        }
        sanitizer.attach(root);
        const tests = b.addTest(.{
            .name = b.fmt("{s}_tests", .{suite.name}),
            .root_module = root,
            .filters = filters,
        });
        const run = sanitizers.add_run_artifact(b, tests, sanitizer.run);
        b.step(b.fmt("test-{s}", .{suite.name}), b.fmt("Run {s} module tests", .{suite.name})).dependOn(&run.step);
        unit.dependOn(&run.step);
        full.dependOn(&run.step);
        compile.dependOn(&tests.step);
    }
}

const Suite = struct {
    name: []const u8,
    root: []const u8,
    module: *std.Build.Module,
};
