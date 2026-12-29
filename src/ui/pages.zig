//! The pages themselves, their scripts and styles. All open: a browser cannot
//! send a token with any of them, and none says anything about the events.
//! The data comes from api.zig.
const std = @import("std");
const core = @import("kw-core");
const http = @import("kw-http");

const app = @import("../root.zig");

pub const Ctx = struct { request: *http.Request, response: *http.Response };

/// Where events.js finds pictures.
const pictures = "https://cdn.jsdelivr.net https://i.scdn.co";

const Page = Reply("text/html; charset=utf-8");
const Style = Reply("text/css; charset=utf-8");
const Script = Reply("text/javascript; charset=utf-8");

pub fn Reply(comptime content_type: []const u8) type {
    return struct {
        pub const ContentType = content_type;

        status: u16 = 200,
        body: []const u8 = "",
        cache: []const u8 = "no-cache",
        tag: ?[]const u8 = null,
        /// Of a page: what its scripts may ask besides this server, with a space before it.
        connect: []const u8 = "",

        /// The sign-in service doesn't answer.
        pub const busy: @This() = .{ .status = 503, .cache = "no-store" };

        pub fn write(self: *const @This(), io: std.Io, writer: *std.Io.Writer, res: *http.Response) !void {
            _ = io;
            res.status = self.status;
            res.content_type = null;
            res.header("Content-Type", content_type);
            res.header("Cache-Control", self.cache);
            if (comptime std.mem.startsWith(u8, content_type, "text/html")) {
                // Scripts are local. Pictures of apps and albums are not.
                res.header("Content-Security-Policy", try res.arena.print("default-src 'none'; script-src 'self'; style-src 'self'; img-src data: " ++ pictures ++ "; connect-src 'self'{s}; base-uri 'none'; frame-ancestors 'none'; form-action 'self'", .{self.connect}));
                res.header("Referrer-Policy", "no-referrer");
            }
            if (self.tag) |t| res.header("ETag", t);
            if (self.status == 503) res.header("Retry-After", "1");
            try writer.writeAll(self.body);
        }
    };
}

pub const Routes = struct {
    pub fn @"GET / @index"(ctx: Ctx, p: core.event.Properties, conf: *app.AppConfig) !Page {
        return shown(ctx, p, conf, comptime page("Events", "events.js", @embedFile("../web/events.html")));
    }

    pub fn @"GET /web/app.css @webStyle"(ctx: Ctx) Style {
        return file(Style, ctx, "app.css");
    }

    pub fn @"GET /web/{name} @webScript"(ctx: struct {
        request: *http.Request,
        response: *http.Response,
        captures: struct { name: []const u8 },
    }) Script {
        inline for (.{ "app.js", "login.js", "events.js" }) |name| {
            if (std.mem.eql(u8, ctx.captures.name, name)) return file(Script, .{ .request = ctx.request, .response = ctx.response }, name);
        }
        return .{ .status = 404 };
    }
};

/// Asked for again on every page view, answered with 304 while the program is
/// the same.
fn file(comptime R: type, ctx: Ctx, comptime name: []const u8) R {
    const bytes = @embedFile("../web/" ++ name);
    const tag = comptime http.data.etag(bytes);
    if (ctx.request.header("if-none-match")) |known| if (std.mem.indexOf(u8, known, tag[1 .. tag.len - 1]) != null) return .{ .status = 304, .tag = tag };
    return .{ .body = bytes, .tag = tag };
}

// ------------------------------------------------------------------ the frame

const View = struct { name: []const u8, href: []const u8, icon: []const u8 };

const views: []const View = &.{
    .{ .name = "Events", .href = "/", .icon = "M8.25 6.75h12M8.25 12h12m-12 5.25h12M3.75 6.75h.01M3.75 12h.01M3.75 17.25h.01" },
};
const mark = "M2.25 12h4.5l3-7.5 4.5 15 3-7.5h4.5";
const sign_out = "M15.75 9V5.25A2.25 2.25 0 0 0 13.5 3h-6a2.25 2.25 0 0 0-2.25 2.25v13.5A2.25 2.25 0 0 0 7.5 21h6a2.25 2.25 0 0 0 2.25-2.25V15m3 0 3-3m0 0-3-3m3 3H9";
const chevrons = "m5.25 4.5 6.75 6.75-6.75 6.75m9-13.5 6.75 6.75-6.75 6.75";

