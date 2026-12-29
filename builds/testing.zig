const std = @import("std");
const protocol_modules = @import("protocol_modules.zig");
const sanitizers = @import("sanitizers.zig");
const sql = @import("sql.zig");
const vendor = @import("vendor/root.zig");

/// Handles for the `test` and `test-compile` steps.
pub const Steps = struct {
    test_step: *std.Build.Step,
    test_compile: *std.Build.Step,
};

/// Optional native test and object probes.
pub const Features = struct {
    auth: bool,
    trace: bool,
    s3: bool,
    cache: bool,
    mcp: bool,
};

pub fn inject(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    module: *std.Build.Module,
    library: *std.Build.Step.Compile,
    archive_check: ?*std.Build.Step.Run,
    dependencies: vendor.Artifacts,
    sanitizer: sanitizers.Config,
    tachyon: *std.Build.Module,
    xev: *std.Build.Module,
    sql_config: sql.Config,
    protocol_packages: protocol_modules.Modules,
    features: Features,
) Steps {
    add_compliance_server(
        b,
        "h1spec",
        "tests/h1spec/main.zig",
        "Run the h1spec compliance server",
        target,
        optimize,
        module,
        sanitizer,
    );
    add_compliance_server(
        b,
        "autobahn",
        "tests/autobahn/main.zig",
        "Run the Autobahn compliance server",
        target,
        optimize,
        module,
        sanitizer,
    );

    const http2_module = b.createModule(.{
        .root_source_file = b.path("src/http2/connection.zig"),
        .target = target,
        .optimize = optimize,
    });
    const http2_hpack_module = b.createModule(.{
        .root_source_file = b.path("src/http2/hpack.zig"),
        .target = target,
        .optimize = optimize,
    });
    const test_support = b.createModule(.{
        .root_source_file = b.path("src/test_support.zig"),
        .target = target,
        .optimize = optimize,
    });
    test_support.addImport("c", dependencies.c_module);
    test_support.addImport("xev", xev);
    test_support.addImport("tachyon", tachyon);
    test_support.addImport("uz.proto", protocol_packages.proto);
    sql_config.attach(test_support);
    test_support.linkLibrary(library);
    dependencies.link(test_support);
    if (features.cache) add_allocation_probe(b, target, sql_config.options_module, "cache");
    if (features.mcp) add_allocation_probe(b, target, sql_config.options_module, "mcp");
    if (features.s3) {
        // Keep application startup, TLS allocation and the test runner out of
        // the object inspected for accidental request-path allocator references.
        const codecs = b.createModule(.{
            .root_source_file = b.path("src/fuzz_support.zig"),
            .target = target,
            .optimize = .fast,
        });
        codecs.addImport("c", dependencies.c_module);
        sql_config.attach(codecs);
        const probe = b.createModule(.{
            .root_source_file = b.path("tests/s3-test/codec_probe.zig"),
            .target = target,
            .optimize = .fast,
            .strip = false,
        });
        probe.addImport("codecs", codecs);
        const object = b.addObject(.{ .name = "s3_codecs", .root_module = probe });
        const check = b.addSystemCommand(&.{"sh"});
        check.addFileArg(b.path("scripts/check_s3_allocations.sh"));
        check.addFileArg(object.getEmittedBin());
        b.step("s3-allocations", "Inspect the S3 codec object for allocation paths").dependOn(&check.step);
    }

    const test_module = b.createModule(.{
        .root_source_file = b.path("tests/main.zig"),
        .target = target,
        .optimize = optimize,
        .sanitize_c = if (sanitizer.sanitize) .full else null,
        .omit_frame_pointer = if (sanitizer.instrument_c) false else null,
    });
    // Sanitizer runs set `use_sigaltstack=0` in the run environment: ASan
    // installs an alternate signal stack per thread and unmaps whichever stack
    // it finds on thread teardown, while Zig's TLS-backed stack is not page
    // aligned. Leak detection and halt-on-error stay enabled.
    const test_options = b.addOptions();
    test_options.addOption(bool, "sanitize", sanitizer.sanitize);
    test_options.addOption(bool, "memory_sanitize", sanitizer.memory_sanitize);
    test_module.addOptions("test_options", test_options);
    sql_config.attach(test_module);
    test_module.addImport("c", dependencies.c_module);
    test_module.addImport("xev", xev);
    test_module.addImport("tachyon", tachyon);
    test_module.addImport("http2", http2_module);
    test_module.addImport("http2_hpack", http2_hpack_module);
    test_module.addImport("test_support", test_support);
    test_module.addImport("uz.proto", protocol_packages.proto);
    if (features.auth) {
        const auth_routes = b.createModule(.{
            .root_source_file = b.path("examples/auth_routes.zig"),
            .target = target,
            .optimize = optimize,
        });
        auth_routes.addImport("uWebZockets", test_support);
        test_module.addImport("auth_routes", auth_routes);
    }
    if (sql_config.enabled) {
        const arena_module = b.createModule(.{
            .root_source_file = b.path("examples/sql_httparena.zig"),
            .target = target,
            .optimize = optimize,
        });
        arena_module.addImport("uWebZockets", test_support);
        test_module.addImport("sql_httparena", arena_module);
        const postgres_module = b.createModule(.{
            .root_source_file = b.path("examples/sql_postgres.zig"),
            .target = target,
            .optimize = optimize,
        });
        postgres_module.addImport("uWebZockets", test_support);
        test_module.addImport("sql_postgres", postgres_module);
    }
    sanitizer.attach(test_module);

    const test_filter = b.option([]const u8, "test-filter", "Select centralized tests by name");
    const test_filters: []const []const u8 = if (test_filter) |filter|
        b.allocator.dupe([]const u8, &.{filter}) catch @panic("out of memory")
    else
        &.{};
    const centralized_tests = b.addTest(.{
        .root_module = test_module,
        .filters = test_filters,
    });
    const run_tests = sanitizers.add_run_artifact(b, centralized_tests, sanitizer.run);
    // Each disposable database needs its own run, even if the same test
    // binary previously skipped PostgreSQL because no fixture was present.
    if (sql_config.enabled and b.graph.environ_map.get("UWZ_SQL_TEST_PASSWORD") != null) {
        run_tests.has_side_effects = true;
    }
    // Run artifacts do not include inherited environment in their cache key.
    // A previous backend or shorter duration cannot prove a fresh trial.
    for ([_][]const u8{
        "UWZ_RUNTIME_MATRIX",
        "UWZ_RUNTIME_BACKEND",
        "UWZ_RUNTIME_POLICY",
        "UWZ_SOAK_SECONDS",
        "UWZ_GRO_BACKEND",
        "UWZ_UDP_WAKE_BACKEND",
    }) |name| {
        if (b.graph.environ_map.get(name) != null) run_tests.has_side_effects = true;
    }
    const unit_test_step = b.step("test-unit", "Run centralized Zig tests");
    unit_test_step.dependOn(&run_tests.step);
    if (archive_check) |check| unit_test_step.dependOn(&check.step);
    if (features.trace) {
        const step = b.step("observability-fuzz", "Fuzz W3C context, attribute encoding and OTLP responses");
        // Give each boundary its own full Smith iteration budget.
        for ([_][]const u8{ "fuzz: trace context", "fuzz: OTLP" }, 0..) |filter, index| {
            const tests = b.addTest(.{
                .name = if (index == 0) "trace_smith" else "otlp_smith",
                .root_module = test_module,
                .filters = &.{filter},
            });
            step.dependOn(&sanitizers.add_run_artifact(b, tests, sanitizer.run).step);
        }
    }
    if (sql_config.sqlite_enabled) {
        const sqlite_fuzz_tests = b.addTest(.{
            .root_module = test_module,
            .filters = &.{"fuzz: SQLite bound value decoding preserves bytes, integers and NULL"},
        });
        const run_sqlite_fuzz = sanitizers.add_run_artifact(b, sqlite_fuzz_tests, sanitizer.run);
        b.step("sqlite-fuzz", "Fuzz optional SQLite bound-value decoding").dependOn(&run_sqlite_fuzz.step);
    }

    const test_step = b.step("test", "Run tests");
    const ws_graph = b.addSystemCommand(&.{"sh"});
    ws_graph.addFileArg(b.path("tests/ws-test/no_direct_zslay_graph.sh"));
    test_step.dependOn(&ws_graph.step);
    test_step.dependOn(&run_tests.step);
    if (archive_check) |check| test_step.dependOn(&check.step);
    const test_compile_step = b.step("test-compile", "Compile tests without running them");
    test_compile_step.dependOn(&centralized_tests.step);
    if (target.result.os.tag == .windows) {
        add_iocp_accept_error(b, target, optimize, xev, test_step, test_compile_step);
    }
    if (archive_check) |check| test_compile_step.dependOn(&check.step);
    protocol_modules.add_tests(b, target, optimize, sanitizer, test_support, protocol_packages.proto, test_filters, unit_test_step, test_step, test_compile_step);
    const protocol_import_check = b.addSystemCommand(&.{"sh"});
    protocol_import_check.addFileArg(b.path("scripts/check_protocol_imports.sh"));
    protocol_import_check.addFileArg(.zig_exe);
    b.step("check-protocol-imports", "Check the optional protocol dependency direction").dependOn(&protocol_import_check.step);
    const template_checks = add_template_rejections(b, target, optimize);
    test_step.dependOn(template_checks);
    unit_test_step.dependOn(template_checks);
    test_compile_step.dependOn(template_checks);

    const mixed = b.createModule(.{
        .root_source_file = b.path("tests/c_api/mixed.zig"),
        .target = target,
        .optimize = optimize,
    });
    mixed.addImport("tachyon", tachyon);
    mixed.linkLibrary(library);
    dependencies.link(mixed);
    sanitizer.attach(mixed);
    const consumer = b.addExecutable(.{ .name = "mixed_consumer", .root_module = mixed });
    const run_mixed = sanitizers.add_run_artifact(b, consumer, sanitizer.run);
    b.step("test-mixed", "Link Zig Tachyon with the C archive").dependOn(&run_mixed.step);
    test_step.dependOn(&run_mixed.step);
    test_compile_step.dependOn(&consumer.step);

    add_autobahn_verify(b, target, optimize, test_step, test_compile_step);
    add_c_api_smoke(
        b,
        target,
        optimize,
        library,
        dependencies,
        sanitizer,
        test_step,
        test_compile_step,
    );
    add_cpp_header_check(b, target, optimize, test_step, test_compile_step);
    add_msan_smoke(b, target, optimize, library, dependencies, sanitizer);
    return .{ .test_step = test_step, .test_compile = test_compile_step };
}

