//! /health, on a port of its own.
const std = @import("std");
const core = @import("kw-core");
const http = @import("kw-http");

const drivers = @import("drivers.zig");
const store = @import("store.zig");

const log = std.log.scoped(.daemon);

pub const Reply = struct {
    pub const ContentType = "application/json";

    status: u16,
    text: []const u8,

    pub fn write(self: *const Reply, _: std.Io, writer: *std.Io.Writer, res: *http.Response) !void {
        res.status = self.status;
        try writer.writeAll(self.text);
    }
};

pub const Own = struct {
    /// Whether heartbeats can be stored. The broker and the sign-in provider
    /// are not this program's to be judged by.
    pub fn @"GET /health @health"(_: http.data.Request(null), inj: *core.deps.DepCtx) !Reply {
        const db = try store.Live(drivers.Scheduler(.postgres)).init(inj);
        db.call(.ping, .{}) catch |e| {
            log.warn("health: the database does not answer: {t}", .{e});
            return .{ .status = 503, .text = "{\"status\":\"error\",\"reason\":\"database\"}" };
        };
        return .{ .status = 200, .text = "{\"status\":\"ok\"}" };
    }
};
