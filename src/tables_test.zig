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
const gap = 300 * s;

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
        return t.merge(.{ b, gap }, &self.db, self.arena(), testing.io);
    }

    fn list(self: *Fixture, p: t.Part) ![]const t.Row {
        return t.list(.{p}, &self.db, self.arena());
    }
};

fn beat(at: i64, properties: []const u8) t.Beat {
    return .{ .event = "e", .user = "u@h", .client = "c", .version = "1", .host = "h", .at = at, .properties = properties };
}

/// The events of a fixture, first to last: "properties start-end", in seconds.
fn story(f: *Fixture) ![]const u8 {
    const a = f.arena().value;
    var out: std.ArrayList(u8) = .empty;
    for (try f.list(.{ .sort = .start, .descending = false, .limit = 500 }), 0..) |row, i| {
        if (i > 0) try out.append(a, ' ');
        const all = row.properties.text;
        const text = if (all[0] == '"') std.mem.trim(u8, all, "\"") else if (std.mem.find(u8, all, "Inactive") != null) "Inactive" else "Active";
        const from, const to = .{ @as(f64, @floatFromInt(row.start.us)) / s, @as(f64, @floatFromInt(row.end.us)) / s };
        try out.appendSlice(a, try a.print("{s}:{d}-{d}", .{ text, from, to }));
    }
    return out.items;
}

/// As kwatcher-afk sends it.
fn afk(active: bool) []const u8 {
    return if (active)
        "{\"schema_name\":\"afk\",\"schema_version\":1,\"status\":\"Active\"}"
    else
        "{\"schema_name\":\"afk\",\"schema_version\":1,\"status\":\"Inactive\"}";
}

fn say(f: *Fixture, what: []const u8, at: i64) !t.Merged {
    return f.merge(beat(at * s, try f.arena().value.print("\"{s}\"", .{what})));
}

test "the same goes on, anything else begins" {
    var f: Fixture = try .init("kwd_merge");
    defer f.deinit();
    try testing.expectEqual(.began, try f.merge(beat(10 * s, "{\"a\":1,\"b\":[1,2]}")));
    // Key order and spaces don't matter, the order of a list does.
    try testing.expectEqual(.extended, try f.merge(beat(15 * s, "{ \"b\": [1, 2], \"a\": 1 }")));
    // Twice the same message.
    try testing.expectEqual(.known, try f.merge(beat(15 * s, "{\"a\":1,\"b\":[1,2]}")));
    try testing.expectEqual(.began, try f.merge(beat(20 * s, "{\"a\":1,\"b\":[2,1]}")));
    // Another state at the same moment has no room.
    try testing.expectEqual(.taken, try f.merge(beat(20 * s, "{}")));

    const rows = try f.list(.{});
    try testing.expectEqual(2, rows.len);
    try testing.expectEqual(20 * s, rows[0].start.us);
    try testing.expectEqual(20 * s, rows[0].end.us);
    try testing.expectEqual(10 * s, rows[1].start.us);
    try testing.expectEqual(15 * s, rows[1].end.us);
    try testing.expectEqualStrings("{\"a\": 1, \"b\": [1, 2]}", rows[1].properties.text);
}

test "after a long silence the same begins again" {
    var f: Fixture = try .init("kwd_gap");
    defer f.deinit();
    for ([_]i64{ 0, 300, 601, 606 }, [_]t.Merged{ .began, .extended, .began, .extended }) |at, merged| {
        try testing.expectEqual(merged, try say(&f, "a", at));
    }
    try testing.expectEqualStrings("a:0-300 a:601-606", try story(&f));
    // No arithmetic breaks on a clock that is completely wrong.
    for ([_]i64{ std.math.maxInt(i64), std.math.minInt(i64), -1 }) |at| _ = try f.merge(beat(at, "\"a\""));
    try testing.expectEqual(.extended, try say(&f, "a", 610));
}

test "a late one finds its place" {
    var f: Fixture = try .init("kwd_late");
    defer f.deinit();
    for ([_]i64{ 100, 900 }) |at| _ = try say(&f, "a", at);
    const last = (try f.list(.{}))[0].id;
    // Between the two, in reach of none, of the later one, and of both.
    try testing.expectEqual(.began, try say(&f, "a", 500));
    try testing.expectEqual(.extended, try say(&f, "a", 650));
    try testing.expectEqualStrings("a:100-100 a:500-900", try story(&f));
    try testing.expect(last.eql((try f.list(.{}))[0].id));
    try testing.expectEqual(.extended, try say(&f, "a", 300));
    try testing.expectEqualStrings("a:100-900", try story(&f));
    try testing.expect(last.eql((try f.list(.{}))[0].id));
    try testing.expectEqual(.known, try say(&f, "a", 400));
    // Something else in the middle: only that moment is certain.
    try testing.expectEqual(.split, try say(&f, "b", 700));
    try testing.expectEqualStrings("a:100-699.999999 b:700-700 a:700.000001-900", try story(&f));
    try testing.expect(last.eql((try f.list(.{}))[0].id));
    try testing.expectEqual(.known, try say(&f, "b", 700));
    try testing.expectEqual(.taken, try say(&f, "c", 700));
    // Before everything.
    try testing.expectEqual(.began, try say(&f, "b", 95));
    try testing.expectEqual(.extended, try say(&f, "b", 90));
    try testing.expectEqualStrings("b:90-95 a:100-699.999999 b:700-700 a:700.000001-900", try story(&f));
}

