const ex = @import("zigexec");

const Open = ex.fs.OpenFile(*ex.IoUring);
const Ticket = @FieldType(Open.Values, "0");
const Report = struct { ticket: error{NoFile}!Ticket };
const Wrap = struct {
    pub fn call(_: @This(), ticket: Ticket) Report {
        return .{ .ticket = ticket };
    }
};
const Sink = struct {
    pub fn push(_: *const @This(), _: u8) ex.Just(.{}) {
        return ex.just(.{});
    }
    pub fn finish(_: *const @This()) Open.Then(Wrap, .{}) {
        return ex.fs.openFile(@as(*ex.IoUring, undefined), ex.fs.cwd, ".", .{}).then(Wrap, .{});
    }
};

test {
    _ = ex.sender(ex.source.fromSlice(u8, "x"), ex.pipe.identity(), Sink{});
}
