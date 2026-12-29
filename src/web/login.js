/* The sign-in card, and the page that the provider sends the browser back to. */
(function () {
  function back() {
    var to = session.get("back") || "/";
    location.replace(/^\/[^\/\\]/.test(to) && to.indexOf("/login") !== 0 ? to : "/");
  }
  var t = byId("tokens");
  if (t) {
    session.keep({ access_token: t.dataset.token, refresh_token: t.dataset.refresh, expires_in: Number(t.dataset.expires) });
    return back();
  }

  var stored = byId("stored"), form = byId("paste"), input = byId("token");
  if (session.get("token")) stored.hidden = false;
  byId("discard").addEventListener("click", function () { session.clear(); stored.hidden = true; input.focus(); });
  byId("continue").addEventListener("click", back);

  function refuse(text) { byId("refused").textContent = text; byId("refused").hidden = false; input.setAttribute("aria-invalid", "true"); input.focus(); }
  form.addEventListener("submit", function (e) {
    e.preventDefault();
    var token = input.value.trim(), claims;
    try { claims = JSON.parse(atob(token.split(".")[1].replace(/-/g, "+").replace(/_/g, "/"))); } catch (x) { return refuse("Not a token"); }
    fetch("/api/events/recent", { headers: traced({ Accept: "application/json", Authorization: "Bearer " + token }) }).then(function (r) {
      if (r.status === 401 || r.status === 403) return refuse("Token refused");
      if (!r.ok) return refuse("The server answered " + r.status);
      session.clear();
      session.keep({ access_token: token, expires_in: (claims.exp || 0) - Date.now() / 1000 });
      back();
    }).catch(function () { refuse("No answer"); });
  });
})();
