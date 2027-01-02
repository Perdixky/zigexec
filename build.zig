const std = @import("std");
const workarounds = @import("src/detail/workarounds.zig");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const core_only = b.option(bool, "core", "Use the execution API without Linux I/O") orelse (target.result.os.tag != .linux);
    const tls = b.option(bool, "tls", "Enable the OpenSSL network provider") orelse !core_only;
    if (core_only and tls) @panic("TLS requires the Linux I/O modules");
    const entry = b.path(if (core_only) "src/core.zig" else "src/root.zig");
    const options = b.addOptions();
    options.addOption(bool, "tls", tls);
    const openssl = if (tls) blk: {
        // Resolve the package by hash before asking for its build script.
        const dependency = b.dependency("translate_c", .{
            .target = target,
            .optimize = .ReleaseFast,
        });
        const translate_c = workarounds.lazyImportWorkaround(b, @This(), "translate_c") orelse unreachable;
        const bindings: translate_c.Translator = .init(b, dependency, .{
            .c_source_file = b.path("src/net/openssl.h"),
            .target = target,
            .optimize = optimize,
            .link_system_libs = &.{ .{ .name = "ssl" }, .{ .name = "crypto" } },
        });
        break :blk bindings.mod;
    } else null;
    const mod = b.addModule("zigexec", .{
        .root_source_file = entry,
        .target = target,
        .optimize = optimize,
    });
    if (!core_only) configureNetwork(mod, options, openssl);
    if (target.result.os.tag == .freestanding) {
        const probe = b.addObject(.{
            .name = "device-sender",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/device_sender.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "zigexec", .module = mod }},
            }),
        });
        _ = probe.getEmittedBin();
        b.getInstallStep().dependOn(&probe.step);
        return;
    }
    const tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path(if (core_only) "tests/core_suite.zig" else "tests/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zigexec", .module = mod }},
    }) });
    enableNewElfLinker(tests);
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run the sender/receiver tests");
    test_step.dependOn(&run_tests.step);
    const internal_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = entry,
        .target = target,
        .optimize = optimize,
    }) });
    if (!core_only) configureNetwork(internal_tests.root_module, options, openssl);
    enableNewElfLinker(internal_tests);
    test_step.dependOn(&b.addRunArtifact(internal_tests).step);

    const example = b.addExecutable(.{
        .name = "zigexec-example",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/when_all.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zigexec", .module = mod }},
        }),
    });
    enableNewElfLinker(example);
    b.installArtifact(example);
    b.step("run", "Run the parallel whenAll example").dependOn(&b.addRunArtifact(example).step);

    if (core_only) {
        b.step("test-all", "Run the execution tests").dependOn(test_step);
        return;
    }

    const safety_step = b.step("test-safety", "Check safety diagnostics in debug and safe modes");
    if (optimize.runtimeSafety()) {
        const safety = b.addExecutable(.{
            .name = "zigexec-safety",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/safety.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "zigexec", .module = mod }},
            }),
        });
        enableNewElfLinker(safety);
        for ([_][]const u8{
            "copy-connection",
            "cleanup-copy",
            "double-start",
            "start-while-pending",
            "cleanup-while-pending",
            "double-cleanup",
            "start-after-cleanup",
            "completion-after-cleanup",
            "env-after-completion",
            "child-env-after-completion",
            "env-after-cleanup",
            "reset-pending-child",
            "cleanup-pending-child",
            "copy-child",
            "completion-before-start",
            "child-before-start",
            "child-error-before-start",
            "double-completion",
            "copy-callback",
            "copy-io-context",
            "copy-io-request",
            "copy-io-canceled-request",
            "copy-io-pool",
            "copy-worker",
            "copy-file",
            "move-published-channel",
            "read-moved-frame",
            "double-move",
            "read-released",
            "escaping-slice",
            "escaping-token",
        }) |case| {
            const run = b.addRunArtifact(safety);
            run.addArg(case);
            safety_step.dependOn(&run.step);
        }
        test_step.dependOn(safety_step);
    }

    const error_tests = b.step("test-errors", "Verify compile-time API diagnostics");
    const let_value_operand_error = "zigexec.letValue: expected a function, a factory struct type declaring pub fn call(self, ...), or a sender value (Values, Operation(R), connectInto)";
    const diagnostic_cases = .{
        .{ "sequence_container", "zigexec.sequence: expected a tuple of senders" },
        .{ "sequence_step", "zigexec.sequence: step 1 must be a sender, got bool" },
        .{ "variant_untagged", "zigexec.variantSender: expected a tagged union of senders" },
        .{ "variant_field", "zigexec.variantSender: field 'invalid' must be a sender, got bool" },
        .{ "when_any_empty", "zigexec.whenAny: requires at least one sender" },
        .{ "when_any_container", "zigexec.whenAny: expected a tuple or named struct of senders" },
        .{ "when_any_sender", "zigexec.whenAny: i64 must return a sender or !sender (Values, Operation(R), connectInto); got i64" },
        .{ "when_all_empty", "zigexec.whenAll: requires at least two senders" },
        .{ "when_all_single", "zigexec.whenAll: requires at least two senders" },
        .{ "when_all_with_variant_empty", "zigexec.whenAllWithVariant: requires at least two senders" },
        .{ "when_all_with_variant_single", "zigexec.whenAllWithVariant: requires at least two senders" },
        .{ "when_all_arity", "expects 1 upstream value(s), but upstream provides 2" },
        .{ "spawn_errors", "zigexec.spawn: sender may complete with error; handle errors with an infallible uponError or letError before spawning" },
        .{ "spawn_unhandled_result", "zigexec.spawn: sender may complete with error; handle errors with an infallible uponError or letError before spawning" },
        .{ "spawn_fallible_handler", "zigexec.spawn: sender may complete with error; handle errors with an infallible uponError or letError before spawning" },
        .{ "spawn_schedule_error", "zigexec.spawn: sender may complete with error; handle errors with an infallible uponError or letError before spawning" },
        .{ "spawn_values", "zigexec.spawn: task must complete with no values; consume results with then first" },
        .{ "wrong_input", "upstream argument 0: expected []const u8, got i64" },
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
        .{ "sender_captures", "zigexec.letValue: sender operands require .{} args; captures belong to factory callbacks" },
        .{ "sender_invalid_args", "zigexec.letValue: sender operands require .{} args; captures belong to factory callbacks" },
        .{ "factory_instance", "zigexec.letValue: pass the factory type as the first argument and its captures as the second" },
        .{ "sender_type", "zigexec.letValue: pass a constructed sender value; only a factory callback is passed as a type" },
        .{ "repeat_values", "zigexec.repeat: expected an empty completion tuple; use then to discard values" },
        .{ "repeat_condition", "zigexec.repeatUntil: expected one bool completion value; true finishes, false repeats" },
        .{ "repeat_reset", "zigexec.reset: expected pub fn reset(self: *Op) void or a sender returning an empty tuple" },
        .{ "lifecycle_old_deinit", "zigexec: replace the removed cleanup hook with deinit(self: *Op) returning void or an empty sender" },
        .{ "lifecycle_old_cleanup", "zigexec: replace the removed cleanup hook with deinit(self: *Op) returning void or an empty sender" },
        .{ "lifecycle_old_reset", "zigexec.reset: expected pub fn reset(self: *Op) void or a sender returning an empty tuple" },
        .{ "lifecycle_values", "zigexec.reset: lifecycle sender must complete with an empty tuple" },
        .{ "lifecycle_return", "zigexec.deinit: expected pub fn deinit(self: *Op) void or a sender returning an empty tuple" },
        .{ "lifecycle_error", "zigexec.deinit: handle lifecycle sender errors before returning it" },
        .{ "invalid_scope_token", "must declare pub fn tryAssociate(self) Assoc" },
        .{ "invalid_scope_association", "must satisfy P3815 scope_association (default-initializable, isEngaged, tryAssociate, take, deinit)" },
        .{ "connect_by_value", "zigexec.execution.connect.connectInto: pass &sender pointing to a mutable sender variable" },
        .{ "connect_const", "zigexec.execution.connect.connectInto: pass &sender pointing to a mutable sender variable" },
        .{ "framer_encoder", "zigexec.net: encodeMessage requires an Outgoing type and a method" },
        .{ "worker_discard", "zigexec.io.Worker: detached jobs require discard(self, Values) void" },
        .{ "operation_start", "zigexec.operation: expected pub fn start(self: *Op) void" },
        .{ "receiver_stopped", "zigexec.receiver: provide setStopped(self) void for stopped completion" },
        .{ "receiver_env", "zigexec.receiver: provide getEnv() returning an Env" },
        .{ "receiver_value", "zigexec.receiver: incompatible setValue success payload" },
        .{ "receiver_union", "zigexec.receiver: setValue must accept an error union" },
        .{ "sender_error_query", "zigexec.meta.canError: pass @TypeOf(result) inside setValue instead of a sender type" },
        .{ "completion_behavior_value", "zigexec: CompletionBehavior must be a struct namespace" },
        .{ "completion_behavior_channel", "zigexec: CompletionBehavior.err must be .never or a struct namespace" },
        .{ "completion_behavior_field", "zigexec: declare CompletionBehavior.timing as a public constant or function" },
        .{ "nested_associate_clone", "zigexec.execution.sender.Sender.clone: sender does not support cloning" },
        .{ "channel_lease_send", "zigexec.sync.Channel.send: use sendOwned(&item) for channel_owned types" },
        .{ "channel_nested_owned_send", "zigexec.sync.Channel.send: wrap nested unique handles in a channel_owned type and use sendOwned" },
        .{ "bulk_width", "zigexec.parallel: width must be positive" },
        .{ "optional_arity", "zigexec.stoppedAsOptional: expected exactly one success value" },
        .{ "owned_metadata", "OwnedMessage requires metadata with independent value storage" },
        .{ "owned_const_result", "zigexec.receiver: incompatible setValue success payload" },
        .{ "split_owned_receive", "zigexec.split: cannot share a unique owned result; consume it before split" },
        .{ "channel_owned_send", "zigexec.sync.Channel.send: use sendOwned(&item) for channel_owned types" },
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
    const test_provided = b.step("test-echo-multishot", "Test provided-buffer echo and buffer exhaustion on Linux 6.0+");
    const receive_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/recv_loop.zig"),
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

    for ([_]*std.Build.Step.Compile{ io_tests, io_example, echo_example, micro }) |artifact| {
        enableNewElfLinker(artifact);
    }
}

fn enableNewElfLinker(artifact: *std.Build.Step.Compile) void {
    // Keep every project artifact on LLVM so benchmark and test codegen use
    // the same backend as the external Zig implementations we compare with.
    artifact.use_llvm = true;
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
