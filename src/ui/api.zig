//! The events, for the page and for everybody else with a token. ZPack, or JSON
//! for those who ask for it (`Accept: application/json`), as schema/daemon.dfl
//! has it. Programs that need many of them read the database (docs/consumers.md).
const std = @import("std");
const core = @import("kw-core");
const http = @import("kw-http");
const postgres = @import("kw-postgres");
const schema = @import("daemon-schema").kwatcher.daemon;

const drivers = @import("../drivers.zig");
const store = @import("../store.zig");
const tables = @import("../tables.zig");
const Ctx = @import("pages.zig").Ctx;

const Live = store.Live(drivers.Scheduler(.postgres));
const Uuid = postgres.orm.Uuid;

/// Who hasn't reported for this long isn't there any more.
const recency = 5 * std.time.us_per_min;

fn Answer(comptime T: type) type {
    return http.data.Payload(T, &.{ 200, 400, 503 });
}

pub const Routes = struct {
    /// The list, a part at a time. `event`, `client` and `host` choose, `sort`
    /// is start, end or duration, `order` asc or desc, `limit` up to 500, and
    /// `after` what the part before said in `next`.
    pub fn @"GET /api/events @events"(ctx: Ctx, inj: *core.deps.DepCtx) !Answer(schema.Daemon.Events.V1) {
        const R = Answer(schema.Daemon.Events.V1);
        const a = ctx.response.arena;
        const p = partOf(try ctx.request.query()) catch return refused(R);
        const rows = (try Live.init(inj)).call(.list, .{p}) catch |e| return unavailable(R, e);
        const next = if (rows.len < p.limit) "" else next: {
            const place = store.placeOf(rows[rows.len - 1], p.sort);
            break :next try a.print("{d}.{s}", .{ place.key, &place.id.toString() });
        };
        return .{ .value = .{ .ok = .{ .events = try infos(a, rows), .next = next } } };
    }

    /// What every client reported last, within five minutes.
    pub fn @"GET /api/events/recent @recentEvents"(ctx: Ctx, io: std.Io, inj: *core.deps.DepCtx) !Answer(schema.Daemon.Recent.V1) {
        const now: i64 = @intCast(std.Io.Clock.real.now(io).toMicroseconds());
        const rows = (try Live.init(inj)).call(.recent, .{now - recency}) catch |e| return unavailable(Answer(schema.Daemon.Recent.V1), e);
        return .{ .value = .{ .ok = .{ .now = now, .events = try infos(ctx.response.arena, rows) } } };
    }

    /// Which events there are, for the filters.
    pub fn @"GET /api/events/sources @eventSources"(ctx: Ctx, inj: *core.deps.DepCtx) !Answer(schema.Daemon.Sources.V1) {
        const rows = (try Live.init(inj)).call(.sources, .{}) catch |e| return unavailable(Answer(schema.Daemon.Sources.V1), e);
        const out = try ctx.response.arena.alloc(schema.SourceInfo, rows.len);
        for (out, rows) |*o, r| o.* = .{ .event = r.event, .client = r.client, .host = r.host };
        return .{ .value = .{ .ok = .{ .sources = out } } };
    }
};

fn infos(a: std.mem.Allocator, rows: []const tables.Row) ![]const schema.EventInfo {
    const out = try a.alloc(schema.EventInfo, rows.len);
    for (out, rows) |*o, r| o.* = .{
        .id = try a.dupe(u8, &r.id.toString()),
        .event = r.event,
        .user = r.user,
        .client = r.client,
        .version = r.version,
        .host = r.host,
        .start = r.start.us,
        .end = r.end.us,
        .properties = r.properties.text,
    };
    return out;
}

fn refused(comptime R: type) R {
    return .{ .value = .{ .bad_request = .{ .type = error.BadQuery, .title = "The query can't be read", .instance = "/api/events" } } };
}

fn unavailable(comptime R: type, e: anyerror) !R {
    if (!store.isAway(e)) return e;
    return .{ .value = .{ .service_unavailable = .{ .type = e, .title = "No connection to the database", .instance = "/api/events" } } };
}

fn partOf(query: anytype) !tables.Part {
    var p: tables.Part = .{};
    var it = query.iterator();
    while (it.next()) |kv| {
        const name = std.meta.stringToEnum(enum { event, client, host, sort, order, limit, after }, kv.key) orelse return error.BadQuery;
        switch (name) {
            inline .event, .client, .host => |f| @field(p, @tagName(f)) = kv.value,
            .sort => p.sort = std.meta.stringToEnum(tables.Sort, kv.value) orelse return error.BadQuery,
            .order => p.descending = switch (std.meta.stringToEnum(enum { asc, desc }, kv.value) orelse return error.BadQuery) {
                .asc => false,
                .desc => true,
            },
            .limit => {
                p.limit = std.fmt.parseInt(u32, kv.value, 10) catch return error.BadQuery;
                if (p.limit == 0 or p.limit > 500) return error.BadQuery;
            },
            .after => {
                const dot = std.mem.findScalar(u8, kv.value, '.') orelse return error.BadQuery;
                p.after = .{
                    .key = std.fmt.parseInt(i64, kv.value[0..dot], 10) catch return error.BadQuery,
                    .id = Uuid.parse(kv.value[dot + 1 ..]) catch return error.BadQuery,
                };
            },
        }
    }
    return p;
}

const TestQuery = struct {
    const KV = struct { key: []const u8, value: []const u8 };
    kvs: []const KV,

    fn iterator(self: TestQuery) struct {
        kvs: []const KV,
        fn next(it: *@This()) ?KV {
            if (it.kvs.len == 0) return null;
            defer it.kvs = it.kvs[1..];
            return it.kvs[0];
        }
    } {
        return .{ .kvs = self.kvs };
    }
};

test "partOf" {
    const id = "0190163d-8694-739b-aea5-966c26f8ad91";
    const p = try partOf(TestQuery{ .kvs = &.{
        .{ .key = "event", .value = "afk-status" }, .{ .key = "sort", .value = "duration" },
        .{ .key = "order", .value = "asc" },        .{ .key = "limit", .value = "500" },
        .{ .key = "after", .value = "-7." ++ id },
    } });
    try std.testing.expectEqualStrings("afk-status", p.event);
    try std.testing.expectEqual(tables.Sort.duration, p.sort);
    try std.testing.expect(!p.descending);
    try std.testing.expectEqual(500, p.limit);
    try std.testing.expectEqual(-7, p.after.?.key);
    try std.testing.expectEqualStrings(id, &p.after.?.id.toString());
    for ([_]TestQuery.KV{
        .{ .key = "nothing", .value = "1" },
        .{ .key = "sort", .value = "user" },
        .{ .key = "order", .value = "" },
        .{ .key = "limit", .value = "0" },
        .{ .key = "limit", .value = "501" },
        .{ .key = "limit", .value = "x" },
        .{ .key = "after", .value = id },
        .{ .key = "after", .value = "1.2" },
        .{ .key = "after", .value = "x." ++ id },
    }) |bad| try std.testing.expectError(error.BadQuery, partOf(TestQuery{ .kvs = &.{bad} }));
}