test "kwatcher-afk's two reports of a sleep cover it, in whatever order they come" {
    const Afk = struct { at: i64, active: bool };
    // Active until 100, asleep until 30 000. It has reported 105 and 29 995
    // for that, and then the time after.
    const all = [_]Afk{ .{ .at = 30_000, .active = true }, .{ .at = 105, .active = false }, .{ .at = 29_995, .active = false } };
    const orders = [_][3]u2{ .{ 0, 1, 2 }, .{ 0, 2, 1 }, .{ 1, 0, 2 }, .{ 1, 2, 0 }, .{ 2, 0, 1 }, .{ 2, 1, 0 } };
    for (orders) |order| for ([_]bool{ true, false }) |was_active| {
        var f: Fixture = try .init("kwd_afk");
        defer f.deinit();
        const say_ = struct {
            fn it(g: *Fixture, w: Afk) !void {
                var b = beat(w.at * s, afk(w.active));
                b.event = "afk-status";
                try testing.expect(try g.merge(b) != .taken);
            }
        }.it;
        try say_(&f, .{ .at = 50, .active = was_active });
        try say_(&f, .{ .at = 100, .active = was_active });
        for (order) |i| try say_(&f, all[i]);
        try say_(&f, .{ .at = 30_005, .active = true });
        try testing.expectEqualStrings(if (was_active)
            "Active:50-100 Inactive:105-29995 Active:30000-30005"
        else
            "Inactive:50-29995 Active:30000-30005", try story(&f));
    };
    // Without those, the machine was off. Nobody knows since when.
    var f: Fixture = try .init("kwd_afk");
    defer f.deinit();
    for ([_]i64{ 0, 5, 9_000, 9_005 }) |at| {
        var b = beat(at * s, afk(true));
        b.event = "afk-status";
        _ = try f.merge(b);
    }
    try testing.expectEqualStrings("Active:0-5 Active:9000-9005", try story(&f));
}

test "what was missed and comes after the next live one gives what it would have given in time" {
    var seed: std.Random.DefaultPrng = .init(7);
    const r = seed.random();
    for (0..24) |round| {
        // Every 5 seconds one of three. For a while the broker was away: short
        // enough for the event to have gone on, or not.
        const n = if (round % 2 == 0) @as(usize, 50) else 90;
        var states: [100]u8 = undefined;
        var now: u8 = 'a';
        for (&states) |*x| {
            if (r.uintLessThan(u8, 5) == 0) now = 'a' + r.uintLessThan(u8, 3);
            x.* = now;
        }
        if (round % 4 < 2) states[n + 5] = states[5];
        var f: Fixture = try .init("kwd_replay");
        defer f.deinit();
        for (0..6) |i| _ = try say(&f, states[i..][0..1], @intCast(i * 5));
        _ = try say(&f, states[n + 5 ..][0..1], @intCast((n + 5) * 5));
        for (6..n + 5) |i| _ = try say(&f, states[i..][0..1], @intCast(i * 5));

        var want: std.ArrayList(struct { what: u8, from: usize, to: usize }) = .empty;
        const a = f.arena().value;
        for (states[0 .. n + 6], 0..) |x, i| {
            if (want.items.len > 0 and want.items[want.items.len - 1].what == x) want.items[want.items.len - 1].to = i else try want.append(a, .{ .what = x, .from = i, .to = i });
        }
        const got = try f.list(.{ .sort = .start, .descending = false, .limit = 500 });
        try testing.expectEqual(want.items.len, got.len);
        for (want.items, got) |w, g| {
            try testing.expectEqual(w.what, g.properties.text[1]);
            // Where an event had gone on through it, up to a heartbeat too much.
            try testing.expect(g.start.us <= w.from * 5 * s and g.start.us + 5 * s > w.from * 5 * s);
            try testing.expect(g.end.us >= w.to * 5 * s and g.end.us < (w.to + 1) * 5 * s);
        }
    }
}

test "events don't overlap, whatever comes when" {
    var seed: std.Random.DefaultPrng = .init(3);
    const r = seed.random();
    for (0..10) |_| {
        var f: Fixture = try .init("kwd_any");
        defer f.deinit();
        var last: struct { u8, i64 } = undefined;
        for (0..80) |_| {
            last = .{ 'a' + r.uintLessThan(u8, 3), r.intRangeLessThan(i64, 0, 200) * 10 };
            const merged = try say(&f, (&last[0])[0..1], last[1]);
            try testing.expect(merged != .refused);
            if (merged == .taken) continue;
            // What was said last is there.
            var there = false;
            const rows = try f.list(.{ .sort = .start, .descending = false, .limit = 500 });
            for (rows, 0..) |row, i| {
                try testing.expect(row.start.us <= row.end.us);
                if (i > 0) try testing.expect(rows[i - 1].end.us < row.start.us);
                if (row.start.us <= last[1] * s and last[1] * s <= row.end.us) there = row.properties.text[1] == last[0];
            }
            try testing.expect(there);
        }
    }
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
