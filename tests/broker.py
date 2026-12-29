"""A RabbitMQ of the tests' own, and a stand-in for kw-secret at it. Linux only; needs rabbitmq-server (on PATH, or its
path in RABBITMQ_SERVER) and pika."""
import base64
import contextlib
import hashlib
import json
import os
import re
import shutil
import socket
import struct
import subprocess
import threading
import time

import pika
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305

# As docs/deploy.md has them.
OWN = r"kw\.grave|heartbeat|amq\.gen.*"
DAEMON = (f"^({OWN})$", f"^({OWN}|amq\\.direct|amq\\.topic)$", f"^({OWN}|amq\\.direct|amq\\.topic)$"), \
    (r"^(client\..*|secret\.registration|secret\.request)$", r"^(client|secret)\..*$")
SENDER = ("^$", "^amq\\.direct$", "^$"), ("^$", "^$")


def free_port():
    with socket.create_server(("127.0.0.1", 0)) as s:
        return s.getsockname()[1]


def wait_for(what, check, seconds=30):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        with contextlib.suppress(OSError, pika.exceptions.AMQPError):
            if result := check():
                return result
        time.sleep(0.05)
    raise AssertionError(f"timed out waiting for {what}")


class Rabbit:
    def __init__(self, root):
        self.port, self.root = free_port(), os.path.join(root, "rabbit")
        os.makedirs(self.root)
        plugins = os.path.join(self.root, "plugins")
        with open(plugins, "w") as f:
            f.write("[].")
        self.env = dict(
            os.environ, HOME=self.root, RABBITMQ_NODENAME=f"kwd{self.port}@localhost", RABBITMQ_NODE_PORT=str(self.port),
            RABBITMQ_NODE_IP_ADDRESS="127.0.0.1", RABBITMQ_DIST_PORT=str(free_port()), RABBITMQ_MNESIA_BASE=self.root,
            RABBITMQ_LOG_BASE=self.root, RABBITMQ_ENABLED_PLUGINS_FILE=plugins, RABBITMQ_CONFIG_FILE=os.path.join(self.root, "none"),
            RABBITMQ_PID_FILE=os.path.join(self.root, "pid"),
        )
        self.start()

    def start(self):
        # Arch's wrapper on PATH only starts it as root or rabbitmq.
        exe = os.environ.get("RABBITMQ_SERVER") or next(p for p in ("/usr/lib/rabbitmq/bin/rabbitmq-server", shutil.which("rabbitmq-server")) if p and os.path.exists(p))
        self.ctl = [os.path.join(os.path.dirname(os.path.realpath(exe)), "rabbitmqctl"), "-n", self.env["RABBITMQ_NODENAME"]]
        self.log = open(os.path.join(self.root, "out"), "ab")
        self.process = subprocess.Popen([exe], env=self.env, stdout=self.log, stderr=self.log, start_new_session=True)
        wait_for("RabbitMQ", self.connect, 60).close()

    def connect(self, user="guest", password="guest"):
        return pika.BlockingConnection(pika.ConnectionParameters("127.0.0.1", self.port, heartbeat=0, credentials=pika.PlainCredentials(user, password)))

    def user(self, name, permissions, topic):
        """permissions: configure, write, read; topic: write, read on amq.topic."""
        for args in (["add_user", name, "pw"], ["set_permissions", name, *permissions], ["set_topic_permissions", name, "amq.topic", *topic]):
            subprocess.run(self.ctl + args, env=self.env, check=True, stdout=subprocess.DEVNULL)

    def may_publish(self, user, key):
        ch = self.connect(user, "pw").channel()
        ch.confirm_delivery()
        try:
            ch.basic_publish("amq.topic", key, b"x")
        except pika.exceptions.ChannelClosedByBroker:
            return False
        return True

    def stop(self):
        with contextlib.suppress(ProcessLookupError):
            os.killpg(self.process.pid, 15)
        self.process.wait(60)


def passive(rabbit, queue):
    return rabbit.connect().channel().queue_declare(queue, passive=True).method.queue


