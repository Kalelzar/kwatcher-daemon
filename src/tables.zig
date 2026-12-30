//! The database: its tables, which this program owns, and every query.
//!
//! Every function here is a route of the postgres driver, called with
//! `callImmediate` (`Live`), so that each access is in the kwev recording. A
//! route has its connection to itself.
//!
//! Other programs read these tables, too (docs/consumers.md). A column that
//! goes or changes its type breaks them; they notice when they start.
const std = @import("std");
const builtin = @import("builtin");
const core = @import("kw-core");
const postgres = @import("kw-postgres");

const orm = postgres.orm;
const Db = postgres.Db;
const Query = orm.Query;
const Arena = core.mem.ScopedAllocator;

pub const Client = orm.Table(.kclient, struct {
    pub const constraints = .{ .unique = .{.{ .kversion, .kname, .host }} };
    id: orm.PK(orm.Uuid),
    kname: []const u8,
    kversion: []const u8,
    host: []const u8,
});

pub const Event = orm.Table(.kevent, struct {
    pub const constraints = .{ .unique = .{.{ .user_id, .event_type, .end_time }} };
    pub const indexes = .{
        .kevents_span = .{ .on = .{ .start_time, .end_time } },
        .latest_kevents_of = .{ .on = .{ .user_id, .event_type, .{ .desc = .end_time } } },
        .latest_kevents = .{ .on = .{.{ .desc = .end_time }} },
    };
    id: orm.PK(orm.Uuid),
    kclient: orm.Cascade(orm.FK(Client, orm.Uuid)),
    user_id: []const u8,
    event_type: []const u8,
    start_time: orm.Timestamp,
    end_time: orm.Timestamp,
    properties: orm.Json,
});

/// What a client reports.
pub const Beat = struct {
    event: []const u8,
    user: []const u8,
    client: []const u8,
    version: []const u8,
    host: []const u8,
    /// Microseconds since 1970.
    at: i64,
    /// JSON
    properties: []const u8,
};

pub const Merged = enum {
    /// An event reaches to it now, or two are one because of it.
    extended,
    /// A new one began.
    began,
    /// An event covers it already and says the same.
    known,
    /// It contradicts an event that covers it, which gave way.
    split,
    /// Something else is stored for this very microsecond. Nothing changed.
    taken,
    /// The database can't store it, and never will.
    refused,
};

/// Finds the heartbeat's place among the events of this kind, user and client,
/// which don't overlap. Usually that is the end of the latest one. But those
/// that a client couldn't send come later, after newer ones, and kwatcher-afk
/// reports after a sleep that nobody was there.
///
/// It extends an event that says the same and is at most `max_gap`
/// microseconds away. Of a longer silence nobody knows what happened in it,
/// except between two heartbeats `lasts` is true for.
///
/// Reads, then writes: two at once for one client could begin an event twice.
/// The messages are taken one by one (main.zig).
pub fn merge(ctx: struct { Beat, i64 }, db: *Db, arena: Arena, io: std.Io) !Merged {
    try db.begin();
    const merged = mergeIn(ctx[0], ctx[1], db, arena.value, io) catch |e| {
        const refused = e == error.PG and isRefusal(db);
        if (refused and !builtin.is_test) std.log.scoped(.daemon).err("a heartbeat of {s} on {s} can't be stored: {s}", .{ ctx[0].client, ctx[0].host, db.lastError() });
        db.rollback();
        return if (refused) .refused else if (e == error.Overlap) .taken else e;
    };
    try db.commit();
    return merged;
}

/// Whether the statement was at fault, and not the server or the connection:
/// bad data (22) or a broken constraint (23).
fn isRefusal(db: *Db) bool {
    const err = db.conn.err orelse return false;
    return std.mem.startsWith(u8, err.code, "22") or std.mem.startsWith(u8, err.code, "23");
}

/// While the machine sleeps nobody is there. kwatcher-afk says so for the
/// beginning and the end of the sleep only.
fn lasts(b: Beat, a: std.mem.Allocator) bool {
    if (!std.mem.eql(u8, b.event, "afk-status")) return false;
    const p = std.json.parseFromSliceLeaky(struct { status: []const u8 }, a, b.properties, .{ .ignore_unknown_fields = true }) catch return false;
    return std.mem.eql(u8, p.status, "Inactive");
}

/// Two or three heartbeats: clients report every 5 seconds.
const some_beats = 15 * std.time.us_per_s;

const Near = struct { id: orm.Uuid, start: orm.Timestamp, end: orm.Timestamp, properties: orm.Json, same: bool };

