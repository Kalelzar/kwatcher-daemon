/* What every page uses: words for times and events, the signed-in fetch, the sidebar. As in kw-ggx. */
function esc(s) { return String(s).replace(/[&<>"']/g, function (c) { return "&#" + c.charCodeAt(0) + ";"; }); }
function byId(id) { return document.getElementById(id); }
function two(n) { return (n < 10 ? "0" : "") + n; }
/* From µs since 1970: 2026-12-22, 3:26 p.m., and with `fine` 2026-12-22, 3:26:07 p.m. */
function dayOf(us) { var d = new Date(us / 1000); return d.getFullYear() + "-" + two(d.getMonth() + 1) + "-" + two(d.getDate()); }
function stamp(us, fine) { var d = new Date(us / 1000), h = d.getHours(); return dayOf(us) + ", " + (h % 12 || 12) + ":" + two(d.getMinutes()) + (fine ? ":" + two(d.getSeconds()) : "") + (h < 12 ? " a.m." : " p.m."); }
/* 0:20:54, or 344 d 16 h from a day up. `whole` leaves nothing out, for a title. */
function lasted(us, whole) {
  var s = Math.floor(us / 1e6), d = Math.floor(s / 86400), h = Math.floor(s / 3600) % 24, clock = h + ":" + two(Math.floor(s / 60) % 60) + ":" + two(s % 60);
  return !d ? clock : whole ? d + (d === 1 ? " day, " : " days, ") + clock : d + " d " + h + " h";
}
function num(n) { return Math.round(n).toLocaleString("en-US"); }

/* The trace of this tab: the id that the server gave to the first page opened in it, and once signed in the one that
   kw-kwev-telemetry gave for it, which has the user in it. Everything asked from here on carries it, so that all of it is
   found together in the kwev recordings. */
var PAGE = document.getElementById("kw-page");
var trace = (function () {
  var id = sessionStorage.getItem("kwd:trace") || PAGE && PAGE.dataset.correlation;
  if (id) sessionStorage.setItem("kwd:trace", id);
  return sessionStorage.getItem("kwd:session") || id;
})();
function traced(headers) { if (trace) headers["X-Correlation-Id"] = trace; return headers; }

/* The session: tokens of this tab. The browser only ever talks to this server, which talks to the sign-in provider. */
var session = {
  get: function (k) { return sessionStorage.getItem("kwd:" + k); },
  set: function (k, v) { sessionStorage.setItem("kwd:" + k, v); },
  clear: function () { ["token", "refresh", "until", "session"].forEach(function (k) { sessionStorage.removeItem("kwd:" + k); }); },
  keep: function (t) { session.set("token", t.access_token); if (t.refresh_token) session.set("refresh", t.refresh_token); session.set("until", String(Date.now() + (t.expires_in || 0) * 1000)); }
};
/* Whose event it is, by name. Clients that know the account send its id, and only one's own can be put into words here. */
function person(id) {
  var me = {};
  try { me = JSON.parse(decodeURIComponent(escape(atob(session.get("token").split(".")[1].replace(/-/g, "+").replace(/_/g, "/"))))); } catch (e) { /* no token, or not one of these */ }
  if (me.sub && id === me.sub && me.preferred_username) return me.preferred_username;
  return /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/.test(id) ? id.slice(0, 8) : id.split("@")[0];
}
function signIn() { session.clear(); session.set("back", location.pathname + location.hash); location.replace("/login/start"); return new Promise(function () {}); }

/* Asks for that id. Nothing waits for it: what is asked meanwhile stays in the first trace, and telemetry knows that the two
   belong together. When it doesn't work, the next page tries again. */
function identify() {
  var at = PAGE && PAGE.dataset.telemetry;
  if (!at || !session.get("token") || session.get("session") || Date.now() > Number(session.get("until"))) return;
  fetch(at + "/v1/session", { method: "POST", headers: traced({ Authorization: "Bearer " + session.get("token") }), signal: AbortSignal.timeout(5000) }).then(function (r) {
    var id = r.status === 202 && r.headers.get("X-Kw-Session");
    if (id && session.get("token")) { session.set("session", id); trace = id; }
  }).catch(function () {});
}
identify();

var renewing = null;
function renew() {
  if (!renewing) renewing = attempt();
  function attempt() {
    return fetch("/login/refresh", { method: "POST", headers: traced({ "Content-Type": "application/json" }), body: JSON.stringify({ refresh_token: session.get("refresh") || "" }) })
      .then(function (r) {
        if (r.status === 400 || r.status === 401) return signIn();
        if (!r.ok) throw new Error("Sign-in service unavailable");
        return r.json();
      }).then(function (t) {
        if (!t.access_token) throw new Error("No new token");
        session.keep(t); renewing = null; identify();
      }).catch(function () {
        return new Promise(function (ok) { setTimeout(ok, 5000); }).then(attempt);
      });
  }
  return renewing;
}

/* What /api answers, which is ZPack unless one asks for JSON. Renews the token when it is about to run out, signs in on refusal, and waits when the server is busy. */
function api(path, tries, method, renewed) {
  tries = tries || 0;
  if (!session.get("token")) return signIn();
  var ready = Date.now() > Number(session.get("until")) - 30000 && session.get("refresh") ? renew() : Promise.resolve();
  return ready.then(function () { return fetch("/api/" + path, { method: method || "GET", headers: traced({ Accept: "application/json", Authorization: "Bearer " + session.get("token") }) }); }).then(function (r) {
    if (r.ok) return r.json();
    if (r.status === 401) {
      if (!session.get("refresh")) return signIn();
      if (!renewed) return renew().then(function () { return api(path, tries, method, true); });
    }
    if (r.status === 503 && tries < 10) return new Promise(function (ok) { setTimeout(ok, 500); }).then(function () { return api(path, tries + 1, method, renewed); });
    throw new Error(r.status === 503 ? "The database can't be reached" : "The server answered " + r.status);
  });
}

document.addEventListener("click", function (e) {
  var t = e.target.closest(".kw-sidebar__toggle");
  if (t) t.setAttribute("aria-expanded", t.getAttribute("aria-expanded") !== "true");
  if (e.target.closest("[data-signout]")) { session.clear(); sessionStorage.removeItem("kwd:trace"); location.href = "/login"; }
});
