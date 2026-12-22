#!/usr/bin/env python3
"""Fake sites for the tests: HTTPS with one certificate per host (SNI), and plain HTTP.

Usage: server.py <certificate directory> ; prints the two ports, then serves.
The answer depends on the first label of the host name and on the path.
"""
import os
import ssl
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

CERTS = sys.argv[1]


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        name = self.headers.get("Host", "").split(":")[0].split(".")[0]
        local = not isinstance(self.connection, ssl.SSLSocket)
        code, location = 200, None
        if self.path == "/moved":
            code, location = 301, "https://ok.test.example/"
        elif self.path == "/plain-redirect":
            code, location = 302, "http://ok.test.example/"
        elif self.path == "/404":
            code = 404
        elif self.path == "/500":
            code = 500
        elif self.path == "/proto":
            code = 200 if self.headers.get("X-Forwarded-Proto") == "https" else 400
        elif name == "access" and not local:
            code, location = 302, "https://team.login.example/?next=other.example"
        elif name == "access":
            code = 403
        elif name == "evil":
            code, location = 302, "https://evil.example/?login.example"
        elif name == "escape":
            code, location = 302, "https://x.example/\\033[2J\x9b2J"
        elif name == "down":
            code = 502
        elif name == "noroute":
            code = 404
        self.send_response(code)
        if location:
            self.send_header("Location", location)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def log_message(self, *args):
        pass


def context(name):
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(os.path.join(CERTS, name + ".pem"), os.path.join(CERTS, "key.pem"))
    return ctx


def by_name(sock, server_name, _ctx):
    first = (server_name or "").split(".")[0]
    if first in ("expired", "soon", "selfsigned", "wrongname"):
        sock.context = context(first)


plain = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
tls = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
default = context("ok")
default.sni_callback = by_name
tls.socket = default.wrap_socket(tls.socket, server_side=True)
threading.Thread(target=plain.serve_forever, daemon=True).start()
print(tls.server_address[1], plain.server_address[1], flush=True)
tls.serve_forever()
