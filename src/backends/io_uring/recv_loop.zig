//! Consume one borrowed buffer at a time. A single connected pull keeps the
//! kernel request alive across rounds, including when a callback suspends.
const ex = @import("../../root.zig");
const Next = @import("recv_buffer.zig").Next;

pub const Pool = @import("buffer_pool.zig").Pool;

pub const RecvLoop = struct {
    pool: *Pool,
    fd: i32,

    pub const Item = []const u8;

    pub fn Run(comptime C: type) type {
        return ex.Just(.{}).LetValue(Consume(C), .{});
    }

    pub fn run(self: RecvLoop, handler: anytype) Run(@TypeOf(handler)) {
        return ex.just(.{}).letValue(Consume(@TypeOf(handler)), .{ .loop = self, .handler = handler });
    }

    fn Consume(comptime C: type) type {
        return struct {
            loop: RecvLoop,
            handler: C,
            input_error: ?anyerror = null,

            const Self = @This();
            const Choice = union(enum) {
                eof: ex.Just(.{bool}),
                consume: @TypeOf(@as(C, undefined).onBytes(@as(Item, undefined))),
            };
            const Round = ex.Sender(Next(C)).LetValue(consume, .{*Self});
            const Body = Round.RepeatUntil.Retire.UponError(failed, .{*Self}).LetValue(finished, .{*Self});

            pub fn call(self: *Self) Body {
                self.input_error = null;
                const next = Next(C){
                    .pool = self.loop.pool,
                    .fd = self.loop.fd,
                    .handler = &self.handler,
                    .input_error = &self.input_error,
                };
                // letValue retires the callback before resetting the pull. The
                // final retire also drains a live multishot on early exit.
                return ex.asSender(next).letValue(consume, .{self}).repeatUntil().retire()
                    .uponError(failed, .{self}).letValue(finished, .{self});
            }

            fn consume(self: *Self, item: ?Item) ex.VariantSender(Choice) {
                const bytes = item orelse return ex.variantSender(Choice{ .eof = ex.just(true) });
                return ex.variantSender(Choice{ .consume = self.handler.onBytes(bytes) });
            }

            // A receive can fail while the last callback runs on another
            // thread. Read its status only after the reactor has retired it.
            fn failed(self: *Self, err: anyerror) anyerror!void {
                return self.input_error orelse err;
            }

            fn finished(self: *Self) anyerror!ex.UnlessStopRequested {
                if (self.input_error) |err| return err;
                return ex.unlessStopRequested();
            }
        };
    }
};
