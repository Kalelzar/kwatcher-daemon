//! Signing in, as in kw-ggx and kw-secret: authorization code with
//! PKCE through the provider, stateless, the code exchanged here and the
//! tokens handed to the browser. These routes are open, since they are how a
//! token is obtained.
//!
//! Tokens and codes are read from the request itself, never declared as a
//! route's body or query: those are copied into kwev traces.
const std = @import("std");
const auth_oidc = @import("kw-auth-oidc");
const core = @import("kw-core");
const http = @import("kw-http");

const app = @import("../root.zig");
const pages = @import("pages.zig");
const Reply = pages.Reply;
const Ctx = pages.Ctx;

const Allocator = std.mem.Allocator;

const cookie_name = "kwatcher_daemon_pkce";

pub const Routes = struct {
    pub fn @"GET /login @login"(_: Ctx) Reply("text/html; charset=utf-8") {
        return .{ .body = comptime pages.signIn("Sign in", null) };
    }

    pub fn @"GET /login/start @loginStart"(ctx: Ctx, settings: *auth_oidc.Settings, conf: *app.AppConfig, persistent: core.mem.TaggedAllocator, io: std.Io) !Reply("text/html; charset=utf-8") {
        const a = ctx.response.arena;
        const client_id = conf.auth_client_id orelse return refused("Sign-in is not set up (app.auth_client_id).");
        const endpoint = (discover(io, persistent.allocator(), a, settings.well_known) catch return refused("The sign-in service did not answer.")).authorization_endpoint orelse
            return refused("The sign-in service has no sign-in page.");

        var secret: [32]u8 = undefined;
        try io.randomSecure(&secret);
        const verifier = try encode(a, &secret);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(verifier, &digest, .{});
        var nonce: [16]u8 = undefined;
        try io.randomSecure(&nonce);
        const state = try encode(a, &nonce);

        var url: std.Io.Writer.Allocating = .init(a);
        try url.writer.print("{s}{s}response_type=code&scope=openid&code_challenge_method=S256&code_challenge={s}&state={s}&client_id=", .{
            endpoint, if (std.mem.indexOfScalar(u8, endpoint, '?') == null) "?" else "&", try encode(a, &digest), state,
        });
        try escape(&url.writer, client_id);
        try url.writer.writeAll("&redirect_uri=");
        try escape(&url.writer, try callbackUri(a, ctx.request));

        ctx.response.header("Set-Cookie", try a.print(cookie_name ++ "={s}.{s}; Path=/login; Max-Age=600; HttpOnly; SameSite=Lax", .{ state, verifier }));
        ctx.response.header("Location", url.written());
        return .{ .status = 302, .cache = "no-store" };
    }

    pub fn @"GET /login/callback @loginCallback"(ctx: Ctx, settings: *auth_oidc.Settings, conf: *app.AppConfig, persistent: core.mem.TaggedAllocator, io: std.Io) !Reply("text/html; charset=utf-8") {
        const a = ctx.response.arena;
        ctx.response.header("Set-Cookie", cookie_name ++ "=; Path=/login; Max-Age=0");

        const query = try ctx.request.query();
        if (query.get("error")) |e| return failure(a, query.get("error_description") orelse e);
        const code = query.get("code") orelse return failure(a, "The sign-in service sent no code.");
        const pkce = cookie(ctx.request.header("cookie") orelse "", cookie_name) orelse return failure(a, "This took too long. Start again.");
        const dot = std.mem.indexOfScalar(u8, pkce, '.') orelse return failure(a, "Start again.");
        if (!std.mem.eql(u8, pkce[0..dot], query.get("state") orelse "")) return failure(a, "This answer belongs to another sign-in. Start again.");

        const client_id = conf.auth_client_id orelse return failure(a, "Sign-in is not set up (app.auth_client_id).");
        var form: std.Io.Writer.Allocating = .init(a);
        try form.writer.writeAll("grant_type=authorization_code&code=");
        try escape(&form.writer, code);
        try form.writer.writeAll("&redirect_uri=");
        try escape(&form.writer, try callbackUri(a, ctx.request));
        try form.writer.writeAll("&client_id=");
        try escape(&form.writer, client_id);
        try form.writer.writeAll("&code_verifier=");
        try escape(&form.writer, pkce[dot + 1 ..]);
        const t = exchange(io, persistent.allocator(), a, settings.well_known, form.written()) catch return failure(a, "The sign-in service did not answer.");
        const token = t.access_token orelse return failure(a, t.error_description orelse "The sign-in service gave no token.");

        var out: std.Io.Writer.Allocating = .init(a);
        const w = &out.writer;
        try w.writeAll(comptime pages.head("Signing in") ++ "<div id=\"tokens\" hidden data-token=\"");
        try html(w, token);
        try w.writeAll("\" data-refresh=\"");
        try html(w, t.refresh_token orelse "");
        try w.print("\" data-expires=\"{d}\"></div>" ++ pages.script("app.js") ++ pages.script("login.js") ++ "</body></html>", .{t.expires_in orelse 0});
        return .{ .body = out.written(), .cache = "no-store" };
    }

    /// A refusal signs the page out; an unavailable provider leaves it signed in.
    pub fn @"POST /login/refresh @loginRefresh"(ctx: Ctx, settings: *auth_oidc.Settings, conf: *app.AppConfig, persistent: core.mem.TaggedAllocator, io: std.Io) !Reply("application/json") {
        const a = ctx.response.arena;
        const denied: Reply("application/json") = .{ .status = 401, .body = "{}", .cache = "no-store" };
        const client_id = conf.auth_client_id orelse return .busy;
        const body = std.json.parseFromSliceLeaky(struct { refresh_token: []const u8 }, a, ctx.request.body() orelse "", .{}) catch return denied;
        if (body.refresh_token.len == 0) return denied;

        var form: std.Io.Writer.Allocating = .init(a);
        try form.writer.writeAll("grant_type=refresh_token&client_id=");
        try escape(&form.writer, client_id);
        try form.writer.writeAll("&refresh_token=");
        try escape(&form.writer, body.refresh_token);
        const t = exchange(io, persistent.allocator(), a, settings.well_known, form.written()) catch return .busy;
        const token = t.access_token orelse return if (std.mem.eql(u8, t.@"error" orelse "", "invalid_grant")) denied else .busy;
        return .{ .cache = "no-store", .body = try a.print("{f}", .{std.json.fmt(.{
            .access_token = token,
            .refresh_token = t.refresh_token orelse "",
            .expires_in = t.expires_in orelse 0,
        }, .{})}) };
    }
};