def hchacha20(key, nonce):
    s = list(struct.unpack("<4I", b"expand 32-byte k") + struct.unpack("<8I", key) + struct.unpack("<4I", nonce))

    def turn(a, b, c, d):
        for x, y, z, n in ((a, b, d, 16), (c, d, b, 12), (a, b, d, 8), (c, d, b, 7)):
            s[x] = s[x] + s[y] & 0xFFFFFFFF
            v = s[z] ^ s[x]
            s[z] = (v << n | v >> 32 - n) & 0xFFFFFFFF

    for _ in range(10):
        for q in ((0, 4, 8, 12), (1, 5, 9, 13), (2, 6, 10, 14), (3, 7, 11, 15), (0, 5, 10, 15), (1, 6, 11, 12), (2, 7, 8, 13), (3, 4, 9, 14)):
            turn(*q)
    return struct.pack("<8I", *s[:4], *s[12:])


def seal(text, public, kid, name):
    """What kw-protocol's src/secret/v0/crypto.zig opens."""
    p = 2**255 - 19
    y = int.from_bytes(public, "little") & 2**255 - 1
    recipient = ((1 + y) * pow(1 - y, -1, p) % p).to_bytes(32, "little")
    own = X25519PrivateKey.generate()
    ours = own.public_key().public_bytes_raw()
    shared = own.exchange(X25519PublicKey.from_public_bytes(recipient))
    key = hashlib.blake2b(b"kwatcher.secret.v0.key" + shared + ours + recipient, digest_size=32).digest()
    nonce = hashlib.blake2b(ours + recipient, digest_size=24).digest()
    aad = b"kwatcher.secret.v0\0" + kid + b"\0" + name.encode()
    return ours, ChaCha20Poly1305(hchacha20(key, nonce[:16])).encrypt(b"\0" * 4 + nonce[16:], text.encode(), aad)


class SecretStore:
    """Answers as kw-secret, to everybody."""

    def __init__(self, rabbit, secrets):
        self.rabbit, self.secrets, self.keys, self.asked, self.announced = rabbit, secrets, {}, [], []
        self.ready = threading.Event()
        threading.Thread(target=self.run, daemon=True).start()
        self.ready.wait(20)

    def run(self):
        ch = self.rabbit.connect().channel()
        q = ch.queue_declare("", exclusive=True).method.queue
        for exchange, key in (("amq.topic", "secret.registration"), ("amq.topic", "secret.request"), ("amq.direct", "client.announce")):
            ch.queue_bind(q, exchange, key)
        ch.basic_publish("amq.topic", "secret.registration.request", json.dumps({"schema_name": "secret.reannounce.request", "schema_version": 0}), pika.BasicProperties(content_type="application/json"))
        self.ready.set()
        with contextlib.suppress(pika.exceptions.AMQPError, OSError):
            for method, props, body in ch.consume(q, auto_ack=True):
                if method.routing_key == "client.announce":
                    self.announced.append(body)
                    continue
                kid = re.search(rb"[0-9a-f]{64}", body)[0]
                if method.routing_key == "secret.registration":
                    self.keys[kid] = next(k for k in (base64.b64decode(m) for m in re.findall(rb"[A-Za-z0-9+/]{43}=", body)) if hashlib.blake2b(k, digest_size=32).hexdigest().encode() == kid)
                    continue
                for name, text in self.secrets.items():
                    if name.encode() in body:
                        self.asked.append(name)
                        if kid not in self.keys:
                            continue
                        ours, sealed = seal(text, self.keys[kid], kid, name)
                        ch.basic_publish("amq.topic", props.reply_to, json.dumps({
                            "schema_name": "secret.response", "schema_version": 0, "scheme": "kw.sealed-box.v0", "kid": kid.decode(), "secret_identifier": name,
                            "ephemeral_public_key": base64.b64encode(ours).decode(), "ciphertext": base64.b64encode(sealed).decode(), "store": {"id": "stand-in", "name": "stand-in", "version": "1"},
                        }), pika.BasicProperties(content_type="application/json"))
