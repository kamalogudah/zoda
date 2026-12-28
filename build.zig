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
    // Standard optimization options allow the person running `zig build` to select
    // between Debug, ReleaseSafe, ReleaseFast, and ReleaseSmall. Here we do not
    // set a preferred release mode, allowing the user to decide how to optimize.
    const optimize = b.standardOptimizeOption(.{});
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

    // Only the experimental tests need a checkout of Dunga.
    if (b.option([]const u8, "dunga-path", "Path to a Dunga checkout")) |path| {
        const verify_pin = b.option(
            bool,
            "dunga-verify-pin",
            "Fail test-dunga unless the Dunga checkout HEAD matches dunga-pin.json",
        ) orelse false;
        const dunga = b.createModule(.{
            .root_source_file = .{ .cwd_relative = b.pathJoin(&.{ path, "src/root.zig" }) },
            .target = target,
            .optimize = optimize,
        });
        const ztls_dep = b.dependency("ztls", .{
            .target = target,
            .optimize = optimize,
            .impl = .libssl,
        });
        const ztls_mod = ztls_dep.module("ztls");
        dunga.addImport("ztls", ztls_mod);
        const aws_lc_c = ztls_mod.import_table.get("c") orelse @panic("ztls missing AWS-LC C import");
        dunga.addImport("aws_lc_c", aws_lc_c);

        const protobuf_dep = b.dependency("protobuf", .{
            .target = target,
            .optimize = optimize,
        });
        dunga.addImport("protobuf", protobuf_dep.module("protobuf"));

        const bridge = b.addModule("zoda_dunga", .{
            .root_source_file = b.path("src/dunga_http.zig"),
            .target = target,
            .optimize = optimize,
        });
        bridge.addImport("zoda", mod);
        bridge.addImport("dunga", dunga);
        bridge.addAnonymousImport("dunga_test_ca_pem", .{
            .root_source_file = .{ .cwd_relative = b.pathJoin(&.{ path, "src/tls/testdata/ca.pem" }) },
        });
        bridge.addAnonymousImport("dunga_test_server_pem", .{
            .root_source_file = .{ .cwd_relative = b.pathJoin(&.{ path, "src/tls/testdata/server.pem" }) },
        });
        bridge.addAnonymousImport("dunga_test_server_key_pem", .{
            .root_source_file = .{ .cwd_relative = b.pathJoin(&.{ path, "src/tls/testdata/server-key.pem" }) },
        });
        bridge.addAnonymousImport("dunga_test_selfsigned_pem", .{
            .root_source_file = .{ .cwd_relative = b.pathJoin(&.{ path, "src/tls/testdata/selfsigned.pem" }) },
        });
        bridge.addAnonymousImport("dunga_test_selfsigned_key_pem", .{
            .root_source_file = .{ .cwd_relative = b.pathJoin(&.{ path, "src/tls/testdata/selfsigned-key.pem" }) },
        });
        const tests = b.addTest(.{ .root_module = bridge });
        const test_dunga_step = b.step("test-dunga", "Run Dunga HTTP/2 integration tests");
        const verify_pin_step: ?*std.Build.Step = if (verify_pin) blk: {
            const verify_exe = b.addExecutable(.{
                .name = "verify-dunga-pin",
                .root_module = b.createModule(.{
                    .root_source_file = b.path("src/verify_dunga_pin.zig"),
                    .target = b.graph.host,
                    .optimize = .Debug,
                }),
            });
            const verify_run = b.addRunArtifact(verify_exe);
            verify_run.addFileArg(b.path("dunga-pin.json"));
            verify_run.addArg(path);
            // Always rerun: the result depends on the Dunga checkout's git HEAD.
            verify_run.has_side_effects = true;
            break :blk &verify_run.step;
        } else null;
        if (verify_pin_step) |vs| tests.step.dependOn(vs);
        test_dunga_step.dependOn(&b.addRunArtifact(tests).step);

        const dunga_h2_exe = b.addExecutable(.{
            .name = "dunga-h2",
            .root_module = b.createModule(.{
                .root_source_file = b.path("examples/dunga_h2.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "zoda", .module = mod },
                    .{ .name = "zoda_dunga", .module = bridge },
                },
            }),
        });
        const dunga_h2_run = b.addRunArtifact(dunga_h2_exe);
        dunga_h2_run.addPassthruArgs();
        const run_dunga_h2_step = b.step(
            "run-dunga-h2",
            "Run the loopback prior-knowledge HTTP/2 (h2c) example on 127.0.0.1:8080",
        );
        run_dunga_h2_step.dependOn(&dunga_h2_run.step);

        const dunga_smoke_step = b.step(
            "test-dunga-smoke",
            "Run independent curl and nghttp smoke tests against the loopback h2c example",
        );
        const smoke_cmd = b.addSystemCommand(&.{ "bash", "scripts/smoke_dunga_h2.sh" });
        smoke_cmd.setCwd(b.path("."));
        smoke_cmd.addArtifactArg(dunga_h2_exe);
        smoke_cmd.has_side_effects = true;
        if (verify_pin_step) |vs| smoke_cmd.step.dependOn(vs);
        dunga_smoke_step.dependOn(&smoke_cmd.step);

        const dunga_tls_exe = b.addExecutable(.{
            .name = "dunga-tls",
            .root_module = b.createModule(.{
                .root_source_file = b.path("examples/dunga_tls.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "zoda", .module = mod },
                    .{ .name = "zoda_dunga", .module = bridge },
                },
            }),
        });
        const dunga_tls_run = b.addRunArtifact(dunga_tls_exe);
        dunga_tls_run.addPassthruArgs();
        const run_dunga_tls_step = b.step(
            "run-dunga-tls",
            "Run the TLS/ALPN (h2 + explicit http/1.1 fallback) example on 127.0.0.1:8443",
        );
        run_dunga_tls_step.dependOn(&dunga_tls_run.step);

        const dunga_tls_smoke_step = b.step(
            "test-dunga-tls-smoke",
            "Run independent curl and nghttp TLS/ALPN smoke tests against the dunga-tls example",
        );
        const tls_smoke_cmd = b.addSystemCommand(&.{ "bash", "scripts/smoke_dunga_tls.sh" });
        tls_smoke_cmd.setCwd(b.path("."));
        tls_smoke_cmd.addArtifactArg(dunga_tls_exe);
        tls_smoke_cmd.addArg(b.pathJoin(&.{ path, "src/tls/testdata/ca.pem" }));
        tls_smoke_cmd.addArg(b.pathJoin(&.{ path, "src/tls/testdata/server.pem" }));
        tls_smoke_cmd.addArg(b.pathJoin(&.{ path, "src/tls/testdata/server-key.pem" }));
        tls_smoke_cmd.has_side_effects = true;
        if (verify_pin_step) |vs| tls_smoke_cmd.step.dependOn(vs);
        dunga_tls_smoke_step.dependOn(&tls_smoke_cmd.step);

        const dunga_h2spec_step = b.step(
            "test-dunga-h2spec",
            "Run h2spec --strict conformance tests against both dunga-h2 (h2c) and dunga-tls (TLS h2)",
        );
        const h2spec_cmd = b.addSystemCommand(&.{ "bash", "scripts/h2spec_dunga.sh" });
        h2spec_cmd.setCwd(b.path("."));
        h2spec_cmd.addArtifactArg(dunga_h2_exe);
        h2spec_cmd.addArtifactArg(dunga_tls_exe);
        h2spec_cmd.addArg(b.pathJoin(&.{ path, "src/tls/testdata/server.pem" }));
        h2spec_cmd.addArg(b.pathJoin(&.{ path, "src/tls/testdata/server-key.pem" }));
        h2spec_cmd.has_side_effects = true;
        if (verify_pin_step) |vs| h2spec_cmd.step.dependOn(vs);
        dunga_h2spec_step.dependOn(&h2spec_cmd.step);

        const dunga_canary_zoda_exe = b.addExecutable(.{
            .name = "zoda-rollback-target",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/main.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "zoda", .module = mod }},
            }),
        });
        const dunga_canary_step = b.step(
            "test-dunga-canary",
            "Run canary observability (zero sensitive logging) and HTTP/1.x rollback verification",
        );
        const canary_cmd = b.addSystemCommand(&.{ "bash", "scripts/canary_rollback_dunga.sh" });
        canary_cmd.setCwd(b.path("."));
        canary_cmd.addArtifactArg(dunga_tls_exe);
        canary_cmd.addArtifactArg(dunga_canary_zoda_exe);
        canary_cmd.addArg(b.pathJoin(&.{ path, "src/tls/testdata/ca.pem" }));
        canary_cmd.addArg(b.pathJoin(&.{ path, "src/tls/testdata/server.pem" }));
        canary_cmd.addArg(b.pathJoin(&.{ path, "src/tls/testdata/server-key.pem" }));
        canary_cmd.has_side_effects = true;
        if (verify_pin_step) |vs| canary_cmd.step.dependOn(vs);
        dunga_canary_step.dependOn(&canary_cmd.step);

        const dunga_h3_exe = b.addExecutable(.{
            .name = "dunga-h3",
            .root_module = b.createModule(.{
                .root_source_file = b.path("examples/dunga_h3.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "zoda", .module = mod },
                    .{ .name = "zoda_dunga", .module = bridge },
                },
            }),
        });
        const dunga_h3_run = b.addRunArtifact(dunga_h3_exe);
        dunga_h3_run.addPassthruArgs();
        const run_dunga_h3_step = b.step(
            "run-dunga-h3",
            "Run the opt-in HTTP/3 over QUIC/UDP example on 127.0.0.1:8443",
        );
        run_dunga_h3_step.dependOn(&dunga_h3_run.step);

        const dunga_h3_smoke_step = b.step(
            "test-dunga-h3-smoke",
            "Run independent curl --http3-only smoke tests against the dunga-h3 UDP server",
        );
        const h3_smoke_cmd = b.addSystemCommand(&.{ "bash", "scripts/smoke_dunga_h3.sh" });
        h3_smoke_cmd.setCwd(b.path("."));
        h3_smoke_cmd.addArtifactArg(dunga_h3_exe);
        h3_smoke_cmd.addArg(b.pathJoin(&.{ path, "src/tls/testdata/ca.pem" }));
        h3_smoke_cmd.addArg(b.pathJoin(&.{ path, "src/tls/testdata/server.pem" }));
        h3_smoke_cmd.addArg(b.pathJoin(&.{ path, "src/tls/testdata/server-key.pem" }));
        h3_smoke_cmd.has_side_effects = true;
        if (verify_pin_step) |vs| h3_smoke_cmd.step.dependOn(vs);
        dunga_h3_smoke_step.dependOn(&h3_smoke_cmd.step);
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
    const hardening_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = optimize,
        }),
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
