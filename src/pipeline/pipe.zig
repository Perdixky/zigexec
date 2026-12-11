//! Synchronous data transforms. A cursor yields at most one output per step.
const cb = @import("../callbacks/init.zig");
const callable = @import("../detail/callable.zig");
const files = @import("../io/pipe.zig");
pub const ReadEnd = files.ReadEnd;
pub const WriteEnd = files.WriteEnd;
pub const ReadView = files.ReadView;
pub const WriteView = files.WriteView;
pub const Options = files.Options;
pub const Open = files.Open;
pub const open = files.open;
pub const openInto = files.openInto;
pub const Readable = files.Readable;
pub const Writable = files.Writable;
pub const Copy = files.Copy;
pub const readable = files.readable;
pub const writable = files.writable;
pub const copy = files.copy;

pub fn Step(comptime T: type) type {
    return union(enum) { output: T, need_input, done };
}

pub fn Return(comptime method: anytype) type {
    return @typeInfo(@TypeOf(method)).@"fn".return_type.?;
}

pub fn Argument(comptime method: anytype) type {
    return @typeInfo(@TypeOf(method)).@"fn".param_types[1] orelse
        @compileError("zigexec.sender: pipe accept must take a typed input");
}

fn Payload(comptime T: type) type {
    return if (@typeInfo(T) == .error_union) @typeInfo(T).error_union.payload else T;
}

pub fn identity() Identity {
    return .{};
}

pub const Identity = struct {
    pub fn State(comptime T: type) type {
        return Item(T, T, .identity, void, T);
    }
    pub fn init(_: @This(), comptime T: type) State(T) {
        return .{ .config = {} };
    }
};

pub fn map(comptime callback: anytype, args: anytype) Map(cb.Resolved(callback, @TypeOf(args)), .{}) {
    return .{ .callback = cb.init(callback, args) };
}
pub fn Map(comptime Callback: anytype, comptime arg_types: anytype) type {
    const C = cb.Type(Callback, arg_types);
    return struct {
        callback: C,
        pub fn State(comptime T: type) type {
            const Result = callable.CheckedResult(C, @Tuple(&.{T}), "pipe.map");
            return Item(T, Payload(Result), .map, C, Result);
        }
        pub fn init(self: @This(), comptime T: type) State(T) {
            return .{ .config = self.callback };
        }
    };
}

pub fn filter(comptime callback: anytype, args: anytype) Filter(cb.Resolved(callback, @TypeOf(args)), .{}) {
    return .{ .callback = cb.init(callback, args) };
}
pub fn Filter(comptime Callback: anytype, comptime arg_types: anytype) type {
    const C = cb.Type(Callback, arg_types);
    return struct {
        callback: C,
        pub fn State(comptime T: type) type {
            const Result = callable.CheckedResult(C, @Tuple(&.{T}), "pipe.filter");
            if (Payload(Result) != bool)
                @compileError("zigexec.pipe.filter: callback must return bool or !bool; got " ++ @typeName(Payload(Result)));
            return Item(T, T, .filter, C, Result);
        }
        pub fn init(self: @This(), comptime T: type) State(T) {
            return .{ .config = self.callback };
        }
    };
}

pub fn take(count: usize) Take {
    return .{ .count = count };
}
pub const Take = struct {
    count: usize,
    pub fn State(comptime T: type) type {
        return Item(T, T, .take, usize, T);
    }
    pub fn init(self: @This(), comptime T: type) State(T) {
        return .{ .config = self.count };
    }
};

fn Item(comptime T: type, comptime U: type, comptime kind: enum { identity, map, filter, take }, comptime Config: type, comptime Result: type) type {
    const fallible = switch (kind) {
        .map, .filter => @typeInfo(Result) == .error_union,
        else => false,
    };
    return struct {
        config: Config,
        item: ?T = null,
        ended: bool = false,
        pub const Output = U;

        pub fn wantsInput(self: *const @This()) bool {
            return if (kind == .take) self.config != 0 else true;
        }
        pub fn accept(self: *@This(), input: T) void {
            self.item = input;
        }
        pub fn endInput(self: *@This()) void {
            self.ended = true;
        }
        pub fn step(self: *@This()) if (fallible) anyerror!Step(U) else Step(U) {
            if (kind == .take and self.config == 0) return .done;
            const input = self.item orelse return if (self.ended) .done else .need_input;
            self.item = null;
            switch (kind) {
                .map => {
                    const out = callable.invokeStored(&self.config, .{input});
                    return .{ .output = if (fallible) try out else out };
                },
                .filter => {
                    const keep = callable.invokeStored(&self.config, .{input});
                    if (!(if (fallible) try keep else keep)) return .need_input;
                },
                .take => self.config -= 1,
                .identity => {},
            }
            return .{ .output = input };
        }
    };
}

