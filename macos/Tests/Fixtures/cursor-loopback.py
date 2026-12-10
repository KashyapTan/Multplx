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


class CursorLoopback(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        self.rfile.read(int(self.headers.get("Content-Length", 0)))
        kind = self.headers.get("Content-Type", "application/proto")
        response = b"{}" if kind == "application/json" else b""
        if self.path == "/auth/exchange_user_api_key":
            response = json.dumps({"accessToken": token(), "refreshToken": token()}).encode()
        elif self.path.endswith(("/GetUsableModels", "/GetDefaultModelForCli")):
            # One Cursor ModelDetails record with ID and display labels, in a response field.
            model = b"\x0a\x05gpt-5\x1a\x05gpt-5\x22\x05GPT-5"
            response = bytes([10, len(model)]) + model
        elif self.path.endswith("/AvailableModels"):
            response = b"\x0a\x05gpt-5"
        self.send_response(200)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(response)))
        self.end_headers()
        self.wfile.write(response)


with ThreadingHTTPServer(("127.0.0.1", 0), CursorLoopback) as server:
    Path(sys.argv[1]).write_text(str(server.server_port))
    server.serve_forever()
