#!/usr/bin/env python3
"""Local mock of the family Worker contract for the CI smoke-net gate.

Runs the Windows shell's REAL request-construction and response-parsing
code (FnWorkerApi::transcribe, link post_json) against a loopback server
with fully synthetic data. No private content, no model calls, no network
beyond 127.0.0.1. Contract mirrored from worker.js @ f5c3ab7 responses.

Usage: python ci/mock_worker.py [port]   (default 8787)
"""

import json
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer

SYNTHETIC_TRANSCRIPT = {
    "text": "synthetic mock transcript",
    "speakers": "",
    "vtt": "WEBVTT\n\n00:00.000 --> 00:02.000\nSynthetic mock cue.\n",
    "engine": "mock",
}


class MockWorker(BaseHTTPRequestHandler):
    def _json(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, fmt, *args):  # quiet
        pass

    def do_POST(self):
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length)

        if self.path == "/v1/transcribe":
            auth = self.headers.get("Authorization", "")
            lang = self.headers.get("X-Audio-Language", "")
            note = self.headers.get("X-Note-Id", "")
            if not auth.startswith("Bearer "):
                return self._json(401, {"error": "not linked"})
            if not lang or not note:
                return self._json(400, {"error": "missing language or note id"})
            if len(body) <= 44:  # a WAV with no samples is never valid
                return self._json(400, {"error": "empty audio"})
            return self._json(200, SYNTHETIC_TRANSCRIPT)

        if self.path == "/v1/device/status":
            try:
                payload = json.loads(body or b"{}")
            except json.JSONDecodeError:
                payload = {}
            secret = str(payload.get("secret", ""))
            if len(secret) != 64:
                return self._json(400, {"error": "bad secret"})
            return self._json(200, {"status": "pending"})

        return self._json(404, {"error": "unknown path"})


if __name__ == "__main__":
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 8787
    HTTPServer(("127.0.0.1", port), MockWorker).serve_forever()
