# Reading the events from another program

Read the tables, not the API: `kclient` is a program on a machine, `kevent` what it reported from `start_time` to
`end_time`. `properties` depends on `event_type`. This program owns both tables, and only it writes to them.

Give each reader a login of its own that can do no more than that:

```sql
CREATE ROLE "NAME" LOGIN PASSWORD '…';
GRANT CONNECT ON DATABASE kwatcher TO "NAME";
GRANT USAGE ON SCHEMA public TO "NAME";
GRANT SELECT ON kevent, kclient TO "NAME";
```

An app on kwatcher v2 uses `kw-postgres` and declares the columns that it reads, and no others:

```zig
const Event = orm.External(.kevent, struct {
    id: orm.Uuid,
    event_type: []const u8,
    end_time: orm.Timestamp,
});
```

It never migrates such a table, but checks at the connect that the columns are there and have these types. A new column
here breaks nobody. One that goes, or changes its type, breaks whoever declares it: look for `.kevent` and `.kclient` in
the other repos before.

The last event of a client still changes: its `end_time` moves with every heartbeat. An event is finished when there is a
later one with the same `event_type`, `user_id` and `kclient`.