/// The last event that ends before `b`, or the first that doesn't.
fn near(comptime where: enum { before, after }, b: Beat, client: orm.Uuid, db: *Db, a: std.mem.Allocator) !?Near {
    var rows = Query.raw(Near, "SELECT id, start_time, end_time, properties, properties = ? AS same FROM kevent" ++
        " WHERE event_type = ? AND user_id = ? AND kclient = ? AND end_time " ++
        (if (where == .before) "< ? ORDER BY end_time DESC" else ">= ? ORDER BY end_time") ++ " LIMIT 1", .{
        orm.Json{ .text = b.properties }, b.event, b.user, client, orm.Timestamp{ .us = b.at },
    });
    defer rows.deinit(a);
    return rows.next(db, a);
}

fn mergeIn(b: Beat, max_gap: i64, db: *Db, a: std.mem.Allocator, io: std.Io) !Merged {
    const client = try clientId(b, db, a, io);
    const before = try near(.before, b, client, db, a);
    const after = try near(.after, b, client, db, a);
    if (after) |e| if (e.start.us <= b.at) {
        if (e.same) {
            if (justSplit(before, e, b)) try setStart(e, b.at, db);
            return .known;
        }
        if (e.start.us == b.at or e.end.us == b.at) return .taken;
        return giveWay(b, before, e, client, db, a, io);
    };

    const reach = if (lasts(b, a)) std.math.maxInt(i64) else max_gap;
    const from = if (before) |e| e.same and b.at -| e.end.us <= reach else false;
    const to = if (after) |e| e.same and e.start.us -| b.at <= reach else false;
    // The later one keeps its id: it may still go on.
    if (from and to) {
        try Query.delete(Event).where(.id, .equals, before.?.id).exec(db);
        try setStart(after.?, before.?.start.us, db);
    } else if (from) {
        try setEnd(before.?, b.at, db);
    } else if (to) {
        try setStart(after.?, b.at, db);
    } else return if (try insert(b, client, b.at, b.at, .{ .text = b.properties }, db, a, io)) .began else .taken;
    return .extended;
}

/// Whether `e` begins where a split put it, a few seconds before `b`. Then no
/// heartbeat is known to have said so in between.
fn justSplit(before: ?Near, e: Near, b: Beat) bool {
    return if (before) |p| e.start.us - p.end.us == 1 and b.at - e.start.us <= some_beats else false;
}

/// `e` covers the heartbeat `b`, which says something else, so it was
/// interrupted. When its own last heartbeat before that was isn't known.
fn giveWay(b: Beat, before: ?Near, e: Near, client: orm.Uuid, db: *Db, a: std.mem.Allocator, io: std.Io) !Merged {
    try setStart(e, b.at + 1, db);
    // An interruption that is being reported heartbeat after heartbeat: the
    // few seconds since the one before belong to it.
    const goes_on = justSplit(before, e, b);
    if (goes_on and before.?.same) {
        try setEnd(before.?, b.at, db);
        return .split;
    }
    if (!goes_on and !try insert(b, client, e.start.us, b.at - 1, e.properties, db, a, io)) return error.Overlap;
    if (!try insert(b, client, b.at, b.at, .{ .text = b.properties }, db, a, io)) return error.Overlap;
    return .split;
}

fn setStart(e: Near, at: i64, db: *Db) !void {
    try Query.update(Event).set(.{ .start_time = orm.Timestamp{ .us = at } }).where(.id, .equals, e.id).exec(db);
}

fn setEnd(e: Near, at: i64, db: *Db) !void {
    try Query.update(Event).set(.{ .end_time = orm.Timestamp{ .us = at } }).where(.id, .equals, e.id).exec(db);
}

/// False if the user has another event of this kind that ends in the same
/// microsecond, from another client.
fn insert(b: Beat, client: orm.Uuid, start: i64, end: i64, properties: orm.Json, db: *Db, a: std.mem.Allocator, io: std.Io) !bool {
    return try Query.insertInto(Event).orIgnore().values(.{
        .id = orm.Uuid.v7(io),
        .kclient = client,
        .user_id = b.user,
        .event_type = b.event,
        .start_time = orm.Timestamp{ .us = start },
        .end_time = orm.Timestamp{ .us = end },
        .properties = properties,
    }).returning(.id).fetch(db, a) != null;
}

