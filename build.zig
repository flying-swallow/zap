const std = @import("std");
const build_facilio = @import("facil.io/build.zig").build_facilio;

// Basically a wrapper around some common params that you would pass around to create tests (zig made them very verbose lately, unfortunately),
// save these to a struct so you don't have to pass the same params all the time.
const TestSystem = struct {
    b: *std.Build,
    zap_module: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    combine_test_step: *std.Build.Step,

    pub fn addTest(self: TestSystem, root_src: []const u8, test_name: []const u8) void {
        const tests_module = self.b.createModule(.{
            .root_source_file = self.b.path(root_src),
            .target = self.target,
            .optimize = self.optimize,
        });
        const tests = self.b.addTest(.{
            .name = self.b.fmt("{s}_tests", .{test_name}),
            .root_module = tests_module,
        });
        tests.root_module.addImport("zap", self.zap_module);

        const step = self.b.step(self.b.fmt("test-{s}", .{test_name}), self.b.fmt("Run {s} unit tests [REMOVE zig-cache!]", .{test_name}));
        self.addRunInstallToStep(tests, step);
    }

    fn addRunInstallToStep(self: TestSystem, tests: *std.Build.Step.Compile, step: *std.Build.Step) void {
        const run_tests = self.b.addRunArtifact(tests);
        const install_tests = self.b.addInstallArtifact(tests, .{});
        step.dependOn(&run_tests.step);
        step.dependOn(&install_tests.step);

        self.combine_test_step.dependOn(step);
    }
};

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    if (target.result.os.tag == .windows) {
        std.log.err("\x1b[31mPlatform Not Supported\x1b[0m\nCurrently, Facil.io and Zap are not compatible with Windows. Consider using Linux or Windows Subsystem for Linux (WSL) instead.\nFor more information, please see:\n- https://github.com/zigzap/zap#most-faq\n- https://facil.io/#forking-contributing-and-all-that-jazz\n", .{});
        std.process.exit(1);
    }
    // Standard release options allow the person running `zig build` to select
    // between Debug, ReleaseSafe, ReleaseFast, and ReleaseSmall.
    const optimize = b.standardOptimizeOption(.{});

    const use_openssl = b.option(bool, "openssl", "Use system-installed openssl for TLS support in zap") orelse blk: {
        // Alternatively, use an os env var to determine whether to build openssl support
        if (b.graph.environ_map.get("ZAP_USE_OPENSSL")) |val| {
            if (std.mem.eql(u8, val, "true")) break :blk true;
        }
        break :blk false;
    };

    // Which async backend drives the reactor: the vendored facil.io C library
    // (default, fully featured) or the in-progress native-Zig path built on zio.
    const backend = b.option(
        enum { facilio, native },
        "zap-backend",
        "Async backend: facilio (C, default) or native (zio)",
    ) orelse .facilio;

    // Expose the selected backend to zap source via `@import("build_options")`.
    const build_options = b.addOptions();
    build_options.addOption(@TypeOf(backend), "zap_backend", backend);

    const facilio = try build_facilio("facil.io", b, target, optimize, use_openssl);

    const mustache_dep = b.dependency("mustache", .{ .target = target, .optimize = optimize });

    const zap_module = b.addModule("zap", .{
        .root_source_file = b.path("src/zap.zig"),
        .target = target,
        .optimize = optimize,
    });
    // facil.io stays linked while the native backend is incomplete (request.zig
    // and friends still call into it). Once native is self-contained this becomes
    // conditional on `backend == .facilio`.
    zap_module.linkLibrary(facilio);
    zap_module.addImport("mustache", mustache_dep.module("mustache"));
    zap_module.addOptions("build_options", build_options);

    // The native backend's event loop / std.Io provider.
    if (backend == .native) {
        const zio_dep = b.dependency("zio", .{ .target = target, .optimize = optimize });
        zap_module.addImport("zio", zio_dep.module("zio"));
    }

    const all_step = b.step("all", "build all examples");

    // -- Docs
    const docs_obj = b.addObject(.{
        .name = "zap", // name doesn't seem to matter
        .root_module = zap_module,
    });
    const install_docs = b.addInstallDirectory(.{
        .install_dir = .prefix,
        .install_subdir = "zap", // will also be the main namespace in the docs
        .source_dir = docs_obj.getEmittedDocs(),
    });
    b.step("docs", "Build docs").dependOn(&install_docs.step);
    // --

    inline for ([_]struct {
        name: []const u8,
        src: []const u8,
    }{
        .{ .name = "app_basic", .src = "examples/app/basic.zig" },
        .{ .name = "app_auth", .src = "examples/app/auth.zig" },
        .{ .name = "app_errors", .src = "examples/app/errors.zig" },
        .{ .name = "hello", .src = "examples/hello/hello.zig" },
        .{ .name = "https", .src = "examples/https/https.zig" },
        .{ .name = "hello2", .src = "examples/hello2/hello2.zig" },
        .{ .name = "simple_router", .src = "examples/simple_router/simple_router.zig" },
        .{ .name = "routes", .src = "examples/routes/routes.zig" },
        .{ .name = "serve", .src = "examples/serve/serve.zig" },
        .{ .name = "hello_json", .src = "examples/hello_json/hello_json.zig" },
        .{ .name = "endpoint", .src = "examples/endpoint/main.zig" },
        .{ .name = "mustache", .src = "examples/mustache/mustache.zig" },
        .{ .name = "endpoint_auth", .src = "examples/endpoint_auth/endpoint_auth.zig" },
        .{ .name = "http_params", .src = "examples/http_params/http_params.zig" },
        .{ .name = "cookies", .src = "examples/cookies/cookies.zig" },
        .{ .name = "websockets", .src = "examples/websockets/websockets.zig" },
        .{ .name = "userpass_session", .src = "examples/userpass_session_auth/userpass_session_auth.zig" },
        .{ .name = "sendfile", .src = "examples/sendfile/sendfile.zig" },
        .{ .name = "middleware", .src = "examples/middleware/middleware.zig" },
        .{ .name = "middleware_with_endpoint", .src = "examples/middleware_with_endpoint/middleware_with_endpoint.zig" },
        .{ .name = "senderror", .src = "examples/senderror/senderror.zig" },
        .{ .name = "bindataformpost", .src = "examples/bindataformpost/bindataformpost.zig" },
        .{ .name = "accept", .src = "examples/accept/accept.zig" },
    }) |excfg| {
        const ex_name = excfg.name;
        const ex_src = excfg.src;

        const ex_build_desc = try std.fmt.allocPrint(
            b.allocator,
            "build the {s} example",
            .{ex_name},
        );
        const ex_run_stepname = try std.fmt.allocPrint(
            b.allocator,
            "run-{s}",
            .{ex_name},
        );
        const ex_run_stepdesc = try std.fmt.allocPrint(
            b.allocator,
            "run the {s} example",
            .{ex_name},
        );
        const example_run_step = b.step(ex_run_stepname, ex_run_stepdesc);
        const example_step = b.step(ex_name, ex_build_desc);

        const exe_mod = b.createModule(.{
            .root_source_file = b.path(ex_src),
            .target = target,
            .optimize = optimize,
        });

        var example = b.addExecutable(.{
            .name = ex_name,
            .root_module = exe_mod,
        });

        example.root_module.addImport("zap", zap_module);

        // const example_run = example.run();
        const example_run = b.addRunArtifact(example);
        example_run_step.dependOn(&example_run.step);

        // install the artifact - depending on the "example"
        const example_build_step = b.addInstallArtifact(example, .{});
        example_step.dependOn(&example_build_step.step);

        // ignore https in all because of required -Dopenssl=true
        // TODO: fix GH pipeline to take care of that
        // or: auto-provide openssl for https in build.zig
        if (!std.mem.eql(u8, ex_name, "https")) {
            all_step.dependOn(&example_build_step.step);
        }
    }

    //
    // TOOLS & TESTING
    //
    // n.b.: tests run in parallel, so we need all tests that use the network
    //       to run sequentially, since zap doesn't like to be started multiple
    //       times on different threads
    //
    // TODO: for some reason, tests aren't run more than once unless
    //       dependencies have changed.
    //       So, for now, we just force the exe to be built, so in order that
    //       we can call it again when needed.

    const test_step = b.step("test", "Run unit tests");
    const test_system = TestSystem{ .b = b, .zap_module = zap_module, .target = target, .optimize = optimize, .combine_test_step = test_step };
    // authentication tests
    test_system.addTest("src/tests/test_auth.zig", "auth");
    // mustache tests
    test_system.addTest("src/tests/test_mustache.zig", "mustache");
    // http paramters (qyery, body) tests
    test_system.addTest("src/tests/test_http_params.zig", "http_params");
    // http paramters (qyery, body) tests
    test_system.addTest("src/tests/test_sendfile.zig", "sendfile");
    test_system.addTest("src/tests/test_recvfile.zig", "recv");
    test_system.addTest("src/tests/test_recvfile_notype.zig", "recv_notype");
    // pure-Zig lifecycle / state-callback registry
    test_system.addTest("src/lifecycle.zig", "lifecycle");

    // native HTTP/1 parser, differentially tested against the vendored C parser.
    // Needs the C reference wrapper compiled in + the facil.io parser header on
    // the include path, so it can't use the generic TestSystem.addTest helper.
    {
        const http1_module = b.createModule(.{
            .root_source_file = b.path("src/http1.zig"),
            .target = target,
            .optimize = optimize,
        });
        const parser_test_module = b.createModule(.{
            .root_source_file = b.path("src/tests/test_http1_parser.zig"),
            .target = target,
            .optimize = optimize,
        });
        parser_test_module.addImport("http1", http1_module);
        parser_test_module.addCSourceFile(.{
            .file = b.path("src/tests/c/http1_ref.c"),
            .flags = &.{ "-std=c11", "-Wall" },
        });
        parser_test_module.addIncludePath(b.path("facil.io/lib/facil/http/parsers"));
        parser_test_module.link_libc = true;

        const parser_tests = b.addTest(.{
            .name = "http1_parser_tests",
            .root_module = parser_test_module,
        });
        const parser_step = b.step("test-http1-parser", "Run native HTTP/1 parser differential tests [REMOVE zig-cache!]");
        const run_parser = b.addRunArtifact(parser_tests);
        const install_parser = b.addInstallArtifact(parser_tests, .{});
        parser_step.dependOn(&run_parser.step);
        parser_step.dependOn(&install_parser.step);
        test_step.dependOn(parser_step);
    }

    // zio std.Io go/no-go spike: proves zio's `io` is a drop-in for the std.Io
    // surface zap already consumes (RwLock/Mutex/Timestamp/sleep). Standalone —
    // does not touch the facil.io C build. Run with: `zig build test-zio-io`.
    {
        const zio_dep = b.dependency("zio", .{ .target = target, .optimize = optimize });
        const spike_module = b.createModule(.{
            .root_source_file = b.path("src/tests/test_zio_io.zig"),
            .target = target,
            .optimize = optimize,
        });
        spike_module.addImport("zio", zio_dep.module("zio"));
        const spike_tests = b.addTest(.{
            .name = "zio_io_spike_tests",
            .root_module = spike_module,
        });
        const spike_step = b.step("test-zio-io", "Run the zio std.Io go/no-go spike");
        spike_step.dependOn(&b.addRunArtifact(spike_tests).step);
        spike_step.dependOn(&b.addInstallArtifact(spike_tests, .{}).step);
    }

    // Engine reactor state + the backend reactor hook (backend-agnostic; no zio).
    // Run: `zig build test-engine`.
    {
        const engine_module = b.createModule(.{
            .root_source_file = b.path("src/engine.zig"),
            .target = target,
            .optimize = optimize,
        });
        const engine_tests = b.addTest(.{
            .name = "engine_tests",
            .root_module = engine_module,
        });
        const engine_step = b.step("test-engine", "Run engine reactor/hook tests");
        engine_step.dependOn(&b.addRunArtifact(engine_tests).step);
        engine_step.dependOn(&b.addInstallArtifact(engine_tests, .{}).step);
        test_step.dependOn(engine_step);
    }

    // Native (zio) HTTP/1 server core: accept loop + http1.zig parser, with a
    // functional loopback test over a Unix socket. Run: `zig build test-zap-native-server`.
    {
        const zio_dep = b.dependency("zio", .{ .target = target, .optimize = optimize });
        const native_module = b.createModule(.{
            .root_source_file = b.path("src/native/server.zig"),
            .target = target,
            .optimize = optimize,
        });
        native_module.addImport("zio", zio_dep.module("zio"));
        native_module.addImport("http1", b.createModule(.{
            .root_source_file = b.path("src/http1.zig"),
            .target = target,
            .optimize = optimize,
        }));
        const native_tests = b.addTest(.{
            .name = "native_server_tests",
            .root_module = native_module,
        });
        const native_step = b.step("test-zap-native-server", "Run the native (zio) HTTP/1 server tests");
        native_step.dependOn(&b.addRunArtifact(native_tests).step);
        native_step.dependOn(&b.addInstallArtifact(native_tests, .{}).step);
    }
    // TODO: for some reason, tests aren't run more than once unless
    //       dependencies have changed.
    //       So, for now, we just force the exe to be built, so in order that
    //       we can call it again when needed.

    //
    // docserver
    const docserver_mod = b.createModule(.{
        .root_source_file = b.path("./tools/docserver.zig"),
        .target = target,
        .optimize = optimize,
    });
    const docserver_exe = b.addExecutable(.{
        .name = "docserver",
        .root_module = docserver_mod,
    });
    docserver_exe.root_module.addImport("zap", zap_module);
    var docserver_step = b.step("docserver", "Build docserver");
    const docserver_build_step = b.addInstallArtifact(docserver_exe, .{});
    docserver_step.dependOn(&docserver_build_step.step);
    docserver_step.dependOn(&install_docs.step);

    const docserver_run_step = b.step("run-docserver", "run the docserver");
    const docserver_run = b.addRunArtifact(docserver_exe);
    docserver_run.addPrefixedDirectoryArg("--docs=", docs_obj.getEmittedDocs());

    docserver_run_step.dependOn(&docserver_run.step);
    docserver_run_step.dependOn(docserver_step);

    all_step.dependOn(&docserver_build_step.step);

    //
    // announceybot
    //
    const announceybot_mod = b.createModule(.{
        .root_source_file = b.path("./tools/announceybot.zig"),
        .target = target,
        .optimize = optimize,
    });
    const announceybot_exe = b.addExecutable(.{
        .name = "announceybot",
        .root_module = announceybot_mod,
    });
    var announceybot_step = b.step("announceybot", "Build announceybot");
    const announceybot_build_step = b.addInstallArtifact(announceybot_exe, .{});
    announceybot_step.dependOn(&announceybot_build_step.step);
    all_step.dependOn(&announceybot_build_step.step);
}
