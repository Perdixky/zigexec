const std = @import("std");
const blocking = @import("../detail/blocking.zig");
const ex = @import("../root.zig");
const lifetime = @import("../scopes/driver.zig");
const core = @import("../execution/protocol.zig");
const resource = @import("../io/resource.zig");
const callable = @import("../detail/callable.zig");
const Empty = ex.Values(.{});
const default_join_scheduler: ex.InlineScheduler = .{};

pub const Options = struct {
    max_connections: usize = 128,
    allocator: ?std.mem.Allocator = null,
    max_sessions: ?usize = null,
    no_buffers: ?*usize = null,
    provided_buffers: ?BufferOptions = null,
    shutdown_timeout_ns: ?u64 = 5 * std.time.ns_per_s,
    session_errors: enum { ignore, fail_fast } = .ignore,
};

pub const BufferOptions = struct {
    group: u16,
    count: u16 = 512,
    multishot: bool = true,
    private_buffer_limit: ?usize = null,
};

fn Service(comptime Listener: type, comptime F: type) type {
    const C = Listener.Context;
    const Owner = Listener.ConnectionOwner;
    const View = Owner.View;
    const Result = callable.InvokeResult(F, ex.Values(.{View}));
    const Work = callable.Payload(Result);
    const Accept = Listener.Accept;
    const SemaphoreAcquire = @TypeOf(@as(*ex.sync.Semaphore, undefined).acquire());

    return struct {
        listener: Listener,
        options: Options,
        handler: F,
        pub const Values = Empty;
        const Self = @This();

        const State = struct {
            options: Options,
            handler: F,
            listener: Listener,
            scope: ex.CountingScope = .{},
            permits: ex.sync.Semaphore = undefined,
            mutex: blocking.Mutex = .{},
            failure: ?anyerror = null,
            allocator: std.mem.Allocator = undefined,
            pool: ?*ex.IoUring.ProvidedBufferPool = null,
            admitted: usize = 0,

            fn dispatch(self: *State, session: *Session) void {
                session.owner.setReceivePool(self.pool);
                const view = session.owner.view();
                const result = callable.invokeStored(&session.handler, @as(ex.Values(.{View}), .{view}));
                const work = if (@typeInfo(Result) == .error_union) result catch |err| {
                    session.close(err);
                    return;
                } else result;
                session.phase = .{ .work = undefined };
                ex.connectInto(&session.phase.work, work, session);
                session.phase.work.start();
            }

            fn recordError(self: *State, err: anyerror) void {
                if (self.options.session_errors == .ignore) return;
                self.mutex.lock();
                const first = self.failure == null;
                if (first) self.failure = err;
                self.mutex.unlock();
                if (first) _ = self.scope.requestStop();
            }

            const Session = struct {
                pub const defers_cleanup = true;
                const Shutdown = ex.time.WithOptionalTimeout(C, View.ShutdownWrite);
                service: *State,
                env: ex.Env,
                owner: Owner = .{},
                admission: ?Listener.Admission,
                accept_failure: *const fn (*anyopaque, ?anyerror) void,
                handler: F,
                association: ex.CountingScope.Association,
                // Mutually exclusive lifecycle phases share one union to keep per-session heap size compact.
                phase: union {
                    accept: ex.meta.OperationOf(Accept, AcceptReceiver),
                    work: ex.Connection(Work, *Session),
                    shutdown: ex.meta.OperationOf(Shutdown, ShutdownReceiver),
                    close: ex.meta.OperationOf(Owner.Close, CloseReceiver),
                } = undefined,
                failure: ?anyerror = null,

                fn begin(self: *Session) void {
                    const accept = self.service.listener.acceptWithAdmission(&self.owner, .{ .context = self, .run = admitted });
                    self.phase = .{ .accept = undefined };
                    core.connectChild(&self.phase.accept, accept, AcceptReceiver{ .session = self });
                    self.phase.accept.start();
                }
                fn admitted(context: *anyopaque) void {
                    const self: *Session = @ptrCast(@alignCast(context));
                    const admission = self.admission.?;
                    self.admission = null;
                    admission.run(admission.context);
                }
                const AcceptReceiver = struct {
                    session: *Session,
                    pub fn getEnv(self: @This()) ex.Env {
                        return self.session.env;
                    }
                    pub fn setValue(self: @This(), _: *const Empty) void {
                        self.session.service.dispatch(self.session);
                    }
                    pub fn setError(self: @This(), err: anyerror) void {
                        self.failure(err);
                    }
                    pub fn setStopped(self: @This()) void {
                        self.failure(null);
                    }
                    fn failure(self: @This(), err: ?anyerror) void {
                        const session = self.session;
                        const admission = session.admission;
                        const notify = session.accept_failure;
                        session.finish(if (admission == null) err else null);
                        if (admission) |waiting| notify(waiting.context, err);
                    }
                };

                pub fn getEnv(self: *Session) ex.Env {
                    return self.env;
                }
                pub fn setValue(self: *Session, _: *const Work.Values) void {
                    ex.cleanupOperation(&self.phase.work, Retired{ .session = self, .err = null });
                }
                pub fn setError(self: *Session, err: anyerror) void {
                    ex.cleanupOperation(&self.phase.work, Retired{ .session = self, .err = err });
                }
                pub fn setStopped(self: *Session) void {
                    ex.cleanupOperation(&self.phase.work, Retired{ .session = self, .err = null });
                }
                const Retired = struct {
                    session: *Session,
                    err: ?anyerror,
                    pub fn run(self: @This()) void {
                        if (self.err == null and self.session.owner.needsCloseNotify()) {
                            const session = self.session;
                            const shutdown_sender = session.owner.view().shutdownWrite();
                            session.phase = .{ .shutdown = undefined };
                            core.connectChild(
                                &session.phase.shutdown,
                                ex.time.withOptionalTimeout(session.owner.context(), shutdown_sender, session.service.options.shutdown_timeout_ns),
                                ShutdownReceiver{ .session = session },
                            );
                            return session.phase.shutdown.start();
                        }
                        self.session.close(self.err);
                    }
                };
                fn close(self: *Session, err: ?anyerror) void {
                    self.failure = err;
                    self.phase = .{ .close = undefined };
                    core.connectChild(&self.phase.close, self.owner.close(), CloseReceiver{ .session = self });
                    self.phase.close.start();
                }
                fn finish(self: *Session, close_error: ?anyerror) void {
                    const service = self.service;
                    const failure: ?anyerror = if (self.failure) |err| err else close_error;
                    var association = self.association.take();
                    service.allocator.destroy(self);
                    if (failure) |err| service.recordError(err);
                    service.permits.release() catch unreachable;
                    association.deinit();
                }
                const ShutdownReceiver = struct {
                    session: *Session,
                    pub fn getEnv(self: @This()) ex.Env {
                        return self.session.env;
                    }
                    pub fn setValue(self: @This(), _: *const Empty) void {
                        self.retire(null);
                    }
                    pub fn setError(self: @This(), err: anyerror) void {
                        self.retire(if (err == error.WriteClosed or err == error.TimedOut) null else err);
                    }
                    pub fn setStopped(self: @This()) void {
                        self.retire(null);
                    }
                    fn retire(self: @This(), err: ?anyerror) void {
                        ex.cleanupOperation(&self.session.phase.shutdown, AfterShutdown{ .session = self.session, .err = err });
                    }
                    const AfterShutdown = struct {
                        session: *Session,
                        err: ?anyerror,
                        pub fn run(self: @This()) void {
                            self.session.close(self.err);
                        }
                    };
                };
                const CloseReceiver = struct {
                    session: *Session,
                    pub fn getEnv(_: @This()) ex.UnstoppableEnv {
                        return .{};
                    }
                    pub fn setValue(self: @This(), _: *const Empty) void {
                        self.session.finish(null);
                    }
                    pub fn setError(self: @This(), err: anyerror) void {
                        self.session.finish(err);
                    }
                    pub fn setStopped(_: @This()) void {
                        unreachable;
                    }
                };
            };
        };

        const Round = struct {
            state: *State,
            pub const Values = ex.Values(.{bool});
            pub fn Operation(comptime R: type) type {
                return struct {
                    state: *State,
                    receiver: ex.TypedReceiver(Round.Values, R),
                    permit: ex.meta.OperationOf(SemaphoreAcquire, PermitReceiver) = undefined,
                    const Op = @This();

                    pub fn start(self: *Op) void {
                        core.connectChild(&self.permit, self.state.permits.acquire(), PermitReceiver{ .op = self });
                        self.permit.start();
                    }
                    const PermitReceiver = struct {
                        op: *Op,
                        pub fn getEnv(self: @This()) ex.EnvOf(R) {
                            return self.op.receiver.getEnv();
                        }
                        pub fn setValue(self: @This(), _: *const Empty) void {
                            const op = self.op;
                            var association = op.state.scope.getToken().tryAssociate();
                            if (!association.isEngaged()) {
                                op.state.permits.release() catch unreachable;
                                return op.receiver.setStopped();
                            }
                            const session = op.state.allocator.create(State.Session) catch |err| {
                                association.deinit();
                                op.state.permits.release() catch unreachable;
                                return op.receiver.setError(err);
                            };
                            session.* = .{
                                .service = op.state,
                                .handler = op.state.handler,
                                .association = association.take(),
                                .env = self.getEnv().toDynamic().withStopToken(op.state.scope.stop.token()),
                                .admission = .{ .context = op, .run = admitted },
                                .accept_failure = acceptFailed,
                            };
                            session.begin();
                        }
                        pub fn setError(self: @This(), err: anyerror) void {
                            self.op.receiver.setError(err);
                        }
                        pub fn setStopped(self: @This()) void {
                            self.op.receiver.setStopped();
                        }
                    };
                    fn admitted(context: *anyopaque) void {
                        const op: *Op = @ptrCast(@alignCast(context));
                        op.state.admitted += 1;
                        const done = if (op.state.options.max_sessions) |limit| op.state.admitted >= limit else false;
                        op.receiver.setValue(&Round.Values{done});
                    }
                    fn acceptFailed(context: *anyopaque, result: ?anyerror) void {
                        const op: *Op = @ptrCast(@alignCast(context));
                        const err = result orelse return op.receiver.setStopped();
                        switch (err) {
                            error.ConnectionAborted,
                            error.ConnectionReset,
                            error.NetworkDown,
                            error.NetworkReset,
                            error.NetworkUnreachable,
                            error.HostDown,
                            error.HostUnreachable,
                            error.NoNetwork,
                            error.ProtocolError,
                            error.ProtocolUnavailable,
                            error.Interrupted,
                            => op.receiver.setValue(&.{false}),
                            else => op.receiver.setError(err),
                        }
                    }
                };
            }
            pub fn connectInto(self: Round, out: anytype, receiver: anytype) void {
                out.* = .{ .state = self.state, .receiver = .init(receiver) };
            }
        };

        pub fn Operation(comptime R: type) type {
            const Producer = ex.RepeatUntil(ex.Sender(Round));
            const Running = lifetime.Running(Producer);
            return struct {
                state: State,
                receiver: ex.TypedReceiver(Empty, R),
                running: ex.meta.OperationOf(Running, *Op) = undefined,
                started: bool = false,
                pool: ?ex.IoUring.ProvidedBufferPool = null,
                setup_task: if (C == *ex.IoUring) ex.ScheduleTask else void = if (C == *ex.IoUring) .{ .run = setupPool } else {},
                retire_task: if (C == *ex.IoUring) ex.ScheduleTask else void = if (C == *ex.IoUring) .{ .run = retirePool } else {},
                result: ex.Completion(Empty) = undefined,
                const Op = @This();

                pub fn getEnv(self: *Op) ex.Env {
                    var env = self.receiver.getEnv().toDynamic();
                    env.allocator = self.state.allocator;
                    if (env.start_scheduler == null) env.start_scheduler = ex.StartScheduler.init(&default_join_scheduler);
                    return env;
                }
                pub fn start(self: *Op) void {
                    const env = self.receiver.getEnv();
                    if (self.state.options.max_sessions == 0) return self.receiver.setValue(&.{});
                    if (env.stop_token.stopRequested()) return self.receiver.setStopped();
                    self.state.allocator = self.state.options.allocator orelse env.getAllocator() catch |err| return self.receiver.setError(err);
                    self.state.permits = ex.sync.Semaphore.init(self.state.options.max_connections, self.state.options.max_connections) catch |err| return self.receiver.setError(err);
                    if (self.state.options.provided_buffers != null and !self.state.listener.owner.isTls()) {
                        if (comptime C != *ex.IoUring) return self.receiver.setError(error.OperationNotSupported);
                        const context = self.state.listener.owner.context();
                        context.pinRetirement() catch |err| return self.receiver.setError(err);
                        context.postRetirement(&self.setup_task);
                    } else self.run();
                }

                fn setupPool(task: *ex.ScheduleTask) void {
                    const self: *Op = @fieldParentPtr("setup_task", task);
                    const context = self.state.listener.owner.context();
                    const options = self.state.options.provided_buffers.?;
                    if (self.getEnv().stop_token.stopRequested()) {
                        context.unpinRetirement();
                        return self.receiver.setStopped();
                    }
                    const pool = ex.IoUring.ProvidedBufferPool.init(self.state.allocator, context, options.group, options.count, options.multishot) catch |err| {
                        context.unpinRetirement();
                        if (err == error.OperationNotSupported) return self.run();
                        return self.receiver.setError(err);
                    };
                    self.pool = pool;
                    self.pool.?.private_buffer_limit = options.private_buffer_limit orelse self.state.options.max_connections;
                    self.state.pool = &self.pool.?;
                    self.run();
                }

                fn run(self: *Op) void {
                    const producer = ex.asSender(Round{ .state = &self.state }).repeatUntil();
                    core.connectChild(&self.running, lifetime.run(&self.state.scope, producer), self);
                    self.started = true;
                    self.running.start();
                }
                pub fn cleanup(self: *Op, continuation: anytype) void {
                    if (self.started) ex.cleanupOperation(&self.running, continuation) else continuation.run();
                }
                fn finish(self: *Op, result: ex.Completion(Empty)) void {
                    self.state.scope.deinit();
                    self.result = if (self.state.failure) |err| .{ .err = err } else result;
                    if (C == *ex.IoUring and self.pool != null)
                        return self.state.listener.owner.context().postRetirement(&self.retire_task);
                    self.receiver.complete(&self.result);
                }

                fn retirePool(task: *ex.ScheduleTask) void {
                    const self: *Op = @fieldParentPtr("retire_task", task);
                    const context = self.state.listener.owner.context();
                    if (self.state.options.no_buffers) |counter| counter.* = self.pool.?.no_buffers;
                    self.pool.?.deinit();
                    self.pool = null;
                    context.unpinRetirement();
                    self.receiver.complete(&self.result);
                }
                pub fn setValue(self: *Op, _: *const Empty) void {
                    self.finish(.{ .value = .{} });
                }
                pub fn setError(self: *Op, err: anyerror) void {
                    self.finish(.{ .err = err });
                }
                pub fn setStopped(self: *Op) void {
                    self.finish(.stopped);
                }
            };
        }
        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .state = .{ .options = self.options, .handler = self.handler, .listener = self.listener }, .receiver = .init(receiver) };
        }
    };
}

pub fn Serve(comptime Listener: type, comptime Handler: type) type {
    return ex.Sender(resource.Guard(ex.Sender(Service(Listener, callable.Stored(Handler)))));
}

pub fn serve(listener: anytype, options: Options, handler: anytype) Serve(@TypeOf(listener), @TypeOf(handler)) {
    return resource.guard(listener.control(), ex.asSender(Service(@TypeOf(listener), callable.Stored(@TypeOf(handler))){
        .listener = listener,
        .options = options,
        .handler = handler,
    }));
}
