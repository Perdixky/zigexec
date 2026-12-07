const std = @import("std");
const ex = @import("../root.zig");
const lifetime = @import("service_lifetime.zig");
const net = @import("root.zig");
const core = @import("../execution/protocol.zig");
const callable = @import("../detail/callable.zig");
const res = @import("../io/resource.zig");
const os = @import("../io/linux.zig");
const Empty = ex.Values(.{});
const default_join_scheduler: ex.InlineScheduler = .{};

pub const Options = struct {
    listen: net.ListenOptions = .{},
    max_connections: usize = 128,
    tcp_nodelay: bool = false,
    allocator: ?std.mem.Allocator = null,
    pool: ?*ex.IoUring.ProvidedBufferPool = null,
    provided_buffers: ?BufferOptions = null,
    session_errors: enum { ignore, fail_fast } = .ignore,
};

pub const BufferOptions = struct {
    group: u16,
    count: u16 = 512,
    multishot: bool = true,
    private_buffer_limit: ?usize = null,
};

fn Service(comptime C: type, comptime F: type) type {
    const View = net.TcpStreamView(C);
    const Result = callable.InvokeResult(F, ex.Values(.{View}));
    const Work = callable.Payload(Result);
    const Accept = net.ListenerView(C).AcceptRaw;
    const SemaphoreAcquire = @TypeOf(@as(*ex.sync.Semaphore, undefined).acquire());

    return struct {
        listener: net.ListenerView(C),
        options: Options,
        handler: F,
        pub const Values = Empty;
        const Self = @This();

        const State = struct {
            options: Options,
            handler: F,
            listener: net.ListenerView(C),
            scope: ex.CountingScope = .{},
            permits: ex.sync.Semaphore = undefined,
            mutex: @import("../detail/sync.zig").Mutex = .{},
            failure: ?anyerror = null,
            allocator: std.mem.Allocator = undefined,

            fn dispatch(self: *State, incoming: res.Acquired(C, net.Endpoint), env: ex.Env) !void {
                errdefer os.close(incoming.fd) catch {};
                if (env.stop_token.stopRequested()) return error.Canceled;
                if (self.options.tcp_nodelay and incoming.meta != .unix) {
                    const linux = std.os.linux;
                    const one: i32 = 1;
                    _ = try os.checked(linux.setsockopt(incoming.fd, linux.IPPROTO.TCP, linux.TCP.NODELAY, std.mem.asBytes(&one).ptr, @sizeOf(i32)));
                }
                var association = self.scope.getToken().tryAssociate();
                if (!association.isEngaged()) return error.Canceled;
                errdefer association.deinit();
                const session = try self.allocator.create(Session);
                session.* = .{
                    .service = self,
                    .handler = self.handler,
                    .association = association.take(),
                    .env = env.withStopToken(self.scope.stop.token()),
                };
                session.owner.adopt(incoming.context, incoming.fd);
                var view = session.owner.view();
                view.pool = self.options.pool;
                const result = callable.invokeStored(&session.handler, @as(ex.Values(.{View}), .{view}));
                const work = if (@typeInfo(Result) == .error_union) result catch |err| {
                    session.close(err);
                    return;
                } else result;
                ex.connectInto(&session.work, work, session);
                session.work.start();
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
                service: *State,
                env: ex.Env,
                owner: net.TcpStream(C) = .{},
                handler: F,
                association: ex.CountingScope.Association,
                work: ex.Connection(Work, *Session) = undefined,
                close_op: ex.meta.OperationOf(net.TcpStream(C).Close, CloseReceiver) = undefined,
                failure: ?anyerror = null,

                pub fn getEnv(self: *Session) ex.Env {
                    return self.env;
                }
                pub fn setValue(self: *Session, _: *const Work.Values) void {
                    ex.cleanupOperation(&self.work, Retired{ .session = self, .err = null });
                }
                pub fn setError(self: *Session, err: anyerror) void {
                    ex.cleanupOperation(&self.work, Retired{ .session = self, .err = err });
                }
                pub fn setStopped(self: *Session) void {
                    ex.cleanupOperation(&self.work, Retired{ .session = self, .err = null });
                }
                const Retired = struct {
                    session: *Session,
                    err: ?anyerror,
                    pub fn run(self: @This()) void {
                        self.session.close(self.err);
                    }
                };
                fn close(self: *Session, err: ?anyerror) void {
                    self.failure = err;
                    core.connectChild(&self.close_op, self.owner.close(), CloseReceiver{ .session = self });
                    self.close_op.start();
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
            pub const Values = Empty;
            pub fn Operation(comptime R: type) type {
                return struct {
                    state: *State,
                    receiver: ex.TypedReceiver(Empty, R),
                    permit: ex.meta.OperationOf(SemaphoreAcquire, PermitReceiver) = undefined,
                    accept: ex.meta.OperationOf(Accept, AcceptReceiver) = undefined,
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
                            core.connectChild(&op.accept, op.state.listener.acceptRaw(), AcceptReceiver{ .op = op });
                            op.accept.start();
                        }
                        pub fn setError(self: @This(), err: anyerror) void {
                            self.op.receiver.setError(err);
                        }
                        pub fn setStopped(self: @This()) void {
                            self.op.receiver.setStopped();
                        }
                    };
                    const AcceptReceiver = struct {
                        op: *Op,
                        pub fn getEnv(self: @This()) ex.EnvOf(R) {
                            return self.op.receiver.getEnv();
                        }
                        pub fn setValue(self: @This(), values: *const Accept.Values) void {
                            const op = self.op;
                            op.state.dispatch(values[0], self.getEnv().toDynamic()) catch |err| {
                                op.state.permits.release() catch unreachable;
                                if (err == error.Canceled) return op.receiver.setStopped();
                                return op.receiver.setError(err);
                            };
                            op.receiver.setValue(&.{});
                        }
                        pub fn setError(self: @This(), err: anyerror) void {
                            const op = self.op;
                            op.state.permits.release() catch unreachable;
                            switch (err) {
                                error.ConnectionAborted,
                                error.NetworkDown,
                                error.NetworkReset,
                                error.NetworkUnreachable,
                                error.HostDown,
                                error.HostUnreachable,
                                error.NoNetwork,
                                error.ProtocolError,
                                error.ProtocolUnavailable,
                                error.Interrupted,
                                => op.receiver.setValue(&.{}),
                                else => op.receiver.setError(err),
                            }
                        }
                        pub fn setStopped(self: @This()) void {
                            self.op.state.permits.release() catch unreachable;
                            self.op.receiver.setStopped();
                        }
                    };
                };
            }
            pub fn connectInto(self: Round, out: anytype, receiver: anytype) void {
                out.* = .{ .state = self.state, .receiver = .init(receiver) };
            }
        };

        pub fn Operation(comptime R: type) type {
            const Producer = ex.Repeat(ex.Sender(Round));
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
                    if (env.stop_token.stopRequested()) return self.receiver.setStopped();
                    self.state.allocator = self.state.options.allocator orelse env.getAllocator() catch |err| return self.receiver.setError(err);
                    self.state.permits = ex.sync.Semaphore.init(self.state.options.max_connections, self.state.options.max_connections) catch |err| return self.receiver.setError(err);
                    if (self.state.options.provided_buffers != null) {
                        if (comptime C != *ex.IoUring) return self.receiver.setError(error.OperationNotSupported);
                        if (self.state.options.pool != null) return self.receiver.setError(error.ConflictingBufferPools);
                        const context = self.state.listener.context;
                        context.pinRetirement() catch |err| return self.receiver.setError(err);
                        context.postRetirement(&self.setup_task);
                    } else self.run();
                }

                fn setupPool(task: *ex.ScheduleTask) void {
                    const self: *Op = @fieldParentPtr("setup_task", task);
                    const context = self.state.listener.context;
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
                    self.state.options.pool = &self.pool.?;
                    self.run();
                }

                fn run(self: *Op) void {
                    const producer = ex.asSender(Round{ .state = &self.state }).repeat();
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
                        return self.state.listener.context.postRetirement(&self.retire_task);
                    self.receiver.complete(&self.result);
                }

                fn retirePool(task: *ex.ScheduleTask) void {
                    const self: *Op = @fieldParentPtr("retire_task", task);
                    const context = self.state.listener.context;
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

fn UseListener(comptime C: type, comptime F: type) type {
    return struct {
        handler: F,
        options: Options,
        pub fn call(self: @This(), listener: net.ListenerView(C)) ServeOn(C, F) {
            return serveOn(listener, self.options, self.handler);
        }
    };
}

pub fn Serve(comptime C: type, comptime F: type) type {
    return net.WithListener(C, UseListener(C, callable.Stored(F)));
}

pub fn serve(context: anytype, endpoint: net.Endpoint, options: Options, handler: anytype) Serve(@TypeOf(context), @TypeOf(handler)) {
    return net.withListener(context, endpoint, options.listen, UseListener(@TypeOf(context), callable.Stored(@TypeOf(handler))){ .handler = handler, .options = options });
}

pub fn ServeOn(comptime C: type, comptime Handler: type) type {
    return ex.Sender(Service(C, callable.Stored(Handler)));
}

/// Run the bounded accept loop on an already-bound listener.
pub fn serveOn(listener: anytype, options: Options, handler: anytype) ServeOn(@FieldType(@TypeOf(listener), "context"), @TypeOf(handler)) {
    const S = Service(@FieldType(@TypeOf(listener), "context"), callable.Stored(@TypeOf(handler)));
    return ex.asSender(S{ .listener = listener, .options = options, .handler = handler });
}
