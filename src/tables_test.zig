//! Run against `KW_POSTGRES_TEST`, a connection string of a user who may create
//! schemas; skipped without it.
const std = @import("std");
const testing = std.testing;
const core = @import("kw-core");
const postgres = @import("kw-postgres");

const store = @import("store.zig");
const t = @import("tables.zig");

const orm = postgres.orm;
const s = std.time.us_per_s;

/// The tables in a schema of their own, made as the first migration does.
const Fixture = struct {
    pool: *orm.pg.Pool,
    db: postgres.Db,
    state: std.heap.ArenaAllocator,
    schema: []const u8,

    fn init(comptime schema: []const u8) !Fixture {
        const text = testing.environ.getAlloc(testing.allocator, "KW_POSTGRES_TEST") catch return error.SkipZigTest;
        defer testing.allocator.free(text);
        const pool = try orm.pg.Pool.initUri(testing.io, testing.allocator, try std.Uri.parse(text), .{ .size = 1 });
        errdefer pool.deinit();
        var self: Fixture = .{ .pool = pool, .db = .{ .conn = try pool.acquire() }, .state = .init(testing.allocator), .schema = schema };
        try self.db.execAll("DROP SCHEMA IF EXISTS " ++ schema ++ " CASCADE; CREATE SCHEMA " ++ schema);
        try self.db.exec("SET search_path = " ++ schema);
        try self.db.execAll(comptime sql: {
            @setEvalBranchQuota(100_000);
            break :sql orm.TableGen(t.Client) ++ ";" ++ orm.TableGen(t.Event) ++ ";" ++ orm.IndexGen(t.Event);
        });
        return self;
    }

    fn deinit(self: *Fixture) void {
        var buf: [100]u8 = undefined;
        self.db.exec(std.fmt.bufPrint(&buf, "DROP SCHEMA {s} CASCADE", .{self.schema}) catch unreachable) catch {};
        self.pool.release(self.db.conn);
        self.pool.deinit();
        self.state.deinit();
    }

    fn arena(self: *Fixture) core.mem.ScopedAllocator {
        return .{ .value = self.state.allocator() };
    }

    fn merge(self: *Fixture, b: t.Beat) !t.Merged {
        return t.merge(.{b}, &self.db, self.arena(), testing.io);
    }

    fn list(self: *Fixture, p: t.Part) ![]const t.Row {
        return t.list(.{p}, &self.db, self.arena());
    }
};

fn beat(at: i64, properties: []const u8) t.Beat {
    return .{ .event = "e", .user = "u@h", .client = "c", .version = "1", .host = "h", .at = at, .properties = properties };
}

test "the same goes on, anything else begins" {
    var f: Fixture = try .init("kwd_merge");
    defer f.deinit();
    try testing.expectEqual(.began, try f.merge(beat(10 * s, "{\"a\":1,\"b\":[1,2]}")));
    // Key order and spaces don't matter, the order of a list does.
    try testing.expectEqual(.extended, try f.merge(beat(15 * s, "{ \"b\": [1, 2], \"a\": 1 }")));
    // However long that was ago.
    try testing.expectEqual(.extended, try f.merge(beat(90_000 * s, "{\"a\":1,\"b\":[1,2]}")));
    // Twice the same message.
    try testing.expectEqual(.extended, try f.merge(beat(90_000 * s, "{\"a\":1,\"b\":[1,2]}")));
    try testing.expectEqual(.began, try f.merge(beat(90_005 * s, "{\"a\":1,\"b\":[2,1]}")));
    // Late ones change nothing, whatever they say.
    try testing.expectEqual(.late, try f.merge(beat(90_004 * s, "{\"a\":1,\"b\":[2,1]}")));
    try testing.expectEqual(.late, try f.merge(beat(90_004 * s, "{}")));
    // Another state at the same moment has no room.
    try testing.expectEqual(.taken, try f.merge(beat(90_005 * s, "{}")));

    const rows = try f.list(.{});
    try testing.expectEqual(2, rows.len);
    try testing.expectEqual(90_005 * s, rows[0].start.us);
    try testing.expectEqual(90_005 * s, rows[0].end.us);
    try testing.expectEqual(10 * s, rows[1].start.us);
    try testing.expectEqual(90_000 * s, rows[1].end.us);
    try testing.expectEqualStrings("{\"a\": 1, \"b\": [1, 2]}", rows[1].properties.text);
}

