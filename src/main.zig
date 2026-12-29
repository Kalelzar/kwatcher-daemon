const std = @import("std");
const builtin = @import("builtin");

const amqp = @import("kw-amqp");
const auth_oidc = @import("kw-auth-oidc");
const core = @import("kw-core");
const cron = @import("kw-cron");
const kwatcher = @import("kwatcher");
const http = @import("kw-http");
const client = @import("kw-http-client");
const postgres = @import("kw-postgres");
const protocol = @import("kw-protocol");
const signal = @import("kw-signal");

const app = @import("root.zig");
const EventArena = @import("event_arena.zig").EventArena;
pub const drivers = @import("drivers.zig");

pub const std_options = std.Options{
    .log_scope_levels = &[_]std.log.ScopeLevel{
        .{ .scope = .dependency, .level = .info },
        .{ .scope = .server, .level = .info },
        .{ .scope = .intern_fmt_cache, .level = .warn },
        .{ .scope = .client, .level = .info },
        .{ .scope = .amqp_client, .level = .warn },
        .{ .scope = .circuit_breaker_client, .level = .warn },
        .{ .scope = .daemon, .level = .info },
    },
};

pub const Config = struct {
    server: kwatcher.server.Config = .{},
    driver: drivers.drivers.DriverConfig(),
    protocols: struct {
        client_registration: protocol.client_registration.Config = .{},
        secret: protocol.secret.Config = .{},
    } = .{},
    /// Whose tokens the events are given to.
    auth: auth_oidc.Settings,
    app: app.AppConfig,
};

var config_slot: Config = undefined;

pub fn juicyMain(backing: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map) !void {
    var persistent = core.mem.PersistentAllocator.init(io, backing);
    defer persistent.deinit();
    const root = try persistent.suballocator("daemon");
    const allocator = try root.suballocator("di");
    var allocator_context = struct { persistent: *core.mem.PersistentAllocator }{ .persistent = &persistent };

    if (comptime signal.supported) {
        signal.blockRouted(drivers.signal_routes);
    }

    var arena = std.heap.ArenaAllocator.init(try root.allocatorFor("config"));
    defer arena.deinit();
    const a = arena.allocator();

    config_slot = try core.config.findConfigFile(Config, a, io, environ, "daemon") orelse {
        std.log.err("Could not load config!", .{});
        return error.MissingConfig;
    };
    try app.validate(&config_slot.app);
    // Not configurable. A heartbeat is stored after looking at the one before
    // it, so there is never more than one at work.
    config_slot.driver.amqp.config.prefetch = 1;

    var ctx: drivers.Context = .{};
    // After the server, whose drivers use it. It wipes the connection string.
    defer ctx.deinit(allocator.allocator());
    ctx.oidc.well_known_path = auth_oidc.egress.pathOf(config_slot.auth.well_known);
    var oidc_store: auth_oidc.DiscoveryStoreCtx = .{};
    oidc_store.store.alloc = try root.allocatorFor("oidc:store");

    var state: app.State = .{};

    const deps = core.deps.DependencyContainer(Config)
        .new(io, drivers.drivers, allocator)
        .static(.all, &allocator_context)
        .with(.all, kwatcher.default.withDefault(&config_slot, app.client_info), allocator)
        // Also provides the client info, with the id the registry assigned.
        .with(.amqp, protocol.deps(drivers.drivers, drivers.Context, drivers.protocols), allocator)
        .with(.amqp, amqp.defaultFor(drivers.drivers, drivers.Context), allocator)
        .scoped(.amqp, EventArena)
        .with(.cron, cron.defaultFor(drivers.drivers), allocator)
        .scoped(.cron, EventArena)
        .with(.all, kwatcher.default.config(kwatcher.server.Config, "server"), allocator)
        .with(.all, kwatcher.default.config(app.AppConfig, "app"), allocator)
        .with(.ui, kwatcher.default.config(http.Config, "driver.ui"), allocator)
        .with(.ui, auth_oidc.extension("auth"), allocator)
        // The rows of a list.
        .scoped(.ui, EventArena)
        .with(.private, kwatcher.default.config(http.Config, "driver.private"), allocator)
        .with(.oidc, client.defaultFor(drivers.drivers, drivers.Context), allocator)
        .with(.oidc, auth_oidc.egress.deps(drivers.drivers), allocator)
        .with(.postgres, kwatcher.default.config(postgres.Config, "driver.postgres"), allocator)
        .with(.postgres, postgres.defaultFor(drivers.drivers), allocator)
        .static(.all, &ctx)
        .static(.all, &oidc_store)
        .static(.all, &state);

    // One for each connection to the database, and one for a heartbeat that
    // waits for it.
    var server = try kwatcher.server.Server(@TypeOf(deps), drivers.drivers)
        .init(io, environ, root, deps, std.math.lossyCast(u8, config_slot.driver.postgres.pool_size +| 1));
    defer server.deinit();

    try server.start();
}

comptime {
    std.testing.refAllDecls(@This());
}

test {
    _ = app;
    _ = @import("tables.zig");
    _ = @import("ui/api.zig");
    _ = @import("ui/login.zig");
}

pub fn main(init: std.process.Init) !void {
    try juicyMain(init.gpa, init.io, init.environ_map);
}