pub fn chunk(comptime capacity: usize) Chunk(capacity) {
    return .{};
}
pub fn Chunk(comptime capacity: usize) type {
    if (capacity == 0) @compileError("zigexec.pipe.chunk: capacity must be positive");
    return struct {
        pub fn State(comptime T: type) type {
            if (hasBorrow(T)) @compileError("zigexec.pipe.chunk: map borrowed inputs to independent values before batching");
            return struct {
                batch: Output = .{ .items = undefined, .len = 0 },
                ended: bool = false,
                pub const Output = struct {
                    items: [capacity]T,
                    len: usize,

                    pub fn slice(self: *const @This()) []const T {
                        return self.items[0..self.len];
                    }
                };
                pub fn accept(self: *@This(), input: T) void {
                    self.batch.items[self.batch.len] = input;
                    self.batch.len += 1;
                }
                pub fn endInput(self: *@This()) void {
                    self.ended = true;
                }
                pub fn step(self: *@This()) Step(Output) {
                    if (self.batch.len == capacity or (self.ended and self.batch.len != 0)) {
                        const batch = self.batch;
                        self.batch.len = 0;
                        return .{ .output = batch };
                    }
                    return if (self.ended) .done else .need_input;
                }
            };
        }
        pub fn init(_: @This(), comptime T: type) State(T) {
            return .{};
        }
    };
}

pub fn hasBorrow(comptime T: type) bool {
    switch (@typeInfo(T)) {
        .pointer => return true,
        .array => |a| return hasBorrow(a.child),
        .optional => |o| return hasBorrow(o.child),
        .error_union => |e| return hasBorrow(e.payload),
        .vector => |v| return hasBorrow(v.child),
        .@"struct" => |s| for (s.field_types) |field| {
            if (hasBorrow(field)) return true;
        },
        .@"union" => |u| for (u.field_types) |field| {
            if (hasBorrow(field)) return true;
        },
        else => {},
    }
    return false;
}

pub fn chain(left: anytype, right: anytype) Chain(@TypeOf(left), @TypeOf(right)) {
    return .{ .left = left, .right = right };
}
pub fn Chain(comptime Left: type, comptime Right: type) type {
    return struct {
        left: Left,
        right: Right,
        pub fn State(comptime T: type) type {
            const L = Left.State(T);
            const R = Right.State(L.Output);
            return struct {
                left: L,
                right: R,
                left_done: bool = false,
                pub const Output = R.Output;

                pub fn wantsInput(self: *const @This()) bool {
                    return (!@hasDecl(L, "wantsInput") or self.left.wantsInput()) and
                        (!@hasDecl(R, "wantsInput") or self.right.wantsInput());
                }
                pub fn accept(self: *@This(), value: T) anyerror!void {
                    return self.left.accept(value);
                }
                pub fn endInput(self: *@This()) anyerror!void {
                    return self.left.endInput();
                }
                pub fn step(self: *@This()) anyerror!Step(Output) {
                    while (true) {
                        switch (try @as(anyerror!Step(R.Output), self.right.step())) {
                            .need_input => {},
                            else => |result| return result,
                        }
                        if (self.left_done) return error.PipeRequestedInputAfterEnd;
                        switch (try @as(anyerror!Step(L.Output), self.left.step())) {
                            .need_input => return .need_input,
                            .output => |item| try @as(anyerror!void, self.right.accept(item)),
                            .done => {
                                self.left_done = true;
                                try @as(anyerror!void, self.right.endInput());
                            },
                        }
                    }
                }
            };
        }
        pub fn init(self: @This(), comptime T: type) State(T) {
            return .{ .left = self.left.init(T), .right = self.right.init(Left.State(T).Output) };
        }
    };
}
