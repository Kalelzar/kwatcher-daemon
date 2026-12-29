//! Memory for events that need more than a little. The framework gives each event a fixed block for what lives as long
//! as the event (8 KiB on x86, 128 KiB on ARM). A listing of stored files
//! outgrows it. Registered after the defaults, this one wins.
const std = @import("std");
const core = @import("kw-core");

pub const EventArena = struct {
    arena: std.heap.ArenaAllocator = undefined,
    allocator: core.mem.ScopedAllocator = undefined,

    pub fn construct(self: *EventArena) !void {
        self.arena = .init(std.heap.smp_allocator);
        self.allocator = .{ .value = self.arena.allocator() };
    }

    pub fn deconstruct(self: *EventArena) void {
        self.arena.deinit();
    }
};