/// A template that must fail semantic analysis with a specific diagnostic.
const TemplateRejection = struct {
    source: []const u8,
    diagnostic: []const u8,
};

// An immediate AcceptEx rejection logs at error level. Isolate that case
// so all centralized tests keep the normal fail-on-error-log behavior.
fn add_iocp_accept_error(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    xev: *std.Build.Module,
    test_step: *std.Build.Step,
    compile_step: *std.Build.Step,
) void {
    const probe = b.createModule(.{
        .root_source_file = b.path("tests/core-test/iocp_accept_error.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    probe.addImport("xev", xev);
    vendor.add_platform_libraries(probe, target);
    const exe = b.addExecutable(.{ .name = "iocp_accept_error", .root_module = probe });
    const run = b.addRunArtifact(exe);
    run.has_side_effects = true;
    test_step.dependOn(&run.step);
    compile_step.dependOn(&exe.step);
    b.step("iocp-accept-error", "Check immediate AcceptEx failure and socket retirement").dependOn(&run.step);
}

fn add_template_rejections(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) *std.Build.Step {
    const check = b.step("test-template-compile-errors", "Reject invalid HTML templates and model fields");
    const template = b.createModule(.{
        .root_source_file = b.path("src/template/engine.zig"),
        .target = target,
        .optimize = optimize,
    });
    const cases = [_]TemplateRejection{
        .{ .source = "{{ missing }}", .diagnostic = "unknown model field 'missing'" },
        .{ .source = "{{ for item in items }}{{ item.missing }}{{ end }}", .diagnostic = "unknown model field 'missing'" },
        .{ .source = "{{ if visible }}{{ missing }}{{ end }}", .diagnostic = "unknown model field 'missing'" },
        .{ .source = "{{ visible }}", .diagnostic = "field must be a byte string or integer" },
        .{ .source = "{{ if text }}{{ end }}", .diagnostic = "if path must resolve to a bool" },
        .{ .source = "{{ for item in visible }}{{ end }}", .diagnostic = "for path must resolve to an array or slice" },
        .{ .source = "{{ text", .diagnostic = "unclosed directive" },
        .{ .source = "{{ if visible }}", .diagnostic = "unclosed block" },
        .{ .source = "{{ if visible }}<b>{{ end }}</b>", .diagnostic = "block crosses an HTML element boundary" },
        .{ .source = "<p title=\"{{ text }}\">x</p>", .diagnostic = "directive or end of source inside HTML attribute" },
        .{ .source = "<!-- {{ text }} -->", .diagnostic = "directive or end of source inside HTML comment" },
        .{ .source = "<title>{{ text }}</title>", .diagnostic = "title must contain only static text" },
        .{ .source = "<script>{{ text }}</script>", .diagnostic = "unsupported raw-text or foreign HTML element" },
        .{ .source = "<svg>{{ text }}</svg>", .diagnostic = "unsupported raw-text or foreign HTML element" },
    };
    for (cases, 0..) |case, index| {
        const options = b.addOptions();
        options.addOption([]const u8, "source", case.source);
        const fixture = b.createModule(.{
            .root_source_file = b.path("tests/http-test/template_rejection.zig"),
            .target = target,
            .optimize = optimize,
        });
        fixture.addImport("template", template);
        fixture.addOptions("template_options", options);
        const compile = b.addObject(.{ .name = b.fmt("template-rejection-{d}", .{index}), .root_module = fixture });
        compile.expect_errors = .{ .contains = b.fmt("error: template: {s}", .{case.diagnostic}) };
        check.dependOn(&compile.step);
    }
    return check;
}

fn add_compliance_server(
    b: *std.Build,
    step_name: []const u8,
    source: []const u8,
    description: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    module: *std.Build.Module,
    sanitizer: sanitizers.Config,
) void {
    const artifact_name = if (std.mem.eql(u8, step_name, "autobahn")) "autobahn_server" else step_name;
    const executable = b.addExecutable(.{
        .name = artifact_name,
        .root_module = b.createModule(.{
            .root_source_file = b.path(source),
            .target = target,
            .optimize = optimize,
        }),
    });
    executable.root_module.addImport("uWebZockets", module);
    b.installArtifact(executable);
    const run = sanitizers.add_run_artifact(b, executable, sanitizer.run);
    b.step(step_name, description).dependOn(&run.step);
}

fn add_autobahn_verify(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    test_step: *std.Build.Step,
    test_compile_step: *std.Build.Step,
) void {
    const executable_module = b.createModule(.{
        .root_source_file = b.path("tests/autobahn/verify_report.zig"),
        .target = target,
        .optimize = optimize,
    });
    const executable = b.addExecutable(.{
        .name = "autobahn_verify",
        .root_module = executable_module,
    });
    const install = b.addInstallArtifact(executable, .{});
    b.step("autobahn-verify", "Build the Autobahn report verifier").dependOn(&install.step);

    const test_module = b.createModule(.{
        .root_source_file = b.path("tests/autobahn/verify_report.zig"),
        .target = target,
        .optimize = optimize,
    });
    const tests = b.addTest(.{ .root_module = test_module });
    const run_tests = b.addRunArtifact(tests);
    test_step.dependOn(&run_tests.step);
    test_compile_step.dependOn(&tests.step);
}

fn add_c_api_smoke(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    library: *std.Build.Step.Compile,
    dependencies: vendor.Artifacts,
    sanitizer: sanitizers.Config,
    test_step: *std.Build.Step,
    test_compile_step: *std.Build.Step,
) void {
    const c_api_module = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .link_libcpp = true,
        .sanitize_c = if (sanitizer.sanitize) .full else null,
        .omit_frame_pointer = if (sanitizer.instrument_c) false else null,
    });
    c_api_module.addIncludePath(b.path("include"));
    c_api_module.addCSourceFile(.{
        .file = b.path("tests/c_api/smoke.c"),
        .flags = if (sanitizer.sanitize)
            &.{
                "-std=c11",
                "-Wall",
                "-Wextra",
                "-Werror",
                "-pedantic",
                "-fsanitize=address",
                "-fsanitize=undefined",
                "-fno-sanitize-recover=undefined",
                "-fno-omit-frame-pointer",
            }
        else
            &.{ "-std=c11", "-Wall", "-Wextra", "-Werror", "-pedantic" },
    });
    c_api_module.linkLibrary(library);
    dependencies.link(c_api_module);
    if (sanitizer.sanitize) sanitizer.attach(c_api_module);

    const executable = b.addExecutable(.{ .name = "c_api_smoke", .root_module = c_api_module });
    const run = sanitizers.add_run_artifact(b, executable, sanitizer.run);
    test_step.dependOn(&run.step);
    test_compile_step.dependOn(&executable.step);
}

fn add_cpp_header_check(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    test_step: *std.Build.Step,
    test_compile_step: *std.Build.Step,
) void {
    const module = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libcpp = true,
    });
    module.addIncludePath(b.path("include"));
    module.addCSourceFile(.{
        .file = b.path("tests/c_api/header_cpp.cc"),
        .flags = &.{ "-std=c++17", "-Wall", "-Wextra", "-Werror", "-pedantic" },
    });
    const object = b.addObject(.{ .name = "c_api_header_cpp", .root_module = module });
    test_step.dependOn(&object.step);
    test_compile_step.dependOn(&object.step);
}

