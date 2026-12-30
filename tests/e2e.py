"""The built program with a real broker and a real Postgres, and a made-up sign-in provider and secret store. Linux only.

    KW_POSTGRES_TEST=postgresql://user:password@127.0.0.1:5432/postgres \\
        uv run --no-project --with cryptography --with pika python tests/e2e.py [--exe path] [--database NAME] [--serve [PORT]]

It makes a database of its own there, for which it needs `psql` (on PATH, or its path in PSQL), and drops it at the end.
--database takes an existing one, a copy of the real one for example, and WRITES to it. --serve leaves it running to look
at; its provider lets everybody in.
"""
import argparse
import atexit
import base64
import contextlib
import hashlib
import http.client
import http.server
import json
import os
import re
import shutil
import signal
import socket
import subprocess
import tempfile
import threading
import time
import urllib.parse

import broker
import pika
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import padding, rsa

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ap = argparse.ArgumentParser()
ap.add_argument("--exe", default=os.path.join(ROOT, "zig-out", "bin", "kwatcher-daemon"))
ap.add_argument("--database")
ap.add_argument("--serve", nargs="?", type=int, const=0)
arg = ap.parse_args()
CLIENT = "kwatcher-daemon"
SECRET = "kwatcher-daemon/postgres"
SERVER = os.environ["KW_POSTGRES_TEST"]
PSQL = os.environ.get("PSQL", "psql")
failures = 0


def check(name, ok, detail: object = ""):
    global failures
    failures += not ok
    print(("ok    " if ok else "FAIL  ") + name + ("" if ok else "  " + str(detail)[:1500]), flush=True)


