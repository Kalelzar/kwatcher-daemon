# Setting it up

It runs where the broker and the database are, on pi-pursuit, in place of the old kwatcher-daemon and kwatcher-server.

## 1. The database

The old login can stay. The program needs to own the tables, as it migrates them; its first migration takes them as they
are. A login of its own:

```sql
CREATE ROLE "kwatcher-daemon" LOGIN PASSWORD '…';
GRANT CONNECT, CREATE ON DATABASE kwatcher TO "kwatcher-daemon";
GRANT USAGE, CREATE ON SCHEMA public TO "kwatcher-daemon";
ALTER TABLE kevent OWNER TO "kwatcher-daemon";
ALTER TABLE kclient OWNER TO "kwatcher-daemon";
```

The old programs can't write after that unless their login is a member of the role (`GRANT "kwatcher-daemon" TO old`),
which is also the way back.

## 2. kw-secret

The secret `kwatcher-daemon/postgres` is `postgresql://kwatcher-daemon:PASSWORD@127.0.0.1:5432/kwatcher`, with the password
percent-encoded. The program registers its key at the first start; allow that key to have the secret. Until it does, the
program asks every 5 seconds and `/health` is 503.

## 3. The broker

It reads the queue `heartbeat`, which is there already.

```sh
sudo rabbitmqctl add_user kwatcher-daemon
sudo rabbitmqctl set_permissions kwatcher-daemon \
  '^(kw\.grave|heartbeat|amq\.gen.*)$' '^(kw\.grave|heartbeat|amq\.gen.*|amq\.direct|amq\.topic)$' '^(kw\.grave|heartbeat|amq\.gen.*|amq\.direct|amq\.topic)$'
sudo rabbitmqctl set_topic_permissions kwatcher-daemon amq.topic '^(client\..*|secret\.registration|secret\.request)$' '^(client|secret)\..*$'
```

## 4. Keycloak, realm `local`

A client `kwatcher-daemon` for people: only Standard flow, no client authentication, PKCE `S256`, the redirect URI
`https://HOST/login/callback`, and an audience mapper with `kwatcher-daemon` for the access token. With `app.telemetry`
another one for `kw-kwev-telemetry`.

## 5. The change-over

1. Stop kwatcher-daemon and kwatcher-server. Heartbeats wait in the queue, which is durable. Never run both daemons: two
   that merge could begin an event twice.
2. `pg_dump -Fc kwatcher > kwatcher-before-v2.dump`
3. Start this one. The log says `Applying migration '0001.init'` and `Connected as 'daemon'`, `/health` is 200, and the
   queue empties.

Back: stop it, start the old ones. It adds the table `_db_migrations` and changes nothing else.

The indexes of `kevent` have grown to several times their size. `REINDEX TABLE CONCURRENTLY kevent` makes them small again
while everything runs.