fn refused(comptime text: []const u8) Reply("text/html; charset=utf-8") {
    return .{ .status = 503, .body = comptime pages.signIn("Could not sign in", text), .cache = "no-store" };
}

fn failure(a: Allocator, text: []const u8) !Reply("text/html; charset=utf-8") {
    @setEvalBranchQuota(20_000);
    const page = comptime pages.signIn("Could not sign in", "\x00");
    const at = comptime std.mem.indexOfScalar(u8, page, 0).?;
    var out: std.Io.Writer.Allocating = .init(a);
    try out.writer.writeAll(page[0..at]);
    try html(&out.writer, text);
    try out.writer.writeAll(page[at + 1 ..]);
    return .{ .status = 403, .body = out.written(), .cache = "no-store" };
}

/// From the Host header; nginx ends TLS and says so in X-Forwarded-Proto.
fn callbackUri(a: Allocator, req: *http.Request) ![]const u8 {
    return a.print("{s}://{s}/login/callback", .{ req.header("x-forwarded-proto") orelse "http", req.header("host") orelse "localhost" });
}

const Endpoints = struct { authorization_endpoint: ?[]const u8 = null, token_endpoint: ?[]const u8 = null };
const Tokens = struct { access_token: ?[]const u8 = null, refresh_token: ?[]const u8 = null, expires_in: ?i64 = null, @"error": ?[]const u8 = null, error_description: ?[]const u8 = null };

fn discover(io: std.Io, gpa: Allocator, a: Allocator, well_known: []const u8) !Endpoints {
    return fetch(Endpoints, io, gpa, a, well_known, null);
}

fn exchange(io: std.Io, gpa: Allocator, a: Allocator, well_known: []const u8, form: []const u8) !Tokens {
    const endpoints = try discover(io, gpa, a, well_known);
    return fetch(Tokens, io, gpa, a, endpoints.token_endpoint orelse return error.NoTokenEndpoint, form);
}

/// Signing in is rare, so nothing is cached and no connection kept.
fn fetch(comptime T: type, io: std.Io, gpa: Allocator, a: Allocator, url: []const u8, form: ?[]const u8) !T {
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var w: std.Io.Writer.Allocating = .init(a);
    const r = try client.fetch(.{
        .location = .{ .url = url },
        .method = if (form != null) .POST else .GET,
        .payload = form,
        .keep_alive = false,
        .response_writer = &w.writer,
        .headers = if (form != null) .{ .content_type = .{ .override = "application/x-www-form-urlencoded" } } else .{},
    });
    // Token errors come as a 400 with a JSON body.
    if (r.status != .ok and (form == null or (r.status != .bad_request and r.status != .unauthorized))) return error.BadStatus;
    return std.json.parseFromSliceLeaky(T, a, w.written(), .{ .ignore_unknown_fields = true });
}

fn encode(a: Allocator, bytes: []const u8) ![]const u8 {
    const e = std.base64.url_safe_no_pad.Encoder;
    return e.encode(try a.alloc(u8, e.calcSize(bytes.len)), bytes);
}

/// Percent-encoded, all but the unreserved characters.
fn escape(w: *std.Io.Writer, s: []const u8) !void {
    for (s) |c| switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '-', '.', '_', '~' => try w.writeByte(c),
        else => try w.print("%{X:0>2}", .{c}),
    };
}

fn html(w: *std.Io.Writer, s: []const u8) !void {
    for (s) |c| switch (c) {
        '&', '<', '>', '"', '\'' => try w.print("&#{d};", .{c}),
        else => try w.writeByte(c),
    };
}

fn cookie(cookies: []const u8, name: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, cookies, ';');
    while (it.next()) |part| {
        const p = std.mem.trim(u8, part, " ");
        if (p.len > name.len and std.mem.startsWith(u8, p, name) and p[name.len] == '=') return p[name.len + 1 ..];
    }
    return null;
}

test "cookie, escape and html" {
    try std.testing.expectEqualStrings("s.v", cookie("a=1; " ++ cookie_name ++ "=s.v; b=2", cookie_name).?);
    try std.testing.expectEqual(null, cookie(cookie_name ++ "2=s.v", cookie_name));
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try escape(&w, "a b/c~d");
    try html(&w, "<\"x\">");
    try std.testing.expectEqualStrings("a%20b%2Fc~d&#60;&#34;x&#34;&#62;", w.buffered());
}