fn clientId(b: Beat, db: *Db, a: std.mem.Allocator, io: std.Io) !orm.Uuid {
    const known = Query.from(.c, Client)
        .select(.{ .c = .{ .id = .id, .kname = .kname, .kversion = .kversion, .host = .host } })
        .where(.kname, .equals, b.client)
        .andWhere(.kversion, .equals, b.version)
        .andWhere(.host, .equals, b.host)
        .limit(1);
    if (try known.first(db, a)) |row| return row.id;
    const new = try Query.insertInto(Client).orIgnore().values(.{
        .id = orm.Uuid.v7(io),
        .kname = b.client,
        .kversion = b.version,
        .host = b.host,
    }).returning(.id).fetch(db, a);
    // Null: somebody else was quicker.
    return new orelse (try known.first(db, a) orelse return error.NoClient).id;
}

pub const Row = struct {
    id: orm.Uuid,
    event: []const u8,
    user: []const u8,
    client: []const u8,
    version: []const u8,
    host: []const u8,
    start: orm.Timestamp,
    end: orm.Timestamp,
    properties: orm.Json,
};

const columns =
    \\e.id, e.event_type, e.user_id, c.kname, c.kversion, c.host, e.start_time, e.end_time, e.properties
;

pub const Sort = enum { start, end, duration };

/// The last row of the part before: what it is sorted by, and its id for those
/// that are equal in that.
pub const Place = struct { key: i64, id: orm.Uuid };

pub const Part = struct {
    /// Empty: all.
    event: []const u8 = "",
    client: []const u8 = "",
    host: []const u8 = "",
    sort: Sort = .end,
    descending: bool = true,
    after: ?Place = null,
    limit: u32 = 50,
};

pub fn list(ctx: struct { Part }, db: *Db, arena: Arena) ![]const Row {
    return switch (ctx[0].sort) {
        inline else => |sort| if (ctx[0].descending) part(sort, " DESC", "<", ctx[0], db, arena.value) else part(sort, "", ">", ctx[0], db, arena.value),
    };
}

fn part(comptime sort: Sort, comptime dir: []const u8, comptime cmp: []const u8, p: Part, db: *Db, a: std.mem.Allocator) ![]const Row {
    const key = switch (sort) {
        .start => "e.start_time",
        .end => "e.end_time",
        .duration => "(extract(epoch FROM e.end_time - e.start_time) * 1000000)::bigint",
    };
    const after = p.after orelse Place{ .key = 0, .id = .{ .bytes = @splat(0) } };
    var rows = Query.raw(Row, "SELECT " ++ columns ++
        " FROM kevent e JOIN kclient c ON c.id = e.kclient" ++
        " WHERE (? = '' OR e.event_type = ?) AND (? = '' OR c.kname = ?) AND (? = '' OR c.host = ?)" ++
        " AND (? OR (" ++ key ++ ", e.id) " ++ cmp ++ " (?, ?))" ++
        " ORDER BY " ++ key ++ dir ++ ", e.id" ++ dir ++ " LIMIT ?", .{
        p.event,         p.event,
        p.client,        p.client,
        p.host,          p.host,
        p.after == null, if (sort == .duration) after.key else orm.Timestamp{ .us = after.key },
        after.id,        @as(i64, p.limit),
    });
    return all(Row, &rows, db, a);
}

/// The latest event of every client and user, if it ended after `since`.
pub fn recent(ctx: struct { i64 }, db: *Db, arena: Arena) ![]const Row {
    var rows = Query.raw(Row, "SELECT DISTINCT ON (e.kclient, e.user_id) " ++ columns ++
        " FROM kevent e JOIN kclient c ON c.id = e.kclient WHERE e.end_time >= ?" ++
        " ORDER BY e.kclient, e.user_id, e.end_time DESC", .{orm.Timestamp{ .us = ctx[0] }});
    return all(Row, &rows, db, arena.value);
}

pub const Source = struct { event: []const u8, client: []const u8, host: []const u8 };

pub fn sources(db: *Db, arena: Arena) ![]const Source {
    var rows = Query.raw(Source,
        \\SELECT DISTINCT k.event_type, c.kname, c.host
        \\  FROM (SELECT DISTINCT event_type, kclient FROM kevent) k JOIN kclient c ON c.id = k.kclient
        \\  ORDER BY 1, 2, 3
    , .{});
    return all(Source, &rows, db, arena.value);
}

/// Whether the database answers.
pub fn ping(db: *Db) !void {
    _ = try db.scalarInt("SELECT 1::bigint");
}

fn all(comptime T: type, rows: anytype, db: *Db, a: std.mem.Allocator) ![]const T {
    defer rows.deinit(a);
    var out: std.ArrayList(T) = .empty;
    while (try rows.next(db, a)) |row| try out.append(a, row);
    return out.items;
}

test {
    _ = @import("tables_test.zig");
}