test "kinds, users, clients, their versions and hosts are kept apart" {
    var f: Fixture = try .init("kwd_apart");
    defer f.deinit();
    const first = beat(10 * s, "{}");
    try testing.expectEqual(.began, try f.merge(first));
    inline for (.{ "event", "user", "client", "version", "host" }, 1..) |field, i| {
        var b = first;
        b.at += i;
        @field(b, field) = "other";
        try testing.expectEqual(.began, try f.merge(b));
        b.at += 100;
        try testing.expectEqual(.extended, try f.merge(b));
    }
    try testing.expectEqual(4, try f.db.scalarInt("SELECT count(*) FROM kclient"));
    try testing.expectEqual(6, try f.db.scalarInt("SELECT count(*) FROM kevent"));
}

test "what can't be stored is refused, and the next one is stored" {
    var f: Fixture = try .init("kwd_refused");
    defer f.deinit();
    try testing.expectEqual(.refused, try f.merge(beat(1, "{\"title\":\"\\u0000\"}")));
    var b = beat(1, "{}");
    b.host = "a\x00b";
    try testing.expectEqual(.refused, try f.merge(b));
    try testing.expectEqual(.began, try f.merge(beat(1, "{\"title\":\"it's \\\"x\\\" ü ?\"}")));
}

test "a list in parts is the list, in every order" {
    var f: Fixture = try .init("kwd_list");
    defer f.deinit();
    var seed: std.Random.DefaultPrng = .init(1);
    const r = seed.random();
    // Many alike, so that only the id tells them apart.
    for (0..60) |i| {
        var b = beat(@as(i64, @intCast(i)) * s, try f.arena().value.print("{{\"i\":{d}}}", .{i}));
        b.event = if (i % 3 == 0) "x" else "y";
        b.host = if (i % 2 == 0) "even" else "odd";
        try testing.expectEqual(.began, try f.merge(b));
        b.at += r.intRangeLessThan(i64, 0, 4) * (s / 4);
        _ = try f.merge(b);
    }
    try f.db.exec("UPDATE kevent SET start_time = to_timestamp(5) WHERE start_time < to_timestamp(20)");
    inline for (.{ .start, .end, .duration }) |sort| for ([_]bool{ true, false }) |descending| {
        const all = try f.list(.{ .sort = sort, .descending = descending, .limit = 500 });
        try testing.expectEqual(60, all.len);
        for (all[0..59], all[1..]) |a, b| {
            const x = store.placeOf(a, sort);
            const y = store.placeOf(b, sort);
            const o = std.math.order(x.key, y.key);
            const by_id = std.mem.order(u8, &x.id.bytes, &y.id.bytes);
            try testing.expectEqual(@as(std.math.Order, if (descending) .gt else .lt), if (o == .eq) by_id else o);
        }
        var got: usize = 0;
        var p: t.Part = .{ .sort = sort, .descending = descending, .limit = 7 };
        while (true) {
            const some = try f.list(p);
            for (some) |row| {
                try testing.expect(row.id.eql(all[got].id));
                got += 1;
            }
            if (some.len < 7) break;
            p.after = store.placeOf(some[6], sort);
        }
        try testing.expectEqual(60, got);
    };
    try testing.expectEqual(20, (try f.list(.{ .event = "x" })).len);
    try testing.expectEqual(10, (try f.list(.{ .event = "x", .host = "odd", .client = "c" })).len);
    try testing.expectEqual(0, (try f.list(.{ .client = "x' OR 1=1 --" })).len);
    const sources = try t.sources(&f.db, f.arena());
    try testing.expectEqual(4, sources.len);
    try testing.expectEqualStrings("x", sources[0].event);
    try testing.expectEqualStrings("even", sources[0].host);
}

test "recent: the latest of each client and user" {
    var f: Fixture = try .init("kwd_recent");
    defer f.deinit();
    for (0..4) |i| {
        var b = beat(@as(i64, @intCast(i)) * 100 * s, try f.arena().value.print("{d}", .{i}));
        if (i == 0) b.client = "gone";
        if (i == 3) b.user = "other";
        _ = try f.merge(b);
    }
    const rows = try t.recent(.{50 * s}, &f.db, f.arena());
    try testing.expectEqual(2, rows.len);
    for (rows) |row| try testing.expectEqualStrings(if (std.mem.eql(u8, row.user, "other")) "3" else "2", row.properties.text);
}
