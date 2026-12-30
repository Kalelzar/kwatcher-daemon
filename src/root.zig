//! App-level configuration of kwatcher-daemon.
const std = @import("std");
const builtin = @import("builtin");
const core = @import("kw-core");

/// The name also marks this program's migrations in the database.
pub const client_info: core.schema.Client.V1 = .{ .name = "daemon", .version = @import("about").version };

/// The `app` section of the config.
pub const AppConfig = struct {
    /// What kw-secret calls the connection string of the database
    /// (`postgresql://user:password@host:port/kwatcher`). Not asked for if
    /// `driver.postgres.url` is set.
    database_secret: []const u8 = "kwatcher-daemon/postgres",
    /// The public client that people sign in to the page with. Null: nobody
    /// can.
    auth_client_id: ?[]const u8 = null,
    /// scheme://host of kw-kwev-telemetry. The page asks it for a session id.
    telemetry: ?[]const u8 = null,
    /// After a longer silence the same begins a new event. Not more than the
    /// 300 seconds after which kwatcher-afk reports a sleep: it would come too
    /// late for the event that has already gone on through it.
    max_gap_seconds: u32 = 300,
};

/// Shared by everything that waits for the database.
pub const State = struct {
    /// The program is ending. Whoever waits gives up.
    stopping: std.atomic.Value(bool) = .init(false),
    connecting: std.atomic.Value(bool) = .init(false),
};

fn logErr(comptime fmt: []const u8, args: anytype) void {
    // std's test runner fails a test that logs an error.
    if (comptime builtin.is_test) return;
    std.log.scoped(.daemon).err(fmt, args);
}

fn isOrigin(url: []const u8) bool {
    const rest = for ([_][]const u8{ "https://", "http://" }) |scheme| {
        if (std.mem.startsWith(u8, url, scheme)) break url[scheme.len..];
    } else return false;
    return rest.len > 0 and std.mem.findAny(u8, rest, "/?#\"; ") == null;
}

pub fn validate(conf: *const AppConfig) error{InvalidConfig}!void {
    // It goes into the page and its headers.
    if (conf.telemetry) |url| if (!isOrigin(url)) {
        logErr("app.telemetry '{s}' is not scheme://host[:port]", .{url});
        return error.InvalidConfig;
    };
    if (conf.database_secret.len == 0) {
        logErr("app.database_secret must not be empty", .{});
        return error.InvalidConfig;
    }
}

test "validate" {
    try validate(&.{});
    try validate(&.{ .telemetry = "https://telemetry.example" });
    for ([_]AppConfig{
        .{ .telemetry = "10.0.0.3:2014" },
        .{ .telemetry = "http://x/" },
        .{ .telemetry = "https://x\" y" },
        .{ .telemetry = "https://x; script-src *" },
        .{ .database_secret = "" },
    }) |bad| try std.testing.expectError(error.InvalidConfig, validate(&bad));
}
