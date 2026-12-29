# Setting it up

It runs where the broker and the database are, on pi-pursuit, in place of the old kwatcher-daemon and kwatcher-server.

## 1. The database

Nothing to do on pi-pursuit. The login of version 1, `kwatcher-daemon`, owns both tables and may create others, and the
first migration takes the tables as they are. Elsewhere:

```sql
CREATE ROLE "kwatcher-daemon" LOGIN PASSWORD '…';
CREATE DATABASE kwatcher OWNER "kwatcher-daemon";
```

## 2. kw-secret

The secret `kwatcher-daemon/postgres` is `postgresql://kwatcher-daemon:PASSWORD@127.0.0.1:5432/kwatcher`, with the password
percent-encoded. Version 1 has that password in `~/.config/kwatcher/daemon.json`. The program registers its key at the first start; allow that key to have the secret. Until it does, the
program asks every 5 seconds and `/health` is 503.

## 3. The broker

It reads the queue `heartbeat`, which is there already and keeps what comes in during the change-over.

```sh
sudo rabbitmqctl add_user kwatcher-daemon
sudo rabbitmqctl set_permissions kwatcher-daemon \
  '^(kw\.grave|heartbeat|amq\.gen.*)$' '^(kw\.grave|heartbeat|amq\.gen.*|amq\.direct|amq\.topic)$' '^(kw\.grave|heartbeat|amq\.gen.*|amq\.direct|amq\.topic)$'
sudo rabbitmqctl set_topic_permissions kwatcher-daemon amq.topic '^(client\..*|secret\.registration|secret\.request)$' '^(client|secret)\..*$'
```

## 4. Keycloak, realm `local`

A client `kwatcher-daemon` for people: only Standard flow, no client authentication, PKCE `S256`, the redirect URI
`https://events.kalelzar.xyz/login/callback`, and an audience mapper with `kwatcher-daemon` for the access token. With `app.telemetry`
another one for `kw-kwev-telemetry`.

In infra: `./secrets/encrypt pi-pursuit <file> kwatcher-daemon-amqp.age`, with the broker's login and nothing else.

```json
{"driver":{"amqp":{"credentials":{"username":"kwatcher-daemon","password":"…"}}}}
```

An A record `events.kalelzar.xyz`, like that of the other private hosts.

## 5. The change-over

The units of version 1 are plain files with the same name as the new one, so they have to go before the switch. Never run
both daemons: two that merge could begin an event twice.

```sh
sudo systemctl disable --now kwatcher-daemon kwatcher-server
sudo mkdir -p /root/kwatcher-v1 && sudo mv /etc/systemd/system/kwatcher-{daemon,server}.service /root/kwatcher-v1/
sudo systemctl daemon-reload
sudo -u postgres pg_dump -Fc kwatcher | sudo tee /root/kwatcher-v1/before-v2.dump > /dev/null
```

Then switch pi-pursuit. The log says `Applying migration '0001.init'` and `Connected as 'daemon'`, `/health` on
127.0.0.1:2022 is 200, and the queue `heartbeat` empties.

Back: stop it, put the two files back, `daemon-reload`, start them. Version 2 adds the table `_db_migrations` and changes
nothing else about the database. kwatcher-kavita and kwatcher-pushway are senders and stay as they are.

The indexes of `kevent` have grown to several times their size. `REINDEX TABLE CONCURRENTLY kevent` makes them small again
while everything runs.
