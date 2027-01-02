//! Children start in order, with a private stop token. Choosing a result
//! and waiting for all completions are two independent synchronization points.
const behavior = @import("../protocol/completion_behavior.zig");
const tokens = @import("../protocol/stop_token.zig");
const environment = @import("../protocol/environment.zig");

pub fn FanIn(comptime Inputs: []const type, comptime Env: type) type {
    return struct {
        pub const stoppable = Env == void or @FieldType(Env, "stop_token") != tokens.NeverStopToken;
        pub const ChildEnv = environment.WithToken(Env, tokens.StopToken);
        pub const pending = blk: {
            var n: usize = 0;
            for (Inputs) |S| {
                if (behavior.timing(S, ChildEnv) != .synchronous) n += 1;
            }
            break :blk n;
        };
        pub const all_synchronous = pending == 0;
        // One extra reference keeps delivery behind the entire start loop.
        pub const initial_count: ?usize = if (all_synchronous) null else pending + 1;

        pub fn needsArrival(comptime i: usize) bool {
            return behavior.timing(Inputs[i], ChildEnv) != .synchronous;
        }

        // Joined workers never decrement the counter. A parent callback
        // can, even when all of the children deliver on the caller.
        pub const local_arrivals = blk: {
            if (stoppable or all_synchronous) break :blk false;
            for (Inputs, 0..) |S, i| {
                if (needsArrival(i) and behavior.affinity(S, ChildEnv) != .same_thread) break :blk false;
            }
            break :blk true;
        };

        pub fn Bridge(comptime R: type) type {
            return @import("stop_bridge.zig").FanInBridge(R, initial_count, local_arrivals);
        }

        pub fn serialClaims(comptime ch: ?behavior.Channel) bool {
            // Synchronous claimants in the prefix have joined before later
            // starts. Once a callback can outlive start(), every remaining
            // claimant must use the caller thread, even a synchronous worker.
            var prior: ?type = null;
            for (Inputs) |S| {
                const P = if (ch) |k| behavior.ChannelOf(S, ChildEnv, k) else behavior.All(S, ChildEnv);
                if (!P.reachable) continue;
                if (prior) |previous| {
                    if (previous.affinity != .same_thread or P.affinity != .same_thread) return false;
                } else if (P.timing == .synchronous) continue;
                prior = P;
            }
            return true;
        }

        pub fn Delivery(comptime possible: bool) type {
            if (!possible) return behavior.Never;
            if (all_synchronous) return behavior.Direct;
            return struct {
                pub const reachable = true;
                pub const timing: behavior.Timing = .unknown;
                pub const affinity: behavior.Affinity = if (local_arrivals) .same_thread else .unknown;
            };
        }

        pub fn any(comptime ch: behavior.Channel) bool {
            for (Inputs) |S| if (behavior.ChannelOf(S, ChildEnv, ch).reachable) return true;
            return false;
        }

        pub fn sources(comptime ch: behavior.Channel) usize {
            var n: usize = 0;
            for (Inputs) |S| {
                if (behavior.ChannelOf(S, ChildEnv, ch).reachable) n += 1;
            }
            return n;
        }

        pub fn allPossible(comptime ch: behavior.Channel) bool {
            switch (ch) {
                .value => for (Inputs) |S| {
                    if (!behavior.ChannelOf(S, ChildEnv, .value).reachable) return false;
                },
                .err => return any(.err),
                .stopped => {
                    if (!any(.stopped)) return false;
                    // An error takes priority over a stopped sibling.
                    for (Inputs) |S| {
                        if (!behavior.ChannelOf(S, ChildEnv, .value).reachable and !behavior.ChannelOf(S, ChildEnv, .stopped).reachable) return false;
                    }
                },
            }
            return true;
        }
    };
}
