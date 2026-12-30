//! What clients report.
const std = @import("std");
const core = @import("kw-core");

const app = @import("root.zig");
const drivers = @import("drivers.zig");
const store = @import("store.zig");
const tables = @import("tables.zig");

const log = std.log.scoped(.daemon);

/// Every client says what is going on every few seconds. The queue is durable,
/// and a heartbeat stays in it until it is stored: while there is no database,
/// this one waits here and the others there.
///
/// Heartbeats are JSON. Their properties are the client's own, and only JSON
/// can be read without knowing them.
pub fn @"consume:heartbeat amq.direct/heartbeat/heartbeat"(
    beat: core.schema.Heartbeat.V1(std.json.Value),
    scoped: core.mem.ScopedAllocator,
    state: *app.State,
    conf: *app.AppConfig,
    io: std.Io,
    inj: *core.deps.DepCtx,
) !void {
    const b: tables.Beat = .{
        .event = beat.event,
        .user = beat.user.id,
        .client = beat.client.name,
        .version = beat.client.version,
        .host = beat.user.hostname,
        .at = beat.timestamp,
        .properties = try std.json.Stringify.valueAlloc(scoped.value, beat.properties, .{}),
    };
    const db = try store.Live(drivers.Scheduler(.postgres)).init(inj);
    while (true) {
        if (db.sched.connection().connected()) {
            if (db.call(.merge, .{ b, @as(i64, conf.max_gap_seconds) * std.time.us_per_s })) |merged| {
                if (merged == .taken) log.warn("{s} of {s}: something else is stored for {d}; this one is dropped", .{ b.event, b.user, b.at });
                return;
            } else |e| log.warn("a heartbeat isn't stored yet: {t}", .{e});
        }
        for (0..50) |_| {
            // The broker gives it to the next one who asks.
            if (state.stopping.load(.monotonic)) return error.Requeue;
            try io.sleep(.fromMilliseconds(100), .awake);
        }
    }
}
