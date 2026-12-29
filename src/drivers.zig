const std = @import("std");
const amqp = @import("kw-amqp");
const auth_oidc = @import("kw-auth-oidc");
const core = @import("kw-core");
const cron = @import("kw-cron");
const http = @import("kw-http");
const client = @import("kw-http-client");
const postgres = @import("kw-postgres");
const protocol = @import("kw-protocol");
const signal = @import("kw-signal");

const app = @import("root.zig");
const http_routes = @import("http.zig");
const lifecycle_routes = @import("lifecycle.zig");
const messages = @import("messages.zig");
const tables = @import("tables.zig");
const timers = @import("timers.zig");
const ui_api = @import("ui/api.zig");
const ui_login = @import("ui/login.zig");
const ui_pages = @import("ui/pages.zig");

pub const Context = struct {
    /// The id kwatcher-client assigns to this instance.
    client: protocol.client_registration.registry = .{ .assigned_id = null },
    /// The connection string of the database.
    secrets: protocol.secret.registry = .{},
    /// Where the sign-in provider describes itself (`auth.well_known`).
    oidc: auth_oidc.egress.Context = .{},

    pub fn deinit(self: *Context, alloc: std.mem.Allocator) void {
        if (self.client.assigned_id) |id| alloc.free(id);
        self.secrets.deinit(alloc);
    }
};

pub const protocols: []const protocol.Kind = &.{ .client_registration, .secret };

const amqp_driver = amqp.Driver
    .new(.amqp)
    .config("driver.amqp")
    .listen(true)
    .jobs(1)
    .routes(protocol.use(amqp, protocols, Context) ++ amqp.From(messages, Context))
    .build();

const cron_driver = cron.Driver
    .new(.cron)
    .listen(true)
    .jobs(1)
    .routes(core.meta.flatten(&.{ protocol.use(cron, protocols, Context), cron.From(auth_oidc.Timers), cron.From(timers) }))
    .build();

/// The pages and their data. The events come only with a token.
const ui_driver = http.Driver
    .new(.ui)
    .config("driver.ui")
    .listen(true)
    .jobs(1)
    .routes(core.meta.flatten(&.{
        http.From(ui_pages.Routes, void),
        http.From(ui_login.Routes, void),
        auth_oidc.WithAuth(http.From(ui_api.Routes, void), .{}),
    }))
    .error_handler(http.DefaultErrorHandler)
    .build();

const private_driver = http.Driver
    .new(.private)
    .config("driver.private")
    .listen(true)
    .jobs(1)
    .routes(http.From(http_routes.Own, void))
    .error_handler(http.DefaultErrorHandler)
    .build();

/// Fetches the sign-in provider's keys, which people's tokens are checked
/// against.
const oidc_driver = client.Driver
    .new(.oidc)
    .config("driver.oidc")
    .listen(true)
    .jobs(1)
    .routes(client.From(auth_oidc.egress.Routes, Context))
    .error_handler(client.DefaultErrorHandler)
    .build();

/// Linux only; a Windows dev build runs without it.
pub const signal_routes = signal.From(signal.default.Shutdown);
const signal_driver = signal.Driver
    .new(.signal)
    .listen(true)
    .jobs(1)
    .routes(signal_routes)
    .build();

const snapshot: postgres.orm.ir.Schema = @import("kw-postgres--snapshot");
const postgres_driver = postgres.Driver
    .new(.postgres)
    .config("driver.postgres")
    .listen(false)
    .jobs(0)
    .routes(postgres.From(tables) ++ postgres.Migrations(snapshot, @import("kw-postgres--migrations")))
    .build();

const base_registry = core.DriverRegistry
    .new()
    .client(app.client_info)
    .lifecycle(core.meta.flatten(&.{
        protocol.use(struct {
            pub const kind = .internal;
        }, protocols, Context),
        core.lifecycle.From(auth_oidc.Lifecycle),
        core.lifecycle.From(lifecycle_routes),
    }))
    .registerHandler(cron_driver)
    .registerHandler(amqp_driver);

pub const drivers = (if (signal.supported) base_registry.registerHandler(signal_driver) else base_registry)
    .registerHandler(ui_driver)
    .registerHandler(private_driver)
    .registerHandler(oidc_driver)
    .registerHandler(postgres_driver);

pub const Scheduler = drivers.SchedulerMap();
