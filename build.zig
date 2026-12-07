const std = @import("std");

// Although this function looks imperative, it does not perform the build
// directly and instead it mutates the build graph (`b`) that will be then
// executed by an external runner. The functions in `std.Build` implement a DSL
// for defining build steps and express dependencies between them, allowing the
// build runner to parallelize the build automatically (and the cache system to
// know when a step doesn't need to be re-run).
pub fn build(b: *std.Build) void {
    // Standard target options allow the person running `zig build` to choose
    // what target to build for. Here we do not override the defaults, which
    // means any target is allowed, and the default is native. Other options
    // for restricting supported target set are available.
    const target = b.standardTargetOptions(.{});
    if (target.result.cpu.arch != .x86_64 or target.result.os.tag != .linux or target.result.abi != .gnu) {
        @panic("native TLS is currently supported only for x86_64-linux-gnu");
    }
    // Standard optimization options allow the person running `zig build` to select
    // between Debug, ReleaseSafe, ReleaseFast, and ReleaseSmall. Here we do not
    // set a preferred release mode, allowing the user to decide how to optimize.
    const optimize = b.standardOptimizeOption(.{});
    const mcp_dep = b.dependency("mcp", .{ .target = target, .optimize = optimize });
    const enable_http2 = b.option(bool, "http2", "Build the opt-in nghttp2 HTTP/2 adapter and tests") orelse false;
    const openssl_dep = b.dependency("openssl", .{});
    const openssl_source = openssl_dep.path("openssl-3.5.10");
    const openssl_build = b.addSystemCommand(&.{ "sh", "-c" });
    openssl_build.addArg(
        \\set -eu
        \\cp -R "$1" "$2/source"
        \\cd "$2/source"
        \\perl Configure linux-x86_64 no-shared no-tests no-apps
        \\make -j2 build_libs
    );
    openssl_build.addArg("zoda-openssl");
    openssl_build.addDirectoryArg(openssl_source);
    const openssl_output = openssl_build.addOutputDirectoryArg("openssl-build");
    const openssl_step = b.step("openssl", "Build pinned OpenSSL 3.5.10 static libraries");
    openssl_step.dependOn(&openssl_build.step);
    const tls_test_options = b.addOptions();
    tls_test_options.addOptionPath("certificate_file", openssl_source.path(b, "demos/guide/servercert.pem"));
    tls_test_options.addOptionPath("private_key_file", openssl_source.path(b, "demos/guide/serverkey.pem"));
    tls_test_options.addOptionPath("mismatched_key_file", openssl_source.path(b, "demos/guide/rootkey.pem"));
    // It's also possible to define more custom flags to toggle optional features
    // of this build script using `b.option()`. All defined flags (including
    // target and optimize options) will be listed when running `zig build --help`
    // in this directory.

    // This creates a module, which represents a collection of source files alongside
    // some compilation options, such as optimization mode and linked system libraries.
    // Zig modules are the preferred way of making Zig code available to consumers.
    // addModule defines a module that we intend to make available for importing
    // to our consumers. We must give it a name because a Zig package can expose
    // multiple modules and consumers will need to be able to specify which
    // module they want to access.
    const mod = b.addModule("zoda", .{
        // The root source file is the "entry point" of this module. Users of
        // this module will only be able to access public declarations contained
        // in this file, which means that if you have declarations that you
        // intend to expose to consumers that were defined in other files part
        // of this module, you will have to make sure to re-export them from
        // the root file.
        .root_source_file = b.path("src/root.zig"),
        // Later on we'll use this module as the root module of a test executable
        // which requires us to specify a target.
        .target = target,
    });
    mod.link_libc = true;
    mod.addOptions("tls_test_options", tls_test_options);
    mod.addIncludePath(openssl_output.path(b, "source/include"));
    mod.addCSourceFile(.{ .file = b.path("src/tls_openssl.c"), .flags = &.{} });
    mod.addObjectFile(openssl_output.path(b, "source/libssl.a"));
    mod.addObjectFile(openssl_output.path(b, "source/libcrypto.a"));

    if (enable_http2) {
        const nghttp2_dep = b.lazyDependency("nghttp2", .{}) orelse return;

        const http2_mod = b.addModule("zoda-http2", .{
            .root_source_file = b.path("src/http2_transport.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zoda", .module = mod }},
        });
        http2_mod.link_libc = true;
        // A distinct options instance: the same generated file cannot root two
        // modules in one compilation (the zoda dependency already has one).
        const http2_tls_options = b.addOptions();
        http2_tls_options.addOptionPath("certificate_file", openssl_source.path(b, "demos/guide/servercert.pem"));
        http2_tls_options.addOptionPath("private_key_file", openssl_source.path(b, "demos/guide/serverkey.pem"));
        http2_mod.addOptions("tls_test_options", http2_tls_options);
        http2_mod.addIncludePath(b.path("src/nghttp2_version"));
        http2_mod.addIncludePath(nghttp2_dep.path("nghttp2-5c7df8fa815ac1004d9ecb9d1f7595c4d37f46e1/lib/includes"));
        http2_mod.addCSourceFile(.{ .file = b.path("src/http2_nghttp2.c"), .flags = &.{} });
        http2_mod.addCSourceFile(.{ .file = b.path("src/http2_tls_openssl.c"), .flags = &.{} });
        http2_mod.addIncludePath(openssl_output.path(b, "source/include"));
        http2_mod.addObjectFile(openssl_output.path(b, "source/libssl.a"));
        http2_mod.addObjectFile(openssl_output.path(b, "source/libcrypto.a"));
        const nghttp2_c_flags: []const []const u8 = if (target.result.os.tag == .linux)
            &.{
                "-DBUILDING_NGHTTP2",
                "-DNGHTTP2_STATICLIB",
                "-DHAVE_ARPA_INET_H",
                "-DHAVE_NETINET_IN_H",
                "-DHAVE_CLOCK_GETTIME",
                "-DHAVE_DECL_CLOCK_MONOTONIC",
            }
        else
            &.{ "-DBUILDING_NGHTTP2", "-DNGHTTP2_STATICLIB" };
        http2_mod.addCSourceFiles(.{
            .root = nghttp2_dep.path("nghttp2-5c7df8fa815ac1004d9ecb9d1f7595c4d37f46e1/lib"),
            .files = &.{
                "nghttp2_pq.c",         "nghttp2_map.c",             "nghttp2_queue.c",         "nghttp2_frame.c",
                "nghttp2_buf.c",        "nghttp2_stream.c",          "nghttp2_outbound_item.c", "nghttp2_session.c",
                "nghttp2_submit.c",     "nghttp2_helper.c",          "nghttp2_alpn.c",          "nghttp2_hd.c",
                "nghttp2_hd_huffman.c", "nghttp2_hd_huffman_data.c", "nghttp2_version.c",       "nghttp2_priority_spec.c",
                "nghttp2_option.c",     "nghttp2_callbacks.c",       "nghttp2_mem.c",           "nghttp2_http.c",
                "nghttp2_rcbuf.c",      "nghttp2_extpri.c",          "nghttp2_ratelim.c",       "nghttp2_time.c",
                "nghttp2_debug.c",      "sfparse.c",
            },
            .flags = nghttp2_c_flags,
        });
        const http2_tests = b.addTest(.{ .root_module = http2_mod });
        const http2_test_run = b.addRunArtifact(http2_tests);
        const http2_test_step = b.step("test-http2", "Run opt-in nghttp2 HTTP/2 adapter tests");
        http2_test_step.dependOn(&http2_test_run.step);
        const http2_step = b.step("http2", "Compile the opt-in nghttp2 HTTP/2 adapter");
        http2_step.dependOn(&http2_tests.step);

        const probe_module = b.createModule(.{
            .root_source_file = b.path("examples/http2_probe.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zoda", .module = mod },
                .{ .name = "zoda-http2", .module = http2_mod },
            },
        });
        const probe_exe = b.addExecutable(.{ .name = "zoda-http2-probe", .root_module = probe_module });
        b.installArtifact(probe_exe);
        const install_probe = b.addInstallArtifact(probe_exe, .{});
        const build_probe_step = b.step("build-http2-probe", "Compile the one-connection HTTP/2 probe server");
        build_probe_step.dependOn(&install_probe.step);
        const probe_run = b.addRunArtifact(probe_exe);
        probe_run.addPassthruArgs();
        const probe_step = b.step("http2-probe", "Run a one-connection local HTTP/2 smoke probe (h2c or TLS/h2)");
        probe_step.dependOn(&probe_run.step);

        const server_module = b.createModule(.{
            .root_source_file = b.path("examples/http2_server.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zoda", .module = mod },
                .{ .name = "zoda-http2", .module = http2_mod },
            },
        });
        const server_exe = b.addExecutable(.{ .name = "zoda-http2-server", .root_module = server_module });
        b.installArtifact(server_exe);
        const install_server = b.addInstallArtifact(server_exe, .{});
        const build_server_step = b.step("build-http2-server", "Build the bounded production HTTP/2 TLS listener");
        build_server_step.dependOn(&install_server.step);
        const server_run = b.addRunArtifact(server_exe);
        server_run.addPassthruArgs();
        const server_step = b.step("http2-server", "Run the bounded production HTTP/2 TLS listener");
        server_step.dependOn(&server_run.step);
    }

    // Here we define an executable. An executable needs to have a root module
    // which needs to expose a `main` function. While we could add a main function
    // to the module defined above, it's sometimes preferable to split business
    // logic and the CLI into two separate modules.
    //
    // If your goal is to create a Zig library for others to use, consider if
    // it might benefit from also exposing a CLI tool. A parser library for a
    // data serialization format could also bundle a CLI syntax checker, for example.
    //
    // If instead your goal is to create an executable, consider if users might
    // be interested in also being able to embed the core functionality of your
    // program in their own executable in order to avoid the overhead involved in
    // subprocessing your CLI tool.
    //
    // If neither case applies to you, feel free to delete the declaration you
    // don't need and to put everything under a single module.
    const exe = b.addExecutable(.{
        .name = "zoda",
        .root_module = b.createModule(.{
            // b.createModule defines a new module just like b.addModule but,
            // unlike b.addModule, it does not expose the module to consumers of
            // this package, which is why in this case we don't have to give it a name.
            .root_source_file = b.path("src/main.zig"),
            // Target and optimization levels must be explicitly wired in when
            // defining an executable or library (in the root module), and you
            // can also hardcode a specific target for an executable or library
            // definition if desireable (e.g. firmware for embedded devices).
            .target = target,
            .optimize = optimize,
            // List of modules available for import in source files part of the
            // root module.
            .imports = &.{
                // Here "zoda" is the name you will use in your source code to
                // import this module (e.g. `@import("zoda")`). The name is
                // repeated because you are allowed to rename your imports, which
                // can be extremely useful in case of collisions (which can happen
                // importing modules from different packages).
                .{ .name = "zoda", .module = mod },
            },
        }),
    });

    // This declares intent for the executable to be installed into the
    // install prefix when running `zig build` (i.e. when executing the default
    // step). By default the install prefix is `zig-out/` but can be overridden
    // by passing `--prefix` or `-p`.
    b.installArtifact(exe);

    const mcp_module = b.createModule(.{
        .root_source_file = b.path("tools/zoda_mcp.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "mcp", .module = mcp_dep.module("mcp") }},
    });
    const mcp_exe = b.addExecutable(.{ .name = "zoda-mcp", .root_module = mcp_module });
    b.installArtifact(mcp_exe);
    const mcp_step = b.step("mcp", "Build the Zoda MCP server");
    mcp_step.dependOn(&b.addInstallArtifact(mcp_exe, .{}).step);
    const run_mcp_step = b.step("run-mcp", "Run the Zoda MCP server over stdio");
    const mcp_run = b.addRunArtifact(mcp_exe);
    run_mcp_step.dependOn(&mcp_run.step);

    // This creates a top level step. Top level steps have a name and can be
    // invoked by name when running `zig build` (e.g. `zig build run`).
    // This will evaluate the `run` step rather than the default step.
    // For a top level step to actually do something, it must depend on other
    // steps (e.g. a Run step, as we will see in a moment).
    const run_step = b.step("run", "Run the app");

    // This creates a RunArtifact step in the build graph. A RunArtifact step
    // invokes an executable compiled by Zig. Steps will only be executed by the
    // runner if invoked directly by the user (in the case of top level steps)
    // or if another step depends on it, so it's up to you to define when and
    // how this Run step will be executed. In our case we want to run it when
    // the user runs `zig build run`, so we create a dependency link.
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);

    // By making the run step depend on the default step, it will be run from the
    // installation directory rather than directly from within the cache directory.
    run_cmd.step.dependOn(b.getInstallStep());

    // This allows the user to pass arguments to the application in the build
    // command itself, like this: `zig build run -- arg1 arg2 etc`
    run_cmd.addPassthruArgs();

    // Creates an executable that will run `test` blocks from the provided module.
    // Here `mod` needs to define a target, which is why earlier we made sure to
    // set the releative field.
    const mod_tests = b.addTest(.{
        .root_module = mod,
    });

    // A run step that will run the test executable.
    const run_mod_tests = b.addRunArtifact(mod_tests);

    // Creates an executable that will run `test` blocks from the executable's
    // root module. Note that test executables only test one module at a time,
    // hence why we have to create two separate ones.
    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
    });

    // A run step that will run the second test executable.
    const run_exe_tests = b.addRunArtifact(exe_tests);

    // A top level step for running all tests. dependOn can be called multiple
    // times and since the two run steps do not depend on one another, this will
    // make the two of them run in parallel.
    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_exe_tests.step);

    // Compile and run the public ADR §5 example in the normal test gate.
    const example_module = b.createModule(.{
        .root_source_file = b.path("examples/contract.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zoda", .module = mod }},
    });
    const example_tests = b.addTest(.{ .root_module = example_module });
    const example_run = b.addRunArtifact(example_tests);
    const examples_step = b.step("test-examples", "Compile and run the public API examples");
    examples_step.dependOn(&example_run.step);
    test_step.dependOn(&example_run.step);

    const todo_module = b.createModule(.{
        .root_source_file = b.path("examples/todo.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zoda", .module = mod }},
    });
    const todo_exe = b.addExecutable(.{ .name = "todo", .root_module = todo_module });
    const todo_run = b.addRunArtifact(todo_exe);
    const todo_step = b.step("run-todo", "Run the in-memory todo web app on localhost:8080");
    todo_step.dependOn(&todo_run.step);
    const todo_tests = b.addRunArtifact(b.addTest(.{ .root_module = todo_module }));
    examples_step.dependOn(&todo_tests.step);
    test_step.dependOn(&todo_tests.step);

    const secure_notes_module = b.createModule(.{
        .root_source_file = b.path("examples/secure_notes.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zoda", .module = mod }},
    });
    const secure_notes_exe = b.addExecutable(.{ .name = "secure-notes", .root_module = secure_notes_module });
    const secure_notes_run = b.addRunArtifact(secure_notes_exe);
    const secure_notes_step = b.step("run-secure-notes", "Run the production-composition notes app on localhost:8080");
    secure_notes_step.dependOn(&secure_notes_run.step);
    const secure_notes_tests = b.addRunArtifact(b.addTest(.{ .root_module = secure_notes_module }));
    examples_step.dependOn(&secure_notes_tests.step);
    test_step.dependOn(&secure_notes_tests.step);

    // Inertia.js todo app. Build a frontend first, then pick it after `--`:
    // `zig build run-inertia -- svelte`. Runs from the repo root so the
    // server finds `examples/inertia/<frontend>/dist`.
    const inertia_module = b.createModule(.{
        .root_source_file = b.path("examples/inertia/server.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zoda", .module = mod }},
    });
    const inertia_exe = b.addExecutable(.{ .name = "inertia-todo", .root_module = inertia_module });
    const inertia_run = b.addRunArtifact(inertia_exe);
    inertia_run.setCwd(b.path("."));
    inertia_run.addPassthruArgs();
    const inertia_step = b.step("run-inertia", "Run the Inertia.js todo app (react, svelte, or vue) on localhost:8080");
    inertia_step.dependOn(&inertia_run.step);
    const inertia_tests = b.addRunArtifact(b.addTest(.{ .root_module = inertia_module }));
    examples_step.dependOn(&inertia_tests.step);
    test_step.dependOn(&inertia_tests.step);

    // Phase 2b adversarial real-socket suite, runnable on its own so CI can
    // repeat it under other optimize modes, e.g.
    // `zig build test-hardening -Doptimize=ReleaseSafe`. It gets its own
    // module because `mod` does not take the optimize option.
    const hardening_module = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    hardening_module.link_libc = true;
    hardening_module.addOptions("tls_test_options", tls_test_options);
    hardening_module.addIncludePath(openssl_output.path(b, "source/include"));
    hardening_module.addCSourceFile(.{ .file = b.path("src/tls_openssl.c"), .flags = &.{} });
    hardening_module.addObjectFile(openssl_output.path(b, "source/libssl.a"));
    hardening_module.addObjectFile(openssl_output.path(b, "source/libcrypto.a"));
    const hardening_tests = b.addTest(.{
        .root_module = hardening_module,
        .filters = &.{"hardening"},
    });
    const hardening_step = b.step("test-hardening", "Run adversarial HTTP/1.1 and resource-recovery tests");
    hardening_step.dependOn(&b.addRunArtifact(hardening_tests).step);

    // Deliberately separate from CI's quick tests: this runs a full 60-second
    // closed-loop load followed by an above-cap admission measurement.
    const load_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/load.zig"),
            .target = target,
            .optimize = optimize,
        }),
        .filters = &.{"load measurement"},
    });
    const load_step = b.step("test-load", "Measure 60-second load and above-cap overload on loopback");
    load_step.dependOn(&b.addRunArtifact(load_tests).step);

    // Phase 2d development loop. The watcher is not installed: it runs from
    // the cache and invokes `zig build` itself, using this same compiler, to
    // rebuild and restart `zig-out/bin/zoda`. Arguments after `--` go to the
    // demo, e.g. `zig build watch -- serve 9000`.
    const watch_exe = b.addExecutable(.{
        .name = "zoda-watch",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/watch.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const watch_cmd = b.addRunArtifact(watch_exe);
    watch_cmd.setCwd(b.path("."));
    watch_cmd.addArgs(&.{ "--zig", b.graph.zig_exe });
    watch_cmd.addArg("--");
    watch_cmd.addPassthruArgs();
    const watch_step = b.step("watch", "Rebuild and restart the demo server when sources change");
    watch_step.dependOn(&watch_cmd.step);

    const watch_tests = b.addTest(.{ .root_module = watch_exe.root_module });
    test_step.dependOn(&b.addRunArtifact(watch_tests).step);

    // End-to-end development-loop checks: runs the watcher with this same
    // compiler against a temporary copy of the demo, so it builds the demo
    // several times and is kept out of the quick `test` step.
    const devloop_options = b.addOptions();
    devloop_options.addOption([]const u8, "zig_exe", b.graph.zig_exe);
    devloop_options.addOptionPathUntracked("repo_root", b.path("."));
    const devloop_module = b.createModule(.{
        .root_source_file = b.path("src/devloop.zig"),
        .target = target,
        .optimize = optimize,
    });
    devloop_module.addOptions("devloop_options", devloop_options);
    const devloop_tests = b.addTest(.{
        .root_module = devloop_module,
        .filters = &.{"devloop"},
    });
    const devloop_run = b.addRunArtifact(devloop_tests);
    // Always rerun: the result depends on the sources and the machine, not
    // only on the test binary.
    devloop_run.has_side_effects = true;
    const devloop_step = b.step("test-devloop", "Check demo rebuild/restart and compile-failure recovery; measure edit-to-response latency");
    devloop_step.dependOn(&devloop_run.step);

    // Just like flags, top level steps are also listed in the `--help` menu.
    //
    // The Zig build system is entirely implemented in userland, which means
    // that it cannot hook into private compiler APIs. All compilation work
    // orchestrated by the build system will result in other Zig compiler
    // subcommands being invoked with the right flags defined. You can observe
    // these invocations when one fails (or you pass a flag to increase
    // verbosity) to validate assumptions and diagnose problems.
    //
    // Lastly, the Zig build system is relatively simple and self-contained,
    // and reading its source code will allow you to master it.
}
