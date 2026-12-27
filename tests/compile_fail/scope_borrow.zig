const ex = @import("zigexec");

fn escape(token: ex.AsyncScopeToken) ex.Just(.{ex.AsyncScopeToken}) {
    return ex.just(token);
}

test {
    _ = ex.just(.{}).letAsyncScope(escape, .{});
}
