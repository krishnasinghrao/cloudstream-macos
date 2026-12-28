#!/usr/bin/env python3
"""The web servers of the player test set (docs/Maintenance.md, "Player test set").

Serves a folder on 127.0.0.1. The first part of a path picks how the server
behaves, so one process stands for every kind of host the tests need:

    /plain/clip.mkv     answers at once, as fast as it can
    /per-connection/…   gives each connection 760 KB/s (6 Mbit/s)
    /line/…             gives all connections together 3 MB/s (24 Mbit/s)
    /refuses/…          760 KB/s for each connection, and answers 429 past 8
                        requests in 30 s
    /drops/…            3 MB/s, and cuts each connection after 12 MB
    /flaky/…            answers 503 to the first request for every third piece
    /narrow/…           gives all connections together 750 KB/s (6 Mbit/s)
    /slow/…             gives each connection 450 KB/s
    /silent/…           takes the request and never answers
    /stops/…            3 MB/s, and nothing more 12 s after its first request
    /rising/…           all connections together 600 KB/s for 5 s, then 2 MB/s
    /falling/…          all connections together 4 MB/s for 15 s, then 750 KB/s
    /far/…              far away behind a slow line: 500 KB/s (4 Mbit/s) in all,
                        0.2 s for a round trip, which a new connection takes
                        three of, and 0.2 s to look a file up. Answers 403
                        without a Referer
    /locked/…           answers everything but the pieces of a DASH stream (403)
    /stats/<name>       what a host was asked for, as JSON

With --tls it also listens for HTTPS: `tls12` and `tls13` speak only that
version with the given certificate, `untrusted` shows one that no Mac trusts.
Prints one JSON object with the ports, then serves until it is stopped.
"""
import argparse
import collections
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
import re
import socketserver
import ssl
import sys
import threading
import time

RANGE = re.compile(r"bytes=(\d+)-(\d*)$")
PIECE = re.compile(r"(\d+)\.(?:ts|m4s|png)$")
DASH_PIECE = re.compile(r"/chunk-[^/]+\.m4s$")


class Host:
    """How one kind of server behaves, and what it was asked for."""

    def __init__(self, connection=0, line=0, requests=0, cut=0, flaky=0, silent=False, change=None,
                 trip=0.0, thinks=0.0, needs=None, locked=False):
        """`change`: (seconds after the first request, what the line gives from then on).
        `needs`: a header without which it refuses. `locked`: it refuses the pieces of a DASH stream."""
        self.connection, self.line, self.requests = connection, line, requests
        self.cut, self.flaky = cut, flaky
        self.silent, self.change = silent, change
        self.trip, self.thinks, self.needs = trip, thinks, needs
        self.locked = locked
        self.began = None
        self.lock = threading.Lock()
        self.stats = collections.Counter()
        self.recent = collections.deque()
        self.failed_once = set()
        self.line_free_at = 0.0

    def admit(self, now):
        """False when this request is one too many."""
        with self.lock:
            self.began = self.began or now
            self.stats["requests"] += 1
            while self.recent and now - self.recent[0] > 30:
                self.recent.popleft()
            if self.requests and len(self.recent) >= self.requests:
                self.stats["refused"] += 1
                return False
            self.recent.append(now)
            self.stats["open"] += 1
            self.stats["most_open"] = max(self.stats["most_open"], self.stats["open"])
            return True

    def fails_now(self, path):
        piece = PIECE.search(path)
        if not self.flaky or not piece or int(piece.group(1)) % self.flaky != self.flaky - 1:
            return False
        with self.lock:
            if path in self.failed_once:
                return False
            self.failed_once.add(path)
            self.stats["errors"] += 1
            return True

    def line_wait(self, size, first=False):
        """Seconds until the shared line has carried `size` more bytes; None once it carries nothing.
        `first`: these are the first bytes of a reply. A line that was idle has nothing in hand,
        but one that is busy loses nothing when this program is woken late."""
        with self.lock:
            now = time.monotonic()
            changed = self.change and self.began and now - self.began >= self.change[0]
            line = self.change[1] if changed else self.line
            if not line:
                return None
            self.line_free_at = max(self.line_free_at, now - (0 if first else 0.5)) + size / line
            return max(0.0, self.line_free_at - now)


def make_hosts():
    return {
        "plain": Host(),
        "per-connection": Host(connection=760_000),
        "line": Host(line=3_000_000),
        "refuses": Host(connection=760_000, requests=8),
        "drops": Host(line=3_000_000, cut=12_000_000),
        "flaky": Host(flaky=3),
        "narrow": Host(line=750_000),
        "slow": Host(connection=450_000),
        "silent": Host(silent=True),
        "stops": Host(line=3_000_000, change=(12, 0)),
        "rising": Host(line=600_000, change=(5, 2_000_000)),
        "falling": Host(line=4_000_000, change=(15, 750_000)),
        "far": Host(line=500_000, trip=0.2, thinks=0.2, needs="Referer"),
        "locked": Host(trip=0.2, locked=True),
    }