def psql(sql, url=None):
    r = subprocess.run([PSQL, url or DATABASE, "-XAtq", "-v", "ON_ERROR_STOP=1", "-c", sql], capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    return r.stdout.strip()


# ---------------------------------------------------------------- database, behind a door that can be shut
name = arg.database or f"kwd_e2e_{os.getpid()}"
at = urllib.parse.urlsplit(SERVER)
DATABASE = at._replace(path="/" + name).geturl()
if not arg.database:
    psql(f"CREATE DATABASE {name}", SERVER)
    atexit.register(lambda: psql(f"DROP DATABASE {name} WITH (FORCE)", SERVER))


class Door:
    """Forwards to Postgres while it is open."""

    def __init__(self):
        self.open, self.pairs = True, []
        self.listener = socket.create_server(("127.0.0.1", 0))
        self.port = self.listener.getsockname()[1]
        threading.Thread(target=self.run, daemon=True).start()

    def run(self):
        while True:
            a, _ = self.listener.accept()
            if not self.open:
                a.close()
                continue
            b = socket.create_connection((at.hostname, at.port or 5432))
            self.pairs.append((a, b))
            for x, y in ((a, b), (b, a)):
                threading.Thread(target=self.pump, args=(x, y), daemon=True).start()

    @staticmethod
    def pump(x, y):
        with contextlib.suppress(OSError):
            while data := x.recv(65536):
                y.sendall(data)
        for s in (x, y):
            with contextlib.suppress(OSError):
                s.shutdown(socket.SHUT_RDWR)

    def shut(self):
        self.open = False
        for pair in self.pairs:
            for s in pair:
                with contextlib.suppress(OSError):
                    s.shutdown(socket.SHUT_RDWR)
        self.pairs = []


door = Door()
THROUGH = at._replace(netloc=at.netloc.rpartition("@")[0] + f"@127.0.0.1:{door.port}", path="/" + name).geturl()

# ---------------------------------------------------------------- sign-in provider
PORT = arg.serve or broker.free_port()
PRIVATE, FAKE = broker.free_port(), broker.free_port()
ISSUER = f"http://127.0.0.1:{FAKE}/realms/test"
key, other_key = (rsa.generate_private_key(public_exponent=65537, key_size=2048) for _ in range(2))
codes = {}


def b64url(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def token(by=key, **claims):
    now = int(time.time())
    body = {"iss": ISSUER, "aud": [CLIENT], "azp": CLIENT, "sub": "user-1", "iat": now, "exp": now + 300, "typ": "Bearer"} | claims
    text = b64url(json.dumps({"alg": "RS256", "typ": "JWT", "kid": "k1"}).encode()) + "." + b64url(json.dumps(body).encode())
    return text + "." + b64url(by.sign(text.encode(), padding.PKCS1v15(), hashes.SHA256()))


class Fake(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def handle(self):
        with contextlib.suppress(ConnectionError):
            super().handle()

    def log_message(self, *_):
        pass

    def answer(self, status, body=b"", **headers):
        data = body if isinstance(body, bytes) else json.dumps(body).encode()
        self.send_response(status)
        for k, v in ({"Content_Type": "application/json"} | headers).items():
            self.send_header(k.replace("_", "-"), v)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        url = urllib.parse.urlsplit(self.path)
        if url.path.endswith("/openid-configuration"):
            return self.answer(200, {"issuer": ISSUER, "jwks_uri": ISSUER + "/certs", "token_endpoint": ISSUER + "/token", "authorization_endpoint": ISSUER + "/auth"})
        if url.path.endswith("/certs"):
            n = key.public_key().public_numbers()
            return self.answer(200, {"keys": [{"kid": "k1", "kty": "RSA", "alg": "RS256", "use": "sig", "n": b64url(n.n.to_bytes(256, "big")), "e": b64url(n.e.to_bytes(3, "big"))}]})
        if url.path.endswith("/auth"):
            q = dict(urllib.parse.parse_qsl(url.query))
            code = b64url(os.urandom(24))
            codes[code] = q
            return self.answer(302, Location=q["redirect_uri"] + "?" + urllib.parse.urlencode({"code": code, "state": q["state"]}))
        self.answer(404)

    def do_POST(self):
        form = dict(urllib.parse.parse_qsl(self.rfile.read(int(self.headers["Content-Length"])).decode()))
        q = codes.pop(form.get("code"), None)
        if q and q["code_challenge"] == b64url(hashlib.sha256(form["code_verifier"].encode()).digest()) or form.get("refresh_token") == "refresh-1":
            return self.answer(200, {"access_token": token(), "refresh_token": "refresh-1", "expires_in": 300})
        self.answer(400, {"error": "invalid_grant"})


threading.Thread(target=http.server.ThreadingHTTPServer(("127.0.0.1", FAKE), Fake).serve_forever, daemon=True).start()

# ---------------------------------------------------------------- the program
work = tempfile.mkdtemp(prefix="kwatcher-daemon-")
atexit.register(shutil.rmtree, work, ignore_errors=True)
rabbit = broker.Rabbit(work)
atexit.register(rabbit.stop)
rabbit.user("daemon", *broker.DAEMON)
rabbit.user("sender", *broker.SENDER)
json.dump({
    "server": {"kwev": {"base_dir": work + "/recordings"}},
    "driver": {
        "amqp": {"server": {"host": "127.0.0.1", "port": rabbit.port}, "credentials": {"username": "daemon", "password": "pw"}, "config": {"recording_dir": work + "/outage", "timeout": {"seconds": 5}}},
        "ui": {"host": "127.0.0.1", "port": PORT}, "private": {"host": "127.0.0.1", "port": PRIVATE},
        "oidc": {"base_uri": f"http://127.0.0.1:{FAKE}"},
        "postgres": {},
    },
    "protocols": {"secret": {"key_path": work + "/key"}},
    "auth": {"well_known": ISSUER + "/.well-known/openid-configuration", "audience": CLIENT},
    "app": {"auth_client_id": CLIENT},
}, open(os.path.join(work, "daemon.json"), "w"))
out = open(os.path.join(work, "out"), "wb")
process = None


def start():
    global process
    process = subprocess.Popen([os.path.abspath(arg.exe)], cwd=work, stdout=out, stderr=out, env=dict(os.environ, XDG_CONFIG_HOME=work + "/none", HOME=work))


def tail():
    return open(os.path.join(work, "out"), encoding="utf8", errors="replace").read()[-3500:]


atexit.register(lambda: process and process.kill())


def ask(path, method="GET", body=None, port=PORT, **headers):
    c = http.client.HTTPConnection("127.0.0.1", port, timeout=60)
    try:
        c.request(method, path, body, {k.replace("_", "-"): v for k, v in headers.items()})
        r = c.getresponse()
        return r.status, r.read(), r.headers
    finally:
        c.close()


def api(path):
    status, body, _ = ask("/api/events" + path, Authorization="Bearer " + token(), Accept="application/json")
    return json.loads(body) if status == 200 else status


def health():
    with contextlib.suppress(OSError):
        return ask("/health", port=PRIVATE)[0]


NOW = int(time.time() * 1e6)
sender = rabbit.connect("sender", "pw").channel()
sender.confirm_delivery()


def beat(at, properties, event="test-status", client="e2e", version="1", host="box", user="me@box", raw=None):
    body = raw if raw is not None else json.dumps({
        "schema_name": "heartbeat", "schema_version": 1, "timestamp": at, "event": event,
        "user": {"hostname": host, "username": "me", "id": user}, "client": {"name": client, "version": version}, "properties": properties,
    })
    sender.basic_publish("amq.direct", "heartbeat", body, pika.BasicProperties(content_type="application/json", delivery_mode=2), mandatory=True)


def bound():
    """The queue is there a moment before it gets anything."""
    with contextlib.suppress(pika.exceptions.UnroutableError):
        beat(NOW - 60_000_000, {"a": 1})
        return True


def waiting():
    return rabbit.connect().channel().queue_declare("heartbeat", passive=True).method.message_count


def rows(client="e2e"):
    return psql("SELECT event_type || ' ' || properties || ' ' || (extract(epoch FROM end_time - start_time))::int FROM kevent e JOIN kclient c ON c.id = e.kclient"
                f" WHERE kname = '{client}' ORDER BY end_time, event_type").split("\n")


before = psql("SELECT count(*) FROM kevent") if arg.database else "0"
start()
broker.wait_for("the queue", lambda: broker.passive(rabbit, "heartbeat"))
broker.wait_for("its binding", bound)
check("without a secret store it runs, and says that it isn't well", broker.wait_for("health", health) == 503 and process.poll() is None, tail())
beat(NOW - 55_000_000, {"a": 1})
beat(NOW - 50_000_000, {"a": 2})
time.sleep(2)
check("until there is a database, the heartbeats wait at the broker", waiting() >= 2, waiting())

store = broker.SecretStore(rabbit, {SECRET: "postgresql://nobody:wrong@127.0.0.1:1/x"})
broker.wait_for("the first request", lambda: store.asked)
time.sleep(6)
check("a string that doesn't work is asked for again", len(store.asked) >= 2 and health() == 503 and process.poll() is None, (store.asked, tail()))
check("the password isn't in the log", "wrong" not in tail(), tail())
store.secrets[SECRET] = THROUGH
broker.wait_for("the connection", lambda: health() == 200, 40)
broker.wait_for("the first heartbeats", lambda: len(rows()) == 2)
check("the ones that waited are stored in order, and merged", rows() == ['test-status {"a": 1} 5', 'test-status {"a": 2} 0'], rows())
check("the migration is noted", psql("SELECT version FROM _db_migrations").endswith("0001.init"), psql("SELECT version FROM _db_migrations"))
if arg.database:
    check("nothing that was there is gone", int(psql("SELECT count(*) FROM kevent")) == int(before) + 2)

# ---------------------------------------------------------------- what can't be stored
beat(0, None, raw="not json")
beat(0, None, raw=json.dumps({"schema_name": "heartbeat", "schema_version": 1}))
beat(NOW - 45_000_000, {"title": "\0"})
beat(NOW - 40_000_000, {"title": "it's \"x\" \N{SNOWMAN} <script>alert(1)</script>"})
broker.wait_for("the one after them", lambda: len(rows()) == 3)
check("bad ones don't hold up the next, which keeps its text", json.loads(rows()[2][len("test-status "):-2]) == {"title": "it's \"x\" \N{SNOWMAN} <script>alert(1)</script>"}, rows())
check("and it still runs", process.poll() is None and waiting() == 0, tail())

# ---------------------------------------------------------------- an outage
door.shut()
broker.wait_for("the outage", lambda: health() == 503)
for i in range(5):
    beat(NOW - (30 - 5 * i) * 1_000_000, {"b": 1})
time.sleep(1.5)
got = [api(""), api("/recent"), api("/sources")]
check("the pages answer 503 meanwhile", got == [503] * 3, (got, [line for line in tail().split("\n") if "health" not in line]))
stopping = time.monotonic()
process.send_signal(signal.SIGTERM)
process.wait(30)
check("it ends at once, though a heartbeat waits", time.monotonic() - stopping < 10, tail())
broker.wait_for("the heartbeats to be handed back", lambda: waiting() == 5)
check("and hands it back", waiting() == 5, waiting())
door.open = True
start()
broker.wait_for("the restart", lambda: health() == 200, 40)
broker.wait_for("the rest", lambda: len(rows()) == 4)
broker.wait_for("the last", lambda: rows()[3] == 'test-status {"b": 1} 20')
check("nothing is lost over a restart and an outage", rows()[3] == 'test-status {"b": 1} 20', rows())
door.shut()
door.open = True
broker.wait_for("health after cut connections", lambda: health() == 200)
beat(NOW - 5_000_000, {"b": 1})
broker.wait_for("the one after the cut", lambda: rows()[3] == 'test-status {"b": 1} 25')
check("cut connections are replaced", True)

# ---------------------------------------------------------------- who gets in, and what they get
for kind, headers in {
    "no token": {}, "garbage": {"Authorization": "Bearer x.y.z"}, "expired": {"Authorization": "Bearer " + token(exp=int(time.time()) - 600)},
    "wrong audience": {"Authorization": "Bearer " + token(aud=["kw-ggx"])}, "wrong issuer": {"Authorization": "Bearer " + token(iss="http://evil")},
    "wrong key": {"Authorization": "Bearer " + token(other_key)},
}.items():
    got = {p: ask("/api/events" + p, **headers)[0] for p in ("", "/recent", "/sources")}
    check("refused: " + kind, set(got.values()) == {401}, got)
for path in ("/", "/login"):
    status, body, h = ask(path)
    check(f"the page {path}", status == 200 and b"<title>" in body and "frame-ancestors 'none'" in h.get("Content-Security-Policy", ""), (status, dict(h)))
for path in set(re.findall(rb'(?:src|href)="(/[^"]+)"', ask("/")[1])):
    check("the page's " + path.decode(), ask(path.decode())[0] in (200, 302))

first = api("?limit=2&client=e2e")
second = api("?limit=2&client=e2e&after=" + urllib.parse.quote(first["next"]))
check("the list, in parts", [len(first["events"]), len(second["events"]), second["next"]][:2] == [2, 2] and first["events"][0]["end"] == NOW - 5_000_000 and not {e["id"] for e in first["events"]} & {e["id"] for e in second["events"]}, (first, second))
check("a query that makes no sense", api("?sort=x") == 400 and api("?limit=0") == 400 and api("?after=1") == 400)
beat(int(time.time() * 1e6), {"on": True}, client="e2e-now")
broker.wait_for("the recent one", lambda: rows("e2e-now") != [""])
check("recent", {e["client"] for e in api("/recent")["events"]} == {"e2e", "e2e-now"}, api("/recent"))
check("sources", {"event": "test-status", "client": "e2e", "host": "box"} in api("/sources")["sources"], api("/sources"))
# A sleep of two hours as kwatcher-afk reports it: first that somebody is back, then what was in between.
for ago, status in ((7300, "Active"), (7200, "Active"), (60, "Active"), (7195, "Inactive"), (65, "Inactive"), (55, "Active")):
    beat(NOW - ago * 1_000_000, {"schema_name": "afk", "schema_version": 1, "status": status}, event="afk-status", client="e2e-afk")
broker.wait_for("the last of them", lambda: rows("e2e-afk")[-1].endswith(" 5"))
check("nobody was there while it slept", [(r.split('"status": "')[1].split('"')[0], r.split()[-1]) for r in rows("e2e-afk")] == [("Active", "100"), ("Inactive", "7130"), ("Active", "5")], rows("e2e-afk"))
beat(NOW - 3600_000_000, {"b": 1}, client="e2e-gap")
beat(NOW - 3200_000_000, {"b": 1}, client="e2e-gap")
broker.wait_for("both", lambda: len(rows("e2e-gap")) == 2)
for path, schema in (("", b"daemon.events"), ("/recent", b"daemon.recent"), ("/sources", b"daemon.sources")):
    for accept in ({}, {"Accept": "*/*"}):
        status, body, h = ask("/api/events" + path, Authorization="Bearer " + token(), **accept)
        check(f"ZPack unless one asks for JSON: {path or '/'} {accept}", status == 200 and body.startswith(b"ZPCK\x01") and schema in body[:30] and "zpack" in h["Content-Type"], (status, body[:60], dict(h)))
check("registered with the registry in the new way", store.announced and store.announced[0].startswith(b"ZPCK"), store.announced[:1])

if arg.serve is not None:
    print(f"http://127.0.0.1:{PORT}  {token(exp=int(time.time()) + 86400)}", flush=True)
    process.wait()
process.send_signal(signal.SIGTERM)
check("it ends well", process.wait(30) == 0, tail())
log = open(os.path.join(work, "out"), encoding="utf8", errors="replace").read()
bad = [line for line in log.split("\n") if re.search("leak|panic", line)]
check("no leaks and no panics", not bad, "\n".join(bad))
password = urllib.parse.urlsplit(THROUGH).password
check("the connection string isn't in the log", THROUGH not in log and f":{password}@" not in log)
recorded = b"".join(open(os.path.join(d, f), "rb").read() for d, _, fs in os.walk(work + "/recordings") for f in fs)
check("nor in the recordings", THROUGH.encode() not in recorded and len(recorded) > 0, len(recorded))
print("FAILED" if failures else "all good", failures or "")
raise SystemExit(failures > 0)
