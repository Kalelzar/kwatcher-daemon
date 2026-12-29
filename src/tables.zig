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
    /// The latest event goes on.
    extended,
    /// A new one began.
    began,
    /// There is a later one already. Nothing changed.
    late,
    /// The user has another event of this kind that ends in the same
    /// microsecond. Nothing changed.
    taken,
    /// The database can't store it, and never will.
    refused,
};

/// Extends the latest event of this kind, user and client if it says the same,
/// however long ago that was, or begins a new one.
///
/// Reads, then writes: two at once for one client could begin an event twice.
/// The messages are taken one by one (main.zig).
pub fn merge(ctx: struct { Beat }, db: *Db, arena: Arena, io: std.Io) !Merged {
    try db.begin();
    const merged = mergeIn(ctx[0], db, arena.value, io) catch |e| {
        const refused = e == error.PG and isRefusal(db);
        if (refused and !builtin.is_test) std.log.scoped(.daemon).err("a heartbeat of {s} on {s} can't be stored: {s}", .{ ctx[0].client, ctx[0].host, db.lastError() });
        db.rollback();
        return if (refused) .refused else e;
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

fn mergeIn(b: Beat, db: *Db, a: std.mem.Allocator, io: std.Io) !Merged {
    const client = try clientId(b, db, a, io);
    const at: orm.Timestamp = .{ .us = b.at };
    const properties: orm.Json = .{ .text = b.properties };
    const Latest = struct { id: orm.Uuid, later: bool, same: bool };
    var latest = Query.raw(Latest,
        \\SELECT id, end_time > ? AS later, properties = ? AS same
        \\  FROM kevent WHERE event_type = ? AND user_id = ? AND kclient = ?
        \\  ORDER BY end_time DESC LIMIT 1
    , .{ at, properties, b.event, b.user, client });
    const found = found: {
        defer latest.deinit(a);
        break :found try latest.next(db, a);
    };
    if (found) |l| {
        if (l.later) return .late;
        if (l.same) {
            try Query.update(Event).set(.{ .end_time = at }).where(.id, .equals, l.id).exec(db);
            return .extended;
        }
    }
    const new = try Query.insertInto(Event).orIgnore().values(.{
        .id = orm.Uuid.v7(io),
        .kclient = client,
        .user_id = b.user,
        .event_type = b.event,
        .start_time = at,
        .end_time = at,
        .properties = properties,
    }).returning(.id).fetch(db, a);
    return if (new == null) .taken else .began;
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