def make_handler(root, hosts):
    root = os.path.realpath(root)

    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        met = False

        def log_message(self, *arguments):
            pass

        def do_HEAD(self):
            self.answer(head=True)

        def do_GET(self):
            self.answer(head=False)

        def plain_status(self, status, body=b"", kind="text/plain"):
            self.send_response(status)
            self.send_header("Content-Type", kind)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def answer(self, head):
            name, _, path = self.path.split("?", 1)[0].lstrip("/").partition("/")
            if name == "stats" and path in hosts:
                with hosts[path].lock:
                    body = json.dumps(dict(hosts[path].stats)).encode()
                return self.plain_status(200, body, "application/json")
            host = hosts.get(name)
            full = os.path.realpath(os.path.join(root, path))
            if host is None or not full.startswith(root + os.sep) or not os.path.isfile(full):
                return self.plain_status(404)
            time.sleep(host.trip * (1 if self.met else 4) + host.thinks)
            if not self.met:
                with host.lock:
                    host.stats["connections"] += 1
            self.met = True
            if host.needs and not self.headers.get(host.needs):
                return self.plain_status(403)
            if host.locked and DASH_PIECE.search(self.path):
                return self.plain_status(403)
            if not host.admit(time.monotonic()):
                return self.plain_status(429)
            try:
                if host.silent:
                    return self.wait_for_the_end()
                if host.fails_now(path):
                    return self.plain_status(503)
                self.send_file(host, full, head)
            except (BrokenPipeError, ConnectionResetError, ssl.SSLError, OSError):
                self.close_connection = True
            finally:
                with host.lock:
                    host.stats["open"] -= 1

        def wait_for_the_end(self):
            """Until the player hangs up, or two minutes."""
            self.close_connection = True
            self.connection.settimeout(120)
            self.connection.recv(1)

        def send_file(self, host, full, head):
            size = os.path.getsize(full)
            start, end, status = 0, size - 1, 200
            asked = RANGE.match(self.headers.get("Range", ""))
            if asked:
                start, status = int(asked.group(1)), 206
                end = min(int(asked.group(2)), end) if asked.group(2) else end
                if start > end:
                    self.send_response(416)
                    self.send_header("Content-Range", f"bytes */{size}")
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
            self.send_response(status)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Accept-Ranges", "bytes")
            self.send_header("Content-Length", str(end - start + 1))
            if status == 206:
                self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
            self.end_headers()
            if head:
                return
            with open(full, "rb") as source:
                source.seek(start)
                left, sent, due = end - start + 1, 0, time.monotonic()
                began = due
                while left > 0:
                    chunk = source.read(min(16384, left))
                    if not chunk:
                        return
                    self.wfile.write(chunk)
                    left, sent = left - len(chunk), sent + len(chunk)
                    if host.connection:
                        due = max(due, time.monotonic() - 0.2) + len(chunk) / host.connection
                        time.sleep(max(0.0, due - time.monotonic()))
                    if host.line:
                        wait = host.line_wait(len(chunk), first=sent == len(chunk))
                        if wait is None:
                            return self.wait_for_the_end()
                        time.sleep(wait)
                    with host.lock:
                        host.stats["bytes"] += len(chunk)
                        now = time.monotonic()
                        host.stats["sending_ms"] += int((now - began) * 1000)
                        began = began + int((now - began) * 1000) / 1000
                    if host.cut and sent >= host.cut and left > 0:
                        with host.lock:
                            host.stats["cut"] += 1
                        self.close_connection = True
                        self.connection.shutdown(2)
                        return

    return Handler


class Server(ThreadingHTTPServer):
    daemon_threads = True
    request_queue_size = 64

    def server_bind(self):
        # Not HTTPServer's, which also asks the network for this address's
        # name: nothing here uses it, and on a Mac the answer can take seconds.
        socketserver.TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address[:2]

    def handle_error(self, request, client_address):
        pass  # a player that hangs up, or refuses the certificate


class TLSServer(Server):
    """Shakes hands on each connection's own thread, so one that never answers holds up no other."""

    def __init__(self, handler, certificate, key, version):
        super().__init__(("127.0.0.1", 0), handler)
        self.context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        self.context.load_cert_chain(certificate, key)
        self.context.minimum_version = version
        if version == ssl.TLSVersion.TLSv1_2:
            self.context.maximum_version = version

    def finish_request(self, request, client_address):
        request.settimeout(30)
        with self.context.wrap_socket(request, server_side=True) as secure:
            self.RequestHandlerClass(secure, client_address, self)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("root")
    parser.add_argument("--tls", metavar="FOLDER",
                        help="folder with trusted.pem, trusted.key, untrusted.pem and untrusted.key")
    arguments = parser.parse_args()
    handler = make_handler(arguments.root, make_hosts())
    servers = {"http": Server(("127.0.0.1", 0), handler)}
    if arguments.tls:
        def files(name):
            return [os.path.join(arguments.tls, f"{name}.{kind}") for kind in ("pem", "key")]
        servers["tls12"] = TLSServer(handler, *files("trusted"), ssl.TLSVersion.TLSv1_2)
        servers["tls13"] = TLSServer(handler, *files("trusted"), ssl.TLSVersion.TLSv1_3)
        servers["untrusted"] = TLSServer(handler, *files("untrusted"), ssl.TLSVersion.TLSv1_2)
    for server in servers.values():
        threading.Thread(target=server.serve_forever, daemon=True).start()
    print(json.dumps({name: server.server_address[1] for name, server in servers.items()}), flush=True)
    try:
        threading.Event().wait()
    except KeyboardInterrupt:
        return 0


if __name__ == "__main__":
    sys.exit(main())