fn icon(comptime path: []const u8) []const u8 {
    return "<svg aria-hidden=\"true\" xmlns=\"http://www.w3.org/2000/svg\" fill=\"none\" viewBox=\"0 0 24 24\" stroke-width=\"1.5\" stroke=\"currentColor\"><path stroke-linecap=\"round\" stroke-linejoin=\"round\" d=\"" ++ path ++ "\"/></svg>";
}

fn label(comptime path: []const u8, comptime text: []const u8) []const u8 {
    return "<span class=\"kw-sidebar__icon\">" ++ icon(path) ++ "</span><span class=\"kw-sidebar__text\">" ++ text ++ "</span>";
}

pub fn script(comptime name: []const u8) []const u8 {
    return "<script src=\"/web/" ++ name ++ "\"></script>";
}

pub fn head(comptime title: []const u8) []const u8 {
    return "<!doctype html>\n<html lang=\"en\"><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width, initial-scale=1\"><title>" ++ title ++
        " - KWatcher</title><link rel=\"icon\" href=\"data:,\"><link rel=\"stylesheet\" href=\"/web/app.css\"></head><body>\n";
}

/// The card people see before they are let in, the same as in every app. `trouble` is why the last try failed.
pub fn signIn(comptime title: []const u8, comptime trouble: ?[]const u8) []const u8 {
    @setEvalBranchQuota(20_000);
    const card = @embedFile("../web/sign-in.html");
    const at = std.mem.indexOf(u8, card, "@ERROR@").?;
    return head(title) ++ card[0..at] ++ (if (trouble) |t| "<span class=\"kw-field__error\" role=\"alert\">" ++ t ++ "</span>" else "") ++ card[at + "@ERROR@".len ..] ++
        script("app.js") ++ script("login.js") ++ "</body></html>";
}

fn sidebar(comptime current: []const u8) []const u8 {
    comptime var links: []const u8 = "";
    inline for (views) |v| links = links ++ "<a class=\"kw-sidebar__item\" href=\"" ++ v.href ++ "\" title=\"" ++ v.name ++ "\"" ++
        (if (std.mem.eql(u8, v.name, current)) " aria-current=\"page\"" else "") ++ ">" ++ label(v.icon, v.name) ++ "</a>";
    return "<div class=\"kw-sidebar\"><div class=\"kw-sidebar__head\"><span class=\"kw-sidebar__mark\">" ++ icon(mark) ++ "</span><span class=\"kw-sidebar__text\">KWatcher</span></div>" ++
        "<nav class=\"kw-sidebar__nav\" aria-label=\"Main\">" ++ links ++ "</nav><div class=\"kw-sidebar__foot\">" ++
        "<button class=\"kw-sidebar__item\" type=\"button\" title=\"Sign out\" data-signout>" ++ label(sign_out, "Sign out") ++ "</button>" ++
        "<button class=\"kw-sidebar__item kw-sidebar__toggle\" type=\"button\" title=\"Collapse\" aria-expanded=\"false\">" ++ label(chevrons, "Collapse") ++ "</button></div></div>";
}

/// A page with the id of the trace that its own request started. The scripts send it with everything they ask for, so that
/// one tab is one trace (app.js), and swap it for one with the user in it where kw-kwev-telemetry is to be found.
fn shown(ctx: Ctx, p: core.event.Properties, conf: *app.AppConfig, comptime text: []const u8) !Reply("text/html; charset=utf-8") {
    const cut = comptime std.mem.indexOf(u8, text, "<body>\n").? + "<body>\n".len;
    const a = ctx.response.arena;
    const telemetry = if (conf.telemetry) |at| try a.print(" data-telemetry=\"{s}\"", .{at}) else "";
    return .{ .connect = if (conf.telemetry) |at| try a.print(" {s}", .{at}) else "", .body = try a.print("{s}<div id=\"kw-page\" data-correlation=\"{f}\" hidden{s}></div>\n{s}", .{ comptime text[0..cut], p.correlation_id, telemetry, comptime text[cut..] }) };
}

fn page(comptime title: []const u8, comptime own: []const u8, comptime main: []const u8) []const u8 {
    @setEvalBranchQuota(10_000);
    return head(title) ++ "<div class=\"kw-shell\">\n" ++ sidebar(title) ++ "\n<main class=\"kw-shell__main\">\n" ++
        main ++ "</main>\n</div>\n" ++
        script("app.js") ++ script(own) ++ "\n</body></html>\n";
}
