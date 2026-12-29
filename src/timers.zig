//! Getting to the database.
const std = @import("std");
const core = @import("kw-core");
const protocol = @import("kw-protocol");

const app = @import("root.zig");
const drivers = @import("drivers.zig");

const log = std.log.scoped(.daemon);

/// The connection string comes from kw-secret. Until there is a connection it
/// is asked for again each time: it may be a new one that works.
pub fn @"connect */5 * * * * *"(conf: *app.AppConfig, state: *app.State, scoped: core.mem.ScopedAllocator, io: std.Io, inj: *core.deps.DepCtx) !void {
    const connection = (try inj.require(drivers.Scheduler(.postgres))).connection();
    if (connection.connected()) return;
    // The one before may still be trying.
    if (state.connecting.swap(true, .acquire)) return;
    defer state.connecting.store(false, .release);

    const secrets = try inj.require(*protocol.secret.registry);
    if (secrets.get(io, conf.database_secret)) |text| {
        const url = try scoped.value.dupe(u8, text);
        defer std.crypto.secureZero(u8, url);
        if (connection.connect(url)) |_| return else |e| log.warn("no connection to the database: {t}", .{e});
    } else log.info("waiting for the secret '{s}'", .{conf.database_secret});
    const am = try inj.require(drivers.Scheduler(.amqp));
    try am.publish(.{ .@"secret-get" = .{conf.database_secret} }, .{ .inj = inj });
}
