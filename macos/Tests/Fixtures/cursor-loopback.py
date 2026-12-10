#!/usr/bin/env python3
"""Loopback-only startup responses for the installed Cursor Agent fixture."""

import base64
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import sys
import time


def token():
    claims = json.dumps({"sub": "fixture|user", "exp": int(time.time()) + 300}).encode()
    return "eyJhbGciOiJub25lIn0." + base64.urlsafe_b64encode(claims).decode().rstrip("=") + ".fixture"


def varint(value):
    if value < 128:
        return bytes([value])
    return bytes([(value % 128) | 128]) + varint(value // 128)


def field(number, value):
    if isinstance(value, int):
        return varint(number * 8) + varint(value)
    data = value.encode() if isinstance(value, str) else value
    return varint(number * 8 + 2) + varint(len(data)) + data


MODELS = [("gpt-5", "GPT-5"), ("gpt-5.1", "GPT-5.1")]


def model_details(model):
    slug, label = model
    return field(1, field(1, slug) + field(3, slug) + field(4, label))


def catalog_entry(model):
    slug, label = model
    variant = field(2, label) + field(5, 1) + field(9, slug) + field(11, slug)
    return field(2, field(1, slug) + field(2, 1) + field(5, 1) + field(19, 1) + field(17, label)
                 + field(18, slug) + field(30, variant) + field(40, 1))


class CursorLoopback(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        self.rfile.read(int(self.headers.get("Content-Length", 0)))
        kind = self.headers.get("Content-Type", "application/proto")
        response = b"{}" if kind == "application/json" else b""
        if self.path == "/auth/exchange_user_api_key":
            response = json.dumps({"accessToken": token(), "refreshToken": token()}).encode()
        elif self.path.endswith("/GetDefaultModelForCli"):
            response = model_details(MODELS[0])
        elif self.path.endswith("/GetUsableModels"):
            response = b"".join(map(model_details, MODELS))
        elif self.path.endswith("/AvailableModels"):
            response = b"".join(map(catalog_entry, MODELS)) + field(11, 1)
        self.send_response(200)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(response)))
        self.end_headers()
        self.wfile.write(response)


with ThreadingHTTPServer(("127.0.0.1", 0), CursorLoopback) as server:
    Path(sys.argv[1]).write_text(str(server.server_port))
    server.serve_forever()
