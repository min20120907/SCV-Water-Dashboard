#!/usr/bin/env python3
"""Static file server for the built Flutter web app.

Two things the stdlib default gets wrong for Flutter web:

1. Single-threaded: a Flutter app fires hundreds of parallel module requests on
   load, and a single-threaded server serialises them. First paint can take
   minutes. ThreadingHTTPServer fixes this.
2. Missing COOP/COEP: canvaskit's threaded (skwasm) build wants
   SharedArrayBuffer, which browsers only expose to cross-origin-isolated
   documents. These headers make the page cross-origin isolated.

Cross-origin isolation then forbids loading subresources without CORP, which is
why web/canvaskit/ must be served from this origin (see web/index.html) rather
than from gstatic.com.
"""
from __future__ import annotations

import argparse
import http.client
import os
import urllib.parse
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer

# The Flutter app calls the LLM on a same-origin relative path (/v1/...).
# Locally there is no Cloudflare tunnel, so this server proxies that prefix to
# llama-swap; in production the tunnel ingress rule does the same job.
LLM_TARGET = os.environ.get("SCV_LLM_TARGET", "http://127.0.0.1:8090")
LLM_PATH_PREFIX = "/v1/"
LLM_TIMEOUT_S = 300.0


class FlutterHandler(SimpleHTTPRequestHandler):
    extensions_map = {
        **SimpleHTTPRequestHandler.extensions_map,
        ".js": "text/javascript",
        ".mjs": "text/javascript",
        ".wasm": "application/wasm",
        ".json": "application/json",
        ".symbols": "text/plain",
    }

    def _is_llm(self) -> bool:
        return self.path.startswith(LLM_PATH_PREFIX)

    def _proxy_llm(self) -> None:
        parsed = urllib.parse.urlsplit(LLM_TARGET)
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length) if length else None
        skip = {"host", "connection", "accept-encoding", "content-length"}
        headers = {k: v for k, v in self.headers.items() if k.lower() not in skip}
        try:
            conn = http.client.HTTPConnection(
                parsed.hostname, parsed.port or 80, timeout=LLM_TIMEOUT_S
            )
            conn.request(self.command, self.path, body=body, headers=headers)
            resp = conn.getresponse()
            data = resp.read()
        except Exception as exc:  # upstream down / timeout
            msg = f'{{"error": "llm proxy failed: {exc}"}}'.encode()
            self.send_response(502)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(msg)))
            self.end_headers()
            self.wfile.write(msg)
            return
        finally:
            try:
                conn.close()
            except Exception:
                pass
        self.send_response(resp.status)
        for key, value in resp.getheaders():
            if key.lower() in ("transfer-encoding", "connection", "content-length", "content-encoding"):
                continue
            self.send_header(key, value)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):  # noqa: N802
        if self._is_llm():
            return self._proxy_llm()
        return super().do_GET()

    def do_POST(self):  # noqa: N802
        if self._is_llm():
            return self._proxy_llm()
        return self.send_error(405)

    def do_OPTIONS(self):  # noqa: N802
        if self._is_llm():
            return self._proxy_llm()
        return self.send_error(405)

    def end_headers(self):
        # Required for SharedArrayBuffer / skwasm.
        self.send_header("Cross-Origin-Opener-Policy", "same-origin")
        self.send_header("Cross-Origin-Embedder-Policy", "require-corp")
        # The service worker must never serve a stale app after a redeploy.
        self.send_header("Cache-Control", "no-store")
        super().end_headers()

    def end_headers_override(self):  # pragma: no cover - clarity only
        pass

    def log_message(self, fmt, *args):
        if "404" in (fmt % args):
            super().log_message(fmt, *args)


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=8899)
    ap.add_argument("--bind", default="0.0.0.0")
    ap.add_argument("--dir", default=".")
    args = ap.parse_args()

    os.chdir(args.dir)
    handler = partial(FlutterHandler, directory=args.dir)
    server = ThreadingHTTPServer((args.bind, args.port), handler)
    server.daemon_threads = True
    print(f"serving {args.dir} on http://{args.bind}:{args.port}", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
