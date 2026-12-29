const app = @import("root.zig");

/// A heartbeat that waits for the database would hold up the end.
pub fn @"END @stop-waiting"(state: *app.State) void {
    state.stopping.store(true, .monotonic);
}
