# kwatcher-daemon

Stores what kwatcher's clients report, and shows it. Clients send a heartbeat every few seconds that says what is going
on: which window is open, what plays, whether anybody is there. Heartbeats that say the same become one event with a
beginning and an end. After five minutes without one (`app.max_gap_seconds`) the same begins a new event; only that nobody
was there (`afk-status`, `Inactive`) goes on, because kwatcher-afk reports a sleep by its beginning and its end. Heartbeats
that come late find their place among the events there are.

Version 2 is one program: it also is what kwatcher-server was. It builds on kwatcher v2.

- `src/messages.zig` takes the heartbeats, one after the other. Without a database they wait at the broker.
- `src/tables.zig` has the tables and all queries. The merging is `merge`.
- `src/timers.zig` gets the connection string from kw-secret.
- `src/ui/api.zig` answers `/api/events`, `/api/events/recent` and `/api/events/sources`, to those with a token. ZPack
  (`schema/daemon.dfl`), or JSON with `Accept: application/json`.
- `src/web` is the page, as `design-systems` tier-2/eventhub has it. `tools/style.py` makes `app.css` from there.

Other programs read the database themselves: [docs/consumers.md](docs/consumers.md). Setting it up:
[docs/deploy.md](docs/deploy.md).

## Working on it

```sh
git submodule update --init --recursive
zig build check
zig build test                                     # the queries only with KW_POSTGRES_TEST=postgresql://…
zig build commit-migration -Dmigration-name=NAME   # after a change of src/tables.zig
zig build ztl-lock                                 # after a new version in schema/
```

`tests/e2e.py` runs the program with a real broker and a real Postgres. Its head says how.
