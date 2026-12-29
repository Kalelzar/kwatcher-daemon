//! What goes with the queries of `tables.zig`, whose public functions are all
//! routes.
const std = @import("std");
const core = @import("kw-core");

const tables = @import("tables.zig");

pub fn placeOf(row: tables.Row, sort: tables.Sort) tables.Place {
    return .{ .id = row.id, .key = switch (sort) {
        .start => row.start.us,
        .end => row.end.us,
        .duration => row.end.us - row.start.us,
    } };
}

fn Result(comptime tag: @EnumLiteral()) type {
    const R = @typeInfo(@TypeOf(@field(tables, @tagName(tag)))).@"fn".return_type.?;
    return @typeInfo(R).error_union.payload;
}

/// How the rest of the program calls them.
pub fn Live(comptime Scheduler: type) type {
    return struct {
        inj: *core.deps.DepCtx,
        sched: Scheduler,

        pub fn init(inj: *core.deps.DepCtx) !@This() {
            return .{ .inj = inj, .sched = try inj.require(Scheduler) };
        }

        pub fn call(self: @This(), comptime tag: @EnumLiteral(), args: anytype) anyerror!Result(tag) {
            // Without arguments the driver's type for them is an empty struct,
            // which only a literal becomes.
            if (comptime @typeInfo(@TypeOf(args)).@"struct".field_names.len == 0) return self.sched.callImmediate(tag, .{}, self.inj);
            return self.sched.callImmediate(tag, args, self.inj);
        }
    };
}

/// Whether the database can't be reached, as opposed to a mistake of ours: no
/// connection yet, all in use for longer than anybody should wait, or one that
/// broke. The pool replaces that one, but notices only when it is used.
pub fn isAway(e: anyerror) bool {
    return switch (e) {
        error.NotConnected, error.Timeout, error.EndOfStream, error.ReadFailed, error.WriteFailed, error.BrokenPipe, error.ConnectionResetByPeer, error.ConnectionRefused => true,
        else => false,
    };
}
