/* The page: what is going on, and the list of events. Built as `design-systems` tier-2/eventhub has it. What clients
   report is untrusted (a window's title is chosen by any web page), so all of it goes through esc(). */
(function () {
  var SIZE = 50;
  var ICON = {
    window: "M5.25 4.5h13.5A2.25 2.25 0 0 1 21 6.75v10.5a2.25 2.25 0 0 1-2.25 2.25H5.25A2.25 2.25 0 0 1 3 17.25V6.75A2.25 2.25 0 0 1 5.25 4.5ZM3 9h18M6 6.75h.01M8.5 6.75h.01",
    code: "M17.25 6.75 22.5 12l-5.25 5.25m-10.5 0L1.5 12l5.25-5.25m7.5-3-4.5 16.5",
    music: "M9 18V5.25L20.25 3v12.75M9 18a3 2.25 0 1 1-6 0 3 2.25 0 0 1 6 0Zm11.25-2.25a3 2.25 0 1 1-6 0 3 2.25 0 0 1 6 0ZM9 9l11.25-2.25",
    book: "M12 6.75C10 5.25 7 4.5 3 4.5v13.5c4 0 7 .75 9 2.25 2-1.5 5-2.25 9-2.25V4.5c-4 0-7 .75-9 2.25Zm0 0v13.5",
    user: "M15.75 6a3.75 3.75 0 1 1-7.5 0 3.75 3.75 0 0 1 7.5 0ZM4.5 20.1a7.5 7.5 0 0 1 15 0A17.9 17.9 0 0 1 12 21.75c-2.7 0-5.2-.6-7.5-1.65Z",
    game: "M7.5 6.75h9a5.25 5.25 0 0 1 5.2 4.5l.75 4.9a2.6 2.6 0 0 1-4.6 2L15.75 15.75h-7.5l-2.1 2.4a2.6 2.6 0 0 1-4.6-2l.75-4.9a5.25 5.25 0 0 1 5.2-4.5ZM8.25 9.75v3m-1.5-1.5h3m5.25 0h.01m2.24-1.5h.01",
    play: "M6.75 5.25v13.5L18.75 12 6.75 5.25Z", pause: "M8.25 5.25v13.5m7.5-13.5v13.5", check: "m4.5 12.75 6 6 9-13.5", dots: "M6 12h.01M12 12h.01M18 12h.01"
  };
  function icon(name) { return '<svg aria-hidden="true" xmlns="http://www.w3.org/2000/svg" fill="none" viewBox="0 0 24 24" stroke-width="1.5" stroke="currentColor"><path stroke-linecap="round" stroke-linejoin="round" d="' + ICON[name] + '"/></svg>'; }

  // ---------------------------------------------------------------- what an event says
  function text(v) { return v === null || v === undefined ? "" : typeof v === "object" ? JSON.stringify(v) : String(v); }
  function join(parts) { return parts.filter(Boolean).join(", "); }
  /* firefox.exe is firefox, emacs-30.2 is emacs */
  function program(exe) { return text(exe).replace(/^.*[\\/]/, "").replace(/\.exe$/i, "").replace(/-[\d.]+$/, ""); }
  function named(units) { return Array.isArray(units) ? join(units.map(function (u) { return text(u && u.name); })) : ""; }
  function shorten(path) { var p = path.split("/"); return p.length > 3 ? "…/" + p.slice(-2).join("/") : path; }
  var KIND = {
    "afk-status": function (p) { var on = p.status === "Active"; return { name: "AFK", icon: "user", what: on ? "Active" : "Inactive", on: on, bare: true }; },
    "window-status": function (p) {
      /* The oldest ones have the window's facts beside each other. */
      var w = p.wininfo || (p.exe || p.name ? p : null), out = { name: "Window", icon: "window" };
      if (!w) return out;
      var app = program(w.exe) || text(w["class"]);
      out.what = text(w.name) || app; out.from = out.what === app ? "" : app; out.on = true;
      if (app) out.picture = "https://cdn.jsdelivr.net/gh/selfhst/icons/webp/" + encodeURIComponent(app.toLowerCase().replace(/ /g, "-")) + ".webp";
      return out;
    },
    "ide-status": function (p) {
      var file = text(p.file), language = text(p.language).replace(/-mode$/, ""), project = text(p.project);
      var tab = text(p.tab_name); if (language && tab.slice(-language.length - 3) === " - " + language) tab = tab.slice(0, -language.length - 3);
      var what = file ? file.split("/").pop() : /^[~\/]/.test(tab) ? shorten(tab) : tab;
      if (project === "~" || project === "-") project = "";
      return { name: "IDE", icon: language === "exwm" ? "window" : "code", what: what, from: project, tag: language, title: join([file || tab, project, language, text(p.ide)]), on: !!what };
    },
    "spotify-status": function (p) {
      var out = { name: "Spotify", icon: "music", what: text(p.title), from: text(p.artist), more: text(p.album), on: !!p.playing, words: ["Playing", "Paused"] };
      if (/^https:\/\/i\.scdn\.co\//.test(text(p.cover_uri))) { out.picture = p.cover_uri; out.cover = true; }
      out.title = join([out.what, out.from, out.more]);
      return out;
    },
    /* kw-ggx's schema/ggx.dfl: one of closed, home, story, upgrade, battle, maze and recruit, with what belongs to it. */
    "ggx-status": function (p) {
      var a = p.activity && typeof p.activity === "object" ? p.activity : {}, kind = Object.keys(a)[0], x = a[kind] || {}, out = { name: "Girls Garden", icon: "game", on: true };
      if (!kind || kind === "closed") return out;
      if (kind === "home") out.what = "In the menus";
      else if (kind === "story") { out.what = text(x.title) || "A story"; out.from = text(x.chapter); }
      else if (kind === "upgrade") { out.what = text(x.unit && x.unit.name) || "A unit"; out.from = "Upgrade"; }
      else if (kind === "maze") { out.what = "Maze Dive"; out.tag = out.more = "Area " + text(x.area); }
      else if (kind === "recruit") { out.what = named(x.units) || "Recruitment"; out.from = text(x.banner); if (x.units && x.units.length > 1) out.tag = x.units.length + "×"; }
      else if (kind === "battle") {
        var teams = Array.isArray(x.teams) ? x.teams.map(function (t) { return named(t && t.units); }).filter(Boolean) : [];
        out.what = text(x.stage) || text(x.mode) || "A battle"; out.from = join([out.what === x.mode ? "" : text(x.mode), text(x.place)]);
        out.tag = x.won === true ? "Won" : x.won === false ? "Lost" : ""; out.more = join([out.tag, teams[0]]);
        out.title = join([out.what, out.from, out.tag].concat(teams.map(function (t, i) { return teams.length > 1 ? "team " + (i + 1) + ": " + t : t; })));
      } else out.what = kind;
      if (!out.title) out.title = join([out.what, out.from, out.tag]);
      return out;
    },
    "kavita-status": function (p) {
      var series = text(p.seriesName), chapter = text(p.chapterTitle), writer = Array.isArray(p.writers) ? p.writers.join(", ") : text(p.writers);
      var out = { name: "Kavita", icon: "book", what: chapter || series, on: text(p.status).toLowerCase() === "active", words: ["Reading", "Stopped"] };
      if (!out.what) return out;
      out.from = series && out.what.indexOf(series) !== 0 ? series : writer;
      if (p.pagesRead) { out.tag = "p. " + text(p.pagesRead); out.more = "Page " + text(p.pagesRead); }
      out.title = join([out.what, out.from === series ? series : "", writer, p.pagesRead ? "page " + text(p.pagesRead) : ""]);
      return out;
    }
  };
  function describe(e) {
    var p; try { p = JSON.parse(e.properties); } catch (x) { p = {}; }
    if (p === null || typeof p !== "object") p = { value: p };
    var d = Object.prototype.hasOwnProperty.call(KIND, e.event) ? KIND[e.event](p) : { name: e.event, on: true, facts: Object.keys(p).filter(function (k) { return k !== "schema_name" && k !== "schema_version" && text(p[k]) !== ""; }).map(function (k) { return [k, text(p[k])]; }) };
    if (d.facts && !d.facts.length) { d.facts = null; d.on = false; }
    if (!d.facts && !d.what) { d.what = "Inactive"; d.bare = true; d.on = false; d.picture = null; }
    d.words = d.bare || !d.words ? ["Active", "Inactive"] : d.words;
    if (!d.title) d.title = d.facts ? d.facts.map(function (f) { return f[0] + ": " + f[1]; }).join(", ") : join([d.what, d.from]);
    return d;
  }
  /* When there is no such picture, the listener below puts the icon in its place. */
  function picture(d, cover) { return d.picture ? '<img' + (d.cover ? ' class="' + cover + '"' : "") + ' src="' + esc(d.picture) + '" alt="" data-icon="' + d.icon + '">' : icon(d.icon); }
  var none = {};
  document.addEventListener("error", function (e) {
    var t = e.target;
    if (t.tagName !== "IMG" || !t.dataset.icon) return;
    none[t.getAttribute("src")] = true;
    t.outerHTML = icon(t.dataset.icon);
  }, true);
  function known(d) { if (d.picture && none[d.picture]) { d.picture = null; d.cover = false; } return d; }

  function data(d) {
    if (d.facts) return '<div class="kwe-data kwe-data--facts" title="' + esc(d.title) + '">' + d.facts.map(function (f) { return '<span class="kwe-data__fact"><b>' + esc(f[0]) + "</b><span>" + esc(f[1]) + "</span></span>"; }).join("") + "</div>";
    if (d.bare) return '<span class="kw-status' + (d.on ? " kw-status--positive" : "") + '">' + esc(d.what) + "</span>";
    var state = d.words[0] === "Active" ? "" : '<span class="kwe-data__state' + (d.on ? " kwe-data__state--on" : "") + '" role="img" aria-label="' + d.words[d.on ? 0 : 1] + '" title="' + d.words[d.on ? 0 : 1] + '">' + icon(d.on ? "play" : "pause") + "</span>";
    return '<div class="kwe-data' + (d.on ? "" : " kwe-data--off") + '" title="' + esc(d.title) + '"><span class="kwe-data__icon">' + picture(d, "kwe-data__cover") + '</span><span class="kwe-data__what">' + esc(d.what) + "</span>" +
      (d.from ? '<span class="kwe-data__from">' + esc(d.from) + "</span>" : "") + (d.tag ? '<span class="kwe-data__tag">' + esc(d.tag) + "</span>" : "") + state + "</div>";
  }

  // ---------------------------------------------------------------- recent
  var recent = byId("recent"), shown = "";
  function tile(e) {
    var d = e.said, word = d.words[d.on ? 0 : 1], sign = d.on ? (d.words[0] === "Active" ? "check" : "play") : (d.bare || d.words[0] === "Active" ? "dots" : "pause");
    var body = d.facts ? '<dl class="kwe-tile__facts">' + d.facts.slice(0, 3).map(function (f) { return "<dt>" + esc(f[0]) + '</dt><dd title="' + esc(f[1]) + '">' + esc(f[1]) + "</dd>"; }).join("") + "</dl>" :
      '<div class="kwe-tile__picture">' + picture(d, "kwe-tile__cover") + '</div><div class="kwe-tile__text"><p class="kwe-tile__what" title="' + esc(d.what) + '">' + esc(d.what) + "</p>" +
      [d.from, d.more || (e.event === "ide-status" ? d.tag : "")].filter(Boolean).map(function (x) { return '<p class="kwe-tile__from">' + esc(x) + "</p>"; }).join("") + "</div>";
    return '<li class="kwe-tile' + (d.on ? " kwe-tile--on" : "") + (d.bare ? " kwe-tile--bare" : "") + '"><p class="kwe-tile__head"><span class="kwe-tile__state" role="img" aria-label="' + word + '" title="' + word + '">' + icon(sign) + '</span><span class="kwe-tile__type">' + esc(d.name) +
      '</span><span class="kwe-tile__took">' + lasted(e.end - e.start) + '</span></p><div class="kwe-tile__body">' + body + '</div><p class="kwe-tile__foot"><span>' + esc(e.host) + "</span><span>" + esc(e.client + " " + e.version) + "</span></p></li>";
  }
  function showRecent(r) {
    r.events.forEach(function (e) { e.said = known(describe(e)); });
    r.events.sort(function (a, b) { return b.said.on - a.said.on || (a.event < b.event ? -1 : a.event > b.event ? 1 : a.host + a.client + a.version + a.user < b.host + b.client + b.version + b.user ? -1 : 1); });
    var html = r.events.length ? '<ul class="kwe-activity">' + r.events.map(tile).join("") + "</ul>" : '<p class="kw-card__empty">No recent events</p>';
    recent.parentNode.classList.toggle("kw-card--fill", r.events.length > 0);
    /* Not touched while nothing changed, so that pictures and tooltips stay. */
    if (html !== shown) recent.innerHTML = shown = html;
  }
  var asking = false, timer = null;
  function follow() {
    clearTimeout(timer);
    timer = setTimeout(follow, 5000);
    if (asking || document.hidden) return;
    asking = true;
    /* The last cards stay when it fails. */
    api("events/recent").then(showRecent).catch(function (e) { if (!shown) recent.innerHTML = '<p class="kw-card__empty">' + esc(e.message) + "</p>"; }).then(function () { asking = false; });
  }
  document.addEventListener("visibilitychange", function () { if (!document.hidden) follow(); });

  // ---------------------------------------------------------------- all events
  var rows = byId("rows"), form = byId("filters"), clear = byId("clear"), heads = byId("heads");
  var fields = ["event", "client", "host"].map(function (n) { return form.querySelector("[name=" + n + "]"); });
  var sort = "end", order = "desc", next = "", run = 0, busy = false, sources = [];

  function row(e) {
    var d = known(describe(e)), user = person(e.user), from = dayOf(e.start), to = dayOf(e.end), took = e.end - e.start;
    function day(us) { var s = stamp(us); return '<span class="kwe-time__year">' + s.slice(0, 5) + "</span>" + s.slice(5); }
    return '<tr role="row" class="kwe-row"><th role="rowheader" scope="row" class="kwe-table__who" title="' + esc(user + "@" + e.host) + '"><span class="kwe-user">' + esc(user) + "@</span>" + esc(e.host) + "</th>" +
      '<td role="cell" class="kw-table__time kwe-table__from kw-table__muted" title="' + stamp(e.start, true) + '">' + day(e.start) + "</td>" +
      '<td role="cell" class="kw-table__time kwe-table__to kw-table__muted" title="' + stamp(e.end, true) + '">' + (from === to ? stamp(e.end).slice(12) : day(e.end)) + "</td>" +
      '<td role="cell" class="kw-table__num kw-table__time kwe-table__took' + (took < 1e6 ? " kwe-none" : "") + '" title="' + lasted(took, true) + '">' + lasted(took) + "</td>" +
      '<td role="cell" class="kw-table__mono kwe-table__event">' + esc(e.event) + '</td><td role="cell" class="kw-table__fill kwe-table__data">' + data(d) + "</td></tr>";
  }
  function last(html) { var m = rows.querySelector(".kwe-more"); if (m) m.remove(); if (html) rows.insertAdjacentHTML("beforeend", '<tr role="row" class="kwe-more"><td role="cell" colspan="6">' + html + "</td></tr>"); }
  function filtered() { return fields.some(function (f) { return f.value; }); }
  function load(first) {
    if (busy && !first) return;
    var mine = first ? ++run : run, q = new URLSearchParams({ sort: sort, order: order, limit: SIZE });
    fields.forEach(function (f) { if (f.value) q.set(f.name, f.value); });
    if (!first) q.set("after", next);
    busy = true;
    last('<span class="kwe-more__busy">Loading ' + (first ? "events" : order === "desc" && sort === "end" ? "older events" : "more events") + "</span>");
    api("events?" + q).then(function (r) {
      if (mine !== run) return;
      if (first) rows.innerHTML = "";
      last("");
      rows.insertAdjacentHTML("beforeend", r.events.map(row).join(""));
      next = r.next; busy = false;
      if (next) { last('<span class="kwe-more__busy">Loading ' + (order === "desc" && sort === "end" ? "older" : "more") + " events</span>"); return watch(); }
      if (rows.querySelector(".kwe-row")) return last(order === "desc" && sort === "end" ? "No older events" : "No more events");
      rows.innerHTML = '<tr role="row"><td role="cell" class="kw-table__empty" colspan="6">' + (filtered() ? "No matching events" : "No events yet") + "</td></tr>";
    }).catch(function (e) {
      if (mine !== run) return;
      busy = false;
      last(esc(e.message) + ' <button class="kw-text-button kw-text-button--outline" type="button" data-again>Retry</button>');
      rows.querySelector("[data-again]").addEventListener("click", function () { load(first); });
    });
  }
  /* The next part is asked for when the end of the list comes near. */
  var seen = new IntersectionObserver(function (x) { if (x.some(function (i) { return i.isIntersecting; }) && next && !busy) load(false); }, { rootMargin: "600px" });
  function watch() { seen.disconnect(); var m = rows.querySelector(".kwe-more"); if (m) seen.observe(m); }

  /* Each filter offers what exists with the others as they are. */
  function offer() {
    fields.forEach(function (f) {
      var was = f.value, values = sources.filter(function (s) { return fields.every(function (o) { return o === f || !o.value || s[o.name] === o.value; }); }).map(function (s) { return s[f.name]; });
      if (was) values.push(was);
      values = values.filter(function (v, i) { return v && values.indexOf(v) === i; }).sort();
      while (f.options.length > 1) f.remove(1);
      values.forEach(function (v) { f.add(new Option(v, v)); });
      f.value = was;
    });
    clear.disabled = !filtered();
  }
  function refresh() { api("events/sources").then(function (r) { sources = r.sources; offer(); }).catch(function () {}); load(true); }
  form.addEventListener("change", function () {
    var q = new URLSearchParams(); fields.forEach(function (f) { if (f.value) q.set(f.name, f.value); });
    history.replaceState(null, "", q.toString() ? "#" + q : location.pathname);
    offer(); load(true);
  });
  clear.addEventListener("click", function () { fields.forEach(function (f) { f.value = ""; }); form.dispatchEvent(new Event("change")); });
  byId("refresh").addEventListener("click", function () { refresh(); follow(); });
  heads.addEventListener("click", function (e) {
    var b = e.target.closest("[data-sort]");
    if (!b) return;
    order = sort === b.dataset.sort && order === "desc" ? "asc" : "desc"; sort = b.dataset.sort;
    heads.querySelectorAll("[aria-sort]").forEach(function (h) { h.setAttribute("aria-sort", h.contains(b) ? (order === "desc" ? "descending" : "ascending") : "none"); });
    load(true);
  });

  var given = new URLSearchParams(location.hash.slice(1));
  fields.forEach(function (f) { var v = given.get(f.name); if (v) { f.add(new Option(v, v)); f.value = v; } });
  follow(); refresh();
})();