fn add_msan_smoke(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    library: *std.Build.Step.Compile,
    dependencies: vendor.Artifacts,
    sanitizer: sanitizers.Config,
) void {
    const msan_step = b.step("msan", "Run the fully instrumented C/C++ dependency boundary smoke test");
    if (!sanitizer.memory_sanitize) {
        msan_step.dependOn(&b.addFail("msan requires -Dmemory-sanitize=true").step);
        return;
    }

    const module = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .link_libcpp = true,
        .pic = true,
        .omit_frame_pointer = false,
    });
    dependencies.add_includes(module);
    module.addCSourceFile(.{
        .file = b.path("tests/sanitizers/msan_smoke.c"),
        .flags = &.{
            "-std=c11",
            "-Wall",
            "-Wextra",
            "-Werror",
            "-fsanitize=memory",
            "-fsanitize-memory-track-origins",
            "-fno-omit-frame-pointer",
            "-fPIE",
        },
    });
    dependencies.link(module);
    sanitizer.attach(module);
    const executable = b.addExecutable(.{ .name = "msan_smoke", .root_module = module });
    executable.pie = true;
    executable.step.dependOn(&library.step);
    const run = sanitizers.add_run_artifact(b, executable, .{
        .enabled = false,
        .dynamic_linker = null,
        .library_path = "",
        .shared_object = "",
    });
    msan_step.dependOn(&run.step);
}

fn add_allocation_probe(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    options: *std.Build.Module,
    comptime feature: []const u8,
) void {
    const support = b.createModule(.{
        .root_source_file = b.path("src/test_support.zig"),
        .target = target,
        .optimize = .fast,
    });
    support.addImport("module_options", options);
    const probe = b.createModule(.{
        .root_source_file = b.path("tests/" ++ feature ++ "-test/allocation_probe.zig"),
        .target = target,
        .optimize = .fast,
        .strip = false,
    });
    probe.addImport("support", support);
    const object = b.addObject(.{ .name = feature ++ "_operations", .root_module = probe });
    const check = b.addSystemCommand(&.{"sh"});
    check.addFileArg(b.path("scripts/check_" ++ feature ++ "_allocations.sh"));
    check.addFileArg(object.getEmittedBin());
    b.step(feature ++ "-allocations", "Inspect the " ++ feature ++ " object for allocation paths").dependOn(&check.step);
}
