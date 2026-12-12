//! Decode each provided buffer through the connection's shared framing state.
const fluent = @import("../execution/sender.zig");
const types = @import("../types.zig");
const immediate = @import("../senders/immediate.zig");
const pipeline_source = @import("../pipeline/source.zig");
const port = @import("../pipeline/port.zig");
const IoUring = @import("../backends/io_uring/context.zig");
const core = @import("../execution/protocol.zig");
const message = @import("message.zig");
const FromPull = pipeline_source.FromPull;
const Flow = pipeline_source.Flow;
const FlowValues = @Tuple(&.{Flow});

pub fn PooledSource(comptime Owner: type, comptime Producer: type, comptime Read: type, comptime Consumed: type) type {
    return struct {
        owner: *Owner,
        options: message.ReceiveOptions,
        pub const port_direction: port.Direction = .pull;
        pub const Item = FromPull(Producer).Item;
        const Self = @This();

        pub fn feed(self: Self, consumer: anytype) fluent.Sender(Receive(@TypeOf(consumer))) {
            return fluent.asSender(Receive(@TypeOf(consumer)){ .source = self, .consumer = consumer });
        }

        fn Receive(comptime C: type) type {
            const Plain = FromPull(Producer).Feed(C);
            const Finish = @TypeOf(@as(C, undefined).finish());
            return struct {
                source: Self,
                consumer: C,
                pub const Values = Finish.Values;

                pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
                    out.* = .{ .source = self.source, .consumer = self.consumer, .receiver = .init(receiver) };
                }

                pub fn Operation(comptime R: type) type {
                    return struct {
                        source: Self,
                        consumer: C,
                        receiver: core.TypedReceiver(Values, R),
                        active: union { plain: core.OperationOf(Plain, Forward), selected: Selected } = undefined,
                        const Op = @This();

                        pub fn start(self: *Op) void {
                            const slot = &self.source.owner.slot;
                            const data = &slot.data;
                            if (data.pool == null or data.hasSession()) {
                                const plain = pipeline_source.fromPull(Producer{ .owner = self.source.owner, .options = self.source.options });
                                self.active = .{ .plain = undefined };
                                core.connectChild(&self.active.plain, plain.feed(self.consumer), Forward{ .op = self });
                                return self.active.plain.start();
                            }
                            if (data.pool.?.context != slot.context()) return self.receiver.setError(error.BufferPoolContextMismatch);
                            if (data.reader.swap(true, .acq_rel)) return self.receiver.setError(error.ResourceBusy);
                            self.active = .{ .selected = .{ .parent = self } };
                            self.active.selected.start();
                        }

                        const Forward = struct {
                            op: *Op,
                            pub fn getEnv(self: @This()) core.EnvOf(R) {
                                return self.op.receiver.getEnv();
                            }
                            pub fn setValue(self: @This(), values: *const Values) void {
                                self.op.receiver.setValue(values);
                            }
                            pub fn setError(self: @This(), err: anyerror) void {
                                self.op.receiver.setError(err);
                            }
                            pub fn setStopped(self: @This()) void {
                                self.op.receiver.setStopped();
                            }
                        };

                        const Selected = struct {
                            parent: *Op,
                            result: core.Completion(Values) = undefined,
                            initial: core.OperationOf(Decode, InitialReceiver) = undefined,
                            raw: core.OperationOf(IoUring.RecvSource.Feed(RawConsumer), ResultReceiver) = undefined,
                            final: core.OperationOf(fluent.Sender(Final), ResultReceiver) = undefined,
                            early: bool = false,
                            failure: ?anyerror = null,

                            const Decode = FromPull(ChunkProducer).Feed(ChunkConsumer);

                            fn start(self: *Selected) void {
                                if (@hasDecl(C, "wantsInput") and !self.parent.consumer.wantsInput()) {
                                    self.early = true;
                                    return (InitialReceiver{ .selected = self }).setValue(&.{.end_input});
                                }
                                core.connectChild(&self.initial, self.chunk(""), InitialReceiver{ .selected = self });
                                self.initial.start();
                            }
                            fn chunk(self: *Selected, bytes: []const u8) Decode {
                                return pipeline_source.fromPull(ChunkProducer{ .selected = self, .bytes = bytes }).feed(ChunkConsumer{ .selected = self });
                            }
                            fn keep(self: *Selected, bytes: []const u8) void {
                                if (bytes.len == 0 or self.failure != null) return;
                                const slot = &self.parent.source.owner.slot;
                                const data = &slot.data;
                                const state = &data.receive;
                                // Keep kernel-consumed suffixes within a bounded spill budget.
                                const limit = data.config.limit() +| (64 * 1024);
                                if (bytes.len > limit -| state.input().len) return self.fail(error.ReceiveBacklogExceeded);
                                const dest = state.appendSpace(data.allocator, bytes.len) catch |err| return self.fail(err);
                                @memcpy(dest, bytes);
                                state.buffer.items.len += bytes.len;
                            }
                            fn fail(self: *Selected, err: anyerror) void {
                                const slot = &self.parent.source.owner.slot;
                                slot.data.poison(slot.fd());
                                self.failure = err;
                            }
                            fn complete(self: *Selected, result: core.Completion(Values)) void {
                                const parent = self.parent;
                                self.result = result;
                                parent.source.owner.slot.data.reader.store(false, .release);
                                if (self.failure) |err| return parent.receiver.setError(err);
                                parent.receiver.complete(&self.result);
                            }

                            const ChunkProducer = struct {
                                selected: *Selected,
                                bytes: []const u8,
                                pending: ?Consumed = null,
                                pub fn pull(self: *@This()) fluent.Sender(Read) {
                                    const source = self.selected.parent.source;
                                    return fluent.asSender(Read{ .owner = source.owner, .options = source.options, .chunk = &self.bytes, .pending = &self.pending });
                                }
                                pub fn commitItem(self: *@This()) void {
                                    self.selected.parent.source.owner.slot.data.receive.commit(self.pending.?, &self.bytes);
                                    self.pending = null;
                                }
                                pub fn earlyEnd(self: *@This()) void {
                                    self.selected.early = true;
                                }
                                pub fn finish(self: *@This()) !void {
                                    self.selected.keep(self.bytes);
                                    if (self.selected.failure) |err| return err;
                                }
                            };

                            const ChunkConsumer = struct {
                                selected: *Selected,

                                pub fn push(self: @This(), item: Item) @TypeOf(@as(C, undefined).push(@as(Item, undefined))) {
                                    return self.selected.parent.consumer.push(item);
                                }
                                pub fn finish(self: @This()) types.Just(.{Flow}) {
                                    return fluent.asSender(immediate.just(.{@as(Flow, if (self.selected.early) .end_input else .more)}));
                                }
                            };

                            const RawConsumer = struct {
                                selected: *Selected,
                                pub fn push(self: @This(), bytes: []const u8) Decode {
                                    return self.selected.chunk(bytes);
                                }
                                pub fn receiveFailed(self: @This(), err: anyerror) void {
                                    self.selected.fail(err);
                                }
                                pub fn preserveBytes(self: @This(), bytes: []const u8) void {
                                    self.selected.keep(bytes);
                                }
                                pub fn finish(self: @This()) fluent.Sender(Final) {
                                    return fluent.asSender(Final{ .selected = self.selected });
                                }
                            };

                            const InitialReceiver = struct {
                                selected: *Selected,
                                pub fn getEnv(self: @This()) core.EnvOf(R) {
                                    return self.selected.parent.receiver.getEnv();
                                }
                                pub fn setValue(self: @This(), flow: *const FlowValues) void {
                                    const selected = self.selected;
                                    const slot = &selected.parent.source.owner.slot;
                                    const consumer = RawConsumer{ .selected = selected };
                                    if (flow[0] == .end_input or slot.data.receive.eof) {
                                        core.connectChild(&selected.final, consumer.finish(), ResultReceiver{ .selected = selected });
                                        return selected.final.start();
                                    }
                                    const receive = IoUring.RecvSource{ .pool = slot.data.pool.?, .fd = slot.fd() };
                                    core.connectChild(&selected.raw, receive.feed(consumer), ResultReceiver{ .selected = selected });
                                    selected.raw.start();
                                }
                                pub fn setError(self: @This(), err: anyerror) void {
                                    self.selected.complete(.{ .err = err });
                                }
                                pub fn setStopped(self: @This()) void {
                                    self.selected.complete(.stopped);
                                }
                            };

                            const ResultReceiver = struct {
                                selected: *Selected,
                                pub fn getEnv(self: @This()) core.EnvOf(R) {
                                    return self.selected.parent.receiver.getEnv();
                                }
                                pub fn setValue(self: @This(), values: *const Values) void {
                                    self.selected.complete(.{ .value = values.* });
                                }
                                pub fn setError(self: @This(), err: anyerror) void {
                                    self.selected.complete(.{ .err = err });
                                }
                                pub fn setStopped(self: @This()) void {
                                    self.selected.complete(.stopped);
                                }
                            };

                            const Final = struct {
                                selected: *Selected,
                                pub const Values = Finish.Values;
                                pub fn Operation(comptime A: type) type {
                                    return struct {
                                        selected: *Selected,
                                        receiver: core.TypedReceiver(Finish.Values, A),
                                        child: core.OperationOf(Finish, *FinalOp) = undefined,
                                        result: core.Completion(Finish.Values) = undefined,
                                        const FinalOp = @This();

                                        pub fn start(self: *FinalOp) void {
                                            const selected = self.selected;
                                            if (selected.failure) |err| return self.receiver.setError(err);
                                            if (!selected.early) {
                                                const state = &selected.parent.source.owner.slot.data.receive;
                                                state.eof = true;
                                                state.decoder.eof(state.input().len) catch |err| {
                                                    selected.fail(err);
                                                    return self.receiver.setError(err);
                                                };
                                            }
                                            core.connectChild(&self.child, selected.parent.consumer.finish(), self);
                                            self.child.start();
                                        }
                                        pub fn getEnv(self: *FinalOp) core.EnvOf(A) {
                                            return self.receiver.getEnv();
                                        }
                                        pub fn setValue(self: *FinalOp, values: *const Finish.Values) void {
                                            self.retire(.{ .value = values.* });
                                        }
                                        pub fn setError(self: *FinalOp, err: anyerror) void {
                                            self.retire(.{ .err = err });
                                        }
                                        pub fn setStopped(self: *FinalOp) void {
                                            self.retire(.stopped);
                                        }
                                        fn retire(self: *FinalOp, result: core.Completion(Finish.Values)) void {
                                            self.result = result;
                                            core.cleanupOperation(&self.child, Retired{ .op = self });
                                        }
                                        const Retired = struct {
                                            op: *FinalOp,
                                            pub fn run(self: @This()) void {
                                                self.op.receiver.complete(&self.op.result);
                                            }
                                        };
                                    };
                                }
                                pub fn connectInto(self: Final, out: anytype, receiver: anytype) void {
                                    out.* = .{ .selected = self.selected, .receiver = .init(receiver) };
                                }
                            };
                        };
                    };
                }
            };
        }
    };
}
