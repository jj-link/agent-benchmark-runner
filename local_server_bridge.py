#!/usr/bin/env python3
"""Expose the host-local OpenAI-compatible server to Docker bridge containers."""
from __future__ import annotations

import http.server
import socketserver
import sys
import time
import urllib.error
import urllib.request


LISTEN = ("0.0.0.0", 8001)
TARGET = "http://127.0.0.1:8000"
REQUEST_TIMEOUT_SECONDS = 900

HOP_BY_HOP_HEADERS = {
    "connection",
    "keep-alive",
    "proxy-authenticate",
    "proxy-authorization",
    "te",
    "trailer",
    "transfer-encoding",
    "upgrade",
}


class ThreadingHTTPServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True


class ProxyHandler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_GET(self) -> None:
        self.forward()

    def do_POST(self) -> None:
        self.forward()

    def do_OPTIONS(self) -> None:
        self.forward()

    def log_message(self, fmt: str, *args: object) -> None:
        print(f"{self.address_string()} - {fmt % args}", file=sys.stderr, flush=True)

    def forward(self) -> None:
        started = time.monotonic()
        body = self.read_body()
        headers = {
            key: value
            for key, value in self.headers.items()
            if key.lower() not in HOP_BY_HOP_HEADERS and key.lower() != "host"
        }
        req = urllib.request.Request(
            TARGET + self.path,
            data=body if self.command in {"POST", "PUT", "PATCH"} else None,
            headers=headers,
            method=self.command,
        )

        try:
            with urllib.request.urlopen(req, timeout=REQUEST_TIMEOUT_SECONDS) as resp:
                response_body = resp.read()
                self.send_response(resp.status)
                for key, value in resp.headers.items():
                    if key.lower() not in HOP_BY_HOP_HEADERS:
                        self.send_header(key, value)
                self.send_header("Content-Length", str(len(response_body)))
                self.end_headers()
                self.wfile.write(response_body)
                elapsed = time.monotonic() - started
                print(
                    f"{self.command} {self.path} -> {resp.status} {elapsed:.1f}s",
                    file=sys.stderr,
                    flush=True,
                )
        except urllib.error.HTTPError as exc:
            response_body = exc.read()
            self.send_response(exc.code)
            for key, value in exc.headers.items():
                if key.lower() not in HOP_BY_HOP_HEADERS:
                    self.send_header(key, value)
            self.send_header("Content-Length", str(len(response_body)))
            self.end_headers()
            self.wfile.write(response_body)
            elapsed = time.monotonic() - started
            print(
                f"{self.command} {self.path} -> {exc.code} {elapsed:.1f}s",
                file=sys.stderr,
                flush=True,
            )
        except Exception as exc:
            elapsed = time.monotonic() - started
            message = f"upstream request failed after {elapsed:.1f}s: {exc}\n"
            payload = message.encode("utf-8")
            self.send_response(502)
            self.send_header("Content-Type", "text/plain; charset=utf-8")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
            print(message.rstrip(), file=sys.stderr, flush=True)

    def read_body(self) -> bytes:
        length = self.headers.get("Content-Length")
        if not length:
            return b""
        return self.rfile.read(int(length))


def main() -> None:
    server = ThreadingHTTPServer(LISTEN, ProxyHandler)
    print(
        f"forwarding http://{LISTEN[0]}:{LISTEN[1]} -> {TARGET}",
        file=sys.stderr,
        flush=True,
    )
    server.serve_forever()


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        sys.exit(0)
