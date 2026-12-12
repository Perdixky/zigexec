const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const tls = b.option(bool, "tls", "Enable the OpenSSL network provider") orelse true;
    const options = b.addOptions();
    options.addOption(bool, "tls", tls);
    const openssl = if (tls) blk: {
        const dependency = b.lazyDependency("translate_c", .{ .optimize = .ReleaseFast }) orelse return;
        const bindings: @import("translate_c").Translator = .init(dependency, .{
            .c_source_file = b.path("src/net/openssl.h"),
            .target = target,
            .optimize = optimize,
            .link_system_libs = &.{ .{ .name = "ssl" }, .{ .name = "crypto" } },
        });
        break :blk bindings.mod;
    } else null;
    const mod = b.addModule("zigexec", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    configureNetwork(mod, options, openssl);
    const tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zigexec", .module = mod }},
    }) });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run the sender/receiver tests");
    test_step.dependOn(&run_tests.step);
    const internal_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    configureNetwork(internal_tests.root_module, options, openssl);
    enableNewElfLinker(internal_tests);
    test_step.dependOn(&b.addRunArtifact(internal_tests).step);

    const error_tests = b.step("test-errors", "Verify compile-time API diagnostics");
    const let_value_operand_error = "zigexec.letValue: expected a function, a factory struct type declaring pub fn call(self, ...), a sender value (Values, Operation(R), connectInto), or an upstream() subchain";
    const diagnostic_cases = .{
        .{ "when_any_empty", "zigexec.whenAny: requires at least one sender" },
        .{ "when_any_container", "zigexec.whenAny: expected a tuple or named struct of senders" },
        .{ "when_any_sender", "zigexec.whenAny: i64 must return a sender or !sender (Values, Operation(R), connectInto); got i64" },
        .{ "when_all_arity", "expects 1 upstream value(s), but upstream provides 2" },
        .{ "spawn_errors", "zigexec.spawn: sender may complete with error; handle errors with an infallible uponError or letError before spawning" },
        .{ "spawn_fallible_handler", "zigexec.spawn: sender may complete with error; handle errors with an infallible uponError or letError before spawning" },
        .{ "spawn_schedule_error", "zigexec.spawn: sender may complete with error; handle errors with an infallible uponError or letError before spawning" },
        .{ "spawn_values", "zigexec.spawn: task must complete with no values; consume results with then first" },
        .{ "wrong_input", "upstream argument 0: expected []const u8, got i64" },
        .{ "deferred_input", "upstream argument 0: expected []const u8, got i64" },
        .{ "wrong_arity", "expects 2 upstream value(s), but upstream provides 1" },
        .{ "missing_call", "must declare pub fn call(self, ...)" },
        .{ "wrong_self", ".call first parameter (self) must be Callback, *Callback, or *const Callback; got usize" },
        .{ "capture_type", ".offset: expected i64, got bool" },
        .{ "capture_missing", "missing field offset" },
        .{ "capture_unknown", "has no field typo" },
        .{ "capture_count", "positional state must supply every field; use a named initializer for defaults" },
        .{ "not_sender", "must return a sender or !sender (Values, Operation(R), connectInto); got i64" },
        .{ "not_body", let_value_operand_error ++ "; got comptime_int" },
        .{ "legacy_sender_operand", let_value_operand_error ++ "; got legacy_sender_operand.Legacy" },
        .{ "sender_captures", "zigexec.letValue: sender/subchain operands require .{} as args; captures belong to factory callbacks" },
        .{ "expression_captures", "zigexec.letValue: sender/subchain operands require .{} as args; captures belong to factory callbacks" },
        .{ "sender_invalid_args", "zigexec.letValue: sender/subchain operands require .{} as args; captures belong to factory callbacks" },
        .{ "factory_instance", "zigexec.letValue: pass the factory type as the first argument and its captures as the second" },
        .{ "sender_type", "zigexec.letValue: pass a constructed sender/subchain value; only a factory callback is passed as a type" },
        .{ "pipeline_source", "source must declare pull() or Item and feed(consumer)" },
        .{ "port_direction", "zigexec.sender: expected a pull port (source), got a push port (sink)" },
        .{ "pipeline_sink", "sink.push must return a sender with empty success values" },
        .{ "pipeline_pipe", "pipe must declare State(Input) and init(Input)" },
        .{ "pipeline_borrowed_finish", "sink.finish success values must survive sink cleanup; take borrowed results in the sink" },
        .{ "pipeline_chunk_borrow", "map borrowed inputs to independent values before batching" },
        .{ "pipeline_owned_metadata", "messagesOwned requires metadata with independent value storage" },
        .{ "channel_writer_borrow", "use independent or transferable items, or explicitly use borrowedWriter" },
        .{ "repeat_values", "zigexec.repeat: expected an empty completion tuple; use then to discard values" },
        .{ "repeat_condition", "zigexec.repeatUntil: expected one bool completion value; true finishes, false repeats" },
        .{ "repeat_one_shot", "zigexec.repeat: cannot repeat a one-shot resource-owning sender" },
        .{ "invalid_scope_token", "must declare pub fn tryAssociate(self) Assoc" },
        .{ "invalid_scope_association", "must satisfy P3815 scope_association (default-initializable, isEngaged, tryAssociate, take, deinit)" },
        .{ "receiver_env", "zigexec.receiver: provide getEnv() returning an Env" },
        .{ "receiver_value", "zigexec.receiver: setValue must accept *const Values; copy values.* only when retaining an owned result" },
        .{ "retire_borrowed", "zigexec.retire: completion values must survive cleanup; consume borrowed views before retiring" },
        .{ "listen_escape", "zigexec: take the I/O result into caller-owned storage in a continuation before syncWait" },
        .{ "accept_pending_escape", "zigexec: take the I/O result into caller-owned storage in a continuation before syncWait" },
        .{ "permit_ticket_escape", "zigexec: take the I/O result into caller-owned storage in a continuation before syncWait" },
        .{ "nested_associate_clone", "zigexec.Associated.clone: cannot clone an associated one-shot or resource-owning sender" },
        .{ "channel_lease_send", "zigexec.sync.Channel.send: use sendOwned(&item) for channel_owned types" },
        .{ "channel_nested_owned_send", "zigexec.sync.Channel.send: wrap nested unique handles in a channel_owned type and use sendOwned" },
        .{ "split_owned_receive", "zigexec.split: cannot share a unique owned result; consume it before split or share a one-shot ticket" },
        .{ "channel_owned_send", "zigexec.sync.Channel.send: use sendOwned(&item) for channel_owned types" },
        .{ "channel_send_owned_repeat", "zigexec.repeat: cannot repeat a one-shot resource-owning sender" },
        .{ "sync_wait_borrowed_union", "zigexec: take the I/O result into caller-owned storage in a continuation before syncWait" },
        .{ "pipe_chunk_borrowed_struct", "map borrowed inputs to independent values before batching" },
    };
    inline for (diagnostic_cases) |case| {
        const check = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path("tests/compile_fail/" ++ case[0] ++ ".zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zigexec", .module = mod }},
        }) });
        enableNewElfLinker(check);
        check.expect_errors = .{ .contains = case[1] };
        error_tests.dependOn(&check.step);
    }

    const io_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/io_uring.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zigexec", .module = mod }},
    }) });
    const run_io_tests = b.addRunArtifact(io_tests);
    b.step("test-io", "Run real io_uring integration tests (requires Linux io_uring)").dependOn(&run_io_tests.step);
    const all_tests = b.step("test-all", "Run unit and io_uring integration tests");
    all_tests.dependOn(test_step);
    all_tests.dependOn(error_tests);
    all_tests.dependOn(&run_io_tests.step);

    const example = b.addExecutable(.{
        .name = "zigexec-example",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/pipeline.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zigexec", .module = mod }},
        }),
    });
    b.installArtifact(example);
    b.step("run", "Run the parallel pipeline example").dependOn(&b.addRunArtifact(example).step);
    const io_example = b.addExecutable(.{
        .name = "zigexec-io-uring",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/io_uring.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zigexec", .module = mod }},
        }),
    });
    b.installArtifact(io_example);
    b.step("run-io", "Run the io_uring file pipeline").dependOn(&b.addRunArtifact(io_example).step);
    const echo_example = b.addExecutable(.{
        .name = "zigexec-async-echo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/async_echo.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zigexec", .module = mod }},
        }),
    });
    if (optimize == .fast or optimize == .small) echo_example.use_llvm = true;
    b.installArtifact(echo_example);
    const run_echo = b.addRunArtifact(echo_example);
    run_echo.addPassthruArgs();
    b.step("run-echo", "Run the io_uring TCP echo server").dependOn(&run_echo.step);
    b.step("run-async-echo", "Run the io_uring TCP echo server").dependOn(&run_echo.step);

    const micro = b.addExecutable(.{
        .name = "zigexec-micro",
        .root_module = b.createModule(.{
            .root_source_file = b.path("benchmarks/micro.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zigexec", .module = mod }},
        }),
    });
    const install_micro = b.addInstallArtifact(micro, .{});
    const run_micro = b.addRunArtifact(micro);
    run_micro.addPassthruArgs();
    const bench = b.step("bench", "Run CPU and io_uring microbenchmarks (use -Doptimize=ReleaseFast)");
    bench.dependOn(&install_micro.step);
    bench.dependOn(&run_micro.step);
    const echo_test = b.addSystemCommand(&.{ "python3", "tests/tcp_echo.py" });
    echo_test.addArtifactArg(echo_example);
    const test_echo = b.step("test-echo", "Test the TCP echo example on loopback (requires Python 3)");
    test_echo.dependOn(&echo_test.step);
    for ([_][]const u8{ "--queued", "--pooled" }) |mode| {
        const queued_echo_test = b.addSystemCommand(&.{ "python3", "tests/tcp_echo.py" });
        queued_echo_test.addArtifactArg(echo_example);
        queued_echo_test.addArg(mode);
        test_echo.dependOn(&queued_echo_test.step);
    }
    const pipe_echo_test = b.addSystemCommand(&.{ "python3", "tests/tcp_echo.py" });
    pipe_echo_test.addArtifactArg(echo_example);
    pipe_echo_test.addArg("--pipe-accept");
    test_echo.dependOn(&pipe_echo_test.step);
    const test_provided = b.step("test-echo-multishot", "Test provided-buffer echo and buffer exhaustion on Linux 6.0+");
    const receive_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/recv_source.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zigexec", .module = mod }},
        }),
    });
    enableNewElfLinker(receive_tests);
    const run_receive_tests = b.addRunArtifact(receive_tests);
    test_provided.dependOn(&run_receive_tests.step);
    all_tests.dependOn(&run_receive_tests.step);
    for ([_][]const u8{ "--provided-single", "--multishot" }) |mode| {
        for ([_]bool{ false, true }) |queued| {
            const run_provided = b.addSystemCommand(&.{ "python3", "tests/tcp_echo.py" });
            run_provided.addArtifactArg(echo_example);
            run_provided.addArg(mode);
            if (queued) run_provided.addArg("--queued");
            test_provided.dependOn(&run_provided.step);
        }
    }

    const test_tls = b.step("test-tls", "Test OpenSSL transport with an ephemeral local CA");
    if (tls) {
        const tls_test = b.addExecutable(.{
            .name = "zigexec-tls-test",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/tls_network.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "zigexec", .module = mod }},
            }),
        });
        enableNewElfLinker(tls_test);
        const run_tls = b.addSystemCommand(&.{ "python3", "tests/tls_network.py" });
        run_tls.addArtifactArg(tls_test);
        run_tls.addArtifactArg(echo_example);
        test_tls.dependOn(&run_tls.step);
        all_tests.dependOn(test_tls);
    }

    for ([_]*std.Build.Step.Compile{ tests, io_tests, example, io_example, echo_example, micro }) |artifact| {
        enableNewElfLinker(artifact);
    }
}

fn enableNewElfLinker(artifact: *std.Build.Step.Compile) void {
    if (artifact.root_module.resolved_target.?.result.ofmt == .elf) {
        artifact.use_lld = false;
        artifact.use_new_linker = true;
    }
}

fn configureNetwork(module: *std.Build.Module, options: *std.Build.Step.Options, openssl: ?*std.Build.Module) void {
    module.link_libc = true; // System hostname resolution runs on an I/O worker.
    module.addOptions("zigexec_options", options);
    if (openssl) |bindings| module.addImport("openssl", bindings);
}
